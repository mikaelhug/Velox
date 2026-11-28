import Foundation

/// The lifecycle state of a Velox VM as the GUI sees it.
public enum MachineRunState: String, Sendable, Equatable, CaseIterable {
    /// Powered off, no saved state.
    case stopped
    /// Powered off with a saved state on disk (`Suspended.vzvmsave`); Start restores it.
    case suspended
    case starting
    case running
    case paused
    case stopping
    /// Writing the saved state (Suspend or a live checkpoint).
    case saving
    /// Reading a saved state back.
    case restoring
    /// The macOS installer owns the VM.
    case installing
}

/// One permission: allowed or not, why not, and the confirm text when it is destructive.
public struct MachineCapability: Equatable, Sendable {
    public let isAllowed: Bool
    /// Why it is unavailable (short, §13). Nil when allowed.
    public let reason: String?
    /// Allowed, but ask first with this text. Nil when no confirmation is needed.
    public let confirm: String?

    public static let allowed = MachineCapability(isAllowed: true, reason: nil, confirm: nil)
    public static func confirm(_ text: String) -> MachineCapability {
        MachineCapability(isAllowed: true, reason: nil, confirm: text)
    }
    public static func blocked(_ reason: String) -> MachineCapability {
        MachineCapability(isAllowed: false, reason: reason, confirm: nil)
    }
}

/// What a checkpoint taken right now would capture.
public enum CheckpointKind: String, Sendable, Equatable {
    /// Disks + saved RAM: reverting resumes the running guest.
    case live
    /// Paused clone without a save — crash-consistent; reverting is a cold boot (S3).
    case diskOnly
    /// The VM is off: a plain clone.
    case poweredOff
}

/// Which operations are permitted on a Velox VM right now, and why not. Pure and testable,
/// like `WorkspaceCapabilities`: these are the safety rules (never mutate an open disk, never
/// silently discard a saved state), and menus and toolbars only render them.
///
/// Other apps' VMs and the engine row are not modelled here — foreign VMs are read-only by
/// definition, and the engine row has its own controller.
public struct MachineCapabilities: Equatable, Sendable {
    public let start: MachineCapability
    /// Install macOS into a VM that has none yet — the retry after a failed or cancelled
    /// install. Allowed exactly when `needsInstall`.
    public let install: MachineCapability
    /// Off, and no macOS installed: surfaces offer Install in place of Start.
    public let needsInstall: Bool
    /// Ask the guest to shut down.
    public let shutDown: MachineCapability
    public let forceStop: MachineCapability
    public let pause: MachineCapability
    public let resume: MachineCapability
    public let suspend: MachineCapability
    public let checkpoint: MachineCapability
    /// Non-nil exactly when `checkpoint` is allowed.
    public let checkpointKind: CheckpointKind?
    public let revert: MachineCapability
    /// CPU, RAM, disks, NICs, devices — anything that changes the built hardware.
    public let editHardware: MachineCapability
    public let duplicate: MachineCapability
    /// Move the bundle to the Trash.
    public let delete: MachineCapability
    /// Drop the row, keep the bundle. Also how a "Not found" row goes away.
    public let removeFromList: MachineCapability

    /// - Parameters:
    ///   - state: this process's view of the VM.
    ///   - bundleExists: false ⇒ a "Not found" row.
    ///   - lockedElsewhere: the bundle's `run.lock` is held by another process (a second Velox,
    ///     `velox`, a copy of the app) — nothing here may touch it.
    ///   - saveRestoreBlocker: nil when `validateSaveRestoreSupport()` passed; otherwise the
    ///     setting that blocks it, named for the user.
    ///   - checkpointCount: checkpoints in the bundle.
    ///   - liveCheckpointCount: how many of them hold a saved state (S2b: a hardware edit can
    ///     make those cold-boot on revert — the fingerprint check decides).
    ///   - volumeCanClone: the bundle's volume supports `clonefile` (checkpoints and revert need
    ///     it; no silent full-copy fallback). Suspend does not: its state is renamed into place.
    ///   - installed: false for a macOS VM no install has completed for (never booted, and no
    ///     install finished this run). Start is refused then: there is nothing to boot.
    public init(state: MachineRunState,
                bundleExists: Bool = true,
                lockedElsewhere: Bool = false,
                saveRestoreBlocker: String? = nil,
                checkpointCount: Int = 0,
                liveCheckpointCount: Int = 0,
                volumeCanClone: Bool = true,
                installed: Bool = true) {
        if !bundleExists {
            let nf = MachineCapability.blocked("Not found.")
            install = nf; needsInstall = false
            start = nf; shutDown = nf; forceStop = nf; pause = nf; resume = nf; suspend = nf
            checkpoint = nf; checkpointKind = nil; revert = nf; editHardware = nf
            duplicate = nf; delete = nf
            removeFromList = .allowed
            return
        }
        if lockedElsewhere {
            let busy = MachineCapability.blocked("In use by another app.")
            install = busy; needsInstall = false
            start = busy; shutDown = busy; forceStop = busy; pause = busy; resume = busy
            suspend = busy; checkpoint = busy; checkpointKind = nil; revert = busy
            editHardware = busy; duplicate = busy; delete = busy
            removeFromList = busy
            return
        }

        let live: Bool          // a VZ VM exists and holds the disks
        switch state {
        case .stopped, .suspended: live = false
        default: live = true
        }
        let transitioning: Bool
        switch state {
        case .starting, .stopping, .saving, .restoring, .installing: transitioning = true
        default: transitioning = false
        }
        let busy = MachineCapability.blocked("Busy.")
        let shutDownFirst = MachineCapability.blocked("Shut down first.")

        // Start: from off, or from a saved state (restore) — once something is installed.
        switch state {
        case .stopped, .suspended: start = installed ? .allowed : .blocked("Not installed.")
        default: start = .blocked(transitioning ? "Busy." : "Already running.")
        }

        // Install: only into a VM with nothing installed, and only from off.
        needsInstall = !installed && !live
        if installed {
            install = .blocked("Installed.")
        } else {
            install = live ? busy : .allowed
        }

        switch state {
        case .running: shutDown = .allowed
        case .paused: shutDown = .blocked("Resume first.")
        case .stopped, .suspended: shutDown = .blocked("Not running.")
        default: shutDown = busy
        }

        // Force Stop is the way out of a hung guest, a stuck start or shutdown, or an install.
        // Never during a save: that would leave a torn state file. Suspended discards nothing
        // here — there is no VM to stop.
        switch state {
        case .running, .paused, .starting, .stopping, .installing:
            forceStop = .confirm("Unsaved work in the VM is lost.")
        case .stopped, .suspended: forceStop = .blocked("Not running.")
        case .saving, .restoring: forceStop = busy
        }

        pause = state == .running ? .allowed
            : .blocked(state == .paused ? "Already paused." : transitioning ? "Busy." : "Not running.")
        resume = state == .paused ? .allowed
            : .blocked(transitioning ? "Busy." : "Not paused.")

        switch state {
        case .running, .paused:
            if let blocker = saveRestoreBlocker {
                suspend = .blocked("Not supported with \(blocker).")
            } else {
                suspend = .allowed
            }
        case .stopped, .suspended: suspend = .blocked("Not running.")
        default: suspend = busy
        }

        // Checkpoints: disks are cloned (`clonefile`) — no volume support, no checkpoint.
        if !volumeCanClone {
            checkpoint = .blocked("Volume can't clone.")
            checkpointKind = nil
        } else {
            switch state {
            case .stopped:
                checkpoint = .allowed; checkpointKind = .poweredOff
            case .suspended:
                // Disks + the saved state, cloned together: reverting resumes it.
                checkpoint = .allowed; checkpointKind = .live
            case .running, .paused:
                checkpoint = .allowed
                // S3: an unsupported device mix still gets a crash-consistent disk checkpoint.
                checkpointKind = saveRestoreBlocker == nil ? .live : .diskOnly
            default:
                checkpoint = busy; checkpointKind = nil
            }
        }

        // Revert replaces the current disks; the caller stops the VM first.
        if checkpointCount == 0 {
            revert = .blocked("No checkpoints.")
        } else if !volumeCanClone {
            revert = .blocked("Volume can't clone.")
        } else if transitioning {
            revert = busy
        } else if live {
            revert = .confirm("Stops the VM. Current state is lost.")
        } else if state == .suspended {
            revert = .confirm("Discards the suspended state.")
        } else {
            revert = .confirm("Current state is lost.")
        }

        // Hardware edits invalidate a saved state (any config difference fails restore, S2), so
        // editing a suspended VM discards it — with a confirm. Live checkpoints are kept (they
        // carry their own config.json), but their saved state is fingerprint-checked on revert
        // and may cold-boot instead (S2 plan change 4, S2b plan change 3) — so warn.
        switch state {
        case .stopped:
            editHardware = liveCheckpointCount > 0 ? .confirm("Live checkpoints may cold boot.") : .allowed
        case .suspended: editHardware = .confirm("Discards the suspended state.")
        default: editHardware = live && !transitioning ? shutDownFirst : busy
        }

        // Duplicate: stopped only (S7) — a saved state can't follow a new identity.
        switch state {
        case .stopped: duplicate = .allowed
        case .suspended: duplicate = .blocked("Shut down first.")
        default: duplicate = transitioning ? busy : shutDownFirst
        }

        switch state {
        case .stopped, .suspended: delete = .confirm("Moves the VM to the Trash.")
        default: delete = transitioning ? busy : shutDownFirst
        }

        removeFromList = live ? (transitioning ? busy : shutDownFirst) : .allowed
    }
}
