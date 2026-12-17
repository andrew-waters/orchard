import Foundation
import Testing
@testable import Orchard

// GHSA-wjrx-pwwp-2xw3 / apple/container#2646: flag a kubeconfig readable by other users,
// offer a single action to make it owner-only (0600), and refresh after both that action
// and Write Kubeconfig.

private func makeTempKubeconfig(mode: Int?) throws -> (dir: URL, path: String) {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("orchard-kubeconfig-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appendingPathComponent("config")
    if let mode {
        try Data("apiVersion: v1\nkind: Config\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path)
    }
    return (dir, file.path)
}

@Test("Kubeconfig permissions: missing file reports .missing")
func kubeconfigMissing() throws {
    let (dir, path) = try makeTempKubeconfig(mode: nil)
    defer { try? FileManager.default.removeItem(at: dir) }

    let checker = KubeconfigPermissions(path: path)
    #expect(checker.state() == .missing)
    #expect(!checker.state().isReadableByOthers)
    // makeOwnerOnly is a no-op and never creates a missing file.
    try checker.makeOwnerOnly()
    #expect(!FileManager.default.fileExists(atPath: path))
}

@Test("Kubeconfig permissions: owner-only (0600 and 0400) reports .ownerOnly")
func kubeconfigOwnerOnly() throws {
    for mode in [0o600, 0o400] {
        let (dir, path) = try makeTempKubeconfig(mode: mode)
        defer { try? FileManager.default.removeItem(at: dir) }

        let checker = KubeconfigPermissions(path: path)
        #expect(checker.state() == .ownerOnly, "mode \(KubeconfigPermissions.octalString(mode))")
        #expect(!checker.state().isReadableByOthers)
    }
}

@Test("Kubeconfig permissions: group or world readable reports .readableByOthers and tightens to 0600")
func kubeconfigGroupAndWorldReadable() throws {
    for mode in [0o640, 0o604, 0o644, 0o244, 0o044] {
        let (dir, path) = try makeTempKubeconfig(mode: mode)
        defer { try? FileManager.default.removeItem(at: dir) }

        let checker = KubeconfigPermissions(path: path)
        #expect(checker.state() == .readableByOthers(mode: mode))
        #expect(checker.state().isReadableByOthers)

        try checker.makeOwnerOnly()
        #expect(checker.state() == .ownerOnly)
        let attrs = try FileManager.default.attributesOfItem(atPath: path)
        let actual = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(actual == 0o600)
    }
}

@MainActor
@Test("ClusterService refreshes kubeconfig permissions after restricting and after writeConfig")
func clusterServiceRefreshesKubeconfigPermissions() async throws {
    let (dir, path) = try makeTempKubeconfig(mode: 0o644)
    defer { try? FileManager.default.removeItem(at: dir) }

    let runner = MockCommandRunner()
    let alertCenter = AlertCenter()
    let defaults = UserDefaults(suiteName: "orchard.test.\(UUID().uuidString)")!
    let settings = SettingsStore(alertCenter: alertCenter, defaults: defaults, secrets: InMemorySecretsStore())
    let service = ClusterService(runner: runner, settings: settings, alertCenter: alertCenter, defaults: defaults)
    service.kubeconfigPermissionsChecker = KubeconfigPermissions(path: path)

    // Reading never mutates the file.
    service.refreshKubeconfigPermissions()
    #expect(service.kubeconfigPermissions == .readableByOthers(mode: 0o644))

    // Explicit user action tightens it and updates published state.
    service.restrictKubeconfigToOwner()
    #expect(service.kubeconfigPermissions == .ownerOnly)

    // Simulate an older release leaving it 0644, then writeConfig (1.8.0) tightening it to 0600.
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
    service.refreshKubeconfigPermissions()
    #expect(service.kubeconfigPermissions == .readableByOthers(mode: 0o644))

    runner.runHandler = { _, _ in
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        return ProcessResult(exitCode: 0, stdout: "", stderr: "")
    }
    let ok = await service.writeConfig(cluster: "dev")
    #expect(ok)
    #expect(service.kubeconfigPermissions == .ownerOnly)
}

@Test("Kubeconfig permissions: follows symbolic links to inspect and restrict the target file")
func kubeconfigSymlinkTargetPermissions() throws {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("orchard-kubeconfig-symlink-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let target = dir.appendingPathComponent("real-config")
    let link = dir.appendingPathComponent("config")
    try Data("apiVersion: v1\nkind: Config\n".utf8).write(to: target)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

    // Symlink itself is typically 0755, but the 0600 target must report .ownerOnly.
    let checker = KubeconfigPermissions(path: link.path)
    #expect(checker.state() == .ownerOnly)

    // When the target is 0644, state flags it and makeOwnerOnly tightens the target to 0600.
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: target.path)
    #expect(checker.state() == .readableByOthers(mode: 0o644))
    try checker.makeOwnerOnly()
    #expect(checker.state() == .ownerOnly)
    let targetAttrs = try FileManager.default.attributesOfItem(atPath: target.path)
    #expect((targetAttrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
}

@Test("Kubeconfig permissions: ignores non-regular files such as a directory")
func kubeconfigIgnoresDirectory() throws {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("orchard-kubeconfig-dir-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
    defer { try? FileManager.default.removeItem(at: dir) }

    let checker = KubeconfigPermissions(path: dir.path)
    #expect(checker.state() == .missing)
    try checker.makeOwnerOnly()
    let attrs = try FileManager.default.attributesOfItem(atPath: dir.path)
    #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o755)
}
