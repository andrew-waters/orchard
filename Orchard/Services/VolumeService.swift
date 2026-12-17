import Foundation
import ComposePlanner

/// Ext4 journal mode for a named volume (`--opt journal=<mode>[:<size>]`).
///
/// Container 1.8.0 (apple/container#2588) makes `ordered` journalling the default for new named
/// volumes and adds `none` to turn it off; earlier releases default to no journal and reject `none`.
enum VolumeJournalMode: String, CaseIterable, Identifiable, Sendable {
    /// Leave the `journal` driver option unset so the runtime uses its own default.
    case runtimeDefault = "default"
    case ordered
    case writeback
    case journal
    case none

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .runtimeDefault: return "Default"
        case .ordered: return "Ordered"
        case .writeback: return "Writeback"
        case .journal: return "Journal"
        case .none: return "None"
        }
    }

    /// Whether this mode accepts an optional `:<size>` suffix. `default` sends no option and
    /// `none` rejects a size upstream.
    var acceptsSize: Bool {
        switch self {
        case .ordered, .writeback, .journal: return true
        case .runtimeDefault, .none: return false
        }
    }

    /// The modes the running container version accepts. `none` arrived in 1.8.0.
    static func availableModes(containerVersion: String?) -> [VolumeJournalMode] {
        VolumeService.supportsJournalNone(containerVersion: containerVersion)
            ? allCases
            : allCases.filter { $0 != .none }
    }
}

/// Which containers hold a volume (#161). "In use" is `DiskPurge`'s rule, so the Volumes tab
/// and Free Up Space agree on it.
enum VolumeUsage {
    /// The containers that mount `volume`, by name or by a path inside its storage.
    static func users(of volume: ContainerVolume, in containers: [Container]) -> [Container] {
        containers.filter { DiskPurge.volume(volume, isMountedBy: $0) }
    }

    /// Whether Prune Volumes would offer the volume: nothing mounts it, and it isn't a compose
    /// project's, which is kept while the project is down.
    static func isUnused(_ volume: ContainerVolume, in containers: [Container]) -> Bool {
        !DiskPurge.isComposeVolume(volume) && users(of: volume, in: containers).isEmpty
    }

    /// The compose project a volume belongs to, if any.
    static func composeProject(of volume: ContainerVolume) -> String? {
        volume.labels[ProjectIdentity.projectLabel].flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The containers mounting any of `volumes`, by id, each once.
    static func holders(of volumes: [ContainerVolume], in containers: [Container]) -> [String] {
        var seen = Set<String>()
        return volumes.flatMap { users(of: $0, in: containers).map(\.configuration.id) }
            .filter { seen.insert($0).inserted }
    }

    /// Why `volumes` can't be deleted: each one a container mounts, and what mounts it. Nil
    /// when none is mounted.
    static func deleteBlocker(_ volumes: [ContainerVolume], containers: [Container]) -> String? {
        let held = volumes.compactMap { volume -> String? in
            let users = users(of: volume, in: containers).map(\.configuration.id)
            guard !users.isEmpty else { return nil }
            return "\(volume.name) is mounted by \(ListFormatter.localizedString(byJoining: users))"
        }
        guard !held.isEmpty else { return nil }
        return "Remove the containers using it first: \(held.joined(separator: "; "))."
    }
}

/// Owns the Volumes tab's state: the volumes, the containers that might mount them, and each
/// volume's size on disk.
@MainActor
final class VolumeService: ObservableObject {
    @Published private(set) var volumes: [ContainerVolume] = []
    /// Every container, machines included, so a volume a machine mounts counts as in use.
    @Published private(set) var containers: [Container] = []
    /// Disk usage by volume name. Missing means not read yet.
    @Published private(set) var sizes: [String: MeasuredSize] = [:]
    @Published private(set) var isLoading = false
    /// The rows selected in the Volumes tab, by name. Kept here, as Compose keeps its selected
    /// project, so links and Cmd+K can select a volume without threading more bindings.
    @Published var selection: Set<String> = []
    @Published var showOnlyUnused = false
    @Published var presentsCreateSheet = false
    @Published var presentsPruneSheet = false

    private let backend: ContainerBackend
    private let alertCenter: AlertCenter

    init(backend: ContainerBackend, alertCenter: AlertCenter) {
        self.backend = backend
        self.alertCenter = alertCenter
    }

    var selectedVolume: String? { selection.count == 1 ? selection.first : nil }

    func users(of volume: ContainerVolume) -> [Container] {
        VolumeUsage.users(of: volume, in: containers)
    }

    func isUnused(_ volume: ContainerVolume) -> Bool {
        VolumeUsage.isUnused(volume, in: containers)
    }

    /// Volumes listed, sorted by name. Measures the size of any volume not measured yet;
    /// `refreshSizes` reads them all again. `readsContainers` also reads which containers
    /// mount them, which only the Volumes tab and a delete need, so a background refresh
    /// elsewhere, or a form listing volumes to pick from, leaves it off.
    func load(showLoading: Bool = true, readsContainers: Bool = true) async {
        if showLoading {
            isLoading = true
        }
        do {
            async let listedVolumes = backend.listVolumes()
            async let listedContainers: [Container]? = readsContainers ? backend.listAllContainers() : nil
            let volumes = try await listedVolumes.sorted { $0.name < $1.name }
            if volumes != self.volumes { self.volumes = volumes }
            if let containers = try await listedContainers, containers != self.containers {
                self.containers = containers
            }
            let names = Set(volumes.map(\.name))
            if !selection.isSubset(of: names) { selection.formIntersection(names) }
            sizes = sizes.filter { names.contains($0.key) }
            isLoading = false
            await measure(volumes.filter { sizes[$0.name] == nil })
        } catch {
            if showLoading {
                alertCenter.error("Failed to load volumes: \(error.localizedDescription)")
            }
            isLoading = false
        }
    }

    /// Read every volume's size again. Sizes grow as volumes fill, but each is a call to the
    /// runtime, so the background refresh leaves known sizes alone.
    func refreshSizes() async {
        await measure(volumes)
    }

    /// Container 1.8.0 added `journal=none` and made `ordered` the default for new named volumes
    /// (apple/container#2588). Earlier releases reject `journal=none` and default to no journal.
    nonisolated static func supportsJournalNone(containerVersion: String?) -> Bool {
        isContainerVersion(containerVersion, atLeast: [1, 8])
    }

    /// Whether the running version enables ordered journalling by default on new named volumes.
    nonisolated static func defaultJournalIsOrdered(containerVersion: String?) -> Bool {
        isContainerVersion(containerVersion, atLeast: [1, 8])
    }

    /// Driver options sent to `ClientVolume.create`. `size` is included when non-empty; `journal`
    /// is omitted for `.runtimeDefault`, sent as `none` (ignoring any size) for `.none`, and sent
    /// as `<mode>` or `<mode>:<size>` for `ordered`, `writeback`, and `journal`.
    nonisolated static func driverOpts(
        size: String? = nil,
        journalMode: VolumeJournalMode = .runtimeDefault,
        journalSize: String? = nil
    ) -> [String: String] {
        var opts: [String: String] = [:]
        if let trimmedSize = size?.trimmingCharacters(in: .whitespaces), !trimmedSize.isEmpty {
            opts["size"] = trimmedSize
        }
        switch journalMode {
        case .runtimeDefault:
            break
        case .none:
            opts["journal"] = "none"
        case .ordered, .writeback, .journal:
            if let trimmedJournalSize = journalSize?.trimmingCharacters(in: .whitespaces), !trimmedJournalSize.isEmpty {
                opts["journal"] = "\(journalMode.rawValue):\(trimmedJournalSize)"
            } else {
                opts["journal"] = journalMode.rawValue
            }
        }
        return opts
    }

    /// Create a volume and reload. Throws, so the sheet can show why: the app's alert can't
    /// appear over a sheet.
    func create(
        name: String,
        size: String?,
        journalMode: VolumeJournalMode = .runtimeDefault,
        journalSize: String? = nil,
        labels: [String: String]
    ) async throws -> ContainerVolume {
        let driverOpts = Self.driverOpts(size: size, journalMode: journalMode, journalSize: journalSize)
        let volume = try await backend.createVolume(name: name, driverOpts: driverOpts, labels: labels)
        await load(showLoading: false)
        return volume
    }

    /// Delete each volume, then reload. A volume a container started mounting since the
    /// Delete button was enabled fails in the runtime; the error names what holds it.
    func delete(_ names: [String]) async {
        var failed: [(name: String, error: Error)] = []
        for name in names {
            do {
                try await backend.deleteVolume(name: name)
            } catch {
                failed.append((name, error))
            }
        }
        await load(showLoading: false)
        guard !failed.isEmpty else { return }
        let messages = failed.map { name, error in
            if let volume = volumes.first(where: { $0.name == name }),
               let blocker = VolumeUsage.deleteBlocker([volume], containers: containers) {
                return blocker
            }
            return "\(name): \(error.localizedDescription)"
        }
        alertCenter.error("Failed to delete \(failed.count == 1 ? "a volume" : "\(failed.count) volumes"). \(messages.joined(separator: " "))")
    }

    private func measure(_ volumes: [ContainerVolume]) async {
        let backend = backend
        await withTaskGroup(of: (String, MeasuredSize).self) { group in
            for volume in volumes {
                let name = volume.name
                group.addTask {
                    let bytes = try? await backend.volumeDiskUsage(name: name)
                    return (name, bytes.map { .known(Int64(clamping: $0)) } ?? .failed)
                }
            }
            for await (name, size) in group {
                sizes[name] = size
            }
        }
    }
}
