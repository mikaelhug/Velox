import Foundation
import Virtualization
import vmnet

// Velox vmnet networks for virtual machines (spike S9: GO on the ad-hoc build, only
// `com.apple.security.virtualization`, no `com.apple.vm.networking`).
//
// Three layers, each consumable on its own by the GUI phase:
//
// 1. **Model** — `MachineNetwork` (pure value): a /24 `shared` (NAT to the internet) or `host`
//    (private: host + VMs only) network, its DHCP reservations (MAC → stable IP) and its port
//    forwards. All the rules are pure functions here, so the selftest pins them.
// 2. **Manifest** — `MachineNetworkStore`: `~/.velox/networks.json` under `networks.lock`,
//    same `FileLock` + `JSONManifest` discipline as `MachineStore` (§10: one mechanism).
// 3. **Runtime** — `MachineNetworkHost.shared`: owns the live `vmnet_network_ref`s **in the app
//    process** (S9 gotcha 6: a VM can only attach to a network its own process created), created
//    lazily on the first VM start and released when the last VM using it stops. The configuration
//    builder's hook is `MachineNetworkHost.attachment(for:)`.
//
// S9 facts this file encodes:
// - `vmnet_network_configuration_set_ipv4_subnet` takes the **gateway** (`x.y.z.1`), not the
//   subnet address. Passing `x.y.z.0` "succeeds" and then every NIC dies after start with
//   `VZErrorDomain 1 "Internal Network Error."` — so `gateway` is the stored field and the
//   validator insists on `.1`.
// - A clash with another live vmnet subnet fails synchronously at `vmnet_network_create`
//   (`VMNET_FAILURE` → "Subnet in use.").
// - No vmnet entitlement shows up as `VMNET_MEM_FAILURE` on create → "Missing entitlement."
// - Reserved leases are infinite and are NOT in `/var/db/dhcpd_leases`, so a reserved VM's IP
//   comes from this config (`MachineNetwork.reservedIP(forMAC:)`), never from `DHCPLeases`.
// - Dynamic leases start at `.2`; reservations are allocated from `.100` up so they don't race
//   the dynamic pool.
// - Port forwards are pf `rdr` rules on lo0 and the external interface: they answer on
//   127.0.0.1 / localhost / the Mac's LAN IP — **not** on the gateway IP — and are probably
//   reachable from the LAN (`MachineNetwork.forwardExposureHint`).
// - Reservations and forwards are fixed at `vmnet_network_create`; a change to a network that
//   is in use takes effect when its last VM stops (`MachineNetworkHost.isStale`).

// MARK: - IPv4 helpers

/// An IPv4 address held in host byte order. Parses only canonical dotted quads: `inet_pton` and
/// `inet_aton` disagree on leading zeros (see `canonicalIPv4` in velox-porthelper), so `010.0.0.1`
/// is rejected rather than read two ways.
public struct IPv4Address: Hashable, Comparable, Sendable, CustomStringConvertible {
    public let value: UInt32

    public init(_ value: UInt32) { self.value = value }

    public init?(_ text: String) {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var v: UInt32 = 0
        for part in parts {
            guard !part.isEmpty, part.count <= 3, part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  !(part.count > 1 && part.first == "0"),
                  let octet = UInt32(part), octet <= 255 else { return nil }
            v = v << 8 | octet
        }
        value = v
    }

    public var octets: [UInt8] {
        [UInt8(value >> 24), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)]
    }

    public var description: String { octets.map(String.init).joined(separator: ".") }

    /// For the vmnet C calls (network byte order).
    public var inAddr: in_addr { in_addr(s_addr: value.bigEndian) }

    public static func < (a: IPv4Address, b: IPv4Address) -> Bool { a.value < b.value }
}

/// An IPv4 prefix (`address/prefix`, address masked to the network).
public struct IPv4Subnet: Hashable, Sendable, CustomStringConvertible {
    public let network: IPv4Address
    public let prefix: Int

    public init(_ address: IPv4Address, prefix: Int) {
        let p = min(max(prefix, 0), 32)
        self.prefix = p
        self.network = IPv4Address(address.value & Self.mask(p))
    }

    /// `"192.168.230.0/24"`.
    public init?(cidr: String) {
        let parts = cidr.split(separator: "/")
        guard parts.count == 2, let address = IPv4Address(String(parts[0])),
              let p = Int(parts[1]), (0...32).contains(p) else { return nil }
        self.init(address, prefix: p)
    }

    static func mask(_ prefix: Int) -> UInt32 { prefix == 0 ? 0 : ~UInt32(0) << (32 - prefix) }

    public var netmask: IPv4Address { IPv4Address(Self.mask(prefix)) }
    public var broadcast: IPv4Address { IPv4Address(network.value | ~Self.mask(prefix)) }

    public func contains(_ address: IPv4Address) -> Bool {
        address.value & Self.mask(prefix) == network.value
    }

    public func overlaps(_ other: IPv4Subnet) -> Bool {
        let p = min(prefix, other.prefix)
        return network.value & Self.mask(p) == other.network.value & Self.mask(p)
    }

    /// True when this subnet overlaps any of `others` — the one overlap rule for "would this
    /// prefix shadow a network the Mac is on" (named-access routes and vmnet networks alike).
    public func overlapsAny(_ others: [IPv4Subnet]) -> Bool { others.contains { overlaps($0) } }

    /// The ONE host-interface enumerator (§10): every IPv4 network this Mac is on, from
    /// `getifaddrs`, for interfaces that are up, skipping zero addresses/masks. Shared by
    /// `NamedAccessRouter` (never route a docker subnet over the LAN) and
    /// `MachineNetworkStore` (never put a vmnet network on the LAN). Loopback's 127/8 is
    /// included; no Velox subnet can be there anyway. Call per operation, never on a timer (§8).
    public static func hostInterfaces() -> [IPv4Subnet] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var out: [IPv4Subnet] = []
        for ifa in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let addr = ifa.pointee.ifa_addr, addr.pointee.sa_family == sa_family_t(AF_INET),
                  let netmask = ifa.pointee.ifa_netmask,
                  ifa.pointee.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
            let ip = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
            }
            let mask = netmask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
            }
            guard mask != 0, ip != 0 else { continue }
            // A netmask is contiguous; the leading-ones count is its prefix length.
            out.append(IPv4Subnet(IPv4Address(ip), prefix: (~mask).leadingZeroBitCount))
        }
        return out
    }

    /// RFC 1918 (10/8, 172.16/12, 192.168/16), wholly inside.
    public var isPrivate: Bool {
        [IPv4Subnet(IPv4Address(0x0A00_0000), prefix: 8),
         IPv4Subnet(IPv4Address(0xAC10_0000), prefix: 12),
         IPv4Subnet(IPv4Address(0xC0A8_0000), prefix: 16)]
            .contains { prefix >= $0.prefix && $0.contains(network) }
    }

    public var description: String { "\(network)/\(prefix)" }
}

// MARK: - Model

/// One Velox vmnet network: `~/.velox/networks.json` row. A VM joins it with
/// `MachineSpec.network = NetworkSpec(mode: .vmnet, networkID: id, …)`.
///
/// Always a /24 (vmnet's own default size). `gateway` is the `.1` the host owns on the bridge —
/// it is what vmnet wants as its "subnet" argument (S9 gotcha 1). Decoding is tolerant like
/// `MachineSpec`; `validate()` is where the rules live.
public struct MachineNetwork: Codable, Sendable, Equatable, Identifiable {
    public enum Mode: String, Codable, Sendable, CaseIterable {
        /// NAT to the internet (vmnet shared mode), plus host and VM-to-VM.
        case shared
        /// Host and VMs only — no internet, no LAN (vmnet host mode, S9 check 6). DHCP offers no
        /// router or DNS: the guest has no default route by design.
        case host

        /// Short labels (§13).
        public var displayName: String {
            switch self {
            case .shared: return "Shared"
            case .host: return "Private"
            }
        }

        var vmnetMode: vmnet_mode_t {
            switch self {
            case .shared: return .VMNET_SHARED_MODE
            case .host: return .VMNET_HOST_MODE
            }
        }
    }

    /// A DHCP reservation: this MAC always gets this IP (an infinite lease, S9).
    public struct Reservation: Codable, Sendable, Equatable, Hashable {
        /// Canonical lowercase `aa:bb:cc:dd:ee:ff` (`MachineNetwork.canonicalMAC`).
        public var mac: String
        public var ip: String

        public init(mac: String, ip: String) {
            self.mac = MachineNetwork.canonicalMAC(mac) ?? mac
            self.ip = ip
        }
    }

    /// A port forward: `hostPort` on the Mac (127.0.0.1, localhost and the LAN IP — not the
    /// gateway IP) → `guestIP:guestPort`.
    public struct PortForward: Codable, Sendable, Equatable, Hashable {
        public enum Proto: String, Codable, Sendable, CaseIterable {
            case tcp
            case udp

            var ipproto: UInt8 { UInt8(self == .tcp ? IPPROTO_TCP : IPPROTO_UDP) }
        }

        public var proto: Proto
        public var hostPort: UInt16
        public var guestIP: String
        public var guestPort: UInt16

        public init(proto: Proto = .tcp, hostPort: UInt16, guestIP: String, guestPort: UInt16) {
            self.proto = proto
            self.hostPort = hostPort
            self.guestIP = guestIP
            self.guestPort = guestPort
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            proto = (try? c.decodeIfPresent(Proto.self, forKey: .proto)) ?? .tcp
            hostPort = try c.decode(UInt16.self, forKey: .hostPort)
            guestIP = try c.decode(String.self, forKey: .guestIP)
            guestPort = try c.decodeIfPresent(UInt16.self, forKey: .guestPort) ?? hostPort
        }
    }

    public static let prefixLength = 24
    /// Where reservations are allocated (last octet). Dynamic leases start at `.2` (S9), so a
    /// reservation from the top half never takes an address a running VM already leased.
    public static let reservationRange: ClosedRange<UInt32> = 100...254
    /// Hint shown next to port forwards (§13). S9: pf rdr on the external interface.
    public static let forwardExposureHint = "Also reachable from your network."

    /// 8 lowercase hex chars (`MachineSpec.newID()`).
    public let id: String
    public var name: String
    public var mode: Mode
    /// Dotted quad ending in `.1`.
    public var gateway: String
    public var reservations: [Reservation]
    public var forwards: [PortForward]
    public var created: Date

    public init(id: String = MachineSpec.newID(), name: String, mode: Mode = .shared,
                gateway: String, reservations: [Reservation] = [], forwards: [PortForward] = [],
                created: Date = Date()) {
        self.id = id
        self.name = name
        self.mode = mode
        self.gateway = gateway
        self.reservations = reservations
        self.forwards = forwards
        self.created = Date(timeIntervalSince1970: created.timeIntervalSince1970.rounded(.down))
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        mode = (try? c.decodeIfPresent(Mode.self, forKey: .mode)) ?? .shared
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? mode.displayName
        gateway = try c.decodeIfPresent(String.self, forKey: .gateway) ?? ""
        reservations = try c.decodeIfPresent([Reservation].self, forKey: .reservations) ?? []
        forwards = try c.decodeIfPresent([PortForward].self, forKey: .forwards) ?? []
        created = try c.decodeIfPresent(Date.self, forKey: .created) ?? Date()
    }

    // MARK: Derived addressing

    public var gatewayAddress: IPv4Address? { IPv4Address(gateway) }

    /// The /24 (`192.168.230.0/24`), or nil when `gateway` doesn't parse.
    public var subnet: IPv4Subnet? {
        gatewayAddress.map { IPv4Subnet($0, prefix: Self.prefixLength) }
    }

    /// `"192.168.230.0/24"` for display; empty when invalid.
    public var cidr: String { subnet?.description ?? "" }

    /// Turn what a user typed — `192.168.230.0/24`, `192.168.230.0`, `192.168.230.1`,
    /// `192.168.230.77/24` — into the `.1` gateway of its /24. Nil if it isn't IPv4 or the
    /// prefix isn't 24.
    public static func gateway(from input: String) -> String? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), let address = IPv4Address(String(parts[0])) else {
            return nil
        }
        if parts.count == 2 { guard Int(parts[1]) == prefixLength else { return nil } }
        let net = IPv4Subnet(address, prefix: prefixLength).network
        return IPv4Address(net.value | 1).description
    }

    /// Lowercase colon form of a MAC a Velox VM may use, or nil. Reservations key on this.
    /// Validity is `VMConfiguration.validMAC` — the one rule (§10) — so a reservation can
    /// never name a MAC a NIC would refuse (e.g. a globally administered one).
    public static func canonicalMAC(_ text: String) -> String? {
        VMConfiguration.validMAC(text)?.string.lowercased()
    }

    // MARK: Reservations

    public func reservation(forMAC mac: String) -> Reservation? {
        guard let key = Self.canonicalMAC(mac) else { return nil }
        return reservations.first { $0.mac == key }
    }

    /// The VM's stable IP on this network, straight from config (reserved leases are not in
    /// `/var/db/dhcpd_leases`, S9). Nil = no reservation: use `DHCPLeases` for a dynamic lease.
    public func reservedIP(forMAC mac: String) -> String? { reservation(forMAC: mac)?.ip }

    /// The lowest free address in `reservationRange` — not reserved and not a forward target.
    public func nextReservableIP() -> IPv4Address? {
        guard let net = subnet?.network.value else { return nil }
        let taken = Set(reservations.compactMap { IPv4Address($0.ip) })
        for host in Self.reservationRange {
            let candidate = IPv4Address(net | host)
            if !taken.contains(candidate) { return candidate }
        }
        return nil
    }

    /// Reserve a stable IP for `mac` — idempotent: an existing reservation is returned as-is.
    @discardableResult
    public mutating func reserve(mac: String) throws -> String {
        guard let key = Self.canonicalMAC(mac) else { throw VeloxError.machine("Invalid MAC address.") }
        if let existing = reservations.first(where: { $0.mac == key }) { return existing.ip }
        guard let ip = nextReservableIP() else { throw VeloxError.machine("No free addresses.") }
        reservations.append(Reservation(mac: key, ip: ip.description))
        return ip.description
    }

    /// Drop `mac`'s reservation (the VM left the network or was deleted). Forwards to it stay:
    /// they target an IP, which the user may hand to another VM.
    public mutating func releaseReservation(mac: String) {
        guard let key = Self.canonicalMAC(mac) else { return }
        reservations.removeAll { $0.mac == key }
    }

    // MARK: Validation

    /// The rules, as short user-facing messages (§13). Throws `VeloxError.machine`.
    /// Cross-network rules (overlap, host-port clash) live in `MachineNetworkStore.validate`.
    public func validate() throws {
        func fail(_ message: String) throws -> Never { throw VeloxError.machine(message) }

        guard MachineSpec.isValidID(id) else { try fail("Invalid network id.") }
        let clean = MachineSpec.normalized(name)
        if clean.isEmpty { try fail("Name is empty.") }
        if clean.count > 64 { try fail("Name is too long.") }

        guard let gw = gatewayAddress, let net = subnet else { try fail("Invalid subnet.") }
        // S9 gotcha 1: the subnet address "works" and then kills every NIC after start.
        guard gw.value == net.network.value | 1 else { try fail("Gateway must end in .1.") }
        guard net.isPrivate else { try fail("Subnet must be private.") }

        func isHost(_ ip: IPv4Address) -> Bool {
            net.contains(ip) && ip != net.network && ip != gw && ip != net.broadcast
        }

        var macs = Set<String>(), ips = Set<IPv4Address>()
        for r in reservations {
            guard Self.canonicalMAC(r.mac) == r.mac else { try fail("Invalid MAC address.") }
            guard let ip = IPv4Address(r.ip), isHost(ip) else { try fail("Address \(r.ip) is outside the subnet.") }
            guard macs.insert(r.mac).inserted else { try fail("Duplicate reservation.") }
            guard ips.insert(ip).inserted else { try fail("Address \(r.ip) is reserved twice.") }
        }

        var ports = Set<String>()
        for f in forwards {
            if f.hostPort == 0 || f.guestPort == 0 { try fail("Invalid port.") }
            guard let ip = IPv4Address(f.guestIP), isHost(ip) else {
                try fail("Address \(f.guestIP) is outside the subnet.")
            }
            guard ports.insert("\(f.proto.rawValue)/\(f.hostPort)").inserted else {
                try fail("Port \(f.hostPort) is forwarded twice.")
            }
        }
    }

    // MARK: Runtime identity

    /// Everything `vmnet_network_create` bakes in. A live network whose fingerprint differs from
    /// the saved one is stale until its last VM stops (`MachineNetworkHost.isStale`).
    public struct Fingerprint: Equatable, Sendable {
        public let mode: Mode
        public let gateway: String
        public let reservations: [Reservation]
        public let forwards: [PortForward]
    }

    public var fingerprint: Fingerprint {
        Fingerprint(mode: mode, gateway: gateway,
                    reservations: reservations.sorted { ($0.mac, $0.ip) < ($1.mac, $1.ip) },
                    forwards: forwards.sorted {
                        ($0.proto.rawValue, $0.hostPort) < ($1.proto.rawValue, $1.hostPort)
                    })
    }
}

// MARK: - Subnet planning (pure)

public enum MachineNetworkPlanner {
    /// Subnets a new network must avoid even when nothing currently holds them: the default
    /// VZNAT / vmnet shared subnet (`bridge100`, which the Velox engine itself uses).
    public static let reservedSubnets: [IPv4Subnet] = [
        IPv4Subnet(IPv4Address(0xC0A8_4000), prefix: 24), // 192.168.64.0/24
    ]

    /// The first free `192.168.N.1` gateway, N from 230 up then down from 229 (the spike's range,
    /// away from home-router defaults and from Docker's 172.17+ pools). `taken` = other Velox
    /// networks + the Mac's interface subnets (`hostSubnets()`).
    public static func suggestGateway(avoiding taken: [IPv4Subnet]) -> String? {
        let avoid = taken + reservedSubnets
        let order = Array(230...254) + Array((1...229).reversed())
        for n in order {
            let net = IPv4Subnet(IPv4Address(0xC0A8_0000 | UInt32(n) << 8), prefix: MachineNetwork.prefixLength)
            if !avoid.contains(where: { $0.overlaps(net) }) {
                return IPv4Address(net.network.value | 1).description
            }
        }
        return nil
    }

    /// The Mac's current IPv4 interface subnets — `IPv4Subnet.hostInterfaces()`, the same
    /// enumerator named access uses to keep docker subnets off the LAN (§10). Read once when the
    /// user creates or edits a network — never on a timer (§8).
    public static func hostSubnets() -> [IPv4Subnet] { IPv4Subnet.hostInterfaces() }

    /// A short message for a `vmnet_return_t` (§13). `creating`: the status came from
    /// `vmnet_network_create`, where `VMNET_FAILURE` means a subnet clash and
    /// `VMNET_MEM_FAILURE` means the process lacks the virtualization entitlement (S9).
    public static func message(for status: vmnet_return_t, creating: Bool = false) -> String {
        switch status {
        case .VMNET_SUCCESS: return "OK"
        case .VMNET_FAILURE: return creating ? "Subnet in use." : "Network error."
        case .VMNET_MEM_FAILURE: return creating ? "Missing entitlement." : "Out of memory."
        case .VMNET_INVALID_ARGUMENT: return "Invalid network settings."
        case .VMNET_SETUP_INCOMPLETE: return "Network setup incomplete."
        case .VMNET_INVALID_ACCESS: return "Network access denied."
        case .VMNET_SHARING_SERVICE_BUSY: return "Network service busy."
        case .VMNET_NOT_AUTHORIZED: return "Not authorized."
        default: return "Network error \(status.rawValue)."
        }
    }

    /// Row/window status for `virtualMachine(_:networkDevice:attachmentWasDisconnectedWithError:)`
    /// — where a bad vmnet config surfaces, not in `start` (S9 gotcha 1).
    public static let disconnectedStatus = "Network failed"
}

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

extension Paths {
    /// The vmnet network manifest. Global (not per workspace): VMs aren't workspace-scoped.
    static var machineNetworkManifest: URL { root.appendingPathComponent("networks.json") }
    /// Its own lock, like `machineLock`: editing networks never blocks editing the VM list.
    static var machineNetworkLock: URL { root.appendingPathComponent("networks.lock") }
}

/// Reads and writes `networks.json` exactly like `MachineStore` does `machines.json`: every
/// mutation is a read-modify-write under `networks.lock`, re-read inside the lock, validated,
/// written durably with a `.bak` (`JSONManifest.File`). Missing file = no networks; corrupt
/// file = throw `machineNetworkManifestUnreadable` until the user quarantines it.
///
/// Editing a network never touches a live one: `MachineNetworkHost` keeps running what it
/// created and reports `isStale` until the last VM on it stops.
public enum MachineNetworkStore {

    /// The shared load/mutate/quarantine skeleton (`JSONManifest.File`, §10).
    static var file: JSONManifest.File<MachineNetworkManifest> {
        JSONManifest.File(url: Paths.machineNetworkManifest, lockURL: Paths.machineNetworkLock,
                          what: "network list",
                          unreadable: VeloxError.machineNetworkManifestUnreadable,
                          readsCorrectly: .machine("The network list reads correctly now."),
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
                if MachineNetworkPlanner.reservedSubnets.contains(where: { $0.overlaps(net) }) {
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
    /// other networks and the Mac's own interface subnets.
    @discardableResult
    public static func create(name: String, mode: MachineNetwork.Mode = .shared,
                              gateway: String? = nil,
                              hostSubnets: [IPv4Subnet] = MachineNetworkPlanner.hostSubnets())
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
            var id = MachineSpec.newID()
            while manifest.network(id: id) != nil { id = MachineSpec.newID() }
            let network = MachineNetwork(id: id, name: MachineSpec.normalized(name), mode: mode, gateway: gw)
            manifest.networks.append(network)
            created = network
        }
        return created!
    }

    /// Refuse a gateway whose /24 overlaps a network the Mac is on: vmnet would install a route
    /// for it that shadows the LAN. The one host-subnet rule for `create` and `update`.
    static func checkOffHost(gateway: String, hostSubnets: [IPv4Subnet]) throws {
        if let net = IPv4Subnet(cidr: "\(gateway)/\(MachineNetwork.prefixLength)"), net.overlapsAny(hostSubnets) {
            throw VeloxError.machine("Subnet is used by this Mac.")
        }
    }

    /// Replace a network's editable fields (name, mode, gateway, reservations, forwards). The id
    /// is the key; `created` is kept. A live network picks the change up when its VMs stop.
    /// A **changed** gateway gets the same host-subnet check as `create`; an unchanged one is
    /// not re-checked, so renaming a network never fails because the Mac joined a new LAN.
    @discardableResult
    public static func update(_ network: MachineNetwork,
                              hostSubnets: [IPv4Subnet] = MachineNetworkPlanner.hostSubnets())
        throws -> MachineNetwork {
        var saved = network
        try mutate { manifest in
            guard let i = manifest.networks.firstIndex(where: { $0.id == network.id }) else {
                throw VeloxError.machine("Network not found.")
            }
            if network.gateway != manifest.networks[i].gateway {
                try checkOffHost(gateway: network.gateway, hostSubnets: hostSubnets)
            }
            saved = MachineNetwork(id: network.id, name: MachineSpec.normalized(network.name),
                                   mode: network.mode, gateway: network.gateway,
                                   reservations: network.reservations, forwards: network.forwards,
                                   created: manifest.networks[i].created)
            manifest.networks[i] = saved
        }
        return saved
    }

    /// The settings editor's write: name, mode and port forwards, replaced **field-wise inside
    /// the lock** — reservations and the gateway are kept as they are on disk *now*, so a VM
    /// that reserved an IP while the editor was open keeps it (a whole-value `update` from the
    /// editor's snapshot would drop it). Same validation as every write (`validate`); a live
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

    /// Ensure `mac` has a stable IP on network `id` (persisted); returns it. Call when a VM joins
    /// the network — and `MachineNetworkHost.attachment(for:)` calls it on start, so a VM never
    /// boots on a vmnet network without one.
    @discardableResult
    public static func ensureReservation(networkID id: String, mac: String) throws -> String {
        if let ip = try load().network(id: id)?.reservedIP(forMAC: mac) { return ip }
        var ip = ""
        try mutate { manifest in
            guard let i = manifest.networks.firstIndex(where: { $0.id == id }) else {
                throw VeloxError.machine("Network not found.")
            }
            ip = try manifest.networks[i].reserve(mac: mac)
        }
        return ip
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

// MARK: - Runtime

/// A `vmnet_network_ref` (CF-style, +1 from `vmnet_network_create`), released on deinit. The
/// handle is immutable and vmnet objects are thread-safe, so it crosses queues freely.
final class VmnetNetworkHandle: @unchecked Sendable {
    let ref: vmnet_network_ref
    init(_ ref: vmnet_network_ref) { self.ref = ref }
    deinit { Unmanaged<AnyObject>.fromOpaque(UnsafeRawPointer(ref)).release() }
}

/// Owner of the live vmnet networks — **one per app process** (`shared`), because a VM's XPC
/// process can only attach to a network the app process itself created (S9 gotcha 6).
///
/// Lifecycle is tied to the VMs using a network: the first `attachment(for:)` creates it, every
/// VM's stop calls `release(machineID:)`, and the last release drops the handle — vmnet tears down
/// the bridge and the port forwards with it (S9: teardown is clean). Nothing is serialized across
/// app restarts; the next start re-creates from `networks.json`.
///
/// Thread-safe (one `Locked` state); callable from any VM queue. `vmnet_network_create` is a short
/// synchronous XPC call made under the lock, so two VMs starting at once can't create two copies.
public final class MachineNetworkHost: @unchecked Sendable {
    public static let shared = MachineNetworkHost()

    /// What `attachment(for:)` hands the configuration builder.
    public struct Acquired {
        /// Set it on the `VZVirtioNetworkDeviceConfiguration` (with the spec's MAC).
        public let attachment: VZVmnetNetworkDeviceAttachment
        /// The VM's stable IP from its reservation (nil if the live network predates it).
        public let reservedIP: String?
        /// The live network was created from an older config (edit, or this VM's new reservation)
        /// and other VMs still use it. The VM runs on it; the change lands after they all stop.
        public let isStale: Bool
    }

    private struct Live: Sendable {
        let handle: VmnetNetworkHandle
        let network: MachineNetwork
        var users: Set<String>
    }

    private let state = Locked<[String: Live]>([:])

    public init() {}

    /// The builder hook. Nil when the spec's NIC isn't `.vmnet` (NAT and bridged are built
    /// elsewhere). Otherwise: load the network, make sure the VM's MAC has a reservation
    /// (persisted), then join the live network — creating it on first use.
    ///
    /// Every successful call must be paired with `release(machineID: spec.id)` when the VM stops,
    /// fails to start, or its configuration is discarded. Calling it twice for one machine is
    /// harmless (users are a set).
    public func attachment(for spec: MachineSpec) throws -> Acquired? {
        guard spec.network.mode == .vmnet else { return nil }
        guard let id = spec.network.networkID, !id.isEmpty else {
            throw VeloxError.machine("No network selected.")
        }
        guard MachineNetwork.canonicalMAC(spec.network.macAddress) != nil else {
            throw VeloxError.machine("Invalid MAC address.")
        }
        try MachineNetworkStore.ensureReservation(networkID: id, mac: spec.network.macAddress)
        guard let network = try MachineNetworkStore.load().network(id: id) else {
            throw VeloxError.machine("Network not found.")
        }
        return try attachment(for: network, machineID: spec.id, mac: spec.network.macAddress)
    }

    /// Join `network` (creating it if it isn't live). Lower-level than `attachment(for:)`: no
    /// manifest access, so it is what a caller with an in-memory network uses.
    public func attachment(for network: MachineNetwork, machineID: String,
                           mac: String? = nil) throws -> Acquired {
        try network.validate()
        let joined: Result<Live, Error> = state.withLock { table in
            if var existing = table[network.id] {
                existing.users.insert(machineID)
                table[network.id] = existing
                return .success(existing)
            }
            do {
                let fresh = Live(handle: try Self.create(network), network: network, users: [machineID])
                table[network.id] = fresh
                return .success(fresh)
            } catch {
                return .failure(error)
            }
        }
        let live = try joined.get()
        return Acquired(
            attachment: VZVmnetNetworkDeviceAttachment(network: live.handle.ref),
            reservedIP: mac.flatMap { live.network.reservedIP(forMAC: $0) },
            isStale: live.network.fingerprint != network.fingerprint)
    }

    /// The VM stopped (or never started). The last user out releases the network.
    public func release(machineID: String) {
        state.withLock { table in
            for (id, var live) in table where live.users.contains(machineID) {
                live.users.remove(machineID)
                table[id] = live.users.isEmpty ? nil : live
            }
        }
    }

    /// Is network `id` live in this process?
    public func isLive(_ id: String) -> Bool { state.value[id] != nil }

    /// Machine ids currently on network `id`.
    public func users(of id: String) -> Set<String> { state.value[id]?.users ?? [] }

    /// The live network differs from `saved` (its manifest row now): show "Restart VMs to apply".
    public func isStale(_ saved: MachineNetwork) -> Bool {
        guard let live = state.value[saved.id] else { return false }
        return live.network.fingerprint != saved.fingerprint
    }

    // MARK: vmnet calls

    /// Build the vmnet configuration and create the network. Every step's status is mapped to a
    /// short message; the configuration object is released either way.
    static func create(_ network: MachineNetwork) throws -> VmnetNetworkHandle {
        func check(_ status: vmnet_return_t, creating: Bool = false) throws {
            guard status == .VMNET_SUCCESS else {
                throw VeloxError.machine(MachineNetworkPlanner.message(for: status, creating: creating))
            }
        }
        guard let gw = network.gatewayAddress, let subnet = network.subnet else {
            throw VeloxError.machine("Invalid subnet.")
        }
        var status = vmnet_return_t.VMNET_FAILURE
        guard let config = vmnet_network_configuration_create(network.mode.vmnetMode, &status) else {
            throw VeloxError.machine(MachineNetworkPlanner.message(for: status))
        }
        defer { Unmanaged<AnyObject>.fromOpaque(UnsafeRawPointer(config)).release() }

        // S9 gotcha 1: the gateway (.1), not the subnet address.
        var gwAddr = gw.inAddr, mask = subnet.netmask.inAddr
        try check(vmnet_network_configuration_set_ipv4_subnet(config, &gwAddr, &mask))

        for r in network.reservations {
            guard let mac = VZMACAddress(string: r.mac), let ip = IPv4Address(r.ip) else {
                throw VeloxError.machine("Invalid reservation.")
            }
            var ether = mac.ethernetAddress
            var addr = ip.inAddr
            try check(vmnet_network_configuration_add_dhcp_reservation(config, &ether, &addr))
        }
        for f in network.forwards {
            guard let ip = IPv4Address(f.guestIP) else { throw VeloxError.machine("Invalid forward.") }
            var addr = ip.inAddr
            try check(vmnet_network_configuration_add_port_forwarding_rule(
                config, f.proto.ipproto, sa_family_t(AF_INET), f.guestPort, f.hostPort, &addr))
        }

        var created = vmnet_return_t.VMNET_FAILURE
        guard let ref = vmnet_network_create(config, &created) else {
            throw VeloxError.machine(MachineNetworkPlanner.message(for: created, creating: true))
        }
        return VmnetNetworkHandle(ref)
    }
}
