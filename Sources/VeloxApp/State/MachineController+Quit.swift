import AppKit
import Foundation
import VeloxCore

extension MachineController {
    // MARK: - Quit

    /// One VM to settle at quit, captured on main and handed to the nonisolated executor.
    struct QuitItem: Sendable {
        let name: String
        let link: MachineLink
        let bundle: MachineBundle
        let spec: MachineSpec
        let action: QuitPlan.Action
        /// A quit Velox comes back from on its own (logout, update): a VM it suspends resumes
        /// on the next launch (`resumeAfterRelaunch`).
        let resumeOnLaunch: Bool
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
            let action: QuitPlan.Action = session.installing
                ? .shutDown(deadline: 0, onTimeout: .forceStop) : settle.action
            if session.installing { session.cancelInstall() }
            // Last frame for the stopped overlay: the settle below runs where the thumbnailer's
            // state hop may never land (main-queue blocks). A synchronous surface copy here.
            else { MachineThumbnailer.shared.capture(session.id) }
            // The process is going (an update can still give up): show what the settle does.
            if reason != .update { session.noteQuitSettle(suspending: action == .suspend) }
            items.append(QuitItem(name: session.name, link: session.link, bundle: session.bundle,
                                  spec: session.spec, action: action,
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
    /// Why a start or install is refused while the gate is closed.
    nonisolated static var startsClosedReason: String {
        startGate.value.terminating ? "Velox is quitting." : "Update in progress."
    }

    /// Whether a Duplicate or Move may start: never while an update or a quit is under way,
    /// whose relaunch/reply would kill the copy (their busy check runs once, at their start).
    /// Re-checked right before `MachineFileJobs.run`, after every prompt.
    var fileJobsOpen: Bool {
        !MachineFileJobs.shared.closed && !engine.isTerminating && engine.engineOwner != .updating
    }

    /// Settle VMs before the updater relaunches (`EngineController.runUpdate` calls it before
    /// stopping the engine): the same plan and executor as a quit with reason `.update`, so no
    /// VM still holds its bundle's `run.lock` when the new build comes up. Returns nil once
    /// every VM is down; otherwise why the update is abandoned (a VM still up, or a Duplicate
    /// or Move in flight), for the update UI.
    func settleForUpdate() async -> String? {
        // A Duplicate or Move killed by the relaunch strands a partial copy on the
        // destination: abandon the update instead (nothing was suspended yet).
        guard MachineFileJobs.shared.busy.isEmpty else {
            Log.warn("update: a VM copy is still running — update abandoned")
            return "Wait for the VM copy to finish."
        }
        // A macOS install is a long download + restore the user started on purpose. A quit
        // the user asked for may cancel it (`quitItems`), but an update is not that request:
        // abandon the update instead (nothing was cancelled or suspended yet).
        guard !sessionTable.values.contains(where: \.installing) else {
            Log.warn("update: a macOS install is still running — update abandoned")
            return "Wait for the macOS install to finish."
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
        if allDown {
            resumeIfUpdateAbandoned()
        } else {
            reopenStartsAfterUpdate()
            await resumeAfterRelaunch()
        }
        return allDown ? nil : "A VM didn't stop."
    }

    private func reopenStartsAfterUpdate() {
        Self.startGate.withLock { $0.updating = false }
    }

    /// The updater may still give up after this settle (engine stop or install failed). Its
    /// flag dropping without a quit is that event: resume what the settle suspended rather
    /// than leave it for some later launch. A relaunch keeps the flag up and terminates.
    private func resumeIfUpdateAbandoned() {
        let engine = self.engine
        ObservationWait.until({ !engine.updateInProgress }) { [weak self] in
            guard let self, !engine.isTerminating else { return }
            self.reopenStartsAfterUpdate()
            Log.info("machines: update abandoned — resuming suspended VMs")
            Task { await self.resumeAfterRelaunch() }
        }
    }

    /// macOS guests the quit is waiting on the user for (asked, or waiting again). The
    /// termination watchdog never answers while this is non-zero: a macOS guest is never
    /// force-stopped silently (§14).
    nonisolated static let awaitingUser = Locked(0)

    /// Shut Downs that end in the Force Stop prompt if they time out, not yet resolved or
    /// asking. Bounded by each one's own deadline; the termination watchdog re-arms while it
    /// is non-zero, so a suspend that failed into a Shut Down is never cut silently before it
    /// can ask. Once the prompt is up, `awaitingUser` takes over.
    nonisolated static let maybeAsking = Locked(0)

    /// Settle every VM in parallel with plain GCD: no main actor, no
    /// `Task @MainActor`, nothing on `DispatchQueue.main` — the reply path of a
    /// `.terminateLater` must work even when terminate was called from inside a main-queue
    /// drain. The one main-thread step, asking about a macOS guest that ignored Shut Down, is
    /// a `MainRunLoop.perform` in the modes AppKit's wait loop runs. `completion` fires once,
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
    nonisolated private static let settlesInFlight = InFlightJoin<String>()

    nonisolated private static func settle(_ item: QuitItem, done: @escaping @Sendable () -> Void) {
        let id = item.spec.id
        guard settlesInFlight.join(id, done) else {
            Log.info("quit: VM \(id) already settling — joining"); return
        }
        runSettle(item) {
            for waiter in settlesInFlight.finish(id) { waiter() }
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
        // wait ends even when terminate came from a main-queue drain.
        item.link.whenNotSuspending { saved in
            if saved {
                handOff { item.link.whenStopped(timeout: MachineSteps.stopConfirmWait) { _ in done() } }
                return
            }
            guard item.link.isLive else { handOff(done); return }
            // A media insert/eject or passthrough attach in flight: its Suspend would be
            // refused `hotPlugBusy` and fall back to Shut Down and the Force Stop prompt for a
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
            MachineSteps.suspend(item.link, bundle: item.bundle, spec: item.spec) { failure in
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
                // Ask, never force silently — the same rule as `QuitPlan.decide` (many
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
                    item.link.whenStopped(timeout: MachineSteps.stopConfirmWait) { stopped in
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

    nonisolated private static let promptIDs = Locked(UInt64(0))

    /// Ask on the main thread through the run loop (never the main queue — see `settle`).
    /// Returns the prompt's id for `withdraw`.
    nonisolated private static func ask(_ name: String,
                                        _ answer: @escaping @Sendable (Bool) -> Void) -> UInt64 {
        let id = promptIDs.withLock { $0 &+= 1; return $0 }
        MainRunLoop.perform { QuitPrompt.enqueue(id: id, name: name, answer) }
        return id
    }

    /// Take prompt `id` down (or drop it before it shows) without answering it. Same run-loop
    /// path as `ask`, including `.modalPanel`, so it lands inside the prompt's own modal loop.
    nonisolated private static func withdraw(_ id: UInt64) {
        MainRunLoop.perform { QuitPrompt.withdraw(id: id) }
    }
}

/// "VM didn't shut down" alerts at quit, one at a time.
@MainActor
private enum QuitPrompt {
    /// What Force Stop costs, beside the window's `MachineCapabilities.forceStopConfirm`.
    static let forceStopLoss = "Force Stop loses unsaved work."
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
            alert.messageText = "“\(next.name)” isn't shutting down"
            alert.informativeText = Self.forceStopLoss
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Keep Waiting")
            alert.addButton(withTitle: "Force Stop").hasDestructiveAction = true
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
