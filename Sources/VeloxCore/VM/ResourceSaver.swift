import Foundation

/// Docker Desktop-style **Resource Saver**: once the engine has been idle for a configured
/// period, the front end **naps** it — stops the VM and keeps the Docker socket listening, and
/// the next client boots it again (`EngineNap.swift`). A nap ends everything in the VM, so
/// "idle" is strict: nothing active (paused/restarting count), no Docker-API work in flight, no
/// Docker event, and no stopped container dockerd would restart on boot.
///
/// Why a nap and not the memory balloon: on macOS 27 Virtualization.framework backs guest RAM
/// with shared-memory regions (64 × 128 MiB, `SM=SHM` in vmmap), and an inflated
/// `VZVirtioTraditionalMemoryBalloonDevice` frees none of it on the host — measured 7 GiB
/// ballooned (`nr_balloon_pages` 1,835,008) with the VM process unchanged at 3.7 GB RSS and
/// 0 reclaimable, across deflate/re-inflate cycles, compaction, minutes of hold and a simulated
/// memory-pressure notification. (On macOS 26.6 the same balloon took idle RSS 734 → 373 MB.)
/// A nap returns all of it.
///
/// **Event-driven**, not polled: it rides the Docker `/events` stream (the same in-process
/// VSOCK client the GUI uses) to learn the active-container count the moment it changes. The
/// only timer is the idle *countdown* — an inherent delay (you must wait the threshold),
/// re-armed on every event and parked while the engine isn't idle — not a status poll.
public final class ResourceSaver: @unchecked Sendable {
    /// A container dockerd would START when it boots, although it is not running now. A nap
    /// ends in a fresh dockerd, so napping with one of these would resurrect it on wake — a
    /// container the user stopped with `docker stop` coming back by itself.
    ///
    /// Mirrors moby's `RestartManager.ShouldRestart`: `always` restarts regardless of a manual
    /// stop; `on-failure` restarts a non-zero exit (a fresh daemon starts its retry count at 0).
    /// `unless-stopped` does not restart a container that is stopped — it was stopped by hand,
    /// or its restart manager would still be running it.
    public static func dockerdWouldRestart(policy: String?, exitCode: Int?) -> Bool {
        switch policy {
        case "always": return true
        case "on-failure": return (exitCode ?? 0) != 0
        default: return false
        }
    }

    /// Container states that hold live processes in the VM. A paused container is frozen in
    /// guest RAM and would be killed by a nap; `restarting` is a restart policy at work.
    public static func isActive(state: String) -> Bool {
        !["exited", "created", "dead"].contains(state)
    }

    private let docker: any DockerClientProtocol
    private let idleThreshold: TimeInterval
    private let queue = DispatchQueue(label: "dev.velox.resourcesaver")

    private let activity: ActivityCounter?
    private var task: Task<Void, Never>?
    private var coalescer: Coalescer?
    // All on `queue`: the last container verdict and whether the nap already fired (it fires
    // once; the front end then stops us, or calls `rearm()` if it declines).
    private var lastRunning = -1
    private var napFired = false
    private var stopped = false
    private var napCheck: Task<Void, Never>?
    /// The nap countdown: one timer, re-scheduled on every event — not one allocated per event.
    /// Parked at `.distantFuture` while the engine isn't idle.
    private var napTimer: DispatchSourceTimer?
    /// Bumped by everything that breaks the quiet; a confirmation commits only if it is unchanged.
    private var napGen: UInt64 = 0
    /// True while `confirmNap` runs. Its own requests flip the activity counter too, and must
    /// not count as activity — or every confirmation would cancel itself.
    private var confirming = false
    private let vetoLogged = Locked<Set<String>>([])

    /// The engine has been idle for the whole threshold — nothing running, nothing
    /// connected, no Docker events, and no stopped container dockerd would restart. The front
    /// end performs the nap (it owns the engine lifecycle). Fires at most once per saver.
    public var onNap: (@Sendable () -> Void)?

    /// - Parameters:
    ///   - idleMinutes: minutes of unbroken idle before `onNap` fires.
    ///   - activity: in-flight Docker-API work (`EngineRuntime.activity`); the countdown never
    ///     runs while it is busy.
    public init(docker: any DockerClientProtocol, idleMinutes: Int,
                activity: ActivityCounter? = nil) {
        self.docker = docker
        self.idleThreshold = TimeInterval(max(0, idleMinutes) * 60)
        self.activity = activity
    }

    private let seqLock = NSLock()
    private var evaluateSeq: UInt64 = 0
    private var committedSeq: UInt64 = 0

    public func start() {
        // Coalesce so a healthcheck / compose storm collapses to one container-count
        // read instead of a full `containers()` fetch per event (CLAUDE.md §8).
        let coalescer = Coalescer { [weak self] in await self?.evaluate() }
        self.coalescer = coalescer
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .distantFuture)
        t.setEventHandler { [weak self] in self?.napCountdownElapsed() }
        t.resume()
        queue.async { self.napTimer = t }
        // Each edge just re-evaluates, reading the counter live (`apiBusy`): edges can arrive
        // out of order, so their direction is never trusted.
        activity?.setOnChange { [weak self] in
            guard let saver = self else { return }
            saver.queue.async { if !saver.confirming { saver.rearmNapCountdown() } }
        }
        task = Task { [weak self] in
            var backoff = ReconnectBackoff()
            while !Task.isCancelled {
                guard let self else { return }
                backoff.passBegan()
                await self.evaluate()                       // current state on (re)connect
                for await event in self.docker.events() {
                    if Task.isCancelled { return }
                    if event.type == nil || event.type == "container" { coalescer.trigger() }
                    // A nap waits for the engine to be QUIET, not just container-free: an image
                    // pull, a volume or network change, a build — any event restarts the wait.
                    self.queue.async { self.rearmNapCountdown() }
                }
                if Task.isCancelled { return }
                try? await Task.sleep(for: backoff.delayAfterPass())   // back off, reconnect
            }
        }
    }

    /// Stop watching. A stopped saver never naps.
    public func stop() {
        coalescer?.cancel()
        coalescer = nil
        task?.cancel()
        task = nil
        activity?.setOnChange(nil)
        queue.async {
            self.napTimer?.cancel()
            self.napTimer = nil
            self.napCheck?.cancel()
            self.napCheck = nil
            self.stopped = true   // a stopped saver never naps, and `rearm()` can't revive it
        }
    }

    /// The front end declined the nap `onNap` asked for (a Docker request got in at the
    /// last moment, or the engine was busy with something else). Count down again from zero —
    /// without this the saver had fired its one nap and never tried again.
    public func rearm() {
        queue.async {
            guard !self.stopped else { return }
            self.napFired = false
            self.rearmNapCountdown()
        }
    }

    /// Docker-API work in flight right now. Read live, never cached — see `ActivityCounter`.
    private var apiBusy: Bool { activity?.isBusy ?? false }

    /// Read the running-container count, then apply on `queue`.
    ///
    /// Serialized by `evaluateSeq`, not just by the coalescer: `Coalescer` clears its pending
    /// slot *before* running the action, and the on-(re)connect `evaluate()` runs from a
    /// different Task entirely, so two reads overlap whenever `containers()` takes longer than
    /// the coalescing delay — routine over VSOCK during a `compose up`. The `queue.async` hop
    /// then commits by *completion* order, so a stale `running: 0` could land last while a
    /// container is actually running and arm the idle countdown under a live workload. Same hazard `DockerEventsWatcher` solves with `reconcileLock`.
    private func evaluate() async {
        let seq = nextEvaluateSeq()
        // nil = daemon not reachable; leave the current verdict untouched.
        guard let containers = try? await docker.containers() else { return }
        // Paused/restarting containers count too: they live in the VM.
        let running = containers.lazy.filter { Self.isActive(state: $0.state) }.count
        queue.async { [weak self] in
            guard let self, self.commitEvaluate(seq) else { return }   // a newer read won
            self.apply(running: running)
        }
    }

    /// Monotonic ticket for each `evaluate()` read. Synchronous helpers so the lock is never
    /// held across an `await`.
    private func nextEvaluateSeq() -> UInt64 {
        seqLock.lock(); defer { seqLock.unlock() }
        evaluateSeq &+= 1
        return evaluateSeq
    }

    /// True if `seq` is still the newest read to have been issued — i.e. this result is not
    /// stale. Also records it so an older in-flight read can't win later.
    private func commitEvaluate(_ seq: UInt64) -> Bool {
        seqLock.lock(); defer { seqLock.unlock() }
        guard seq > committedSeq else { return false }
        committedSeq = seq
        return true
    }

    // MARK: - private (all on `queue`)

    private func apply(running: Int) {
        lastRunning = running
        rearmNapCountdown()
    }

    // MARK: - nap (all on `queue`)

    /// (Re)start the nap countdown from zero if the engine is idle right now, or cancel it if
    /// not. Every activity edge and every Docker event comes through here, so the countdown
    /// measures an unbroken quiet stretch.
    private func rearmNapCountdown() {
        guard !napFired, !stopped else { return }
        napGen &+= 1
        let idle = lastRunning == 0 && !apiBusy
        napTimer?.schedule(deadline: idle ? .now() + max(idleThreshold, 1) : .distantFuture)
    }

    private func napCountdownElapsed() {
        guard !napFired, !stopped, !confirming else { return }
        napTimer?.schedule(deadline: .distantFuture)
        confirming = true
        let gen = napGen
        napCheck = Task { await self.confirmNap(gen) }
    }

    /// The countdown ran out: confirm from a fresh list (never a cached verdict) that nothing
    /// is active and nothing would be resurrected by a fresh dockerd, then nap — unless anything
    /// broke the quiet while this ran (`gen`). A veto or an unreachable daemon waits for the next
    /// event to re-arm; nothing retries on a timer.
    private func confirmNap(_ gen: UInt64) async {
        let verdict = await napVerdict()
        queue.async { [weak self] in
            guard let self else { return }
            self.confirming = false
            guard verdict, gen == self.napGen, !self.napFired, !self.stopped,
                  self.lastRunning == 0, !self.apiBusy else { return }
            self.napFired = true
            Log.info("resource saver: idle for \(Int(self.idleThreshold / 60)) min — stopping the engine")
            self.onNap?()
        }
    }

    private func napVerdict() async -> Bool {
        guard let containers = try? await docker.containers(),
              !containers.contains(where: { Self.isActive(state: $0.state) }) else { return false }
        for c in containers {
            guard !Task.isCancelled, let info = try? await docker.inspectContainer(c.id) else { return false }
            let policy = info.hostConfig.restartPolicy?.name
            if Self.dockerdWouldRestart(policy: policy, exitCode: info.state?.exitCode) {
                if vetoLogged.withLock({ $0.insert(c.id).inserted }) {
                    Log.info("resource saver: engine kept running — \(c.displayName) has restart "
                             + "policy \(policy ?? "?") and would restart with the engine")
                }
                return false
            }
        }
        return true
    }
}
