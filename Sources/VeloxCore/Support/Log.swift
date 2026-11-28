import Foundation

/// Minimal logger. Writes to stderr so diagnostics never interleave with the
/// guest serial console, which Velox streams to stdout.
public enum Log {
    private static func emit(_ level: String, _ message: String) {
        FileHandle.standardError.write(Data("[velox] \(level)\(message)\n".utf8))
    }

    public static func info(_ message: String) { emit("", message) }
    public static func warn(_ message: String) { emit("warning: ", message) }
    public static func error(_ message: String) { emit("error: ", message) }
}

/// Errors surfaced to the user with a readable description. `LocalizedError` so the
/// message also rides `localizedDescription` — that's what the GUI stores in
/// `EngineState.failed` and shows; without it macOS substitutes the generic
/// "operation couldn't be completed."
public enum VeloxError: Error, CustomStringConvertible, LocalizedError {
    case guestArtifactMissing(URL)
    case configurationInvalid(String)
    case vmNotRunning
    case noSocketDevice
    case socketSetupFailed(String, Int32)
    /// A configured non-default data disk is gone (e.g. its external drive is unplugged).
    /// We refuse to boot rather than silently create a fresh empty one in its place.
    case dataDiskMissing(URL)
    /// A data-disk move couldn't proceed; the string is the user-facing reason.
    case diskMove(String)
    /// Another Velox engine already holds the single-instance lock.
    case engineAlreadyRunning
    /// A workspace operation couldn't proceed; the string is the user-facing reason.
    case workspace(String)
    /// The workspace manifest exists but couldn't be parsed. We refuse rather than
    /// synthesize a fresh one, which would hide every real workspace behind an empty
    /// "Default" and boot the legacy disk in their place.
    case workspaceManifestUnreadable(String)
    /// A remote-host operation couldn't proceed; the string is the user-facing reason.
    case remoteHost(String)
    /// The remote-host manifest exists but couldn't be parsed. Same reasoning as the
    /// workspace manifest: refuse rather than silently present an empty host list.
    case remoteHostManifestUnreadable(String)
    /// A virtual-machine operation couldn't proceed; the string is the user-facing reason.
    case machine(String)
    /// The VM manifest exists but couldn't be parsed. Same reasoning as the workspace
    /// manifest: refuse rather than present an empty list (bundles self-describe, so the
    /// user can re-add them after moving the damaged file aside).
    case machineManifestUnreadable(String)
    /// The vmnet network manifest exists but couldn't be parsed. Refuse rather than present
    /// "no networks" (a VM's network would look deleted); the user may quarantine it.
    case machineNetworkManifestUnreadable(String)
    /// The named VM's bundle is held by a running VM (its `run.lock`), so its disks and
    /// checkpoints must not be touched (CLAUDE.md §11: never mutate an open disk).
    case machineInUse(String)
    /// A VM's disk image is gone (e.g. its drive is unplugged). Refuse to boot rather than
    /// create a blank one in its place.
    case machineDiskMissing(URL)

    public var description: String {
        switch self {
        case .guestArtifactMissing(let url):
            return "guest artifact not found: \(url.path)\n"
                + "       build the guest image (./Scripts/make-guest.sh) or set "
                + "VELOX_KERNEL / VELOX_ROOT."
        case .configurationInvalid(let message):
            return "invalid VM configuration: \(message)"
        case .vmNotRunning:
            return "virtual machine is not running"
        case .noSocketDevice:
            return "no virtio socket device on the running VM"
        case .socketSetupFailed(let op, let err):
            let detail = err == 0 ? "" : ": \(String(cString: strerror(err))) (errno \(err))"
            return "socket setup failed at \(op)\(detail)"
        case .dataDiskMissing(let url):
            return "Velox data disk not found at \(url.path). The drive holding it may be "
                + "disconnected — reconnect it, or switch to another workspace and use "
                + "Change Location… on this one (right-click it in the sidebar)."
        case .diskMove(let message):
            return message
        case .engineAlreadyRunning:
            return "Another Velox engine is already running (the Velox app or `velox start`). "
                + "Stop it before starting a second one — two engines would attach the same "
                + "data disk and corrupt it."
        case .workspace(let message):
            return message
        case .workspaceManifestUnreadable(let detail):
            return "The workspace list at \(Paths.workspaceManifest.path) couldn't be read "
                + "(\(detail)). Velox won't start rather than risk hiding your workspaces. "
                + "A backup of the last good copy is alongside it as workspaces.json.bak."
        case .remoteHost(let message):
            return message
        case .remoteHostManifestUnreadable(let detail):
            return "The remote host list at \(Paths.remoteHostManifest.path) couldn't be read "
                + "(\(detail)). A backup of the last good copy is alongside it as "
                + "hosts.json.bak."
        case .machine(let message):
            return message
        case .machineManifestUnreadable(let detail):
            return "The virtual machine list at \(Paths.machineManifest.path) couldn't be read "
                + "(\(detail)). A backup of the last good copy is alongside it as "
                + "machines.json.bak."
        case .machineNetworkManifestUnreadable(let detail):
            return "The network list at \(Paths.machineNetworkManifest.path) couldn't be read "
                + "(\(detail)). A backup of the last good copy is alongside it as "
                + "networks.json.bak."
        case .machineInUse(let name):
            return "“\(name)” is running. Shut it down first."
        case .machineDiskMissing(let url):
            return "Disk not found at \(url.path). The drive holding it may be disconnected."
        }
    }

    public var errorDescription: String? { description }

    /// A short GUI headline for the manifest and missing-disk errors, nil for the rest
    /// (`description` is the CLI's long form, and goes to the log).
    public var headline: String? {
        switch self {
        case .machineManifestUnreadable: "VM list can't be read."
        case .machineNetworkManifestUnreadable: "Network list can't be read."
        case .machineDiskMissing: "Disk not found."
        default: nil
        }
    }
}
