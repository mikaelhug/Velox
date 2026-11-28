import SwiftUI
import VeloxCore

/// Something a visible view keeps alive while it is on screen — see `View.retaining(_:)`.
/// `retain()`/`release()` are balanced by the modifier's keep-alive task.
@MainActor
protocol Retainable: AnyObject {
    func retain()
    func release()
}

/// `RetainGate` (VeloxCore) is the one gate; this conformance lets a view retain it directly.
extension RetainGate: Retainable {}

extension View {
    /// Keep `target` retained — its work running — while this view is on screen. The
    /// keep-alive task holds until the view disappears (the `.task` is cancelled), then
    /// releases; the target stops after the last release (with its `RetainGate` grace).
    func retaining(_ target: some Retainable) -> some View {
        task {
            target.retain()
            defer { target.release() }
            while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
        }
    }

    /// `retaining(_:)` while `target` is non-nil. The keep-alive rides on a background view,
    /// so this view's identity never changes with it; a different target is a new keep-alive.
    func retaining<Target: Retainable>(_ target: Target?) -> some View {
        background {
            if let target { Color.clear.retaining(target).id(ObjectIdentifier(target)) }
        }
    }

    /// `retaining(_:)` only while `active`.
    func retaining(_ target: some Retainable, while active: Bool) -> some View {
        retaining(active ? target : nil)
    }
}
