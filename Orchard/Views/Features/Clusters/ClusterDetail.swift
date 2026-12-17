import SwiftUI
import AppKit

struct ClusterDetailView: View {
    @EnvironmentObject var clusterService: ClusterService
    @EnvironmentObject var containerListService: ContainerListService
    @EnvironmentObject var terminalLauncher: TerminalLauncher
    @EnvironmentObject var statsService: StatsService
    @EnvironmentObject var systemService: SystemService
    let clusterName: String
    @Binding var selectedTab: TabSelection
    @Binding var selectedContainer: String?
    @Binding var selectedContainers: Set<String>

    @State private var showLoadImageSheet = false
    @State private var showDeleteConfirmation = false
    /// Set briefly after a successful write-config so the button confirms in place.
    @State private var kubeconfigWritten = false
    @State private var copiedPath = false
    @State private var recreateSettings: ClusterRecreateSettings?

    private var awaitingCNI: Bool { clusterService.awaitingCNI.contains(clusterName) }

    private func isStranded(_ cluster: K8sCluster) -> Bool {
        ClusterService.isStranded(cluster, containerVersion: systemService.containerVersion)
    }

    private var cluster: K8sCluster? {
        clusterService.clusters(from: containerListService.containers)
            .first(where: { $0.name == clusterName })
    }

    var body: some View {
        if let cluster {
            VStack(spacing: 0) {
                header(cluster)

                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        KubeconfigPermissionsBanner()
                        // A stranded cluster's note already offers Recreate, so it stands in
                        // for the stopped note rather than repeat it.
                        let stranded = isStranded(cluster)
                        if stranded {
                            strandedBanner
                        }
                        if cluster.nodes.isEmpty {
                            noNodesBanner
                        } else if !cluster.isRunning {
                            if !stranded {
                                stoppedBanner
                            }
                        } else if awaitingCNI {
                            awaitingCNIBanner
                        }
                        // A stranded cluster can't be seen by the plugin at all, so its own
                        // banner covers this too.
                        if supportsLocalImages && !stranded && !cluster.nodes.isEmpty {
                            localImagesBanner(cluster)
                        }
                        if ClusterService.isUnlisted(
                            cluster, containerVersion: systemService.containerVersion,
                            storedConfigurationsLoaded: clusterService.storedConfigurationsLoaded) && !stranded {
                            unlistedBanner
                        }

                        VStack(alignment: .leading, spacing: 12) {
                            Text("Resource Usage")
                                .font(.headline)
                            ClusterStatsPanel(cluster: cluster)
                        }

                        nodesSection(cluster)
                        Spacer(minLength: 20)
                    }
                    .padding()
                }
            }
            .sheet(isPresented: $showLoadImageSheet) {
                LoadImageSheet(
                    clusterName: cluster.name,
                    nodes: supportsWorkers && cluster.nodes.count > 1 ? cluster.nodes : [])
            }
            .sheet(item: $recreateSettings) { settings in
                CreateClusterView(recreating: settings)
            }
            .onAppear {
                statsService.beginSampling()
                // The list can be hidden while this shows, so this keeps its banner current too.
                clusterService.beginCNIChecks()
                clusterService.refreshKubeconfigPermissions()
            }
            .onDisappear {
                statsService.endSampling()
                clusterService.endCNIChecks()
            }
            .confirmationDialog(
                "Delete '\(cluster.name)'? This permanently removes the cluster's node containers and any workloads running on them."
                    + (isStranded(cluster) ? " Apple container's cluster plugin can't see this cluster, so Orchard deletes its node containers directly." : ""),
                isPresented: $showDeleteConfirmation
            ) {
                Button("Delete Cluster", role: .destructive) {
                    Task { await clusterService.delete(name: cluster.name) }
                }
            }
        } else {
            Text("Cluster not found")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Header

    private func header(_ cluster: K8sCluster) -> some View {
        let busy = clusterService.busyClusters.contains(cluster.name)
        let stranded = isStranded(cluster)
        return HStack {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(cluster.name)
                        .font(.title2)
                        .fontWeight(.semibold)
                    Circle()
                        .fill(awaitingCNI ? Color.blue : cluster.isRunning ? Color.green : Color.gray)
                        .frame(width: 8, height: 8)
                        .help(awaitingCNI ? "Waiting for a CNI" : cluster.status.capitalized)
                }
                Text(ClusterService.subtitle(for: cluster))
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                if let created = cluster.stored?.creationDate {
                    Text("Created \(created.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            Spacer()

            HStack(spacing: 12) {
                if busy {
                    ProgressView().controlSize(.small)
                }
                if !cluster.isRunning || stranded {
                    Button("Recreate…") {
                        Task { recreateSettings = await clusterService.prepareRecreate(cluster) }
                    }
                    .buttonStyle(BorderedProminentButtonStyle())
                    .disabled(busy)
                }
                if cluster.isRunning {
                    Button("Terminal (kubectl)") {
                        terminalLauncher.openTerminal(runningCommand: ClusterService.kubectlTerminalCommand(cluster: cluster.name))
                    }
                    .buttonStyle(BorderedButtonStyle())
                    .disabled(busy)

                    Button(kubeconfigWritten ? "Kubeconfig ✓" : "Write Kubeconfig") {
                        Task {
                            if await clusterService.writeConfig(cluster: cluster.name) {
                                kubeconfigWritten = true
                                try? await Task.sleep(nanoseconds: 2_500_000_000)
                                kubeconfigWritten = false
                            }
                        }
                    }
                    .buttonStyle(BorderedButtonStyle())
                    .disabled(busy || kubeconfigWritten || stranded)
                    .help(stranded ? ClusterService.strandedHelp : "")

                    Button(copiedPath ? "Copied ✓" : "Copy Kubeconfig Path") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(ClusterService.kubeconfigPath, forType: .string)
                        copiedPath = true
                        Task {
                            try? await Task.sleep(nanoseconds: 2_500_000_000)
                            copiedPath = false
                        }
                    }
                    .buttonStyle(BorderedButtonStyle())
                    .help(ClusterService.kubeconfigPath)

                    // Container 1.7 removed load-image; Use local images replaces it.
                    if !supportsLocalImages {
                        Button("Load Image…") { showLoadImageSheet = true }
                            .buttonStyle(BorderedButtonStyle())
                            .disabled(busy || clusterService.isLoadingImage || stranded)
                            .help(stranded ? ClusterService.strandedHelp : "")
                    }
                }
                Button("Delete") { showDeleteConfirmation = true }
                    .buttonStyle(BorderedButtonStyle())
                    .tint(.red)
                    .disabled(busy)
            }
        }
        .padding()
        .background(Color(NSColor.controlBackgroundColor))
    }

    // MARK: - Nodes

    private func nodesSection(_ cluster: K8sCluster) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Nodes")
                .font(.headline)

            VStack(spacing: 0) {
                nodesHeader

                Divider()

                ForEach(cluster.nodes) { node in
                    nodeRow(node)
                    if node.id != cluster.nodes.last?.id {
                        Divider()
                            .padding(.leading, 12)
                    }
                }
            }
            .background(Color(NSColor.controlBackgroundColor))
            .cornerRadius(8)

            if cluster.nodes.count == 1 && !supportsWorkers {
                singleNodeBanner
            }
        }
    }

    private var supportsWorkers: Bool {
        ClusterService.supportsWorkerNodes(containerVersion: systemService.containerVersion)
    }

    private var supportsLocalImages: Bool {
        ClusterService.supportsSharedImageStore(containerVersion: systemService.containerVersion)
    }

    /// Whether the cluster sees this Mac's images (`--shared-image-store`, container 1.7). Only a
    /// create can turn it on, so a cluster without it is pointed at Recreate, whose sheet has
    /// the option.
    private func localImagesBanner(_ cluster: K8sCluster) -> some View {
        let shared = cluster.usesSharedImageStore
        return HStack(alignment: .top, spacing: 10) {
            SwiftUI.Image(systemName: shared ? "photo.stack" : "photo.stack.fill")
                .foregroundStyle(shared ? Color.green : Color.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(shared ? "Uses this Mac's images" : "Doesn't see this Mac's images")
                    .font(.subheadline).fontWeight(.medium)
                Text(shared
                     ? "The nodes pull from this Mac's image store, so a pod can run an image built or pulled in Orchard without a registry."
                     : "The nodes pull from registries only. To run images built or pulled in Orchard, recreate the cluster with Use local images on. Workloads in it are not kept.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if !shared {
                    Button("Recreate…") {
                        Task {
                            // Opened to turn the option on, so the sheet starts with it on.
                            var settings = await clusterService.prepareRecreate(cluster)
                            settings.sharedImageStore = true
                            recreateSettings = settings
                        }
                    }
                    .controlSize(.small)
                    .disabled(clusterService.busyClusters.contains(cluster.name))
                    .padding(.top, 4)
                }
            }
            Spacer()
        }
        .padding(12)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    /// Before 1.6.0 the plugin creates single-node clusters only. From 1.6.0 workers are
    /// chosen at create time, so a single node is a choice and the banner goes. Same banner
    /// style as the machine detail's init-system warning.
    private var singleNodeBanner: some View {
        HStack(alignment: .top, spacing: 10) {
            SwiftUI.Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("Single-node clusters only")
                    .font(.subheadline).fontWeight(.medium)
                Text("This version of Apple container's cluster plugin can't create worker nodes, so every cluster is one control-plane node that also runs workloads. Apple container 1.6.0 and later can add workers when a cluster is created.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
        .padding(12)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }

    /// A cluster created with no CNI (1.6.0) has NotReady nodes until the user installs one.
    /// That's the expected next step rather than a fault, so it reads as information, not as
    /// a warning. Goes once `ClusterService.refreshCNIReadiness` sees every node Ready.
    private var awaitingCNIBanner: some View {
        HStack(alignment: .top, spacing: 10) {
            SwiftUI.Image(systemName: "network")
                .foregroundStyle(.blue)
            VStack(alignment: .leading, spacing: 4) {
                Text("Waiting for a CNI")
                    .font(.subheadline).fontWeight(.medium)
                Text("This cluster was created without a CNI, so its nodes stay NotReady until you install one. Write Kubeconfig, then open Terminal (kubectl) and apply it with kubectl or Helm; this clears once the nodes are Ready.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Link("Custom CNI in Apple container's docs", destination: ClusterService.cniDocsURL)
                    .font(.caption)
            }
            Spacer()
        }
        .padding(12)
        .background(Color.blue.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }

    /// A cluster made before container 1.7 has no stored configuration, so the CLI's
    /// `cluster ls` doesn't list it, though its delete and write-config still find it by its
    /// containers. Information, not a fault.
    private var unlistedBanner: some View {
        HStack(alignment: .top, spacing: 10) {
            SwiftUI.Image(systemName: "info.circle")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text("Not listed by container cluster ls")
                    .font(.subheadline).fontWeight(.medium)
                Text("Made before Apple container 1.7, so the CLI has no record of its settings and `container cluster ls` leaves it out. Orchard shows it from its node containers, and Delete and Write Kubeconfig still work.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
        .padding(12)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    /// A cluster the clusters service has a record of whose node containers are all gone.
    private var noNodesBanner: some View {
        HStack(alignment: .top, spacing: 10) {
            SwiftUI.Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("No nodes")
                    .font(.subheadline).fontWeight(.medium)
                Text("Apple container has a record of this cluster, but its node containers are gone. Recreate creates it again with the Kubernetes version, CNI and workers it was made with, and container's default CPUs and memory, or Delete removes the record.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
        .padding(12)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }

    /// A cluster made by the `k8s` plugin before container 1.6.1, which the renamed plugin
    /// can't see. Same banner style as `stoppedBanner`.
    private var strandedBanner: some View {
        HStack(alignment: .top, spacing: 10) {
            SwiftUI.Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("Made by an older Apple container")
                    .font(.subheadline).fontWeight(.medium)
                Text("Apple container 1.6.1 renamed its Kubernetes plugin, and the renamed plugin can't see clusters made before it, so \(supportsLocalImages ? "writing the kubeconfig is" : "loading images and writing the kubeconfig are") off. Recreate deletes this cluster and creates it again with the same settings under the new plugin. Workloads and images loaded into it are not kept. Delete removes its node containers directly.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
        .padding(12)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }

    /// Container 1.5.0 removed `container k8s start` (apple/container#2290), so there is no
    /// Start to offer. Say so rather than leave a stopped cluster with no way forward.
    private var stoppedBanner: some View {
        HStack(alignment: .top, spacing: 10) {
            SwiftUI.Image(systemName: "stop.circle.fill")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text("This cluster is stopped")
                    .font(.subheadline).fontWeight(.medium)
                Text("Apple container can't restart a stopped cluster, so Recreate deletes it and creates it again with the same settings. Workloads and images loaded into it are not kept.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
        .padding(12)
        .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }

    private var nodesHeader: some View {
        HStack(spacing: 0) {
            headerCell("Node").frame(maxWidth: .infinity, alignment: .leading)
            headerCell("Role").frame(width: 110, alignment: .leading)
            headerCell("Status").frame(width: 80, alignment: .leading)
            headerCell("IP").frame(width: 120, alignment: .leading)
            headerCell("CPUs").frame(width: 50, alignment: .trailing)
            headerCell("Memory").frame(width: 80, alignment: .trailing)
            headerCell("Ports").frame(width: 110, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(NSColor.separatorColor).opacity(0.5))
    }

    private func headerCell(_ title: String) -> some View {
        Text(title)
            .font(.subheadline)
            .fontWeight(.medium)
    }

    private func nodeRow(_ node: K8sClusterNode) -> some View {
        let ports = node.container.configuration.publishedPorts
            .map { "\($0.hostPort)→\($0.containerPort)" }
            .joined(separator: ", ")
        return HStack(spacing: 0) {
            // Node name jumps to the backing container, like ContainerTable rows.
            Button(action: {
                // Clear any multi-selection first, or DetailContentView renders the
                // previous multi-container cards instead of this node.
                selectedContainers = [node.id]
                selectedContainer = node.id
                selectedTab = .containers
            }) {
                HStack {
                    SwiftUI.Image(systemName: "cube")
                        .foregroundStyle(node.isRunning ? .green : .gray)
                    Text(node.id)
                        .foregroundStyle(.blue)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            .help("Show this node in Containers")

            Group {
                if let role = node.role {
                    Text(role)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(.accentColor)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Capsule().fill(Color.accentColor.opacity(0.14)))
                } else {
                    Text("—").foregroundStyle(.secondary)
                }
            }
            .frame(width: 110, alignment: .leading)

            Text(node.container.status.capitalized)
                .foregroundStyle(node.isRunning ? .primary : .secondary)
                .frame(width: 80, alignment: .leading)

            Text(node.address?.strippingCIDRSuffix ?? "—")
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
                .frame(width: 120, alignment: .leading)

            Text("\(node.container.configuration.resources.cpus)")
                .font(.system(.body, design: .monospaced))
                .frame(width: 50, alignment: .trailing)

            Text(ByteFormat.memory(node.container.configuration.resources.memoryInBytes))
                .font(.system(.body, design: .monospaced))
                .frame(width: 80, alignment: .trailing)

            Text(ports.isEmpty ? "—" : ports)
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
                .lineLimit(1)
                .frame(width: 110, alignment: .trailing)
        }
        .font(.system(size: 12))
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

// MARK: - Load image sheet

/// Load one of Orchard's local images into the cluster's containerd, so cluster
/// workloads can reference images built or pulled outside the cluster.
private struct LoadImageSheet: View {
    @EnvironmentObject var clusterService: ClusterService
    @EnvironmentObject var imageService: ImageService
    @Environment(\.dismiss) private var dismiss
    let clusterName: String
    /// The nodes to offer as targets. Empty hides the choice and loads into every node: the
    /// cluster has one node, or the installed container predates `--node` (1.6.0).
    let nodes: [K8sClusterNode]

    @State private var selectedReference: String = ""
    @State private var allNodes = true
    @State private var selectedNodes: Set<String> = []

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Load Image into '\(clusterName)'")
                    .font(.title3).fontWeight(.semibold)
                Spacer()
            }
            .padding()
            .background(Color(NSColor.controlBackgroundColor))
            .overlay(Rectangle().frame(height: 1).foregroundStyle(Color(NSColor.separatorColor)), alignment: .bottom)

            VStack(alignment: .leading, spacing: 8) {
                if imageService.images.isEmpty {
                    Text("No local images. Pull or build an image first.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Text("The image is exported from the local store and imported into the cluster nodes' containerd, so pods can use it without a registry.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker("Image", selection: $selectedReference) {
                        ForEach(imageService.images, id: \.reference) { image in
                            Text(image.reference).tag(image.reference)
                        }
                    }
                    .labelsHidden()

                    if !nodes.isEmpty {
                        nodePicker
                    }
                }
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            HStack {
                if clusterService.isLoadingImage {
                    ProgressView().controlSize(.small)
                    Text("Loading image…").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Load Image") { load() }
                    .buttonStyle(.borderedProminent)
                    .disabled(selectedReference.isEmpty || clusterService.isLoadingImage || (!allNodes && selectedNodes.isEmpty))
                    .keyboardShortcut(.defaultAction)
            }
            .padding()
            .background(Color(NSColor.controlBackgroundColor))
            .overlay(Rectangle().frame(height: 1).foregroundStyle(Color(NSColor.separatorColor)), alignment: .top)
        }
        .frame(width: 460, height: nodes.isEmpty ? 260 : 420)
        .background(Color(NSColor.windowBackgroundColor))
        .onAppear {
            if selectedReference.isEmpty {
                selectedReference = imageService.images.first?.reference ?? ""
            }
        }
    }

    private var nodePicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Nodes").font(.headline)
                .padding(.top, 8)
            Picker("Nodes", selection: $allNodes) {
                Text("All nodes").tag(true)
                Text("Selected nodes").tag(false)
            }
            .labelsHidden()
            .pickerStyle(.radioGroup)

            if !allNodes {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(nodes) { node in
                            Toggle(isOn: Binding(
                                get: { selectedNodes.contains(node.id) },
                                set: { if $0 { selectedNodes.insert(node.id) } else { selectedNodes.remove(node.id) } }
                            )) {
                                HStack(spacing: 6) {
                                    Text(node.id)
                                    if let role = node.container.pluginRoleDisplay {
                                        Text(role).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .toggleStyle(.checkbox)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 160)
            }
        }
    }

    private func load() {
        Task {
            let loaded = await clusterService.loadImage(
                cluster: clusterName, reference: selectedReference,
                nodes: allNodes ? [] : nodes.map(\.id).filter(selectedNodes.contains))
            if loaded { await MainActor.run { dismiss() } }
        }
    }
}

/// Warning shown in Clusters when `~/.kube/config` is readable by other users on this Mac
/// (GHSA-wjrx-pwwp-2xw3). Offers one action to tighten permissions to 0600 without changing
/// anything until the user asks. Hidden when the file is owner-only or missing.
struct KubeconfigPermissionsBanner: View {
    @EnvironmentObject var clusterService: ClusterService

    var body: some View {
        if case .readableByOthers(let mode) = clusterService.kubeconfigPermissions {
            HStack(alignment: .top, spacing: 10) {
                SwiftUI.Image(systemName: "lock.open.trianglebadge.exclamationmark.fill")
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Kubeconfig is readable by other users")
                        .font(.subheadline).fontWeight(.medium)
                    Text("\(ClusterService.kubeconfigPath) has permissions \(KubeconfigPermissions.octalString(mode)) and holds cluster-admin credentials. Apple container releases before 1.8.0 wrote it world-readable; restricting it to owner-only (0600) keeps other accounts on this Mac from reading it.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Make Owner-Only") {
                        clusterService.restrictKubeconfigToOwner()
                    }
                    .controlSize(.small)
                    .padding(.top, 2)
                }
                Spacer()
            }
            .padding(12)
            .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
        }
    }
}
