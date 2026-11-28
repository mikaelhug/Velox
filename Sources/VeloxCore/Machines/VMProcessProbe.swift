import Darwin
import Foundation

// Unprivileged observation of Virtualization.framework VM processes — Velox's own and other
// apps' (UTM, Tart, …) — with public libproc + sysctl only: no root, no Endpoint Security
// (spike S4). Every VZ VM runs in its own `com.apple.Virtualization.VirtualMachine` XPC
// process, always parented to launchd (ppid 1), so the creating app can't be found from the
// process tree; the OWNER comes from the files the process holds open.
//
// Cost model, measured: a full pid scan is 6–11 ms (~600 processes), an fd scan 0.07–0.19 ms
// per process, an rusage read negligible. So: `discover` scans pids on an EVENT (the caller's
// KVO on `NSWorkspace.shared.runningApplications`, pane appear) and fd-scans only processes it
// hasn't seen; `usage` is the per-tick read; `watchExit` makes a VM's exit an event (§8).
//
// Gotchas this file encodes:
// - `ri_user_time`/`ri_system_time` are Mach absolute-time TICKS, not ns (125/3 on Apple
//   silicon: reading them as ns understates CPU 41.7×). `cpuPercent` converts.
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
/// source (S4 §9); only the Velox ones were observed live.
public enum VMOwner: Equatable, Hashable, Sendable {
    /// Velox's Docker engine VM (root.img or a workspace `data.img`).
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
        case .veloxEngine: return "Docker Engine"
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
    /// Velox's root (`~/.velox`, or `VELOX_HOME`), no trailing slash.
    public var veloxRoot: String
    /// Every workspace `data.img` in `workspaces.json`, comparable form — relocated workspaces
    /// live anywhere, so `veloxRoot` alone misses them.
    public var veloxEngineDisks: Set<String>
    /// `$TART_HOME`, default `~/.tart`.
    public var tartHome: String
    /// `$LIMA_HOME`, default `~/.lima`.
    public var limaHome: String

    public init(home: String, veloxRoot: String, veloxEngineDisks: Set<String> = [],
                tartHome: String? = nil, limaHome: String? = nil) {
        let h = VMOwnerContext.trim(home)
        self.home = h
        self.veloxRoot = VMOwnerContext.trim(veloxRoot)
        self.veloxEngineDisks = veloxEngineDisks
        self.tartHome = VMOwnerContext.trim(tartHome ?? "\(h)/.tart")
        self.limaHome = VMOwnerContext.trim(limaHome ?? "\(h)/.lima")
    }

    /// Reads the environment and the workspace manifest. Not free (a manifest read), so call it
    /// once per discovery, not per tick. A missing or corrupt manifest just means no relocated
    /// disks are known — classification of `~/.velox` disks still works.
    public static func current() -> VMOwnerContext {
        let env = ProcessInfo.processInfo.environment
        var disks: Set<String> = [Paths.comparablePath(Paths.rootDisk),
                                  Paths.comparablePath(Paths.dataDisk)]
        if let manifest = try? WorkspaceStore.loadExisting() {
            for w in manifest.workspaces { disks.insert(Paths.comparablePath(w.dataDiskURL)) }
        }
        func nonEmpty(_ k: String) -> String? { env[k].flatMap { $0.isEmpty ? nil : $0 } }
        return VMOwnerContext(home: Paths.home.path,
                              veloxRoot: Paths.comparablePath(Paths.root),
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
    public var uid: uid_t
    /// Owned by another user: listed, but libproc refuses its files and usage (EPERM).
    public var isOtherUser: Bool
    public var files: [VMOpenFile]
    public var owner: VMOwner

    public var pid: pid_t { key.pid }
    public var startedAt: Date { key.startedAt }
    /// Writable regular files: the VM's disks (plus NVRAM / console log, which also live here).
    public var writableFiles: [String] { files.filter { $0.writable && !$0.isDirectory }.map(\.path) }

    public init(key: VMProcessKey, uid: uid_t, isOtherUser: Bool,
                files: [VMOpenFile], owner: VMOwner) {
        self.key = key
        self.uid = uid
        self.isOtherUser = isOtherUser
        self.files = files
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

/// Mach ticks → ns is `ticks * numer / denom` (125/3 on Apple silicon: 24 MHz).
public struct MachTimebase: Equatable, Sendable {
    public var numer: UInt32
    public var denom: UInt32

    public init(numer: UInt32, denom: UInt32) {
        self.numer = numer
        self.denom = denom
    }

    public static let host: MachTimebase = {
        var t = mach_timebase_info_data_t()
        mach_timebase_info(&t)
        return MachTimebase(numer: t.numer, denom: max(t.denom, 1))
    }()

    public func nanoseconds(_ ticks: UInt64) -> Double {
        Double(ticks) * Double(numer) / Double(denom)
    }
}

public enum VMProcessProbe {
    /// Path suffix of the VZ VM XPC service — survives a framework or cryptex relocation.
    /// Never match on `pbi_comm` (truncated to 15 chars).
    public static let serviceSuffix =
        "/com.apple.Virtualization.VirtualMachine.xpc/Contents/MacOS/com.apple.Virtualization.VirtualMachine"
    /// The service's bundle id, as `NSRunningApplication.bundleIdentifier` reports it — the
    /// caller's KVO filter. Treat that KVO as a trigger for `discover`, never as the list.
    public static let serviceBundleID = "com.apple.Virtualization.VirtualMachine"

    // MARK: Discovery

    public static func isVZService(path: String) -> Bool { path.hasSuffix(serviceSuffix) }

    /// Every VZ VM process on this Mac, sorted by pid. Processes already in `previous` (same
    /// key) keep their files and owner — the fd scan runs once per process, not per discovery.
    public static func discover(previous: [VMProcessKey: VMProcess] = [:],
                                context: VMOwnerContext = .current()) -> [VMProcess] {
        let me = getuid()
        var out: [VMProcess] = []
        for pid in allPids() {
            guard let path = executablePath(pid), isVZService(path: path),
                  let (key, uid) = identity(pid) else { continue }
            if let known = previous[key] { out.append(known); continue }
            let other = uid != me
            let files = other ? [] : (openFiles(pid) ?? [])
            out.append(VMProcess(key: key, uid: uid, isOtherUser: other, files: files,
                                 owner: classify(files: files, context: context)))
        }
        return out.sorted { $0.pid < $1.pid }
    }

    static func allPids() -> [pid_t] {
        var cap = 4096
        while true {
            var buf = [pid_t](repeating: 0, count: cap)
            let n = buf.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
            if n < 0 { return [] }
            if Int(n) < cap { return buf.prefix(Int(n)).filter { $0 > 0 } }
            cap *= 2
        }
    }

    static func executablePath(_ pid: pid_t) -> String? {
        var buf = [UInt8](repeating: 0, count: Int(4 * MAXPATHLEN))
        let n = proc_pidpath(pid, &buf, UInt32(buf.count))
        guard n > 0 else { return nil }
        return String(decoding: buf.prefix(Int(n)), as: UTF8.self)
    }

    /// (pid, start time) and uid via `KERN_PROC_PID`, which — unlike `PROC_PIDTBSDINFO` —
    /// also answers for another user's process, so their rows get a stable key too. Same
    /// start value as `pbi_start_tvsec/usec`. nil once the pid is gone.
    public static func identity(_ pid: pid_t) -> (VMProcessKey, uid_t)? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0,
              info.kp_proc.p_pid == pid else { return nil }
        let start = info.kp_proc.p_starttime
        return (VMProcessKey(pid: pid, startSeconds: Int(start.tv_sec),
                             startMicros: Int(start.tv_usec)),
                info.kp_eproc.e_ucred.cr_uid)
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
        let v = c.veloxRoot
        if c.veloxEngineDisks.contains(p) || p == "\(v)/root.img" || p == "\(v)/data.img"
            || (p.hasPrefix("\(v)/workspaces/") && p.hasSuffix("/data.img")) {
            return .veloxEngine
        }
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

    /// CPU % between two readings; 100 = one full core. Both CPU and wall deltas are Mach
    /// ticks, so the timebase cancels in principle — it is applied explicitly anyway so the
    /// unit stays documented and testable. A counter that went backwards (pid reuse) reads 0.
    public static func cpuPercent(from a: VMProcessUsage, to b: VMProcessUsage,
                                  timebase: MachTimebase = .host) -> Double {
        guard b.sampledAt > a.sampledAt, b.cpuTicks >= a.cpuTicks else { return 0 }
        let wall = timebase.nanoseconds(b.sampledAt - a.sampledAt)
        return wall > 0 ? timebase.nanoseconds(b.cpuTicks - a.cpuTicks) / wall * 100 : 0
    }

    // MARK: Exit

    /// True while the process with this exact key exists (EPERM counts as alive: another
    /// user's process).
    public static func isAlive(_ key: VMProcessKey) -> Bool {
        if kill(key.pid, 0) != 0 && errno == ESRCH { return false }
        return identity(key.pid)?.0 == key
    }

    /// Calls `handler` once on `queue` when the process exits — about 2 ms after VZ reports
    /// the stop, even though the caller is neither its parent nor its creator. A source armed
    /// on an already-dead pid never fires, so liveness is re-checked after arming and a dead
    /// (or reused) pid reports at once.
    public static func watchExit(_ key: VMProcessKey, queue: DispatchQueue,
                                 handler: @escaping @Sendable (VMProcessKey) -> Void) -> VMExitWatch {
        let watch = VMExitWatch(key: key, queue: queue, handler: handler)
        watch.arm()
        return watch
    }
}

/// A one-shot exit notification for one VM process; see `VMProcessProbe.watchExit`.
public final class VMExitWatch: @unchecked Sendable {
    public let key: VMProcessKey
    private let queue: DispatchQueue
    private let handler: @Sendable (VMProcessKey) -> Void
    // Confined to `queue`.
    private var source: DispatchSourceProcess?
    private var finished = false

    fileprivate init(key: VMProcessKey, queue: DispatchQueue,
                     handler: @escaping @Sendable (VMProcessKey) -> Void) {
        self.key = key
        self.queue = queue
        self.handler = handler
    }

    deinit { source?.cancel() }

    fileprivate func arm() {
        queue.async { [self] in
            guard !finished else { return }
            let src = DispatchSource.makeProcessSource(identifier: key.pid, eventMask: .exit,
                                                       queue: queue)
            src.setEventHandler { [weak self] in self?.fire() }
            source = src
            src.resume()
            if !VMProcessProbe.isAlive(key) { fire() }
        }
    }

    /// Stops watching; the handler won't be called afterwards.
    public func cancel() {
        queue.async { [self] in
            finished = true
            source?.cancel()
            source = nil
        }
    }

    private func fire() {
        guard !finished else { return }
        finished = true
        source?.cancel()
        source = nil
        handler(key)
    }
}
