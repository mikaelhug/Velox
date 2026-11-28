import Foundation
import VeloxCore

/// Feeds a running Linux VM's `console.log` into its session's `EngineLogStore` — the one
/// console ring buffer (§10), shown by the VM window's Console sheet through the engine's
/// own `EngineLogsView` — over a pipe, exactly as the engine's console reaches its store. VZ
/// writes the file (`VZFileSerialPortAttachment`); a vnode source on it wakes this on every
/// append, so nothing polls. Best-effort by design (S10: firmware and installers write nothing).
///
/// Confined to `queue`: every mutable field is touched only there.
final class ConsoleTail: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.velox.vm.console")
    private var source: DispatchSourceFileSystemObject?
    private var fileFD: Int32 = -1
    private var writeFD: Int32 = -1
    private var offset: off_t

    /// Start at `offset` (this boot's first byte). Returns nil when the file can't be opened.
    @MainActor init?(file: URL, from offset: off_t, into store: EngineLogStore) {
        self.offset = offset
        let fd = open(file.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        var fds: [Int32] = [-1, -1]
        guard pipe(&fds) == 0 else { close(fd); return nil }
        fileFD = fd
        writeFD = fds[1]
        // The store dups the read end; ours is closed right after.
        store.attach(FileHandle(fileDescriptor: fds[0], closeOnDealloc: false))
        close(fds[0])
        queue.async { self.arm() }
    }

    private func arm() {
        guard fileFD >= 0 else { return }   // stopped before it was armed
        let fd = fileFD
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.extend, .write, .delete, .rename], queue: queue)
        src.setEventHandler { [weak self] in
            guard let self else { return }
            if src.data.contains(.delete) || src.data.contains(.rename) { self.stopOnQueue(); return }
            self.drain()
        }
        // The source owns the file fd from here: close it only once the source has let go of
        // it, never while it is still registered (fd reuse / EXC_GUARD — as `EngineLogStore`).
        src.setCancelHandler { close(fd) }
        source = src
        src.resume()
        drain()
    }

    /// Copy everything appended since the last read. On `queue`.
    private func drain() {
        guard fileFD >= 0, writeFD >= 0 else { return }
        var buf = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = buf.withUnsafeMutableBytes { pread(fileFD, $0.baseAddress, $0.count, offset) }
            if n <= 0 { break }
            offset += off_t(n)
            // The one EINTR/short-write loop (§10). False: the store closed its end.
            let sent = buf.withUnsafeBytes { FDIO.writeAll(writeFD, UnsafeRawBufferPointer(rebasing: $0[..<n])) }
            if !sent { stopOnQueue(); return }
        }
    }

    /// Stop tailing. The write end closes, so the store sees EOF and detaches itself.
    func stop() { queue.async { self.stopOnQueue() } }

    private func stopOnQueue() {
        if let source {
            source.cancel()   // its cancel handler closes the file fd
            self.source = nil
        } else if fileFD >= 0 {
            close(fileFD)   // never armed: nothing else owns it
        }
        fileFD = -1   // `drain`'s guard: no further reads
        if writeFD >= 0 { close(writeFD); writeFD = -1 }
    }
}
