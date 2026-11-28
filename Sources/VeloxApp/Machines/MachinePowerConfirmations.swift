import SwiftUI

/// A power action that asks first. One host per surface (`machinePowerConfirmations`): the
/// table and the VM window raise these; the Virtual Machine menu raises the window's.
enum MachinePowerPrompt: Identifiable {
    /// Cold-boot a suspended VM, discarding its saved state.
    case startFresh(MachineSession)
    /// Recovery from a suspended VM, discarding its saved state.
    case recovery(MachineSession)
    case forceStop(MachineSession)

    var session: MachineSession {
        switch self {
        case .startFresh(let s), .recovery(let s), .forceStop(let s): return s
        }
    }

    var id: String {
        switch self {
        case .startFresh(let s): return "fresh:\(s.id)"
        case .recovery(let s): return "recovery:\(s.id)"
        case .forceStop(let s): return "force:\(s.id)"
        }
    }

    @MainActor fileprivate var title: String {
        switch self {
        case .startFresh(let s): return MachineSession.startFreshTitle(s.name)
        case .recovery: return "Start in Recovery?"
        case .forceStop(let s): return MachineSession.forceStopTitle(s.name)
        }
    }

    @MainActor fileprivate var message: String {
        switch self {
        case .startFresh, .recovery: return MachineSession.startFreshConfirm
        case .forceStop(let s): return s.capabilities.forceStop.confirm ?? ""
        }
    }
}

extension MachineSession {
    /// Start in Recovery: a suspended VM's saved state is discarded, so that asks first;
    /// a stopped one starts directly. Consent is passed only from the confirmed dialog.
    func startRecovery(ask: (MachinePowerPrompt) -> Void) {
        if state == .suspended { ask(.recovery(self)) }
        else { Task { await start(recovery: true) } }
    }
}

extension View {
    /// The Start Fresh, Start in Recovery and Force Stop confirmations. Raise one by setting
    /// `prompt`; it clears on either button.
    func machinePowerConfirmations(_ prompt: Binding<MachinePowerPrompt?>) -> some View {
        confirmationDialog(prompt.wrappedValue?.title ?? "",
                           isPresented: Binding(get: { prompt.wrappedValue != nil },
                                                set: { if !$0 { prompt.wrappedValue = nil } }),
                           titleVisibility: .visible, presenting: prompt.wrappedValue) { p in
            switch p {
            case .startFresh(let s):
                Button("Start Fresh", role: .destructive) { Task { await s.startFresh() } }
            case .recovery(let s):
                Button("Start in Recovery", role: .destructive) {
                    Task { await s.start(recovery: true, discardingSavedState: true) }
                }
            case .forceStop(let s):
                Button("Force Stop", role: .destructive) { Task { await s.forceStop() } }
            }
        } message: { p in
            Text(p.message)
        }
    }
}
