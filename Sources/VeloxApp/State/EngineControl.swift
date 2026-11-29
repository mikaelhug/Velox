import SwiftUI

/// The engine's one Start / Stop / Resume control: the single rule behind `EngineStatusBar`,
/// `EngineDownView` and the VM table's engine row, so their gates cannot drift (§10).
///
/// nil while something else holds the engine — an `EngineOwner` operation or a start/stop in
/// flight; callers show progress instead.
///
/// The rule lives here; the presentation of a blocked control stays the caller's (`blocker`):
/// the detail pane hides a blocked Start, the sidebar greys it only for onboarding, the VM
/// table greys it for any blocker.
@MainActor
struct EngineControl {
    enum Kind { case start, stop, resume }

    /// Why the control should not run now.
    enum Blocker: Equatable {
        /// Setup is unfinished (`needsOnboarding`).
        case onboarding
        /// The workspace manifest failed to load (`workspaceError`); a start would throw it.
        case workspaceError
        /// The engine VM belongs to another process (`velox start`); this app can't stop it.
        case runsElsewhere
    }

    let kind: Kind
    let blocker: Blocker?
    private let engine: EngineController

    /// No blocker: the strict gate (VM table, detail pane).
    var isEnabled: Bool { blocker == nil }

    /// Why the control is blocked, for help text.
    var reason: String? {
        switch blocker {
        case .runsElsewhere: return "Run by velox start."
        case .onboarding: return "Finish setup first."
        case .workspaceError: return "Workspace error."
        case nil: return nil
        }
    }

    /// A start or stop is in flight and no `EngineOwner` operation holds the engine — the
    /// case where `init` returns nil for a plain transition.
    static func isInFlight(_ engine: EngineController) -> Bool {
        !engine.isEngineOwned && engine.state.isBusy
    }

    /// What blocks a start, whatever the engine's state.
    static func startBlocker(_ engine: EngineController) -> Blocker? {
        if engine.needsOnboarding { return .onboarding }
        if engine.workspaceError != nil { return .workspaceError }
        return nil
    }

    /// `runsElsewhere` (`MachineController.engineRunsElsewhere`): shown as a blocked Stop, since
    /// this app can't stop it. Required, so no call site can offer a Start that `InstanceLock`
    /// would refuse.
    init?(_ engine: EngineController, runsElsewhere: Bool) {
        if engine.isEngineOwned || engine.state.isBusy { return nil }
        self.engine = engine
        if runsElsewhere {
            kind = .stop; blocker = .runsElsewhere
        } else if engine.state == .napping {
            kind = .resume; blocker = nil
        } else if engine.state.isRunning {
            kind = .stop; blocker = nil
        } else {
            kind = .start
            blocker = Self.startBlocker(engine)
        }
    }

    var title: String {
        switch kind {
        case .start: return "Start"
        case .stop: return "Stop"
        case .resume: return "Resume"
        }
    }

    /// Starts the engine (`start`, `resume`) rather than stopping it.
    var isStart: Bool { kind != .stop }

    /// Callers gate presentation on `blocker`; only a stop of another process's engine is
    /// refused here, since a blocked start reports its own reason (`performStart`).
    func run() {
        guard blocker != .runsElsewhere else { return }
        let engine = self.engine
        switch kind {
        case .start: Task { await engine.start() }
        case .stop: Task { await engine.stop() }
        case .resume: Task { await engine.wake() }
        }
    }
}
