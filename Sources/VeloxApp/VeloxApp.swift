import SwiftUI
import VeloxCore

/// Stable window identifiers used with `openWindow`.
enum WindowID {
    static let dashboard = "dashboard"
    static let settings = "settings"
    static let logs = "logs"
    /// One window per VM, keyed by `MachineWindowTarget`.
    static let machine = "machine"
    /// One settings window per VM, keyed by `MachineSettingsTarget`.
    static let machineSettings = MachineSettingsTarget.windowID
}

/// The Velox desktop app: a menu-bar engine controller plus a dashboard window
/// and a settings window. The engine runs in-process, so this single app both
/// hosts the VM and renders its Docker resources.
/// The single place the engine — and every running VM — is settled on the way out. ⌘Q,
/// "Quit" from the Dock menu, the menu-bar panel's Quit button, the updater and a
/// logout-initiated terminate all arrive here — they used to kill the process outright, so the
/// guest's filesystems were never flushed. The terminate is deferred until the flush +
/// power-off finishes.
///
/// **VMs.** User VMs run in this process, so quitting is a power cut for each of them.
/// `QuitPlan` decides from the *reason* (`classifyQuit`, S8) and the user's policy: an ordinary
/// quit with VMs running and "Keep running" goes to the background instead (`.accessory`,
/// `.terminateCancel`); explicit, system and update quits settle each VM (suspend or shut
/// down) **in parallel with the engine**, under one watchdog sized by the plan. A system quit
/// (logout, restart, shut down) is never cancelled.
///
/// That stop runs **off the main actor** and its reply is delivered on the **run loop**, so
/// the guest still gets flushed when the UI is busy, and `NSApp.terminate` is safe to call
/// from anywhere — including inside a Task. See `replyOnMainRunLoop` for why that matters.
@MainActor
final class AppTerminationDelegate: NSObject, NSApplicationDelegate {
    /// Set once the app's engine exists; nil during early launch. Strong on purpose —
    /// a nil here silently skips the guest flush this whole class exists to guarantee,
    /// and the controller lives for the process anyway.
    static var engine: EngineController?
    /// Set alongside `engine`. Remote hosts own `ssh` child processes and unix sockets in
    /// `~/.velox/hosts/`; both must go when the app does, or the children are orphaned and
    /// their stale sockets block the next connect.
    static var remotes: RemoteHostController?
    /// Set alongside `engine`. Running VMs are settled per `QuitPlan`.
    static var machines: MachineController?

    /// The menu bar's Quit: "I want Velox gone". `NSApp.terminate` alone carries no reason
    /// (`currentAppleEvent` is nil for an in-app terminate, S8 gotcha 6), so the explicit path
    /// sets its own flag first.
    static func quitExplicitly() {
        explicitQuitRequested = true
        NSApp.terminate(nil)
    }
    private static var explicitQuitRequested = false

    private var stopping = false
    /// A logout is waiting for a Duplicate/Move to finish before it settles anything.
    private var waitingForCopies = false
    private var replied = false
    private var watchdog: Timer?
    /// The reason of the settle in flight (first seen wins; system upgrades ordinary).
    private var inFlightReason: QuitPlan.Reason?
    /// `NSWorkspace.willPowerOffNotification` arrived for the quit about to be asked (AppKit
    /// posts it ~1 ms before `applicationShouldTerminate` for the attribute form, S8).
    private var powerOffSeenAt: Date?
    /// Signalled when the engine shutdown finishes. Lets a *second* terminate request wait
    /// for the shutdown already in flight instead of having to choose between cancelling it
    /// and killing the guest. Nonisolated: the completion fires on a background queue.
    private nonisolated let shutdownDone = DispatchSemaphore(value: 0)
    /// Parts of the settle still running (engine, VMs). Reply when it reaches zero.
    private nonisolated let pendingParts = Locked(0)
    /// VMs are still settling and one of them may yet ask the user (a shutdown that can time
    /// out into the Force Stop prompt, or a suspend that can fail into one). Coarse on purpose
    /// and used only to decide whether a second terminate may block main (an alert needs it);
    /// the watchdog re-arms on the precise per-VM signals instead.
    private nonisolated let vmsMayAsk = Locked(false)
    /// The settle's start, for the watchdog's hard cap.
    private var settleStartedAt: Date?

    /// Backstop only. The stop itself is bounded (`VMManager.stopGracefully` gives the guest
    /// flush 60 s) and runs off the main actor, so this should never fire.
    private static let stopDeadline: TimeInterval = 90
    /// How many watchdog intervals a save or a may-ask Shut Down can hold the quit for.
    private static let hardCapFactor: Double = 4
    /// The watchdog for this quit: the engine's backstop, or the VM plan's when longer
    /// (a suspend is sized by RAM, S2).
    private var watchdogInterval: TimeInterval = AppTerminationDelegate.stopDeadline

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppPresence.installObservers()
        // VMs a logout or update suspended come back by themselves (nothing to do — and no
        // manifest read — when none did).
        if let machines = Self.machines {
            // A Duplicate the last logout cut short (nothing to do when none was recorded).
            // Stamped before any UI can start a copy: nothing newer is ever swept.
            let launchedAt = Date()
            Task { await machines.cleanUpInterruptedCopies(launchedAt: launchedAt) }
            // Thumbnails on stop/suspend/checkpoint/quit for every VM, window or not (a VM
            // started from the menu bar or resumed below). No VM live: nothing is bound.
            MachineThumbnailer.shared.track(machines)
            Task { await machines.resumeAfterRelaunch() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.powerOffSeenAt = Date() }
        }
    }

    /// Reopen (Dock click, Finder/Spotlight launch of the running app, `open`): back to a
    /// regular app; returning true lets SwiftUI's scene create the window (S8 §2).
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        AppPresence.comeForward()
        NSApp.activate()
        return true
    }

    /// Closing the last window never quits: the menu bar (and any VM) keeps running.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// `.veloxvm` documents and `velox://vm/<id>` links.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let machines = Self.machines else { return }
        Task { await machines.open(urls) }
    }

    /// Why this terminate is happening, from what AppKit exposes (S8; the pure rule is
    /// `QuitPlan.classify`, pinned by the selftest).
    private func classifyQuit() -> QuitPlan.Reason {
        let event = NSAppleEventManager.shared().currentAppleEvent
        func code(_ d: NSAppleEventDescriptor?) -> String? {
            guard let d else { return nil }
            let raw = d.enumCodeValue != 0 ? d.enumCodeValue : d.typeCodeValue
            return raw == 0 ? nil : fourCC(raw)
        }
        let keyword = AEKeyword(kAEQuitReason)
        let reason = QuitPlan.classify(
            reasonAttribute: code(event?.attributeDescriptor(forKeyword: keyword)),
            reasonParameter: code(event?.paramDescriptor(forKeyword: keyword)),
            willPowerOff: powerOffSeenAt.map { -$0.timeIntervalSinceNow < 10 } ?? false,
            explicitQuit: Self.explicitQuitRequested || quitCameFromBackground(event),
            updating: Self.engine?.engineOwner == .updating)
        return reason
    }

    /// An in-app terminate with no reason while Velox is already in the background: the
    /// menu-bar panel is the only Velox UI left, so a ⌘Q there is the user insisting. Treated
    /// as ordinary it would "go to the background" again — a quit that silently does nothing.
    /// (The panel's own Quit button sets `explicitQuitRequested`; the updater's terminate is
    /// classified `.update` first.)
    private func quitCameFromBackground(_ event: NSAppleEventDescriptor?) -> Bool {
        event == nil && AppPresence.isInBackground   // Dock / AppleScript quits are Apple events
    }

    private func fourCC(_ value: OSType) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((value >> $0) & 0xFF) }
        return String(decoding: bytes, as: UTF8.self)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let reason = classifyQuit()
        // A second request — an impatient ⌘Q, or a logout/restart arriving while a ⌘Q
        // shutdown is still in flight (the guest `sync()` alone gets up to 60 s). Neither
        // simple answer is right: `.terminateNow` kills the guest mid-flush and tears the
        // ext4 image, `.terminateCancel` aborts the user's entire logout. So wait for the
        // shutdown already running and then answer truthfully. Blocking the main thread here
        // is safe *because* that shutdown is deliberately main-actor-independent — see
        // `EngineController.shutdownForTerminate` and `MachineController.settle`. Bounded, so a
        // logout can't be held up indefinitely, and it doubles as the escape hatch if the reply
        // was already spent.
        if stopping {
            inFlightReason = QuitPlan.merge(inFlight: inFlightReason, incoming: reason)
            // The one exception: a VM that is asking — or may still come to ask — needs the
            // main thread for its alert, so blocking here would end in a silent power cut.
            // A logout/restart is never cancelled (that aborts it): it joins the settle in
            // flight, whose one reply exits the app. An impatient ⌘Q is declined; the first
            // terminate still completes once answered.
            // A logout waiting on a copy needs main free too: the copy finishes through it.
            if waitingForCopies || vmsMayAsk.value || MachineController.awaitingUser.value > 0 {
                return reason == .system ? .terminateLater : .terminateCancel
            }
            if shutdownDone.wait(timeout: .now() + watchdogInterval) == .timedOut {
                Log.warn("shutdown did not finish in \(Int(watchdogInterval))s — terminating anyway")
            }
            shutdownDone.signal()   // keep the gate open for any further request
            return .terminateNow
        }

        // An update still settling, stopping or installing owns the VMs and the engine; only
        // its own terminate (after the install) ends it. A quit the user can repeat is refused
        // — settling beside it would act twice on each VM (§14). A logout/restart is never
        // refused: it goes ahead, its VM settles join the update's (`MachineController.settle`),
        // its engine stop joins the update's (`EngineController.teardown`), and the latch in
        // `beginSettle` makes the update stand down before stopping or installing.
        if let engine = Self.engine, engine.engineOwner == .updating, !engine.updateRelaunching,
           reason != .system {
            Self.explicitQuitRequested = false
            // No modal alert: the update's own terminate may arrive while one is up. The
            // window already shows the update in progress, and it relaunches by itself.
            Log.info("quit: update in progress — refused")
            return .terminateCancel
        }

        let decision = Self.machines?.quitDecision(reason: reason) ?? .terminate
        if decision == .stayInBackground {
            // Keep running in the menu bar: VMs and the engine stay up. An AppleScript sender
            // sees -128 "User canceled" (S8 gotcha 1) — the one-time notice explains. Decided
            // before the copy check: nothing terminates, so a copy in flight is no reason to
            // refuse.
            Self.explicitQuitRequested = false
            powerOffSeenAt = nil
            AppPresence.enterBackground()
            Log.info("quit: VMs running — staying in the menu bar")
            return .terminateCancel
        }

        // A Duplicate or Move killed mid-copy strands a hidden staging folder (or a partial
        // `Copy.veloxvm`) as big as the VM on the destination drive. A quit the user can
        // repeat is refused with the reason; a logout/restart never is — it waits for the
        // copy (`.terminateLater`), and what a forced end still strands is swept next launch.
        if !MachineFileJobs.shared.busy.isEmpty {
            guard reason == .system else {
                Self.explicitQuitRequested = false
                Log.info("quit (\(reason.rawValue)): VM copy in progress — refused")
                let alert = NSAlert()
                alert.messageText = "VM copy in progress."
                alert.informativeText = "Quit when it finishes."
                NSApp.activate()
                alert.runModal()
                return .terminateCancel
            }
            Log.info("quit (system): waiting for VM copies to finish")
            stopping = true
            waitingForCopies = true
            inFlightReason = reason
            // Nothing new may start while the logout waits: no copy, no VM.
            MachineFileJobs.shared.closed = true
            MachineController.startGate.withLock { $0.terminating = true }
            Self.machines?.noteCopiesMayBeInterrupted()
            whenCopiesFinish { [weak self] in
                guard let self else { return }
                self.waitingForCopies = false
                MachineController.clearInterruptedCopies()
                // Re-decide: VMs may have stopped (or a boot given up) meanwhile.
                let reason = self.inFlightReason ?? .system
                let decision = Self.machines?.quitDecision(reason: reason) ?? .terminate
                if !self.beginSettle(decision, reason: reason) { self.reply() }
            }
            return .terminateLater
        }

        stopping = true
        inFlightReason = reason
        // No Duplicate/Move may start from a window still open during the settle, and no VM:
        // either would be cut off by the reply.
        MachineFileJobs.shared.closed = true
        MachineController.startGate.withLock { $0.terminating = true }
        return beginSettle(decision, reason: reason) ? .terminateLater : .terminateNow
    }

    /// Settle the engine and VMs per `decision`; false when there is nothing to settle (the
    /// caller terminates at once). The start gate is already closed.
    private func beginSettle(_ decision: QuitPlan.Decision, reason: QuitPlan.Reason) -> Bool {
        let items = Self.machines?.quitItems(for: decision, reason: reason) ?? []
        // Cheap, synchronous, and independent of the VM shutdown below — do it first so it
        // happens even on the `.terminateNow` paths.
        Self.remotes?.disconnectAll()
        let engine = Self.engine
        // Committed: an update between its steps must stand down now, not on the main-actor
        // hop `shutdownForTerminate` schedules (it may never run before the reply).
        engine?.latchTerminating()
        guard engine != nil || !items.isEmpty else { return false }

        if case .settle(_, let vmWatchdog) = decision {
            watchdogInterval = max(Self.stopDeadline, vmWatchdog)
        }
        // Engine and VMs settle in parallel; the reply waits for both.
        pendingParts.value = (engine == nil ? 0 : 1) + (items.isEmpty ? 0 : 1)
        engine?.shutdownForTerminate { self.partDone() }
        if !items.isEmpty {
            Log.info("quit (\(reason.rawValue)): settling \(items.count) VM(s)")
            vmsMayAsk.value = items.contains { item in
                switch item.action {
                case .suspend: return true
                case .shutDown(let deadline, let onTimeout): return deadline > 0 && onTimeout == .askUser
                }
            }
            MachineController.settle(items) {
                self.vmsMayAsk.value = false
                self.partDone()
            }
        }
        settleStartedAt = Date()
        armWatchdog()
        return true
    }

    /// Calls `body` on main once no Duplicate or Move is running. The copy's own completion
    /// (a main-actor hop when its detached work returns) is the event — `busy` is observed,
    /// never polled. A logout arrives as an Apple event, not inside a main-queue drain, so that
    /// hop runs during the `.terminateLater` wait.
    private func whenCopiesFinish(_ body: @escaping @MainActor () -> Void) {
        let jobs = MachineFileJobs.shared
        guard !jobs.busy.isEmpty else { body(); return }
        withObservationTracking {
            _ = jobs.busy
        } onChange: { [weak self] in
            // `onChange` fires before the write lands: look on the next run-loop turn, in the
            // modes AppKit's terminate wait runs.
            RunLoop.main.perform(inModes: [.common, .default, .modalPanel]) {
                MainActor.assumeIsolated { self?.whenCopiesFinish(body) }
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
    }

    /// One part finished (background queue). The last one replies.
    nonisolated private func partDone() {
        let left = pendingParts.withLock { n -> Int in n -= 1; return n }
        guard left == 0 else { return }
        shutdownDone.signal()
        replyOnMainRunLoop()
    }

    /// Answer AppKit's deferred terminate exactly once — the stop path and the
    /// watchdog both route through here, and a second reply is a hard AppKit error.
    private func reply() {
        guard !replied else { return }
        replied = true
        watchdog?.invalidate()
        watchdog = nil
        NSApp.reply(toApplicationShouldTerminate: true)
    }

    /// Answer the deferred terminate from the **run loop**, not the main queue.
    ///
    /// This is the crux of the quit path. While AppKit waits out a `.terminateLater` it
    /// spins a nested run loop, and libdispatch refuses to re-enter the main-queue drain
    /// from inside one — so anything scheduled with `DispatchQueue.main` or an unstructured
    /// `Task` may never run, and the reply never arrives (the app then hangs with no way out
    /// but Force Quit). A `CFRunLoopPerformBlock` in the modes that nested loop actually
    /// runs always lands. Keeping the reply on this route is what makes the terminate safe
    /// no matter where `NSApp.terminate` was called from.
    nonisolated private func replyOnMainRunLoop() {
        RunLoop.main.perform(inModes: [.common, .default, .modalPanel]) {
            MainActor.assumeIsolated { self.reply() }
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }

    /// Last-resort deadline, in case the stop never reports back at all. A run-loop timer
    /// for the same reason `replyOnMainRunLoop` exists — a dispatch-based one would not fire.
    /// While a macOS guest waits on the user, it re-arms instead: never a silent power cut.
    private func armWatchdog() {
        let interval = watchdogInterval
        let timer = Timer(timeInterval: interval, repeats: false) { _ in
            MainActor.assumeIsolated {
                // Never while a prompt is up (or between a declined prompt and the next): the
                // user is there and decides — no silent power cut (plan change 10).
                if MachineController.awaitingUser.value > 0 { self.armWatchdog(); return }
                // Nor mid-Suspend (the save, flush and publish of a guest's RAM, §14), nor in a
                // Shut Down that may still end in the prompt (a failed suspend's fallback) —
                // each bounded by its own deadline, but capped here too: a wait the settle
                // can't see the end of (a boot that never yields, a parked stop) must not hold
                // ⌘Q forever.
                let elapsed = -(self.settleStartedAt ?? Date()).timeIntervalSinceNow
                if MachineSteps.savesInFlight.value > 0 || MachineController.maybeAsking.value > 0,
                   elapsed < Self.hardCapFactor * interval {
                    self.armWatchdog()
                    return
                }
                Log.warn("shutdown did not finish in \(Int(interval))s — terminating anyway")
                self.reply()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.add(timer, forMode: .modalPanel)
        watchdog = timer
    }
}

/// The app's controllers — exactly one of each per process.
///
/// They used to be `@State` initial values on `VeloxApp`. SwiftUI may run an `App`'s `init`
/// more than once, and every run evaluates those initializers again; built against the
/// macOS 27 SDK it does (measured: two of each in one process). `EngineController.init`
/// auto-starts the engine, so the second controller booted the VM while the first failed on
/// the instance lock — and the window showed "Another Velox engine is already running" over
/// an engine it could not see, and quit could flush the wrong one. A `static let` is
/// initialized once, lazily and thread-safely, whatever SwiftUI does with `init`.
@MainActor
private enum AppControllers {
    static let engine = EngineController()
    /// Remote Docker hosts. Deliberately a *sibling* of `engine`, not a member: a remote
    /// host has no VM, no data disk and no instance lock, and folding it into the engine
    /// controller would blur exactly the line that keeps this feature cheap.
    static let remotes = RemoteHostController()
    /// Virtual machines. A sibling too: its `init` does nothing (no manifest read), so the
    /// engine's launch-time start is exactly as fast as without the feature.
    static let machines = MachineController(engine: engine)
}

@main
struct VeloxApp: App {
    // Plain references, not `@State`: the controllers are @Observable, so `body` tracks what
    // it reads without SwiftUI owning them, and ownership is `AppControllers`'.
    private let engine = AppControllers.engine
    private let remotes = AppControllers.remotes
    private let machines = AppControllers.machines
    @NSApplicationDelegateAdaptor(AppTerminationDelegate.self) private var appDelegate

    init() {
        // Ignore SIGPIPE: writing to a socket whose peer has closed must surface as
        // an EPIPE error, not terminate the process. Essential for the proxy/relay/
        // watcher — the same disposition the `velox` CLI sets at startup. Without it
        // a BuildKit build (devcontainers `up`) half-closes its hijacked `/session`
        // stream and the next proxy write kills the whole GUI app.
        signal(SIGPIPE, SIG_IGN)
        MainActor.assumeIsolated {
            AppTerminationDelegate.engine = engine
            AppTerminationDelegate.remotes = remotes
            AppTerminationDelegate.machines = machines
        }
    }

    var body: some Scene {
        // Read engine state in `body` (not only inside the MenuBarExtra label
        // closure) so SwiftUI registers these as dependencies of the App and
        // rebuilds the menu-bar icon when they change. MenuBarExtra does NOT
        // reliably observe @Observable reads that happen lazily inside its label
        // closure, so the Resource Saver moon never appeared without this.
        let menuSymbol = engine.state.menuBarSymbol
        let saverActive = (engine.isResourceSaving && engine.state.isRunning)
            || engine.state == .napping
        let runningCount = engine.state.isRunning
            ? (engine.resources?.containers.filter(\.isRunning).count ?? 0) : 0
        let updateAvailable = engine.availableUpdate?.isUpdateAvailable == true

        Window("Velox", id: WindowID.dashboard) {
            RootView()
                .environment(engine)
                .environment(remotes)
                .environment(machines)
                .machineSettingsOpener()
                .onAppear { AppPresence.windowAppeared() }
                .sheet(isPresented: Binding(
                    get: { engine.needsOnboarding },
                    set: { if !$0 { engine.completeOnboarding() } }
                )) {
                    OnboardingView()
                        .environment(engine)
                }
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 920, height: 560)

        MenuBarExtra {
            MenuBarContentView()
                .environment(engine)
                .environment(machines)
                .machineSettingsOpener()
        } label: {
            // Same `Image(systemName:)` the old `systemImage:` form used (so it sizes
            // and tints identically to the original menu-bar icon), with a moon badge
            // knocked in only while Resource Saver is idling the VM, and the running-
            // container count beside it (only when non-zero).
            MenuBarLabelHost(symbol: menuSymbol, saving: saverActive, count: runningCount,
                             updateAvailable: updateAvailable)
        }
        .menuBarExtraStyle(.window)

        Window("Settings", id: WindowID.settings) {
            SettingsView()
                .environment(engine)
                .environment(machines)
                .onAppear { AppPresence.windowAppeared() }
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 720, height: 560)
        .defaultLaunchBehavior(.suppressed)
        .windowToolbarStyle(.unified)

        // One free-floating logs window per container (keyed by the target). Opened
        // from the Containers list's "View Logs"; multiple can be open at once.
        WindowGroup(id: WindowID.logs, for: LogWindowTarget.self) { $target in
            if let target {
                LogWindowHost(target: target)
                    .environment(engine)
                    .environment(remotes)
                    .onAppear { AppPresence.windowAppeared() }
            }
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 820, height: 560)

        // One window per VM. Closing it never stops the VM (the session keeps its adaptor).
        WindowGroup(id: WindowID.machine, for: MachineWindowTarget.self) { $target in
            if let target {
                MachineWindowHost(target: target)
                    .environment(engine)
                    .environment(machines)
                    .machineSettingsOpener()
            }
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 1024, height: 700)
        .defaultLaunchBehavior(.suppressed)

        // One settings window per VM; a second Settings… focuses it.
        WindowGroup("VM Settings", id: WindowID.machineSettings, for: MachineSettingsTarget.self) { $target in
            if let target {
                MachineSettingsHost(target: target)
                    .environment(engine)
                    .environment(machines)
                    .onAppear { AppPresence.windowAppeared() }
            }
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 820, height: 560)
        .defaultLaunchBehavior(.suppressed)
        .windowToolbarStyle(.unified)
        .commands { MachineCommands(machines: machines, engine: engine) }
    }
}

/// The menu-bar label, plus the one `openWindow` non-SwiftUI code can use: the label view is
/// instantiated at launch and lives as long as the process, so it is where `AppPresence`
/// gets its action from (S8 §5) — reopen, documents and `velox://` links open windows through
/// it while every window is closed.
private struct MenuBarLabelHost: View {
    let symbol: String
    let saving: Bool
    let count: Int
    let updateAvailable: Bool
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        MenuBarLabel(symbol: symbol, saving: saving, count: count, updateAvailable: updateAvailable)
            .onAppear { AppPresence.capture(openWindow) }
    }
}
