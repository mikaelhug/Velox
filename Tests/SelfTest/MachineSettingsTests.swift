import Foundation
import VeloxCore

// Settings window write path: MachineSpec.mergeSettings, settingsChangeHardware and
// MachineOperations.editSpec. Sandboxed VELOX_HOME; disks are small sparse files.

@MainActor func runMachineSettingsTests() {
    section("Machine settings edit (sandboxed VELOX_HOME)")
    let fm = FileManager.default
    let sandbox = fm.temporaryDirectory.appendingPathComponent("velox-machine-settings-\(getpid())")
    try? fm.removeItem(at: sandbox)
    try? fm.createDirectory(at: sandbox, withIntermediateDirectories: true)
    setenv("VELOX_HOME", sandbox.path, 1)
    defer { unsetenv("VELOX_HOME"); try? fm.removeItem(at: sandbox) }

    func fails(_ body: () throws -> Void) -> String? {
        do { try body(); return nil } catch { return error.localizedDescription }
    }
    var base = MachineSpec.defaults(for: .linux, name: "Box", hostCPUs: 8, hostMemory: 16 << 30)
    base.disks = [MachineSpec.DiskSpec(sizeBytes: MachineSpec.minimumDiskBytes(for: .linux))]

    // MARK: mergeSettings

    do {
        // Another writer renamed it and a session stamped lastBooted since the window loaded.
        var disk = base
        disk.name = "Renamed"
        let stamp = Date(timeIntervalSince1970: 1_800_000_000)
        disk.lastBooted = stamp
        var draft = base
        draft.cpuCount = base.cpuCount + 1
        var out = disk
        out.mergeSettings(from: base, to: draft)
        equal(out.name, "Renamed", "merge keeps a concurrent rename")
        equal(out.lastBooted, stamp, "merge keeps session bookkeeping")
        equal(out.cpuCount, base.cpuCount + 1, "merge takes the edited field")

        // A disk edit carries only its bus: size and id stay what's on disk.
        var grown = base
        grown.disks[0].sizeBytes = base.disks[0].sizeBytes * 2
        var busDraft = base
        busDraft.disks[0].bus = .nvme
        busDraft.disks[0].sizeBytes = 1
        var merged = grown
        merged.mergeSettings(from: base, to: busDraft)
        equal(merged.disks[0].bus, .nvme, "merge takes a bus change")
        equal(merged.disks[0].sizeBytes, grown.disks[0].sizeBytes, "merge never writes a disk size")
        equal(merged.disks.count, 1, "merge never adds or drops disks")

        // Identity and MAC are never written by the window.
        var forged = base
        forged.network.macAddress = "02:00:00:00:00:01"
        var keep = base
        keep.mergeSettings(from: base, to: forged)
        equal(keep.network.macAddress, base.network.macAddress, "merge never writes the MAC")
    }

    // MARK: settingsChangeHardware

    do {
        func hw(_ edit: (inout MachineSpec) -> Void) -> Bool {
            var d = base; edit(&d)
            return MachineSpec.settingsChangeHardware(base: base, draft: d)
        }
        check(!hw { $0.name = "Other" }, "rename is not hardware")
        check(!hw { $0.notes = "x" }, "notes are not hardware")
        check(!hw { $0.capturesSystemKeys.toggle() }, "capture keys are not hardware")
        check(!hw { $0.display.autoResize.toggle() }, "auto-resize is not hardware")
        check(hw { $0.cpuCount += 1 }, "CPU count is hardware")
        check(hw { $0.memoryBytes += 1 << 30 }, "memory is hardware")
        check(hw { $0.shares = [.init(path: "/tmp")] }, "shares are hardware")
        check(hw { $0.disks[0].bus = .nvme }, "disk bus is hardware")
        check(!hw { $0.disks[0].sizeBytes += 1 << 30 }, "a disk size in the draft is ignored")
    }

    // MARK: editSpec

    guard let bundle = try? MachineStore.create(base), let created = try? bundle.loadSpec() else {
        check(false, "create VM"); return
    }
    let id = created.id

    do {
        // A view-only edit is allowed while the VM runs (run lock held).
        let lock = try? bundle.acquireRunLock(name: created.name)
        var rename = created
        rename.notes = "hello"
        check(fails { try MachineOperations.editSpec(id: id, base: created, draft: rename) } == nil,
              "view-only edit works while running")
        var cpu = created
        cpu.cpuCount += 1
        let busy = fails { try MachineOperations.editSpec(id: id, base: created, draft: cpu) }
        check(busy?.contains("is running") == true, "hardware edit refused while running")
        lock?.release()
        equal((try? bundle.loadSpec())?.cpuCount, created.cpuCount, "refused edit wrote nothing")
    }

    do {
        // A concurrent rename lands between load and Apply.
        _ = try? bundle.updateSpec { $0.name = "Elsewhere" }
        try? Data("state".utf8).write(to: bundle.savedStateURL)
        var cpu = created
        cpu.cpuCount += 1
        equal(fails { try MachineOperations.editSpec(id: id, base: created, draft: cpu) },
              "Discards the suspended state.", "hardware edit asks before discarding a saved state")
        check(bundle.hasSavedState, "saved state kept without consent")
        let written = try? MachineOperations.editSpec(id: id, base: created, draft: cpu,
                                                      discardingSavedState: true)
        check(!bundle.hasSavedState, "saved state discarded with consent")
        equal(written?.cpuCount, created.cpuCount + 1, "edit written")
        equal(written?.name, "Elsewhere", "editSpec keeps a concurrent rename")
        equal(written?.notes, "hello", "editSpec keeps an earlier edit")

        // A non-hardware edit leaves a saved state alone.
        try? Data("state".utf8).write(to: bundle.savedStateURL)
        var notes = written ?? created
        notes.notes = "again"
        check(fails { try MachineOperations.editSpec(id: id, base: written ?? created, draft: notes) } == nil,
              "view-only edit with a saved state")
        check(bundle.hasSavedState, "view-only edit keeps the saved state")
        try? MachineSnapshots.discardSavedState(bundle)
    }

    do {
        var bad = created
        bad.cpuCount = 0
        check(fails { try MachineOperations.editSpec(id: id, base: created, draft: bad) } != nil,
              "invalid draft refused")
        check(fails { try MachineOperations.editSpec(id: "nope", base: created, draft: created) } != nil,
              "unknown id refused")
    }
}
