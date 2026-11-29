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
    @Environment(\.openMachineSettings) private var openSettings

    @State private var selection: Set<String> = []
    @State private var checkpointsFor: MachineSession?
    @State private var powerPrompt: MachinePowerPrompt?
    @State private var tableLayout: TableColumnCustomization<MachineRow> = TableLayout.load("machines1")
    @AppStorage("machines.inspector") private var showInspector = false

    // MARK: - Rows

    /// The table's rows, built once per body.
    private struct Rows {
        let vm: [MachineRow]
        let app: [MachineRow]
        let all: [MachineRow]
        private let byID: [String: MachineRow]

        init(vm: [MachineRow], app: [MachineRow]) {
            self.vm = vm
            self.app = app
            all = [.engine] + vm + app
            byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        }

        func row(for id: String) -> MachineRow? { byID[id] }
        var selection: TableSelection { TableSelection(rows: all.map(\.id)) }
        func resolve(_ ids: Set<String>) -> [MachineRow] { selection.resolve(ids).compactMap(row(for:)) }
    }

    private var rows: Rows {
        Rows(vm: machines.listings.map { .vm($0.id) }, app: machines.foreignProcesses.map { .app($0.key) })
    }

    private var isEmpty: Bool {
        machines.hasLoaded && machines.listings.isEmpty && machines.manifestError == nil
    }

    // MARK: - Body

    var body: some View {
        let rows = self.rows
        let selected = rows.resolve(selection)
        // The one selected row (and its session), for the toolbar, inspector and shortcuts.
        let focused = selected.count == 1 ? selected[0] : nil
        let session: MachineSession? = if case .vm(let id) = focused { machines.existingSession(id) } else { nil }
        content(rows)
            .toolbar { toolbar(selected, focused, session) }
            .inspector(isPresented: $showInspector) {
                MachineInspector(row: focused, session: session, showEngineLogs: showEngineLogs)
                    .inspectorColumnWidth(min: 240, ideal: 280, max: 400)
            }
            // Keyboard-first, like Containers: ⌘I inspector, ⌘⌫ move the VM to the Trash.
            .background(Group {
                Button("") { showInspector.toggle() }
                    .keyboardShortcut("i").hidden()
                Button("") {
                    if case .vm(let id) = focused, let session = machines.session(id),
                       session.capabilities.delete.isAllowed {
                        machines.panel.begin(.delete(id: session.id, name: session.name))
                    }
                }
                .keyboardShortcut(.delete, modifiers: .command).hidden()
            })
            .safeAreaInset(edge: .top, spacing: 0) { manifestBanner }
            .checkpointsSheet($checkpointsFor)
            .machinePowerConfirmations($powerPrompt)
            .persistTableLayout(tableLayout, "machines1")
            .retaining(machines.sampler)
            .task { await machines.loadIfNeeded() }
            // The resolver file decides whether `<vm>.vm.velox.local` is shown: read once here.
            .task { await engine.refreshContainerDNSStatus() }
    }

    /// The table keeps its full height; with no VMs the empty state sits under its rows.
    private func content(_ rows: Rows) -> some View {
        table(rows)
            .overlay(alignment: .bottom) {
                if isEmpty {
                    ContentUnavailableView {
                        Label("No Virtual Machines", systemImage: SidebarItem.machines.systemImage)
                    } description: {
                        Text("Run macOS or Linux on this Mac.")
                    } actions: {
                        Button("New VM…") { machines.beginNew() }
                        Button("Add Existing…") { Task { await machines.chooseExisting() } }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 48)
                }
            }
    }

    private func table(_ rows: Rows) -> some View {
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
            // The engine is a Velox VM like the others: first in the section, same row shape;
            // only its actions differ (`engineMenu`).
            Section("Velox") {
                TableRow(MachineRow.engine)
                ForEach(rows.vm) { TableRow($0) }
            }
            if !rows.app.isEmpty {
                Section("Other Apps") {
                    ForEach(rows.app) { TableRow($0) }
                }
            }
        }
        .alternatingRowBackgrounds(.disabled)
        .suppressHorizontalScroller()
        .contextMenu(forSelectionType: String.self) { ids in
            menu(for: rows.resolve(ids))
        } primaryAction: { ids in
            guard ids.count == 1, let id = ids.first, let row = rows.row(for: id) else { return }
            open(row)
        }
        .honestSelection($selection) { rows.selection }
    }

    // MARK: - Manifest error

    @ViewBuilder
    private var manifestBanner: some View {
        if let error = machines.manifestError {
            BannerView(text: error, systemImage: "exclamationmark.triangle", tint: .orange) {
                Button("Start a New List…") { machines.panel.begin(.resetList) }
                    .controlSize(.small)
            }
        }
    }

    // MARK: - Actions

    /// Double-click / Return / Open: a VM's window, the engine's log, the owner app.
    private func open(_ row: MachineRow) {
        switch row {
        case .engine:
            showEngineLogs()
        case .vm(let id):
            guard machines.listing(id)?.spec != nil else { return }
            machines.openWindow(id)
        case .app(let key):
            if let machine = machines.foreignMachine(key) { machines.openOwnerApp(machine) }
        }
    }

    // MARK: - Context menu

    @ViewBuilder
    private func menu(for rows: [MachineRow]) -> some View {
        if rows.count == 1 {
            switch rows[0] {
            case .engine: engineMenu
            case .vm(let id): vmMenu(id)
            case .app(let key): if let m = machines.foreignMachine(key) { foreignMenu(m) }
            }
        } else {
            let bulk = MachineBulk(rows, machines)
            if !bulk.ids.isEmpty {
                Button("Start") { bulk.start() }
                    .disabled(!bulk.canStart)
                Button("Shut Down") { bulk.shutDown() }
                    .disabled(!bulk.canShutDown)
                Button("Restart") { bulk.restart() }
                    .disabled(!bulk.canShutDown)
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
        Button("Settings…") { AppPresence.openSettings() }
    }

    @ViewBuilder
    private func vmMenu(_ id: String) -> some View {
        let panel = machines.panel
        if let session = machines.session(id) {
            let caps = session.capabilities
            Button("Open") { open(.vm(id)) }
            Button("Settings…") { openSettings?(id) }
                .disabled(!caps.editSettings.isAllowed)
            Divider()
            if caps.needsInstall {
                Menu("Install macOS") {
                    MachineInstallItems(capability: caps.install) { machines.installMacOS(id, chooseFile: $0) }
                }
                .disabled(!caps.install.isAllowed)
            }
            MachinePowerItems(session: session, showsIcons: false, ask: { powerPrompt = $0 })
            Divider()
            Button("Take Checkpoint") { Task { await session.takeCheckpoint() } }
                .disabled(!caps.checkpoint.isAllowed)
            Button("Checkpoints…") { checkpointsFor = session }
                .disabled(!caps.editSettings.isAllowed)
            Divider()
            Button("Rename…") { panel.begin(.rename(id: id, name: session.name), suggesting: session.name) }
                .disabled(!caps.rename.isAllowed)
            Button("Duplicate") { Task { await machines.duplicate(id) } }
                .disabled(!caps.duplicate.isAllowed)
            Button("Move…") { Task { await machines.move(id) } }
                .disabled(!caps.move.isAllowed)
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
                .disabled(!caps.removeFromList.isAllowed)
            Button("Move to Trash…", role: .destructive) { panel.begin(.delete(id: id, name: session.name)) }
                .disabled(!caps.delete.isAllowed)
        } else if let listing = machines.listing(id) {
            // Not found / unreadable: nothing to run, only ways out.
            Button("Show in Finder") { machines.revealInFinder(id) }
                .disabled(!listing.bundle.exists)
            Button("Remove from List…") { panel.begin(.remove(id: id, name: listing.displayName)) }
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
    private func toolbar(_ selected: [MachineRow], _ focused: MachineRow?,
                         _ session: MachineSession?) -> some ToolbarContent {
        let bulk = MachineBulk(selected, machines)
        // The engine row alone has its own control; with VMs selected, Start and Shut Down
        // act on those.
        let engineOnly = selected == [.engine]
        ToolbarItem(placement: .primaryAction) {
            Menu {
                Button("New VM…") { machines.beginNew() }
                Button("Add Existing…") { Task { await machines.chooseExisting() } }
            } label: { Label("New VM", systemImage: "plus") } primaryAction: { machines.beginNew() }
                .help("New VM")
        }
        ToolbarItem(placement: .primaryAction) {
            ControlGroup {
                Button {
                    if engineOnly { runEngine(start: true) } else { bulk.start() }
                } label: { Label("Start", systemImage: "play.fill") }
                    .help(engineOnly ? engineControl?.reason ?? "Start" : startHelp(bulk))
                    .disabled(engineOnly ? !engineCan(start: true) : !bulk.canStart)
                Button {
                    if engineOnly { runEngine(start: false) } else { bulk.shutDown() }
                } label: { Label("Shut Down", systemImage: "power") }
                    .help(engineOnly ? engineControl?.reason ?? "Shut Down" : shutDownHelp(bulk))
                    .disabled(engineOnly ? !engineCan(start: false) : !bulk.canShutDown)
            }
        }
        ToolbarItem(placement: .primaryAction) {
            Button {
                if case .vm(let id) = focused { checkpointsFor = machines.session(id) }
            } label: {
                Label("Checkpoints", systemImage: CheckpointsView.symbol)
            }
            .help(session?.capabilities.editSettings.reason ?? "Checkpoints")
            .disabled(!checkpointsEnabled(focused, session))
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
                Task { await machines.reload(refreshingFacts: true) }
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

    private func engineCan(start: Bool) -> Bool {
        guard let c = engineControl else { return false }
        return c.isEnabled && c.isStart == start
    }

    private func runEngine(start: Bool) {
        if engineCan(start: start) { engineControl?.run() }
    }

    /// One VM: Start, Resume, or why neither can. Several: what the button does.
    private func startHelp(_ bulk: MachineBulk) -> String {
        guard bulk.ids.count == 1 else { return "Start" }
        if let session = bulk.sessions.first { return session.startHelp }
        return machines.hasSavedState(bulk.ids[0]) ? "Resume" : "Start"
    }

    private func shutDownHelp(_ bulk: MachineBulk) -> String {
        guard bulk.ids.count == 1, let session = bulk.sessions.first else { return "Shut Down" }
        return session.capabilities.shutDown.reason ?? "Shut Down"
    }

    /// A VM nobody touched yet is off: Checkpoints opens once the listing is readable.
    private func checkpointsEnabled(_ row: MachineRow?, _ session: MachineSession?) -> Bool {
        guard case .vm(let id) = row else { return false }
        if let session { return session.capabilities.editSettings.isAllowed }
        return machines.listing(id)?.spec != nil
    }
}

/// Power actions over several VMs, for the toolbar and the context menu: each VM acts where
/// its own capabilities allow. Reads existing sessions only; Start makes the missing ones.
@MainActor
private struct MachineBulk {
    /// The selected Velox VMs.
    let ids: [String]
    /// Their sessions, where one exists.
    let sessions: [MachineSession]
    private let machines: MachineController

    init(_ rows: [MachineRow], _ machines: MachineController) {
        ids = rows.compactMap { if case .vm(let id) = $0 { id } else { nil } }
        sessions = ids.compactMap(machines.existingSession)
        self.machines = machines
    }

    var canStart: Bool {
        sessions.contains { $0.capabilities.start.isAllowed || $0.capabilities.resume.isAllowed }
            || ids.contains { machines.existingSession($0) == nil && machines.isStartable($0) }
    }
    var canShutDown: Bool { sessions.contains { $0.capabilities.shutDown.isAllowed } }

    func start() {
        for id in ids { machines.session(id)?.startOrResume() }
    }

    func shutDown() {
        for s in sessions where s.capabilities.shutDown.isAllowed { Task { await s.shutDown() } }
    }

    func restart() {
        for s in sessions where s.capabilities.shutDown.isAllowed { Task { await s.restart() } }
    }
}

private extension MachineController {
    /// A VM with no session is off: it can start once readable and installed.
    func isStartable(_ id: String) -> Bool {
        listing(id)?.spec?.isInstalled == true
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
                    .help(dnsHostname ?? "")
                if let subtitle {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
    }

    private var icon: String {
        switch row {
        case .engine: return MachineSpec.Guest.linux.symbol
        case .vm(let id):
            return machines.listing(id)?.spec?.guest.symbol ?? "questionmark.square.dashed"
        case .app: return "desktopcomputer"
        }
    }

    private var title: String {
        switch row {
        case .engine: return VMConfiguration.engineDisplayLabel
        case .vm(let id):
            return machines.listing(id)?.displayName ?? id
        case .app(let key):
            return machines.foreignMachine(key)?.name ?? "VM"
        }
    }

    /// `<vm>.vm.velox.local`, local VMs only.
    private var dnsHostname: String? {
        if case .vm(let id) = row { return machines.dnsHostname(id) }
        return nil
    }

    private var subtitle: String? {
        switch row {
        case .engine:
            let os = MachineSpec.Guest.linux.displayName
            return engine.activeWorkspace.map { "\(os) · \($0.name)" } ?? os
        case .vm(let id): return machines.listing(id)?.spec?.guest.displayName
        case .app(let key):
            return machines.foreignMachine(key)?.ownerLabel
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
                .lineLimit(1)
                .statusCapsule(tint: s.tint)
            }
        }
        .help(s.help ?? s.text)
    }

    private var status: MachineStatus {
        switch row {
        case .engine: return MachineStatus.engine(engine, machines)
        case .vm(let id):
            return MachineStatus.vm(id, in: machines)
        case .app(let key):
            guard let p = machines.sampler.process(key) else {
                return MachineStatus(text: "Stopped", tint: .secondary)
            }
            return p.isOtherUser ? MachineStatus(text: "Other user", tint: .secondary)
                                 : MachineStatus(text: "Running", tint: .green, since: p.startedAt)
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
            .help(metric == .location ? locationHelp : "")
    }

    /// The full path behind a Location cell's `~` path.
    private var locationHelp: String {
        switch row {
        case .engine: return engineDisk.path
        case .vm(let id): return machines.listing(id)?.bundle.url.path ?? ""
        case .app(let key): return machines.sampler.process(key)?.writableFiles.first ?? ""
        }
    }

    private var engineDisk: URL { engine.activeWorkspace?.dataDiskURL ?? engine.config.dataDiskURL }

    /// The configured vCPU count, while no live number is sampled.
    private static func cores(_ n: Int) -> String { "\(n) \(n == 1 ? "core" : "cores")" }

    private var value: (String, Bool) {
        switch row {
        case .engine: return engineValue
        case .vm(let id): return vmValue(id)
        case .app(let key): return appValue(key)
        }
    }

    // `usage` is read only by the cells that show it: every other cell would otherwise depend
    // on it and redraw on each sampler tick.
    private var engineValue: (String, Bool) {
        switch metric {
        case .cpu: return machines.engineUsage.map { (Format.cpu($0.cpuPercent), true) }
            ?? (Self.cores(engine.config.cpuCount), false)
        case .memory: return machines.engineUsage.map { (Format.bytes($0.memoryBytes), true) }
            ?? (Format.bytes(engine.configuredMemoryBytes), false)
        case .disk: return (Format.bytes(engine.activeDiskBytes), false)
        case .ip: return ("—", false)
        case .location:
            return (Format.tildePath(engineDisk), false)
        case .owner: return ("Velox", false)
        }
    }

    private func vmValue(_ id: String) -> (String, Bool) {
        guard let listing = machines.listing(id) else { return ("—", false) }
        guard let spec = listing.spec else {
            return metric == .location ? (Format.tildePath(listing.bundle.url), false)
                 : metric == .owner ? ("Velox", false) : ("—", false)
        }
        switch metric {
        case .cpu:
            return machines.usage(id).map { (Format.cpu($0.cpuPercent), true) } ?? (Self.cores(spec.cpuCount), false)
        case .memory: return machines.usage(id).map { (Format.bytes($0.memoryBytes), true) }
            ?? (Format.bytes(spec.memoryBytes), false)
        case .disk: return (Format.bytes(spec.totalDiskBytes), false)
        case .ip:
            // "—" until the guest runs DHCP; a dimmed IP is an earlier boot's lease.
            return machines.address(id).map { ($0.ip, $0.isLive) } ?? ("—", false)
        case .location: return (Format.tildePath(listing.bundle.url), false)
        case .owner: return ("Velox", false)
        }
    }

    private func appValue(_ key: VMProcessKey) -> (String, Bool) {
        guard let p = machines.sampler.process(key) else { return ("—", false) }
        switch metric {
        case .cpu:
            return machines.sampler.usage[key].map { (Format.cpu($0.cpuPercent), true) } ?? ("—", false)
        case .memory:
            return machines.sampler.usage[key].map { (Format.bytes($0.memoryBytes), true) } ?? ("—", false)
        case .disk, .ip: return ("—", false)
        case .location: return (p.writableFiles.first ?? "—", false)
        case .owner:
            return (machines.foreignMachine(key)?.ownerLabel ?? p.owner.label(), false)
        }
    }
}

// MARK: - Inspector

/// A short summary of the selected row.
private struct MachineInspector: View {
    let row: MachineRow?
    /// The selected VM's session (`row` is `.vm`).
    let session: MachineSession?
    let showEngineLogs: () -> Void
    @Environment(MachineController.self) private var machines
    @Environment(EngineController.self) private var engine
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
            if let p = machines.sampler.process(key),
               let m = machines.foreignMachine(key) { appForm(p, m) }
            else { ContentUnavailableView("Not Running", systemImage: "desktopcomputer") }
        }
    }

    private var engineForm: some View {
        Form {
            Section(VMConfiguration.engineDisplayLabel) {
                LabeledContent("Status", value: MachineStatus.engine(engine, machines).text)
                if let w = engine.activeWorkspace { LabeledContent("Workspace", value: w.name) }
                LabeledContent("CPUs", value: "\(engine.config.cpuCount)")
                LabeledContent("Memory", value: Format.bytes(engine.configuredMemoryBytes))
                LabeledContent("Disk", value: Format.bytes(engine.activeDiskBytes))
            }
            Section {
                Button("Open Logs") { showEngineLogs() }
                Button("Settings…") { AppPresence.openSettings() }
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private func vmForm(_ id: String) -> some View {
        if let listing = machines.listing(id), let spec = listing.spec {
            Form {
                Section(spec.name) {
                    LabeledContent("Status", value: MachineStatus.vm(id, in: machines).text)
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
                    LabeledContent("Disk", value: Format.bytes(spec.totalDiskBytes))
                }
                Section("Network") {
                    LabeledContent("Connection") { MachineConnectionLabel(network: spec.network) }
                    LabeledContent("MAC Address") {
                        Text(spec.network.macAddress).monospaced().textSelection(.enabled)
                    }
                    if let host = machines.dnsHostname(id) {
                        LabeledContent("DNS Name") {
                            Text(host).monospaced().textSelection(.enabled)
                        }
                    }
                    LabeledContent("IP Address") {
                        let address = session?.address
                        Text(address?.ip ?? "—")
                            .monospaced().textSelection(.enabled)
                            .foregroundStyle(address?.isLive == false ? .tertiary : .secondary)
                    }
                }
                Section("Storage") {
                    LabeledContent("Checkpoints", value: session.map { "\($0.checkpointCount)" } ?? "—")
                    LabeledContent("Location") {
                        Text(Format.tildePath(listing.bundle.url.deletingLastPathComponent()))
                            .lineLimit(1).truncationMode(.middle)
                            .help(listing.bundle.url.path)
                    }
                }
                if !spec.notes.isEmpty {
                    Section("Notes") { Text(spec.notes).font(.callout) }
                }
                Section {
                    Button("Open") { machines.openWindow(id) }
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
                Text(Format.tildePath(listing.bundle.url)).lineLimit(2).truncationMode(.middle)
                    .help(listing.bundle.url.path)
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
}

/// NAT, the joined Velox network's name, or "Bridged · <interface>". The names are read off
/// main (the network manifest, VZ's interface list), once per network setting.
private struct MachineConnectionLabel: View {
    let network: MachineSpec.NetworkSpec
    @State private var name: String?

    var body: some View {
        Text(text)
            .task(id: network) {
                let network = self.network
                let found = await Task.detached(priority: .utility) { Self.lookUp(network) }.value
                if !Task.isCancelled { name = found }
            }
    }

    private var text: String {
        switch network.mode {
        case .nat: return network.mode.displayName
        case .vmnet: return name ?? network.mode.displayName
        case .bridged:
            guard let iface = name ?? network.bridgeInterface else { return network.mode.displayName }
            return "\(network.mode.displayName) · \(iface)"
        }
    }

    nonisolated private static func lookUp(_ network: MachineSpec.NetworkSpec) -> String? {
        switch network.mode {
        case .nat: return nil
        case .vmnet:
            guard let id = network.networkID else { return nil }
            return (try? MachineNetworkStore.load())?.networks.first { $0.id == id }?.name
        case .bridged:
            guard let id = network.bridgeInterface else { return nil }
            return BridgedNetworking.interfaces().first { $0.id == id }?.name
        }
    }
}

// MARK: - Prompts

extension View {
    /// The VM prompts — Rename, Remove, Trash, Start a New List — and the failure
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
            .alert("Action failed", isPresented: Binding(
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
        case .resetList: return "Start a new VM list?"
        default: return ""
        }
    }

    private var message: String {
        switch panel.prompt {
        case .delete: return "Its disks and checkpoints go with it."
        case .remove: return "The VM stays on disk."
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
        case .resetList:
            Button("Start New List", role: .destructive) { Task { await controller.resetList() } }
        default:
            EmptyView()
        }
        Button("Cancel", role: .cancel) { panel.dismiss() }
    }
}
