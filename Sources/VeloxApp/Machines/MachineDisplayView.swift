import AppKit
import ImageIO
import IOSurface
import SwiftUI
import UniformTypeIdentifiers
@preconcurrency import Virtualization
import VeloxCore

/// The VM's screen: a `VZVirtualMachineView` bound **only** through the session's adaptor (S1).
///
/// The adaptor is opaque and outlives this view: closing the window tears down only the view
/// (`dismantleNSView` → `adaptor = nil`), and the next window binds the same adaptor again, so
/// a VM never notices its window closing. A restart of the same machine keeps rendering into an
/// already-bound view; a new boot hands a new adaptor, which `updateNSView` rebinds.
struct MachineDisplayView: NSViewRepresentable {
    let adaptor: VZVirtualMachineViewAdaptor
    /// Changes whenever `adaptor` does (the adaptor is an opaque struct, no identity of its own).
    let generation: Int
    /// ⌘Tab, ⌘Space and friends go to the guest while the view is first responder of the key
    /// window (S1 g — per view, a manual check).
    let capturesSystemKeys: Bool
    /// macOS guests on; Linux opt-in (GNOME adopts a resize unreliably, S1 c). Off, VZ scales
    /// the guest's fixed boot size into the view.
    let autoResize: Bool
    /// Shared with the window, which asks it for thumbnails on events.
    let screen: MachineScreen

    final class Coordinator {
        var bound: Int?
        weak var screen: MachineScreen?
        init(screen: MachineScreen) { self.screen = screen }
    }

    func makeCoordinator() -> Coordinator { Coordinator(screen: screen) }

    func makeNSView(context: Context) -> VZVirtualMachineView {
        let view = VZVirtualMachineView()
        view.capturesSystemKeys = capturesSystemKeys
        view.automaticallyReconfiguresDisplay = autoResize
        screen.view = view
        return view
    }

    func updateNSView(_ view: VZVirtualMachineView, context: Context) {
        if view.capturesSystemKeys != capturesSystemKeys { view.capturesSystemKeys = capturesSystemKeys }
        if view.automaticallyReconfiguresDisplay != autoResize {
            view.automaticallyReconfiguresDisplay = autoResize
        }
        guard context.coordinator.bound != generation else { return }
        view.adaptor = adaptor
        context.coordinator.bound = generation
        // Keys go to the guest as soon as the screen appears, not after a first click.
        Task { @MainActor [weak view] in
            guard let view, let window = view.window else { return }
            window.makeFirstResponder(view)
        }
    }

    static func dismantleNSView(_ view: VZVirtualMachineView, coordinator: Coordinator) {
        // Last chance at this frame: the window closed while the VM keeps running.
        coordinator.screen?.viewWillUnbind(view)
        view.adaptor = nil
        coordinator.bound = nil
    }
}

/// One bound screen's handle, for thumbnails: a machine window's, or the offscreen one
/// `MachineThumbnailer` keeps while no window is open.
///
/// **Thumbnails** (S1 f): every AppKit/CoreAnimation render path of a `VZVirtualMachineView`
/// is blank, and screen capture needs Screen Recording. What works without any TCC prompt is
/// reading the framebuffer view's own IOSurface (its `CALayer.contents`) and copying the bytes
/// as XRGB (`.noneSkipFirst`: the guest's X byte is 0, so anything that honours alpha is
/// transparent). ~0.5 ms. That layer is private view hierarchy, so a lookup that finds no
/// surface simply means "no new thumbnail" — the last saved `Thumbnail.png` stays.
///
/// Captured on **events only** (§8), never on a timer — see `MachineThumbnailer`.
@MainActor
final class MachineScreen {
    weak var view: VZVirtualMachineView?
    let machineID: String
    /// Where captures go (`MachineBundle.thumbnailURL`).
    let thumbnailURL: URL
    /// Called when the view is about to be unbound, with `true` when a capture is wanted
    /// (the VM is still live — not when the view goes because the VM stopped).
    var shouldCaptureOnClose: () -> Bool = { false }

    init(machineID: String, thumbnailURL: URL) {
        self.machineID = machineID
        self.thumbnailURL = thumbnailURL
    }

    /// Longest side of the saved PNG.
    nonisolated static let thumbnailMaxPixels = 640

    fileprivate func viewWillUnbind(_ unbinding: VZVirtualMachineView) {
        if shouldCaptureOnClose() { captureThumbnail(from: unbinding) }
        if view === unbinding { view = nil }
    }

    /// Copy the current frame and write it (scaled) to `thumbnailURL` off the main actor.
    func captureThumbnail() {
        guard let view else { return }
        captureThumbnail(from: view)
    }

    private func captureThumbnail(from view: VZVirtualMachineView) {
        guard let frame = Self.framebufferSurface(in: view).flatMap(FrameCopy.init) else { return }
        let url = thumbnailURL, id = machineID
        Task.detached(priority: .utility) {
            guard frame.write(to: url, maxPixels: Self.thumbnailMaxPixels) else { return }
            await MachineThumbnailer.shared.didSave(id)
        }
    }

    /// The `_VZFramebufferView` layer's IOSurface, or nil when the private hierarchy changed.
    private static func framebufferSurface(in view: NSView) -> IOSurfaceRef? {
        func surface(_ layer: CALayer) -> IOSurfaceRef? {
            if let contents = layer.contents,
               CFGetTypeID(contents as CFTypeRef) == IOSurfaceGetTypeID() {
                return (contents as! IOSurfaceRef)
            }
            for sub in layer.sublayers ?? [] {
                if let found = surface(sub) { return found }
            }
            return nil
        }
        func search(_ v: NSView) -> IOSurfaceRef? {
            if let layer = v.layer, let found = surface(layer) { return found }
            for sub in v.subviews {
                if let found = search(sub) { return found }
            }
            return nil
        }
        return search(view)
    }

    /// The saved thumbnail, if any. Small PNG: read on demand when the overlay shows.
    static func loadThumbnail(_ url: URL) -> NSImage? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return NSImage(contentsOf: url)
    }
}

/// A Sendable copy of one framebuffer (BGRA bytes, XRGB semantics), taken under the surface
/// lock so the guest can keep drawing while it is encoded elsewhere.
private struct FrameCopy: Sendable {
    let width: Int
    let height: Int
    let bytesPerRow: Int
    let bytes: Data

    init?(_ surface: IOSurfaceRef) {
        guard IOSurfaceGetBytesPerElement(surface) == 4 else { return nil }
        IOSurfaceLock(surface, .readOnly, nil)
        defer { IOSurfaceUnlock(surface, .readOnly, nil) }
        width = IOSurfaceGetWidth(surface)
        height = IOSurfaceGetHeight(surface)
        bytesPerRow = IOSurfaceGetBytesPerRow(surface)
        guard width > 0, height > 0 else { return nil }
        bytes = Data(bytes: IOSurfaceGetBaseAddress(surface), count: bytesPerRow * height)
    }

    /// A blanked guest screen (screensaver, mid-reboot) must not replace a useful thumbnail.
    private var looksBlank: Bool {
        bytes.withUnsafeBytes { raw -> Bool in
            let p = raw.bindMemory(to: UInt8.self)
            let step = max(1, (width * height) / 2048)
            var pixel = 0
            while pixel < width * height {
                let offset = (pixel / width) * bytesPerRow + (pixel % width) * 4
                // BGRX: any colour channel above near-black counts.
                if p[offset] > 8 || p[offset + 1] > 8 || p[offset + 2] > 8 { return false }
                pixel += step
            }
            return true
        }
    }

    /// Scale and write a PNG atomically. False when nothing was written.
    func write(to url: URL, maxPixels: Int) -> Bool {
        guard !looksBlank,
              let provider = CGDataProvider(data: bytes as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return false }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue
                                | CGBitmapInfo.byteOrder32Little.rawValue)
        guard let full = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                 bytesPerRow: bytesPerRow, space: space, bitmapInfo: info,
                                 provider: provider, decode: nil, shouldInterpolate: false,
                                 intent: .defaultIntent) else { return false }
        let scale = min(1, Double(maxPixels) / Double(max(width, height)))
        let w = max(1, Int(Double(width) * scale)), h = max(1, Int(Double(height) * scale))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: info.rawValue) else { return false }
        ctx.interpolationQuality = .high
        ctx.draw(full, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let scaled = ctx.makeImage() else { return false }

        let staging = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(getpid()).tmp")
        guard let dest = CGImageDestinationCreateWithURL(staging as CFURL, UTType.png.identifier as CFString,
                                                         1, nil) else { return false }
        CGImageDestinationAddImage(dest, scaled, nil)
        guard CGImageDestinationFinalize(dest) else {
            try? FileManager.default.removeItem(at: staging)
            return false
        }
        // A thumbnail is a cache: a rename is enough, no fsync.
        guard rename(staging.path, url.path) == 0 else {
            try? FileManager.default.removeItem(at: staging)
            return false
        }
        return true
    }
}

/// The one place thumbnails are taken, for every machine, window open or not (S1, S10).
///
/// **Events only** (§8): a running VM is captured when it pauses, stops or starts saving
/// (any source: window, menu bar, table, quit), when its window closes, and when a caller
/// asks right before a Shut Down (`capture`). Never on a timer.
///
/// **Which view:** the machine's open window when there is one. Otherwise a view in one
/// never-shown borderless `NSWindow` (auto-resize off), bound to the session's adaptor — a
/// bare windowless view gets no frames (S1). The handoff never binds two views at once: a
/// window appearing drops the offscreen view first; the offscreen view rebinds only after the
/// window's view is gone. If the surface lookup fails, the last saved PNG stays.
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

    fileprivate func didSave(_ id: String) { revisions[id, default: 0] &+= 1 }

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
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.reconcile()
                    self?.observe()
                }
            }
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
            self.bindOffscreen(id, adaptor: adaptor, boot: boot, url: session.bundle.thumbnailURL)
        }
    }

    private func bindOffscreen(_ id: String, adaptor: VZVirtualMachineViewAdaptor, boot: Date, url: URL) {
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
            screen = MachineScreen(machineID: id, thumbnailURL: url)
            screen.view = view
        }
        view.adaptor = adaptor
        offscreen[id] = Offscreen(view: view, screen: screen, boot: boot)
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
