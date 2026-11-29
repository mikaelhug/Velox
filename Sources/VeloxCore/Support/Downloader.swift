import Foundation

/// The one HTTP file download in Velox (CLAUDE.md §10): the updater's release archive and the
/// VM feature's restore images / installer media all come through here.
///
/// - **Resumable.** Bytes land in `<dest>.partial`; an interrupted or cancelled download keeps
///   it, and the next call asks for the rest with `Range` + `If-Range` (the validator the
///   server gave last time, kept in `<dest>.partial.validator`). A server that answers 200
///   instead of 206 — no range support, or the file changed — restarts cleanly from zero, so
///   resumed bytes can never be spliced onto a different file.
/// - **Atomic.** `dest` appears only once the whole body arrived (fsync, then rename): a
///   half-written file is never mistaken for a finished one.
/// - **Streaming.** Chunks are written as they arrive (a URLSession data delegate), never
///   buffered whole — an IPSW is ~15 GB.
/// - **One writer per file.** `<dest>.lock` is held for the whole call; a second download to
///   the same `dest` (another window, a retry, another process) fails at once with "Already
///   downloading." (`Failure.isBusy`) instead of sharing — and destroying — the first one's
///   partial file. A caller that would rather wait uses `waitUntilUnlocked`, then retries.
/// - **Event-driven progress** (§8): `progress` fires as bytes arrive — on each whole percent,
///   or every ~0.3 s between them, so a slow link still shows bytes moving.
public enum Downloader {
    public struct Failure: Error, LocalizedError, Sendable {
        public let message: String
        /// Another download of the same `dest` holds its lock (`waitUntilUnlocked` waits it out).
        public var isBusy = false
        public var errorDescription: String? { message }
    }

    /// Bytes on disk so far, and the full size when the server sent one.
    public struct DownloadProgress: Sendable {
        public let written: Int64
        public let total: Int64?
        /// A phase to show instead of the bytes (e.g. waiting for another download); nil while
        /// bytes flow.
        public var note: String? = nil
        /// 0…1, or nil while the total is unknown.
        public var fraction: Double? {
            guard let total, total > 0 else { return nil }
            return min(1, Double(written) / Double(total))
        }
    }

    /// Download `url` to `dest`, resuming a previous partial download when the server allows.
    /// An existing `dest` is replaced only after the new body arrived in full. Cancelling the
    /// calling task stops the transfer and keeps the partial file for the next attempt.
    ///
    /// `idleTimeout` bounds a stalled connection (no bytes for that long), not the total time,
    /// so a large file on a slow link still finishes.
    ///
    /// `reuseExisting`: once the lock is held, an existing `dest` is the answer (a cache —
    /// another caller may have finished it while this one checked) and nothing is fetched.
    public static func download(from url: URL, to dest: URL,
                                userAgent: String = "velox",
                                idleTimeout: TimeInterval = 60,
                                reuseExisting: Bool = false,
                                progress: (@Sendable (DownloadProgress) -> Void)? = nil) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        // The one non-blocking try-lock (`InstanceLock`, §10): held for the whole transfer,
        // where FileLock's bounded wait would be wrong both ways. `flock` is per open file, so
        // two tasks in this process exclude each other too.
        let lock: InstanceLock
        do { lock = try InstanceLock(at: lockURL(for: dest), busy: .machine("Already downloading.")) }
        catch VeloxError.machine(let message) { throw Failure(message: message, isBusy: true) }
        defer { lock.release() }
        if reuseExisting, fm.fileExists(atPath: dest.path) { return }
        let partial = partialURL(for: dest)
        // A resume the server can't honour (416, or a range that doesn't start where our bytes
        // end) discards the partial file and starts over — once.
        if try await attempt(url, to: dest, userAgent: userAgent,
                             idleTimeout: idleTimeout, progress: progress) == .restart {
            removePartial(for: dest)
            guard try await attempt(url, to: dest, userAgent: userAgent,
                                    idleTimeout: idleTimeout, progress: progress) == .done else {
                throw Failure(message: "Download failed. Try again.")
            }
        }

        // Complete: publish atomically (F_FULLFSYNC, rename, directory fsync).
        try Storage.publishFile(partial, as: dest)
        try? fm.removeItem(at: validatorURL(for: dest))
    }

    private enum Outcome { case done, restart }

    /// One HTTP request: resume `dest`'s partial file if it has bytes and a validator, else
    /// start fresh.
    private static func attempt(_ url: URL, to dest: URL, userAgent: String,
                                idleTimeout: TimeInterval,
                                progress: (@Sendable (DownloadProgress) -> Void)?) async throws -> Outcome {
        let fm = FileManager.default
        let partial = partialURL(for: dest)
        let validatorURL = validatorURL(for: dest)
        var offset: UInt64 = 0
        var validator: String?
        if fm.fileExists(atPath: partial.path),
           let text = try? String(contentsOf: validatorURL, encoding: .utf8), !text.isEmpty {
            offset = (try? fm.attributesOfItem(atPath: partial.path)[.size] as? UInt64) ?? 0
            validator = text
        }
        // Bytes with no validator can't be resumed safely (nothing proves the file is the same).
        if offset == 0 { removePartial(for: dest) }

        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = idleTimeout
        if offset > 0, let validator {
            request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
            request.setValue(validator, forHTTPHeaderField: "If-Range")
        }

        let sink = Sink(partial: partial, validatorURL: validatorURL, offset: offset, progress: progress)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = idleTimeout
        config.timeoutIntervalForResource = 7 * 24 * 3600
        let session = URLSession(configuration: config, delegate: sink, delegateQueue: sink.queue)
        defer { session.finishTasksAndInvalidate() }

        let task = session.dataTask(with: request)
        // Start and cancel are both serialized on `sink.queue`, the queue every delegate
        // callback runs on, so their order is one fact rather than a race. The cancel handler
        // can run first — before the body, or between the body and its setup operation (a
        // task cancelled before `attempt`, or during the restart between two attempts) — and
        // then the setup sees `cancelled` and fails at once instead of starting a request
        // nobody will cancel. An unsynchronized `task.cancel()` here once let the completion
        // arrive before the continuation was installed: the call hung forever, holding
        // `<dest>.lock` for the life of the process.
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Outcome, Error>) in
                sink.queue.addOperation {
                    if sink.cancelled {
                        task.cancel()   // never resumed; lets the session invalidate
                        cont.resume(throwing: Failure(message: Sink.canceledMessage))
                        return
                    }
                    sink.install(cont)
                    task.resume()
                }
            }
        } onCancel: {
            sink.queue.addOperation {
                sink.cancelled = true
                task.cancel()
            }
        }
    }

    /// Where `download` keeps the in-flight bytes for `dest`.
    public static func partialURL(for dest: URL) -> URL {
        dest.appendingPathExtension("partial")
    }

    /// Where `download` keeps the server's validator for `dest`'s partial bytes.
    package static func validatorURL(for dest: URL) -> URL {
        partialURL(for: dest).appendingPathExtension("validator")
    }

    /// The `dest` a download file belongs to: `dest` itself, its partial, or its validator.
    /// Nil for anything else (lock files included: unlinking one races its next holder).
    package static func owner(of file: URL) -> URL? {
        let name = file.lastPathComponent
        for suffix in [".partial.validator", ".partial", ""] where name.hasSuffix(suffix) {
            let base = String(name.dropLast(suffix.count))
            guard !base.isEmpty, !base.hasSuffix(".lock") else { return nil }
            return file.deletingLastPathComponent().appendingPathComponent(base)
        }
        return nil
    }

    /// The per-`dest` writer lock (left in place: unlinking a lock file races its next holder).
    static func lockURL(for dest: URL) -> URL {
        dest.appendingPathExtension("lock")
    }

    /// `dest`'s writer lock, taken without waiting — or nil while someone holds it (a download
    /// in flight, or a caller that marked the finished file in use). The same lock `download`
    /// takes, so a cache owner can delete `dest` and its partial files only when nothing is
    /// writing or reading them; there is no second lock for that (§10).
    package static func tryLock(for dest: URL) -> InstanceLock? {
        try? InstanceLock(at: lockURL(for: dest), busy: .machine("Already downloading."))
    }

    /// Mark a finished `dest` in use (its writer lock, so `tryLock` — a cache eviction or
    /// Clear — fails while any holder remains). Reference-counted in this process: the first
    /// holder takes the `flock`, later holders of the same path share it, and it is released
    /// when the last hold goes. Needed because `flock` is per open file: two plain `tryLock`
    /// holders in one process exclude each other, so a second reader of the same file would
    /// get nil and be left unprotected the moment the first let go.
    ///
    /// Nil when the lock is held outside this table (a download in flight, another process):
    /// that holder protects the file while it holds.
    package static func holdInUse(_ dest: URL) -> InUseHold? {
        let path = lockURL(for: dest).standardizedFileURL.path
        let taken = inUse.withLock { table -> Bool in
            if table.entries[path] != nil {
                table.entries[path]!.count += 1
                return true
            }
            guard let lock = tryLock(for: dest) else { return false }
            table.entries[path] = (lock, 1)
            return true
        }
        return taken ? InUseHold(path: path) : nil
    }

    /// Make `lock` — `dest`'s writer lock, just taken with `tryLock` — the first share of
    /// `holdInUse`'s entry for it. No entry can exist yet: while one does, `tryLock` fails.
    package static func adoptInUse(_ lock: InstanceLock, for dest: URL) -> InUseHold {
        let path = lockURL(for: dest).standardizedFileURL.path
        let duplicate = inUse.withLock { table -> InstanceLock? in
            if table.entries[path] != nil { table.entries[path]!.count += 1; return lock }
            table.entries[path] = (lock, 1)
            return nil
        }
        duplicate?.release()
        return InUseHold(path: path)
    }

    /// Holders currently sharing `dest`'s in-use lock in this process (0: none). For tests.
    package static func inUseCount(_ dest: URL) -> Int {
        let path = lockURL(for: dest).standardizedFileURL.path
        return inUse.withLock { $0.entries[path]?.count ?? 0 }
    }

    /// One share of a `holdInUse` lock. `release()` is idempotent and also runs on deinit.
    package final class InUseHold: @unchecked Sendable {
        private let path: String
        private let released = Locked(false)

        fileprivate init(path: String) { self.path = path }

        /// Still holding its share (not yet released).
        package var isHeld: Bool { !released.value }

        package func release() {
            guard !released.withLock({ r in defer { r = true }; return r }) else { return }
            let last = Downloader.inUse.withLock { table -> InstanceLock? in
                guard let entry = table.entries[path] else { return nil }
                if entry.count > 1 { table.entries[path]!.count -= 1; return nil }
                table.entries[path] = nil
                return entry.lock
            }
            last?.release()   // outside the table lock: close(2) can't stall other holders
        }

        deinit { release() }
    }

    /// The `holdInUse` table: one `InstanceLock` per lock path, with its holder count.
    private final class InUseTable: @unchecked Sendable {
        private let lock = NSLock()
        var entries: [String: (lock: InstanceLock, count: Int)] = [:]
        func withLock<R>(_ body: (InUseTable) -> R) -> R {
            lock.lock(); defer { lock.unlock() }
            return body(self)
        }
    }
    private static let inUse = InUseTable()

    /// Wait until nothing holds `dest`'s writer lock: a blocking `flock` on a detached thread,
    /// woken by the holder's release (an event, not a poll). Takes the lock only to learn it was
    /// free and lets go at once — the caller retries `download`. One thread per lock path,
    /// however many callers wait on it. Cancelling returns at once; the thread drops the lock
    /// as soon as it gets it (closing an fd blocked in `flock` would hang the closer).
    package static func waitUntilUnlocked(_ dest: URL) async throws {
        let path = lockURL(for: dest).path
        let id = parked.withLock { p -> UInt64 in
            p.nextID &+= 1
            p.unregistered.insert(p.nextID)
            return p.nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (waiter: Waiter) in
                let (cancelled, spawn) = parked.withLock { p -> (Bool, Bool) in
                    // Already gone from `unregistered`: the cancel handler ran first.
                    guard p.unregistered.remove(id) != nil else { return (true, false) }
                    let spawn = p.waiters[path] == nil
                    p.waiters[path, default: [:]][id] = waiter
                    return (false, spawn)
                }
                if cancelled { waiter.resume(throwing: CancellationError()); return }
                if spawn { Thread.detachNewThread { awaitRelease(path) } }
            }
        } onCancel: {
            let waiter = parked.withLock { p -> Waiter? in
                if p.unregistered.remove(id) != nil { return nil }
                return p.waiters[path]?.removeValue(forKey: id)
            }
            waiter?.resume(throwing: CancellationError())
        }
    }

    private typealias Waiter = CheckedContinuation<Void, Error>

    /// Callers parked in `waitUntilUnlocked`, by lock path. An entry exists while its thread
    /// is blocked in `flock`.
    private struct Parked {
        var nextID: UInt64 = 0
        var unregistered: Set<UInt64> = []
        var waiters: [String: [UInt64: Waiter]] = [:]
    }
    private static let parked = Locked(Parked())

    /// The parked thread for `path`: block until the lock is free, then wake every waiter.
    private static func awaitRelease(_ path: String) {
        var failure: Error?
        let fd = open(path, O_RDONLY | O_CREAT | O_CLOEXEC, 0o644)
        if fd < 0 {
            failure = Failure(message: "Download failed. Try again.")
        } else {
            var rc = flock(fd, LOCK_EX)
            while rc != 0 && errno == EINTR { rc = flock(fd, LOCK_EX) }
            if rc != 0 { failure = Failure(message: "Download failed. Try again.") }
            close(fd) // releases the lock
        }
        let waiters = parked.withLock { $0.waiters.removeValue(forKey: path) } ?? [:]
        for waiter in waiters.values {
            if let failure { waiter.resume(throwing: failure) } else { waiter.resume() }
        }
    }

    private static func removePartial(for dest: URL) {
        let partial = partialURL(for: dest)
        try? FileManager.default.removeItem(at: partial)
        try? FileManager.default.removeItem(at: validatorURL(for: dest))
    }

    /// Synchronous bridge for callers already on a background thread (the updater's
    /// blocking `stage`). Never call it on the main thread.
    package static func downloadBlocking(from url: URL, to dest: URL, userAgent: String) -> Error? {
        let result = Locked<Failure?>(nil)
        let sem = DispatchSemaphore(value: 0)
        Task.detached {
            do { try await download(from: url, to: dest, userAgent: userAgent) }
            catch { result.value = Failure(message: error.localizedDescription) }
            sem.signal()
        }
        sem.wait()
        return result.value
    }

    /// Delegate state. Every member is touched only on `queue` (a serial OperationQueue that
    /// URLSession delivers callbacks on), hence `@unchecked Sendable`.
    private final class Sink: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        let queue: OperationQueue = {
            let q = OperationQueue()
            q.maxConcurrentOperationCount = 1
            q.name = "dev.velox.download"
            return q
        }()
        static let canceledMessage = "Download canceled."
        /// Set by the cancel handler (on `queue`): a setup operation that runs after it never
        /// starts the request.
        var cancelled = false
        /// The caller waiting for this attempt, from the setup operation until the outcome.
        private var continuation: CheckedContinuation<Outcome, Error>?
        /// An outcome that arrived with no continuation installed yet, delivered by `install`.
        /// (Defensive: the setup operation resumes the task only after installing, so today a
        /// completion can't precede it — but a lost outcome is a hang, so none is ever dropped.)
        private var pending: Result<Outcome, Error>?
        private let partial: URL
        private let validatorURL: URL
        private let requestedOffset: UInt64
        private let progress: (@Sendable (DownloadProgress) -> Void)?
        private var handle: FileHandle?
        private var written: UInt64 = 0
        private var total: UInt64?
        private var throttle = PercentThrottle()
        private var lastReport: UInt64 = 0
        private var failure: Error?
        private var restart = false

        init(partial: URL, validatorURL: URL, offset: UInt64,
             progress: (@Sendable (DownloadProgress) -> Void)?) {
            self.partial = partial
            self.validatorURL = validatorURL
            self.requestedOffset = offset
            self.progress = progress
        }

        /// Install the caller's continuation (on `queue`), delivering a stashed outcome at once.
        func install(_ cont: CheckedContinuation<Outcome, Error>) {
            if let pending {
                self.pending = nil
                cont.resume(with: pending)
            } else {
                continuation = cont
            }
        }

        /// Resume the caller exactly once, or keep the outcome for `install`.
        private func finish(_ result: Result<Outcome, Error>) {
            if let continuation {
                self.continuation = nil
                continuation.resume(with: result)
            } else if pending == nil {
                pending = result
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive response: URLResponse,
                        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
            guard let http = response as? HTTPURLResponse else {
                Log.warn("download: \(partial.lastPathComponent): not an HTTP response")
                failure = Failure(message: "Download failed. Try again.")
                completionHandler(.cancel); return
            }
            let fm = FileManager.default
            do {
                switch http.statusCode {
                case 416 where requestedOffset > 0:
                    restart = true
                    completionHandler(.cancel); return
                case 206 where requestedOffset > 0:
                    // Resume: append after what we have — only if the range starts exactly there.
                    guard let range = http.value(forHTTPHeaderField: "Content-Range"),
                          range.hasPrefix("bytes \(requestedOffset)-") else {
                        restart = true
                        completionHandler(.cancel); return
                    }
                    let fh = try FileHandle(forWritingTo: partial)
                    try fh.seekToEnd()
                    handle = fh
                    written = requestedOffset
                case 200...299:
                    // Full body (fresh start, or the server ignored/refused the range).
                    try? fm.removeItem(at: partial)
                    guard fm.createFile(atPath: partial.path, contents: nil) else {
                        Log.warn("download: couldn't create \(partial.path)")
                        throw Failure(message: "Couldn't save the download.")
                    }
                    handle = try FileHandle(forWritingTo: partial)
                    written = 0
                    // Remember what identifies these bytes, so a later resume can't splice
                    // onto a changed file (If-Range turns a mismatch into a 200).
                    let validator = http.value(forHTTPHeaderField: "ETag")
                        ?? http.value(forHTTPHeaderField: "Last-Modified")
                    try? fm.removeItem(at: validatorURL)
                    if let validator, !validator.hasPrefix("W/") {
                        try? validator.write(to: validatorURL, atomically: true, encoding: .utf8)
                    }
                default:
                    Log.warn("download: \(partial.lastPathComponent): HTTP \(http.statusCode)")
                    throw Failure(message: http.statusCode >= 500
                                  ? "Server error. Try again later." : "File not available.")
                }
            } catch {
                failure = error
                completionHandler(.cancel); return
            }
            if http.expectedContentLength > 0 {
                total = written + UInt64(http.expectedContentLength)
            }
            report()
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard let handle, failure == nil else { return }
            do {
                try handle.write(contentsOf: data)
                written += UInt64(data.count)
                report()
            } catch {
                failure = Failure(message: "Couldn't save the download: \(error.localizedDescription)")
                dataTask.cancel()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if restart {
                try? handle?.close(); handle = nil
                finish(.success(.restart))
                return
            }
            var outcome: Error? = failure ?? error
            if outcome == nil, let total, written != total {
                outcome = Failure(message: "Download incomplete. Try again.")
            }
            if outcome == nil, handle == nil {
                Log.warn("download: \(partial.lastPathComponent): no data")
                outcome = Failure(message: "Download failed. Try again.")
            }
            try? handle?.close()
            handle = nil
            if let outcome {
                finish(.failure((outcome as? Failure) ?? Failure(
                    message: (outcome as NSError).code == NSURLErrorCancelled
                        ? Sink.canceledMessage : "Download failed: \(outcome.localizedDescription)")))
            } else {
                total = written   // done: the last report is always 100 %
                report(force: true)
                finish(.success(.done))
            }
        }

        /// On a new whole percent, or ~0.3 s after the last report, whichever comes first.
        private func report(force: Bool = false) {
            guard let progress else { return }
            let update = DownloadProgress(written: Int64(written), total: total.map(Int64.init))
            let newPercent = update.fraction.map { throttle.step($0) != nil } ?? false
            let now = DispatchTime.now().uptimeNanoseconds
            guard force || newPercent || now - lastReport >= 300_000_000 else { return }
            lastReport = now
            progress(update)
        }
    }
}
