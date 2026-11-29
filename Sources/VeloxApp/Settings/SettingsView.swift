import AppKit
import SwiftUI
import UniformTypeIdentifiers
import VeloxCore

/// The settings window: a Docker Desktop-style sidebar with General, Resources,
/// and File Sharing panes, backed by the persisted `VeloxConfig`. Edits write
/// through to ~/.velox/config.json; resource changes surface a "restart engine"
/// banner, while Resource Saver settings apply live.
struct SettingsView: View {
    @Environment(EngineController.self) private var engine
    @State private var selection: Pane = .general

    enum Pane: String, CaseIterable, Identifiable {
        case general, resources, fileSharing
        var id: String { rawValue }
        var title: String {
            switch self {
            case .general: return "General"
            case .resources: return "Resources"
            case .fileSharing: return "File Sharing"
            }
        }
        var icon: String {
            switch self {
            case .general: return "gearshape"
            case .resources: return "cpu"
            case .fileSharing: return "folder"
            }
        }
    }

    var body: some View {
        @Bindable var engine = engine
        NavigationSplitView {
            List(Pane.allCases, selection: $selection) { pane in
                Label(pane.title, systemImage: pane.icon).tag(pane)
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 200, max: 240)
            .safeAreaInset(edge: .bottom) {
                HStack(spacing: 6) {
                    Image(systemName: "shippingbox.fill").foregroundStyle(.tint)
                    Text("Velox \(Versions.velox)").foregroundStyle(.secondary)
                    Spacer()
                }
                .font(.callout)
                .padding(.horizontal, 12).padding(.vertical, 10)
            }
        } detail: {
            Group {
                switch selection {
                case .general:     GeneralPane(config: $engine.config)
                case .resources:   ResourcesPane(config: $engine.config)
                case .fileSharing: FileSharingPane(config: $engine.config)
                }
            }
            .frame(minWidth: 420, maxWidth: .infinity, minHeight: 460, maxHeight: .infinity)
        }
        .toolbar(removing: .sidebarToggle)
        .navigationTitle(selection.title)
        .frame(minWidth: 700, idealWidth: 720, minHeight: 520, idealHeight: 560)
        .onChange(of: engine.config) { engine.applyRuntimeConfig() }
        .background(CloseOnlyWindowButtons())
    }
}

private struct CloseOnlyWindowButtons: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { configure(view.window) }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        DispatchQueue.main.async { configure(view.window) }
    }

    private func configure(_ window: NSWindow?) {
        guard let window else { return }

        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
    }
}

// MARK: - General

private struct GeneralPane: View {
    @Binding var config: VeloxConfig
    @Environment(EngineController.self) private var engine
    @State private var activeContext: String?

    var body: some View {
        Form {
            Section {
                Toggle("Launch Velox at login", isOn: $config.launchAtLogin)
                    .onChange(of: config.launchAtLogin) { _, enabled in LoginItem.set(enabled) }
            } header: {
                Text("Startup")
            } footer: {
                Text("Keeps the engine available from the menu bar.")
            }

            Section {
                Toggle("Notify when a container crashes", isOn: $config.notifyOnCrash)
            } header: {
                Text("Notifications")
            } footer: {
                Text("Alerts when a container exits with an error.")
            }

            MachinesSettingsSection(config: $config)

            Section {
                Toggle("Check for updates on startup", isOn: $config.checkUpdatesOnStartup)
                LabeledContent("Status") { updateControls }
                if engine.availableUpdate?.isUpdateAvailable == true,
                   let urlString = engine.availableUpdate?.releaseURL,
                   let url = URL(string: urlString) {
                    Link("View release notes", destination: url)
                }
            } header: {
                Text("Software Updates")
            } footer: {
                Text("Installed from GitHub Releases.")
            }

            Section {
                LabeledContent("Active context", value: activeContext ?? "—")
                Button("Use Velox context") {
                    engine.switchToVeloxContext()
                    activeContext = "velox"
                }
                .disabled(activeContext == "velox")
            } header: {
                Text("Docker CLI")
            } footer: {
                Text("Points `docker` at Velox in every terminal.")
            }

            ContainerDNSSection(config: $config)

            Section("About") {
                LabeledContent("Velox", value: Versions.velox)
                LabeledContent("Kernel", value: Versions.kernelVersion)
                LabeledContent("Docker Engine", value: Versions.dockerVersion)
                LabeledContent("Diagnostics") {
                    Button("Copy") { copyDiagnostics() }
                        .help("Copies versions, engine state, config, and the engine-log tail — paste into a bug report")
                }
            }
        }
        .formStyle(.grouped)
        .task { activeContext = await engine.activeDockerContext() }
    }

    /// Everything a useful bug report needs, one paste: versions, host, engine
    /// state + allocation, and the last 40 engine-log lines.
    private func copyDiagnostics() {
        var lines = [
            "Velox \(Versions.velox) — kernel \(Versions.kernelVersion), docker \(Versions.dockerVersion)",
            "macOS \(ProcessInfo.processInfo.operatingSystemVersionString)",
            "Engine: \(engine.state.label)"
                + (engine.startedAt.map { " (started \($0.formatted(date: .abbreviated, time: .standard)))" } ?? ""),
            "Config: \(engine.config.cpuCount) CPU · \(engine.config.memoryGiB) GiB RAM · "
                + "\(engine.config.diskGiB) GiB disk · \(engine.config.swapGiB) GiB swap · "
                + "saver \(engine.config.resourceSaverEnabled ? "on" : "off")",
            "",
            "— engine log (last 40 lines) —",
        ]
        lines += engine.engineLog.lines.suffix(40).map(\.text)
        RowActions.copy(lines.joined(separator: "\n"))
    }

    /// The right-hand control of the "Status" row: either an up-to-date / check
    /// affordance, or the available-update message plus an Update Now button.
    @ViewBuilder
    private var updateControls: some View {
        HStack(spacing: 8) {
            if engine.availableUpdate?.isUpdateAvailable == true {
                Text(engine.updateMessage ?? "Update available")
                    .foregroundStyle(.secondary)
                Button(engine.updateInProgress ? "Updating…" : "Update Now") {
                    engine.applyUpdate()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(engine.updateInProgress)
            } else {
                Text(engine.updateMessage ?? "Up to date")
                    .foregroundStyle(.secondary)
                Button(engine.checkingForUpdate ? "Checking…" : "Check Now") {
                    Task { await engine.checkForUpdates() }
                }
                .controlSize(.small)
                .disabled(engine.checkingForUpdate || engine.updateInProgress)
            }
        }
    }
}

/// "Container DNS names": `/etc/resolver/velox.local` → the app's loopback responder. Applies
/// live (`EngineController.applyRuntimeConfig`); the status is read on appear and after each
/// apply, never polled.
private struct ContainerDNSSection: View {
    @Binding var config: VeloxConfig
    @Environment(EngineController.self) private var engine

    var body: some View {
        let status = engine.containerDNS
        Section {
            Toggle("Container DNS names", isOn: $config.containerDNSNames)
            LabeledContent("Resolver") {
                HStack(spacing: 8) {
                    if status.applying { ProgressView().controlSize(.small) }
                    Text(resolverText(status)).foregroundStyle(.secondary)
                    if showsRetry(status) {
                        Button(config.containerDNSNames ? "Install" : "Remove") {
                            engine.retryContainerDNS()
                        }
                    }
                }
            }
            .help(ResolverPlan.filePath)
            LabeledContent("Responder") {
                Text(status.responderBound ? "Running" : status.waiting ? "In velox start" : "Unavailable")
                    .foregroundStyle(.secondary)
            }
            .help("127.0.0.1:\(NamedAccess.dnsPort)")
        } header: {
            Text("Network")
        } footer: {
            Text("Resolves *.\(NamedAccess.domain).")
        }
        .task { await engine.refreshContainerDNSStatus() }
    }

    private func resolverText(_ status: EngineController.ContainerDNSStatus) -> String {
        if status.applying { return "Applying…" }
        // The last apply couldn't carry out the setting (helper declined or unreachable):
        // say so while the file still disagrees; Retry stays beside it.
        if status.failed, showsRetry(status) { return "Failed" }
        switch status.resolver {
        case .matches: return "Installed"
        case .stale:   return "Points elsewhere"
        case .absent:  return "Not installed"
        }
    }

    private func showsRetry(_ status: EngineController.ContainerDNSStatus) -> Bool {
        guard !status.applying else { return false }
        let wanted: ResolverPlan.FileState = config.containerDNSNames ? .matches : .absent
        return status.resolver != wanted
    }
}

/// Settings → General → Virtual Machines: the quit policy (`QuitPlan.Policy`, applied live at
/// quit time — never part of `bootSignature`) and where the New VM sheet starts. Both are plain
/// `VeloxConfig` fields and persist through the same config write-through as the rest of Settings.
private struct MachinesSettingsSection: View {
    @Binding var config: VeloxConfig
    @State private var choosingFolder = false

    var body: some View {
        Section {
            Picker("When quitting", selection: $config.machineQuitPolicy) {
                ForEach(QuitPlan.Policy.allCases, id: \.self) { policy in
                    Text(policy.label).tag(policy)
                }
            }
            LabeledContent("Default folder") {
                HStack(spacing: 8) {
                    Text(folderLabel)
                        .foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                        .help(config.machineFolderURL.path)
                    Button("Change…") { choosingFolder = true }
                        .controlSize(.small)
                    if config.machineFolder != nil {
                        Button("Reset") { config.machineFolder = nil }
                            .controlSize(.small)
                    }
                }
            }
            RestoreImageCacheRow()
        } header: {
            Text("Virtual Machines")
        } footer: {
            Text(footer)
        }
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result { setFolder(url) }
        }
    }

    private var footer: String {
        switch config.machineQuitPolicy {
        case .keepRunning: return "VMs keep running in the menu bar."
        case .suspend: return "Unsupported VMs shut down instead."
        case .shutDown: return "VMs shut down on quit."
        }
    }

    private var folderLabel: String { Format.tildePath(config.machineFolderURL) }

    /// The default location reads as `nil`, so moving `~/.velox` later still follows it.
    private func setFolder(_ url: URL) {
        let picked = url.standardizedFileURL
        config.machineFolder = picked.path == Paths.machines.standardizedFileURL.path
            ? nil : picked.path
    }
}

/// Settings → General → Virtual Machines: the IPSW cache's size and a Clear button. Both go through
/// `MacInstaller` (the cache's one owner), which skips images an install or download is using.
/// Read off the main thread on appear and after a clear — no timer (§8).
private struct RestoreImageCacheRow: View {
    @State private var bytes: Int64?
    @State private var clearing = false

    var body: some View {
        LabeledContent("macOS images") {
            HStack(spacing: 8) {
                Text(bytes.map(Format.bytes) ?? "—")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Button("Clear") { clear() }
                    .controlSize(.small)
                    .disabled(clearing || (bytes ?? 0) == 0)
            }
        }
        .task { await refresh() }
    }

    private func refresh() async {
        bytes = await Task.detached(priority: .utility) { MacInstaller.cacheSize() }.value
    }

    private func clear() {
        clearing = true
        Task {
            _ = await Task.detached(priority: .utility) { MacInstaller.clearCache() }.value
            await refresh()
            clearing = false
        }
    }
}

// MARK: - Resources

private struct ResourcesPane: View {
    @Binding var config: VeloxConfig
    @Environment(EngineController.self) private var engine

    private var maxCores: Int { ProcessInfo.processInfo.activeProcessorCount }
    private var maxMemory: Int { max(2, Int(ProcessInfo.processInfo.physicalMemory / (1024 * 1024 * 1024))) }

    var body: some View {
        Form {
            Section {
                IntSlider(value: $config.cpuCount, range: 1...maxCores,
                          unit: config.cpuCount == 1 ? "core" : "cores")
            } header: {
                Text("CPU")
            } footer: {
                Text("Virtual CPUs for the engine.")
            }
            Section {
                IntSlider(value: $config.memoryGiB, range: 1...maxMemory, unit: "GB")
            } header: {
                Text("Memory")
            } footer: {
                Text("Maximum memory for the engine.")
            }
            Section {
                IntSlider(value: $config.swapGiB, range: 0...8,
                          unit: config.swapGiB == 0 ? "(off)" : "GB")
            } header: {
                Text("Swap")
            } footer: {
                Text("Disk-backed swap for memory-heavy builds.")
            }
            Section {
                IntSlider(value: activeDiskGiB, range: Workspace.minDiskGiB...diskUpperGiB,
                          step: IntSlider.diskStep(upper: diskUpperGiB), unit: "GB")
                if let workspace = engine.activeWorkspace {
                    DiskUsageRow(allocatedGiB: workspace.diskGiB,
                                 dataDiskURL: workspace.dataDiskURL)
                }
            } header: {
                Text("Disk")
            } footer: {
                // Size and location are per-workspace, so this section describes the active
                // one. Location lives on the workspace itself (right-click it in the
                // sidebar) rather than here, where it would read as a global setting.
                Text("Maximum size of \(activeName)'s data"
                     + (volumeMaxGiB.map { " (its volume fits \($0) GB)" } ?? "")
                     + ". Right-click the workspace to move it.")
            }
            // Probed once per workspace (a relocated one lives on another volume), not polled.
            .task(id: engine.activeWorkspace?.dataDiskURL) {
                guard let url = engine.activeWorkspace?.dataDiskURL else { return }
                volumeMaxGiB = await Task.detached { Storage.maxDataDiskGiB(at: url) }.value
            }
            ResourceSaverSection(config: $config)
            NestedVirtualizationSection(config: $config)
        }
        .formStyle(.grouped)
        // The pending-restart bar lives OUTSIDE the scrolling Form (a fixed bottom
        // inset) so it can appear/disappear without changing the Form's section
        // structure — inserting it as a top Section reset the scroll to the top
        // mid-drag, which moved the slider out from under the cursor and broke it.
        .safeAreaInset(edge: .bottom) {
            if engine.needsRestart {
                RestartBanner(edge: .bottom)
            }
        }
    }

    /// The disk-size slider edits the ACTIVE workspace, and persists through the same
    /// debounced writer the rest of Settings uses — dragging a slider must not fsync a
    /// manifest on every integer tick.
    private var activeDiskGiB: Binding<Int> {
        Binding(
            get: { engine.activeWorkspace?.diskGiB ?? config.diskGiB },
            set: { engine.setActiveWorkspaceDiskGiB($0) })
    }

    private var activeName: String { engine.activeWorkspace?.name ?? "the workspace" }

    /// What the active workspace's volume can physically hold; `nil` until probed.
    @State private var volumeMaxGiB: Int?

    /// The slider's upper bound: the volume's capacity, but never below the stored size — a
    /// SwiftUI `Slider` whose value sits outside its bounds is undefined, and a size set from
    /// the CLI (or before the volume filled up) may exceed it.
    private var diskUpperGiB: Int {
        max(volumeMaxGiB ?? 256, activeDiskGiB.wrappedValue)
    }
}

/// Shows the data disk's **actual** on-disk footprint (the raw image is sparse, so
/// this is far below the allocated maximum) against the allocated size — the
/// equivalent of Docker Desktop's disk-usage readout. Read host-side in pure Swift
/// via the file's allocated-size resource value; refreshed on appear and on demand.
private struct DiskUsageRow: View {
    let allocatedGiB: Int
    let dataDiskURL: URL
    @State private var usedBytes: Int64?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("On disk", systemImage: "internaldrive")
                Spacer()
                Text(usageText)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Button { refresh() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless)
                    .help("Refresh")
            }
            ProgressView(value: fraction)
                .tint(.purple)
        }
        .task { refresh() }
    }

    private var allocatedBytes: Double { Double(allocatedGiB) * 1024 * 1024 * 1024 }

    private var fraction: Double {
        guard let usedBytes, allocatedBytes > 0 else { return 0 }
        return min(1, Double(usedBytes) / allocatedBytes)
    }

    private var usageText: String {
        guard let usedBytes else { return "—" }
        return "\(Format.bytes(usedBytes)) of \(allocatedGiB) GB"
    }

    private func refresh() {
        let vals = try? dataDiskURL.resourceValues(forKeys: [.totalFileAllocatedSizeKey])
        usedBytes = vals?.totalFileAllocatedSize.map(Int64.init)
    }
}

/// Nested virtualization (KVM inside the guest) — restart-required, M3+.
private struct NestedVirtualizationSection: View {
    @Binding var config: VeloxConfig
    private let supported = VMConfiguration.nestedVirtualizationSupported

    var body: some View {
        Section {
            Toggle("Enable nested virtualization", isOn: $config.nestedVirtualization)
                .disabled(!supported)
        } header: {
            Text("Nested Virtualization")
        } footer: {
            Text(supported
                 ? "Exposes /dev/kvm to containers. Applies after restart."
                 : SettingsHint.nestedVirtualizationUnsupported)
        }
    }
}

/// The Resource Saver controls — a live-tunable section (no restart needed).
private struct ResourceSaverSection: View {
    @Binding var config: VeloxConfig

    var body: some View {
        Section {
            Toggle("Enable Resource Saver", isOn: $config.resourceSaverEnabled)
            if config.resourceSaverEnabled {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Idle timeout").font(.callout)
                    IntSlider(value: $config.resourceSaverMinutes, range: 1...60,
                              unit: config.resourceSaverMinutes == 1 ? "minute" : "minutes")
                }
            }
        } header: {
            Text("Resource Saver")
        } footer: {
            // macOS 27: the balloon returns nothing, so the saver stops the VM instead.
            Text(ResourceSaver.modeForThisOS == .nap
                 ? "Stops the idle engine. Resumes on demand."
                 : "Frees memory while no containers run.")
        }
    }
}

// MARK: - File Sharing

private struct FileSharingPane: View {
    @Binding var config: VeloxConfig
    @Environment(EngineController.self) private var engine
    @State private var importing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if engine.needsRestart {
                RestartBanner(edge: .top)
            }
            List {
                Section {
                    HStack {
                        Image(systemName: "house").foregroundStyle(.secondary)
                        Text("/Users")
                        Spacer()
                        Text("Always shared").font(.caption).foregroundStyle(.secondary)
                    }
                } header: { Text("Default") }

                Section {
                    if config.fileShares.isEmpty {
                        HStack {
                            Image(systemName: "folder.badge.questionmark").foregroundStyle(.tertiary)
                            Text("No additional directories shared.")
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        ForEach(config.fileShares, id: \.self) { path in
                            HStack {
                                Image(systemName: "folder").foregroundStyle(.secondary)
                                Text(path).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Button(role: .destructive) { remove(path) } label: {
                                    Image(systemName: "minus.circle.fill").foregroundStyle(.red)
                                }.buttonStyle(.borderless).help("Stop sharing")
                            }
                        }
                    }
                } header: {
                    Text("Additional Directories")
                } footer: {
                    Text("Mountable with `docker run -v`.")
                }
            }

            Divider()
            HStack {
                Button { importing = true } label: { Label("Add Directory…", systemImage: "plus") }
                Spacer()
            }
            .padding(12)
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.folder], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { add(urls) }
        }
    }

    private func add(_ urls: [URL]) {
        for url in urls {
            let path = url.standardizedFileURL.path
            if !config.fileShares.contains(path) { config.fileShares.append(path) }
        }
    }

    private func remove(_ path: String) {
        config.fileShares.removeAll { $0 == path }
    }
}

#if DEBUG
struct SettingsView_Previews: PreviewProvider {
    static var previews: some View {
        SettingsView().environment(EngineController())
    }
}
#endif

/// "Changes apply after restart" banner with a Restart Engine button.
private struct RestartBanner: View {
    let edge: VerticalEdge
    @Environment(EngineController.self) private var engine
    var body: some View {
        BannerView(text: "Changes apply after the engine restarts.",
                   systemImage: "exclamationmark.triangle.fill", tint: .orange, edge: edge) {
            Button("Restart Engine") { Task { await engine.restart() } }
                .disabled(engine.state.isBusy)
        }
    }
}
