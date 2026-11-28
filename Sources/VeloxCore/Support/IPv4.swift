import Foundation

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
