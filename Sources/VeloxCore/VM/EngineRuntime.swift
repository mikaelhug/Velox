import Foundation

/// The engine plumbing both front ends (the `velox` CLI and the GUI's
/// `EngineController`) wire identically around a started VM: the Docker-API unix-socket
/// proxy, published-port forwarders (TCP + UDP, privileged ports via the porthelper),
/// the events watcher feeding them, direct named access (the `.engine` names in the shared
/// `NameService` + host routes),
/// clock sync, and the async VZNAT conduit-pool fast path.
///
/// Exists so a fix to this critical path lands ONCE — the CLI and GUI previously
/// duplicated ~150 lines of this wiring and drifted (the CLI never stopped the conduit
/// pool). Front-end-specific pieces stay outside: ResourceSaver (the GUI re-arms it on
/// settings changes), the GUI's resource/stats stores, the console pipe, and the CLI's
/// context binding.
///
/// Lifecycle: create after the VM is running, `start()` once, `stop()` on engine
/// shutdown (idempotent — both the explicit-stop and crash paths may call it).
public final class EngineRuntime: @unchecked Sendable {
    /// The in-process Docker API client (persistent VSOCK connections, straight to
    /// dockerd). Front ends use it for dashboards, resource savers, readiness.
    public let docker: DockerClient
    /// Docker-API work in flight — external clients on the socket plus in-process requests.
    /// Resource Saver's nap waits for it to go quiet (see `EngineNap.swift`).
    public let activity = ActivityCounter()

    private let manager: VMManager
    private let bridge: VsockBridge
    private let proxy: DockerSocketProxy
    private let portHelper: PortHelperManager
    private let forwarder: PortForwarder
    private let udpForwarder: UDPForwarder
    private let endpoints: PublishedEndpoints
    private let namedRouter: NamedAccessRouter
    /// The process's one name service — NOT owned: it outlives this runtime (a napping engine
    /// still answers NXDOMAIN), so `stop()` only clears the `.engine` names.
    private let names: NameService
    /// The "Container DNS names" setting, read when the resolver file is reconciled.
    private let containerDNSNames: @Sendable () -> Bool
    private let watcher: DockerEventsWatcher
    private let clockSync: ClockSync
    private let forwardingGuard: ForwardingGuard
    /// Host file changes → guest inotify for bind mounts (`VELOX_FILE_EVENTS=0` disables).
    private let fileEvents: FileEventBridge?
    /// Set by the async gateway-probe task once the fast path is up; guarded by `lock`
    /// because `stop()` can race the probe.
    private var conduitPool: ConduitPool?
    /// The async gateway-probe task, so `stop()` can cancel it. Unowned, it kept running
    /// past a stop and its tail re-armed named access on a dead engine. Guarded by `lock`.
    private var probeTask: Task<Void, Never>?
    private var stopped = false
    /// Idle stop: the Docker socket has left the proxy (`releaseDockerSocketIfIdle`); `stop()`
    /// must not stop or unlink it. Guarded by `lock`.
    private var dockerSocketReleased = false
    /// The released listener until `EngineNap.stop` claims it. A `stop()` that finds it still
    /// here closes it and removes the path — it is the only owner left. Guarded by `lock`.
    private var releasedListener: Int32?
    /// Fired once the boot probe's `applyResolver` has run (whatever its outcome): the probe may
    /// have just installed the porthelper and written the resolver file, and the GUI's status
    /// would otherwise stay stale until something else re-read it. Set before `start()`.
    private var resolverAppliedHandler: (@Sendable () -> Void)?
    private let lock = NSLock()

    /// - Parameters:
    ///   - names: the process-wide name service the watcher feeds (`.engine` source).
    ///   - containerDNSNames: whether `/etc/resolver/velox.local` should exist. Off ⇒ the
    ///     resolver file is removed instead of written; routes and ports are unaffected.
    ///     Defaults to the saved setting, read at the probe (so a CLI `velox start` honours a
    ///     `velox dns off` — never a hard-coded `true`, which re-added the file on every boot).
    public init(manager: VMManager, publish: PublishBind = .wildcard,
                names: NameService = .shared,
                containerDNSNames: @escaping @Sendable () -> Bool = { VeloxConfig.load().containerDNSNames }) {
        self.manager = manager
        self.names = names
        self.containerDNSNames = containerDNSNames
        let bridge = VsockBridge(manager: manager, activity: activity)
        self.bridge = bridge
        proxy = DockerSocketProxy(
            socketPath: Paths.dockerSocket.path,
            guestPort: VsockPort.docker,
            bridge: bridge)
        docker = DockerClient(manager: manager, activity: activity)
        // Published ports: one listener per `-p` port on the configured host address
        // (all interfaces by default, like Docker), reverse-forwarded to the guest.
        // Privileged ports (<1024) come pre-bound from the root helper.
        let helper = PortHelperManager()
        portHelper = helper
        // Direct-dial endpoint map: the watcher fills it; the conduit pool and both forwarders'
        // vsock relays read it.
        let endpoints = PublishedEndpoints()
        self.endpoints = endpoints
        let fwd = PortForwarder(bridge: bridge, privilegedBinder: helper, publish: publish,
                                endpoints: endpoints)
        forwarder = fwd
        let udp = UDPForwarder(manager: manager, privilegedBinder: helper, publish: publish,
                               endpoints: endpoints)
        udpForwarder = udp
        // Direct (named) container access: the watcher fills name→IP for the shared loopback
        // DNS responder and surfaces bridge subnets, which the router routes to the
        // guest via the porthelper. Gated on the one-time grant; inert if declined.
        let router = NamedAccessRouter(helper: helper)
        namedRouter = router
        watcher = DockerEventsWatcher(
            docker: docker,
            onPorts: helper.reconciler(
                tcp: { fwd.reconcile($0) },
                udp: { udp.reconcile($0) }),
            endpoints: endpoints,
            names: names.registry,
            onSubnets: { router.update(subnets: $0) })
        clockSync = ClockSync(manager: manager)
        // Some VPN clients zero net.inet.ip.forwarding on connect, which kills the
        // entire vmnet NAT datapath; the guard restores it through the helper.
        forwardingGuard = ForwardingGuard(helper: helper)
        if ProcessInfo.processInfo.environment["VELOX_FILE_EVENTS"] != "0" {
            let bridge = FileEventBridge(manager: manager)
            fileEvents = bridge
            watcher.onBindSources = { bridge.update(sources: $0) }
        } else {
            fileEvents = nil
        }
    }

    /// Wire everything up. Throws only if the Docker unix-socket proxy can't bind
    /// (everything else is best-effort and degrades gracefully).
    ///
    /// - Parameter handoff: waking from a nap — serve the socket the `NapGate` held instead of
    ///   binding a new one, and relay the clients it parked. Their bytes reach dockerd as soon
    ///   as it answers (vinit holds early Docker-API connections), so they are bridged right
    ///   away rather than after readiness.
    public func start(adopting handoff: NapGate.Handoff? = nil) throws {
        try proxy.start(adopting: handoff?.listener)
        for client in handoff?.clients ?? [] {
            FDIO.setSocketBuffers(client)
            bridge.bridge(localFd: client, toGuestPort: VsockPort.docker)
        }
        // The responder itself is the front end's: started once (`NameService.start()`, the
        // `names.lock` holder serves) and kept for the process's life, not per boot.
        watcher.start()       // event-driven -p port forwarding + name registry
        clockSync.start()     // keep the guest clock aligned across host sleep
        // Re-assert the named-access routes on every network path change too: the same VPN
        // churn that clears the forwarding sysctl can flush them, and nothing else notices.
        forwardingGuard.setPathChangeHandler { [weak self] in
            self?.namedRouter.refresh()
            // A pinned `publishHostIP` listener survives an address change but stops
            // receiving; nothing else notices, because the published-port set is unchanged.
            self?.forwarder.rebindPinnedAddresses()
        }
        forwardingGuard.start() // keep vmnet NAT alive alongside VPN clients
        // Fast published-port datapath: learn the (Swift-opaque) VZNAT gateway from the
        // guest, then bind a warm conduit pool so published ports ride VZNAT instead of
        // the vsock relay. Best-effort and async (the probe waits on guest DHCP): on
        // failure the forwarder keeps the vsock fallback; nothing blocks readiness.
        let probe = Task { [weak self] in
            guard let self, let info = await GatewayProbe.probe(manager: self.manager) else { return }
            guard !self.isStopped else { return }
            let pool = ConduitPool(gateway: info, endpoints: self.endpoints)
            do {
                try pool.start()
                // Adopt BEFORE publishing it to the forwarder: raced an engine stop, don't
                // leak the listener, don't hand a live pool to a stopped forwarder, and don't
                // go on to re-arm named access below for an engine that is already gone.
                if !self.registerPool(pool) { pool.stop(); return }
                self.forwarder.attachConduitPool(pool)
            } catch {
                Log.warn("conduit pool failed to start: \(error); using vsock fallback")
            }
            // Named access: route container subnets to the guest (next hop = guest IP),
            // and request the one-time grant (porthelper install + /etc/resolver) so the
            // routes apply. Silent if already installed, and after a decline anywhere in this process
            // (`PortHelperManager.isDeclined`, lifted only by an explicit Install/`velox dns on`):
            // declined ⇒ named access stays off, with no prompt on every nap wake or Restart.
            // Re-check `stopped` at every step: `setGateway` would repopulate the gateway
            // `stop()` just cleared, and `ensureInstalled` can pop the one-time admin
            // prompt — both for an engine that no longer exists.
            guard !self.isStopped else { return }
            self.namedRouter.setGateway(info.guestIP)
            let installed = await self.portHelper.ensureInstalled()
            guard installed, !self.isStopped else { return }
            self.namedRouter.refresh()
            // Publish the resolver entry (or, with "Container DNS names" off, withdraw it), but
            // ONLY if it isn't already right. The port is stable, so in the steady state this is
            // a no-op — and it must stay one: rewriting the file makes mDNSResponder re-read the
            // domain's config, and a lookup that fails across that window is cached as NXDOMAIN
            // and never retried.
            // One path for engine start, Settings and `velox dns` (§10): the porthelper's
            // `applyResolver`, which decides from the file as it is (`ResolverPlan`).
            // The setting is read when this apply's turn comes in the process-wide chain, so a
            // Settings toggle made meanwhile is never undone by this probe.
            let setting = self.containerDNSNames
            if !(await self.portHelper.applyResolver(enabled: setting)) {
                Log.warn(setting()
                    ? "named-access: could not publish \(ResolverPlan.filePath); "
                      + "<name>.\(NamedAccess.domain) will not resolve"
                    : "named-access: could not remove \(ResolverPlan.filePath)")
            }
            self.resolverAppliedHandler?()
        }
        adoptProbeTask(probe)
    }

    /// Idle stop, step 1: stop accepting on the Docker socket, and give it up — still bound and
    /// listening, so new clients wait in its backlog — unless Docker-API work is in flight.
    ///
    /// The check comes AFTER the proxy stopped accepting, and the proxy's stop is a barrier: every
    /// client it ever accepted has been counted by then (`VsockBridge` counts from accept). So a
    /// `docker ps` that lands as the idle timer fires either holds the stop off — the proxy accepts
    /// again and this returns false — or arrives after the release and waits for the gate. Before,
    /// such a client was accepted, then dropped by the stop with EOF.
    ///
    /// Returns false when busy (nothing changed) or already stopped. Blocking: call it off the main
    /// thread.
    public func releaseDockerSocketIfIdle() -> Bool {
        // Held throughout (bounded by the proxy's 5 s settle): a concurrent `stop()` must see the
        // socket either still the proxy's or already released — never mid-way, or both would stop
        // the proxy and the second would unlink a path the gate is about to serve.
        lock.lock(); defer { lock.unlock() }
        guard !stopped, !dockerSocketReleased, let fd = proxy.stop(keepListener: true) else { return false }
        if activity.isBusy {
            do { try proxy.start(adopting: fd) } catch {}   // adopting never binds, so never throws
            Log.info("resource saver: Docker request in flight — engine kept running")
            return false
        }
        dockerSocketReleased = true
        releasedListener = fd
        return true
    }

    /// Claim the listener `releaseDockerSocketIfIdle` released (once). Nil if a `stop()` got there
    /// first.
    func takeReleasedDockerSocket() -> Int32? {
        lock.lock(); defer { lock.unlock() }
        defer { releasedListener = nil }
        return releasedListener
    }

    /// Whether `stop()` has run. Synchronous, so the lock is never held across an `await`.
    private var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

    /// Keep the probe task so `stop()` can cancel it — unless the stop already happened
    /// while it was being created, in which case cancel it right away.
    private func adoptProbeTask(_ task: Task<Void, Never>) {
        lock.lock()
        let alreadyStopped = stopped
        if !alreadyStopped { probeTask = task }
        lock.unlock()
        if alreadyStopped { task.cancel() }
    }

    /// Adopt the conduit pool unless `stop()` already ran (sync — the lock can't be
    /// taken directly in the async probe task). False ⇒ the caller must stop the pool.
    private func registerPool(_ pool: ConduitPool) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !stopped else { return false }
        conduitPool = pool
        return true
    }

    /// Tear everything down (idempotent). Safe to call before VM stop (graceful
    /// shutdown) and again from the stopped/crashed handler.
    ///
    /// Pass `waitForTeardown: true` from a path that exits the process immediately
    /// afterwards (app termination). Most children release process-owned resources that
    /// the kernel reclaims at exit anyway, but the named-access **host routes** are
    /// installed out-of-process by the porthelper and would survive — so that removal
    /// has to actually complete. Blocking, so call it off the main thread.
    public func stop(waitForTeardown: Bool = false) {
        lock.lock()
        if stopped {
            lock.unlock()
            // An earlier stop (typically `cleanup()` on the crash path) may have queued the
            // route removal asynchronously. A caller that is about to exit still needs it to
            // have landed, and the router's serial queue makes this wait for that removal.
            if waitForTeardown { namedRouter.stop(wait: true) }
            return
        }
        stopped = true
        let socketReleased = dockerSocketReleased
        let unclaimed = releasedListener
        releasedListener = nil
        let pool = conduitPool
        conduitPool = nil
        let probe = probeTask
        probeTask = nil
        lock.unlock()
        probe?.cancel()
        forwardingGuard.stop()
        watcher.stop()
        // The responder stays bound (it is the process's, not this engine's): drop only the
        // container names, so `<name>.velox.local` is a fast NXDOMAIN while the engine is down.
        names.registry.clear(.engine)
        fileEvents?.stop()
        namedRouter.stop(wait: waitForTeardown)  // remove host routes so none dangle once the VM is gone
        forwarder.stopAll()
        pool?.stop()
        udpForwarder.stopAll()
        clockSync.stop()
        // ORDER MATTERS, and it is now ENFORCED rather than merely intended. Both the conduit
        // path and the Docker-API path hand their pairs to the one shared relay, so draining it
        // before the producers are shut would let a connection that lands in between (an accept
        // the proxy's async cancel hasn't stopped yet, or a vsock connect callback still in
        // flight) be spliced in AFTER the drain and survive the stop. Each producer's stop is a
        // barrier — `PortForwarder`/`UDPForwarder`/`ConduitPool` rendezvous on their serial
        // queue, `DockerSocketProxy` cancels on its accept queue, and `VsockBridge` registers
        // under the same lock its stop takes — so by the time we reach `EventRelay.stopAll()`
        // nothing can still be producing.
        // Stop accepting on the docker socket… unless an idle stop already took it from the
        // proxy; then it is the gate's, or — unclaimed, because this stop overtook the idle one —
        // ours to close.
        if !socketReleased {
            proxy.stop()
        } else if let unclaimed {
            close(unclaimed)
            unlink(Paths.dockerSocket.path)
        }
        bridge.stopAll()      // …and stop admitting new bridged streams
        // The resolver entry is deliberately NOT withdrawn here. Removing and recreating it
        // churns the domain's config in mDNSResponder exactly like a port change does, and a
        // lookup that lands in that window is negatively cached and never retried. The port
        // is stable, so leaving the file in place is both correct and inert while the engine
        // is stopped. The in-app uninstall still removes it.
        // Now drop every established pair. These live in the shared relay, not in the pool's
        // or the bridge's own fd sets — and it is drained here rather than inside
        // `ConduitPool.stop()` so a stale pool stopping late can't cut a *newer* engine's
        // live connections.
        EventRelay.shared.stopAll()
        // The installed helper daemon stays resident (it's idle); just drop our handle.
    }

    /// Wait for dockerd to answer before declaring the engine ready. The events
    /// watcher's first successful reconcile is the signal — no `/_ping` polling
    /// (CLAUDE.md §8). Bounded so a broken guest can't hang the caller.
    public func waitUntilDockerReady(timeout: Duration) async -> Bool {
        await watcher.waitUntilReady(timeout: timeout)
    }

    /// Learn when the boot probe has applied the resolver entry (and possibly installed the
    /// porthelper) — the event a status display re-reads on (§8). Call before `start()`.
    public func setResolverAppliedHandler(_ handler: @escaping @Sendable () -> Void) {
        resolverAppliedHandler = handler
    }

    /// Surface published-port bind failures (port, blocked?) — the GUI badges the
    /// affected port links. Call before `start()`.
    public func setPortIssueHandler(_ handler: @escaping @Sendable (UInt16, Bool) -> Void) {
        // TCP and UDP publish independently, but the GUI badges a *port*, so the two streams
        // have to be MERGED rather than allowed to overwrite each other. Wiring both straight
        // to `handler` meant UDP binding cleanly on 5000 cleared the badge TCP had just set
        // for 5000/tcp (and vice versa) — the warning vanished while the problem remained.
        // Report the union and keep the per-protocol truth here.
        let issues = Locked<(tcp: Set<UInt16>, udp: Set<UInt16>)>((tcp: [], udp: []))
        @Sendable func merge(_ port: UInt16, _ issue: Bool, udp: Bool) {
            // One lock hold for the whole read-modify-write: the two callbacks fire on the
            // forwarders' own serial queues, which are DIFFERENT queues, so a get/mutate/set
            // could interleave and drop one protocol's update.
            let show = issues.withLock { state -> Bool in
                if udp { if issue { state.udp.insert(port) } else { state.udp.remove(port) } }
                else { if issue { state.tcp.insert(port) } else { state.tcp.remove(port) } }
                return state.tcp.contains(port) || state.udp.contains(port)
            }
            handler(port, show)
        }
        forwarder.onBindIssue = { port, issue in merge(port, issue, udp: false) }
        udpForwarder.onBindIssue = { port, issue in merge(port, issue, udp: true) }   // a failed UDP bind was invisible in the UI
    }
}
