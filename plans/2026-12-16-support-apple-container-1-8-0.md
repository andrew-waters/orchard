---
type: plan
status: active
summary: "Build Orchard against apple/container 1.8.0 (containerization 0.60.1), refuse commits that would replace infra images, flag world-readable kubeconfig in Clusters, expose ext4 journal options for named volumes, treat overlapping hourly cleans as a notice, surface opt-in builder debug state, and validate vmnet subnet rules before creating networks."
issues: [andrew-waters/orchard#181]
touches: [andrew-waters/orchard]
owner: andrew-waters
agreed_by: [andrew-waters]
agreed_at: 2026-12-16
---

# Support Apple container 1.8.0

Apple container 1.8.0 (containerization 0.60.1, up from 0.54.0) carries eight security fixes and several runtime/CLI improvements. The XPC routes are unchanged from 1.7.1 and client library changes are additive. Each improvement is gated so older supported versions keep behaving as they do today.

## 1. Support container 1.8.0

- Pin `container` at `1.8.0` in `Orchard.xcodeproj/project.pbxproj` and resolve `Package.resolved` to `container` 1.8.0 and `containerization` 0.60.1 without moving unrelated pins unnecessarily.
- Confirm `compose` resolves cleanly against `container` 1.8.0.
- Set `supportedContainerVersion = "1.8.0"` in `Orchard/Services/ContainerBackend.swift` (`ContainerInstallService` and `release.yml` follow it).
- Add `1.8.0` cases to existing version gate tests.
- Update `CHANGELOG.md`, `README.md`, and `site/clusters.html`.

## 2. Commit cannot replace container's own images

- Wrap 1.8.0's public `Utility.infraImages(replacedBy:containerSystemConfig:)` in a pure helper in `ContainerCommit.swift` checking `[reference, normalized]` against `ContainerSystemConfig.infraImages`, matching upstream's lookup forms (as written, normalised, tagged).
- Run the check in `LiveContainerBackend.commitContainer` before exporting anything, throwing `OrchardError.commitReplacesInfraImage(images:)`.
- Expose `infraImagesReplacedBy(_:)` on `ContainerBackend` and `ContainerListService` so `CommitContainerView` shows the refusal inline below the Image Name field and disables Commit.
- Unit tests covering init and builder references in each form and a non-infra reference.

## 3. Flag a world-readable kubeconfig

- Add `KubeconfigPermissions` checking POSIX mode on `ClusterService.kubeconfigPath`: `.missing`, `.ownerOnly`, `.readableByOthers(mode:)`. Single explicit action `makeOwnerOnly()` sets `0o600`.
- Publish `kubeconfigPermissions` on `ClusterService`, refreshed on Clusters appear, after `writeConfig`, and after `restrictKubeconfigToOwner()`.
- Show a warning banner in Clusters (`ClusterDetailView` and the unselected `.clusters` pane in `DetailContent`) with a **Make Owner-Only** button. Missing or owner-only shows nothing.
- Unit tests on temp files covering owner-only, group-readable, world-readable, missing, and tightening.

## 4. Journal mode for named volumes

- Add `VolumeJournalMode` (`runtimeDefault`, `ordered`, `writeback`, `journal`, `none`), version gate `VolumeService.supportsJournalNone(containerVersion:)` (`>= 1.8`), and pure `VolumeService.driverOpts(size:journalMode:journalSize:)` producing `journal=<mode>[:<size>]` (none takes no size).
- Update `AddVolumeView`: mention the 512 GiB default cap in the size help, add an **Advanced** section with journal mode and optional journal size, and version-aware help text stating the running version's default (`ordered` on 1.8+, no journal before).
- Add `options: [String: String]` to `ContainerVolume` (mapped from `VolumeConfiguration.options`) and display the `Journal` row in `VolumeDetailView` only when set.
- Unit tests for driver options of each mode (with and without size), `none` ignoring size, version gate, and volume mapping.

## 5. Reclaim Space alongside the runtime's hourly clean

- Add `OrchardError.cleanAlreadyInProgress(id:)` and classify `"clean already in progress"` on `>= 1.8` in `OrchardError.classifyCleanError(_:id:containerVersion:)`.
- Add `title` to `AppAlert` and `AlertCenter.notice(title:message:)` so `ContainerListService.cleanContainer` reports an overlapping clean as a notice rather than an error on 1.8.0+.
- Update Reclaim Space help text to note that container 1.8 and later trims running containers hourly on its own.
- Unit tests covering the error mapping and `ContainerListService` notice behavior.

## 6. Builder debug is opt-in

- Add **Build Debug** (`build.debug`) to `SystemSettingsView` alongside the other build properties (hidden on pre-1.8 installs without the property).
- Add `Container.isBuilder` and `Container.isBuilderDebugEnabled` reading `--debug` from `initProcess.arguments`, and show a warning banner in `ContainerDetailView` when the builder is running with debug enabled noting that its debug endpoints are reachable without authentication.
- Confirm Orchard never passes `--debug` on its own; add unit tests.

## 7. Check a network's subnet before creating it

- Add `InputValidation.networkSubnetError(_:)` enforcing `/30` or larger and first usable address in `10.0.0.0/8`, `172.16.0.0/12`, or `192.168.0.0/16`, stating which rule failed.
- Update `AddNetworkView` validation and subnet help text.
- Unit tests covering a public range, `/31`, `/32`, `/30`, and valid private subnets.

## Tasks

- [x] Pin container 1.8.0 / containerization 0.60.1 and confirm compose resolves; bump `supportedContainerVersion` to 1.8.0; add 1.8.0 cases to version gate tests
- [x] Refuse commits that would replace init or builder images (backend check before export + inline Commit sheet refusal + unit tests)
- [x] Flag world-readable kubeconfig in Clusters with one-click owner-only fix + unit tests
- [x] Add named volume journal mode & size under Advanced, 512 GiB help note, detail display + unit tests
- [x] Treat overlapping hourly clean as a notice on 1.8.0+, update Reclaim Space help + unit tests
- [x] Show `build.debug` in Settings and warn on running debug builder in detail + unit tests
- [x] Validate vmnet subnet rules in Add Network + unit tests
- [x] Build app and pass full `OrchardTests` suite (688 tests in 15 suites, including port 1 mapping check)
- [x] Update `CHANGELOG.md`, `README.md`, and `site/clusters.html`
- [ ] Retest on a 1.8.0 daemon (all tabs, build recreating builder without debug, export over existing file, commit, cluster create with workers, Write Kubeconfig, port 1 from Run form) — local host currently runs container 1.7.1
