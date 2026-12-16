import Foundation
import SwiftUI

/// Owns the container list and lifecycle: load, start (with retry/recovery), stop, kill,
/// remove, run, recreate, logs, and the mounts derived from the list.
@MainActor
final class ContainerListService: ObservableObject {
    @Published var containers: [Container] = [] {
        didSet { allMounts = Self.computeMounts(containers) }
    }
    /// Unique mounts across the current containers. Recomputed only when `containers`
    /// changes, not on every read - several views read it on each objectWillChange tick.
    @Published private(set) var allMounts: [ContainerMount] = []
    @Published var loadingContainers: Set<String> = []
    @Published var isLoading: Bool = false
    /// Containers whose automatic recovery failed - drives the persistent "Recreate"
    /// affordance, which must outlive the transient alert. Cleared on a successful start.
    @Published var recoveryFailedContainerIDs: Set<String> = []
    /// Containers with a filesystem export in flight - drives the per-container
    /// "Exporting…" affordance.
    @Published private(set) var exportingContainers: Set<String> = []
    /// Containers with a commit in flight, with the name and step each is on - drives the
    /// per-container "Committing…" affordance and the progress of any commit sheet open for it.
    @Published private(set) var committingContainers: [String: ContainerCommitProgress] = [:]
    /// Each container's last successful commit, so a sheet opened while the commit ran (or
    /// reopened after) shows what it produced, not just the one that started it.
    @Published private(set) var lastCommits: [String: ContainerCommitOutcome] = [:]
    /// Containers with a disk-space reclaim in flight - drives the per-container
    /// "Reclaiming…" affordance.
    @Published private(set) var cleaningContainers: Set<String> = []

    private let backend: ContainerBackend
    private let alertCenter: AlertCenter

    /// Refresh builder state after a lifecycle change. Set by the owner.
    var reloadBuilders: () async -> Void = {}
    /// Refresh the system disk usage a reclaim has just changed. Set by the owner.
    var reloadDiskUsage: () async -> Void = {}
    /// The installed container version, used to gate version-specific clean diagnostics. Set by the owner.
    var containerVersion: @MainActor () -> String? = { nil }
    /// Refresh the image list a commit has just added to. Set by the owner.
    var reloadImages: () async -> Void = {}

    /// Delay between polls in the `refreshUntilContainer…` loops. Injected; production uses
    /// the 0.5s default, tests pass 0 to drive the loops without real sleeps.
    private let pollInterval: TimeInterval
    /// Number of polls before a refresh loop gives up and clears the loading state.
    let maxRefreshAttempts = 10

    // Prevent multiple simultaneous operations on the same container.
    private var containerOperationLocks: Set<String> = []
    private let lockQueue = DispatchQueue(label: "containerOperationLocks", attributes: .concurrent)
    // Configuration snapshots for recovery.
    private var containerSnapshots: [String: Container] = [:]
    /// Bumped on every `loadContainers` call. The window's refresh timer, the menu bar's own
    /// timer, and the retry/poll loops below can all have a load in flight at once; each is
    /// an independent XPC round-trip with no ordering guarantee, so a call started earlier
    /// can land after a newer one. A result older than the last one applied is discarded, so a
    /// slow, stale (sometimes empty) list cannot overwrite a fresher one. Comparing against the
    /// last *applied* result rather than the last *started* call means a result is never thrown
    /// away just because another load is still in flight, which would freeze the list whenever
    /// loads start faster than one round-trip completes.
    private var loadGeneration: UInt64 = 0
    /// The generation of the newest listing written to `containers`.
    private var appliedGeneration: UInt64 = 0
    /// The generation of the newest user-initiated load, the one `isLoading` is shown for.
    private var spinnerGeneration: UInt64 = 0

    init(backend: ContainerBackend, alertCenter: AlertCenter, pollInterval: TimeInterval = 0.5) {
        self.backend = backend
        self.alertCenter = alertCenter
        self.pollInterval = pollInterval
    }

    private static func computeMounts(_ containers: [Container]) -> [ContainerMount] {
        var mountDict: [String: ContainerMount] = [:]
        for container in containers {
            for mount in container.configuration.mounts {
                let mountId = "\(mount.source)->\(mount.destination)"
                if let existingMount = mountDict[mountId] {
                    var updatedContainerIds = existingMount.containerIds
                    if !updatedContainerIds.contains(container.configuration.id) {
                        updatedContainerIds.append(container.configuration.id)
                    }
                    mountDict[mountId] = ContainerMount(mount: mount, containerIds: updatedContainerIds)
                } else {
                    mountDict[mountId] = ContainerMount(mount: mount, containerIds: [container.configuration.id])
                }
            }
        }
        return Array(mountDict.values).sorted { $0.mount.source < $1.mount.source }
    }

    private func areContainersEqual(_ old: [Container], _ new: [Container]) -> Bool {
        old == new
    }

    func loadContainers(showLoading: Bool = false) async {
        loadGeneration &+= 1
        let generation = loadGeneration

        if showLoading {
            isLoading = true
            spinnerGeneration = generation
            self.alertCenter.dismiss()
        }
        // Whichever way this load ends, applied or discarded, the spinner can stop once it
        // is at least as new as the load that started it. An older load finishing must not
        // stop the spinner of a newer one still in flight.
        defer { if generation >= spinnerGeneration { isLoading = false } }

        do {
            let newContainers = try await backend.listContainers()
            // A newer listing, or a removal, landed while this one was in flight; it wins.
            guard generation > appliedGeneration else { return }
            appliedGeneration = generation

            if !areContainersEqual(self.containers, newContainers) {
                withAnimation(.easeInOut(duration: 0.3)) {
                    self.containers = newContainers
                }
            }
            for container in newContainers {
                self.containerSnapshots[container.configuration.id] = container
            }

            for container in newContainers {
                Log.containers.debug("Container: \(container.configuration.id), Status: \(container.status)")
            }
        } catch {
            // A failure does not advance `appliedGeneration`: it changes nothing in
            // `containers`, so an older listing still in flight is fresher than what is shown.
            guard generation > appliedGeneration else { return }
            // Background refreshes stay silent; only a user-initiated load alerts.
            self.alertCenter.error(error.localizedDescription, source: showLoading ? .user : .background)
            Log.containers.error("\(error.localizedDescription)")
        }
    }

    /// The backstop for Stop, Force Stop and Delete on a cluster node, whatever view asked: the
    /// views leave them out, and this refuses any path that gets through, saying why. Start has
    /// its own, which points at Recreate.
    private func refuseClusterNode(_ id: String) -> Bool {
        guard let help = containers.first(where: { $0.configuration.id == id })?.clusterNodeActionHelp else {
            return false
        }
        alertCenter.error(help)
        return true
    }

    func forceStopContainer(_ id: String) async {
        if refuseClusterNode(id) { return }
        loadingContainers.insert(id)
        self.alertCenter.dismiss()

        do {
            try await backend.killContainer(id: id, signal: 9)
            Log.containers.debug("Container \(id) force stop (SIGKILL) sent")
            Task { await self.reloadBuilders() }
            Task { await self.refreshUntilContainerStopped(id) }
        } catch {
            loadingContainers.remove(id)
            self.alertCenter.error("Failed to force stop container: \(error.localizedDescription)")
            Log.containers.error("Error force stopping container: \(error.localizedDescription)")
        }
    }

    func stopContainer(_ id: String) async {
        if refuseClusterNode(id) { return }
        loadingContainers.insert(id)
        self.alertCenter.dismiss()

        do {
            try await backend.stopContainer(id: id)
            Log.containers.debug("Container \(id) stop command sent successfully")
            Task { await self.reloadBuilders() }
            Task { await self.refreshUntilContainerStopped(id) }
        } catch {
            loadingContainers.remove(id)
            self.alertCenter.error("Failed to stop container: \(error.localizedDescription)")
            Log.containers.error("Error stopping container: \(error.localizedDescription)")
        }
    }

    func startContainer(_ id: String, maxRetries: Int = 3, retryDelay: TimeInterval = 1.0) async {
        // Backstop for every Start path: the views offer Recreate for a cluster node instead.
        if containers.first(where: { $0.configuration.id == id })?.isK8sNode == true {
            alertCenter.error("\(id) is a Kubernetes cluster node, and Apple container can't restart a stopped cluster. Recreate the cluster from Clusters instead.")
            return
        }
        let shouldProceed = lockQueue.sync(flags: .barrier) {
            if containerOperationLocks.contains(id) { return false }
            containerOperationLocks.insert(id)
            return true
        }

        defer {
            _ = lockQueue.sync(flags: .barrier) { containerOperationLocks.remove(id) }
        }

        guard shouldProceed else {
            Log.containers.debug("DEBUG: Container \(id) operation already in progress, ignoring duplicate call")
            return
        }

        await startContainerWithRetry(id, maxRetries: maxRetries, retryDelay: retryDelay)
    }

    private func startContainerWithRetry(_ id: String, maxRetries: Int, retryDelay: TimeInterval) async {
        loadingContainers.insert(id)
        self.alertCenter.dismiss()

        for attempt in 1...maxRetries {
            do {
                try await backend.bootstrapAndStart(id: id)

                Log.containers.debug("Container \(id) start command sent successfully (attempt \(attempt))")
                self.recoveryFailedContainerIDs.remove(id)

                Task { await self.reloadBuilders() }
                Task { await self.refreshUntilContainerStarted(id) }
                return
            } catch {
                let errorMsg = error.localizedDescription
                Log.containers.error("Container \(id) failed to start (attempt \(attempt)): \(errorMsg)")

                let classified = OrchardError.classifyStartError(error, id: id)
                let containerNotFound = classified == .containerNotFound(id: id)
                let isTransitionError = classified == .containerInTransition(id: id)

                if containerNotFound {
                    Log.containers.debug("Container \(id) was auto-removed by runtime, attempting automatic recovery...")

                    if await recoverContainer(id) {
                        // recoverContainer → runContainer → createContainer already bootstraps
                        // and starts the container, so this is a completed start - do NOT loop
                        // back into another bootstrapAndStart on the now-running container.
                        Log.containers.debug("Container \(id) successfully recovered and started")
                        self.recoveryFailedContainerIDs.remove(id)
                        Task { await self.reloadBuilders() }
                        Task { await self.refreshUntilContainerStarted(id) }
                        return
                    } else {
                        Log.containers.error("Container \(id) recovery failed")
                        self.recoveryFailedContainerIDs.insert(id)
                        self.alertCenter.error("Container was automatically removed and could not be recovered. Original configuration may be lost.")
                        loadingContainers.remove(id)
                        Task { await self.loadContainers() }
                        return
                    }
                } else if isTransitionError {
                    if attempt == maxRetries {
                        self.alertCenter.error("Container failed to start after \(maxRetries) attempts. The container may be corrupted.")
                        loadingContainers.remove(id)
                        Task { await self.loadContainers() }
                        return
                    } else {
                        self.alertCenter.error("Container is in transition state, retrying...")
                    }
                } else {
                    self.alertCenter.error("Failed to start container: \(errorMsg)")
                    loadingContainers.remove(id)
                    Task { await self.loadContainers() }
                    return
                }
            }

            if attempt < maxRetries {
                try? await Task.sleep(nanoseconds: UInt64(retryDelay * 1_000_000_000))
            }
        }

        loadingContainers.remove(id)
    }

    private func refreshUntilContainerStopped(_ id: String) async {
        var attempts = 0

        while attempts < maxRefreshAttempts {
            await loadContainers()

            let shouldStop: Bool
            if let container = containers.first(where: { $0.configuration.id == id }) {
                Log.containers.debug("Checking stop status for \(id): \(container.status)")
                shouldStop = container.status.lowercased() != "running"
            } else {
                Log.containers.debug("Container \(id) not found, assuming stopped")
                shouldStop = true
            }

            if shouldStop {
                Log.containers.debug("Container \(id) has stopped, removing loading state")
                loadingContainers.remove(id)
                return
            }

            attempts += 1
            Log.containers.debug("Container \(id) still running, attempt \(attempts)/\(self.maxRefreshAttempts)")
            try? await Task.sleep(nanoseconds: UInt64(pollInterval * 1_000_000_000))
        }

        Log.containers.debug("Timeout reached for container \(id), removing loading state")
        loadingContainers.remove(id)
    }

    private func refreshUntilContainerStarted(_ id: String) async {
        var attempts = 0

        while attempts < maxRefreshAttempts {
            await loadContainers()

            let isRunning: Bool
            if let container = containers.first(where: { $0.configuration.id == id }) {
                Log.containers.debug("Checking start status for \(id): \(container.status)")
                isRunning = container.status.lowercased() == "running"
            } else {
                isRunning = false
            }

            if isRunning {
                Log.containers.debug("Container \(id) has started, removing loading state")
                loadingContainers.remove(id)
                return
            }

            attempts += 1
            Log.containers.debug("Container \(id) not running yet, attempt \(attempts)/\(self.maxRefreshAttempts)")
            try? await Task.sleep(nanoseconds: UInt64(pollInterval * 1_000_000_000))
        }

        Log.containers.debug("Timeout reached for container \(id), removing loading state")
        loadingContainers.remove(id)
    }

    func removeContainer(_ id: String) async {
        if refuseClusterNode(id) { return }
        loadingContainers.insert(id)
        self.alertCenter.dismiss()

        do {
            try await backend.deleteContainer(id: id, force: false)
            Log.containers.debug("Container \(id) remove command sent successfully")
            Task { await self.reloadBuilders() }
            // This edit is newer than any listing still in flight, which could hold the
            // container from before the delete; loads started from here on still apply.
            loadGeneration &+= 1
            appliedGeneration = loadGeneration
            self.containers.removeAll { $0.configuration.id == id }
            loadingContainers.remove(id)
        } catch {
            loadingContainers.remove(id)
            self.alertCenter.error("Failed to remove container: \(error.localizedDescription)")
            Log.containers.error("Error removing container: \(error.localizedDescription)")
        }
    }

    /// Remove each of `ids`, skipping cluster nodes: a bulk remove leaves them to their cluster
    /// without an alert per node.
    func removeContainers(_ ids: [String]) async {
        let nodes = Set(containers.filter(\.isK8sNode).map(\.configuration.id))
        for id in ids where !nodes.contains(id) {
            await removeContainer(id)
        }
    }

    /// Export a container's filesystem to a tar archive. Returns true on
    /// success so callers can reveal the file; failures alert and log.
    @discardableResult
    func exportContainer(_ id: String, to destination: URL) async -> Bool {
        exportingContainers.insert(id)
        defer { exportingContainers.remove(id) }

        do {
            try await backend.exportContainer(id: id, to: destination)
            Log.containers.debug("Container \(id) exported to \(destination.path)")
            return true
        } catch {
            self.alertCenter.error("Failed to export container: \(error.localizedDescription)")
            Log.containers.error("Error exporting container: \(error.localizedDescription)")
            return false
        }
    }

    /// Commit a container's filesystem to an image named `reference`, replacing any image
    /// already stored under it. Returns the reference as stored, so callers can link to the
    /// image; failures alert, log and return nil.
    @discardableResult
    func commitContainer(_ id: String, to reference: String) async -> String? {
        // One commit per container at a time; the check and the insert share a MainActor turn.
        guard committingContainers[id] == nil else { return nil }
        committingContainers[id] = ContainerCommitProgress(reference: reference, phase: .exporting)
        lastCommits[id] = nil
        defer { committingContainers[id] = nil }

        do {
            let stored = try await backend.commitContainer(id: id, reference: reference) { [weak self] phase in
                Task { @MainActor in
                    // A phase that lands after the commit finished must not bring it back.
                    self?.committingContainers[id]?.phase = phase
                }
            }
            Log.containers.debug("Container \(id) committed to \(stored)")
            lastCommits[id] = ContainerCommitOutcome(requested: reference, stored: stored)
            await reloadImages()
            return stored
        } catch {
            self.alertCenter.error("Failed to commit container: \(error.localizedDescription)")
            Log.containers.error("Error committing container: \(error.localizedDescription)")
            return nil
        }
    }

    /// The stored image that committing to `reference` would replace, if any. Normalises the
    /// name the way the commit will, with the configured default registry, so the check agrees
    /// with what actually gets replaced. Nil when the name can't be normalised.
    func existingCommitTarget(_ reference: String, among localReferences: [String]) async -> String? {
        guard let normalized = try? await backend.normalizeImageReference(reference) else { return nil }
        return localReferences.first { $0 == normalized }
    }

    /// The container system images (init or builder) that committing to `reference` would replace.
    /// Empty when the name is safe or can't be checked yet.
    func infraImagesReplacedByCommit(_ reference: String) async -> [String] {
        (try? await backend.infraImagesReplacedBy(reference)) ?? []
    }

    /// Trim the free blocks in a running container's root filesystem and volumes.
    /// Deleting files inside a container doesn't shrink its host-side disk images on
    /// its own; this hands those blocks back, so the system disk usage is refreshed
    /// once the daemon reports the trim done. Returns true on success.
    @discardableResult
    func cleanContainer(_ id: String) async -> Bool {
        // One trim per container at a time. `cleanContainers` suspends between ids, so the
        // detail header can start its own reclaim of an id the batch hasn't reached yet;
        // without this guard both run, and whichever finishes first clears the in-flight
        // flag while the other is still going. The check and the insert share a MainActor
        // turn, so nothing interleaves between them.
        guard !cleaningContainers.contains(id) else { return false }
        cleaningContainers.insert(id)
        defer { cleaningContainers.remove(id) }

        do {
            try await backend.cleanContainer(id: id)
            Log.containers.debug("Container \(id) reclaimed disk space")
            await reloadDiskUsage()
            return true
        } catch {
            // The daemon's nested "failed to clean container / clean mounts / trim failed"
            // chain is unreadable in an alert; log it whole and show the classified form.
            let classified = OrchardError.classifyCleanError(error, id: id, containerVersion: containerVersion())
            if case .cleanAlreadyInProgress = classified {
                self.alertCenter.notice(
                    title: "Reclaim Already Under Way",
                    message: classified.errorDescription ?? "A disk space reclaim is already under way on \(id)."
                )
                Log.containers.info("Disk space reclaim already in progress for \(id)")
            } else {
                self.alertCenter.error(classified)
                Log.containers.error("Error reclaiming disk space: \(error.localizedDescription)")
            }
            return false
        }
    }

    func cleanContainers(_ ids: [String]) async {
        for id in ids {
            await cleanContainer(id)
        }
    }

    func fetchContainerLogs(containerId: String, tailLines: Int = 5000) async throws -> [String] {
        let fileHandles = try await backend.containerLogs(id: containerId)

        // The API returns [containerLog, bootlog] - only read the first (container log).
        guard let containerLog = fileHandles.first else {
            return []
        }

        return try await Task.detached {
            let data = containerLog.readDataToEndOfFile()
            guard let fullText = String(data: data, encoding: .utf8) else {
                return [String]()
            }
            let lines = fullText.components(separatedBy: "\n")
            if lines.count > tailLines {
                return Array(lines.suffix(tailLines))
            }
            return lines
        }.value
    }

    /// The platform a recreate as `config` will create, checked before the old container is
    /// deleted, since nothing brings it back afterwards. Throws when the create would fail: a
    /// platform the image no longer offers, or one that needs a Rosetta this Mac lacks.
    /// Platforms that cannot be read refuse too: unread, any platform would pass, and the delete
    /// would go ahead on a guess. That mostly means the image has gone from the store on a
    /// runtime older than 1.6.1, where pulling it again lets the recreate through.
    ///
    /// The caller creates exactly this platform, rather than letting the create resolve
    /// Automatic again: a lookup that failed the second time would fall back to the host's
    /// platform, which is not the one checked here.
    private func checkedRecreatePlatform(for config: ContainerRunConfig) async throws -> String {
        let candidates: [String]
        do {
            candidates = try await backend.imagePlatforms(reference: config.image)
        } catch {
            throw OrchardError.generic(
                "Orchard could not read which platforms \(config.image) offers "
                    + "(\(error.localizedDescription)), so the container was kept. Pull the image and try again."
            )
        }
        let platform = try ContainerPlatform.resolve(requested: config.platform, candidates: candidates)
        if let refusal = ContainerPlatform.rosettaRefusal(for: platform) {
            throw refusal
        }
        return platform
    }

    /// Recreates `oldContainerId` as `newConfig`, throwing what went wrong for the Edit sheet to
    /// show: the app's alert can't appear over a sheet.
    ///
    /// The runtime can refuse the new configuration only once the old container is gone, for
    /// example an alias another container already has. Given `originalConfig`, the container is
    /// then created again as it was, so a refused edit doesn't lose it, and the refusal is still
    /// thrown.
    ///
    /// A cluster node is refused before anything is deleted: recreating one on its own, from an
    /// edit or a mount removal, breaks its cluster as surely as deleting it. `oldContainer` is the
    /// caller's own copy, such as the one an Edit sheet opened with, so the check holds even when
    /// a refresh since has dropped it from `containers`; without one the list decides.
    func recreateContainer(
        oldContainerId: String, newConfig: ContainerRunConfig, originalConfig: ContainerRunConfig? = nil,
        oldContainer: Container? = nil
    ) async throws {
        let old = oldContainer ?? containers.first(where: { $0.configuration.id == oldContainerId })
        if let help = old?.clusterNodeActionHelp {
            throw OrchardError.generic("Did not recreate \(oldContainerId): \(help)")
        }
        var config = newConfig
        do {
            config.platform = try await checkedRecreatePlatform(for: newConfig)
        } catch {
            throw OrchardError.generic("Did not recreate \(oldContainerId): \(error.localizedDescription)")
        }
        do {
            try await backend.deleteContainer(id: oldContainerId, force: true)
        } catch {
            throw OrchardError.generic("Failed to recreate container: \(error.localizedDescription)")
        }
        do {
            try await createAndStartContainer(config: config)
        } catch {
            guard let originalConfig else {
                throw OrchardError.generic("Failed to recreate container: \(error.localizedDescription)")
            }
            // The runtime also checks at start, after the create has stored the container, so a
            // failed attempt can leave one under the same id that would block the restore.
            if !config.name.isEmpty {
                try? await backend.deleteContainer(id: config.name, force: true)
            }
            do {
                try await createAndStartContainer(config: originalConfig)
            } catch let restoreError {
                throw OrchardError.generic(
                    "Failed to recreate container: \(error.localizedDescription)\n\n"
                        + "Putting \(oldContainerId) back as it was failed too: \(restoreError.localizedDescription)"
                )
            }
            throw OrchardError.generic(
                "\(error.localizedDescription)\n\n\(oldContainerId) was put back as it was."
            )
        }
    }

    // Recovery recreates an auto-removed container from its snapshot. It preserves every
    // field the create path (ContainerRunConfig → ContainerCreateSpec → createContainer)
    // supports: env, ports, mounts (with their kind and options), working directory, network,
    // DNS, platform, network aliases.
    // Labels, resources (cpus/memory), and hostname are NOT preserved - no field exists for
    // them anywhere in the create path (a normal `run` drops them too); adding them means
    // extending the spec and the XPC create call. Command override is intentionally not
    // reconstructed: the snapshot stores the fully-resolved argv (image entrypoint already
    // applied), so re-feeding it as an override would double-apply the entrypoint.
    private func recoverContainer(_ id: String) async -> Bool {
        guard let snapshot = containerSnapshots[id] else {
            Log.containers.debug("No snapshot available for container \(id)")
            return false
        }

        Log.containers.debug("Attempting to recover container \(id) from snapshot...")

        let config = snapshot.configuration

        var envVars: [ContainerRunConfig.EnvironmentVariable] = []
        for env in config.initProcess.environment {
            let parts = env.split(separator: "=", maxSplits: 1)
            if parts.count == 2 {
                envVars.append(.init(key: String(parts[0]), value: String(parts[1])))
            }
        }

        // Each mount as it was: a volume stays a volume, tmpfs stays tmpfs (#160).
        let volumeMappings = config.mounts.map(ContainerRunConfig.VolumeMapping.init(mount:))

        let runConfig = ContainerRunConfig(
            name: id,
            image: config.image.reference,
            detached: true,
            environmentVariables: envVars,
            portMappings: config.publishedPortRows,
            volumeMappings: volumeMappings,
            workingDirectory: config.initProcess.workingDirectory,
            dnsDomain: config.dns.domain ?? "",
            // The configured network, not the live attachment, which a stopped container lacks.
            network: config.networkName ?? "",
            // Recovery recreates the container; without these it would strip
            // every label (sandbox markers included).
            labels: config.labels,
            cpus: config.resources.cpus,
            // Exact bytes, not a GB round-trip: recovery must never resize a container.
            memoryBytes: UInt64(clamping: config.resources.memoryInBytes),
            // An amd64 container comes back as amd64, not as the host's variant of its image.
            platform: config.platform.description,
            networkAliases: config.primaryNetworkAliasRows
        )

        let started = await runContainer(config: runConfig)
        if started {
            Log.containers.debug("Container \(id) recovered successfully")
            return true
        } else {
            Log.containers.error("Container recovery failed")
            return false
        }
    }

    @discardableResult
    func runContainer(config: ContainerRunConfig) async -> Bool {
        do {
            try await createAndStartContainer(config: config)
            return true
        } catch {
            self.alertCenter.error("Failed to run container: \(error.localizedDescription)")
            return false
        }
    }

    /// Creates and starts `config`, throwing what went wrong rather than alerting. For a sheet,
    /// which has to show the error itself: the app's alert can't appear over a sheet.
    func createAndStartContainer(config: ContainerRunConfig) async throws {
        let id = config.name.isEmpty ? UUID().uuidString.lowercased().prefix(12).description : config.name

        var envStrings: [String] = []
        for envVar in config.environmentVariables where !envVar.key.isEmpty {
            envStrings.append("\(envVar.key)=\(envVar.value)")
        }

        var volumes: [ContainerCreateSpec.Volume] = []
        for vol in config.volumeMappings where vol.isComplete {
            volumes.append(.init(
                hostPath: vol.hostPath, containerPath: vol.containerPath, readonly: vol.readonly,
                kind: vol.kind, otherOptions: vol.otherOptions, caching: vol.caching
            ))
        }

        var ports: [ContainerCreateSpec.Port] = []
        for pm in config.portMappings {
            if let hp = UInt16(pm.hostPort), let cp = UInt16(pm.containerPort) {
                ports.append(.init(
                    hostPort: hp, containerPort: cp, transportProtocol: pm.transportProtocol, hostAddress: pm.hostAddress
                ))
            }
        }

        var commandArgs: [String] = []
        if !config.commandOverride.isEmpty {
            // Quote-aware split so `sh -c "echo hi"` stays three arguments (#42).
            commandArgs = splitCommandLine(config.commandOverride)
        }

        let spec = ContainerCreateSpec(
            id: id,
            imageRef: config.image,
            environment: envStrings,
            workingDirectory: config.workingDirectory,
            commandOverride: commandArgs,
            volumes: volumes,
            publishedPorts: ports,
            dnsDomain: config.dnsDomain,
            networkName: config.network,
            autoRemove: config.removeAfterStop,
            // Clamped here so no caller can trap the backend's UInt64 math with a
            // negative or zero allocation. Upper bounds are deliberately not
            // enforced: the runtime accepts overcommitted VMs.
            cpus: max(1, config.cpus),
            memoryBytes: max(1_048_576, config.memoryBytes),
            labels: config.effectiveLabels,
            platform: config.platform.isEmpty ? nil : config.platform,
            networkAliases: config.effectiveNetworkAliases
        )
        try await backend.createContainer(spec)

        recoveryFailedContainerIDs.remove(id)
        Task { await self.loadContainers() }
    }

    func deleteMounts(_ mounts: [ContainerMount]) async {
        var deletedCount = 0
        var failedCount = 0
        /// Why each container failed, so the alert can say what to do about it rather than
        /// only how many failed.
        var refusals: [String] = []
        
        var mountsToRemoveByContainer: [String: Set<String>] = [:]
        for mount in mounts {
            for containerId in mount.containerIds {
                let key = "\(mount.mount.source)|\(mount.mount.destination)"
                mountsToRemoveByContainer[containerId, default: []].insert(key)
            }
        }
        
        for (containerId, keysToRemove) in mountsToRemoveByContainer {
            let shouldProceed = lockQueue.sync(flags: .barrier) {
                if containerOperationLocks.contains(containerId) { return false }
                containerOperationLocks.insert(containerId)
                return true
            }
            
            defer {
                if shouldProceed {
                    _ = lockQueue.sync(flags: .barrier) { containerOperationLocks.remove(containerId) }
                }
            }
            
            guard shouldProceed else {
                failedCount += 1
                continue
            }
            
            guard let container = containers.first(where: { $0.configuration.id == containerId }) else {
                failedCount += 1
                continue
            }
            
            let oldConfig = container.configuration
            let updatedMounts = oldConfig.mounts.filter { m in
                let key = "\(m.source)|\(m.destination)"
                return !keysToRemove.contains(key)
            }
            
            var envVars: [ContainerRunConfig.EnvironmentVariable] = []
            for env in oldConfig.initProcess.environment {
                let parts = env.split(separator: "=", maxSplits: 1)
                if parts.count == 2 {
                    envVars.append(.init(key: String(parts[0]), value: String(parts[1])))
                }
            }
            
            let volumeMappings = { (mounts: [Mount]) in
                mounts.map(ContainerRunConfig.VolumeMapping.init(mount:))
            }

            let originalConfig = ContainerRunConfig(
                name: oldConfig.id,
                image: oldConfig.image.reference,
                detached: true,
                removeAfterStop: false,
                environmentVariables: envVars,
                portMappings: oldConfig.publishedPortRows,
                volumeMappings: volumeMappings(oldConfig.mounts),
                workingDirectory: oldConfig.initProcess.workingDirectory,
                commandOverride: oldConfig.initProcess.arguments.joined(separator: " "),
                dnsDomain: oldConfig.dns.domain ?? "",
                // The configured network, not the live attachment, which a stopped container lacks.
                network: oldConfig.networkName ?? "",
                // The mount-removal recreate must carry labels through too.
                labels: oldConfig.labels,
                platform: oldConfig.platform.description,
                networkAliases: oldConfig.primaryNetworkAliasRows
            )
            var runConfig = originalConfig
            runConfig.volumeMappings = volumeMappings(updatedMounts)

            // The same recreate as Edit: the platform is checked before the delete, and a
            // configuration the runtime refuses after it puts the container back with its mount.
            do {
                try await recreateContainer(
                    oldContainerId: containerId, newConfig: runConfig, originalConfig: originalConfig
                )
                deletedCount += 1
            } catch {
                Log.containers.error("Not recreating \(containerId) without the mount: \(error.localizedDescription)")
                refusals.append("\(containerId): \(error.localizedDescription)")
                failedCount += 1
            }
        }
        await loadContainers(showLoading: false)
        if failedCount > 0 {
            let reasons = refusals.isEmpty ? "" : "\n" + refusals.joined(separator: "\n")
            alertCenter.error("Failed to remove mount(s) from \(failedCount) container(s)\(reasons)")
        }
    }

}
