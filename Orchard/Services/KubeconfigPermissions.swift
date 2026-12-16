import Foundation

/// Checks whether the kubeconfig at `ClusterService.kubeconfigPath` can be read by other users
/// on this Mac (GHSA-wjrx-pwwp-2xw3 / apple/container#2646).
///
/// Before container 1.8.0, `container cluster write-config` wrote `~/.kube/config` world-readable.
/// 1.8.0 writes it owner-only (0600) and creates `~/.kube` as 0700, but an existing file written by
/// an earlier release stays as it is until write-config runs again or the user tightens it.
/// Permissions are only ever changed when the user asks.
struct KubeconfigPermissions: Sendable {
    enum State: Equatable, Sendable {
        /// No file exists at the kubeconfig path.
        case missing
        /// Only the owner can read the file (no group or world read bits set).
        case ownerOnly
        /// Group or other users can read the file; carries the POSIX permission bits (e.g. 0o644).
        case readableByOthers(mode: Int)

        var isReadableByOthers: Bool {
            if case .readableByOthers = self { return true }
            return false
        }
    }

    /// Owner read/write only (`0600`), matching upstream `ClusterHelper.writeKubeconfig`.
    static let ownerOnlyMode = 0o600
    /// Group read (`0040`) or world read (`0004`).
    private static let othersReadMask = 0o044

    let path: String

    init(path: String = ClusterService.kubeconfigPath) {
        self.path = path
    }

    /// Resolves any symbolic links in `path` so checks and updates apply to the target file
    /// rather than the symlink itself (whose mode is typically 0755/0777). Returns nil when
    /// the path (or symlink target) does not exist.
    private func resolvedTargetPath(fileManager: FileManager) -> String? {
        guard fileManager.fileExists(atPath: path) else { return nil }
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        return fileManager.fileExists(atPath: resolved) ? resolved : nil
    }

    func state(fileManager: FileManager = .default) -> State {
        guard let target = resolvedTargetPath(fileManager: fileManager),
              let attrs = try? fileManager.attributesOfItem(atPath: target),
              let permissions = (attrs[.posixPermissions] as? NSNumber)?.intValue
        else {
            return .missing
        }
        let mode = permissions & 0o777
        return (mode & Self.othersReadMask) != 0 ? .readableByOthers(mode: mode) : .ownerOnly
    }

    /// Restrict the kubeconfig (resolving symlinks to the target file) to owner read/write
    /// (`0600`). Never creates the file.
    func makeOwnerOnly(fileManager: FileManager = .default) throws {
        guard let target = resolvedTargetPath(fileManager: fileManager) else { return }
        try fileManager.setAttributes([.posixPermissions: Self.ownerOnlyMode], ofItemAtPath: target)
    }

    /// Octal display of a POSIX mode, e.g. `0644`.
    static func octalString(_ mode: Int) -> String {
        String(format: "%04o", mode & 0o777)
    }
}
