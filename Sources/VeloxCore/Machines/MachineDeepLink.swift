import Foundation

/// `velox://vm/<id>[/start|/stop]`: the links `velox vm open` sends (`open velox://vm/<id>`)
/// and that a user can paste into Safari, Shortcuts or a script.
///
/// - `velox://vm/<id>` opens the VM's window and starts nothing (looking never boots a VM).
/// - `…/start` opens the window, then boots (or resumes) the VM.
/// - `…/stop` opens the window, then asks the guest to shut down; past its deadline the
///   window offers Force Stop, exactly like the toolbar button. A link never pulls the plug.
///
/// Every link ends with a window, so a link never acts out of sight. The id is `MachineSpec.id` (8 lowercase
/// hex chars), so it is validated, never trusted: a link is input from any process.
public enum MachineDeepLink: Equatable, Sendable {
    case open(String)
    case start(String)
    case stop(String)

    public static let scheme = "velox"

    public var id: String {
        switch self {
        case .open(let id), .start(let id), .stop(let id): id
        }
    }

    /// Nil for anything that isn't a well-formed VM link (wrong scheme, unknown verb, bad id,
    /// extra components). The host is case-insensitive (URL semantics); the id and verb are not.
    public init?(url: URL) {
        guard url.scheme?.lowercased() == Self.scheme,
              url.host(percentEncoded: false)?.lowercased() == "vm" else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        guard let id = parts.first, ShortID.isValid(id) else { return nil }
        switch parts.dropFirst().first {
        case nil where parts.count == 1: self = .open(id)
        case "start" where parts.count == 2: self = .start(id)
        case "stop" where parts.count == 2: self = .stop(id)
        default: return nil
        }
    }

    /// The canonical link — the one builder for every `velox://vm/` URL (app and CLI).
    public var url: URL? {
        switch self {
        case .open(let id): URL(string: "\(Self.scheme)://vm/\(id)")
        case .start(let id): URL(string: "\(Self.scheme)://vm/\(id)/start")
        case .stop(let id): URL(string: "\(Self.scheme)://vm/\(id)/stop")
        }
    }
}
