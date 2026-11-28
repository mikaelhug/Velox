import AppKit
import SwiftUI
import UserNotifications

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

    /// Background mode: close every window (VMs and their adaptors live in the sessions, so a
    /// VM window closing never stops its VM) and drop the Dock icon.
    static func enterBackground() {
        showBackgroundNoticeOnce()   // first: an alert must come before the windows close
        for window in NSApp.windows where isUserWindow(window) { window.close() }
        NSApp.setActivationPolicy(.accessory)
        isInBackground = true
    }

    /// Back to a normal app with a Dock icon. Called before opening any window.
    static func comeForward() {
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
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
            let allowed = [.authorized, .provisional].contains(settings.authorizationStatus)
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
