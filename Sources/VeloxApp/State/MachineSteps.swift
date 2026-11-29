import Foundation
@preconcurrency import Virtualization
import VeloxCore

// MARK: - Shared lifecycle steps (GUI and quit path alike, §10)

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

    /// A start that failed (or was abandoned) after it had already consumed the suspended
    /// state — a confirmed Start Fresh's discard, a mismatched state `resumePlan` removed, or a
    /// restore that used it up: the bundle holds no saved state any more. Wraps the failure.
    struct SavedStateConsumed: Error {
        let underlying: Error
    }

    /// The bundle at a listed VM's path describes another VM (replaced by hand).
    static let otherVMRefusal = "That bundle is a different VM."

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
    /// `done(nil)` on success; on failure the VM is left as it was (resumed if the save had
    /// paused it, its media re-attached on the link with new ids) and `done` carries the reason.
    ///
    /// The link is the record of media and spec (`MachineLink.media`/`.spec`); `spec` is a fallback.
    static func suspend(_ link: MachineLink, bundle: MachineBundle, spec callerSpec: MachineSpec,
                        _ done: @escaping @Sendable (String?) -> Void) {
        let (refused, media, booted) = link.beginSuspend()
        if let refused { done(refused); return }
        let spec = booted ?? callerSpec
        // The whole save → flush → publish → power-off chain: a quit may not exit inside it.
        savesInFlight.withLock { $0 += 1 }
        let done: @Sendable (String?) -> Void = { failure in
            link.endSuspend(saved: failure == nil)
            savesInFlight.withLock { $0 -= 1 }
            done(failure)
        }
        let manager = link.manager
        let staging = bundle.savedStateStagingURL
        try? FileManager.default.removeItem(at: staging)
        do { try recordMedia(media, in: bundle) } catch {
            done(VeloxError.describe(error)); return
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
                    link.media = media.filter { m in !detached.contains(m) } + back
                    done(message)
                }
            }
            if wasPaused { giveBack() } else { manager.resume { _ in giveBack() } }
        }
        detach(manager, media) { detached, error in
            if let error { fail(VeloxError.describe(error), detached); return }
            manager.save(to: staging, refusing: "suspend") { result in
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
                    manager.forceStopOnQueue { done(nil) }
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
        try recordMedia(media, at: bundle.hotPluggedMediaURL)
    }

    /// The one `Media.json` writer: the bundle's (Suspend) or a live checkpoint's
    /// (`PendingCheckpoint.mediaURL`).
    static func recordMedia(_ media: [HeldMedia], at url: URL) throws {
        guard !media.isEmpty else { try? FileManager.default.removeItem(at: url); return }
        try JSONEncoder().encode(media).write(to: url, options: .atomic)
    }

    /// Read `Media.json`. It belongs to exactly one saved state: the boot deletes it once it
    /// commits to consuming that state (restored or cold-booted), never on a start that gave up.
    static func readRecordedMedia(_ bundle: MachineBundle) -> [HeldMedia] {
        readRecordedMedia(at: bundle.hotPluggedMediaURL)
    }

    /// A checkpoint's record (`RevertOutcome.restoreMediaURL`) is reusable: read, never deleted.
    static func readRecordedMedia(at url: URL) -> [HeldMedia] {
        guard let data = try? Data(contentsOf: url) else { return [] }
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

    /// How long a caller waits for a stopping VM to be confirmed down (failed start, revert,
    /// quit) before giving up on it.
    static let stopConfirmWait: TimeInterval = 15

    /// Pull the plug and wait for it, at most `forceStopWait`: a power-off that fails leaves
    /// the stop parked in `VMManager` (never reported as stopped), and a boot or a Force Stop
    /// awaiting it must not hang. Returning proves nothing — callers that need the VM down
    /// check `link.isLive` (`waitStopped`), as `failStart` does.
    static func forceStop(_ manager: VMManager) async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let once = OnceResume(c)
            manager.forceStop { once.fire(()) }
            DispatchQueue.global().asyncAfter(deadline: .now() + forceStopWait) { once.fire(()) }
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

    static func suspend(_ link: MachineLink, bundle: MachineBundle,
                        spec: MachineSpec) async -> String? {
        await withCheckedContinuation { (c: CheckedContinuation<String?, Never>) in
            suspend(link, bundle: bundle, spec: spec) { c.resume(returning: $0) }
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
    /// An id this machine doesn't have (an earlier boot's) unplugs nothing, so the spec is left
    /// alone — a boot ISO still attached must not be recorded as ejected — and the stale record
    /// is dropped from the link.
    static func ejectMedia(_ link: MachineLink, id: UUID, bundle: MachineBundle,
                           ejectingInstall path: String?) async throws -> MachineSpec? {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<MachineSpec?, Error>) in
            link.manager.detachUSB(reporting: id) { result in
                let found: Bool
                switch result {
                case .failure(let error):
                    link.endHotPlug()
                    c.resume(throwing: error); return
                case .success(let detached): found = detached
                }
                guard found else {
                    link.endHotPlug(adding: nil, removing: id, ejectingInstall: nil)
                    c.resume(throwing: VeloxError.machine("Already ejected.")); return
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
    static func checkpointLive(_ link: MachineLink, bundle: MachineBundle, name: String,
                               kind: CheckpointKind, lock: HeldRunLock, machineID: String,
                               _ done: @escaping @Sendable (Result<MachineSnapshots.PendingCheckpoint, Error>) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let (refused, media, _) = link.beginSuspend(carriesState: kind == .live)
            if let refused { done(.failure(VeloxError.machine(refused))); return }
            savesInFlight.withLock { $0 += 1 }
            let wasPaused = link.state == .paused
            // The VM is as it was: a waiting quit may act on it now (`saved: false` — live).
            let release: @Sendable (Result<MachineSnapshots.PendingCheckpoint, Error>) -> Void = { result in
                link.endSuspend(saved: false)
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
                // The checkpoint's state carries no USB media (S2): record what the save
                // detaches in its folder, so every resume from it plugs the media back in.
                do { try recordMedia(media, at: pending.mediaURL) } catch {
                    giveBack([], error); return
                }
                detach(manager, media) { gone, error in
                    if !gone.isEmpty { link.media = media.filter { !gone.contains($0) } }
                    if let error { paused(gone, error); return }
                    manager.save(to: pending.stateURL, refusing: "take a checkpoint") { result in   // leaves it paused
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

    static func checkpointLive(_ link: MachineLink, bundle: MachineBundle, name: String,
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
        let restored: Bool
        /// The USB media this boot attached, as recorded on the link: re-attached after a
        /// resume (new ids), or the boot ISO of a cold boot (`HeldMedia`).
        let media: [HeldMedia]
        let notice: String?
        /// vmnet reservation (S9: reserved IPs come from the config, not the lease file).
        let reservedIP: String?
        /// The lease expiry recorded before a cold boot (`DHCPLeases.status`). After a resume,
        /// the resume time: the guest still holds the lease it was saved with, live only while
        /// unexpired (a long suspend lets bootpd hand that IP to another VM).
        let leaseBaseline: Double?
        /// `console.log` size before boot: where this run's console output starts.
        let consoleOffset: off_t
    }

    /// `console.log` is appended on every boot; keep it bounded.
    static let consoleLogLimit: off_t = 4 << 20

    /// Why a recovery or provisioning boot over a suspended state was refused (§13: short).
    static let suspendedRefusal = "Suspended. Start Fresh first."

    /// Restore a matching saved state, or cold-boot. Off the main actor (Secure Boot
    /// enrollment alone takes ~0.8 s, S10); the configuration never leaves this task. What a
    /// quit decides from (the save/restore blocker, the attached media) is published on `link`
    /// before the `proceed()` check that lets the boot go on.
    ///
    /// - Parameter checkpointState: a reverted live checkpoint's `State.vzvmsave` to restore
    ///   instead of `Suspended.vzvmsave`. Never deleted here; a failed restore cold-boots.
    /// - Parameter checkpointMedia: that checkpoint's `Media.json` (`restoreMediaURL`): the
    ///   media its save detached, re-attached after the resume. Read, never deleted.
    /// - Parameter proceed: false once the start was overtaken (start gate closed, or a Force
    ///   Stop). Checked before anything is consumed and once more after the machine came up.
    /// - Parameter fresh: the user confirmed Start Fresh: cold boot, discarding a saved state.
    /// - Parameter discardingSavedState: the user confirmed that this recovery or provisioning
    ///   boot discards a suspended state; without it (or `fresh`) such a boot is refused.
    /// - Parameter machineID: the VM this start is for. A bundle at its path that describes
    ///   another VM is refused before anything is read or written in it.
    /// - Throws: `StartAbandoned` when overtaken; `ResumeFailedStateKept` when restoring
    ///   `Suspended.vzvmsave` failed (it is kept); or a saved state that had to go but couldn't.
    ///   Any of these is wrapped in `SavedStateConsumed` once the suspended state is gone.
    static func boot(_ link: MachineLink, machineID: String, bundle: MachineBundle, recovery: Bool,
                     provisioning: MacInstaller.Provisioning?, checkpointState: URL? = nil,
                     checkpointMedia: URL? = nil,
                     notice initialNotice: String? = nil, fresh: Bool = false,
                     discardingSavedState: Bool = false,
                     proceed: @escaping @Sendable () -> Bool) async throws -> BootOutcome {
        guard proceed() else { throw StartAbandoned() }
        var spec = try bundle.loadSpec()
        // Never boot (or stamp `firstBootedAt` into) another VM's bundle under this VM's id.
        guard spec.id == machineID else { throw VeloxError.machine(otherVMRefusal) }
        // What earlier runs left on the disks decides a first boot before the hardware is built
        // (`bootISO`): an installed VM whose last run ended unseen (quit, crash) is one.
        // Persisted with `lastBooted` below, once this boot has started.
        if MachineSnapshots.provesFirstBoot(spec, started: false,
                                            diskHoldsData: MachineSnapshots.diskHoldsData(bundle, spec: spec)) {
            spec.firstBootedAt = Date()
        }
        let plan = checkpointState.map { MachineSnapshots.ResumePlan.restore($0) }
            ?? MachineSnapshots.resumePlan(bundle, spec: spec)
        // Whether the suspended state is gone by now (a mismatch was just discarded).
        var consumed = checkpointState == nil && plan == .discarded
        // A state that didn't fit but couldn't be removed: never cold-boot past it (a later
        // Start would restore it onto moved-on disks).
        if case .discardFailed(let reason) = plan { throw VeloxError.machine(reason) }
        // A cold boot over a saved state discards it: only with the user's consent.
        if case .restore = plan, checkpointState == nil, recovery || provisioning != nil,
           !fresh, !discardingSavedState {
            throw VeloxError.machine(suspendedRefusal)
        }
        var notice: String? = plan == .discarded ? "Saved state didn't match. Started fresh." : initialNotice
        // Media a Suspend detached belongs to that saved state only (read + deleted here); a
        // checkpoint's belongs to its state, which is reusable (read, kept).
        let recorded = checkpointState == nil ? readRecordedMedia(bundle)
            : checkpointMedia.map(readRecordedMedia(at:)) ?? []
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
            var media: [HeldMedia] = []
            if case .restore(let url) = plan, !recovery, provisioning == nil, !fresh {
                (restored, media, notice) = try await resumeSaved(
                    link, from: url, spec: spec, bundle: bundle, acquired: acquired,
                    fromCheckpoint: checkpointState != nil, recorded: recorded, notice: notice,
                    proceed: proceed)
                // Returned: restored and removed, or removed for the cold-boot fallback.
                if checkpointState == nil { consumed = true }
            } else if case .restore = plan {
                guard proceed() else { throw StartAbandoned() }
                // Recovery, provisioning or a confirmed Start Fresh needs a cold boot; the saved
                // state can't follow it (consent checked above). Fail rather than boot past a
                // state that would survive it.
                try MachineSnapshots.discardSavedState(bundle)
                if checkpointState == nil { consumed = true }
            }
            if !restored {
                guard proceed() else { throw StartAbandoned() }
                media = []; link.media = []   // a resume that failed late may have re-attached some
                dropMediaRecord(bundle)   // a cold boot: whatever state it described is gone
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
                let bootMedia = (config.usbControllers.first?.usbDevices.first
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
            // A resumed state proves an earlier run; a cold start proves one only for macOS
            // (`provesFirstBoot`). A Linux run that never leaves the firmware stamps nothing:
            // its ISO stays required. Its end re-checks the disks (`recordFirstBootIfProven`).
            if restored || MachineSnapshots.provesFirstBoot(spec, started: true, diskHoldsData: false) {
                if spec.firstBootedAt == nil { spec.firstBootedAt = now }
            }
            spec.lastBooted = now
            // Only this writer's fields: the VM is live now (§14). Never clears a stamp.
            let firstBooted = spec.firstBootedAt
            _ = try? bundle.updateSpec { $0.firstBootedAt = $0.firstBootedAt ?? firstBooted; $0.lastBooted = now }
            return BootOutcome(spec: spec,
                               saveRestoreBlocker: link.saveRestoreBlocker,
                               restored: restored, media: media,
                               notice: notice,
                               // A resumed guest keeps the lease it held when saved: that
                               // entry is this run's only while it has not expired.
                               reservedIP: acquired?.reservedIP,
                               leaseBaseline: restored ? Date().timeIntervalSince1970 : baseline,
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
            throw consumed ? SavedStateConsumed(underlying: error) : error
        }
    }

    /// The `.restore` half of `boot`: restore `url` (a 12 is retried once), consume a
    /// `Suspended.vzvmsave` once restored, resume and re-attach `recorded`. A resume that fails
    /// after the state was consumed falls back to a cold boot (`restored` false, with a notice).
    private static func resumeSaved(_ link: MachineLink, from url: URL, spec: MachineSpec,
                                    bundle: MachineBundle, acquired: MachineNetworkHost.Acquired?,
                                    fromCheckpoint: Bool, recorded: [HeldMedia], notice: String?,
                                    proceed: @Sendable () -> Bool) async throws
        -> (restored: Bool, media: [HeldMedia], notice: String?) {
        let manager = link.manager
        var notice = notice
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
           !restoreFailureColdBoots(restoreError, fromCheckpoint: fromCheckpoint) {
            // The fingerprint matched (`resumePlan`), so the file is not known to be bad:
            // keep it for the next Start — or the user's Start Fresh — and fail this
            // one (the outer catch releases the network).
            Log.warn("VM \(spec.id): restore failed (\(VeloxError.describe(restoreError))) — saved state kept")
            await forceStop(manager)
            guard proceed() else { throw StartAbandoned() }
            throw fromCheckpoint ? restoreError : ResumeFailedStateKept(underlying: restoreError)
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
            dropMediaRecord(bundle)
            try await resume(manager)
            // S2: hot-plugged media is never in the restore config; plug it back in.
            let media = await reattach(manager, recorded)
            link.media = media
            // The guest's clock stood still while saved; Linux catches up on its own
            // NTP schedule (macOS guests re-sync at once, S2b).
            if spec.guest == .linux, notice == nil { notice = "Guest clock may lag." }
            return (true, media, notice)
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
        return (false, [], notice)
    }

    /// Media a Suspend detached belongs to that saved state only: gone once it is consumed.
    private static func dropMediaRecord(_ bundle: MachineBundle) {
        try? FileManager.default.removeItem(at: bundle.hotPluggedMediaURL)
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
        if case .vmNotRunning? = error as? VeloxError { return "Not running." }
        if let velox = error as? VeloxError { return velox.description }
        return MacInstaller.message(for: error)
    }

    /// The GUI's short form of `describe`: a manifest error's headline (its long form goes to
    /// the log), everything else as `describe` says it.
    static func brief(_ error: Error) -> String {
        guard let velox = error as? VeloxError, let headline = velox.headline else { return describe(error) }
        Log.warn(velox.description)
        return headline
    }
}
