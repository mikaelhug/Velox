import Darwin
import Foundation

/// A process's start time: with the pid, its identity (the kernel reuses pids).
public struct ProcessStartTime: Hashable, Sendable {
    public let seconds: Int
    public let micros: Int

    public init(seconds: Int, micros: Int) {
        self.seconds = seconds
        self.micros = micros
    }

    /// `pid`'s start time, or nil when it is gone.
    public static func of(_ pid: pid_t) -> ProcessStartTime? { ProcessInfoRecord.of(pid)?.startTime }
}

/// The ONE `KERN_PROC_PID` reader (§10): a pid's start time and uid from one `kinfo_proc`.
/// `ProcessStartTime.of` and `VMProcessProbe.identity` both build on it, so the two start-time
/// readers can't drift. Answers for another user's process too; nil once the pid is gone.
struct ProcessInfoRecord {
    let startTime: ProcessStartTime
    let uid: uid_t

    static func of(_ pid: pid_t) -> ProcessInfoRecord? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0,
              info.kp_proc.p_pid == pid else { return nil }
        let start = info.kp_proc.p_starttime
        return ProcessInfoRecord(startTime: ProcessStartTime(seconds: Int(start.tv_sec),
                                                             micros: Int(start.tv_usec)),
                                 uid: info.kp_eproc.e_ucred.cr_uid)
    }
}

/// The ONE way Velox learns that another process exited (CLAUDE.md §10): a one-shot kqueue
/// `EVFILT_PROC` exit source, however the process exits (SIGKILL and crashes included), even
/// for a process this one neither created nor parents — no atexit, no poll (§8).
///
/// A source armed on an already-dead pid never fires, so liveness is re-checked after arming
/// and a dead (or, with `startTime`, reused) pid reports at once. Hold the watch to keep
/// watching; `cancel()` (or releasing it) stops it, and the handler is not called afterwards.
/// Users: the machines sampler (VM processes) and `VMProcessProbe`.
public final class ProcessExitWatch: @unchecked Sendable {
    public let pid: pid_t
    /// When set, a live process with another start time is a reused pid: it counts as exited.
    public let startTime: ProcessStartTime?
    /// Private and SERIAL, targeting the caller's queue: the caller's may be concurrent (the
    /// default `.global`), and `source`/`finished` must not race between `cancel()` and `fire()`.
    /// The handler runs here, so it still runs on (a queue targeting) the caller's queue.
    private let queue: DispatchQueue
    private let handler: @Sendable () -> Void
    // Confined to `queue`.
    private var source: DispatchSourceProcess?
    private var finished = false

    private init(pid: pid_t, startTime: ProcessStartTime?, queue: DispatchQueue,
                 handler: @escaping @Sendable () -> Void) {
        self.pid = pid
        self.startTime = startTime
        self.queue = DispatchQueue(label: "dev.velox.exitwatch", target: queue)
        self.handler = handler
    }

    deinit { source?.cancel() }

    /// Calls `handler` once, serialized onto `queue`, when `pid` exits.
    public static func watch(pid: pid_t, startTime: ProcessStartTime? = nil,
                             queue: DispatchQueue = .global(qos: .utility),
                             handler: @escaping @Sendable () -> Void) -> ProcessExitWatch {
        let watch = ProcessExitWatch(pid: pid, startTime: startTime, queue: queue, handler: handler)
        watch.arm()
        return watch
    }

    /// True while `pid` exists (EPERM counts as alive: another user's process) and, when
    /// `startTime` is given, is still the process that started then.
    public static func isAlive(_ pid: pid_t, startTime: ProcessStartTime? = nil) -> Bool {
        if kill(pid, 0) != 0 && errno == ESRCH { return false }
        guard let startTime else { return true }
        return ProcessStartTime.of(pid) == startTime
    }

    private func arm() {
        queue.async { [self] in
            guard !finished else { return }
            let src = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
            src.setEventHandler { [weak self] in self?.fire() }
            source = src
            src.resume()
            if !Self.isAlive(pid, startTime: startTime) { fire() }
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
        handler()
    }
}
