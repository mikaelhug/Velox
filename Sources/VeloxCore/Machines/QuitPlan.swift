import Foundation

/// What quitting Velox does to running VMs. Pure: the app classifies the quit, hands in the
/// policy and what is running, and executes the answer.
///
/// VMs live in the app process, so the app exiting is a power cut for each of them. The
/// default policy keeps them running with Velox in the menu bar; the alternatives settle each
/// VM first. A **system** quit (logout, restart, shut down) never stays in the background —
/// loginwindow would kill the app anyway, mid-guest.
public enum QuitPlan {

    public enum Reason: String, Sendable, Equatable, CaseIterable {
        /// ⌘Q, the Dock's Quit, an AppleScript `quit` with no reason.
        case ordinary
        /// The menu bar's Quit: the user wants Velox gone.
        case explicit
        /// Logout, restart or shut down.
        case system
        /// The updater relaunching into a new build.
        case update
    }

    /// Settings → Virtual Machines → When quitting. `VeloxConfig.machineQuitPolicy`.
    public enum Policy: String, Codable, Sendable, CaseIterable {
        case keepRunning
        case suspend
        case shutDown

        public static let `default` = Policy.keepRunning

        public var label: String {
            switch self {
            case .keepRunning: return "Keep Running"
            case .suspend: return "Suspend"
            case .shutDown: return "Shut Down"
            }
        }

        /// Tolerant: an unknown value (newer Velox) reads as the default.
        public init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Policy(rawValue: raw) ?? .default
        }
    }

    /// A running VM, as far as the plan cares.
    public struct Machine: Sendable, Equatable {
        public let id: String
        public let guest: MachineSpec.Guest
        /// Configured RAM — the save watchdog is sized by it, not by touched RAM (S2).
        public let memoryBytes: UInt64
        /// `validateSaveRestoreSupport()` passed for its configuration.
        public let canSuspend: Bool

        public init(id: String, guest: MachineSpec.Guest, memoryBytes: UInt64, canSuspend: Bool) {
            self.id = id
            self.guest = guest
            self.memoryBytes = memoryBytes
            self.canSuspend = canSuspend
        }
    }

    /// What happens when a guest ignores the shutdown request past its deadline.
    public enum OnTimeout: String, Sendable, Equatable {
        /// Stop without asking. `decide` never chooses it (§14: never a silent force stop); kept for an
        /// executor's own explicit, already-visible Force Stop.
        case forceStop
        /// Ask before `stop()`. Every guest at quit: `requestStop()` shows a macOS guest's own
        /// dialog and may never shut down (S7), and many Linux guests ignore it (S1) — never
        /// force-stop one silently (CLAUDE.md §14). This holds for the quit
        /// watchdog too: when it fires on an unsettled `askUser` VM, the executor asks rather
        /// than stops. A system quit is no exception: the app may still show an alert while it
        /// holds the logout with `.terminateLater`; if the user doesn't answer, loginwindow
        /// cancels the logout — which leaves the guest running, the safe failure.
        case askUser
    }

    public enum Action: Sendable, Equatable {
        /// Save state; on failure fall back to `shutDown`.
        case suspend
        case shutDown(deadline: TimeInterval, onTimeout: OnTimeout)

        /// May end in the Force Stop prompt: a suspend that fails into a shutdown, or a
        /// shutdown that can time out into one.
        public var mayAskUser: Bool {
            switch self {
            case .suspend: return true
            case .shutDown(let deadline, let onTimeout): return deadline > 0 && onTimeout == .askUser
            }
        }
    }

    public struct Settle: Sendable, Equatable {
        public let machineID: String
        public let action: Action
    }

    public enum Decision: Sendable, Equatable {
        /// Nothing to settle: quit now.
        case terminate
        /// Close windows, go `.accessory`, cancel the termination.
        case stayInBackground
        /// Settle every VM (in parallel), then terminate. `watchdog` bounds the whole quit.
        case settle([Settle], watchdog: TimeInterval)
    }

    // MARK: - Timing

    /// Save at about 6 s/GiB of configured RAM on a loaded 16 GB Mac (S2 worst case).
    public static let suspendSecondsPerGiB: TimeInterval = 6
    public static let suspendBaseSeconds: TimeInterval = 10
    /// Guest shutdown deadlines. Linux guests often ignore `requestStop` entirely (S1), so
    /// theirs is short; a logged-in macOS guest needs longer to close apps.
    public static func shutdownDeadline(for guest: MachineSpec.Guest) -> TimeInterval {
        guest == .macOS ? 60 : 30
    }
    /// Slack after the slowest VM's own deadline for the fallback (force stop / shutdown).
    public static let watchdogMarginSeconds: TimeInterval = 15

    public static func estimatedSeconds(_ action: Action, memoryBytes: UInt64) -> TimeInterval {
        switch action {
        case .suspend:
            let gib = Double(memoryBytes) / Double(1 << 30)
            return suspendBaseSeconds + suspendSecondsPerGiB * gib
        case .shutDown(let deadline, _):
            return deadline
        }
    }

    // MARK: - Decide

    public static func decide(reason: Reason, policy: Policy, running: [Machine]) -> Decision {
        guard !running.isEmpty else { return .terminate }
        if reason == .ordinary && policy == .keepRunning { return .stayInBackground }

        // Linux: suspend where the policy or the situation calls for it — the Suspend policy, and
        // any quit Velox comes back from on its own (system: the next login; update: the
        // relaunch). An explicit Quit under Keep running shuts Linux down: `requestStop` plus a
        // short deadline, then the visible Force Stop prompt if the guest ignored it.
        let linuxSuspends: Bool
        switch (reason, policy) {
        case (_, .shutDown): linuxSuspends = false
        case (_, .suspend): linuxSuspends = true
        case (.system, .keepRunning), (.update, .keepRunning): linuxSuspends = true
        case (.explicit, .keepRunning), (.ordinary, .keepRunning): linuxSuspends = false
        }

        var settles: [Settle] = []
        var watchdog: TimeInterval = 0
        for vm in running {
            let action: Action
            switch vm.guest {
            case .macOS:
                // S7: suspend if supported, otherwise `requestStop` with a
                // timeout, then ask. `requestStop` never shut a logged-in macOS guest down (S7),
                // so it is only chosen when the user picked Shut down, or nothing else exists.
                if policy != .shutDown && vm.canSuspend {
                    action = .suspend
                } else {
                    action = .shutDown(deadline: shutdownDeadline(for: .macOS), onTimeout: .askUser)
                }
            case .linux:
                // §14: never force-stop silently — a Linux guest that ignores
                // `requestStop` (S1 found many do) is asked about, like a macOS one.
                action = linuxSuspends && vm.canSuspend
                    ? .suspend
                    : .shutDown(deadline: shutdownDeadline(for: .linux), onTimeout: .askUser)
            }
            settles.append(Settle(machineID: vm.id, action: action))
            // A failed suspend falls back to a shutdown, so budget for both.
            var budget = estimatedSeconds(action, memoryBytes: vm.memoryBytes)
            if action == .suspend { budget += shutdownDeadline(for: vm.guest) }
            watchdog = max(watchdog, budget)
        }
        return .settle(settles, watchdog: watchdog + watchdogMarginSeconds)
    }

    // MARK: - Classify

    /// `kAEQuitReason` codes that mean logout, restart or shut down.
    public static let systemReasonCodes: Set<String> = ["logo", "rlgo", "rrst", "rsdn", "rest", "shut"]

    /// The reason for a quit, from what `applicationShouldTerminate` can see (S8):
    /// - `reasonAttribute` / `reasonParameter`: the `'why?'` code of
    ///   `NSAppleEventManager.shared().currentAppleEvent`, read as an attribute first, falling
    ///   back to the parameter (**attribute wins when both are present**).
    /// - `willPowerOff`: `NSWorkspace.willPowerOffNotification` arrived for this quit.
    /// - `explicitQuit`: the menu-bar Quit set its flag. `updating`: the updater is quitting.
    ///
    /// No Apple event at all is an in-app `terminate:` (⌘Q, menu); `aevt/quit` without a
    /// reason is the Dock or AppleScript — both ordinary unless a flag says otherwise.
    public static func classify(reasonAttribute: String?, reasonParameter: String?,
                                willPowerOff: Bool, explicitQuit: Bool,
                                updating: Bool) -> Reason {
        if willPowerOff { return .system }
        if let code = reasonAttribute ?? reasonParameter, systemReasonCodes.contains(code) {
            return .system
        }
        if updating { return .update }
        if explicitQuit { return .explicit }
        return .ordinary
    }

    /// The reason of an in-flight settle when another quit arrives: the first one wins, except
    /// that a system reason upgrades an ordinary one (never the other way round).
    public static func merge(inFlight: Reason?, incoming: Reason) -> Reason {
        guard let current = inFlight else { return incoming }
        if current == .ordinary && incoming == .system { return .system }
        return current
    }
}
