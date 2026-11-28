import AppKit
import Foundation
import Observation
import UniformTypeIdentifiers
import VeloxCore

/// The Virtual Machines feature's one controller: the VM list, a lazy `MachineSession` per Velox
/// VM, the Docker engine row, other apps' VMs (read-only), the stats sampler, the one DHCP
/// lease watcher, the prompt panel, and the quit path.
///
/// A sibling of `EngineController` in `AppControllers`, like `RemoteHostController`.
/// **`init` does nothing** — no manifest read, no discovery — so the engine's launch-time start
/// reaches `VMManager.start` exactly as fast as before the feature existed. The list loads the
/// first time something asks (`loadIfNeeded`: the pane, the menu-bar tab, a document or link).
///
/// VMs run **in this process** on private queues (S8), so quitting the app is a power cut for
/// each of them: `quitDecision` + `settle` make the termination delegate's quit an orderly
/// one — or keep Velox running in the menu bar.
@MainActor
@Observable
final class MachineController {
    /// The manifest, resolved against the bundles, in display order.
    private(set) var listings: [MachineListing] = []
    /// `machines.json` couldn't be read (never replaced by an empty list — the user may
    /// quarantine it with `panel.begin(.resetList)`).
    private(set) var manifestError: String?
    private(set) var hasLoaded = false
    /// Live Velox VMs (any state but stopped/suspended). Drives the menu bar and quit.
    private(set) var runningCount = 0

    let panel = MachinePanel()
    let sampler = MachineStatsSampler()

    @ObservationIgnored private let engine: EngineController
    @ObservationIgnored private var sessionTable: [String: MachineSession] = [:]
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var reloads = MachineListReloads()
    /// Each session's `MachineListing.comparablePath`, kept for live sessions whose row is
    /// gone: the process match never resolves a path on main.
    @ObservationIgnored private var sessionPaths: [String: String] = [:]
    @ObservationIgnored private var leaseWatcher: DHCPLeaseWatcher?

    init(engine: EngineController) {
        self.engine = engine
        sampler.onProcessesChanged = { [weak self] in self?.processesChanged($0) }
        engine.settleMachinesForUpdate = { [weak self] in await self?.settleForUpdate() ?? true }
    }

    // MARK: - List

    /// Load once; later callers just await the first load.
    func loadIfNeeded() async {
        if hasLoaded { return }
        await reload()
    }

    /// Re-read `machines.json` and every bundle's `config.json` (off main). After any change
    /// to the list, and on Refresh — never per render. Coalesced, never stale: one loader
    /// runs, and a request made while it reads gets one more read after it, so every caller
    /// returns having seen a read that started after its request (`MachineListReloads`).
    func reload() async {
        let ticket = reloads.request()
        if loadTask == nil {
            loadTask = Task { [weak self] in
                while let self, let generation = self.reloads.nextRead() {
                    await self.readList()
                    self.reloads.finished(generation)
                }
                self?.loadTask = nil
            }
        }
        while !reloads.satisfied(ticket), let task = loadTask { await task.value }
    }

    private func readList() async {
        let result: Result<[MachineListing], Error> = await Task.detached(priority: .userInitiated) {
            do { return .success(MachineStore.listings(try MachineStore.load())) }
            catch { return .failure(error) }
        }.value
        switch result {
        case .success(let found):
            manifestError = nil
            adopt(found)
        case .failure(let error):
            manifestError = VeloxError.describe(error)
            Log.error("machines: \(manifestError ?? "")")
        }
        hasLoaded = true
    }

    private func adopt(_ found: [MachineListing]) {
        if found != listings { listings = found }
        // Sessions follow their rows: refresh stopped ones from disk, keep live ones, drop
        // sessions whose row is gone (only when off — a running VM's session is its owner).
        let ids = Set(found.map(\.id))
        for (id, session) in sessionTable where !ids.contains(id) && !session.isLive {
            sessionTable[id] = nil
            sessionPaths[id] = nil
        }
        for listing in found {
            guard let session = sessionTable[listing.id] else { continue }
            sessionPaths[listing.id] = listing.comparablePath
            if let spec = listing.spec { session.update(bundle: listing.bundle, spec: spec) }
            else { session.refreshBundleFacts() }
        }
    }

    func listing(_ id: String) -> MachineListing? { listings.first { $0.id == id } }

    /// The session for a listed, readable VM — created on first use.
    func session(_ id: String) -> MachineSession? {
        if let existing = sessionTable[id] { return existing }
        guard let listing = listing(id), let spec = listing.spec else { return nil }
        let session = MachineSession(bundle: listing.bundle, spec: spec)
        session.controller = self
        sessionTable[id] = session
        sessionPaths[id] = listing.comparablePath
        if let process = sampler.process(forBundlePath: listing.comparablePath) {
            session.processKey = process.key
        }
        return session
    }

    /// Sessions that exist (not one per row: they're lazy).
    var sessions: [MachineSession] { Array(sessionTable.values) }

    /// Capabilities for any row, including "Not found" / unreadable ones.
    func capabilities(_ id: String) -> MachineCapabilities {
        if let session = session(id) { return session.capabilities }
        return MachineCapabilities(state: .stopped, bundleExists: false)
    }

    // MARK: - Engine row and other apps' VMs

    /// The engine VM runs in another process (`velox start`): its row is read-only here.
    var engineRunsElsewhere: Bool {
        !(engine.state.isOn || engine.state.isBusy) && sampler.engineProcess != nil
    }

    var engineUsage: MachineStatsSampler.Usage? {
        sampler.engineProcess.flatMap { sampler.usage[$0.key] }
    }

    func usage(_ id: String) -> MachineStatsSampler.Usage? {
        sessionTable[id]?.processKey.flatMap { sampler.usage[$0] }
    }

    var foreignProcesses: [VMProcess] { sampler.foreignProcesses }

    private func processesChanged(_ processes: [VMProcess]) {
        for (id, session) in sessionTable {
            let key = sessionPaths[id].flatMap { sampler.process(forBundlePath: $0) }?.key
            if session.processKey != key { session.processKey = key }
        }
    }

    // MARK: - Session lifecycle hooks

    func sessionDidStart(_ session: MachineSession) {
        recount()
        sampler.discover()   // own VM start: its XPC pid is new (S1/S4: re-resolve each start)
        if session.spec.network.mode == .nat { armLeaseWatcher() }
    }

    func sessionDidStop(_ session: MachineSession) {
        recount()
        if !sessionTable.values.contains(where: { $0.isLive && $0.spec.network.mode == .nat }) {
            leaseWatcher?.cancel()
            leaseWatcher = nil
        }
    }

    private func recount() {
        let n = sessionTable.values.filter(\.isLive).count
        if n != runningCount { runningCount = n }
        // The process's one App Nap activity, shared with the engine: a napped app process
        // throttles the VM queues the guests' devices complete on.
        AppActivity.shared.hold(.machines, n > 0)
    }

    /// Armed only while a NAT VM runs (S5); the watcher delivers the current file at once.
    private func armLeaseWatcher() {
        guard leaseWatcher == nil else { return }
        let watcher = Self.makeLeaseWatcher(self)
        leaseWatcher = watcher
        watcher.start()
    }

    nonisolated private static func makeLeaseWatcher(_ controller: MachineController) -> DHCPLeaseWatcher {
        DHCPLeaseWatcher { [weak controller] leases in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { controller?.leasesChanged(leases) }
            }
        }
    }

    private func leasesChanged(_ leases: [DHCPLease]) {
        for session in sessionTable.values where session.isLive { session.leasesChanged(leases) }
    }

    // MARK: - Actions

    /// Open a VM's window, starting nothing (§: looking never boots a VM).
    func openWindow(_ id: String) {
        AppPresence.openMachine(id: id)
    }

    func start(_ id: String) async {
        guard let session = session(id) else { return }
        await session.start()
    }

    /// New VM sheet → bundle → boot (Linux) or install (macOS). Errors stay in the sheet.
    func createFromPanel() async {
        let spec: MachineSpec
        do { spec = try panel.makeSpec() } catch {
            panel.draftError = VeloxError.describe(error); return
        }
        let folder = panel.draftFolder
        let macSource = panel.macSource
        let provisioning = panel.provisioning
        do {
            _ = try await Task.detached { try MachineStore.create(spec, in: folder) }.value
        } catch {
            panel.draftError = VeloxError.describe(error); return
        }
        panel.dismiss()
        await reload()
        guard let session = session(spec.id) else { return }
        AppPresence.openMachine(id: spec.id)
        if let macSource {
            session.install(from: macSource, provisioning: provisioning)
        } else {
            await session.start()
        }
    }

    /// Install macOS into a VM that has none (`capabilities.needsInstall`): the retry after a
    /// failed or cancelled install. `chooseFile`: pick an `.ipsw` first; otherwise the latest
    /// supported release. No provisioning — it is never stored (§14), so the first boot runs
    /// Setup Assistant. Returns the session, for a caller that observes it.
    @discardableResult
    func installMacOS(_ id: String, chooseFile: Bool) -> MachineSession? {
        guard let session = session(id), session.capabilities.install.isAllowed else { return nil }
        let source: MachineSession.MacSource
        if chooseFile {
            let open = NSOpenPanel()
            open.canChooseFiles = true
            open.canChooseDirectories = false
            open.allowsMultipleSelection = false
            open.allowedContentTypes = [UTType(filenameExtension: "ipsw") ?? .data]
            open.prompt = "Install"
            NSApp.activate()
            guard open.runModal() == .OK, let url = open.url else { return session }
            source = .ipsw(url)
        } else {
            source = .latest
        }
        AppPresence.openMachine(id: id)
        session.install(from: source, provisioning: nil)
        return session
    }

    func rename(_ id: String, to name: String) async {
        guard let listing = listing(id), var spec = listing.spec else { return }
        spec.name = MachineSpec.normalized(name)
        let bundle = listing.bundle
        do {
            try spec.validate()
            let name = spec.name
            // updateSpec, not saveSpec: the VM may be running beside this write (§14).
            _ = try await Task.detached { try bundle.updateSpec { $0.name = name } }.value
        } catch {
            panel.fail(VeloxError.describe(error)); return
        }
        panel.dismiss()
        await reload()
    }

    /// Move the bundle to the Trash and drop the row (refused while it runs).
    func delete(_ id: String) async {
        guard capabilities(id).delete.isAllowed || listing(id)?.spec == nil else { return }
        do { _ = try await Task.detached { try MachineStore.delete(id: id) }.value }
        catch { panel.fail(VeloxError.describe(error)); return }
        panel.dismiss()
        await reload()
    }

    /// Drop the row; the bundle stays where it is.
    func removeFromList(_ id: String) async {
        guard capabilities(id).removeFromList.isAllowed else { return }
        do { _ = try await Task.detached { try MachineStore.remove(id: id) }.value }
        catch { panel.fail(VeloxError.describe(error)); return }
        panel.dismiss()
        await reload()
    }

    func resetList() async {
        do { _ = try await Task.detached { try MachineStore.quarantineCorruptManifest() }.value }
        catch { panel.fail(VeloxError.describe(error)); return }
        panel.dismiss()
        await reload()
    }

    func revealInFinder(_ id: String) {
        guard let listing = listing(id) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([listing.bundle.url])
    }

    // MARK: - Documents and links

    /// `.veloxvm` documents (Finder, drag onto the Dock icon) and `velox://vm/<id>` links
    /// (`velox vm open`). Each ends with the VM's window open (S1 plan change 23).
    func open(_ urls: [URL]) async {
        await loadIfNeeded()
        for url in urls {
            if url.scheme?.lowercased() == MachineDeepLink.scheme {
                // The one link parser and its start/stop handling: DeepLinks.swift (§10).
                await handle(deepLink: url)
                continue
            }
            guard url.isFileURL, url.pathExtension == MachineBundle.pathExtension else { continue }
            let path = await Task.detached(priority: .userInitiated) { Paths.comparablePath(url) }.value
            if let hit = listings.first(where: { $0.comparablePath == path }) {
                AppPresence.openMachine(id: hit.id)
                continue
            }
            // The same path as Add Existing… (MachineFileActions.swift): a Finder copy of a
            // listed VM gets a new identity, a moved bundle repoints its row.
            if let id = await addExisting(url) {
                AppPresence.openMachine(id: id)
            } else {
                AppPresence.openDashboard()
            }
        }
    }

    // MARK: - Quit

    /// One VM to settle at quit, captured on main and handed to the nonisolated executor.
    struct QuitItem: Sendable {
        let name: String
        let link: MachineLink
        let bundle: MachineBundle
        let spec: MachineSpec
        let action: QuitPlan.Action
        /// USB media a Suspend detaches and the resume re-attaches (S2).
        let media: [HeldMedia]
        /// A quit Velox comes back from on its own (logout, update): a VM it suspends resumes
        /// on the next launch (`resumeAfterRelaunch`).
        let resumeOnLaunch: Bool

        func with(media: [HeldMedia]) -> QuitItem {
            QuitItem(name: name, link: link, bundle: bundle, spec: spec, action: action,
                     media: media, resumeOnLaunch: resumeOnLaunch)
        }
    }

    /// The policy, from the config the Settings pane edits.
    var quitPolicy: QuitPlan.Policy { engine.config.machineQuitPolicy }

    /// What quitting with `reason` does to the live VMs. Pure — no install cancelled, no
    /// thumbnail taken — so the termination delegate can decide (stay in the background,
    /// refuse for a copy) before committing. Main actor, synchronous.
    func quitDecision(reason: QuitPlan.Reason) -> QuitPlan.Decision {
        QuitPlan.decide(reason: reason, policy: quitPolicy,
                        running: sessionTable.values.filter(\.isLive).map(\.quitMachine))
    }

    /// Commit to `decision`: cancel installs, take last frames, and capture what the
    /// nonisolated settle needs. The caller closes the start gate first (`startGate`): no VM
    /// may start after this snapshot — the reply or relaunch would power it off. A VM still
    /// booting is in the list; its settle waits for the boot, which gives up by itself now.
    func quitItems(for decision: QuitPlan.Decision, reason: QuitPlan.Reason) -> [QuitItem] {
        guard case .settle(let settles, _) = decision else { return [] }
        var items: [QuitItem] = []
        for settle in settles {
            guard let session = sessionTable[settle.machineID] else { continue }
            // An install in flight has nothing to keep: cancel it and stop.
            let action: QuitPlan.Action = session.isInstalling
                ? .shutDown(deadline: 0, onTimeout: .forceStop) : settle.action
            if session.isInstalling { session.cancelInstall() }
            // Last frame for the stopped overlay: the settle below runs where the thumbnailer's
            // state hop may never land (main-queue blocks, S8). A synchronous surface copy here.
            else { MachineThumbnailer.shared.capture(session.id) }
            items.append(QuitItem(name: session.name, link: session.link, bundle: session.bundle,
                                  spec: session.spec, action: action, media: session.heldMedia,
                                  resumeOnLaunch: reason == .system || reason == .update))
        }
        return items
    }

    /// Why a VM start is refused right now. Sendable and lock-held so the boot can re-check it
    /// off main (`MachineSteps.boot`'s `proceed`), mirroring `MachineFileJobs.closed`.
    struct StartGate: Sendable, Equatable {
        /// The app committed to terminating (latched; the process is going).
        var terminating = false
        /// The updater settled the VMs and will relaunch; reopened if it gives up.
        var updating = false

        var isOpen: Bool { !terminating && !updating }
    }
    nonisolated static let startGate = Locked(StartGate())
    /// Whether a VM may start (or keep booting). Checked by the one start sequence.
    nonisolated static var startsOpen: Bool { startGate.value.isOpen }

    /// Whether a Duplicate or Move may start: never while an update or a quit is under way,
    /// whose relaunch/reply would kill the copy (their busy check runs once, at their start).
    /// Re-checked right before `MachineFileJobs.run`, after every prompt.
    var fileJobsOpen: Bool {
        !MachineFileJobs.shared.closed && !engine.isTerminating && engine.engineOwner != .updating
    }

    /// Settle VMs before the updater relaunches (`EngineController.runUpdate` calls it before
    /// stopping the engine): the same plan and executor as a quit with reason `.update`, so no
    /// VM still holds its bundle's `run.lock` when the new build comes up. Returns whether
    /// every VM is down — false abandons the update, as does a Duplicate or Move in flight.
    func settleForUpdate() async -> Bool {
        // A Duplicate or Move killed by the relaunch strands a partial copy on the
        // destination: abandon the update instead (nothing was suspended yet).
        guard MachineFileJobs.shared.busy.isEmpty else {
            Log.warn("update: a VM copy is still running — update abandoned")
            return false
        }
        Self.startGate.withLock { $0.updating = true }
        let items = quitItems(for: quitDecision(reason: .update), reason: .update)
        if !items.isEmpty {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                Self.settle(items) { c.resume() }
            }
        }
        // The VM queue already knows each VM is down; release what each run held now rather
        // than on the main-queue hop still in flight, so the relaunch finds the locks free.
        for session in sessionTable.values { session.reconcileEnded() }
        let allDown = !sessionTable.values.contains { $0.link.isLive }
        // Abandoned: no relaunch will resume what this settle suspended, so resume it now
        // (the gate first: the resume is a start like any other).
        if !allDown { reopenStartsAfterUpdate(); await resumeAfterRelaunch() } else { resumeIfUpdateAbandoned() }
        return allDown
    }

    private func reopenStartsAfterUpdate() {
        Self.startGate.withLock { $0.updating = false }
    }

    /// The updater may still give up after this settle (engine stop or install failed). Its
    /// flag dropping without a quit is that event: resume what the settle suspended rather
    /// than leave it for some later launch. A relaunch keeps the flag up and terminates.
    private func resumeIfUpdateAbandoned() {
        let engine = self.engine
        withObservationTracking {
            _ = engine.updateInProgress
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if engine.updateInProgress { self.resumeIfUpdateAbandoned(); return }
                    guard !engine.isTerminating else { return }
                    self.reopenStartsAfterUpdate()
                    Log.info("machines: update abandoned — resuming suspended VMs")
                    Task { await self.resumeAfterRelaunch() }
                }
            }
        }
    }

    /// macOS guests the quit is waiting on the user for (asked, or waiting again). The
    /// termination watchdog never answers while this is non-zero: a macOS guest is never
    /// force-stopped silently (plan change 10).
    nonisolated static let awaitingUser = Locked(0)

    /// Shut Downs that end in the Force Stop prompt if they time out, not yet resolved or
    /// asking. Bounded by each one's own deadline; the termination watchdog re-arms while it
    /// is non-zero, so a suspend that failed into a Shut Down is never cut silently before it
    /// can ask. Once the prompt is up, `awaitingUser` takes over.
    nonisolated static let maybeAsking = Locked(0)

    /// Settle every VM in parallel with plain GCD (S8, plan change 9): no main actor, no
    /// `Task @MainActor`, nothing on `DispatchQueue.main` — the reply path of a
    /// `.terminateLater` must work even when terminate was called from inside a main-queue
    /// drain. The one main-thread step, asking about a macOS guest that ignored Shut Down, is
    /// a `RunLoop.main.perform` in the modes AppKit's wait loop runs. `completion` fires once,
    /// on a background queue.
    nonisolated static func settle(_ items: [QuitItem], completion: @escaping @Sendable () -> Void) {
        let group = DispatchGroup()
        for item in items {
            group.enter()
            settle(item) { group.leave() }
        }
        group.notify(queue: .global(qos: .userInitiated), execute: completion)
    }

    /// VMs with a settle chain in flight, keyed by machine id, each with the completions
    /// waiting on it. A second settle of the same VM — a logout landing while the updater's
    /// settle runs — joins the chain already acting on it instead of starting its own (§14:
    /// never one action twice on one VM; two Suspends would race over one staging file).
    nonisolated private static let settlesInFlight = Locked([String: [@Sendable () -> Void]]())

    nonisolated private static func settle(_ item: QuitItem, done: @escaping @Sendable () -> Void) {
        let id = item.spec.id
        let joined = settlesInFlight.withLock { map -> Bool in
            if map[id] != nil { map[id]!.append(done); return true }
            map[id] = [done]
            return false
        }
        if joined { Log.info("quit: VM \(id) already settling — joining"); return }
        runSettle(item) {
            let waiters = settlesInFlight.withLock { $0.removeValue(forKey: id) ?? [] }
            for waiter in waiters { waiter() }
        }
    }

    nonisolated private static func runSettle(_ item: QuitItem, done: @escaping @Sendable () -> Void) {
        // A boot still running finishes first. The closed start gate makes it give up on its
        // own — keeping a saved state it hadn't consumed, powering off a cold boot — so acting
        // beside it (a save or stop VZ refuses mid-restore) would only raise a false Force
        // Stop prompt, or lose the state to a cold boot it started after the settle.
        item.link.whenNotStarting { waited in
            // A resume the quit overtook kept its saved state: a quit Velox comes back from
            // resumes it then, as if this settle had suspended it.
            if waited, item.resumeOnLaunch, !item.link.isLive, item.bundle.hasSavedState {
                noteResumeOnLaunch(item.spec.id)
            }
            settleStarted(item, done: done)
        }
    }

    nonisolated private static func settleStarted(_ item: QuitItem, done: @escaping @Sendable () -> Void) {
        // The whole wait on the slot keeps the watchdog armed (`maybeAsking`, under its hard
        // cap): exiting while a checkpoint holds the guest paused, or before a Suspend that is
        // only waiting its turn, would be a silent power cut (§14). Lowered only once `act`
        // (or the end) has taken over — `act` raises its own count first, so there is no gap.
        maybeAsking.withLock { $0 += 1 }
        let handOff: @Sendable (() -> Void) -> Void = { next in
            next()
            maybeAsking.withLock { $0 -= 1 }
        }
        // A Suspend already in flight (the user's, or a quit before this one) finishes first:
        // a second one would delete the staging file its VZ save is still writing.
        // A live checkpoint holds the same slot (it pauses or saves the VM), so the quit
        // waits for it too, then acts on the VM it gave back — with its re-attached media.
        // Both release the slot off main (`MachineSteps.suspend`/`checkpointLive`), so this
        // wait ends even when terminate came from a main-queue drain (S8).
        item.link.whenNotSuspending { saved, media in
            if saved {
                handOff { item.link.whenStopped(timeout: 10) { _ in done() } }
                return
            }
            guard item.link.isLive else { handOff(done); return }
            let item = media.map { item.with(media: $0) } ?? item
            // A media insert/eject or passthrough attach in flight: its Suspend would be
            // refused "USB busy." and fall back to Shut Down and the Force Stop prompt for a
            // hot-plug that ends in moments. Wait for it (released on the VM queue).
            item.link.whenNoHotPlug {
                if item.link.isSuspending {
                    // Another save claimed the slot meanwhile: wait for it again.
                    handOff { settleStarted(item, done: done) }
                } else if !item.link.isLive {
                    handOff(done)
                } else {
                    handOff { act(item, done: done) }
                }
            }
        }
    }

    nonisolated private static func act(_ item: QuitItem, done: @escaping @Sendable () -> Void) {
        Log.info("quit: VM \(item.spec.id) → \(item.action)")
        switch item.action {
        case .suspend:
            // A suspend that fails falls back to a Shut Down that may ask: counted from here,
            // so the watchdog sees no gap between the save ending and that Shut Down starting.
            maybeAsking.withLock { $0 += 1 }
            MachineSteps.suspend(item.link, bundle: item.bundle, spec: item.spec,
                                 media: item.media) { failure, _ in
                defer { maybeAsking.withLock { $0 -= 1 } }   // after the fallback has counted itself
                guard let failure else {
                    if item.resumeOnLaunch { noteResumeOnLaunch(item.spec.id) }
                    done(); return
                }
                // The slot was taken in the gap after the settle's wait (a save or hot-plug
                // that began from the GUI): wait it out and act again, never a Shut Down.
                if failure == MachineLink.alreadySaving || failure == MachineLink.hotPlugBusy {
                    Log.info("quit: VM \(item.spec.id) save slot busy (\(failure)) — waiting")
                    settleStarted(item, done: done)
                    return
                }
                Log.warn("quit: VM \(item.spec.id) suspend failed (\(failure)) — shutting down")
                let deadline = QuitPlan.shutdownDeadline(for: item.spec.guest)
                // Ask, never force silently — the same rule as `QuitPlan.decide` (S1: many
                // Linux guests ignore `requestStop`).
                shutDown(item, deadline: deadline, onTimeout: .askUser, done: done)
            }
        case .shutDown(let deadline, let onTimeout):
            shutDown(item, deadline: deadline, onTimeout: onTimeout, done: done)
        }
    }

    nonisolated private static func shutDown(_ item: QuitItem, deadline: TimeInterval,
                                             onTimeout: QuitPlan.OnTimeout,
                                             done: @escaping @Sendable () -> Void) {
        let manager = item.link.manager
        guard deadline > 0 else { manager.forceStop(completion: done); return }
        let asks = onTimeout == .askUser
        if asks { maybeAsking.withLock { $0 += 1 } }
        item.link.shutDown(deadline: deadline) { stopped in
            // Resolved: stopped, or (below) handed over to `awaitingUser` — raised first, so
            // the watchdog never sees neither.
            if stopped, asks { maybeAsking.withLock { $0 -= 1 } }
            if stopped { done(); return }
            switch onTimeout {
            case .forceStop:
                Log.warn("quit: VM \(item.spec.id) ignored Shut Down — forcing")
                manager.forceStop(completion: done)
            case .askUser:
                awaitingUser.withLock { $0 += 1 }
                maybeAsking.withLock { $0 -= 1 }
                askUntilResolved(item, deadline: deadline, done: done)
            }
        }
    }

    /// The Force Stop prompt and its retries, resolved exactly once: by Force Stop, by the VM
    /// going down while the user is asked or waiting (the prompt on screen is then withdrawn),
    /// or by Keep Waiting's next deadline finding it down. `awaitingUser` (already raised) stays
    /// raised through every retry, so the watchdog can't fire in a gap before the next prompt
    /// (a silent force); the one resolution lowers it.
    /// How long the quit's Force Stop answer waits for the VM to be confirmed down.
    nonisolated static let forceStopConfirmWait: TimeInterval = 15

    nonisolated private static func askUntilResolved(_ item: QuitItem, deadline: TimeInterval,
                                                     done: @escaping @Sendable () -> Void) {
        let resolved = Locked(false)
        let prompts = Locked([UInt64]())
        /// True for the one caller that resolves the wait.
        let claim: @Sendable () -> Bool = {
            resolved.withLock { r in
                if r { return false }
                r = true
                return true
            }
        }
        let finish: @Sendable () -> Void = {
            awaitingUser.withLock { $0 -= 1 }
            done()
        }
        let manager = item.link.manager

        @Sendable func prompt() {
            let id = ask(item.name) { force in
                guard !resolved.value else { return }
                if force {
                    guard claim() else { return }
                    // Resolved only once the VM is confirmed down: a power-off can fail, and
                    // `forceStop`'s completion then never comes. Not down in time: un-claim
                    // and ask again (`watchDown` still resolves it the moment it stops).
                    manager.forceStop {}
                    item.link.whenStopped(timeout: forceStopConfirmWait) { stopped in
                        if stopped { finish(); return }
                        Log.warn("quit: VM \(item.spec.id) didn't stop on Force Stop — asking again")
                        resolved.withLock { $0 = false }
                        prompt()
                    }
                    return
                }
                // Keep waiting: another full deadline (Shut Down asked again), then ask again.
                item.link.shutDown(deadline: deadline) { stopped in
                    if stopped {
                        if claim() { finish() }
                    } else if !resolved.value {
                        prompt()
                    }
                }
            }
            prompts.withLock { $0.append(id) }
            // Resolved between the check above and this registration: withdraw it too.
            if resolved.value { withdraw(id) }
        }

        // The VM powering off on its own resolves the wait at any point and takes its prompt
        // down — a modal nobody needs to answer would hold the quit (or logout) forever.
        // Re-armed on each long timeout; the quit never lasts that long in practice.
        @Sendable func watchDown() {
            item.link.whenStopped(timeout: 86_400) { stopped in
                guard stopped else { watchDown(); return }
                guard claim() else { return }
                for id in prompts.value { withdraw(id) }
                finish()
            }
        }

        prompt()
        watchDown()
    }

    // MARK: - Resume after relaunch

    /// VMs a logout or update suspended, to resume on the next launch. A per-user convenience
    /// in `UserDefaults`: losing it only leaves them suspended (Start resumes them). Written
    /// from the settle's background queues, so every read-modify-write holds `resumeLock`.
    nonisolated static let resumeOnLaunchKey = "machines.resumeOnLaunch"
    nonisolated private static let resumeLock = Locked(0)

    nonisolated static func noteResumeOnLaunch(_ id: String) {
        resumeLock.withLock { _ in
            var ids = UserDefaults.standard.stringArray(forKey: resumeOnLaunchKey) ?? []
            if !ids.contains(id) { ids.append(id) }
            UserDefaults.standard.set(ids, forKey: resumeOnLaunchKey)
        }
    }

    /// Read and clear the list (used once, like the saved states it names).
    nonisolated static func takeResumeOnLaunch() -> [String] {
        resumeLock.withLock { _ in
            let ids = UserDefaults.standard.stringArray(forKey: resumeOnLaunchKey) ?? []
            if !ids.isEmpty { UserDefaults.standard.removeObject(forKey: resumeOnLaunchKey) }
            return ids
        }
    }

    /// Launch: resume what a logout or update suspended. With nothing listed this reads no
    /// manifest, so launch stays as fast as without the feature (`init` does nothing).
    /// Only VMs still suspended are started — one the user already started, or whose state
    /// was discarded, is left alone.
    /// While starts are refused (a logout, system quit or update has latched) the list is
    /// left for the next launch: taking it would lose it to a refused `start()`.
    func resumeAfterRelaunch() async {
        guard resumeOpen else { return }
        let ids = Self.takeResumeOnLaunch()
        guard !ids.isEmpty else { return }
        await loadIfNeeded()
        for id in ids {
            // A quit can latch during the awaits: keep what is not started yet listed.
            guard resumeOpen else { Self.noteResumeOnLaunch(id); continue }
            guard let session = session(id) else { continue }
            // A new session reads its bundle off main: wait for that before judging its state.
            await session.bundleFactsSettled()
            guard resumeOpen else { Self.noteResumeOnLaunch(id); continue }
            guard session.state == .suspended else { continue }
            Log.info("machines: resuming VM \(id) after relaunch")
            Task { await session.start() }
        }
    }

    /// Whether a resume may start VMs now: the start gate is open and no quit is latched.
    private var resumeOpen: Bool { Self.startsOpen && !engine.isTerminating }

    // MARK: - Copies a logout may cut short

    /// A logout is never refused for a Duplicate or Move: the quit waits for the copy
    /// (`.terminateLater`), but the system can still end the process first. A Duplicate killed
    /// mid-copy leaves a `.veloxvm` folder without `config.json` beside its source — as big as
    /// the VM and never listed. The exact folder each running Duplicate is writing is recorded
    /// while the quit waits, cleared when the copies finish, swept on the next launch. With
    /// nothing recorded, launch reads nothing. (A Move's staging folder is in a destination only
    /// its job knows; a Move killed mid-copy keeps its source and its row, so only the hidden
    /// staging copy is stranded.)
    nonisolated static let interruptedCopiesKey = "machines.interruptedCopies"

    /// Record each running Duplicate's target bundle — a `path` per record. Older builds wrote
    /// a `dir` (the whole parent folder); the sweep ignores those, since a folder-wide sweep
    /// also matched a bundle being created or duplicated after launch.
    ///
    /// `MachineOperations.duplicate` writes to `availableURL(for: duplicateName(for: name))`
    /// next to its source, so the target is one of `<copy name>[ N].veloxvm` there that is
    /// unlisted, has `Disks/` and no `config.json` yet. Nothing matching: nothing recorded.
    func noteCopiesMayBeInterrupted() {
        let listed = Set(listings.map { Paths.comparablePath($0.bundle.url) })
        let fm = FileManager.default
        var paths: [String] = []
        for (id, kind) in MachineFileJobs.shared.busy where kind == .duplicating {
            guard let listing = listing(id), let name = session(id)?.name else { continue }
            let dir = listing.bundle.url.deletingLastPathComponent().standardizedFileURL
            let base = MachineBundle.fileName(for: MachineOperations.duplicateName(for: name))
            let items = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            for url in items where url.pathExtension == MachineBundle.pathExtension {
                let stem = url.deletingPathExtension().lastPathComponent
                guard stem == base || Self.isNumberedVariant(stem, of: base),
                      !listed.contains(Paths.comparablePath(url)),
                      Self.looksLikeInterruptedCopy(url, fm)
                else { continue }
                paths.append(url.standardizedFileURL.path)
            }
        }
        guard !paths.isEmpty else { return }
        UserDefaults.standard.set(paths.map { ["path": $0] }, forKey: Self.interruptedCopiesKey)
    }

    /// `"<base> N"` for N ≥ 2 — `availableURL`'s clash names.
    nonisolated private static func isNumberedVariant(_ stem: String, of base: String) -> Bool {
        guard stem.hasPrefix(base + " ") else { return false }
        let n = stem.dropFirst(base.count + 1)
        return !n.isEmpty && n.allSatisfy { ("0"..."9").contains($0) } && (Int(n) ?? 0) >= 2
    }

    /// A Duplicate's target before its last step: `Disks/` is a folder, `config.json` absent.
    nonisolated private static func looksLikeInterruptedCopy(_ url: URL, _ fm: FileManager) -> Bool {
        let bundle = MachineBundle(url: url)
        var isDir: ObjCBool = false
        return fm.fileExists(atPath: bundle.disksDirectory.path, isDirectory: &isDir) && isDir.boolValue
            && !fm.fileExists(atPath: bundle.configURL.path)
    }

    static func clearInterruptedCopies() {
        UserDefaults.standard.removeObject(forKey: interruptedCopiesKey)
    }

    /// Launch: move what a Duplicate the last logout killed left behind to the Trash. Only the
    /// exact recorded folders, and each only while it is still unlisted, has `Disks/` but no
    /// `config.json` (Duplicate writes it last, so no usable bundle lacks it), and its `Disks/`
    /// was last changed before this launch — a create or Duplicate this process started since
    /// (this runs concurrently with the UI) is never taken for a leftover. The Trash, not an
    /// unlink: recoverable if the guess is ever wrong.
    func cleanUpInterruptedCopies(launchedAt: Date = Date()) async {
        guard let records = UserDefaults.standard.array(forKey: Self.interruptedCopiesKey)
                as? [[String: Any]], !records.isEmpty else { return }
        Self.clearInterruptedCopies()
        let paths = Set(records.compactMap { $0["path"] as? String })
        guard !paths.isEmpty else { return }
        await Task.detached(priority: .utility) {
            // Never guess without the manifest: an unreadable one lists nothing.
            guard let manifest = try? MachineStore.load() else { return }
            let listed = Set(manifest.machines.map { Paths.comparablePath(URL(fileURLWithPath: $0.path)) })
            let fm = FileManager.default
            for path in paths {
                let url = URL(fileURLWithPath: path, isDirectory: true)
                guard url.pathExtension == MachineBundle.pathExtension,
                      !listed.contains(Paths.comparablePath(url)),
                      Self.looksLikeInterruptedCopy(url, fm)
                else { continue }
                let disks = MachineBundle(url: url).disksDirectory.path
                guard let modified = (try? fm.attributesOfItem(atPath: disks))?[.modificationDate] as? Date,
                      modified < launchedAt
                else { continue }
                do {
                    try fm.trashItem(at: url, resultingItemURL: nil)
                    Log.info("machines: moved an interrupted copy to the Trash: \(url.path)")
                } catch {
                    Log.warn("machines: couldn't remove interrupted copy \(url.path): \(error.localizedDescription)")
                }
            }
        }.value
    }

    nonisolated private static let promptIDs = Locked(UInt64(0))

    /// Ask on the main thread through the run loop (never the main queue — see `settle`).
    /// Returns the prompt's id for `withdraw`.
    nonisolated private static func ask(_ name: String,
                                        _ answer: @escaping @Sendable (Bool) -> Void) -> UInt64 {
        let id = promptIDs.withLock { $0 &+= 1; return $0 }
        RunLoop.main.perform(inModes: [.common, .default, .modalPanel]) {
            MainActor.assumeIsolated { QuitPrompt.enqueue(id: id, name: name, answer) }
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
        return id
    }

    /// Take prompt `id` down (or drop it before it shows) without answering it. Same run-loop
    /// path as `ask`, including `.modalPanel`, so it lands inside the prompt's own modal loop.
    nonisolated private static func withdraw(_ id: UInt64) {
        RunLoop.main.perform(inModes: [.common, .default, .modalPanel]) {
            MainActor.assumeIsolated { QuitPrompt.withdraw(id: id) }
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }
}

/// "VM didn't shut down" alerts at quit, one at a time.
@MainActor
private enum QuitPrompt {
    private static var queue: [(id: UInt64, name: String, reply: @Sendable (Bool) -> Void)] = []
    private static var showing = false
    /// The prompt on screen, and whether it was withdrawn (its answer is then not delivered).
    private static var current: UInt64?
    private static var currentWithdrawn = false
    /// Withdrawn before its `enqueue` ran (both hop through the run loop).
    private static var withdrawnEarly: Set<UInt64> = []

    static func enqueue(id: UInt64, name: String, _ answer: @escaping @Sendable (Bool) -> Void) {
        if withdrawnEarly.remove(id) != nil { return }
        queue.append((id, name, answer))
        guard !showing else { return }
        showing = true
        while !queue.isEmpty {
            let next = queue.removeFirst()
            let alert = NSAlert()
            alert.messageText = "“\(next.name)” didn't shut down."
            alert.informativeText = "Force stop loses unsaved work in the VM."
            alert.addButton(withTitle: "Keep Waiting")
            alert.addButton(withTitle: "Force Stop")
            NSApp.activate()
            current = next.id
            currentWithdrawn = false
            let response = alert.runModal()
            let withdrawn = currentWithdrawn
            current = nil
            if !withdrawn { next.reply(response == .alertSecondButtonReturn) }
        }
        showing = false
    }

    static func withdraw(id: UInt64) {
        if current == id {
            guard !currentWithdrawn else { return }
            currentWithdrawn = true
            NSApp.abortModal()
        } else if let i = queue.firstIndex(where: { $0.id == id }) {
            queue.remove(at: i)
        } else {
            withdrawnEarly.insert(id)
        }
    }
}
