import Foundation
import VeloxCore

// MARK: - Checkpoints

extension MachineSession {
    /// Take a checkpoint of whatever the VM is doing now (`capabilities.checkpointKind`):
    /// - **off**: a plain clone (`.poweredOff`); **suspended**: the disks plus the saved state,
    ///   cloned together, so a revert resumes it (`.live`);
    /// - **running/paused, supported hardware** (`.live`): detach USB media → pause + save →
    ///   clone → resume → re-attach → flush and publish (~all of the pause is the save);
    /// - **running/paused, unsupported mix** (`.diskOnly`): pause → clone → resume.
    ///
    /// "Taking checkpoint…" shows for the whole pause (§14). `announce`: say "Checkpoint taken."
    /// on success. Returns the checkpoint, or nil with `error` set.
    @discardableResult
    func takeCheckpoint(name: String = "", announce: Bool = false) async -> MachineCheckpoint? {
        let caps = capabilities
        guard caps.checkpoint.isAllowed, let kind = caps.checkpointKind,
              !inStartSequence else {
            // Another surface's checkpoint or revert, or a Start, holds it: say so, never a
            // silent nil the caller would report as a failed checkpoint.
            error = capabilities.checkpoint.reason ?? MachineLink.busy
            return nil
        }
        error = nil
        beginSnapshotOp(.checkpointing)
        defer { endSnapshotOp() }
        let bundle = self.bundle
        do {
            let meta: MachineCheckpoint
            if isLive {
                meta = try await checkpointLive(name: name, kind: kind)
            } else {
                // Holds the run lock throughout: nothing can boot the bundle mid-clone.
                meta = try await Task.detached {
                    try MachineSnapshots.create(in: bundle, name: name)
                }.value
            }
            if announce { notice = kind == .diskOnly ? "Disk checkpoint taken." : "Checkpoint taken." }
            return meta
        } catch {
            self.error = VeloxError.brief(error)
            return nil
        }
    }

    /// Hold the bundle for one checkpoint operation (`snapshotBusy`). The facts read bumped
    /// here drops one already in flight: started before the hold, it may have probed this
    /// operation's own `run.lock` and would latch "In use by another app".
    private func beginSnapshotOp(_ activity: Activity?) {
        snapshotBusy = true
        self.activity = activity
        refreshBundleFacts()
    }

    /// Release it. Activity first: clearing `snapshotBusy` may start a pending Restart right
    /// away. The closing facts read runs with the hold gone, so it probes `run.lock` again and
    /// clears a `lockedElsewhere` that no longer holds.
    private func endSnapshotOp() {
        activity = nil
        snapshotBusy = false
        refreshBundleFacts()
    }

    /// The running half of `takeCheckpoint`. The VZ half — save slot, detach/save or pause,
    /// clone, resume, re-attach — runs off main (`MachineSteps.checkpointLive`); main only
    /// shows "Taking checkpoint…", adopts the media it left and commits. On `.live` the VM's USB media is
    /// carried across the save exactly as Suspend carries it (`MachineSteps.detach`/`reattach`).
    private func checkpointLive(name: String, kind: CheckpointKind) async throws -> MachineCheckpoint {
        guard let runLock else { throw VeloxError.machine("Not running.") }
        if kind == .live, !roomForSavedState {   // cached off main, like `suspend`
            throw VeloxError.machine("Not enough disk space.")
        }
        let bundle = self.bundle
        // The frame the checkpoint shows: taken before the pause (the chain below starts on
        // another queue, after this), copied in after the commit once its PNG has landed
        // (`thumbnailSaved`).
        let thumbnailRevision = MachineThumbnailer.shared.revision(id)
        MachineThumbnailer.shared.capture(id)
        state = .saving
        // The save no longer holds the VM: drop the activity first, or `apply` keeps "Saving".
        defer {
            if activity == .checkpointing { activity = nil }
            if link.isLive { apply(link.state) }
        }
        let result = await MachineSteps.checkpointLive(link, bundle: bundle, name: name, kind: kind,
                                                       lock: HeldRunLock(lock: runLock), machineID: id)
        // The link holds the media's current ids (re-attached ones are new). Not while a save
        // that started since holds the VM: `foreignSaveEnded` adopts them when it ends.
        if link.isLive, !link.isSuspending { adoptMedia(link.media) }
        let pending = try result.get()
        // The guest runs again: uncover it. The commit's flushes, publish and thumbnail wait
        // show as a capsule; `snapshotBusy` still keeps start, suspend and revert out.
        activity = .committing
        if link.isLive { apply(link.state) }
        // The capture writes off main; a disk-only checkpoint can commit before it lands.
        // Waited for after the resume, so it never lengthens the pause.
        await thumbnailSaved(after: thumbnailRevision)
        let thumbnail = bundle.thumbnailURL
        return try await Task.detached {
            do {
                let meta = try pending.commit()
                MachineSnapshots.copyThumbnail(from: thumbnail,
                                               to: bundle.checkpointLayout(id: meta.id).thumbnailURL)
                return meta
            } catch {
                pending.abandon()
                throw error
            }
        }.value
    }

    /// Revert to checkpoint `checkpointID`. A running VM is stopped first (the confirm said
    /// so: `capabilities.revert.confirm`); `checkpointFirst` takes a checkpoint of the current
    /// state before anything is lost. Then: `.live` → restore its state and resume (cold boot
    /// with a notice when it no longer fits or fails late); `.diskOnly` → cold boot (the
    /// guest replays its journal); `.poweredOff` → the VM stays off.
    func revert(to checkpointID: String, checkpointFirst: Bool = false) async {
        // `startsOpen`: a `.live`/`.diskOnly` revert ends in `start(...)`, which a closed start
        // gate (quit, update) refuses — checked here so nothing is stopped for a boot that
        // can't happen.
        guard capabilities.revert.isAllowed, !inStartSequence,
              MachineController.startsOpen else {
            error = capabilities.revert.reason ?? MachineLink.busy; return
        }
        guard let target = checkpoints.first(where: { $0.id == checkpointID }) else {
            error = "Checkpoint not found."; return
        }
        error = nil; notice = nil
        if checkpointFirst {
            guard await takeCheckpoint() != nil else { return }
            // The checkpoint's pause can outlast a quit/update closing the gate, or a Suspend
            // can start from its resume: don't power off under either. The checkpoint stays.
            guard MachineController.startsOpen, !link.isSuspending, !suspending,
                  !snapshotBusy, !inStartSequence else {
                error = MachineLink.busy; return
            }
        }
        beginSnapshotOp(.reverting)
        defer { endSnapshotOp() }

        if isLive {
            // VZ reads aux storage when a machine is created — the old one must be gone
            // (`forceStop` releases it) before the files under it are replaced.
            generation &+= 1
            shutdownOverdue = false
            shutdownRequested = false
            await MachineSteps.forceStop(link.manager)
            _ = await MachineSteps.waitStopped(link, timeout: MachineSteps.stopConfirmWait)
            reconcileEnded()
            guard !link.isLive, runLock == nil else { error = "Couldn't stop the VM."; return }
        }

        switch target.kind {
        case .poweredOff:
            let bundle = self.bundle
            // The state stays at rest (.stopped/.suspended): no VM exists, so nothing may read
            // as live — the quit would wait on it, Force Stop would offer to stop it. The
            // `.reverting` activity and `snapshotBusy` drive the overlay and the status.
            do {
                let outcome = try await Task.detached {
                    let outcome = try MachineSnapshots.revert(in: bundle, to: checkpointID)
                    MachineSession.adoptCheckpointThumbnail(bundle, id: checkpointID)
                    return outcome
                }.value
                spec = outcome.spec
            } catch {
                self.error = VeloxError.brief(error)
            }
            // The swap replaced (or removed) the PNG: views showing it reload.
            MachineThumbnailer.shared.didSave(id)
            let saved = await Task.detached { bundle.hasSavedState }.value
            hasSavedState = saved
            state = saved ? .suspended : .stopped
            // The checkpoint's hardware (or a half-journaled one): the list and inspector
            // adopt what is on disk now, success or not.
            await controller?.reload()
        case .live, .diskOnly:
            await start(recovery: false, provisioning: nil, revertTo: target)
        }
    }

    func renameCheckpoint(_ checkpointID: String, to name: String) async {
        let gate = capabilities.manageCheckpoints
        guard gate.isAllowed else { error = gate.reason ?? MachineLink.busy; return }
        beginSnapshotOp(nil)
        defer { endSnapshotOp() }
        let bundle = self.bundle
        do {
            _ = try await Task.detached {
                try MachineSnapshots.rename(checkpointID, to: name, in: bundle)
            }.value
            error = nil
        } catch {
            self.error = VeloxError.brief(error)
        }
    }

    /// Delete one checkpoint (allowed while the VM runs: a checkpoint shares no open file).
    func deleteCheckpoint(_ checkpointID: String) async {
        let gate = capabilities.manageCheckpoints
        guard gate.isAllowed else { error = gate.reason ?? MachineLink.busy; return }
        beginSnapshotOp(nil)
        defer { endSnapshotOp() }
        let bundle = self.bundle
        do {
            try await Task.detached { try MachineSnapshots.delete(checkpointID, in: bundle) }.value
            error = nil
        } catch {
            self.error = VeloxError.brief(error)
        }
    }

    /// Wait until the thumbnailer saved a frame newer than `revision` — its revision bump is
    /// the event — or `timeout` (no bound view, or the surface lookup failed: the last PNG
    /// stays, as everywhere else).
    private func thumbnailSaved(after revision: Int, timeout: TimeInterval = 1) async {
        let thumbnails = MachineThumbnailer.shared, id = self.id
        guard thumbnails.revision(id) == revision else { return }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let wait = ThumbnailWait(done)
            ObservationWait.until({ wait.finished || thumbnails.revision(id) != revision }) {
                wait.finish()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
                MainActor.assumeIsolated { wait.finish() }
            }
        }
    }

    /// After a revert the stopped overlay shows the checkpoint's screen, not the lost one.
    nonisolated static func adoptCheckpointThumbnail(_ bundle: MachineBundle, id: String) {
        let source = bundle.checkpointLayout(id: id).thumbnailURL
        if FileManager.default.fileExists(atPath: source.path) {
            MachineSnapshots.copyThumbnail(from: source, to: bundle.thumbnailURL)
        } else {
            try? FileManager.default.removeItem(at: bundle.thumbnailURL)
        }
    }
}

/// One `thumbnailSaved` wait: resumed once, by the new frame or the timeout.
@MainActor
private final class ThumbnailWait {
    private var done: CheckedContinuation<Void, Never>?
    var finished: Bool { done == nil }

    init(_ done: CheckedContinuation<Void, Never>) { self.done = done }

    func finish() {
        done?.resume()
        done = nil
    }
}
