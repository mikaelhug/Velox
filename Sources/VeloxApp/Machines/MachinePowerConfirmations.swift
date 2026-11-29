import SwiftUI

/// A power action that asks first. One host per surface (`machinePowerConfirmations`): the
/// table and the VM window raise these; the Virtual Machine menu raises the window's.
///
/// A prompt is consent for **one run**: it records the session's `generation` when raised, and
/// its button does nothing once a start, Force Stop, revert or install has replaced that run
/// (`isCurrent`). A Force Stop asked of a hung guest must never kill the Restart's next boot.
struct MachinePowerPrompt: Identifiable {
    enum Kind: Equatable {
        /// Cold-boot a suspended VM, discarding its saved state.
        case startFresh
        /// Recovery from a suspended VM, discarding its saved state.
        case recovery
        case forceStop
    }

    let kind: Kind
    let session: MachineSession
    /// `session.generation` when the prompt was raised: the run it asks about.
    let generation: Int

    @MainActor init(_ kind: Kind, _ session: MachineSession) {
        self.kind = kind
        self.session = session
        self.generation = session.generation
    }

    @MainActor static func startFresh(_ session: MachineSession) -> Self { Self(.startFresh, session) }
    @MainActor static func recovery(_ session: MachineSession) -> Self { Self(.recovery, session) }
    @MainActor static func forceStop(_ session: MachineSession) -> Self { Self(.forceStop, session) }

    /// The run it was asked about is still the session's.
    @MainActor var isCurrent: Bool { session.generation == generation }

    var id: String {
        switch kind {
        case .startFresh: return "fresh:\(session.id)"
        case .recovery: return "recovery:\(session.id)"
        case .forceStop: return "force:\(session.id)"
        }
    }

    @MainActor fileprivate var title: String {
        switch kind {
        case .startFresh: return MachineSession.startFreshTitle(session.name)
        case .recovery: return "Start in Recovery?"
        case .forceStop: return MachineSession.forceStopTitle(session.name)
        }
    }

    @MainActor fileprivate var message: String {
        switch kind {
        case .startFresh, .recovery: return MachineSession.startFreshConfirm
        case .forceStop: return session.capabilities.forceStop.confirm ?? ""
        }
    }

    /// What the prompt's dismissal follows: the run it belongs to. Equal while that run lasts.
    fileprivate struct RunKey: Equatable {
        let prompt: String?
        let live: Bool
        let startedAt: Date?
    }

    @MainActor fileprivate var runKey: RunKey {
        RunKey(prompt: id, live: session.isLive, startedAt: session.startedAt)
    }

    /// The run the prompt asked about ended (or another began) between `old` and `new`.
    fileprivate static func runChanged(_ old: RunKey, _ new: RunKey) -> Bool {
        guard old.prompt != nil, old.prompt == new.prompt else { return false }
        // A boot finishing (nil → date) is the same run; a stop or a new boot is not.
        return old.live != new.live || (old.startedAt != nil && old.startedAt != new.startedAt)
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
    /// `prompt`; it clears on either button, and by itself once the run it asked about ends
    /// or another begins (every host gets this, not only the VM window). A button pressed for
    /// a run that is no longer current does nothing (`isCurrent`).
    func machinePowerConfirmations(_ prompt: Binding<MachinePowerPrompt?>) -> some View {
        confirmationDialog(prompt.wrappedValue?.title ?? "",
                           isPresented: Binding(get: { prompt.wrappedValue != nil },
                                                set: { if !$0 { prompt.wrappedValue = nil } }),
                           titleVisibility: .visible, presenting: prompt.wrappedValue) { p in
            let s = p.session
            switch p.kind {
            case .startFresh:
                Button("Start Fresh", role: .destructive) {
                    guard p.isCurrent else { return }
                    Task { await s.startFresh() }
                }
            case .recovery:
                Button("Start in Recovery", role: .destructive) {
                    guard p.isCurrent else { return }
                    Task { await s.start(recovery: true, discardingSavedState: true) }
                }
            case .forceStop:
                Button("Force Stop", role: .destructive) {
                    guard p.isCurrent else { return }
                    Task { await s.forceStop() }
                }
            }
        } message: { p in
            Text(p.message)
        }
        .onChange(of: prompt.wrappedValue?.runKey ?? .init(prompt: nil, live: false, startedAt: nil)) { old, new in
            if MachinePowerPrompt.runChanged(old, new) { prompt.wrappedValue = nil }
        }
    }
}
