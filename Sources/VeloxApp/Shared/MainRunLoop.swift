import Foundation

/// The one way the quit path reaches the main thread (§10). While AppKit waits out a
/// `.terminateLater` it spins a nested run loop in which the main *queue* may never drain, so
/// `DispatchQueue.main` and `Task` hops can be lost. A block queued on the main run loop in the
/// modes that nested loop (and a modal alert) run in always lands.
enum MainRunLoop {
    nonisolated static func perform(_ body: @escaping @MainActor @Sendable () -> Void) {
        RunLoop.main.perform(inModes: [.common, .default, .modalPanel]) {
            MainActor.assumeIsolated(body)
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }
}
