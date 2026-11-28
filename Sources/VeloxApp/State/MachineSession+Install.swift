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
            downloading = true
            defer { downloading = false; downloadDetail = nil }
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
                spec: prepared, bundle: bundle, restoreImageAt: ipsw, manager: manager,
                progress: Self.progressHop(self) { session, p in
                    if p > 0 { session.installPhase = .installing(p) }
                })
        } catch {
            self.error = Task.isCancelled ? MacInstaller.canceledMessage : VeloxError.brief(error)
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
