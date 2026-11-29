import AppKit
@preconcurrency import Virtualization
import VeloxCore

/// The one place thumbnails are taken, for every machine, window open or not.
///
/// **Events only** (§8): a running VM is captured when it pauses, stops or starts saving
/// (any source: window, menu bar, table, quit), when its window closes, and when a caller
/// asks right before a Shut Down (`capture`). Never on a timer.
///
/// **Which view:** the machine's open window when there is one. Otherwise a view in one
/// never-shown borderless `NSWindow` (auto-resize off), bound to the session's adaptor — a
/// bare windowless view gets no frames. The handoff never binds two views at once: a
/// window appearing drops the offscreen view first; the offscreen view rebinds only after the
/// window's view is gone. If the surface lookup fails, the last saved PNG stays.
///
/// **Why the offscreen view stays bound while the VM runs**, rather than binding on capture:
/// a freshly bound view has no frame until VZ's first scanout lands, and every capture is
/// taken right before the frame goes away — a Shut Down or Force Stop that follows at once, a
/// guest pausing or stopping itself, and the quit's copy (`quitItems`), which must be
/// synchronous because main may not drain again before the process exits (S8). Binding on
/// demand would delay each stop by that wait, or capture nothing. The view sits in a window
/// that is never ordered in, so nothing composites it.
@MainActor
@Observable
final class MachineThumbnailer {
    static let shared = MachineThumbnailer()

    /// Bumped per machine after every saved `Thumbnail.png`, so views showing it reload.
    private var revisions: [String: Int] = [:]
    func revision(_ id: String) -> Int { revisions[id, default: 0] }

    private struct Offscreen {
        let view: VZVirtualMachineView
        let screen: MachineScreen
        let boot: Date
        /// The session the screen resolves its thumbnail URL through. A VM removed and added
        /// back keeps its id but is a new session: its screen is never reused.
        let owner: ObjectIdentifier
    }

    @ObservationIgnored private weak var controller: MachineController?
    @ObservationIgnored private var windowScreens: [String: MachineScreen] = [:]
    @ObservationIgnored private var offscreen: [String: Offscreen] = [:]
    @ObservationIgnored private var binding: [String: Date] = [:]
    @ObservationIgnored private var lastState: [String: MachineRunState] = [:]
    @ObservationIgnored private var host: NSWindow?

    /// Offscreen view size. Auto-resize is off, so this never reconfigures the guest.
    private static let offscreenSize = NSSize(width: 1280, height: 800)

    /// Start following `controller`'s machines. Idempotent; call once at launch.
    func track(_ controller: MachineController) {
        guard self.controller == nil else { return }
        self.controller = controller
        observe()
    }

    /// Capture `id` now (right before a Shut Down). No-op without a bound view.
    func capture(_ id: String) {
        (windowScreens[id] ?? offscreen[id]?.screen)?.captureThumbnail()
    }

    /// A machine window appeared: it owns the screen from now on.
    func windowAppeared(_ screen: MachineScreen) {
        windowScreens[screen.machineID] = screen
        dropOffscreen(screen.machineID)
    }

    /// A machine window went away. Rebind offscreen on the next turn, after SwiftUI has
    /// dismantled the window's view (one bound view at a time).
    func windowDisappeared(_ screen: MachineScreen) {
        guard windowScreens[screen.machineID] === screen else { return }
        windowScreens[screen.machineID] = nil
        DispatchQueue.main.async { MainActor.assumeIsolated { self.reconcile() } }
    }

    func didSave(_ id: String) { revisions[id, default: 0] &+= 1 }

    // MARK: - Events

    /// Observation re-arms after each change: the session's state and boot are the events.
    private func observe() {
        guard let controller else { return }
        withObservationTracking {
            _ = controller.runningCount
            _ = controller.listings
            for session in controller.sessions {
                _ = session.state
                _ = session.startedAt
            }
        } onChange: { [weak self] in
            // `onChange` fires before the write lands: act on the next main turn.
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.observe() } }
        }
        reconcile()
    }

    private func reconcile() {
        guard let controller else { return }
        let sessions = controller.sessions
        for session in sessions {
            let old = lastState[session.id], new = session.state
            lastState[session.id] = new
            if old == .running, new == .paused || new == .stopping || new == .saving {
                capture(session.id)
            }
            syncOffscreen(session)
        }
        let known = Set(sessions.map(\.id))
        for id in offscreen.keys where !known.contains(id) { dropOffscreen(id) }
        lastState = lastState.filter { known.contains($0.key) }
    }

    // MARK: - Offscreen views

    private func syncOffscreen(_ session: MachineSession) {
        let id = session.id
        guard windowScreens[id] == nil, session.isLive, session.state != .installing,
              let boot = session.startedAt else {
            dropOffscreen(id)
            return
        }
        if offscreen[id]?.boot == boot || binding[id] == boot { return }
        binding[id] = boot
        Task { [weak self, weak session] in
            let adaptor = await session?.viewAdaptor()
            guard let self else { return }
            defer { if self.binding[id] == boot { self.binding[id] = nil } }
            // Still wanted for this boot, and no window took over meanwhile.
            guard let session, let adaptor, self.windowScreens[id] == nil, session.isLive,
                  session.startedAt == boot, self.binding[id] == boot else { return }
            self.bindOffscreen(session, adaptor: adaptor, boot: boot)
        }
    }

    private func bindOffscreen(_ session: MachineSession, adaptor: VZVirtualMachineViewAdaptor, boot: Date) {
        let id = session.id, owner = ObjectIdentifier(session)
        if let current = offscreen[id], current.owner != owner { dropOffscreen(id) }
        let view: VZVirtualMachineView
        let screen: MachineScreen
        if let current = offscreen[id] {
            view = current.view
            screen = current.screen
        } else {
            view = VZVirtualMachineView(frame: NSRect(origin: .zero, size: Self.offscreenSize))
            view.automaticallyReconfiguresDisplay = false
            view.capturesSystemKeys = false
            hostWindow().contentView?.addSubview(view)
            // Resolved per capture: a VM moved while it runs keeps saving into its new bundle.
            let fallback = session.bundle.thumbnailURL
            screen = MachineScreen(machineID: id) { [weak session] in
                session?.bundle.thumbnailURL ?? fallback
            }
            screen.view = view
        }
        view.adaptor = adaptor
        offscreen[id] = Offscreen(view: view, screen: screen, boot: boot, owner: owner)
    }

    private func dropOffscreen(_ id: String) {
        binding[id] = nil
        guard let entry = offscreen.removeValue(forKey: id) else { return }
        entry.screen.view = nil
        entry.view.adaptor = nil
        entry.view.removeFromSuperview()
    }

    /// Never ordered in: no Dock, no Mission Control, no focus — just a backing for frames.
    private func hostWindow() -> NSWindow {
        if let host { return host }
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: Self.offscreenSize),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSView(frame: NSRect(origin: .zero, size: Self.offscreenSize))
        window.contentView?.wantsLayer = true
        host = window
        return window
    }
}
