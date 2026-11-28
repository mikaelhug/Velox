import Foundation
import VeloxCore

// `velox://vm/<id>[/start|/stop]` handling. The link type itself is `MachineDeepLink`
// (VeloxCore), shared with the CLI's `velox vm open`.

extension MachineController {
    /// Handle one `velox://` link. An unknown VM, or a link that doesn't parse, lands on the
    /// dashboard so the request still ends with a window. Start and stop go through the
    /// session's own capability-gated actions — the same path as the window's buttons (§10).
    func handle(deepLink url: URL) async {
        await loadIfNeeded()
        guard let link = MachineDeepLink(url: url), listing(link.id) != nil else {
            Log.warn("velox:// link ignored: \(url.absoluteString)")
            AppPresence.openDashboard()
            return
        }
        AppPresence.openMachine(id: link.id)
        guard let session = session(link.id) else { return }
        switch link {
        case .open: break
        case .start: await session.start()
        case .stop: await session.shutDown()
        }
    }
}
