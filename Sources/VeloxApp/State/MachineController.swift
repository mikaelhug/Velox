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
/// VMs run **in this process** on private queues, so quitting the app is a power cut for
/// each of them: `quitDecision` + `settle` make the termination delegate's quit an orderly
/// one — or keep Velox running in the menu bar.
@MainActor
@Observable
final class MachineController {
    /// The manifest, resolved against the bundles, in display order.
    private(set) var listings: [MachineListing] = []
    /// `listings` position by id, rebuilt with it.
    @ObservationIgnored private var listingIndex: [String: Int] = [:]
    /// Listed VMs whose bundle held a saved state at the last read: the status of a VM no
    /// session was made for yet (a session's own state wins once one exists).
    private var savedStates: Set<String> = []
    /// `machines.json` couldn't be read (never replaced by an empty list — the user may
    /// quarantine it with `panel.begin(.resetList)`).
    private(set) var manifestError: String?
    private(set) var hasLoaded = false
    /// Live Velox VMs (any state but stopped/suspended). Drives the menu bar and quit.
    private(set) var runningCount = 0

    let panel = MachinePanel()
    let sampler = MachineStatsSampler()

    @ObservationIgnored let engine: EngineController
    @ObservationIgnored private(set) var sessionTable: [String: MachineSession] = [:]
    /// `sessionTable`'s keys, observed: a row that read no session yet redraws when one is made.
    private var sessionIDs: Set<String> = []
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var reloads = MachineListReloads()
    /// Each session's `MachineListing.comparablePath`, kept for live sessions whose row is
    /// gone: the process match never resolves a path on main.
    @ObservationIgnored private var sessionPaths: [String: String] = [:]
    @ObservationIgnored private var leaseWatcher: DHCPLeaseWatcher?
    /// The watcher's last delivery: it delivers the file only when it changes, so a NAT VM that
    /// starts while the watcher is already armed (a resumed guest sends no DHCP) is handed this.
    @ObservationIgnored private var lastLeases: [DHCPLease]?
    /// `networks.json`, read off main with each list read and on a VM start or stop (a vmnet
    /// boot makes its reservation). `dnsHostname` reads this copy: it runs on every render.
    /// An unreadable manifest reads as no networks — no vmnet VM is publishable then.
    private var networks: [MachineNetwork] = []
    @ObservationIgnored private var networksToken = 0

    init(engine: EngineController) {
        self.engine = engine
        sampler.onProcessesChanged = { [weak self] in self?.processesChanged() }
        engine.settleMachinesForUpdate = { [weak self] in await self?.settleForUpdate() }
        // A new engine process is found at launch, before it opens its disk, so it can only
        // be classified as the engine (not an Other Apps row) once it is running.
        // The re-scan's adopt runs `processesChanged`, which records the process as this
        // app's own (`ownEngineKey`) while the disk is attached.
        engine.engineDidStart = { [weak self] in
            guard let self else { return }
            self.noteOwnEngineProcess()   // already classified before the start finished
            if self.sampler.isActive { self.sampler.discover() }
        }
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
    /// `refreshingFacts`: also re-read every session's bundle facts (the Refresh action);
    /// otherwise only sessions whose row changed are refreshed.
    func reload(refreshingFacts: Bool = false) async {
        if refreshingFacts { refreshAllFacts = true }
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

    /// A Refresh asked since the last read started: `adopt` refreshes every session.
    @ObservationIgnored private var refreshAllFacts = false

    private func readList() async {
        let refreshAll = refreshAllFacts
        refreshAllFacts = false
        networksToken += 1
        let token = networksToken
        let result: Result<([MachineListing], Set<String>, [MachineNetwork]), Error> = await Task.detached(priority: .userInitiated) {
            do {
                let found = MachineStore.listings(try MachineStore.load())
                let saved = Set(found.lazy.filter { $0.spec != nil && $0.bundle.hasSavedState }.map(\.id))
                return .success((found, saved, Self.readNetworks()))
            } catch { return .failure(error) }
        }.value
        switch result {
        case .success(let (found, saved, networks)):
            manifestError = nil
            if token == networksToken { adoptNetworks(networks) }
            if saved != savedStates { savedStates = saved }
            adopt(found, refreshingAll: refreshAll)
        case .failure(let error):
            let detail = VeloxError.describe(error)
            manifestError = (error as? VeloxError)?.headline ?? detail
            Log.error("machines: \(detail)")
        }
        hasLoaded = true
    }

    private func adopt(_ found: [MachineListing], refreshingAll: Bool) {
        let previous = Dictionary(listings.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        if found != listings {
            listings = found
            listingIndex = Dictionary(found.enumerated().map { ($1.id, $0) },
                                      uniquingKeysWith: { a, _ in a })
        }
        // Sessions follow their rows: refresh stopped ones from disk, keep live ones, drop
        // sessions whose row is gone (only when off — a running VM's session is its owner).
        let ids = Set(found.map(\.id))
        for (id, session) in sessionTable where !ids.contains(id) && !session.isLive {
            sessionTable[id] = nil
            sessionPaths[id] = nil
            sessionIDs.remove(id)
        }
        for listing in found {
            guard let session = sessionTable[listing.id],
                  refreshingAll || previous[listing.id] != listing else { continue }
            sessionPaths[listing.id] = listing.comparablePath
            switch listing.status {
            case .ok(let spec): session.update(bundle: listing.bundle, spec: spec)
            case .notFound: session.refreshBundleFacts()   // `bundleExists` says it
            // Not this VM's bundle any more: nothing may boot or write it under this id.
            case .unreadable: session.markListingProblem("Unreadable.")
            case .mismatched: session.markListingProblem("Wrong VM.")
            }
        }
        publishMachineNames()   // a rename moves `<vm>.vm.velox.local`
    }

    func listing(_ id: String) -> MachineListing? {
        let all = listings   // read first, so Observation tracks it
        return listingIndex[id].map { all[$0] }
    }

    /// Whether `id`'s bundle held a saved state at the last list read. Needs no session.
    func hasSavedState(_ id: String) -> Bool { savedStates.contains(id) }

    /// The session for `id` if one exists; never creates one.
    func existingSession(_ id: String) -> MachineSession? {
        _ = sessionIDs
        return sessionTable[id]
    }

    /// The session for a listed, readable VM — created on first use. Reads the observed list
    /// and session set first, even on the cached path: a view holding the result must redraw
    /// when its row goes, or it keeps acting on a session the controller no longer counts.
    func session(_ id: String) -> MachineSession? {
        let row = listing(id)
        if let existing = existingSession(id) { return existing }
        guard let listing = row, let spec = listing.spec else { return nil }
        let session = MachineSession(bundle: listing.bundle, spec: spec,
                                     suspended: savedStates.contains(id))
        session.controller = self
        sessionTable[id] = session
        sessionPaths[id] = listing.comparablePath
        if let process = sampler.process(forBundlePath: listing.comparablePath) {
            session.processKey = process.key
        }
        // Published on the next main turn: this may run inside a view's body.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.sessionTable[id] != nil else { return }
                self.sessionIDs.insert(id)
            }
        }
        return session
    }

    /// Sessions that exist (not one per row: they're lazy).
    var sessions: [MachineSession] {
        _ = sessionIDs
        return Array(sessionTable.values)
    }

    // MARK: - Engine row and other apps' VMs

    /// The engine VM runs in another process (`velox start`): its row is read-only here.
    /// Not this app's own engine VM left running after a stop timed out (`vmUnreachable`): its
    /// disk is still attached here, and its row keeps this app's controls.
    ///
    /// Never this app's own engine process on its way out: `cleanup()` clears
    /// `attachedDiskURL` before the kqueue exit reaches the sampler, so for that moment the
    /// exiting XPC process would read as `velox start`'s (`ownEngineKey`).
    var engineRunsElsewhere: Bool {
        guard !(engine.state.isOn || engine.state.isBusy), engine.attachedDiskURL == nil,
              !engine.vmUnreachable, let process = sampler.engineProcess else { return false }
        return process.key != ownEngineKey
    }

    /// The engine VM process this app booted, recorded while its disk was attached here.
    /// `InstanceLock` makes that sound: while this app holds the disk, no other process can
    /// run the engine, so the engine process seen then is ours. Cleared when it exits.
    private var ownEngineKey: VMProcessKey?

    /// Record (or drop) `ownEngineKey` from the sampler's current engine process.
    private func noteOwnEngineProcess() {
        let current = sampler.engineProcess?.key
        if engine.attachedDiskURL != nil {
            if let current, current != ownEngineKey { ownEngineKey = current }
        } else if let own = ownEngineKey, !sampler.processes.contains(where: { $0.key == own }) {
            ownEngineKey = nil
        }
    }

    var engineUsage: MachineStatsSampler.Usage? {
        sampler.engineProcess.flatMap { sampler.usage[$0.key] }
    }

    func usage(_ id: String) -> MachineStatsSampler.Usage? {
        existingSession(id)?.processKey.flatMap { sampler.usage[$0] }
    }

    var foreignProcesses: [VMProcess] { sampler.foreignProcesses }

    private func processesChanged() {
        noteOwnEngineProcess()
        for (id, session) in sessionTable {
            let key = sessionPaths[id].flatMap { sampler.process(forBundlePath: $0) }?.key
            if session.processKey != key { session.processKey = key }
        }
    }

    // MARK: - Session lifecycle hooks

    func sessionDidStart(_ session: MachineSession) {
        recount()
        // Own VM start: its XPC pid is new. Only while stats are shown: the sampler
        // re-discovers when it becomes active.
        if sampler.isActive { sampler.discover() }
        if session.spec.network.mode == .nat {
            if leaseWatcher != nil, let leases = lastLeases { session.leasesChanged(leases) }
            armLeaseWatcher()
        } else if session.spec.network.mode == .vmnet { refreshNetworks() }
        publishMachineNames()   // a vmnet reservation is known from the boot
    }

    func sessionDidStop(_ session: MachineSession) {
        recount()
        if !sessionTable.values.contains(where: { $0.isLive && $0.spec.network.mode == .nat }) {
            leaseWatcher?.cancel()
            leaseWatcher = nil
            lastLeases = nil
        }
        if session.spec.network.mode == .vmnet { refreshNetworks() }
        publishMachineNames()
    }

    /// Re-read `networks.json` off main; the newest read wins.
    private func refreshNetworks() {
        networksToken += 1
        let token = networksToken
        Task { [weak self] in
            let found = await Task.detached(priority: .userInitiated) { Self.readNetworks() }.value
            guard let self, token == self.networksToken else { return }
            self.adoptNetworks(found)
        }
    }

    nonisolated private static func readNetworks() -> [MachineNetwork] {
        (try? MachineNetworkStore.load())?.networks ?? []
    }

    private func adoptNetworks(_ found: [MachineNetwork]) {
        if found != networks { networks = found }
    }

    /// Re-count live sessions (a start, stop, or an install beginning or ending).
    func recount() {
        let n = sessionTable.values.filter(\.isLive).count
        if runningCount == 0, n > 0 { AppPresence.prepareBackgroundNotice() }
        if n != runningCount { runningCount = n }
        // The process's one App Nap activity, shared with the engine: a napped app process
        // throttles the VM queues the guests' devices complete on.
        AppActivity.shared.hold(.machines, n > 0)
    }

    /// Armed only while a NAT VM runs; the watcher delivers the current file at once.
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
        guard leaseWatcher != nil else { return }   // a delivery queued before the cancel
        lastLeases = leases
        for session in sessionTable.values where session.isLive { session.leasesChanged(leases) }
        publishMachineNames()
    }

    // MARK: - Named access (`<vm>.vm.velox.local`)

    /// Replace the name service's `.machines` map from what the sessions already know — the
    /// vmnet reservation or this run's lease. Called on the events that change it (start, stop,
    /// lease file change, list change); never on a timer (§8). One registry, one responder: the
    /// app's `NameService` (§10). Only live addresses: a previous boot's lease may be reused.
    /// Each VM answers by its name as a DNS label and by its id (`<id>.vm.velox.local`).
    private func publishMachineNames() {
        var addresses: [String: in_addr_t] = [:]
        for session in sessionTable.values {
            // Only a boot that returned: before it, no address is this run's (`leasesChanged`).
            guard session.startedAt != nil, let address = session.address, address.isLive,
                  IPv4Address(address.ip) != nil else { continue }
            addresses[session.id.lowercased()] = inet_addr(address.ip)
        }
        // The same ranking `dnsHostname` shows, so a shown name resolves to that VM.
        let machines = listedMachines()
        let listed = Set(machines.map { $0.id.lowercased() })
        let unlisted = sessionTable.values
            .filter { !listed.contains($0.id.lowercased()) }
            .sorted { $0.id < $1.id }
            .map { (id: $0.id, name: $0.name) }
        let map = MachineDNSName.publishedMap(machines: machines, addresses: addresses, unlisted: unlisted)
        guard map != publishedMachineNames else { return }
        publishedMachineNames = map
        engine.names.registry.update(map, source: .machines)
    }

    @ObservationIgnored private var publishedMachineNames: [String: in_addr_t] = [:]

    /// `<vm>.vm.velox.local` for a listed VM, as `MachineDNSName` resolves a shared label.
    /// Nil for a NIC that can never be published (`MachineDNSName.canPublish`).
    /// Nil unless the resolver file names our responder AND this process serves the port: while
    /// a `velox start` holds `names.lock` its registry answers, and VM names NXDOMAIN (§14).
    func dnsHostname(_ id: String) -> String? {
        guard engine.config.containerDNSNames, engine.containerDNS.resolver == .matches,
              engine.containerDNS.responderBound else { return nil }
        let key = id.lowercased()
        guard let nic = listings.first(where: { $0.id.lowercased() == key })?.spec?.network,
              MachineDNSName.canPublish(nic, networks: networks)
        else { return nil }
        return MachineDNSName.hostnames(listedMachines())[key]
    }

    /// Listed VMs in display order, as `MachineDNSName` ranks them.
    private func listedMachines() -> [(id: String, name: String)] {
        listings.compactMap { l in l.spec.map { (id: l.id, name: $0.name) } }
    }

    // MARK: - Actions

    /// Open a VM's window, starting nothing (§14: opening a window never starts a VM).
    func openWindow(_ id: String) {
        AppPresence.openMachine(id: id)
    }

    /// Open the New VM sheet in Settings' default VM folder.
    /// Already open: only bring it forward — a second New VM must not reset the draft.
    func beginNew() {
        if panel.prompt == .newMachine {
            AppPresence.openDashboard()
            return
        }
        panel.beginNew(folder: engine.config.machineFolderURL)
    }

    func start(_ id: String) async {
        guard let session = session(id) else { return }
        await session.start()
    }

    /// New VM sheet → bundle → boot (Linux) or install (macOS). Errors stay in the sheet.
    func createFromPanel() async {
        let spec: MachineSpec
        do { spec = try panel.makeSpec() } catch {
            panel.draftError = VeloxError.brief(error); return
        }
        let folder = panel.draftFolder
        let macSource = panel.macSource
        let provisioning = panel.provisioning
        do {
            _ = try await Task.detached { try MachineStore.create(spec, in: folder) }.value
        } catch {
            panel.draftError = VeloxError.brief(error); return
        }
        // Only the sheet this create came from: the user may have closed it while the bundle
        // was written, and a prompt opened since is not ours to close.
        if panel.prompt == .newMachine { panel.dismiss() }
        await reload()
        guard let session = session(spec.id) else { return }
        openWindow(spec.id)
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
            open.allowedContentTypes = [.ipsw]
            open.prompt = "Install"
            open.message = "Choose a restore image for “\(session.name)”"
            NSApp.activate()
            guard open.runModal() == .OK, let url = open.url else { return session }
            source = .ipsw(url)
        } else {
            source = .latest
        }
        openWindow(id)
        session.install(from: source, provisioning: nil)
        return session
    }

    func rename(_ id: String, to name: String) async {
        guard let listing = listing(id), var spec = listing.spec else { return }
        spec.name = MachineSpec.normalized(name)
        do { try spec.validate() } catch { panel.fail(VeloxError.brief(error)); return }
        let bundle = listing.bundle, newName = spec.name
        // updateSpec, not saveSpec: the VM may be running beside this write (§14).
        await commitListChange { _ = try bundle.updateSpec { $0.name = newName } }
    }

    /// Move the bundle to the Trash and drop the row (refused while it runs).
    func delete(_ id: String) async {
        guard listing(id)?.spec == nil || session(id)?.capabilities.delete.isAllowed == true else { return }
        await commitListChange { _ = try MachineStore.delete(id: id) }
    }

    /// Drop the row; the bundle stays where it is.
    func removeFromList(_ id: String) async {
        guard session(id)?.capabilities.removeFromList.isAllowed ?? true else { return }
        await commitListChange { _ = try MachineStore.remove(id: id) }
    }

    func resetList() async {
        await commitListChange { _ = try MachineStore.quarantineCorruptManifest() }
    }

    /// Run a list or bundle write off main; on success close the panel and re-list, on failure
    /// show it in the panel.
    private func commitListChange(_ work: @escaping @Sendable () throws -> Void) async {
        do { try await Task.detached { try work() }.value }
        catch { panel.fail(VeloxError.brief(error)); return }
        panel.dismiss()
        await reload()
    }

    func revealInFinder(_ id: String) {
        guard let listing = listing(id) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([listing.bundle.url])
    }

    // MARK: - Documents and links

    /// `.veloxvm` documents (Finder, drag onto the Dock icon) and `velox://vm/<id>` links
    /// (`velox vm open`). Each ends with the VM's window open.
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
                // A listing that read as missing (Put Back from the Trash, a drive re-plugged)
                // is back at this path: re-read it so the window doesn't open on "Not found".
                if hit.spec == nil { await reload() }
                openWindow(hit.id)
                continue
            }
            // The same path as Add Existing… (MachineFileActions.swift): a Finder copy of a
            // listed VM gets a new identity, a moved bundle repoints its row.
            if let id = await addExisting(url) {
                openWindow(id)
            } else {
                AppPresence.openDashboard()
            }
        }
    }

    // MARK: - Resume after relaunch

    /// VMs a logout or update suspended, to resume on the next launch. A per-user convenience
    /// in `UserDefaults`: losing it only leaves them suspended (Start resumes them). Written
    /// from the settle's background queues, so every read-modify-write holds `resumeLock`.
    nonisolated private static let resumeOnLaunchKey = "machines.resumeOnLaunch"
    nonisolated private static let resumeLock = Locked(())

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
    nonisolated private static let interruptedCopiesKey = "machines.interruptedCopies"

    /// Record each running Duplicate's target bundle. `MachineOperations.duplicate` writes to
    /// `availableURL(for: duplicateName(for: name))` next to its source, so the target is one
    /// of `<copy name>[ N].veloxvm` there that is unlisted, has `Disks/` and no `config.json`
    /// yet. Nothing matching: nothing recorded. The folder scan runs off main.
    func noteCopiesMayBeInterrupted() {
        let listed = Set(listings.map(\.comparablePath))
        let targets: [(dir: URL, base: String)] = MachineFileJobs.shared.busy.compactMap { id, kind in
            guard kind == .duplicating, let listing = listing(id), let name = listing.spec?.name
            else { return nil }
            return (listing.bundle.url.deletingLastPathComponent().standardizedFileURL,
                    MachineBundle.fileName(for: MachineOperations.duplicateName(for: name)))
        }
        guard !targets.isEmpty else { return }
        let generation = Self.copyRecordGeneration.withLock { $0 &+= 1; return $0 }
        Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            var paths: [String] = []
            for (dir, base) in targets {
                let items = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
                for url in items where url.pathExtension == MachineBundle.pathExtension {
                    let stem = url.deletingPathExtension().lastPathComponent
                    guard MachineBundle.isAvailableURLVariant(stem, of: base),
                          !listed.contains(Paths.comparablePath(url)),
                          Self.looksLikeInterruptedCopy(url, fm)
                    else { continue }
                    paths.append(url.standardizedFileURL.path)
                }
            }
            guard !paths.isEmpty else { return }
            // Under the lock: a `clearInterruptedCopies` (the copies finished) that ran during
            // the scan wins, so a finished copy is never left recorded.
            Self.copyRecordGeneration.withLock { current in
                guard current == generation else { return }
                UserDefaults.standard.set(paths, forKey: Self.interruptedCopiesKey)
            }
        }
    }

    /// Bumped by every note and clear of the copy records; orders the off-main write.
    nonisolated private static let copyRecordGeneration = Locked<UInt64>(0)

    /// A Duplicate's target before its last step: `Disks/` is a folder, `config.json` absent.
    nonisolated private static func looksLikeInterruptedCopy(_ url: URL, _ fm: FileManager) -> Bool {
        let bundle = MachineBundle(url: url)
        var isDir: ObjCBool = false
        return fm.fileExists(atPath: bundle.disksDirectory.path, isDirectory: &isDir) && isDir.boolValue
            && !fm.fileExists(atPath: bundle.configURL.path)
    }

    static func clearInterruptedCopies() {
        copyRecordGeneration.withLock { generation in
            generation &+= 1
            UserDefaults.standard.removeObject(forKey: interruptedCopiesKey)
        }
    }

    /// Launch: move what a Duplicate the last logout killed left behind to the Trash. Only the
    /// exact recorded folders, and each only while it is still unlisted, has `Disks/` but no
    /// `config.json` (Duplicate writes it last, so no usable bundle lacks it), and its `Disks/`
    /// was last changed before this launch — a create or Duplicate this process started since
    /// (this runs concurrently with the UI) is never taken for a leftover. The Trash, not an
    /// unlink: recoverable if the guess is ever wrong.
    func cleanUpInterruptedCopies(launchedAt: Date) async {
        guard UserDefaults.standard.object(forKey: Self.interruptedCopiesKey) != nil else { return }
        let records = UserDefaults.standard.stringArray(forKey: Self.interruptedCopiesKey) ?? []
        Self.clearInterruptedCopies()
        guard !records.isEmpty else { return }
        let paths = Set(records)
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
}
