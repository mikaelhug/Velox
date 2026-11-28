import Foundation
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
