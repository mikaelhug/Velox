import Foundation
import VeloxCore

// Recovery paths that only show up across a sequence of real operations: a Cancel landing
// before a download attempt starts, and "Start a New List" followed by ordinary writes.

@MainActor func runManifestRecoveryTests() {
    downloaderEarlyCancelTests()
    quarantineKeepsBackupTests()
}

/// A task cancelled before `Downloader.download` reaches its request: the cancel handler runs
/// first. The call must still return (never hang on an un-resumed continuation), say it was
/// canceled without having sent a request, and free `<dest>.lock`.
@MainActor private func downloaderEarlyCancelTests() {
    section("Downloader: cancel before the attempt starts")
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent("velox-dl-cancel-\(getpid())")
    try? fm.createDirectory(at: base, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: base) }
    // Port 9 (discard) on loopback: nothing listens, so a request that did go out would fail
    // with a connection error rather than "Download canceled.".
    let url = URL(string: "http://127.0.0.1:9/file")!

    for round in 1...20 {
        let dest = base.appendingPathComponent("file-\(round).bin")
        let result = Locked<String?>(nil)
        let sem = DispatchSemaphore(value: 0)
        Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            do { try await Downloader.download(from: url, to: dest); result.value = "returned" }
            catch { result.value = error.localizedDescription }
            sem.signal()
        }
        guard sem.wait(timeout: .now() + 10) == .success else {
            check(false, "an early cancel returns (round \(round)) — hung")
            return
        }
        if result.value != "Download canceled." {
            equal(result.value, "Download canceled.", "early cancel reports a cancel (round \(round))")
            return
        }
        guard let lock = Downloader.tryLock(for: dest) else {
            check(false, "the download lock is free after an early cancel (round \(round))")
            return
        }
        lock.release()
        if fm.fileExists(atPath: dest.path) {
            check(false, "nothing appears at dest after an early cancel (round \(round))")
            return
        }
    }
    check(true, "20 early cancels: each returns at once, reports a cancel, frees the lock")
}

/// "Start a New List" moves the unreadable manifest aside. The `.bak` (the last good list)
/// must go with it: left in place, the second write of the new list overwrote it.
@MainActor private func quarantineKeepsBackupTests() {
    section("JSONManifest: quarantine keeps the last good copy")
    let fm = FileManager.default
    let sandbox = fm.temporaryDirectory.appendingPathComponent("velox-quarantine-\(getpid())")
    try? fm.removeItem(at: sandbox)
    try? fm.createDirectory(at: sandbox, withIntermediateDirectories: true)
    setenv("VELOX_HOME", sandbox.path, 1)
    defer { unsetenv("VELOX_HOME"); try? fm.removeItem(at: sandbox) }
    let root = sandbox.resolvingSymlinksInPath()
    let live = root.appendingPathComponent("networks.json")
    let bak = root.appendingPathComponent("networks.json.bak")

    guard (try? MachineNetworkStore.create(name: "A", gateway: "10.60.0.0/24", hostSubnets: [])) != nil,
          (try? MachineNetworkStore.create(name: "B", gateway: "10.61.0.0/24", hostSubnets: [])) != nil
    else { check(false, "two networks created in the sandbox"); return }
    guard let goodBak = try? Data(contentsOf: bak) else { check(false, "a .bak exists after two writes"); return }

    try? "{nope".write(to: live, atomically: true, encoding: .utf8)
    guard let quarantined = try? MachineNetworkStore.quarantineCorruptManifest() else {
        check(false, "quarantine of a corrupt list succeeds"); return
    }
    let keptBak = quarantined.appendingPathExtension("bak")
    equal(try? Data(contentsOf: keptBak), goodBak, "the last good copy moves aside with the bad file")
    check(!fm.fileExists(atPath: bak.path), "…leaving no .bak for the new list to overwrite")
    equal(try? String(contentsOf: quarantined, encoding: .utf8), "{nope", "the bad file is kept as is")

    // The new list's first two writes: the second one backs up over `.bak`.
    _ = try? MachineNetworkStore.create(name: "C", gateway: "10.62.0.0/24", hostSubnets: [])
    _ = try? MachineNetworkStore.create(name: "D", gateway: "10.63.0.0/24", hostSubnets: [])
    equal(try? Data(contentsOf: keptBak), goodBak, "the kept copy survives the new list's writes")

    // A second reset in the same second never replaces the first quarantine.
    try? "{again".write(to: live, atomically: true, encoding: .utf8)
    guard let second = try? MachineNetworkStore.quarantineCorruptManifest() else {
        check(false, "a second quarantine succeeds"); return
    }
    check(second != quarantined, "a second quarantine gets its own name (\(second.lastPathComponent))")
    equal(try? String(contentsOf: quarantined, encoding: .utf8), "{nope", "…the first bad file is untouched")
    equal(try? Data(contentsOf: keptBak), goodBak, "…and so is the first kept copy")
    check(fm.fileExists(atPath: second.appendingPathExtension("bak").path),
          "…while the new list's .bak moves aside with the second bad file")
}
