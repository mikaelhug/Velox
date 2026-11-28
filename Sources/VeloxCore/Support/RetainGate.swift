import Foundation

/// The one retain/release + grace mechanism for view-driven work (§10): a live source
/// (stats streams, a sampler) runs only while at least one view retains it, and stops a
/// short `grace` after the last release — so a pane switch (release-then-retain) never
/// tears down and re-establishes everything.
///
/// - `onActive` runs on the first retain after idle (0 → 1, or a retain that cancelled
///   nothing because the gate had already gone idle).
/// - `onIdle` runs when the grace elapses with no retain in between, and on `reset()`.
///
/// Extracted verbatim from `StatsStore` (same counting, same 1.5 s default, same
/// cancel-on-retain), so its behaviour there is unchanged. Lives in VeloxCore (Foundation
/// only) so `velox-selftest` pins it; the SwiftUI side (`Retainable`, `View.retaining`) stays
/// in the app.
@MainActor
public final class RetainGate {
    private let grace: Duration
    private let onActive: @MainActor () -> Void
    private let onIdle: @MainActor () -> Void

    public private(set) var count = 0
    /// True between `onActive` and `onIdle`.
    public private(set) var isActive = false
    private var pendingIdle: Task<Void, Never>?

    public init(grace: Duration = .seconds(1.5),
         onActive: @escaping @MainActor () -> Void,
         onIdle: @escaping @MainActor () -> Void) {
        self.grace = grace
        self.onActive = onActive
        self.onIdle = onIdle
    }

    public func retain() {
        count += 1
        pendingIdle?.cancel(); pendingIdle = nil
        if !isActive { isActive = true; onActive() }
    }

    public func release() {
        count = max(0, count - 1)
        guard count == 0 else { return }
        pendingIdle?.cancel()
        let grace = self.grace
        pendingIdle = Task { [weak self] in
            try? await Task.sleep(for: grace)
            guard let self, !Task.isCancelled, self.count == 0 else { return }
            self.pendingIdle = nil
            self.isActive = false
            self.onIdle()
        }
    }

    /// Full stop, ignoring outstanding retains (e.g. engine teardown). Always runs `onIdle`.
    public func reset() {
        count = 0
        pendingIdle?.cancel(); pendingIdle = nil
        isActive = false
        onIdle()
    }
}
