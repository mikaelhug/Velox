import Foundation
import Virtualization
import VeloxCore

// Shared helpers extracted for the Virtual Machines feature (one mechanism per job, §10), and
// the pin that the engine's own VM configuration did not change while they were extracted.

@MainActor func runCoreHelpersTests() {
    engineAttachmentPinTest()
    sharedDeviceHelperTests()
    storageHelperTests()
    pathAndLockHelperTests()
    downloaderTests()
    percentThrottleTests()
    updaterRefusalTests()
    processExitWatchTests()
}

/// One `KERN_PROC_PID` reader behind both start-time APIs (§10), and the watch's state
/// confined to a serial queue even when the caller's queue (the default) is concurrent.
@MainActor private func processExitWatchTests() {
    section("ProcessExitWatch")
    for pid in [getpid(), pid_t(1)] {
        let ident = VMProcessProbe.identity(pid)
        check(ident != nil && ident?.0.startTime == ProcessStartTime.of(pid),
              "identity and ProcessStartTime.of agree (pid \(pid))")
    }
    check(ProcessStartTime.of(999_999) == nil && VMProcessProbe.identity(999_999) == nil,
          "a gone pid: both nil")
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../Sources").standardizedFileURL
    func source(_ rel: String) -> String {
        (try? String(contentsOf: root.appendingPathComponent(rel), encoding: .utf8)) ?? ""
    }
    let watchSrc = source("VeloxCore/Support/ProcessExitWatch.swift")
    let probeSrc = source("VeloxCore/Machines/VMProcessProbe.swift")
    check(!watchSrc.isEmpty && !probeSrc.isEmpty, "sources readable")
    check(watchSrc.components(separatedBy: "KERN_PROC_PID, pid]").count == 2
          && !probeSrc.contains("KERN_PROC_PID]"), "one KERN_PROC_PID reader")
    check(watchSrc.contains("target: queue)"), "watch state runs on a private serial queue")

    // Many watches on the default (concurrent) queue, each armed on a pid that is already gone
    // and cancelled at once: no handler may run twice.
    let n = 200
    let counts = Locked([Int](repeating: 0, count: n))
    var watches: [ProcessExitWatch] = []
    for i in 0..<n {
        let w = ProcessExitWatch.watch(pid: 999_999) { counts.withLock { $0[i] += 1 } }
        if i % 2 == 0 { w.cancel() }
        watches.append(w)
    }
    var waited = 0
    while waited < 40, counts.withLock({ c in (0..<n).contains { $0 % 2 == 1 && c[$0] == 0 } }) {
        usleep(25_000); waited += 1
    }
    let c = counts.withLock { $0 }
    check(c.allSatisfy { $0 <= 1 }, "each handler runs at most once")
    check((0..<n).allSatisfy { $0 % 2 == 0 || c[$0] == 1 }, "uncancelled watches on a gone pid fire")

    // A handler on a serial caller queue still runs there.
    let callerQueue = DispatchQueue(label: "selftest.exitwatch.caller")
    let key = DispatchSpecificKey<Bool>()
    callerQueue.setSpecific(key: key, value: true)
    let onCaller = Locked<Bool?>(nil)
    let w = ProcessExitWatch.watch(pid: 999_999, queue: callerQueue) {
        onCaller.withLock { $0 = DispatchQueue.getSpecific(key: key) == true }
    }
    waited = 0
    while waited < 40, onCaller.withLock({ $0 }) == nil { usleep(25_000); waited += 1 }
    check(onCaller.withLock { $0 } == true, "handler runs on (a queue targeting) the caller's queue")
    _ = w
    watches.removeAll()
}

@MainActor private func updaterRefusalTests() {
    section("Updater CLI apply refusal")
    equal(Updater.cliApplyRefusal(appRunning: true, veloxVMRunning: true),
          "Velox is running. Update from the app.", "the app wins")
    equal(Updater.cliApplyRefusal(appRunning: false, veloxVMRunning: true),
          "Velox VMs are running. Shut them down first.", "running VMs refuse")
    equal(Updater.cliApplyRefusal(appRunning: false, veloxVMRunning: false), nil, "nothing running: allowed")
}

@MainActor private func percentThrottleTests() {
    section("PercentThrottle")
    var t = PercentThrottle()
    equal(t.step(0), 0, "first value reports")
    check(t.step(0.004) == nil, "same whole percent: nothing")
    equal(t.step(0.017), 0.01, "a new percent reports, rounded down")
    check(t.step(0.019) == nil, "…once")
    equal(t.step(1.5), 1, "clamped to 1")
    check(t.step(1) == nil, "100 % reports once")
}

// MARK: - Engine VM configuration pin

/// The engine's devices, attachment by attachment: §7 says the data disk is raw `.cached` +
/// `.fsync` and read-write, the root is read-only `.cached` + `.none`, in that order. Any
/// drift here (a refactor of the shared helpers, a "faster" mode) fails loudly.
@MainActor private func engineAttachmentPinTest() {
    section("VMConfiguration engine attachments (pinned)")
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent("velox-pin-\(getpid())")
    try? fm.createDirectory(at: base, withIntermediateDirectories: true)
    // build() reads/mints the MAC under Paths.root — keep it off the real ~/.velox.
    setenv("VELOX_HOME", base.path, 1)
    defer { unsetenv("VELOX_HOME"); try? fm.removeItem(at: base) }

    let kernel = base.appendingPathComponent("kernel")
    let root = base.appendingPathComponent("root.img")
    let data = base.appendingPathComponent("data.img")
    fm.createFile(atPath: kernel.path, contents: Data(repeating: 0, count: 4096))
    try? Storage.createBlankDisk(at: root, bytes: 1 << 20)
    try? Storage.createBlankDisk(at: data, bytes: 1 << 20)
    let image = GuestImage(kernelURL: kernel, rootDiskURL: root, kernelCommandLine: "console=hvc0")
    let sink = FileHandle(forWritingAtPath: "/dev/null")
    defer { try? sink?.close() }

    // `assemble` is build() minus validate(): validate() needs the virtualization entitlement,
    // and CI runs this binary unsigned (release.yml / version-watch.yml `swift run`). The
    // signed run additionally proves the same configuration validates (below).
    let config: VZVirtualMachineConfiguration
    do {
        config = try VMConfiguration.assemble(image: image, dataDisk: data,
                                              resources: .init(cpuCount: 2, memoryBytes: 2 << 30),
                                              extraShares: [], consoleOutput: sink,
                                              nestedVirtualization: false)
    } catch {
        check(false, "engine configuration assembles: \(error)"); return
    }
    equal(config.label, "Docker Engine", "engine VM label (Activity Monitor, S4)")
    let disks = config.storageDevices.compactMap {
        ($0 as? VZVirtioBlockDeviceConfiguration)?.attachment as? VZDiskImageStorageDeviceAttachment
    }
    equal(config.storageDevices.count, 2, "two block devices: /dev/vda root, /dev/vdb data")
    equal(disks.count, 2, "both are virtio-blk disk-image attachments")
    if disks.count == 2 {
        equal(disks[0].url.standardizedFileURL, root.standardizedFileURL, "vda is the erofs root")
        check(disks[0].isReadOnly, "root: read-only")
        check(disks[0].cachingMode == .cached, "root: .cached")
        check(disks[0].synchronizationMode == .none, "root: .none sync (no writes)")
        equal(disks[1].url.standardizedFileURL, data.standardizedFileURL, "vdb is the data disk")
        check(!disks[1].isReadOnly, "data: read-write")
        check(disks[1].cachingMode == .cached, "data: .cached")
        check(disks[1].synchronizationMode == .fsync, "data: .fsync — NEVER .none (§7)")
    }
    let nics = config.networkDevices
    equal(nics.count, 1, "one NIC")
    check(nics.first?.attachment is VZNATNetworkDeviceAttachment, "NIC rides VZNAT")
    equal(nics.first?.macAddress.string,
          VMConfiguration.stableMACAddress(at: Paths.macAddress).string, "NIC carries the stable MAC")
    equal(config.socketDevices.count, 1, "one vsock device")
    equal(config.entropyDevices.count, 1, "one entropy device")
    equal(config.memoryBalloonDevices.count, 0, "no balloon: Resource Saver naps (macOS 27 balloon frees nothing)")
    equal(config.cpuCount, 2, "requested vCPUs")
    equal(config.memorySize, UInt64(2 << 30), "requested RAM")
    let tags = config.directorySharingDevices.compactMap { ($0 as? VZVirtioFileSystemDeviceConfiguration)?.tag }
    check(tags.first == "vlxusers", "the /Users share comes first")
    if VZLinuxRosettaDirectoryShare.availability == .installed {
        check(tags.contains("rosetta"), "Rosetta share present where installed")
    }

    // Without a data disk the engine still boots its root alone (first-run path).
    let rootOnly = try? VMConfiguration.assemble(image: image, dataDisk: nil,
                                                 resources: .init(cpuCount: 2, memoryBytes: 2 << 30),
                                                 extraShares: [], consoleOutput: sink,
                                                 nestedVirtualization: false)
    equal(rootOnly?.storageDevices.count, 1, "no data disk ⇒ root only")

    // build() = assemble() + validate(). Signed (build.sh codesigns), it must validate; an
    // unsigned binary can't (no virtualization entitlement) — skip rather than go red in CI.
    do {
        _ = try VMConfiguration.build(image: image, dataDisk: data,
                                      resources: .init(cpuCount: 2, memoryBytes: 2 << 30),
                                      consoleOutput: sink)
        check(true, "engine configuration validates (signed binary)")
    } catch let error as VeloxError where "\(error)".contains("com.apple.security.virtualization") {
        print("  SKIP validate(): binary unsigned, no virtualization entitlement")
    } catch {
        check(false, "engine configuration validates: \(error)")
    }
}

// MARK: - Shared device helpers

@MainActor private func sharedDeviceHelperTests() {
    section("VMConfiguration shared helpers")
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent("velox-dev-\(getpid())")
    try? fm.createDirectory(at: base, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: base) }
    let disk = base.appendingPathComponent("disk.img")
    try? Storage.createBlankDisk(at: disk, bytes: 1 << 20)

    if let a = try? VMConfiguration.durableDiskAttachment(url: disk) {
        check(!a.isReadOnly && a.cachingMode == .cached && a.synchronizationMode == .fsync,
              "durableDiskAttachment: read-write, .cached, .fsync")
    } else { check(false, "durableDiskAttachment opens a raw image") }
    if let a = try? VMConfiguration.readOnlyImageAttachment(url: disk) {
        check(a.isReadOnly && a.cachingMode == .cached && a.synchronizationMode == .none,
              "readOnlyImageAttachment: read-only, .cached, .none")
    } else { check(false, "readOnlyImageAttachment opens an image") }

    let minCPU = VZVirtualMachineConfiguration.minimumAllowedCPUCount
    let maxCPU = VZVirtualMachineConfiguration.maximumAllowedCPUCount
    equal(VMConfiguration.clampCPUCount(0), minCPU, "CPU clamps up to the minimum")
    equal(VMConfiguration.clampCPUCount(10_000), maxCPU, "CPU clamps down to the maximum")
    equal(VMConfiguration.clampMemory(0), VZVirtualMachineConfiguration.minimumAllowedMemorySize,
          "RAM clamps up to the minimum")
    equal(VMConfiguration.clampMemory(.max), VZVirtualMachineConfiguration.maximumAllowedMemorySize,
          "RAM clamps down to the maximum")
    equal(VMConfiguration.clampMemory(4 << 30), UInt64(4 << 30), "in-range RAM is untouched")

    check(VMConfiguration.validMAC(" 02:11:22:33:44:55\n") != nil, "locally administered unicast MAC accepted")
    check(VMConfiguration.validMAC("00:11:22:33:44:55") == nil, "a vendor (globally administered) MAC is refused")
    check(VMConfiguration.validMAC("03:11:22:33:44:55") == nil, "a multicast MAC is refused")
    check(VMConfiguration.validMAC("nope") == nil, "garbage is refused")

    let rosetta = VMConfiguration.rosettaShareDevice()
    check((rosetta != nil) == (VZLinuxRosettaDirectoryShare.availability == .installed),
          "rosettaShareDevice exists exactly where Rosetta is installed")
}

// MARK: - Storage

@MainActor private func storageHelperTests() {
    section("Storage shared disk helpers")
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent("velox-sh-\(getpid())")
    defer { try? fm.removeItem(at: base) }

    let disk = base.appendingPathComponent("nested/disk.img")
    do { try Storage.createBlankDisk(at: disk, bytes: 64 << 20) }
    catch { check(false, "createBlankDisk: \(error)") }
    equal(logicalBytes(disk), 64 << 20, "createBlankDisk: requested size, folder created")
    check(allocBytes(disk) < (1 << 20), "createBlankDisk: sparse")
    var refused = false
    do { try Storage.createBlankDisk(at: disk, bytes: 1 << 20) } catch { refused = true }
    check(refused, "createBlankDisk refuses to replace an existing file")
    equal(logicalBytes(disk), 64 << 20, "…and leaves it untouched")

    equal((try? Storage.growDisk(at: disk, toBytes: 128 << 20)) ?? nil, UInt64(64 << 20),
          "growDisk grows and reports the old size")
    // stat, not `logicalBytes`: a URL caches its resource values, so it would still say 64 MiB.
    func size(_ url: URL) -> Int { (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? -1 }
    equal(size(disk), 128 << 20, "…to the new size")
    equal((try? Storage.growDisk(at: disk, toBytes: 32 << 20)) ?? nil, nil as UInt64?,
          "growDisk never shrinks")
    equal(size(disk), 128 << 20, "…the size is unchanged")
    var threw = false
    do { try Storage.growDisk(at: base.appendingPathComponent("missing.img"), toBytes: 1) } catch { threw = true }
    check(threw, "growDisk on a missing disk throws (never creates one)")

    check(Storage.volumeSupportsCloning(base), "the temp volume (APFS) supports clones")
    check(Storage.volumeSupportsCloning(base.appendingPathComponent("not/yet/here.img")),
          "…probed via the nearest existing folder")
    check(!Storage.volumeSupportsCloning(URL(fileURLWithPath: "/dev")), "devfs does not")

    let clone = base.appendingPathComponent("clone.img")
    do { try Storage.cloneDataDisk(from: disk, to: clone, requireClone: true) }
    catch { check(false, "requireClone on APFS succeeds: \(error)") }
    equal(logicalBytes(clone), 128 << 20, "required clone has the source's size")
    var message = ""
    do { try Storage.cloneDataDisk(from: base.appendingPathComponent("nope.img"), to: clone) }
    catch { message = error.localizedDescription }
    check(message.hasPrefix("Source disk not found"), "clone errors are neutral (no workspace wording)")
}

// MARK: - Paths, errors, locks

@MainActor private func pathAndLockHelperTests() {
    section("Paths / VeloxError / InstanceLock shared helpers")
    let root = Paths.root.path
    check(Paths.machines.path.hasPrefix(root) && Paths.machines.lastPathComponent == "machines",
          "Paths.machines under ~/.velox")
    equal(Paths.machineManifest.lastPathComponent, "machines.json", "machine manifest name")
    equal(Paths.machineLock.lastPathComponent, "machines.lock", "machine manifest lock name")
    check(Paths.machineLock != Paths.engineLock && Paths.machineLock != Paths.workspaceLock,
          "the machine lock is its own lock")
    check(Paths.ipswCache.path.hasSuffix("/cache/ipsw"), "IPSW cache path")

    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent("velox-ph-\(getpid())")
    try? fm.createDirectory(at: base.appendingPathComponent("real"), withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: base) }
    try? fm.createSymbolicLink(at: base.appendingPathComponent("link"),
                               withDestinationURL: base.appendingPathComponent("real"))
    equal(Paths.comparablePath(base.appendingPathComponent("link/a/b.img")),
          Paths.comparablePath(base.appendingPathComponent("real/a/b.img")),
          "comparablePath resolves a symlinked folder even when the file doesn't exist yet")
    let file = base.appendingPathComponent("real/f")
    fm.createFile(atPath: file.path, contents: Data([1]))
    try? fm.linkItem(at: file, to: base.appendingPathComponent("hard"))
    check(Paths.fileIdentity(file) != nil, "fileIdentity of an existing file")
    equal(Paths.fileIdentity(file), Paths.fileIdentity(base.appendingPathComponent("hard")),
          "a hard link has the same identity")
    check(Paths.fileIdentity(base.appendingPathComponent("absent")) == nil, "absent file ⇒ nil")

    let lockURL = base.appendingPathComponent("run.lock")
    let held = try? InstanceLock(at: lockURL, busy: .machineInUse("Ubuntu"))
    check(held != nil, "InstanceLock(at:busy:) acquires a free lock")
    var busyText = ""
    do { _ = try InstanceLock(at: lockURL, busy: .machineInUse("Ubuntu")) }
    catch { busyText = error.localizedDescription }
    check(busyText.contains("Ubuntu"), "a held lock throws the caller's busy error")
    var engineBusy = false
    do { _ = try InstanceLock(at: lockURL) }
    catch VeloxError.engineAlreadyRunning { engineBusy = true } catch {}
    check(engineBusy, "the default busy error is still engineAlreadyRunning")
    held?.release()
    check((try? InstanceLock(at: lockURL, busy: .machineInUse("Ubuntu"))) != nil, "released ⇒ re-acquirable")

    for e: VeloxError in [.machine("x"), .machineManifestUnreadable("bad json"),
                          .machineInUse("Ubuntu"), .machineDiskMissing(lockURL)] {
        check(!e.description.isEmpty && e.localizedDescription == e.description,
              "VeloxError.\(e) has a readable message")
    }
}

// MARK: - Downloader

/// A minimal loopback HTTP/1.1 server: one fixed body with a strong ETag, honouring
/// `Range: bytes=N-` only when `If-Range` matches (exactly as a CDN does). Records the
/// Range header of every request so the test can tell a resume from a restart.
private final class TinyHTTPServer: @unchecked Sendable {
    let body: Data
    let etag = "\"velox-test-1\""
    let port: UInt16
    let ranges = Locked<[String]>([])
    private let fd: Int32

    init?(body: Data) {
        self.body = body
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { return nil }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard ok, listen(sock, 8) == 0 else { close(sock); return nil }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(sock, $0, &len) }
        }
        fd = sock
        port = UInt16(bigEndian: bound.sin_port)
        let thread = Thread { [self] in serve() }
        thread.start()
    }

    func stop() { shutdown(fd, SHUT_RDWR); close(fd) }

    private func serve() {
        while true {
            let c = accept(fd, nil, nil)
            guard c >= 0 else { return }
            var request = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            while !(request.range(of: Data("\r\n\r\n".utf8)) != nil) {
                let n = read(c, &buf, buf.count)
                if n <= 0 { break }
                request.append(buf, count: n)
            }
            let text = String(decoding: request, as: UTF8.self)
            let lines = text.components(separatedBy: "\r\n")
            func header(_ name: String) -> String? {
                lines.first { $0.lowercased().hasPrefix(name.lowercased() + ":") }
                    .map { String($0.dropFirst(name.count + 1)).trimmingCharacters(in: .whitespaces) }
            }
            let path = lines.first?.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
            ranges.withLock { $0.append(header("Range") ?? "") }
            var head: String
            var payload = Data()
            if path != "/file" {
                head = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n"
            } else if let range = header("Range"), range.hasPrefix("bytes="), header("If-Range") == etag,
                      let start = Int(range.dropFirst(6).dropLast()), start < body.count {
                payload = body.subdata(in: start..<body.count)
                head = "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes \(start)-\(body.count - 1)/\(body.count)\r\n"
                    + "Content-Length: \(payload.count)\r\nETag: \(etag)\r\n"
            } else {
                payload = body
                head = "HTTP/1.1 200 OK\r\nContent-Length: \(payload.count)\r\nETag: \(etag)\r\n"
            }
            let out = Data((head + "Connection: close\r\n\r\n").utf8) + payload
            out.withUnsafeBytes { raw in
                var off = 0
                while off < raw.count {
                    let n = write(c, raw.baseAddress! + off, raw.count - off)
                    if n <= 0 { break }
                    off += n
                }
            }
            close(c)
        }
    }
}

@MainActor private func downloaderTests() {
    section("Downloader (loopback HTTP, resume)")
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent("velox-dl-\(getpid())")
    try? fm.createDirectory(at: base, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: base) }

    var body = Data(count: 3 << 20)
    for i in 0..<body.count { body[i] = UInt8(truncatingIfNeeded: i &* 31 &+ (i >> 8)) }
    guard let server = TinyHTTPServer(body: body) else { check(false, "loopback server starts"); return }
    defer { server.stop() }
    let url = URL(string: "http://127.0.0.1:\(server.port)/file")!
    let dest = base.appendingPathComponent("file.bin")
    let partial = Downloader.partialURL(for: dest)
    let validator = Downloader.validatorURL(for: dest)
    equal(validator.lastPathComponent, "file.bin.partial.validator", "validator sits beside the partial")
    for file in [dest, partial, validator] {
        equal(Downloader.owner(of: file), dest, "\(file.lastPathComponent) belongs to dest")
    }
    equal(Downloader.owner(of: dest.appendingPathExtension("lock")), nil, "a lock file has no owner")

    // Fresh download.
    check(Downloader.downloadBlocking(from: url, to: dest, userAgent: "velox-selftest") == nil,
          "fresh download succeeds")
    check((try? Data(contentsOf: dest)) == body, "…byte-exact")
    check(!fm.fileExists(atPath: partial.path) && !fm.fileExists(atPath: validator.path),
          "…and leaves no partial or validator behind")
    equal(server.ranges.value.last, "", "…without a Range request")

    // Resume: half the bytes already on disk with the server's validator.
    try? fm.removeItem(at: dest)
    fm.createFile(atPath: partial.path, contents: body.prefix(1 << 20))
    try? server.etag.write(to: validator, atomically: true, encoding: .utf8)
    check(Downloader.downloadBlocking(from: url, to: dest, userAgent: "velox-selftest") == nil,
          "resumed download succeeds")
    equal(server.ranges.value.last, "bytes=\(1 << 20)-", "…asking only for the missing bytes")
    check((try? Data(contentsOf: dest)) == body, "…and the result is byte-exact")

    // Stale partial (the file changed: validator mismatch) ⇒ full restart, never a splice.
    try? fm.removeItem(at: dest)
    fm.createFile(atPath: partial.path, contents: Data(repeating: 0xEE, count: 1 << 20))
    try? "\"some-older-file\"".write(to: validator, atomically: true, encoding: .utf8)
    check(Downloader.downloadBlocking(from: url, to: dest, userAgent: "velox-selftest") == nil,
          "stale partial download succeeds")
    check((try? Data(contentsOf: dest)) == body, "…from scratch: the stale bytes are not spliced in")

    // Partial bytes with no validator can't be trusted: restart without a Range.
    try? fm.removeItem(at: dest)
    fm.createFile(atPath: partial.path, contents: Data(repeating: 0xEE, count: 1 << 20))
    _ = Downloader.downloadBlocking(from: url, to: dest, userAgent: "velox-selftest")
    equal(server.ranges.value.last, "", "no validator ⇒ no Range request")
    check((try? Data(contentsOf: dest)) == body, "…and a byte-exact result")

    // HTTP error: throws, and never leaves a file at dest.
    let missing = base.appendingPathComponent("missing.bin")
    let failure = Downloader.downloadBlocking(from: URL(string: "http://127.0.0.1:\(server.port)/nope")!,
                                              to: missing, userAgent: "velox-selftest")
    check(failure?.localizedDescription == "File not available.", "a 404 is reported")
    check(!fm.fileExists(atPath: missing.path), "…and nothing appears at dest")

    // One writer per dest: while `<dest>.lock` is held (another download), a second call fails
    // at once and leaves the first one's partial file alone.
    try? fm.removeItem(at: dest)
    fm.createFile(atPath: partial.path, contents: body.prefix(1 << 20))
    let lockFD = open(dest.path + ".lock", O_RDONLY | O_CREAT | O_CLOEXEC, 0o644)
    check(lockFD >= 0 && flock(lockFD, LOCK_EX | LOCK_NB) == 0, "test holds the download lock")
    let requests = server.ranges.value.count
    let busy = Downloader.downloadBlocking(from: url, to: dest, userAgent: "velox-selftest")
    equal(busy?.localizedDescription, "Already downloading.", "a concurrent download to one dest is refused")
    equal(server.ranges.value.count, requests, "…without a request")
    equal((try? Data(contentsOf: partial))?.count, 1 << 20, "…and the partial file is untouched")
    flock(lockFD, LOCK_UN); close(lockFD)
    check(Downloader.downloadBlocking(from: url, to: dest, userAgent: "velox-selftest") == nil,
          "…and succeeds once the lock is free")
}
