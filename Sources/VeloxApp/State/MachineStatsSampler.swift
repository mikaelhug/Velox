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
    }

    var isActive: Bool { gate.isActive }

    /// What a retain wants measured: every VM, or only Velox's own (the menu bar's VMs tab).
    enum Scope { case all, veloxMachines }

    /// Retains of `.all`. While none is held, other apps' VMs are neither sampled nor named.
    @ObservationIgnored private var allRetains = 0
    private var scope: Scope { allRetains > 0 ? .all : .veloxMachines }

    func retain() { retain(scope: .all) }
    func release() { release(scope: .all) }

    func retain(scope: Scope) {
        if scope == .all {
            allRetains += 1
            // Widened while already active: name the foreign VMs the narrow scope skipped.
            if allRetains == 1, gate.isActive {
                resolveServiceNames(in: processes)
                rebuildForeignRows()
                updateTick()
            }
        }
        gate.retain()
    }

    func release(scope: Scope) {
        if scope == .all { allRetains -= 1 }
        gate.release()
        if scope == .all, allRetains == 0, gate.isActive { updateTick() }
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
        if scope == .all { resolveServiceNames(in: found) }
        let changed = found != processes
        if changed {
            processes = found
            processIndex = Dictionary(found.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        }
        rebuildForeignRows()
        if changed { onProcessesChanged?() }
        updateTick()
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
        let all = scope == .all
        let wanted = isActive && processes.contains { !$0.isOtherUser && (all || $0.owner.isVeloxMachine) }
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
        let all = scope == .all
        var next = all ? usage : usage.filter { processIndex[$0.key]?.owner.isVeloxMachine == true }
        for process in processes where !process.isOtherUser && (all || process.owner.isVeloxMachine) {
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
        let keys = Set(found.map(\.key))
        var next = serviceNames.filter { keys.contains($0.key) }
        nameAttempts = nameAttempts.filter { keys.contains($0.key) }
        for (key, observation) in nameObservations where !keys.contains(key) {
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
        for process in processes where !process.owner.isVelox {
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

    /// Other apps' VMs (UTM, Tart, …): read-only rows.
    var foreignProcesses: [VMProcess] {
        processes.filter { !$0.owner.isVelox }
    }
}

private extension VMOwner {
    var isVeloxMachine: Bool {
        if case .veloxMachine = self { return true }
        return false
    }
}
