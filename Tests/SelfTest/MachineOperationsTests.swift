import Foundation
import VeloxCore

// MachineOperations: duplicate, relocate, disk add/grow, Time Machine exclusion, add
// existing, trash delete. Sandboxed VELOX_HOME; every disk is a small sparse file.

@MainActor func runMachineOperationsTests() {
    section("MachineOperations (sandboxed VELOX_HOME)")
    let fm = FileManager.default
    let sandbox = fm.temporaryDirectory.appendingPathComponent("velox-machine-ops-\(getpid())")
    try? fm.removeItem(at: sandbox)
    try? fm.createDirectory(at: sandbox, withIntermediateDirectories: true)
    setenv("VELOX_HOME", sandbox.path, 1)
    defer { unsetenv("VELOX_HOME"); try? fm.removeItem(at: sandbox) }

    func fails(_ body: () throws -> Void) -> String? {
        do { try body(); return nil } catch { return error.localizedDescription }
    }
    func spec(_ name: String, guest: MachineSpec.Guest = .linux) -> MachineSpec {
        var s = MachineSpec.defaults(for: guest, name: name, hostCPUs: 8, hostMemory: 16 << 30)
        s.disks = [MachineSpec.DiskSpec(sizeBytes: MachineSpec.minimumDiskBytes(for: guest))]
        return s
    }
    func write(_ text: String, to url: URL, at offset: UInt64 = 1 << 20) {
        guard let h = try? FileHandle(forWritingTo: url) else { return }
        try? h.seek(toOffset: offset)
        h.write(Data(text.utf8))
        try? h.synchronize()
        try? h.close()
    }
    func read(_ url: URL, count: Int, at offset: UInt64 = 1 << 20) -> String {
        guard let h = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? h.close() }
        try? h.seek(toOffset: offset)
        return String(decoding: (try? h.read(upToCount: count)) ?? Data(), as: UTF8.self)
    }

    // Name helper.
    equal(MachineOperations.duplicateName(for: "Ubuntu"), "Ubuntu Copy", "duplicate name")
    equal(MachineOperations.duplicateName(for: String(repeating: "a", count: 70)).count, 64,
          "duplicate name stays within 64 chars")

    guard let source = try? MachineStore.create(spec("Ubuntu")),
          let src = try? source.loadSpec() else {
        check(false, "create source VM"); return
    }
    write("BOOTDISK", to: source.diskURL(src.disks[0]))
    try? Data("nvram".utf8).write(to: source.nvramURL)
    try? Data("png".utf8).write(to: source.thumbnailURL)

    // MARK: Duplicate
    var dupBundle: MachineBundle?
    do {
        let lock = try? source.acquireRunLock(name: src.name)
        let msg = fails { try MachineOperations.duplicate(id: src.id) }
        check(msg?.contains("is running") == true, "duplicate refuses while the run lock is held")
        lock?.release()

        try? Data("state".utf8).write(to: source.savedStateURL)
        equal(fails { try MachineOperations.duplicate(id: src.id) }, "Resume and shut down first.",
              "duplicate refuses a suspended VM")
        try? fm.removeItem(at: source.savedStateURL)

        check((try? MachineOperations.duplicateIsInstant(id: src.id)) == true,
              "duplicate next to the source is instant (APFS clone)")
        var fractions: [Double] = []
        let box = Locked<[Double]>([])
        dupBundle = try? MachineOperations.duplicate(id: src.id, progress: { f in box.withLock { $0.append(f) } })
        fractions = box.withLock { $0 }
        check(dupBundle != nil, "duplicate succeeds on a stopped VM")
        check(fractions.last == 1, "duplicate reports progress up to 1")
        if let dupBundle, let dup = try? dupBundle.loadSpec() {
            equal(dup.name, "Ubuntu Copy", "copy is named “… Copy”")
            check(dup.id != src.id, "copy has a new VM id")
            check(dup.network.macAddress != src.network.macAddress, "copy has a new MAC")
            check(dup.identity.machineIdentifier != nil
                  && dup.identity.machineIdentifier != src.identity.machineIdentifier,
                  "copy has a new machine identifier")
            check(dup.disks[0].id != src.disks[0].id, "copy has new disk ids")
            check(dup.lastBooted == nil, "copy has no lastBooted")
            equal(read(dupBundle.diskURL(dup.disks[0]), count: 8), "BOOTDISK", "disk bytes cloned")
            equal((try? Data(contentsOf: dupBundle.nvramURL)).map { String(decoding: $0, as: UTF8.self) },
                  "nvram", "NVRAM copied")
            check(fm.fileExists(atPath: dupBundle.thumbnailURL.path), "thumbnail copied")
            check(!dupBundle.hasSavedState, "no saved state in the copy")
            check(!fm.fileExists(atPath: dupBundle.checkpointsDirectory.path), "no checkpoints copied")
            check(MachineOperations.isTimeMachineExcluded(dupBundle) == dup.timeMachineExcluded,
                  "copy's Time Machine attribute matches its spec")
            write("CHANGED!", to: dupBundle.diskURL(dup.disks[0]))
            equal(read(source.diskURL(src.disks[0]), count: 8), "BOOTDISK",
                  "writing the copy leaves the source intact")
            let order = (try? MachineStore.load().machines.map(\.id)) ?? []
            equal(order, [src.id, dup.id], "copy listed right after the source")
            equal(dupBundle.url.deletingLastPathComponent().standardizedFileURL,
                  source.url.deletingLastPathComponent().standardizedFileURL,
                  "copy lives next to the source")
        }
        let again = try? MachineOperations.duplicate(id: src.id)
        equal(again?.url.lastPathComponent, "Ubuntu Copy 2.veloxvm", "second copy gets a free name")
        equal((try? again?.loadSpec())?.name, "Ubuntu Copy 2", "second copy gets an unused VM name")

        // A "Not found" row still holding the next free-on-disk path: Duplicate skips it
        // instead of failing "share one bundle" after the copy.
        if let again, let s = try? again.loadSpec() {
            let parked = sandbox.appendingPathComponent("Parked-\(s.id).veloxvm", isDirectory: true)
            try? fm.moveItem(at: again.url, to: parked)       // its row now reads Not found
            let third = try? MachineOperations.duplicate(id: src.id)
            check(third != nil, "duplicate beside a Not-found row succeeds")
            equal(third?.url.lastPathComponent, "Ubuntu Copy 3.veloxvm", "…skipping the row's path")
            equal((try? third?.loadSpec())?.name, "Ubuntu Copy 3", "…and its name")
            if let third, let t = (try? third.loadSpec()).flatMap({ try? MachineStore.delete(id: $0.id) }) ?? nil {
                try? fm.removeItem(at: t)
            }
            _ = try? MachineStore.remove(id: s.id)
            try? fm.removeItem(at: parked)
        }
    }

    // MARK: Disks
    do {
        let lock = try? source.acquireRunLock(name: src.name)
        check(fails { try MachineOperations.addDisk(id: src.id, sizeBytes: 2 << 30) }?
              .contains("is running") == true, "add disk refuses while running")
        lock?.release()

        let added = try? MachineOperations.addDisk(id: src.id, sizeBytes: 2 << 30, bus: .nvme)
        check(added != nil, "add disk on a stopped VM")
        if let added {
            let size = (try? fm.attributesOfItem(atPath: source.diskURL(added).path)[.size]) as? UInt64
            equal(size, 2 << 30, "new disk file has the requested size")
            let alloc = (try? source.diskURL(added).resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?
                .totalFileAllocatedSize ?? -1
            check(alloc >= 0 && alloc < 1 << 20, "new disk is sparse")
            equal((try? source.loadSpec())?.disks.count, 2, "spec lists the new disk")
            equal((try? source.loadSpec())?.disks.last?.bus, .nvme, "new disk keeps its bus")
        }
        check(fails { try MachineOperations.addDisk(id: src.id, sizeBytes: 1000) } != nil,
              "add disk validates the size")
        equal((try? source.loadSpec())?.disks.count, 2, "a rejected add leaves the spec alone")

        let boot = src.disks[0]
        equal(fails { try MachineOperations.growDisk(id: src.id, diskID: boot.id, toBytes: boot.sizeBytes - 512) },
              "Disks can only grow.", "grow refuses to shrink")
        try? Data("state".utf8).write(to: source.savedStateURL)
        try? Data("fp".utf8).write(to: source.savedStateFingerprintURL)
        let bigger = boot.sizeBytes + (1 << 30)
        equal(fails { try MachineOperations.growDisk(id: src.id, diskID: boot.id, toBytes: bigger) },
              "VM is suspended. Try again.", "grow on a suspended VM needs consent")
        check(source.hasSavedState, "…and keeps the saved state without it")
        check((try? MachineOperations.growDisk(id: src.id, diskID: boot.id, toBytes: bigger,
                                               discardingSavedState: true)) != nil,
              "grow with consent")
        check(!source.hasSavedState && !fm.fileExists(atPath: source.savedStateFingerprintURL.path),
              "grow deleted the saved state and its fingerprint")
        let size = (try? fm.attributesOfItem(atPath: source.diskURL(boot).path)[.size]) as? UInt64
        equal(size, bigger, "disk file grew")
        equal((try? source.loadSpec())?.disks.first?.sizeBytes, bigger, "spec records the new size")
        equal(read(source.diskURL(boot), count: 8), "BOOTDISK", "grow keeps the disk's bytes")

        try? Data("{}".utf8).write(to: source.revertJournalURL)
        check(fails { try MachineOperations.addDisk(id: src.id, sizeBytes: 2 << 30) }?
              .contains("Revert pending") == true, "disk edits refuse a pending revert")
        try? fm.removeItem(at: source.revertJournalURL)

        equal(fails { try MachineOperations.removeDisk(id: src.id, diskID: boot.id) },
              "Boot disk can't be removed.", "remove refuses the boot disk")
        if let added {
            let file = source.diskURL(added)
            try? Data("state".utf8).write(to: source.savedStateURL)
            equal(fails { try MachineOperations.removeDisk(id: src.id, diskID: added.id) },
                  "VM is suspended. Try again.", "remove on a suspended VM needs consent")
            check(fm.fileExists(atPath: file.path), "…and keeps the disk without it")
            let trashed = try? MachineOperations.removeDisk(id: src.id, diskID: added.id,
                                                            discardingSavedState: true)
            check(trashed != nil, "remove a data disk with consent")
            if let t = trashed ?? nil { try? fm.removeItem(at: t) }   // keep the user's Trash clean
            equal((try? source.loadSpec())?.disks.map(\.id), [boot.id], "spec drops the removed disk")
            check(!fm.fileExists(atPath: file.path) && !source.hasSavedState,
                  "remove moved the file out and discarded the saved state")
            equal(fails { try MachineOperations.removeDisk(id: src.id, diskID: added.id) },
                  "Disk not found.", "removing it again: not found")
        }
    }

    // MARK: Time Machine
    do {
        check((try? MachineOperations.setTimeMachineExcluded(id: src.id, false)) != nil, "include in backups")
        check(!MachineOperations.isTimeMachineExcluded(source), "attribute cleared")
        equal((try? source.loadSpec())?.timeMachineExcluded, false, "spec records inclusion")
        check((try? MachineOperations.setTimeMachineExcluded(id: src.id, true)) != nil, "exclude from backups")
        check(MachineOperations.isTimeMachineExcluded(source), "attribute set")
        equal((try? source.loadSpec())?.timeMachineExcluded, true, "spec records exclusion")
    }

    // MARK: Available URL (the one bundle-name picker, shared by create and relocate)
    do {
        let dir = sandbox.appendingPathComponent("Names", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let first = MachineBundle.availableURL(fileName: "Box", in: dir)
        equal(first.lastPathComponent, "Box.veloxvm", "free name used as given")
        try? fm.createDirectory(at: first, withIntermediateDirectories: false)
        equal(MachineBundle.availableURL(fileName: "Box", in: dir).lastPathComponent,
              "Box 2.veloxvm", "clash gets a number")
        equal(MachineBundle.availableURL(for: "Box", in: dir),
              MachineBundle.availableURL(fileName: "Box", in: dir), "for: delegates to fileName:")
        // isAvailableURLVariant recognises every name availableURL hands out, and no other.
        var produced: [String] = []
        for _ in 0..<3 {
            let next = MachineBundle.availableURL(fileName: "Box", in: dir)
            produced.append(next.deletingPathExtension().lastPathComponent)
            try? fm.createDirectory(at: next, withIntermediateDirectories: false)
        }
        equal(produced, ["Box 2", "Box 3", "Box 4"], "clash names count up")
        check((["Box"] + produced).allSatisfy { MachineBundle.isAvailableURLVariant($0, of: "Box") },
              "isAvailableURLVariant accepts availableURL's names")
        for other in ["Box 1", "Box 0", "Box ", "Box x", "Boxes", "Box 2 2", "Other"] {
            check(!MachineBundle.isAvailableURLVariant(other, of: "Box"),
                  "isAvailableURLVariant rejects “\(other)”")
        }
        try? fm.removeItem(at: dir)
    }

    // MARK: Relocate
    var current = source
    do {
        let elsewhere = sandbox.appendingPathComponent("Elsewhere", isDirectory: true)
        let lock = try? current.acquireRunLock(name: src.name)
        check(fails { try MachineOperations.relocate(id: src.id, to: elsewhere) }?
              .contains("is running") == true, "relocate refuses while running")
        lock?.release()
        check(fails { try MachineOperations.relocate(id: src.id, to: current.url.appendingPathComponent("Disks")) } != nil,
              "relocate refuses a folder inside the bundle")
        equal((try? MachineOperations.relocate(id: src.id, to: current.url.deletingLastPathComponent()))?.url,
              current.url, "relocate to the same folder is a no-op")

        let pre = try? MachineOperations.relocationPreflight(id: src.id, to: elsewhere)
        check(pre?.sameVolume == true && pre?.fits == true, "preflight: same volume is a rename")

        // A "Not found" row already holds `Elsewhere/<name>.veloxvm`: the move takes the next
        // name instead of failing validate after the rename (or a whole cross-volume copy).
        let blockerSpec = spec("Blocker")
        let blockerPath = elsewhere.appendingPathComponent(current.url.lastPathComponent, isDirectory: true)
        _ = try? MachineStore.mutate { $0.machines.append(MachineEntry(id: blockerSpec.id, path: blockerPath.path)) }

        try? fm.createDirectory(at: current.checkpointsDirectory.appendingPathComponent("aaaa0001"),
                                withIntermediateDirectories: true)
        try? Data("ckpt".utf8).write(to: current.checkpointsDirectory
            .appendingPathComponent("aaaa0001").appendingPathComponent("config.json"))
        let oldName = current.url.lastPathComponent
        let moved = try? MachineOperations.relocate(id: src.id, to: elsewhere)
        check(moved != nil, "relocate (rename) succeeds beside a Not-found row")
        if let moved {
            equal(moved.url.lastPathComponent,
                  oldName.replacingOccurrences(of: ".veloxvm", with: " 2.veloxvm"),
                  "relocate skips a listed path, keeping the bundle's name stem")
            check(!fm.fileExists(atPath: current.url.path), "old location is gone")
            equal(read(moved.diskURL(src.disks[0]), count: 8), "BOOTDISK", "disk moved intact")
            equal((try? MachineStore.load().entry(id: src.id)?.path), moved.url.path, "row repointed")
            check(MachineOperations.isTimeMachineExcluded(moved), "exclusion survives a rename")
            current = moved
        }
        _ = try? MachineStore.remove(id: blockerSpec.id)

        // The copy path (another volume), forced on this one.
        let third = sandbox.appendingPathComponent("Third", isDirectory: true)
        let box = Locked<[Double]>([])
        // Mid-copy, the source's config.lock is held: a settings write would otherwise land
        // in the config.json the move deletes.
        let configLockPath = current.url.appendingPathComponent("config.lock").path
        let editBlocked = Locked<Bool?>(nil)
        let copied = try? MachineOperations.relocate(id: src.id, to: third, forceCopy: true,
                                                     progress: { f in
            box.withLock { $0.append(f) }
            guard f < 1, editBlocked.withLock({ $0 }) == nil else { return }
            let fd = open(configLockPath, O_RDONLY | O_CREAT | O_CLOEXEC, 0o644)
            defer { if fd >= 0 { close(fd) } }
            editBlocked.withLock { $0 = fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) != 0 }
        })
        equal(editBlocked.withLock { $0 }, true, "relocate holds config.lock while copying")
        check(copied != nil, "relocate (copy) succeeds")
        if let copied {
            check(!fm.fileExists(atPath: current.url.path), "copy path removed the source")
            equal(read(copied.diskURL(src.disks[0]), count: 8), "BOOTDISK", "disk copied intact")
            let alloc = (try? copied.diskURL(src.disks[0]).resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?
                .totalFileAllocatedSize ?? Int.max
            check(alloc < 16 << 20, "copied disk stays sparse")
            check(fm.fileExists(atPath: copied.checkpointsDirectory
                .appendingPathComponent("aaaa0001/config.json").path), "checkpoints travel along")
            check(!fm.fileExists(atPath: copied.runLockURL.path), "run lock not copied")
            check(MachineOperations.isTimeMachineExcluded(copied), "exclusion re-applied after a copy")
            equal((try? MachineStore.load().entry(id: src.id)?.path), copied.url.path, "row repointed")
            let leftovers = (try? fm.contentsOfDirectory(atPath: third.path))?.filter { $0.hasSuffix(".tmp") } ?? []
            check(leftovers.isEmpty, "no staging folder left")
            check(box.withLock { $0.last } == 1, "relocate reports progress up to 1")
            current = copied
        }
        try? fm.removeItem(at: current.checkpointsDirectory)
    }

    // MARK: Copy cost (sparse vs not, largest file)
    do {
        let dir = sandbox.appendingPathComponent("Cost", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let disk = dir.appendingPathComponent("disk.img")
        try? Storage.createBlankDisk(at: disk, bytes: 8 << 30)       // sparse: ~0 allocated
        write("DATA", to: disk)
        let apfs = Storage.VolumeFileLimits(supportsSparseFiles: true, maxFileSize: nil)
        let exfat = Storage.VolumeFileLimits(supportsSparseFiles: false, maxFileSize: nil)
        let fat32 = Storage.VolumeFileLimits(supportsSparseFiles: false, maxFileSize: (4 << 30) - 1)
        let sparseCost = MachineOperations.copyCost([disk], limits: apfs)
        check(sparseCost.bytes < 16 << 20 && !sparseCost.fileTooLarge, "copy cost: sparse volume pays allocated bytes")
        let fullCost = MachineOperations.copyCost([disk], limits: exfat)
        equal(fullCost.bytes, 8 << 30, "copy cost: a volume without sparse files pays the logical size")
        check(!fullCost.fileTooLarge, "copy cost: no size limit, no refusal")
        check(MachineOperations.copyCost([disk], limits: fat32).fileTooLarge,
              "copy cost: an 8 GB disk can't go on FAT32")
        let pre = MachineOperations.RelocationPreflight(sameVolume: false, bytesNeeded: 1, bytesAvailable: 10,
                                                        fileTooLarge: true)
        equal(pre.problem, MachineOperations.driveCantHoldDisks, "preflight refuses a too-large disk")
        equal(MachineOperations.RelocationPreflight(sameVolume: false, bytesNeeded: 11, bytesAvailable: 10).problem,
              MachineOperations.notEnoughSpace, "preflight refuses a copy that won't fit")
        check(MachineOperations.RelocationPreflight(sameVolume: true, bytesNeeded: 11, bytesAvailable: 10).fits,
              "preflight: a rename always fits")
        let local = Storage.volumeFileLimits(at: dir)
        check(local.supportsSparseFiles && local.canHold(fileOfSize: 8 << 30),
              "the sandbox's APFS volume reports sparse files and no small size limit")
        try? fm.removeItem(at: dir)
    }

    // MARK: Add existing
    do {
        let outside = sandbox.appendingPathComponent("Outside", isDirectory: true)
        guard let loose = try? MachineBundle.create(in: outside, spec: spec("Loose")),
              let looseSpec = try? loose.loadSpec() else { check(false, "create a loose bundle"); return }
        if case .new = try? MachineOperations.inspectExisting(at: loose.url) {
            check(true, "an unlisted bundle inspects as new")
        } else { check(false, "an unlisted bundle inspects as new") }
        equal((try? MachineOperations.addExisting(at: loose.url))?.id, looseSpec.id, "add existing lists it")
        if case .alreadyListed = try? MachineOperations.inspectExisting(at: loose.url) {
            check(true, "re-adding: already listed")
        } else { check(false, "re-adding: already listed") }

        // A Finder move: the row's path is gone, the bundle is elsewhere.
        let movedURL = sandbox.appendingPathComponent("Moved.veloxvm", isDirectory: true)
        try? fm.moveItem(at: loose.url, to: movedURL)
        if case .moved = try? MachineOperations.inspectExisting(at: movedURL) {
            check(true, "a moved bundle inspects as moved")
        } else { check(false, "a moved bundle inspects as moved") }
        _ = try? MachineOperations.addExisting(at: movedURL)
        equal((try? MachineStore.load().entry(id: looseSpec.id)?.path), movedURL.standardizedFileURL.path,
              "add existing repoints a moved VM")

        // The listed bundle is on an unplugged drive: a bundle found elsewhere may be a Finder
        // copy, so it is not silently repointed.
        let unplugged = URL(fileURLWithPath: "/Volumes/VeloxSelfTestUnplugged-\(UUID().uuidString)")
            .appendingPathComponent("Loose.veloxvm", isDirectory: true)
        _ = try? MachineStore.mutate { m in
            if let i = m.machines.firstIndex(where: { $0.id == looseSpec.id }) { m.machines[i].path = unplugged.path }
        }
        if case .listedElsewhereUnreachable(_, let path) = try? MachineOperations.inspectExisting(at: movedURL) {
            equal(path, unplugged.path, "an unplugged listed bundle inspects as unreachable")
        } else { check(false, "an unplugged listed bundle inspects as unreachable") }
        equal(fails { try MachineOperations.addExisting(at: movedURL) }, MachineOperations.listedOnUnmountedDisk,
              "an unreachable listed bundle is not repointed without consent")
        equal((try? MachineStore.load().entry(id: looseSpec.id)?.path), unplugged.path, "row kept on refusal")
        _ = try? MachineOperations.addExisting(at: movedURL, replacingUnreachable: true)
        equal((try? MachineStore.load().entry(id: looseSpec.id)?.path), movedURL.standardizedFileURL.path,
              "consent repoints an unreachable row")

        // The volume check itself, against a stand-in /Volumes.
        let vols = sandbox.appendingPathComponent("Vols", isDirectory: true)
        try? fm.createDirectory(at: vols.appendingPathComponent("Stale"), withIntermediateDirectories: true)
        check(MachineOperations.isOnUnmountedVolume(vols.appendingPathComponent("Gone/A.veloxvm"), volumesRoot: vols),
              "a missing volume folder is unmounted")
        check(MachineOperations.isOnUnmountedVolume(vols.appendingPathComponent("Stale/A.veloxvm"), volumesRoot: vols),
              "a stale mount-point folder is unmounted")
        check(!MachineOperations.isOnUnmountedVolume(sandbox.appendingPathComponent("A.veloxvm"), volumesRoot: vols),
              "a path outside the volumes root is on a mounted volume")
        check(!MachineOperations.isOnUnmountedVolume(vols, volumesRoot: vols), "the volumes root itself is mounted")

        // A Finder copy: same id, both present.
        let copyURL = sandbox.appendingPathComponent("FinderCopy.veloxvm", isDirectory: true)
        try? fm.copyItem(at: movedURL, to: copyURL)
        if case .copyOfListed(_, let listed, let suspended) = try? MachineOperations.inspectExisting(at: copyURL) {
            equal(listed, "Loose", "a Finder copy is recognised")
            check(!suspended, "…and reads as not suspended")
        } else { check(false, "a Finder copy is recognised") }
        equal(fails { try MachineOperations.addExisting(at: copyURL) }, MachineStore.alreadyListed,
              "a copy needs asCopy")
        let copyBundle = MachineBundle(url: copyURL)
        check((try? MachineSnapshots.create(in: copyBundle)) != nil, "checkpoint the copy")
        equal(fails { try MachineOperations.addExisting(at: copyURL, asCopy: true) },
              "Has checkpoints. Use Duplicate.", "a copy with checkpoints is refused")
        try? fm.removeItem(at: copyBundle.checkpointsDirectory)
        // A staging leftover is not a checkpoint.
        try? fm.createDirectory(at: copyBundle.checkpointsDirectory
            .appendingPathComponent("bbbb0001.tmp"), withIntermediateDirectories: true)
        try? Data("state".utf8).write(to: MachineBundle(url: copyURL).savedStateURL)
        if case .copyOfListed(_, _, let suspended) = try? MachineOperations.inspectExisting(at: copyURL) {
            check(suspended, "a suspended Finder copy says so (the GUI warns before discarding)")
        } else { check(false, "a suspended Finder copy is recognised") }
        equal(fails { try MachineOperations.addExisting(at: copyURL, asCopy: true) },
              "VM is suspended. Try again.", "asCopy never discards a saved state without consent")
        check(MachineBundle(url: copyURL).hasSavedState, "…and keeps it")
        equal((try? MachineBundle(url: copyURL).loadSpec())?.id, looseSpec.id, "…and the old identity")
        let fresh = try? MachineOperations.addExisting(at: copyURL, asCopy: true, discardingSavedState: true)
        check(fresh != nil && fresh?.id != looseSpec.id, "asCopy lists it under a new id")
        if let fresh {
            check(fresh.network.macAddress != looseSpec.network.macAddress, "asCopy mints a new MAC")
            check(fresh.identity.machineIdentifier != looseSpec.identity.machineIdentifier,
                  "asCopy mints a new machine identifier")
            equal(fresh.disks.map(\.id), looseSpec.disks.map(\.id), "asCopy keeps disk ids (same files)")
            check(!MachineBundle(url: copyURL).hasSavedState, "asCopy with consent discards the saved state")
            equal(fresh.name, "Loose 2", "asCopy names the copy apart from the listed VM")
        }
        let notBundle = sandbox.appendingPathComponent("Plain", isDirectory: true)
        try? fm.createDirectory(at: notBundle, withIntermediateDirectories: true)
        equal(fails { try MachineOperations.addExisting(at: notBundle) }, "Not a .veloxvm bundle.",
              "add existing refuses a plain folder")
    }

    // MARK: Delete (trash)
    do {
        let lock = try? current.acquireRunLock(name: src.name)
        check(fails { try MachineStore.delete(id: src.id) }?.contains("is running") == true,
              "delete refuses while running")
        lock?.release()
        // Delete frees the VM's vmnet IP reservation.
        let net = try? MachineNetworkStore.create(name: "OpsNet", gateway: "10.77.0.0/24", hostSubnets: [])
        var mac: String?
        if let net {
            let spec = try? current.updateSpec { s in
                s.network.mode = .vmnet
                s.network.networkID = net.id
            }
            mac = spec?.network.macAddress
            if let mac { _ = try? MachineNetworkStore.ensureReservation(networkID: net.id, mac: mac) }
        }
        equal(try? MachineNetworkStore.load().network(id: net?.id ?? "")?.reservations.count, 1,
              "vmnet VM holds a reservation")
        let parent = current.url.deletingLastPathComponent()
        let trashed = try? MachineStore.delete(id: src.id)
        equal(try? MachineNetworkStore.load().network(id: net?.id ?? "")?.reservations.count, 0,
              "delete frees the IP reservation")
        check(!fm.fileExists(atPath: current.url.path), "delete moves the bundle away")
        check(fm.fileExists(atPath: parent.path), "delete keeps the parent folder")
        check((try? MachineStore.load().entry(id: src.id)) == nil, "delete drops the row")
        if let t = trashed ?? nil { try? fm.removeItem(at: t) }  // keep the Trash clean
    }
    if let dupBundle, let s = try? dupBundle.loadSpec(),
       let t = (try? MachineStore.delete(id: s.id)) ?? nil { try? fm.removeItem(at: t) }
}
