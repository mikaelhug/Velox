import Foundation

/// Filesystem layout for Velox state, all rooted at ~/.velox (rootless).
public enum Paths {
    public static var home: URL {
        URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    }

    /// ~/.velox — owns runtime state, guest artifacts, and the Docker socket.
    ///
    /// `VELOX_HOME` overrides it, in the same spirit as `VELOX_KERNEL` / `VELOX_ROOT`. This
    /// is the only way to exercise the workspace manifest without writing to the developer's
    /// own `~/.velox`: `NSHomeDirectory()` reads the passwd entry, not `$HOME`, so a test
    /// process cannot relocate itself any other way.
    public static var root: URL {
        if let override = ProcessInfo.processInfo.environment["VELOX_HOME"],
           !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return home.appendingPathComponent(".velox", isDirectory: true)
    }

    public static var kernel: URL { root.appendingPathComponent("kernel") }
    /// Read-only erofs root filesystem (the guest OS), booted as /dev/vda.
    public static var rootDisk: URL { root.appendingPathComponent("root.img") }
    public static var dataDisk: URL { root.appendingPathComponent("data.img") }
    public static var dockerSocket: URL { root.appendingPathComponent("docker.sock") }
    /// Single-instance lock: an exclusive `flock` on this file means an engine is
    /// running, so a second one (app or `velox start`) refuses to boot rather than
    /// attach the same data.img and fight over the docker socket / published ports.
    public static var engineLock: URL { root.appendingPathComponent("engine.lock") }
    /// Which process serves the named-access DNS port (`NameService`): an exclusive `flock`
    /// here means "I own 127.0.0.1:<dnsPort>". Separate from `engineLock` — the app serves VM
    /// names with no engine running.
    public static var namesLock: URL { root.appendingPathComponent("names.lock") }
    /// User preferences persisted by the GUI (resources, file shares, etc.).
    public static var config: URL { root.appendingPathComponent("config.json") }
    /// The guest NIC's MAC address, kept across boots (`VMConfiguration.stableMACAddress`).
    public static var macAddress: URL { root.appendingPathComponent("mac-address") }

    /// Parent of every non-default workspace's disk: `~/.velox/workspaces/<id>/data.img`.
    /// The **Default** workspace deliberately keeps the legacy `dataDisk` slot above
    /// instead — migrating an existing user must never move their `data.img`.
    public static var workspaces: URL {
        root.appendingPathComponent("workspaces", isDirectory: true)
    }
    /// The workspace manifest (`{version, revision, activeID, workspaces}`).
    public static var workspaceManifest: URL {
        root.appendingPathComponent("workspaces.json")
    }
    /// Serializes manifest read-modify-write across processes. Deliberately NOT
    /// `engineLock`: that one means "an engine is running", so reusing it would make the
    /// GUI unable to write its own manifest while its own engine is up.
    public static var workspaceLock: URL {
        root.appendingPathComponent("workspaces.lock")
    }

    /// Parent of every remote host's forwarded socket: `~/.velox/hosts/<id>.sock`.
    /// An `SSHTunnel` binds one of these per connected host; `sun_path` is only 104
    /// bytes, which is why a host id is short.
    public static var remoteHosts: URL {
        root.appendingPathComponent("hosts", isDirectory: true)
    }
    /// The remote-host manifest (`{version, revision, hosts}`).
    public static var remoteHostManifest: URL {
        root.appendingPathComponent("hosts.json")
    }
    /// Serializes remote-host manifest read-modify-write across processes. Separate from
    /// `workspaceLock` so editing hosts and editing workspaces never block each other.
    public static var remoteHostLock: URL {
        root.appendingPathComponent("hosts.lock")
    }

    /// Default parent of Velox VM bundles (`<name>.veloxvm`). A bundle may live in any folder
    /// the user picks; the manifest records where.
    public static var machines: URL {
        root.appendingPathComponent("machines", isDirectory: true)
    }
    /// The VM manifest (`{version, revision, machines}`: bundle id → path, order).
    public static var machineManifest: URL {
        root.appendingPathComponent("machines.json")
    }
    /// Serializes VM-manifest read-modify-write across processes. Its own lock, like
    /// `workspaceLock` and `remoteHostLock`, so editing one list never blocks another.
    public static var machineLock: URL {
        root.appendingPathComponent("machines.lock")
    }
    /// The vmnet network manifest. Global (not per workspace): VMs aren't workspace-scoped.
    static var machineNetworkManifest: URL { root.appendingPathComponent("networks.json") }
    /// Its own lock, like `machineLock`: editing networks never blocks editing the VM list.
    static var machineNetworkLock: URL { root.appendingPathComponent("networks.lock") }
    /// Downloaded macOS restore images (`.ipsw`), kept for reuse across installs. Owned by
    /// `MacInstaller` (one image kept, backup-excluded, size/clear for Settings) — go through it.
    public static var ipswCache: URL {
        root.appendingPathComponent("cache/ipsw", isDirectory: true)
    }

    /// Canonical form of a file path for collision comparison, with symlinks resolved in
    /// every component that exists.
    ///
    /// Not `resolvingSymlinksInPath()` alone: measured, that resolves NOTHING when the final
    /// component doesn't exist — and a disk that hasn't been created yet is exactly the case
    /// a duplicate check guards, because the `fileIdentity` cross-check can only see files
    /// that exist. Two entries reaching one folder through a symlink would otherwise pass
    /// validation and collide later. So: walk up to the deepest ancestor that exists, resolve
    /// that, and re-append the rest. Shared by the workspace and VM manifests.
    public static func comparablePath(_ url: URL) -> String {
        let full = url.standardizedFileURL
        let dir = nearestExisting(full.deletingLastPathComponent())
        var resolved = dir.resolvingSymlinksInPath()
        for component in full.pathComponents.dropFirst(dir.pathComponents.count) {
            resolved.appendPathComponent(component)
        }
        return resolved.standardizedFileURL.path
    }

    /// `url` itself if it exists, else its deepest existing ancestor (at worst `/`). THE walk
    /// for every probe that needs a real path for something not created yet — volume
    /// capacity, clone support, same-volume checks, `comparablePath` (§10: one copy).
    public static func nearestExisting(_ url: URL) -> URL {
        var dir = url.standardizedFileURL
        while !FileManager.default.fileExists(atPath: dir.path), dir.path != "/" {
            dir = dir.deletingLastPathComponent()
        }
        return dir
    }

    /// `"<st_dev>:<st_ino>"` of an existing file (following symlinks), or nil if it doesn't
    /// exist — the second half of a duplicate check: a hard link or a symlinked folder can't
    /// put two names on one inode past it.
    public static func fileIdentity(_ url: URL) -> String? {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return nil }
        return "\(st.st_dev):\(st.st_ino)"
    }

    @discardableResult
    public static func ensureRoot() throws -> URL {
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        return root
    }
}

/// Well-known guest VSOCK ports. MUST stay in sync with the guest-side constants in
/// `guest/vinit/src/main.rs` (`DOCKER_PORT`/`CONTROL_PORT`/`REVERSE_PORT`/`CLOCK_PORT`/`GW_PORT`).
public enum VsockPort {
    /// Guest relay forwarding to dockerd.
    public static let docker: UInt32 = 2375
    /// Control port: connecting triggers sync(2) in the guest.
    public static let control: UInt32 = 2374
    /// Reverse port-forward: host sends "<port>\n", guest dials 127.0.0.1:<port>.
    public static let reverse: UInt32 = 2376
    /// Clock sync: host sends "<unix-epoch>\n", guest re-sets its clock on drift.
    public static let clock: UInt32 = 2377
    /// Gateway probe: host connects once at boot, guest replies "<gw> <ip> <mask>\n".
    /// VZNATNetworkDeviceAttachment is opaque to Swift, so the host learns the vmnet
    /// gateway IP (and guest IP/mask) this way — needed to bind the conduit pool.
    public static let gateway: UInt32 = 2378
    /// Host file events → guest: the host streams `A <mode-octal> <path>\n` lines and the
    /// guest re-creates each as an inotify event (see `FileEventBridge`).
    public static let fileEvents: UInt32 = 2380
}

/// The VZNAT reverse-dial conduit pool's **TCP** port (NOT a vsock port). The guest dials
/// `GATEWAY_IP:<this>` over the fast VZNAT path; the host binds it on the gateway-IP (vmnet
/// bridge) interface and parks the connections as a warm pool. Kept in sync with the guest's
/// `POOL_PORT`. See `Sources/VeloxCore/Proxy/ConduitPool.swift`.
public enum ConduitPort {
    public static let pool: UInt16 = 2379
}

/// Direct (named) container access. The host runs a loopback DNS responder on `dnsPort`;
/// `/etc/resolver/<domain>` (installed once by the porthelper grant) routes `*.<domain>` there,
/// and it answers with the target container's real IP. The port is FIXED so the resolver file
/// stays static (an ephemeral port would force a re-install every launch). See
/// `Sources/VeloxCore/Proxy/NameDNSResponder.swift`.
public enum NamedAccess {
    public static let domain = "velox.local"
    /// FIXED on purpose. Do not make this ephemeral.
    ///
    /// It was briefly changed to 0 (kernel-chosen) to close a squat: a fixed unprivileged
    /// port can be bound by any local process while Velox is stopped, which would let it
    /// answer `*.velox.local` machine-wide. That trade was wrong, and shipping it broke
    /// named access for real users.
    ///
    /// A new port every launch means `/etc/resolver/<domain>` is rewritten every launch.
    /// macOS's mDNSResponder caches a FAILED lookup for that domain and does not re-check
    /// on its own — measured: a name that failed during the changeover was still NXDOMAIN
    /// through `getaddrinfo` 90 s later while `dig` straight at the responder answered
    /// correctly the whole time. Recovering needs `sudo killall -HUP mDNSResponder`, which
    /// is not something a user should ever have to know. A stable port means the resolver
    /// file never changes, so there is no changeover to be caught by.
    ///
    /// Be explicit about what that costs, because it is not zero. `/etc/resolver/velox.local`
    /// is written once and left in place — it is NOT withdrawn on engine stop, for the same
    /// mDNSResponder reason — so every `*.velox.local` query on this Mac is directed at a
    /// fixed, well-known, unprivileged loopback port, including while Velox is not running,
    /// when any local process of any uid can bind it first and answer for the whole machine.
    /// The mitigation is detection, not prevention: `NameDNSResponder.start()` logs a failed
    /// bind loudly rather than silently losing named access. There is no UI badge for it yet.
    public static let dnsPort: UInt16 = 49252
}

/// THE collision check for manifests that point at files the user may have placed anywhere
/// (§10: one copy): compared by symlink-resolved path (`Paths.comparablePath`) *and*, when the
/// item exists, by `(st_dev, st_ino)` (`Paths.fileIdentity`), so neither a symlinked folder nor
/// a hard link can put two entries on one item. `MachineStore.validate` and
/// `WorkspaceStore.validateDiskPaths` both use it, each keeping only its own messages (`Kind`
/// carries what each message needs).
public enum PathCollision {
    public struct Hit: Equatable, Sendable {
        public enum Kind: Equatable, Sendable {
            /// Both resolve to this path.
            case samePath(String)
            /// Distinct paths, one file (hard link).
            case sameFile
            /// One lies inside the other (only with `nested: true`).
            case nested
        }
        /// The earlier item's name, then the later one's.
        public let first: String
        public let second: String
        public let kind: Kind
    }

    /// The first pair of items that resolve to the same file, or nil.
    /// With `nested: true`, an item inside another item also collides (a bundle inside a bundle).
    public static func first(in items: [(url: URL, name: String)],
                             nested: Bool = false) -> Hit? {
        var byPath: [String: String] = [:]
        var byInode: [String: String] = [:]
        for item in items {
            let path = Paths.comparablePath(item.url)
            if let other = byPath[path] {
                return Hit(first: other, second: item.name, kind: .samePath(path))
            }
            if nested {
                for (otherPath, other) in byPath
                where path.hasPrefix(otherPath + "/") || otherPath.hasPrefix(path + "/") {
                    return Hit(first: other, second: item.name, kind: .nested)
                }
            }
            byPath[path] = item.name
            if let key = Paths.fileIdentity(URL(fileURLWithPath: path)) {
                if let other = byInode[key] {
                    return Hit(first: other, second: item.name, kind: .sameFile)
                }
                byInode[key] = item.name
            }
        }
        return nil
    }
}
