import Foundation

/// One operation per key at a time: a second caller joins the one in flight instead of
/// starting its own (§14: never one action twice on one VM or engine). Any thread.
///
/// ```swift
/// if join.join(id, done) { run { for c in join.finish(id) { c() } } }
/// ```
public final class InFlightJoin<Key: Hashable & Sendable>: Sendable {
    public typealias Completion = @Sendable () -> Void
    private let waiting = Locked([Key: [Completion]]())

    public init() {}

    /// Queue `completion` for `key`. True when nothing was in flight: the caller starts the
    /// operation and calls `finish` when it ends.
    public func join(_ key: Key, _ completion: @escaping Completion) -> Bool {
        waiting.withLock { map in
            if map[key] != nil { map[key]!.append(completion); return false }
            map[key] = [completion]
            return true
        }
    }

    /// End `key`'s operation, returning every completion that waited on it.
    public func finish(_ key: Key) -> [Completion] {
        waiting.withLock { $0.removeValue(forKey: key) ?? [] }
    }
}
