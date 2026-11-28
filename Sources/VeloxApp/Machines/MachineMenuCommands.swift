import SwiftUI
import VeloxCore

/// The focused VM window, for the Virtual Machine menu: its session and the prompts the
/// window owns (its power confirmations, the Checkpoints sheet, Settings).
struct FocusedMachine: Equatable {
    let session: MachineSession
    let confirm: @MainActor (MachinePowerPrompt) -> Void
    let showCheckpoints: @MainActor () -> Void
    let openSettings: OpenMachineSettingsAction?

    /// Identity only: the closures are the same window's prompts on every body pass, so the
    /// menu rebuilds only when focus moves to another VM.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.session === rhs.session && (lhs.openSettings == nil) == (rhs.openSettings == nil)
    }
}

extension FocusedValues {
    @Entry var focusedMachine: FocusedMachine? = nil
}

extension MachineSession {
    /// Resume a paused VM, start one that is off, where its capabilities allow.
    func startOrResume() {
        let caps = capabilities
        if state == .paused { if caps.resume.isAllowed { Task { await resume() } } }
        else if caps.start.isAllowed { Task { await start() } }
    }

    /// What `startOrResume` does, or why it can't.
    var startHelp: String {
        let caps = capabilities
        if state == .paused { return caps.resume.reason ?? "Resume" }
        return caps.start.reason ?? (state == .suspended ? "Resume" : "Start")
    }

    /// The Power button's click: Install, Resume a paused VM, Start, else Shut Down.
    func powerPrimaryAction() {
        let caps = capabilities
        if caps.needsInstall { controller?.installMacOS(id, chooseFile: false) }
        else if state == .paused || caps.start.isAllowed { startOrResume() }
        else if caps.shutDown.isAllowed { Task { await shutDown() } }
    }

    /// What that click does, or why it can't.
    var powerPrimaryHelp: String {
        let caps = capabilities
        if caps.needsInstall { return "Install macOS" }
        if state == .paused || caps.start.isAllowed { return startHelp }
        if caps.shutDown.isAllowed { return "Shut Down" }
        return (isLive ? caps.shutDown.reason : caps.start.reason) ?? "Power"
    }
}

/// The Virtual Machine menu for the focused VM window. Every item is gated on the same
/// capabilities as the window's toolbar, and acts through the same session calls.
struct MachineMenuCommands: Commands {
    @FocusedValue(\.focusedMachine) private var focused

    var body: some Commands {
        CommandMenu("Virtual Machine") {
            let session = focused?.session
            let caps = session?.capabilities
            if caps?.needsInstall == true {
                Button("Install macOS") { session?.powerPrimaryAction() }
            }
            MachinePowerItems(session: session, shortcuts: true, ask: { focused?.confirm($0) })
            Divider()
            Button("Take Checkpoint") {
                if let session { Task { await session.takeCheckpoint(announce: true) } }
            }
            .keyboardShortcut("k", modifiers: [.command, .option])
            .disabled(!(caps?.checkpoint.isAllowed ?? false))
            Button("Checkpoints…") { focused?.showCheckpoints() }
                .disabled(!(caps?.editSettings.isAllowed ?? false))
            Divider()
            Toggle("Capture System Keys", isOn: viewSetting(\.capturesSystemKeys))
                .disabled(!(caps?.editSettings.isAllowed ?? false))
            Toggle("Resize with Window", isOn: viewSetting(\.display.autoResize))
                .disabled(!(caps?.editSettings.isAllowed ?? false))
            Divider()
            Button("Settings…") {
                if let session { focused?.openSettings?(session.id) }
            }
            .keyboardShortcut(",", modifiers: [.command, .option])
            .disabled(focused?.openSettings == nil)
        }
    }

    private func viewSetting(_ key: WritableKeyPath<MachineSpec, Bool>) -> Binding<Bool> {
        let session = focused?.session
        return Binding(get: { session?.spec[keyPath: key] ?? false },
                       set: { value in
                           guard let session else { return }
                           Task { await session.editViewSettings { $0[keyPath: key] = value } }
                       })
    }
}
