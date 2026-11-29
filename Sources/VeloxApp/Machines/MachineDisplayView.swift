import AppKit
import ImageIO
import IOSurface
import SwiftUI
import UniformTypeIdentifiers
@preconcurrency import Virtualization
import VeloxCore

/// The VM's screen: a `VZVirtualMachineView` bound **only** through the session's adaptor.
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
    /// window (per view, a manual check). The caller turns it off while a card covers the screen.
    let capturesSystemKeys: Bool
    /// False while a card covers the screen (paused, a blocking save): the view gives up the
    /// keyboard, so the card's buttons and ⌘-Tab work, and takes it back when the card goes.
    var interactive = true
    /// macOS guests on; Linux opt-in (GNOME adopts a resize unreliably). Off, VZ scales
    /// the guest's fixed boot size into the view.
    let autoResize: Bool
    /// Shared with the window, which asks it for thumbnails on events.
    let screen: MachineScreen
    /// The view took the keyboard on a bind.
    var onFocus: @MainActor () -> Void = {}

    final class Coordinator {
        var bound: Int?
        /// `interactive` as last applied, so focus moves only on a change.
        var interactive: Bool?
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
        let coordinator = context.coordinator
        let rebind = coordinator.bound != generation
        if rebind {
            view.adaptor = adaptor
            coordinator.bound = generation
        }
        guard rebind || coordinator.interactive != interactive else { return }
        coordinator.interactive = interactive
        // Responder changes wait for the next turn: never mid view update, and after the view
        // is in its window. Keys go to the guest as soon as the screen appears (or its card
        // goes), not after a first click.
        if interactive {
            let focused = onFocus
            Task { @MainActor [weak view] in
                guard let view, let window = view.window, window.makeFirstResponder(view) else { return }
                focused()
            }
        } else {
            Task { @MainActor [weak view] in
                guard let view, let window = view.window, window.firstResponder === view else { return }
                window.makeFirstResponder(nil)
            }
        }
    }

    static func dismantleNSView(_ view: VZVirtualMachineView, coordinator: Coordinator) {
        // Last chance at this frame: the window closed while the VM keeps running.
        coordinator.screen?.viewWillUnbind(view)
        view.adaptor = nil
        coordinator.bound = nil
        coordinator.interactive = nil
    }
}

/// One bound screen's handle, for thumbnails: a machine window's, or the offscreen one
/// `MachineThumbnailer` keeps while no window is open.
///
/// **Thumbnails** (measured in `docs/spikes/2026-11-S1-vm-window.md`): every AppKit/CoreAnimation
/// render path of a `VZVirtualMachineView` is blank, and screen capture needs Screen Recording.
/// What works without any TCC prompt is reading the framebuffer view's own IOSurface (its
/// `CALayer.contents`) and copying the bytes as XRGB (`.noneSkipFirst`: the guest's X byte is 0, so anything that honours alpha is
/// transparent). ~0.5 ms. That layer is private view hierarchy, so a lookup that finds no
/// surface simply means "no new thumbnail" — the last saved `Thumbnail.png` stays.
///
/// Captured on **events only** (§8), never on a timer — see `MachineThumbnailer`.
@MainActor
final class MachineScreen {
    weak var view: VZVirtualMachineView?
    let machineID: String
    /// Where captures go (`MachineBundle.thumbnailURL`), resolved per capture: a VM moved while
    /// its screen is bound keeps saving into its new bundle.
    let thumbnailURL: @MainActor () -> URL
    /// Called when the view is about to be unbound, with `true` when a capture is wanted
    /// (the VM is still live — not when the view goes because the VM stopped).
    var shouldCaptureOnClose: () -> Bool = { false }

    init(machineID: String, thumbnailURL: @escaping @MainActor () -> URL) {
        self.machineID = machineID
        self.thumbnailURL = thumbnailURL
    }

    /// Longest side of the saved PNG.
    nonisolated static let thumbnailMaxPixels = 640

    fileprivate func viewWillUnbind(_ unbinding: VZVirtualMachineView) {
        if shouldCaptureOnClose() { captureThumbnail(from: unbinding) }
        if view === unbinding { view = nil }
    }

    /// Copy the current frame and write it (scaled) to `thumbnailURL()` off the main actor.
    func captureThumbnail() {
        guard let view else { return }
        captureThumbnail(from: view)
    }

    private func captureThumbnail(from view: VZVirtualMachineView) {
        guard let frame = Self.framebufferSurface(in: view).flatMap(FrameCopy.init) else { return }
        let url = thumbnailURL(), id = machineID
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
