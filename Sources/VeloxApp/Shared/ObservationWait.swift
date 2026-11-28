import Foundation
import Observation

/// The one "run this once an observed condition holds" (§8, §10): the change is the event,
/// never a poll. `onChange` fires before the write lands, so the condition is re-read on the
/// next main turn and the tracking re-armed until it holds.
@MainActor
enum ObservationWait {
    /// How the re-read reaches main. `.runLoop` for a wait inside AppKit's terminate loop,
    /// where the main queue may not drain (`MainRunLoop`).
    enum Hop: Sendable {
        case mainQueue
        case runLoop
    }

    /// Calls `body` on main once `condition` is true — at once when it already is.
    static func until(_ condition: @escaping @MainActor @Sendable () -> Bool,
                      hop: Hop = .mainQueue,
                      then body: @escaping @MainActor @Sendable () -> Void) {
        if condition() { body(); return }
        withObservationTracking {
            _ = condition()
        } onChange: {
            let recheck: @MainActor @Sendable () -> Void = { until(condition, hop: hop, then: body) }
            switch hop {
            case .mainQueue: DispatchQueue.main.async { MainActor.assumeIsolated(recheck) }
            case .runLoop: MainRunLoop.perform(recheck)
            }
        }
    }
}
