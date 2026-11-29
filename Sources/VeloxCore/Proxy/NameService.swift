import Foundation

/// The process's ONE named-access name service: the `NameRegistry` (per-source maps) plus the one
/// loopback `NameDNSResponder` on `NamedAccess.dnsPort` that answers it.
///
/// Lifted out of `EngineRuntime` so the responder lives as long as Velox does, not as long as an
/// engine boot: a stopped or napping engine then answers `<name>.velox.local` with a fast
/// NXDOMAIN (its `.engine` map is cleared), and `<vm>.vm.velox.local` keeps resolving while the
/// engine naps. Producers: `DockerEventsWatcher` → `.engine`, the machines layer → `.machines`.
/// One responder, one port, one registry — never a second one for VMs (CLAUDE.md §10).
///
/// **Who serves the port is decided by ONE lock: `~/.velox/names.lock`.** `start()` takes an
/// exclusive `flock` (non-blocking) and binds on success. If another Velox process holds it,
/// one background thread blocks in `flock(LOCK_EX)`; the kernel wakes it when the holder
/// releases the lock or exits however it exits (SIGKILL and crashes included) — an event, not
/// a poll (§8) — and it then binds. Winning the lock while the port is still busy (an older
/// Velox's sockets closing just after its lock) takes the same waiter path, so the bounded bind
/// retry runs off the caller's thread. The lock is released only after both sockets are closed.
/// No cross-process protocol: the app takes it at launch and keeps it; a CLI-only
/// `velox start` takes it for its engine.
///
/// Accepted limitation: only the lock holder's registry answers. While the app holds it, a
/// `velox start` engine's containers don't resolve (and vice versa for the app's VMs) until
/// the holder quits. A failed bind is a warning, never fatal.
public final class NameService: @unchecked Sendable {
    /// The process-wide instance both front ends and the machines layer use.
    public static let shared = NameService()

    public let registry: NameRegistry
    private let port: UInt16
    private let lockURL: URL
    private let lock = NSLock()
    private var responder: NameDNSResponder?
    /// The held `names.lock` fd, or -1. Held exactly while `responder` is bound.
    private var lockFD: Int32 = -1
    /// A waiter thread is blocked in `flock(LOCK_EX)`. At most one per instance.
    private var waiting = false
    /// `stop()` ran while waiting: the waiter releases the lock when it gets it, without binding.
    /// A blocked `flock` can't be woken from another thread (closing its fd hangs the closer on
    /// macOS — measured), so cancel is a flag and `stop()` returns at once.
    private var waiterCancelled = false
    /// A waiter's bounded bind retry ran out with the lock in hand: the port is held by something
    /// that isn't a closing Velox. `start()` then makes one synchronous attempt and doesn't hand
    /// off again — the state handler re-calls `start()`, so a second hand-off would loop a
    /// ~1 s retry forever. Cleared by a bind or `stop()`.
    private var retryExhausted = false
    private var stateHandler: (@Sendable () -> Void)?

    /// - Parameters:
    ///   - port: the DNS port (`0` in tests: the kernel picks one).
    ///   - lockPath: the lock deciding which process serves; tests pass a temp file.
    public init(port: UInt16 = NamedAccess.dnsPort, registry: NameRegistry = NameRegistry(),
                lockPath: URL = Paths.namesLock) {
        self.port = port
        self.registry = registry
        self.lockURL = lockPath
    }

    /// Called (on the waiter thread) whenever a wait ends — bound, bind failed, or cancelled —
    /// so a status display can refresh without polling. Never called with `lock` held.
    /// Replaces any previous handler.
    public func setStateHandler(_ handler: (@Sendable () -> Void)?) {
        lock.lock(); stateHandler = handler; lock.unlock()
    }

    /// Serve the port if this process can, else wait for it in the background. Idempotent;
    /// returns whether it is bound after the call (`false` while waiting — see `isWaiting`).
    @discardableResult
    public func start() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if responder != nil { return true }
        if waiting { waiterCancelled = false; return false }
        try? FileManager.default.createDirectory(at: lockURL.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        let fd: Int32
        do { fd = try InstanceLock.openLockFile(lockURL) } catch {
            Log.warn("named-access: \(error.localizedDescription); *.\(NamedAccess.domain) won't resolve")
            return false
        }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            if let r = Self.bind(port: port, registry: registry, attempts: 1, quiet: !retryExhausted) {
                responder = r
                lockFD = fd
                retryExhausted = false
                return true
            }
            if retryExhausted {
                flock(fd, LOCK_UN); close(fd)
                return false
            }
            // Lock won, port still busy: typically an older Velox (an update under `open -n`)
            // whose sockets close a moment after its lock. Retry off this (often main) thread on
            // the waiter path — the fd is already locked, so its `flock` returns at once.
            Log.info("named-access DNS port is busy; retrying in the background")
            spawnWaiter(fd)
            return false
        }
        let err = errno
        guard err == EWOULDBLOCK else {
            close(fd)
            Log.warn("named-access: flock(\(lockURL.lastPathComponent)) failed: \(String(cString: strerror(err)))")
            return false
        }
        Log.info("named-access DNS port is served by another Velox process; waiting for it")
        spawnWaiter(fd)
        return false
    }

    /// Start the one waiter thread on `fd`. Caller holds `lock`.
    private func spawnWaiter(_ fd: Int32) {
        waiting = true
        waiterCancelled = false
        let t = Thread { [self] in self.waitForLock(fd) }
        t.name = "dev.velox.names-lock.wait"
        t.start()
    }

    /// The waiter: blocks until the holder releases or exits (immediate if `fd` is already
    /// locked), then binds unless cancelled. Every exit clears `waiting` and calls the state
    /// handler, so a status display never shows "waiting" with nothing behind it.
    private func waitForLock(_ fd: Int32) {
        var locked = true
        while flock(fd, LOCK_EX) != 0 {
            let err = errno
            if err == EINTR { continue }
            Log.warn("named-access: flock(\(lockURL.lastPathComponent)) failed: \(String(cString: strerror(err)))"
                     + " — *.\(NamedAccess.domain) won't resolve")
            locked = false
            break
        }
        guard locked else {
            lock.lock()
            waiting = false
            let handler = stateHandler
            lock.unlock()
            close(fd)
            handler?()
            return
        }
        lock.lock(); let cancelled = waiterCancelled; lock.unlock()
        // The holder may have exited rather than called `stop()`: process teardown closes its
        // fds in no guaranteed order, so the lock can be free a moment before its sockets are.
        // A short bounded retry covers that kernel teardown window, which has no event of its own.
        let early = cancelled ? nil : Self.bind(port: port, registry: registry, attempts: 20)
        lock.lock()
        waiting = false
        // Cancelled, then `start()` again before we got here: it relied on this waiter.
        let r = early ?? (cancelled && !waiterCancelled ? Self.bind(port: port, registry: registry, attempts: 1) : nil)
        let keep = r != nil && !waiterCancelled
        if keep {
            responder = r
            lockFD = fd
            retryExhausted = false
        } else if r == nil && !waiterCancelled {
            retryExhausted = true
        }
        let handler = stateHandler
        lock.unlock()
        if !keep {
            r?.stop()
            // Released before the handler runs, so a `start()` from it can take the lock.
            flock(fd, LOCK_UN); close(fd)
        }
        handler?()
    }

    /// A bound responder, or nil (logged unless `quiet`) after `attempts` tries 50 ms apart. The
    /// caller holds the lock and releases it on nil: holding it unbound would make every other
    /// Velox process wait on a port nobody serves.
    private static func bind(port: UInt16, registry: NameRegistry, attempts: Int,
                             quiet: Bool = false) -> NameDNSResponder? {
        for attempt in 1...max(attempts, 1) {
            let r = NameDNSResponder(port: port, registry: registry)
            do {
                try r.start()
                return r
            } catch {
                if attempt < attempts { usleep(50_000); continue }
                if quiet { break }
                // Don't swallow it: losing `<name>.velox.local` with no log line is precisely
                // the kind of failure that costs an hour to diagnose.
                Log.warn("named-access DNS responder failed to start: \(error.localizedDescription)"
                         + " — *.\(NamedAccess.domain) won't resolve")
            }
        }
        return nil
    }

    /// Unbind and release the lock (process exit, tests), or cancel a wait. Returns promptly:
    /// both sockets are closed before the lock is released, so the next holder binds at once.
    public func stop() {
        lock.lock()
        let r = responder
        responder = nil
        let fd = lockFD
        lockFD = -1
        if waiting { waiterCancelled = true }
        retryExhausted = false
        lock.unlock()
        r?.stop()
        if fd >= 0 { flock(fd, LOCK_UN); close(fd) }
    }

    /// Posted by `velox dns on|off`: an open app re-reads `containerDNSNames`.
    /// The only cross-process signal here — it carries a setting change, never the port.
    public static let settingNotification = Notification.Name("dev.velox.dns.setting")
    /// `userInfo` key: `true` means adopt the saved value only, don't apply it.
    public static let adoptOnlyKey = "adoptOnly"

    /// Post `settingNotification`. The CLI posts twice: `adoptOnly` right after its save, so
    /// an open app takes the value before its next config write can put the stale one back
    /// (the CLI's apply can sit seconds on an admin prompt), then plain once its apply is done,
    /// which is the app's cue to apply (earlier, it would race a second install).
    public static func postSettingChanged(adoptOnly: Bool = false) {
        DistributedNotificationCenter.default().postNotificationName(
            settingNotification, object: nil,
            userInfo: adoptOnly ? [adoptOnlyKey: true] : nil, deliverImmediately: true)
    }

    /// Whether a received `settingNotification` is the adopt-only one.
    public static func isAdoptOnly(_ note: Notification) -> Bool {
        (note.userInfo?[adoptOnlyKey] as? Bool) ?? false
    }

    public var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return responder != nil }

    /// Another Velox process holds `names.lock`; this one binds when it lets go.
    public var isWaiting: Bool {
        lock.lock(); defer { lock.unlock() }; return waiting && !waiterCancelled
    }

    /// The port actually bound, or 0 when this process doesn't hold it.
    public var boundPort: UInt16 { lock.lock(); defer { lock.unlock() }; return responder?.boundPort ?? 0 }
}

// MARK: - Resolver plan (the "Container DNS names" setting)

/// What to do with `/etc/resolver/<domain>` for a given setting and file state. Pure, so the
/// truth table is pinned by the selftest; `PortHelperManager.applyResolver` carries it out and is
/// the one executor (engine start, Settings, `velox dns`).
///
/// | enabled | file matches | file exists | plan    |
/// |---------|--------------|-------------|---------|
/// | on      | yes          | —           | none    |
/// | on      | no           | —           | write   |
/// | off     | —            | yes         | remove  |
/// | off     | —            | no          | none    |
///
/// "Matches" means it names the fixed responder (`nameserver 127.0.0.1`, `port <dnsPort>`); a
/// stale file (another port) is rewritten when on and removed when off. The steady state is
/// `.none` and must stay so: every rewrite churns mDNSResponder (see `NamedAccess.dnsPort`).
public enum ResolverPlan: Equatable, Sendable {
    case write, remove, none

    /// `fileExists` nil means "only `fileMatches` was observed": a non-matching file is then
    /// treated as absent.
    public init(enabled: Bool, fileMatches: Bool, fileExists: Bool? = nil) {
        let exists = fileExists ?? fileMatches
        if enabled {
            self = fileMatches ? .none : .write
        } else {
            self = exists || fileMatches ? .remove : .none
        }
    }

    /// `/etc/resolver/<domain>`. The format is the porthelper's (`writeResolver`), never ours.
    public static let filePath = "/etc/resolver/" + NamedAccess.domain

    /// The file's current state. Unprivileged read: the file is world-readable.
    public enum FileState: Equatable, Sendable {
        case absent
        case matches
        /// Present but pointing elsewhere (another port, or hand-edited).
        case stale
    }

    public static func fileState(port: UInt16 = NamedAccess.dnsPort,
                                 path: String = filePath) -> FileState {
        guard FileManager.default.fileExists(atPath: path) else { return .absent }
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return .stale }
        return fileText(text, matchesPort: port) ? .matches : .stale
    }

    /// Whether resolver-file text names `127.0.0.1:<port>`. Line-exact, so `port 492520`
    /// doesn't match `port 49252`.
    public static func fileText(_ text: String, matchesPort port: UInt16) -> Bool {
        let lines = Set(text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) })
        return lines.contains("nameserver 127.0.0.1") && lines.contains("port \(port)")
    }

    /// The plan for `enabled` against the file as it is right now.
    public static func current(enabled: Bool, port: UInt16 = NamedAccess.dnsPort,
                               path: String = filePath) -> ResolverPlan {
        let state = fileState(port: port, path: path)
        return ResolverPlan(enabled: enabled, fileMatches: state == .matches,
                            fileExists: state != .absent)
    }
}
