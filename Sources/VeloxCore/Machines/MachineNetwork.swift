import Foundation
import Virtualization
import vmnet

// Velox vmnet networks for virtual machines (spike S9: GO on the ad-hoc build, only
// `com.apple.security.virtualization`, no `com.apple.vm.networking`).
//
// Three layers, each consumable on its own:
//
// 1. **Model** — `MachineNetwork` and `MachineNetworkPlanner` (this file, pure values): a /24
//    `shared` (NAT to the internet) or `host` (private: host + VMs only) network, its DHCP
//    reservations (MAC → stable IP) and its port forwards. All the rules are pure functions
//    here, so the selftest pins them.
// 2. **Manifest** — `MachineNetworkStore`: `~/.velox/networks.json` under `networks.lock`,
//    same `FileLock` + `JSONManifest` discipline as `MachineStore` (§10: one mechanism).
// 3. **Runtime** — `MachineNetworkHost.shared`: owns the live `vmnet_network_ref`s **in the app
//    process** (S9 gotcha 6: a VM can only attach to a network its own process created), created
//    lazily on the first VM start and released when the last VM using it stops. The session
//    acquires `MachineNetworkHost.attachment(for:)` and passes the attachment to
//    `MachineConfigurationBuilder.build(networkAttachment:)`.
//
// S9 facts these files encode:
// - `vmnet_network_configuration_set_ipv4_subnet` takes the **gateway** (`x.y.z.1`), not the
//   subnet address. Passing `x.y.z.0` "succeeds" and then every NIC dies after start with
//   `VZErrorDomain 1 "Internal Network Error."` — so `gateway` is the stored field and the
//   validator insists on `.1`.
// - A clash with another live vmnet subnet fails synchronously at `vmnet_network_create`
//   (`VMNET_FAILURE` → "Subnet in use.").
// - No vmnet entitlement shows up as `VMNET_MEM_FAILURE` on create → `Entitlements.unsignedReason`.
// - Reserved leases are infinite and are NOT in `/var/db/dhcpd_leases`, so a reserved VM's IP
//   comes from this config (`MachineNetwork.reservedIP(forMAC:)`), never from `DHCPLeases`.
// - Dynamic leases start at `.2`; reservations are allocated from `.100` up so they don't race
//   the dynamic pool.
// - Port forwards are pf `rdr` rules on lo0 and the external interface: they answer on
//   127.0.0.1 / localhost / the Mac's LAN IP — **not** on the gateway IP — and are probably
//   reachable from the LAN (`MachineNetwork.forwardExposureHint`).
// - Reservations and forwards are fixed at `vmnet_network_create`; a change to a network that
//   is in use takes effect when its last VM stops.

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

        /// What the mode reaches, for the network sheets (§13).
        public var hint: String {
            switch self {
            case .shared: return "Internet, Mac and VMs."
            case .host: return "Mac and VMs only."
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

    /// 8 lowercase hex chars (`ShortID`).
    public let id: String
    public var name: String
    public var mode: Mode
    /// Dotted quad ending in `.1`.
    public var gateway: String
    public var reservations: [Reservation]
    public var forwards: [PortForward]
    public var created: Date

    public init(id: String = ShortID.make(), name: String, mode: Mode = .shared,
                gateway: String, reservations: [Reservation] = [], forwards: [PortForward] = [],
                created: Date = Date()) {
        self.id = id
        self.name = name
        self.mode = mode
        self.gateway = gateway
        self.reservations = reservations
        self.forwards = forwards
        self.created = created.wholeSeconds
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
        let taken = Set(reservations.compactMap { IPv4Address($0.ip) }
                        + forwards.compactMap { IPv4Address($0.guestIP) })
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

        guard ShortID.isValid(id) else { try fail("Invalid network id.") }
        _ = try MachineSpec.validateName(name)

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
}

// MARK: - Subnet planning (pure)

public enum MachineNetworkPlanner {
    /// Subnets a new network must avoid even when nothing currently holds them: the default
    /// VZNAT / vmnet shared subnet (`bridge100`, which the Velox engine itself uses).
    public static let reservedSubnets: [IPv4Subnet] = [
        IPv4Subnet(IPv4Address(0xC0A8_4000), prefix: 24), // 192.168.64.0/24
    ]

    /// The first free `192.168.N.1` gateway, N from 230 up then down from 229 (192.168.230+, away
    /// from home-router defaults, and from Docker's 172.17+ pools). `taken` = other Velox
    /// networks + the Mac's interface subnets (`IPv4Subnet.hostInterfaces()`).
    public static func suggestGateway(avoiding taken: [IPv4Subnet]) -> String? {
        let avoid = taken + reservedSubnets
        let order = Array(230...254) + Array((1...229).reversed())
        for n in order {
            let net = IPv4Subnet(IPv4Address(0xC0A8_0000 | UInt32(n) << 8), prefix: MachineNetwork.prefixLength)
            if !net.overlapsAny(avoid) {
                return IPv4Address(net.network.value | 1).description
            }
        }
        return nil
    }

    /// A short message for a `vmnet_return_t` (§13). `creating`: the status came from
    /// `vmnet_network_create`, where `VMNET_FAILURE` means a subnet clash and
    /// `VMNET_MEM_FAILURE` means the build lacks the vmnet entitlement (S9).
    public static func message(for status: vmnet_return_t, creating: Bool = false) -> String {
        switch status {
        case .VMNET_SUCCESS: return "OK"
        case .VMNET_FAILURE: return creating ? "Subnet in use." : "Network error."
        case .VMNET_MEM_FAILURE: return creating ? Entitlements.unsignedReason : "Out of memory."
        case .VMNET_INVALID_ARGUMENT: return "Invalid network settings."
        case .VMNET_SETUP_INCOMPLETE: return "Network setup incomplete."
        case .VMNET_INVALID_ACCESS: return "Network access denied."
        case .VMNET_SHARING_SERVICE_BUSY: return "Network service busy."
        case .VMNET_NOT_AUTHORIZED: return "Network permission denied."
        default: return "Network error \(status.rawValue)."
        }
    }

    /// Row/window status for `virtualMachine(_:networkDevice:attachmentWasDisconnectedWithError:)`
    /// — where a bad vmnet config surfaces, not in `start` (S9 gotcha 1).
    public static let disconnectedStatus = "Network failed"
}
