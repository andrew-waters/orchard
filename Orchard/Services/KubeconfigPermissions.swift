import Darwin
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

    /// Inspect the target file's POSIX mode, following symbolic links via `stat(2)`.
    /// Returns `.missing` if the path does not exist or is not a regular file (e.g. a directory).
    func state() -> State {
        var st = Darwin.stat()
        guard stat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            return .missing
        }
        let mode = Int(st.st_mode & 0o777)
        return (mode & Self.othersReadMask) != 0 ? .readableByOthers(mode: mode) : .ownerOnly
    }

    /// Restrict the kubeconfig (following symlinks atomically via an opened file descriptor)
    /// to owner read/write (`0600`). Never creates the file and refuses non-regular files.
    func makeOwnerOnly() throws {
        let fd = Darwin.open(path, O_RDONLY | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == ENOENT || errno == ENOTDIR { return }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else { return }
        guard Darwin.fchmod(fd, mode_t(Self.ownerOnlyMode)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// Octal display of a POSIX mode, e.g. `0644`.
    static func octalString(_ mode: Int) -> String {
        String(format: "%04o", mode & 0o777)
    }
}
