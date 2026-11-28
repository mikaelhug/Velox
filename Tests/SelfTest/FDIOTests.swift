import Foundation
import VeloxCore

// FDIO.writeAll is the one EINTR/short-write loop (§10), public so the app's VM console tail
// uses it too instead of its own copy. (The VM lifecycle rules beside that change — the start
// gate and the restore-failure classification — live in the VeloxApp executable, which the
// selftest can't import.)

@MainActor func runFDIOTests() {
    section("FDIO.writeAll")

    // A payload bigger than a pipe's buffer (16–64 KiB): only a loop over short writes gets
    // all of it through, in order.
    var fds: [Int32] = [-1, -1]
    check(pipe(&fds) == 0, "pipe")
    let payload = (0..<(512 * 1024)).map { UInt8(truncatingIfNeeded: $0 &* 31) }
    let reader = fds[0]
    let received = Locked([UInt8]())
    let readDone = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        var buf = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = buf.withUnsafeMutableBytes { read(reader, $0.baseAddress, $0.count) }
            if n <= 0 { break }
            received.withLock { $0.append(contentsOf: buf[0..<n]) }
        }
        readDone.signal()
    }
    check(FDIO.writeAll(fds[1], payload), "a large buffer is written whole")
    close(fds[1])
    check(readDone.wait(timeout: .now() + 5) == .success, "reader saw EOF")
    check(received.value == payload, "bytes arrive complete and in order")
    close(reader)

    // The peer gone: EPIPE (SIGPIPE is ignored by the runner, as by the app) → false, no spin.
    var gone: [Int32] = [-1, -1]
    check(pipe(&gone) == 0, "pipe")
    close(gone[0])
    check(!FDIO.writeAll(gone[1], [1, 2, 3]), "a closed read end returns false")
    close(gone[1])

    // A bad fd: false at once.
    check(!FDIO.writeAll(-1, Data([1])), "an invalid fd returns false")

    // Nothing to write: true without a syscall's verdict mattering.
    check(FDIO.writeAll(-1, [UInt8]()), "an empty buffer is trivially written")
}
