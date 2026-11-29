import Darwin
import Foundation

// Unprivileged observation of Virtualization.framework VM processes — Velox's own and other
// apps' (UTM, Tart, …) — with public libproc + sysctl only: no root, no Endpoint Security
// (spike S4). Every VZ VM runs in its own `com.apple.Virtualization.VirtualMachine` XPC
// process, always parented to launchd (ppid 1), so the creating app can't be found from the
// process tree; the OWNER comes from the files the process holds open.
//
// Cost model: a per-pid scan was 6–11 ms (~600 processes), an fd scan 0.07–0.19 ms per
// process, an rusage read negligible. So: `discover` reads the process table in one sysctl on
// an EVENT (the caller's KVO on `NSWorkspace.shared.runningApplications`, pane appear), resolves
// paths only for `p_comm` candidates and fd-scans only processes it hasn't classified yet; `usage` is the
// per-tick read; `watchExit` makes a VM's exit an event (§8).
//
// Gotchas this file encodes:
// - CPU and wall are both Mach ticks: compare them only with each other.
// - Memory is `ri_phys_footprint` (Activity Monitor's Memory column), never RSS.
// - Pids are reused: a process is keyed by (pid, start time).
// - Uptime comes from the wall-clock start time, not `ri_proc_start_abstime`, which stops
//   while the Mac sleeps.
// - Other users' VMs are listed (path is visible) but can't be measured (EPERM).

/// A VM process's identity: the pid alone is reused by the kernel.
public struct VMProcessKey: Hashable, Sendable {
    public let pid: pid_t
    public let startSeconds: Int
    public let startMicros: Int

    public init(pid: pid_t, startSeconds: Int, startMicros: Int) {
        self.pid = pid
        self.startSeconds = startSeconds
        self.startMicros = startMicros
    }

    /// The start-time half of the identity, as `ProcessExitWatch` checks it.
    public var startTime: ProcessStartTime { ProcessStartTime(seconds: startSeconds, micros: startMicros) }

    /// Wall-clock start: the right base for uptime (it includes time the Mac slept).
    public var startedAt: Date {
        Date(timeIntervalSince1970: Double(startSeconds) + Double(startMicros) / 1_000_000)
    }
}

/// One vnode a VM process holds open: disks, ISO, NVRAM, serial log, kernel/initrd, and the
/// VirtioFS share roots (as directories).
public struct VMOpenFile: Equatable, Sendable {
    public var path: String
    /// Opened for writing (`FWRITE`): tells a VM's disks apart from read-only media.
    public var writable: Bool
    public var isDirectory: Bool

    public init(path: String, writable: Bool, isDirectory: Bool = false) {
        self.path = path
        self.writable = writable
        self.isDirectory = isDirectory
    }
}

/// Who created a VM, judged by its open paths. Third-party layouts come from their docs and
/// source (S4 §8); only the Velox ones were observed live.
public enum VMOwner: Equatable, Hashable, Sendable {
    /// Velox's Docker engine VM (one of `VMOwnerContext.veloxEngineDisks`).
    case veloxEngine
    /// A Velox VM; `bundlePath` is its `.veloxvm` package, for matching a session.
    case veloxMachine(bundlePath: String)
    case utm
    case tart
    case virtualBuddy
    case dockerDesktop
    case orbStack
    case lima
    case unknown

    public var isVelox: Bool {
        switch self {
        case .veloxEngine, .veloxMachine: return true
        default: return false
        }
    }

    /// Short display label. `creator` is the display-only creator name from
    /// `NSRunningApplication.localizedName` ("Virtual Machine Service for <creator>") — a
    /// localized string, so it may label an unknown owner but never decides one.
    public func label(creator: String? = nil) -> String {
        switch self {
        case .veloxEngine: return VMConfiguration.engineDisplayLabel
        case .veloxMachine: return "Velox"
        case .utm: return "UTM"
        case .tart: return "Tart"
        case .virtualBuddy: return "VirtualBuddy"
        case .dockerDesktop: return "Docker Desktop"
        case .orbStack: return "OrbStack"
        case .lima: return "Lima"
        case .unknown:
            if let c = creator?.trimmingCharacters(in: .whitespaces), !c.isEmpty {
                return "Other: \(c)"
            }
            return "Other"
        }
    }
}

/// Where the known owners keep their VMs on THIS Mac. A value type so classification is a pure
/// function; `.current()` fills it from the environment and the workspace manifest.
public struct VMOwnerContext: Equatable, Sendable {
    /// The user's home, no trailing slash.
    public var home: String
    /// The engine's disks, comparable form: `root.img`, the default `data.img` and every
    /// workspace `data.img` in `workspaces.json` (relocated ones live anywhere). The one source
    /// of engine paths — never composed here (§11).
    public var veloxEngineDisks: Set<String>
    /// `$TART_HOME`, default `~/.tart`.
    public var tartHome: String
    /// `$LIMA_HOME`, default `~/.lima`.
    public var limaHome: String

    public init(home: String, veloxEngineDisks: Set<String> = [],
                tartHome: String? = nil, limaHome: String? = nil) {
        let h = VMOwnerContext.trim(home)
        self.home = h
        self.veloxEngineDisks = veloxEngineDisks
        self.tartHome = VMOwnerContext.trim(tartHome ?? "\(h)/.tart")
        self.limaHome = VMOwnerContext.trim(limaHome ?? "\(h)/.lima")
    }

    /// Reads the environment and the workspace manifest. Not free (a manifest read), so call it
    /// once per discovery, not per tick. A missing or corrupt manifest just means no relocated
    /// disks are known — the `~/.velox` disks are still listed.
    public static func current() -> VMOwnerContext {
        let env = ProcessInfo.processInfo.environment
        var disks: Set<String> = [Paths.comparablePath(Paths.rootDisk),
                                  Paths.comparablePath(Paths.dataDisk)]
        if let manifest = try? WorkspaceStore.loadExisting() {
            for w in manifest.workspaces { disks.insert(Paths.comparablePath(w.dataDiskURL)) }
        }
        func nonEmpty(_ k: String) -> String? { env[k].flatMap { $0.isEmpty ? nil : $0 } }
        return VMOwnerContext(home: Paths.home.path,
                              veloxEngineDisks: disks,
                              tartHome: nonEmpty("TART_HOME"),
                              limaHome: nonEmpty("LIMA_HOME"))
    }

    private static func trim(_ p: String) -> String {
        p.count > 1 && p.hasSuffix("/") ? String(p.dropLast()) : p
    }
}

/// One discovered VZ VM process.
public struct VMProcess: Equatable, Sendable {
    public var key: VMProcessKey
    /// Owned by another user: listed, but libproc refuses its files and usage (EPERM).
    public var isOtherUser: Bool
    public let files: [VMOpenFile]
    /// Writable regular files: the VM's disks (plus NVRAM / console log, which also live here).
    public let writableFiles: [String]
    public var owner: VMOwner

    public var pid: pid_t { key.pid }
    public var startedAt: Date { key.startedAt }

    public init(key: VMProcessKey, isOtherUser: Bool, files: [VMOpenFile], owner: VMOwner) {
        self.key = key
        self.isOtherUser = isOtherUser
        self.files = files
        self.writableFiles = files.filter { $0.writable && !$0.isDirectory }.map(\.path)
        self.owner = owner
    }
}

/// One rusage reading. CPU is in Mach ticks; convert only via `VMProcessProbe.cpuPercent`.
public struct VMProcessUsage: Equatable, Sendable {
    /// `ri_user_time + ri_system_time`, Mach absolute-time ticks.
    public var cpuTicks: UInt64
    /// `ri_phys_footprint`, bytes — Activity Monitor's Memory column.
    public var footprintBytes: UInt64
    /// `mach_absolute_time()` when read, the wall base for `cpuPercent`.
    public var sampledAt: UInt64

    public init(cpuTicks: UInt64, footprintBytes: UInt64, sampledAt: UInt64) {
        self.cpuTicks = cpuTicks
        self.footprintBytes = footprintBytes
        self.sampledAt = sampledAt
    }
}

/// When a just-launched VZ process can be classified. VZ spawns the XPC service — and
/// `NSWorkspace.runningApplications` reports it — before it hands the service the VM's disk
/// fds, so a scan at that event sees no owner. A young same-user `.unknown` process is therefore
/// *pending*, not "Other": its row is held back and it is re-scanned on a short backoff. One
/// still unknown once it is `window` old really is someone else's and is shown as such.
///
/// A correction delay with no event source (there is no push for "a process opened a file"),
/// not a status poll (§8): it runs only while something is pending and ends with the window.
public enum VMClassificationSettle {
    /// How long a same-user `.unknown` process may stay unclassified before it is shown.
    public static let window: TimeInterval = 30
    /// Ages (seconds since the process started) at which it is re-scanned: a 0.25 s backoff
    /// doubling to 8 s, then every 8 s, then once just past `window` to age it out.
    public static let checkpoints: [TimeInterval] = {
        var out: [TimeInterval] = []
        var at: TimeInterval = 0, step: TimeInterval = 0.25
        while at + step < window {
            at += step
            out.append(at)
            step = min(step * 2, 8)
        }
        return out + [window + 0.1]
    }()

    /// Still waiting for VZ to hand it its disks: ours, unclassified, and young.
    public static func isPending(_ process: VMProcess, now: Date) -> Bool {
        guard !process.isOtherUser, process.owner == .unknown else { return false }
        return now.timeIntervalSince(process.startedAt) < window
    }

    /// Seconds until the next re-scan any of `processes` needs, or nil when none is pending.
    /// Stateless — derived from each process's age, so a new arrival gets the fast start of the
    /// backoff even while an older one is on its slow tail.
    public static func nextDelay(_ processes: [VMProcess], now: Date) -> TimeInterval? {
        var best: TimeInterval?
        for p in processes where isPending(p, now: now) {
            let age = max(0, now.timeIntervalSince(p.startedAt))
            guard let next = checkpoints.first(where: { $0 > age }) else { continue }
            best = min(best ?? .infinity, next - age)
        }
        return best.map { max($0, 0.05) }
    }
}

public enum VMProcessProbe {
    /// Path suffix of the VZ VM XPC service — survives a framework or cryptex relocation.
    /// The authoritative check: `p_comm` is truncated to 16 chars, so it only prefilters.
    public static let serviceSuffix =
        "/com.apple.Virtualization.VirtualMachine.xpc/Contents/MacOS/com.apple.Virtualization.VirtualMachine"
    /// The service's bundle id, as `NSRunningApplication.bundleIdentifier` reports it — the
    /// caller's KVO filter. Treat that KVO as a trigger for `discover`, never as the list.
    public static let serviceBundleID = "com.apple.Virtualization.VirtualMachine"

    // MARK: Discovery

    public static func isVZService(path: String) -> Bool { path.hasSuffix(serviceSuffix) }

    /// Every VZ VM process on this Mac, sorted by pid. A process already in `previous` (same
    /// key) keeps its files and owner once they are definitive — a known owner, or another
    /// user's — so the fd scan runs again only while a process is still `.unknown`.
    public static func discover(previous: [VMProcessKey: VMProcess] = [:],
                                context: VMOwnerContext = .current()) -> [VMProcess] {
        let me = getuid()
        var out: [VMProcess] = []
        var pathBuf = [UInt8](repeating: 0, count: Int(4 * MAXPATHLEN))
        for info in processTable() {
            let pid = info.kp_proc.p_pid
            guard pid > 0, commHasServicePrefix(info), let path = executablePath(pid, into: &pathBuf),
                  isVZService(path: path) else { continue }
            let start = info.kp_proc.p_starttime
            let key = VMProcessKey(pid: pid, startSeconds: Int(start.tv_sec),
                                   startMicros: Int(start.tv_usec))
            if let known = previous[key], known.owner != .unknown || known.isOtherUser {
                out.append(known); continue
            }
            let other = info.kp_eproc.e_ucred.cr_uid != me
            let files = other ? [] : (openFiles(pid) ?? [])
            out.append(VMProcess(key: key, isOtherUser: other, files: files,
                                 owner: classify(files: files, context: context)))
        }
        return out.sorted { $0.pid < $1.pid }
    }

    /// The `p_comm` every VZ service carries, truncated ("com.apple.Virtua…").
    static let commPrefix: [UInt8] = Array("com.apple.Virt".utf8)

    static func commHasServicePrefix(_ info: kinfo_proc) -> Bool {
        withUnsafeBytes(of: info.kp_proc.p_comm) { $0.starts(with: commPrefix) }
    }

    /// Every process in one `KERN_PROC_ALL` sysctl — pid, start time, uid and `p_comm` together,
    /// including other users' processes. Retries if the table grew between sizing and reading.
    static func processTable() -> [kinfo_proc] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
        let stride = MemoryLayout<kinfo_proc>.stride
        for _ in 0..<4 {
            var size = 0
            guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return [] }
            // Headroom for processes spawned between the two calls.
            var table = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 32)
            size = table.count * stride
            let rc = table.withUnsafeMutableBytes { sysctl(&mib, 3, $0.baseAddress, &size, nil, 0) }
            if rc == 0 {
                table.removeLast(table.count - size / stride)
                return table
            }
            if errno != ENOMEM { return [] }
        }
        return []
    }

    static func executablePath(_ pid: pid_t, into buf: inout [UInt8]) -> String? {
        let n = proc_pidpath(pid, &buf, UInt32(buf.count))
        guard n > 0 else { return nil }
        return String(decoding: buf.prefix(Int(n)), as: UTF8.self)
    }

    /// One pid's (pid, start time) and uid via the shared `KERN_PROC_PID` reader
    /// (`ProcessInfoRecord`, also behind `ProcessStartTime.of`) — the same fields `discover` reads
    /// from the whole table, so the keys agree. Answers for another user's process too. nil once
    /// the pid is gone.
    public static func identity(_ pid: pid_t) -> (VMProcessKey, uid_t)? {
        guard let rec = ProcessInfoRecord.of(pid) else { return nil }
        return (VMProcessKey(pid: pid, startSeconds: rec.startTime.seconds,
                             startMicros: rec.startTime.micros), rec.uid)
    }

    /// Open vnodes with their write mode. nil when refused (another user) or gone.
    static func openFiles(_ pid: pid_t) -> [VMOpenFile]? {
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bytes > 0 else { return nil }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bytes) / stride + 16)
        let got = fds.withUnsafeMutableBytes {
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        }
        guard got > 0 else { return nil }
        var out: [VMOpenFile] = []
        for f in fds.prefix(Int(got) / stride) where f.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var vi = vnode_fdinfowithpath()
            let sz = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            guard proc_pidfdinfo(pid, f.proc_fd, PROC_PIDFDVNODEPATHINFO, &vi, sz) == sz else { continue }
            let path = withUnsafeBytes(of: &vi.pvip.vip_path) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
            guard !path.isEmpty else { continue }
            let isDir = (UInt32(vi.pvip.vip_vi.vi_stat.vst_mode) & UInt32(S_IFMT)) == UInt32(S_IFDIR)
            out.append(VMOpenFile(path: path,
                                  writable: (vi.pfi.fi_openflags & UInt32(FWRITE)) != 0,
                                  isDirectory: isDir))
        }
        return out
    }

    // MARK: Owner classification (pure)

    /// Classifies by open paths. Writable files are judged first (a VM's own disks), then
    /// read-only media, then VirtioFS share directories — a VM that merely shares a folder
    /// under `~/.tart` is not Tart's. First matching rule wins.
    public static func classify(files: [VMOpenFile], context: VMOwnerContext) -> VMOwner {
        let ordered = files.filter { $0.writable && !$0.isDirectory }
            + files.filter { !$0.writable && !$0.isDirectory }
            + files.filter(\.isDirectory)
        for f in ordered {
            if let owner = classify(path: f.path, context: context) { return owner }
        }
        return .unknown
    }

    /// The owner one path proves, or nil.
    public static func classify(path p: String, context c: VMOwnerContext) -> VMOwner? {
        if let r = p.range(of: ".veloxvm/") {
            return .veloxMachine(bundlePath: String(p[..<r.lowerBound]) + ".veloxvm")
        }
        if c.veloxEngineDisks.contains(p) { return .veloxEngine }
        if p.contains(".utm/") || p.contains("/Containers/com.utmapp.UTM/") { return .utm }
        if p.hasPrefix("\(c.tartHome)/") { return .tart }
        if p.contains(".vbvm/") { return .virtualBuddy }
        if p.contains("/Containers/com.docker.docker/") || p.hasPrefix("/Applications/Docker.app/") {
            return .dockerDesktop
        }
        if p.contains(".dev.orbstack/") || p.hasPrefix("\(c.home)/.orbstack/")
            || p.hasPrefix("/Applications/OrbStack.app/") {
            return .orbStack
        }
        if p.hasPrefix("\(c.limaHome)/") || p.hasPrefix("\(c.home)/.colima/") { return .lima }
        return nil
    }

    // MARK: Usage

    /// One rusage read, or nil (gone, or another user's: EPERM).
    public static func usage(_ pid: pid_t) -> VMProcessUsage? {
        var ri = rusage_info_v6()
        let rc = withUnsafeMutablePointer(to: &ri) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V6, $0)
            }
        }
        guard rc == 0 else { return nil }
        return VMProcessUsage(cpuTicks: ri.ri_user_time &+ ri.ri_system_time,
                              footprintBytes: ri.ri_phys_footprint,
                              sampledAt: mach_absolute_time())
    }

    /// CPU % between two readings; 100 = one full core. Both deltas are Mach ticks, so no
    /// timebase is needed. A counter that went backwards (pid reuse) reads 0.
    public static func cpuPercent(from a: VMProcessUsage, to b: VMProcessUsage) -> Double {
        guard b.sampledAt > a.sampledAt, b.cpuTicks >= a.cpuTicks else { return 0 }
        return Double(b.cpuTicks - a.cpuTicks) / Double(b.sampledAt - a.sampledAt) * 100
    }

    // MARK: Exit

    /// True while the process with this exact key exists (EPERM counts as alive: another
    /// user's process).
    public static func isAlive(_ key: VMProcessKey) -> Bool {
        ProcessExitWatch.isAlive(key.pid, startTime: key.startTime)
    }

    /// Calls `handler` once on `queue` when the process exits — about 2 ms after VZ reports
    /// the stop, even though the caller is neither its parent nor its creator. The shared
    /// `ProcessExitWatch` (§10), keyed by start time so a reused pid reports at once.
    public static func watchExit(_ key: VMProcessKey, queue: DispatchQueue,
                                 handler: @escaping @Sendable (VMProcessKey) -> Void) -> ProcessExitWatch {
        ProcessExitWatch.watch(pid: key.pid, startTime: key.startTime, queue: queue) { handler(key) }
    }
}
