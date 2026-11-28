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
    private static let noticeShownKey = "machines.backgroundNoticeShown"

    // MARK: - Setup

    /// Called by the MenuBarExtra label (alive from launch to exit).
    static func capture(_ action: OpenWindowAction) {
        openWindowAction = action
        // Opens asked for before the label existed (a cold launch by a `velox://` link or a
        // `.veloxvm` document): run them now, so every such request still ends with a window.
        let queued = pending
        pending.removeAll()
        for body in queued { _ = open(body) }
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
        for window in NSApp.windows where isUserWindow(window) { window.close() }
        NSApp.setActivationPolicy(.accessory)
        isInBackground = true
        showBackgroundNoticeOnce()
    }

    /// Back to a normal app with a Dock icon. Called before opening any window.
    static func comeForward() {
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
        isInBackground = false
    }

    /// A window appeared (scene `onAppear`, or a window became key): leave background mode.
    static func windowAppeared() {
        guard isInBackground || NSApp.activationPolicy() != .regular else { return }
        comeForward()
    }

    // MARK: - Opening windows

    /// The dashboard. False when no action has been captured yet (very early launch): the
    /// open is queued and runs at `capture(_:)`.
    @discardableResult
    static func openDashboard() -> Bool {
        open { $0(id: WindowID.dashboard) }
    }

    /// One VM's window (a second call focuses the existing one).
    @discardableResult
    static func openMachine(id: String) -> Bool {
        open { $0(id: WindowID.machine, value: MachineWindowTarget(machineID: id)) }
    }

    private static func open(_ body: @escaping (OpenWindowAction) -> Void) -> Bool {
        guard let action = openWindowAction else {
            pending.append(body)
            return false
        }
        comeForward()
        body(action)
        // Cooperative activation: a request from another process may not bring Velox forward
        // (S8 gotcha 3). Never treat `isActive` as proof the window opened.
        NSApp.activate()
        return true
    }

    // MARK: - Notice

    /// Once per user: an AppleScript `quit` that put Velox in the background got -128 "User
    /// canceled", and a Dock Quit with no visible effect is confusing. Short, §13.
    private static func showBackgroundNoticeOnce() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: noticeShownKey), Bundle.main.bundleIdentifier != nil else {
            return
        }
        defaults.set(true, forKey: noticeShownKey)
        postNotice()
    }

    /// Nonisolated on purpose: the completion runs on a UserNotifications queue, and a closure
    /// formed in a `@MainActor` context would trap there (S7).
    nonisolated private static func postNotice() {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = "Velox is still running"
            content.body = "VMs keep running. Quit from the menu bar."
            UNUserNotificationCenter.current().add(
                UNNotificationRequest(identifier: "velox.background", content: content, trigger: nil))
        }
    }
}
