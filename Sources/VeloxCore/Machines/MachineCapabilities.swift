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
    /// What a Force Stop of a running guest costs; the quit's Force Stop prompt says it too.
    public static let forceStopConfirm = "Unsaved work in the VM is lost."
    /// What a Force Stop of an install costs: the window's Cancel and Force Stop both ask it.
    public static let installStopConfirm = "Install progress is lost."
    /// The save/restore blocker a captured host USB device reports. VZ saves no USB device,
    /// and a captured one can't be handed back across a save the way a medium is.
    public static let passthroughBlocker = "USB devices"
    /// A Suspend refused for a captured host USB device: the user can fix it.
    public static let passthroughRefusal = "Detach USB devices first."

    public private(set) var start: MachineCapability
    /// Install macOS into a VM that has none yet — the retry after a failed or cancelled
    /// install. Allowed exactly when `needsInstall`.
    public private(set) var install: MachineCapability
    /// Off, and no macOS installed: surfaces offer Install in place of Start.
    public private(set) var needsInstall: Bool
    /// Ask the guest to shut down.
    public private(set) var shutDown: MachineCapability
    /// Attach a USB device, insert or eject a medium: the running guest only.
    public private(set) var hotPlug: MachineCapability
    public private(set) var forceStop: MachineCapability
    public private(set) var pause: MachineCapability
    public private(set) var resume: MachineCapability
    public private(set) var suspend: MachineCapability
    public private(set) var checkpoint: MachineCapability
    /// Non-nil exactly when `checkpoint` is allowed.
    public private(set) var checkpointKind: CheckpointKind?
    public private(set) var revert: MachineCapability
    /// Rename or delete a checkpoint. Never touches the live disks, so allowed while running.
    public private(set) var manageCheckpoints: MachineCapability
    /// CPU, RAM, disks, NICs, devices — anything that changes the built hardware.
    public private(set) var editHardware: MachineCapability
    /// Name, notes and view settings: no hardware, so allowed while running.
    public private(set) var editSettings: MachineCapability
    public private(set) var rename: MachineCapability
    public private(set) var duplicate: MachineCapability
    /// Move the bundle to another folder.
    public private(set) var move: MachineCapability
    /// Move the bundle to the Trash.
    public private(set) var delete: MachineCapability
    /// Drop the row, keep the bundle. Also how a "Not found" row goes away.
    public private(set) var removeFromList: MachineCapability

    /// - Parameters:
    ///   - state: this process's view of the VM.
    ///   - bundleExists: false ⇒ a "Not found" row.
    ///   - listingProblem: the list row can't be used as this VM (its bundle describes another
    ///     VM, or its settings can't be read), named for the user. Like a missing bundle:
    ///     nothing may boot, write or move it.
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
    ///   - restoringStarts: `.restoring` is a start resuming a saved state (Force Stop cancels
    ///     it). False while a powered-off revert swaps files: no VM exists to stop.
    ///   - snapshotBusy: a checkpoint, revert, rename or delete is running, named for the user
    ///     (nil when idle). Nothing that boots, saves, clones or replaces the bundle may start
    ///     beside it.
    ///   - fileJob: a Duplicate or Move of the bundle is running, named for the user
    ///     ("Copying…"). Nothing that boots, writes or moves the bundle may start beside it.
    ///   - fileJobsOpen: false while a quit or update is under way: no Duplicate or Move may start.
    ///   - shuttingDown: a Shut Down or Restart was asked and the guest is still up. No
    ///     checkpoint then: its pause would hold the guest under the shutdown's deadline.
    ///
    /// A missing bundle or a `listingProblem` leaves only Remove from List while off; while
    /// the VM still runs (on the hardware it booted from) it can still be stopped.
    public init(state: MachineRunState,
                bundleExists: Bool = true,
                listingProblem: String? = nil,
                lockedElsewhere: Bool = false,
                saveRestoreBlocker: String? = nil,
                checkpointCount: Int = 0,
                liveCheckpointCount: Int = 0,
                volumeCanClone: Bool = true,
                installed: Bool = true,
                restoringStarts: Bool = true,
                snapshotBusy: String? = nil,
                fileJob: String? = nil,
                fileJobsOpen: Bool = true,
                shuttingDown: Bool = false) {
        let unusable = bundleExists ? listingProblem : "Not found."
        if lockedElsewhere, unusable == nil {
            let held = MachineCapability.blocked("In use by another app.")
            install = held; needsInstall = false
            start = held; shutDown = held; hotPlug = held; forceStop = held; pause = held
            resume = held; suspend = held; checkpoint = held; checkpointKind = nil; revert = held
            manageCheckpoints = held; editHardware = held; editSettings = held; rename = held; duplicate = held; move = held
            delete = held; removeFromList = held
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
        let busy: MachineCapability
        switch state {
        case .starting: busy = .blocked("Starting.")
        case .stopping: busy = .blocked("Shutting down.")
        case .saving: busy = .blocked("Saving.")
        case .restoring: busy = .blocked("Resuming.")
        case .installing: busy = .blocked("Installing.")
        case .stopped, .suspended, .running, .paused: busy = .blocked("Shut down first.")
        }
        let shutDownFirst = MachineCapability.blocked("Shut down first.")

        // Start: from off, or from a saved state (restore) — once something is installed.
        switch state {
        case .stopped, .suspended: start = installed ? .allowed : .blocked("Not installed.")
        default: start = transitioning ? busy : .blocked("Already running.")
        }

        // Install: only into a VM with nothing installed, and only from off.
        needsInstall = !installed && !live
        if installed {
            install = .blocked("Already installed.")
        } else {
            install = live ? busy : .allowed
        }

        switch state {
        case .running: shutDown = .allowed
        case .paused: shutDown = .blocked("Resume first.")
        case .stopped, .suspended: shutDown = .blocked("Not running.")
        default: shutDown = busy
        }
        hotPlug = shutDown

        // Force Stop is the way out of a hung guest, a stuck start, shutdown, resume or install.
        // Never during a save: that would leave a torn state file. Suspended discards nothing
        // here — there is no VM to stop.
        switch state {
        case .running, .paused, .starting, .stopping:
            forceStop = .confirm(Self.forceStopConfirm)
        case .installing: forceStop = .confirm(Self.installStopConfirm)
        case .restoring: forceStop = restoringStarts ? .confirm("Cancels the resume.") : busy
        case .stopped, .suspended: forceStop = .blocked("Not running.")
        case .saving: forceStop = busy
        }

        pause = state == .running ? .allowed
            : state == .paused ? .blocked("Already paused.") : transitioning ? busy : .blocked("Not running.")
        resume = state == .paused ? .allowed : transitioning ? busy : .blocked("Not paused.")

        switch state {
        case .running, .paused:
            if saveRestoreBlocker == Self.passthroughBlocker {
                suspend = .blocked(Self.passthroughRefusal)
            } else if let blocker = saveRestoreBlocker {
                suspend = .blocked("Not supported with \(blocker).")
            } else {
                suspend = .allowed
            }
        case .stopped, .suspended: suspend = .blocked("Not running.")
        default: suspend = busy
        }

        // Checkpoints: disks are cloned (`clonefile`) — no volume support, no checkpoint.
        if !volumeCanClone {
            checkpoint = .blocked(MachineSnapshots.cloneUnsupportedReason)
            checkpointKind = nil
        } else {
            switch state {
            case .stopped:
                checkpoint = installed ? .allowed : .blocked("Not installed.")
                checkpointKind = installed ? .poweredOff : nil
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
        if shuttingDown, live {
            checkpoint = .blocked("Shutting down."); checkpointKind = nil
        }

        // Revert replaces the current disks; the caller stops the VM first.
        if checkpointCount == 0 {
            revert = .blocked("No checkpoints.")
        } else if !volumeCanClone {
            revert = .blocked(MachineSnapshots.cloneUnsupportedReason)
        } else if transitioning {
            revert = busy
        } else if live {
            revert = .confirm("Stops the VM. Current state is lost.")
        } else if state == .suspended {
            revert = .confirm("Discards the suspended state.")
        } else {
            revert = .confirm("Current state is lost.")
        }

        manageCheckpoints = .allowed

        // Hardware edits invalidate a saved state (any config difference fails restore, S2), so
        // editing a suspended VM discards it — with a confirm. Live checkpoints are kept (they
        // carry their own config.json), but their saved state is fingerprint-checked on revert
        // and one whose hardware no longer matches cold-boots instead — so warn.
        switch state {
        case .stopped:
            editHardware = liveCheckpointCount > 0 ? .confirm("Checkpoints will restart, not resume.") : .allowed
        case .suspended: editHardware = .confirm("Discards the suspended state.")
        default: editHardware = live && !transitioning ? shutDownFirst : busy
        }

        editSettings = .allowed
        rename = .allowed

        // Duplicate: stopped only (S7) — a saved state can't follow a new identity.
        switch state {
        case .stopped: duplicate = .allowed
        case .suspended: duplicate = .blocked("Resume and shut down first.")
        default: duplicate = transitioning ? busy : shutDownFirst
        }

        switch state {
        case .stopped, .suspended:
            delete = .confirm("Moves the VM to the Trash.")
            move = .allowed
        default:
            delete = transitioning ? busy : shutDownFirst
            move = delete
        }

        removeFromList = live ? (transitioning ? busy : shutDownFirst) : .allowed

        if let snapshotBusy {
            let held = MachineCapability.blocked(snapshotBusy)
            start = held; install = held; suspend = held; checkpoint = held; checkpointKind = nil
            revert = held; manageCheckpoints = held; editHardware = held; rename = held; duplicate = held; move = held
            delete = held
            // An offline checkpoint or revert holds `run.lock` and clones under the bundle:
            // its row must not go mid-clone.
            removeFromList = held
            // A start in flight (a revert's own boot) stays cancellable, and a running guest
            // stays stoppable (a checkpoint's commit runs after the resume); anything else has
            // no VM of its own to stop.
            if !live { forceStop = held }
        }
        if let fileJob {
            let held = MachineCapability.blocked(fileJob)
            start = held; install = held; suspend = held; checkpoint = held; checkpointKind = nil
            revert = held; manageCheckpoints = held; editHardware = held; editSettings = held
            rename = held
            duplicate = held; move = held; delete = held; removeFromList = held
        } else if !fileJobsOpen {
            let closed = MachineCapability.blocked("Quitting or updating.")
            if duplicate.isAllowed { duplicate = closed }
            if move.isAllowed { move = closed }
        }
        if let unusable {
            let held = MachineCapability.blocked(unusable)
            install = held; needsInstall = false
            start = held; hotPlug = held; suspend = held; checkpoint = held; checkpointKind = nil
            revert = held; manageCheckpoints = held; editHardware = held; editSettings = held
            rename = held; duplicate = held; move = held; delete = held
            if !live {
                shutDown = held; forceStop = held; pause = held; resume = held
                if fileJob == nil { removeFromList = .allowed }
            }
        }
    }
}
