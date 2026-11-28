import Foundation
import VeloxCore
import vmnet

// vmnet networks for VMs (S9): pure config derivation, validation, reservation allocation,
// subnet planning, the manifest round trip and the runtime's bookkeeping. Never creates a real
// vmnet network (the selftest binary has no entitlement, and a network is host-wide state).
// Runs against a sandboxed VELOX_HOME — never the real ~/.velox.

@MainActor func runMachineNetworksTests() {
    ipv4Tests()
    networkModelTests()
    reservationTests()
    plannerTests()
    networkStoreTests()
    networkEditTests()
    networkHostTests()
}

@MainActor private func netThrows(_ body: () throws -> Void) -> String? {
    do { try body(); return nil } catch { return error.localizedDescription }
}

private func net(_ gateway: String = "192.168.230.1", mode: MachineNetwork.Mode = .shared,
                 name: String = "Lab") -> MachineNetwork {
    MachineNetwork(id: "0a0b0c0d", name: name, mode: mode, gateway: gateway)
}

@MainActor private func ipv4Tests() {
    section("MachineNetworks: IPv4")
    equal(IPv4Address("192.168.230.1")?.description, "192.168.230.1", "dotted quad round trip")
    equal(IPv4Address("10.0.0.255")?.octets, [10, 0, 0, 255], "octets")
    check(IPv4Address("010.0.0.1") == nil, "leading zero rejected (inet_pton/inet_aton disagree)")
    check(IPv4Address("1.2.3") == nil && IPv4Address("1.2.3.256") == nil, "malformed rejected")
    check(IPv4Address("1.2.3.4 ") == nil && IPv4Address("1..2.3") == nil, "stray chars rejected")
    check(IPv4Address("1.2.3.4")! < IPv4Address("1.2.3.5")!, "ordering")
    equal(IPv4Address("1.2.3.4")!.inAddr.s_addr, UInt32(0x0102_0304).bigEndian, "in_addr is network order")

    let s = IPv4Subnet(cidr: "192.168.230.77/24")!
    equal(s.description, "192.168.230.0/24", "subnet masks the address")
    equal(s.netmask.description, "255.255.255.0", "netmask")
    equal(s.broadcast.description, "192.168.230.255", "broadcast")
    check(s.contains(IPv4Address("192.168.230.9")!) && !s.contains(IPv4Address("192.168.231.9")!), "contains")
    check(s.overlaps(IPv4Subnet(cidr: "192.168.0.0/16")!), "a /24 overlaps its /16")
    check(!s.overlaps(IPv4Subnet(cidr: "192.168.231.0/24")!), "adjacent /24s don't overlap")
    check(s.isPrivate && IPv4Subnet(cidr: "172.20.0.0/16")!.isPrivate, "RFC 1918")
    check(!IPv4Subnet(cidr: "8.8.8.0/24")!.isPrivate && !IPv4Subnet(cidr: "172.32.0.0/24")!.isPrivate,
          "public space is not private")
    check(IPv4Subnet(cidr: "1.2.3.4/33") == nil, "bad prefix")
}

@MainActor private func networkModelTests() {
    section("MachineNetworks: config derivation and validation")
    // S9 gotcha 1: vmnet's "subnet" argument is the gateway, so everything normalizes to .1.
    equal(MachineNetwork.gateway(from: "192.168.230.0/24"), "192.168.230.1", "CIDR → .1 gateway")
    equal(MachineNetwork.gateway(from: "192.168.230.0"), "192.168.230.1", "subnet address → .1")
    equal(MachineNetwork.gateway(from: " 192.168.230.77/24 "), "192.168.230.1", "any host → .1")
    equal(MachineNetwork.gateway(from: "192.168.230.1"), "192.168.230.1", "gateway kept")
    check(MachineNetwork.gateway(from: "192.168.0.0/16") == nil, "only /24")
    check(MachineNetwork.gateway(from: "lab") == nil, "garbage")

    let n = net()
    equal(n.cidr, "192.168.230.0/24", "cidr")
    check((try? n.validate()) != nil, "a fresh network validates")

    func rejects(_ edit: (inout MachineNetwork) -> Void, _ message: String) {
        var copy = n
        edit(&copy)
        equal(netThrows { try copy.validate() }, message, "rejects: \(message)")
    }
    rejects({ $0.gateway = "192.168.230.0" }, "Gateway must end in .1.")
    rejects({ $0.gateway = "192.168.230.254" }, "Gateway must end in .1.")
    rejects({ $0.gateway = "nope" }, "Invalid subnet.")
    rejects({ $0.gateway = "8.8.8.1" }, "Subnet must be private.")
    rejects({ $0.name = "  " }, "Name is empty.")
    rejects({ $0.reservations = [.init(mac: "02:00:00:00:00:01", ip: "192.168.231.5")] },
            "Address 192.168.231.5 is outside the subnet.")
    rejects({ $0.reservations = [.init(mac: "02:00:00:00:00:01", ip: "192.168.230.1")] },
            "Address 192.168.230.1 is outside the subnet.")
    rejects({ $0.reservations = [.init(mac: "02:00:00:00:00:01", ip: "192.168.230.255")] },
            "Address 192.168.230.255 is outside the subnet.")
    rejects({ $0.reservations = [.init(mac: "02:00:00:00:00:01", ip: "192.168.230.5"),
                                 .init(mac: "02:00:00:00:00:02", ip: "192.168.230.5")] },
            "Address 192.168.230.5 is reserved twice.")
    rejects({ $0.reservations = [.init(mac: "02:00:00:00:00:01", ip: "192.168.230.5"),
                                 .init(mac: "02:00:00:00:00:01", ip: "192.168.230.6")] },
            "Duplicate reservation.")
    rejects({ $0.reservations = [.init(mac: "03:00:00:00:00:01", ip: "192.168.230.5")] },
            "Invalid MAC address.")
    rejects({ $0.forwards = [.init(hostPort: 0, guestIP: "192.168.230.5", guestPort: 80)] }, "Invalid port.")
    rejects({ $0.forwards = [.init(hostPort: 8080, guestIP: "10.0.0.5", guestPort: 80)] },
            "Address 10.0.0.5 is outside the subnet.")
    rejects({ $0.forwards = [.init(hostPort: 8080, guestIP: "192.168.230.5", guestPort: 80),
                             .init(hostPort: 8080, guestIP: "192.168.230.6", guestPort: 81)] },
            "Port 8080 is forwarded twice.")
    var tcpUDP = n
    tcpUDP.forwards = [.init(proto: .tcp, hostPort: 53, guestIP: "192.168.230.5", guestPort: 53),
                       .init(proto: .udp, hostPort: 53, guestIP: "192.168.230.5", guestPort: 53)]
    check((try? tcpUDP.validate()) != nil, "same port on TCP and UDP is fine")

    equal(MachineNetwork.canonicalMAC("02:AB:cd:00:00:0F"), "02:ab:cd:00:00:0f", "MAC canonicalized")
    equal(MachineNetwork.Reservation(mac: "02:AB:CD:00:00:01", ip: "x").mac, "02:ab:cd:00:00:01",
          "reservation stores the canonical MAC")

    // Tolerant decode: missing keys take defaults; a forward without guestPort mirrors hostPort.
    let json = #"{"id":"0a0b0c0d","gateway":"192.168.240.1","forwards":[{"hostPort":2222,"guestIP":"192.168.240.100"}]}"#
    let decoded = try? JSONDecoder().decode(MachineNetwork.self, from: Data(json.utf8))
    equal(decoded?.mode, .shared, "decode: mode defaults to shared")
    equal(decoded?.name, "Shared", "decode: name defaults to the mode")
    equal(decoded?.forwards.first?.guestPort, 2222, "decode: guestPort defaults to hostPort")
    equal(decoded?.forwards.first?.proto, .tcp, "decode: proto defaults to tcp")
    equal(MachineNetwork.Mode.host.displayName, "Private", "host mode label")

    // Fingerprint: order-insensitive, changes with anything vmnet bakes in, not with the name.
    var a = n, b = n
    a.reservations = [.init(mac: "02:00:00:00:00:01", ip: "192.168.230.100"),
                      .init(mac: "02:00:00:00:00:02", ip: "192.168.230.101")]
    b.reservations = a.reservations.reversed()
    b.name = "Renamed"
    equal(a.fingerprint, b.fingerprint, "fingerprint ignores order and name")
    b.forwards = [.init(hostPort: 2222, guestIP: "192.168.230.100", guestPort: 22)]
    check(a.fingerprint != b.fingerprint, "fingerprint sees a forward")
    var c = a
    c.mode = .host
    check(a.fingerprint != c.fingerprint, "fingerprint sees the mode")
}

@MainActor private func reservationTests() {
    section("MachineNetworks: reservation allocation")
    var n = net()
    equal(n.nextReservableIP()?.description, "192.168.230.100", "first reservation is .100 (dynamic pool starts at .2)")
    let ip1 = try? n.reserve(mac: "02:00:00:00:00:01")
    let ip2 = try? n.reserve(mac: "02:00:00:00:00:02")
    equal(ip1, "192.168.230.100", "first VM gets .100")
    equal(ip2, "192.168.230.101", "second VM gets .101")
    equal(try? n.reserve(mac: "02:00:00:00:00:01"), "192.168.230.100", "reserve is idempotent")
    equal(try? n.reserve(mac: "02:00:00:00:00:01".uppercased()), "192.168.230.100", "MAC case-insensitive")
    equal(n.reservations.count, 2, "no duplicate row")
    equal(n.reservedIP(forMAC: "02:00:00:00:00:02"), "192.168.230.101", "stable IP from config")
    check(n.reservedIP(forMAC: "02:00:00:00:00:09") == nil, "unreserved → nil (use DHCPLeases)")

    // A hand-set reservation inside the range is skipped; a freed one is reused (lowest first).
    n.reservations.append(.init(mac: "02:00:00:00:00:03", ip: "192.168.230.102"))
    equal(try? n.reserve(mac: "02:00:00:00:00:04"), "192.168.230.103", "skips a taken address")
    n.releaseReservation(mac: "02:00:00:00:00:01")
    equal(try? n.reserve(mac: "02:00:00:00:00:05"), "192.168.230.100", "reuses the lowest freed address")
    check((try? n.validate()) != nil, "allocated reservations validate")

    equal(netThrows { _ = try n.reserve(mac: "bogus") }, "Invalid MAC address.", "bad MAC")
    var full = net()
    for host in MachineNetwork.reservationRange {
        full.reservations.append(.init(mac: String(format: "02:00:00:00:%02x:%02x", host >> 8, host & 0xFF),
                                       ip: "192.168.230.\(host)"))
    }
    check(full.nextReservableIP() == nil, "range exhausted")
    equal(netThrows { _ = try full.reserve(mac: "02:00:00:00:ff:ff") }, "No free addresses.", "exhaustion message")
}

@MainActor private func plannerTests() {
    section("MachineNetworks: subnet planning and status messages")
    equal(MachineNetworkPlanner.suggestGateway(avoiding: []), "192.168.230.1", "first suggestion")
    let taken = [IPv4Subnet(cidr: "192.168.230.0/24")!, IPv4Subnet(cidr: "192.168.231.0/24")!]
    equal(MachineNetworkPlanner.suggestGateway(avoiding: taken), "192.168.232.1", "skips taken /24s")
    equal(MachineNetworkPlanner.suggestGateway(avoiding: [IPv4Subnet(cidr: "192.168.224.0/19")!]),
          "192.168.223.1", "a wide host subnet pushes the suggestion below it")
    check(MachineNetworkPlanner.suggestGateway(avoiding: [IPv4Subnet(cidr: "192.168.0.0/16")!]) == nil,
          "nothing free in 192.168/16")
    // The engine's own VZNAT subnet is never suggested.
    var all = (1...254).filter { $0 != 64 }.map { IPv4Subnet(cidr: "192.168.\($0).0/24")! }
    check(MachineNetworkPlanner.suggestGateway(avoiding: all) == nil, "192.168.64.0/24 is reserved")
    all.removeLast()
    equal(MachineNetworkPlanner.suggestGateway(avoiding: all), "192.168.254.1", "last free /24 found")
    let hosts = MachineNetworkPlanner.hostSubnets()
    check(!hosts.contains { $0.network.value == 0 || $0.prefix == 0 }, "host subnets skip zero ip/mask")
    check(hosts.contains { $0.network.octets.first == 127 }, "one enumerator: loopback kept, like named access")
    check(IPv4Subnet(cidr: "192.168.1.0/24")!.overlapsAny([IPv4Subnet(cidr: "192.168.0.0/16")!]),
          "overlapsAny: inside a host /16")
    check(!IPv4Subnet(cidr: "172.18.0.0/16")!.overlapsAny([IPv4Subnet(cidr: "192.168.1.0/24")!]),
          "overlapsAny: docker pool vs home LAN")
    check(!IPv4Subnet(cidr: "10.0.0.0/8")!.overlapsAny([]), "overlapsAny: no host networks")

    equal(MachineNetworkPlanner.message(for: .VMNET_FAILURE, creating: true), "Subnet in use.", "create clash")
    equal(MachineNetworkPlanner.message(for: .VMNET_MEM_FAILURE, creating: true), "Missing entitlement.",
          "S9 gotcha 2: no entitlement looks like MEM_FAILURE")
    equal(MachineNetworkPlanner.message(for: .VMNET_INVALID_ARGUMENT), "Invalid network settings.", "invalid arg")
    equal(MachineNetworkPlanner.message(for: .VMNET_FAILURE), "Network error.", "generic failure")
}

@MainActor private func withNetworkSandbox(_ body: (URL) -> Void) {
    let fm = FileManager.default
    let sandbox = fm.temporaryDirectory.appendingPathComponent("velox-networks-\(getpid())")
    try? fm.removeItem(at: sandbox)
    try? fm.createDirectory(at: sandbox, withIntermediateDirectories: true)
    setenv("VELOX_HOME", sandbox.path, 1)
    defer { unsetenv("VELOX_HOME"); try? fm.removeItem(at: sandbox) }
    body(sandbox.resolvingSymlinksInPath())
}

@MainActor private func networkStoreTests() {
    section("MachineNetworks: manifest")
    withNetworkSandbox { root in
        equal((try? MachineNetworkStore.load())?.networks.count, 0, "missing file = no networks")

        let lan = [IPv4Subnet(cidr: "192.168.230.0/24")!]
        let a = try? MachineNetworkStore.create(name: " Lab ", hostSubnets: lan)
        equal(a?.gateway, "192.168.231.1", "auto subnet avoids the Mac's LAN")
        equal(a?.name, "Lab", "name normalized")
        let b = try? MachineNetworkStore.create(name: "Private", mode: .host, gateway: "10.20.30.0/24",
                                                hostSubnets: lan)
        equal(b?.gateway, "10.20.30.1", "explicit subnet → .1 gateway")
        equal(netThrows { _ = try MachineNetworkStore.create(name: "X", gateway: "10.20.30.9", hostSubnets: []) },
              "Subnet overlaps Private.", "overlapping subnet refused")
        equal(netThrows { _ = try MachineNetworkStore.create(name: "X", gateway: "192.168.230.0/24", hostSubnets: lan) },
              "Subnet is used by this Mac.", "LAN subnet refused")
        equal(netThrows { _ = try MachineNetworkStore.create(name: "X", gateway: "192.168.64.0/24", hostSubnets: []) },
              "Subnet is used by Velox.", "engine VZNAT subnet refused")
        equal(netThrows { _ = try MachineNetworkStore.create(name: "X", gateway: "1.2.3", hostSubnets: []) },
              "Invalid subnet.", "garbage subnet refused")

        guard let a, let b else { check(false, "create failed"); return }
        let mac = "02:aa:bb:cc:dd:01"
        equal(try? MachineNetworkStore.ensureReservation(networkID: a.id, mac: mac), "192.168.231.100",
              "reservation persisted")
        equal(try? MachineNetworkStore.ensureReservation(networkID: a.id, mac: mac.uppercased()),
              "192.168.231.100", "ensureReservation is idempotent")
        equal(try? MachineNetworkStore.load().network(id: a.id)?.reservations.count, 1, "one row")

        var edited = a
        edited.forwards = [.init(hostPort: 2222, guestIP: "192.168.231.100", guestPort: 22)]
        edited.reservations = (try? MachineNetworkStore.load().network(id: a.id)?.reservations) ?? []
        check((try? MachineNetworkStore.update(edited)) != nil, "update with a forward")
        var moved = edited
        moved.gateway = "192.168.230.1"
        equal(netThrows { try MachineNetworkStore.update(moved, hostSubnets: lan) },
              "Subnet is used by this Mac.", "update: moving onto the LAN refused")
        var renamed = edited
        renamed.name = "Lab 2"
        check((try? MachineNetworkStore.update(renamed, hostSubnets: [IPv4Subnet(cidr: "192.168.231.0/24")!])) != nil,
              "update: unchanged gateway not re-checked")
        renamed.name = "Lab"
        _ = try? MachineNetworkStore.update(renamed)
        var clash = b
        clash.forwards = [.init(hostPort: 2222, guestIP: "10.20.30.100", guestPort: 22)]
        equal(netThrows { try MachineNetworkStore.update(clash) }, "Port 2222 is used by Lab.",
              "host port clash across networks")

        let saved = try? MachineNetworkStore.load()
        equal(saved?.revision, 6, "revision bumps per write (2 creates, 1 reservation, 3 updates)")
        equal(saved?.network(id: a.id)?.forwards.first?.hostPort, 2222, "forward round trip")
        check(FileManager.default.fileExists(atPath: root.appendingPathComponent("networks.json.bak").path),
              "a .bak of the last good copy")

        try? MachineNetworkStore.releaseReservation(networkID: a.id, mac: mac)
        equal(try? MachineNetworkStore.load().network(id: a.id)?.reservations.count, 0, "reservation released")
        check(netThrows { try MachineNetworkStore.releaseReservation(networkID: "ffffffff", mac: mac) } == nil,
              "release on a missing network is a no-op")

        // In use by a listed VM → refused; after the VM leaves → removed.
        var spec = MachineSpec.defaults(for: .linux, name: "Box", hostCPUs: 8, hostMemory: 16 << 30)
        spec.disks = [MachineSpec.DiskSpec(sizeBytes: MachineSpec.minimumDiskBytes(for: .linux))]
        spec.network.mode = .vmnet
        spec.network.networkID = a.id
        if let bundle = try? MachineStore.create(spec) {
            equal((try? MachineNetworkStore.machines(using: a.id))?.map(\.id), [spec.id], "users from machines.json")
            equal(netThrows { try MachineNetworkStore.remove(id: a.id) }, "Used by Box.", "remove refused while used")
            spec.network.mode = .nat
            try? bundle.saveSpec(spec)
        } else {
            check(false, "MachineStore.create in sandbox")
        }
        check(netThrows { try MachineNetworkStore.remove(id: a.id) } == nil, "remove once unused")
        equal(try? MachineNetworkStore.load().networks.map(\.id), [b.id], "only the other network left")
        equal(netThrows { try MachineNetworkStore.remove(id: a.id) }, "Network not found.", "remove twice")

        // A corrupt file fails loudly, wedges every mutation, and recovers only by quarantine.
        let manifestURL = root.appendingPathComponent("networks.json")
        equal(netThrows { _ = try MachineNetworkStore.quarantineCorruptManifest() },
              "The network list reads correctly now.", "quarantine leaves a readable file alone")
        equal(try? MachineNetworkStore.load().networks.map(\.id), [b.id], "refused quarantine kept the list")
        try? "{nope".write(to: manifestURL, atomically: true, encoding: .utf8)
        do {
            _ = try MachineNetworkStore.load()
            check(false, "corrupt file throws machineNetworkManifestUnreadable")
        } catch VeloxError.machineNetworkManifestUnreadable {
            check(true, "corrupt file throws machineNetworkManifestUnreadable")
        } catch {
            check(false, "corrupt file throws machineNetworkManifestUnreadable (got \(error))")
        }
        let message = netThrows { _ = try MachineNetworkStore.load() } ?? ""
        check(message.contains("networks.json") && message.contains("networks.json.bak"),
              "unreadable message names networks.json and its .bak")
        check(netThrows { _ = try MachineNetworkStore.create(name: "Y", gateway: "10.50.0.0/24", hostSubnets: []) } != nil,
              "corrupt file fails every mutation")
        let quarantined = try? MachineNetworkStore.quarantineCorruptManifest()
        check(quarantined?.lastPathComponent.hasPrefix("networks.json.corrupt-") == true, "quarantined name")
        check(quarantined.map { FileManager.default.fileExists(atPath: $0.path) } == true,
              "the bad file is kept, not deleted")
        check(!FileManager.default.fileExists(atPath: manifestURL.path), "networks.json moved aside")
        equal((try? MachineNetworkStore.load())?.networks.count, 0, "after quarantine: an empty list")
        check((try? MachineNetworkStore.create(name: "Y", gateway: "10.50.0.0/24", hostSubnets: [])) != nil,
              "after quarantine: mutations work again")
    }
}

/// The settings editor's field-wise write: name/mode/forwards only, reservations as on disk.
@MainActor private func networkEditTests() {
    section("MachineNetworks: settings edit")
    withNetworkSandbox { _ in
        guard let a = try? MachineNetworkStore.create(name: "Lab", gateway: "10.40.0.0/24", hostSubnets: []),
              let b = try? MachineNetworkStore.create(name: "Other", gateway: "10.41.0.0/24", hostSubnets: [])
        else { check(false, "create in sandbox"); return }
        // A VM reserves an IP while the editor holds its snapshot (`a`, no reservations).
        let ip = try? MachineNetworkStore.ensureReservation(networkID: a.id, mac: "02:aa:bb:cc:dd:02")
        let ssh = MachineNetwork.PortForward(hostPort: 2200, guestIP: "10.40.0.100", guestPort: 22)
        let edited = try? MachineNetworkStore.update(id: a.id, name: " Lab 2 ", mode: .host, forwards: [ssh])
        equal(edited?.name, "Lab 2", "edit: name normalized")
        let saved = try? MachineNetworkStore.load().network(id: a.id)
        equal(saved?.mode, .host, "edit: mode saved")
        equal(saved?.forwards, [ssh], "edit: forward saved")
        equal(saved?.reservations.first?.ip, ip, "edit keeps a reservation made after the snapshot")
        equal(saved?.gateway, "10.40.0.1", "edit keeps the gateway")
        equal(saved?.created, a.created, "edit keeps created")

        equal(netThrows { try MachineNetworkStore.update(id: a.id, name: "  ", mode: .shared, forwards: []) },
              "Name is empty.", "edit: empty name refused")
        let outside = MachineNetwork.PortForward(hostPort: 8080, guestIP: "10.41.0.100", guestPort: 80)
        equal(netThrows { try MachineNetworkStore.update(id: a.id, name: "Lab", mode: .shared, forwards: [outside]) },
              "Address 10.41.0.100 is outside the subnet.", "edit: forward outside the subnet refused")
        let clash = MachineNetwork.PortForward(hostPort: 2200, guestIP: "10.41.0.100", guestPort: 22)
        equal(netThrows { try MachineNetworkStore.update(id: b.id, name: "Other", mode: .shared, forwards: [clash]) },
              "Port 2200 is used by Lab 2.", "edit: host port clash refused")
        equal(try? MachineNetworkStore.load().network(id: a.id)?.forwards, [ssh], "a refused edit writes nothing")
        equal(netThrows { try MachineNetworkStore.update(id: "ffffffff", name: "X", mode: .shared, forwards: []) },
              "Network not found.", "edit: missing network")
        check(netThrows { try MachineNetworkStore.remove(id: b.id) } == nil, "delete an unused network")
        equal(try? MachineNetworkStore.load().networks.map(\.id), [a.id], "deleted network is gone")
    }
}

@MainActor private func networkHostTests() {
    section("MachineNetworks: runtime bookkeeping (no vmnet calls)")
    let host = MachineNetworkHost()
    var spec = MachineSpec.defaults(for: .linux, name: "Box", hostCPUs: 8, hostMemory: 16 << 30)
    let natResult: Bool
    do { natResult = try host.attachment(for: spec) == nil } catch { natResult = false }
    check(natResult, "NAT NIC → no vmnet attachment")
    spec.network.mode = .vmnet
    equal(netThrows { _ = try host.attachment(for: spec) }, "No network selected.", "vmnet NIC without a network")
    var invalid = net()
    invalid.gateway = "192.168.230.0"
    equal(netThrows { _ = try host.attachment(for: invalid, machineID: "11111111") },
          "Gateway must end in .1.", "validated before any vmnet call")
    check(!host.isLive(invalid.id) && host.users(of: invalid.id).isEmpty, "nothing live after a refusal")
    check(!host.isStale(net()), "not live → not stale")
    host.release(machineID: "11111111") // no-op, must not crash
    check(MachineNetworkHost.shared.users(of: "ffffffff").isEmpty, "shared host starts empty")
}
