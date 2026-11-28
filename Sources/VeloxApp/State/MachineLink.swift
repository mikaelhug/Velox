import Foundation
@preconcurrency import Virtualization
import VeloxCore

// MARK: - Link (the Sendable half)

/// The part of a session that must work **without the main actor**: the VM's manager, the
/// VZ state as KVO last reported it, and "tell me when it has stopped" waiters.
///
/// The quit path settles VMs from inside AppKit's `.terminateLater` wait, where main-queue
/// blocks may never run (S8: terminate called from a main-queue drain holds them until the
/// reply). So nothing here touches the main actor: KVO lands on the VM queue, the state is kept
/// behind `Locked` (the core's one cross-domain cell, §10), and waiter deadlines run on a global
/// queue. The session registers the manager's one state handler, which calls `noteState` and
/// then hops to main.
final class MachineLink: Sendable {
    let manager: VMManager

    private struct Inner: Sendable {
        var state: VZVirtualMachine.State = .stopped
        /// A machine existed and has not yet been seen stopped. KVO reports `.stopped` as the
        /// *initial* state of every fresh machine, so `.stopped` alone doesn't mean "it ended".
        var live = false
        var waiters: [UInt64: @Sendable (Bool) -> Void] = [:]
        var nextWaiter: UInt64 = 0
        /// A Suspend or live checkpoint is in flight (GUI or quit): its VZ save still writes,
        /// or it holds the VM paused.
        var suspending = false
        var suspendWaiters: [@Sendable (Bool) -> Void] = []
        /// The VZ half of a start (`MachineSteps.boot`) is running: a machine may yet appear,
        /// or a restore is under way (save and stop are refused then).
        var starting = false
        var startWaiters: [@Sendable () -> Void] = []
        /// The session's start generation (`MachineSession.generation`), readable off main so
        /// a boot can tell it was overtaken by a Force Stop before it discards anything.
        var generation = 0
        /// This run's `validateSaveRestoreSupport()` result (nil: can suspend), published by
        /// the boot *before* its last `proceed()` check — so a quit that closed the start gate
        /// after that check reads it here, even before main adopts the boot's outcome.
        var saveRestoreBlocker: String? = MachineLink.unknownBlocker
        /// The spec this run's boot built its VZ configuration from (nil until a boot
        /// publishes it). A quit's Suspend flushes these disks and stamps this fingerprint:
        /// the caller's spec, captured on main, can predate an edit the boot read from disk.
        var spec: MachineSpec?
        /// The USB media attached now (`HeldMedia`, current VZ ids). Written by the boot as it
        /// re-attaches, and by the session on every change after: a quit's Suspend reads it
        /// when it acts, never a snapshot taken before the boot finished.
        var media: [HeldMedia] = []
        /// A Suspend published this run's saved state (reset by every start).
        var savedThisRun = false
        /// USB hot-plugs (media or a passthrough device) whose VZ attach/detach hasn't
        /// completed. Mutually exclusive with `suspending` and `starting`: a device that lands
        /// mid-save is in no saved state, and one that lands mid-boot is overwritten by the
        /// boot's re-attached media — untracked, so no later Suspend would detach it.
        var hotPlugs = 0
        /// Waiting for `hotPlugs` to reach 0 (`whenNoHotPlug`): the quit's settle.
        var hotPlugWaiters: [@Sendable () -> Void] = []
        /// Host USB devices captured into this run (passthrough), by VZ id — recorded on the
        /// VM queue as the attach completes, so a save refuses them even before main adopts
        /// the attach (a captured device can't be carried across a save, unlike media).
        var passthrough: Set<UUID> = []
    }
    private let inner = Locked(Inner())

    /// `beginSuspend` refusals that a quit waits out and retries (`MachineController.act`):
    /// another save or a hot-plug holds the slot, and each ends on its own, off main.
    static let alreadySaving = "Already saving."
    static let hotPlugBusy = "USB change in progress."
    static let passthroughBlocker = MachineCapabilities.passthroughBlocker
    static let passthroughRefusal = MachineCapabilities.passthroughRefusal
    /// Another operation holds the VM (a start, save or hot-plug from another surface).
    static let busy = "Another action is running."

    init(manager: VMManager) {
        self.manager = manager
    }

    var state: VZVirtualMachine.State { inner.withLock { $0.state } }
    /// A VZ machine exists and holds the bundle's disks.
    var isLive: Bool { inner.withLock { $0.live } }

    /// The blocker before a boot has validated its hardware.
    static let unknownBlocker = MachineConfigurationBuilder.SaveRestoreSupport.unknownBlocker

    var saveRestoreBlocker: String? {
        get { inner.withLock { $0.saveRestoreBlocker } }
        set { inner.withLock { $0.saveRestoreBlocker = newValue } }
    }

    /// The spec the running boot built from (`Inner.spec`), published by `MachineSteps.boot`.
    var spec: MachineSpec? {
        get { inner.withLock { $0.spec } }
        set { inner.withLock { $0.spec = newValue } }
    }

    var media: [HeldMedia] {
        get { inner.withLock { $0.media } }
        set { inner.withLock { $0.media = newValue } }
    }

    /// Whether a Suspend saved this run's state (the bundle now has one).
    var savedThisRun: Bool { inner.withLock { $0.savedThisRun } }

    /// A Suspend or live checkpoint holds the save slot (`beginSuspend`), whoever started it —
    /// the session's own Suspend, a quit's settle, or a checkpoint. While set, nothing may
    /// resume the guest: the holder drives pause/resume/stop, and a Suspend's published state
    /// must never see the guest run again.
    var isSuspending: Bool { inner.withLock { $0.suspending } }

    /// The Suspend published its state. Noted before the power-off, so the session's
    /// `vmEnded` — however early its stopped hop lands — already sees it.
    func noteSavedState() {
        inner.withLock { $0.savedThisRun = true }
    }

    /// Record a KVO state. Called on the VM queue by the session's state handler, before it
    /// hops to main — so `isLive` is already current when the session reacts.
    func noteState(_ state: VZVirtualMachine.State) {
        let fire: [@Sendable (Bool) -> Void] = inner.withLock { s in
            s.state = state
            switch state {
            case .stopped, .error:
                guard s.live else { return [] }
                s.live = false
                let all = Array(s.waiters.values)
                s.waiters.removeAll()
                return all
            default:
                s.live = true
                return []
            }
        }
        for waiter in fire { waiter(true) }
    }

    /// Calls `done(true)` once the VM is down, or `done(false)` after `timeout`. At once when
    /// nothing runs. Exactly one call either way.
    func whenStopped(timeout: TimeInterval, _ done: @escaping @Sendable (Bool) -> Void) {
        let token: UInt64? = inner.withLock { s in
            guard s.live else { return nil }
            let t = s.nextWaiter
            s.nextWaiter &+= 1
            s.waiters[t] = done
            return t
        }
        guard let token else { done(true); return }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
            let waiter = self?.inner.withLock { $0.waiters.removeValue(forKey: token) }
            waiter?(false)
        }
    }

    var generation: Int {
        get { inner.withLock { $0.generation } }
        set { inner.withLock { $0.generation = newValue } }
    }

    /// Mark the VZ half of a start as running. Paired with exactly one `endStart()`, called
    /// off main by the boot itself: the quit path waits on it where main may never drain.
    /// False (nothing marked) while a hot-plug from the last run is still in flight.
    func beginStart() -> Bool {
        inner.withLock { s in
            guard s.hotPlugs == 0 else { return false }
            s.starting = true
            s.saveRestoreBlocker = Self.unknownBlocker
            s.spec = nil
            s.media = []
            s.passthrough = []
            s.savedThisRun = false
            return true
        }
    }

    func endStart() {
        let fire: [@Sendable () -> Void] = inner.withLock { s in
            s.starting = false
            defer { s.startWaiters.removeAll() }
            return s.startWaiters
        }
        for waiter in fire { waiter() }
    }

    /// Calls `done()` once no boot is running for this VM (at once when none is). The quit
    /// path waits on it before acting: a boot overtaken by the closed start gate gives up
    /// on its own (`MachineSteps.boot`), keeping a saved state it had not yet consumed.
    /// `done(waited)`: true when a boot was running and has just ended.
    func whenNotStarting(_ done: @escaping @Sendable (Bool) -> Void) {
        let waiting: Bool = inner.withLock { s in
            guard s.starting else { return false }
            s.startWaiters.append { done(true) }
            return true
        }
        if !waiting { done(false) }
    }

    /// Claim the one save slot (Suspend or live checkpoint). Nil when claimed; otherwise why
    /// not: another save holds it (a second save would delete the staging file the first is
    /// still writing, or drive resume/stop on a VM the first holds paused), or a USB hot-plug
    /// is in flight (its device would be in no saved state, and no detach would carry it), or a
    /// boot is still running (its media re-attach and blocker probe would race the save).
    /// `media`: the link's record read under the same lock as the claim, so a re-attach that
    /// lands between a separate read and the claim can't hand the save stale VZ ids.
    /// `spec`: the spec this run's boot built from (nil when no boot published one), read
    /// under the same lock for the same reason. `carriesState`: false for a disk-only
    /// checkpoint, which saves no device state, so a captured device doesn't refuse it.
    func beginSuspend(carriesState: Bool = true) -> (refused: String?, media: [HeldMedia], spec: MachineSpec?) {
        inner.withLock { s in
            if s.suspending { return (Self.alreadySaving, s.media, s.spec) }
            if s.starting { return (Self.busy, s.media, s.spec) }
            if s.hotPlugs > 0 { return (Self.hotPlugBusy, s.media, s.spec) }
            if carriesState, !s.passthrough.isEmpty { return (Self.passthroughRefusal, s.media, s.spec) }
            s.suspending = true
            return (nil, s.media, s.spec)
        }
    }

    /// Claim a USB hot-plug (media insert/eject, passthrough attach). False while a save or a
    /// boot runs — the same slot those take (`beginSuspend`, `beginStart`), so neither can
    /// begin until `endHotPlug()`. Paired with exactly one `endHotPlug()`, called **off main**
    /// as soon as the VZ attach/detach (and anything a save must see with it) has landed: a
    /// quit waits on the slot (`whenNoHotPlug`) where main may never drain (S8).
    func beginHotPlug() -> Bool {
        inner.withLock { s in
            guard !s.suspending, !s.starting else { return false }
            s.hotPlugs += 1
            return true
        }
    }

    func endHotPlug() {
        endHotPlug(adding: nil, removing: nil, ejectingInstall: nil)
    }

    /// Release the hot-plug slot, recording what it changed under the same lock, so no save
    /// can claim the slot in between and read the old record: `adding` / `removing` a medium
    /// in `media`, `ejectingInstall` (the ISO's path) off the boot's spec — whose disk copy the
    /// caller has already written, so a Suspend's fingerprint matches it.
    func endHotPlug(adding: HeldMedia?, removing: UUID?, ejectingInstall path: String?) {
        let fire: [@Sendable () -> Void] = inner.withLock { s in
            if s.live {
                if let removing { s.media.removeAll { $0.id == removing } }
                if let adding { s.media.append(adding) }
                if let path, let booted = s.spec {
                    s.spec = MachineSnapshots.ejectingInstallMedia(booted, path: path)
                }
            }
            s.hotPlugs -= 1
            guard s.hotPlugs == 0 else { return [] }
            defer { s.hotPlugWaiters.removeAll() }
            return s.hotPlugWaiters
        }
        for waiter in fire { waiter() }
    }

    /// Release a passthrough attach's slot (`endHotPlug`), recording the captured device.
    func endHotPlug(capturing device: UUID?) {
        if let device { inner.withLock { s in if s.live { s.passthrough.insert(device) } } }
        endHotPlug()
    }

    /// A captured device went back to the Mac (detached, or unplugged).
    func releasedPassthrough(_ device: UUID) {
        inner.withLock { _ = $0.passthrough.remove(device) }
    }

    /// Calls `done()` once no hot-plug holds the slot (at once when none does). The quit path
    /// waits on it before its Suspend, as on `whenNotSuspending`: a Suspend refused `hotPlugBusy`
    /// would fall back to Shut Down and the Force Stop prompt for a hot-plug that ends in
    /// moments.
    func whenNoHotPlug(_ done: @escaping @Sendable () -> Void) {
        let waiting: Bool = inner.withLock { s in
            guard s.hotPlugs > 0 else { return false }
            s.hotPlugWaiters.append(done)
            return true
        }
        if !waiting { done() }
    }

    func endSuspend(saved: Bool) {
        let fire: [@Sendable (Bool) -> Void] = inner.withLock { s in
            s.suspending = false
            defer { s.suspendWaiters.removeAll() }
            return s.suspendWaiters
        }
        for waiter in fire { waiter(saved) }
    }

    /// Calls `done(saved)` when an in-flight Suspend or live checkpoint finishes (`saved`: the
    /// VM is down with its state published — a checkpoint always reports false, the VM runs
    /// on), or `done(false)` at once when none runs. The quit path waits on
    /// it instead of starting a second Suspend on the same VM.
    func whenNotSuspending(_ done: @escaping @Sendable (Bool) -> Void) {
        let waiting: Bool = inner.withLock { s in
            guard s.suspending else { return false }
            s.suspendWaiters.append(done)
            return true
        }
        if !waiting { done(false) }
    }

    /// The power button: resume a paused guest first (VZ refuses `requestStop` while paused),
    /// ask it to shut down, then wait up to `deadline`. `done(false)` when the guest ignored it
    /// — the caller decides between a visible Force Stop and asking, never a silent one (§14).
    ///
    /// A request VZ refused reports the VM's real state, never "ignored": a VM already gone
    /// (`vmNotRunning`, or it stopped while the resume ran) is `done(true)`, so no Force Stop
    /// prompt — nor a held logout — is raised for a VM that is off. The short grace lets the
    /// stopped KVO land when VZ dropped the machine a beat before noting its state.
    func shutDown(deadline: TimeInterval, _ done: @escaping @Sendable (Bool) -> Void) {
        let refused: @Sendable () -> Void = { self.whenStopped(timeout: Self.refusalGrace, done) }
        let request: @Sendable () -> Void = { [manager] in
            manager.requestStop { result in
                if case .failure = result { refused(); return }
                self.whenStopped(timeout: deadline, done)
            }
        }
        // A save in flight, in any phase (media detach, `.pausing`, `.saving`, paused): its
        // holder resumes or powers off, never us — a resume here could run a guest whose state
        // a Suspend is publishing, and a stop request mid-save races its power-off. Wait for
        // it, then act on what it left (off after a Suspend, running after a checkpoint).
        if isSuspending {
            whenNotSuspending { _ in self.shutDown(deadline: deadline, done) }
            return
        }
        if state == .paused {
            manager.resume { result in
                if case .failure = result { refused(); return }
                request()
            }
        } else {
            request()
        }
    }

    /// How long a refused stop request waits for the VM's stopped state before reporting it live.
    private static let refusalGrace: TimeInterval = 1
}

/// A USB medium carried across a saved state. VZ saves no USB media and a restore config must
/// carry none (S2; `MachineConfigurationBuilder.Purpose.restore`), so a Suspend or live
/// checkpoint detaches each one before the save and re-attaches it after the resume. A
/// Suspend records them in `Media.json` (`MachineBundle.hotPluggedMediaURL`) for the Start that
/// resumes it; that file is a hint, never a source of truth — the Start after it deletes it.
struct HeldMedia: Codable, Sendable, Equatable, Identifiable {
    /// The VZ device id while attached (meaningless once read back from `Media.json`).
    let id: UUID
    let path: String
    /// The install ISO from the spec.
    let isBoot: Bool

    var url: URL { URL(fileURLWithPath: path) }
    var name: String { url.lastPathComponent }
}
