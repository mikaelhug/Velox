import SwiftUI
import VeloxCore

/// One VM's power actions, gated on its capabilities: the window's Power menu, the table's
/// context menu and the Virtual Machine menu (§10). The destructive ones go through `ask`;
/// the caller hosts `machinePowerConfirmations`. Install macOS is the caller's, since only
/// the window can pick an IPSW in place. A nil session (no focused VM) draws every item
/// disabled.
struct MachinePowerItems: View {
    let session: MachineSession?
    /// The Virtual Machine menu's ⌥⌘ shortcuts. Off elsewhere so no key fires twice.
    var shortcuts = false
    /// Off in the table's context menu, whose other items have none.
    var showsIcons = true
    let ask: (MachinePowerPrompt) -> Void

    var body: some View {
        if showsIcons { items } else { items.labelStyle(.titleOnly) }
    }

    @ViewBuilder private var items: some View {
        let caps = session?.capabilities
        let state = session?.state
        if caps?.needsInstall != true {
            item(state == .suspended ? "Resume" : "Start", "play.fill", caps?.start, key: "s") { await $0.start() }
            if let session, session.guest == .macOS {
                Button("Start in Recovery", systemImage: "lifepreserver") { session.startRecovery(ask: ask) }
                    .disabled(!allowed(caps?.start))
            }
            if let session, state == .suspended {
                Button("Start Fresh…", systemImage: "arrow.counterclockwise") { ask(.startFresh(session)) }
                    .disabled(!allowed(caps?.start))
            }
        }
        Divider()
        item("Shut Down", "power", caps?.shutDown) { await $0.shutDown() }
        item("Restart", "arrow.clockwise", caps?.shutDown, key: "r") { await $0.restart() }
        if state == .paused {
            item("Resume", "play.fill", caps?.resume, key: "p") { await $0.resume() }
        } else {
            item("Pause", "pause.fill", caps?.pause, key: "p") { await $0.pause() }
        }
        // Captured on the running → saving edge. A live VM's blocker (a USB device, a
        // device that can't be saved) shows under the item.
        Button { run { await $0.suspend() } } label: {
            Label {
                Text("Suspend")
                if session?.isLive == true, let reason = caps?.suspend.reason { Text(reason) }
            } icon: {
                Image(systemName: "moon")
            }
        }
        .disabled(!allowed(caps?.suspend))
        Divider()
        Button("Force Stop…", systemImage: "xmark.octagon", role: .destructive) {
            if let session { ask(.forceStop(session)) }
        }
        .disabled(!allowed(caps?.forceStop))
    }

    private func allowed(_ capability: MachineCapability?) -> Bool { capability?.isAllowed ?? false }

    private func run(_ action: @escaping @MainActor (MachineSession) async -> Void) {
        guard let session else { return }
        Task { await action(session) }
    }

    private func item(_ title: String, _ symbol: String, _ capability: MachineCapability?,
                      key: KeyEquivalent? = nil,
                      _ action: @escaping @MainActor (MachineSession) async -> Void) -> some View {
        Button(title, systemImage: symbol) { run(action) }
            .keyboardShortcut(shortcuts ? key.map { KeyboardShortcut($0, modifiers: [.command, .option]) } : nil)
            .disabled(!allowed(capability))
    }
}

/// Install macOS's two sources, gated on the VM's install capability: the latest restore
/// image, or an IPSW the user picks.
struct MachineInstallItems: View {
    let capability: MachineCapability
    let install: (_ chooseFile: Bool) -> Void

    var body: some View {
        Button("Latest") { install(false) }
            .disabled(!capability.isAllowed)
        Button("Choose IPSW…") { install(true) }
            .disabled(!capability.isAllowed)
    }
}
