import SwiftUI

struct DetailContentView: View {
    @EnvironmentObject var containerListService: ContainerListService
    @EnvironmentObject var imageService: ImageService
    @EnvironmentObject var composeService: ComposeService
    @EnvironmentObject var clusterService: ClusterService
    let selectedTab: TabSelection
    let selectedContainer: String?
    let selectedContainers: Set<String>
    let selectedImage: String?
    let selectedBuild: UUID?
    let selectedImages: Set<String>
    let selectedMount: String?
    let selectedMounts: Set<String>
    let selectedMachine: String?
    let selectedCluster: String?
    let selectedModel: String?
    let selectedSandbox: String?
    let selectedDNSDomain: String?
    let selectedDNSDomains: Set<String>
    let selectedNetwork: String?
    let selectedNetworks: Set<String>
    @Binding var selectedTabBinding: TabSelection
    @Binding var selectedContainerBinding: String?
    @Binding var selectedContainersBinding: Set<String>
    @Binding var selectedImagesBinding: Set<String>
    @Binding var selectedMountsBinding: Set<String>
    @Binding var selectedDNSDomainsBinding: Set<String>
    @Binding var selectedNetworksBinding: Set<String>
    @Binding var selectedNetworkBinding: String?
    @Binding var selectedClusterBinding: String?
    @Binding var selectedSandboxBinding: String?
    @Binding var selectedBuildBinding: UUID?

    var body: some View {
        switch selectedTab {
        case .containers:
            containerDetailView
        case .images:
            imageDetailView
        case .builds:
            BuildDetailView(
                buildID: selectedBuild,
                selectedTab: $selectedTabBinding,
                selectedContainer: $selectedContainerBinding,
                selectedImages: $selectedImagesBinding
            )
        case .mounts:
            mountDetailView
        case .volumes:
            VolumeDetailContent(
                selectedTab: $selectedTabBinding,
                selectedContainer: $selectedContainerBinding
            )
        case .machines:
            if let selectedMachine = selectedMachine {
                MachineDetailView(machineId: selectedMachine)
            } else {
                Text("Select a machine")
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        case .compose:
            if let selectedProject = composeService.selectedProject {
                ComposeProjectDetailView(
                    projectName: selectedProject,
                    selectedTab: $selectedTabBinding,
                    selectedContainer: $selectedContainerBinding,
                    selectedNetwork: $selectedNetworkBinding
                )
            } else {
                Text("Select a project")
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        case .clusters:
            if let node = clusterService.selectedNode,
               let container = containerListService.containers.first(where: { $0.configuration.id == node }) {
                ContainerDetailView(
                    container: container,
                    selectedTabBinding: $selectedTabBinding,
                    selectedNetwork: $selectedNetworkBinding,
                    selectedCluster: clusterLinkBinding,
                    selectedSandbox: $selectedSandboxBinding
                )
            } else if let selectedCluster = selectedCluster {
                ClusterDetailView(
                    clusterName: selectedCluster,
                    selectedTab: $selectedTabBinding,
                    selectedContainer: $selectedContainerBinding,
                    selectedContainers: $selectedContainersBinding
                )
            } else {
                VStack(spacing: 0) {
                    if clusterService.kubeconfigPermissions.isReadableByOthers {
                        KubeconfigPermissionsBanner()
                            .padding([.horizontal, .top])
                    }
                    Text("Select a cluster")
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        case .dns:
            if let selectedDNSDomain = selectedDNSDomain {
                DNSDetailView(
                    domain: selectedDNSDomain,
                    selectedTab: $selectedTabBinding,
                    selectedContainer: $selectedContainerBinding
                )
            } else {
                Text("Select a DNS domain")
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        case .networks:
            if let selectedNetwork = selectedNetwork {
                NetworkDetailView(
                    networkId: selectedNetwork,
                    selectedTab: $selectedTabBinding,
                    selectedContainer: $selectedContainerBinding
                )
            } else {
                Text("Select a network")
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        case .registries:
            RegistriesDetailView()
        case .systemLogs:
            VStack {
                Text("System Logs")
                    .font(.title)
                    .foregroundColor(.secondary)
                Text("Coming Soon")
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .dashboard:
            DashboardView(
                selectedTab: $selectedTabBinding,
                selectedContainer: $selectedContainerBinding
            )
        case .models:
            ModelDetailView(selectedModel: selectedModel)
        case .sandboxes:
            SandboxDetailView(selectedSandbox: selectedSandbox)
        }
    }

    @ViewBuilder
    private var containerDetailView: some View {
        if selectedContainers.count > 1 {
            MultiContainerCardsView(
                containerIds: selectedContainers,
                selectedContainersBinding: $selectedContainersBinding
            )
        } else {
            ForEach(containerListService.containers, id: \.configuration.id) { container in
                if selectedContainer == container.configuration.id {
                    ContainerDetailView(
                        container: container,
                        selectedTabBinding: $selectedTabBinding,
                        selectedNetwork: $selectedNetworkBinding,
                        selectedCluster: clusterLinkBinding,
                        selectedSandbox: $selectedSandboxBinding
                    )
                }
            }
        }
    }

    /// The cluster binding a container's "Show in Clusters" link writes to. Following it shows
    /// the cluster, even from its own node's detail in the Clusters tab.
    private var clusterLinkBinding: Binding<String?> {
        Binding(
            get: { selectedClusterBinding },
            set: {
                clusterService.selectedNode = nil
                selectedClusterBinding = $0
            })
    }

    @ViewBuilder
    private var imageDetailView: some View {
        
        if selectedImages.count > 1 {
            MultiImageCardsView(
                imageIds: selectedImages,
                selectedImagesBinding: $selectedImagesBinding
            )
        } else {
            ForEach(imageService.images, id: \.reference) { image in
            if selectedImage == image.reference {
                ContainerImageDetailView(
                    image: image,
                    selectedTab: $selectedTabBinding,
                    selectedContainer: $selectedContainerBinding,
                    selectedBuild: $selectedBuildBinding
                )
            }
        }
        }
    }

    @ViewBuilder
    private var mountDetailView: some View {
        
        if selectedMounts.count > 1 {
            MultiMountCardsView(
                mountIds: selectedMounts,
                selectedMountsBinding: $selectedMountsBinding
            )
        } else {
            ForEach(containerListService.allMounts, id: \.id) { mount in
            if selectedMount == mount.id {
                MountDetailView(
                    mount: mount,
                    selectedTab: $selectedTabBinding,
                    selectedContainer: $selectedContainerBinding
                )
            }
        }
        }
    }
}
