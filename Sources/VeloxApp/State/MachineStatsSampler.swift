import AppKit
import Foundation
import Observation
import VeloxCore

/// CPU and memory of every VZ VM process on this Mac — Velox's own VMs, the Docker engine and
/// other apps' VMs — for the Virtual Machines table and the menu bar's VMs tab.
///
/// **A visible-only measurement, not a poll for state.** There is no push for another process's
/// CPU time, so a ~1 Hz `proc_pid_rusage` of the *known* pids runs — only while a view retains
/// the sampler (`View.retaining`, the shared `RetainGate`, §10) and at least one pid is known.
/// Off screen, nothing ticks.
///
/// **Which pids exist is event-driven** (§8). Discovery (`VMProcessProbe.discover`: one pid
/// scan, plus an fd scan per *new* process) runs on: the first retain, app activation, a new
/// VZ process appearing (KVO on `NSWorkspace.runningApplications` — S4; `didLaunchApplication`
/// never fires for XPC services), one of our VMs starting, and Refresh. Never on the tick. A
/// process leaving is its own event: one `DispatchSource` exit watch per process. A service
/// name that resolves late is its own event too: KVO on that app's `localizedName`. The tick
/// measures; it never discovers or names.
///
/// **A young unclassified process is pending, not "Other".** The appearance KVO fires before
/// VZ hands the new process its disks, so its first fd scan finds no owner — an engine start,
/// a Velox VM boot, a UTM VM. Such a process stays in `processes` (exit watch, stats) but gets
/// no Other Apps row; one bounded re-discovery on a backoff re-classifies it
/// (`VMClassificationSettle`) and ends with its window.
@MainActor
@Observable
final class MachineStatsSampler: Retainable {
    struct Usage: Equatable {
        /// 100 = one full core.
        var cpuPercent: Double
        /// `ri_phys_footprint` — what Activity Monitor's Memory column shows (S4).
        var memoryBytes: UInt64
    }

    /// Every VZ VM process, sorted by pid. Includes other users' (no stats: EPERM).
    private(set) var processes: [VMProcess] = []
    /// `processes` by key, for per-cell lookups.
    private var processIndex: [VMProcessKey: VMProcess] = [:]
    /// Same-user processes still waiting for VZ to hand them their disks
    /// (`VMClassificationSettle.isPending`): kept out of the Other Apps rows until classified
    /// or aged out.
    private(set) var pendingKeys: Set<VMProcessKey> = []
    /// Other apps' VMs as rows, rebuilt only when processes, names or the context change.
    private var foreignRows: [VMProcessKey: ForeignMachine] = [:]
    /// Latest sample per process. Published at most once per tick.
    private(set) var usage: [VMProcessKey: Usage] = [:]
    /// `NSRunningApplication.localizedName` per other app's VM — "Virtual Machine Service for
    /// <creator> (<label>)". Display only, never classification (S4: it is localized). At the
    /// KVO insertion it is still the bare bundle id, so an unresolved name is re-read on each
    /// discovery (at most `nameAttemptCap` times) and on KVO of that app's `localizedName`;
    /// until then the row keeps its path name.
    @ObservationIgnored private var serviceNames: [VMProcessKey: String] = [:]
    /// The owner context the last discovery classified with. Row naming reads its `tartHome`
    /// so it can never disagree with classification about where Tart VMs live (§10). Nil
    /// before the first discovery — when there are no rows to name either.
    @ObservationIgnored private var ownerContext: VMOwnerContext?

    /// The controller's hook: re-match sessions and rows after the set changed.
    @ObservationIgnored var onProcessesChanged: (@MainActor () -> Void)?

    @ObservationIgnored private var gate: RetainGate!
    @ObservationIgnored private var tick: Task<Void, Never>?
    /// The one scheduled re-discovery for pending processes (`scheduleSettle`).
    @ObservationIgnored private var settle: Task<Void, Never>?
    @ObservationIgnored private var settleDue: Date?
    @ObservationIgnored private var raw: [VMProcessKey: VMProcessUsage] = [:]
    @ObservationIgnored private var exitWatches: [VMProcessKey: ProcessExitWatch] = [:]
    @ObservationIgnored private var appsObservation: NSKeyValueObservation?
    @ObservationIgnored private var activationObserver: NSObjectProtocol?
    @ObservationIgnored private var nameAttempts: [VMProcessKey: Int] = [:]
    /// KVO on `localizedName`, one per other app's VM whose name hasn't resolved yet.
    @ObservationIgnored private var nameObservations: [VMProcessKey: NameWatch] = [:]

    /// A `localizedName` KVO together with the app it observes. KVO does not retain the
    /// observed object, and an `NSRunningApplication` freed with an observer still registered
    /// crashes the next LaunchServices update for that pid (seen on an engine restart), so the
    /// watch owns the app and drops the observation first.
    private final class NameWatch {
        let app: NSRunningApplication
        let observation: NSKeyValueObservation
        init(app: NSRunningApplication, observation: NSKeyValueObservation) {
            self.app = app
            self.observation = observation
        }
        func invalidate() { observation.invalidate() }
        deinit { observation.invalidate() }   // before `app` can go
    }
    private let nameAttemptCap = 10
    @ObservationIgnored private var discovering = false
    /// `Paths.comparablePath` of each Velox VM process's bundle, from the last discovery.
    @ObservationIgnored private var bundlePaths: [VMProcessKey: String] = [:]
    /// `bundlePaths` reversed (first process by pid wins), for `process(forBundlePath:)`.
    @ObservationIgnored private var bundleKeys: [String: VMProcessKey] = [:]
    @ObservationIgnored private var rediscover = false
    @ObservationIgnored private let exitQueue = DispatchQueue(label: "dev.velox.vm.exits")

    /// Nothing runs until the first retain or `discover()`.
    init() {
        gate = RetainGate(
            onActive: { [weak self] in self?.becameActive() },
            onIdle: { [weak self] in self?.becameIdle() })
        // The measuring retains' grace ended: stop the tick (a presence retain may hold `gate`).
        measureGate = RetainGate(
            onActive: {},
            onIdle: { [weak self] in self?.updateTick() })
    }

    var isActive: Bool { gate.isActive }

    /// What a retain wants: every VM measured, only Velox's own (the engine and Velox VMs —
    /// the menu bar's VMs tab), or presence only — the process list kept current (triggers
    /// armed, discovery run) with nothing sampled, for `engineRunsElsewhere` in the sidebar and
    /// the menu-bar header. A presence-only retain adds no 1 Hz tick.
    enum Scope: Hashable { case all, velox, presence }

    /// Outstanding retains by scope. Two `RetainGate`s hold the totals and their grace:
    /// `gate` (any retain: triggers armed, discovery) and `measureGate` (measuring retains:
    /// the tick), so a presence retain never keeps the tick alive and a pane switch inside the
    /// grace neither stops the tick nor drops the baselines.
    struct Retains: Equatable {
        private(set) var counts: [Scope: Int] = [:]
        /// The measured scope of the last retain set that had one, kept through
        /// `measureGate`'s grace.
        private var lingering: Scope?

        mutating func add(_ scope: Scope) {
            counts[scope, default: 0] += 1
            if let held { lingering = held }
        }

        mutating func remove(_ scope: Scope) {
            counts[scope] = max(0, counts[scope, default: 0] - 1)
            if let held { lingering = held }
        }

        /// Any retain at all: the discovery triggers are armed (before `gate`'s grace).
        var isArmed: Bool { counts.values.contains { $0 > 0 } }

        /// The widest measured scope a held retain asks for.
        var held: Scope? {
            if counts[.all, default: 0] > 0 { return .all }
            if counts[.velox, default: 0] > 0 { return .velox }
            return nil
        }

        /// What is measured: the held scope, else the last one while `measuring`
        /// (`measureGate` still in its grace), else nothing — presence only, or idle.
        func measured(measuring: Bool) -> Scope? { held ?? (measuring ? lingering : nil) }

        /// The one rule for which processes are measured (tick, sample, baselines).
        func measures(isVelox: Bool, isOtherUser: Bool, measuring: Bool) -> Bool {
            guard !isOtherUser, let scope = measured(measuring: measuring) else { return false }
            return scope == .all || isVelox
        }
    }

    @ObservationIgnored private var retains = Retains()
    @ObservationIgnored private var measureGate: RetainGate!

    private var measuredScope: Scope? { retains.measured(measuring: measureGate.isActive) }

    private func isMeasured(_ process: VMProcess) -> Bool {
        retains.measures(isVelox: process.owner.isVelox, isOtherUser: process.isOtherUser,
                         measuring: measureGate.isActive)
    }

    func retain() { retain(scope: .all) }
    func release() { release(scope: .all) }

    func retain(scope: Scope) {
        let before = measuredScope
        retains.add(scope)
        gate.retain()
        if scope != .presence { measureGate.retain() }
        scopeChanged(from: before)
    }

    func release(scope: Scope) {
        let before = measuredScope
        retains.remove(scope)
        gate.release()
        if scope != .presence { measureGate.release() }
        scopeChanged(from: before)
    }

    /// Widened or narrowed while already active: name the foreign VMs the narrow scope
    /// skipped, and start or stop the tick now rather than at the next discovery.
    private func scopeChanged(from before: Scope?) {
        let now = measuredScope
        guard now != before, gate.isActive else { return }
        if now == .all {
            resolveServiceNames(in: processes)
            rebuildForeignRows()
        }
        updateTick()
    }

    /// A `Retainable` handle for `View.retaining` that retains with `scope`.
    func retainer(_ scope: Scope) -> ScopedRetain {
        if let existing = retainers[scope] { return existing }
        let made = ScopedRetain(self, scope)
        retainers[scope] = made
        return made
    }
    @ObservationIgnored private var retainers: [Scope: ScopedRetain] = [:]

    /// One sampler retain with a scope (stable per scope, so a view's keep-alive keeps its id).
    final class ScopedRetain: Retainable {
        private weak var sampler: MachineStatsSampler?
        private let scope: Scope
        fileprivate init(_ sampler: MachineStatsSampler, _ scope: Scope) {
            self.sampler = sampler
            self.scope = scope
        }
        func retain() { sampler?.retain(scope: scope) }
        func release() { sampler?.release(scope: scope) }
    }

    // MARK: - Activity

    private func becameActive() {
        armTriggers()
        discover()
        updateTick()
    }

    private func becameIdle() {
        cancelSettle()
        updateTick()
        disarmAppearanceTrigger()
        if let activationObserver { NotificationCenter.default.removeObserver(activationObserver) }
        activationObserver = nil
    }

    private func armTriggers() {
        if activationObserver == nil {
            activationObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.discover() }
            }
        }
        if appsObservation == nil { appsObservation = Self.observeAppearances(self) }
    }

    private func disarmAppearanceTrigger() {
        appsObservation?.invalidate()
        appsObservation = nil
    }

    /// KVO on `runningApplications`: a VZ XPC service in the insertions triggers a discovery.
    /// The change handler runs on whatever thread AppKit posts from, so it is formed
    /// nonisolated (S7) and hops to main with a Bool only.
    nonisolated private static func observeAppearances(_ sampler: MachineStatsSampler)
        -> NSKeyValueObservation {
        NSWorkspace.shared.observe(\.runningApplications, options: [.new]) { [weak sampler] _, change in
            let appeared = (change.newValue ?? []).contains {
                $0.bundleIdentifier == VMProcessProbe.serviceBundleID
            }
            guard appeared else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { sampler?.discover() }
            }
        }
    }

    // MARK: - Discovery

    /// Re-scan for VZ processes. Coalesced: a request during a scan runs one more scan after.
    func discover() {
        guard !discovering else { rediscover = true; return }
        discovering = true
        let previous = Dictionary(processes.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        Task { [weak self] in
            let (found, context, paths, keys) = await Task.detached(priority: .utility) {
                let context = VMOwnerContext.current()
                let found = VMProcessProbe.discover(previous: previous, context: context)
                // Resolved here, off main, once per discovery: `process(forBundlePath:)` is a
                // string compare called from view bodies.
                var paths: [VMProcessKey: String] = [:], keys: [String: VMProcessKey] = [:]
                for process in found {
                    if case .veloxMachine(let p) = process.owner {
                        let path = Paths.comparablePath(URL(fileURLWithPath: p, isDirectory: true))
                        paths[process.key] = path
                        if keys[path] == nil { keys[path] = process.key }
                    }
                }
                return (found, context, paths, keys)
            }.value
            guard let self else { return }
            self.discovering = false
            self.ownerContext = context
            self.bundlePaths = paths
            self.bundleKeys = keys
            self.adopt(found)
            if self.rediscover { self.rediscover = false; self.discover() }
        }
    }

    private func adopt(_ found: [VMProcess]) {
        let keys = Set(found.map(\.key))
        for (key, watch) in exitWatches where !keys.contains(key) {
            watch.cancel()
            exitWatches[key] = nil
        }
        for process in found where exitWatches[process.key] == nil {
            exitWatches[process.key] = Self.watchExit(process.key, queue: exitQueue, sampler: self)
        }
        raw = raw.filter { keys.contains($0.key) }
        let kept = usage.filter { keys.contains($0.key) }
        if kept.count != usage.count { usage = kept }
        let pending = Set(found.filter { VMClassificationSettle.isPending($0, now: Date()) }.map(\.key))
        if pending != pendingKeys { pendingKeys = pending }
        if measuredScope == .all { resolveServiceNames(in: found) }
        let changed = found != processes
        if changed {
            processes = found
            processIndex = Dictionary(found.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        }
        rebuildForeignRows()
        if changed { onProcessesChanged?() }
        updateTick()
        scheduleSettle()
    }

    /// Arm the one re-discovery the pending processes need next, or end it when none is
    /// pending. Re-armed by the `adopt` it triggers, so the backoff walks itself to the window.
    private func scheduleSettle() {
        guard gate.isActive, !pendingKeys.isEmpty,
              let delay = VMClassificationSettle.nextDelay(
                processes.filter { pendingKeys.contains($0.key) }, now: Date())
        else { cancelSettle(); return }
        // Keep an armed one that fires no later than needed (it re-arms after its discovery);
        // a new arrival due sooner than an older process's slow tail replaces it.
        let due = Date().addingTimeInterval(delay)
        if settle != nil, let settleDue, settleDue <= due { return }
        cancelSettle()
        settleDue = due
        settle = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay), tolerance: .milliseconds(50))
            guard !Task.isCancelled, let self else { return }
            self.settle = nil
            self.settleDue = nil
            self.discover()
        }
    }

    private func cancelSettle() {
        settle?.cancel()
        settle = nil
        settleDue = nil
    }

    nonisolated private static func watchExit(_ key: VMProcessKey, queue: DispatchQueue,
                                              sampler: MachineStatsSampler) -> ProcessExitWatch {
        VMProcessProbe.watchExit(key, queue: queue) { [weak sampler] key in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { sampler?.exited(key) }
            }
        }
    }

    private func exited(_ key: VMProcessKey) {
        exitWatches[key] = nil
        if let path = bundlePaths.removeValue(forKey: key), bundleKeys[path] == key {
            bundleKeys[path] = bundlePaths.filter { $0.value == path }.map(\.key).min { $0.pid < $1.pid }
        }
        raw[key] = nil
        usage[key] = nil
        serviceNames[key] = nil
        nameAttempts[key] = nil
        nameObservations.removeValue(forKey: key)?.invalidate()
        if pendingKeys.remove(key) != nil, pendingKeys.isEmpty { cancelSettle() }
        let remaining = processes.filter { $0.key != key }
        guard remaining.count != processes.count else { return }
        processes = remaining
        processIndex[key] = nil
        rebuildForeignRows()
        onProcessesChanged?()
        updateTick()
    }

    // MARK: - Tick

    /// Run the ~1 Hz sample exactly while retained with something to measure.
    private func updateTick() {
        let wanted = isActive && processes.contains(where: isMeasured)
        if wanted, tick == nil {
            sample()
            tick = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1), tolerance: .milliseconds(250))
                    guard !Task.isCancelled else { return }
                    self?.sample()
                }
            }
        } else if !wanted, let running = tick {
            running.cancel()
            tick = nil
            raw.removeAll()
            if !usage.isEmpty { usage.removeAll() }
        }
    }

    private func sample() {
        // Out of scope = not measured: drop its baseline too, so the first reading after the
        // scope widens again is a fresh one-tick delta, not an average over the whole gap.
        func inScope(_ key: VMProcessKey) -> Bool { processIndex[key].map(isMeasured) ?? false }
        raw = raw.filter { inScope($0.key) }
        var next = usage.filter { inScope($0.key) }
        for process in processes where isMeasured(process) {
            guard let now = VMProcessProbe.usage(process.pid) else { continue }
            let cpu = raw[process.key].map { VMProcessProbe.cpuPercent(from: $0, to: now) }
            raw[process.key] = now
            guard let cpu else { continue }   // first reading: no delta yet
            next[process.key] = Usage(cpuPercent: cpu, memoryBytes: now.footprintBytes)
        }
        if next != usage { usage = next }
    }

    // MARK: - Service names

    /// Fill `serviceNames` for other apps' VMs whose name hasn't resolved yet. Runs on
    /// discovery only. A handful of LaunchServices lookups, only for pids still unnamed —
    /// resolved ones are never re-read, and one that stays unresolved stops being retried here
    /// after `nameAttemptCap` tries. A still-unresolved one gets a `localizedName` KVO, so its
    /// late name arrives as an event instead of being re-read on a timer (§8).
    private func resolveServiceNames(in found: [VMProcess]) {
        // Only other apps' VMs are named: a pending process that turned out to be Velox's
        // (the engine, a Velox VM) drops its name state like one that left.
        let foreign = Set(found.filter { !$0.owner.isVelox }.map(\.key))
        var next = serviceNames.filter { foreign.contains($0.key) }
        nameAttempts = nameAttempts.filter { foreign.contains($0.key) }
        for (key, observation) in nameObservations where !foreign.contains(key) {
            observation.invalidate()
            nameObservations[key] = nil
        }
        for process in found where !process.owner.isVelox {
            if Self.isResolved(next[process.key]) { continue }
            let tries = nameAttempts[process.key, default: 0]
            guard tries < nameAttemptCap else { continue }
            nameAttempts[process.key] = tries + 1
            guard let app = NSRunningApplication(processIdentifier: process.pid),
                  app.bundleIdentifier == VMProcessProbe.serviceBundleID else { continue }
            if let name = app.localizedName, !name.isEmpty { next[process.key] = name }
            if Self.isResolved(next[process.key]) {
                nameObservations.removeValue(forKey: process.key)?.invalidate()
            } else if nameObservations[process.key] == nil {
                nameObservations[process.key] = Self.observeName(of: app, key: process.key, sampler: self)
            }
        }
        if next != serviceNames { serviceNames = next }
    }

    /// A real service name, not the bare bundle id LaunchServices reports at first.
    nonisolated private static func isResolved(_ name: String?) -> Bool {
        guard let name, !name.isEmpty else { return false }
        return name != VMProcessProbe.serviceBundleID
    }

    /// KVO on one app's `localizedName`. The handler runs on whatever thread AppKit posts from,
    /// so it is formed nonisolated (S7) and hops to main with the String only.
    nonisolated private static func observeName(of app: NSRunningApplication, key: VMProcessKey,
                                                sampler: MachineStatsSampler) -> NameWatch {
        NameWatch(app: app, observation: app.observe(\.localizedName, options: [.new]) { [weak sampler] _, change in
            guard let name = change.newValue ?? nil, isResolved(name) else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { sampler?.nameResolved(key, name) }
            }
        })
    }

    private func nameResolved(_ key: VMProcessKey, _ name: String) {
        nameObservations.removeValue(forKey: key)?.invalidate()
        guard processIndex[key] != nil, serviceNames[key] != name else { return }
        serviceNames[key] = name
        rebuildForeignRows()
    }

    /// Re-derive the Other Apps rows. Published only when one actually changed.
    private func rebuildForeignRows() {
        var next: [VMProcessKey: ForeignMachine] = [:]
        for process in processes where !process.owner.isVelox && !pendingKeys.contains(process.key) {
            next[process.key] = ForeignMachines.row(process, serviceName: serviceNames[process.key],
                                                    tartHome: tartHome)
        }
        if next != foreignRows { foreignRows = next }
    }

    // MARK: - Lookups

    func process(_ key: VMProcessKey) -> VMProcess? { processIndex[key] }

    /// One other app's VM as its row shows it.
    func foreignMachine(_ key: VMProcessKey) -> ForeignMachine? { foreignRows[key] }

    /// The process running the Velox bundle whose `Paths.comparablePath` is `path`
    /// (`MachineListing.comparablePath`). Both sides were resolved off main: no filesystem
    /// access, no scan.
    func process(forBundlePath path: String) -> VMProcess? {
        bundleKeys[path].flatMap { processIndex[$0] }
    }

    /// The Docker engine's VM process (this app's, or `velox start`'s).
    var engineProcess: VMProcess? {
        processes.first { $0.owner == .veloxEngine }
    }

    /// Where Tart keeps its VMs, as the last discovery classified them.
    private var tartHome: String? { ownerContext?.tartHome }

    /// Other apps' VMs (UTM, Tart, …): read-only rows. A pending process is not one yet.
    var foreignProcesses: [VMProcess] {
        processes.filter { !$0.owner.isVelox && !pendingKeys.contains($0.key) }
    }
}
