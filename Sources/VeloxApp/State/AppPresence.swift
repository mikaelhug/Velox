import AppKit
import SwiftUI
import UserNotifications
import VeloxCore

/// Which VM a machine window shows. Codable + Hashable for `WindowGroup(for:)`: SwiftUI
/// restores open VM windows across launches by this value, so it carries only the stable id.
struct MachineWindowTarget: Codable, Hashable, Identifiable {
    let machineID: String
    var id: String { machineID }
}

/// Velox's presence on screen: the Dock icon (activation policy) and the one way non-SwiftUI
/// code opens a window.
///
/// **Background mode** (S8). VMs run in the app process, so quitting would be a power cut for
/// each of them. With the default quit policy an ordinary ⌘Q / Dock Quit instead closes every
/// window and switches to `.accessory`: no Dock icon, the menu bar item stays, VMs and the
/// engine keep running. Every way back — reopen (Finder/Spotlight/`open`), a `velox://` link, a
/// `.veloxvm` document, a window opened from the menu bar — goes through `comeForward()`:
/// `.regular` first, then the window, then `activate()`. All three steps are idempotent.
///
/// **Opening windows from outside SwiftUI.** `OpenWindowAction` exists only in a view's
/// environment, and with every window closed no view is left to ask. The MenuBarExtra *label*
/// is instantiated at launch and lives for the process (S8 §5), so it hands its action to
/// `capture(_:)`; a captured action keeps working after its view's window closed.
@MainActor
enum AppPresence {
    private static var openWindowAction: OpenWindowAction?
    private static var observers: [NSObjectProtocol] = []

    /// True between `enterBackground()` and the next `comeForward()`.
    private(set) static var isInBackground = false

    /// `UserDefaults` key for the one-time "keeps running" notice.
    nonisolated private static let noticeShownKey = "machines.backgroundNoticeShown"
    /// Whether the notice can be a notification; read when the first VM starts
    /// (`prepareBackgroundNotice`), never asked for at quit.
    private static var notificationsAllowed = false
    /// The notice's text, shared by the alert and the notification.
    nonisolated private static let noticeTitle = "Velox is still running"
    nonisolated private static let noticeBody = "VMs stay on. Quit from the menu bar."

    // MARK: - Setup

    /// Called by the MenuBarExtra label (alive from launch to exit).
    static func capture(_ action: OpenWindowAction) {
        openWindowAction = action
        // Opens asked for before the label existed (a cold launch by a `velox://` link or a
        // `.veloxvm` document): run them now, so every such request still ends with a window.
        let queued = pending
        pending.removeAll()
        for body in queued { open(body) }
    }

    /// Opens requested before `capture(_:)` ran, in order.
    private static var pending: [(OpenWindowAction) -> Void] = []

    /// Promote to `.regular` whenever a real window becomes key — so an `openWindow` from a
    /// view we don't own (the menu-bar panel's buttons, a command) restores the Dock icon too.
    /// The menu-bar panel itself is an `NSPanel` and never counts. Idempotent.
    static func installObservers() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didBecomeMainNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { note in
                let window = note.object as? NSWindow
                MainActor.assumeIsolated {
                    guard let window, isUserWindow(window) else { return }
                    windowAppeared()
                }
            })
        }
    }

    private static func isUserWindow(_ window: NSWindow) -> Bool {
        !(window is NSPanel) && window.canBecomeMain && window.isVisible
    }

    // MARK: - Policy

    /// A window background mode closes: every titled, non-panel window that is open — on
    /// screen, minimized, or behind a hidden app. Unlike `isUserWindow` this can't require
    /// `isVisible`: a minimized window, and every window of a hidden app, reports false, and
    /// left open it keeps its VM view bound (sampler, USB holds) and reappears later. Borderless
    /// helpers (the thumbnailer's host window, the status item) have `canBecomeMain == false`.
    /// Without the hidden/minimized cases, `isVisible` still excludes a window SwiftUI already
    /// closed but keeps in `NSApp.windows`.
    private static func isOpenUserWindow(_ window: NSWindow) -> Bool {
        !(window is NSPanel) && window.canBecomeMain
            && (window.isVisible || window.isMiniaturized || NSApp.isHidden)
    }

    /// Background mode: close every window (VMs and their adaptors live in the sessions, so a
    /// VM window closing never stops its VM) and drop the Dock icon.
    ///
    /// A window with unapplied edits (`isDocumentEdited`, set by VM Settings' dirty-close
    /// guard) is closed with `performClose`, so its `windowShouldClose` asks Apply / Discard /
    /// Cancel — a bare `close()` skips the delegate and drops the edits. While one is still
    /// asking, Velox stays a regular app with that window in front; the next ⌘Q (after Apply
    /// or Discard closed it) finishes the move to the background.
    static func enterBackground() {
        // `close()` posts `willClose` synchronously, so this records exactly which windows
        // actually closed — a guarded `performClose` that asked instead posts nothing.
        let closed = ClosedWindows()
        let token = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: nil, queue: nil
        ) { note in
            guard let window = note.object as? NSWindow else { return }
            let id = ObjectIdentifier(window)
            MainActor.assumeIsolated { _ = closed.ids.insert(id) }
        }
        let windows = NSApp.windows.filter(isOpenUserWindow)
        for window in windows {
            if window.isDocumentEdited { window.performClose(nil) } else { window.close() }
        }
        NotificationCenter.default.removeObserver(token)

        let asking = windows.filter { !closed.ids.contains(ObjectIdentifier($0)) }
        guard asking.isEmpty else {
            // Bring the question where the user can answer it: a hidden app or a minimized
            // window would hold it out of sight.
            if NSApp.isHidden { NSApp.unhide(nil) }
            for window in asking where window.isMiniaturized { window.deminiaturize(nil) }
            asking.first?.makeKeyAndOrderFront(nil)
            NSApp.activate()
            Log.info("quit: unapplied VM settings — asking before going to the background")
            return
        }
        // Only a quit that really goes to the background explains itself — not one held by a
        // settings question. While Velox is still regular and active, so the alert comes front.
        showBackgroundNoticeOnce()
        NSApp.setActivationPolicy(.accessory)
        isInBackground = true
        resignActive()
    }

    /// Give the front to the next app. An `.accessory` app that is still active keeps its main
    /// menu and key focus with no window left, so a second ⌘Q would reach Velox and be read as
    /// the user insisting (`quitCameFromBackground`) — settling every VM the policy said to keep.
    /// Deactivating, not `hide`: a hidden app also holds back the windows it orders front, and
    /// the menu-bar panel must keep opening. After the terminate reply, so AppKit has finished
    /// the ⌘Q (menu flash, Apple event) that is still on the stack; skipped when a window came
    /// back first.
    private static func resignActive() {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard isInBackground, NSApp.isActive else { return }
                NSApp.deactivate()
            }
        }
    }

    /// Windows that posted `willClose` during `enterBackground`'s close pass.
    private final class ClosedWindows: @unchecked Sendable {
        /// Touched only on the main actor (the observer is synchronous, posted from main).
        var ids: Set<ObjectIdentifier> = []
    }

    /// Back to a normal app with a Dock icon. Called before opening any window.
    static func comeForward() {
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
        // A window ordered front by a hidden app stays out of sight (⌘H, then ⌘Q, then a
        // window from the menu bar).
        if NSApp.isHidden { NSApp.unhide(nil) }
        isInBackground = false
    }

    /// A user window became key or main (`installObservers`): leave background mode.
    static func windowAppeared() {
        guard isInBackground || NSApp.activationPolicy() != .regular else { return }
        comeForward()
    }

    // MARK: - Opening windows

    /// The dashboard. Before `capture(_:)` (very early launch) the open is queued.
    static func openDashboard() {
        open { $0(id: WindowID.dashboard) }
    }

    /// One VM's window (a second call focuses the existing one).
    static func openMachine(id: String) {
        open { $0(id: WindowID.machine, value: MachineWindowTarget(machineID: id)) }
    }

    /// The app's Settings window.
    static func openSettings() {
        open { $0(id: WindowID.settings) }
    }

    /// One VM's settings window (a second call focuses the existing one).
    static func openMachineSettings(id: String) {
        open { $0(id: WindowID.machineSettings, value: MachineSettingsTarget(machineID: id)) }
    }

    private static func open(_ body: @escaping (OpenWindowAction) -> Void) {
        guard let action = openWindowAction else {
            pending.append(body)
            return
        }
        comeForward()
        body(action)
        // Cooperative activation: a request from another process may not bring Velox forward
        // (S8 gotcha 3). Never treat `isActive` as proof the window opened.
        NSApp.activate()
    }

    // MARK: - Notice

    /// Once per user: an AppleScript `quit` that put Velox in the background got -128 "User
    /// canceled", and a Dock Quit with no visible effect is confusing. A notification when
    /// they are allowed, otherwise an alert. Short, §13.
    private static func showBackgroundNoticeOnce() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: noticeShownKey), Bundle.main.bundleIdentifier != nil else {
            return
        }
        if notificationsAllowed {
            postNotice()
            return
        }
        let alert = NSAlert()
        alert.messageText = noticeTitle
        alert.informativeText = noticeBody
        alert.alertStyle = .informational
        alert.showsSuppressionButton = true
        alert.suppressionButton?.state = .on
        NSApp.activate()
        alert.runModal()
        if alert.suppressionButton?.state == .on { defaults.set(true, forKey: noticeShownKey) }
    }

    /// Read whether the notice may be a notification, ahead of the quit that shows it. Called
    /// when the first VM starts (`MachineController.recount`): only a running VM puts Velox in
    /// the background. Nothing to read once the notice was shown.
    static func prepareBackgroundNotice() {
        guard !UserDefaults.standard.bool(forKey: noticeShownKey) else { return }
        readNotificationSettings()
    }

    /// Nonisolated on purpose: the completions run on a UserNotifications queue, and a closure
    /// formed in a `@MainActor` context would trap there (S7).
    nonisolated private static func readNotificationSettings() {
        guard Bundle.main.bundleIdentifier != nil else { return }
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            // Only a notification that shows: `.provisional` delivers quietly to Notification
            // Center, and banners/alerts turned off show nothing — both fall back to the alert.
            let allowed = settings.authorizationStatus == .authorized
                && settings.alertSetting == .enabled && settings.alertStyle != .none
            Task { @MainActor in notificationsAllowed = allowed }
        }
    }

    nonisolated private static func postNotice() {
        let content = UNMutableNotificationContent()
        content.title = noticeTitle
        content.body = noticeBody
        let request = UNNotificationRequest(identifier: "velox.background", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if error == nil { UserDefaults.standard.set(true, forKey: noticeShownKey) }
        }
    }
}
