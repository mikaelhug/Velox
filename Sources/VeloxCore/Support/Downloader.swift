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
///   downloading." instead of sharing — and destroying — the first one's partial file.
/// - **Event-driven progress** (§8): `progress` fires as bytes arrive, at most once per
///   whole percent. Values are 0…1, or nil while the total is unknown.
public enum Downloader {
    public struct Failure: Error, LocalizedError, Sendable {
        public let message: String
        public var errorDescription: String? { message }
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
                                progress: (@Sendable (Double?) -> Void)? = nil) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        // The one non-blocking try-lock (`InstanceLock`, §10): held for the whole transfer,
        // where FileLock's bounded wait would be wrong both ways. `flock` is per open file, so
        // two tasks in this process exclude each other too.
        let lock: InstanceLock
        do { lock = try InstanceLock(at: lockURL(for: dest), busy: .machine("Already downloading.")) }
        catch VeloxError.machine(let message) { throw Failure(message: message) }
        defer { lock.release() }
        if reuseExisting, fm.fileExists(atPath: dest.path) { return }
        let partial = partialURL(for: dest)
        // A resume the server can't honour (416, or a range that doesn't start where our bytes
        // end) discards the partial file and starts over — once.
        if try await attempt(url, partial: partial, userAgent: userAgent,
                             idleTimeout: idleTimeout, progress: progress) == .restart {
            removePartial(for: dest)
            guard try await attempt(url, partial: partial, userAgent: userAgent,
                                    idleTimeout: idleTimeout, progress: progress) == .done else {
                throw Failure(message: "Download failed: the server rejected the request.")
            }
        }

        // Complete: publish atomically.
        if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
        try fm.moveItem(at: partial, to: dest)
        try? fm.removeItem(at: partial.appendingPathExtension("validator"))
        Storage.fsyncDirectory(dest.deletingLastPathComponent())
    }

    private enum Outcome { case done, restart }

    /// One HTTP request: resume `partial` if it has bytes and a validator, else start fresh.
    private static func attempt(_ url: URL, partial: URL, userAgent: String,
                                idleTimeout: TimeInterval,
                                progress: (@Sendable (Double?) -> Void)?) async throws -> Outcome {
        let fm = FileManager.default
        let validatorURL = partial.appendingPathExtension("validator")
        var offset: UInt64 = 0
        var validator: String?
        if fm.fileExists(atPath: partial.path),
           let text = try? String(contentsOf: validatorURL, encoding: .utf8), !text.isEmpty {
            offset = (try? fm.attributesOfItem(atPath: partial.path)[.size] as? UInt64) ?? 0
            validator = text
        }
        // Bytes with no validator can't be resumed safely (nothing proves the file is the same).
        if offset == 0 { try? fm.removeItem(at: partial); try? fm.removeItem(at: validatorURL) }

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
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Outcome, Error>) in
                sink.queue.addOperation {
                    sink.continuation = cont
                    task.resume()
                }
            }
        } onCancel: {
            task.cancel()
        }
    }

    /// Where `download` keeps the in-flight bytes for `dest`.
    public static func partialURL(for dest: URL) -> URL {
        dest.appendingPathExtension("partial")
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

    private static func removePartial(for dest: URL) {
        let partial = partialURL(for: dest)
        try? FileManager.default.removeItem(at: partial)
        try? FileManager.default.removeItem(at: partial.appendingPathExtension("validator"))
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
        var continuation: CheckedContinuation<Outcome, Error>?
        private let partial: URL
        private let validatorURL: URL
        private let requestedOffset: UInt64
        private let progress: (@Sendable (Double?) -> Void)?
        private var handle: FileHandle?
        private var written: UInt64 = 0
        private var total: UInt64?
        private var lastPercent = -1
        private var failure: Error?
        private var restart = false

        init(partial: URL, validatorURL: URL, offset: UInt64,
             progress: (@Sendable (Double?) -> Void)?) {
            self.partial = partial
            self.validatorURL = validatorURL
            self.requestedOffset = offset
            self.progress = progress
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive response: URLResponse,
                        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
            guard let http = response as? HTTPURLResponse else {
                failure = Failure(message: "Download failed: not an HTTP response.")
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
                        throw Failure(message: "Couldn't create \(partial.lastPathComponent).")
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
                    throw Failure(message: "Download failed: HTTP \(http.statusCode).")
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
                continuation?.resume(returning: .restart); continuation = nil
                return
            }
            var outcome: Error? = failure ?? error
            if outcome == nil, let total, written != total {
                outcome = Failure(message: "Download ended early (\(written) of \(total) bytes).")
            }
            if outcome == nil, let handle {
                do { try handle.synchronize() } catch { outcome = error }
            } else if outcome == nil {
                outcome = Failure(message: "Download failed: no data.")
            }
            try? handle?.close()
            handle = nil
            if let outcome {
                continuation?.resume(throwing: (outcome as? Failure) ?? Failure(
                    message: (outcome as NSError).code == NSURLErrorCancelled
                        ? "Download cancelled." : "Download failed: \(outcome.localizedDescription)"))
            } else {
                progress?(1)
                continuation?.resume(returning: .done)
            }
            continuation = nil
        }

        private func report() {
            guard let progress else { return }
            guard let total, total > 0 else {
                if lastPercent != -2 { lastPercent = -2; progress(nil) }
                return
            }
            let pct = Int(Double(written) / Double(total) * 100)
            guard pct != lastPercent else { return }
            lastPercent = pct
            progress(min(1, Double(pct) / 100))
        }
    }
}
