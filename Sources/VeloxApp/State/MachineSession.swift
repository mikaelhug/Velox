import Foundation
import Observation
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
        var suspendWaiters: [@Sendable (Bool, [HeldMedia]?) -> Void] = []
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
    static let hotPlugBusy = "USB busy."
    static let passthroughBlocker = "USB devices"


    init(manager: VMManager) {
        self.manager = manager
    }

    var state: VZVirtualMachine.State { inner.value.state }
    /// A VZ machine exists and holds the bundle's disks.
    var isLive: Bool { inner.value.live }

    /// The blocker before a boot has validated its hardware.
    static let unknownBlocker = "this setup"

    var saveRestoreBlocker: String? {
        get { inner.value.saveRestoreBlocker }
        set { inner.withLock { $0.saveRestoreBlocker = newValue } }
    }

    /// The spec the running boot built from (`Inner.spec`), published by `MachineSteps.boot`.
    fileprivate var spec: MachineSpec? {
        get { inner.value.spec }
        set { inner.withLock { $0.spec = newValue } }
    }

    var media: [HeldMedia] {
        get { inner.value.media }
        set { inner.withLock { $0.media = newValue } }
    }

    /// Whether a Suspend saved this run's state (the bundle now has one).
    var savedThisRun: Bool { inner.value.savedThisRun }

    /// A Suspend or live checkpoint holds the save slot (`beginSuspend`), whoever started it —
    /// the session's own Suspend, a quit's settle, or a checkpoint. While set, nothing may
    /// resume the guest: the holder drives pause/resume/stop, and a Suspend's published state
    /// must never see the guest run again.
    var isSuspending: Bool { inner.value.suspending }

    /// The Suspend published its state. Noted before the power-off, so the session's
    /// `vmEnded` — however early its stopped hop lands — already sees it.
    fileprivate func noteSavedState() {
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
        get { inner.value.generation }
        set { inner.withLock { $0.generation = newValue } }
    }

    /// Mark the VZ half of a start as running. Paired with exactly one `endStart()`, called
    /// off main by the boot itself: the quit path waits on it where main may never drain.
    /// False (nothing marked) while a hot-plug from the last run is still in flight.
    fileprivate func beginStart() -> Bool {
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

    fileprivate func endStart() {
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
    /// under the same lock for the same reason.
    fileprivate func beginSuspend() -> (refused: String?, media: [HeldMedia], spec: MachineSpec?) {
        inner.withLock { s in
            if s.suspending { return (Self.alreadySaving, s.media, s.spec) }
            if s.starting { return ("Busy.", s.media, s.spec) }
            if s.hotPlugs > 0 { return (Self.hotPlugBusy, s.media, s.spec) }
            if !s.passthrough.isEmpty { return ("Not supported with \(Self.passthroughBlocker).", s.media, s.spec) }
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
    fileprivate func endHotPlug(adding: HeldMedia?, removing: UUID?, ejectingInstall path: String?) {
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
    /// waits on it before its Suspend, as on `whenNotSuspending`: a Suspend refused "USB busy."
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

    /// `media`: the USB media attached now, when the holder re-attached it (new VZ ids) — a
    /// waiting quit's snapshot of it is stale.
    fileprivate func endSuspend(saved: Bool, media: [HeldMedia]? = nil) {
        let fire: [@Sendable (Bool, [HeldMedia]?) -> Void] = inner.withLock { s in
            s.suspending = false
            defer { s.suspendWaiters.removeAll() }
            return s.suspendWaiters
        }
        for waiter in fire { waiter(saved, media) }
    }

    /// Calls `done(saved)` when an in-flight Suspend or live checkpoint finishes (`saved`: the
    /// VM is down with its state published — a checkpoint always reports false, the VM runs
    /// on), or `done(false)` at once when none runs. The quit path waits on
    /// it instead of starting a second Suspend on the same VM.
    /// `media` is the holder's re-attached USB media (nil: unchanged).
    func whenNotSuspending(_ done: @escaping @Sendable (Bool, [HeldMedia]?) -> Void) {
        let waiting: Bool = inner.withLock { s in
            guard s.suspending else { return false }
            s.suspendWaiters.append(done)
            return true
        }
        if !waiting { done(false, nil) }
    }

    /// The power button: resume a paused guest first (VZ refuses `requestStop` while paused),
    /// ask it to shut down, then wait up to `deadline`. `done(false)` when the guest ignored it
    /// — the caller decides between a visible Force Stop and asking (plan change 10).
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
            whenNotSuspending { _, _ in self.shutDown(deadline: deadline, done) }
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

// MARK: - Shared lifecycle steps (GUI and quit path alike, §10)

/// A USB medium carried across a saved state. VZ saves no USB media and a restore config must
/// carry none (S2; `MachineConfigurationBuilder.Purpose.restore`), so a Suspend or live
/// checkpoint detaches each one before the save and re-attaches it after the resume. A
/// Suspend records them in `Media.json` (`MachineBundle.hotPluggedMediaURL`) for the Start that
/// resumes it; that file is a hint, never a source of truth — the Start after it deletes it.
struct HeldMedia: Codable, Sendable, Equatable {
    /// The VZ device id while attached (meaningless once read back from `Media.json`).
    let id: UUID
    let path: String
    /// The install ISO from the spec.
    let isBoot: Bool

    var url: URL { URL(fileURLWithPath: path) }
}

/// The VZ steps a session and the quit path share, as plain callback/async wrappers formed in a
/// nonisolated context — a closure formed on the main actor and run on a VM queue traps (S7).
enum MachineSteps {
    /// Suspends and live-checkpoint saves in flight, process-wide. The termination watchdog
    /// re-arms while this is non-zero: exiting mid-save is a power cut of the guest (§14).
    /// Counted only in VM-queue callbacks, never on main, so it falls even when main doesn't
    /// drain during a terminate.
    static let savesInFlight = Locked(0)

    /// A start the closed start gate (quit, update) or a Force Stop overtook. The boot gave up
    /// before consuming anything: a saved state it hadn't restored is still on disk.
    struct StartAbandoned: Error {}

    /// A restore of `Suspended.vzvmsave` failed and the state was kept (`boot`): the
    /// fingerprint matched, so nothing says the file is bad. The start fails; the next Start
    /// tries again, and only the user's confirmed Start Fresh discards it
    /// (`MachineSession.startFresh`).
    struct ResumeFailedStateKept: Error {
        let underlying: Error
        static let message = "Couldn't resume. State kept."
    }

    /// VZErrorDomain 12 (`VZErrorRestore`). It means a configuration that doesn't match the
    /// file or a file VZ can't read (S2/S2b) — but also arrives intermittently on cross-process
    /// restores of a file that fits (§8, never root-caused). So it is retried once and never,
    /// on its own, a reason to discard a `Suspended.vzvmsave` whose fingerprint matched
    /// (`resumePlan` already discarded every mismatch).
    static func isRestoreError(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.domain == VZErrorDomain && ns.code == VZError.Code.restore.rawValue
    }

    /// Whether a restore that failed (after its one retry) cold-boots instead of failing the
    /// start. Only a reverted live checkpoint's state on a 12: it is reusable and never
    /// deleted (the checkpoint keeps it), the disks are already reverted, so a cold boot
    /// loses nothing. A `Suspended.vzvmsave` is never discarded for a restore failure: its
    /// fingerprint matched, and it holds the only copy of the guest's RAM.
    static func restoreFailureColdBoots(_ error: Error, fromCheckpoint: Bool) -> Bool {
        fromCheckpoint && isRestoreError(error)
    }

    /// Suspend: detach USB media (recorded in `Media.json`), save to the staging file (the VM
    /// is left paused), `F_FULLFSYNC` every disk and the NVRAM/aux store while still paused
    /// (disks are attached `.cached`: the RAM just saved may describe writes still in host
    /// pages — publishing before they are durable would let a power cut restore that RAM onto
    /// older disks), publish the state with its fingerprint (`commitSavedState`, the saved-state
    /// invariant), then power off. Paused issues no guest I/O, so the flushed disks are the ones
    /// the state was taken against, and a failed flush or publish can still resume the guest.
    /// `done(nil, [])` on success; on failure the VM is left as it was (resumed if the save had
    /// paused it, its media re-attached — the second argument, with their new ids) and `done`
    /// carries the reason.
    ///
    /// The media carried is the link's record (`MachineLink.media`) as of the save, not the
    /// caller's `snapshot`: a quit captures its snapshot on main, possibly while a boot is still
    /// re-attaching media or before main adopted it, so only the link knows the current ids.
    /// Likewise the spec: the disks flushed and the fingerprint stamped are those of the spec
    /// the boot built the VM from (`MachineLink.spec`); the caller's `spec` is only a fallback
    /// for a run no boot published one for.
    static func suspend(_ link: MachineLink, bundle: MachineBundle, spec callerSpec: MachineSpec,
                        media snapshot: [HeldMedia],
                        _ done: @escaping @Sendable (String?, [HeldMedia]) -> Void) {
        let (refused, media, booted) = link.beginSuspend()
        if let refused { done(refused, media); return }
        let spec = booted ?? callerSpec
        // The whole save → flush → publish → power-off chain: a quit may not exit inside it.
        savesInFlight.withLock { $0 += 1 }
        let done: @Sendable (String?, [HeldMedia]) -> Void = { failure, media in
            link.endSuspend(saved: failure == nil, media: failure == nil ? nil : media)
            savesInFlight.withLock { $0 -= 1 }
            done(failure, media)
        }
        let manager = link.manager
        let staging = bundle.savedStateStagingURL
        try? FileManager.default.removeItem(at: staging)
        do { try recordMedia(media, in: bundle) } catch {
            done(VeloxError.describe(error), media); return
        }
        // A guest the user had paused before Suspend stays paused when the save fails.
        let wasPaused = link.state == .paused
        // Give the guest back what it had: resume (VZ left it paused) unless it was paused
        // already, then its media.
        let fail: @Sendable (String, [HeldMedia]) -> Void = { message, detached in
            try? FileManager.default.removeItem(at: staging)
            try? FileManager.default.removeItem(at: bundle.hotPluggedMediaURL)
            let giveBack: @Sendable () -> Void = {
                reattach(manager, detached) { back in
                    let now = media.filter { m in !detached.contains(m) } + back
                    link.media = now
                    done(message, now)
                }
            }
            if wasPaused { giveBack() } else { manager.resume { _ in giveBack() } }
        }
        detach(manager, media) { detached, error in
            if let error { fail(VeloxError.describe(error), detached); return }
            manager.save(to: staging) { result in
                switch result {
                case .success:
                    // Every disk must flush; the aux store (macOS) / NVRAM (Linux) may simply
                    // not exist. A state published over unflushed disks breaks the invariant.
                    let disks = spec.disks.map { bundle.diskURL($0) }
                    let unflushed = disks.first { Storage.flush($0) != .flushed }
                        ?? [bundle.auxiliaryStorageURL, bundle.nvramURL]
                            .first { Storage.flush($0) == .failed }
                    if let unflushed {
                        fail("Couldn't flush \(unflushed.lastPathComponent).", detached)
                        return
                    }
                    do {
                        try MachineSnapshots.commitSavedState(bundle, spec: spec)
                    } catch {
                        fail(VeloxError.describe(error), detached)
                        return
                    }
                    link.noteSavedState()
                    link.media = []
                    // On the VM queue, before control returns to it: nothing queued meanwhile
                    // (a resume from the session or a shutDown) may run the guest after its
                    // state was published.
                    manager.forceStopOnQueue { done(nil, []) }
                case .failure(let error):
                    fail(VeloxError.describe(error), detached)
                }
            }
        }
    }

    // MARK: Media across a save

    /// Detach each medium in order. `done(detached, error)`: the ones that went, and the
    /// failure that stopped the rest (nil when all went).
    static func detach(_ manager: VMManager, _ media: [HeldMedia],
                       _ done: @escaping @Sendable ([HeldMedia], Error?) -> Void) {
        detach(manager, media[...], gone: [], done)
    }

    private static func detach(_ manager: VMManager, _ rest: ArraySlice<HeldMedia>, gone: [HeldMedia],
                               _ done: @escaping @Sendable ([HeldMedia], Error?) -> Void) {
        guard let first = rest.first else { done(gone, nil); return }
        manager.detachUSB(first.id) { result in
            if case .failure(let error) = result { done(gone, error); return }
            detach(manager, rest.dropFirst(), gone: gone + [first], done)
        }
    }

    /// Re-attach each medium whose file is still there (read-only, like every hot-plug), with
    /// its new id. A medium that fails is logged and skipped: the guest runs without it.
    static func reattach(_ manager: VMManager, _ media: [HeldMedia],
                         _ done: @escaping @Sendable ([HeldMedia]) -> Void) {
        reattach(manager, media[...], back: [], done)
    }

    private static func reattach(_ manager: VMManager, _ rest: ArraySlice<HeldMedia>, back: [HeldMedia],
                                 _ done: @escaping @Sendable ([HeldMedia]) -> Void) {
        guard let first = rest.first else { done(back); return }
        guard FileManager.default.fileExists(atPath: first.path) else {
            Log.warn("VM: medium \(first.url.lastPathComponent) is gone — not re-attached")
            reattach(manager, rest.dropFirst(), back: back, done); return
        }
        manager.attachUSB(diskImage: first.url, readOnly: true) { result in
            var back = back
            switch result {
            case .success(let id):
                back.append(HeldMedia(id: id, path: first.path, isBoot: first.isBoot))
            case .failure(let error):
                Log.warn("VM: couldn't re-attach \(first.url.lastPathComponent): "
                         + VeloxError.describe(error))
            }
            reattach(manager, rest.dropFirst(), back: back, done)
        }
    }

    /// Write `Media.json` (or remove a stale one when there is nothing to carry). A cache-grade
    /// write: losing it only means the media isn't re-attached.
    static func recordMedia(_ media: [HeldMedia], in bundle: MachineBundle) throws {
        let url = bundle.hotPluggedMediaURL
        guard !media.isEmpty else { try? FileManager.default.removeItem(at: url); return }
        try JSONEncoder().encode(media).write(to: url, options: .atomic)
    }

    /// Read `Media.json`. It belongs to exactly one saved state: the boot deletes it once it
    /// commits to consuming that state (restored or cold-booted), never on a start that gave up.
    static func readRecordedMedia(_ bundle: MachineBundle) -> [HeldMedia] {
        guard let data = try? Data(contentsOf: bundle.hotPluggedMediaURL) else { return [] }
        return (try? JSONDecoder().decode([HeldMedia].self, from: data)) ?? []
    }

    static func reattach(_ manager: VMManager, _ media: [HeldMedia]) async -> [HeldMedia] {
        guard !media.isEmpty else { return [] }
        return await withCheckedContinuation { (c: CheckedContinuation<[HeldMedia], Never>) in
            reattach(manager, media) { c.resume(returning: $0) }
        }
    }

    /// True once the VM is down, false after `timeout`.
    static func waitStopped(_ link: MachineLink, timeout: TimeInterval) async -> Bool {
        await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            link.whenStopped(timeout: timeout) { c.resume(returning: $0) }
        }
    }

    /// How long `forceStop` waits for the power-off before handing back regardless.
    static let forceStopWait: TimeInterval = 20

    /// Pull the plug and wait for it, at most `forceStopWait`: a power-off that fails leaves
    /// the stop parked in `VMManager` (never reported as stopped), and a boot or a Force Stop
    /// awaiting it must not hang. Returning proves nothing — callers that need the VM down
    /// check `link.isLive` (`waitStopped`), as `failStart` does.
    static func forceStop(_ manager: VMManager) async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let once = Locked(false)
            let resume: @Sendable () -> Void = {
                let first = once.withLock { done in
                    defer { done = true }
                    return !done
                }
                if first { c.resume() }
            }
            manager.forceStop(completion: resume)
            DispatchQueue.global().asyncAfter(deadline: .now() + forceStopWait, execute: resume)
        }
    }

    static func pause(_ manager: VMManager) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            manager.pause { c.resume(with: $0) }
        }
    }

    static func resume(_ manager: VMManager) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            manager.resume { c.resume(with: $0) }
        }
    }

    static func shutDown(_ link: MachineLink, deadline: TimeInterval) async -> Bool {
        await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            link.shutDown(deadline: deadline) { c.resume(returning: $0) }
        }
    }

    static func suspend(_ link: MachineLink, bundle: MachineBundle, spec: MachineSpec,
                        media: [HeldMedia]) async -> (String?, [HeldMedia]) {
        await withCheckedContinuation { (c: CheckedContinuation<(String?, [HeldMedia]), Never>) in
            suspend(link, bundle: bundle, spec: spec, media: media) { c.resume(returning: ($0, $1)) }
        }
    }

    // MARK: Media hot-plug

    /// Attach `url` as a read-only USB medium, holding the hot-plug slot the caller claimed
    /// (`beginHotPlug`). The slot is released on the VM queue as the attach completes, with
    /// the medium recorded on the link in the same step — never in main-actor code, which a
    /// quit waiting on the slot (`whenNoHotPlug`) may never see run (S8).
    static func insertMedia(_ link: MachineLink, url: URL) async throws -> UUID {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<UUID, Error>) in
            link.manager.attachUSB(diskImage: url, readOnly: true) { result in
                let added = (try? result.get()).map { HeldMedia(id: $0, path: url.path, isBoot: false) }
                link.endHotPlug(adding: added, removing: nil, ejectingInstall: nil)
                c.resume(with: result)
            }
        }
    }

    /// Detach medium `id`, holding the caller's hot-plug slot (`beginHotPlug`).
    /// `ejectingInstall`: the install ISO's path when this is the boot ISO the spec still
    /// attaches — its `config.json` field is cleared (`updateSpec`, off main: the file lock
    /// may wait seconds) *before* the slot is released, and the boot's spec on the link in
    /// the same step, so a Suspend that claims the slot next fingerprints the spec on disk.
    /// Returns the written spec (nil: nothing to write). A failed spec write still releases
    /// the slot, with the link's spec unchanged (it then matches the unchanged disk copy).
    static func ejectMedia(_ link: MachineLink, id: UUID, bundle: MachineBundle,
                           ejectingInstall path: String?) async throws -> MachineSpec? {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<MachineSpec?, Error>) in
            link.manager.detachUSB(id) { result in
                if case .failure(let error) = result {
                    link.endHotPlug()
                    c.resume(throwing: error); return
                }
                guard let path else {
                    link.endHotPlug(adding: nil, removing: id, ejectingInstall: nil)
                    c.resume(returning: nil); return
                }
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        // updateSpec, not saveSpec: the VM is live, and another writer (rename,
                        // Time Machine) may have changed other fields since (§14).
                        let written = try bundle.updateSpec { current in
                            current = MachineSnapshots.ejectingInstallMedia(current, path: path)
                        }
                        link.endHotPlug(adding: nil, removing: id, ejectingInstall: path)
                        c.resume(returning: written)
                    } catch {
                        link.endHotPlug(adding: nil, removing: id, ejectingInstall: nil)
                        c.resume(throwing: error)
                    }
                }
            }
        }
    }

    // MARK: Live checkpoint

    /// The VZ half of a running VM's checkpoint, entirely off main: claim the save slot,
    /// `prepare`, then — `.live` — detach USB media and save (VZ leaves the guest paused), or
    /// — `.diskOnly` — pause; clone the disks; resume (unless the user had paused it) and
    /// re-attach the media; release the slot. Every step chains on VM-queue / global-queue
    /// callbacks, like `suspend`: a quit waiting on the slot (`whenNotSuspending`) from inside
    /// a main-queue drain (S8) sees it released, where main-actor continuations would never
    /// run and its settle would wait until the watchdog power-cut the paused guest (§14).
    /// Counted in `savesInFlight` from claim to release, so the watchdog never exits mid-pause.
    ///
    /// `done` gets the prepared checkpoint (main thumbnails and commits it) or the failure —
    /// already abandoned. The link's `media` is current either way (new ids for re-attached
    /// media); main adopts it from there.
    fileprivate static func checkpointLive(_ link: MachineLink, bundle: MachineBundle, name: String,
                                           kind: CheckpointKind, lock: HeldRunLock, machineID: String,
                                           _ done: @escaping @Sendable (Result<MachineSnapshots.PendingCheckpoint, Error>) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let (refused, media, _) = link.beginSuspend()
            if let refused { done(.failure(VeloxError.machine(refused))); return }
            savesInFlight.withLock { $0 += 1 }
            let wasPaused = link.state == .paused
            // The VM is as it was: a waiting quit may act on it now (`saved: false` — live).
            let release: @Sendable (Result<MachineSnapshots.PendingCheckpoint, Error>) -> Void = { result in
                link.endSuspend(saved: false, media: link.isLive ? link.media : nil)
                savesInFlight.withLock { $0 -= 1 }
                done(result)
            }
            let pending: MachineSnapshots.PendingCheckpoint
            do { pending = try MachineSnapshots.prepare(in: bundle, name: name, kind: kind, holding: lock.lock) }
            catch { release(.failure(error)); return }
            let manager = link.manager

            // Give the guest back what it had, success or not: running again, its media back.
            let giveBack: @Sendable ([HeldMedia], Error?) -> Void = { detached, failure in
                let finish: @Sendable () -> Void = {
                    if let failure { pending.abandon(); release(.failure(failure)) }
                    else { release(.success(pending)) }
                }
                let reattachAll: @Sendable () -> Void = {
                    guard !detached.isEmpty, link.isLive else { finish(); return }
                    reattach(manager, detached) { back in
                        if link.isLive { link.media = media.filter { !detached.contains($0) } + back }
                        finish()
                    }
                }
                if !wasPaused, link.state == .paused {
                    manager.resume { result in
                        if case .failure(let error) = result {
                            Log.warn("VM \(machineID): resume after checkpoint failed — \(VeloxError.describe(error))")
                        }
                        reattachAll()
                    }
                } else {
                    reattachAll()
                }
            }
            // Paused (or saved, which leaves it paused): clone the disks, off the VM queue.
            let paused: @Sendable ([HeldMedia], Error?) -> Void = { detached, failure in
                if let failure { giveBack(detached, failure); return }
                DispatchQueue.global(qos: .userInitiated).async {
                    do { try pending.captureDisks(); giveBack(detached, nil) }
                    catch { giveBack(detached, error) }
                }
            }
            if kind == .live {
                detach(manager, media) { gone, error in
                    if !gone.isEmpty { link.media = media.filter { !gone.contains($0) } }
                    if let error { paused(gone, error); return }
                    manager.save(to: pending.stateURL) { result in   // leaves it paused
                        if case .failure(let error) = result { paused(gone, error) } else { paused(gone, nil) }
                    }
                }
            } else if !wasPaused {
                manager.pause { result in
                    if case .failure(let error) = result { paused([], error) } else { paused([], nil) }
                }
            } else {
                paused([], nil)
            }
        }
    }

    fileprivate static func checkpointLive(_ link: MachineLink, bundle: MachineBundle, name: String,
                                           kind: CheckpointKind, lock: HeldRunLock,
                                           machineID: String) async -> Result<MachineSnapshots.PendingCheckpoint, Error> {
        await withCheckedContinuation { (c: CheckedContinuation<Result<MachineSnapshots.PendingCheckpoint, Error>, Never>) in
            checkpointLive(link, bundle: bundle, name: name, kind: kind, lock: lock,
                           machineID: machineID) { c.resume(returning: $0) }
        }
    }

    // MARK: Boot

    /// What a successful boot tells the session.
    struct BootOutcome: Sendable {
        let spec: MachineSpec
        /// Nil: this hardware can be suspended (`validateSaveRestoreSupport()` passed).
        let saveRestoreBlocker: String?
        /// The boot ISO's USB device, for Eject.
        let bootMediaID: UUID?
        let restored: Bool
        /// The USB media this boot attached, as recorded on the link: re-attached after a
        /// resume (new ids), or the boot ISO of a cold boot (`HeldMedia`).
        let media: [HeldMedia]
        let notice: String?
        /// vmnet reservation (S9: reserved IPs come from the config, not the lease file).
        let reservedIP: String?
        /// The lease expiry recorded before boot (`DHCPLeases.status`).
        let leaseBaseline: Double?
        /// `console.log` size before boot: where this run's console output starts.
        let consoleOffset: off_t
    }

    /// `console.log` is appended on every boot; keep it bounded.
    static let consoleLogLimit: off_t = 4 << 20

    /// Restore a matching saved state, or cold-boot. Off the main actor (Secure Boot
    /// enrollment alone takes ~0.8 s, S10); the configuration never leaves this task.
    ///
    /// - Parameter checkpointState: a reverted live checkpoint's `State.vzvmsave`
    ///   (`RevertOutcome.restoreStateURL`) to restore instead of `Suspended.vzvmsave`. It is
    ///   reusable, so it is never deleted here; a failed restore cold-boots from the same,
    ///   already-reverted disks.
    /// - Parameter proceed: false once the start was overtaken (the start gate closed for a
    ///   quit or update, or a Force Stop). Checked before anything is consumed — the saved
    ///   state, its media record, a cold boot — and once more after the machine came up; on
    ///   false the boot powers off what it made and throws `StartAbandoned`, leaving an
    ///   unconsumed `Suspended.vzvmsave` for the next launch.
    /// - Parameter fresh: the user confirmed Start Fresh (`MachineSession.startFresh`): cold
    ///   boot, discarding a saved state that matched — the one explicit way to give up on a
    ///   state whose restore keeps failing.
    /// - Parameter discardingSavedState: the user confirmed that this recovery or provisioning
    ///   boot discards a suspended state. Without it (or `fresh`) such a boot over a
    ///   `Suspended.vzvmsave` is refused before anything is touched — main's cached `state`
    ///   may predate the bundle facts, so the consent is checked here, against the bundle.
    /// - Throws: `ResumeFailedStateKept` when restoring `Suspended.vzvmsave` failed (any
    ///   error, VZErrorDomain 12 included, after one retry of a 12): its fingerprint matched,
    ///   so it is kept for the next Start — only a real mismatch (`resumePlan`) or a resume
    ///   failing after the state was consumed discards it automatically. A reverted
    ///   checkpoint's state that fails with a 12 cold-boots instead
    ///   (`restoreFailureColdBoots`: the checkpoint keeps it). Or a saved state that must go
    ///   (used, mismatched, or in the way of a cold boot) but couldn't be removed — the guest
    ///   never runs past a state a later Start could still restore.
    ///
    /// What a quit decides from — the save/restore blocker and the attached media — is
    /// published on `link` before the `proceed()` check that lets the boot go on (the blocker)
    /// and as each medium comes back (the media). A quit that closes the gate after that check
    /// therefore suspends a restored guest with its real media instead of shutting it down
    /// on a stale "this setup", even while main has not yet adopted this outcome.
    /// Why a recovery or provisioning boot over a suspended state was refused (§13: short).
    static let suspendedRefusal = "Suspended. Start Fresh first."

    static func boot(_ link: MachineLink, bundle: MachineBundle, recovery: Bool,
                     provisioning: MacInstaller.Provisioning?, checkpointState: URL? = nil,
                     notice initialNotice: String? = nil, fresh: Bool = false,
                     discardingSavedState: Bool = false,
                     proceed: @escaping @Sendable () -> Bool) async throws -> BootOutcome {
        guard proceed() else { throw StartAbandoned() }
        var spec = try bundle.loadSpec()
        let plan = checkpointState.map { MachineSnapshots.ResumePlan.restore($0) }
            ?? MachineSnapshots.resumePlan(bundle, spec: spec)
        // A state that didn't fit but couldn't be removed: never cold-boot past it (a later
        // Start would restore it onto moved-on disks).
        if case .discardFailed(let reason) = plan { throw VeloxError.machine(reason) }
        // A cold boot over a saved state discards it: only with the user's consent.
        if case .restore = plan, checkpointState == nil, recovery || provisioning != nil,
           !fresh, !discardingSavedState {
            throw VeloxError.machine(suspendedRefusal)
        }
        var notice: String? = plan == .discarded ? "Saved state didn't match. Started fresh." : initialNotice
        // Media a Suspend detached belongs to that saved state only (read + deleted here).
        let recorded = checkpointState == nil ? readRecordedMedia(bundle) : []
        let dropMediaRecord = { try? FileManager.default.removeItem(at: bundle.hotPluggedMediaURL) }
        let mac = DHCPLeases.parseMAC(spec.network.macAddress)
        let baseline = mac.flatMap { DHCPLeases.baseline(for: $0, in: DHCPLeases.read()) }
        let acquired = try MachineNetworkHost.shared.attachment(for: spec)
        let manager = link.manager
        do {
            // The hardware decides it, not the path below: publish before any later check.
            // (A Linux VM with no NVRAM yet — first boot, or a revert to a pre-first-boot
            // checkpoint — can't be assembled here; the cold boot re-probes once it exists.)
            var support = try? MachineConfigurationBuilder.saveRestoreSupport(
                spec: spec, bundle: bundle, networkAttachment: acquired?.attachment)
            link.saveRestoreBlocker = support.map(\.blocker) ?? MachineLink.unknownBlocker
            // The hardware this run is built from (only timestamps change below): a quit's
            // Suspend flushes and fingerprints from it, not from main's possibly older copy.
            link.spec = spec
            let consoleOffset = trimmedConsoleSize(bundle)
            var restored = false
            var bootMedia: UUID?
            var media: [HeldMedia] = []
            if case .restore(let url) = plan, !recovery, provisioning == nil, !fresh {
                var restoreError: Error?
                for attempt in 1...2 {
                    let config = try MachineConfigurationBuilder.build(
                        spec: spec, bundle: bundle, purpose: .restore,
                        networkAttachment: acquired?.attachment)
                    do { try await restore(manager, config, from: url); restoreError = nil }
                    catch { restoreError = error }
                    // A 12 is retried once (it can be transient cross-process, §8): the
                    // failed machine goes first, the next attempt builds a fresh one.
                    guard let failed = restoreError, attempt == 1, isRestoreError(failed),
                          proceed() else { break }
                    Log.warn("VM \(spec.id): restore failed (\(VeloxError.describe(failed))) — retrying once")
                    await forceStop(manager)
                }
                if let restoreError,
                   !restoreFailureColdBoots(restoreError, fromCheckpoint: checkpointState != nil) {
                    // The fingerprint matched (`resumePlan`), so the file is not known to be bad:
                    // keep it for the next Start — or the user's Start Fresh — and fail this
                    // one (the outer catch releases the network).
                    Log.warn("VM \(spec.id): restore failed (\(VeloxError.describe(restoreError))) — saved state kept")
                    await forceStop(manager)
                    guard proceed() else { throw StartAbandoned() }
                    throw checkpointState == nil ? ResumeFailedStateKept(underlying: restoreError) : restoreError
                }
                if restoreError == nil, !proceed() {
                    // Overtaken while restoring: the machine is still paused and has run
                    // nothing, so the saved state still matches the disks. Keep it.
                    await forceStop(manager)
                    throw StartAbandoned()
                }
                if restoreError == nil {
                    // Used once: VZ would happily restore it again onto moved-on disks (S2).
                    // (A checkpoint's state is not `Suspended.vzvmsave`: this leaves it alone.)
                    // If it can't go, the guest must not run: it is still paused and has run
                    // nothing, so the state still matches the disks — keep it, fail the start.
                    do { try MachineSnapshots.discardSavedState(bundle) } catch {
                        Log.warn("VM \(spec.id): couldn't remove the used saved state "
                                 + "(\(VeloxError.describe(error))) — not resuming")
                        await forceStop(manager)
                        throw proceed() ? error : StartAbandoned()
                    }
                }
                do {
                    if let restoreError { throw restoreError }
                    dropMediaRecord()
                    try await resume(manager)
                    restored = true
                    // S2: hot-plugged media is never in the restore config; plug it back in.
                    media = await reattach(manager, recorded)
                    link.media = media
                    bootMedia = media.first(where: \.isBoot)?.id
                    // The guest's clock stood still while saved; Linux catches up on its own
                    // NTP schedule (macOS guests re-sync at once, S2b).
                    if spec.guest == .linux, notice == nil { notice = "Guest clock may lag." }
                } catch {
                    // The resume failed after the state was consumed: a cold boot is all that
                    // is left. (Or a reverted checkpoint's state hit a 12 twice: the
                    // checkpoint keeps its copy, the disks are already reverted.)
                    Log.warn("VM \(spec.id): resume failed (\(VeloxError.describe(error))) — cold boot")
                    await forceStop(manager)
                    // A cold boot moves the disks on: only once the state is gone.
                    try MachineSnapshots.discardSavedState(bundle)
                    notice = "Couldn't resume. Started fresh."
                }
            } else if case .restore = plan {
                guard proceed() else { throw StartAbandoned() }
                // Recovery, provisioning or a confirmed Start Fresh needs a cold boot; the saved
                // state can't follow it (consent checked above). Fail rather than boot past a
                // state that would survive it.
                try MachineSnapshots.discardSavedState(bundle)
            }
            if !restored {
                guard proceed() else { throw StartAbandoned() }
                media = []; link.media = []   // a resume that failed late may have re-attached some
                dropMediaRecord()   // a cold boot: whatever state it described is gone
                try MachineConfigurationBuilder.prepareForBoot(spec: spec, bundle: bundle)
                if support == nil {
                    // The NVRAM exists now: the probe can assemble the hardware. Published
                    // before the guest runs and ahead of the post-boot `proceed()` check.
                    support = try? MachineConfigurationBuilder.saveRestoreSupport(
                        spec: spec, bundle: bundle, networkAttachment: acquired?.attachment)
                    link.saveRestoreBlocker = support.map(\.blocker) ?? MachineLink.unknownBlocker
                }
                let config = try MachineConfigurationBuilder.build(
                    spec: spec, bundle: bundle, purpose: .boot,
                    networkAttachment: acquired?.attachment)
                bootMedia = (config.usbControllers.first?.usbDevices.first
                             as? VZUSBMassStorageDeviceConfiguration)?.uuid
                let options = spec.guest == .macOS
                    ? try MacInstaller.startOptions(recovery: recovery, provisioning: provisioning)
                    : nil
                try await start(manager, config, options: options)
                if let bootMedia, let path = spec.installMedia?.path {
                    media = [HeldMedia(id: bootMedia, path: path, isBoot: true)]
                    link.media = media
                }
            }
            if !restored, !proceed() {
                // Overtaken while a cold boot came up: power off what was just made (a quit's
                // settle is waiting on this boot, `whenNotStarting`, not acting on it). Not
                // after a resume — that guest's state is consumed; the settle acts on it, from
                // the blocker and media this boot published on the link.
                await forceStop(manager)
                throw StartAbandoned()
            }
            let now = Date()
            if spec.firstBootedAt == nil { spec.firstBootedAt = now }
            spec.lastBooted = now
            // Only this writer's fields: the VM is live now (§14).
            let firstBooted = spec.firstBootedAt
            _ = try? bundle.updateSpec { $0.firstBootedAt = firstBooted; $0.lastBooted = now }
            return BootOutcome(spec: spec,
                               saveRestoreBlocker: link.saveRestoreBlocker,
                               bootMediaID: bootMedia, restored: restored, media: media,
                               notice: notice,
                               reservedIP: acquired?.reservedIP, leaseBaseline: baseline,
                               consoleOffset: consoleOffset)
        } catch {
            // A failure after `forceStop` (abandoned start, failed resume, failed discard) may
            // leave the VM running: forceStop gives up after `forceStopWait`. Then the network
            // and the held media are still the VM's — leave both for `vmEnded`, which releases
            // and resets them when it does stop (as `failStart` keeps the run lock until then).
            if !link.isLive {
                if acquired != nil { MachineNetworkHost.shared.release(machineID: spec.id) }
                link.media = []
            }
            throw error
        }
    }

    private static func start(_ manager: VMManager, _ config: VZVirtualMachineConfiguration,
                              options: VZVirtualMachineStartOptions?) async throws {
        nonisolated(unsafe) let config = config
        nonisolated(unsafe) let options = options
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            manager.start(configuration: config, options: options) { c.resume(with: $0) }
        }
    }

    private static func restore(_ manager: VMManager, _ config: VZVirtualMachineConfiguration,
                                from url: URL) async throws {
        nonisolated(unsafe) let config = config
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            manager.restore(configuration: config, from: url) { c.resume(with: $0) }
        }
    }

    /// Size of `console.log`, after truncating it when it outgrew `consoleLogLimit`.
    private static func trimmedConsoleSize(_ bundle: MachineBundle) -> off_t {
        let path = bundle.consoleLogURL.path
        var st = stat()
        guard stat(path, &st) == 0 else { return 0 }
        if st.st_size > consoleLogLimit { _ = truncate(path, 0); return 0 }
        return st.st_size
    }
}

extension VeloxError {
    /// A short message for any error a VM operation can throw.
    static func describe(_ error: Error) -> String {
        if let velox = error as? VeloxError { return velox.description }
        return MacInstaller.message(for: error)
    }
}

// MARK: - Console tail

/// Feeds a running Linux VM's `console.log` into its session's `EngineLogStore` — the one
/// console ring buffer (§10), shown by the VM window's Console sheet through the engine's
/// own `EngineLogsView` — over a pipe, exactly as the engine's console reaches its store. VZ
/// writes the file (`VZFileSerialPortAttachment`); a vnode source on it wakes this on every
/// append, so nothing polls. Best-effort by design (S10: firmware and installers write nothing).
///
/// Confined to `queue`: every mutable field is touched only there.
final class ConsoleTail: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.velox.vm.console")
    private var source: DispatchSourceFileSystemObject?
    private var fileFD: Int32 = -1
    private var writeFD: Int32 = -1
    private var offset: off_t

    /// Start at `offset` (this boot's first byte). Returns nil when the file can't be opened.
    @MainActor init?(file: URL, from offset: off_t, into store: EngineLogStore) {
        self.offset = offset
        let fd = open(file.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        var fds: [Int32] = [-1, -1]
        guard pipe(&fds) == 0 else { close(fd); return nil }
        fileFD = fd
        writeFD = fds[1]
        // The store dups the read end; ours is closed right after.
        store.attach(FileHandle(fileDescriptor: fds[0], closeOnDealloc: false))
        close(fds[0])
        queue.async { self.arm() }
    }

    private func arm() {
        guard fileFD >= 0 else { return }   // stopped before it was armed
        let fd = fileFD
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.extend, .write, .delete, .rename], queue: queue)
        src.setEventHandler { [weak self] in
            guard let self else { return }
            if src.data.contains(.delete) || src.data.contains(.rename) { self.stopOnQueue(); return }
            self.drain()
        }
        // The source owns the file fd from here: close it only once the source has let go of
        // it, never while it is still registered (fd reuse / EXC_GUARD — as `EngineLogStore`).
        src.setCancelHandler { close(fd) }
        source = src
        src.resume()
        drain()
    }

    /// Copy everything appended since the last read. On `queue`.
    private func drain() {
        guard fileFD >= 0, writeFD >= 0 else { return }
        var buf = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = buf.withUnsafeMutableBytes { pread(fileFD, $0.baseAddress, $0.count, offset) }
            if n <= 0 { break }
            offset += off_t(n)
            // The one EINTR/short-write loop (§10). False: the store closed its end.
            let sent = buf.withUnsafeBytes { FDIO.writeAll(writeFD, UnsafeRawBufferPointer(rebasing: $0[..<n])) }
            if !sent { stopOnQueue(); return }
        }
    }

    /// Stop tailing. The write end closes, so the store sees EOF and detaches itself.
    func stop() { queue.async { self.stopOnQueue() } }

    private func stopOnQueue() {
        if let source {
            source.cancel()   // its cancel handler closes the file fd
            self.source = nil
        } else if fileFD >= 0 {
            close(fileFD)   // never armed: nothing else owns it
        }
        fileFD = -1   // `drain`'s guard: no further reads
        if writeFD >= 0 { close(writeFD); writeFD = -1 }
    }
}

// MARK: - Session

/// The run lock handed back from the detached task that takes it off main. `InstanceLock`
/// isn't Sendable; it is created there and only ever used again on main.
private struct HeldRunLock: @unchecked Sendable {
    let lock: InstanceLock
}

/// One Velox VM in this process: its lifecycle, the bundle's run lock while it runs, its IP,
/// its console, and the screen adaptor a window binds.
///
/// - **Private queue.** The VM lives on its own `VMManager(label: "dev.velox.vm.<id>")` queue,
///   never the main queue (S8). Every VZ step goes through `MachineSteps`.
/// - **Run lock** (`run.lock`): held from start to the confirmed stop — §11, never mutate an
///   open disk. Another process holding it makes the row read-only ("In use by another app").
/// - **Generation token.** Bumped by every start and every stop request; a start that resumes
///   after its `await`s and finds a newer generation knows it was overtaken and powers the VM
///   it just booted off instead of wiring it up — the `EngineController.startGeneration` rule.
/// - **One adaptor per boot**, kept across window close/reopen (S1).
/// - **Shut Down** is `requestStop` + a deadline + a *visible* Force Stop (`shutdownOverdue`) —
///   never a silent force stop (plan change 10).
@MainActor
@Observable
final class MachineSession: Identifiable {
    /// The macOS install, for the window's overlay. Progress values are 0…1.
    enum InstallPhase: Equatable {
        /// Looking up or reading the restore image. Also shown until the installer reports
        /// its first non-zero progress (S7: ~75 s at 0 %).
        case preparing
        case downloading(Double?)
        case installing(Double)
    }

    enum MacSource: Equatable, Sendable {
        case latest
        case ipsw(URL)
    }

    /// One USB medium attached right now.
    struct Media: Identifiable, Equatable {
        let id: UUID
        let url: URL
        /// The install ISO from the spec (its Eject also stops re-attaching it on boot).
        let isBoot: Bool
        var name: String { url.lastPathComponent }
    }

    let id: String
    private(set) var bundle: MachineBundle
    private(set) var spec: MachineSpec
    private(set) var state: MachineRunState
    /// When this boot started (for uptime). Nil while off.
    private(set) var startedAt: Date?
    /// NAT: what the lease file says. "—" until the guest runs DHCP (S10) — not an error.
    private(set) var lease: LeaseStatus = .none
    private(set) var reservedIP: String?
    /// Latest failure, short (§13). Cleared by the next action.
    private(set) var error: String?
    /// VZ disconnected the network attachment of this boot (a bad vmnet config surfaces here,
    /// not in `start`, S9): `MachineNetworkPlanner.disconnectedStatus`. Cleared by the next boot.
    private(set) var networkFailure: String?
    /// A non-failure the user should see once ("Started fresh.").
    private(set) var notice: String?
    /// The last Start couldn't restore the suspended state and kept it
    /// (`MachineSteps.ResumeFailedStateKept`): offer Start Fresh (`startFresh`, confirmed with
    /// `startFreshConfirm`) beside Start. Cleared by the next start.
    private(set) var resumeFailed = false
    /// Shut Down was asked and the guest hasn't stopped by its deadline: offer Force Stop.
    private(set) var shutdownOverdue = false
    private(set) var installPhase: InstallPhase?
    private(set) var installStarted: Date?
    /// Nil when this boot's hardware can be suspended. Meaningful only while live.
    private(set) var saveRestoreBlocker: String? = MachineLink.unknownBlocker
    /// Main's view of the attached media. Never written back to the link: `MachineLink.media`
    /// is the record (a save, hot-plug or boot updates it on the VM queue), and main only
    /// adopts from it (`adoptMedia`) — a blind main-side write could drop a concurrent
    /// insert's record.
    private(set) var media: [Media] = []
    /// The VM's XPC process, once discovery matched it (stats).
    var processKey: VMProcessKey?
    /// Another process holds `run.lock` (re-read on `refreshBundleFacts`).
    private(set) var lockedElsewhere = false
    private(set) var checkpointCount = 0
    private(set) var liveCheckpointCount = 0
    /// Oldest first (`MachineSnapshots.list`). Re-read with the other bundle facts.
    private(set) var checkpoints: [MachineCheckpoint] = []
    /// A checkpoint, revert, rename or delete is running. One at a time: each checks and
    /// sets it.
    private(set) var snapshotBusy = false
    private(set) var volumeCanClone = true
    private(set) var bundleExists = true

    /// The VM's console (Linux), in the shared console ring buffer.
    let console = EngineLogStore()

    @ObservationIgnored let link: MachineLink
    @ObservationIgnored weak var controller: MachineController?
    @ObservationIgnored private var runLock: InstanceLock?
    /// `console.log`'s size when this Linux run began (`BootOutcome.consoleOffset`), for the
    /// Secure Boot notice in `vmEnded`. Nil while off, and for a macOS guest.
    @ObservationIgnored private var runConsoleOffset: off_t?
    /// Kept on the link so the boot can read it off main (`MachineSteps.boot`'s `proceed`).
    private var generation: Int {
        get { link.generation }
        set { link.generation = newValue }
    }
    @ObservationIgnored private var inStartSequence = false
    @ObservationIgnored private var installing = false
    @ObservationIgnored private var suspending = false
    /// A live/disk-only checkpoint holds the VM paused: show "Saving…" for the whole pause.
    @ObservationIgnored private var checkpointing = false
    /// A save this session didn't start is being waited on (`watchForeignSave`).
    @ObservationIgnored private var watchingForeignSave = false
    /// A save holds the VM: this session's own Suspend or checkpoint, or one it didn't start
    /// (a quit's settle calls `MachineSteps.suspend` directly) — the link knows either way.
    private var saveHeld: Bool { suspending || checkpointing || link.isSuspending }
    @ObservationIgnored private var installTask: Task<Void, Never>?
    @ObservationIgnored private var adaptor: (generation: Int, value: VZVirtualMachineViewAdaptor)?
    @ObservationIgnored private var consoleTail: ConsoleTail?
    @ObservationIgnored private var bootMediaID: UUID?
    @ObservationIgnored private var leaseBaseline: Double?
    @ObservationIgnored private var bootGeneration = 0
    /// The newest bundle-facts read (`refreshBundleFacts`); older results are dropped.
    @ObservationIgnored private var factsToken = 0
    @ObservationIgnored private var factsTask: Task<Void, Never>?
    /// Free space for this VM's saved state, as of the last facts read (boot, stop, refresh).
    /// The quit decision reads this instead of querying the volume on main.
    @ObservationIgnored private var roomForSavedState = true
    /// Whether the bundle holds `Suspended.vzvmsave`, as of the last facts read (or the boot
    /// that consumed it). Main never stats the bundle for it: the read runs off main.
    @ObservationIgnored private var hasSavedState = false
    /// Restart asked: start again once this run ends (`vmEnded`).
    @ObservationIgnored private var restartPending = false

    init(bundle: MachineBundle, spec: MachineSpec) {
        self.id = spec.id
        self.bundle = bundle
        self.spec = spec
        // `.stopped` until the facts land (off main): views create sessions lazily from their
        // bodies, and a bundle on a slow or sleeping volume must not stall the main thread.
        self.state = .stopped
        self.link = MachineLink(manager: VMManager(label: "\(VMManager.engineLabel).\(spec.id)"))
        Self.bind(link, to: self)
        refreshBundleFacts()
    }

    /// Route the manager's VM-queue callbacks to this session on main, in order
    /// (`DispatchQueue.main.async` keeps FIFO; a `Task` per event would not). Formed
    /// nonisolated (S7).
    nonisolated private static func bind(_ link: MachineLink, to session: MachineSession) {
        link.manager.onStateChange { [weak session, weak link] state in
            link?.noteState(state)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { session?.apply(state) }
            }
        }
        link.manager.onStop { [weak session] error in
            guard let message = error?.localizedDescription else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { session?.guestFailed(message) }
            }
        }
        // Pushed by VZ for the current machine only (`VMManager.onNetworkDisconnected`); the
        // generation read here drops a hop that lands after a newer start.
        link.manager.onNetworkDisconnected { [weak session, weak link] _ in
            guard let gen = link?.generation else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { session?.networkFailed(generation: gen) }
            }
        }
    }

    var name: String { spec.name }
    var guest: MachineSpec.Guest { spec.guest }
    var ipAddress: String? { reservedIP ?? lease.ipAddress }
    var isLive: Bool {
        switch state {
        case .stopped, .suspended: return false
        default: return true
        }
    }

    var capabilities: MachineCapabilities {
        MachineCapabilities(state: state, bundleExists: bundleExists,
                            lockedElsewhere: lockedElsewhere && runLock == nil,
                            saveRestoreBlocker: isLive ? quitSuspendBlocker : nil,
                            checkpointCount: checkpointCount,
                            liveCheckpointCount: liveCheckpointCount,
                            volumeCanClone: volumeCanClone,
                            installed: isInstalled)
    }

    /// Something bootable is in the bundle (`MachineSpec.isInstalled`: persisted, so an install
    /// whose first boot failed still offers Start after a relaunch). A failed or cancelled
    /// install leaves it not installed, so every surface offers Install again instead of Start.
    var isInstalled: Bool { spec.isInstalled }

    /// What stops a Suspend or live checkpoint right now: the hardware
    /// (`validateSaveRestoreSupport`), or a captured host USB device — VZ saves no USB device
    /// and a passthrough device can't be detached and handed back across a save the way a
    /// medium is. USB *media* doesn't block: it is detached before the save and re-attached
    /// after the resume (S2, `HeldMedia`). Nil = can suspend.
    ///
    /// During a start the boot's published blocker (`MachineLink.saveRestoreBlocker`) is the
    /// current one: a quit may decide before main adopts the boot's outcome.
    var quitSuspendBlocker: String? {
        // A passthrough attach still in flight counts: it lands as a captured device.
        let usb = MachineUSBAttachments.shared
        if !usb.devices(on: self).isEmpty || usb.isBusy(on: self) { return "USB devices" }
        return inStartSequence ? link.saveRestoreBlocker : saveRestoreBlocker
    }

    /// The attached USB media, as a save carries it.
    var heldMedia: [HeldMedia] {
        media.map { HeldMedia(id: $0.id, path: $0.url.path, isBoot: $0.isBoot) }
    }

    private func adoptMedia(_ held: [HeldMedia]) {
        media = held.map { Media(id: $0.id, url: $0.url, isBoot: $0.isBoot) }
        bootMediaID = held.first(where: \.isBoot)?.id
    }

    // MARK: - Bundle facts

    /// What `refreshBundleFacts` reads from disk, off main.
    private struct BundleFacts: Sendable {
        let exists: Bool
        /// Nil: not probed (the VM is live here, or this session holds the run lock).
        let runLocked: Bool?
        let hasSavedState: Bool
        let checkpoints: [MachineCheckpoint]
        let canClone: Bool
        let roomForSavedState: Bool
    }

    nonisolated private static func readFacts(_ bundle: MachineBundle, spec: MachineSpec,
                                              probeLock: Bool) -> BundleFacts {
        BundleFacts(exists: bundle.exists,
                    runLocked: probeLock ? bundle.isRunLocked : nil,
                    hasSavedState: bundle.hasSavedState,
                    checkpoints: MachineSnapshots.list(in: bundle),
                    canClone: MachineSnapshots.canCheckpoint(bundle),
                    roomForSavedState: MachineSnapshots.hasRoomForSavedState(bundle, spec: spec))
    }

    /// Re-read what the capability table needs from disk: stats, one `flock` probe, the
    /// checkpoint list, the volume's clone support and free space. On creation, after every
    /// stop and at boot — never per render. The reads run **off main** (a bundle on SMB or a
    /// sleeping drive stalls them); the result is published on main, and only the newest
    /// refresh's result is (a slower, older read never overwrites a newer one). Returns the
    /// read, for a caller that must see its result (`bundleFactsSettled`).
    @discardableResult
    func refreshBundleFacts() -> Task<Void, Never> {
        factsToken &+= 1
        let token = factsToken, bundle = self.bundle, spec = self.spec
        let probeLock = !isLive && runLock == nil
        let task = Task { [weak self] in
            let facts = await Task.detached(priority: .userInitiated) {
                MachineSession.readFacts(bundle, spec: spec, probeLock: probeLock)
            }.value
            guard let self, token == self.factsToken else { return }
            self.adopt(facts)
        }
        factsTask = task
        return task
    }

    /// Wait until the newest bundle-facts read has been published.
    func bundleFactsSettled() async {
        while let task = factsTask {
            let token = factsToken
            await task.value
            if token == factsToken { return }
        }
    }

    private func adopt(_ facts: BundleFacts) {
        if bundleExists != facts.exists { bundleExists = facts.exists }
        // A start or stop since the read decides these, not the read.
        if !isLive {
            if let locked = facts.runLocked, runLock == nil, lockedElsewhere != locked {
                lockedElsewhere = locked
            }
            let resting: MachineRunState = facts.hasSavedState ? .suspended : .stopped
            if state != resting { state = resting }
        }
        if facts.checkpoints != checkpoints { checkpoints = facts.checkpoints }
        checkpointCount = facts.checkpoints.count
        liveCheckpointCount = facts.checkpoints.filter { $0.kind == .live }.count
        if volumeCanClone != facts.canClone { volumeCanClone = facts.canClone }
        roomForSavedState = facts.roomForSavedState
        hasSavedState = facts.hasSavedState
    }

    /// The manifest row moved (relocate) or the spec was edited elsewhere. Stopped only.
    func update(bundle: MachineBundle, spec: MachineSpec) {
        guard !isLive else { return }
        self.bundle = bundle
        self.spec = spec
        refreshBundleFacts()
    }

    func clearMessages() { error = nil; notice = nil }

    // MARK: - Start

    /// Boot, or resume a suspended state. `recovery` and `provisioning` apply to macOS guests
    /// (and force a cold boot). `discardingSavedState`: the user confirmed that cold boot
    /// discards a suspended state; without it the boot refuses one (`MachineSteps.boot`).
    func start(recovery: Bool = false, provisioning: MacInstaller.Provisioning? = nil,
               discardingSavedState: Bool = false) async {
        guard !snapshotBusy else { return }
        await start(recovery: recovery, provisioning: provisioning, revertTo: nil,
                    discardingSavedState: discardingSavedState)
    }

    /// The confirm text for `startFresh` (§13: short).
    static let startFreshConfirm = "Discards the suspended state."

    /// Cold-boot a suspended VM, discarding its saved state — the explicit, confirmed way out
    /// when a resume keeps failing (`resumeFailed`): a restore failure never discards a
    /// state whose fingerprint matched on its own. The caller confirmed `startFreshConfirm`.
    /// The discard runs inside the one start sequence, under its run lock (`MachineSteps.boot`).
    func startFresh() async {
        guard state == .suspended, !snapshotBusy else { return }
        await start(recovery: false, provisioning: nil, revertTo: nil, fresh: true)
    }

    /// The one start sequence. `revertTo`: revert to that checkpoint under the run lock this
    /// start takes, then boot from it — restore its state (`.live`) or cold-boot (`.diskOnly`,
    /// or a state that no longer fits, with a notice). `fresh`: `startFresh`.
    private func start(recovery: Bool, provisioning: MacInstaller.Provisioning?,
                       revertTo: MachineCheckpoint?, fresh: Bool = false,
                       discardingSavedState: Bool = false) async {
        // The one start gate (§14): every surface — window, table, menu bar, a `velox://`
        // link, resume-after-relaunch — reaches a boot only through here.
        guard capabilities.start.isAllowed, !inStartSequence, MachineController.startsOpen else {
            // A revert has already replaced the disks (and may have stopped the VM): refusing
            // its boot silently would leave the user with no word why nothing started.
            if revertTo != nil { error = capabilities.start.reason ?? "Busy." }
            return
        }
        generation &+= 1
        let gen = generation
        error = nil; notice = nil; shutdownOverdue = false
        networkFailure = nil
        resumeFailed = false
        restartPending = false
        inStartSequence = true
        if let revertTo {
            state = revertTo.kind == .live ? .restoring : .starting
        } else {
            state = self.state == .suspended && !recovery && provisioning == nil && !fresh
                ? .restoring : .starting
        }

        let bundle = self.bundle
        var checkpointState: URL?
        var revertNotice: String?
        do {
            // Finish a revert a crash interrupted before anything reads the disks (it takes and
            // drops the run lock itself), then take the run lock — both off main: `open` +
            // `flock` in a bundle on a slow or sleeping volume must not stall the main thread.
            let name = spec.name
            runLock = try await Task.detached {
                _ = try MachineSnapshots.completePendingRevert(bundle)
                return HeldRunLock(lock: try bundle.acquireRunLock(name: name))
            }.value.lock
            // Re-checked after every await: a quit or update may have snapshotted the VMs
            // meanwhile, and would power this one off mid-boot (`failStart` drops the lock).
            guard MachineController.startsOpen, gen == generation else { throw MachineSteps.StartAbandoned() }
            if let revertTo {
                nonisolated(unsafe) let lock = runLock
                let outcome = try await Task.detached {
                    let outcome = try MachineSnapshots.revert(in: bundle, to: revertTo.id, holding: lock)
                    MachineSession.adoptCheckpointThumbnail(bundle, id: revertTo.id)
                    return outcome
                }.value
                spec = outcome.spec
                checkpointState = outcome.restoreStateURL
                if outcome.stateMismatch { revertNotice = "Checkpoint didn't match. Started fresh." }
                if checkpointState == nil { state = .starting }
            }
            guard MachineController.startsOpen, gen == generation else { throw MachineSteps.StartAbandoned() }
        } catch {
            inStartSequence = false
            await failStart(error)
            return
        }

        let manager = link.manager
        let link = self.link
        // From here the VZ half runs off main; the quit path waits for it (`whenNotStarting`)
        // and it gives up by itself once the gate closes or a Force Stop bumps the generation.
        // Set synchronously after the gate check above: no quit can slip between the two.
        // Refused while a hot-plug from the last run is still attaching (`beginHotPlug`).
        guard link.beginStart() else {
            inStartSequence = false
            await failStart(VeloxError.machine(MachineLink.hotPlugBusy))
            return
        }
        let proceed: @Sendable () -> Bool = { MachineController.startsOpen && link.generation == gen }
        let result: Result<MachineSteps.BootOutcome, Error> = await Task.detached { [checkpointState, revertNotice] in
            defer { link.endStart() }
            do {
                return .success(try await MachineSteps.boot(link, bundle: bundle, recovery: recovery,
                                                            provisioning: provisioning,
                                                            checkpointState: checkpointState,
                                                            notice: revertNotice, fresh: fresh,
                                                            discardingSavedState: discardingSavedState,
                                                            proceed: proceed))
            } catch {
                return .failure(error)
            }
        }.value
        inStartSequence = false

        switch result {
        case .failure(let failure):
            await failStart(failure)
        case .success(let outcome):
            hasSavedState = false   // consumed by this boot (restored, or discarded for a cold one)
            guard gen == generation else {
                // Stopped or force-stopped while booting: the stop request couldn't reach a VM
                // that didn't exist yet, so honor it now (`vmEnded` then cleans up).
                await MachineSteps.forceStop(manager)
                if !link.isLive { vmEnded() }
                return
            }
            spec = outcome.spec
            saveRestoreBlocker = outcome.saveRestoreBlocker
            bootMediaID = outcome.bootMediaID
            notice = outcome.notice
            reservedIP = outcome.reservedIP
            leaseBaseline = outcome.leaseBaseline
            startedAt = Date()
            bootGeneration = gen
            adaptor = nil
            // The boot recorded it on the link (restored or cold); main only adopts.
            adoptMedia(outcome.media)
            bootMediaID = outcome.bootMediaID
            runConsoleOffset = spec.guest == .linux ? outcome.consoleOffset : nil
            if spec.guest == .linux {
                consoleTail?.stop()
                console.mark(outcome.restored ? "resumed" : "boot")
                consoleTail = ConsoleTail(file: bundle.consoleLogURL, from: outcome.consoleOffset,
                                          into: console)
            }
            apply(link.state)
            if !link.isLive { vmEnded(); return }   // died during the boot's last steps
            controller?.sessionDidStart(self)
            // Free space for the quit's Suspend, read now rather than on main at quit time.
            refreshBundleFacts()
        }
    }

    /// How long a failed start waits for the machine it made to be confirmed down.
    static let failedStartStopWait: TimeInterval = 15

    private func failStart(_ failure: Error) async {
        // The boot powers off what it made before throwing, but a power-off can fail: the run
        // lock goes only once the VM is confirmed down (§11 — never let another process at a
        // disk a VM still has open). Still up: keep the lock and the session live; the state
        // observer's `vmEnded` releases both once it stops.
        if link.isLive, await !MachineSteps.waitStopped(link, timeout: Self.failedStartStopWait) {
            Log.warn("VM \(id): start failed with the VM still running — keeping it")
            apply(link.state)
            controller?.sessionDidStart(self)   // counted as running until `vmEnded`
            if !(failure is MachineSteps.StartAbandoned) { error = VeloxError.describe(failure) }
            return
        }
        // `vmEnded` may already have run during the wait (the state hop): it released all.
        // If it didn't (the VM went down inside the wait, so the `.stopped` hop will find
        // `runLock == nil` and skip `vmEnded`), end this run's network membership and media
        // here — both idempotent — or a vmnet network stays live with no VM on it.
        if runLock != nil {
            MachineNetworkHost.shared.release(machineID: id)
            link.media = []
            media = []
        }
        runLock?.release(); runLock = nil
        // Not consumed on failure (cleared only on success): a failed resume still has its
        // saved state, and capabilities must say so until the refresh re-reads it.
        state = hasSavedState ? .suspended : .stopped
        refreshBundleFacts()
        if failure is MachineSteps.StartAbandoned {
            // A quit, update or Force Stop overtook it: nothing to report, nothing consumed.
            Log.info("VM \(id): start abandoned")
            return
        }
        if let kept = failure as? MachineSteps.ResumeFailedStateKept {
            resumeFailed = true
            error = MachineSteps.ResumeFailedStateKept.message
            Log.warn("VM \(id): resume failed, state kept — \(VeloxError.describe(kept.underlying))")
            return
        }
        error = VeloxError.describe(failure)
        Log.warn("VM \(id): start failed — \(error ?? "")")
    }

    // MARK: - Stop, pause

    /// Ask the guest to shut down. After its deadline the window offers Force Stop.
    /// A plain Shut Down cancels a Restart in flight; `restart()` passes `restarting: true`.
    func shutDown(restarting: Bool = false) async {
        guard capabilities.shutDown.isAllowed else { return }
        if !restarting { restartPending = false }
        error = nil
        shutdownOverdue = false
        MachineThumbnailer.shared.capture(id)   // the last frame before the guest blanks it
        let gen = generation
        let stopped = await MachineSteps.shutDown(link, deadline: QuitPlan.shutdownDeadline(for: guest))
        if !stopped, gen == generation, link.isLive { shutdownOverdue = true }
    }

    /// Shut Down, then Start. The Shut Down is the ordinary one — `requestStop`, its deadline,
    /// then the *visible* Force Stop offer (`shutdownOverdue`), never a silent force stop (§14).
    /// The Start follows whatever ends this run: the guest powering off, or the user's Force
    /// Stop from that offer (`vmEnded`). Another Start or a Suspend cancels it.
    func restart() async {
        guard capabilities.shutDown.isAllowed else { return }
        restartPending = true
        await shutDown(restarting: true)
    }

    /// Pull the plug (the caller confirmed: `capabilities.forceStop.confirm`). Also cancels a
    /// macOS install in flight.
    func forceStop() async {
        guard capabilities.forceStop.isAllowed else { return }
        // The Restart's overdue Force Stop offer keeps the Restart (its Start follows in
        // `vmEnded`); any other Force Stop cancels it. A plain Shut Down already cleared it,
        // so `shutdownOverdue` with a pending Restart can only be that offer.
        if !shutdownOverdue { restartPending = false }
        generation &+= 1
        shutdownOverdue = false
        if !installing { MachineThumbnailer.shared.capture(id) }
        if installing { installTask?.cancel(); link.manager.cancelInstall() }
        await MachineSteps.forceStop(link.manager)
    }

    func pause() async {
        guard capabilities.pause.isAllowed else { return }
        // The boot drives pause/resume itself until it returns (`MachineSteps.boot`).
        guard !inStartSequence else { error = "Busy."; return }
        do { try await MachineSteps.pause(link.manager) } catch { self.error = VeloxError.describe(error) }
    }

    func resume() async {
        guard capabilities.resume.isAllowed, !link.isSuspending else { return }
        guard !inStartSequence else { error = "Busy."; return }
        do { try await MachineSteps.resume(link.manager) } catch { self.error = VeloxError.describe(error) }
    }

    /// Save the guest's state and power off; Start resumes it. Needs free space for the RAM
    /// it touched (S2). USB media is detached first and re-attached on resume (`HeldMedia`).
    func suspend() async {
        guard capabilities.suspend.isAllowed, !snapshotBusy else { return }
        // A Start still running (media re-attach, blocker probe): say so, never a silent no-op.
        guard !inStartSequence else { error = "Busy."; return }
        if let blocker = quitSuspendBlocker { error = "Not supported with \(blocker)."; return }
        // The cached free-space read (boot, stop, refresh): never a volume query on main.
        guard roomForSavedState else {
            error = "Not enough disk space."; return
        }
        error = nil
        restartPending = false   // a Suspend replaces a Restart in flight
        suspending = true
        state = .saving   // the thumbnailer captures on running → saving
        let (failure, _) = await MachineSteps.suspend(link, bundle: bundle, spec: spec,
                                                          media: heldMedia)
        suspending = false
        if let failure {
            error = failure
            if link.isLive, !link.isSuspending { adoptMedia(link.media) }
            apply(link.state)
        }
    }

    // MARK: - Checkpoints

    /// Take a checkpoint of whatever the VM is doing now (`capabilities.checkpointKind`):
    /// - **off**: a plain clone (`.poweredOff`); **suspended**: the disks plus the saved state,
    ///   cloned together, so a revert resumes it (`.live`);
    /// - **running/paused, supported hardware** (`.live`): detach USB media → pause + save →
    ///   clone → resume → re-attach → flush and publish (S2b: ~all of the pause is the save);
    /// - **running/paused, unsupported mix** (`.diskOnly`, S3): pause → clone → resume.
    ///
    /// "Saving…" shows for the whole pause (plan item 20). Returns the checkpoint, or nil with
    /// `error` set.
    @discardableResult
    func takeCheckpoint(name: String = "") async -> MachineCheckpoint? {
        let caps = capabilities
        guard caps.checkpoint.isAllowed, let kind = caps.checkpointKind, !snapshotBusy,
              !inStartSequence else {
            // Another surface's checkpoint or revert, or a Start, holds it: say so, never a
            // silent nil the caller would report as a failed checkpoint.
            error = capabilities.checkpoint.reason ?? "Busy."
            return nil
        }
        error = nil
        snapshotBusy = true
        defer { snapshotBusy = false }
        let bundle = self.bundle
        do {
            let meta: MachineCheckpoint
            if isLive {
                meta = try await checkpointLive(name: name, kind: kind)
            } else {
                meta = try await Task.detached {
                    try MachineSession.checkpointOffline(bundle, name: name)
                }.value
            }
            refreshBundleFacts()
            return meta
        } catch {
            self.error = VeloxError.describe(error)
            refreshBundleFacts()
            return nil
        }
    }

    /// A checkpoint of a VM that isn't running here. Holds the run lock throughout, so nothing
    /// can boot the bundle mid-clone. A suspended VM's state is cloned with its disks (`.live`);
    /// a saved state that no longer fits is discarded by `resumePlan` and the checkpoint is a
    /// powered-off one.
    nonisolated private static func checkpointOffline(_ bundle: MachineBundle,
                                                      name: String) throws -> MachineCheckpoint {
        let spec = try bundle.loadSpec()
        let lock = try bundle.acquireRunLock(name: spec.name)
        defer { lock.release() }
        var savedState: URL?
        if bundle.hasSavedState {
            switch MachineSnapshots.resumePlan(bundle, spec: spec) {
            case .restore(let url): savedState = url
            // Still there: a powered-off checkpoint would revert to disks it doesn't fit.
            case .discardFailed(let reason): throw VeloxError.machine(reason)
            case .coldBoot, .discarded: break
            }
        }
        let pending = try MachineSnapshots.prepare(in: bundle, name: name,
                                                   kind: savedState == nil ? .poweredOff : .live,
                                                   holding: lock)
        do {
            if let savedState {
                // A clone, never a move: the suspended state stays for the next Start.
                try Storage.cloneDataDisk(from: savedState, to: pending.stateURL,
                                          requireClone: true, flush: .after)
            }
            try pending.captureDisks()
            copyThumbnail(from: bundle.thumbnailURL, to: pending.thumbnailURL)
            return try pending.commit()
        } catch {
            pending.abandon()
            throw error
        }
    }

    /// The running half of `takeCheckpoint`. The VZ half — save slot, detach/save or pause,
    /// clone, resume, re-attach — runs off main (`MachineSteps.checkpointLive`); main only
    /// shows "Saving…", adopts the media it left and commits. On `.live` the VM's USB media is
    /// carried across the save exactly as Suspend carries it (`MachineSteps.detach`/`reattach`).
    private func checkpointLive(name: String, kind: CheckpointKind) async throws -> MachineCheckpoint {
        guard let runLock else { throw VeloxError.machine("Not running.") }
        if kind == .live, !roomForSavedState {   // cached off main, like `suspend`
            throw VeloxError.machine("Not enough disk space.")
        }
        let bundle = self.bundle
        // The frame the checkpoint shows: taken before the pause (the chain below starts on
        // another queue, after this), copied in after the commit once its PNG has landed
        // (`thumbnailSaved`).
        let thumbnailRevision = MachineThumbnailer.shared.revision(id)
        MachineThumbnailer.shared.capture(id)
        checkpointing = true
        state = .saving
        defer {
            checkpointing = false
            if link.isLive { apply(link.state) }
        }
        let result = await MachineSteps.checkpointLive(link, bundle: bundle, name: name, kind: kind,
                                                       lock: HeldRunLock(lock: runLock), machineID: id)
        // The link holds the media's current ids (re-attached ones are new). Not while a save
        // that started since holds the VM: `foreignSaveEnded` adopts them when it ends.
        if link.isLive, !link.isSuspending { adoptMedia(link.media) }
        let pending = try result.get()
        // The capture writes off main; a disk-only checkpoint can commit before it lands.
        // Waited for after the resume, so it never lengthens the pause.
        await thumbnailSaved(after: thumbnailRevision)
        let thumbnail = bundle.thumbnailURL
        return try await Task.detached {
            do {
                let meta = try pending.commit()
                MachineSession.copyThumbnail(from: thumbnail,
                                             to: bundle.checkpointLayout(id: meta.id).thumbnailURL)
                return meta
            } catch {
                pending.abandon()
                throw error
            }
        }.value
    }

    /// Revert to checkpoint `checkpointID`. A running VM is stopped first (the confirm said
    /// so: `capabilities.revert.confirm`); `checkpointFirst` takes a checkpoint of the current
    /// state before anything is lost. Then: `.live` → restore its state and resume (cold boot
    /// with a notice when it no longer fits or fails late, S2b); `.diskOnly` → cold boot (the
    /// guest replays its journal, S3); `.poweredOff` → the VM stays off.
    func revert(to checkpointID: String, checkpointFirst: Bool = false) async {
        // `startsOpen`: a `.live`/`.diskOnly` revert ends in `start(...)`, which a closed start
        // gate (quit, update) refuses — checked here so nothing is stopped for a boot that
        // can't happen.
        guard capabilities.revert.isAllowed, !snapshotBusy, !inStartSequence,
              MachineController.startsOpen else {
            error = capabilities.revert.reason ?? "Busy."; return
        }
        guard let target = checkpoints.first(where: { $0.id == checkpointID }) else {
            error = "Checkpoint not found."; return
        }
        error = nil; notice = nil
        if checkpointFirst {
            guard await takeCheckpoint() != nil else { return }
            // The checkpoint's pause can outlast a quit/update closing the gate, or a Suspend
            // can start from its resume: don't power off under either. The checkpoint stays.
            guard MachineController.startsOpen, !link.isSuspending, !suspending,
                  !snapshotBusy, !inStartSequence else {
                error = "Busy."; return
            }
        }
        snapshotBusy = true
        defer { snapshotBusy = false }

        if isLive {
            // S2b: VZ reads aux storage when a machine is created — the old one must be gone
            // (`forceStop` releases it) before the files under it are replaced.
            generation &+= 1
            shutdownOverdue = false
            await MachineSteps.forceStop(link.manager)
            _ = await MachineSteps.waitStopped(link, timeout: 10)
            reconcileEnded()
            guard !link.isLive, runLock == nil else { error = "Couldn't stop the VM."; return }
        }

        switch target.kind {
        case .poweredOff:
            let bundle = self.bundle
            // Busy for the swap; leaving it re-reads the thumbnail the swap replaced (the
            // window reloads on a state change).
            state = .restoring
            do {
                let outcome = try await Task.detached {
                    let outcome = try MachineSnapshots.revert(in: bundle, to: checkpointID)
                    MachineSession.adoptCheckpointThumbnail(bundle, id: checkpointID)
                    return outcome
                }.value
                spec = outcome.spec
            } catch {
                self.error = VeloxError.describe(error)
            }
            let saved = await Task.detached { bundle.hasSavedState }.value
            hasSavedState = saved
            state = saved ? .suspended : .stopped
            refreshBundleFacts()
        case .live, .diskOnly:
            await start(recovery: false, provisioning: nil, revertTo: target)
        }
    }

    func renameCheckpoint(_ checkpointID: String, to name: String) async {
        guard !snapshotBusy else { error = "Busy."; return }
        snapshotBusy = true
        defer { snapshotBusy = false }
        let bundle = self.bundle
        do {
            _ = try await Task.detached {
                try MachineSnapshots.rename(checkpointID, to: name, in: bundle)
            }.value
            error = nil
        } catch {
            self.error = VeloxError.describe(error)
        }
        refreshBundleFacts()
    }

    /// Delete one checkpoint (allowed while the VM runs: a checkpoint shares no open file).
    func deleteCheckpoint(_ checkpointID: String) async {
        guard !snapshotBusy else { error = "Busy."; return }
        snapshotBusy = true
        defer { snapshotBusy = false }
        let bundle = self.bundle
        do {
            try await Task.detached { try MachineSnapshots.delete(checkpointID, in: bundle) }.value
            error = nil
        } catch {
            self.error = VeloxError.describe(error)
        }
        refreshBundleFacts()
    }

    /// Wait until the thumbnailer saved a frame newer than `revision` — its revision bump is
    /// the event — or `timeout` (no bound view, or the surface lookup failed: the last PNG
    /// stays, as everywhere else).
    private func thumbnailSaved(after revision: Int, timeout: TimeInterval = 1) async {
        let thumbnails = MachineThumbnailer.shared, id = self.id
        guard thumbnails.revision(id) == revision else { return }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let wait = ThumbnailWait(id: id, revision: revision, done: done)
            wait.arm()
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
                MainActor.assumeIsolated { wait.finish() }
            }
        }
    }

    /// Thumbnails are a cache (`MachineScreen`): a plain copy, no flush.
    nonisolated private static func copyThumbnail(from source: URL, to target: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: source.path) else { return }
        try? fm.removeItem(at: target)
        try? fm.copyItem(at: source, to: target)
    }

    /// After a revert the stopped overlay shows the checkpoint's screen, not the lost one.
    nonisolated private static func adoptCheckpointThumbnail(_ bundle: MachineBundle, id: String) {
        let source = bundle.checkpointLayout(id: id).thumbnailURL
        if FileManager.default.fileExists(atPath: source.path) {
            copyThumbnail(from: source, to: bundle.thumbnailURL)
        } else {
            try? FileManager.default.removeItem(at: bundle.thumbnailURL)
        }
    }

    // MARK: - Media

    /// Hot-plug an ISO or disk image as USB mass storage (read-only). Running only, and never
    /// beside a boot or a save: the link's hot-plug slot (`beginHotPlug`) keeps a Suspend,
    /// live checkpoint or Start from beginning until the attach is recorded on the link —
    /// an untracked attached ISO would never be detached before a save. The slot is released
    /// on the VM queue with that record (`MachineSteps.insertMedia`), never here on main.
    func insertMedia(_ url: URL) async {
        // `.running` can show while a boot still re-attaches media and before main adopts its
        // outcome (which replaces `media`): wait out the whole start sequence too.
        let gate = capabilities.shutDown
        guard gate.isAllowed, !inStartSequence else { error = gate.reason ?? "Busy."; return }
        guard link.beginHotPlug() else { error = "Busy."; return }
        let gen = generation
        do {
            let id = try await MachineSteps.insertMedia(link, url: url)
            // A stop or Force Stop meanwhile: the medium went with that boot. A save that
            // started since holds the record (`foreignSaveEnded` adopts it when it ends).
            guard gen == generation, link.isLive, !link.isSuspending,
                  link.media.contains(where: { $0.id == id }) else { return }
            adoptMedia(link.media)
        } catch {
            self.error = VeloxError.describe(error)
        }
    }

    /// Unplug one medium. Ejecting the install ISO also stops it being attached on later
    /// boots (S10: an ISO on the XHCI controller is the one kind that can be ejected live).
    /// Holds the hot-plug slot like `insertMedia`: a save detaching the same medium beside it
    /// would fail on an id this has already removed. The slot is released off main, only once
    /// the spec write and the boot's spec on the link have landed (`MachineSteps.ejectMedia`):
    /// a Suspend in between would fingerprint the boot's spec with `installMedia.attached`
    /// still true, and the next Start would discard that saved state as stale.
    func eject(_ item: Media) async {
        guard link.beginHotPlug() else { error = "Busy."; return }
        let install = item.isBoot ? spec.installMedia.flatMap { $0.attached ? $0.path : nil } : nil
        do {
            let written = try await MachineSteps.ejectMedia(link, id: item.id, bundle: bundle,
                                                            ejectingInstall: install)
            if let written { spec = written }
        } catch {
            self.error = VeloxError.describe(error)
        }
        // The link is the record (a failed spec write still unplugged it, and a concurrent
        // insert is on it too). Not while a save holds it: `foreignSaveEnded` adopts then.
        if link.isLive, !link.isSuspending { adoptMedia(link.media) }
    }

    // MARK: - Screen

    /// The view binding for this boot (S1: one adaptor per machine, reused on every window
    /// reopen; a new start needs a new one). Nil while off.
    func viewAdaptor() async -> VZVirtualMachineViewAdaptor? {
        guard link.isLive, !installing else { return nil }
        if let adaptor, adaptor.generation == bootGeneration { return adaptor.value }
        let gen = bootGeneration
        guard let value = await link.manager.makeViewAdaptor() else { return nil }
        guard gen == bootGeneration, link.isLive else { return nil }
        adaptor = (gen, value)
        return value
    }

    // MARK: - macOS install

    /// Install macOS into this (never-booted) bundle, then boot it, skipping Setup Assistant
    /// when `provisioning` is given. The password lives only in `provisioning`, for the one
    /// `start` it is handed to — never stored (§14), so a retry (`provisioning: nil`, after a
    /// failed or cancelled install) boots into Setup Assistant.
    func install(from source: MacSource, provisioning: MacInstaller.Provisioning?) {
        guard spec.guest == .macOS, capabilities.install.isAllowed, installTask == nil,
              MachineController.startsOpen else { return }
        installTask = Task { [weak self] in
            await self?.runInstall(source, provisioning: provisioning)
            self?.installTask = nil
        }
    }

    func cancelInstall() {
        installTask?.cancel()
        link.manager.cancelInstall()
    }

    private func runInstall(_ source: MacSource, provisioning: MacInstaller.Provisioning?) async {
        generation &+= 1
        error = nil
        installing = true
        installStarted = Date()
        installPhase = .preparing
        state = .installing
        let installed = await performInstall(source)
        // The run lock goes only once the VM is confirmed down (`failStart`'s rule, §11): a
        // failed or cancelled install can leave the machine up, and VMManager parks its stop
        // until it is. Still up: keep the lock and the session live; the state observer's
        // `vmEnded` releases both once it stops.
        if link.isLive {
            await MachineSteps.forceStop(link.manager)
            if await !MachineSteps.waitStopped(link, timeout: Self.failedStartStopWait) {
                Log.warn("VM \(id): install ended with the VM still running — keeping it")
                installing = false
                installPhase = nil
                installStarted = nil
                controller?.sessionDidStart(self)   // counted as running until `vmEnded`
                apply(link.state)                   // a stop that landed meanwhile ends it now
                return
            }
        }
        installing = false
        installPhase = nil
        installStarted = nil
        runLock?.release(); runLock = nil
        state = hasSavedState ? .suspended : .stopped   // cached; the refresh re-reads it
        refreshBundleFacts()
        // Installed (`installCompletedAt` is on disk): boot it.
        guard installed else { return }
        Task { [weak self] in await self?.start(provisioning: provisioning) }
    }

    /// The install proper, holding the run lock (`runLock`) from its acquisition on. True once
    /// macOS is installed; false with `error` set. `runInstall` does the cleanup.
    private func performInstall(_ source: MacSource) async -> Bool {
        let bundle = self.bundle
        let manager = link.manager
        do {
            let name = spec.name
            runLock = try await Task.detached {   // open + flock off main, like `start`
                HeldRunLock(lock: try bundle.acquireRunLock(name: name))
            }.value.lock
            let image: MacInstaller.RestoreImage
            switch source {
            case .latest: image = try await MacInstaller.fetchLatestSupported()
            case .ipsw(let url): image = try await MacInstaller.load(ipsw: url)
            }
            try Task.checkCancellation()
            if !image.url.isFileURL { installPhase = .downloading(nil) }
            let ipsw = try await MacInstaller.cachedRestoreImage(
                image, progress: Self.progressHop(self) { $0.installPhase = .downloading($1) })
            try Task.checkCancellation()
            guard let held = runLock else { throw VeloxError.machine("Not running.") }
            nonisolated(unsafe) let lock = held
            let prepared = try await Task.detached {
                try MacInstaller.prepare(bundle: bundle, image: image, holding: lock)
            }.value
            spec = prepared
            installPhase = .preparing
            let hop = Self.progressHop(self) { session, p in
                guard let p, p > 0 else { return }
                session.installPhase = .installing(p)
            }
            spec = try await MacInstaller.install(spec: prepared, bundle: bundle,
                                                  restoreImageAt: ipsw, manager: manager,
                                                  progress: { hop($0) })
        } catch {
            self.error = Task.isCancelled ? "Install cancelled." : VeloxError.describe(error)
            return false
        }
        return true
    }

    /// A Sendable progress callback that lands on main. Formed nonisolated (S7).
    nonisolated private static func progressHop(
        _ session: MachineSession,
        _ apply: @escaping @MainActor @Sendable (MachineSession, Double?) -> Void
    ) -> @Sendable (Double?) -> Void {
        { [weak session] value in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let session, session.installing else { return }
                    apply(session, value)
                }
            }
        }
    }

    // MARK: - Lease

    /// The lease file changed (`MachineController`'s one watcher).
    func leasesChanged(_ leases: [DHCPLease]) {
        guard isLive, spec.network.mode == .nat,
              let mac = DHCPLeases.parseMAC(spec.network.macAddress) else { return }
        let status = DHCPLeases.status(for: mac, in: leases, baseline: leaseBaseline)
        if status != lease { lease = status }
    }

    // MARK: - VZ events (main)

    private func apply(_ vz: VZVirtualMachine.State) {
        guard !installing else { return }
        switch vz {
        case .starting: if !inStartSequence || state != .restoring { state = .starting }
        // A save holds the VM in any phase (its media detach runs with the guest still
        // running): "Saving…", so pause and shut down stay disabled. One this session didn't
        // start (a quit's or update's settle) is watched to its end: a failed one resumes the
        // guest, and no later VZ event would clear the "Saving…" kept for it.
        case .running, .resuming, .paused, .pausing:
            if saveHeld {
                state = .saving
                if !suspending && !checkpointing { watchForeignSave() }
            } else if inStartSequence, vz != .running, state == .restoring || state == .starting {
                // The boot's own pause/resume (a restore lands paused; discard, media and
                // resume follow): keep "Restoring…"/"Starting…", never a Paused that turns
                // Resume on mid-boot. The start's closing `apply(link.state)` settles it.
            } else {
                state = (vz == .running || vz == .resuming) ? .running : .paused
            }
        case .stopping: state = .stopping
        case .saving: state = .saving
        case .restoring: state = .restoring
        case .stopped, .error:
            // During a start the boot owns failure (a failed restore drops its machine before
            // the cold boot); afterwards a stop is the end of this run.
            if !inStartSequence, runLock != nil, !link.isLive { vmEnded() }
        @unknown default: break
        }
    }

    /// A save this session didn't start holds the VM: re-apply the VM's state when it ends.
    private func watchForeignSave() {
        guard !watchingForeignSave else { return }
        watchingForeignSave = true
        Self.whenSaveEnds(link, session: self)
    }

    /// Formed nonisolated: the waiter runs on whatever queue ends the save (S7).
    nonisolated private static func whenSaveEnds(_ link: MachineLink, session: MachineSession) {
        link.whenNotSuspending { [weak session] _, _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { session?.foreignSaveEnded() }
            }
        }
    }

    private func foreignSaveEnded() {
        watchingForeignSave = false
        // The save re-attached (new ids) or detached media on the link: it is the record.
        if link.isLive, !link.isSuspending { adoptMedia(link.media) }
        apply(link.state)
    }

    private func guestFailed(_ message: String) {
        error = message
    }

    /// The running guest lost its network attachment: shown on the row (`error`) and in the
    /// window's status until the next boot.
    private func networkFailed(generation gen: Int) {
        guard gen == generation, isLive else { return }
        networkFailure = MachineNetworkPlanner.disconnectedStatus
        error = MachineNetworkPlanner.disconnectedStatus
    }

    /// Release this run now if the VM queue already saw it end, instead of waiting for the
    /// main-queue state hop (the updater relaunches right after its settle).
    func reconcileEnded() {
        if !inStartSequence, runLock != nil, !link.isLive { vmEnded() }
    }

    /// The VM is gone: give everything this run held back.
    private func vmEnded() {
        guard runLock != nil else { return }
        // Read before they are cleared: this run's length and where its console began.
        let ranFor = startedAt.map { Date().timeIntervalSince($0) }
        let consoleOffset = runConsoleOffset
        consoleTail?.stop(); consoleTail = nil
        // Unconditionally: `spec` can predate the boot's (a Force Stop during it never adopts
        // `outcome.spec`), and the release is idempotent — a no-op for a non-user.
        MachineNetworkHost.shared.release(machineID: id)
        runLock?.release(); runLock = nil
        adaptor = nil
        startedAt = nil
        lease = .none
        reservedIP = nil
        leaseBaseline = nil
        bootMediaID = nil
        media = []
        processKey = nil
        shutdownOverdue = false
        suspending = false
        checkpointing = false
        saveRestoreBlocker = MachineLink.unknownBlocker
        link.saveRestoreBlocker = MachineLink.unknownBlocker
        // A Suspend that ended this run published a state; otherwise the cached read stands
        // (the refresh below re-reads the bundle off main).
        if link.savedThisRun { hasSavedState = true }
        state = hasSavedState ? .suspended : .stopped
        runConsoleOffset = nil
        noteSecureBootBlock(ranFor: ranFor, consoleOffset: consoleOffset)
        refreshBundleFacts()
        controller?.sessionDidStop(self)
        if restartPending {
            restartPending = false
            Task { await start() }
        }
    }

    /// A Linux run with Secure Boot on that ended within seconds having printed nothing was
    /// most likely refused by the firmware (an unsigned loader, plan change 28, S10): say so
    /// rather than leave a VM that silently stopped. The console size is read off main.
    private func noteSecureBootBlock(ranFor: TimeInterval?, consoleOffset: off_t?) {
        guard spec.guest == .linux, spec.secureBoot, let ranFor, let consoleOffset,
              ranFor < VMManager.secureBootBlockWindow else { return }
        let gen = generation, url = bundle.consoleLogURL
        Task {
            let size: off_t? = await Task.detached {
                var st = stat()
                return stat(url.path, &st) == 0 ? st.st_size : nil
            }.value
            // A start since (Restart, or the user's) owns `notice` now.
            guard gen == generation, !isLive,
                  VMManager.secureBootLikelyBlocked(linux: true, secureBoot: true, ranFor: ranFor,
                                                    consoleOffset: consoleOffset,
                                                    consoleSize: size ?? 0) else { return }
            notice = "Secure Boot may have blocked boot."
        }
    }

    // MARK: - Quit

    /// What the quit path needs, captured on main in `applicationShouldTerminate`. Reads no
    /// volume: free space is the one cached at boot or the last facts refresh (a Suspend that
    /// then finds no room fails into the Shut Down → ask fallback, never a silent stop).
    var quitMachine: QuitPlan.Machine {
        QuitPlan.Machine(id: id, guest: guest, memoryBytes: spec.memoryBytes,
                         canSuspend: !installing && quitSuspendBlocker == nil && roomForSavedState)
    }

    var isInstalling: Bool { installing }
}


/// One `thumbnailSaved` wait: observes the machine's thumbnail revision, resumes once.
@MainActor
private final class ThumbnailWait {
    private let id: String
    private let revision: Int
    private var done: CheckedContinuation<Void, Never>?

    init(id: String, revision: Int, done: CheckedContinuation<Void, Never>) {
        self.id = id
        self.revision = revision
        self.done = done
    }

    func arm() {
        guard done != nil else { return }
        let thumbnails = MachineThumbnailer.shared, id = self.id
        withObservationTracking {
            _ = thumbnails.revision(id)
        } onChange: { [self] in
            // `onChange` fires before the write lands: look on the next main turn.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if thumbnails.revision(id) != self.revision { self.finish() } else { self.arm() }
                }
            }
        }
    }

    func finish() {
        done?.resume()
        done = nil
    }
}
