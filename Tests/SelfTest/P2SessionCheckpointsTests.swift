import Foundation
import VeloxCore

// P2 session checkpoints. `velox-selftest` links only VeloxCore, so this cannot call
// `MachineSession` (VeloxApp): it pins the core contract `MachineSession.checkpointOffline`
// is built on, step for step, for a *suspended* VM (prepare `.live` under the run lock →
// clone `Suspended.vzvmsave` into the staging state → captureDisks → thumbnail → commit), and
// the revert the session boots from. Keep the two in step until the recipe moves into
// VeloxCore. Pins: the suspended state survives the checkpoint (a clone, never a move), the
// checkpoint is `.live` and restorable, and reverting hands back its state while discarding
// the bundle's.

@MainActor func runP2SessionCheckpointsTests() {
    section("Session checkpoints (suspended → live checkpoint → revert)")
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("velox-p2-checkpoints-\(getpid())")
    try? fm.removeItem(at: dir)
    defer { try? fm.removeItem(at: dir) }

    var spec = MachineSpec.defaults(for: .linux, name: "Suspended", hostCPUs: 8, hostMemory: 16 << 30)
    spec.disks = [MachineSpec.DiskSpec(sizeBytes: MachineSpec.minimumDiskBytes(for: .linux))]
    guard let bundle = try? MachineBundle.create(in: dir, spec: spec),
          let spec = try? bundle.loadSpec() else {
        check(false, "create bundle"); return
    }
    guard MachineSnapshots.canCheckpoint(bundle) else {
        print("  (skipped: temporary volume can't clone)"); return
    }
    let disk = bundle.diskURL(spec.disks[0])
    func write(_ text: String, to url: URL) {
        guard let h = try? FileHandle(forWritingTo: url) else { return }
        try? h.seek(toOffset: 1 << 20); h.write(Data(text.utf8)); try? h.close()
    }
    func read(_ url: URL, _ n: Int) -> String {
        guard let h = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? h.close() }
        try? h.seek(toOffset: 1 << 20)
        return String(decoding: (try? h.read(upToCount: n)) ?? Data(), as: UTF8.self)
    }

    // A published Suspend: staging state + fingerprint → Suspended.vzvmsave.
    write("SUSPENDED", to: disk)
    try? Data("RAM-1".utf8).write(to: bundle.savedStateStagingURL)
    check((try? MachineSnapshots.commitSavedState(bundle, spec: spec)) != nil, "commit saved state")
    try? Data("png".utf8).write(to: bundle.thumbnailURL)
    guard case .restore(let state) = MachineSnapshots.resumePlan(bundle, spec: spec) else {
        check(false, "suspended state is restorable"); return
    }

    // The offline live checkpoint, as the session takes it.
    var made: MachineCheckpoint?
    do {
        let lock = try bundle.acquireRunLock(name: spec.name)
        defer { lock.release() }
        let pending = try MachineSnapshots.prepare(in: bundle, kind: .live, holding: lock)
        try Storage.cloneDataDisk(from: state, to: pending.stateURL, requireClone: true, flush: .after)
        try pending.captureDisks()
        try? fm.copyItem(at: bundle.thumbnailURL, to: pending.thumbnailURL)
        made = try pending.commit()
    } catch {
        check(false, "offline live checkpoint: \(error)")
    }
    guard let cp = made else { return }
    equal(cp.kind, .live, "suspended VM checkpoints as live")
    check(bundle.hasSavedState, "the suspended state stays (cloned, not moved)")
    let layout = bundle.checkpointLayout(id: cp.id)
    equal((try? Data(contentsOf: layout.stateURL)).map { String(decoding: $0, as: UTF8.self) },
          "RAM-1", "checkpoint holds the saved RAM")
    check(fm.fileExists(atPath: layout.thumbnailURL.path), "checkpoint keeps the thumbnail")

    // Moves on, then reverts: disks back, its state handed out, the bundle's discarded.
    write("CHANGED!!", to: disk)
    do {
        let outcome = try MachineSnapshots.revert(in: bundle, to: cp.id)
        equal(outcome.restoreStateURL, layout.stateURL, "revert restores the checkpoint's state")
        check(!outcome.stateMismatch, "fingerprint still fits")
        equal(read(disk, 9), "SUSPENDED", "revert restores the disk")
        check(!bundle.hasSavedState, "revert discards the suspended state")
        check(fm.fileExists(atPath: layout.stateURL.path), "checkpoint state is reusable")
    } catch {
        check(false, "revert: \(error)")
    }

    // A second offline checkpoint, now without a saved state, is powered-off.
    check((try? MachineSnapshots.create(in: bundle))?.kind == .poweredOff,
          "off without a saved state → powered-off checkpoint")
    equal(MachineSnapshots.list(in: bundle).count, 2, "two checkpoints listed")
}
