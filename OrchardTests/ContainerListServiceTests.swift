import Testing
import Foundation
@testable import Orchard

// ContainerListService lifecycle, recovery, and retry logic. Focus is the branches
// beyond the two start cases in ContainerServiceTests: the stop/force-stop/remove failure
// handling and the auto-removal recovery + retry loop (the riskiest logic in the service).
//
// These construct ContainerListService directly (no facade) with `pollInterval: 0` so
// the fire-and-forget `refreshUntilContainer…` poll loops finish in microseconds instead
// of the 0.5s×10 production cadence — no real sleeps, and no ~5s task leaking past the test.
// Success paths await quiescence on the loading flag; the backend poll count distinguishes
// terminal-on-first-poll (1) from the timeout fallback (maxRefreshAttempts).
//
// Alert copy is not asserted (localized/brittle — same stance as ImageServiceTests);
// branches are distinguished structurally (loading flag, recoveryFailed set, poll/attempt
// counts, recorded specs).

/// A directly-constructed ContainerListService with its own AlertCenter and no poll delay.
@MainActor
private func makeListService(_ backend: MockContainerBackend = MockContainerBackend())
    -> (service: ContainerListService, alert: AlertCenter) {
    let alert = AlertCenter()
    let service = ContainerListService(backend: backend, alertCenter: alert, pollInterval: 0)
    return (service, alert)
}

/// Yield until `condition` holds or a bounded number of hops elapses. With `pollInterval = 0`
/// the spawned refresh loops complete in a handful of yields; the cap guards against a hang.
@MainActor
private func awaitQuiescence(_ condition: () -> Bool) async {
    for _ in 0..<10_000 {
        if condition() { return }
        await Task.yield()
    }
}

// MARK: - stop / force-stop failure

@MainActor
@Test("stopContainer: a failure alerts and clears the loading state")
func stopContainerFailureAlerts() async {
    let backend = MockContainerBackend()
    backend.stopContainerError = NotConfigured()
    let (service, alert) = makeListService(backend)

    await service.stopContainer("web")

    #expect(alert.current != nil)
    #expect(service.loadingContainers.contains("web") == false)
}

@MainActor
@Test("forceStopContainer: a failure alerts and clears the loading state")
func forceStopContainerFailureAlerts() async {
    let backend = MockContainerBackend()
    backend.killContainerError = NotConfigured()
    let (service, alert) = makeListService(backend)

    await service.forceStopContainer("web")

    #expect(alert.current != nil)
    #expect(service.loadingContainers.contains("web") == false)
}

// MARK: - remove

@MainActor
@Test("removeContainer: success drops the container locally and clears loading")
func removeContainerSuccess() async throws {
    let backend = MockContainerBackend()
    let (service, alert) = makeListService(backend)
    service.containers = [
        try makeContainer(id: "gone", status: "stopped"),
        try makeContainer(id: "keep", status: "running"),
    ]

    await service.removeContainer("gone")

    #expect(backend.deletedContainers.contains { $0.id == "gone" && $0.force == false })
    #expect(service.containers.map(\.configuration.id) == ["keep"])
    #expect(service.loadingContainers.contains("gone") == false)
    #expect(alert.current == nil)
}

@MainActor
@Test("removeContainer: a failure alerts and clears loading")
func removeContainerFailureAlerts() async {
    let backend = MockContainerBackend()
    backend.deleteContainerError = NotConfigured()
    let (service, alert) = makeListService(backend)

    await service.removeContainer("stuck")

    #expect(alert.current != nil)
    #expect(service.loadingContainers.contains("stuck") == false)
}

@MainActor
@Test("removeContainers: removes every id in turn")
func removeContainersRemovesAll() async throws {
    let backend = MockContainerBackend()
    let (service, _) = makeListService(backend)
    service.containers = [
        try makeContainer(id: "a", status: "stopped"),
        try makeContainer(id: "b", status: "stopped"),
    ]

    await service.removeContainers(["a", "b"])

    #expect(backend.deletedContainers.map(\.id).sorted() == ["a", "b"])
    #expect(service.containers.isEmpty)
}

// MARK: - cluster nodes

@MainActor
@Test("startContainer: a stopped k8s node is refused with an alert, never started")
func startContainerRefusesClusterNode() async throws {
    let backend = MockContainerBackend()
    let (service, alert) = makeListService(backend)
    service.containers = [try makeContainer(id: "k8s-dev", status: "stopped", labels: ["com.apple.container.plugin": "k8s"])]

    await service.startContainer("k8s-dev", maxRetries: 1, retryDelay: 0)

    #expect(backend.bootstrapAndStartCount == 0)
    #expect(alert.current?.message.contains("Recreate") == true)
}

@MainActor
@Test("Stop, force stop and remove refuse a cluster node, on either label, and say to use the cluster")
func lifecycleRefusesClusterNode() async throws {
    let backend = MockContainerBackend()
    let (service, alert) = makeListService(backend)
    service.containers = [
        try makeContainer(id: "cluster-dev", status: "running",
                          labels: ["com.apple.container.plugin": "cluster", "com.apple.container.resource.role": "control-plane"]),
        try makeContainer(id: "k8s-dev", status: "stopped", labels: ["com.apple.container.plugin": "k8s"]),
    ]

    await service.stopContainer("cluster-dev")
    #expect(alert.current?.message.contains("Clusters") == true)
    await alert.dismiss().value
    await service.forceStopContainer("cluster-dev")
    #expect(alert.current?.message.contains("Clusters") == true)
    await alert.dismiss().value
    await service.removeContainer("k8s-dev")
    #expect(alert.current?.message.contains("Clusters") == true)

    #expect(backend.stoppedContainers.isEmpty)
    #expect(backend.killedContainers.isEmpty)
    #expect(backend.deletedContainers.isEmpty)
    #expect(service.loadingContainers.isEmpty)
    #expect(service.containers.count == 2)
}

@MainActor
@Test("Stop and force stop still act on an ordinary container")
func lifecycleActsOnOrdinaryContainer() async throws {
    let backend = MockContainerBackend()
    let (service, _) = makeListService(backend)
    service.containers = [try makeContainer(id: "web", status: "running")]

    await service.stopContainer("web")
    await service.forceStopContainer("web")

    #expect(backend.stoppedContainers == ["web"])
    #expect(backend.killedContainers == ["web"])
}

@MainActor
@Test("removeContainers: a bulk remove skips cluster nodes without an alert")
func removeContainersSkipsClusterNodes() async throws {
    let backend = MockContainerBackend()
    let (service, alert) = makeListService(backend)
    service.containers = [
        try makeContainer(id: "old", status: "stopped"),
        try makeContainer(id: "cluster-dev-worker-1", status: "stopped",
                          labels: ["com.apple.container.plugin": "cluster", "com.apple.container.resource.role": "worker"]),
    ]

    await service.removeContainers(["old", "cluster-dev-worker-1"])

    #expect(backend.deletedContainers.map(\.id) == ["old"])
    #expect(alert.current == nil)
}

@Test("Bulk actions leave cluster nodes out, under either label, and only nodes get the help text")
func bulkFilterExcludesClusterNodes() throws {
    let containers = [
        try makeContainer(id: "web", status: "running"),
        try makeContainer(id: "cluster-dev", status: "running",
                          labels: ["com.apple.container.plugin": "cluster", "com.apple.container.resource.role": "control-plane"]),
        try makeContainer(id: "cluster-dev-worker-1", status: "running",
                          labels: ["com.apple.container.plugin": "cluster", "com.apple.container.resource.role": "worker"]),
        try makeContainer(id: "k8s-dev", status: "stopped", labels: ["com.apple.container.plugin": "k8s"]),
        try makeContainer(id: "buildkit", status: "running", labels: ["com.apple.container.plugin": "builder"]),
    ]

    #expect(containers.excludingClusterNodes.map(\.configuration.id) == ["web", "buildkit"])
    #expect(containers[0].clusterNodeActionHelp == nil)
    #expect(containers[4].clusterNodeActionHelp == nil)
    #expect(containers[2].clusterNodeActionHelp?.contains("cluster-dev from Clusters") == true)
    #expect(containers[3].clusterNodeActionHelp?.contains("k8s-dev") == true)
}

// MARK: - start error classification

@MainActor
@Test("startContainer: a generic error alerts once and does not retry")
func startContainerGenericErrorAlerts() async {
    let backend = MockContainerBackend()
    backend.bootstrapAndStartHandler = { _ in throw makeError("disk is on fire") }
    let (service, alert) = makeListService(backend)

    await service.startContainer("web", maxRetries: 3, retryDelay: 0)

    #expect(backend.bootstrapAndStartCount == 1)   // generic → no retry
    #expect(alert.current != nil)
    // A generic failure is NOT the auto-removal path — it must not set the recovery flag.
    #expect(service.recoveryFailedContainerIDs.contains("web") == false)
    #expect(service.loadingContainers.contains("web") == false)
}

@MainActor
@Test("startContainer: a transition error retries then succeeds")
func startContainerTransitionThenSucceeds() async throws {
    let backend = MockContainerBackend()
    backend.containers = [try makeContainer(id: "web", status: "running")]   // the eventual started state
    backend.bootstrapAndStartHandler = { attempt in
        if attempt == 1 { throw makeError("expected to be in created state / invalidState") }
        // attempt 2 succeeds
    }
    let (service, _) = makeListService(backend)

    await service.startContainer("web", maxRetries: 3, retryDelay: 0)
    await awaitQuiescence { !service.loadingContainers.contains("web") }

    #expect(backend.bootstrapAndStartCount == 2)   // retried once, then started
    #expect(service.recoveryFailedContainerIDs.contains("web") == false)
}

// MARK: - auto-removal recovery

@MainActor
@Test("startContainer: 'not found' with no snapshot marks recovery failed and alerts")
func startContainerNotFoundNoSnapshotFailsRecovery() async {
    let backend = MockContainerBackend()
    backend.bootstrapAndStartHandler = { _ in throw makeError("container not found") }
    let (service, alert) = makeListService(backend)   // no prior loadContainers → no snapshot

    await service.startContainer("web", maxRetries: 3, retryDelay: 0)

    #expect(backend.bootstrapAndStartCount == 1)   // recovery fails → no retry
    #expect(service.recoveryFailedContainerIDs.contains("web"))   // structural marker of this branch
    #expect(alert.current != nil)
    #expect(service.loadingContainers.contains("web") == false)
}

@MainActor
@Test("startContainer: 'not found' with a snapshot recreates the container from the snapshot")
func startContainerNotFoundRecreatesFromSnapshot() async throws {
    let backend = MockContainerBackend()
    backend.containers = [try makeContainer(id: "web", status: "running")]
    let (service, _) = makeListService(backend)
    await service.loadContainers()   // seed the recovery snapshot

    // The container was auto-removed on the first (and only) start attempt.
    backend.bootstrapAndStartHandler = { _ in throw makeError("container not found") }

    await service.startContainer("web", maxRetries: 3, retryDelay: 0)
    await awaitQuiescence { !service.loadingContainers.contains("web") }

    // Recovery recreates the container from the snapshot (createContainer also starts it)
    // and does NOT re-run bootstrapAndStart — so exactly one bootstrap attempt occurred
    // (the initial failure), and the branch isn't marked recovery-failed. Labels, resources,
    // and hostname aren't preserved (no field in the create path); see recoverContainer.
    #expect(backend.createdSpecs.contains { $0.id == "web" })
    // The platform is carried, so an amd64 container is not recovered as the host's (#147).
    #expect(backend.createdSpecs.first { $0.id == "web" }?.platform == "linux/arm64")
    #expect(backend.bootstrapAndStartCount == 1)   // no second start on the recovered container
    #expect(service.recoveryFailedContainerIDs.contains("web") == false)
}

@MainActor
@Test("startContainer: recovery recreates a named volume and a tmpfs mount as they were (#160)")
func startContainerRecoveryKeepsMountKinds() async throws {
    let backend = MockContainerBackend()
    let mounts = """
    [{ "type": { "volume": { "name": "pgdata", "format": "ext4" } },
       "source": "/volumes/pgdata/volume.img", "options": [], "destination": "/data" },
     { "type": { "tmpfs": {} }, "source": "tmpfs", "options": [], "destination": "/cache" }]
    """
    backend.containers = [try makeContainer(id: "pg", status: "running", mountsJSON: mounts)]
    let (service, _) = makeListService(backend)
    await service.loadContainers()   // seed the recovery snapshot

    backend.bootstrapAndStartHandler = { _ in throw makeError("container not found") }

    await service.startContainer("pg", maxRetries: 3, retryDelay: 0)
    await awaitQuiescence { !service.loadingContainers.contains("pg") }

    let spec = try #require(backend.createdSpecs.first { $0.id == "pg" })
    #expect(spec.volumes.map(\.kind) == [.volume(name: "pgdata"), .tmpfs])
    #expect(spec.volumes.map(\.containerPath) == ["/data", "/cache"])
}

// MARK: - refresh poll loops (driven through the public stop/start wiring)

@MainActor
@Test("stopContainer: the spawned poll loop clears loading on the first poll once stopped")
func stopRefreshClearsWhenStopped() async throws {
    let backend = MockContainerBackend()
    backend.containers = [try makeContainer(id: "web", status: "stopped")]   // found, not running
    let (service, _) = makeListService(backend)

    await service.stopContainer("web")
    await awaitQuiescence { !service.loadingContainers.contains("web") }

    #expect(service.loadingContainers.contains("web") == false)
    #expect(backend.listContainersCount == 1)   // terminal detected on the first poll, not via timeout
}

@MainActor
@Test("stopContainer: the spawned poll loop clears loading on the first poll once gone")
func stopRefreshClearsWhenAbsent() async {
    let backend = MockContainerBackend()   // container not in the list → treated as stopped
    let (service, _) = makeListService(backend)

    await service.stopContainer("web")
    await awaitQuiescence { !service.loadingContainers.contains("web") }

    #expect(service.loadingContainers.contains("web") == false)
    #expect(backend.listContainersCount == 1)
}

@MainActor
@Test("startContainer: the spawned poll loop clears loading on the first poll once running")
func startRefreshClearsWhenRunning() async throws {
    let backend = MockContainerBackend()
    backend.containers = [try makeContainer(id: "web", status: "running")]   // starts running
    let (service, _) = makeListService(backend)

    await service.startContainer("web", maxRetries: 1, retryDelay: 0)
    await awaitQuiescence { !service.loadingContainers.contains("web") }

    #expect(service.loadingContainers.contains("web") == false)
    #expect(backend.listContainersCount == 1)   // running detected on the first poll
}

@MainActor
@Test("stopContainer: the poll loop times out after maxRefreshAttempts polls and still clears loading")
func stopRefreshTimesOut() async throws {
    let backend = MockContainerBackend()
    backend.containers = [try makeContainer(id: "web", status: "running")]   // never reports stopped
    let (service, _) = makeListService(backend)

    await service.stopContainer("web")
    await awaitQuiescence { !service.loadingContainers.contains("web") }

    // The timeout fallback (not the terminal return) clears loading after exhausting the polls.
    #expect(service.loadingContainers.contains("web") == false)
    #expect(backend.listContainersCount == service.maxRefreshAttempts)
}

// MARK: - loadContainers ordering

@MainActor
@Test("loadContainers: a slow call started earlier does not clobber a newer result")
func loadContainersDiscardsStaleResult() async throws {
    let backend = MockContainerBackend()
    backend.containers = [try makeContainer(id: "old", status: "running")]
    let (service, _) = makeListService(backend)

    let firstEntered = TestGate()
    let releaseFirst = TestGate()
    backend.listContainersHandler = { [weak backend] in
        guard let backend, backend.listContainersCount == 1 else { return }
        firstEntered.open()
        await releaseFirst.wait()
    }

    // The first load captures the "old" snapshot, then blocks inside the backend - as if
    // its XPC round-trip were simply slow.
    let first = Task { @MainActor in await service.loadContainers() }
    await firstEntered.wait()

    // A second, newer load starts and finishes while the first is still in flight, against
    // different data - e.g. a container a compose `up` just created.
    backend.containers = [try makeContainer(id: "new", status: "running")]
    await service.loadContainers()
    #expect(service.containers.map(\.configuration.id) == ["new"])

    // Letting the stale first call finish must not overwrite the fresher result with the
    // list it captured before the newer container existed.
    releaseFirst.open()
    _ = await first.value
    #expect(service.containers.map(\.configuration.id) == ["new"])
}

@MainActor
@Test("loadContainers: a result still lands while a newer call is in flight")
func loadContainersAppliesWhileNewerInFlight() async throws {
    let backend = MockContainerBackend()
    backend.containers = [try makeContainer(id: "first", status: "running")]
    let (service, _) = makeListService(backend)

    let firstEntered = TestGate()
    let releaseFirst = TestGate()
    let secondEntered = TestGate()
    let releaseSecond = TestGate()
    backend.listContainersHandler = { [weak backend] in
        guard let backend else { return }
        switch backend.listContainersCount {
        case 1:
            firstEntered.open()
            await releaseFirst.wait()
        case 2:
            secondEntered.open()
            await releaseSecond.wait()
        default:
            return
        }
    }

    // Two loads in flight at once, the second started before the first returns.
    let first = Task { @MainActor in await service.loadContainers() }
    await firstEntered.wait()
    backend.containers = [try makeContainer(id: "second", status: "running")]
    let second = Task { @MainActor in await service.loadContainers() }
    await secondEntered.wait()

    // The first finishes while the second is still running. Nothing newer has landed, so its
    // result is applied rather than dropped for having been overtaken.
    releaseFirst.open()
    _ = await first.value
    #expect(service.containers.map(\.configuration.id) == ["first"])

    releaseSecond.open()
    _ = await second.value
    #expect(service.containers.map(\.configuration.id) == ["second"])
}

@MainActor
@Test("loadContainers: a listing in flight across a remove does not bring the container back")
func loadContainersDoesNotRestoreRemoved() async throws {
    let backend = MockContainerBackend()
    backend.containers = [try makeContainer(id: "web", status: "stopped")]
    let (service, _) = makeListService(backend)
    await service.loadContainers()
    #expect(service.containers.map(\.configuration.id) == ["web"])

    let secondEntered = TestGate()
    let releaseSecond = TestGate()
    backend.listContainersHandler = { [weak backend] in
        guard let backend, backend.listContainersCount == 2 else { return }
        secondEntered.open()
        await releaseSecond.wait()
    }

    // A load captures the list with "web" still in it, then stalls.
    let stale = Task { @MainActor in await service.loadContainers() }
    await secondEntered.wait()

    // The container is removed while that load is in flight.
    backend.containers = []
    await service.removeContainer("web")
    #expect(service.containers.isEmpty)

    // The stale listing lands last, but must not restore the removed container.
    releaseSecond.open()
    _ = await stale.value
    #expect(service.containers.isEmpty)

    // A load started after the remove still applies.
    backend.containers = [try makeContainer(id: "db", status: "running")]
    await service.loadContainers()
    #expect(service.containers.map(\.configuration.id) == ["db"])
}

@MainActor
@Test("loadContainers: a refresh discarded because of a remove still clears the spinner")
func loadContainersDiscardedByRemoveClearsLoading() async throws {
    let backend = MockContainerBackend()
    backend.containers = [try makeContainer(id: "web", status: "stopped")]
    let (service, _) = makeListService(backend)
    await service.loadContainers()

    let secondEntered = TestGate()
    let releaseSecond = TestGate()
    backend.listContainersHandler = { [weak backend] in
        guard let backend, backend.listContainersCount == 2 else { return }
        secondEntered.open()
        await releaseSecond.wait()
    }

    // A user-initiated refresh turns the spinner on, then stalls.
    let refresh = Task { @MainActor in await service.loadContainers(showLoading: true) }
    await secondEntered.wait()
    #expect(service.isLoading)

    backend.containers = []
    await service.removeContainer("web")

    // The refresh is discarded as older than the remove, but must not leave the spinner on.
    releaseSecond.open()
    _ = await refresh.value
    #expect(service.containers.isEmpty)
    #expect(!service.isLoading)
}

@MainActor
@Test("loadContainers: an older refresh finishing does not stop a newer refresh's spinner")
func loadContainersSpinnerFollowsNewestRefresh() async throws {
    let backend = MockContainerBackend()
    backend.containers = [try makeContainer(id: "web", status: "stopped")]
    let (service, _) = makeListService(backend)
    await service.loadContainers()

    let secondEntered = TestGate()
    let releaseSecond = TestGate()
    let thirdEntered = TestGate()
    let releaseThird = TestGate()
    backend.listContainersHandler = { [weak backend] in
        guard let backend else { return }
        switch backend.listContainersCount {
        case 2:
            secondEntered.open()
            await releaseSecond.wait()
        case 3:
            thirdEntered.open()
            await releaseThird.wait()
        default:
            return
        }
    }

    // A refresh stalls, the container is removed, and a second refresh starts and stalls.
    let older = Task { @MainActor in await service.loadContainers(showLoading: true) }
    await secondEntered.wait()
    backend.containers = []
    await service.removeContainer("web")
    let newer = Task { @MainActor in await service.loadContainers(showLoading: true) }
    await thirdEntered.wait()

    // The older refresh is discarded, but the newer one is still running.
    releaseSecond.open()
    _ = await older.value
    #expect(service.isLoading)

    releaseThird.open()
    _ = await newer.value
    #expect(!service.isLoading)
}

// MARK: - recreate

@MainActor
@Test("recreateContainer: success force-deletes the old container and runs the new config")
func recreateContainerSuccess() async throws {
    let backend = MockContainerBackend()
    backend.imagePlatformsResult = ["linux/arm64"]
    let (service, alert) = makeListService(backend)

    try await service.recreateContainer(
        oldContainerId: "old", newConfig: ContainerRunConfig(name: "new", image: "nginx")
    )

    #expect(backend.deletedContainers.contains { $0.id == "old" && $0.force == true })
    #expect(backend.createdSpecs.contains { $0.id == "new" })
    #expect(alert.current == nil)
}

@MainActor
@Test("recreateContainer: a delete failure throws and does not recreate")
func recreateContainerFailureThrows() async {
    let backend = MockContainerBackend()
    backend.imagePlatformsResult = ["linux/arm64"]
    backend.deleteContainerError = NotConfigured()
    let (service, _) = makeListService(backend)

    await #expect(throws: (any Error).self) {
        try await service.recreateContainer(
            oldContainerId: "old", newConfig: ContainerRunConfig(name: "new", image: "nginx")
        )
    }
    #expect(backend.createdSpecs.isEmpty)   // never reached the create
}

@MainActor
@Test("recreateContainer: a configuration refused after the delete puts the original back and still throws")
func recreateContainerRestoresOriginal() async {
    let backend = MockContainerBackend()
    backend.imagePlatformsResult = ["linux/arm64"]
    // The runtime refuses the new alias, as it does one another container already has.
    backend.createContainerHandler = { spec in
        if spec.networkAliases.contains("api.test") { throw NotConfigured() }
    }
    let (service, _) = makeListService(backend)
    var original = ContainerRunConfig(name: "web", image: "nginx")
    original.platform = "linux/arm64"
    var edited = original
    edited.networkAliases = [.init(name: "api.test")]

    await #expect(throws: (any Error).self) {
        try await service.recreateContainer(oldContainerId: "web", newConfig: edited, originalConfig: original)
    }
    // The old container, then whatever the refused attempt left, before the original goes back.
    #expect(backend.deletedContainers.map(\.id) == ["web", "web"])
    #expect(backend.createdSpecs.count == 1)
    #expect(backend.createdSpecs.first?.networkAliases == [])
}

@MainActor
@Test("recreateContainer: a platform the image no longer offers is refused before the delete")
func recreateContainerRefusesMissingPlatform() async {
    let backend = MockContainerBackend()
    backend.imagePlatformsResult = ["linux/arm64"]
    let (service, _) = makeListService(backend)
    var config = ContainerRunConfig(name: "web", image: "nginx")
    config.platform = "linux/amd64"

    await #expect(throws: (any Error).self) {
        try await service.recreateContainer(oldContainerId: "web", newConfig: config)
    }

    #expect(backend.deletedContainers.isEmpty)   // the old container is kept
    #expect(backend.createdSpecs.isEmpty)
}

@MainActor
@Test("recreateContainer: platforms that cannot be read keep the old container")
func recreateContainerKeepsWhenPlatformsUnreadable() async {
    let backend = MockContainerBackend()   // imagePlatforms throws
    let (service, _) = makeListService(backend)
    var config = ContainerRunConfig(name: "web", image: "nginx")
    config.platform = "linux/arm64"

    await #expect(throws: (any Error).self) {
        try await service.recreateContainer(oldContainerId: "web", newConfig: config)
    }

    #expect(backend.deletedContainers.isEmpty)
    #expect(backend.createdSpecs.isEmpty)
}

@MainActor
@Test("recreateContainer: Automatic is pinned to the platform checked before the delete")
func recreateContainerPinsCheckedPlatform() async throws {
    let backend = MockContainerBackend()
    // One platform, not the host's. arm/v7 rather than amd64, so the Rosetta check does not
    // make this depend on what the machine running the tests has installed.
    backend.imagePlatformsResult = ["linux/arm/v7"]
    let (service, _) = makeListService(backend)

    try await service.recreateContainer(
        oldContainerId: "web", newConfig: ContainerRunConfig(name: "web", image: "nginx")
    )

    // Sent explicitly, so the create cannot resolve Automatic again and land on the host's.
    #expect(backend.createdSpecs.first?.platform == "linux/arm/v7")
}

// MARK: - exportContainer

@MainActor
@Test("exportContainer: success passes id and destination through and reports true")
func exportContainerSuccess() async {
    let backend = MockContainerBackend()
    let (service, alert) = makeListService(backend)
    let destination = URL(fileURLWithPath: "/tmp/web.tar")

    let ok = await service.exportContainer("web", to: destination)

    #expect(ok)
    #expect(backend.exportedContainers.map(\.id) == ["web"])
    #expect(backend.exportedContainers.first?.destination == destination)
    #expect(service.exportingContainers.isEmpty)
    #expect(alert.current == nil)
}

@MainActor
@Test("exportContainer: failure alerts, reports false, and clears the in-flight flag")
func exportContainerFailure() async {
    let backend = MockContainerBackend()
    backend.exportContainerError = NotConfigured()
    let (service, alert) = makeListService(backend)

    let ok = await service.exportContainer("web", to: URL(fileURLWithPath: "/tmp/web.tar"))

    #expect(!ok)
    #expect(backend.exportedContainers.isEmpty)
    #expect(service.exportingContainers.isEmpty)
    #expect(alert.current != nil)
}

// MARK: - commitContainer

@MainActor
@Test("commitContainer: success passes id and reference through, refreshes images and returns the stored reference")
func commitContainerSuccess() async {
    let backend = MockContainerBackend()
    let (service, alert) = makeListService(backend)
    var imageReloads = 0
    service.reloadImages = { @MainActor in imageReloads += 1 }

    let stored = await service.commitContainer("web", to: "web:latest")

    #expect(stored == "docker.io/library/web:latest")
    #expect(backend.committedContainers.map(\.id) == ["web"])
    #expect(backend.committedContainers.first?.reference == "web:latest")
    #expect(imageReloads == 1)
    #expect(service.committingContainers.isEmpty)
    #expect(service.lastCommits["web"] == ContainerCommitOutcome(requested: "web:latest", stored: "docker.io/library/web:latest"))
    #expect(alert.current == nil)
}

@MainActor
@Test("commitContainer: failure alerts, returns nil, leaves images alone and clears the in-flight state")
func commitContainerFailure() async {
    let backend = MockContainerBackend()
    backend.commitContainerError = NotConfigured()
    let (service, alert) = makeListService(backend)
    var imageReloads = 0
    service.reloadImages = { @MainActor in imageReloads += 1 }

    let stored = await service.commitContainer("web", to: "web:latest")

    #expect(stored == nil)
    #expect(service.lastCommits["web"] == nil)
    #expect(imageReloads == 0)
    #expect(service.committingContainers.isEmpty)
    #expect(alert.current != nil)
}

@MainActor
@Test("commitContainer: the phase is tracked while in flight, and a second commit of the same id is refused")
func commitContainerTracksPhaseAndRejectsDuplicate() async {
    let backend = MockContainerBackend()
    let (service, _) = makeListService(backend)
    let commitEntered = TestGate()
    let releaseCommit = TestGate()
    backend.commitHandler = {
        commitEntered.open()
        await releaseCommit.wait()
    }

    let first = Task { @MainActor in await service.commitContainer("web", to: "web:v1") }
    await commitEntered.wait()
    await awaitQuiescence { service.committingContainers["web"]?.phase == .loading }
    // A sheet opened now, from any entry point, can show the name being committed.
    #expect(service.committingContainers["web"] == ContainerCommitProgress(reference: "web:v1", phase: .loading))

    let duplicate = await service.commitContainer("web", to: "web:v2")
    #expect(duplicate == nil)
    #expect(service.committingContainers["web"] != nil)

    releaseCommit.open()
    #expect(await first.value == "docker.io/library/web:v1")
    // A phase hop still queued when the commit returned must not bring it back.
    for _ in 0..<10 { await Task.yield() }
    #expect(service.committingContainers.isEmpty)
    #expect(backend.committedContainers.map(\.reference) == ["web:v1"])
    #expect(service.lastCommits["web"]?.stored == "docker.io/library/web:v1")
}

@MainActor
@Test("commitContainer: a new commit clears the last outcome until it lands")
func commitContainerReplacesLastOutcome() async {
    let backend = MockContainerBackend()
    let (service, _) = makeListService(backend)
    await service.commitContainer("web", to: "web:v1")
    #expect(service.lastCommits["web"]?.requested == "web:v1")

    let commitEntered = TestGate()
    let releaseCommit = TestGate()
    backend.commitHandler = {
        commitEntered.open()
        await releaseCommit.wait()
    }
    let second = Task { @MainActor in await service.commitContainer("web", to: "web:v2") }
    await commitEntered.wait()
    #expect(service.lastCommits["web"] == nil)

    releaseCommit.open()
    _ = await second.value
    #expect(service.lastCommits["web"]?.requested == "web:v2")
}

@MainActor
@Test("existingCommitTarget: normalises with the configured registry, not docker.io")
func existingCommitTargetUsesRegistryDomain() async {
    let backend = MockContainerBackend()
    let (service, _) = makeListService(backend)
    let stored = ["docker.io/library/web:latest", "registry.example.com/web:latest", "ghcr.io/me/app:v1"]

    #expect(await service.existingCommitTarget("web", among: stored) == "docker.io/library/web:latest")
    #expect(await service.existingCommitTarget("ghcr.io/me/app:v1", among: stored) == "ghcr.io/me/app:v1")
    #expect(await service.existingCommitTarget("web:v2", among: stored) == nil)

    backend.registryDomain = "registry.example.com"
    #expect(await service.existingCommitTarget("web", among: stored) == "registry.example.com/web:latest")
    #expect(await service.existingCommitTarget("web:latest", among: stored) == "registry.example.com/web:latest")
    #expect(await service.existingCommitTarget("api", among: stored) == nil)
}

// MARK: - cleanContainer

@MainActor
@Test("cleanContainer: success trims the container, refreshes disk usage and clears the flag")
func cleanContainerSuccess() async {
    let backend = MockContainerBackend()
    let (service, alert) = makeListService(backend)
    var diskUsageReloads = 0
    service.reloadDiskUsage = { @MainActor in diskUsageReloads += 1 }

    let ok = await service.cleanContainer("web")

    #expect(ok)
    #expect(backend.cleanedContainers == ["web"])
    #expect(diskUsageReloads == 1)
    #expect(service.cleaningContainers.isEmpty)
    #expect(alert.current == nil)
}

@MainActor
@Test("cleanContainer: failure alerts, reports false, and leaves disk usage alone")
func cleanContainerFailure() async {
    let backend = MockContainerBackend()
    backend.cleanContainerError = NotConfigured()
    let (service, alert) = makeListService(backend)
    var diskUsageReloads = 0
    service.reloadDiskUsage = { @MainActor in diskUsageReloads += 1 }

    let ok = await service.cleanContainer("web")

    #expect(!ok)
    #expect(backend.cleanedContainers.isEmpty)
    #expect(diskUsageReloads == 0)
    #expect(service.cleaningContainers.isEmpty)
    #expect(alert.current != nil)
}

@MainActor
@Test("cleanContainer: a second call for an id already being trimmed is refused")
func cleanContainerRejectsConcurrentDuplicate() async {
    let backend = MockContainerBackend()
    let (service, _) = makeListService(backend)
    let cleanEntered = TestGate()
    let releaseClean = TestGate()
    backend.cleanHandler = {
        cleanEntered.open()
        await releaseClean.wait()
    }

    // First reclaim is held inside the backend, so the id is marked in flight.
    let first = Task { @MainActor in await service.cleanContainer("web") }
    await cleanEntered.wait()
    #expect(service.cleaningContainers.contains("web"))

    // The detail header's reclaim of the same id must not start a second trim, nor clear
    // the in-flight flag out from under the first.
    let duplicate = await service.cleanContainer("web")
    #expect(!duplicate)
    #expect(service.cleaningContainers.contains("web"))

    releaseClean.open()
    _ = await first.value
    #expect(backend.cleanedContainers == ["web"])
    #expect(service.cleaningContainers.isEmpty)
}

@MainActor
@Test("cleanContainers: trims every id it is given, in order")
func cleanContainersMultiple() async {
    let backend = MockContainerBackend()
    let (service, alert) = makeListService(backend)

    await service.cleanContainers(["web", "db"])

    #expect(backend.cleanedContainers == ["web", "db"])
    #expect(service.cleaningContainers.isEmpty)
    #expect(alert.current == nil)
}

@MainActor
@Test("cleanContainer: on 1.8.0+, 'clean already in progress' is reported as a notice rather than an error")
func cleanContainerAlreadyInProgressNotice() async {
    let backend = MockContainerBackend()
    backend.cleanContainerError = NSError(
        domain: "test", code: 1,
        userInfo: [NSLocalizedDescriptionKey: "clean already in progress"]
    )
    let (service, alert) = makeListService(backend)
    service.containerVersion = { "1.8.0" }

    let ok = await service.cleanContainer("web")

    #expect(!ok)
    #expect(alert.current?.title == "Reclaim Already Under Way")
    #expect(alert.current?.message.contains("web") == true)
}

@MainActor
@Test("runContainer: port 1 is accepted as both host and container port")
func runContainerAcceptsPort1() async {
    let backend = MockContainerBackend()
    let (service, _) = makeListService(backend)
    var config = ContainerRunConfig(name: "port1", image: "alpine:latest")
    config.portMappings = [.init(hostPort: "1", containerPort: "1", transportProtocol: "tcp")]

    let ok = await service.runContainer(config: config)

    #expect(ok)
    let port = backend.createdSpecs.first?.publishedPorts.first
    #expect(port?.hostPort == 1)
    #expect(port?.containerPort == 1)
}

@MainActor
@Test("infraImagesReplacedByCommit: forwards replaced infra image names from backend")
func infraImagesReplacedByCommitForwardsResult() async {
    let backend = MockContainerBackend()
    backend.infraImagesReplacedByHandler = { ref in
        ref == "ghcr.io/apple/containerization/vminit:0.60.1" ? [ref] : []
    }
    let (service, _) = makeListService(backend)

    #expect(await service.infraImagesReplacedByCommit("ghcr.io/apple/containerization/vminit:0.60.1")
        == ["ghcr.io/apple/containerization/vminit:0.60.1"])
    #expect(await service.infraImagesReplacedByCommit("myapp:latest").isEmpty)
}
