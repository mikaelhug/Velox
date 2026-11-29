import Foundation
import VeloxCore
import Observation

/// Captures the guest's serial-console stream — kernel + `vinit` + `dockerd` output,
/// i.e. the engine's full diagnostic log — into a capped ring buffer for the
/// "Engine Logs" view. Pure host-side Swift (no guest change, no extra vsock verb):
/// the GUI hands the VM a pipe as its console write end (see `EngineController`), and
/// this drains the read end continuously on a background queue — so the VM never
/// blocks on a full pipe — publishing lines on the main actor, throttled.
@MainActor
@Observable
final class EngineLogStore {
    struct Line: Identifiable, Sendable { let id: Int; let text: String }

    private(set) var lines: [Line] = []
    var autoScroll = true
    var filter = ""
    /// Bumped on `clear()` so the text view knows to rebuild rather than append.
    private(set) var generation = 0

    private let capacity = 10_000
    private var nextID = 0
    /// Bytes after the last LF: a line still being written, or one that never ends — the
    /// guest's `login: ` prompt is the classic case. Emitted on its own once it has sat
    /// unchanged for `partialHold`, at a `mark()`, and when the stream ends, so it is neither
    /// hidden nor glued onto the next boot's first line.
    private var partial = ""
    /// When `partial` last grew; the flush only emits it after `partialHold` of quiet, so a
    /// line split across two reads is not cut in two.
    private var partialSince = ContinuousClock.now
    private static let partialHold: Duration = .milliseconds(50)
    private var pending: [Line] = []
    private var flushScheduled = false
    private var source: DispatchSourceRead?

    private static let ansi = try! NSRegularExpression(pattern: "\u{1B}\\[[0-9;]*m")

    var filteredLines: [Line] {
        filter.isEmpty ? lines : lines.filter { $0.text.localizedCaseInsensitiveContains(filter) }
    }

    /// Begin draining `handle` (the read end of the console pipe). Safe to call once.
    func attach(_ handle: FileHandle) {
        // Replace, don't silently skip: after a stop that timed out, `detach()` never ran and
        // the old source is still bound to the PREVIOUS pipe (whose write end a still-live VM
        // holds, so it never EOFs). Skipping left Engine Logs blank for the whole new boot.
        if source != nil {
            Log.warn("engine log: replacing a console reader that was never detached")
            detach()
        }
        // Own a DUP of the pipe's read fd. `cancel()` is asynchronous, and
        // `EngineController.cleanup()` releases the owning `Pipe` — closing its fd — on the
        // very next line after `detach()`. Reading or closing an fd out from under a live
        // DispatchSource is an fd-reuse bug and an EXC_GUARD crash, so give the source an fd
        // it owns and closes itself in the cancel handler.
        let fd = dup(handle.fileDescriptor)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeReadSource(
            fileDescriptor: fd, queue: DispatchQueue(label: "dev.velox.enginelog"))
        // The handler runs on the background queue above, so it MUST be non-isolated.
        // Declaring it `@Sendable` stops the compiler inferring `@MainActor` from this
        // `@MainActor` method (the SDK's @convention(block) param would silently accept
        // an isolated closure, then trap at runtime via swift_task_isCurrentExecutor).
        // It reads off-main and hops to the main actor only to ingest.
        let handler: @Sendable () -> Void = { [weak self] in
            var buf = [UInt8](repeating: 0, count: 16 * 1024)
            let n = read(fd, &buf, buf.count)
            // EOF: every write end is gone. A level-triggered read source keeps firing on a
            // stale EOF forever, so tear it down instead of spinning a core.
            if n == 0 {
                // Cancel on THIS queue, immediately. Hopping to the main actor first left the
                // level-triggered source re-firing until the hop landed — one hop per fire,
                // spinning `dev.velox.enginelog` and flooding the main actor with a burst of
                // no-op detaches. `cancel()` is idempotent, so the `detach` below (which also
                // clears the stored reference) stays correct.
                src.cancel()
                // Only if this source is still the store's: a new boot may already have
                // attached its own pipe by the time this lands, and a bare `detach()` would
                // cancel THAT one — a blank console for the whole new run.
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.detach(ifCurrent: src) } }
                return
            }
            guard n > 0 else { return }   // EINTR/EAGAIN — wait for the next event
            let chunk = String(decoding: buf[0 ..< n], as: UTF8.self)
            // `DispatchQueue.main`, not a `Task` per chunk: the main queue is FIFO, so chunks
            // (and the EOF detach after them) are ingested in the order they were read.
            // Unstructured tasks carry no such ordering guarantee.
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.ingest(chunk) } }
        }
        src.setEventHandler(handler: handler)
        // `@Sendable` for the same reason as the event handler above, and it is NOT optional:
        // a cancel handler always runs on the source's queue, but written inline it inherits
        // `@MainActor` from this `@MainActor` method — and the SDK's `@convention(block)`
        // parameter accepts that silently, so the mismatch only shows up as a runtime
        // `swift_task_isCurrentExecutor` trap when the handler actually fires. Which it does
        // on **every engine stop** that the process outlives: `cleanup()` → `detach()` →
        // `cancel()`. Quitting the app hid it (the process exits first); a workspace switch
        // stops and keeps running, so it crashed every time.
        let onCancel: @Sendable () -> Void = { close(fd) }
        src.setCancelHandler(handler: onCancel)
        src.resume()
        source = src
    }

    /// Stop draining. Whatever unterminated tail the stream ended on is kept as a line.
    func detach() {
        source?.cancel()
        source = nil
        emitPartial()
        scheduleFlush()
    }

    /// `detach()`, but only while `src` is still the attached source (the EOF path).
    private func detach(ifCurrent src: DispatchSourceRead) {
        guard let source, source === src else { return }
        detach()
    }

    func clear() {
        lines.removeAll(keepingCapacity: true)
        pending.removeAll(keepingCapacity: true)
        generation += 1
    }

    /// Insert a separator line of our own into the console stream.
    ///
    /// The buffer deliberately survives a stop, so the user can still read why the engine
    /// went down — which means a workspace switch would otherwise run two workspaces' boot
    /// logs together with nothing marking the seam.
    func mark(_ text: String) {
        emitPartial()   // the previous run's unterminated tail is its own line, not the seam's
        appendLine("── velox: \(text) ──")
        scheduleFlush()
    }

    // MARK: - Ingest

    private func ingest(_ chunk: String) {
        // The guest serial console terminates lines with CRLF. In a Swift String,
        // "\r\n" is a *single* grapheme cluster, so `firstIndex(of: "\n")` never
        // matches (there is no standalone "\n" Character to find) and nothing would
        // ever split into lines — leaving the Engine Logs view empty. Strip the CR so
        // lines break on the LF; this also makes a CRLF that straddles two reads split
        // cleanly, with no spurious blank line.
        let text = chunk.replacingOccurrences(of: "\r", with: "")
        guard !text.isEmpty else { return }
        partial += text
        while let nl = partial.firstIndex(of: "\n") {
            appendLine(String(partial[..<nl]))
            partial = String(partial[partial.index(after: nl)...])
        }
        partialSince = .now
        scheduleFlush()
    }

    /// Move a non-empty `partial` into `pending` as a line of its own.
    private func emitPartial() {
        guard !partial.isEmpty else { return }
        appendLine(partial)
        partial = ""
    }

    private func appendLine(_ raw: String) {
        let stripped = Self.ansi.stringByReplacingMatches(
            in: raw, range: NSRange(raw.startIndex..., in: raw), withTemplate: "")
        pending.append(Line(id: nextID, text: stripped))
        nextID += 1
    }

    private func scheduleFlush(after delay: Duration = partialHold) {
        guard !flushScheduled else { return }
        flushScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            self?.flush()
        }
    }

    private func flush() {
        flushScheduled = false
        if !partial.isEmpty {
            // No LF yet. A prompt that has sat this long is never getting one; a line still
            // arriving gets the rest of the hold before it is cut.
            let quiet = ContinuousClock.now - partialSince
            if quiet >= Self.partialHold {
                emitPartial()
            } else {
                scheduleFlush(after: Self.partialHold - quiet)
            }
        }
        guard !pending.isEmpty else { return }
        lines.append(contentsOf: pending)
        pending.removeAll(keepingCapacity: true)
        if lines.count > capacity {
            lines.removeFirst(lines.count - capacity)
        }
    }
}
