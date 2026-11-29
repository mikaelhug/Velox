import AppKit
import SwiftUI
import UniformTypeIdentifiers
@preconcurrency import Virtualization
import VeloxCore

// MARK: - Window target

/// One settings window per VM (`WindowGroup(id: WindowID.machineSettings,
/// for: MachineSettingsTarget.self) { MachineSettingsHost(target: $0.wrappedValue …) }`).
/// Registered in `VeloxApp`; `machineSettingsOpener()` wires `openMachineSettings` to it.
struct MachineSettingsTarget: Hashable, Codable, Sendable {
    let machineID: String
}

/// Resolves the target to a session, like `MachineWindowHost`.
struct MachineSettingsHost: View {
    let target: MachineSettingsTarget
    @Environment(MachineController.self) private var machines

    var body: some View {
        Group {
            if let session = machines.session(target.machineID) {
                // Identity is the session object: a VM removed and added back (same id)
                // gets fresh edit state, never the old session's draft.
                MachineSettingsView(session: session, controller: machines)
                    .id(ObjectIdentifier(session))
            } else if machines.hasLoaded {
                ContentUnavailableView("Not Found", systemImage: "questionmark.square.dashed")
            } else {
                ProgressView()
            }
        }
        .frame(minWidth: 680, minHeight: 460)
        .onAppear { AppPresence.windowAppeared() }
        .task { await machines.loadIfNeeded() }
    }
}

extension View {
    /// Supplies `openMachineSettings` (the window's and the table's Settings…) through
    /// `AppPresence`. One opener for every scene that shows VMs.
    func machineSettingsOpener() -> some View {
        environment(\.openMachineSettings, OpenMachineSettingsAction { id, section in
            if let section { MachineSettingsSectionRequest.shared.pending[id] = section }
            AppPresence.openMachineSettings(id: id)
        })
    }
}

/// A category the next open of a VM's settings should show ("Media Settings…" in the VM window
/// opens Media). Not part of `MachineSettingsTarget`: that value is the window's identity, so
/// a category in it would open a second settings window for the same VM. The settings view
/// takes (and clears) its entry on appear and whenever a new one arrives for an open window.
@MainActor @Observable
final class MachineSettingsSectionRequest {
    static let shared = MachineSettingsSectionRequest()
    /// Machine id → the category to show.
    var pending: [String: MachineSettingsCategory] = [:]
    private init() {}
}

// MARK: - Categories

enum MachineSettingsCategory: String, CaseIterable, Identifiable {
    case general, processors, display, storage, media, network, sharing, sound, input, usb,
         startup, advanced

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return "General"
        case .processors: return "Processors & Memory"
        case .display: return "Display"
        case .storage: return "Storage"
        case .media: return "Media"
        case .network: return "Network"
        case .sharing: return "Sharing"
        case .sound: return "Sound"
        case .input: return "Keyboard & Mouse"
        case .usb: return "USB"
        case .startup: return "Startup"
        case .advanced: return "Advanced"
        }
    }

    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .processors: return "cpu"
        case .display: return "display"
        case .storage: return "internaldrive"
        case .media: return "opticaldiscdrive"
        case .network: return "network"
        case .sharing: return "folder"
        case .sound: return "speaker.wave.2"
        case .input: return "keyboard"
        case .usb: return "cable.connector"
        case .startup: return "power"
        case .advanced: return "slider.horizontal.3"
        }
    }
}

// MARK: - View

/// The per-VM settings window. Boot-time fields lock while the VM is live
/// (`MachineCapabilities.editHardware`); view settings (name, notes, capture keys, resize)
/// and Time Machine stay editable.
struct MachineSettingsView: View {
    let session: MachineSession
    let controller: MachineController

    @State private var model: MachineSettingsModel
    @SceneStorage("machineSettings.category") private var category: MachineSettingsCategory = .general
    @State private var confirm: Pending?
    @State private var diskEditor: DiskEditor?
    @State private var addingNetwork = false
    @State private var editingNetwork: MachineNetwork?
    @State private var deletingNetwork: MachineNetwork?
    @State private var resettingNetworks = false
    @State private var addingShare = false
    @State private var choosingMedia = false
    @State private var rosettaInstalling = false
    @State private var askingClose = false
    @State private var confirmDetach: MachineUSBAttachments.Attached?
    @State private var closeAfterApply = false
    @State private var closeGuard = DirtyCloseGuard.Handle()

    init(session: MachineSession, controller: MachineController) {
        self.session = session
        self.controller = controller
        _model = State(initialValue: MachineSettingsModel(id: session.id))
    }

    /// An action waiting on the capability's confirm text.
    struct Pending: Identifiable {
        enum Action {
            case apply
            case addDisk(UInt64, MachineSpec.DiskSpec.Bus)
            case growDisk(String, UInt64)
            case removeDisk(String)

            var title: String {
                switch self {
                case .apply: return "Apply Changes?"
                case .addDisk: return "Add Disk?"
                case .growDisk: return "Grow Disk?"
                case .removeDisk: return "Remove Disk?"
                }
            }

            var verb: String {
                switch self {
                case .apply: return "Apply"
                case .addDisk: return "Add"
                case .growDisk: return "Grow"
                case .removeDisk: return "Remove"
                }
            }
        }
        let id = UUID()
        let text: String
        let action: Action
        /// The confirm shown was the saved-state discard. Only that consent may delete
        /// `Suspended.vzvmsave`; agreeing to the live-checkpoint warning never does.
        let discardsSavedState: Bool
    }

    enum DiskEditor: Identifiable {
        case add
        case grow(MachineSpec.DiskSpec)
        var id: String {
            switch self {
            case .add: return "add"
            case .grow(let disk): return disk.id
            }
        }
    }

    private var caps: MachineCapabilities { session.capabilities }
    private var hardware: MachineCapability { caps.editHardware }
    /// Boot-time controls are disabled.
    private var locked: Bool { !hardware.isAllowed || model.busy }

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            List(MachineSettingsCategory.allCases, selection: Binding(
                get: { category }, set: { if let c = $0 { category = c } })) { item in
                Label(item.title, systemImage: item.symbol).tag(item)
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 200, max: 240)
        } detail: {
            if let draft = Binding($model.draft) {
                detail(draft)
                    .formStyle(.grouped)
                    .safeAreaInset(edge: .top, spacing: 0) { lockBanner }
                    .safeAreaInset(edge: .bottom, spacing: 0) { applyBar }
            } else if let message = model.loadError {
                ContentUnavailableView(message, systemImage: "exclamationmark.triangle")
            } else {
                ProgressView()
            }
        }
        .background(DirtyCloseGuard(dirty: model.isDirty, handle: closeGuard) { askingClose = true })
        .alert("Apply changes?", isPresented: $askingClose) {
            Button("Apply") {
                closeAfterApply = true
                request(.apply)
            }
            .disabled(!canApply)
            Button("Discard", role: .destructive) {
                model.revert()
                closeGuard.close()
            }
            Button("Cancel", role: .cancel) {}
        }
        .navigationTitle("\(session.name) — Settings")
        .navigationSubtitle(category.title)
        .onChange(of: MachineSettingsSectionRequest.shared.pending[session.id], initial: true) { _, requested in
            guard let requested else { return }
            category = requested
            MachineSettingsSectionRequest.shared.pending[session.id] = nil
        }
        .task { await model.load(bundle: session.bundle) }
        // The table renamed it, a stop wrote bookkeeping, a relocate moved it: rebase.
        .onChange(of: controller.listing(session.id)?.spec) { _, spec in
            if let spec { model.rebase(onto: spec) }
        }
        .onChange(of: session.isLive) { _, live in
            if !live { Task { await model.load(bundle: session.bundle) } }
        }
        .confirmationDialog(confirm?.action.title ?? "", isPresented: Binding(
            get: { confirm != nil }, set: { if !$0 { confirm = nil } }),
            titleVisibility: .visible, presenting: confirm) { pending in
            Button(pending.action.verb, role: .destructive) { Task {
                await perform(pending.action, discardingSavedState: pending.discardsSavedState)
            } }
            Button("Cancel", role: .cancel) { closeAfterApply = false }
        } message: { pending in
            Text(pending.text)
        }
        .sheet(item: $diskEditor) { editor in
            DiskEditorSheet(editor: editor, guest: session.guest) { bytes, bus in
                diskEditor = nil
                switch editor {
                case .add: request(.addDisk(bytes, bus))
                case .grow(let disk): request(.growDisk(disk.id, bytes))
                }
            }
        }
        .sheet(item: $editingNetwork) { network in
            NetworkEditorSheet(network: network, error: model.networkError, busy: model.busy) { name, mode, forwards in
                Task {
                    if await model.updateNetwork(id: network.id, name: name, mode: mode, forwards: forwards) {
                        editingNetwork = nil
                    }
                }
            }
        }
        .confirmationDialog("Delete \(deletingNetwork?.name ?? "Network")?", isPresented: Binding(
            get: { deletingNetwork != nil }, set: { if !$0 { deletingNetwork = nil } }),
            presenting: deletingNetwork) { network in
            Button("Delete", role: .destructive) {
                Task { _ = await model.removeNetwork(id: network.id) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Frees its subnet.")
        }
        .confirmationDialog("Start a new network list?", isPresented: $resettingNetworks) {
            Button("Start New List", role: .destructive) {
                Task { _ = await model.resetNetworkList() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The unreadable file is kept beside it.")
        }
        .sheet(isPresented: $addingNetwork) {
            NewNetworkSheet(error: model.networkError, busy: model.busy) { name, mode in
                Task {
                    if await model.createNetwork(name: name, mode: mode) { addingNetwork = false }
                }
            }
        }
    }

    // MARK: Actions

    /// Run `action`, asking first when the capability says so.
    private func request(_ action: Pending.Action) {
        if case .apply = action, !model.hardwareDirty {
            Task { await perform(action, discardingSavedState: false) }
            return
        }
        guard hardware.isAllowed else {
            model.error = hardware.reason
            closeAfterApply = false
            return
        }
        if case .removeDisk = action {
            // Always asked; the capability's text (a saved-state discard) rides along.
            let text = [Self.removeDiskConfirm, hardware.confirm].compactMap { $0 }.joined(separator: " ")
            confirm = Pending(text: text, action: action,
                              discardsSavedState: hardware.confirm != nil && session.state == .suspended)
        } else if let text = hardware.confirm {
            confirm = Pending(text: text, action: action,
                              discardsSavedState: session.state == .suspended)
        } else {
            Task { await perform(action, discardingSavedState: false) }
        }
    }

    private func perform(_ action: Pending.Action, discardingSavedState: Bool) async {
        let bundle = session.bundle
        let ok: Bool
        switch action {
        case .apply:
            ok = await model.apply(bundle: bundle, discardingSavedState: discardingSavedState)
            if closeAfterApply {
                closeAfterApply = false
                if ok { closeGuard.close() }
            }
        case .addDisk(let bytes, let bus):
            ok = await model.addDisk(bundle: bundle, sizeBytes: bytes, bus: bus,
                                     discardingSavedState: discardingSavedState)
        case .growDisk(let diskID, let bytes):
            ok = await model.growDisk(bundle: bundle, diskID: diskID, toBytes: bytes,
                                      discardingSavedState: discardingSavedState)
        case .removeDisk(let diskID):
            ok = await model.removeDisk(bundle: bundle, diskID: diskID,
                                        discardingSavedState: discardingSavedState)
        }
        if ok { await controller.reload() }
    }

    // MARK: Chrome

    /// Driven by `editHardware`, offering Shut Down. The capability's own text (§13).
    @ViewBuilder private var lockBanner: some View {
        if !hardware.isAllowed {
            BannerView(text: hardware.reason ?? "Locked.", systemImage: "lock.fill", tint: .orange) {
                if caps.shutDown.isAllowed {
                    Button("Shut Down") { Task { await session.shutDown() } }
                }
            }
        }
    }

    private var canApply: Bool {
        !model.busy && model.draftProblem == nil && !(model.hardwareDirty && !hardware.isAllowed)
    }

    @ViewBuilder private var applyBar: some View {
        if model.isDirty || model.error != nil {
            let status: (text: String, symbol: String, tint: Color) =
                if let problem = model.draftProblem ?? model.error {
                    (problem, "exclamationmark.circle.fill", .red)
                } else if model.hardwareDirty && !hardware.isAllowed {
                    ("Shut down to apply.", "lock.fill", .orange)
                } else {
                    ("Unsaved changes.", "pencil.circle", .secondary)
                }
            BannerView(text: status.text, systemImage: status.symbol, tint: status.tint, edge: .bottom) {
                if model.busy { ProgressView().controlSize(.small) }
                if model.isDirty {
                    Button("Revert") { model.revert() }
                    Button("Apply") { request(.apply) }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!canApply)
                }
            }
        }
    }

    // MARK: Detail

    @ViewBuilder private func detail(_ spec: Binding<MachineSpec>) -> some View {
        switch category {
        case .general: general(spec)
        case .processors: processors(spec)
        case .display: display(spec)
        case .storage: storage(spec)
        case .media: media(spec)
        case .network: network(spec)
        case .sharing: sharing(spec)
        case .sound: sound(spec)
        case .input: input(spec)
        case .usb: usb
        case .startup: startup(spec)
        case .advanced: advanced(spec)
        }
    }

    private var isLinux: Bool { session.guest == .linux }

    // General

    private func general(_ spec: Binding<MachineSpec>) -> some View {
        Form {
            Section {
                TextField("Name", text: spec.name)
                TextField("Notes", text: spec.notes, axis: .vertical).lineLimit(2...6)
            }
            Section {
                LabeledContent("OS", value: spec.wrappedValue.guest.displayName)
                LabeledContent("Location") {
                    HStack {
                        Text(Format.tildePath(session.bundle.url.deletingLastPathComponent()))
                            .lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(.secondary)
                            .help(session.bundle.url.path)
                        Button("Show in Finder") { controller.revealInFinder(session.id) }
                            .disabled(!session.bundleExists)
                    }
                }
                LabeledContent("Created",
                               value: spec.wrappedValue.created.formatted(date: .abbreviated, time: .shortened))
                if let booted = spec.wrappedValue.lastBooted {
                    LabeledContent("Last Started",
                                   value: booted.formatted(date: .abbreviated, time: .shortened))
                }
            }
        }
    }

    // Processors & Memory

    private func processors(_ spec: Binding<MachineSpec>) -> some View {
        let gib = MachineSpec.gib
        let minMem = Int(MachineSpec.minimumMemory(for: session.guest) / gib)
        let maxMem = max(minMem, MachinePanel.maxMemoryGiB)
        let memory = Binding<Int>(
            get: { Int(spec.wrappedValue.memoryBytes / gib) },
            set: { spec.wrappedValue.memoryBytes = UInt64($0) * gib })
        return Form {
            Section {
                LabeledContent("CPUs") {
                    IntSlider(value: spec.cpuCount, range: 1...max(1, MachinePanel.maxCPU),
                              unit: spec.wrappedValue.cpuCount == 1 ? "core" : "cores")
                }
                LabeledContent("Memory") {
                    IntSlider(value: memory, range: minMem...maxMem, unit: "GB")
                }
            } footer: {
                Text("Mac: \(ProcessInfo.processInfo.activeProcessorCount) cores, \(Format.bytes(ProcessInfo.processInfo.physicalMemory)).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .disabled(locked)
        }
    }

    // Display

    struct Resolution: Hashable {
        let width: Int, height: Int
    }

    private static let presets: [Resolution] = [
        .init(width: 1280, height: 800), .init(width: 1440, height: 900),
        .init(width: 1920, height: 1080), .init(width: 1920, height: 1200),
        .init(width: 2560, height: 1440), .init(width: 2560, height: 1600),
    ]

    private func display(_ spec: Binding<MachineSpec>) -> some View {
        let hdr = MachineHDR.availability(guest: session.guest)
        return Form {
            Section("Resolution") {
                LabeledContent("Size") {
                    HStack(spacing: 6) {
                        TextField("Width", value: spec.display.widthPixels, format: .number.grouping(.never))
                            .frame(width: 70).labelsHidden()
                        Text("×").foregroundStyle(.secondary)
                        TextField("Height", value: spec.display.heightPixels, format: .number.grouping(.never))
                            .frame(width: 70).labelsHidden()
                        Menu("Presets") {
                            // Widths repeat (1920×1080, 1920×1200): identify by the pair.
                            ForEach(Self.presets, id: \.self) { preset in
                                Button("\(preset.width) × \(preset.height)") {
                                    spec.wrappedValue.display.widthPixels = preset.width
                                    spec.wrappedValue.display.heightPixels = preset.height
                                }
                            }
                        }
                        .fixedSize()
                    }
                }
                if !isLinux {
                    LabeledContent("Pixels per Inch") {
                        Stepper(value: spec.display.pixelsPerInch, in: 72...400, step: 1) {
                            Text("\(spec.wrappedValue.display.pixelsPerInch)").monospacedDigit()
                        }
                    }
                }
            }
            .disabled(locked)
            Section {
                Toggle("Resize with Window", isOn: spec.display.autoResize)
            } footer: {
                if isLinux { caption("Support varies by desktop.") }
            }
            if !isLinux {
                Section {
                    Toggle("HDR", isOn: spec.display.hdr)
                        .disabled(locked || !hdr.isAvailable)
                } footer: {
                    caption(hdr.reason ?? MachineHDR.powerHint)
                }
            }
        }
    }

    // Storage

    private func storage(_ spec: Binding<MachineSpec>) -> some View {
        Form {
            Section {
                ForEach(Array(spec.wrappedValue.disks.enumerated()), id: \.element.id) { index, disk in
                    LabeledContent {
                        HStack {
                            if isLinux {
                                Picker("Bus", selection: busBinding(spec, disk.id)) {
                                    ForEach(MachineSpec.DiskSpec.Bus.allCases, id: \.self) { Text($0.displayName).tag($0) }
                                }
                                .labelsHidden().fixedSize()
                                .disabled(locked)
                            }
                            Button("Grow…") { diskEditor = .grow(disk) }
                                .disabled(locked || model.isDirty)
                            if index > 0 {
                                Button("Remove…") { request(.removeDisk(disk.id)) }
                                    .disabled(locked || model.isDirty)
                            }
                        }
                    } label: {
                        Text(index == 0 ? "Boot Disk" : "Disk \(index + 1)")
                        Text(usage(disk)).font(.caption).foregroundStyle(.secondary)
                    }
                }
            } footer: {
                caption(model.isDirty ? "Apply changes first." : "Grow the partition in the guest.")
            }
            Section {
                Button("Add Disk…") { diskEditor = .add }
                    .disabled(locked || model.isDirty)
            }
        }
    }

    static let removeDiskConfirm = "Moves the disk to the Trash."

    private func usage(_ disk: MachineSpec.DiskSpec) -> String {
        let size = Format.bytes(disk.sizeBytes)
        guard let used = model.allocated[disk.id] else { return size }
        return "\(Format.bytes(used)) of \(size) used"
    }

    private func busBinding(_ spec: Binding<MachineSpec>, _ id: String) -> Binding<MachineSpec.DiskSpec.Bus> {
        Binding(
            get: { spec.wrappedValue.disks.first { $0.id == id }?.bus ?? .virtio },
            set: { bus in
                if let i = spec.wrappedValue.disks.firstIndex(where: { $0.id == id }) {
                    spec.wrappedValue.disks[i].bus = bus
                }
            })
    }

    // Media

    private func media(_ spec: Binding<MachineSpec>) -> some View {
        Form {
            Section {
                if let media = spec.wrappedValue.installMedia {
                    LabeledContent(media.kind == .ipsw ? "Restore Image" : "ISO") {
                        Text(media.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(model.mediaMissing.contains(media.path)
                                             ? Color.red : .secondary)
                            .help(media.path)
                    }
                } else {
                    LabeledContent(isLinux ? "ISO" : "Restore Image", value: "None")
                }
                if isLinux {
                    HStack {
                        Button("Choose…") { choosingMedia = true }
                        if spec.wrappedValue.installMedia != nil {
                            Button("Remove") { spec.wrappedValue.installMedia = nil }
                        }
                    }
                    .disabled(locked)
                }
            } footer: {
                caption(isLinux ? "Insert or eject live from the VM window." : "Used once, to install.")
            }
        }
        .fileImporter(isPresented: $choosingMedia,
                      allowedContentTypes: [.isoImage, .diskImage]) { result in
            if case .success(let url) = result {
                spec.wrappedValue.installMedia = .init(path: url.path, kind: .iso, attached: true)
            }
        }
    }

    // Network

    private enum NIC: Hashable {
        case nat
        case vmnet(String)
        case bridged
    }

    private func nicBinding(_ spec: Binding<MachineSpec>) -> Binding<NIC> {
        Binding(
            get: {
                let n = spec.wrappedValue.network
                switch n.mode {
                case .nat: return .nat
                case .vmnet: return .vmnet(n.networkID ?? "")
                case .bridged: return .bridged
                }
            },
            set: { choice in
                let n = spec.wrappedValue.network
                let base = model.baseline?.network
                switch choice {
                case .nat:
                    spec.wrappedValue.network = n.choosing(.nat, baseline: base)
                case .vmnet(let id):
                    spec.wrappedValue.network = n.choosing(.vmnet, networkID: id, baseline: base)
                case .bridged:
                    spec.wrappedValue.network = n.choosing(
                        .bridged, defaultBridge: model.bridges.first?.id, baseline: base)
                }
            })
    }

    private func network(_ spec: Binding<MachineSpec>) -> some View {
        let net = spec.wrappedValue.network
        let bridged = BridgedNetworking.availability
        let joined = net.mode == .vmnet ? model.networks.first { $0.id == net.networkID } : nil
        let bridgeConnected = net.bridgeInterface.map { id in model.bridges.contains { $0.id == id } } ?? true
        return Form {
            Section {
                Picker("Connection", selection: nicBinding(spec)) {
                    Text(MachineSpec.NetworkSpec.Mode.nat.displayName).tag(NIC.nat)
                    if !model.networks.isEmpty {
                        Divider()
                        ForEach(model.networks) { network in
                            Text("\(network.name) (\(network.mode.displayName))").tag(NIC.vmnet(network.id))
                        }
                    }
                    if net.mode == .vmnet, joined == nil {
                        Text(model.networksError == nil ? "Missing Network" : "Unknown Network").tag(NIC.vmnet(net.networkID ?? ""))
                    }
                    Divider()
                    Text(MachineSpec.NetworkSpec.Mode.bridged.displayName).tag(NIC.bridged).selectionDisabled(!bridged.isAllowed)
                }
                if net.mode == .bridged {
                    Picker("Interface", selection: spec.network.bridgeInterface) {
                        Text("None").tag(String?.none)
                        ForEach(model.bridges) { iface in
                            Text(iface.label).tag(String?.some(iface.id))
                        }
                        if let id = net.bridgeInterface, !bridgeConnected {
                            Text("\(id) (Not Connected)").tag(String?.some(id))
                        }
                    }
                }
                Button("New Network…") {
                    model.networkError = nil
                    addingNetwork = true
                }
            } footer: {
                if let unreadable = model.networksError {
                    Text(unreadable).font(.caption).foregroundStyle(.red)
                        .help(model.networksErrorDetail ?? unreadable)
                } else if let reason = bridged.reason { caption("Bridged: \(reason)") }
                else if net.mode == .bridged, !bridgeConnected { caption("Interface not connected.") }
                else if let joined, !joined.forwards.isEmpty { caption(MachineNetwork.forwardExposureHint) }
            }
            .disabled(locked)
            if model.networksError != nil {
                // Global, like the list below: recoverable while the VM runs.
                Section {
                    Button("Start a New List…") {
                        model.networkError = nil
                        resettingNetworks = true
                    }
                } footer: {
                    if let error = model.networkError {
                        Text(error).font(.caption).foregroundStyle(.red)
                    }
                }
                .disabled(model.busy)
            }
            if !model.networks.isEmpty {
                // Global, not this VM's hardware: editable while it runs (a live network picks
                // the change up when its VMs stop).
                Section {
                    ForEach(model.networks) { network in
                        LabeledContent {
                            HStack {
                                Button("Edit…") {
                                    model.networkError = nil
                                    editingNetwork = network
                                }
                                Button("Delete", systemImage: "minus.circle") {
                                    model.networkError = nil
                                    deletingNetwork = network
                                }
                                .labelStyle(.iconOnly).buttonStyle(.borderless)
                                .help("Delete")
                            }
                        } label: {
                            Text(network.name)
                            Text("\(network.mode.displayName) · \(network.cidr)")
                        }
                    }
                } header: {
                    Text("Networks")
                } footer: {
                    if let error = model.networkError, editingNetwork == nil, !addingNetwork {
                        Text(error).font(.caption).foregroundStyle(.red)
                    }
                }
                .disabled(model.busy)
            }
            Section {
                LabeledContent("MAC Address") {
                    Text(net.macAddress).monospaced().textSelection(.enabled)
                }
                if let joined {
                    LabeledContent("Subnet", value: joined.cidr)
                    if let ip = joined.reservedIP(forMAC: net.macAddress) {
                        LabeledContent("Reserved IP") { Text(ip).monospaced().textSelection(.enabled) }
                    }
                }
                LabeledContent("IP Address") {
                    // Dimmed: an earlier boot's lease, not confirmed for this one.
                    let address = session.address
                    Text(address?.ip ?? "—").monospaced().textSelection(.enabled)
                        .foregroundStyle(address?.isLive == false ? .tertiary : .secondary)
                }
            }
        }
    }

    // Sharing

    private func sharing(_ spec: Binding<MachineSpec>) -> some View {
        Form {
            Section {
                if spec.wrappedValue.shares.isEmpty {
                    Text("No shared folders.").foregroundStyle(.secondary)
                }
                // Identified by path (unique: Add dedupes), and every binding looks the share
                // up by path at access time, so a row outliving its removal can't index past
                // the end.
                ForEach(spec.wrappedValue.shares, id: \.path) { share in
                    HStack {
                        Image(systemName: "folder")
                        VStack(alignment: .leading) {
                            Text(URL(fileURLWithPath: share.path).lastPathComponent)
                            Text(share.path).font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                        }
                        Spacer()
                        Toggle("Read-only", isOn: readOnly(share.path, in: spec))
                        Button("Remove", systemImage: "minus.circle") {
                            spec.wrappedValue.shares.removeAll { $0.path == share.path }
                        }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                        .help("Remove")
                    }
                }
                Button("Add Folder…") { addingShare = true }
            } footer: {
                if isLinux {
                    Text(verbatim: "mount -t virtiofs \(MachineConfigurationBuilder.linuxShareTag) /mnt")
                        .font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                } else {
                    caption("In /Volumes/My Shared Files.")
                }
            }
            .disabled(locked)
        }
        .fileImporter(isPresented: $addingShare, allowedContentTypes: [.folder],
                      allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            for url in urls {
                let path = url.standardizedFileURL.path
                if !spec.wrappedValue.shares.contains(where: { $0.path == path }) {
                    spec.wrappedValue.shares.append(.init(path: path))
                }
            }
        }
    }

    /// The read-only flag of the share at `path`, looked up on every access.
    private func readOnly(_ path: String, in spec: Binding<MachineSpec>) -> Binding<Bool> {
        Binding(
            get: { spec.wrappedValue.shares.first { $0.path == path }?.readOnly ?? false },
            set: { value in
                guard let i = spec.wrappedValue.shares.firstIndex(where: { $0.path == path }) else { return }
                spec.wrappedValue.shares[i].readOnly = value
            })
    }

    // Sound

    private func sound(_ spec: Binding<MachineSpec>) -> some View {
        let mic = Entitlements.capability(for: .audioInput)
        return Form {
            Section {
                Toggle("Speakers", isOn: spec.audioOutput)
                // Gated by the entitlement; an already-on mic can still be turned off.
                Toggle("Microphone", isOn: spec.audioInput)
                    .disabled(!mic.isAllowed && !spec.wrappedValue.audioInput)
            } footer: {
                caption(mic.reason.map { "Microphone: \($0)" } ?? "macOS asks before the mic is used.")
            }
            .disabled(locked)
        }
    }

    // Keyboard & Mouse

    private func input(_ spec: Binding<MachineSpec>) -> some View {
        Form {
            Section {
                LabeledContent("Keyboard", value: isLinux ? "USB" : "Mac")
                if isLinux {
                    Picker("Pointer", selection: spec.pointer) {
                        ForEach(MachineSpec.PointingDevice.allCases, id: \.self) {
                            Text($0.displayName).tag($0)
                        }
                    }
                    .disabled(locked)
                } else {
                    LabeledContent("Pointer", value: MachineSpec.PointingDevice.trackpad.displayName)
                }
            } footer: {
                if isLinux { caption("Trackpad needs a recent kernel.") }
            }
            Section {
                Toggle("Capture System Keys", isOn: spec.capturesSystemKeys)
            } footer: {
                caption("⌘-Tab, ⌘-Space go to the VM.")
            }
        }
    }

    // USB

    private var usb: some View {
        let passthrough = USBPassthrough.availability
        let monitor = USBAccessoryMonitor.shared
        let store = MachineUSBAttachments.shared
        let rows = store.rows(on: session, host: monitor.devices)
        let gate = session.capabilities.hotPlug
        return Form {
            Section {
                LabeledContent("Controller", value: "USB 3")
            }
            Section {
                if let reason = passthrough.reason {
                    Text(reason).foregroundStyle(.secondary)
                } else if !session.isLive {
                    // The host's devices are watched only while there is a guest to attach to.
                    Text("Not running.").foregroundStyle(.secondary)
                } else if rows.isEmpty {
                    Text(monitor.lastError ?? "No devices.").foregroundStyle(.secondary)
                } else {
                    ForEach(rows) { row in usbRow(row, store: store, gate: gate) }
                }
            } header: {
                Text("Passthrough")
            } footer: {
                if let error = store.error(for: session) {
                    Text(error).font(.caption).foregroundStyle(.red)
                } else if passthrough.isAllowed, session.isLive, let reason = gate.reason {
                    caption(reason)
                }
            }
        }
        .retaining(monitor.gate, while: session.isLive)
        .usbDetachConfirmation($confirmDetach, from: session)
    }

    /// One device: Attach while the VM runs, Detach while it holds the device.
    private func usbRow(_ row: MachineUSBAttachments.Row, store: MachineUSBAttachments,
                        gate: MachineCapability) -> some View {
        LabeledContent {
            HStack {
                Text(row.idString).monospaced().foregroundStyle(.secondary)
                if store.isBusy(row.id, on: session) {
                    ProgressView().controlSize(.small)
                } else if let entry = row.attachment {
                    Button("Detach…") { confirmDetach = entry }
                } else if let device = row.device {
                    Button("Attach") { Task { await store.attach(device, to: session) } }
                        .disabled(!gate.isAllowed)
                        .help(gate.reason ?? "Attach")
                }
            }
        } label: {
            Text(row.name)
        }
    }

    // Startup

    private func startup(_ spec: Binding<MachineSpec>) -> some View {
        Form {
            Section {
                LabeledContent("Firmware", value: isLinux ? "EFI" : "Apple")
                if isLinux {
                    Toggle("Boot from ISO", isOn: Binding(
                        get: { spec.wrappedValue.installMedia?.attached ?? false },
                        set: { spec.wrappedValue.installMedia?.attached = $0 }))
                        .disabled(locked || spec.wrappedValue.installMedia == nil)
                }
            }
            if !isLinux {
                Section {
                    // No consent passed: a saved state the cached `state` didn't show yet
                    // makes the boot refuse ("Start Fresh first."), never discards it.
                    Button("Start in Recovery") {
                        Task { await session.start(recovery: true) }
                    }
                    .disabled(!caps.start.isAllowed || session.state == .suspended || model.isDirty)
                    .help(caps.start.reason ?? "Start in Recovery")
                } footer: {
                    caption(session.state == .suspended ? "Shut down first." : "Reinstall or repair macOS.")
                }
            }
        }
    }

    // Advanced

    private func advanced(_ spec: Binding<MachineSpec>) -> some View {
        Form {
            if isLinux {
                Section {
                    rosettaRow(spec)
                    Toggle("Nested Virtualization", isOn: spec.nestedVirtualization)
                        .disabled(locked || !VMConfiguration.nestedVirtualizationSupported)
                        .help(VMConfiguration.nestedVirtualizationSupported
                              ? "KVM in the guest." : SettingsHint.nestedVirtualizationUnsupported)
                    Toggle("Secure Boot", isOn: spec.secureBoot).disabled(locked)
                    Toggle("Clipboard Sharing", isOn: spec.clipboard).disabled(locked)
                } footer: {
                    caption("Secure Boot blocks unsigned distros. Clipboard needs spice-vdagent.")
                }
            }
            Section {
                Toggle("Exclude from Time Machine", isOn: Binding(
                    get: { model.baseline?.timeMachineExcluded ?? true },
                    set: { value in
                        Task { await model.setTimeMachineExcluded(bundle: session.bundle, value) }
                    }))
                    .disabled(model.busy)
            }
        }
    }

    @ViewBuilder private func rosettaRow(_ spec: Binding<MachineSpec>) -> some View {
        switch VZLinuxRosettaDirectoryShare.availability {
        case .installed:
            Toggle("Rosetta", isOn: spec.rosetta).disabled(locked)
        case .notInstalled:
            LabeledContent("Rosetta") {
                if rosettaInstalling {
                    ProgressView().controlSize(.small)
                } else {
                    Button("Install") {
                        rosettaInstalling = true
                        Task {
                            do { try await VZLinuxRosettaDirectoryShare.installRosetta() }
                            catch { model.error = VeloxError.describe(error) }
                            rosettaInstalling = false
                        }
                    }
                }
            }
        default:
            LabeledContent("Rosetta", value: "Not supported")
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary)
    }
}

// MARK: - Dirty close

/// Marks the window edited while `dirty` and turns its close into `ask` (Apply / Discard /
/// Cancel). Wraps SwiftUI's own window delegate and forwards everything else to it.
private struct DirtyCloseGuard: NSViewRepresentable {
    let dirty: Bool
    let handle: Handle
    let ask: () -> Void

    /// Closes the window without asking (after Apply or Discard).
    @MainActor final class Handle {
        fileprivate weak var window: NSWindow?
        func close() { window?.close() }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        let coordinator = context.coordinator
        coordinator.dirty = dirty
        coordinator.ask = ask
        DispatchQueue.main.async { coordinator.attach(view.window, handle: handle) }
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        coordinator.detach()
    }

    @MainActor final class Coordinator: NSObject, NSWindowDelegate {
        private weak var window: NSWindow?
        /// SwiftUI's delegate. Strong: `NSWindow.delegate` is weak and we replaced it.
        nonisolated(unsafe) private var inner: NSWindowDelegate?
        var ask: (() -> Void)?
        var dirty = false { didSet { window?.isDocumentEdited = dirty } }

        func attach(_ window: NSWindow?, handle: Handle) {
            guard let window else { return }
            handle.window = window
            self.window = window
            window.isDocumentEdited = dirty
            if window.delegate !== self {
                inner = window.delegate
                window.delegate = self
            }
        }

        func detach() {
            guard let window, window.delegate === self else { return }
            window.delegate = inner
            window.isDocumentEdited = false
        }

        func windowShouldClose(_ sender: NSWindow) -> Bool {
            if dirty { ask?(); return false }
            return inner?.windowShouldClose?(sender) ?? true
        }

        nonisolated override func responds(to aSelector: Selector!) -> Bool {
            super.responds(to: aSelector) || (inner?.responds(to: aSelector) ?? false)
        }

        nonisolated override func forwardingTarget(for aSelector: Selector!) -> Any? {
            inner?.responds(to: aSelector) == true ? inner : nil
        }
    }
}
