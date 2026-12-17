import Foundation
@testable import Orchard

struct NotConfigured: Error {}

/// A one-shot awaitable gate for tests: `wait()` suspends without blocking a thread until
/// `open()` is called. Once open, later `wait()`s return immediately. Replaces the
/// semaphore pattern, whose blocking waits are unsafe in `@MainActor` async tests.
final class TestGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        await withCheckedContinuation { continuation in
            let resumeNow = lock.withLock { () -> Bool in
                if isOpen { return true }
                waiters.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func open() {
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            isOpen = true
            let pending = waiters
            waiters.removeAll()
            return pending
        }
        pending.forEach { $0.resume() }
    }
}

/// An error carrying `message` as its `localizedDescription` - for driving classified
/// error paths (e.g. OrchardError.classifyStartError matches on the message text).
func makeError(_ message: String) -> NSError {
    NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
}

// The mocks are `@unchecked Sendable` and their methods run off the main actor (nonisolated
// async protocol requirements), so fire-and-forget service Tasks can touch their state
// concurrently. All mutable state is therefore guarded by an `NSLock` - config via get/set
// accessors, recorded calls/counters via a locked mutation inside each method with a
// get-only accessor for tests. Recorded arrays append on SUCCESS only (throw first), so a
// failed operation never looks like it happened.

/// Records issued commands and lets tests supply canned CLI output.
final class MockCommandRunner: CommandRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var _defaultResult = ProcessResult(exitCode: 0, stdout: "", stderr: nil)
    private var _runHandler: (@Sendable (String, [String]) async throws -> ProcessResult)?
    private var _calls: [[String]] = []

    var defaultResult: ProcessResult {
        get { lock.withLock { _defaultResult } }
        set { lock.withLock { _defaultResult = newValue } }
    }
    var runHandler: (@Sendable (String, [String]) async throws -> ProcessResult)? {
        get { lock.withLock { _runHandler } }
        set { lock.withLock { _runHandler = newValue } }
    }
    var calls: [[String]] { lock.withLock { _calls } }

    func run(program: String, arguments: [String]) async throws -> ProcessResult {
        lock.withLock { _calls.append(arguments) }
        if let handler = runHandler { return try await handler(program, arguments) }
        return defaultResult
    }

    func runWithSudo(program: String, arguments: [String]) async throws -> ProcessResult {
        try await run(program: program, arguments: arguments)
    }
}

/// One `runProcess` call as `MockContainerBackend` saw it.
struct MockProcessRun: Equatable, Sendable {
    let containerID: String
    let command: [String]
    let environment: [String]
    let workingDirectory: String?
    let user: String?
}

/// A `ContainerBackend` whose behaviour is configured per test. Methods not needed by a
/// test either no-op or throw `NotConfigured`.
final class MockContainerBackend: ContainerBackend, @unchecked Sendable {
    private let lock = NSLock()

    private var _containers: [Container] = []
    private var _imagePlatforms: [String]?
    private var _images: [ContainerImage] = []
    private var _networks: [ContainerNetwork] = []
    private var _listContainersError: Error?
    private var _listImagesError: Error?
    private var _pullImageError: Error?
    private var _pullProgressEvents: [ImagePullMetrics]?
    private var _exportContainerError: Error?
    private var _exportedContainers: [(id: String, destination: URL)] = []
    private var _commitContainerError: Error?
    private var _committedContainers: [(id: String, reference: String)] = []
    private var _commitHandler: (@Sendable () async -> Void)?
    private var _infraImagesReplacedByHandler: (@Sendable (String) throws -> [String])?
    private var _registryDomain = "docker.io"
    private var _cleanContainerError: Error?
    private var _cleanedContainers: [String] = []
    private var _cleanHandler: (@Sendable () async -> Void)?
    private var _deleteImageError: Error?
    private var _listNetworksError: Error?
    private var _createNetworkError: Error?
    private var _deleteNetworkError: Error?
    private var _createContainerError: Error?
    private var _createContainerHandler: (@Sendable (ContainerCreateSpec) throws -> Void)?
    private var _stopContainerError: Error?
    private var _killContainerError: Error?
    private var _deleteContainerError: Error?
    private var _pingError: Error?
    private var _pingCount = 0
    private var _pingHandler: (@Sendable () async throws -> SystemHealthInfo)?
    private var _bootstrapAndStartHandler: (@Sendable (Int) throws -> Void)?
    private var _runProcessHandler: (@Sendable (MockProcessRun, (String) -> Void) throws -> Int32)?
    private var _daemonDNSDomainHandler: (@Sendable () throws -> String?)?
    private var _containerDNSDefaults = ContainerDNSDefaults()
    private var _ranProcesses: [MockProcessRun] = []
    private var _statsHandler: (@Sendable (String) throws -> Orchard.ContainerStats)?
    private var _listContainersHandler: (@Sendable () async -> Void)?

    private var _pulledReferences: [String] = []
    private var _deletedImageReferences: [String] = []
    private var _createdNetworks: [(name: String, subnet: String?, labels: [String: String])] = []
    private var _deletedNetworkIds: [String] = []
    private var _createdSpecs: [ContainerCreateSpec] = []
    private var _deletedContainers: [(id: String, force: Bool)] = []
    private var _stoppedContainers: [String] = []
    private var _killedContainers: [String] = []
    private var _bootstrapAndStartCount = 0
    private var _listContainersCount = 0
    private var _machineContainers: [Container] = []
    private var _containerSizes: [String: UInt64] = [:]
    private var _volumes: [ContainerVolume] = []
    private var _volumeSizes: [String: UInt64] = [:]
    private var _deleteVolumeError: Error?
    private var _deletedVolumeNames: [String] = []
    private var _createVolumeError: Error?
    private var _createdVolumes: [(name: String, size: String?, driverOpts: [String: String], labels: [String: String])] = []
    private var _orphanedBlobBytes: UInt64 = 0
    private var _cleanUpCount = 0
    private var _systemImages: [String] = []

    // Configuration - set by tests.
    /// What `imagePlatforms` answers for any image; nil throws, as an unreadable image does.
    var imagePlatformsResult: [String]? {
        get { lock.withLock { _imagePlatforms } }
        set { lock.withLock { _imagePlatforms = newValue } }
    }
    var containers: [Container] {
        get { lock.withLock { _containers } }
        set { lock.withLock { _containers = newValue } }
    }
    var images: [ContainerImage] {
        get { lock.withLock { _images } }
        set { lock.withLock { _images = newValue } }
    }
    var networks: [ContainerNetwork] {
        get { lock.withLock { _networks } }
        set { lock.withLock { _networks = newValue } }
    }
    var listContainersError: Error? {
        get { lock.withLock { _listContainersError } }
        set { lock.withLock { _listContainersError = newValue } }
    }
    var listImagesError: Error? {
        get { lock.withLock { _listImagesError } }
        set { lock.withLock { _listImagesError = newValue } }
    }
    var pullImageError: Error? {
        get { lock.withLock { _pullImageError } }
        set { lock.withLock { _pullImageError = newValue } }
    }
    /// When set, `pullImage` replays these metric snapshots to its onProgress
    /// callback before returning.
    var pullProgressEvents: [ImagePullMetrics]? {
        get { lock.withLock { _pullProgressEvents } }
        set { lock.withLock { _pullProgressEvents = newValue } }
    }
    var exportContainerError: Error? {
        get { lock.withLock { _exportContainerError } }
        set { lock.withLock { _exportContainerError = newValue } }
    }
    var exportedContainers: [(id: String, destination: URL)] { lock.withLock { _exportedContainers } }
    var commitContainerError: Error? {
        get { lock.withLock { _commitContainerError } }
        set { lock.withLock { _commitContainerError = newValue } }
    }
    var committedContainers: [(id: String, reference: String)] { lock.withLock { _committedContainers } }
    /// The default registry `normalizeImageReference` fills in, as the system's
    /// `registry.domain` would.
    var registryDomain: String {
        get { lock.withLock { _registryDomain } }
        set { lock.withLock { _registryDomain = newValue } }
    }
    /// Runs after the phases are reported and before the commit is recorded, so a test can
    /// hold a commit in flight and observe the service's state.
    var commitHandler: (@Sendable () async -> Void)? {
        get { lock.withLock { _commitHandler } }
        set { lock.withLock { _commitHandler = newValue } }
    }
    var infraImagesReplacedByHandler: (@Sendable (String) throws -> [String])? {
        get { lock.withLock { _infraImagesReplacedByHandler } }
        set { lock.withLock { _infraImagesReplacedByHandler = newValue } }
    }
    var cleanContainerError: Error? {
        get { lock.withLock { _cleanContainerError } }
        set { lock.withLock { _cleanContainerError = newValue } }
    }
    var cleanedContainers: [String] { lock.withLock { _cleanedContainers } }
    /// Runs before the clean is recorded, so a test can hold one reclaim in flight and
    /// observe what a second concurrent call does.
    var cleanHandler: (@Sendable () async -> Void)? {
        get { lock.withLock { _cleanHandler } }
        set { lock.withLock { _cleanHandler = newValue } }
    }
    var deleteImageError: Error? {
        get { lock.withLock { _deleteImageError } }
        set { lock.withLock { _deleteImageError = newValue } }
    }
    var listNetworksError: Error? {
        get { lock.withLock { _listNetworksError } }
        set { lock.withLock { _listNetworksError = newValue } }
    }
    var createNetworkError: Error? {
        get { lock.withLock { _createNetworkError } }
        set { lock.withLock { _createNetworkError = newValue } }
    }
    var deleteNetworkError: Error? {
        get { lock.withLock { _deleteNetworkError } }
        set { lock.withLock { _deleteNetworkError = newValue } }
    }
    var createContainerError: Error? {
        get { lock.withLock { _createContainerError } }
        set { lock.withLock { _createContainerError = newValue } }
    }
    /// Decides per spec whether a create fails, for a test where only some creates should.
    var createContainerHandler: (@Sendable (ContainerCreateSpec) throws -> Void)? {
        get { lock.withLock { _createContainerHandler } }
        set { lock.withLock { _createContainerHandler = newValue } }
    }
    var stopContainerError: Error? {
        get { lock.withLock { _stopContainerError } }
        set { lock.withLock { _stopContainerError = newValue } }
    }
    var killContainerError: Error? {
        get { lock.withLock { _killContainerError } }
        set { lock.withLock { _killContainerError = newValue } }
    }
    var deleteContainerError: Error? {
        get { lock.withLock { _deleteContainerError } }
        set { lock.withLock { _deleteContainerError = newValue } }
    }
    var pingError: Error? {
        get { lock.withLock { _pingError } }
        set { lock.withLock { _pingError = newValue } }
    }
    /// Number of `ping()` calls, for asserting how often a poll retried.
    var pingCount: Int { lock.withLock { _pingCount } }
    /// Test-supplied ping handler. When set, takes over from the default success/throw
    /// path so a test can hold the ping in flight across a lifecycle op.
    var pingHandler: (@Sendable () async throws -> SystemHealthInfo)? {
        get { lock.withLock { _pingHandler } }
        set { lock.withLock { _pingHandler = newValue } }
    }
    /// Called with the 1-based attempt count; throw to simulate a failed start.
    var bootstrapAndStartHandler: (@Sendable (Int) throws -> Void)? {
        get { lock.withLock { _bootstrapAndStartHandler } }
        set { lock.withLock { _bootstrapAndStartHandler = newValue } }
    }
    /// Called for each `runProcess` with the call and a way to emit output lines; returns the
    /// exit status, or throws to simulate a process that could not start. Unset, every
    /// process exits 0 without output.
    /// What `containerDNSDefaults()` returns; none set by default.
    var containerDNSDefaultsValue: ContainerDNSDefaults {
        get { lock.withLock { _containerDNSDefaults } }
        set { lock.withLock { _containerDNSDefaults = newValue } }
    }
    /// What `daemonDNSDomain()` returns or throws; no domain when unset.
    var daemonDNSDomainHandler: (@Sendable () throws -> String?)? {
        get { lock.withLock { _daemonDNSDomainHandler } }
        set { lock.withLock { _daemonDNSDomainHandler = newValue } }
    }
    var runProcessHandler: (@Sendable (MockProcessRun, (String) -> Void) throws -> Int32)? {
        get { lock.withLock { _runProcessHandler } }
        set { lock.withLock { _runProcessHandler = newValue } }
    }
    /// Every `runProcess` call, in order, including ones that failed.
    var ranProcesses: [MockProcessRun] { lock.withLock { _ranProcesses } }
    /// Per-container stats; throw to simulate a failure for that container.
    var statsHandler: (@Sendable (String) throws -> Orchard.ContainerStats)? {
        get { lock.withLock { _statsHandler } }
        set { lock.withLock { _statsHandler = newValue } }
    }
    /// Runs after `listContainers` captures its snapshot of `containers` but before it
    /// returns, so a test can hold one call in flight while a later call completes with
    /// different data - reproducing two overlapping loads racing to land out of order.
    var listContainersHandler: (@Sendable () async -> Void)? {
        get { lock.withLock { _listContainersHandler } }
        set { lock.withLock { _listContainersHandler = newValue } }
    }

    /// Machine backing containers: returned by `listAllContainers` only, as the live backend does.
    var machineContainers: [Container] {
        get { lock.withLock { _machineContainers } }
        set { lock.withLock { _machineContainers = newValue } }
    }
    /// Per-container disk usage; reading a container not listed throws.
    var containerSizes: [String: UInt64] {
        get { lock.withLock { _containerSizes } }
        set { lock.withLock { _containerSizes = newValue } }
    }
    var volumes: [ContainerVolume] {
        get { lock.withLock { _volumes } }
        set { lock.withLock { _volumes = newValue } }
    }
    /// Per-volume disk usage; reading a volume not listed throws.
    var volumeSizes: [String: UInt64] {
        get { lock.withLock { _volumeSizes } }
        set { lock.withLock { _volumeSizes = newValue } }
    }
    var deleteVolumeError: Error? {
        get { lock.withLock { _deleteVolumeError } }
        set { lock.withLock { _deleteVolumeError = newValue } }
    }
    var createVolumeError: Error? {
        get { lock.withLock { _createVolumeError } }
        set { lock.withLock { _createVolumeError = newValue } }
    }
    /// What `cleanUpOrphanedBlobs` reports freeing.
    var orphanedBlobBytes: UInt64 {
        get { lock.withLock { _orphanedBlobBytes } }
        set { lock.withLock { _orphanedBlobBytes = newValue } }
    }
    var systemImages: [String] {
        get { lock.withLock { _systemImages } }
        set { lock.withLock { _systemImages = newValue } }
    }

    // Recorded calls - read by tests.
    var deletedVolumeNames: [String] { lock.withLock { _deletedVolumeNames } }
    var createdVolumes: [(name: String, size: String?, driverOpts: [String: String], labels: [String: String])] { lock.withLock { _createdVolumes } }
    var cleanUpCount: Int { lock.withLock { _cleanUpCount } }
    var pulledReferences: [String] { lock.withLock { _pulledReferences } }
    var deletedImageReferences: [String] { lock.withLock { _deletedImageReferences } }
    var createdNetworks: [(name: String, subnet: String?, labels: [String: String])] { lock.withLock { _createdNetworks } }
    var deletedNetworkIds: [String] { lock.withLock { _deletedNetworkIds } }
    var createdSpecs: [ContainerCreateSpec] { lock.withLock { _createdSpecs } }
    var deletedContainers: [(id: String, force: Bool)] { lock.withLock { _deletedContainers } }
    var stoppedContainers: [String] { lock.withLock { _stoppedContainers } }
    var killedContainers: [String] { lock.withLock { _killedContainers } }
    var bootstrapAndStartCount: Int { lock.withLock { _bootstrapAndStartCount } }
    var listContainersCount: Int { lock.withLock { _listContainersCount } }

    func listContainers() async throws -> [Container] {
        let snapshot = containers
        lock.withLock { _listContainersCount += 1 }
        if let handler = lock.withLock({ _listContainersHandler }) {
            await handler()
        }
        if let error = listContainersError { throw error }
        return snapshot
    }
    func listAllContainers() async throws -> [Container] {
        if let error = listContainersError { throw error }
        return containers + machineContainers
    }
    func containerDiskUsage(id: String) async throws -> UInt64 {
        guard let size = containerSizes[id] else { throw NotConfigured() }
        return size
    }
    func stopContainer(id: String) async throws {
        if let stopContainerError { throw stopContainerError }
        lock.withLock { _stoppedContainers.append(id) }
    }
    func killContainer(id: String, signal: Int32) async throws {
        if let killContainerError { throw killContainerError }
        lock.withLock { _killedContainers.append(id) }
    }
    func deleteContainer(id: String, force: Bool) async throws {
        if let deleteContainerError { throw deleteContainerError }
        lock.withLock { _deletedContainers.append((id: id, force: force)) }
    }
    func bootstrapAndStart(id: String) async throws {
        // Counts every attempt (including failed ones) - increment before the handler throws.
        let attempt = lock.withLock { () -> Int in _bootstrapAndStartCount += 1; return _bootstrapAndStartCount }
        try bootstrapAndStartHandler?(attempt)
    }
    func runProcess(
        in containerID: String,
        command: [String],
        environment: [String],
        workingDirectory: String?,
        user: String?,
        onOutput: @escaping @Sendable (String) -> Void
    ) async throws -> Int32 {
        let run = MockProcessRun(
            containerID: containerID,
            command: command,
            environment: environment,
            workingDirectory: workingDirectory,
            user: user
        )
        lock.withLock { _ranProcesses.append(run) }
        guard let handler = runProcessHandler else { return 0 }
        return try handler(run, onOutput)
    }
    func containerLogs(id: String) async throws -> [FileHandle] { [] }
    func daemonDNSDomain() async throws -> String? {
        try daemonDNSDomainHandler?() ?? nil
    }
    func containerDNSDefaults() async throws -> ContainerDNSDefaults {
        lock.withLock { _containerDNSDefaults }
    }
    func exportContainer(id: String, to destination: URL) async throws {
        if let exportContainerError { throw exportContainerError }
        lock.withLock { _exportedContainers.append((id, destination)) }
    }
    /// A small stand-in for `ClientImage.normalizeReference`: a bare name gets the registry
    /// domain (and `library/` on docker.io), and a missing tag gets `:latest`.
    func normalizeImageReference(_ reference: String) async throws -> String {
        let segments = reference.split(separator: "/").map(String.init)
        let first = segments.first ?? reference
        let hasRegistry = segments.count > 1 && (first.contains(".") || first.contains(":") || first == "localhost")
        var normalized = reference
        if !hasRegistry {
            let domain = registryDomain
            normalized = domain == "docker.io" && segments.count == 1 ? "\(domain)/library/\(reference)" : "\(domain)/\(reference)"
        }
        let last = normalized.split(separator: "/").last.map(String.init) ?? normalized
        return last.contains(":") || last.contains("@") ? normalized : "\(normalized):latest"
    }

    func infraImagesReplacedBy(_ reference: String) async throws -> [String] {
        if let handler = infraImagesReplacedByHandler {
            return try handler(reference)
        }
        return []
    }

    func commitContainer(
        id: String,
        reference: String,
        onPhase: (@Sendable (ContainerCommitPhase) -> Void)?
    ) async throws -> String {
        if let commitContainerError { throw commitContainerError }
        onPhase?(.exporting)
        onPhase?(.building)
        onPhase?(.loading)
        if let handler = lock.withLock({ _commitHandler }) {
            await handler()
        }
        lock.withLock { _committedContainers.append((id, reference)) }
        return canonicalImageReference(reference)
    }

    func cleanContainer(id: String) async throws {
        if let handler = lock.withLock({ _cleanHandler }) {
            await handler()
        }
        if let cleanContainerError { throw cleanContainerError }
        lock.withLock { _cleanedContainers.append(id) }
    }
    func stats(id: String) async throws -> Orchard.ContainerStats {
        if let handler = statsHandler { return try handler(id) }
        throw NotConfigured()
    }
    func createContainer(_ spec: ContainerCreateSpec) async throws {
        if let error = createContainerError { throw error }
        try createContainerHandler?(spec)
        lock.withLock { _createdSpecs.append(spec) }
    }
    func listImages() async throws -> [ContainerImage] {
        if let listImagesError { throw listImagesError }
        return images
    }
    func pullImage(reference: String, onProgress: (@Sendable (ImagePullMetrics) -> Void)?) async throws {
        if let pullImageError { throw pullImageError }
        if let events = pullProgressEvents {
            events.forEach { onProgress?($0) }
        }
        lock.withLock { _pulledReferences.append(reference) }
    }
    func deleteImage(reference: String) async throws {
        if let deleteImageError { throw deleteImageError }
        lock.withLock { _deletedImageReferences.append(reference) }
    }
    func cleanUpOrphanedBlobs() async throws -> UInt64 {
        lock.withLock { _cleanUpCount += 1 }
        return orphanedBlobBytes
    }
    func systemImageReferences() async throws -> [String] { systemImages }
    /// Each image's size is its descriptor's; the fixtures share no content.
    func imageDiskUsage(activeReferences: Set<String>) async throws -> ImageDiskUsage {
        let images = images
        let unused = images.filter { !activeReferences.contains($0.reference) }
        return ImageDiskUsage(
            total: images.count,
            active: images.count - unused.count,
            sizeInBytes: Int64(images.reduce(0) { $0 + $1.descriptor.size }),
            reclaimable: Int64(unused.reduce(0) { $0 + $1.descriptor.size })
        )
    }
    func inspectImage(reference: String) async throws -> ImageInspection { throw NotConfigured() }
    func imagePlatforms(reference: String) async throws -> [String] {
        guard let platforms = imagePlatformsResult else { throw NotConfigured() }
        return platforms
    }
    func listNetworks() async throws -> [ContainerNetwork] {
        if let listNetworksError { throw listNetworksError }
        return networks
    }
    func createNetwork(name: String, subnet: String?, labels: [String: String]) async throws {
        if let createNetworkError { throw createNetworkError }
        lock.withLock { _createdNetworks.append((name: name, subnet: subnet, labels: labels)) }
    }
    func deleteNetwork(id: String) async throws {
        if let deleteNetworkError { throw deleteNetworkError }
        lock.withLock { _deletedNetworkIds.append(id) }
    }
    func listVolumes() async throws -> [ContainerVolume] { volumes }
    /// Records the call and adds the volume to `volumes`, so a reload lists it.
    func createVolume(name: String, driverOpts: [String: String], labels: [String: String]) async throws -> ContainerVolume {
        if let createVolumeError { throw createVolumeError }
        let volume = ContainerVolume(
            name: name, format: "ext4", source: "/volumes/\(name)/volume.img",
            creationDate: Date(timeIntervalSince1970: 0), labels: labels, options: driverOpts, capacityBytes: nil
        )
        lock.withLock {
            _createdVolumes.append((name: name, size: driverOpts["size"], driverOpts: driverOpts, labels: labels))
            _volumes.append(volume)
        }
        return volume
    }
    func volumeDiskUsage(name: String) async throws -> UInt64 {
        guard let size = volumeSizes[name] else { throw NotConfigured() }
        return size
    }
    func deleteVolume(name: String) async throws {
        if let deleteVolumeError { throw deleteVolumeError }
        lock.withLock { _deletedVolumeNames.append(name) }
    }
    func ping() async throws -> SystemHealthInfo {
        lock.withLock { _pingCount += 1 }
        if let handler = lock.withLock({ _pingHandler }) {
            return try await handler()
        }
        if let pingError { throw pingError }
        return SystemHealthInfo(apiServerVersion: "test")
    }
    func diskUsage() async throws -> SystemDiskUsage { throw NotConfigured() }
}

/// Decode a minimal `Container` fixture with the given id and status.
// Shared JSON fragments for the Container / Builder fixtures (their configuration
// shapes differ, but these sub-objects are identical).
let fixturePlatformJSON = #"{ "os": "linux", "architecture": "arm64" }"#
let fixtureDNSJSON = #"{ "nameservers": [], "searchDomains": [], "options": [] }"#
let fixtureInitProcessJSON = """
{ "terminal": false, "environment": [], "workingDirectory": "/", "arguments": [], \
"executable": "/bin/sh", "user": {}, "rlimits": [], "supplementalGroups": [] }
"""
func fixtureImageJSON(_ reference: String, digest: String = "sha256:abc") -> String {
    #"{ "reference": "\#(reference)", "descriptor": { "mediaType": "application/vnd.oci.image.index.v1+json", "digest": "\#(digest)", "size": 0 } }"#
}

func makeContainer(
    id: String, status: String, labels: [String: String] = [:],
    imageReference: String = "nginx:latest", imageDigest: String = "sha256:abc",
    cpus: Int = 1, memoryInBytes: Int = 1024,
    environment: [String] = [], arguments: [String] = [], mountsJSON: String = "[]", networkName: String? = nil,
    networkAliases: [String: [String]]? = nil
) throws -> Container {
    let labelsJSON = labels.isEmpty
        ? "{}"
        : String(data: try JSONEncoder().encode(labels), encoding: .utf8)!
    var initProcessJSON = environment.isEmpty
        ? fixtureInitProcessJSON
        : fixtureInitProcessJSON.replacingOccurrences(
            of: #""environment": []"#,
            with: #""environment": "# + String(data: try JSONEncoder().encode(environment), encoding: .utf8)!
        )
    if !arguments.isEmpty {
        initProcessJSON = initProcessJSON.replacingOccurrences(
            of: #""arguments": []"#,
            with: #""arguments": "# + String(data: try JSONEncoder().encode(arguments), encoding: .utf8)!
        )
    }
    let networkNameJSON = networkName.map { #""networkName": "\#($0)","# } ?? ""
    let networkAliasesJSON = try networkAliases.map {
        #""networkAliases": "# + String(data: try JSONEncoder().encode($0), encoding: .utf8)! + ","
    } ?? ""
    let json = """
    {
      "status": "\(status)",
      "networks": [],
      "configuration": {
        "id": "\(id)",\(networkNameJSON)\(networkAliasesJSON)
        "runtimeHandler": "vz",
        "rosetta": false,
        "labels": \(labelsJSON),
        "sysctls": {},
        "publishedPorts": [],
        "mounts": \(mountsJSON),
        "platform": \(fixturePlatformJSON),
        "image": \(fixtureImageJSON(imageReference, digest: imageDigest)),
        "dns": \(fixtureDNSJSON),
        "resources": { "cpus": \(cpus), "memoryInBytes": \(memoryInBytes) },
        "initProcess": \(initProcessJSON)
      }
    }
    """
    return try JSONDecoder().decode(Container.self, from: Data(json.utf8))
}

/// A single-builder `container builder status --format json` payload with the given status.
func makeBuilderStatusJSON(id: String = "buildkit", status: String) -> String {
    """
    {
      "status": "\(status)",
      "networks": [],
      "configuration": {
        "id": "\(id)",
        "rosetta": false,
        "runtimeHandler": "vz",
        "labels": {},
        "sysctls": {},
        "mounts": [],
        "networks": [],
        "platform": \(fixturePlatformJSON),
        "image": \(fixtureImageJSON("buildkit:latest")),
        "dns": \(fixtureDNSJSON),
        "resources": { "cpus": 2, "memoryInBytes": 2048 },
        "initProcess": \(fixtureInitProcessJSON)
      }
    }
    """
}

/// A `ContainerImage` fixture with the given reference and otherwise-empty descriptor.
func makeImage(reference: String) -> ContainerImage {
    ContainerImage(
        descriptor: ContainerImageDescriptor(
            digest: "sha256:abc", mediaType: "application/vnd.oci.image.index.v1+json",
            size: 0, annotations: nil
        ),
        reference: reference
    )
}

/// A `ContainerNetwork` fixture with the given id and otherwise-empty fields.
func makeNetwork(id: String, state: String = "running") -> ContainerNetwork {
    ContainerNetwork(
        id: id,
        state: state,
        config: NetworkConfig(labels: [:], id: id),
        status: NetworkStatus(gateway: nil, address: nil)
    )
}

/// A stats value with the given id and otherwise-zero fields.
func makeStats(id: String) -> Orchard.ContainerStats {
    Orchard.ContainerStats(
        id: id, cpuUsageUsec: 0, memoryUsageBytes: 0, memoryLimitBytes: 0,
        blockReadBytes: 0, blockWriteBytes: 0, networkRxBytes: 0, networkTxBytes: 0, numProcesses: 0
    )
}

/// Convenience to build a service wired to mocks.
@MainActor
func makeService(
    backend: MockContainerBackend = MockContainerBackend(),
    runner: MockCommandRunner = MockCommandRunner(),
    defaults: UserDefaults = ephemeralDefaults()
) -> AppServices {
    // Installed, whatever the machine running the tests has: CI runners have no container,
    // and Intel runners no Rosetta.
    AppServices(
        backend: backend, runner: runner, defaults: defaults, secrets: InMemorySecretsStore(),
        isContainerInstalled: { true }, rosettaService: RosettaService(probe: { .installed }, installer: {})
    )
}

/// A throwaway `UserDefaults` suite, unique per call, so a service built in a test never
/// reads or mutates the real `.standard` domain (e.g. `safeContainerBinaryPath` clearing
/// a user's persisted binary path). Unused suites write nothing to disk.
func ephemeralDefaults() -> UserDefaults {
    UserDefaults(suiteName: "OrchardTests-\(UUID().uuidString)")!
}

// MARK: - Machine mocks

extension Machine {
    /// Test-only copy with selected fields overridden. Used by `MockMachineBackend` to model
    /// lifecycle transitions and by tests to build fixtures without repeating every field.
    func copy(status: String? = nil, isDefault: Bool? = nil) -> Machine {
        Machine(
            id: id,
            status: status ?? self.status,
            isDefault: isDefault ?? self.isDefault,
            cpus: cpus,
            memoryBytes: memoryBytes,
            diskSizeBytes: diskSizeBytes,
            homeMount: homeMount,
            virtualization: virtualization,
            kernelPath: kernelPath,
            imageReference: imageReference,
            platform: platform,
            ipAddress: ipAddress,
            containerId: containerId,
            createdDate: createdDate,
            startedDate: startedDate,
            initialized: initialized,
            userSetup: userSetup
        )
    }
}

/// Build a `Machine` for tests. Defaults mirror the M0 alpine capture (4cpu/4G, rw home).
func makeMachine(
    id: String,
    status: String = "running",
    isDefault: Bool = false,
    ipAddress: String? = "192.168.66.7"
) -> Machine {
    Machine(
        id: id,
        status: status,
        isDefault: isDefault,
        cpus: 4,
        memoryBytes: 4_294_967_296,
        diskSizeBytes: 78_659_584,
        homeMount: "rw",
        virtualization: false,
        kernelPath: nil,
        imageReference: "docker.io/library/alpine:3.22",
        platform: Platform(os: "linux", architecture: "arm64", variant: nil),
        ipAddress: status == "running" ? ipAddress : nil,
        containerId: status == "running" ? "\(id)-13ab40" : nil,
        createdDate: Date(timeIntervalSince1970: 1_751_888_675),
        startedDate: status == "running" ? Date(timeIntervalSince1970: 1_751_888_677) : nil,
        initialized: true,
        userSetup: MachineUserSetup(username: "aw", uid: 501, gid: 20, home: "/home/aw")
    )
}

/// A `MachineBackend` whose behaviour is configured per test. Lifecycle calls mutate the
/// stored machines (boot→running, stop→stopped, delete→removed, setDefault→flips the badge)
/// so a subsequent `listMachines()` reflects the transition, matching the live daemon.
/// Records detection calls and returns a configurable provider list. Detection never
/// throws, so this mock stays simple - no error injection.
final class MockModelBackend: ModelBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var _providers: [ModelProvider]
    private var _detectCount = 0
    private var _lastAPIKeys: [String: String] = [:]
    private var _lastEndpoints: [ModelEndpoint] = []

    init(providers: [ModelProvider] = []) {
        self._providers = providers
    }

    var providers: [ModelProvider] {
        get { lock.withLock { _providers } }
        set { lock.withLock { _providers = newValue } }
    }
    var detectCount: Int { lock.withLock { _detectCount } }

    /// Canned reply for `complete`; set to control the tester's output in tests. Guarded by
    /// the same lock as the rest of the mock, since `complete` is async and may run off the
    /// main actor.
    private var _completion = "mock reply"
    private var _completeError: Error?
    private var _completeMessageCounts: [Int] = []

    var completion: String {
        get { lock.withLock { _completion } }
        set { lock.withLock { _completion = newValue } }
    }
    var completeError: Error? {
        get { lock.withLock { _completeError } }
        set { lock.withLock { _completeError = newValue } }
    }
    var completeMessageCounts: [Int] { lock.withLock { _completeMessageCounts } }

    func detectProviders(endpoints: [ModelEndpoint], apiKeys: [String: String]) async -> [ModelProvider] {
        lock.withLock {
            _detectCount += 1
            _lastAPIKeys = apiKeys
            _lastEndpoints = endpoints
            return _providers
        }
    }

    var lastAPIKeys: [String: String] { lock.withLock { _lastAPIKeys } }
    var lastEndpoints: [ModelEndpoint] { lock.withLock { _lastEndpoints } }

    func complete(host: String, port: UInt16, api: ModelAPIStyle, model: String, messages: [ChatMessage], apiKey: String?) async throws -> String {
        try lock.withLock {
            _completeMessageCounts.append(messages.count)
            if let _completeError { throw _completeError }
            return _completion
        }
    }
}

/// A fake supervised process: records `terminate()` and lets a test drive the exit.
final class MockServerProcess: ServerProcess, @unchecked Sendable {
    var terminationHandler: ((Int32) -> Void)?
    private(set) var terminated = false

    func terminate() { terminated = true }

    /// Drive the process to exit with `code`, invoking the handler synchronously (call on
    /// the main actor in tests, mirroring `LiveServerProcess`'s main-thread delivery).
    func simulateExit(_ code: Int32) { terminationHandler?(code) }
}

/// A `ModelServerEngine` that records launches and hands back `MockServerProcess`es. No real
/// processes; `binaryPath` controls whether the engine reports as available.
final class MockModelServerEngine: ModelServerEngine, @unchecked Sendable {
    var binaryPath: String?
    var launchError: Error?
    private(set) var launched: [(model: String, host: String, port: UInt16)] = []
    private(set) var processes: [MockServerProcess] = []

    init(binaryPath: String? = "/usr/bin/mlx_lm.server") { self.binaryPath = binaryPath }

    func locateBinary() -> String? { binaryPath }

    func launch(model: String, host: String, port: UInt16, logURL: URL) throws -> ServerProcess {
        if let launchError { throw launchError }
        launched.append((model, host, port))
        let process = MockServerProcess()
        processes.append(process)
        return process
    }
}

final class MockMachineBackend: MachineBackend, @unchecked Sendable {
    private let lock = NSLock()

    private var _machines: [Machine] = []
    private var _listError: Error?
    private var _bootError: Error?
    private var _stopError: Error?
    private var _deleteError: Error?
    private var _setDefaultError: Error?
    private var _logsError: Error?
    private var _logs: [FileHandle] = []

    private var _bootedIds: [String] = []
    private var _stoppedIds: [String] = []
    private var _deletedIds: [String] = []
    private var _setDefaultIds: [String] = []
    private var _createdSpecs: [MachineCreateSpec] = []
    private var _createError: Error?
    private var _setConfigCalls: [(id: String, config: MachineConfigSpec)] = []
    private var _setConfigError: Error?

    var machines: [Machine] {
        get { lock.withLock { _machines } }
        set { lock.withLock { _machines = newValue } }
    }
    var listError: Error? {
        get { lock.withLock { _listError } }
        set { lock.withLock { _listError = newValue } }
    }
    var bootError: Error? {
        get { lock.withLock { _bootError } }
        set { lock.withLock { _bootError = newValue } }
    }
    var stopError: Error? {
        get { lock.withLock { _stopError } }
        set { lock.withLock { _stopError = newValue } }
    }
    var deleteError: Error? {
        get { lock.withLock { _deleteError } }
        set { lock.withLock { _deleteError = newValue } }
    }
    var setDefaultError: Error? {
        get { lock.withLock { _setDefaultError } }
        set { lock.withLock { _setDefaultError = newValue } }
    }
    var logsError: Error? {
        get { lock.withLock { _logsError } }
        set { lock.withLock { _logsError = newValue } }
    }
    var logs: [FileHandle] {
        get { lock.withLock { _logs } }
        set { lock.withLock { _logs = newValue } }
    }

    var createError: Error? {
        get { lock.withLock { _createError } }
        set { lock.withLock { _createError = newValue } }
    }
    var setConfigError: Error? {
        get { lock.withLock { _setConfigError } }
        set { lock.withLock { _setConfigError = newValue } }
    }

    var bootedIds: [String] { lock.withLock { _bootedIds } }
    var setConfigCalls: [(id: String, config: MachineConfigSpec)] { lock.withLock { _setConfigCalls } }
    var stoppedIds: [String] { lock.withLock { _stoppedIds } }
    var deletedIds: [String] { lock.withLock { _deletedIds } }
    var setDefaultIds: [String] { lock.withLock { _setDefaultIds } }
    var createdSpecs: [MachineCreateSpec] { lock.withLock { _createdSpecs } }

    func listMachines() async throws -> [Machine] {
        if let error = listError { throw error }
        return machines
    }

    func inspectMachine(id: String) async throws -> Machine {
        if let error = listError { throw error }
        guard let machine = machines.first(where: { $0.id == id }) else {
            throw OrchardError.generic("machine \(id) not found")
        }
        return machine
    }

    func createMachine(_ spec: MachineCreateSpec) async throws {
        if let error = createError { throw error }
        lock.withLock {
            _createdSpecs.append(spec)
            _machines.append(makeMachine(id: spec.name, status: spec.noBoot ? "stopped" : "running", isDefault: spec.setDefault))
        }
    }

    func setMachineConfig(id: String, config: MachineConfigSpec) async throws {
        if let error = setConfigError { throw error }
        lock.withLock { _setConfigCalls.append((id: id, config: config)) }
    }

    func bootMachine(id: String) async throws {
        if let error = bootError { throw error }
        lock.withLock {
            _bootedIds.append(id)
            _machines = _machines.map { $0.id == id ? $0.copy(status: "running") : $0 }
        }
    }

    func stopMachine(id: String) async throws {
        if let error = stopError { throw error }
        lock.withLock {
            _stoppedIds.append(id)
            _machines = _machines.map { $0.id == id ? $0.copy(status: "stopped") : $0 }
        }
    }

    func deleteMachine(id: String) async throws {
        if let error = deleteError { throw error }
        lock.withLock {
            _deletedIds.append(id)
            _machines.removeAll { $0.id == id }
        }
    }

    func setDefaultMachine(id: String) async throws {
        if let error = setDefaultError { throw error }
        lock.withLock {
            _setDefaultIds.append(id)
            _machines = _machines.map { $0.copy(isDefault: $0.id == id) }
        }
    }

    func machineLogs(id: String) async throws -> [FileHandle] {
        if let error = logsError { throw error }
        return logs
    }
}
