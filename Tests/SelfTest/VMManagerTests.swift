import Foundation
import Virtualization
import VeloxCore

// VMManager's VM-feature surface, exercised without a machine (the selftest binary carries no
// virtualization entitlement, so nothing here boots): labels and queues, every operation's
// "no VM" answer, and that a stop with nothing running completes instead of hanging.

// main.swift runs on the main actor via top-level `await`, so this is `async` and the
// call site is `await runVMManagerTests()`.
@MainActor func runVMManagerTests() async {
    section("VMManager (no machine)")

    let engine = VMManager()
    equal(engine.label, "dev.velox.vm", "engine manager keeps its queue label")
    equal(engine.label, VMManager.engineLabel, "engineLabel names the engine")
    equal(engine.queue.label, "dev.velox.vm", "engine queue label unchanged")

    let manager = VMManager(label: "dev.velox.vm.ab12cd34")
    equal(manager.queue.label, "dev.velox.vm.ab12cd34", "user VM gets its own queue")
    check(manager.queue !== engine.queue, "queues are distinct per manager")

    func notRunning(_ result: Result<Void, Error>?) -> Bool {
        guard case .failure(let error)? = result, let velox = error as? VeloxError,
              case .vmNotRunning = velox else { return false }
        return true
    }

    nonisolated(unsafe) var results: [String: Result<Void, Error>] = [:]
    nonisolated(unsafe) var usbAttach: Result<UUID, Error>?
    nonisolated(unsafe) var stopped = 0
    nonisolated(unsafe) var states: [VZVirtualMachine.State] = []
    let group = DispatchGroup()
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("velox-vmm-\(getpid())")

    // Every callback below runs on the manager's serial queue, so the shared vars are
    // written from one queue only and read after the group drains.
    manager.onStateChange { states.append($0) }
    for (name, op) in [
        ("pause", manager.pause), ("resume", manager.resume),
        ("save", { manager.save(to: url, refusing: "suspend", completion: $0) }),
        ("requestStop", manager.requestStop),
        ("detachUSB", { manager.detachUSB(UUID(), completion: $0) }),
    ] as [(String, (@escaping @Sendable (Result<Void, Error>) -> Void) -> Void)] {
        group.enter()
        op { results[name] = $0; group.leave() }
    }
    group.enter()
    manager.attachUSB(diskImage: url, readOnly: true) { usbAttach = $0; group.leave() }
    group.enter()
    manager.forceStop { stopped += 1; group.leave() }
    group.enter()
    manager.forceStop { stopped += 1; group.leave() }

    let drained = await vmmDrained(group, within: 5)
    check(drained, "every no-VM call completes (none hangs)")
    guard drained else { return }
    for name in ["pause", "resume", "save", "requestStop", "detachUSB"] {
        check(notRunning(results[name]), "\(name) without a VM → vmNotRunning")
    }
    if case .failure(let error)? = usbAttach, let velox = error as? VeloxError,
       case .vmNotRunning = velox {
        check(true, "attachUSB without a VM → vmNotRunning")
    } else {
        check(false, "attachUSB without a VM → vmNotRunning")
    }
    equal(stopped, 2, "forceStop with nothing running drains every completion")
    // The found/not-found detach (Eject): no VM → vmNotRunning, never a "detached".
    nonisolated(unsafe) var reported: Result<Bool, Error>?
    let reportGroup = DispatchGroup()
    reportGroup.enter()
    manager.detachUSB(reporting: UUID()) { reported = $0; reportGroup.leave() }
    if await vmmDrained(reportGroup, within: 5), case .failure(let error)? = reported,
       let velox = error as? VeloxError, case .vmNotRunning = velox {
        check(true, "detachUSB(reporting:) without a VM → vmNotRunning")
    } else {
        check(false, "detachUSB(reporting:) without a VM → vmNotRunning")
    }
    await restoreImageHoldTests()
    check(states.isEmpty, "onStateChange reports nothing while no machine exists")

    let adaptor = await manager.makeViewAdaptor()
    check(adaptor == nil, "makeViewAdaptor without a VM → nil")

    equal(VMManager.stateName(.paused), "paused", "stateName is short")
    equal(VMManager.stateName(.error), "failed", "error state reads failed")
    runVMManagerStopRetryTests()
    runVMManagerStaleCallbackTests()
}

/// `DispatchGroup.wait` is unavailable in async code, so race `notify` against a deadline.
/// Nonisolated on purpose: closures formed inside the `@MainActor` test would inherit main-actor
/// isolation and trap when dispatch runs them on a global queue.
private nonisolated func vmmDrained(_ group: DispatchGroup, within seconds: Double) async -> Bool {
    await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
        let lock = NSLock()
        nonisolated(unsafe) var resumed = false
        let finish: @Sendable (Bool) -> Void = { ok in
            lock.lock(); defer { lock.unlock() }
            guard !resumed else { return }
            resumed = true
            done.resume(returning: ok)
        }
        group.notify(queue: .global()) { finish(true) }
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { finish(false) }
    }
}

/// A Force Stop parked while the machine was transitional must be retried when it settles,
/// whatever got it there (pause, resume, save, restore, boot). Pins the observer's rule:
/// every transitional state is non-retryable and every settled state retries.
@MainActor private func runVMManagerStopRetryTests() {
    section("VMManager stop retry")
    for state in [VZVirtualMachine.State.starting, .pausing, .resuming, .stopping, .saving, .restoring] {
        check(!VMManager.stopRetryable(state), "\(VMManager.stateName(state)) parks a stop")
    }
    for state in [VZVirtualMachine.State.running, .paused, .stopped, .error] {
        check(VMManager.stopRetryable(state), "\(VMManager.stateName(state)) retries a parked stop")
    }
}

/// A late callback (restore failure, boot failure, stop completion, install, delegate stop)
/// for machine A must not clear a newer machine B. VZ machines can't be built here (no
/// entitlement), so pin the one predicate every clearing path asks.
@MainActor private func runVMManagerStaleCallbackTests() {
    section("VMManager stale callbacks")
    let a = NSObject(), b = NSObject()
    check(VMManager.isCurrent(a, of: a), "current machine's callback acts")
    check(!VMManager.isCurrent(a, of: b), "A's late callback leaves B alone")
    check(!VMManager.isCurrent(a, of: nil), "callback after clear is a no-op")
}

/// `MacInstaller.RestoreImageHold` keeps a cached IPSW's download lock from verification to the
/// install's end, and `fetchLatestSupported` returns at once when cancelled.
@MainActor private func restoreImageHoldTests() async {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("velox-ipsw-hold-\(getpid())")
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let ipsw = dir.appendingPathComponent("TEST1.ipsw")
    fm.createFile(atPath: ipsw.path, contents: Data([0]))
    let hold = MacInstaller.RestoreImageHold(url: ipsw, lock: Downloader.tryLock(for: ipsw))
    check(hold.holdsLock, "hold owns the image's download lock")
    check(Downloader.tryLock(for: ipsw) == nil, "a Clear can't take a held image's lock")
    equal(MacInstaller.evictCache(in: dir, keeping: nil), 0, "eviction skips a held image")
    check(fm.fileExists(atPath: ipsw.path), "…and the image stays")
    hold.release()
    hold.release()
    check(!hold.holdsLock, "release is idempotent")
    let after = Downloader.tryLock(for: ipsw)
    check(after != nil, "released: the lock is free again")
    after?.release()

    // Already cancelled: no catalog lookup is made, the call returns CancellationError.
    let task = Task { () -> Bool in
        withUnsafeCurrentTask { $0?.cancel() }
        do { _ = try await MacInstaller.fetchLatestSupported(); return false }
        catch is CancellationError { return true }
        catch { return false }
    }
    check(await task.value, "a cancelled catalog lookup throws CancellationError at once")
}
