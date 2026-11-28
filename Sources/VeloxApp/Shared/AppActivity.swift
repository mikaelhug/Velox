import Foundation

/// The process's one App Nap activity (§10), shared by the engine and the user's VMs: a napped
/// process has its threads — the engine's and every VM's vCPU and device queues — timer-throttled
/// and pushed to efficiency cores, so a build or a guest crawls exactly when Velox is in the
/// background. It begins when the first holder runs and ends when the last stops;
/// `AllowingIdleSystemSleep`, so the Mac can still sleep when idle (guests pause, the engine's
/// ClockSync re-syncs on wake).
@MainActor
final class AppActivity {
    static let shared = AppActivity()

    enum Holder: Hashable { case engine, machines }

    private var holders: Set<Holder> = []
    private var token: NSObjectProtocol?

    /// Idempotent per holder: holding twice or releasing twice changes nothing.
    func hold(_ holder: Holder, _ running: Bool) {
        if running { holders.insert(holder) } else { holders.remove(holder) }
        if !holders.isEmpty, token == nil {
            token = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep],
                reason: "Velox engine or virtual machines are running")
        } else if holders.isEmpty, let token {
            ProcessInfo.processInfo.endActivity(token)
            self.token = nil
        }
    }
}
