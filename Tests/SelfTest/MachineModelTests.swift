import Foundation
import VeloxCore
import os
import Virtualization

// Virtual Machines core model: MachineSpec, MachineBundle, MachineStore, MachineCapabilities,
// QuitPlan. Everything runs against a sandboxed VELOX_HOME — never the real ~/.velox.

@MainActor func runMachineModelTests() {
    shortIDTests()
    machineSpecTests()
    machineBundleTests()
    machineStoreTests()
    machineCapabilitiesTests()
    quitPlanTests()
}

@MainActor private func withMachineSandbox(_ tag: String, _ body: (URL) -> Void) {
    let fm = FileManager.default
    let sandbox = fm.temporaryDirectory.appendingPathComponent("velox-\(tag)-\(getpid())")
    try? fm.removeItem(at: sandbox)
    try? fm.createDirectory(at: sandbox, withIntermediateDirectories: true)
    setenv("VELOX_HOME", sandbox.path, 1)
    defer { unsetenv("VELOX_HOME"); try? fm.removeItem(at: sandbox) }
    body(sandbox.resolvingSymlinksInPath())
}

@MainActor private func throwsMessage(_ body: () throws -> Void) -> String? {
    do { try body(); return nil } catch { return error.localizedDescription }
}

/// A small valid Linux spec (sparse disks cost nothing).
private func smallSpec(_ name: String = "Test VM", guest: MachineSpec.Guest = .linux) -> MachineSpec {
    var spec = MachineSpec.defaults(for: guest, name: name, hostCPUs: 8, hostMemory: 16 << 30)
    spec.disks = [MachineSpec.DiskSpec(sizeBytes: MachineSpec.minimumDiskBytes(for: guest))]
    return spec
}

// MARK: - ShortID

@MainActor private func shortIDTests() {
    let ids = (0..<64).map { _ in ShortID.make() }
    check(ids.allSatisfy(ShortID.isValid), "ShortID.make yields 8 lowercase hex")
    check(Set(ids).count > 60, "ShortID.make is random")
    check(RemoteHost.newID().count == 8 && ShortID.isValid(RemoteHost.newID()), "RemoteHost id is a ShortID")
    check(ShortID.isValid(MachineSpec.defaults(for: .linux).id), "MachineSpec id is a ShortID")
    for bad in ["", "abc", "0123456", "012345678", "ABCDEF01", "0123456g", "../../x", "01234\u{301}56"] {
        check(!ShortID.isValid(bad), "ShortID rejects \(bad.debugDescription)")
    }
}

// MARK: - MachineSpec

@MainActor private func machineSpecTests() {
    section("MachineSpec")
    let gib = MachineSpec.gib

    // Defaults: arithmetic pinned for a 10-core / 16 GiB host and a tiny one.
    let mac = MachineSpec.defaults(for: .macOS, hostCPUs: 10, hostMemory: 16 * gib)
    equal(mac.cpuCount, 5, "macOS default: half the host CPUs")
    equal(mac.memoryBytes, 4 * gib, "macOS default: a quarter of 16 GiB = 4 GiB")
    equal(mac.disks.first?.sizeBytes, 80 * gib, "macOS default disk 80 GiB")
    equal(mac.pointer, .trackpad, "macOS uses the trackpad")
    check(!mac.clipboard && !mac.rosetta, "macOS: no Linux-only devices")
    check(mac.display.autoResize, "macOS display auto-resizes")
    check((try? mac.validate()) != nil, "macOS defaults validate")

    let big = MachineSpec.defaults(for: .macOS, hostCPUs: 32, hostMemory: 128 * gib)
    equal(big.cpuCount, 8, "CPU default capped at 8")
    equal(big.memoryBytes, 8 * gib, "macOS RAM default capped at 8 GiB")
    let tiny = MachineSpec.defaults(for: .linux, hostCPUs: 2, hostMemory: 4 * gib)
    equal(tiny.cpuCount, 2, "CPU default floor 2")
    equal(tiny.memoryBytes, 2 * gib, "Linux RAM default floor 2 GiB")
    let linux = MachineSpec.defaults(for: .linux, hostCPUs: 8, hostMemory: 32 * gib)
    equal(linux.memoryBytes, 4 * gib, "Linux RAM default capped at 4 GiB")
    equal(linux.pointer, .usbScreen, "Linux default pointer: USB screen-coordinate")
    check(linux.clipboard, "Linux default: clipboard on")
    check(!linux.display.autoResize, "Linux display resize is opt-in")
    check((try? linux.validate()) != nil, "Linux defaults validate")

    check(ShortID.isValid(linux.id), "id is 8 hex")
    check(ShortID.isValid(linux.disks[0].id), "disk id is 8 hex")
    check(VMConfiguration.validMAC(linux.network.macAddress) != nil, "fresh MAC is locally administered unicast")
    check(linux.id != MachineSpec.defaults(for: .linux).id, "two defaults get different ids")

    // Round trip through the manifest coder (ISO dates, base64 identity).
    var full = linux
    full.identity = .init(hardwareModel: nil, machineIdentifier: Data([1, 2, 3, 4]))
    full.shares = [.init(path: "/Users/test/src", readOnly: true)]
    full.installMedia = .init(path: "/tmp/ubuntu.iso", kind: .iso)
    full.notes = "n"
    full.created = Date(timeIntervalSince1970: 1_700_000_000)
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    if let data = try? encoder.encode(full),
       let back = try? decoder.decode(MachineSpec.self, from: data) {
        equal(back, full, "spec round-trips")
        let text = String(decoding: data, as: UTF8.self)
        check(text.contains("\"AQIDBA==\""), "identity blob is base64 in JSON")
    } else {
        check(false, "spec encodes and decodes")
    }

    // Tolerant decode: only id + guest; everything else defaults; unknown enum values degrade.
    let minimal = #"{"id":"0a1b2c3d","guest":"linux","pointer":"laser","network":{"mode":"carrier-pigeon","macAddress":"02:00:00:00:00:01"},"future":"x"}"#
    if let m = try? decoder.decode(MachineSpec.self, from: Data(minimal.utf8)) {
        equal(m.name, "Linux", "missing name → guest name")
        equal(m.version, MachineSpec.currentVersion, "missing version → current")
        equal(m.pointer, .usbScreen, "unknown pointer → guest default")
        equal(m.network.mode, .nat, "unknown NIC mode → NAT")
        equal(m.network.macAddress, "02:00:00:00:00:01", "MAC kept")
        equal(m.display, .default(for: .linux), "missing display → guest default")
        check(m.audioOutput && m.timeMachineExcluded, "bool defaults")
        check(m.disks.isEmpty, "missing disks → empty (validate flags it)")
        check(throwsMessage { try m.validate() } == "No disk.", "…and validate says so")
    } else {
        check(false, "a minimal spec decodes")
    }
    let noMAC = #"{"id":"0a1b2c3d","guest":"linux","disks":[{"id":"00000001"}]}"#
    if let m = try? decoder.decode(MachineSpec.self, from: Data(noMAC.utf8)) {
        equal(m.network.macAddress, "", "decode never invents a MAC")
        equal(m.disks.first?.sizeBytes, 64 << 30, "disk size defaults")
        equal(throwsMessage { try m.validate() }, "Invalid MAC address.", "missing MAC fails validate")
    } else { check(false, "spec without network decodes") }
    check((try? decoder.decode(MachineSpec.self, from: Data(#"{"guest":"linux"}"#.utf8))) == nil,
          "a spec without id does not decode")
    check((try? decoder.decode(MachineSpec.self, from: Data(#"{"id":"0a1b2c3d","guest":"windows"}"#.utf8))) == nil,
          "a Windows guest does not decode (out of scope)")

    // validate() rules.
    func rejects(_ edit: (inout MachineSpec) -> Void, guest: MachineSpec.Guest = .linux,
                 _ message: String) {
        var s = smallSpec(guest: guest)
        edit(&s)
        let got = throwsMessage { try s.validate() }
        check(got == message, "validate: \(message) (got \(got ?? "nil"))")
    }
    rejects({ $0.name = "   " }, "Name can't be empty.")
    rejects({ $0.name = String(repeating: "x", count: 65) }, "Name is too long.")
    var slashed = smallSpec("a/b: c")
    check((try? slashed.validate()) != nil, "validate: / and : are fine in a name (file name is sanitized)")
    slashed.name = "x"
    rejects({ $0.cpuCount = 0 }, "CPU count out of range.")
    rejects({ $0.cpuCount = 10_000 }, "CPU count out of range.")
    rejects({ $0.memoryBytes = 512 << 20 }, "Memory out of range.")
    rejects({ $0.memoryBytes = (2 << 30) + 1 }, "Memory must be whole MiB.")
    rejects({ $0.memoryBytes = 3 << 30 }, guest: .macOS, "Memory out of range.")
    rejects({ $0.display.widthPixels = 100 }, "Display size out of range.")
    rejects({ $0.display.pixelsPerInch = 10 }, "Display PPI out of range.")
    rejects({ $0.display.hdr = true }, "HDR needs a macOS guest.")
    rejects({ $0.disks = [] }, "No disk.")
    rejects({ $0.disks.append($0.disks[0]) }, "Duplicate disk id.")
    rejects({ $0.disks[0].sizeBytes = 4 << 30 }, "Boot disk too small.")
    rejects({ $0.disks[0].sizeBytes += 1 }, "Disk size out of range.")
    rejects({ $0.disks[0].bus = .nvme }, guest: .macOS, "NVMe needs a Linux guest.")
    rejects({ $0.network.macAddress = "01:00:00:00:00:01" }, "Invalid MAC address.")   // multicast
    rejects({ $0.network.macAddress = "00:11:22:33:44:55" }, "Invalid MAC address.")   // universal
    rejects({ $0.network.mode = .vmnet }, "No network selected.")
    rejects({ $0.network.mode = .bridged }, "No interface selected.")
    rejects({ $0.shares = [.init(path: "relative")] }, "Share path must be absolute.")
    rejects({ $0.shares = [.init(path: "/a"), .init(path: "/a/")] }, "Duplicate share.")
    rejects({ $0.installMedia = .init(path: "/x.ipsw", kind: .ipsw) }, "Linux installs from an ISO.")
    rejects({ $0.installMedia = .init(path: "/x.iso", kind: .iso) }, guest: .macOS, "macOS installs from an IPSW.")
    rejects({ $0.rosetta = true }, guest: .macOS, "Rosetta needs a Linux guest.")
    rejects({ $0.clipboard = true }, guest: .macOS, "Clipboard needs a Linux guest.")
    rejects({ $0.secureBoot = true }, guest: .macOS, "Secure Boot needs a Linux guest.")
    rejects({ $0.nestedVirtualization = true }, guest: .macOS, "Nested virtualization needs a Linux guest.")
    rejects({ $0.pointer = .usbScreen }, guest: .macOS, "macOS uses the trackpad.")
    var nvme = smallSpec()
    nvme.disks[0].bus = .nvme
    nvme.rosetta = true; nvme.secureBoot = true; nvme.nestedVirtualization = true
    nvme.pointer = .trackpad
    check((try? nvme.validate()) != nil, "Linux: NVMe, Rosetta, Secure Boot, nested, trackpad all valid")

    // Hardware fingerprint: stable, sensitive to hardware, blind to cosmetics.
    let base = smallSpec()
    equal(base.hardwareFingerprint, base.hardwareFingerprint, "fingerprint is deterministic")
    equal(base.hardwareFingerprint.count, 64, "fingerprint is SHA-256 hex")
    var cosmetic = base
    cosmetic.name = "Renamed"; cosmetic.notes = "x"
    cosmetic.capturesSystemKeys.toggle(); cosmetic.display.autoResize.toggle()
    cosmetic.timeMachineExcluded.toggle(); cosmetic.lastBooted = Date()
    equal(cosmetic.hardwareFingerprint, base.hardwareFingerprint, "name/notes/view settings don't change it")
    // adoptViewFields copies exactly the fields the fingerprint ignores.
    let viewEdits: [(String, (inout MachineSpec) -> Void)] = [
        ("name", { $0.name = "Other" }), ("notes", { $0.notes = "n" }),
        ("system keys", { $0.capturesSystemKeys.toggle() }),
        ("auto-resize", { $0.display.autoResize.toggle() }),
        ("Time Machine", { $0.timeMachineExcluded.toggle() }),
    ]
    for (what, edit) in viewEdits {
        var source = base
        edit(&source)
        var adopted = base
        adopted.adoptViewFields(from: source)
        check(adopted == source, "adoptViewFields copies \(what)")
        equal(adopted.hardwareFingerprint, base.hardwareFingerprint, "adopting \(what) keeps the hardware")
    }
    let hardwareEdits: [(String, (inout MachineSpec) -> Void)] = [
        ("RAM", { $0.memoryBytes += 1 << 30 }),
        ("CPU", { $0.cpuCount += 1 }),
        ("MAC", { $0.network.macAddress = "02:aa:bb:cc:dd:ee" }),
        ("identifier", { $0.identity.machineIdentifier = Data([9]) }),
        ("display", { $0.display.widthPixels += 8 }),
        ("disk", { $0.disks.append(.init(sizeBytes: 1 << 30)) }),
        ("share", { $0.shares.append(.init(path: "/tmp")) }),
        ("audio in", { $0.audioInput.toggle() }),
        ("ISO", { $0.installMedia = .init(path: "/x.iso", kind: .iso) }),
    ]
    for (what, edit) in hardwareEdits {
        var s = base
        edit(&s)
        check(s.hardwareFingerprint != base.hardwareFingerprint, "fingerprint changes with \(what)")
    }

    // Duplicate: new identity, same hardware shape (S7).
    var source = smallSpec()
    source.identity = .init(hardwareModel: Data([7]), machineIdentifier: Data([8]))
    source.firstBootedAt = Date()
    let copy = source.duplicated(name: "Copy")
    check(copy.id != source.id, "duplicate: new id")
    check(copy.network.macAddress != source.network.macAddress, "duplicate: new MAC")
    check(VMConfiguration.validMAC(copy.network.macAddress) != nil, "duplicate: MAC valid")
    check(copy.identity.machineIdentifier != nil && copy.identity.machineIdentifier != source.identity.machineIdentifier,
          "duplicate: new machine identifier minted")
    for guest in MachineSpec.Guest.allCases {
        let fresh = MachineSpec.defaults(for: guest, hostCPUs: 8, hostMemory: 16 * gib)
        let twin = fresh.duplicated(name: "Twin")
        let ids = [fresh.identity.machineIdentifier, twin.identity.machineIdentifier]
        for (label, id) in zip(["new", "duplicate"], ids) {
            let parsed: Bool
            switch guest {
            case .macOS: parsed = id.flatMap { VZMacMachineIdentifier(dataRepresentation: $0) } != nil
            case .linux: parsed = id.flatMap { VZGenericMachineIdentifier(dataRepresentation: $0) } != nil
            }
            check(parsed, "\(guest) \(label): identifier minted, valid VZ data")
        }
        check(ids[0] != ids[1], "\(guest): duplicate identifier differs")
    }
    equal(copy.identity.hardwareModel, source.identity.hardwareModel, "duplicate: hardware model kept")
    equal(copy.disks.map(\.sizeBytes), source.disks.map(\.sizeBytes), "duplicate: same disk sizes, in order")
    check(copy.disks[0].id != source.disks[0].id, "duplicate: new disk ids")
    check(copy.firstBootedAt != nil, "duplicate counts as booted (a missing disk later fails loudly)")
    check((try? copy.validate()) != nil, "duplicate validates")
}

// MARK: - MachineBundle

@MainActor private func machineBundleTests() {
    section("MachineBundle (sandboxed)")
    withMachineSandbox("bundle") { sandbox in
        let fm = FileManager.default
        let folder = sandbox.appendingPathComponent("My VMs", isDirectory: true)
        let spec = smallSpec("Ubuntu: Dev/1")

        equal(MachineBundle.fileName(for: "Ubuntu: Dev/1"), "Ubuntu- Dev-1", "file name drops / and :")
        equal(MachineBundle.fileName(for: "..hidden"), "hidden", "no leading dot")
        equal(MachineBundle.fileName(for: "   "), "Virtual Machine", "empty name → fallback")
        equal(MachineBundle.fileName(for: String(repeating: "x", count: 100)).count, 64, "≤64 chars")

        guard let bundle = try? MachineBundle.create(in: folder, spec: spec) else {
            check(false, "bundle creates"); return
        }
        equal(bundle.url.lastPathComponent, "Ubuntu- Dev-1.veloxvm", "bundle named after the VM")
        equal(bundle.url.deletingLastPathComponent().standardizedFileURL.path,
              folder.standardizedFileURL.path, "bundle sits in the chosen folder")

        // Every path under the bundle, and nowhere else.
        let inside: [URL] = [bundle.configURL, bundle.disksDirectory, bundle.diskURL(spec.disks[0]),
                             bundle.auxiliaryStorageURL, bundle.nvramURL, bundle.savedStateURL,
                             bundle.savedStateFingerprintURL, bundle.checkpointsDirectory,
                             bundle.checkpointDirectory(id: "abc"), bundle.revertJournalURL,
                             bundle.hotPluggedMediaURL, bundle.runLockURL, bundle.consoleLogURL,
                             bundle.thumbnailURL]
        check(inside.allSatisfy { $0.standardizedFileURL.path.hasPrefix(bundle.url.path + "/") },
              "every bundle path is inside the package")
        equal(Set(inside.map(\.path)).count, inside.count, "no two bundle paths collide")
        equal(bundle.diskURL(spec.disks[0]).lastPathComponent, "\(spec.disks[0].id).img", "disk file named by id")
        equal(bundle.checkpointDirectory(id: "abc").deletingLastPathComponent().path,
              bundle.checkpointsDirectory.path, "checkpoint under Checkpoints/")

        // Disk: raw sparse, the requested size, no data allocated.
        let disk = bundle.diskURL(spec.disks[0])
        equal(UInt64(logicalBytes(disk)), spec.disks[0].sizeBytes, "disk has the spec's logical size")
        check(allocBytes(disk) < 1 << 20, "disk is sparse")
        let head = (try? FileHandle(forReadingFrom: disk))?.readData(ofLength: 4) ?? Data()
        check(head != Data("shdw".utf8), "disk is raw, not ASIF")
        check(!bundle.hasSavedState, "no saved state at birth")
        check((try? bundle.url.resourceValues(forKeys: [.isExcludedFromBackupKey]))?.isExcludedFromBackup == true,
              "Time Machine exclusion applied")

        // Spec round trip through the bundle.
        equal(try? bundle.loadSpec(), spec, "loadSpec returns what create saved")
        var edited = spec
        edited.notes = "edited"
        check((try? bundle.saveSpec(edited)) != nil, "saveSpec writes")
        equal((try? bundle.loadSpec())?.notes, "edited", "…durably")
        check(!fm.fileExists(atPath: bundle.configURL.appendingPathExtension("tmp").path), "no tmp left behind")

        // A second VM with the same name gets "Name 2".
        let second = try? MachineBundle.create(in: folder, spec: smallSpec("Ubuntu: Dev/1"))
        equal(second?.url.lastPathComponent, "Ubuntu- Dev-1 2.veloxvm", "name clash → numbered bundle")

        // Invalid spec: nothing created.
        var bad = smallSpec("Bad")
        bad.cpuCount = 0
        check((try? MachineBundle.create(in: folder, spec: bad)) == nil, "invalid spec refused")
        check(!fm.fileExists(atPath: folder.appendingPathComponent("Bad.veloxvm").path), "…and leaves no bundle")

        // Corrupt config.
        if let second {
            try? Data("{".utf8).write(to: second.configURL)
            check((try? second.loadSpec()) == nil, "corrupt config.json throws")
        }

        // Run lock: exclusive, named error, probe never creates files in a missing bundle.
        try? fm.removeItem(at: bundle.runLockURL)
        check(!bundle.isRunLocked, "never-locked bundle reads free")
        check(!fm.fileExists(atPath: bundle.runLockURL.path), "…and the probe wrote no run.lock")
        if let held = try? bundle.acquireRunLock(name: "Dev") {
            check(bundle.isRunLocked, "run lock seen as held")
            let busy = throwsMessage { _ = try bundle.acquireRunLock(name: "Dev") }
            equal(busy, VeloxError.machineInUse("Dev").description, "second holder gets machineInUse")
            check(throwsMessage { try bundle.trash(name: "Dev") } != nil, "trash refused while locked")
            held.release()
            check(!bundle.isRunLocked, "released lock reads free")
            // The probe takes no lock: a start racing a listing never sees a phantom holder.
            let probing = DispatchQueue(label: "velox.selftest.probe")
            let stop = OSAllocatedUnfairLock(initialState: false)
            probing.async { while !stop.withLock({ $0 }) { _ = bundle.isRunLocked } }
            var phantom = 0
            for _ in 0..<300 {
                if let l = try? bundle.acquireRunLock(name: "Dev") { l.release() } else { phantom += 1 }
            }
            stop.withLock { $0 = true }
            probing.sync {}
            equal(phantom, 0, "concurrent probe never blocks acquireRunLock")
        } else {
            check(false, "run lock acquires")
        }
        let ghost = MachineBundle(url: folder.appendingPathComponent("Ghost.veloxvm"))
        check(!ghost.isRunLocked && !ghost.exists, "missing bundle: not locked, not existing")
        check(!fm.fileExists(atPath: ghost.url.path), "…and the probe created nothing")

        // Trash scope: only the package moves; the user's folder stays.
        let notBundle = MachineBundle(url: folder)
        check(throwsMessage { try notBundle.trash(name: "x") } != nil, "trash refuses a non-.veloxvm folder")
        let sibling = folder.appendingPathComponent("keep.txt")
        fm.createFile(atPath: sibling.path, contents: Data("keep".utf8))
        do {
            let trashed = try bundle.trash(name: "Dev")
            check(!fm.fileExists(atPath: bundle.url.path), "bundle moved out")
            check(fm.fileExists(atPath: folder.path) && fm.fileExists(atPath: sibling.path),
                  "parent folder and its other files untouched")
            if let trashed { try? fm.removeItem(at: trashed) }   // keep the user's Trash clean
        } catch {
            check(false, "trash works: \(error)")
        }
    }
}

// MARK: - MachineStore

@MainActor private func machineStoreTests() {
    section("MachineStore (sandboxed VELOX_HOME)")
    withMachineSandbox("machines") { sandbox in
        let fm = FileManager.default
        equal(Paths.root.resolvingSymlinksInPath().path, sandbox.path, "VELOX_HOME redirects Paths.root")

        // Missing = empty.
        equal((try? MachineStore.load())?.machines.count, 0, "missing machines.json = empty list")

        // Create into the default folder.
        let a = smallSpec("Alpha")
        guard let bundleA = try? MachineStore.create(a) else { check(false, "create lists a VM"); return }
        check(bundleA.url.path.hasPrefix(Paths.machines.standardizedFileURL.path),
              "default location is ~/.velox/machines")
        let other = sandbox.appendingPathComponent("Elsewhere", isDirectory: true)
        let b = smallSpec("Beta")
        let bundleB = try? MachineStore.create(b, in: other)
        check(bundleB?.url.path.hasPrefix(other.path) == true, "any folder is selectable")
        var manifest = (try? MachineStore.load()) ?? MachineManifest()
        equal(manifest.machines.map(\.id), [a.id, b.id], "entries in creation order")
        equal(manifest.revision, 2, "revision bumps per write")
        check(fm.fileExists(atPath: Paths.machineManifest.appendingPathExtension("bak").path), ".bak kept")

        // Duplicate id refused, nothing created.
        check((try? MachineStore.create(a, in: other)) == nil, "same id can't be created twice")
        check(!fm.fileExists(atPath: other.appendingPathComponent("Alpha.veloxvm").path),
              "…and no stray bundle is left")

        // Register: re-add semantics.
        equal(throwsMessage { try MachineStore.register(bundleAt: bundleA.url) }, MachineStore.alreadyListed,
              "re-adding a listed bundle is refused")
        check((try? MachineStore.register(bundleAt: other)) == nil, "a non-.veloxvm folder is refused")

        // Duplicate path / symlink / nested checks in validate.
        let entryA = MachineEntry(id: "11111111", path: bundleA.url.path)
        let sameAgain = MachineEntry(id: "22222222", path: bundleA.url.path + "/")
        check((try? MachineStore.validate(MachineManifest(machines: [entryA, sameAgain]))) == nil,
              "two entries on one path are refused")
        let link = sandbox.appendingPathComponent("link", isDirectory: true)
        try? fm.createSymbolicLink(at: link, withDestinationURL: bundleA.url.deletingLastPathComponent())
        let viaLink = MachineEntry(id: "33333333",
                                   path: link.appendingPathComponent(bundleA.url.lastPathComponent).path)
        check((try? MachineStore.validate(MachineManifest(machines: [entryA, viaLink]))) == nil,
              "the same bundle through a symlinked folder is refused")
        let nested = MachineEntry(id: "44444444", path: bundleA.url.appendingPathComponent("Inner.veloxvm").path)
        check((try? MachineStore.validate(MachineManifest(machines: [entryA, nested]))) == nil,
              "a bundle inside another is refused")
        let dupID = MachineEntry(id: entryA.id, path: "/elsewhere/x.veloxvm")
        check((try? MachineStore.validate(MachineManifest(machines: [entryA, dupID]))) == nil,
              "duplicate ids are refused")
        check((try? MachineStore.validate(MachineManifest(machines: [MachineEntry(id: "55555555", path: "rel")]))) == nil,
              "relative path refused")
        let missingTwins = [MachineEntry(id: "66666666", path: "/nope/x.veloxvm"),
                            MachineEntry(id: "77777777", path: "/nope/y.veloxvm")]
        check((try? MachineStore.validate(MachineManifest(machines: missingTwins))) != nil,
              "missing bundles at distinct paths validate")
        // PathCollision on the inode half: a hard-linked file under two names.
        let f1 = sandbox.appendingPathComponent("f1"), f2 = sandbox.appendingPathComponent("f2")
        fm.createFile(atPath: f1.path, contents: Data("x".utf8))
        try? fm.linkItem(at: f1, to: f2)
        equal(PathCollision.first(in: [(f1, "one"), (f2, "two")])?.kind, .sameFile,
              "hard link caught by inode")
        let same = PathCollision.first(in: [(f1, "one"), (f1, "again")])
        equal(same?.first, "one", "same path: earlier name first")
        equal(same?.kind, .samePath(Paths.comparablePath(f1)), "same path carries the path")
        let outer = sandbox.appendingPathComponent("Outer.veloxvm")
        let inner = outer.appendingPathComponent("Inner.veloxvm")
        equal(PathCollision.first(in: [(outer, "o"), (inner, "i")], nested: true)?.kind, .nested,
              "nested bundle collides")
        check(PathCollision.first(in: [(outer, "o"), (inner, "i")]) == nil,
              "nesting ignored unless asked")
        check(PathCollision.first(in: [(f1, "one"), (sandbox.appendingPathComponent("f3"), "three")]) == nil,
              "distinct files don't collide")

        // Missing bundle → Not found row, never dropped; still removable.
        if let bundleB {
            let moved = sandbox.appendingPathComponent("Moved.veloxvm")
            try? fm.moveItem(at: bundleB.url, to: moved)
            let rows = MachineStore.listings((try? MachineStore.load()) ?? MachineManifest())
            equal(rows.count, 2, "a missing bundle keeps its row")
            equal(rows.last?.status, .notFound, "…flagged Not found")
            check(rows.first?.spec?.name == "Alpha", "the present one resolves")
            equal((try? MachineStore.load())?.machines.count, 2, "load never drops the row")
            // Relocate the row to where it went: a mutation works with a Not-found row present.
            check((try? MachineStore.updatePath(id: b.id, to: moved)) != nil, "updatePath to the moved bundle")
            equal(MachineStore.listings((try? MachineStore.load()) ?? MachineManifest()).last?.spec?.id,
                  b.id, "…resolves again")
            check((try? MachineStore.updatePath(id: a.id, to: moved)) == nil,
                  "updatePath refuses a bundle of a different VM")
            // Mismatched: path now holds another VM's config.
            try? fm.copyItem(at: bundleA.configURL, to: moved.appendingPathComponent("config.json.a"))
            if let data = try? Data(contentsOf: bundleA.configURL) {
                try? fm.removeItem(at: moved.appendingPathComponent("config.json"))
                try? data.write(to: moved.appendingPathComponent("config.json"))
                let rows2 = MachineStore.listings((try? MachineStore.load()) ?? MachineManifest())
                equal(rows2.last?.status, .mismatched(foundID: a.id), "a replaced bundle is flagged mismatched")
                check(throwsMessage { if let t = try MachineStore.delete(id: b.id) { try? fm.removeItem(at: t) } }?
                      .contains("different VM") == true, "delete refuses a bundle of a different VM")
                check(fm.fileExists(atPath: moved.path), "…the other VM's bundle stays put")
                check((try? MachineStore.load())?.entry(id: b.id) != nil, "…and the row stays")
            }
            try? Data("{".utf8).write(to: moved.appendingPathComponent("config.json"))
            check(throwsMessage { if let t = try MachineStore.delete(id: b.id) { try? fm.removeItem(at: t) } } != nil,
                  "delete refuses an unreadable config")
            check(fm.fileExists(atPath: moved.path), "…and leaves it on disk")
            if case .unreadable = MachineStore.listings((try? MachineStore.load()) ?? MachineManifest()).last?.status {
                check(true, "an unreadable config is flagged, not dropped")
            } else {
                check(false, "an unreadable config is flagged, not dropped")
            }
            check((try? MachineStore.remove(id: b.id)) != nil, "remove drops the row")
            check(fm.fileExists(atPath: moved.path), "…and leaves the bundle on disk")
        }

        // Delete: refused while running, then trashes the bundle and drops the row.
        if let held = try? bundleA.acquireRunLock(name: "Alpha") {
            let leaked = try? MachineStore.delete(id: a.id)
            check(leaked == nil, "delete refused while the run lock is held")
            if let t = leaked ?? nil { try? fm.removeItem(at: t) }   // never leave it in the user's Trash
            check(fm.fileExists(atPath: bundleA.url.path), "…bundle untouched")
            held.release()
        }
        // Re-register after a remove (bundles self-describe).
        check((try? MachineStore.remove(id: a.id)) != nil, "remove Alpha")
        equal((try? MachineStore.register(bundleAt: bundleA.url))?.id, a.id, "re-add a removed bundle")

        // Concurrent mutation from many threads: nobody drops anybody's entry.
        let ids = (0..<12).map { String(format: "%08x", 0xabc00000 + $0) }
        concurrentlyAppend(ids)
        manifest = (try? MachineStore.load()) ?? MachineManifest()
        check(ids.allSatisfy { manifest.entry(id: $0) != nil }, "12 concurrent mutations all land")
        _ = try? MachineStore.mutate { $0.machines.removeAll { ids.contains($0.id) } }

        // Corrupt = throw, never empty; quarantine is explicit and preserves the file.
        let good = try? Data(contentsOf: Paths.machineManifest)
        try? Data("not json".utf8).write(to: Paths.machineManifest)
        if case .machineManifestUnreadable? = (throwsError { _ = try MachineStore.load() }) {
            check(true, "corrupt machines.json throws machineManifestUnreadable")
        } else { check(false, "corrupt machines.json throws machineManifestUnreadable") }
        check((try? MachineStore.mutate { _ in }) == nil, "mutations refuse a corrupt manifest")
        equal(String(decoding: (try? Data(contentsOf: Paths.machineManifest)) ?? Data(), as: UTF8.self),
              "not json", "…and leave it as it was")
        if let q = try? MachineStore.quarantineCorruptManifest() {
            check(fm.fileExists(atPath: q.path), "quarantine keeps the bad file")
            equal((try? MachineStore.load())?.machines.count, 0, "list is usable again (empty)")
            equal((try? MachineStore.register(bundleAt: bundleA.url))?.id, a.id,
                  "bundles re-add after quarantine")
        } else { check(false, "quarantine succeeds") }
        if let good { try? good.write(to: Paths.machineManifest) }
        check((try? MachineStore.quarantineCorruptManifest()) == nil, "quarantine refuses a readable file")

        // Delete happy path.
        do {
            let trashed = try MachineStore.delete(id: a.id)
            check(!fm.fileExists(atPath: bundleA.url.path), "delete moves the bundle out")
            check(fm.fileExists(atPath: Paths.machines.path), "…and keeps its folder")
            check((try? MachineStore.load())?.entry(id: a.id) == nil, "…and drops the row")
            if let trashed { try? fm.removeItem(at: trashed) }   // keep the user's Trash clean
        } catch {
            check(false, "delete works: \(error)")
        }
    }
}

/// Off the main actor on purpose: a MainActor-isolated closure run by `concurrentPerform` on
/// worker threads would trap under Swift 6's dynamic isolation checks.
private func concurrentlyAppend(_ ids: [String]) {
    DispatchQueue.concurrentPerform(iterations: ids.count) { i in
        _ = try? MachineStore.mutate {
            $0.machines.append(MachineEntry(id: ids[i], path: "/concurrent/\(i).veloxvm"))
        }
    }
}

@MainActor private func throwsError(_ body: () throws -> Void) -> VeloxError? {
    do { try body(); return nil } catch let e as VeloxError { return e } catch { return nil }
}

// MARK: - MachineCapabilities

@MainActor private func machineCapabilitiesTests() {
    section("MachineCapabilities truth table")
    typealias S = MachineRunState
    func caps(_ s: S, blocker: String? = nil, checkpoints: Int = 1, clone: Bool = true) -> MachineCapabilities {
        MachineCapabilities(state: s, saveRestoreBlocker: blocker, checkpointCount: checkpoints,
                            volumeCanClone: clone)
    }

    // Start: only from off or suspended.
    for s in S.allCases {
        let expect = s == .stopped || s == .suspended
        equal(caps(s).start.isAllowed, expect, "start allowed in \(s)")
    }
    // Shut down: running only.
    for s in S.allCases { equal(caps(s).shutDown.isAllowed, s == .running, "shut down allowed in \(s)") }
    equal(caps(.paused).shutDown.reason, "Resume first.", "paused: resume first")
    // Pause / resume.
    for s in S.allCases {
        equal(caps(s).pause.isAllowed, s == .running, "pause in \(s)")
        equal(caps(s).resume.isAllowed, s == .paused, "resume in \(s)")
    }
    // Force stop: live and not mid-save; always confirmed.
    let forceOK: Set<S> = [.running, .paused, .starting, .stopping, .restoring, .installing]
    for s in S.allCases {
        equal(caps(s).forceStop.isAllowed, forceOK.contains(s), "force stop in \(s)")
        if forceOK.contains(s) { check(caps(s).forceStop.confirm != nil, "force stop confirms in \(s)") }
    }
    equal(caps(.restoring).forceStop.confirm, "Cancels the resume.", "force stop while restoring cancels it")
    equal(MachineCapabilities(state: .restoring, restoringStarts: false).forceStop.reason, "Resuming.",
          "a powered-off revert's file swap has no VM to force stop")
    equal(caps(.installing).forceStop.confirm, MachineCapabilities.installStopConfirm, "force stop while installing cancels it")
    equal(caps(.saving).forceStop.reason, "Saving.", "no force stop mid-save")
    // A busy VM says what it is busy with.
    let busyReasons: [S: String] = [.starting: "Starting.", .stopping: "Shutting down.", .saving: "Saving.",
                                    .restoring: "Resuming.", .installing: "Installing."]
    for (s, reason) in busyReasons { equal(caps(s).start.reason, reason, "start blocked while \(s) names it") }
    equal(caps(.suspended).duplicate.reason, "Resume and shut down first.", "suspended: resume, then shut down")
    // Suspend: running/paused and save/restore supported.
    check(caps(.running).suspend.isAllowed && caps(.paused).suspend.isAllowed, "suspend when running or paused")
    let blocked = caps(.running, blocker: "USB")
    check(!blocked.suspend.isAllowed, "suspend blocked by an unsupported device")
    equal(blocked.suspend.reason, "Not supported with USB.", "…naming the setting")
    let captured = caps(.running, blocker: MachineCapabilities.passthroughBlocker)
    equal(captured.suspend.reason, MachineCapabilities.passthroughRefusal, "a captured USB device: detach first")
    equal(captured.checkpointKind, .diskOnly, "…but a disk checkpoint is still allowed")
    check(!caps(.stopped).suspend.isAllowed && !caps(.saving).suspend.isAllowed, "no suspend when off or saving")
    // Checkpoint kinds.
    equal(caps(.stopped).checkpointKind, .poweredOff, "stopped → powered-off checkpoint")
    equal(caps(.suspended).checkpointKind, .live, "suspended → live checkpoint")
    equal(caps(.running).checkpointKind, .live, "running → live checkpoint")
    equal(caps(.running, blocker: "USB").checkpointKind, .diskOnly, "unsupported mix → disk-only (S3)")
    check(caps(.running, blocker: "USB").checkpoint.isAllowed, "…still allowed")
    for s in [S.starting, .stopping, .saving, .restoring, .installing] {
        check(!caps(s).checkpoint.isAllowed && caps(s).checkpointKind == nil, "no checkpoint while \(s)")
    }
    equal(caps(.stopped, clone: false).checkpoint.reason, MachineSnapshots.cloneUnsupportedReason, "no clonefile → no checkpoint")
    check(caps(.stopped, clone: false).checkpointKind == nil, "…and no kind")
    let uninstalled = MachineCapabilities(state: .stopped, installed: false)
    equal(uninstalled.checkpoint.reason, "Not installed.", "no checkpoint of a VM with nothing installed")
    check(uninstalled.checkpointKind == nil, "…and no kind")
    // Revert.
    equal(caps(.stopped, checkpoints: 0).revert.reason, "No checkpoints.", "revert needs a checkpoint")
    check(!caps(.stopped, clone: false).revert.isAllowed, "revert needs clonefile")
    for s in [S.stopped, .suspended, .running, .paused] {
        let r = caps(s).revert
        check(r.isAllowed && r.confirm != nil, "revert allowed with confirm in \(s)")
    }
    equal(caps(.suspended).revert.confirm, "Discards the suspended state.", "revert names the saved-state loss")
    check(!caps(.saving).revert.isAllowed, "no revert mid-save")
    // Edit hardware: off only; suspended discards the saved state, with a confirm (S2).
    check(caps(.stopped).editHardware == .allowed, "edit hardware when stopped")
    equal(MachineCapabilities(state: .stopped, checkpointCount: 2, liveCheckpointCount: 1).editHardware.confirm,
          "Checkpoints will restart, not resume.", "edit with live checkpoints warns (S2b)")
    equal(caps(.suspended).editHardware.confirm, "Discards the suspended state.", "edit while suspended confirms")
    for s in [S.running, .paused] { equal(caps(s).editHardware.reason, "Shut down first.", "no edits while \(s)") }
    // Duplicate: stopped only (S7).
    for s in S.allCases { equal(caps(s).duplicate.isAllowed, s == .stopped, "duplicate in \(s)") }
    // Delete: off only, confirmed (moves to Trash).
    for s in S.allCases {
        let off = s == .stopped || s == .suspended
        equal(caps(s).delete.isAllowed, off, "delete in \(s)")
        if off { check(caps(s).delete.confirm != nil, "delete confirms in \(s)") }
        equal(caps(s).removeFromList.isAllowed, off, "remove from list in \(s)")
    }
    // Not found: only remove-from-list.
    let nf = MachineCapabilities(state: .stopped, bundleExists: false)
    check(nf.removeFromList.isAllowed, "Not found: removable")
    check(!nf.start.isAllowed && !nf.delete.isAllowed && !nf.editHardware.isAllowed
          && !nf.checkpoint.isAllowed && !nf.duplicate.isAllowed, "Not found: nothing else")
    equal(nf.start.reason, "Not found.", "…with a reason")
    // Locked by another process: hands off entirely.
    let elsewhere = MachineCapabilities(state: .stopped, lockedElsewhere: true, checkpointCount: 1)
    check(!elsewhere.start.isAllowed && !elsewhere.delete.isAllowed && !elsewhere.revert.isAllowed
          && !elsewhere.editHardware.isAllowed && !elsewhere.removeFromList.isAllowed,
          "locked elsewhere: every operation blocked")
    equal(elsewhere.delete.reason, "In use by another app.", "…with a reason")
    check(!elsewhere.manageCheckpoints.isAllowed && !elsewhere.hotPlug.isAllowed,
          "locked elsewhere: no checkpoint edits or hot-plug")
    check(!nf.manageCheckpoints.isAllowed && !nf.hotPlug.isAllowed, "Not found: no checkpoint edits or hot-plug")
    // Checkpoint rename/delete never touch the live disks; hot-plug is Shut Down's gate.
    for s in S.allCases {
        check(caps(s).manageCheckpoints.isAllowed, "checkpoint edits in \(s)")
        equal(caps(s).hotPlug, caps(s).shutDown, "hot-plug follows Shut Down in \(s)")
    }
    // A checkpoint, revert, rename or delete in flight: nothing that touches the bundle starts.
    for s in [S.stopped, .suspended, .running] {
        let b = MachineCapabilities(state: s, checkpointCount: 1, snapshotBusy: "Reverting…")
        for cap in [b.start, b.suspend, b.checkpoint, b.revert, b.manageCheckpoints, b.editHardware,
                    b.rename, b.duplicate, b.move, b.delete] {
            equal(cap.reason, "Reverting…", "snapshot busy blocks in \(s), with its label")
        }
        check(b.editSettings.isAllowed, "snapshot busy keeps view settings in \(s)")
        check(b.checkpointKind == nil, "snapshot busy: no checkpoint kind in \(s)")
    }
    let busyRunning = MachineCapabilities(state: .running, snapshotBusy: "Saving…")
    check(busyRunning.shutDown.isAllowed && busyRunning.forceStop.isAllowed,
          "snapshot busy keeps Shut Down and Force Stop")
    // An offline checkpoint or revert clones under the bundle with the VM at rest: its row
    // can't be removed mid-clone, and there is no VM for Force Stop.
    for s in [S.stopped, .suspended] {
        let b = MachineCapabilities(state: s, checkpointCount: 1, snapshotBusy: "Reverting…")
        equal(b.removeFromList.reason, "Reverting…", "snapshot busy holds Remove from List in \(s)")
        check(!b.forceStop.isAllowed, "snapshot busy: no Force Stop at rest in \(s)")
    }
    // A revert's own boot stays cancellable.
    for s in [S.starting, .restoring] {
        check(MachineCapabilities(state: s, snapshotBusy: "Reverting…").forceStop.isAllowed,
              "snapshot busy keeps Force Stop of a revert's boot (\(s))")
    }
    equal(MachineCapabilities(state: .stopped, installed: false, snapshotBusy: "Saving…").install.reason,
          "Saving…", "snapshot busy blocks install")
    // Settings, rename, move.
    for s in S.allCases {
        check(caps(s).editSettings.isAllowed && caps(s).rename.isAllowed, "settings and rename in \(s)")
        equal(caps(s).move.isAllowed, s == .stopped || s == .suspended, "move in \(s)")
    }
    // A Duplicate or Move in flight blocks everything that touches the bundle, with its name.
    let copying = MachineCapabilities(state: .stopped, checkpointCount: 1, fileJob: "Copying…")
    for cap in [copying.start, copying.checkpoint, copying.revert, copying.editHardware, copying.editSettings,
                copying.manageCheckpoints, copying.rename, copying.duplicate, copying.move, copying.delete, copying.removeFromList] {
        equal(cap.reason, "Copying…", "a file job blocks the bundle")
    }
    let closed = MachineCapabilities(state: .stopped, fileJobsOpen: false)
    check(!closed.duplicate.isAllowed && !closed.move.isAllowed, "no Duplicate or Move while quitting or updating")
    check(closed.start.isAllowed && closed.delete.isAllowed, "…the rest stays")
    // Every blocked capability carries a short reason (§13).
    for s in S.allCases {
        let c = caps(s, checkpoints: 0)
        for cap in [c.start, c.shutDown, c.forceStop, c.pause, c.resume, c.suspend, c.checkpoint,
                    c.revert, c.editHardware, c.editSettings, c.rename, c.duplicate, c.move, c.delete,
                    c.removeFromList] where !cap.isAllowed {
            check((1...40).contains((cap.reason ?? "").count), "blocked in \(s) has a short reason: \(cap.reason ?? "nil")")
        }
    }
    machineListingProblemCapabilityTests()
}

/// A row turned Wrong VM / Unreadable, a bundle gone while running, and a Shut Down in flight.
@MainActor private func machineListingProblemCapabilityTests() {
    typealias S = MachineRunState
    // Wrong VM / Unreadable while off: only Remove from List, like Not found.
    for s in [S.stopped, .suspended] {
        let wrong = MachineCapabilities(state: s, listingProblem: "Wrong VM.", checkpointCount: 1)
        for cap in [wrong.start, wrong.install, wrong.suspend, wrong.checkpoint, wrong.revert,
                    wrong.manageCheckpoints, wrong.editHardware, wrong.editSettings, wrong.rename,
                    wrong.duplicate, wrong.move, wrong.delete, wrong.hotPlug, wrong.forceStop] {
            equal(cap.reason, "Wrong VM.", "listing problem blocks everything in \(s)")
        }
        check(wrong.removeFromList.isAllowed, "listing problem: Remove from List stays in \(s)")
        check(!wrong.needsInstall && wrong.checkpointKind == nil, "listing problem: no install or checkpoint kind")
    }
    // It wins over another app's lock: the lock probe was of another VM's bundle.
    let both = MachineCapabilities(state: .stopped, listingProblem: "Unreadable.", lockedElsewhere: true)
    equal(both.start.reason, "Unreadable.", "listing problem named over In use")
    check(both.removeFromList.isAllowed, "…and still removable")
    // While the VM still runs on the hardware it booted: it can be stopped, nothing else.
    for problem in ["Wrong VM.", nil] {
        let live = MachineCapabilities(state: .running, bundleExists: problem != nil, listingProblem: problem)
        check(live.shutDown.isAllowed && live.forceStop.isAllowed && live.pause.isAllowed,
              "unusable row while running keeps Shut Down, Force Stop, Pause")
        check(!live.start.isAllowed && !live.suspend.isAllowed && !live.checkpoint.isAllowed
              && !live.hotPlug.isAllowed && !live.editSettings.isAllowed,
              "unusable row while running blocks the bundle's writers")
        equal(live.removeFromList.reason, "Shut down first.", "…and the row stays until it stops")
    }
    let pausedGone = MachineCapabilities(state: .paused, bundleExists: false)
    check(pausedGone.resume.isAllowed, "Not found while paused: Resume stays")
    // Shut Down or Restart in flight: no checkpoint (its pause would outlast the deadline).
    for s in [S.running, .paused] {
        let down = MachineCapabilities(state: s, shuttingDown: true)
        equal(down.checkpoint.reason, "Shutting down.", "no checkpoint mid-shutdown (\(s))")
        check(down.checkpointKind == nil, "…and no kind (\(s))")
        check(down.forceStop.isAllowed, "…Force Stop stays (\(s))")
    }
    check(MachineCapabilities(state: .stopped, shuttingDown: true).checkpoint.isAllowed,
          "a pending Restart's stopped VM can still be checkpointed")
}

// MARK: - QuitPlan

@MainActor private func quitPlanTests() {
    section("QuitPlan truth table")
    typealias R = QuitPlan.Reason
    typealias P = QuitPlan.Policy
    let gib: UInt64 = 1 << 30
    let linux = QuitPlan.Machine(id: "aaaaaaaa", guest: .linux, memoryBytes: 2 * gib, canSuspend: true)
    let mac = QuitPlan.Machine(id: "bbbbbbbb", guest: .macOS, memoryBytes: 8 * gib, canSuspend: true)
    let stuck = QuitPlan.Machine(id: "cccccccc", guest: .linux, memoryBytes: 4 * gib, canSuspend: false)

    func actions(_ d: QuitPlan.Decision) -> [String: QuitPlan.Action]? {
        guard case .settle(let s, _) = d else { return nil }
        return Dictionary(uniqueKeysWithValues: s.map { ($0.machineID, $0.action) })
    }

    // Nothing running → terminate, whatever the reason or policy.
    for r in R.allCases { for p in P.allCases {
        equal(QuitPlan.decide(reason: r, policy: p, running: []), .terminate, "no VMs: terminate (\(r), \(p))")
    } }
    // Background only for an ordinary quit under Keep running.
    for r in R.allCases { for p in P.allCases {
        let d = QuitPlan.decide(reason: r, policy: p, running: [linux])
        equal(d == .stayInBackground, r == .ordinary && p == .keepRunning, "background iff ordinary+keep (\(r), \(p))")
    } }
    // A system quit never stays in the background, under any policy.
    for p in P.allCases {
        check(QuitPlan.decide(reason: .system, policy: p, running: [linux, mac]) != .stayInBackground,
              "system quit never stays in background (\(p))")
    }

    let suspendAll = [linux, mac, stuck]
    // Suspend policy: suspend where supported, else shut down (ask after the deadline).
    for r in R.allCases {
        let a = actions(QuitPlan.decide(reason: r, policy: .suspend, running: suspendAll))
        equal(a?[linux.id], .suspend, "suspend policy suspends Linux (\(r))")
        equal(a?[mac.id], .suspend, "suspend policy suspends macOS (\(r))")
        equal(a?[stuck.id], .shutDown(deadline: 30, onTimeout: .askUser),
              "unsupported device mix → shut down (\(r))")
    }
    // Shut down policy: never suspend. macOS always asks before a force stop (S7).
    for r in R.allCases {
        let a = actions(QuitPlan.decide(reason: r, policy: .shutDown, running: [linux, mac]))
        equal(a?[linux.id], .shutDown(deadline: 30, onTimeout: .askUser), "shut down policy: Linux asks on timeout (\(r))")
        equal(a?[mac.id], .shutDown(deadline: 60, onTimeout: .askUser),
              "shut down policy: macOS asks on timeout (\(r))")
    }
    // Keep running + explicit quit → Linux shuts down, macOS suspends (requestStop can't stop it, S7).
    let explicit = actions(QuitPlan.decide(reason: .explicit, policy: .keepRunning, running: [linux, mac]))
    equal(explicit?[linux.id], .shutDown(deadline: 30, onTimeout: .askUser), "explicit quit shuts Linux down")
    equal(explicit?[mac.id], .suspend, "explicit quit: suspendable macOS suspends")
    // S7 / plan change 10: a macOS guest is never force-stopped silently, for any reason/policy.
    let macStuck = QuitPlan.Machine(id: "dddddddd", guest: .macOS, memoryBytes: 8 * gib, canSuspend: false)
    for r in R.allCases { for p in P.allCases {
        guard let a = actions(QuitPlan.decide(reason: r, policy: p, running: [mac, macStuck])) else { continue }
        for (id, action) in a {
            check(action != .shutDown(deadline: 60, onTimeout: .forceStop),
                  "macOS \(id) never silently force-stopped (\(r), \(p))")
        }
        equal(a[macStuck.id], .shutDown(deadline: 60, onTimeout: .askUser),
              "non-suspendable macOS: requestStop then ask (\(r), \(p))")
        equal(a[mac.id], p == .shutDown ? .shutDown(deadline: 60, onTimeout: .askUser) : .suspend,
              "suspendable macOS suspends unless Shut down chosen (\(r), \(p))")
    } }
    // Plan change 10: decide never force-stops silently, for any guest, reason or policy.
    for r in R.allCases { for p in P.allCases {
        guard let a = actions(QuitPlan.decide(reason: r, policy: p, running: [linux, mac, stuck]))
        else { continue }
        for (id, action) in a {
            if case .shutDown(_, let onTimeout) = action {
                equal(onTimeout, .askUser, "\(id) asks before a force stop (\(r), \(p))")
            }
        }
    } }
    for r in [R.system, .update] {
        let a = actions(QuitPlan.decide(reason: r, policy: .keepRunning, running: [linux, stuck]))
        equal(a?[linux.id], .suspend, "\(r) under keep-running suspends")
        equal(a?[stuck.id], .shutDown(deadline: 30, onTimeout: .askUser), "\(r): unsupported → shut down")
    }

    // Watchdog: max over VMs (they settle in parallel), sized by configured RAM.
    if case .settle(_, let watchdog) = QuitPlan.decide(reason: .explicit, policy: .suspend, running: [linux, mac]) {
        // macOS 8 GiB: 10 + 6×8 = 58 s save + 60 s fallback shutdown + 15 s margin.
        equal(watchdog, 133, "watchdog = slowest VM (suspend + fallback) + margin")
    } else { check(false, "suspend decision settles") }
    if case .settle(_, let watchdog) = QuitPlan.decide(reason: .explicit, policy: .shutDown, running: [linux]) {
        equal(watchdog, 45, "watchdog for one Linux shutdown = 30 + 15")
    }
    equal(QuitPlan.estimatedSeconds(.suspend, memoryBytes: 16 * gib), 106, "save estimate: 10 s + 6 s/GiB")

    // Classifier (S8): attribute wins; system codes; flags.
    equal(QuitPlan.classify(reasonAttribute: nil, reasonParameter: nil, willPowerOff: false,
                            explicitQuit: false, updating: false), .ordinary, "⌘Q / Dock → ordinary")
    for code in ["logo", "rlgo", "rrst", "rsdn", "rest", "shut"] {
        equal(QuitPlan.classify(reasonAttribute: code, reasonParameter: nil, willPowerOff: false,
                                explicitQuit: false, updating: false), .system, "attr \(code) → system")
        equal(QuitPlan.classify(reasonAttribute: nil, reasonParameter: code, willPowerOff: false,
                                explicitQuit: false, updating: false), .system, "param \(code) → system")
    }
    equal(QuitPlan.classify(reasonAttribute: "abcd", reasonParameter: "logo", willPowerOff: false,
                            explicitQuit: false, updating: false), .ordinary, "attribute wins over parameter")
    equal(QuitPlan.classify(reasonAttribute: "logo", reasonParameter: "abcd", willPowerOff: false,
                            explicitQuit: false, updating: false), .system, "attribute wins (system)")
    equal(QuitPlan.classify(reasonAttribute: nil, reasonParameter: nil, willPowerOff: true,
                            explicitQuit: true, updating: true), .system, "willPowerOff → system, beats flags")
    equal(QuitPlan.classify(reasonAttribute: nil, reasonParameter: nil, willPowerOff: false,
                            explicitQuit: true, updating: false), .explicit, "menu-bar Quit → explicit")
    equal(QuitPlan.classify(reasonAttribute: nil, reasonParameter: nil, willPowerOff: false,
                            explicitQuit: true, updating: true), .update, "updater → update")

    // Merge: first wins; system only upgrades ordinary.
    for r in R.allCases { equal(QuitPlan.merge(inFlight: nil, incoming: r), r, "nothing in flight → \(r)") }
    equal(QuitPlan.merge(inFlight: .ordinary, incoming: .system), .system, "system upgrades ordinary")
    equal(QuitPlan.merge(inFlight: .system, incoming: .ordinary), .system, "never downgrades system")
    equal(QuitPlan.merge(inFlight: .explicit, incoming: .system), .explicit, "first wins over a later system")
    equal(QuitPlan.merge(inFlight: .update, incoming: .ordinary), .update, "first wins")
    equal(QuitPlan.merge(inFlight: .ordinary, incoming: .explicit), .ordinary, "only system upgrades")

    // Policy decode is tolerant; default is Keep running.
    equal(P.default, .keepRunning, "default policy: keep running")
    let dec = JSONDecoder()
    equal(try? dec.decode([P].self, from: Data(#"["suspend","hibernate"]"#.utf8)), [.suspend, .keepRunning],
          "unknown policy decodes as the default")
    equal(String(decoding: (try? JSONEncoder().encode([P.shutDown])) ?? Data(), as: UTF8.self),
          #"["shutDown"]"#, "policy encodes as its raw value")
}
