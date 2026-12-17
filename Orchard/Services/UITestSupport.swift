import Foundation

/// Launch argument that makes the app wire its services to an in-memory stub backend seeded
/// with fixtures - so the XCUITest smoke suite runs without a real `container` daemon.
let uiTestMockBackendArgument = "--uitest-mock-backend"

/// Launch argument that makes the stub fail `stopContainer`, so the smoke suite can exercise
/// the error-alert surface (the #54 class: a failed user action must be visible).
let uiTestFailStopArgument = "--uitest-fail-stop"

/// Distinctive seeded identifiers the UI smoke tests assert on.
enum UITestSeed {
    static let containerID = "uitest-web"
    static let stoppedContainerID = "uitest-db"
    static let imageReference = "docker.io/library/uitest-nginx:latest"
    static let networkID = "uitest-net"
    static let machineID = "uitest-machine"
}

#if DEBUG
/// A `ContainerBackend` returning fixed fixtures. Debug-only; activated solely by the
/// launch argument, never in normal use.
struct UITestBackend: ContainerBackend {
    private func container(id: String, status: String) -> Container {
        Container(
            status: status,
            configuration: ContainerConfiguration(
                id: id,
                hostname: id,
                networkName: "default",
                runtimeHandler: "vm",
                initProcess: initProcess(
                    terminal: false,
                    // The long key is deliberate: it is what pushes the value column's
                    // controls off the row when the key column is unbounded.
                    environment: [
                        "ORCHARD_UI_TEST_LONG_ENVIRONMENT_VARIABLE_KEY=192.168.64.1/32",
                        "PATH=/usr/bin",
                    ],
                    workingDirectory: "/",
                    arguments: ["nginx", "-g", "daemon off;"],
                    executable: "/usr/sbin/nginx",
                    user: User(id: UserID(gid: 0, uid: 0), raw: nil),
                    rlimits: [],
                    supplementalGroups: []
                ),
                mounts: [],
                platform: Platform(os: "linux", architecture: "arm64", variant: nil),
                image: Image(
                    descriptor: ImageDescriptor(
                        mediaType: "application/vnd.oci.image.manifest.v1+json",
                        digest: "sha256:uitest", size: 1_000_000
                    ),
                    reference: UITestSeed.imageReference
                ),
                rosetta: false,
                dns: DNS(nameservers: [], searchDomains: [], options: [], domain: nil),
                resources: Resources(cpus: 2, memoryInBytes: 2_147_483_648),
                labels: [:],
                publishedPorts: [],
                publishedSockets: nil,
                ssh: nil,
                virtualization: nil,
                sysctls: [:]
            ),
            networks: []
        )
    }

    func listContainers() async throws -> [Container] {
        [container(id: UITestSeed.containerID, status: "running"),
         container(id: UITestSeed.stoppedContainerID, status: "stopped")]
    }
    func listAllContainers() async throws -> [Container] { try await listContainers() }
    func containerDiskUsage(id: String) async throws -> UInt64 { 0 }
    func stopContainer(id: String) async throws {
        if ProcessInfo.processInfo.arguments.contains(uiTestFailStopArgument) {
            throw OrchardError.generic("simulated stop failure")
        }
    }
    func killContainer(id: String, signal: Int32) async throws {}
    func deleteContainer(id: String, force: Bool) async throws {}
    func bootstrapAndStart(id: String) async throws {}
    func runProcess(
        in containerID: String,
        command: [String],
        environment: [String],
        workingDirectory: String?,
        user: String?,
        onOutput: @escaping @Sendable (String) -> Void
    ) async throws -> Int32 { 0 }
    func containerLogs(id: String) async throws -> [FileHandle] { [] }
    func daemonDNSDomain() async throws -> String? { nil }
    func containerDNSDefaults() async throws -> ContainerDNSDefaults { ContainerDNSDefaults() }
    func exportContainer(id: String, to destination: URL) async throws {}
    func normalizeImageReference(_ reference: String) async throws -> String {
        let canonical = canonicalImageReference(reference)
        let last = canonical.split(separator: "/").last.map(String.init) ?? canonical
        return last.contains(":") || last.contains("@") ? canonical : "\(canonical):latest"
    }
    func infraImagesReplacedBy(_ reference: String) async throws -> [String] { [] }
    func commitContainer(
        id: String,
        reference: String,
        onPhase: (@Sendable (ContainerCommitPhase) -> Void)?
    ) async throws -> String {
        onPhase?(.exporting)
        onPhase?(.building)
        onPhase?(.loading)
        return canonicalImageReference(reference)
    }
    func cleanContainer(id: String) async throws {}
    func stats(id: String) async throws -> ContainerStats {
        ContainerStats(id: id, cpuUsageUsec: 0, memoryUsageBytes: 0, memoryLimitBytes: 0,
                       blockReadBytes: 0, blockWriteBytes: 0, networkRxBytes: 0, networkTxBytes: 0, numProcesses: 1)
    }
    func createContainer(_ spec: ContainerCreateSpec) async throws {}
    func listImages() async throws -> [ContainerImage] {
        [ContainerImage(
            descriptor: ContainerImageDescriptor(digest: "sha256:uitest",
                mediaType: "application/vnd.oci.image.index.v1+json", size: 1_000_000, annotations: nil),
            reference: UITestSeed.imageReference
        )]
    }
    func pullImage(reference: String, onProgress: (@Sendable (ImagePullMetrics) -> Void)?) async throws {}
    func deleteImage(reference: String) async throws {}
    func cleanUpOrphanedBlobs() async throws -> UInt64 { 0 }
    func systemImageReferences() async throws -> [String] { [] }
    func imageDiskUsage(activeReferences: Set<String>) async throws -> ImageDiskUsage {
        ImageDiskUsage(total: 0, active: 0, sizeInBytes: 0, reclaimable: 0)
    }
    func inspectImage(reference: String) async throws -> ImageInspection {
        throw OrchardError.generic("inspect unavailable in UI-test mode")
    }
    func imagePlatforms(reference: String) async throws -> [String] {
        ["linux/arm64", "linux/amd64"]
    }
    func listNetworks() async throws -> [ContainerNetwork] {
        [ContainerNetwork(id: UITestSeed.networkID, state: "running",
                          config: NetworkConfig(labels: [:], id: UITestSeed.networkID),
                          status: NetworkStatus(gateway: "192.168.64.1", address: "192.168.64.0/24"))]
    }
    func createNetwork(name: String, subnet: String?, labels: [String: String]) async throws {}
    func deleteNetwork(id: String) async throws {}
    func listVolumes() async throws -> [ContainerVolume] { [] }
    func createVolume(name: String, driverOpts: [String: String], labels: [String: String]) async throws -> ContainerVolume {
        ContainerVolume(name: name, format: "ext4", source: "", creationDate: Date(), labels: labels, options: driverOpts, capacityBytes: nil)
    }
    func volumeDiskUsage(name: String) async throws -> UInt64 { 0 }
    func deleteVolume(name: String) async throws {}
    func ping() async throws -> SystemHealthInfo { SystemHealthInfo(apiServerVersion: "1.0.0") }
    func diskUsage() async throws -> SystemDiskUsage {
        let empty = DiskUsageSection(active: 0, reclaimable: 0, sizeInBytes: 0, total: 0)
        return SystemDiskUsage(containers: empty, images: empty, volumes: empty)
    }
}

/// A `MachineBackend` returning a single fixed machine. Debug-only; activated solely by the
/// launch argument, so the Machines section renders in the smoke suite without a live daemon.
struct UITestMachineBackend: MachineBackend {
    private func machine(id: String, status: String) -> Machine {
        Machine(
            id: id,
            status: status,
            isDefault: true,
            cpus: 4,
            memoryBytes: 4_294_967_296,
            diskSizeBytes: 78_659_584,
            homeMount: "rw",
            virtualization: false,
            kernelPath: nil,
            imageReference: "docker.io/library/alpine:3.22",
            platform: Platform(os: "linux", architecture: "arm64", variant: nil),
            ipAddress: status == "running" ? "192.168.66.7" : nil,
            containerId: status == "running" ? "\(id)-13ab40" : nil,
            createdDate: Date(timeIntervalSince1970: 1_751_888_675),
            startedDate: status == "running" ? Date(timeIntervalSince1970: 1_751_888_677) : nil,
            initialized: true,
            userSetup: MachineUserSetup(username: "uitest", uid: 501, gid: 20, home: "/home/uitest")
        )
    }

    func listMachines() async throws -> [Machine] { [machine(id: UITestSeed.machineID, status: "running")] }
    func inspectMachine(id: String) async throws -> Machine { machine(id: id, status: "running") }
    func createMachine(_ spec: MachineCreateSpec) async throws {}
    func setMachineConfig(id: String, config: MachineConfigSpec) async throws {}
    func bootMachine(id: String) async throws {}
    func stopMachine(id: String) async throws {}
    func deleteMachine(id: String) async throws {}
    func setDefaultMachine(id: String) async throws {}
    func machineLogs(id: String) async throws -> [FileHandle] { [] }
}

/// A `ModelBackend` returning a single fixed provider. Debug-only; activated solely by the
/// launch argument, so the model-bridge UI renders in the smoke suite without a live server.
struct UITestModelBackend: ModelBackend {
    func detectProviders(endpoints: [ModelEndpoint], apiKeys: [String: String]) async -> [ModelProvider] {
        // Answers on whichever endpoint is configured for 8080, so the fixture keeps its
        // identity (and stays selectable) rather than inventing an endpoint of its own.
        let endpointID = endpoints.first { $0.port == 8080 }?.id
        return [ModelProvider(
            kind: .mlxServer,
            port: 8080,
            api: .openAI,
            models: ["mlx-community/Llama-3.2-1B-Instruct-4bit"],
            endpointID: endpointID)]
    }

    func complete(host: String, port: UInt16, api: ModelAPIStyle, model: String, messages: [ChatMessage], apiKey: String?) async throws -> String {
        "This is a canned UI-test reply to: \(messages.last?.content ?? "")"
    }
}

/// A `ModelServerEngine` that reports no binary, so UI tests never spawn a real
/// `mlx_lm.server` subprocess. Its `launch` is never reached because the create affordance
/// is disabled when no engine is available.
struct UITestModelServerEngine: ModelServerEngine {
    func locateBinary() -> String? { nil }
    func launch(model: String, host: String, port: UInt16, logURL: URL) throws -> ServerProcess {
        throw ModelServerEngineError.binaryNotFound
    }
}

/// A `CommandRunner` returning benign output so CLI-backed views (builders/DNS/properties)
/// degrade quietly rather than shelling out during UI tests.
struct UITestCommandRunner: CommandRunner {
    func run(program: String, arguments: [String]) async throws -> ProcessResult {
        ProcessResult(exitCode: 0, stdout: "", stderr: nil)
    }
    func runWithSudo(program: String, arguments: [String]) async throws -> ProcessResult {
        ProcessResult(exitCode: 0, stdout: "", stderr: nil)
    }
}
#endif
