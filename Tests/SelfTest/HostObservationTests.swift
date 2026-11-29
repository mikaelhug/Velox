import Foundation
import VeloxCore

// Host observation for the Virtual Machines feature: the `dhcpd_leases` parser + watcher
// (spike S5) and the libproc VM process probe (spike S4). Pure functions get fixtures; the
// live checks only use this process and its own children.

@MainActor func runHostObservationTests() {
    dhcpLeaseParserTests()
    dhcpLeaseStatusTests()
    dhcpLeaseWatcherTest()
    probeCPUMathTests()
    probeOwnerClassificationTests()
    classificationSettleTests()
    probeLiveTests()
}

private let leaseFixture = """
{
\tname=alpine
\tip_address=192.168.64.7
\thw_address=1,2:3:0:13:8:d8
\tidentifier=1,2:3:0:13:8:d8
\tlease=0x6b0a9f89
}
{
\tip_address=192.168.64.3
\thw_address=1,2:3:0:13:8:d8
\tidentifier=ff,0:1:2:3
\tlease=0x6b0a9000
}
{
\tip_address=192.168.64.2
\thw_address=1,a2:b3:c4:d5:e6:f7
\tidentifier=1,a2:b3:c4:d5:e6:f7
\tlease=0x6b0a9fa0
}
{
\tip_address=192.168.64.9
\thw_address=6,2:3:0:13:8:d8
\tlease=0x7fffffff
}
{
\thw_address=1,1:1:1:1:1:1
\tlease=0x6b0a9fa0
}
{
\tip_address=192.168.64.4
\thw_address=1,ee:ee:ee:ee:ee:ee
}
"""

@MainActor private func dhcpLeaseParserTests() {
    section("DHCPLeases parser")
    let mac: [UInt8] = [0x02, 0x03, 0x00, 0x13, 0x08, 0xd8]
    equal(DHCPLeases.parseMAC("02:03:00:13:08:d8") ?? [], mac, "padded MAC")
    equal(DHCPLeases.parseMAC("2:3:0:13:8:d8") ?? [], mac, "zero-stripped MAC")
    equal(DHCPLeases.parseMAC("02-03-00-13-08-D8") ?? [], mac, "dashed upper-case MAC")
    check(DHCPLeases.parseMAC("2:3:0:13:8") == nil, "5 octets rejected")
    check(DHCPLeases.parseMAC("2:3:0:13:8:d8:1") == nil, "7 octets rejected")
    check(DHCPLeases.parseMAC("2:3:0:13:8:1d8") == nil, "3-digit octet rejected")
    check(DHCPLeases.parseMAC("2:3::13:8:d8") == nil, "empty octet rejected")
    check(DHCPLeases.parseMAC("2:3:0:13:8:zz") == nil, "non-hex rejected")
    equal(DHCPLeases.parse("{\n\tip_address=10.0.0.9\n\thw_address=1,2:3:0:13:8:d8\n}\n").first?.macAddress ?? [],
          mac, "bootpd's zero-stripped hw_address reads as the same bytes")

    let leases = DHCPLeases.parse(leaseFixture)
    equal(leases.count, 5, "blocks without ip_address skipped")
    equal(leases.first?.name ?? "", "alpine", "name field")
    equal(leases.first?.expiry ?? 0, Double(0x6b0a9f89), "lease= is absolute hex expiry (not bitPattern)")
    equal(leases[1].identifier ?? "", "ff,0:1:2:3", "ff, identifier kept verbatim")
    check(leases.last?.expiry == nil, "missing lease → nil expiry")

    let best = DHCPLeases.lease(for: mac, in: leases)
    equal(best?.ipAddress ?? "", "192.168.64.7", "duplicate MAC: newest expiry wins")
    equal(DHCPLeases.lease(for: mac, in: leases.reversed())?.ipAddress ?? "", "192.168.64.7",
          "newest expiry wins regardless of order")
    equal(leases.first { $0.ipAddress == "192.168.64.9" }?.hardwareType ?? -1, 6, "htype parsed")
    check(DHCPLeases.lease(for: mac, in: leases)?.hardwareType == 1, "htype ≠ 1 never matches")

    let tie = DHCPLeases.parse("{\n\tip_address=10.0.0.1\n\thw_address=1,1:2:3:4:5:6\n\tlease=0x10\n}\n"
        + "{\n\tip_address=10.0.0.2\n\thw_address=1,1:2:3:4:5:6\n\tlease=0x10\n}\n")
    equal(DHCPLeases.lease(for: [1, 2, 3, 4, 5, 6], in: tie)?.ipAddress ?? "", "10.0.0.1",
          "expiry tie → first in file")

    equal(DHCPLeases.parse("").count, 0, "empty text")
    equal(DHCPLeases.parse("garbage\n}\n=\n{{\n").count, 0, "garbage")
    equal(DHCPLeases.parse("{\n\tip_address=10.0.0.5\n\thw_address=1,1:2:3:4:5:6\n").count, 0,
          "unterminated block (mid-write) skipped")
    let crlf = DHCPLeases.parse("{\r\n\tip_address=10.0.0.6\r\n\thw_address=1,1:2:3:4:5:6\r\n\tlease=0x20\r\n}\r\n")
    equal(crlf.first?.ipAddress ?? "", "10.0.0.6", "CRLF tolerated")
    let eq = DHCPLeases.parse("{\n\tip_address=10.0.0.7\n\tname=a=b\n}\n")
    equal(eq.first?.name ?? "", "a=b", "value containing '=' kept whole")
    check(DHCPLeases.parse("{\n\tip_address=10.0.0.8\n\thw_address=1,1:2:3\n}\n").first?.macAddress == nil,
          "short MAC → nil, block kept")
    let live = DHCPLeases.read()
    check(live.allSatisfy { !$0.ipAddress.isEmpty }, "live /var/db/dhcpd_leases parses (\(live.count) leases)")
}

@MainActor private func dhcpLeaseStatusTests() {
    section("DHCPLeases status (live vs last known)")
    let mac: [UInt8] = [0x02, 0x03, 0x00, 0x13, 0x08, 0xd8]
    let leases = DHCPLeases.parse(leaseFixture)
    let expiry = Double(0x6b0a9f89)
    equal(DHCPLeases.baseline(for: mac, in: leases) ?? 0, expiry, "baseline = current newest expiry")
    equal(DHCPLeases.status(for: mac, in: leases, baseline: nil), .live("192.168.64.7"),
          "no prior entry → any lease is live")
    equal(DHCPLeases.status(for: mac, in: leases, baseline: expiry), .lastKnown("192.168.64.7"),
          "unchanged expiry → last known only")
    equal(DHCPLeases.status(for: mac, in: leases, baseline: expiry - 1), .live("192.168.64.7"),
          "expiry advanced past baseline → live")
    equal(DHCPLeases.status(for: [9, 9, 9, 9, 9, 9], in: leases, baseline: nil), .none, "unknown MAC → none")
    check(LeaseStatus.none.ipAddress == nil && LeaseStatus.lastKnown("1.2.3.4").ipAddress == "1.2.3.4",
          "status ipAddress")
}

/// The real watcher against a temp directory, updated exactly as bootpd does it
/// (write temp + rename, new inode each time), plus unrelated churn it must ignore.
@MainActor private func dhcpLeaseWatcherTest() {
    section("DHCPLeaseWatcher (directory source, rename updates)")
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("velox-leases-\(getpid())")
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let file = dir.appendingPathComponent("dhcpd_leases")

    let deliveries = Locked<[[DHCPLease]]>([])
    let sema = DispatchSemaphore(value: 0)
    let watcher = DHCPLeaseWatcher(filePath: file.path) { leases in
        deliveries.withLock { $0.append(leases) }
        sema.signal()
    }
    watcher.start()
    check(sema.wait(timeout: .now() + 2) == .success, "start delivers the current state")
    equal(deliveries.withLock { $0.last?.count ?? -1 }, 0, "missing file → empty list")

    func bootpdWrite(_ text: String) {
        let tmp = dir.appendingPathComponent("dhcpd_leases.tmp")
        try? text.write(to: tmp, atomically: false, encoding: .utf8)
        _ = rename(tmp.path, file.path)
    }
    func awaitIP(_ ip: String) -> Bool {
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if deliveries.withLock({ $0.last?.first?.ipAddress }) == ip { return true }
            _ = sema.wait(timeout: .now() + 0.5)
        }
        return deliveries.withLock { $0.last?.first?.ipAddress } == ip
    }
    bootpdWrite("{\n\tip_address=10.0.0.9\n\thw_address=1,1:2:3:4:5:6\n\tlease=0x30\n}\n")
    check(awaitIP("10.0.0.9"), "file created by rename → delivered")

    let before = deliveries.withLock { $0.count }
    try? "x".write(to: dir.appendingPathComponent("other"), atomically: false, encoding: .utf8)
    _ = sema.wait(timeout: .now() + 0.4)
    equal(deliveries.withLock { $0.count }, before, "unrelated directory churn ignored (stamp unchanged)")

    bootpdWrite("{\n\tip_address=10.0.0.10\n\thw_address=1,1:2:3:4:5:6\n\tlease=0x40\n}\n")
    check(awaitIP("10.0.0.10"), "second rename (new inode) still delivered — no re-arm needed")
    watcher.cancel()
}

@MainActor private func probeCPUMathTests() {
    section("VMProcessProbe CPU math")
    let a = VMProcessUsage(cpuTicks: 1_000, footprintBytes: 0, sampledAt: 10_000)
    let full = VMProcessUsage(cpuTicks: 1_000 + 24_000_000, footprintBytes: 0, sampledAt: 10_000 + 24_000_000)
    equal(VMProcessProbe.cpuPercent(from: a, to: full), 100, "one core for 1 s = 100%")
    let two = VMProcessUsage(cpuTicks: 1_000 + 48_000_000, footprintBytes: 0, sampledAt: 10_000 + 24_000_000)
    equal(VMProcessProbe.cpuPercent(from: a, to: two), 200, "two cores = 200%")
    let back = VMProcessUsage(cpuTicks: 10, footprintBytes: 0, sampledAt: 10_000 + 24_000_000)
    equal(VMProcessProbe.cpuPercent(from: a, to: back), 0, "counter went backwards → 0")
    equal(VMProcessProbe.cpuPercent(from: a, to: a), 0, "zero wall → 0")

    let key = VMProcessKey(pid: 42, startSeconds: 1_800_000_000, startMicros: 500_000)
    equal(key.startedAt.timeIntervalSince1970, 1_800_000_000.5, "start time includes micros")
    check(key != VMProcessKey(pid: 42, startSeconds: 1_800_000_001, startMicros: 500_000),
          "reused pid with a new start is a different process")
}

@MainActor private func probeOwnerClassificationTests() {
    section("VMProcessProbe owner classification")
    let h = "/Users/u"
    let ctx = VMOwnerContext(home: h + "/",
                             veloxEngineDisks: [h + "/.velox/root.img", h + "/.velox/data.img",
                                                h + "/.velox/workspaces/ab12cd34/data.img",
                                                "/Volumes/Ext/Work/data.img"])
    func owner(_ files: [VMOpenFile]) -> VMOwner { VMProcessProbe.classify(files: files, context: ctx) }
    func rw(_ p: String) -> VMOpenFile { VMOpenFile(path: p, writable: true) }
    func ro(_ p: String) -> VMOpenFile { VMOpenFile(path: p, writable: false) }

    check(VMProcessProbe.isVZService(path: "/System/Library/Frameworks/Virtualization.framework/Versions/A/XPCServices"
        + "/com.apple.Virtualization.VirtualMachine.xpc/Contents/MacOS/com.apple.Virtualization.VirtualMachine"),
          "VZ service path matched by suffix")
    check(!VMProcessProbe.isVZService(path: "/usr/bin/com.apple.Virtualization.VirtualMachine"),
          "bare binary name is not the service")

    equal(owner([ro(h + "/.velox/kernel"), VMOpenFile(path: "/Users", writable: false, isDirectory: true),
                 ro(h + "/.velox/root.img"), rw(h + "/.velox/data.img")]), .veloxEngine, "engine (observed live)")
    equal(owner([rw(h + "/.velox/workspaces/ab12cd34/data.img")]), .veloxEngine, "engine on a workspace disk")
    equal(owner([rw("/Volumes/Ext/Work/data.img")]), .veloxEngine, "engine on a relocated workspace disk")
    equal(owner([rw("/Volumes/Ext/Other/data.img")]), .unknown, "unrelated data.img is not Velox")
    equal(owner([rw(h + "/.velox/workspaces/99999999/data.img")]), .unknown,
          "only the listed disks are the engine's, never a composed path")
    equal(VMOwner.veloxEngine.label(), VMConfiguration.engineDisplayLabel, "engine label is the engine's VZ label")
    equal(owner([ro(h + "/.velox/cache/images/alpine.iso"), rw(h + "/VMs/Linux.veloxvm/Disks/main.img")]),
          .veloxMachine(bundlePath: h + "/VMs/Linux.veloxvm"), "Velox VM: bundle path extracted")
    equal(owner([rw(h + "/Library/Containers/com.utmapp.UTM/Data/Documents/Deb.utm/Data/disk.qcow2")]), .utm, "UTM")
    equal(owner([rw("/Volumes/X/Win.utm/Data/a.img")]), .utm, "UTM bundle elsewhere")
    equal(owner([rw(h + "/.tart/vms/sonoma/disk.img")]), .tart, "Tart default home")
    let tartCtx = VMOwnerContext(home: h, tartHome: "/Volumes/T/tart")
    equal(VMProcessProbe.classify(files: [rw("/Volumes/T/tart/vms/a/disk.img")], context: tartCtx), .tart,
          "Tart honours TART_HOME")
    equal(VMProcessProbe.classify(files: [rw(h + "/.tart/vms/a/disk.img")], context: tartCtx), .unknown,
          "relocated TART_HOME: ~/.tart no longer Tart")
    equal(owner([rw(h + "/VirtualBuddy/mac.vbvm/Disk.img")]), .virtualBuddy, "VirtualBuddy")
    equal(owner([rw(h + "/Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw")]), .dockerDesktop,
          "Docker Desktop (VZ VMM)")
    equal(owner([rw(h + "/Library/Group Containers/HUAQ24HBR6.dev.orbstack/data/data.img")]), .orbStack, "OrbStack")
    equal(owner([rw(h + "/.lima/default/diffdisk")]), .lima, "Lima")
    equal(owner([rw(h + "/.colima/_lima/colima/diffdisk")]), .lima, "Colima")
    equal(owner([]), .unknown, "no files (other user) → unknown")
    equal(owner([VMOpenFile(path: h + "/.tart/shared", writable: false, isDirectory: true),
                 rw(h + "/VMs/x.vbvm/Disk.img")]), .virtualBuddy, "own disk beats a shared folder")
    check(owner([rw(h + "/.velox/data.img")]).isVelox && !VMOwner.utm.isVelox, "isVelox")
    equal(VMOwner.unknown.label(creator: "Foo"), "Other: Foo", "unknown labelled by creator (display only)")
    equal(VMOwner.unknown.label(creator: " "), "Other", "blank creator ignored")
    equal(VMOwner.tart.label(creator: "UTM"), "Tart", "creator never overrides a path verdict")
}

@MainActor private func classificationSettleTests() {
    section("VMClassificationSettle (young unknown VZ process)")
    let now = Date(timeIntervalSince1970: 1_800_000_100)
    func proc(age: TimeInterval, owner: VMOwner = .unknown, other: Bool = false, pid: pid_t = 7) -> VMProcess {
        let start = now.timeIntervalSince1970 - age
        let key = VMProcessKey(pid: pid, startSeconds: Int(start.rounded(.down)),
                               startMicros: Int((start - start.rounded(.down)) * 1_000_000))
        return VMProcess(key: key, isOtherUser: other, files: [], owner: owner)
    }
    typealias S = VMClassificationSettle
    check(S.isPending(proc(age: 0.1), now: now), "just-launched unknown is pending, not Other")
    check(!S.isPending(proc(age: S.window + 1), now: now), "unknown past the window is shown as Other")
    check(!S.isPending(proc(age: 0.1, owner: .veloxEngine), now: now), "classified is never pending")
    check(!S.isPending(proc(age: 0.1, other: true), now: now), "another user's (no fds) is never pending")
    equal(S.checkpoints.first, 0.25, "backoff starts at 0.25 s")
    check(zip(S.checkpoints, S.checkpoints.dropFirst()).allSatisfy { $1 > $0 && $1 - $0 <= 8 },
          "checkpoints rise, steps capped at 8 s")
    check((S.checkpoints.last ?? 0) > S.window, "last checkpoint ages the process out")
    check(S.nextDelay([], now: now) == nil, "nothing pending → no re-discovery")
    check(S.nextDelay([proc(age: S.window + 1), proc(age: 0, owner: .utm)], now: now) == nil,
          "aged-out and classified → no re-discovery")
    check(abs((S.nextDelay([proc(age: 0)], now: now) ?? 0) - 0.25) < 0.01, "first retry 0.25 s after launch")
    check(abs((S.nextDelay([proc(age: 0.3)], now: now) ?? 0) - 0.45) < 0.01, "second retry at age 0.75 s")
    check(abs((S.nextDelay([proc(age: 20, pid: 1), proc(age: 0.1, pid: 2)], now: now) ?? 0) - 0.15) < 0.01,
          "a new arrival gets the fast start while an older one is on its slow tail")
    let tail = S.nextDelay([proc(age: S.window - 0.5)], now: now) ?? 0
    check(tail > 0.5 && tail <= 0.7, "final retry lands just past the window (\(tail) s)")
    // Walk one process through: every re-discovery lands, the window ends it.
    var age: TimeInterval = 0, tries = 0
    while let d = S.nextDelay([proc(age: age)], now: now), tries < 50 { age += d; tries += 1 }
    check(tries <= 10 && age > S.window, "bounded: \(tries) re-discoveries, ends at \(age) s")
}

@MainActor private func probeLiveTests() {
    section("VMProcessProbe live (this process + a child)")
    let me = getpid()
    let ident = VMProcessProbe.identity(me)
    check(ident?.1 == getuid(), "identity: own uid")
    check(ident.map { abs($0.0.startedAt.timeIntervalSinceNow) < 3600 * 24 } ?? false, "identity: plausible start")
    check(VMProcessProbe.identity(1) != nil, "identity answers for another user's process (launchd)")
    check(VMProcessProbe.usage(1) == nil, "usage refused for another user's process")
    if let u = VMProcessProbe.usage(me) {
        check(u.footprintBytes > 0 && u.cpuTicks > 0, "usage: own footprint + CPU")
    } else {
        check(false, "usage: own process readable")
    }

    let t0 = Date()
    let found = VMProcessProbe.discover()
    print("  ..  discover: \(found.count) VZ processes in \(Int(Date().timeIntervalSince(t0) * 1000)) ms: "
          + found.map { "\($0.pid) \($0.owner.label())" }.joined(separator: ", "))
    check(found.allSatisfy { !$0.isOtherUser || $0.files.isEmpty }, "other users' rows carry no files")
    check(found.allSatisfy { p in VMProcessProbe.identity(p.pid).map { $0.0 == p.key } ?? true },
          "the process-table key matches the per-pid identity")
    let again = VMProcessProbe.discover(previous: Dictionary(found.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a }))
    check(again.allSatisfy { p in found.first { $0.key == p.key }.map { $0 == p } ?? true },
          "rediscovery reuses known processes")

    // Exit source on a live child, then on an already-reaped pid.
    let queue = DispatchQueue(label: "velox-selftest.exit")
    let child = Process()
    child.executableURL = URL(fileURLWithPath: "/bin/sleep")
    child.arguments = ["0.3"]
    guard (try? child.run()) != nil, let (key, _) = VMProcessProbe.identity(child.processIdentifier) else {
        check(false, "spawn child")
        return
    }
    check(VMProcessProbe.isAlive(key), "child alive")
    let fired = DispatchSemaphore(value: 0)
    let watch = VMProcessProbe.watchExit(key, queue: queue) { _ in fired.signal() }
    check(fired.wait(timeout: .now() + 3) == .success, "exit source fires for the child")
    _ = watch
    child.waitUntilExit()
    check(!VMProcessProbe.isAlive(key), "child gone")
    let late = DispatchSemaphore(value: 0)
    let lateWatch = VMProcessProbe.watchExit(key, queue: queue) { _ in late.signal() }
    check(late.wait(timeout: .now() + 1) == .success, "watch armed on a dead pid reports at once")
    lateWatch.cancel()
}
