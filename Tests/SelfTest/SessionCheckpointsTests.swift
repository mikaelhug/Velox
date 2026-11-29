import Foundation
import VeloxCore

// Session checkpoints: `MachineSnapshots.create` on a *suspended* VM, the one offline recipe
// the session calls. Pins: the suspended state survives the checkpoint (a clone, never a move),
// the checkpoint is `.live` and restorable, and reverting hands back its state while discarding
// the bundle's.

@MainActor func runSessionCheckpointsTests() {
    section("Session checkpoints (suspended → live checkpoint → revert)")
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("velox-session-checkpoints-\(getpid())")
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
    guard case .restore = MachineSnapshots.resumePlan(bundle, spec: spec) else {
        check(false, "suspended state is restorable"); return
    }

    // The Suspend detached a USB medium: its record belongs to the state, so to the copy too.
    let mediaRecord = Data(#"[{"id":"00000000-0000-0000-0000-000000000001","path":"/x.iso","isBoot":false}]"#.utf8)
    try? mediaRecord.write(to: bundle.hotPluggedMediaURL)

    // The offline live checkpoint, as the session takes it.
    var made: MachineCheckpoint?
    do {
        made = try MachineSnapshots.create(in: bundle)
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
    equal(try? Data(contentsOf: layout.mediaURL), mediaRecord,
          "checkpoint keeps the media its state's save detached")
    check(fm.fileExists(atPath: bundle.hotPluggedMediaURL.path), "the suspended state keeps its record")

    // Moves on, then reverts: disks back, its state handed out, the bundle's discarded.
    write("CHANGED!!", to: disk)
    do {
        let outcome = try MachineSnapshots.revert(in: bundle, to: cp.id)
        equal(outcome.restoreStateURL, layout.stateURL, "revert restores the checkpoint's state")
        equal(outcome.restoreMediaURL, layout.mediaURL, "…and hands back its media record")
        check(fm.fileExists(atPath: layout.mediaURL.path), "the checkpoint's media record is reusable")
        check(!outcome.stateMismatch, "fingerprint still fits")
        equal(read(disk, 9), "SUSPENDED", "revert restores the disk")
        check(!bundle.hasSavedState, "revert discards the suspended state")
        check(fm.fileExists(atPath: layout.stateURL.path), "checkpoint state is reusable")
    } catch {
        check(false, "revert: \(error)")
    }

    // A second offline checkpoint, now without a saved state, is powered-off — and carries no
    // media record (a stale bundle `Media.json` belongs to no state).
    let off = try? MachineSnapshots.create(in: bundle)
    check(off?.kind == .poweredOff, "off without a saved state → powered-off checkpoint")
    if let off {
        check(!fm.fileExists(atPath: bundle.checkpointLayout(id: off.id).mediaURL.path),
              "powered-off checkpoint has no media record")
        let outcome = try? MachineSnapshots.revert(in: bundle, to: off.id)
        check(outcome?.restoreStateURL == nil && outcome?.restoreMediaURL == nil,
              "powered-off revert: no state, no media to re-attach")
    }
    equal(MachineSnapshots.list(in: bundle).count, 2, "two checkpoints listed")

    runFirstBootEvidenceTests()
}

/// `firstBootedAt` is stamped only on evidence of a guest that ran (`provesFirstBoot`): a
/// Linux VZ start that never left the firmware must keep its install ISO required.
@MainActor private func runFirstBootEvidenceTests() {
    section("First boot evidence")
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("velox-first-boot-\(getpid())")
    try? fm.removeItem(at: dir)
    defer { try? fm.removeItem(at: dir) }

    var linux = MachineSpec.defaults(for: .linux, name: "Fresh", hostCPUs: 8, hostMemory: 16 << 30)
    linux.disks = [MachineSpec.DiskSpec(sizeBytes: MachineSpec.minimumDiskBytes(for: .linux))]
    check(!MachineSnapshots.provesFirstBoot(linux, started: true, diskHoldsData: false),
          "Linux: a VZ start alone proves no boot")
    check(MachineSnapshots.provesFirstBoot(linux, started: false, diskHoldsData: true),
          "Linux: a written disk proves one")
    var stamped = linux; stamped.firstBootedAt = Date()
    check(!MachineSnapshots.provesFirstBoot(stamped, started: true, diskHoldsData: true),
          "already stamped: nothing to prove")
    let mac = MachineSpec.defaults(for: .macOS, name: "Mac", hostCPUs: 8, hostMemory: 16 << 30)
    check(MachineSnapshots.provesFirstBoot(mac, started: true, diskHoldsData: false),
          "macOS: a VZ start proves it (nothing boots before the install)")
    check(!MachineSnapshots.provesFirstBoot(mac, started: false, diskHoldsData: true),
          "macOS: a written disk alone doesn't (a failed install writes too)")

    guard let bundle = try? MachineBundle.create(in: dir, spec: linux),
          let spec = try? bundle.loadSpec() else { check(false, "create bundle"); return }
    check(!MachineSnapshots.diskHoldsData(bundle, spec: spec), "a blank disk holds no data")
    check(MachineSnapshots.recordFirstBootIfProven(bundle) == nil, "a blank disk stamps nothing")
    check((try? bundle.loadSpec())?.firstBootedAt == nil, "…on disk either")
    // A guest wrote its disk (an install), seen when the run ends or at the next boot.
    if let h = try? FileHandle(forWritingTo: bundle.diskURL(spec.disks[0])) {
        try? h.seek(toOffset: 1 << 20); h.write(Data(repeating: 7, count: 4096)); try? h.synchronize(); try? h.close()
    }
    check(MachineSnapshots.diskHoldsData(bundle, spec: spec), "a written disk holds data")
    check(MachineSnapshots.recordFirstBootIfProven(bundle)?.firstBootedAt != nil, "a written disk stamps it")
    check((try? bundle.loadSpec())?.firstBootedAt != nil, "…durably")
}
