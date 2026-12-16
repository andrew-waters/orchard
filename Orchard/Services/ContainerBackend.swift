import Foundation
import ContainerAPIClient
import ContainerImagesServiceClient
import ContainerResource
import ContainerizationOCI
import ContainerizationExtras
import ContainerPersistence
import TerminalProgress

// MARK: - Boundary value types

/// System health returned by `ping()`.
struct SystemHealthInfo: Sendable {
    let apiServerVersion: String
}

/// A snapshot of image pull progress, folded from the client library's update
/// events into an app-owned type so views and tests never see TerminalProgress.
struct ImagePullMetrics: Equatable, Sendable {
    var bytesDownloaded: Int64 = 0
    var totalBytes: Int64 = 0
    var itemsCompleted: Int = 0
    var totalItems: Int = 0
    /// What an "item" is for the current phase; the registry client reports "blobs".
    var itemsName: String = "blobs"
    /// Phase label, e.g. "Fetching image".
    var phase: String = ""
}

/// Everything needed to create and start a container, expressed in app-owned types so
/// the backend boundary never leaks the underlying client's model types to callers.
struct ContainerCreateSpec: Sendable {
    struct Volume: Sendable {
        let hostPath: String
        let containerPath: String
        let readonly: Bool
        var kind: ContainerRunConfig.VolumeMapping.Kind = .bind
        /// Options other than `ro`, as the container had them.
        var otherOptions: [String] = []
        /// A volume or block mount's host caching; nil uses the runtime's defaults.
        var caching: MountCaching? = nil
    }
    struct Port: Sendable {
        let hostPort: UInt16
        let containerPort: UInt16
        let transportProtocol: String
        /// The host interface to publish on. `0.0.0.0` unless something asked for one:
        /// a port published to `127.0.0.1` is deliberately not on the network, and
        /// widening it silently would be a security change nobody asked for.
        var hostAddress: String = "0.0.0.0"
    }

    let id: String
    let imageRef: String
    let environment: [String]
    let workingDirectory: String
    let commandOverride: [String]
    let volumes: [Volume]
    let publishedPorts: [Port]
    let dnsDomain: String
    /// Nameservers for the container's resolv.conf, in preference order. Empty means the
    /// runtime picks one: the network's own, or the default nameservers when `dnsDomain` is set.
    var dnsNameservers: [String] = []
    var dnsSearchDomains: [String] = []
    var dnsOptions: [String] = []
    let networkName: String
    let autoRemove: Bool
    /// CPU cores and memory (in bytes) allocated to the container's VM.
    let cpus: Int
    let memoryBytes: UInt64
    /// Key/value labels stamped on the container at creation - e.g. the sandbox marker
    /// that lets the Sandboxes view recognise a container Orchard wired to a model.
    var labels: [String: String] = [:]
    /// `os/arch[/variant]` to run as, or nil for Automatic: the host's platform when the image
    /// has it, otherwise the one it offers (`ContainerPlatform.resolve`).
    var platform: String? = nil
    /// Extra DNS names for the attachment, as entered: `api`, `.gateway` or fully qualified.
    /// The create adds `dnsDomain` to a name without a dot, as `container run` does.
    var networkAliases: [String] = []
    /// The domain used when `dnsDomain` is empty and `config.toml` sets no `[container.dns]`
    /// domain, for the hostname, the aliases and the resolver's domain: Orchard's default domain,
    /// for a compose service whose file has no say in it. Unlike `dnsDomain` it does not bring
    /// the default nameservers, so the container keeps the network's own unless the file names
    /// others.
    var fallbackDNSDomain: String? = nil
}

/// The `[container.dns]` defaults in container's `config.toml` (apple/container#1614,
/// container 1.7.1): what a container gets for each DNS field it doesn't set itself.
struct ContainerDNSDefaults: Equatable, Sendable {
    var domain: String? = nil
    var nameservers: [String] = []
    var searchDomains: [String] = []
    var options: [String] = []

    var isEmpty: Bool {
        (domain ?? "").isEmpty && nameservers.isEmpty && searchDomains.isEmpty && options.isEmpty
    }

    init(domain: String? = nil, nameservers: [String] = [], searchDomains: [String] = [], options: [String] = []) {
        self.domain = domain.flatMap { $0.isEmpty ? nil : $0 }
        self.nameservers = nameservers
        self.searchDomains = searchDomains
        self.options = options
    }

    /// From the `[container.dns]` section as container's configuration loader reads it; nil
    /// (no section) is no defaults. The one place both the create and Settings read it through.
    init(_ config: ContainerDNSConfig?) {
        self.init(
            domain: config?.domain,
            nameservers: config?.nameservers ?? [],
            searchDomains: config?.searchDomains ?? [],
            options: config?.options ?? [])
    }
}

/// The resolver configuration a container is created with.
struct ResolvedContainerDNS: Equatable {
    var nameservers: [String]
    var domain: String?
    var searchDomains: [String]
    var options: [String]
}

/// The DNS a container Orchard creates gets, with the precedence `container run` gives it
/// (`Utility.dnsConfiguration` upstream): each field the spec sets wins, then the
/// `[container.dns]` defaults, then, for the domain only, the host's `[dns].domain`.
///
/// The domain goes the spec's own, `[container.dns].domain`, the spec's fallback (Orchard's
/// chosen default, for compose), then `hostDomain`. Two of Orchard's own rules stay: when the
/// spec names a domain and nothing names nameservers, the default nameservers are added; and
/// a configuration is always returned, so the container always gets an `/etc/resolv.conf`.
func resolveContainerDNS(
    _ spec: ContainerCreateSpec,
    defaults: ContainerDNSDefaults,
    hostDomain: String?,
    defaultNameservers: [String]
) -> ResolvedContainerDNS {
    func nonEmpty(_ value: String?) -> String? { value.flatMap { $0.isEmpty ? nil : $0 } }
    func pick(_ own: [String], _ fallback: [String]) -> [String] { own.isEmpty ? fallback : own }

    let domain = nonEmpty(spec.dnsDomain)
        ?? nonEmpty(defaults.domain)
        ?? nonEmpty(spec.fallbackDNSDomain)
        ?? nonEmpty(hostDomain)
    var nameservers = pick(spec.dnsNameservers, defaults.nameservers)
    if nameservers.isEmpty && !spec.dnsDomain.isEmpty {
        nameservers = defaultNameservers
    }
    return ResolvedContainerDNS(
        nameservers: nameservers,
        domain: domain,
        searchDomains: pick(spec.dnsSearchDomains, defaults.searchDomains),
        options: pick(spec.dnsOptions, defaults.options))
}

/// Combine an image's entrypoint and cmd with a user command override into the final
/// process argument vector. Override replaces cmd; entrypoint is always prefixed.
///
/// An entrypoint of `[""]` is how an image clears the one it inherited (`ENTRYPOINT [""]`),
/// so it counts as no entrypoint rather than an empty argv[0]. Matches the CLI from 1.5.0.
func resolveProcessArguments(imageEntrypoint: [String]?, imageCmd: [String]?, override: [String]) -> [String] {
    let imageEntrypoint = imageEntrypoint == [""] ? nil : imageEntrypoint
    var processArgs: [String] = []
    if let entrypoint = imageEntrypoint, !entrypoint.isEmpty {
        processArgs = entrypoint
    }
    if !override.isEmpty {
        if processArgs.isEmpty {
            processArgs = override
        } else {
            processArgs.append(contentsOf: override)
        }
    } else if let cmd = imageCmd, !cmd.isEmpty, processArgs.isEmpty || (imageEntrypoint != nil) {
        processArgs.append(contentsOf: cmd)
    }
    return processArgs
}

/// An environment with `overrides` laid over `base`: an entry in `overrides` replaces any
/// entry of the same name in `base`, rather than being appended beside it. A process given a
/// name twice generally reads the first one (`getenv` scans from the start), so appending
/// alone would leave the base value in effect.
func mergeEnvironment(_ base: [String], overriddenBy overrides: [String]) -> [String] {
    func name(_ entry: String) -> Substring {
        entry.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)[0]
    }
    let overridden = Set(overrides.map(name))
    return base.filter { !overridden.contains(name($0)) } + overrides
}

// MARK: - Machine backing-container filtering

/// A container machine is, under the hood, a container tagged with this label
/// (`com.apple.container.plugin` = `machine`). The raw list API returns these backing
/// containers; the `container` CLI hides them client-side and so does Orchard, keeping
/// them out of the container list where their actions would be meaningless.
///
/// The key mirrors upstream `ResourceLabelKeys.plugin`; it is inlined here so the
/// predicate stays free of package types and unit-testable in isolation.
enum MachineBackingContainer {
    static let pluginLabelKey = "com.apple.container.plugin"
    static let machinePluginValue = "machine"

    /// True when a container's labels mark it as the backing container of a machine.
    static func isMachine(labels: [String: String]) -> Bool {
        labels[pluginLabelKey] == machinePluginValue
    }
}

// MARK: - Backend protocol

/// The container runtime surface, expressed entirely in app domain models. Mocks
/// conforming to this need no client-package imports.
protocol ContainerBackend: Sendable {
    func listContainers() async throws -> [Container]
    /// Every container, machine backing containers included, for deciding what is in use:
    /// a machine's image and volumes are in use although `listContainers` hides the machine.
    func listAllContainers() async throws -> [Container]
    /// The space a container's own storage takes on disk, as `container prune` counts it.
    func containerDiskUsage(id: String) async throws -> UInt64
    func stopContainer(id: String) async throws
    func killContainer(id: String, signal: Int32) async throws
    func deleteContainer(id: String, force: Bool) async throws
    func bootstrapAndStart(id: String) async throws
    /// Run a command as a new process in a running container, the way `container exec` does,
    /// passing each line of its output (stdout and stderr, interleaved) to `onOutput` as it
    /// arrives. Whatever is not given (working directory, user) is the container process's own;
    /// `environment` is laid over the container's, replacing any variable of the same name.
    ///
    /// - Returns: the process's exit status.
    func runProcess(
        in containerID: String,
        command: [String],
        environment: [String],
        workingDirectory: String?,
        user: String?,
        onOutput: @escaping @Sendable (String) -> Void
    ) async throws -> Int32
    func containerLogs(id: String) async throws -> [FileHandle]
    /// The daemon's default DNS domain (`dns.domain` in container's `config.toml`), read from
    /// the system configuration now rather than from a cache, or nil when none is set. What
    /// `container run` and the compose plugin qualify hostnames with.
    func daemonDNSDomain() async throws -> String?
    /// The `[container.dns]` defaults in container's `config.toml` (container 1.7.1), which
    /// `container run` applies to every container it creates. Empty when none are set.
    func containerDNSDefaults() async throws -> ContainerDNSDefaults
    /// Export the container's filesystem as a tar archive at `destination`,
    /// replacing any existing file there.
    func exportContainer(id: String, to destination: URL) async throws
    /// `reference` as the image store will name it: the configured default registry filled
    /// in when there is none, and `:latest` when there is no tag.
    func normalizeImageReference(_ reference: String) async throws -> String
    /// The container system images (init or builder) that committing to `reference` would replace.
    func infraImagesReplacedBy(_ reference: String) async throws -> [String]
    /// Create an image named `reference` from the container's filesystem, replacing any
    /// image already stored under that reference. Returns the reference as stored.
    func commitContainer(
        id: String,
        reference: String,
        onPhase: (@Sendable (ContainerCommitPhase) -> Void)?
    ) async throws -> String
    /// Trim the free blocks in a running container's root filesystem and volumes so
    /// the host-side disk images shrink back to what the container actually holds.
    func cleanContainer(id: String) async throws
    func stats(id: String) async throws -> Orchard.ContainerStats
    func createContainer(_ spec: ContainerCreateSpec) async throws
    func listImages() async throws -> [ContainerImage]
    func pullImage(reference: String, onProgress: (@Sendable (ImagePullMetrics) -> Void)?) async throws
    func deleteImage(reference: String) async throws
    /// Remove the content and unpacked snapshots no image refers to any more, as
    /// `container image prune` does after deleting images.
    ///
    /// - Returns: the bytes freed.
    func cleanUpOrphanedBlobs() async throws -> UInt64
    /// The images the runtime itself needs, which no container lists as its image: the
    /// init filesystem and the builder.
    func systemImageReferences() async throws -> [String]
    /// The image store's disk usage counting `activeReferences` as in use, with content
    /// shared between images counted once.
    func imageDiskUsage(activeReferences: Set<String>) async throws -> ImageDiskUsage
    func inspectImage(reference: String) async throws -> ImageInspection
    /// The platforms an image can run as, `os/arch[/variant]`, without pulling it: from the
    /// local index when the image is here, otherwise from the registry through the images
    /// service's `imagePlatforms` route, which container 1.6.1 added. On an older runtime an
    /// image that is not here throws.
    func imagePlatforms(reference: String) async throws -> [String]
    func listNetworks() async throws -> [ContainerNetwork]
    func createNetwork(name: String, subnet: String?, labels: [String: String]) async throws
    func deleteNetwork(id: String) async throws
    func listVolumes() async throws -> [ContainerVolume]
    /// Create a named volume, as `container volume create` does. `driverOpts` carries
    /// options such as `size` and `journal`.
    func createVolume(name: String, driverOpts: [String: String], labels: [String: String]) async throws -> ContainerVolume
    /// The space a volume takes on disk, which is less than its capacity until it fills.
    func volumeDiskUsage(name: String) async throws -> UInt64
    func deleteVolume(name: String) async throws
    func ping() async throws -> SystemHealthInfo
    func diskUsage() async throws -> SystemDiskUsage
}

// MARK: - Error mapping

func mapContainerError(_ error: Error) -> Error {
    isContainerServiceUnavailable(error) ? OrchardError.xpcUnavailable : error
}

/// The apple/container release Orchard's client libraries are built against. Keep in
/// sync with the container package pin in project.pbxproj, and the README's Requirements,
/// when bumping. release.yml reads this line for the release notes' requirements.
let supportedContainerVersion = "1.8.0"

/// Whether an installed container version (`container --version`'s `1.6.0`) is at least
/// `minimum`, compared component by component. Nil (the system is stopped) or an unparseable
/// version is false, so version-gated controls stay hidden when the version is unknown.
func isContainerVersion(_ version: String?, atLeast minimum: [Int]) -> Bool {
    guard let version else { return false }
    let parts = version.split(separator: ".").map { Int($0) }
    guard parts.count >= 2, !parts.contains(nil) else { return false }
    let numbers = parts.compactMap { $0 }
    return !numbers.lexicographicallyPrecedes(minimum)
}

/// A ping reply the linked client cannot decode means the installed daemon speaks a
/// different protocol revision than the client libraries Orchard links.
func isContainerVersionMismatch(_ error: Error) -> Bool {
    let message = error.localizedDescription.lowercased()
    return message.contains("failed to decode") && message.contains("health check")
}

func isContainerServiceUnavailable(_ error: Error) -> Bool {
    let message = error.localizedDescription.lowercased()
    return message.contains("connection invalid")
        || message.contains("connection was invalid")
        || message.contains("connection interrupted")
        || message.contains("xpc connection")
        || message.contains("couldn’t communicate")
        || message.contains("couldn't communicate")
        || message.contains("could not communicate")
        || message.contains("service could not")
        || message.contains("no such xpc")
}

// MARK: - Live implementation

/// `ContainerBackend` backed by the real XPC client, translating client model types to
/// and from the app's domain models.
struct LiveContainerBackend: ContainerBackend {
    /// The persisted system configuration (registry, DNS, scheme, …) that image
    /// operations require as of container 1.1.0. Loaded from the same TOML layers the
    /// `container` CLI reads, so pulls resolve identically to the command line.
    private func loadContainerSystemConfig() async throws -> ContainerSystemConfig {
        try await ConfigurationLoader.load()
    }

    func daemonDNSDomain() async throws -> String? {
        do {
            let domain = try await loadContainerSystemConfig().dns.domain
            return domain.flatMap { $0.isEmpty ? nil : $0 }
        } catch { throw mapContainerError(error) }
    }

    func containerDNSDefaults() async throws -> ContainerDNSDefaults {
        do {
            return ContainerDNSDefaults(try await loadContainerSystemConfig().container.dns)
        } catch { throw mapContainerError(error) }
    }

    func listContainers() async throws -> [Container] {
        do {
            let snapshots = try await ContainerClient().list()
            return snapshots
                .filter { !MachineBackingContainer.isMachine(labels: $0.configuration.labels) }
                .map { mapContainer($0) }
        } catch { throw mapContainerError(error) }
    }

    func listAllContainers() async throws -> [Container] {
        do {
            return try await ContainerClient().list().map { mapContainer($0) }
        } catch { throw mapContainerError(error) }
    }

    func containerDiskUsage(id: String) async throws -> UInt64 {
        do {
            return try await ContainerClient().diskUsage(id: id)
        } catch { throw mapContainerError(error) }
    }

    func stopContainer(id: String) async throws {
        do {
            try await ContainerClient().stop(id: id)
        } catch { throw mapContainerError(error) }
    }

    func killContainer(id: String, signal: Int32) async throws {
        // As of container 1.1.0 the client takes the signal as a name/number string;
        // Signal(_:) on the server parses the numeric form.
        do {
            try await ContainerClient().kill(id: id, signal: String(signal))
        } catch { throw mapContainerError(error) }
    }

    func cleanContainer(id: String) async throws {
        // container 1.4.1 added the route; the daemon trims the container's rootfs and
        // its volumes from inside the workload's mount namespace.
        do {
            try await ContainerClient().clean(id: id)
        } catch { throw mapContainerError(error) }
    }

    func exportContainer(id: String, to destination: URL) async throws {
        // Mirror the CLI: have the daemon write into a scratch directory, then
        // move the archive into place so a failed export never leaves a partial
        // file at the user's chosen path.
        let scratchDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("orchard-export-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratchDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratchDir) }

        let archive = scratchDir.appendingPathComponent("archive.tar")
        do {
            try await ContainerClient().export(id: id, archive: archive)
        } catch { throw mapContainerError(error) }

        // Replace atomically: remove-then-move would lose the existing archive
        // (and, via the deferred scratch cleanup, the new one too) if the move
        // failed after the removal.
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: archive)
        } else {
            try FileManager.default.moveItem(at: archive, to: destination)
        }
    }

    func normalizeImageReference(_ reference: String) async throws -> String {
        do {
            return try ClientImage.normalizeReference(
                reference, containerSystemConfig: try await loadContainerSystemConfig())
        } catch { throw mapContainerError(error) }
    }

    func infraImagesReplacedBy(_ reference: String) async throws -> [String] {
        do {
            let config = try await loadContainerSystemConfig()
            return try commitReplacedInfraImages(for: reference, containerSystemConfig: config)
        } catch { throw mapContainerError(error) }
    }

    func commitContainer(
        id: String,
        reference: String,
        onPhase: (@Sendable (ContainerCommitPhase) -> Void)?
    ) async throws -> String {
        // Check before exporting anything so a commit targeting the init or builder image
        // fails fast without writing a rootfs archive (apple/container#2628).
        let config: ContainerSystemConfig
        let normalized: String
        do {
            config = try await loadContainerSystemConfig()
            let replaced = try commitReplacedInfraImages(for: reference, containerSystemConfig: config)
            guard replaced.isEmpty else {
                throw OrchardError.commitReplacesInfraImage(images: replaced)
            }
            normalized = try ClientImage.normalizeReference(reference, containerSystemConfig: config)
        } catch let error as OrchardError {
            throw error
        } catch {
            throw mapContainerError(error)
        }

        // The same steps as `container commit` in 1.6.0, which has no XPC route of its own:
        // export the filesystem (the daemon snapshots a running container first), wrap it as
        // an OCI image archive, then load and unpack that into the image store.
        let scratchDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("orchard-commit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratchDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratchDir) }

        do {
            let client = ContainerClient()
            let snapshot = try await client.get(id: id)
            let configuration = snapshot.configuration
            let platform = configuration.platform
            let sourceImage = try await ClientImage(description: configuration.image).config(for: platform)

            onPhase?(.exporting)
            let rootfs = scratchDir.appendingPathComponent("rootfs.tar")
            try await client.export(id: id, archive: rootfs)

            onPhase?(.building)
            let process = configuration.initProcess
            let archive = try makeCommitImageArchive(
                rootfs: rootfs,
                in: scratchDir,
                reference: normalized,
                platform: platform,
                sourceImage: sourceImage,
                config: committedImageConfig(
                    sourceLabels: sourceImage.config?.labels,
                    containerLabels: configuration.labels,
                    user: process.user.description,
                    environment: process.environment,
                    executable: process.executable,
                    arguments: process.arguments,
                    workingDirectory: process.workingDirectory,
                    stopSignal: configuration.stopSignal
                )
            )

            onPhase?(.loading)
            let result = try await ClientImage.load(from: archive.path)
            for image in result.images {
                try await image.unpack(platform: nil)
            }
            return result.images.first?.reference ?? normalized
        } catch { throw mapContainerError(error) }
    }

    func deleteContainer(id: String, force: Bool) async throws {
        do {
            if force {
                try await ContainerClient().delete(id: id, force: true)
            } else {
                try await ContainerClient().delete(id: id)
            }
        } catch { throw mapContainerError(error) }
    }

    func bootstrapAndStart(id: String) async throws {
        do {
            let stdio: [FileHandle?] = [nil, nil, nil]
            let process = try await ContainerClient().bootstrap(id: id, stdio: stdio)
            try await process.start()
        } catch { throw mapContainerError(error) }
    }

    func runProcess(
        in containerID: String,
        command: [String],
        environment: [String],
        workingDirectory: String?,
        user: String?,
        onOutput: @escaping @Sendable (String) -> Void
    ) async throws -> Int32 {
        guard let executable = command.first else {
            throw OrchardError.generic("there is no command to run")
        }
        let output = Pipe()
        let errors = Pipe()
        let process: any ClientProcess
        do {
            let client = ContainerClient()
            let container = try await client.get(id: containerID)
            guard container.status == .running else {
                throw OrchardError.generic("`\(containerID)` is not running")
            }

            // Start from the container's own process, so whatever is not overridden is what
            // the container runs with.
            var configuration = container.configuration.initProcess
            configuration.executable = executable
            configuration.arguments = Array(command.dropFirst())
            configuration.terminal = false
            configuration.environment = mergeEnvironment(configuration.environment, overriddenBy: environment)
            if let workingDirectory {
                configuration.workingDirectory = workingDirectory
            }
            if let user {
                configuration.user = .raw(userString: user)
            }

            process = try await client.createProcess(
                containerId: container.id,
                processId: UUID().uuidString.lowercased(),
                configuration: configuration,
                stdio: [nil, output.fileHandleForWriting, errors.fileHandleForWriting]
            )
        } catch { throw mapContainerError(error) }

        // The runtime holds its own copies now. Ours have to go, or the reads below never see
        // the end of the stream.
        try? output.fileHandleForWriting.close()
        try? errors.fileHandleForWriting.close()

        do {
            try await process.start()
            let relay = ProcessOutputRelay(onOutput: onOutput)
            for handle in [output.fileHandleForReading, errors.fileHandleForReading] {
                Task { await relay.relay(handle) }
            }
            // A wait that fails leaves the process running, so it is killed. Until container
            // 1.6.1 `ClientProcess.kill` sent its signal as a number the server doesn't read
            // (apple/container#1941, fixed by #1778), so this needs the 1.6.1 client; the
            // server side was already right. Best effort: a failed wait has usually lost the
            // connection the kill needs too.
            let status: Int32
            do {
                status = try await process.wait()
            } catch {
                try? await process.kill(SIGKILL)
                throw error
            }
            // A process that leaves something running in the background (`daemon &`) leaves
            // it holding the output, so the end of the stream may never come. Give it a moment
            // to drain, as `container exec` does, then move on.
            //
            // The relays are left reading rather than their handles closed. Closing the read
            // ends would make the backgrounded process's next write fail with EPIPE, which
            // can kill what the hook started; and closing a handle under a read in flight
            // risks the descriptor being reused mid-read. Reading on and discarding costs a
            // task and two descriptors per such hook, and ends when the process does, at the
            // latest when its container stops.
            await relay.drain(streams: 2, within: .seconds(3))
            return status
        } catch { throw mapContainerError(error) }
    }

    /// Passes a process's output on line by line, and stops passing it once the process has
    /// been moved on from.
    private final class ProcessOutputRelay: @unchecked Sendable {
        private let lock = NSLock()
        private let onOutput: @Sendable (String) -> Void
        private var finished = 0
        private var stopped = false

        init(onOutput: @escaping @Sendable (String) -> Void) {
            self.onOutput = onOutput
        }

        func relay(_ handle: FileHandle) async {
            do {
                for try await line in handle.bytes.lines {
                    guard !lock.withLock({ stopped }) else { break }
                    onOutput(line)
                }
            } catch {
                // A stream that breaks part way loses the rest of the output, not the exit
                // status, which is what the caller decides on.
            }
            lock.withLock { finished += 1 }
        }

        /// Waits for every stream to end, or for the deadline, whichever is first. Polled
        /// rather than awaited: a read on a pipe something else still holds does not end when
        /// asked to, so nothing that waits on the reads themselves could be given a deadline.
        func drain(streams: Int, within limit: Duration) async {
            let deadline = ContinuousClock.now + limit
            while ContinuousClock.now < deadline {
                if lock.withLock({ finished >= streams }) { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            lock.withLock { stopped = true }
        }
    }

    func containerLogs(id: String) async throws -> [FileHandle] {
        do {
            return try await ContainerClient().logs(id: id)
        } catch { throw mapContainerError(error) }
    }

    func stats(id: String) async throws -> Orchard.ContainerStats {
        do {
            let stats = try await ContainerClient().stats(id: id)
            return mapContainerStats(stats)
        } catch { throw mapContainerError(error) }
    }

    func createContainer(_ spec: ContainerCreateSpec) async throws {
        do {
            // Translate the spec's app types into the client's configuration types.
            var mounts: [Filesystem] = []
            for vol in spec.volumes {
                var options = vol.otherOptions
                if vol.readonly { options.append("ro") }
                switch vol.kind {
                case .bind:
                    mounts.append(.virtiofs(source: vol.hostPath, destination: vol.containerPath, options: options))
                case .volume(let name):
                    // The volume outlives the container, so a recreate finds it by name, as
                    // `container run -v name:/path` does for one that already exists.
                    let volume = try await ClientVolume.inspect(name)
                    var mount = Filesystem.volume(
                        name: name, format: volume.format, source: volume.source,
                        destination: vol.containerPath, options: options
                    )
                    if let caching = vol.caching {
                        mount.type = .volume(
                            name: name, format: volume.format,
                            cache: caching.cacheMode, sync: caching.syncMode
                        )
                    }
                    mounts.append(mount)
                case .tmpfs:
                    mounts.append(.tmpfs(destination: vol.containerPath, options: options))
                case .block(let format):
                    var mount = Filesystem.block(
                        format: format, source: vol.hostPath, destination: vol.containerPath, options: options
                    )
                    if let caching = vol.caching {
                        mount.type = .block(format: format, cache: caching.cacheMode, sync: caching.syncMode)
                    }
                    mounts.append(mount)
                }
            }

            var ports: [PublishPort] = []
            for pm in spec.publishedPorts {
                let proto = PublishProtocol(pm.transportProtocol) ?? .tcp
                ports.append(try PublishPort(
                    hostAddress: try IPAddress(pm.hostAddress),
                    hostPort: pm.hostPort,
                    containerPort: pm.containerPort,
                    proto: proto,
                    count: 1
                ))
            }

            let systemConfig = try await loadContainerSystemConfig()

            // Always send a resolver configuration, even an empty one. The runtime fills in the
            // network's own nameserver only when a configuration is present with no nameservers;
            // with none at all the container gets no /etc/resolv.conf, and every lookup in it
            // falls back to [::1]:53 and is refused. `container run` sends one the same way, and
            // like it applies the `[container.dns]` defaults here, on the client: the API server
            // never sees them.
            let resolved = resolveContainerDNS(
                spec,
                defaults: ContainerDNSDefaults(systemConfig.container.dns),
                hostDomain: systemConfig.dns.domain,
                defaultNameservers: ContainerResource.ContainerConfiguration.DNSConfiguration.defaultNameservers)
            let domain = resolved.domain ?? ""
            let dns = ContainerResource.ContainerConfiguration.DNSConfiguration(
                nameservers: resolved.nameservers,
                domain: resolved.domain,
                searchDomains: resolved.searchDomains,
                options: resolved.options
            )

            // Choose the platform the way `container run` does, then fetch, unpack and read the
            // config for it. Fetching with a platform pulls that variant when the stored image
            // lacks it.
            let candidates = (try? await imagePlatforms(reference: spec.imageRef)) ?? []
            let platformName = try ContainerPlatform.resolve(requested: spec.platform, candidates: candidates)
            if let refusal = ContainerPlatform.rosettaRefusal(for: platformName) {
                throw refusal
            }
            let platform = try ContainerizationOCI.Platform(from: platformName)
            let image = try await ClientImage.fetch(
                reference: spec.imageRef, platform: platform, containerSystemConfig: systemConfig
            )
            try await image.getCreateSnapshot(platform: platform)
            // The kernel is always the host's: only the container's userspace is another
            // architecture, and Rosetta runs that. `container run --platform` does the same.
            let kernel = try await ClientKernel.getDefaultKernel(for: .current)
            let imageConfig = try await image.config(for: platform).config

            let mergedEnv = (imageConfig?.env ?? []) + spec.environment
            let processArgs = resolveProcessArguments(
                imageEntrypoint: imageConfig?.entrypoint,
                imageCmd: imageConfig?.cmd,
                override: spec.commandOverride
            )
            guard !processArgs.isEmpty else {
                throw OrchardError.noEntrypoint
            }

            let user: ProcessConfiguration.User = {
                if let u = imageConfig?.user, !u.isEmpty { return .raw(userString: u) }
                return .id(uid: 0, gid: 0)
            }()
            let wd = spec.workingDirectory.isEmpty ? (imageConfig?.workingDir ?? "/") : spec.workingDirectory

            let process = ProcessConfiguration(
                executable: processArgs.first!,
                arguments: Array(processArgs.dropFirst()),
                environment: mergedEnv,
                workingDirectory: wd,
                terminal: false,
                user: user
            )

            var containerConfig = ContainerResource.ContainerConfiguration(
                id: spec.id,
                image: image.description,
                process: process
            )
            containerConfig.mounts = mounts
            containerConfig.publishedPorts = ports
            containerConfig.dns = dns
            containerConfig.labels = spec.labels
            containerConfig.resources.cpus = spec.cpus
            containerConfig.resources.memoryInBytes = spec.memoryBytes
            containerConfig.platform = platform
            containerConfig.rosetta = ContainerPlatform.needsRosetta(platformName)
            containerConfig.runtimeHandler = "container-runtime-\(platform.os)"

            // The hostname and aliases are qualified with the container's DNS domain, the way
            // `container run` qualifies them with the default domain. A subtree alias such as
            // `.gateway.test` must sit below the hostname, so the hostname needs the domain too.
            let builtinNetworkId = try await NetworkClient().builtin?.id
            let networkId = spec.networkName.isEmpty ? (builtinNetworkId ?? NetworkClient.defaultNetworkName) : spec.networkName
            containerConfig.networks = [
                AttachmentConfiguration(
                    network: networkId,
                    options: AttachmentOptions(
                        hostname: NetworkAliases.hostname(id: spec.id, domain: domain),
                        macAddress: nil,
                        mtu: 1280,
                        aliases: NetworkAliases.qualify(spec.networkAliases, domain: domain)
                    )
                )
            ]

            let client = ContainerClient()
            let options = ContainerCreateOptions(autoRemove: spec.autoRemove)
            try await client.create(configuration: containerConfig, options: options, kernel: kernel)

            let stdio: [FileHandle?] = [nil, nil, nil]
            let proc = try await client.bootstrap(id: spec.id, stdio: stdio)
            try await proc.start()
        } catch { throw mapContainerError(error) }
    }

    func listImages() async throws -> [ContainerImage] {
        do {
            let images = try await ClientImage.list()
            return images.map { mapClientImage($0) }
        } catch { throw mapContainerError(error) }
    }

    func pullImage(reference: String, onProgress: (@Sendable (ImagePullMetrics) -> Void)?) async throws {
        do {
            let folder = onProgress.map { PullProgressFolder(onProgress: $0) }
            _ = try await ClientImage.pull(
                reference: reference,
                containerSystemConfig: try await loadContainerSystemConfig(),
                progressUpdate: folder.map { folder in { events in folder.handle(events) } }
            )
        } catch { throw mapContainerError(error) }
    }

    /// Folds `TerminalProgress` pull events into `ImagePullMetrics` snapshots.
    /// Byte-count-only updates arrive per network chunk, so they're throttled to
    /// ~10 Hz; structural changes (phase, item counts, totals) emit immediately.
    private final class PullProgressFolder: @unchecked Sendable {
        private let lock = NSLock()
        private var metrics = ImagePullMetrics()
        private var lastEmit = Date.distantPast
        private let onProgress: @Sendable (ImagePullMetrics) -> Void

        init(onProgress: @escaping @Sendable (ImagePullMetrics) -> Void) {
            self.onProgress = onProgress
        }

        func handle(_ events: [ProgressUpdateEvent]) {
            lock.lock()
            var structural = false
            for event in events {
                switch event {
                case .setDescription(let text): metrics.phase = text; structural = true
                case .setItemsName(let name): metrics.itemsName = name; structural = true
                case .addItems(let n): metrics.itemsCompleted += n; structural = true
                case .setItems(let n): metrics.itemsCompleted = n; structural = true
                case .addTotalItems(let n): metrics.totalItems += n; structural = true
                case .setTotalItems(let n): metrics.totalItems = n; structural = true
                case .addSize(let n): metrics.bytesDownloaded += n
                case .setSize(let n): metrics.bytesDownloaded = n
                case .addTotalSize(let n): metrics.totalBytes += n; structural = true
                case .setTotalSize(let n): metrics.totalBytes = n; structural = true
                default: break
                }
            }
            let now = Date()
            let due = structural || now.timeIntervalSince(lastEmit) >= 0.1
            if due { lastEmit = now }
            let snapshot = metrics
            lock.unlock()
            if due { onProgress(snapshot) }
        }
    }

    func deleteImage(reference: String) async throws {
        do {
            try await ClientImage.delete(reference: reference)
        } catch { throw mapContainerError(error) }
    }

    func cleanUpOrphanedBlobs() async throws -> UInt64 {
        do {
            return try await ClientImage.cleanUpOrphanedBlobs().1
        } catch { throw mapContainerError(error) }
    }

    func systemImageReferences() async throws -> [String] {
        do {
            let config = try await loadContainerSystemConfig()
            // The store names a pulled image by its normalised reference, and a configured
            // builder image may be short (`builder:1`), so match both. Normalising leaves the
            // vminit reference as it is.
            let builder = config.build.image
            let normalizedBuilder = try? ClientImage.normalizeReference(builder, containerSystemConfig: config)
            return [config.vminit.image, builder] + (normalizedBuilder.map { [$0] } ?? [])
        } catch { throw mapContainerError(error) }
    }

    func inspectImage(reference: String) async throws -> ImageInspection {
        do {
            // container 1.1.0 removed ClientImage.details(); rebuild the inspection from the
            // OCI index (per-platform manifests) and each platform's config blob.
            let image = try await ClientImage.get(reference: reference, containerSystemConfig: try await loadContainerSystemConfig())
            let index = try await image.index()

            var variants: [ImageInspection.Variant] = []
            for manifestDescriptor in index.manifests {
                guard let platform = manifestDescriptor.platform else { continue }
                // Config blobs for non-local architectures may be absent; skip config
                // details rather than failing the whole inspection.
                let config = (try? await image.config(for: platform))?.config
                // Full size matches `container image ls -v`: manifest descriptor plus
                // config blob plus compressed layers. Manifest blobs for non-local
                // architectures may be absent; those variants keep the descriptor size.
                var size = manifestDescriptor.size
                var volumes: [String]?
                if let manifest = try? await image.manifest(for: platform) {
                    size += manifest.config.size + manifest.layers.reduce(0) { $0 + $1.size }
                    volumes = try? await declaredVolumes(configDigest: manifest.config.digest)
                }
                variants.append(ImageInspection.Variant(
                    platform: "\(platform.os)/\(platform.architecture)",
                    size: size,
                    entrypoint: config?.entrypoint,
                    cmd: config?.cmd,
                    env: config?.env,
                    workingDir: config?.workingDir,
                    user: config?.user,
                    exposedPorts: nil,
                    volumes: volumes
                ))
            }

            let descriptor = image.descriptor
            return ImageInspection(
                name: image.reference,
                digest: "\(descriptor.digest)",
                mediaType: descriptor.mediaType,
                size: descriptor.size,
                variants: variants
            )
        } catch { throw mapContainerError(error) }
    }

    /// The `VOLUME` paths in an image's config blob. Upstream's `ImageConfig` doesn't decode
    /// them, so this reads the blob itself.
    private func declaredVolumes(configDigest: String) async throws -> [String]? {
        guard let content = try await RemoteContentStoreClient().get(digest: configDigest) else { return nil }
        return try imageConfigVolumes(from: content.data())
    }

    func imagePlatforms(reference: String) async throws -> [String] {
        do {
            let platforms = try await ClientImage.platforms(
                reference: reference, containerSystemConfig: try await loadContainerSystemConfig()
            )
            var seen = Set<String>()
            return platforms.map(\.description).filter { seen.insert($0).inserted }
        } catch { throw mapContainerError(error) }
    }

    func listNetworks() async throws -> [ContainerNetwork] {
        do {
            let resources = try await NetworkClient().list()
            return resources.map { mapNetworkResource($0) }
        } catch { throw mapContainerError(error) }
    }

    func createNetwork(name: String, subnet: String?, labels: [String: String]) async throws {
        do {
            let ipv4Subnet = try subnet.flatMap { $0.isEmpty ? nil : try CIDRv4($0) }
            let config = try NetworkConfiguration(
                name: name,
                mode: .nat,
                ipv4Subnet: ipv4Subnet,
                labels: try ResourceLabels(labels),
                plugin: "container-network-vmnet"
            )
            _ = try await NetworkClient().create(configuration: config)
        } catch { throw mapContainerError(error) }
    }

    func deleteNetwork(id: String) async throws {
        do {
            try await NetworkClient().delete(id: id)
        } catch { throw mapContainerError(error) }
    }

    func ping() async throws -> SystemHealthInfo {
        do {
            let health = try await ClientHealthCheck.ping()
            return SystemHealthInfo(apiServerVersion: health.apiServerVersion)
        } catch { throw mapContainerError(error) }
    }

    func listVolumes() async throws -> [ContainerVolume] {
        do {
            return try await ClientVolume.list().map { mapVolumeConfiguration($0) }
        } catch { throw mapContainerError(error) }
    }

    func createVolume(name: String, driverOpts: [String: String], labels: [String: String]) async throws -> ContainerVolume {
        do {
            let volume = try await ClientVolume.create(name: name, driverOpts: driverOpts, labels: labels)
            return mapVolumeConfiguration(volume)
        } catch { throw mapContainerError(error) }
    }

    func volumeDiskUsage(name: String) async throws -> UInt64 {
        do {
            return try await ClientVolume.volumeDiskUsage(name: name)
        } catch { throw mapContainerError(error) }
    }

    func deleteVolume(name: String) async throws {
        do {
            try await ClientVolume.delete(name: name)
        } catch { throw mapContainerError(error) }
    }

    func imageDiskUsage(activeReferences: Set<String>) async throws -> ImageDiskUsage {
        do {
            let usage = try await ClientImage.calculateDiskUsage(activeReferences: activeReferences)
            return ImageDiskUsage(
                total: usage.totalCount,
                active: usage.activeCount,
                sizeInBytes: Int64(clamping: usage.totalSize),
                reclaimable: Int64(clamping: usage.reclaimableSize)
            )
        } catch { throw mapContainerError(error) }
    }

    func diskUsage() async throws -> SystemDiskUsage {
        do {
            let stats = try await ClientDiskUsage.get()
            return mapDiskUsageStats(stats)
        } catch { throw mapContainerError(error) }
    }
}

extension MountCaching {
    var cacheMode: Filesystem.CacheMode {
        switch cache {
        case .on: return .on
        case .off: return .off
        case .auto: return .auto
        }
    }

    var syncMode: Filesystem.SyncMode {
        switch sync {
        case .full: return .full
        case .fsync: return .fsync
        case .nosync: return .nosync
        }
    }
}
