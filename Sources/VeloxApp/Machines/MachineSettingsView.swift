import AppKit
import SwiftUI
import UniformTypeIdentifiers
@preconcurrency import Virtualization
import VeloxCore

// MARK: - Window target

/// One settings window per VM (`WindowGroup(id: MachineSettingsTarget.windowID,
/// for: MachineSettingsTarget.self) { MachineSettingsHost(target: $0.wrappedValue …) }`).
/// Registered in `VeloxApp`; `machineSettingsOpener()` wires `openMachineSettings` to it.
struct MachineSettingsTarget: Hashable, Codable, Sendable {
    static let windowID = "machine-settings"
    let machineID: String
}

/// Resolves the target to a session, like `MachineWindowHost`.
struct MachineSettingsHost: View {
    let target: MachineSettingsTarget
    @Environment(MachineController.self) private var machines

    var body: some View {
        Group {
            if let session = machines.session(target.machineID) {
                MachineSettingsView(session: session, controller: machines)
            } else if machines.hasLoaded {
                ContentUnavailableView("Not Found", systemImage: "questionmark.square.dashed")
            } else {
                ProgressView()
            }
        }
        .frame(minWidth: 680, minHeight: 460)
        .task { await machines.loadIfNeeded() }
    }
}

extension View {
    /// Supplies `openMachineSettings` (the window's and the table's Settings…) from this
    /// scene's `openWindow`. One opener for every scene that shows VMs.
    func machineSettingsOpener() -> some View { modifier(MachineSettingsOpener()) }
}

private struct MachineSettingsOpener: ViewModifier {
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        let open = openWindow
        return content.environment(\.openMachineSettings, OpenMachineSettingsAction { id, section in
            if let section { MachineSettingsSectionRequest.shared.pending[id] = section }
            open(id: MachineSettingsTarget.windowID, value: MachineSettingsTarget(machineID: id))
        })
    }
}

/// A category the next open of a VM's settings should show ("Shared Folders" in the VM window
/// opens Sharing). Not part of `MachineSettingsTarget`: that value is the window's identity, so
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

/// Fusion-style sidebar.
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

// MARK: - Model

/// The settings window's draft of one VM's `config.json`.
///
/// Edits land in `draft`; **Apply** writes only the fields that differ from `baseline`
/// (`merge`), through `MachineBundle.updateSpec` — never a whole in-memory spec, so a running
/// session's own bookkeeping and a concurrent rename are never reverted. A change to the
/// built hardware (`hardwareFingerprint` differs) also holds the bundle's run lock across the
/// write — §11: never edit a VM that has its disks open — and discards a saved state only
/// with the user's consent (the saved-state invariant). Disks are added and grown only by
/// `MachineOperations` (§10); Time Machine too.
@MainActor
@Observable
final class MachineSettingsModel {
    let id: String
    private(set) var baseline: MachineSpec?
    var draft: MachineSpec?
    private(set) var loadError: String?
    /// Last failure, short (§13). Cleared by the next action.
    var error: String?
    private(set) var busy = false
    private(set) var networks: [MachineNetwork] = []
    /// The vmnet manifest could not be read (§11/§14: fail loudly). `networks` is then empty,
    /// never a stale or substituted list. Short (§13); `networksErrorDetail` has the cause.
    private(set) var networksError: String?
    private(set) var networksErrorDetail: String?
    private(set) var bridges: [BridgeInterface] = []
    /// Allocated bytes per disk id.
    private(set) var allocated: [String: Int64] = [:]
    /// Install-media paths (on disk at the last load) that no longer exist. Checked off main.
    private(set) var mediaMissing: Set<String> = []

    init(id: String) { self.id = id }

    var isDirty: Bool { draft != nil && draft != baseline }

    /// The draft changes the built hardware (so it needs the VM off).
    var hardwareDirty: Bool {
        guard let baseline, let draft else { return false }
        return MachineSpec.settingsChangeHardware(base: baseline, draft: draft)
    }

    /// Why Apply is refused, short. Nil when the draft is valid.
    var draftProblem: String? {
        guard let draft, isDirty else { return nil }
        do { try draft.validate(); return nil }
        catch { return VeloxError.describe(error) }
    }

    // MARK: Load

    /// Read the spec, networks and disk usage off main. On appear and after each write.
    func load(bundle: MachineBundle) async {
        struct Loaded: Sendable {
            let spec: MachineSpec
            let networks: Result<[MachineNetwork], Error>
            let bridges: [BridgeInterface]
            let allocated: [String: Int64]
            let mediaMissing: Set<String>
        }
        let result: Result<Loaded, Error> = await Task.detached(priority: .userInitiated) {
            do {
                let spec = try bundle.loadSpec()
                let nets = Self.readNetworks()
                var used: [String: Int64] = [:]
                for disk in spec.disks {
                    let url = bundle.diskURL(disk)
                    let v = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey])
                    if let size = v?.totalFileAllocatedSize { used[disk.id] = Int64(size) }
                }
                var missing: Set<String> = []
                if let media = spec.installMedia,
                   !FileManager.default.fileExists(atPath: media.path) {
                    missing.insert(media.path)
                }
                return .success(Loaded(spec: spec, networks: nets,
                                       bridges: BridgedNetworking.interfaces(), allocated: used,
                                       mediaMissing: missing))
            } catch {
                return .failure(error)
            }
        }.value
        switch result {
        case .success(let loaded):
            loadError = nil
            adoptNetworks(loaded.networks)
            bridges = loaded.bridges
            allocated = loaded.allocated
            mediaMissing = loaded.mediaMissing
            rebase(onto: loaded.spec)
        case .failure(let error):
            loadError = VeloxError.describe(error)
        }
    }

    /// Read the vmnet manifest, keeping its error: a corrupt `networks.json` must not read
    /// as "no networks" (the selected one would look deleted).
    nonisolated private static func readNetworks() -> Result<[MachineNetwork], Error> {
        Result { try MachineNetworkStore.load().networks }
    }

    private func adoptNetworks(_ result: Result<[MachineNetwork], Error>) {
        switch result {
        case .success(let all):
            networks = all
            networksError = nil
            networksErrorDetail = nil
        case .failure(let failure):
            networks = []
            networksError = "Network list unreadable."
            networksErrorDetail = VeloxError.describe(failure)
        }
    }

    /// Adopt a newer on-disk spec, keeping the user's unapplied edits on top of it.
    func rebase(onto spec: MachineSpec) {
        guard let baseline, let draft else {
            self.baseline = spec
            self.draft = spec
            return
        }
        guard spec != baseline else { return }
        var next = spec
        next.mergeSettings(from: baseline, to: draft)
        self.baseline = spec
        self.draft = next
    }

    func revert() {
        draft = baseline
        error = nil
    }

    // MARK: Apply

    /// Write the draft. `discardingSavedState`: the user confirmed the capability's text.
    func apply(bundle: MachineBundle, discardingSavedState: Bool) async -> Bool {
        guard let base = baseline, let draft, isDirty, !busy else { return false }
        busy = true
        error = nil
        defer { busy = false }
        let id = id
        let result: Result<MachineSpec, Error> = await Task.detached(priority: .userInitiated) {
            do {
                return .success(try MachineOperations.editSpec(
                    id: id, base: base, draft: draft, discardingSavedState: discardingSavedState))
            } catch {
                return .failure(error)
            }
        }.value
        switch result {
        case .success(let written):
            self.baseline = written
            self.draft = written
            // Re-list networks (a vmnet change reserved an IP) and disk usage.
            await load(bundle: bundle)
            return true
        case .failure(let failure):
            self.error = VeloxError.describe(failure)
            return false
        }
    }

    // MARK: Disks, Time Machine, networks (immediate)

    func addDisk(id: String, bundle: MachineBundle, sizeBytes: UInt64,
                 bus: MachineSpec.DiskSpec.Bus, discardingSavedState: Bool) async -> Bool {
        await run(bundle: bundle) {
            _ = try MachineOperations.addDisk(id: id, sizeBytes: sizeBytes, bus: bus,
                                              discardingSavedState: discardingSavedState)
        }
    }

    func growDisk(id: String, bundle: MachineBundle, diskID: String, toBytes bytes: UInt64,
                  discardingSavedState: Bool) async -> Bool {
        await run(bundle: bundle) {
            try MachineOperations.growDisk(id: id, diskID: diskID, toBytes: bytes,
                                           discardingSavedState: discardingSavedState)
        }
    }

    func setTimeMachineExcluded(id: String, bundle: MachineBundle, _ excluded: Bool) async {
        _ = await run(bundle: bundle) { try MachineOperations.setTimeMachineExcluded(id: id, excluded) }
    }

    /// Create a vmnet network and select it in the draft (applied with the rest).
    func createNetwork(name: String, mode: MachineNetwork.Mode) async -> Bool {
        guard !busy else { return false }
        busy = true
        error = nil
        defer { busy = false }
        // Create and re-list off main: both read the manifest from disk.
        let result: Result<(MachineNetwork, Result<[MachineNetwork], Error>), Error> =
            await Task.detached {
            do {
                let network = try MachineNetworkStore.create(name: name, mode: mode)
                return .success((network, Self.readNetworks()))
            } catch {
                return .failure(error)
            }
        }.value
        switch result {
        case .success(let (network, all)):
            adoptNetworks(all)
            draft?.network.mode = .vmnet
            draft?.network.networkID = network.id
            return true
        case .failure(let failure):
            error = VeloxError.describe(failure)
            return false
        }
    }

    /// Last network edit/delete failure, short (§13) — "Used by Box." and the like, straight
    /// from `MachineNetworkStore`'s own checks. Cleared by the next network action.
    var networkError: String?

    /// Save the editor's fields (`MachineNetworkStore.update(id:…)`, field-wise: reservations
    /// a VM made meanwhile are kept). A live network applies it once its VMs stop.
    func updateNetwork(id: String, name: String, mode: MachineNetwork.Mode,
                       forwards: [MachineNetwork.PortForward]) async -> Bool {
        await networkOp {
            try MachineNetworkStore.update(id: id, name: name, mode: mode, forwards: forwards)
        }
    }

    /// Delete a network (`MachineNetworkStore.remove`: refused while a VM is on it).
    func removeNetwork(id: String) async -> Bool {
        await networkOp { try MachineNetworkStore.remove(id: id) }
    }

    /// Move an unreadable `networks.json` aside (kept, not deleted) and start an empty list.
    /// User-initiated only; refused if the file reads correctly by now.
    func resetNetworkList() async -> Bool {
        await networkOp { _ = try MachineNetworkStore.quarantineCorruptManifest() }
    }

    /// One off-main network write, then a re-list (both read the manifest from disk).
    private func networkOp(_ work: @escaping @Sendable () throws -> Void) async -> Bool {
        guard !busy else { return false }
        busy = true
        networkError = nil
        defer { busy = false }
        let result: Result<Result<[MachineNetwork], Error>, Error> =
            await Task.detached(priority: .userInitiated) {
            do {
                try work()
                return .success(Self.readNetworks())
            } catch {
                return .failure(error)
            }
        }.value
        switch result {
        case .success(let all):
            adoptNetworks(all)
            return true
        case .failure(let failure):
            networkError = VeloxError.describe(failure)
            return false
        }
    }

    /// One off-main operation, then a reload of what it changed.
    private func run(bundle: MachineBundle,
                     _ work: @escaping @Sendable () throws -> Void) async -> Bool {
        guard !busy else { return false }
        busy = true
        error = nil
        let failure: String? = await Task.detached(priority: .userInitiated) {
            do { try work(); return nil }
            catch { return VeloxError.describe(error) }
        }.value
        busy = false
        error = failure
        await load(bundle: bundle)
        return failure == nil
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
        .navigationTitle(session.name)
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
        .confirmationDialog(confirm?.text ?? "", isPresented: Binding(
            get: { confirm != nil }, set: { if !$0 { confirm = nil } }), presenting: confirm) { pending in
            Button("Continue", role: .destructive) { Task {
                await perform(pending.action, discardingSavedState: pending.discardsSavedState)
            } }
            Button("Cancel", role: .cancel) {}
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
            NewNetworkSheet(error: model.error, busy: model.busy) { name, mode in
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
        guard hardware.isAllowed else { model.error = hardware.reason; return }
        if let text = hardware.confirm {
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
        case .addDisk(let bytes, let bus):
            ok = await model.addDisk(id: session.id, bundle: bundle, sizeBytes: bytes, bus: bus,
                                     discardingSavedState: discardingSavedState)
        case .growDisk(let diskID, let bytes):
            ok = await model.growDisk(id: session.id, bundle: bundle, diskID: diskID,
                                      toBytes: bytes, discardingSavedState: discardingSavedState)
        }
        if ok { await controller.reload() }
    }

    // MARK: Chrome

    /// PLAN CHANGE: the plan reused `RestartBanner` (made internal). It isn't: that banner is
    /// bound to `EngineController`'s restart state, while this one reads
    /// `MachineCapabilities.editHardware` and offers Shut Down. Same look, different source.
    @ViewBuilder private var lockBanner: some View {
        if !hardware.isAllowed {
            HStack {
                Image(systemName: "lock.fill").foregroundStyle(.orange)
                // The capability's own text (§13): no string matching on it here.
                Text(hardware.reason ?? "Locked.")
                Spacer()
                if caps.shutDown.isAllowed {
                    Button("Shut Down") { Task { await session.shutDown() } }
                }
            }
            .padding(.horizontal, 20).padding(.vertical, 10)
            .background(.bar)
            .overlay(alignment: .bottom) { Divider() }
        }
    }

    @ViewBuilder private var applyBar: some View {
        if model.isDirty || model.error != nil {
            HStack {
                if let problem = model.draftProblem ?? model.error {
                    Label(problem, systemImage: "exclamationmark.circle.fill")
                        .foregroundStyle(.red).lineLimit(1)
                } else if model.hardwareDirty && !hardware.isAllowed {
                    Text("Shut down to apply.").foregroundStyle(.secondary)
                } else {
                    Text("Unsaved changes.").foregroundStyle(.secondary)
                }
                Spacer()
                if model.busy { ProgressView().controlSize(.small) }
                if model.isDirty {
                    Button("Revert") { model.revert() }
                        .keyboardShortcut(.cancelAction)
                    Button("Apply") { request(.apply) }
                        .keyboardShortcut("s", modifiers: .command)
                        .buttonStyle(.borderedProminent)
                        .disabled(model.busy || model.draftProblem != nil
                                  || (model.hardwareDirty && !hardware.isAllowed))
                }
            }
            .padding(.horizontal, 20).padding(.vertical, 10)
            .background(.bar)
            .overlay(alignment: .top) { Divider() }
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
                        Text(session.bundle.url.deletingLastPathComponent().path)
                            .lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(.secondary)
                            .help(session.bundle.url.path)
                        Button("Reveal") {
                            NSWorkspace.shared.activateFileViewerSelecting([session.bundle.url])
                        }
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
                                    Text("VirtIO").tag(MachineSpec.DiskSpec.Bus.virtio)
                                    Text("NVMe").tag(MachineSpec.DiskSpec.Bus.nvme)
                                }
                                .labelsHidden().fixedSize()
                                .disabled(locked)
                            }
                            Button("Grow…") { diskEditor = .grow(disk) }
                                .disabled(locked || model.isDirty)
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
                    LabeledContent("ISO", value: "None")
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
                      allowedContentTypes: [UTType(filenameExtension: "iso") ?? .diskImage, .diskImage]) { result in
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
                switch choice {
                case .nat:
                    spec.wrappedValue.network.mode = .nat
                case .vmnet(let id):
                    spec.wrappedValue.network.mode = .vmnet
                    spec.wrappedValue.network.networkID = id
                case .bridged:
                    spec.wrappedValue.network.mode = .bridged
                    if spec.wrappedValue.network.bridgeInterface == nil {
                        spec.wrappedValue.network.bridgeInterface = model.bridges.first?.id
                    }
                }
            })
    }

    private func network(_ spec: Binding<MachineSpec>) -> some View {
        let net = spec.wrappedValue.network
        let bridged = BridgedNetworking.availability
        let joined = net.mode == .vmnet ? model.networks.first { $0.id == net.networkID } : nil
        return Form {
            Section {
                Picker("Connection", selection: nicBinding(spec)) {
                    Text("NAT").tag(NIC.nat)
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
                    Text("Bridged").tag(NIC.bridged).selectionDisabled(!bridged.isAllowed)
                }
                if net.mode == .bridged {
                    Picker("Interface", selection: spec.network.bridgeInterface) {
                        Text("None").tag(String?.none)
                        ForEach(model.bridges) { iface in
                            Text(iface.label).tag(String?.some(iface.id))
                        }
                    }
                }
                Button("New Network…") { addingNetwork = true }
            } footer: {
                if let unreadable = model.networksError {
                    Text(unreadable).font(.caption).foregroundStyle(.red)
                        .help(model.networksErrorDetail ?? unreadable)
                } else if let reason = bridged.reason { caption("Bridged: \(reason)") }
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
                            }
                        } label: {
                            Text(network.name)
                            Text("\(network.mode.displayName) · \(network.cidr)")
                        }
                    }
                } header: {
                    Text("Networks")
                } footer: {
                    if let error = model.networkError, editingNetwork == nil {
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
                    Text(session.ipAddress ?? "—").monospaced().textSelection(.enabled)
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
                        Text("USB Pointer").tag(MachineSpec.PointingDevice.usbScreen)
                        Text("Trackpad").tag(MachineSpec.PointingDevice.trackpad)
                    }
                    .disabled(locked)
                } else {
                    LabeledContent("Pointer", value: "Trackpad")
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
        let held = store.devices(on: session)
        // A captured device may drop out of the host's list; keep its Detach reachable.
        let missing = held.filter { entry in !monitor.devices.contains { $0.id == entry.accessoryID } }
        let running = session.state == .running
        return Form {
            Section {
                LabeledContent("Controller", value: "USB 3")
            }
            Section {
                if let reason = passthrough.reason {
                    Text(reason).foregroundStyle(.secondary)
                } else if monitor.devices.isEmpty && missing.isEmpty {
                    Text(monitor.lastError ?? "No devices.").foregroundStyle(.secondary)
                } else {
                    ForEach(monitor.devices) { device in
                        usbRow(name: device.name, idString: device.descriptor.idString,
                               entry: store.attachment(device.id, on: session),
                               busy: store.isBusy(device.id, on: session), running: running) {
                            Task { await store.attach(device, to: session) }
                        }
                    }
                    ForEach(missing) { entry in
                        usbRow(name: entry.name, idString: entry.idString, entry: entry,
                               busy: store.isBusy(entry.accessoryID, on: session), running: running) {}
                    }
                }
            } header: {
                Text("Passthrough")
            } footer: {
                if let error = store.error(for: session) {
                    Text(error).font(.caption).foregroundStyle(.red)
                } else if passthrough.isAllowed, !running {
                    caption("Start the VM to attach.")
                }
            }
        }
        .onAppear { monitor.start() }
    }

    /// One host device: Attach while the VM runs, Detach while it holds the device.
    private func usbRow(name: String, idString: String, entry: MachineUSBAttachments.Attached?,
                        busy: Bool, running: Bool, attach: @escaping () -> Void) -> some View {
        LabeledContent {
            HStack {
                Text(idString).monospaced().foregroundStyle(.secondary)
                if busy {
                    ProgressView().controlSize(.small)
                } else if let entry {
                    Button("Detach") {
                        Task { await MachineUSBAttachments.shared.detach(entry, from: session) }
                    }
                } else {
                    Button("Attach", action: attach).disabled(!running)
                }
            }
        } label: {
            Text(name)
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
                    .disabled(session.state != .stopped || model.isDirty)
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
                        .disabled(locked || !VZGenericPlatformConfiguration.isNestedVirtualizationSupported)
                        .help(VZGenericPlatformConfiguration.isNestedVirtualizationSupported
                              ? "KVM in the guest." : "Needs M3 or later.")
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
                        Task { await model.setTimeMachineExcluded(id: session.id, bundle: session.bundle, value) }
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

// MARK: - Sheets

/// Add a disk, or grow one. Sizes in GB; growing never shrinks.
private struct DiskEditorSheet: View {
    let editor: MachineSettingsView.DiskEditor
    let guest: MachineSpec.Guest
    let done: (UInt64, MachineSpec.DiskSpec.Bus) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var gib: Int
    @State private var bus: MachineSpec.DiskSpec.Bus = .virtio

    private let range: ClosedRange<Int>

    init(editor: MachineSettingsView.DiskEditor, guest: MachineSpec.Guest,
         done: @escaping (UInt64, MachineSpec.DiskSpec.Bus) -> Void) {
        self.editor = editor
        self.guest = guest
        self.done = done
        switch editor {
        case .add:
            range = 1...2048
            _gib = State(initialValue: 32)
        case .grow(let disk):
            let current = Int(disk.sizeBytes / MachineSpec.gib)
            range = (current + 1)...max(current + 8, 2048)
            _gib = State(initialValue: min(current + 16, max(current + 8, 2048)))
        }
    }

    private var isAdd: Bool { if case .add = editor { return true } else { return false } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(isAdd ? "Add Disk" : "Grow Disk").font(.headline)
            Form {
                LabeledContent("Size") { IntSlider(value: $gib, range: range, unit: "GB") }
                if isAdd && guest == .linux {
                    Picker("Bus", selection: $bus) {
                        Text("VirtIO").tag(MachineSpec.DiskSpec.Bus.virtio)
                        Text("NVMe").tag(MachineSpec.DiskSpec.Bus.nvme)
                    }
                }
            }
            .formStyle(.grouped)
            if !isAdd {
                Text("Can't be undone.").font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(isAdd ? "Add" : "Grow") { done(UInt64(gib) * MachineSpec.gib, bus) }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}

/// A new vmnet network: name + Shared / Private.
private struct NewNetworkSheet: View {
    let error: String?
    let busy: Bool
    let create: (String, MachineNetwork.Mode) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name = "VM Network"
    @State private var mode: MachineNetwork.Mode = .shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New Network").font(.headline)
            Form {
                TextField("Name", text: $name)
                Picker("Type", selection: $mode) {
                    ForEach(MachineNetwork.Mode.allCases, id: \.self) { Text($0.displayName).tag($0) }
                }
                .pickerStyle(.segmented)
            }
            .formStyle(.grouped)
            Text(mode == .shared ? "Internet, Mac and VMs." : "Mac and VMs only.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                if let error { Text(error).font(.caption).foregroundStyle(.red).lineLimit(2) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Create") { create(MachineSpec.normalized(name), mode) }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(busy || MachineSpec.normalized(name).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 380)
    }
}

/// Edit a vmnet network: name, Shared / Private, port forwards. The subnet and reservations
/// are shown, not edited (reservations follow the VMs; `MachineNetworkStore` keeps them).
private struct NetworkEditorSheet: View {
    let network: MachineNetwork
    let error: String?
    let busy: Bool
    let save: (String, MachineNetwork.Mode, [MachineNetwork.PortForward]) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var mode: MachineNetwork.Mode
    @State private var rows: [Row]
    @State private var localError: String?

    /// One editable forward. Ports as `Int?` so a cleared field is "invalid", not 0.
    struct Row: Identifiable {
        let id = UUID()
        var proto: MachineNetwork.PortForward.Proto = .tcp
        var hostPort: Int?
        var guestIP: String
        var guestPort: Int?
    }

    init(network: MachineNetwork, error: String?, busy: Bool,
         save: @escaping (String, MachineNetwork.Mode, [MachineNetwork.PortForward]) -> Void) {
        self.network = network
        self.error = error
        self.busy = busy
        self.save = save
        _name = State(initialValue: network.name)
        _mode = State(initialValue: network.mode)
        _rows = State(initialValue: network.forwards.map {
            Row(proto: $0.proto, hostPort: Int($0.hostPort), guestIP: $0.guestIP, guestPort: Int($0.guestPort))
        })
    }

    /// A new row targets the first reserved VM, else the first reservable address.
    private var defaultGuestIP: String {
        network.reservations.first?.ip ?? network.nextReservableIP()?.description ?? ""
    }

    private func forwards() -> [MachineNetwork.PortForward]? {
        var out: [MachineNetwork.PortForward] = []
        for row in rows {
            guard let h = row.hostPort.flatMap({ UInt16(exactly: $0) }), h > 0,
                  let g = row.guestPort.flatMap({ UInt16(exactly: $0) }), g > 0 else { return nil }
            out.append(.init(proto: row.proto, hostPort: h,
                             guestIP: row.guestIP.trimmingCharacters(in: .whitespaces), guestPort: g))
        }
        return out
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Edit Network").font(.headline)
            Form {
                Section {
                    TextField("Name", text: $name)
                    Picker("Type", selection: $mode) {
                        ForEach(MachineNetwork.Mode.allCases, id: \.self) { Text($0.displayName).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    LabeledContent("Subnet", value: network.cidr)
                } footer: {
                    Text(mode == .shared ? "Internet, Mac and VMs." : "Mac and VMs only.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section {
                    if rows.isEmpty {
                        Text("No port forwards.").foregroundStyle(.secondary)
                    }
                    ForEach($rows) { $row in
                        HStack {
                            Picker("Protocol", selection: $row.proto) {
                                Text("TCP").tag(MachineNetwork.PortForward.Proto.tcp)
                                Text("UDP").tag(MachineNetwork.PortForward.Proto.udp)
                            }
                            .labelsHidden().fixedSize()
                            TextField("Mac", value: $row.hostPort, format: .number.grouping(.never))
                                .frame(width: 64)
                            Image(systemName: "arrow.right").foregroundStyle(.secondary)
                            TextField("VM IP", text: $row.guestIP).monospaced()
                            TextField("Port", value: $row.guestPort, format: .number.grouping(.never))
                                .frame(width: 64)
                            Button("Remove", systemImage: "minus.circle") {
                                rows.removeAll { $0.id == row.id }
                            }
                            .labelStyle(.iconOnly).buttonStyle(.borderless)
                        }
                        .textFieldStyle(.roundedBorder)
                    }
                    Button("Add Port Forward") {
                        rows.append(Row(guestIP: defaultGuestIP))
                    }
                } header: {
                    Text("Port Forwards")
                } footer: {
                    Text(rows.isEmpty ? "Applies after its VMs stop."
                                      : "\(MachineNetwork.forwardExposureHint) Applies after its VMs stop.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            HStack {
                if let message = localError ?? error {
                    Text(message).font(.caption).foregroundStyle(.red).lineLimit(2)
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    guard let list = forwards() else { localError = "Invalid port."; return }
                    localError = nil
                    save(MachineSpec.normalized(name), mode, list)
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(busy || MachineSpec.normalized(name).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 520)
    }
}
