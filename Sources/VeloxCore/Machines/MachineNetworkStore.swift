import Foundation

// MARK: - Manifest

/// `~/.velox/networks.json`: `{version, revision, networks}`.
public struct MachineNetworkManifest: Codable, Sendable, Equatable, RevisionedManifest {
    public var version: Int
    public var revision: Int
    public var networks: [MachineNetwork]

    public static let currentVersion = 1

    public init(version: Int = MachineNetworkManifest.currentVersion, revision: Int = 0,
                networks: [MachineNetwork] = []) {
        self.version = version
        self.revision = revision
        self.networks = networks
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? Self.currentVersion
        revision = try c.decodeIfPresent(Int.self, forKey: .revision) ?? 0
        networks = try c.decodeIfPresent([MachineNetwork].self, forKey: .networks) ?? []
    }

    public func network(id: String) -> MachineNetwork? { networks.first { $0.id == id } }
}

/// Reads and writes `networks.json` exactly like `MachineStore` does `machines.json`: every
/// mutation is a read-modify-write under `networks.lock`, re-read inside the lock, validated,
/// written durably with a `.bak` (`JSONManifest.File`). Missing file = no networks; corrupt
/// file = throw `machineNetworkManifestUnreadable` until the user quarantines it.
///
/// Editing a network never touches a live one: `MachineNetworkHost` keeps running what it
/// created until the last VM on it stops.
public enum MachineNetworkStore {

    /// The shared load/mutate/quarantine skeleton (`JSONManifest.File`, §10).
    static var file: JSONManifest.File<MachineNetworkManifest> {
        JSONManifest.File(url: Paths.machineNetworkManifest, lockURL: Paths.machineNetworkLock,
                          what: "network list",
                          unreadable: VeloxError.machineNetworkManifestUnreadable,
                          readsCorrectly: .machine("Network list is fine now. Reload."),
                          empty: { MachineNetworkManifest() })
    }

    public static func load() throws -> MachineNetworkManifest { try file.load() }

    /// Move an unreadable `networks.json` aside so networks can be created again, returning
    /// where it went. **User-initiated only.** Safe for the same reason as hosts: a network is
    /// settings the user can re-create, and a VM whose network is gone reads "Missing Network"
    /// rather than joining another. Re-checks under the lock and leaves a now-valid file alone.
    @discardableResult
    public static func quarantineCorruptManifest() throws -> URL { try file.quarantineCorrupt() }

    @discardableResult
    public static func mutate(
        _ body: (inout MachineNetworkManifest) throws -> Void
    ) throws -> MachineNetworkManifest {
        try file.mutate(validate: validate, body)
    }

    /// Per-network rules plus the cross-network ones: unique ids, no overlapping subnets (vmnet
    /// would refuse the second at create, S9), no host port forwarded by two networks.
    public static func validate(_ manifest: MachineNetworkManifest) throws {
        var ids = Set<String>(), ports: [String: String] = [:]
        var subnets: [(IPv4Subnet, String)] = []
        for network in manifest.networks {
            try network.validate()
            guard ids.insert(network.id).inserted else {
                throw VeloxError.machine("Duplicate network id \(network.id).")
            }
            if let net = network.subnet {
                if let clash = subnets.first(where: { $0.0.overlaps(net) }) {
                    throw VeloxError.machine("Subnet overlaps \(clash.1).")
                }
                if net.overlapsAny(MachineNetworkPlanner.reservedSubnets) {
                    throw VeloxError.machine("Subnet is used by Velox.")
                }
                subnets.append((net, network.name))
            }
            for f in network.forwards {
                let key = "\(f.proto.rawValue)/\(f.hostPort)"
                if let other = ports[key] { throw VeloxError.machine("Port \(f.hostPort) is used by \(other).") }
                ports[key] = network.name
            }
        }
    }

    /// Create a network. `gateway` nil = the first free subnet (`suggestGateway`), avoiding the
    /// other networks and the Mac's own interface subnets, read once here — never on a timer (§8).
    @discardableResult
    public static func create(name: String, mode: MachineNetwork.Mode = .shared,
                              gateway: String? = nil,
                              hostSubnets: [IPv4Subnet] = IPv4Subnet.hostInterfaces())
        throws -> MachineNetwork {
        var created: MachineNetwork?
        try mutate { manifest in
            let gw: String
            if let gateway {
                guard let g = MachineNetwork.gateway(from: gateway) else {
                    throw VeloxError.machine("Invalid subnet.")
                }
                try checkOffHost(gateway: g, hostSubnets: hostSubnets)
                gw = g
            } else {
                let taken = manifest.networks.compactMap(\.subnet) + hostSubnets
                guard let g = MachineNetworkPlanner.suggestGateway(avoiding: taken) else {
                    throw VeloxError.machine("No free subnet.")
                }
                gw = g
            }
            var id = ShortID.make()
            while manifest.network(id: id) != nil { id = ShortID.make() }
            let network = MachineNetwork(id: id, name: MachineSpec.normalized(name), mode: mode, gateway: gw)
            manifest.networks.append(network)
            created = network
        }
        return created!
    }

    /// Refuse a gateway whose /24 overlaps a network the Mac is on: vmnet would install a route
    /// for it that shadows the LAN.
    static func checkOffHost(gateway: String, hostSubnets: [IPv4Subnet]) throws {
        if let net = IPv4Subnet(cidr: "\(gateway)/\(MachineNetwork.prefixLength)"), net.overlapsAny(hostSubnets) {
            throw VeloxError.machine("Subnet is used by this Mac.")
        }
    }

    /// The settings editor's write: name, mode and port forwards, replaced **field-wise inside
    /// the lock** — reservations, the gateway and `created` are kept as they are on disk *now*,
    /// so a VM that reserved an IP while the editor was open keeps it (a whole-value write from
    /// the editor's snapshot would drop it). Same validation as every write (`validate`); a live
    /// network picks the change up when its VMs stop.
    @discardableResult
    public static func update(id: String, name: String, mode: MachineNetwork.Mode,
                              forwards: [MachineNetwork.PortForward]) throws -> MachineNetwork {
        var saved: MachineNetwork?
        try mutate { manifest in
            guard let i = manifest.networks.firstIndex(where: { $0.id == id }) else {
                throw VeloxError.machine("Network not found.")
            }
            manifest.networks[i].name = MachineSpec.normalized(name)
            manifest.networks[i].mode = mode
            manifest.networks[i].forwards = forwards
            saved = manifest.networks[i]
        }
        return saved!
    }

    /// Ensure `mac` has a stable IP on network `id` (persisted); returns the network row that
    /// holds it. Call when a VM joins the network — and `MachineNetworkHost.attachment(for:)`
    /// calls it on start, so a VM never boots on a vmnet network without one.
    @discardableResult
    public static func ensureReservation(networkID id: String, mac: String) throws -> MachineNetwork {
        if let network = try load().network(id: id), network.reservation(forMAC: mac) != nil {
            return network
        }
        var saved: MachineNetwork?
        try mutate { manifest in
            guard let i = manifest.networks.firstIndex(where: { $0.id == id }) else {
                throw VeloxError.machine("Network not found.")
            }
            try manifest.networks[i].reserve(mac: mac)
            saved = manifest.networks[i]
        }
        return saved!
    }

    /// Drop `mac`'s reservation on network `id` (the VM left it or was deleted). A missing
    /// network is not an error.
    public static func releaseReservation(networkID id: String, mac: String) throws {
        guard try load().network(id: id)?.reservation(forMAC: mac) != nil else { return }
        try mutate { manifest in
            guard let i = manifest.networks.firstIndex(where: { $0.id == id }) else { return }
            manifest.networks[i].releaseReservation(mac: mac)
        }
    }

    /// VMs (from `machines.json`) whose NIC is on network `id`. Reads each bundle's spec — call
    /// on demand, not per render.
    public static func machines(using id: String) throws -> [MachineSpec] {
        MachineStore.listings(try MachineStore.load()).compactMap(\.spec).filter {
            $0.network.mode == .vmnet && $0.network.networkID == id
        }
    }

    /// Delete a network. Refused while a listed VM is configured on it or it is live in this
    /// process; never touches a VM's spec.
    public static func remove(id: String, host: MachineNetworkHost = .shared) throws {
        let users = try machines(using: id)
        if let first = users.first {
            throw VeloxError.machine(users.count == 1 ? "Used by \(first.name)." : "Used by \(users.count) VMs.")
        }
        if host.isLive(id) { throw VeloxError.machine("Network is in use.") }
        try mutate { manifest in
            guard manifest.network(id: id) != nil else { throw VeloxError.machine("Network not found.") }
            manifest.networks.removeAll { $0.id == id }
        }
    }
}
