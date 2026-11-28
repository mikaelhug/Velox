import SwiftUI
import VeloxCore

/// The menu-bar panel's two tabs. Remembered across launches (`@AppStorage`).
enum MenuBarTab: String, CaseIterable {
    case containers
    case machines

    static let storageKey = "menuBarTab"

    var label: String {
        switch self {
        case .containers: return "Containers"
        case .machines: return "VMs"
        }
    }
}

/// The panel's VMs tab: one row per Velox VM — status dot, name, uptime, CPU/RAM — with
/// Open / Start / Stop. Everything comes from `MachineController`; nothing here acts on a VM
/// itself (§10).
///
/// Costs nothing while the panel is closed: the list loads on first show (`loadIfNeeded`, the
/// controller's `init` reads nothing) and the stats sampler is retained only while this tab is
/// on screen — its visible-only measurement (§8).
struct MenuBarMachinesTab: View {
    @Environment(MachineController.self) private var machines

    private static let maxRows = 7

    /// Saved-state flags for rows with no session yet, stat'ed off main once per list change —
    /// never from a row's body (a relocated bundle may sit on a slow volume).
    @State private var savedState: [String: Bool] = [:]

    var body: some View {
        content
            .task { await machines.loadIfNeeded() }
            .task(id: machines.listings) { await loadSavedState(machines.listings) }
            .retaining(machines.sampler)
    }

    private func loadSavedState(_ listings: [MachineListing]) async {
        let bundles = listings.map { ($0.id, $0.bundle) }
        let flags = await Task.detached(priority: .utility) {
            Dictionary(bundles.map { ($0.0, $0.1.hasSavedState) }, uniquingKeysWith: { a, _ in a })
        }.value
        if !Task.isCancelled, flags != savedState { savedState = flags }
    }

    @ViewBuilder
    private var content: some View {
        let listings = machines.listings.filter { $0.spec != nil }
        if machines.manifestError != nil {
            note("Can't read VM list")
        } else if !machines.hasLoaded {
            ProgressView().controlSize(.small)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 2)
        } else if listings.isEmpty {
            note("No virtual machines")
        } else {
            // Existing sessions only: a row for a VM nobody touched yet takes its state from
            // `savedState`, so opening the panel never builds a session per VM. The session
            // table itself isn't observed; `runningCount` is, and it moves on every start/stop
            // made anywhere (window, CLI document, quit path), so a new session shows up here.
            let _ = machines.runningCount
            let sessions = Dictionary(machines.sessions.map { ($0.id, $0) },
                                      uniquingKeysWith: { a, _ in a })
            let rows = VStack(alignment: .leading, spacing: 7) {
                ForEach(listings) { listing in
                    MachineQuickRow(listing: listing, session: sessions[listing.id],
                                    hasSavedState: savedState[listing.id] ?? false)
                }
            }
            if listings.count <= Self.maxRows {
                rows
            } else {
                ScrollView { rows }.frame(height: 280)
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.caption).foregroundStyle(.secondary)
            .padding(.vertical, 2)
            .padding(.horizontal, 24)
    }
}

/// One Velox VM in the panel, sized like `ContainerQuickRow`.
private struct MachineQuickRow: View {
    @Environment(MachineController.self) private var machines

    let listing: MachineListing
    let session: MachineSession?
    let hasSavedState: Bool

    /// The session this row's own Start created. Held here so the row observes it (state,
    /// error) from the first click, before `runningCount` moves — or if the start fails and
    /// it never does.
    @State private var started: MachineSession?

    private var current: MachineSession? { session ?? started }

    private var state: MachineRunState {
        current?.state ?? (hasSavedState ? .suspended : .stopped)
    }

    private var name: String { current?.name ?? listing.spec?.name ?? listing.id }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Circle().fill(state.dotColor)
                .frame(width: 6, height: 6)
                .help(state.label)
            VStack(alignment: .leading, spacing: 1) {
                Button { machines.openWindow(listing.id) } label: {
                    Text(name)
                        .font(.callout.weight(.medium))
                        .lineLimit(1).truncationMode(.middle)
                }
                .buttonStyle(.plain)
                .help("Open \(name)")
                detail
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: 200, alignment: .leading)
            Spacer(minLength: 8)
            controls
        }
        .contextMenu { if let session = current { menu(session) } }
    }

    /// Secondary actions; the sheet lives in the VM's window.
    @ViewBuilder
    private func menu(_ session: MachineSession) -> some View {
        let caps = session.capabilities
        Button("Suspend") { Task { await session.suspend() } }
            .disabled(!caps.suspend.isAllowed)
        Button("Take Checkpoint") { Task { await session.takeCheckpoint() } }
            .disabled(!caps.checkpoint.isAllowed)
    }

    @ViewBuilder
    private var detail: some View {
        if let error = current?.error {
            Text(error)
                .foregroundStyle(.red)
                .truncationMode(.tail)
                .help(error)
        } else if let session = current, session.isLive, let since = session.startedAt {
            HStack(spacing: 0) {
                UptimeLabel(since: since)
                if let usage = machines.usage(listing.id) {
                    // Verbatim: Int interpolation in a Text literal is locale-formatted.
                    Text(verbatim: " · \(Int(usage.cpuPercent))% · \(Format.bytes(usage.memoryBytes))")
                }
            }
        } else {
            Text(state.label)
        }
    }

    @ViewBuilder
    private var controls: some View {
        HStack(spacing: 8) {
            Button { machines.openWindow(listing.id) } label: { Image(systemName: "macwindow") }
                .help("Open")
            powerButton
        }
        .buttonStyle(.plain).foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var powerButton: some View {
        let session = current
        let caps = session?.capabilities
        switch state {
        case .stopped where needsInstall:   // never suspended: nothing has run
            Menu {
                Button("Latest") { install(chooseFile: false) }
                Button("Choose IPSW…") { install(chooseFile: true) }
            } label: { Image(systemName: "arrow.down.circle") }
                .menuStyle(.button).menuIndicator(.hidden).fixedSize()
                .help("Install macOS")
        case .stopped, .suspended:
            Button(action: start) { Image(systemName: "play.fill") }
                .help(state == .suspended ? "Resume" : "Start")
                .disabled(caps.map { !$0.start.isAllowed } ?? false)
        case .paused:
            Button { Task { await session?.resume() } } label: { Image(systemName: "play.fill") }
                .help("Resume")
                .disabled(!(caps?.resume.isAllowed ?? false))
        case .running:
            if session?.shutdownOverdue == true {
                // Force Stop asks first; that confirmation lives in the VM's window.
                Button { machines.openWindow(listing.id) } label: {
                    Image(systemName: "exclamationmark.triangle.fill")
                }
                .foregroundStyle(.orange)
                .help("Not responding. Open to force stop.")
            } else {
                Button { Task { await session?.suspend() } } label: { Image(systemName: "moon.fill") }
                    .help(caps?.suspend.reason ?? "Suspend")
                    .disabled(!(caps?.suspend.isAllowed ?? false))
                Button { Task { await session?.restart() } } label: { Image(systemName: "arrow.clockwise") }
                    .help("Restart")
                    .disabled(!(caps?.shutDown.isAllowed ?? false))
                Button { Task { await session?.shutDown() } } label: { Image(systemName: "stop.fill") }
                    .help(listing.spec?.guest == .macOS ? "Shut Down" : "Stop")
                    .disabled(!(caps?.shutDown.isAllowed ?? false))
            }
        case .starting, .stopping, .saving, .restoring, .installing:
            ProgressView().controlSize(.mini)
        }
    }

    /// No macOS installed yet (a failed or cancelled install): offer Install, not Start. Read
    /// from the listing while no session exists, so looking creates none.
    private var needsInstall: Bool {
        if let current { return current.capabilities.needsInstall }
        return listing.spec.map { !$0.isInstalled } ?? false
    }

    /// `MachineController.installMacOS`, observing the session it uses (like `start`).
    private func install(chooseFile: Bool) {
        if let session = machines.installMacOS(listing.id, chooseFile: chooseFile) { started = session }
    }

    /// `MachineController.start`, with the session taken first so this row observes it
    /// before the boot begins (the controller returns that same session).
    private func start() {
        guard let session = current ?? machines.session(listing.id) else { return }
        started = session
        let id = listing.id
        Task { await machines.start(id) }
    }
}

private extension MachineRunState {
    var label: String {
        switch self {
        case .stopped: return "Stopped"
        case .suspended: return "Suspended"
        case .starting: return "Starting"
        case .running: return "Running"
        case .paused: return "Paused"
        case .stopping: return "Stopping"
        case .saving: return "Saving"
        case .restoring: return "Restoring"
        case .installing: return "Installing"
        }
    }

    var dotColor: Color {
        switch self {
        case .running: return .green
        case .paused, .suspended: return .indigo
        case .starting, .stopping, .saving, .restoring, .installing: return .yellow
        case .stopped: return .secondary.opacity(0.5)
        }
    }
}
