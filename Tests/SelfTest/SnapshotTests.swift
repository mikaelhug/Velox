import Foundation
import VeloxCore

// MachineSnapshots: checkpoint create → mutate → revert byte-identical, live checkpoints and
// their reusable state, the revert journal's crash recovery, the saved-state invariant, run-lock
// refusals. All against a sandboxed VELOX_HOME and a temp bundle — never the real ~/.velox.

@MainActor func runSnapshotTests() {
    section("MachineSnapshots")
    snapshotDirtyPageCloneTest()
    snapshotWithBundle("basic", snapshotPoweredOffRevertTest)
    snapshotWithBundle("live", snapshotLiveRevertTest)
    snapshotWithBundle("diskonly", snapshotDiskOnlyRevertTest)
    snapshotWithBundle("race", snapshotDeleteRevertRaceTest)
    snapshotWithBundle("journal", snapshotJournalRecoveryTest)
    snapshotWithBundle("saved", snapshotSavedStateTest)
    snapshotWithBundle("lock", snapshotRunLockTest)
}

// MARK: - Fixtures

@MainActor private func snapshotWithBundle(_ tag: String,
                                           _ body: @MainActor (MachineBundle) throws -> Void) {
    let fm = FileManager.default
    let sandbox = fm.temporaryDirectory
        .appendingPathComponent("velox-snap-\(tag)-\(getpid())").resolvingSymlinksInPath()
    try? fm.removeItem(at: sandbox)
    try? fm.createDirectory(at: sandbox, withIntermediateDirectories: true)
    setenv("VELOX_HOME", sandbox.appendingPathComponent("home").path, 1)
    defer { unsetenv("VELOX_HOME"); try? fm.removeItem(at: sandbox) }
    do {
        var spec = MachineSpec.defaults(for: .linux, name: "Snap \(tag)", hostCPUs: 8,
                                        hostMemory: 16 << 30)
        spec.disks = [MachineSpec.DiskSpec(sizeBytes: MachineSpec.minimumDiskBytes(for: .linux))]
        let bundle = try MachineBundle.create(in: sandbox, spec: spec)
        try body(bundle)
    } catch {
        check(false, "snapshots[\(tag)] threw: \(error)")
    }
}

/// Offsets spread over the sparse disk: start, a middle block, deep in.
private let snapOffsets: [UInt64] = [0, 1 << 20, 3 << 30]

private func snapWrite(_ url: URL, _ tag: String) throws {
    let fh = try FileHandle(forWritingTo: url)
    defer { try? fh.close() }
    for off in snapOffsets {
        try fh.seek(toOffset: off)
        try fh.write(contentsOf: Data("\(tag)@\(off)".utf8) + Data(repeating: 0xA5, count: 4096))
    }
}

private func snapRead(_ url: URL) -> [Data] {
    guard let fh = try? FileHandle(forReadingFrom: url) else { return [] }
    defer { try? fh.close() }
    return snapOffsets.map { off in
        (try? fh.seek(toOffset: off)).flatMap { _ in try? fh.read(upToCount: 4200) } ?? Data()
    }
}

private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

@MainActor private func throwsError(_ body: () throws -> Void) -> Error? {
    do { try body(); return nil } catch { return error }
}

// MARK: - Tests

/// S3 plan change 6: clonefile of a file with dirty, unflushed pages gives the source's bytes.
@MainActor private func snapshotDirtyPageCloneTest() {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("velox-snap-dirty-\(getpid())")
    try? fm.removeItem(at: dir)
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let src = dir.appendingPathComponent("src.img")
    let dst = dir.appendingPathComponent("dst.img")
    guard fm.createFile(atPath: src.path, contents: nil),
          let fh = try? FileHandle(forWritingTo: src) else {
        check(false, "dirty-page clone: setup"); return
    }
    _ = ftruncate(fh.fileDescriptor, 4 << 30)
    var payload = Data(count: 1 << 20)
    for i in 0..<payload.count { payload[i] = UInt8(truncatingIfNeeded: i &* 31 &+ 7) }
    try? fh.seek(toOffset: 2 << 30)
    try? fh.write(contentsOf: payload)       // no fsync: pages are dirty in the cache
    let cloned = throwsError { try Storage.cloneDataDisk(from: src, to: dst, requireClone: true) }
    try? fh.close()
    check(cloned == nil, "dirty-page clone: requireClone succeeds on APFS temp volume")
    let back = (try? FileHandle(forReadingFrom: dst)).flatMap { h -> Data? in
        defer { try? h.close() }
        try? h.seek(toOffset: 2 << 30)
        return try? h.read(upToCount: payload.count)
    }
    check(back == payload, "dirty-page clone: unflushed bytes identical in the clone")
}

@MainActor private func snapshotPoweredOffRevertTest(_ bundle: MachineBundle) throws {
    var spec = try bundle.loadSpec()
    let disk = bundle.diskURL(spec.disks[0])
    try snapWrite(disk, "original")
    try Data("nvram-v1".utf8).write(to: bundle.nvramURL)
    let original = snapRead(disk)

    check(MachineSnapshots.canCheckpoint(bundle), "temp volume supports checkpoints")
    equal(MachineSnapshots.list(in: bundle).count, 0, "no checkpoints yet")
    let cp = try MachineSnapshots.create(in: bundle, name: "  Clean  ")
    equal(cp.kind, .poweredOff, "powered-off kind")
    equal(cp.name, "Clean", "name normalized")
    equal(cp.diskIDs, spec.disks.map(\.id), "disk ids recorded")
    equal(cp.fingerprint, spec.hardwareFingerprint, "fingerprint recorded")
    check(MachineSnapshots.list(in: bundle) == [cp], "listed after commit")
    let layout = bundle.checkpointLayout(id: cp.id)
    check(exists(layout.configURL) && exists(layout.nvramURL), "config + NVRAM cloned")
    check(!exists(layout.stateURL), "no state in a powered-off checkpoint")
    let asBundle = MachineBundle(url: layout.directory)
    check(layout.configURL == asBundle.configURL && layout.nvramURL == asBundle.nvramURL
          && layout.auxiliaryStorageURL == asBundle.auxiliaryStorageURL
          && layout.thumbnailURL == asBundle.thumbnailURL
          && layout.diskURL(id: "d") == asBundle.diskURL(id: "d"),
          "checkpoint layout shares the bundle's names")
    equal(snapRead(layout.diskURL(id: spec.disks[0].id)), original,
          "checkpoint disk bytes match")
    let names = (try? FileManager.default.contentsOfDirectory(
        atPath: bundle.checkpointsDirectory.path)) ?? []
    equal(names, [cp.id], "no staging folder left behind")

    // Default naming.
    let second = try MachineSnapshots.create(in: bundle)
    equal(second.name, "Checkpoint 1", "empty name → the first free Checkpoint N")
    let renamed = try MachineSnapshots.rename(second.id, to: "Later", in: bundle)
    equal(MachineSnapshots.checkpoint(id: second.id, in: bundle)?.name, "Later", "rename persists")
    equal(renamed.name, "Later", "rename returns new metadata")
    check(throwsError { try MachineSnapshots.rename(second.id, to: " ", in: bundle) } != nil,
          "empty rename refused")
    check(throwsError { try MachineSnapshots.rename(second.id, to: String(repeating: "x", count: 65),
                                                    in: bundle) } != nil,
          "over-long rename refused")
    try MachineSnapshots.delete(second.id, in: bundle)
    equal(MachineSnapshots.list(in: bundle).map(\.id), [cp.id], "delete removes from list")
    check(!exists(bundle.checkpointDirectory(id: second.id)), "deleted folder gone")

    // Default names never repeat one still listed: take 1, 2, delete 1, take → 1 again.
    let c1 = try MachineSnapshots.create(in: bundle)
    let c2 = try MachineSnapshots.create(in: bundle)
    equal([c1.name, c2.name], ["Checkpoint 1", "Checkpoint 2"], "default names count up")
    try MachineSnapshots.delete(c1.id, in: bundle)
    let c3 = try MachineSnapshots.create(in: bundle)
    equal(c3.name, "Checkpoint 1", "delete then take reuses the free name")
    let c4 = try MachineSnapshots.create(in: bundle)
    equal(c4.name, "Checkpoint 3", "…and skips names in use")
    for c in [c2, c3, c4] { try MachineSnapshots.delete(c.id, in: bundle) }

    // Mutate everything a revert must roll back, plus labels it must keep.
    try snapWrite(disk, "changed!")
    try Data("nvram-v2".utf8).write(to: bundle.nvramURL)
    let extra = MachineSpec.DiskSpec(sizeBytes: 1 << 30)
    try Storage.createBlankDisk(at: bundle.diskURL(extra), bytes: extra.sizeBytes)
    spec.disks.append(extra)
    spec.cpuCount = 3
    spec.name = "Renamed VM"
    spec.notes = "kept"
    try bundle.saveSpec(spec)
    try Data("state".utf8).write(to: bundle.savedStateURL)
    check(snapRead(disk) != original, "disk mutated")

    let out = try MachineSnapshots.revert(in: bundle, to: cp.id)
    equal(snapRead(disk), original, "revert: disk byte-identical to checkpoint")
    equal(try? Data(contentsOf: bundle.nvramURL), Data("nvram-v1".utf8), "revert: NVRAM restored")
    let now = try bundle.loadSpec()
    equal(now.hardwareFingerprint, cp.fingerprint, "revert: hardware fingerprint matches checkpoint")
    check(now.cpuCount != 3, "revert: CPU edit rolled back")
    equal(now.disks.map(\.id), cp.diskIDs, "revert: disk list restored")
    equal(now.name, "Renamed VM", "revert: current name kept")
    equal(now.notes, "kept", "revert: notes kept")
    check(out.spec == now, "outcome spec is the saved config")
    check(!exists(bundle.diskURL(extra)), "revert: disk added later removed")
    check(!bundle.hasSavedState, "revert: suspended state deleted")
    check(!MachineSnapshots.hasPendingRevert(bundle), "revert: journal cleared")
    check(out.restoreStateURL == nil && !out.stateMismatch, "powered-off revert cold-boots")
    equal(snapRead(layout.diskURL(id: cp.diskIDs[0])), original, "checkpoint unchanged by revert")

    // Revert is repeatable from the same checkpoint.
    try snapWrite(disk, "again!!!")
    _ = try MachineSnapshots.revert(in: bundle, to: cp.id)
    equal(snapRead(disk), original, "second revert byte-identical")
    check(throwsError { try MachineSnapshots.revert(in: bundle, to: "deadbeef") } != nil,
          "revert to unknown checkpoint refused")
}

@MainActor private func snapshotLiveRevertTest(_ bundle: MachineBundle) throws {
    let spec = try bundle.loadSpec()
    let disk = bundle.diskURL(spec.disks[0])
    try snapWrite(disk, "livebase")
    let original = snapRead(disk)
    let lock = try bundle.acquireRunLock(name: spec.name)   // "the running VM"

    // A live checkpoint whose save never happened must not commit.
    let broken = try MachineSnapshots.prepare(in: bundle, kind: .live, holding: lock)
    check(throwsError { try broken.captureDisks() } != nil, "live capture without state refused")
    check(throwsError { try broken.commit() } != nil, "commit of an empty capture refused")
    broken.abandon()
    equal(MachineSnapshots.list(in: bundle).count, 0, "abandoned checkpoint not listed")

    let pending = try MachineSnapshots.prepare(in: bundle, name: "Live", kind: .live, holding: lock)
    try Data("RAM".utf8).write(to: pending.stateURL)         // VMManager.save(to:)
    try pending.captureDisks()
    // Pause/durability split: the pause half clones disks only; the saved RAM is still at its
    // staging name and nothing is published until commit() (after the resume).
    let layout = bundle.checkpointLayout(id: pending.id)
    check(exists(pending.stateURL), "after pause: state still staged")
    check(pending.stateURL != layout.stateURL, "state staging name differs from published")
    check(!exists(layout.directory), "after pause: nothing published yet")
    equal(MachineSnapshots.list(in: bundle).count, 0, "after pause: not listed yet")
    try snapWrite(disk, "resumed!")                           // guest keeps writing after resume
    try Data("png".utf8).write(to: pending.thumbnailURL)
    let cp = try pending.commit()
    lock.release()
    equal(cp.kind, .live, "live kind")
    check(exists(layout.stateURL), "commit publishes State.vzvmsave")
    check(!exists(layout.directory.appendingPathComponent(pending.stateURL.lastPathComponent)),
          "commit removes the staged state")
    equal(try? Data(contentsOf: layout.stateURL), Data("RAM".utf8), "published state bytes intact")
    equal(snapRead(layout.diskURL(id: spec.disks[0].id)), original,
          "live checkpoint holds the paused bytes, not later writes")
    check(exists(layout.thumbnailURL), "thumbnail kept")

    let out = try MachineSnapshots.revert(in: bundle, to: cp.id)
    equal(out.restoreStateURL, layout.stateURL, "live revert restores the checkpoint state")
    check(!out.stateMismatch, "fingerprint matches")
    equal(snapRead(disk), original, "live revert byte-identical")
    check(exists(layout.stateURL), "checkpoint state kept after revert (reusable)")
    let again = try MachineSnapshots.revert(in: bundle, to: cp.id)
    equal(again.restoreStateURL, layout.stateURL, "live checkpoint reverts twice")

    // A state taken by different hardware (e.g. a new deviceDefaultsRevision) → cold boot.
    let tampered = MachineCheckpoint(id: cp.id, name: cp.name, created: cp.created, kind: .live,
                                 fingerprint: "00", diskIDs: cp.diskIDs)
    let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
    try enc.encode(tampered).write(to: layout.metadataURL)
    let mismatch = try MachineSnapshots.revert(in: bundle, to: cp.id)
    check(mismatch.restoreStateURL == nil && mismatch.stateMismatch,
          "fingerprint mismatch → cold boot with notice")
}

/// `.diskOnly`: paused clone, no save. Revert cold-boots and still deletes the suspended state.
@MainActor private func snapshotDiskOnlyRevertTest(_ bundle: MachineBundle) throws {
    let spec = try bundle.loadSpec()
    let disk = bundle.diskURL(spec.disks[0])
    try snapWrite(disk, "diskonly")
    let original = snapRead(disk)
    let lock = try bundle.acquireRunLock(name: spec.name)    // "the running VM"
    let pending = try MachineSnapshots.prepare(in: bundle, name: "Crash", kind: .diskOnly,
                                               holding: lock)
    try pending.captureDisks()                               // no state needed
    try snapWrite(disk, "laterwr!")
    let cp = try pending.commit()
    equal(cp.kind, .diskOnly, "disk-only kind")
    let layout = bundle.checkpointLayout(id: cp.id)
    check(!exists(layout.stateURL), "disk-only holds no state")
    equal(snapRead(layout.diskURL(id: spec.disks[0].id)), original, "disk-only holds paused bytes")

    // "Stop" (still holding the lock), leaving a suspended state that must not survive.
    try Data("RAM".utf8).write(to: bundle.savedStateStagingURL)
    try MachineSnapshots.commitSavedState(bundle, spec: spec)
    check(bundle.hasSavedState, "suspended state present before revert")
    let out = try MachineSnapshots.revert(in: bundle, to: cp.id, holding: lock)
    lock.release()
    check(out.restoreStateURL == nil, "disk-only revert: no restore URL (cold boot)")
    check(!out.stateMismatch, "disk-only revert: no mismatch notice")
    check(!bundle.hasSavedState && !exists(bundle.savedStateFingerprintURL),
          "disk-only revert deletes the suspended state")
    equal(MachineSnapshots.resumePlan(bundle, spec: out.spec), .coldBoot, "next start cold-boots")
    equal(snapRead(disk), original, "disk-only revert byte-identical")
}

/// Delete vs revert of the same checkpoint, concurrently: whichever wins, the bundle never
/// keeps a journal naming a deleted checkpoint (which would wedge every later open).
@MainActor private func snapshotDeleteRevertRaceTest(_ bundle: MachineBundle) throws {
    final class Box: @unchecked Sendable { var revertError: Error? }
    var deletedFirst = 0, revertedFirst = 0
    for _ in 0..<24 {
        let cp = try MachineSnapshots.create(in: bundle)
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        let go = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            go.wait()
            do { _ = try MachineSnapshots.revert(in: bundle, to: cp.id) }
            catch { box.revertError = error }
            done.signal()
        }
        go.signal()
        usleep(UInt32.random(in: 0...3000))                  // vary who wins
        let deleteError = throwsError { try MachineSnapshots.delete(cp.id, in: bundle) }
        done.wait()
        check(!MachineSnapshots.hasPendingRevert(bundle), "race: no journal left behind")
        if deleteError == nil { deletedFirst += 1 } else { revertedFirst += 1 }
        check(deleteError == nil || box.revertError == nil, "race: one of the two succeeds")
        if deleteError != nil { try? MachineSnapshots.delete(cp.id, in: bundle) }
        check(throwsError { _ = try MachineSnapshots.completePendingRevert(bundle) } == nil,
              "race: bundle still opens")
    }
    equal(deletedFirst + revertedFirst, 24,
          "race: all rounds ran (\(deletedFirst) delete-first, \(revertedFirst) revert-first)")
    equal(MachineSnapshots.list(in: bundle).count, 0, "race: every checkpoint deleted")
}

@MainActor private func snapshotJournalRecoveryTest(_ bundle: MachineBundle) throws {
    let spec = try bundle.loadSpec()
    let disk = bundle.diskURL(spec.disks[0])
    try snapWrite(disk, "journal0")
    let original = snapRead(disk)
    let cp = try MachineSnapshots.create(in: bundle, name: "J")

    equal(try MachineSnapshots.completePendingRevert(bundle), nil, "nothing pending → nil")

    // Simulate a crash mid-revert: journal written, disk half-replaced, leftovers everywhere.
    try snapWrite(disk, "crashed!")
    try Data("state".utf8).write(to: bundle.savedStateURL)
    let journal = "{\"checkpointID\":\"\(cp.id)\",\"started\":\"2026-11-28T00:00:00Z\"}"
    try Data(journal.utf8).write(to: bundle.revertJournalURL)
    let fm = FileManager.default
    try Data("torn".utf8).write(to: disk.appendingPathExtension("tmp"))
    try fm.createDirectory(at: bundle.checkpointsDirectory.appendingPathComponent("abcd1234.tmp"),
                           withIntermediateDirectories: true)
    try fm.createDirectory(at: bundle.checkpointsDirectory.appendingPathComponent(".ffff0000.deleting"),
                           withIntermediateDirectories: true)
    try Data("torn".utf8).write(to: bundle.savedStateStagingURL)
    check(MachineSnapshots.hasPendingRevert(bundle), "journal pending")
    check(throwsError { try MachineSnapshots.delete(cp.id, in: bundle) } != nil,
          "delete refused while a revert to it is pending")
    // Checkpointing a torn revert would commit a mixed disk/NVRAM/config set: refused, and
    // nothing is staged.
    let before = Set((try? fm.contentsOfDirectory(atPath: bundle.checkpointsDirectory.path)) ?? [])
    do {
        let lock = try bundle.acquireRunLock(name: spec.name)
        defer { lock.release() }
        var pending: MachineSnapshots.PendingCheckpoint?
        check(throwsError {
            pending = try MachineSnapshots.prepare(in: bundle, kind: .poweredOff, holding: lock)
        } != nil, "prepare refused while a revert is pending")
        pending?.abandon()
    }
    check(throwsError { _ = try MachineSnapshots.create(in: bundle) } != nil,
          "create refused while a revert is pending")
    equal(Set((try? fm.contentsOfDirectory(atPath: bundle.checkpointsDirectory.path)) ?? []), before,
          "…and nothing is staged")

    let out = try MachineSnapshots.completePendingRevert(bundle)
    equal(out?.checkpoint.id, cp.id, "recovery finishes the journaled revert")
    equal(snapRead(disk), original, "recovered disk byte-identical")
    check(!MachineSnapshots.hasPendingRevert(bundle), "journal cleared")
    check(!bundle.hasSavedState, "recovery deletes the suspended state")
    check(!exists(disk.appendingPathExtension("tmp")), "stale disk .tmp swept")
    check(!exists(bundle.savedStateStagingURL), "torn saved-state staging swept")
    let names = ((try? fm.contentsOfDirectory(atPath: bundle.checkpointsDirectory.path)) ?? [])
        .filter { $0 != ".lock" }                            // the checkpoints lock stays
    equal(names, [cp.id], "staging + half-deleted checkpoints swept")
    equal(try MachineSnapshots.completePendingRevert(bundle), nil, "recovery is idempotent")

    // A journal naming a checkpoint that's gone stays loud and stays put.
    try MachineSnapshots.delete(cp.id, in: bundle)
    try Data(journal.utf8).write(to: bundle.revertJournalURL)
    check(throwsError { _ = try MachineSnapshots.completePendingRevert(bundle) } != nil,
          "journal to a missing checkpoint throws")
    check(MachineSnapshots.hasPendingRevert(bundle), "…and keeps the journal")
}

@MainActor private func snapshotSavedStateTest(_ bundle: MachineBundle) throws {
    var spec = try bundle.loadSpec()
    equal(MachineSnapshots.resumePlan(bundle, spec: spec), .coldBoot, "no state → cold boot")
    check(throwsError { try MachineSnapshots.commitSavedState(bundle, spec: spec) } != nil,
          "commit without a staged save refused")

    try Data("RAM".utf8).write(to: bundle.savedStateStagingURL)
    try MachineSnapshots.commitSavedState(bundle, spec: spec)
    check(bundle.hasSavedState && !exists(bundle.savedStateStagingURL), "state published")
    check(exists(bundle.savedStateFingerprintURL), "fingerprint written")
    equal(MachineSnapshots.resumePlan(bundle, spec: spec), .restore(bundle.savedStateURL),
          "matching fingerprint → restore")
    // Published by rename, not clone (works on non-APFS volumes): a second commit replaces it.
    try Data("RAM2".utf8).write(to: bundle.savedStateStagingURL)
    try MachineSnapshots.commitSavedState(bundle, spec: spec)
    equal(try? Data(contentsOf: bundle.savedStateURL), Data("RAM2".utf8), "re-commit replaces the state")
    check(!exists(bundle.savedStateStagingURL), "…and consumes the staging file")
    // Use once: after a successful restore the caller discards it.
    try MachineSnapshots.discardSavedState(bundle)
    check(!bundle.hasSavedState && !exists(bundle.savedStateFingerprintURL),
          "discard removes state + fingerprint")
    try MachineSnapshots.discardSavedState(bundle)       // idempotent
    equal(MachineSnapshots.resumePlan(bundle, spec: spec), .coldBoot, "used once")

    // Hardware edit (sound toggle) → mismatch → discarded, never handed to VZ.
    try Data("RAM".utf8).write(to: bundle.savedStateStagingURL)
    try MachineSnapshots.commitSavedState(bundle, spec: spec)
    spec.audioOutput.toggle()
    equal(MachineSnapshots.resumePlan(bundle, spec: spec), .discarded, "hardware change → discarded")
    check(!bundle.hasSavedState, "mismatched state deleted")

    // A state with no fingerprint (pre-fingerprint or hand-placed) is not trusted.
    try Data("RAM".utf8).write(to: bundle.savedStateURL)
    equal(MachineSnapshots.resumePlan(bundle, spec: spec), .discarded, "no fingerprint → discarded")

    // A torn staging file from a crashed save never resumes.
    try Data("torn".utf8).write(to: bundle.savedStateStagingURL)
    equal(MachineSnapshots.resumePlan(bundle, spec: spec), .coldBoot, "torn save → cold boot")
    check(!exists(bundle.savedStateStagingURL), "torn save removed")
    var huge = spec
    huge.memoryBytes = UInt64.max
    check(!MachineSnapshots.hasRoomForSavedState(bundle, spec: huge), "space check refuses too much RAM")

    // Suspend needs no clone support (the state is renamed into place).
    let noClone = MachineCapabilities(state: .running, volumeCanClone: false)
    check(noClone.suspend == .allowed, "Suspend allowed on a volume without clones")
    check(noClone.checkpoint != .allowed, "…checkpoints are not")

    // updateSpec: a field-wise read-modify-write never reverts another writer's field.
    let before = try bundle.loadSpec()
    try bundle.updateSpec { $0.notes = "first" }
    try bundle.updateSpec { $0.timeMachineExcluded = !before.timeMachineExcluded }
    let after = try bundle.loadSpec()
    check(after.notes == "first" && after.timeMachineExcluded == !before.timeMachineExcluded,
          "updateSpec keeps both writers' fields")
    try bundle.saveSpec(before)
}

@MainActor private func snapshotRunLockTest(_ bundle: MachineBundle) throws {
    let spec = try bundle.loadSpec()
    let cp = try MachineSnapshots.create(in: bundle)
    let lock = try bundle.acquireRunLock(name: spec.name)
    defer { lock.release() }
    func inUse(_ body: () throws -> Void) -> Bool {
        if case VeloxError.machineInUse? = throwsError(body) as? VeloxError { return true }
        return false
    }
    check(inUse { _ = try MachineSnapshots.create(in: bundle) }, "create refused while running")
    check(inUse { _ = try MachineSnapshots.revert(in: bundle, to: cp.id) },
          "revert refused while running")
    check(inUse { _ = try MachineSnapshots.completePendingRevert(bundle) },
          "recovery refused while running")
    // The holder may revert (stop → revert → boot under one lock).
    check(throwsError { _ = try MachineSnapshots.revert(in: bundle, to: cp.id, holding: lock) } == nil,
          "revert allowed for the lock holder")
    // Delete never touches live disks: allowed while running.
    check(throwsError { try MachineSnapshots.delete(cp.id, in: bundle) } == nil,
          "delete allowed while running")
}
