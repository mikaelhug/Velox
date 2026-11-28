import Foundation
import Virtualization
import vmnet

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
        let network = try MachineNetworkStore.ensureReservation(networkID: id,
                                                                mac: spec.network.macAddress)
        return try attachment(for: network, machineID: spec.id, mac: spec.network.macAddress)
    }

    /// Join `network` (creating it if it isn't live). Lower-level than `attachment(for:)`: no
    /// manifest access.
    package func attachment(for network: MachineNetwork, machineID: String,
                            mac: String) throws -> Acquired {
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
            reservedIP: live.network.reservedIP(forMAC: mac))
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
