import Testing
import Foundation
import ComposePlanner
@testable import Orchard

// Managing named volumes (#161): input rules, which containers hold a volume, the service
// against the mock, Prune Volumes' plan, image VOLUME declarations, and Cmd+K.

private func volume(_ name: String, anonymous: Bool = false, labels: [String: String] = [:]) -> ContainerVolume {
    var labels = labels
    if anonymous { labels[ContainerVolume.anonymousLabel] = "" }
    return ContainerVolume(
        name: name, format: "ext4", source: "/vols/\(name)/volume.img",
        creationDate: Date(timeIntervalSince1970: 0), labels: labels, capacityBytes: nil
    )
}

private func volumeMountJSON(_ name: String) -> String {
    #"[{ "type": { "volume": { "name": "\#(name)", "format": "ext4" } }, "source": "/vols/\#(name)/volume.img", "options": [], "destination": "/data" }]"#
}

private func shareMountJSON(_ source: String) -> String {
    #"[{ "type": { "virtiofs": {} }, "source": "\#(source)", "options": [], "destination": "/data" }]"#
}

@MainActor
private func makeVolumeService(_ backend: MockContainerBackend = MockContainerBackend())
    -> (service: VolumeService, alert: AlertCenter) {
    let alert = AlertCenter()
    return (VolumeService(backend: backend, alertCenter: alert), alert)
}

// MARK: - Input

@Test("Volume name: a letter or digit, then letters, digits, _ . or -")
func volumeNameValidation() {
    #expect(InputValidation.isValidVolumeName("pgdata"))
    #expect(InputValidation.isValidVolumeName("shop_db.v2-1"))
    #expect(InputValidation.isValidVolumeName("9lives"))
    #expect(!InputValidation.isValidVolumeName(""))
    #expect(!InputValidation.isValidVolumeName("-data"))
    #expect(!InputValidation.isValidVolumeName("my data"))
    #expect(!InputValidation.isValidVolumeName("a/b"))
    #expect(!InputValidation.isValidVolumeName(String(repeating: "a", count: 256)))
}

@Test("Volume size: the CLI's binary units, at least 1 MiB")
func volumeSizeParsing() {
    let mib: UInt64 = 1_048_576
    #expect(InputValidation.volumeSizeBytes("512M") == 512 * mib)
    #expect(InputValidation.volumeSizeBytes("10G") == 10 * 1024 * mib)
    #expect(InputValidation.volumeSizeBytes("10 gb") == 10 * 1024 * mib)
    #expect(InputValidation.volumeSizeBytes("1.5GiB") == 1536 * mib)
    #expect(InputValidation.volumeSizeBytes("1t") == 1024 * 1024 * mib)
    #expect(InputValidation.volumeSizeBytes("1048576") == mib)
    #expect(InputValidation.volumeSizeBytes("1k") == nil)
    #expect(InputValidation.volumeSizeBytes("10X") == nil)
    #expect(InputValidation.volumeSizeBytes("10Gx") == nil)
    #expect(InputValidation.volumeSizeBytes("G") == nil)
    #expect(InputValidation.volumeSizeBytes("") == nil)
}

// MARK: - Usage

@Test("Volume usage: mounted by name or from inside its storage; delete names who holds it")
func volumeUsers() throws {
    let containers = [
        try makeContainer(id: "pg", status: "stopped", mountsJSON: volumeMountJSON("pgdata")),
        try makeContainer(id: "old", status: "running", mountsJSON: shareMountJSON("/vols/cache/volume.img")),
        try makeContainer(id: "web", status: "running"),
    ]
    #expect(VolumeUsage.users(of: volume("pgdata"), in: containers).map(\.configuration.id) == ["pg"])
    #expect(VolumeUsage.users(of: volume("cache"), in: containers).map(\.configuration.id) == ["old"])
    #expect(VolumeUsage.users(of: volume("logs"), in: containers).isEmpty)

    #expect(VolumeUsage.deleteBlocker([volume("logs")], containers: containers) == nil)
    let blocker = try #require(VolumeUsage.deleteBlocker([volume("logs"), volume("pgdata")], containers: containers))
    #expect(blocker.contains("pgdata is mounted by pg"))
    #expect(!blocker.contains("logs"))
}

@Test("Volume usage: unused means what Prune Volumes offers, so a compose volume isn't")
func volumeUnusedMatchesPrune() throws {
    let containers = [
        try makeContainer(id: "pg", status: "stopped", mountsJSON: volumeMountJSON("pgdata")),
        try makeContainer(id: "api", status: "running", mountsJSON: volumeMountJSON("pgdata")),
    ]
    let shopDB = volume("shop_db", labels: [ProjectIdentity.projectLabel: "shop"])
    #expect(!VolumeUsage.isUnused(volume("pgdata"), in: containers))
    #expect(!VolumeUsage.isUnused(shopDB, in: containers))
    #expect(VolumeUsage.isUnused(volume("scratch", anonymous: true), in: containers))
    #expect(VolumeUsage.composeProject(of: shopDB) == "shop")
    #expect(VolumeUsage.composeProject(of: volume("pgdata")) == nil)
    #expect(VolumeUsage.holders(of: [volume("pgdata"), volume("scratch")], in: containers) == ["pg", "api"])
}

@MainActor
@Test("Volume service: a background load can leave the container list alone")
func volumeServiceLoadWithoutContainers() async throws {
    let backend = MockContainerBackend()
    backend.volumes = [volume("pgdata")]
    let (service, _) = makeVolumeService(backend)
    await service.load()

    backend.containers = [try makeContainer(id: "pg", status: "running", mountsJSON: volumeMountJSON("pgdata"))]
    await service.load(showLoading: false, readsContainers: false)
    #expect(service.containers.isEmpty)

    await service.load(showLoading: false)
    #expect(service.containers.map(\.configuration.id) == ["pg"])
}

@MainActor
@Test("Volume service: a volume a machine mounts counts as in use")
func volumeServiceCountsMachines() async throws {
    let backend = MockContainerBackend()
    backend.volumes = [volume("home"), volume("spare")]
    backend.machineContainers = [try makeContainer(id: "vm", status: "running", mountsJSON: volumeMountJSON("home"))]
    let (service, _) = makeVolumeService(backend)

    await service.load()

    #expect(service.volumes.map(\.name) == ["home", "spare"])
    #expect(service.users(of: volume("home")).map(\.configuration.id) == ["vm"])
    #expect(service.users(of: volume("spare")).isEmpty)
}

@MainActor
@Test("Volume service: sizes are read for each volume, and a failed read says so")
func volumeServiceSizes() async {
    let backend = MockContainerBackend()
    backend.volumes = [volume("a"), volume("b")]
    backend.volumeSizes = ["a": 2048]
    let (service, _) = makeVolumeService(backend)

    await service.load()

    #expect(service.sizes["a"] == .known(2048))
    #expect(service.sizes["b"] == .failed)
}

@MainActor
@Test("Volume service: create passes name, size and labels, and the list shows the volume")
func volumeServiceCreate() async throws {
    let backend = MockContainerBackend()
    let (service, _) = makeVolumeService(backend)

    let created = try await service.create(name: "pgdata", size: "10G", labels: ["app": "shop"])

    #expect(created.name == "pgdata")
    #expect(backend.createdVolumes.map(\.name) == ["pgdata"])
    #expect(backend.createdVolumes.first?.size == "10G")
    #expect(backend.createdVolumes.first?.labels == ["app": "shop"])
    #expect(service.volumes.map(\.name) == ["pgdata"])
}

@MainActor
@Test("Volume service: a delete the runtime refuses names the container now holding it")
func volumeServiceDeleteInUse() async throws {
    let backend = MockContainerBackend()
    backend.volumes = [volume("pgdata")]
    backend.containers = [try makeContainer(id: "pg", status: "running", mountsJSON: volumeMountJSON("pgdata"))]
    backend.deleteVolumeError = makeError("volume 'pgdata' is currently in use")
    let (service, alert) = makeVolumeService(backend)

    await service.delete(["pgdata"])

    let message = try #require(alert.current?.message)
    #expect(message.contains("pgdata is mounted by pg"))
}

@MainActor
@Test("Volume service: deleting drops the volume from the selection")
func volumeServiceDeleteClearsSelection() async {
    let backend = MockContainerBackend()
    backend.volumes = [volume("a"), volume("b")]
    let (service, alert) = makeVolumeService(backend)
    await service.load()
    service.selection = ["a", "b"]

    backend.volumes = [volume("b")]
    await service.delete(["a"])

    #expect(backend.deletedVolumeNames == ["a"])
    #expect(service.selection == ["b"])
    #expect(alert.current == nil)
}

// MARK: - Prune Volumes

@MainActor
@Test("Prune Volumes: the plan holds only volumes, and leaves the image store alone")
func pruneVolumesPlan() throws {
    let inventory = DiskPurgeInventory(
        containers: [try makeContainer(id: "old", status: "stopped", imageReference: "nginx:latest")],
        images: [makeImage(reference: "redis:7")],
        volumes: [volume("scratch", anonymous: true), volume("keep")],
        systemImageReferences: []
    )

    let plan = DiskPurge.preview(inventory, selection: FreeUpSpaceView.Scope.volumes.initialSelection).plan

    #expect(plan.volumeNames == ["scratch"])
    #expect(plan.imageReferences.isEmpty)
    #expect(plan.containerIDs.isEmpty)
    #expect(!plan.cleansImageStore)
}

// MARK: - Image inspect

@Test("Image config: VOLUME declarations come back sorted, and none is empty")
func imageConfigVolumeDeclarations() throws {
    let blob = #"{"architecture":"arm64","os":"linux","config":{"Env":["A=1"],"Volumes":{"/var/lib/postgresql/data":{},"/backups":{}}}}"#
    #expect(try imageConfigVolumes(from: Data(blob.utf8)) == ["/backups", "/var/lib/postgresql/data"])
    #expect(try imageConfigVolumes(from: Data(#"{"config":{"Volumes":null}}"#.utf8)) == [])
    #expect(try imageConfigVolumes(from: Data(#"{"architecture":"arm64"}"#.utf8)) == [])
}

// MARK: - Form

@Test("Mount rows: a volume row needs a volume; a tmpfs row needs only where it mounts")
func mountRowCompleteness() {
    typealias Mapping = ContainerRunConfig.VolumeMapping
    #expect(!Mapping(hostPath: "", containerPath: "/data", kind: .volume(name: "")).isComplete)
    #expect(Mapping(hostPath: "", containerPath: "/data", kind: .volume(name: "pgdata")).isComplete)
    #expect(Mapping(hostPath: "", containerPath: "/tmp", kind: .tmpfs).isComplete)
    #expect(!Mapping(hostPath: "", containerPath: "", kind: .tmpfs).isComplete)
}

// MARK: - Links

@Test("DeepLink: a volume link carries its name")
func deepLinkVolume() {
    #expect(URL(string: "orchard://volume/pgdata").flatMap(DeepLink.parse) == .volume("pgdata"))
    #expect(URL(string: "orchard://volumes").flatMap(DeepLink.parse) == .tab(.volumes))
}

// MARK: - Journal mode (container 1.8.0)

@Test("Volume journal: none is offered and ordered is default from container 1.8.0")
func volumeJournalVersionGates() {
    for version in ["1.8.0", "1.9.0", "2.0.0"] {
        #expect(VolumeService.supportsJournalNone(containerVersion: version))
        #expect(VolumeService.defaultJournalIsOrdered(containerVersion: version))
        #expect(VolumeJournalMode.availableModes(containerVersion: version).contains(.none))
    }
    for version in ["1.7.1", "1.6.1", "1.5.0", nil] as [String?] {
        #expect(!VolumeService.supportsJournalNone(containerVersion: version))
        #expect(!VolumeService.defaultJournalIsOrdered(containerVersion: version))
        #expect(!VolumeJournalMode.availableModes(containerVersion: version).contains(.none))
    }
}

@Test("Volume driverOpts: every journal mode with and without a size")
func volumeDriverOptsByJournalMode() {
    // Default omits `journal` even if a size is supplied.
    #expect(VolumeService.driverOpts(size: nil, journalMode: .runtimeDefault, journalSize: nil) == [:])
    #expect(VolumeService.driverOpts(size: "10G", journalMode: .runtimeDefault, journalSize: "64M") == ["size": "10G"])

    // Ordered, writeback, journal: without and with a journal size.
    for mode in [VolumeJournalMode.ordered, .writeback, .journal] {
        #expect(
            VolumeService.driverOpts(size: nil, journalMode: mode, journalSize: nil)
                == ["journal": mode.rawValue]
        )
        #expect(
            VolumeService.driverOpts(size: "10G", journalMode: mode, journalSize: "64M")
                == ["size": "10G", "journal": "\(mode.rawValue):64M"]
        )
    }

    // `none` takes no size, even if one was passed.
    #expect(VolumeService.driverOpts(size: nil, journalMode: .none, journalSize: nil) == ["journal": "none"])
    #expect(VolumeService.driverOpts(size: "5G", journalMode: .none, journalSize: "64M") == ["size": "5G", "journal": "none"])
}

@MainActor
@Test("Volume service: create threads journal driver option through to the backend and detail exposes it")
func volumeServiceCreateWithJournal() async throws {
    let backend = MockContainerBackend()
    let (service, _) = makeVolumeService(backend)

    let created = try await service.create(
        name: "dbdata", size: "20G", journalMode: .writeback, journalSize: "64M", labels: [:]
    )
    #expect(backend.createdVolumes.first?.driverOpts == ["size": "20G", "journal": "writeback:64M"])
    #expect(created.journalOption == "writeback:64M")

    let unlabelled = ContainerVolume(
        name: "plain", format: "ext4", source: "", creationDate: Date(), labels: [:], capacityBytes: nil
    )
    #expect(unlabelled.journalOption == nil)
}

@Test("Journal size validation accepts valid binary sizes >= 4 MiB and rejects smaller, garbage, or overflow")
func volumeJournalSizeValidation() {
    #expect(InputValidation.journalSizeBytes("4M") == 4 * 1024 * 1024)
    #expect(InputValidation.journalSizeBytes("64M") == 64 * 1024 * 1024)
    #expect(InputValidation.journalSizeBytes("128mib") == 128 * 1024 * 1024)
    #expect(InputValidation.journalSizeBytes("1M") == nil)
    #expect(InputValidation.journalSizeBytes("3M") == nil)
    #expect(InputValidation.journalSizeBytes("0") == nil)
    #expect(InputValidation.journalSizeBytes("") == nil)
    #expect(InputValidation.journalSizeBytes("9999999999999P") == nil)
}
