import AppKit
import SwiftUI
import VeloxCore

/// One row of the Virtual Machines table: the Docker engine (pinned first), a Velox VM (by its
/// manifest id), or another app's VM process (read-only, by its process key).
enum MachineRow: Identifiable, Hashable {
    case engine
    case vm(String)
    case app(VMProcessKey)

    var id: String {
        switch self {
        case .engine: return "engine"
        case .vm(let id): return "vm:\(id)"
        case .app(let k): return "app:\(k.pid):\(k.startSeconds):\(k.startMicros)"
        }
    }
}

/// The Virtual Machines pane: every VZ VM on this Mac in one table — the Docker engine, Velox's
/// own VMs and, when present, other apps' VMs.
///
/// Always This Mac, and independent of the engine: it renders with the engine stopped, and a
/// host or workspace switch never rebuilds it (`RootView.paneIdentity`). Rows only *render*
/// state — `MachineSession`, `EngineController` and `MachineStatsSampler` own it, and every
/// rule about what may happen is `MachineCapabilities` (§10). Stats tick only while this pane
/// retains the sampler (`.retaining`, the shared `RetainGate`); which processes exist is
/// event-driven (§8).
struct MachinesView: View {
    /// Open → Engine Logs for the engine row (navigation lives in `RootView`).
    let showEngineLogs: () -> Void

    @Environment(MachineController.self) private var machines
    @Environment(EngineController.self) private var engine
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openMachineSettings) private var openSettings

    @State private var selection: Set<String> = []
    @State private var checkpointsFor: MachineSession?
    /// The VM whose saved state Start Fresh would discard (asks first).
    @State private var startFreshFor: MachineSession?
    @State private var tableLayout: TableColumnCustomization<MachineRow> = TableLayout.load("machines1")
    @AppStorage("machines.inspector") private var showInspector = false

    // MARK: - Rows

    private var vmRows: [MachineRow] { machines.listings.map { .vm($0.id) } }
    private var appRows: [MachineRow] { machines.foreignProcesses.map { .app($0.key) } }
    private var allRows: [MachineRow] { [.engine] + vmRows + appRows }

    private func row(for id: String) -> MachineRow? { allRows.first { $0.id == id } }

    private var selectedRows: [MachineRow] {
        TableSelection(rows: allRows.map(\.id)).resolve(selection).compactMap(row(for:))
    }

    /// The one selected row, for the toolbar and inspector.
    private var focused: MachineRow? {
        let rows = selectedRows
        return rows.count == 1 ? rows[0] : nil
    }

    private var isEmpty: Bool {
        machines.hasLoaded && machines.listings.isEmpty && machines.manifestError == nil
    }

    // MARK: - Body

    var body: some View {
        content
            .toolbar { toolbar }
            .inspector(isPresented: $showInspector) {
                MachineInspector(row: focused, showEngineLogs: showEngineLogs)
                    .inspectorColumnWidth(min: 240, ideal: 280, max: 400)
            }
            .safeAreaInset(edge: .top, spacing: 0) { manifestBanner }
            .checkpointsSheet($checkpointsFor, actions: .session)
            .confirmationDialog("Start “\(startFreshFor?.name ?? "")” fresh?",
                                isPresented: Binding(get: { startFreshFor != nil },
                                                     set: { if !$0 { startFreshFor = nil } }),
                                titleVisibility: .visible, presenting: startFreshFor) { session in
                Button("Start Fresh", role: .destructive) { Task { await session.startFresh() } }
            } message: { _ in
                Text(MachineSession.startFreshConfirm)
            }
            .persistTableLayout(tableLayout, "machines1")
            .retaining(machines.sampler)
            .task { await machines.loadIfNeeded() }
    }

    @ViewBuilder
    private var content: some View {
        if isEmpty {
            VStack(spacing: 0) {
                table.frame(height: tableHeight)
                Divider()
                ContentUnavailableView {
                    Label("No Virtual Machines", systemImage: SidebarItem.machines.systemImage)
                } description: {
                    Text("Run macOS or Linux on this Mac.")
                } actions: {
                    Button("New VM…") { beginNew() }
                    Button("Add Existing…") { Task { await machines.chooseExisting() } }
                }
                .frame(maxHeight: .infinity)
            }
        } else {
            table
        }
    }

    /// Room for the engine and any other-app rows above the empty state.
    private var tableHeight: CGFloat {
        let rows = 1 + appRows.count
        return 32 + CGFloat(rows) * 30 + (appRows.isEmpty ? 0 : 30)
    }

    private var table: some View {
        Table(of: MachineRow.self, selection: $selection, columnCustomization: $tableLayout) {
            TableColumn("Name") { row in MachineNameCell(row: row) }
                .width(min: 160, ideal: 220)
                .customizationID("name")
            TableColumn("Status") { row in MachineStatusCell(row: row) }
                .width(min: 90, ideal: 130)
                .customizationID("status")
            TableColumn("CPU") { row in MachineMetricCell(row: row, metric: .cpu) }
                .width(min: 50, ideal: 70)
                .customizationID("cpu")
            TableColumn("Memory") { row in MachineMetricCell(row: row, metric: .memory) }
                .width(min: 60, ideal: 80)
                .customizationID("memory")
            TableColumn("Disk") { row in MachineMetricCell(row: row, metric: .disk) }
                .width(min: 50, ideal: 70)
                .customizationID("disk")
            TableColumn("IP") { row in MachineMetricCell(row: row, metric: .ip) }
                .width(min: 70, ideal: 110)
                .customizationID("ip")
            TableColumn("Location") { row in MachineMetricCell(row: row, metric: .location) }
                .width(min: 100, ideal: 220)
                .customizationID("location")
                .defaultVisibility(.hidden)
            TableColumn("Owner") { row in MachineMetricCell(row: row, metric: .owner) }
                .width(min: 60, ideal: 90)
                .customizationID("owner")
                .defaultVisibility(.hidden)
        } rows: {
            TableRow(MachineRow.engine)
            Section("Velox") {
                ForEach(vmRows) { TableRow($0) }
            }
            if !appRows.isEmpty {
                Section("Other Apps") {
                    ForEach(appRows) { TableRow($0) }
                }
            }
        }
        .alternatingRowBackgrounds(.disabled)
        .suppressHorizontalScroller()
        .contextMenu(forSelectionType: String.self) { ids in
            menu(for: ids)
        } primaryAction: { ids in
            guard ids.count == 1, let id = ids.first, let row = row(for: id) else { return }
            open(row)
        }
        .honestSelection($selection) { TableSelection(rows: allRows.map(\.id)) }
    }

    // MARK: - Manifest error

    @ViewBuilder
    private var manifestBanner: some View {
        if let error = machines.manifestError {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(error).font(.callout).lineLimit(2)
                Spacer()
                Button("Start a New List…") { machines.panel.begin(.resetList) }
                    .controlSize(.small)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(.bar)
        }
    }

    // MARK: - Actions

    private func beginNew() {
        machines.panel.beginNew(folder: engine.config.machineFolderURL)
    }

    /// Double-click / Return / Open: a VM's window, the engine's log, the owner app.
    private func open(_ row: MachineRow) {
        switch row {
        case .engine:
            showEngineLogs()
        case .vm(let id):
            guard machines.listing(id)?.spec != nil else { return }
            openWindow(id: WindowID.machine, value: MachineWindowTarget(machineID: id))
        case .app(let key):
            if let machine = machines.foreignMachine(key) { machines.openOwnerApp(machine) }
        }
    }

    // MARK: - Context menu

    @ViewBuilder
    private func menu(for ids: Set<String>) -> some View {
        let rows = TableSelection(rows: allRows.map(\.id)).resolve(ids).compactMap(row(for:))
        if rows.count == 1 {
            switch rows[0] {
            case .engine: engineMenu
            case .vm(let id): vmMenu(id)
            case .app(let key): if let m = machines.foreignMachine(key) { foreignMenu(m) }
            }
        } else {
            let sessions = rows.compactMap { row -> MachineSession? in
                if case .vm(let id) = row { return machines.session(id) }
                return nil
            }
            if !sessions.isEmpty {
                Button("Start") { for s in sessions where s.capabilities.start.isAllowed { Task { await s.start() } } }
                    .disabled(!sessions.contains { $0.capabilities.start.isAllowed })
                Button("Shut Down") {
                    for s in sessions where s.capabilities.shutDown.isAllowed { Task { await s.shutDown() } }
                }
                .disabled(!sessions.contains { $0.capabilities.shutDown.isAllowed })
                Button("Restart") {
                    for s in sessions where s.capabilities.shutDown.isAllowed { Task { await s.restart() } }
                }
                .disabled(!sessions.contains { $0.capabilities.shutDown.isAllowed })
            }
        }
    }

    @ViewBuilder
    private var engineMenu: some View {
        Button("Open Logs") { showEngineLogs() }
        Divider()
        if let control = engineControl {
            Button(control.title) { control.run() }
                .disabled(!control.isEnabled)
        }
        Divider()
        Button("Settings…") { openWindow(id: WindowID.settings) }
    }

    @ViewBuilder
    private func vmMenu(_ id: String) -> some View {
        let panel = machines.panel
        if let session = machines.session(id) {
            let caps = session.capabilities
            let busy = MachineFileJobs.shared.busy[id] != nil
            Button("Open") { open(.vm(id)) }
            Button("Settings…") { openSettings?(id) }
                .disabled(!session.bundleExists || session.lockedElsewhere)
            Divider()
            if session.state == .paused {
                Button("Resume") { Task { await session.resume() } }
                    .disabled(!caps.resume.isAllowed)
            } else if caps.needsInstall {
                Menu("Install macOS") {
                    Button("Latest") { machines.installMacOS(id, chooseFile: false) }
                    Button("Choose IPSW…") { machines.installMacOS(id, chooseFile: true) }
                }
            } else {
                Button(session.state == .suspended ? "Resume" : "Start") { Task { await session.start() } }
                    .disabled(!caps.start.isAllowed)
                if session.state == .suspended {
                    Button("Start Fresh…") { startFreshFor = session }
                        .disabled(!caps.start.isAllowed)
                }
            }
            Button("Shut Down") { Task { await session.shutDown() } }
                .disabled(!caps.shutDown.isAllowed)
            Button("Restart") { Task { await session.restart() } }
                .disabled(!caps.shutDown.isAllowed)
            Button("Pause") { Task { await session.pause() } }
                .disabled(!caps.pause.isAllowed)
            Button("Suspend") { Task { await session.suspend() } }
                .disabled(!caps.suspend.isAllowed)
            Button("Force Stop…") { panel.begin(.forceStop(id: id, name: session.name)) }
                .disabled(!caps.forceStop.isAllowed)
            Divider()
            Button("Take Checkpoint") { Task { await session.takeCheckpoint() } }
                .disabled(!caps.checkpoint.isAllowed)
            Button("Checkpoints…") { checkpointsFor = session }
                .disabled(!session.bundleExists || session.lockedElsewhere)
            Divider()
            Button("Rename…") { panel.begin(.rename(id: id, name: session.name), suggesting: session.name) }
                .disabled(!session.bundleExists || session.lockedElsewhere || busy)
            Button("Duplicate") { Task { await machines.duplicate(id) } }
                .disabled(!caps.duplicate.isAllowed || busy || !machines.fileJobsOpen)
            Button("Move…") { Task { await machines.move(id) } }
                .disabled(session.isLive || session.lockedElsewhere || !session.bundleExists || busy
                          || !machines.fileJobsOpen)
            Divider()
            if let address = machines.address(id) {
                Button("Copy IP Address") { RowActions.copy(address.ip) }
                    .disabled(!address.isLive)
            }
            if machines.sshCommand(id) != nil {
                Button("Copy SSH Command") { machines.copySSHCommand(id) }
            }
            Button("Show in Finder") { machines.revealInFinder(id) }
                .disabled(!session.bundleExists)
            Divider()
            Button("Remove from List…") { panel.begin(.remove(id: id, name: session.name)) }
                .disabled(!caps.removeFromList.isAllowed || busy)
            Button("Move to Trash…", role: .destructive) { panel.begin(.delete(id: id, name: session.name)) }
                .disabled(!caps.delete.isAllowed || busy)
        } else if let listing = machines.listing(id) {
            // Not found / unreadable: nothing to run, only ways out.
            let name = listing.bundle.url.deletingPathExtension().lastPathComponent
            Button("Show in Finder") { machines.revealInFinder(id) }
                .disabled(!listing.bundle.exists)
            Button("Remove from List…") { panel.begin(.remove(id: id, name: name)) }
        }
    }

    /// Other apps' VMs are read-only: their app, their files, nothing else.
    @ViewBuilder
    private func foreignMenu(_ machine: ForeignMachine) -> some View {
        if let app = machine.ownerAppName {
            Button("Open \(app)") { machines.openOwnerApp(machine) }
        }
        if machine.revealURL != nil {
            Button("Show in Finder") { machines.revealForeign(machine) }
        }
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Menu {
                Button("New VM…") { beginNew() }
                Button("Add Existing…") { Task { await machines.chooseExisting() } }
            } label: { Label("New VM", systemImage: "plus") } primaryAction: { beginNew() }
                .help("New VM")
        }
        ToolbarItem(placement: .primaryAction) {
            ControlGroup {
                Button { startFocused() } label: { Label("Start", systemImage: "play.fill") }
                    .help("Start")
                    .disabled(!canStartFocused)
                Button { stopFocused() } label: { Label("Shut Down", systemImage: "stop.fill") }
                    .help("Shut Down")
                    .disabled(!canStopFocused)
            }
        }
        ToolbarItem(placement: .primaryAction) {
            Button { checkpointsFor = focusedSession } label: {
                Label("Checkpoints", systemImage: "clock.arrow.trianglehead.counterclockwise.rotate.90")
            }
            .help("Checkpoints")
            .disabled(focusedSession.map { !$0.bundleExists || $0.lockedElsewhere } ?? true)
        }
        ToolbarItem(placement: .primaryAction) {
            Button { if let focused { open(focused) } } label: {
                Label("Open", systemImage: "macwindow")
            }
            .help("Open")
            .disabled(focused == nil)
        }
        ToolbarItem(placement: .automatic) {
            Button {
                Task { await machines.reload() }
                machines.sampler.discover()
            } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                .help("Refresh")
        }
        ToolbarItem(placement: .automatic) {
            Button { showInspector.toggle() } label: { Image(systemName: "sidebar.right") }
                .help("Toggle inspector")
        }
    }

    /// The engine row's action — the same rule as the sidebar's (`EngineControl`); read-only
    /// while the engine runs under `velox start`.
    private var engineControl: EngineControl? {
        EngineControl(engine, runsElsewhere: machines.engineRunsElsewhere)
    }

    private var focusedSession: MachineSession? {
        if case .vm(let id) = focused { return machines.session(id) }
        return nil
    }

    private var canStartFocused: Bool {
        switch focused {
        case .engine:
            guard let c = engineControl else { return false }
            return c.isEnabled && c.isStart
        case .vm:
            guard let s = focusedSession else { return false }
            return s.capabilities.start.isAllowed || s.capabilities.resume.isAllowed
        default: return false
        }
    }

    private var canStopFocused: Bool {
        switch focused {
        case .engine:
            guard let c = engineControl else { return false }
            return c.isEnabled && !c.isStart
        case .vm: return focusedSession?.capabilities.shutDown.isAllowed ?? false
        default: return false
        }
    }

    private func startFocused() {
        switch focused {
        case .engine:
            if let c = engineControl, c.isEnabled, c.isStart { c.run() }
        case .vm:
            guard let s = focusedSession else { return }
            if s.state == .paused { Task { await s.resume() } } else { Task { await s.start() } }
        default: break
        }
    }

    private func stopFocused() {
        switch focused {
        case .engine:
            if let c = engineControl, c.isEnabled, !c.isStart { c.run() }
        case .vm:
            if let s = focusedSession { Task { await s.shutDown() } }
        default: break
        }
    }
}

// MARK: - Cells

/// Icon, name and a secondary line (OS, workspace, owner).
private struct MachineNameCell: View {
    let row: MachineRow
    @Environment(MachineController.self) private var machines
    @Environment(EngineController.self) private var engine

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.body)
                .foregroundStyle(.secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).lineLimit(1)
                if let subtitle {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
    }

    private var icon: String {
        switch row {
        case .engine: return "shippingbox"
        case .vm(let id):
            switch machines.listing(id)?.spec?.guest {
            case .macOS: return "apple.logo"
            case .linux: return "terminal"
            case nil: return "questionmark.square.dashed"
            }
        case .app: return "desktopcomputer"
        }
    }

    private var title: String {
        switch row {
        case .engine: return "Docker Engine"
        case .vm(let id):
            guard let listing = machines.listing(id) else { return id }
            return listing.spec?.name ?? listing.bundle.url.deletingPathExtension().lastPathComponent
        case .app(let key):
            return machines.foreignMachine(key, resolvingOwnerApp: false)?.name ?? "VM"
        }
    }

    private var subtitle: String? {
        switch row {
        case .engine: return engine.activeWorkspace?.name
        case .vm(let id): return machines.listing(id)?.spec?.guest.displayName
        case .app(let key):
            return machines.foreignMachine(key, resolvingOwnerApp: false)?.ownerLabel
        }
    }
}

/// Status capsule: uptime while running, a spinner while transitioning.
///
/// The busy branch is `PendingBadge` (ContainersView.swift); the rest is the same capsule.
private struct MachineStatusCell: View {
    let row: MachineRow
    @Environment(MachineController.self) private var machines
    @Environment(EngineController.self) private var engine

    var body: some View {
        let s = status
        Group {
            if s.busy {
                PendingBadge(label: s.text, tint: s.tint)
            } else {
                Group {
                    if let since = s.since {
                        UptimeLabel(since: since, prefix: "Up ")
                    } else {
                        Text(s.text)
                    }
                }
                .font(.caption)
                .lineLimit(1)
                .padding(.horizontal, 7).padding(.vertical, 2)
                .background(s.tint.opacity(0.16), in: Capsule())
                .foregroundStyle(s.tint)
            }
        }
        .help(s.help ?? s.text)
    }

    private var status: MachineStatus {
        switch row {
        case .engine: return MachineStatus.engine(engine, machines)
        case .vm(let id):
            if let job = MachineFileJobs.shared.busy[id] {
                return MachineStatus(text: job.rawValue, tint: .blue, busy: true)
            }
            return MachineStatus.vm(machines.listing(id), machines.session(id))
        case .app(let key):
            guard let p = machines.foreignProcesses.first(where: { $0.key == key }) else {
                return MachineStatus(text: "Stopped", tint: .secondary)
            }
            return p.isOtherUser ? MachineStatus(text: "Other user", tint: .secondary)
                                 : MachineStatus(text: "Running", tint: .green, since: p.startedAt)
        }
    }
}

/// What a row's status capsule says. Pure over the session/engine state.
struct MachineStatus {
    var text: String
    var tint: Color
    var since: Date? = nil
    var busy = false
    var help: String? = nil

    @MainActor
    static func engine(_ engine: EngineController, _ machines: MachineController) -> MachineStatus {
        if machines.engineRunsElsewhere {
            return MachineStatus(text: "Running", tint: .green,
                                 since: machines.sampler.engineProcess?.startedAt,
                                 help: "Running via velox start")
        }
        if let owner = engine.engineOwner {
            return MachineStatus(text: owner.label, tint: .yellow, busy: true, help: owner.explanation)
        }
        switch engine.state {
        case .running:
            return MachineStatus(text: "Running", tint: .green, since: engine.startedAt)
        case .starting, .stopping:
            return MachineStatus(text: engine.state.label, tint: .yellow, busy: true)
        case .failed(let message):
            return MachineStatus(text: "Error", tint: .red, help: message)
        default:
            return MachineStatus(text: engine.state.label, tint: engine.state.tint)
        }
    }

    @MainActor
    static func vm(_ listing: MachineListing?, _ session: MachineSession?) -> MachineStatus {
        guard let listing else { return MachineStatus(text: "Not found", tint: .secondary) }
        switch listing.status {
        case .notFound: return MachineStatus(text: "Not found", tint: .orange)
        case .unreadable(let why): return MachineStatus(text: "Unreadable", tint: .orange, help: why)
        case .mismatched: return MachineStatus(text: "Mismatched", tint: .orange)
        case .ok: break
        }
        guard let session else { return MachineStatus(text: "Stopped", tint: .secondary) }
        if !session.bundleExists { return MachineStatus(text: "Not found", tint: .orange) }
        if session.lockedElsewhere { return MachineStatus(text: "In use", tint: .secondary,
                                                          help: "In use by another app.") }
        switch session.state {
        case .stopped:
            if let error = session.error { return MachineStatus(text: "Error", tint: .red, help: error) }
            return MachineStatus(text: "Stopped", tint: .secondary)
        case .suspended: return MachineStatus(text: "Suspended", tint: .indigo)
        case .starting: return MachineStatus(text: "Starting…", tint: .yellow, busy: true)
        case .running:
            return MachineStatus(text: "Running", tint: .green, since: session.startedAt,
                                 help: session.error)
        case .paused: return MachineStatus(text: "Paused", tint: .yellow)
        case .stopping:
            return session.shutdownOverdue
                ? MachineStatus(text: "Not responding", tint: .orange, help: "Force Stop to turn it off.")
                : MachineStatus(text: "Shutting down…", tint: .yellow, busy: true)
        case .saving: return MachineStatus(text: "Saving…", tint: .yellow, busy: true)
        case .restoring: return MachineStatus(text: "Resuming…", tint: .yellow, busy: true)
        case .installing:
            switch session.installPhase {
            case .downloading(let p?):
                return MachineStatus(text: "Downloading \(Int(p * 100))%", tint: .blue, busy: true)
            case .installing(let p) where p > 0:
                return MachineStatus(text: "Installing \(Int(p * 100))%", tint: .blue, busy: true)
            default:
                return MachineStatus(text: "Preparing…", tint: .blue, busy: true)
            }
        }
    }
}

/// CPU, Memory, Disk, IP, Location, Owner. Live numbers when sampled; otherwise the configured
/// size in secondary.
private struct MachineMetricCell: View {
    enum Metric { case cpu, memory, disk, ip, location, owner }

    let row: MachineRow
    let metric: Metric
    @Environment(MachineController.self) private var machines
    @Environment(EngineController.self) private var engine

    var body: some View {
        let (text, live) = value
        Text(text)
            .font(metric == .location ? .callout : .callout.monospacedDigit())
            .foregroundStyle(live ? .primary : .secondary)
            .lineLimit(1)
            .truncationMode(.middle)
    }

    private var value: (String, Bool) {
        switch row {
        case .engine: return engineValue
        case .vm(let id): return vmValue(id)
        case .app(let key): return appValue(key)
        }
    }

    private var engineValue: (String, Bool) {
        let usage = machines.engineUsage
        switch metric {
        case .cpu: return usage.map { (Self.percent($0.cpuPercent), true) }
            ?? ("\(engine.config.cpuCount) CPU", false)
        case .memory: return usage.map { (Format.bytes($0.memoryBytes), true) }
            ?? (Format.bytes(UInt64(engine.config.memoryGiB) * MachineSpec.gib), false)
        case .disk:
            let gib = engine.activeWorkspace?.diskGiB ?? engine.config.diskGiB
            return (Format.bytes(UInt64(gib) * MachineSpec.gib), false)
        case .ip: return ("—", false)
        case .location:
            return ((engine.activeWorkspace?.dataDiskURL ?? engine.config.dataDiskURL).path, false)
        case .owner: return ("Velox", false)
        }
    }

    private func vmValue(_ id: String) -> (String, Bool) {
        guard let listing = machines.listing(id) else { return ("—", false) }
        guard let spec = listing.spec else {
            return metric == .location ? (listing.bundle.url.path, false)
                 : metric == .owner ? ("Velox", false) : ("—", false)
        }
        let usage = machines.usage(id)
        switch metric {
        case .cpu: return usage.map { (Self.percent($0.cpuPercent), true) } ?? ("\(spec.cpuCount) CPU", false)
        case .memory: return usage.map { (Format.bytes($0.memoryBytes), true) }
            ?? (Format.bytes(spec.memoryBytes), false)
        case .disk: return (Format.bytes(spec.disks.reduce(0) { $0 + $1.sizeBytes }), false)
        case .ip:
            // "—" until the guest runs DHCP; a dimmed IP is an earlier boot's lease (S10).
            return machines.address(id).map { ($0.ip, $0.isLive) } ?? ("—", false)
        case .location: return (listing.bundle.url.path, false)
        case .owner: return ("Velox", false)
        }
    }

    private func appValue(_ key: VMProcessKey) -> (String, Bool) {
        guard let p = machines.foreignProcesses.first(where: { $0.key == key }) else { return ("—", false) }
        // `usage` is read only by the cells that show it: every other cell would otherwise
        // depend on it and redraw on each sampler tick.
        switch metric {
        case .cpu:
            return machines.sampler.usage[key].map { (Self.percent($0.cpuPercent), true) } ?? ("—", false)
        case .memory:
            return machines.sampler.usage[key].map { (Format.bytes($0.memoryBytes), true) } ?? ("—", false)
        case .disk, .ip: return ("—", false)
        case .location: return (p.writableFiles.first ?? "—", false)
        case .owner:
            return (machines.foreignMachine(key, resolvingOwnerApp: false)?.ownerLabel ?? p.owner.label(), false)
        }
    }

    static func percent(_ value: Double) -> String {
        value < 10 ? String(format: "%.1f%%", value) : String(format: "%.0f%%", value)
    }
}

// MARK: - Inspector

/// A short summary of the selected row.
private struct MachineInspector: View {
    let row: MachineRow?
    let showEngineLogs: () -> Void
    @Environment(MachineController.self) private var machines
    @Environment(EngineController.self) private var engine
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openMachineSettings) private var openSettings

    var body: some View {
        switch row {
        case nil:
            ContentUnavailableView("No Selection", systemImage: SidebarItem.machines.systemImage)
        case .engine:
            engineForm
        case .vm(let id):
            vmForm(id)
        case .app(let key):
            if let p = machines.foreignProcesses.first(where: { $0.key == key }),
               let m = machines.foreignMachine(key) { appForm(p, m) }
            else { ContentUnavailableView("Not Running", systemImage: "desktopcomputer") }
        }
    }

    private var engineForm: some View {
        Form {
            Section("Docker Engine") {
                LabeledContent("Status", value: MachineStatus.engine(engine, machines).text)
                if let w = engine.activeWorkspace { LabeledContent("Workspace", value: w.name) }
                LabeledContent("CPUs", value: "\(engine.config.cpuCount)")
                LabeledContent("Memory", value: Format.bytes(UInt64(engine.config.memoryGiB) * MachineSpec.gib))
                LabeledContent("Disk", value: Format.bytes(
                    UInt64(engine.activeWorkspace?.diskGiB ?? engine.config.diskGiB) * MachineSpec.gib))
            }
            Section {
                Button("Open Logs") { showEngineLogs() }
                Button("Settings…") { openWindow(id: WindowID.settings) }
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private func vmForm(_ id: String) -> some View {
        if let listing = machines.listing(id), let spec = listing.spec {
            let session = machines.session(id)
            Form {
                Section(spec.name) {
                    LabeledContent("Status", value: MachineStatus.vm(listing, session).text)
                    LabeledContent("OS", value: spec.guest.displayName)
                    if let error = session?.error {
                        Text(error).font(.caption).foregroundStyle(.red)
                    }
                    if let notice = session?.notice {
                        Text(notice).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section("Hardware") {
                    LabeledContent("CPUs", value: "\(spec.cpuCount)")
                    LabeledContent("Memory", value: Format.bytes(spec.memoryBytes))
                    LabeledContent("Disk", value: Format.bytes(spec.disks.reduce(0) { $0 + $1.sizeBytes }))
                }
                Section("Network") {
                    LabeledContent("Mode", value: Self.modeLabel(spec.network.mode))
                    LabeledContent("MAC", value: spec.network.macAddress)
                    LabeledContent("IP", value: machines.address(id)?.ip ?? "—")
                }
                Section("Storage") {
                    LabeledContent("Checkpoints", value: "\(session?.checkpointCount ?? 0)")
                    LabeledContent("Location") {
                        Text(listing.bundle.url.deletingLastPathComponent().path)
                            .lineLimit(1).truncationMode(.middle)
                            .help(listing.bundle.url.path)
                    }
                }
                if !spec.notes.isEmpty {
                    Section("Notes") { Text(spec.notes).font(.callout) }
                }
                Section {
                    Button("Open") { openWindow(id: WindowID.machine, value: MachineWindowTarget(machineID: id)) }
                    Button("Settings…") { openSettings?(id) }
                    if machines.sshCommand(id) != nil {
                        Button("Copy SSH Command") { machines.copySSHCommand(id) }
                    }
                }
            }
            .formStyle(.grouped)
        } else if let listing = machines.listing(id) {
            ContentUnavailableView {
                Label(MachineStatus.vm(listing, nil).text, systemImage: "questionmark.square.dashed")
            } description: {
                Text(listing.bundle.url.path).lineLimit(2).truncationMode(.middle)
            }
        } else {
            ContentUnavailableView("No Selection", systemImage: SidebarItem.machines.systemImage)
        }
    }

    private func appForm(_ p: VMProcess, _ m: ForeignMachine) -> some View {
        Form {
            Section(m.name) {
                LabeledContent("Owner", value: m.ownerLabel)
                LabeledContent("PID", value: "\(p.pid)")
                LabeledContent("Started", value: p.startedAt.formatted(date: .abbreviated, time: .shortened))
            }
            if !p.writableFiles.isEmpty {
                Section("Files") {
                    ForEach(p.writableFiles, id: \.self) { path in
                        Text((path as NSString).lastPathComponent)
                            .lineLimit(1).truncationMode(.middle)
                            .help(path)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private static func modeLabel(_ mode: MachineSpec.NetworkSpec.Mode) -> String {
        switch mode {
        case .nat: return "NAT"
        case .vmnet: return "Network"
        case .bridged: return "Bridged"
        }
    }
}

// MARK: - Prompts

extension View {
    /// The VM prompts — Rename, Remove, Trash, Force Stop, Start a New List — and the failure
    /// alert, all driven by `MachinePanel`. Hosted by `RootView` on the always-present sidebar
    /// `List`, like `remoteHostPrompts`, so a failure raised while another pane is showing
    /// (a bad .veloxvm or velox:// link) appears at once. The New VM sheet has its own host
    /// (`newMachineSheet`).
    func machinePanelPrompts(_ controller: MachineController) -> some View {
        modifier(MachinePanelPrompts(controller: controller))
    }
}

private struct MachinePanelPrompts: ViewModifier {
    let controller: MachineController

    private var panel: MachinePanel { controller.panel }

    private func showing(_ match: @escaping (MachinePanel.Prompt) -> Bool) -> Binding<Bool> {
        Binding(get: { panel.prompt.map(match) ?? false },
                set: { if !$0, panel.prompt.map(match) == true { panel.dismiss() } })
    }

    func body(content: Content) -> some View {
        @Bindable var panel = controller.panel
        return content
            .alert("Rename VM", isPresented: showing { if case .rename = $0 { true } else { false } }) {
                TextField("Name", text: $panel.text)
                Button("Rename") {
                    if case .rename(let id, _) = panel.prompt, let name = panel.proposedName {
                        Task { await controller.rename(id, to: name) }
                    }
                }
                .disabled(!panel.primaryEnabled)
                Button("Cancel", role: .cancel) { panel.dismiss() }
            }
            .confirmationDialog(title, isPresented: showing { $0 != .newMachine && !Self.isRename($0) },
                                titleVisibility: .visible) {
                confirmButtons
            } message: {
                Text(message)
            }
            .alert("Couldn't Complete", isPresented: Binding(
                get: { panel.error != nil }, set: { if !$0 { panel.error = nil } })) {
                Button("OK", role: .cancel) { panel.error = nil }
            } message: {
                Text(panel.error ?? "")
            }
    }

    private static func isRename(_ p: MachinePanel.Prompt) -> Bool {
        if case .rename = p { return true }
        return false
    }

    private var title: String {
        switch panel.prompt {
        case .delete(_, let name): return "Move “\(name)” to the Trash?"
        case .remove(_, let name): return "Remove “\(name)” from the list?"
        case .forceStop(_, let name): return "Force stop “\(name)”?"
        case .resetList: return "Start a new VM list?"
        default: return ""
        }
    }

    private var message: String {
        switch panel.prompt {
        case .delete: return "Its disks and checkpoints go with it."
        case .remove: return "The VM stays on disk."
        case .forceStop: return "Unsaved work in the VM is lost."
        case .resetList: return "The old list is set aside. VMs stay on disk."
        default: return ""
        }
    }

    @ViewBuilder
    private var confirmButtons: some View {
        switch panel.prompt {
        case .delete(let id, _):
            Button("Move to Trash", role: .destructive) { Task { await controller.delete(id) } }
        case .remove(let id, _):
            Button("Remove") { Task { await controller.removeFromList(id) } }
        case .forceStop(let id, _):
            Button("Force Stop", role: .destructive) {
                let session = controller.session(id)
                panel.dismiss()
                Task { await session?.forceStop() }
            }
        case .resetList:
            Button("Start New List", role: .destructive) { Task { await controller.resetList() } }
        default:
            EmptyView()
        }
        Button("Cancel", role: .cancel) { panel.dismiss() }
    }
}
