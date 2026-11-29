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

/// The panel's VMs tab: the Docker engine VM first, then one row per Velox VM — status dot,
/// name, uptime, CPU/RAM — with Open and power controls inline, the rest in its context menu.
/// Everything comes from `MachineController` / `EngineController`; nothing here acts on a VM
/// itself (§10). Kept as plain as the Containers tab: no creation or navigation buttons.
///
/// Costs nothing while the panel is closed: the list loads on first show (`loadIfNeeded`, the
/// controller's `init` reads nothing) and the stats sampler is retained only while this tab is
/// on screen — its visible-only measurement (§8). Unconditionally: whether a VM runs is what
/// the sampler finds out (a `velox start` engine is known only from its process), and it ticks
/// only once it has something of Velox's to measure.
struct MenuBarMachinesTab: View {
    @Environment(MachineController.self) private var machines

    var body: some View {
        content
            .task { await machines.loadIfNeeded() }
            .retaining(machines.sampler.retainer(.velox))
    }

    @ViewBuilder
    private var content: some View {
        let listings = machines.listings.filter { $0.spec != nil }
        MenuBarRows(count: listings.count + 1) {
            EngineQuickRow()
            if machines.manifestError != nil {
                MenuBarNote("Can't read VM list")
            } else if machines.hasLoaded {
                // Existing sessions only: a row for a VM nobody touched yet takes its state from
                // `hasSavedState`, so opening the panel never builds a session per VM.
                ForEach(listings) { listing in
                    MachineQuickRow(listing: listing, current: machines.existingSession(listing.id),
                                    hasSavedState: machines.hasSavedState(listing.id))
                }
            }
        }
    }
}

/// The layout every row in the VMs tab shares, sized like `ContainerQuickRow`: status dot,
/// name (click opens), a secondary line, and trailing controls.
private struct QuickRowLayout<Detail: View, Controls: View>: View {
    let status: MachineStatus
    let name: String
    let open: () -> Void
    @ViewBuilder let detail: Detail
    @ViewBuilder let controls: Controls

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Circle().fill(status.tint)
                .frame(width: 6, height: 6)
                .help(status.help ?? status.text)
            VStack(alignment: .leading, spacing: 1) {
                Button(action: open) {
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
            HStack(spacing: 8) { controls }
                .buttonStyle(.plain).foregroundStyle(.secondary)
        }
    }
}

/// The Docker engine VM: same row as any VM; Open shows its log, power is `EngineControl`.
private struct EngineQuickRow: View {
    @Environment(MachineController.self) private var machines
    @Environment(EngineController.self) private var engine

    var body: some View {
        let status = MachineStatus.engine(engine, machines)
        let control = EngineControl(engine, runsElsewhere: machines.engineRunsElsewhere)
        QuickRowLayout(status: status, name: VMConfiguration.engineDisplayLabel, open: openLogs) {
            if status.busy {
                Text(status.text)
            } else if let since = status.since {
                HStack(spacing: 0) {
                    UptimeLabel(since: since)
                    if let usage = machines.engineUsage {
                        Text(verbatim: " · \(Format.cpu(usage.cpuPercent)) · \(Format.bytes(usage.memoryBytes))")
                    }
                }
            } else {
                Text(status.text)
            }
        } controls: {
            Button(action: openLogs) {
                Label("Open Logs", systemImage: "doc.text.magnifyingglass").labelStyle(.iconOnly)
            }
            .help("Open Logs")
            if let control {
                Button { control.run() } label: {
                    Label(control.title, systemImage: control.kind == .stop ? "power" : "play.fill")
                        .labelStyle(.iconOnly)
                }
                .help(control.reason ?? control.title)
                .disabled(!control.isEnabled)
            } else {
                ProgressView().controlSize(.mini).accessibilityLabel(status.text)
            }
        }
        .contextMenu {
            Button("Open Logs", action: openLogs)
            Button("Settings…") { AppPresence.openSettings() }
        }
    }

    private func openLogs() { SidebarSelectionRequest.openEngineLogs() }
}

/// One Velox VM in the panel, sized like `ContainerQuickRow`.
private struct MachineQuickRow: View {
    @Environment(MachineController.self) private var machines
    @Environment(\.openMachineSettings) private var openSettings

    let listing: MachineListing
    /// The VM's session, if one exists.
    let current: MachineSession?
    let hasSavedState: Bool

    private var state: MachineRunState {
        current?.state ?? (hasSavedState ? .suspended : .stopped)
    }

    private var name: String { current?.name ?? listing.displayName }

    /// The one VM status mapping (§10), the table's and the window's too.
    private var status: MachineStatus {
        MachineStatus.vm(listing, current, suspended: hasSavedState)
    }

    var body: some View {
        QuickRowLayout(status: status, name: name, open: { machines.openWindow(listing.id) }) {
            detail
        } controls: {
            Button { machines.openWindow(listing.id) } label: {
                Label("Open", systemImage: "macwindow").labelStyle(.iconOnly)
            }
            .help("Open")
            powerButton
        }
        .contextMenu { menu }
    }

    /// Secondary actions; Force Stop's confirmation lives in the VM's window.
    @ViewBuilder
    private var menu: some View {
        Button("Settings…") { openSettings?(listing.id) }
        if let session = current {
            let caps = session.capabilities
            if session.shutdownOverdue {
                Button("Force Stop…") { machines.openWindow(listing.id) }
            } else if state == .running {
                Button("Restart") { Task { await session.restart() } }
                    .disabled(!caps.shutDown.isAllowed)
            }
            Button("Take Checkpoint") { Task { await session.takeCheckpoint() } }
                .disabled(!caps.checkpoint.isAllowed)
        }
    }

    @ViewBuilder
    private var detail: some View {
        if let error = current?.error {
            Text(error)
                .foregroundStyle(.red)
                .truncationMode(.tail)
                .help(error)
        } else if status.busy || current?.shutdownRequested == true {
            Text(status.text)
        } else if let session = current, session.isLive, let since = session.startedAt {
            HStack(spacing: 0) {
                UptimeLabel(since: since)
                if let usage = machines.usage(listing.id) {
                    // Verbatim: Int interpolation in a Text literal is locale-formatted.
                    Text(verbatim: " · \(Format.cpu(usage.cpuPercent)) · \(Format.bytes(usage.memoryBytes))")
                }
            }
        } else {
            Text(status.text)
        }
    }

    @ViewBuilder
    private var powerButton: some View {
        let session = current
        let caps = session?.capabilities
        switch state {
        case .stopped where needsInstall:   // never suspended: nothing has run
            Menu {
                MachineInstallItems(capability: caps?.install ?? .allowed) {
                    machines.installMacOS(listing.id, chooseFile: $0)
                }
            } label: { Label("Install macOS", systemImage: "arrow.down.circle").labelStyle(.iconOnly) }
                .menuStyle(.button).menuIndicator(.hidden).fixedSize()
                .help("Install macOS")
        case .stopped, .suspended, .paused:
            let title = state == .stopped ? "Start" : "Resume"
            Button(action: start) { Label(title, systemImage: "play.fill").labelStyle(.iconOnly) }
                .help(session?.startHelp ?? title)
                .disabled(caps.map { state == .paused ? !$0.resume.isAllowed : !$0.start.isAllowed } ?? false)
        case .running:
            if session?.shutdownOverdue == true {
                // Force Stop asks first; that confirmation lives in the VM's window.
                Button { machines.openWindow(listing.id) } label: {
                    Label("Force Stop", systemImage: "exclamationmark.triangle.fill").labelStyle(.iconOnly)
                }
                .foregroundStyle(.orange)
                .help("Not responding. Open to force stop.")
            } else {
                Button { Task { await session?.suspend() } } label: {
                    Label("Suspend", systemImage: "moon.fill").labelStyle(.iconOnly)
                }
                .help(caps?.suspend.reason ?? "Suspend")
                .disabled(!(caps?.suspend.isAllowed ?? false))
                Button { Task { await session?.shutDown() } } label: {
                    Label("Shut Down", systemImage: "power").labelStyle(.iconOnly)
                }
                .help(caps?.shutDown.reason ?? "Shut Down")
                .disabled(!(caps?.shutDown.isAllowed ?? false))
            }
        case .starting, .stopping, .saving, .restoring, .installing:
            ProgressView().controlSize(.mini).accessibilityLabel(status.text)
        }
    }

    /// No macOS installed yet (a failed or cancelled install): offer Install, not Start. Read
    /// from the listing while no session exists, so looking creates none.
    private var needsInstall: Bool {
        if let current { return current.capabilities.needsInstall }
        return listing.spec.map { !$0.isInstalled } ?? false
    }

    private func start() {
        machines.session(listing.id)?.startOrResume()
    }
}
