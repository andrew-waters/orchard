import SwiftUI
import AppKit

struct ContentView: View {
    @EnvironmentObject var systemService: SystemService
    @EnvironmentObject var containerInstallService: ContainerInstallService
    @EnvironmentObject var containerListService: ContainerListService
    @EnvironmentObject var imageService: ImageService
    @EnvironmentObject var dnsService: DNSService
    @EnvironmentObject var networkService: NetworkService
    @EnvironmentObject var volumeService: VolumeService
    @EnvironmentObject var diskPurgeService: DiskPurgeService
    @EnvironmentObject var builderService: BuilderService
    @EnvironmentObject var statsService: StatsService
    @EnvironmentObject var machineService: MachineService
    @EnvironmentObject var clusterService: ClusterService
    @EnvironmentObject var modelService: ModelService
    @EnvironmentObject var alertCenter: AlertCenter
    @EnvironmentObject var terminalLauncher: TerminalLauncher
    @EnvironmentObject var updater: UpdaterService
    @State private var selectedTab: TabSelection = .containers
    @State private var selectedContainer: String?
    @State private var selectedContainers: Set<String> = []
    @State private var selectedImage: String?
    @State private var selectedBuild: UUID?
    @State private var selectedImages: Set<String> = []
    @State private var selectedMount: String?
    @State private var selectedMounts: Set<String> = []
    @State private var selectedMachine: String?
    @State private var selectedCluster: String?
    @State private var pendingMachineSelection: String?
    @State private var selectedModel: String?
    @State private var selectedSandbox: String?
    @State private var selectedDNSDomain: String?
    @State private var selectedDNSDomains: Set<String> = []
    @State private var pendingDNSSelection: String?
    @State private var selectedNetwork: String?
    @State private var selectedNetworks: Set<String> = []
    @State private var pendingNetworkSelection: String?

    // Last selected items to restore state
    @State private var lastSelectedContainer: String?
    @State private var lastSelectedImage: String?
    @State private var lastSelectedMount: String?
    @State private var lastSelectedMachine: String?
    @State private var lastSelectedCluster: String?
    @State private var lastSelectedDNSDomain: String?
    @State private var lastSelectedNetwork: String?

    // Last selected tabs for each section
    @State private var lastSelectedImageTab: String = "overview"
    @State private var lastSelectedMountTab: String = "overview"

    @State private var searchText: String = ""
    @State private var showOnlyRunning: Bool = false
    @State private var showOnlyImagesInUse: Bool = false
    @State private var showOnlyMountsInUse: Bool = false
    @State private var showImageSearch: Bool = false
    @State private var showBuildImage: Bool = false
    @State private var showRunContainerSheet: Bool = false
    @State private var showAddDNSDomainSheet: Bool = false
    @State private var showAddNetworkSheet: Bool = false
    @State private var showAddMachineSheet: Bool = false
    @State private var showCreateClusterSheet: Bool = false
    @State private var commitTarget: CommitSheetTarget?
    @State private var pendingOwnedConfirmation: OwnedSandboxConfirmation?

    @State private var refreshTimer: Timer?
    @State private var initialLoadTask: Task<Void, Never>?

    @FocusState private var listFocusedTab: TabSelection?


    @State private var showingCommandPalette = false
    @State private var paletteEntries: [PaletteEntry] = []
    @State private var hostWindow: NSWindow?

    @Environment(\.openWindow) private var openWindow
    @Environment(\.openURL) private var openURL



    @ViewBuilder
    private var baseView: some View {
        Group {
            // Held through the whole install, not just until the binary lands: the status
            // turns to stopped while `installer` and the first start are still running, and
            // the Start screen would offer a start without the kernel the install fetches.
            if systemService.systemStatus == .notInstalled || containerInstallService.currentStep != nil {
                NotInstalledView()
            } else if systemService.systemStatus == .stopped {
                NotRunningView()
            } else if systemService.systemStatus == .newerVersion {
                NewerVersionView()
            } else if systemService.systemStatus == .unsupportedVersion {
                VersionIncompatibilityView()
            } else {
                MainInterfaceView(
                    selectedTab: $selectedTab,
                    selectedContainer: $selectedContainer,
                    selectedContainers: $selectedContainers,
                    selectedImage: $selectedImage,
                    selectedBuild: $selectedBuild,
                    selectedImages: $selectedImages,
                    selectedMount: $selectedMount,
                    selectedMounts: $selectedMounts,
                    selectedMachine: $selectedMachine,
                    selectedCluster: $selectedCluster,
                    selectedModel: $selectedModel,
                    selectedSandbox: $selectedSandbox,
                    selectedDNSDomain: $selectedDNSDomain,
                    selectedDNSDomains: $selectedDNSDomains,
                    selectedNetwork: $selectedNetwork,
                    selectedNetworks: $selectedNetworks,
                    lastSelectedContainer: $lastSelectedContainer,
                    lastSelectedImage: $lastSelectedImage,
                    lastSelectedMount: $lastSelectedMount,
                    lastSelectedMachine: $lastSelectedMachine,
                    lastSelectedCluster: $lastSelectedCluster,
                    lastSelectedDNSDomain: $lastSelectedDNSDomain,
                    lastSelectedNetwork: $lastSelectedNetwork,
                    lastSelectedImageTab: $lastSelectedImageTab,
                    lastSelectedMountTab: $lastSelectedMountTab,
                    searchText: $searchText,
                    showOnlyRunning: $showOnlyRunning,
                    showOnlyImagesInUse: $showOnlyImagesInUse,
                    showOnlyMountsInUse: $showOnlyMountsInUse,
                    showImageSearch: $showImageSearch,
                    showBuildImage: $showBuildImage,
                    showRunContainerSheet: $showRunContainerSheet,
                    showAddDNSDomainSheet: $showAddDNSDomainSheet,
                    showAddNetworkSheet: $showAddNetworkSheet,
                    showAddMachineSheet: $showAddMachineSheet,
                    showCreateClusterSheet: $showCreateClusterSheet,
                    listFocusedTab: _listFocusedTab,
                    windowTitle: "Orchard"
                )
                .navigationTitle("")
                .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
            }
        }
    }

    private func applyServiceSyncHandlers(to view: some View) -> some View {
        view
            .onChange(of: containerListService.containers) { oldContainers, newContainers in
                if selectedContainer == nil && !newContainers.isEmpty && selectedTab == .containers {
                    selectedContainer = newContainers[0].configuration.id
                    selectedContainers = [newContainers[0].configuration.id]
                }
                // Sandboxes and clusters derive from the container list, so their
                // first-item auto-select must also react here, not just on tab switch.
                let sandboxes = detectSandboxes(containers: newContainers, networks: networkService.networks)
                if selectedTab == .sandboxes,
                   selectedSandbox == nil || !sandboxes.contains(where: { $0.id == selectedSandbox }) {
                    selectedSandbox = sandboxes.first?.id
                }
                clusterService.containersChanged(newContainers)
                let clusters = clusterService.clusters(from: newContainers)
                if selectedTab == .clusters,
                   selectedCluster == nil || !clusters.contains(where: { $0.name == selectedCluster }) {
                    selectedCluster = clusters.first?.name
                }
                let existingIds = Set(newContainers.map { $0.configuration.id })
                let pruned = selectedContainers.intersection(existingIds)
                if pruned != selectedContainers {
                    selectedContainers = pruned
                }
            }
            .onChange(of: imageService.images) { oldImages, newImages in
                // No auto-selection here. `newImages[0]` is the daemon's first image, not the
                // first row of a list that sorts and filters in the view, so this picked a row
                // from the middle of it. ImagesListView claims its own first shown row, and
                // `selectedImage` syncs into `selectedImages` below, so the highlight follows.
                let existingIds = Set(newImages.map { $0.reference })
                let pruned = selectedImages.intersection(existingIds)
                if pruned != selectedImages {
                    selectedImages = pruned
                }
            }
            .onChange(of: containerListService.allMounts) { oldMounts, newMounts in
                if selectedMount == nil && !newMounts.isEmpty && selectedTab == .mounts {
                    selectedMount = newMounts[0].id
                    selectedMounts = [newMounts[0].id]
                }
                let existingIds = Set(newMounts.map { $0.id })
                let pruned = selectedMounts.intersection(existingIds)
                if pruned != selectedMounts {
                    selectedMounts = pruned
                }
            }
            .onChange(of: dnsService.dnsDomains) { oldDomains, newDomains in
                if let pending = pendingDNSSelection, newDomains.contains(where: { $0.domain == pending }) {
                    selectedDNSDomain = pending
                    selectedDNSDomains = [pending]
                    lastSelectedDNSDomain = pending
                    listFocusedTab = .dns
                    pendingDNSSelection = nil
                } else if selectedDNSDomain == nil && pendingDNSSelection == nil && !newDomains.isEmpty && selectedTab == .dns {
                    selectedDNSDomain = newDomains[0].domain
                    selectedDNSDomains = [newDomains[0].domain]
                }
                let existingIds = Set(newDomains.map { $0.domain })
                let pruned = selectedDNSDomains.intersection(existingIds)
                if pruned != selectedDNSDomains {
                    selectedDNSDomains = pruned
                }
            }
            .onChange(of: networkService.networks) { oldNetworks, newNetworks in
                if let pending = pendingNetworkSelection, newNetworks.contains(where: { $0.id == pending }) {
                    selectedNetwork = pending
                    selectedNetworks = [pending]
                    lastSelectedNetwork = pending
                    listFocusedTab = .networks
                    pendingNetworkSelection = nil
                } else if selectedNetwork == nil && pendingNetworkSelection == nil && !newNetworks.isEmpty && selectedTab == .networks {
                    selectedNetwork = newNetworks[0].id
                    selectedNetworks = [newNetworks[0].id]
                }
                let existingIds = Set(newNetworks.map { $0.id })
                let pruned = selectedNetworks.intersection(existingIds)
                if pruned != selectedNetworks {
                    selectedNetworks = pruned
                }
            }
            .onChange(of: machineService.machines) { _, newMachines in
                if let pending = pendingMachineSelection, newMachines.contains(where: { $0.id == pending }) {
                    selectedMachine = pending
                    lastSelectedMachine = pending
                    listFocusedTab = .machines
                    pendingMachineSelection = nil
                } else if selectedMachine == nil && pendingMachineSelection == nil && !newMachines.isEmpty {
                    selectedMachine = newMachines[0].id
                } else if let current = selectedMachine, !newMachines.contains(where: { $0.id == current }) {
                    selectedMachine = newMachines.first?.id
                }
            }
    }

    private func applySelectionSyncHandlers(to view: some View) -> some View {
        view
            .onChange(of: selectedContainers) { _, newSet in
                if newSet.isEmpty {
                    if selectedContainer != nil { selectedContainer = nil }
                } else if let current = selectedContainer, newSet.contains(current) {
                } else {
                    selectedContainer = newSet.first
                }
            }
            .onChange(of: selectedContainer) { _, newValue in
                if let id = newValue {
                    if !selectedContainers.contains(id) {
                        selectedContainers = [id]
                    }
                } else {
                    if !selectedContainers.isEmpty {
                        selectedContainers = []
                    }
                }
            }
            .onChange(of: selectedImages) { _, newSet in
                if newSet.isEmpty {
                    if selectedImage != nil { selectedImage = nil }
                } else if let current = selectedImage, newSet.contains(current) {
                } else {
                    selectedImage = newSet.first
                }
            }
            .onChange(of: selectedImage) { _, newValue in
                if let id = newValue {
                    if !selectedImages.contains(id) {
                        selectedImages = [id]
                    }
                } else {
                    if !selectedImages.isEmpty {
                        selectedImages = []
                    }
                }
            }
            .onChange(of: selectedMounts) { _, newSet in
                if newSet.isEmpty {
                    if selectedMount != nil { selectedMount = nil }
                } else if let current = selectedMount, newSet.contains(current) {
                } else {
                    selectedMount = newSet.first
                }
            }
            .onChange(of: selectedMount) { _, newValue in
                if let id = newValue {
                    if !selectedMounts.contains(id) {
                        selectedMounts = [id]
                    }
                } else {
                    if !selectedMounts.isEmpty {
                        selectedMounts = []
                    }
                }
            }
            .onChange(of: selectedDNSDomains) { _, newSet in
                if newSet.isEmpty {
                    if selectedDNSDomain != nil { selectedDNSDomain = nil }
                } else if let current = selectedDNSDomain, newSet.contains(current) {
                } else {
                    selectedDNSDomain = newSet.first
                }
            }
            .onChange(of: selectedDNSDomain) { _, newValue in
                if let id = newValue {
                    if !selectedDNSDomains.contains(id) {
                        selectedDNSDomains = [id]
                    }
                } else {
                    if !selectedDNSDomains.isEmpty {
                        selectedDNSDomains = []
                    }
                }
            }
            .onChange(of: selectedNetworks) { _, newSet in
                if newSet.isEmpty {
                    if selectedNetwork != nil { selectedNetwork = nil }
                } else if let current = selectedNetwork, newSet.contains(current) {
                } else {
                    selectedNetwork = newSet.first
                }
            }
            .onChange(of: selectedNetwork) { _, newValue in
                if let id = newValue {
                    if !selectedNetworks.contains(id) {
                        selectedNetworks = [id]
                    }
                } else {
                    if !selectedNetworks.isEmpty {
                        selectedNetworks = []
                    }
                }
            }
    }

    private func applyNotificationHandlers(to view: some View) -> some View {
        view
            .onReceive(
                NotificationCenter.default.publisher(for: NSNotification.Name("NavigateToContainer"))
            ) { notification in
                if let containerId = notification.object as? String {
                    selectedTab = TabSelection.containers
                    selectedContainer = containerId
                    selectedContainers = [containerId]
                }
            }
            .onReceive(
                NotificationCenter.default.publisher(for: NSNotification.Name("NavigateToImage"))
            ) { notification in
                if let imageReference = notification.object as? String {
                    selectedTab = TabSelection.images
                    selectedImage = imageReference
                }
            }
            .onReceive(
                NotificationCenter.default.publisher(for: NSNotification.Name("NavigateToMount"))
            ) { notification in
                if let mountId = notification.object as? String {
                    selectedTab = TabSelection.mounts
                    selectedMount = mountId
                }
            }
            .onReceive(
                NotificationCenter.default.publisher(for: NSNotification.Name("NavigateToMachine"))
            ) { notification in
                if let machineId = notification.object as? String {
                    pendingMachineSelection = machineId
                    selectedTab = TabSelection.machines
                    if machineService.machines.contains(where: { $0.id == machineId }) {
                        selectedMachine = machineId
                        lastSelectedMachine = machineId
                        listFocusedTab = .machines
                        pendingMachineSelection = nil
                    }
                    Task {
                        await machineService.load(showLoading: false)
                    }
                }
            }
            .onReceive(
                NotificationCenter.default.publisher(for: NSNotification.Name("NavigateToDNSDomain"))
            ) { notification in
                if let domainName = notification.object as? String {
                    pendingDNSSelection = domainName
                    selectedTab = TabSelection.dns
                    if dnsService.dnsDomains.contains(where: { $0.domain == domainName }) {
                        selectedDNSDomain = domainName
                        selectedDNSDomains = [domainName]
                        lastSelectedDNSDomain = domainName
                        listFocusedTab = .dns
                        pendingDNSSelection = nil
                    }
                    Task {
                        await dnsService.load(showLoading: false)
                    }
                }
            }
            .onReceive(
                NotificationCenter.default.publisher(for: NSNotification.Name("NavigateToNetwork"))
            ) { notification in
                if let networkId = notification.object as? String {
                    pendingNetworkSelection = networkId
                    selectedTab = TabSelection.networks
                    if networkService.networks.contains(where: { $0.id == networkId }) {
                        selectedNetwork = networkId
                        selectedNetworks = [networkId]
                        lastSelectedNetwork = networkId
                        listFocusedTab = .networks
                        pendingNetworkSelection = nil
                    }
                    Task {
                        await networkService.load(showLoading: false)
                    }
                }
            }
            .onReceive(
                NotificationCenter.default.publisher(for: NSNotification.Name("NavigateToVolume"))
            ) { notification in
                if let name = notification.object as? String {
                    selectedTab = .volumes
                    listFocusedTab = .volumes
                    Task {
                        // A volume not listed yet (a link followed at launch, one just made)
                        // is selected once a load lists it.
                        if !volumeService.volumes.contains(where: { $0.name == name }) {
                            await volumeService.load(showLoading: false)
                        }
                        volumeService.selection = [name]
                    }
                }
            }
    }

    var body: some View {
        applyNotificationHandlers(
            to: applySelectionSyncHandlers(
                to: applyServiceSyncHandlers(to: baseView)
            )
        )
        // Pin an explicit ideal size so the window opens at 1200×800 instead of sizing to the
        // content's (tall) ideal height, which otherwise overflows the screen. `.topLeading`
        // keeps the content anchored - a default (centre-aligned) fill frame shifts it.
        .frame(minWidth: 900, idealWidth: 1200, maxWidth: .infinity,
               minHeight: 550, idealHeight: 800, maxHeight: .infinity,
               alignment: .topLeading)
        .alert(
            alertCenter.current?.title ?? AppAlert.defaultErrorTitle,
            isPresented: Binding(
                get: { alertCenter.isPresenting },
                set: { presented in if !presented { alertCenter.dismiss() } }
            ),
            presenting: alertCenter.current
        ) { alert in
            Button("OK", role: .cancel) { alertCenter.dismiss() }
            ForEach(alert.extraButtons) { button in
                Button(button.text, role: .confirm) { if let url = button.url { openURL(url) } }
            }
        } message: { alert in
            Text(alert.message)
        }
        .ownedSandboxConfirmation($pendingOwnedConfirmation)
        .tracksWindowFullScreen()
        .background(WindowAccessor { window in
            if hostWindow !== window { hostWindow = window }
            if let window { MainWindows.register(window) }
        })
        .overlay {
            if showingCommandPalette {
                CommandPaletteView(
                    entries: paletteEntries,
                    hostWindow: hostWindow,
                    onAction: handlePaletteAction,
                    onDismiss: { showingCommandPalette = false }
                )
            }
        }
        .sheet(item: $commitTarget) { target in
            CommitContainerView(containerId: target.id)
        }
        .onReceive(
            NotificationCenter.default.publisher(for: NSNotification.Name("ToggleCommandPalette"))
        ) { _ in
            toggleCommandPalette()
        }
        .onOpenURL { url in
            guard let link = DeepLink.parse(url) else { return }
            switch link {
            case .tab(let tab):
                selectedTab = tab
            // Resource links reuse the navigation notifications the menu bar
            // and command palette already post, so pending-selection handling
            // (a target not yet in a freshly loaded list) comes for free.
            case .container(let id):
                NotificationCenter.default.post(name: NSNotification.Name("NavigateToContainer"), object: id)
            case .image(let reference):
                NotificationCenter.default.post(name: NSNotification.Name("NavigateToImage"), object: reference)
            case .mount(let id):
                NotificationCenter.default.post(name: NSNotification.Name("NavigateToMount"), object: id)
            case .machine(let id):
                NotificationCenter.default.post(name: NSNotification.Name("NavigateToMachine"), object: id)
            case .dnsDomain(let domain):
                NotificationCenter.default.post(name: NSNotification.Name("NavigateToDNSDomain"), object: domain)
            case .network(let id):
                NotificationCenter.default.post(name: NSNotification.Name("NavigateToNetwork"), object: id)
            case .volume(let name):
                NotificationCenter.default.post(name: NSNotification.Name("NavigateToVolume"), object: name)
            }
        }
        .onAppear {
            // Default tab is already set to containers
        }

        .task {
            if initialLoadTask == nil {
                initialLoadTask = Task {
                    await performInitialLoad()
                    initialLoadTask = nil
                }
            }
            startRefreshTimer()
        }
        // The timer's lifetime must match the window, not one branch of `baseView`:
        // tearing it down from MainInterfaceView.onDisappear killed polling the moment
        // the system stopped and NotRunningView swapped in, so an external
        // `container system start` was never noticed (#100).
        .onDisappear {
            stopRefreshTimer()
        }
        .onChange(of: selectedTab) { _, _ in
            // The filter box is shared across tabs; a query typed in one tab would
            // otherwise silently filter the next.
            searchText = ""
        }
        .onChange(of: systemService.systemStatus) { _, newStatus in
            if newStatus == .running {
                if initialLoadTask == nil {
                    initialLoadTask = Task {
                        await performInitialLoad()
                        initialLoadTask = nil
                    }
                }
                startRefreshTimer()
            }
        }
    }


    private func toggleCommandPalette() {
        if showingCommandPalette {
            showingCommandPalette = false
        } else {
            // The toggle notification is broadcast to every scene, so only the key
            // window's ContentView may respond - otherwise each open main window
            // (and its key monitor) would toggle at once.
            if let hostWindow, !hostWindow.isKeyWindow { return }
            // Snapshot the catalog on open so the 5s background refresh can't reshuffle
            // results under the cursor while the palette is up.
            paletteEntries = buildPaletteEntries()
            showingCommandPalette = true
        }
    }

    private func buildPaletteEntries() -> [PaletteEntry] {
        CommandPaletteCatalog.entries(
            containers: containerListService.containers,
            images: imageService.images,
            mounts: containerListService.allMounts,
            machines: machineService.machines,
            clusters: clusterService.clusters(from: containerListService.containers),
            providers: modelService.providers,
            sandboxes: detectSandboxes(
                containers: containerListService.containers,
                networks: networkService.networks),
            dnsDomains: dnsService.dnsDomains,
            networks: networkService.networks,
            volumes: volumeService.volumes,
            systemRunning: systemService.systemStatus == .running,
            supportsCommit: supportsContainerCommit(containerVersion: systemService.containerVersion))
    }

    private func handlePaletteAction(_ action: PaletteAction) {
        switch action {
        case .navigate(let tab):
            selectedTab = tab

        case .selectContainer(let id):
            selectedTab = .containers
            selectedContainer = id
            selectedContainers = [id]
            lastSelectedContainer = id
        case .selectImage(let reference):
            selectedTab = .images
            selectedImage = reference
            selectedImages = [reference]
            lastSelectedImage = reference
        case .selectMount(let id):
            selectedTab = .mounts
            selectedMount = id
            selectedMounts = [id]
            lastSelectedMount = id
        case .selectMachine(let id):
            NotificationCenter.default.post(name: NSNotification.Name("NavigateToMachine"), object: id)
        case .selectCluster(let name):
            selectedTab = .clusters
            clusterService.selectedNode = nil
            selectedCluster = name
            lastSelectedCluster = name
        case .selectModel(let id):
            selectedTab = .models
            selectedModel = id
        case .selectSandbox(let id):
            selectedTab = .sandboxes
            selectedSandbox = id
        case .selectDNSDomain(let domain):
            NotificationCenter.default.post(name: NSNotification.Name("NavigateToDNSDomain"), object: domain)
        case .selectNetwork(let id):
            NotificationCenter.default.post(name: NSNotification.Name("NavigateToNetwork"), object: id)
        case .selectVolume(let name):
            NotificationCenter.default.post(name: NSNotification.Name("NavigateToVolume"), object: name)

        // Creation sheets are attached inside each tab's list view, so land on the tab
        // first - the sheet then presents as the list mounts.
        case .showRunContainerSheet:
            selectedTab = .containers
            showRunContainerSheet = true
        case .showImageSearch:
            selectedTab = .images
            showImageSearch = true
        case .showBuildImage:
            selectedTab = .builds
            showBuildImage = true
        case .showAddDNSDomainSheet:
            selectedTab = .dns
            showAddDNSDomainSheet = true
        case .showAddNetworkSheet:
            selectedTab = .networks
            showAddNetworkSheet = true
        case .showCreateVolumeSheet:
            selectedTab = .volumes
            volumeService.presentsCreateSheet = true
        case .showPruneVolumes:
            selectedTab = .volumes
            // Before presenting, so the sheet's first frame isn't last time's list.
            diskPurgeService.reset()
            volumeService.presentsPruneSheet = true
        case .showAddMachineSheet:
            selectedTab = .machines
            showAddMachineSheet = true
        case .showCreateClusterSheet:
            selectedTab = .clusters
            showCreateClusterSheet = true

        case .startSystem:
            Task { await systemService.startSystem() }
        case .stopSystem:
            Task { await systemService.stopSystem() }
        case .restartSystem:
            Task { await systemService.restartSystem() }
        case .refreshAll:
            Task { await performInitialLoad() }
        case .startBuilder:
            Task { await builderService.startBuilder() }
        case .stopBuilder:
            Task { await builderService.stopBuilder() }
        case .setRecommendedKernel:
            Task { await systemService.setRecommendedKernel() }
        case .checkForUpdates:
            updater.checkForUpdates()

        case .startContainer(let id):
            Task { await containerListService.startContainer(id) }
        case .stopContainer(let id):
            let targets = containerListService.containers.filter { $0.configuration.id == id }
            OwnedSandboxConfirmation.run(.stop, containers: targets, pending: $pendingOwnedConfirmation) {
                Task { await containerListService.stopContainer(id) }
            }
        case .openContainerLogs(let id):
            openWindow(id: "logs", value: LogTarget.container(id))
        case .openContainerTerminal(let id):
            terminalLauncher.openTerminal(for: id)
        case .showCommitContainerSheet(let id):
            commitTarget = CommitSheetTarget(id: id)
        case .bootMachine(let id):
            Task { await machineService.boot(id) }
        case .stopMachine(let id):
            Task { await machineService.stop(id) }
        case .openMachineLogs(let id):
            openWindow(id: "logs", value: LogTarget.machine(id))
        }
    }

    private func performInitialLoad() async {
        await systemService.checkSystemStatus()

        // If the system is stopped or incompatible, don't hammer the XPC services
        // with loading calls. They will just fail and show dialogs.
        if systemService.systemStatus != .running {
            return
        }

        // Load stats first for immediate display
        await statsService.load(showLoading: true)
        await systemService.loadSystemDiskUsage(showLoading: true)

        await containerListService.loadContainers(showLoading: true)
        await imageService.load()
        await builderService.loadBuilders()

        await dnsService.load(showLoading: true)
        await networkService.load(showLoading: true)
        await volumeService.load(showLoading: true)
        await machineService.load(showLoading: true)
        await clusterService.probePluginAvailability()
        await modelService.load(showLoading: true)
    }

    private func startRefreshTimer() {
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { _ in
            Task { @MainActor in
                // A start/stop/restart owns `systemStatus` while it's in flight, as in the
                // menu bar's refresh.
                guard !systemService.isSystemLoading else { return }
                await systemService.checkSystemStatus()
                guard systemService.systemStatus == .running else { return }
                await containerListService.loadContainers(showLoading: false)
                await imageService.load()
                await builderService.loadBuilders()
                await dnsService.load(showLoading: false)
                await networkService.load(showLoading: false)
                await volumeService.load(showLoading: false, readsContainers: selectedTab == .volumes)
                await machineService.load(showLoading: false)
                await modelService.refreshTick()
            }
        }
    }

    private func stopRefreshTimer() {
        refreshTimer?.invalidate()
        refreshTimer = nil
    }

}
