import Foundation
import Observation
@preconcurrency import Virtualization
import VeloxCore

// MARK: - Session

/// The run lock handed back from the detached task that takes it off main. `InstanceLock`
/// isn't Sendable; it is created there and only ever used again on main.
struct HeldRunLock: @unchecked Sendable {
    let lock: InstanceLock
}

/// One Velox VM in this process: its lifecycle, the bundle's run lock while it runs, its IP,
/// its console, and the screen adaptor a window binds.
///
/// - **Private queue.** The VM lives on its own `VMManager(label: "dev.velox.vm.<id>")` queue,
///   never the main queue. Every VZ step goes through `MachineSteps`. The measurements behind
///   these rules are in `docs/spikes/`.
/// - **Run lock** (`run.lock`): held from start to the confirmed stop — §11, never mutate an
///   open disk. Another process holding it makes the row read-only ("In use by another app").
/// - **Generation token.** Bumped by every start, Force Stop, revert and install; a start that
///   resumes after its `await`s and finds a newer generation knows it was overtaken and powers
///   the VM it just booted off instead of wiring it up — the `EngineController.startGeneration`
///   rule.
/// - **One adaptor per boot**, kept across window close/reopen.
/// - **Shut Down** is `requestStop` + a deadline + a *visible* Force Stop (`shutdownOverdue`) —
///   never a silent force stop (§14).
@MainActor
@Observable
final class MachineSession: Identifiable {
    /// The macOS install, for the window's overlay. Progress values are 0…1.
    enum InstallPhase: Equatable {
        /// Looking up or reading the restore image. Also shown until the installer reports
        /// its first non-zero progress (~75 s at 0 %).
        case preparing
        case downloading(Double?)
        case installing(Double)
    }

    enum MacSource: Equatable, Sendable {
        case latest
        case ipsw(URL)
    }

    /// A checkpoint operation the window names while it runs.
    enum Activity: Equatable {
        /// Taking it: for a running VM, the pause/save that holds the guest.
        case checkpointing
        /// A live checkpoint's commit (flushes, publish, thumbnail) after the guest resumed:
        /// non-blocking — the guest runs and takes input; `snapshotBusy` still holds the rest.
        case committing
        case reverting
    }

    let id: String
    private(set) var bundle: MachineBundle
    var spec: MachineSpec
    var state: MachineRunState
    /// When this boot started (for uptime). Nil while off.
    private(set) var startedAt: Date?
    /// NAT: what the lease file says. "—" until the guest runs DHCP — not an error.
    private(set) var lease: LeaseStatus = .none
    private(set) var reservedIP: String?
    /// Latest failure, short (§13). Cleared by the next action.
    var error: String?
    /// VZ disconnected the network attachment of this boot (a bad vmnet config surfaces here,
    /// not in `start`): `MachineNetworkPlanner.disconnectedStatus`. Cleared by the next boot.
    private(set) var networkFailure: String?
    /// A non-failure the user should see once ("Started fresh.").
    var notice: String?
    /// The last Start couldn't restore the suspended state and kept it
    /// (`MachineSteps.ResumeFailedStateKept`): the window offers Start Fresh (`startFresh`,
    /// confirmed with `startFreshConfirm`) beside Resume. Cleared by the next start.
    private(set) var resumeFailed = false
    /// The last Linux run ended within seconds having printed nothing, with Secure Boot on:
    /// the firmware most likely refused an unsigned loader. Cleared by the next start.
    private(set) var secureBootBlocked = false
    /// What the window says while `secureBootBlocked` holds.
    static let secureBootMessage = "Secure Boot may have blocked boot."
    /// Shut Down was asked and the guest is still up: "Shutting down…" until it stops, goes
    /// overdue, or a Force Stop or Start replaces it.
    var shutdownRequested = false
    /// Shut Down was asked and the guest hasn't stopped by its deadline: offer Force Stop.
    var shutdownOverdue = false
    /// Restart asked: start again once this run ends (`vmEnded`).
    private(set) var restartPending = false
    /// A checkpoint or revert of this VM is running (`snapshotBusy` is set too).
    var activity: Activity? {
        // A revert replaces whatever this run was: a Restart still pending is dropped with it
        // (its own boot, if any, is the revert's).
        didSet { if activity == .reverting { restartPending = false } }
    }
    var installPhase: InstallPhase?
    /// Bytes downloaded while `installPhase` is `.downloading` ("3.1 GB of 15.2 GB").
    var downloadDetail: String?
    var installStarted: Date?
    /// `VZMacOSInstaller` has begun (the restore image is ready). False otherwise.
    var installerStarted = false
    /// Nil when this boot's hardware can be suspended. Meaningful only while live.
    private(set) var saveRestoreBlocker: String? = MachineLink.unknownBlocker
    /// Main's view of the attached media. Never written back to the link: `MachineLink.media`
    /// is the record (a save, hot-plug or boot updates it on the VM queue), and main only
    /// adopts from it (`adoptMedia`) — a blind main-side write could drop a concurrent
    /// insert's record.
    private(set) var media: [HeldMedia] = []
    /// The VM's XPC process, once discovery matched it (stats).
    var processKey: VMProcessKey?
    /// Another process holds `run.lock` (re-read on `refreshBundleFacts`).
    private(set) var lockedElsewhere = false
    /// Oldest first (`MachineSnapshots.list`). Re-read with the other bundle facts.
    private(set) var checkpoints: [MachineCheckpoint] = []
    var checkpointCount: Int { checkpoints.count }
    var liveCheckpointCount: Int { checkpoints.lazy.filter { $0.kind == .live }.count }
    /// A checkpoint, revert, rename or delete is running. One at a time: each checks and
    /// sets it.
    var snapshotBusy = false {
        // A Restart whose guest powered off while this was held waited for it (`vmEnded`):
        // its Start follows now.
        didSet { if oldValue, !snapshotBusy { startPendingRestart() } }
    }
    private(set) var volumeCanClone = true
    private(set) var bundleExists = true
    /// The list row for this id can't be used as this VM — its bundle describes another VM
    /// (`.mismatched`) or its settings can't be read (`.unreadable`) — named for the user.
    /// Set by `MachineController.adopt`; nothing may boot or write the bundle meanwhile.
    private(set) var listingProblem: String?

    /// The VM's console (Linux), in the shared console ring buffer.
    let console = EngineLogStore()

    @ObservationIgnored let link: MachineLink
    @ObservationIgnored weak var controller: MachineController?
    @ObservationIgnored var runLock: InstanceLock?
    /// `console.log`'s size when this Linux run began (`BootOutcome.consoleOffset`), for the
    /// Secure Boot notice in `vmEnded`. Nil while off, and for a macOS guest.
    @ObservationIgnored private var runConsoleOffset: off_t?
    /// Kept on the link so the boot can read it off main (`MachineSteps.boot`'s `proceed`).
    var generation: Int {
        get { link.generation }
        set { link.generation = newValue }
    }
    @ObservationIgnored var inStartSequence = false
    /// The macOS installer owns this session (`install(from:provisioning:)`).
    @ObservationIgnored var installing = false
    @ObservationIgnored var downloading = false
    @ObservationIgnored var suspending = false
    /// A save this session didn't start is being waited on (`watchForeignSave`).
    @ObservationIgnored private var watchingForeignSave = false
    /// A save holds the VM: this session's own Suspend or checkpoint, or one it didn't start
    /// (a quit's settle calls `MachineSteps.suspend` directly) — the link knows either way.
    private var saveHeld: Bool { suspending || activity == .checkpointing || link.isSuspending }
    @ObservationIgnored var installTask: Task<Void, Never>?
    @ObservationIgnored private var adaptor: (generation: Int, value: VZVirtualMachineViewAdaptor)?
    @ObservationIgnored private var consoleTail: ConsoleTail?
    @ObservationIgnored private var leaseBaseline: Double?
    @ObservationIgnored private var bootGeneration = 0
    /// The newest bundle-facts read (`refreshBundleFacts`); older results are dropped.
    @ObservationIgnored private var factsToken = 0
    @ObservationIgnored private var factsTask: Task<Void, Never>?
    /// Free space for this VM's saved state, as of the last facts read (boot, stop, refresh).
    /// The quit decision reads this instead of querying the volume on main.
    @ObservationIgnored var roomForSavedState = true
    /// Whether the bundle holds `Suspended.vzvmsave`, as of the last facts read (or the boot
    /// that consumed it). Main never stats the bundle for it: the read runs off main.
    @ObservationIgnored var hasSavedState = false
    /// The app is quitting and its settle acts on this VM (`noteQuitSettle`).
    @ObservationIgnored private var settlingForQuit = false
    /// The boot the window last showed its "⌘-Tab goes to the VM." hint for (once per boot).
    @ObservationIgnored var systemKeysHintBoot: Date?

    /// `suspended`: the last list read found a saved state, so the row reads Suspended before
    /// the facts land (off main): views create sessions lazily from their bodies, and a bundle
    /// on a slow or sleeping volume must not stall the main thread.
    init(bundle: MachineBundle, spec: MachineSpec, suspended: Bool = false) {
        self.id = spec.id
        self.bundle = bundle
        self.spec = spec
        self.state = suspended ? .suspended : .stopped
        self.hasSavedState = suspended
        self.link = MachineLink(manager: VMManager(label: "\(VMManager.engineLabel).\(spec.id)"))
        Self.bind(link, to: self)
        refreshBundleFacts()
    }

    /// Route the manager's VM-queue callbacks to this session on main, in order
    /// (`DispatchQueue.main.async` keeps FIFO; a `Task` per event would not). Formed
    /// nonisolated.
    nonisolated private static func bind(_ link: MachineLink, to session: MachineSession) {
        link.manager.onStateChange { [weak session, weak link] state in
            link?.noteState(state)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { session?.apply(state) }
            }
        }
        link.manager.onStop { [weak session] error in
            guard let error else { return }
            let message = (error as? VeloxError)?.headline ?? error.localizedDescription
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
    var isLive: Bool {
        switch state {
        case .stopped, .suspended: return false
        default: return true
        }
    }

    /// The IP the IP column, Copy SSH Command and Settings show. Nil while off or before DHCP.
    var address: MachineAddress? {
        guard isLive else { return nil }
        if let reservedIP { return MachineAddress(ip: reservedIP, isLive: true) }
        switch lease {
        case .live(let ip): return MachineAddress(ip: ip, isLive: true)
        case .lastKnown(let ip): return MachineAddress(ip: ip, isLive: false)
        case .none: return nil
        }
    }

    var capabilities: MachineCapabilities { capabilities(snapshotBusy: snapshotBusy) }

    /// What the running checkpoint operation is called, or nil when none is.
    var snapshotBusyLabel: String? {
        switch activity {
        case .checkpointing: return "Taking checkpoint…"
        case .committing: return "Saving checkpoint…"
        case .reverting: return "Reverting…"
        case nil: return snapshotBusy ? "Updating checkpoints…" : nil
        }
    }

    /// `snapshotBusy` false: a revert's own boot, which runs inside the revert's hold.
    private func capabilities(snapshotBusy: Bool) -> MachineCapabilities {
        MachineCapabilities(state: state, bundleExists: bundleExists,
                            listingProblem: listingProblem,
                            lockedElsewhere: lockedElsewhere && runLock == nil,
                            saveRestoreBlocker: isLive ? quitSuspendBlocker : nil,
                            checkpointCount: checkpointCount,
                            liveCheckpointCount: liveCheckpointCount,
                            volumeCanClone: volumeCanClone,
                            installed: isInstalled,
                            restoringStarts: inStartSequence,
                            snapshotBusy: snapshotBusy ? snapshotBusyLabel : nil,
                            fileJob: MachineFileJobs.shared.busy[id]?.rawValue,
                            fileJobsOpen: controller?.fileJobsOpen ?? true,
                            shuttingDown: shutdownRequested || restartPending)
    }

    /// Something bootable is in the bundle (`MachineSpec.isInstalled`: persisted, so an install
    /// whose first boot failed still offers Start after a relaunch). A failed or cancelled
    /// install leaves it not installed, so every surface offers Install again instead of Start.
    var isInstalled: Bool { spec.isInstalled }

    /// What stops a Suspend or live checkpoint right now: the hardware
    /// (`validateSaveRestoreSupport`), or a captured host USB device — VZ saves no USB device
    /// and a passthrough device can't be detached and handed back across a save the way a
    /// medium is. USB *media* doesn't block: it is detached before the save and re-attached
    /// after the resume (`HeldMedia`). Nil = can suspend.
    ///
    /// During a start the boot's published blocker (`MachineLink.saveRestoreBlocker`) is the
    /// current one: a quit may decide before main adopts the boot's outcome.
    var quitSuspendBlocker: String? {
        // A passthrough attach still in flight counts: it lands as a captured device.
        let usb = MachineUSBAttachments.shared
        if usb.holdsDevice(on: self) || usb.isBusy(on: self) {
            return MachineLink.passthroughBlocker
        }
        return inStartSequence ? link.saveRestoreBlocker : saveRestoreBlocker
    }

    func adoptMedia(_ held: [HeldMedia]) {
        media = held
    }

    /// The VM is still up but no run of this session drives it: a start or install failed and
    /// its power-off didn't land (`failStart`, `runInstall` keep the run lock until `vmEnded`).
    /// No boot to bind a screen to (`startedAt` nil) — only Force Stop helps.
    var runUnresponsive: Bool {
        switch state {
        case .running, .paused, .starting, .stopping: break
        default: return false
        }
        return startedAt == nil && !inStartSequence && !installing && activity == nil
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
        // Not while this session holds the bundle itself: an offline checkpoint holds
        // `run.lock` with the VM off, and would read as another app's.
        let probeLock = !isLive && runLock == nil && !snapshotBusy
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
        // A start or stop since the read decides these, not the read. Never while a checkpoint
        // operation holds `run.lock` itself (an offline one): its own lock is not another app's.
        if !isLive {
            if let locked = facts.runLocked, runLock == nil, !snapshotBusy, lockedElsewhere != locked {
                lockedElsewhere = locked
            }
            let resting: MachineRunState = facts.hasSavedState ? .suspended : .stopped
            if state != resting { state = resting }
        }
        if facts.checkpoints != checkpoints { checkpoints = facts.checkpoints }
        if volumeCanClone != facts.canClone { volumeCanClone = facts.canClone }
        roomForSavedState = facts.roomForSavedState
        hasSavedState = facts.hasSavedState
    }

    /// The manifest row moved (relocate) or the spec was edited elsewhere. While live only the
    /// fields that don't change the built hardware are adopted; the boot's hardware stays. The
    /// bundle's new path is adopted at once even then: VZ, `run.lock` and the console tail hold
    /// file descriptors, not paths, so the moved files are still this run's — and every later
    /// path (Suspend's state, the thumbnail, the facts read) must follow them.
    func update(bundle: MachineBundle, spec: MachineSpec) {
        if listingProblem != nil { listingProblem = nil }
        if isLive {
            var live = self.spec
            live.adoptViewFields(from: spec)
            if live != self.spec { self.spec = live }
            if bundle != self.bundle {
                self.bundle = bundle
                refreshBundleFacts()
            }
            return
        }
        self.bundle = bundle
        self.spec = spec
        refreshBundleFacts()
    }

    /// The row turned unusable (`listingProblem`). The bundle is re-read; the spec and the
    /// bundle path stay this VM's, so nothing is written into another VM's bundle.
    func markListingProblem(_ problem: String) {
        if listingProblem != problem { listingProblem = problem }
        refreshBundleFacts()
    }

    func clearMessages() { error = nil; notice = nil }

    /// Write view-only settings (`capturesSystemKeys`, `display.autoResize` — no hardware, so
    /// allowed while running) through the one settings write, then re-list to adopt them.
    func editViewSettings(_ edit: (inout MachineSpec) -> Void) async {
        let base = spec, id = self.id
        var draft = base
        edit(&draft)
        guard draft != base else { return }
        let draftSpec = draft
        do {
            _ = try await Task.detached(priority: .userInitiated) {
                try MachineOperations.editSpec(id: id, base: base, draft: draftSpec)
            }.value
        } catch {
            self.error = VeloxError.brief(error)
        }
        await controller?.reload()
    }

    // MARK: - Start

    /// Boot, or resume a suspended state. `recovery` and `provisioning` apply to macOS guests
    /// (and force a cold boot). `discardingSavedState`: the user confirmed that cold boot
    /// discards a suspended state; without it the boot refuses one (`MachineSteps.boot`).
    func start(recovery: Bool = false, provisioning: MacInstaller.Provisioning? = nil,
               discardingSavedState: Bool = false) async {
        await start(recovery: recovery, provisioning: provisioning, revertTo: nil,
                    discardingSavedState: discardingSavedState)
    }

    /// The confirm text for `startFresh` (§13: short).
    static let startFreshConfirm = "Discards the suspended state."

    /// "Start “name” fresh?" — the title over `startFreshConfirm`.
    static func startFreshTitle(_ name: String) -> String { "Start “\(name)” fresh?" }

    /// "Force stop “name”?" — the title over `capabilities.forceStop.confirm`.
    static func forceStopTitle(_ name: String) -> String { "Force stop “\(name)”?" }

    /// Cold-boot a suspended VM, discarding its saved state — the confirmed way out when a
    /// resume failed (`resumeFailed`; a restore failure never discards a state on its own) or
    /// the user chose it. The caller confirmed `startFreshConfirm`. The discard runs inside
    /// the one start sequence, under its run lock (`MachineSteps.boot`).
    func startFresh() async {
        guard state == .suspended else { return }
        await start(recovery: false, provisioning: nil, revertTo: nil, fresh: true)
    }

    /// The one start sequence. `revertTo`: revert to that checkpoint under the run lock this
    /// start takes, then boot from it — restore its state (`.live`) or cold-boot (`.diskOnly`,
    /// or a state that no longer fits, with a notice). `fresh`: `startFresh`.
    func start(recovery: Bool, provisioning: MacInstaller.Provisioning?,
               revertTo: MachineCheckpoint?, fresh: Bool = false,
               discardingSavedState: Bool = false) async {
        // The one start gate (§14): every surface — window, table, menu bar, a `velox://`
        // link, resume-after-relaunch — reaches a boot only through here.
        // A revert's boot runs inside the revert's own snapshot hold.
        let gate = capabilities(snapshotBusy: snapshotBusy && revertTo == nil).start
        // A session whose row is gone (a window kept it) is no longer the controller's: a VM
        // it booted would be invisible to the running count, App Nap hold and quit.
        if let controller, controller.existingSession(id) !== self {
            error = "Not in the list."
            return
        }
        guard gate.isAllowed, !inStartSequence, MachineController.startsOpen else {
            // A revert has already replaced the disks (and may have stopped the VM): refusing
            // its boot silently would leave the user with no word why nothing started.
            if revertTo != nil { error = gate.reason ?? MachineLink.busy }
            else if !MachineController.startsOpen { error = MachineController.startsClosedReason }
            return
        }
        generation &+= 1
        let gen = generation
        error = nil; notice = nil; shutdownOverdue = false; shutdownRequested = false
        networkFailure = nil
        resumeFailed = false
        secureBootBlocked = false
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
        var checkpointMedia: URL?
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
                MachineThumbnailer.shared.didSave(id)   // the checkpoint's frame replaced the PNG
                spec = outcome.spec
                hasSavedState = false   // the revert replaced the suspended state with the checkpoint's
                checkpointState = outcome.restoreStateURL
                checkpointMedia = outcome.restoreMediaURL
                if outcome.stateMismatch { revertNotice = "Checkpoint didn't match. Started fresh." }
                if checkpointState == nil { state = .starting }
            }
            guard MachineController.startsOpen, gen == generation else { throw MachineSteps.StartAbandoned() }
        } catch {
            inStartSequence = false
            await failStart(error)
            // A revert may have replaced the hardware (or been journaled half-way): the list
            // and inspector re-read it rather than keep the pre-revert spec.
            if revertTo != nil { await controller?.reload() }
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
        let machineID = id
        let result: Result<MachineSteps.BootOutcome, Error> = await Task.detached { [checkpointState, checkpointMedia, revertNotice] in
            defer { link.endStart() }
            do {
                return .success(try await MachineSteps.boot(link, machineID: machineID,
                                                            bundle: bundle, recovery: recovery,
                                                            provisioning: provisioning,
                                                            checkpointState: checkpointState,
                                                            checkpointMedia: checkpointMedia,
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
            if revertTo != nil { await controller?.reload() }   // the reverted hardware
        case .success(let outcome):
            hasSavedState = false   // consumed by this boot (restored, or discarded for a cold one)
            guard gen == generation else {
                // Stopped or force-stopped while booting: the stop request couldn't reach a VM
                // that didn't exist yet, so honor it now (`vmEnded` then cleans up).
                await MachineSteps.forceStop(manager)
                if !link.isLive { vmEnded() }
                if revertTo != nil { await controller?.reload() }   // the reverted hardware
                return
            }
            spec = outcome.spec
            saveRestoreBlocker = outcome.saveRestoreBlocker
            notice = outcome.notice
            reservedIP = outcome.reservedIP
            leaseBaseline = outcome.leaseBaseline
            startedAt = Date()
            bootGeneration = gen
            adaptor = nil
            // The boot recorded it on the link (restored or cold); main only adopts.
            adoptMedia(outcome.media)
            // A resumed guest printed its boot long ago: a quiet first seconds proves nothing.
            runConsoleOffset = spec.guest == .linux && !outcome.restored ? outcome.consoleOffset : nil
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
            // The boot stamped `firstBootedAt`/`lastBooted`: the listing adopts them.
            await controller?.reload()
        }
    }

    private func failStart(_ failure: Error) async {
        // A start that got as far as consuming the suspended state left none behind.
        var failure = failure
        if let consumed = failure as? MachineSteps.SavedStateConsumed {
            hasSavedState = false
            failure = consumed.underlying
        }
        // The boot powers off what it made before throwing, but a power-off can fail: the run
        // lock goes only once the VM is confirmed down (§11 — never let another process at a
        // disk a VM still has open). Still up: keep the lock and the session live; the state
        // observer's `vmEnded` releases both once it stops.
        if link.isLive, await !MachineSteps.waitStopped(link, timeout: MachineSteps.stopConfirmWait) {
            Log.warn("VM \(id): start failed with the VM still running — keeping it")
            apply(link.state)
            controller?.sessionDidStart(self)   // counted as running until `vmEnded`
            if !(failure is MachineSteps.StartAbandoned) { error = VeloxError.brief(failure) }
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
        error = VeloxError.brief(failure)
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
        shutdownRequested = true
        MachineThumbnailer.shared.capture(id)   // the last frame before the guest blanks it
        let gen = generation
        let stopped = await MachineSteps.shutDown(link, deadline: QuitPlan.shutdownDeadline(for: guest))
        // A stop that landed is ended by `vmEnded`; a Force Stop or Start replaced it.
        if !stopped, gen == generation, link.isLive {
            shutdownOverdue = true
            shutdownRequested = false
        }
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
        shutdownRequested = false
        if !installing { MachineThumbnailer.shared.capture(id) }
        if installing { installTask?.cancel(); link.manager.cancelInstall() }
        await MachineSteps.forceStop(link.manager)
    }

    func pause() async {
        guard capabilities.pause.isAllowed else { return }
        // The boot drives pause/resume itself until it returns (`MachineSteps.boot`).
        guard !inStartSequence else { error = MachineLink.busy; return }
        do { try await MachineSteps.pause(link.manager) } catch { self.error = VeloxError.brief(error) }
    }

    func resume() async {
        guard capabilities.resume.isAllowed, !link.isSuspending else { return }
        guard !inStartSequence else { error = MachineLink.busy; return }
        do { try await MachineSteps.resume(link.manager) } catch { self.error = VeloxError.brief(error) }
    }

    /// Save the guest's state and power off; Start resumes it. Needs free space for the RAM
    /// it touched. USB media is detached first and re-attached on resume (`HeldMedia`).
    func suspend() async {
        let gate = capabilities.suspend
        guard gate.isAllowed else { error = gate.reason; return }
        // A Start still running (media re-attach, blocker probe): say so, never a silent no-op.
        guard !inStartSequence else { error = MachineLink.busy; return }
        // The cached free-space read (boot, stop, refresh): never a volume query on main.
        guard roomForSavedState else {
            error = "Not enough disk space."; return
        }
        error = nil
        restartPending = false   // a Suspend replaces a Restart in flight
        suspending = true
        state = .saving   // the thumbnailer captures on running → saving
        let failure = await MachineSteps.suspend(link, bundle: bundle, spec: spec)
        suspending = false
        if let failure {
            error = failure
            if link.isLive, !link.isSuspending { adoptMedia(link.media) }
            apply(link.state)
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
        let gate = capabilities.hotPlug
        guard gate.isAllowed, !inStartSequence else { error = gate.reason ?? MachineLink.busy; return }
        guard link.beginHotPlug() else { error = MachineLink.busy; return }
        let gen = generation
        do {
            let id = try await MachineSteps.insertMedia(link, url: url)
            // A stop or Force Stop meanwhile: the medium went with that boot. A save that
            // started since holds the record (`foreignSaveEnded` adopts it when it ends).
            guard gen == generation, link.isLive, !link.isSuspending,
                  link.media.contains(where: { $0.id == id }) else { return }
            adoptMedia(link.media)
        } catch {
            self.error = VeloxError.brief(error)
        }
    }

    /// Unplug one medium. Ejecting the install ISO also stops it being attached on later
    /// boots (an ISO on the XHCI controller is the one kind that can be ejected live).
    /// Holds the hot-plug slot like `insertMedia`: a save detaching the same medium beside it
    /// would fail on an id this has already removed. The slot is released off main, only once
    /// the spec write and the boot's spec on the link have landed (`MachineSteps.ejectMedia`):
    /// a Suspend in between would fingerprint the boot's spec with `installMedia.attached`
    /// still true, and the next Start would discard that saved state as stale.
    func eject(_ item: HeldMedia) async {
        // Same gate as `insertMedia`, and only a medium this boot attached: a confirmation
        // left open across a restart names an id from an earlier boot.
        let gate = capabilities.hotPlug
        guard gate.isAllowed, !inStartSequence else { error = gate.reason ?? MachineLink.busy; return }
        guard media.contains(where: { $0.id == item.id }) else { error = "Already ejected."; return }
        guard link.beginHotPlug() else { error = MachineLink.busy; return }
        let install = item.isBoot ? spec.installMedia.flatMap { $0.attached ? $0.path : nil } : nil
        do {
            let written = try await MachineSteps.ejectMedia(link, id: item.id, bundle: bundle,
                                                            ejectingInstall: install)
            if let written { spec = written }
            // The link is the record (a failed spec write still unplugged it, and a concurrent
            // insert is on it too). Not while a save holds it: `foreignSaveEnded` adopts then.
            if link.isLive, !link.isSuspending { adoptMedia(link.media) }
            // The list row (and Settings' Boot from ISO) adopts the cleared install medium.
            if written != nil { await controller?.reload() }
        } catch {
            self.error = VeloxError.brief(error)
            if link.isLive, !link.isSuspending { adoptMedia(link.media) }
        }
    }

    // MARK: - Screen

    /// The view binding for this boot (one adaptor per machine, reused on every window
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

    // MARK: - Lease

    /// The lease file changed (`MachineController`'s one watcher). Ignored until the boot
    /// returns (`startedAt`, set with this run's `leaseBaseline`): before that a nil baseline
    /// would call the previous run's lease live. `sessionDidStart` re-evaluates it then.
    func leasesChanged(_ leases: [DHCPLease]) {
        guard isLive, startedAt != nil, spec.network.mode == .nat,
              let mac = DHCPLeases.parseMAC(spec.network.macAddress) else { return }
        let status = DHCPLeases.status(for: mac, in: leases, baseline: leaseBaseline)
        if status != lease { lease = status }
    }

    // MARK: - VZ events (main)

    func apply(_ vz: VZVirtualMachine.State) {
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
                if !suspending && activity != .checkpointing { watchForeignSave() }
            } else if inStartSequence, vz != .running, state == .restoring || state == .starting {
                // The boot's own pause/resume (a restore lands paused; discard, media and
                // resume follow): keep "Restoring…"/"Starting…", never a Paused that turns
                // Resume on mid-boot. The start's closing `apply(link.state)` settles it.
            } else if settlingForQuit {
                state = .stopping   // a quit's Suspend failed into its Shut Down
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

    /// Formed nonisolated: the waiter runs on whatever queue ends the save.
    nonisolated private static func whenSaveEnds(_ link: MachineLink, session: MachineSession) {
        link.whenNotSuspending { [weak session] _ in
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
        // A run this session (or the quit) ended — Suspend, Force Stop, a revert, a Shut Down —
        // is no firmware refusal, however short and quiet it was.
        let stoppedOnPurpose = link.savedThisRun || generation != bootGeneration
            || shutdownRequested || shutdownOverdue || settlingForQuit || suspending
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
        media = []
        MachineUSBAttachments.shared.vmEnded(id)
        processKey = nil
        shutdownOverdue = false
        shutdownRequested = false
        suspending = false
        settlingForQuit = false
        saveRestoreBlocker = MachineLink.unknownBlocker
        link.saveRestoreBlocker = MachineLink.unknownBlocker
        // A Suspend that ended this run published a state; otherwise the cached read stands
        // (the refresh below re-reads the bundle off main).
        if link.savedThisRun { hasSavedState = true }
        state = hasSavedState ? .suspended : .stopped
        runConsoleOffset = nil
        if !stoppedOnPurpose { noteSecureBootBlock(ranFor: ranFor, consoleOffset: consoleOffset) }
        if spec.firstBootedAt == nil { recordFirstBootIfProven() }
        refreshBundleFacts()
        controller?.sessionDidStop(self)
        startPendingRestart()
    }

    /// Start the Restart's boot once its run has ended and nothing holds the bundle. A
    /// checkpoint operation still running keeps it pending (the start gate would refuse it,
    /// silently dropping the Restart): `snapshotBusy`'s didSet calls this again when it clears.
    /// A revert drops it instead (`activity`).
    private func startPendingRestart() {
        guard restartPending, !isLive, runLock == nil, !inStartSequence else { return }
        if snapshotBusy {
            if activity == .reverting { restartPending = false }
            return
        }
        restartPending = false
        // `Task.immediate` runs the start's gate and its `state = .starting` now, on main,
        // so no Stopped frame renders mid-Restart.
        Task.immediate { await self.start() }
    }

    /// A run ended on a VM with no first boot recorded: what it left on the disks decides
    /// (`MachineSnapshots.provesFirstBoot`), read off main; the list adopts a stamp.
    private func recordFirstBootIfProven() {
        let bundle = self.bundle
        Task {
            let written = await Task.detached(priority: .utility) {
                MachineSnapshots.recordFirstBootIfProven(bundle)
            }.value
            if written != nil { await controller?.reload() }
        }
    }

    /// A Linux run with Secure Boot on that ended within seconds having printed nothing was
    /// most likely refused by the firmware (an unsigned loader): say so rather than leave a VM
    /// that silently stopped (`secureBootBlocked`). The console size is read off main.
    private func noteSecureBootBlock(ranFor: TimeInterval?, consoleOffset: off_t?) {
        let spec = self.spec, gen = generation, url = bundle.consoleLogURL
        Task {
            let size: off_t? = await Task.detached {
                var st = stat()
                return stat(url.path, &st) == 0 ? st.st_size : nil
            }.value
            // A start since (Restart, or the user's) owns the run now.
            guard gen == generation, !isLive,
                  spec.secureBootLikelyBlocked(ranFor: ranFor, consoleOffset: consoleOffset,
                                               consoleSize: size) else { return }
            secureBootBlocked = true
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

    /// The app committed to quitting and settles this VM: show "Saving…" for a Suspend and
    /// "Shutting down…" otherwise until it is down. A boot still running gives up on its own.
    func noteQuitSettle(suspending: Bool) {
        guard isLive, !installing, !inStartSequence else { return }
        settlingForQuit = true
        state = suspending ? .saving : .stopping
    }
}

