import Foundation
import VeloxCore

// New VM creation: the bundle name skips listed ("Not found") rows, the default name skips
// listed names, and the low-free-space rule. Sandboxed VELOX_HOME.

@MainActor func runMachineCreationTests() {
    section("Machine creation (bundle names, default names, free space)")
    let fm = FileManager.default
    let sandbox = fm.temporaryDirectory.appendingPathComponent("velox-machine-create-\(getpid())")
    try? fm.removeItem(at: sandbox)
    try? fm.createDirectory(at: sandbox, withIntermediateDirectories: true)
    setenv("VELOX_HOME", sandbox.path, 1)
    defer { unsetenv("VELOX_HOME"); try? fm.removeItem(at: sandbox) }

    func spec(_ name: String) -> MachineSpec {
        var s = MachineSpec.defaults(for: .linux, name: name, hostCPUs: 8, hostMemory: 16 << 30)
        s.disks = [MachineSpec.DiskSpec(sizeBytes: MachineSpec.minimumDiskBytes(for: .linux))]
        return s
    }

    // availableURL: a listed path counts as taken even when nothing is on disk.
    let dir = sandbox.appendingPathComponent("VMs", isDirectory: true)
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    let free = dir.appendingPathComponent("Box.veloxvm", isDirectory: true)
    equal(MachineBundle.availableURL(fileName: "Box", in: dir,
                                     taken: [Paths.comparablePath(free)]).lastPathComponent,
          "Box 2.veloxvm", "availableURL skips a taken (listed) path")
    equal(MachineBundle.availableURL(fileName: "Box", in: dir).lastPathComponent,
          "Box.veloxvm", "availableURL without taken uses the free name")

    // A "Not found" row on the default path: create must pick the next name, not fail
    // validation ("share one bundle") after building the bundle.
    guard let first = try? MachineStore.create(spec("Box"), in: dir) else {
        check(false, "create first VM"); return
    }
    try? fm.removeItem(at: first.url)          // now a "Not found" row
    do {
        let second = try MachineStore.create(spec("Box"), in: dir)
        equal(second.url.lastPathComponent, "Box 2.veloxvm", "create skips a Not-found row's path")
        equal((try? MachineStore.load().machines.count) ?? 0, 2, "both VMs listed")
    } catch {
        check(false, "create beside a Not-found row failed: \(error.localizedDescription)")
    }
    let leftovers = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
    equal(leftovers, ["Box 2.veloxvm"], "no stray bundle left behind")

    // Default names: unused among listed names, compared like the DNS label.
    equal(MachineStore.unusedName("Linux", among: []), "Linux", "unusedName: free base")
    equal(MachineStore.unusedName("Linux", among: ["Ubuntu"]), "Linux", "unusedName: no clash")
    equal(MachineStore.unusedName("Linux", among: ["linux"]), "Linux 2",
          "unusedName: case-insensitive clash")
    equal(MachineStore.unusedName("Linux", among: ["Linux", "Linux 2", "Linux 4"]), "Linux 3",
          "unusedName: first gap")
    equal(MachineStore.unusedName("Fedora 40", among: ["fedora-40"]), "Fedora 40 2",
          "unusedName: DNS-label clash")
    let long = String(repeating: "a", count: MachineSpec.maxNameLength)
    let longNext = MachineStore.unusedName(long, among: [long])
    check(longNext.count <= MachineSpec.maxNameLength && longNext.hasSuffix(" 2"),
          "unusedName stays within the name limit")
    check(MachineStore.isNameInUse(" LINUX ", among: ["Linux"]), "isNameInUse: normalized + case")
    check(!MachineStore.isNameInUse("Linux 2", among: ["Linux"]), "isNameInUse: distinct name")

    // Install images: checked by their bytes, not their extension.
    runInstallImageTests(in: sandbox)

    // Create refuses an installer that is gone before writing anything.
    var withISO = spec("Gone ISO")
    withISO.installMedia = .init(path: sandbox.appendingPathComponent("gone.iso").path, kind: .iso)
    let before = (try? MachineStore.load().machines.count) ?? -1
    do {
        _ = try MachineStore.create(withISO, in: dir)
        check(false, "create refuses a missing ISO")
    } catch {
        equal(error.localizedDescription, InstallImage.notFound(.iso), "create refuses a missing ISO")
    }
    equal((try? MachineStore.load().machines.count) ?? -2, before, "…and lists nothing")
    check(!fm.fileExists(atPath: dir.appendingPathComponent("Gone ISO.veloxvm").path), "…and builds no bundle")

    // Free space: under disk + 1 GiB is low; overflow is low.
    let gib: Int64 = 1 << 30
    check(MachineStore.isFreeSpaceLow(freeBytes: 64 * gib, diskBytes: 64 << 30), "low: no headroom")
    check(!MachineStore.isFreeSpaceLow(freeBytes: 65 * gib, diskBytes: 64 << 30), "ok: 1 GiB headroom")
    check(MachineStore.isFreeSpaceLow(freeBytes: .max, diskBytes: .max), "low: overflow")
}

/// `InstallImage.problem` against small synthetic images: an ISO 9660 volume whose
/// `/EFI/BOOT` holds the given loaders (or no such folder), a raw GPT disk, a `.dmg`-like file.
@MainActor private func runInstallImageTests(in sandbox: URL) {
    let fm = FileManager.default
    let dir = sandbox.appendingPathComponent("Images", isDirectory: true)
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }

    func record(_ name: String, extent: UInt32, size: UInt32, directory: Bool) -> [UInt8] {
        let id = Array(name.utf8)
        var r = [UInt8](repeating: 0, count: 33 + id.count + (id.count % 2 == 0 ? 1 : 0))
        r[0] = UInt8(r.count)
        for i in 0..<4 { r[2 + i] = UInt8(truncatingIfNeeded: extent >> (8 * UInt32(i))) }
        for i in 0..<4 { r[10 + i] = UInt8(truncatingIfNeeded: size >> (8 * UInt32(i))) }
        r[25] = directory ? 0x02 : 0
        r[32] = UInt8(id.count)
        r.replaceSubrange(33..<(33 + id.count), with: id)
        return r
    }
    /// An ISO: PVD at sector 16, root at 20, `EFI` at 21, `BOOT` at 22 holding `loaders`.
    func iso(_ name: String, loaders: [String]?) -> URL {
        var bytes = [UInt8](repeating: 0, count: 24 * 2048)
        func put(_ b: [UInt8], at offset: Int) { bytes.replaceSubrange(offset..<(offset + b.count), with: b) }
        put([1] + Array("CD001".utf8) + [1], at: 0x8000)
        put([0x00, 0x08], at: 0x8000 + 128)                               // block size 2048 LE
        put(record("\u{0}", extent: 20, size: 2048, directory: true), at: 0x8000 + 156)
        let dot = record("\u{0}", extent: 20, size: 2048, directory: true)
        let dotdot = record("\u{1}", extent: 20, size: 2048, directory: true)
        if let loaders {
            put(dot + dotdot + record("EFI", extent: 21, size: 2048, directory: true), at: 20 * 2048)
            put(dot + dotdot + record("BOOT", extent: 22, size: 2048, directory: true), at: 21 * 2048)
            put(dot + dotdot + loaders.flatMap { record($0, extent: 23, size: 4, directory: false) },
                at: 22 * 2048)
        } else {
            put(dot + dotdot + record("README.TXT;1", extent: 23, size: 4, directory: false), at: 20 * 2048)
        }
        let url = dir.appendingPathComponent(name)
        try? Data(bytes).write(to: url)
        return url
    }

    equal(InstallImage.problem(at: iso("arm.iso", loaders: ["BOOTAA64.EFI;1"]), kind: .iso), nil,
          "an Arm64 ISO is accepted")
    equal(InstallImage.problem(at: iso("both.iso", loaders: ["BOOTX64.EFI;1", "BOOTAA64.EFI;1"]), kind: .iso), nil,
          "a multi-arch ISO with an Arm64 loader is accepted")
    equal(InstallImage.problem(at: iso("lower.iso", loaders: ["bootaa64.efi"]), kind: .iso), nil,
          "loader names match case-insensitively, without a version")
    equal(InstallImage.problem(at: iso("pc.iso", loaders: ["BOOTX64.EFI;1"]), kind: .iso), InstallImage.notArm64,
          "an x86-only EFI ISO is refused")
    equal(InstallImage.problem(at: iso("plain.iso", loaders: nil), kind: .iso), nil,
          "an ISO without EFI/BOOT, named neutrally, is accepted")
    equal(InstallImage.problem(at: iso("ubuntu-24.04-live-server-amd64.iso", loaders: nil), kind: .iso),
          InstallImage.notArm64, "an amd64-named ISO without EFI/BOOT is refused")
    equal(InstallImage.problem(at: iso("debian-arm64-x86_64-tools.iso", loaders: nil), kind: .iso), nil,
          "a name that also says arm64 is not refused by name")

    let dmg = dir.appendingPathComponent("installer.dmg")
    try? Data(repeating: 0x41, count: 64 << 10).write(to: dmg)
    equal(InstallImage.problem(at: dmg, kind: .iso), InstallImage.notISO, "a non-ISO image is refused")
    let fakeImg = dir.appendingPathComponent("notes.img")
    try? Data(repeating: 0, count: 64 << 10).write(to: fakeImg)
    equal(InstallImage.problem(at: fakeImg, kind: .iso), InstallImage.notISO, "a .img that is no disk is refused")
    var gpt = [UInt8](repeating: 0, count: 64 << 10)
    gpt.replaceSubrange(512..<520, with: Array("EFI PART".utf8))
    let raw = dir.appendingPathComponent("fedora-aarch64.img")
    try? Data(gpt).write(to: raw)
    equal(InstallImage.problem(at: raw, kind: .iso), nil, "a raw GPT .img is accepted")
    let short = dir.appendingPathComponent("short.iso")
    try? Data("CD001".utf8).write(to: short)
    equal(InstallImage.problem(at: short, kind: .iso), InstallImage.notISO, "a truncated file is refused")
    equal(InstallImage.problem(at: dir.appendingPathComponent("missing.iso"), kind: .iso),
          InstallImage.notFound(.iso), "a missing ISO says so")
    equal(InstallImage.problem(at: dir, kind: .iso), InstallImage.notFound(.iso), "a folder is not an image")

    let ipsw = dir.appendingPathComponent("Restore.ipsw")
    try? Data([0x50, 0x4B, 0x03, 0x04, 0, 0]).write(to: ipsw)
    equal(InstallImage.problem(at: ipsw, kind: .ipsw), nil, "a zip IPSW is accepted")
    equal(InstallImage.problem(at: dmg, kind: .ipsw), InstallImage.notIPSW, "a non-zip IPSW is refused")
    check((try? InstallImage.requireReadable(ipsw, kind: .ipsw)) != nil, "requireReadable: present file")
    check((try? InstallImage.requireReadable(dir.appendingPathComponent("x.ipsw"), kind: .ipsw)) == nil,
          "requireReadable: missing file throws")
}
