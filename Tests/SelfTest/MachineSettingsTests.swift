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

    // MARK: NIC switching (no phantom hardware change)

    do {
        typealias Net = MachineSpec.NetworkSpec
        // An inactive NIC field is not hardware: the fingerprint ignores it.
        var nat = base
        nat.network = Net(mode: .nat, macAddress: base.network.macAddress)
        var stale = nat
        stale.network.networkID = "0a0b0c0d"; stale.network.bridgeInterface = "en0"
        equal(stale.hardwareFingerprint, nat.hardwareFingerprint, "stale inactive NIC fields ignored")
        var vm = nat
        vm.network = Net(mode: .vmnet, networkID: "0a0b0c0d", bridgeInterface: "en0",
                         macAddress: nat.network.macAddress)
        var vmClean = vm; vmClean.network.bridgeInterface = nil
        equal(vm.hardwareFingerprint, vmClean.hardwareFingerprint, "vmnet ignores a stale bridge")
        var vmOther = vm; vmOther.network.networkID = "01020304"
        check(vmOther.hardwareFingerprint != vm.hardwareFingerprint, "vmnet network id is hardware")
        var br = nat
        br.network = Net(mode: .bridged, networkID: "0a0b0c0d", bridgeInterface: "en0",
                         macAddress: nat.network.macAddress)
        var brOther = br; brOther.network.bridgeInterface = "en1"
        check(brOther.hardwareFingerprint != br.hardwareFingerprint, "bridge interface is hardware")
        // Nil optionals are omitted, so a NAT VM's fingerprint is what it always was.
        struct LegacyNIC: Encodable { let mode: Net.Mode; let networkID: String?; let bridge: String? }
        let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
        equal((try? enc.encode(LegacyNIC(mode: .nat, networkID: nil, bridge: nil)))
                .flatMap { String(data: $0, encoding: .utf8) }, #"{"mode":"nat"}"#,
              "nil NIC fields are omitted from the fingerprint JSON")

        // Round trips through the picker land back on the baseline.
        let n = nat.network
        let viaNet = n.choosing(.vmnet, networkID: "0a0b0c0d", baseline: n).choosing(.nat, baseline: n)
        equal(viaNet, n, "NAT → network → NAT is the baseline")
        let viaBridge = n.choosing(.bridged, defaultBridge: "en0", baseline: n).choosing(.nat, baseline: n)
        equal(viaBridge, n, "NAT → Bridged → NAT is the baseline")
        equal(n.choosing(.bridged, defaultBridge: "en0", baseline: n).bridgeInterface, "en0",
              "Bridged picks the default interface")
        let b = br.network
        let brTrip = b.choosing(.nat, baseline: b).choosing(.bridged, defaultBridge: "en9", baseline: b)
        equal(brTrip, b, "Bridged → NAT → Bridged keeps the interface")
        let v = vm.network
        equal(v.choosing(.nat, baseline: v).choosing(.vmnet, networkID: "0a0b0c0d", baseline: v), v,
              "network → NAT → network is the baseline")
        equal(n.choosing(.vmnet, networkID: "x", baseline: nil).bridgeInterface, nil,
              "no baseline clears the inactive fields")
        var tripped = nat; tripped.network = viaBridge
        check(!MachineSpec.settingsChangeHardware(base: nat, draft: tripped), "round trip is no hardware change")
        check(!MachineSpec.settingsChangeHardware(base: nat, draft: stale), "stale fields are no hardware change")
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
              "VM is suspended. Try again.", "hardware edit asks before discarding a saved state")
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
