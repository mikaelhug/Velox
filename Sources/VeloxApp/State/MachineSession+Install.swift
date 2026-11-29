import Foundation
import VeloxCore

// MARK: - macOS install

extension MachineSession {
    /// Install macOS into this (never-booted) bundle, then boot it, skipping Setup Assistant
    /// when `provisioning` is given. The password lives only in `provisioning`, for the one
    /// `start` it is handed to — never stored (§14), so a retry (`provisioning: nil`, after a
    /// failed or cancelled install) boots into Setup Assistant.
    func install(from source: MacSource, provisioning: MacInstaller.Provisioning?) {
        guard spec.guest == .macOS, capabilities.install.isAllowed, installTask == nil else { return }
        guard MachineController.startsOpen else { error = MachineController.startsClosedReason; return }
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
        error = nil; notice = nil
        installing = true
        installStarted = Date()
        installPhase = .preparing
        state = .installing
        // Counted as running for the install: menu bar badge, App Nap hold, quit notice.
        controller?.recount()
        let installed = await performInstall(source)
        // The run lock goes only once the VM is confirmed down (`failStart`'s rule, §11): a
        // failed or cancelled install can leave the machine up, and VMManager parks its stop
        // until it is. Still up: keep the lock and the session live; the state observer's
        // `vmEnded` releases both once it stops.
        if link.isLive {
            await MachineSteps.forceStop(link.manager)
            if await !MachineSteps.waitStopped(link, timeout: MachineSteps.stopConfirmWait) {
                Log.warn("VM \(id): install ended with the VM still running — keeping it")
                installing = false
                installPhase = nil
                installStarted = nil
                installerStarted = false
                controller?.sessionDidStart(self)   // counted as running until `vmEnded`
                apply(link.state)                   // a stop that landed meanwhile ends it now
                return
            }
        }
        installing = false
        installPhase = nil
        installStarted = nil
        installerStarted = false
        runLock?.release(); runLock = nil
        state = hasSavedState ? .suspended : .stopped   // cached; the refresh re-reads it
        controller?.recount()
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
            // Refuse an image this VM can't take before fetching ~15 GB of it; `prepare`
            // re-checks against the spec on disk.
            try MacInstaller.checkRequirements(spec: spec, image: image)
            if !image.url.isFileURL { installPhase = .downloading(nil) }
            downloading = true
            defer { downloading = false; downloadDetail = nil }
            // Holds a cached image's lock from its verification until `install` returns, so a
            // Settings → Clear in between can't unlink it; released here if `install` never runs.
            let ipsw = try await MacInstaller.cachedRestoreImage(
                image, progress: Self.progressHop(self) { session, p in
                    // A hop that lands after the download ended is stale.
                    guard session.downloading else { return }
                    if let note = p.note {
                        session.installPhase = .downloading(nil)
                        session.downloadDetail = note
                        return
                    }
                    session.installPhase = .downloading(p.fraction)
                    let done = Format.bytes(p.written)
                    session.downloadDetail = p.total.map { $0 > 0 ? "\(done) of \(Format.bytes($0))" : done } ?? done
                })
            defer { ipsw.release() }
            downloading = false; downloadDetail = nil
            try Task.checkCancellation()
            guard let held = runLock else { throw VeloxError.machine("Not running.") }
            nonisolated(unsafe) let lock = held
            let prepared = try await Task.detached {
                try MacInstaller.prepare(bundle: bundle, image: image, holding: lock)
            }.value
            spec = prepared
            installPhase = .preparing
            installerStarted = true
            spec = try await MacInstaller.install(
                spec: prepared, bundle: bundle, restoreImage: ipsw, manager: manager,
                progress: Self.progressHop(self) { session, p in
                    guard p > 0 else { return }
                    let first: Bool
                    if case .installing? = session.installPhase { first = false } else { first = true }
                    session.installPhase = .installing(p)
                    // The installer's VM process exists by its first progress: match it to this
                    // VM now (discovery otherwise runs per start, `sessionDidStart`).
                    if first, let sampler = session.controller?.sampler, sampler.isActive {
                        sampler.discover()
                    }
                })
        } catch {
            // A cancel is the user's choice, not a failure: no `error`, so the VM reads
            // "Not Installed" rather than a red Error.
            // (`cancelInstall` cancels this task, so every cancel path — catalog, download,
            // installer — lands here with the task cancelled.)
            if Task.isCancelled || error is CancellationError {
                notice = MacInstaller.canceledMessage
            } else {
                self.error = VeloxError.brief(error)
            }
            return false
        }
        return true
    }

    /// A Sendable progress callback that lands on main. Formed nonisolated.
    nonisolated private static func progressHop<Value: Sendable>(
        _ session: MachineSession,
        _ apply: @escaping @MainActor @Sendable (MachineSession, Value) -> Void
    ) -> @Sendable (Value) -> Void {
        { [weak session] value in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let session, session.installing else { return }
                    apply(session, value)
                }
            }
        }
    }
}
