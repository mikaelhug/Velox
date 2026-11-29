import SwiftUI
import VeloxCore

/// The menu-bar quick panel (`.window` style): engine status + control, the running
/// containers with their launchpads (ports, domain, stop), a live CPU/MEM line, and
/// shortcuts into the dashboard. Most day-to-day interactions are a glance-and-click
/// here that never opens the dashboard. The panel's body is evaluated only while it's
/// open and the stats streams are retained only then — closed, it costs nothing.
///
/// Two tabs: Containers (the engine's) and VMs (`MenuBarMachinesTab`). Each retains only
/// its own measurement, so the hidden tab costs nothing either.
struct MenuBarContentView: View {
    @Environment(EngineController.self) private var engine
    @Environment(MachineController.self) private var machines
    @AppStorage(MenuBarTab.storageKey) private var tab: MenuBarTab = .containers

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            if engine.availableUpdate?.isUpdateAvailable == true {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.up.circle.fill").foregroundStyle(.tint)
                    Text(verbatim: "Velox \(engine.availableUpdate?.latestVersion ?? "update") available")
                        .font(.caption)
                    Spacer()
                    Button(engine.updateInProgress ? "Installing…" : "Install") {
                        engine.applyUpdate()
                    }
                    .controlSize(.small)
                    .disabled(engine.updateInProgress)
                }
            }
            Picker("View", selection: $tab) {
                ForEach(MenuBarTab.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            if tab == .machines {
                Divider()
                MenuBarMachinesTab()
            } else if engine.state.isRunning, let store = engine.resources {
                let running = store.containers.filter(\.isRunning)
                Divider()
                if running.isEmpty {
                    MenuBarNote("No running containers")
                } else {
                    // Compose projects group under a small header with a stop-project
                    // button; standalone containers list first.
                    let standalone = running.filter { $0.composeProject == nil }
                    let projects = Dictionary(grouping: running.filter { $0.composeProject != nil },
                                              by: { $0.composeProject ?? "" })
                        .sorted { $0.key < $1.key }
                    MenuBarRows(count: running.count + projects.count) {
                        ForEach(standalone) { c in quickRow(c) }
                        ForEach(projects, id: \.key) { name, members in
                            HStack(spacing: 5) {
                                Image(systemName: "square.stack.3d.up.fill")
                                    .font(.caption2).foregroundStyle(.blue)
                                Text(name).font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary).lineLimit(1)
                                Spacer()
                                Button { stop(members) } label: { Image(systemName: "stop.fill") }
                                    .buttonStyle(.plain).foregroundStyle(.secondary)
                                    .help("Stop project “\(name)”")
                            }
                            ForEach(members) { c in quickRow(c).padding(.leading, 10) }
                        }
                    }
                    if let stats = engine.stats { UsageLine(stats: stats) }
                }
            } else {
                Divider()
                MenuBarNote(engine.state == .napping ? "Engine idle"
                            : machines.engineRunsElsewhere ? "Run by velox start"
                            : "Engine not running")
            }
            Divider()
            footer
        }
        .padding(12)
        // Compact fixed width: MenuBarExtra's window doesn't reliably honor a
        // fixedSize content hug (it proposes its own width), so size explicitly to
        // the footer row plus a little air. Long names/domains truncate in
        // the rows (230pt text cap) rather than widening the panel.
        .frame(width:270, alignment: .leading)
        .retaining(tab == .containers && engine.state.isRunning ? engine.stats : nil)
        // The panel window would otherwise never shrink.
        .fitsMenuBarPanelHeight()
    }

    private func quickRow(_ c: ContainerSummary) -> some View {
        ContainerQuickRow(container: c) { stop([c]) }
    }

    /// Stop one or many containers concurrently (a project header stops its members).
    private func stop(_ containers: [ContainerSummary]) {
        let docker = engine.actionDocker
        Task {
            await withTaskGroup(of: Void.self) { group in
                for c in containers {
                    group.addTask { try? await docker.stopContainer(c.id) }
                }
            }
        }
    }

    // MARK: header / footer

    private var header: some View {
        HStack(spacing: 8) {
            let status = MachineStatus.engine(engine, machines)
            Label { Text(statusText(status)).font(.callout.weight(.medium)) }
                icon: { statusIcon(status) }
                .labelStyle(.titleAndIcon)
                .help(status.help ?? "")
            Spacer()
            engineControl
        }
        // Keeps the VM process list current while the panel is open (nothing sampled), so a
        // `velox start` engine reads Running with a blocked Stop, not a Start that would fail.
        .retaining(machines.sampler.retainer(.presence))
    }

    /// Start / Stop / Resume through the shared `EngineControl` rule, plus the menu's own
    /// onboarding hand-off to the dashboard.
    @ViewBuilder
    private var engineControl: some View {
        if engine.isEngineOwned {
            // A disk move, workspace switch or clone owns the engine and drives it itself.
            ProgressView().controlSize(.small)
        } else if engine.needsOnboarding {
            Button("Finish Setup…") { AppPresence.openDashboard() }.controlSize(.small)
        } else if let control = EngineControl(engine, runsElsewhere: machines.engineRunsElsewhere) {
            Button(control.title) { control.run() }
                .controlSize(.small)
                .disabled(control.blocker == .runsElsewhere)
                .help(control.reason ?? "")
        } else {
            ProgressView().controlSize(.small)
        }
    }

    private var footer: some View {
        HStack {
            Button("Dashboard") { AppPresence.openDashboard() }.keyboardShortcut("d")
            Button("Settings") { AppPresence.openSettings() }.keyboardShortcut(",")
            Spacer()
            // `AppTerminationDelegate` flushes the guest and stops the engine for every
            // quit route; don't stop it here as well. This is the explicit quit: running VMs
            // are settled per `QuitPlan` instead of Velox staying in the menu bar.
            Button("Quit Velox") { AppTerminationDelegate.quitExplicitly() }
            .keyboardShortcut("q")
        }
        .controlSize(.small)
    }

    /// Status line. While Resource Saver is reclaiming idle RAM, say so — it
    /// matches the moon badge on the menu-bar icon.
    /// Text and tint come from the one engine mapping (`MachineStatus.engine`, §10), so the
    /// header agrees with the control beside it and with the VMs tab.
    private func statusText(_ status: MachineStatus) -> String {
        if engine.state.isRunning && engine.isResourceSaving { return "Velox is idle" }
        return "Velox is \(status.text.lowercased())"
    }

    private func statusIcon(_ status: MachineStatus) -> some View {
        let state: EngineState = machines.engineRunsElsewhere ? .running : engine.state
        return Image(systemName: state.menuBarSymbol)
            .font(.system(size: 13))
            .foregroundStyle(status.tint)
    }
}

/// One running container in the panel: name + its launchpads (domain, ports) and a
/// stop button. The same affordances as the dashboard row, panel-sized.
private struct ContainerQuickRow: View {
    let container: ContainerSummary
    let stop: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Circle().fill(container.isUnhealthy ? Color.orange : .green)
                .frame(width: 6, height: 6)
                .help(container.isUnhealthy ? "Healthcheck failing" : "Running")
            // Cap the text column so one long name/domain can't widen the whole
            // panel — it truncates in the middle instead (the click still works).
            VStack(alignment: .leading, spacing: 1) {
                Text(container.displayName)
                    .font(.callout.weight(.medium))
                    .lineLimit(1).truncationMode(.middle)
                HStack(spacing: 8) {
                    if let domain = container.namedAccessDomain {
                        Button {
                            RowActions.openDomain(domain)
                        } label: {
                            Text(domain).lineLimit(1).truncationMode(.middle)
                        }
                        .buttonStyle(.plain).font(.caption2).foregroundStyle(.link)
                        .help("Open http://\(domain)/")
                    }
                    // Port links render as capsule chips so they read as their own
                    // buttons (localhost:<port>), not as a suffix of the domain link
                    // beside them. String-built titles on purpose: a literal with an
                    // Int interpolation becomes a LocalizedStringKey and locale number
                    // grouping turns port 3000 into "3 000".
                    let bindings = container.publishedBindings
                    ForEach(bindings.prefix(3), id: \.self) { p in
                        if let pub = p.publicPort {
                            Button {
                                RowActions.openPort(pub)
                            } label: {
                                Text(":" + String(pub))
                                    .font(.caption2.monospaced())
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.link)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(.quaternary.opacity(0.5), in: Capsule())
                            .help("Open http://localhost:" + String(pub) + "/")
                        }
                    }
                    if bindings.count > 3 {
                        Text("+" + String(bindings.count - 3))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: 230, alignment: .leading)
            Spacer(minLength: 8)
            Button(action: stop) {
                Image(systemName: "stop.fill")
            }
            .buttonStyle(.plain).foregroundStyle(.secondary)
            .help("Stop \(container.displayName)")
        }
    }
}

/// Aggregate live CPU/MEM across the running containers (the streams the panel
/// retains while open).
private struct UsageLine: View {
    let stats: StatsStore

    var body: some View {
        // Read the store's published aggregates (already summed, refreshed at ~1 Hz) rather
        // than re-reducing `latest` here — which would also re-render this line on every raw
        // per-container sample.
        // Verbatim: Int interpolation in a Text literal is locale-formatted.
        Text(verbatim: "\(Format.cpu(stats.totalCPU)) CPU · \(Format.bytes(stats.totalMemBytes)) RAM")
            .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
    }
}

/// A panel list: up to `maxRows` rows inline; beyond that the whole list scrolls in a
/// fixed-height viewport (like the Wi-Fi menu), so every row stays reachable.
struct MenuBarRows<Content: View>: View {
    static var maxRows: Int { 7 }

    /// Rows `content` draws, headers included.
    let count: Int
    @ViewBuilder let content: Content

    var body: some View {
        let rows = VStack(alignment: .leading, spacing: 7) { content }
        if count <= Self.maxRows {
            rows
        } else {
            ScrollView { rows }.frame(height: 280)
        }
    }
}

/// A one-line note in place of an empty list.
struct MenuBarNote: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.caption).foregroundStyle(.secondary)
            .padding(.vertical, 2)
            .padding(.horizontal, 24)
    }
}
