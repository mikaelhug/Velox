import SwiftUI
import VeloxCore

/// What a VM's (or the engine's) status says: text, tint, spinner. The one mapping (§10) — the
/// table, the inspector, the menu bar and the VM window all read it.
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
                                 help: "Started from the velox CLI.")
        }
        if let owner = engine.engineOwner {
            return MachineStatus(text: owner.label, tint: .yellow, busy: true, help: owner.explanation)
        }
        let state = engine.state
        return MachineStatus(text: state.label, tint: state.tint,
                             since: state.isRunning ? engine.startedAt : nil,
                             busy: state.isBusy, help: state.failureMessage)
    }

    static let notFound = MachineStatus(text: "Not found", tint: .orange)

    /// A listed Velox VM without making a session for it: the existing session's status, or
    /// the listing's saved-state flag (`MachineController.hasSavedState`).
    @MainActor
    static func vm(_ id: String, in machines: MachineController) -> MachineStatus {
        vm(machines.listing(id), machines.existingSession(id), suspended: machines.hasSavedState(id))
    }

    /// A listed Velox VM: the row's own problems first, then its session. `suspended`: whether
    /// the bundle holds a saved state, for a VM no session was made for yet.
    @MainActor
    static func vm(_ listing: MachineListing?, _ session: MachineSession?,
                   suspended: Bool = false) -> MachineStatus {
        guard let listing else { return notFound }
        switch listing.status {
        case .notFound: return notFound
        case .unreadable(let why): return MachineStatus(text: "Unreadable", tint: .orange, help: why)
        case .mismatched: return MachineStatus(text: "Wrong VM", tint: .orange, help: "Another VM is at this path.")
        case .ok: break
        }
        guard let session else {
            if let job = MachineFileJobs.shared.label(listing.id) { return fileJob(job) }
            return off(suspended: suspended)
        }
        return vm(session)
    }

    /// A VM no session was made for yet: off, with or without a saved state.
    static func off(suspended: Bool) -> MachineStatus {
        suspended ? MachineStatus(text: "Suspended", tint: .indigo)
                  : MachineStatus(text: "Stopped", tint: .secondary)
    }

    /// A Duplicate or Move of the bundle in flight ("Copying 40%").
    private static func fileJob(_ label: String) -> MachineStatus {
        MachineStatus(text: label, tint: .yellow, busy: true)
    }

    @MainActor
    static func vm(_ session: MachineSession) -> MachineStatus {
        if !session.bundleExists { return notFound }
        if session.lockedElsewhere {
            return MachineStatus(text: "In use", tint: .secondary, help: "In use by another app.")
        }
        if let job = MachineFileJobs.shared.label(session.id) { return fileJob(job) }
        // A checkpoint, revert, or a checkpoint rename or delete.
        if let label = session.snapshotBusyLabel { return MachineStatus(text: label, tint: .yellow, busy: true) }
        // The guest shuts itself down while VZ still says running.
        let stopping = MachineStatus(text: session.restartPending ? "Restarting…" : "Shutting down…",
                                     tint: .yellow, busy: true)
        let overdue = MachineStatus(text: "Not responding", tint: .orange, help: "Force Stop to turn it off.")
        switch session.state {
        case .stopped:
            if let error = session.error { return MachineStatus(text: "Error", tint: .red, help: error) }
            if session.guest == .macOS, session.capabilities.needsInstall { return MachineStatus(text: "Not Installed", tint: .secondary) }
            return off(suspended: false)
        case .suspended: return off(suspended: true)
        case .starting: return MachineStatus(text: "Starting…", tint: .yellow, busy: true)
        case .running:
            if session.shutdownOverdue { return overdue }
            if session.shutdownRequested { return stopping }
            return MachineStatus(text: "Running", tint: .green, since: session.startedAt,
                                 help: session.error)
        case .paused: return MachineStatus(text: "Paused", tint: .yellow)
        case .stopping: return session.shutdownOverdue ? overdue : stopping
        case .saving: return MachineStatus(text: "Saving…", tint: .yellow, busy: true)
        case .restoring: return MachineStatus(text: "Resuming…", tint: .yellow, busy: true)
        case .installing:
            let phase = install(session.installPhase)
            let text: String
            if case .downloading = session.installPhase, let detail = session.downloadDetail {
                text = "\(phase) · \(detail)"
            } else {
                text = phase
            }
            return MachineStatus(text: text, tint: .blue, busy: true)
        }
    }

    /// The install's phase: "Downloading 40%", "Installing 12%", "Preparing…".
    static func install(_ phase: MachineSession.InstallPhase?) -> String {
        switch phase {
        case .downloading(let p?): return "Downloading \(Format.percent(p))"
        case .downloading(nil): return "Downloading…"
        case .installing(let p): return "Installing \(Format.percent(p))"
        case .preparing, nil: return "Preparing…"
        }
    }
}
