import Foundation
import VeloxCore

/// Named-access DNS: responder correctness (apex, REFUSED, NODATA, `.vm` routing), the per-source
/// `NameRegistry`, and the shared `NameService` lifecycle on an ephemeral port.
@MainActor func runNameServiceTests() {
    func query(_ name: String, qtype: UInt16 = 1, qclass: UInt16 = 1,
               flags: UInt8 = 0x01, qdcount: UInt8 = 1) -> [UInt8] {
        // `flags` is the first flag byte (QR/OPCODE/AA/TC/RD); a deliberately bad `qdcount`
        // goes into the header as given.
        NameDNSResponder.query(name: name, qtype: qtype, qclass: qclass, id: 0xABCD,
                               flags: UInt16(flags) << 8, qdcount: UInt16(qdcount))
    }
    func rcode(_ r: [UInt8]) -> Int { r.count >= 4 ? Int(r[3] & 0x0F) : -1 }
    func count(_ r: [UInt8], _ at: Int) -> Int { r.count >= 12 ? (Int(r[at]) << 8) | Int(r[at + 1]) : -1 }
    /// TYPE of the first record after the question.
    func firstRecordType(_ r: [UInt8], qend: Int) -> Int {
        var p = qend
        while p < r.count, r[p] != 0 { p += Int(r[p]) + 1 }
        p += 1
        return p + 1 < r.count ? (Int(r[p]) << 8) | Int(r[p + 1]) : -1
    }

    let reg = NameRegistry()
    reg.update(["web": inet_addr("172.17.0.2")], source: .engine)
    reg.update(["Ubuntu": inet_addr("192.168.64.5")], source: .machines)

    section("NameService: per-source registry")
    check(reg.address(for: "web") == inet_addr("172.17.0.2"), "engine name resolves (legacy lookup)")
    check(reg.address(for: "ubuntu", source: .machines) == inet_addr("192.168.64.5"),
          "machine keys lowercased on update")
    check(reg.address(for: "ubuntu", source: .engine) == nil, "sources don't leak into each other")
    reg.update(["db": inet_addr("172.17.0.3")])
    check(reg.address(for: "web") == nil && reg.address(for: "db") != nil, "legacy update replaces .engine")
    check(reg.address(for: "ubuntu", source: .machines) != nil, "engine update keeps machines")
    reg.clear(.engine)
    check(reg.address(for: "db") == nil, "clear(.engine) drops containers")
    check(reg.address(for: "ubuntu", source: .machines) != nil, "clear(.engine) keeps machines")
    reg.update(["web": inet_addr("172.17.0.2")], source: .engine)

    section("NameService: zone routing")
    equal(NameDNSResponder.zone(of: "velox.local"), .apex, "apex")
    equal(NameDNSResponder.zone(of: "VM.velox.local"), .machinesApex, "vm. is an empty non-terminal")
    equal(NameDNSResponder.zone(of: "ubuntu.vm.velox.local"), .machine("ubuntu"), "<vm>.vm. → machines")
    equal(NameDNSResponder.zone(of: "web.velox.local"), .container("web"), "<name>. → engine")
    equal(NameDNSResponder.zone(of: "api.shop.velox.local"), .container("api.shop"), "service.project → engine")
    equal(NameDNSResponder.zone(of: "example.com"), .outOfZone, "foreign → out of zone")
    equal(NameDNSResponder.zone(of: "notvelox.local"), .outOfZone, "suffix match is label-exact")

    section("NameService: responder replies")
    let apexSOA = query("velox.local", qtype: 6)
    let soa = NameDNSResponder.buildReply(apexSOA, registry: reg)
    equal(rcode(soa), 0, "apex SOA → NOERROR")
    equal(count(soa, 6), 1, "apex SOA → one answer")
    equal(firstRecordType(soa, qend: apexSOA.count), 6, "apex answer is an SOA")

    let apexA = query("velox.local")
    let apex = NameDNSResponder.buildReply(apexA, registry: reg)
    equal(rcode(apex), 0, "apex A → NOERROR (not NXDOMAIN)")
    equal(count(apex, 6), 0, "apex A → NODATA")
    equal(count(apex, 8), 1, "NODATA carries the SOA")

    let vmApex = NameDNSResponder.buildReply(query("vm.velox.local"), registry: reg)
    equal(rcode(vmApex), 0, "vm.velox.local → NOERROR")
    equal(count(vmApex, 6), 0, "vm.velox.local → NODATA")

    let foreign = NameDNSResponder.buildReply(query("example.com"), registry: reg)
    equal(rcode(foreign), 5, "out of zone → REFUSED")
    equal(count(foreign, 6) + count(foreign, 8), 0, "REFUSED carries no records")
    check(foreign[2] & 0x80 != 0, "REFUSED is a response (QR=1)")

    let chaos = NameDNSResponder.buildReply(query("web.velox.local", qclass: 3), registry: reg)
    equal(rcode(chaos), 5, "non-IN class → REFUSED")

    for (t, label) in [(UInt16(65), "HTTPS"), (64, "SVCB"), (28, "AAAA")] {
        let r = NameDNSResponder.buildReply(query("web.velox.local", qtype: t), registry: reg)
        equal(rcode(r), 0, "\(label) for a known name → NOERROR")
        equal(count(r, 6), 0, "\(label) for a known name → NODATA")
    }

    let a = NameDNSResponder.buildReply(query("web.velox.local"), registry: reg)
    equal(Array(a.suffix(4)), [172, 17, 0, 2], "container A from .engine")
    let vm = NameDNSResponder.buildReply(query("ubuntu.vm.velox.local"), registry: reg)
    equal(rcode(vm), 0, "<vm>.vm.velox.local → NOERROR")
    equal(Array(vm.suffix(4)), [192, 168, 64, 5], "VM A from .machines")
    let vmAsContainer = NameDNSResponder.buildReply(query("ubuntu.velox.local"), registry: reg)
    equal(rcode(vmAsContainer), 3, "a VM name is not a container name")
    let ghostVM = NameDNSResponder.buildReply(query("ghost.vm.velox.local"), registry: reg)
    equal(rcode(ghostVM), 3, "unknown VM → NXDOMAIN")

    var notify = query("web.velox.local", flags: 0x20)   // OPCODE 4 (NOTIFY)
    notify[2] = 0x20
    equal(rcode(NameDNSResponder.buildReply(notify, registry: reg)), 4, "non-standard opcode → NOTIMP")
    equal(rcode(NameDNSResponder.buildReply(query("web.velox.local", qdcount: 2), registry: reg)), 1,
          "QDCOUNT 2 → FORMERR")
    let truncated = Array(query("web.velox.local").dropLast(3))
    equal(rcode(NameDNSResponder.buildReply(truncated, registry: reg)), 1, "bad question → FORMERR")
    let response = query("web.velox.local", flags: 0x81)
    check(NameDNSResponder.buildReply(response, registry: reg).isEmpty, "a response is never answered")

    section("NameService: shared lifecycle")
    let svc = NameService(port: 0, registry: reg, lockPath: tempNamesLock())
    check(svc.start(), "binds an ephemeral loopback port")
    check(svc.start(), "start is idempotent")
    check(svc.isRunning && svc.boundPort != 0, "reports the bound port")
    // Clearing the engine source is what an engine stop does: the responder keeps answering.
    reg.clear(.engine)
    check(svc.isRunning, "engine names cleared, responder still bound")
    svc.stop()
    check(!svc.isRunning && svc.boundPort == 0, "stop unbinds")

    // A compose project (or container) named `vm` keeps resolving under the VM zone.
    section("NameService: vm label fallback")
    let fb = NameRegistry()
    fb.update(["web.vm": inet_addr("172.18.0.5"), "vm": inet_addr("172.18.0.6")], source: .engine)
    fb.update(["ubuntu": inet_addr("192.168.64.9")], source: .machines)
    equal(count(NameDNSResponder.buildReply(query("web.vm.velox.local"), registry: fb), 6), 1,
          "<service>.vm falls back to the container")
    equal(count(NameDNSResponder.buildReply(query("vm.velox.local"), registry: fb), 6), 1,
          "a container named vm keeps its A record")
    equal(count(NameDNSResponder.buildReply(query("ubuntu.vm.velox.local"), registry: fb), 6), 1,
          "a VM still answers")
    equal(rcode(NameDNSResponder.buildReply(query("ghost.vm.velox.local"), registry: fb)), 3,
          "neither → NXDOMAIN")

    section("ProcessExitWatch: already-gone pid")
    let fired = Locked(false)
    let gone = ProcessExitWatch.watch(pid: 999_999) { fired.value = true }
    var w2 = 0
    while !fired.value, w2 < 40 { usleep(25_000); w2 += 1 }
    check(fired.value, "exit watch on an already-gone pid fires at once")
    _ = gone

    section("MachineDNSName: labels, hostnames, published map")
    check(MachineDNSName.label("Ubuntu 24.04") == "ubuntu-24-04", "label: lowercased, punctuation → hyphen")
    check(MachineDNSName.label("Café Box") == "caf-box", "label: non-ASCII dropped")
    check(MachineDNSName.label("a--__..b") == "a-b", "label: punctuation run → one hyphen")
    check(MachineDNSName.label("  -web- ") == "web", "label: no leading/trailing hyphen")
    let long = String(repeating: "a", count: 62) + " bcd"
    let cut = MachineDNSName.label(long)
    check(cut == String(repeating: "a", count: 62), "label: 63-char cut ending in '-' trimmed")
    check(MachineDNSName.label(String(repeating: "x", count: 80))?.count == 63, "label: at most 63 chars")
    check(MachineDNSName.label("...") == nil && MachineDNSName.label("日本") == nil && MachineDNSName.label("") == nil,
          "label: nothing usable → nil")

    let sfx = NameDNSResponder.machineSuffix
    let hn = MachineDNSName.hostnames([(id: "AAAA1111", name: "Box"), (id: "bbbb2222", name: "box"),
                                       (id: "cccc3333", name: "!!!")])
    check(hn["aaaa1111"] == "box" + sfx, "hostnames: first listed holds the label (id lowercased)")
    check(hn["bbbb2222"] == "bbbb2222" + sfx, "hostnames: collision → id")
    check(hn["cccc3333"] == "cccc3333" + sfx, "hostnames: no label → id")
    let spoof = MachineDNSName.hostnames([(id: "aaaa1111", name: "bbbb2222"), (id: "BBBB2222", name: "real")])
    check(spoof["aaaa1111"] == "aaaa1111" + sfx, "hostnames: a name equal to another VM's id → own id")
    check(spoof["bbbb2222"] == "real" + sfx, "hostnames: the id owner keeps its own label")
    let selfID = MachineDNSName.hostnames([(id: "dddd4444", name: "DDDD4444")])
    check(selfID["dddd4444"] == "dddd4444" + sfx, "hostnames: a name equal to its own id")

    let ipA = inet_addr("192.168.64.10"), ipB = inet_addr("192.168.64.11"), ipU = inet_addr("192.168.64.12")
    let listed: [(id: String, name: String)] = [(id: "aaaa1111", name: "Box"), (id: "bbbb2222", name: "box"),
                                                (id: "cccc3333", name: "aaaa1111")]
    let stoppedA = MachineDNSName.publishedMap(machines: listed, addresses: ["bbbb2222": ipB])
    check(stoppedA == ["bbbb2222": ipB], "published: stopped first VM keeps its label (B answers by id only)")
    let both = MachineDNSName.publishedMap(machines: listed,
                                           addresses: ["aaaa1111": ipA, "bbbb2222": ipB, "cccc3333": ipU])
    let shown = MachineDNSName.hostnames(listed)
    var agrees = true
    for (id, host) in shown {
        let l = String(host.dropLast(sfx.count))
        if both[id] == nil || both[l] != both[id] { agrees = false }
    }
    check(agrees, "published: every shown hostname resolves to its own VM")
    check(both["box"] == ipA && both["aaaa1111"] == ipA, "published: an id is never overwritten by a label")
    check(both.count == 4, "published: ids + the one free label only")
    let none = MachineDNSName.publishedMap(machines: listed, addresses: [:])
    check(none.isEmpty, "published: non-live VMs excluded")
    let withUnlisted = MachineDNSName.publishedMap(
        machines: listed, addresses: ["eeee5555": ipU, "ffff6666": ipU, "9999aaaa": ipU],
        unlisted: [(id: "eeee5555", name: "Box"), (id: "ffff6666", name: "Spare"), (id: "9999aaaa", name: "x")])
    check(withUnlisted["eeee5555"] == ipU && withUnlisted["box"] == nil,
          "published: unlisted VM gets its id, not a listed VM's label")
    check(withUnlisted["spare"] == ipU && withUnlisted["x"] == ipU, "published: unlisted free label answers")

    runNameServiceLockTests()
}

/// A fresh `names.lock` path, so a test instance never contends with a running Velox.
func tempNamesLock() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("velox-names-\(UUID().uuidString).lock")
}

/// `names.lock` decides which process serves the port; `stop()` closes both sockets before it
/// releases the lock; a UDP-only bind counts as a failure.
@MainActor private func runNameServiceLockTests() {
    /// Bind `type` on 127.0.0.1:`port`; the fd, or -1.
    func bindLoopback(_ type: Int32, _ port: UInt16) -> Int32 {
        let s = socket(AF_INET, type, 0)
        guard s >= 0 else { return -1 }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else { close(s); return -1 }
        return s
    }
    func localPort(_ s: Int32) -> UInt16 {
        var a = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(s, $0, &len) }
        }
        return UInt16(bigEndian: a.sin_port)
    }

    /// Poll a condition a background thread flips (test-only wait, bounded).
    func eventually(_ seconds: Double = 3, _ cond: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !cond(), Date() < deadline { usleep(20_000) }
        return cond()
    }

    section("NameService: DNS over TCP answers (split length, pipelined)")
    let tcpReg = NameRegistry()
    tcpReg.update(["web": inet_addr("172.18.0.5")], source: .engine)
    let tcpSvc = NameService(port: 0, registry: tcpReg, lockPath: tempNamesLock())
    if tcpSvc.start() {
        let c = socket(AF_INET, SOCK_STREAM, 0)
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = tcpSvc.boundPort.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(c, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        check(connected, "connects to the TCP listener")
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var nosig: Int32 = 1
        setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))
        func query(_ name: String) -> [UInt8] { NameDNSResponder.query(name: name, id: 0xABCD) }
        func rcode(_ r: [UInt8]) -> Int { r.count >= 4 ? Int(r[3] & 0x0F) : -1 }
        func count(_ r: [UInt8], _ at: Int) -> Int { r.count >= 12 ? (Int(r[at]) << 8) | Int(r[at + 1]) : -1 }
        func framed(_ q: [UInt8]) -> [UInt8] { [UInt8(q.count >> 8), UInt8(q.count & 0xff)] + q }
        func send(_ b: [UInt8]) -> Bool { b.withUnsafeBytes { write(c, $0.baseAddress, b.count) } == b.count }
        func readExactly(_ n: Int) -> [UInt8]? {
            var buf = [UInt8](repeating: 0, count: n), got = 0
            while got < n {
                let r = buf.withUnsafeMutableBytes { read(c, $0.baseAddress!.advanced(by: got), n - got) }
                if r > 0 { got += r } else if r < 0 && errno == EINTR { continue } else { return nil }
            }
            return buf
        }
        func reply() -> [UInt8]? {
            guard let len = readExactly(2) else { return nil }
            return readExactly(Int(len[0]) << 8 | Int(len[1]))
        }
        let q1 = query("web.velox.local")
        let f1 = framed(q1)
        // The length prefix alone, then the message later: the first server read() finds
        // nothing to read — which on an inherited-O_NONBLOCK socket was EAGAIN and a close.
        check(connected && send(Array(f1.prefix(2))), "sends the length prefix")
        usleep(50_000)
        check(send(Array(f1.dropFirst(2))), "sends the query after a pause")
        let r1 = reply()
        check(r1 != nil && rcode(r1!) == 0 && count(r1!, 6) == 1, "answers a query split across segments")
        // Two queries in one write (RFC 7766 pipelining): both answered, in order.
        let q2 = query("ghost.velox.local")
        check(send(framed(q2) + framed(q1)), "sends two pipelined queries")
        let r2 = reply(), r3 = reply()
        check(r2 != nil && rcode(r2!) == 3, "first pipelined query answered (NXDOMAIN)")
        check(r3 != nil && rcode(r3!) == 0 && count(r3!, 6) == 1, "second pipelined query answered")
        close(c)
        tcpSvc.stop()
    } else {
        check(false, "bind an ephemeral port for TCP")
    }

    section("NameService: stop closes both sockets before returning")
    let first = NameService(port: 0, registry: NameRegistry(), lockPath: tempNamesLock())
    if first.start() {
        let port = first.boundPort
        first.stop()
        // No wait: the very next bind (the lock waiter's) must succeed.
        let udp = bindLoopback(SOCK_DGRAM, port)
        let tcp = bindLoopback(SOCK_STREAM, port)
        check(udp >= 0, "UDP port free the moment stop() returns")
        check(tcp >= 0, "TCP port free the moment stop() returns")
        if udp >= 0 { close(udp) }
        if tcp >= 0 { close(tcp) }
        let second = NameService(port: port, registry: NameRegistry(), lockPath: tempNamesLock())
        check(second.start(), "a fresh responder binds the released port at once")
        second.stop()
    } else {
        check(false, "bind an ephemeral port")
    }

    section("NameService: UDP-only bind is a failure")
    let tcpHolder = bindLoopback(SOCK_STREAM, 0)
    if tcpHolder >= 0, listen(tcpHolder, 1) == 0 {
        let port = localPort(tcpHolder)
        let lockPath = tempNamesLock()
        let svc = NameService(port: port, registry: NameRegistry(), lockPath: lockPath)
        let calls = Locked(0)
        svc.setStateHandler { calls.withLock { $0 += 1 } }
        let t0 = Date()
        check(!svc.start(), "TCP taken → start fails")
        check(Date().timeIntervalSince(t0) < 0.5, "start() hands the bind retry off its thread")
        check(svc.isWaiting, "a busy port after winning the lock retries in the background")
        check(eventually { !svc.isWaiting }, "the bounded retry ends")
        check(eventually { calls.value == 1 }, "a failed retry calls the state handler")
        check(!InstanceLock.isHeld(at: lockPath), "a failed bind releases names.lock")
        check(!svc.isRunning && svc.boundPort == 0, "nothing bound after a half bind")
        let udp = bindLoopback(SOCK_DGRAM, port)
        check(udp >= 0, "the failed start left no UDP socket behind")
        if udp >= 0 { close(udp) }
        // The handler re-calls start(): after an exhausted retry it must not hand off again.
        check(!svc.start() && !svc.isWaiting, "start after an exhausted retry is one sync attempt")
        close(tcpHolder)
        check(svc.start(), "binds once TCP is free too")
        svc.stop()
    } else {
        check(false, "bind a TCP listener")
    }

    section("NameService: lock won, port freed during the retry")
    let busy = bindLoopback(SOCK_STREAM, 0)
    if busy >= 0, listen(busy, 1) == 0 {
        let port = localPort(busy)
        let lockPath = tempNamesLock()
        let svc = NameService(port: port, registry: NameRegistry(), lockPath: lockPath)
        let calls = Locked(0)
        svc.setStateHandler { calls.withLock { $0 += 1 } }
        check(!svc.start() && svc.isWaiting, "busy port → background retry")
        check(InstanceLock.isHeld(at: lockPath), "the retry keeps names.lock")
        usleep(150_000)
        close(busy)   // an old responder finishing its close
        check(eventually { svc.isRunning }, "the retry binds once the port frees")
        equal(svc.boundPort, port, "retry serves the configured port")
        check(eventually { calls.value == 1 }, "a successful retry calls the state handler")
        svc.stop()
        check(!InstanceLock.isHeld(at: lockPath), "stop releases the lock")
    } else {
        check(false, "bind a TCP listener")
    }

    section("NameService: names.lock decides the holder")
    let lockPath = tempNamesLock()
    defer { try? FileManager.default.removeItem(at: lockPath) }
    let holder = NameService(port: 0, registry: NameRegistry(), lockPath: lockPath)
    check(holder.start(), "first instance takes the lock and binds")
    check(InstanceLock.isHeld(at: lockPath), "names.lock is held while serving")
    let port = holder.boundPort
    let second = NameService(port: port, registry: NameRegistry(), lockPath: lockPath)
    check(!second.start(), "second instance doesn't bind while the lock is held")
    check(second.isWaiting && !second.isRunning, "second instance waits")
    check(!second.start() && second.isWaiting, "start while waiting is idempotent")
    holder.stop()
    check(eventually { second.isRunning }, "waiter binds once the holder stops")
    equal(second.boundPort, port, "waiter serves the same port")
    check(!second.isWaiting, "no longer waiting once bound")

    section("NameService: stop() cancels a waiter promptly")
    let third = NameService(port: port, registry: NameRegistry(), lockPath: lockPath)
    check(!third.start() && third.isWaiting, "third instance waits behind the second")
    let t0 = Date()
    third.stop()
    check(Date().timeIntervalSince(t0) < 0.2, "stop() of a waiter returns at once")
    check(!third.isWaiting && !third.isRunning, "cancelled waiter reports neither state")
    second.stop()
    check(eventually { !InstanceLock.isHeld(at: lockPath) }, "cancelled waiter releases the lock it gets")
    check(!third.isRunning, "cancelled waiter never binds")

    section("NameService: a holder's exit wakes the waiter")
    let crossLock = tempNamesLock()
    defer { try? FileManager.default.removeItem(at: crossLock) }
    FileManager.default.createFile(atPath: crossLock.path, contents: nil)
    let other = Process()
    other.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
    // Another process holding names.lock: flock, say so, sleep.
    other.arguments = ["-e", "use Fcntl ':flock'; open(F, '<', $ARGV[0]) or die; flock(F, LOCK_EX) or die; "
                       + "$| = 1; print \"locked\\n\"; sleep 30", crossLock.path]
    let out = Pipe()
    other.standardOutput = out
    if (try? other.run()) != nil {
        _ = out.fileHandleForReading.availableData   // "locked": the lock is taken
        let waiter = NameService(port: 0, registry: NameRegistry(), lockPath: crossLock)
        check(!waiter.start() && waiter.isWaiting, "lock held by another process → waits")
        usleep(100_000)
        check(!waiter.isRunning, "no bind while that process lives")
        kill(other.processIdentifier, SIGKILL)
        other.waitUntilExit()
        check(eventually { waiter.isRunning }, "SIGKILLed holder → waiter binds")
        waiter.stop()
    } else {
        check(false, "spawn /usr/bin/perl")
    }
}
