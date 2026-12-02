import Foundation
@preconcurrency import Virtualization
import VeloxCore

// MachineConfigurationBuilder + MacInstaller, without booting anything. Everything runs in a
// sandboxed VELOX_HOME and a temp bundle folder — never the real ~/.velox.
//
// `assemble` (build minus validate) is checked in every binary; `validate()` and
// `validateSaveRestoreSupport()` need the virtualization entitlement, so an unsigned run
// (CI's `swift run`) prints SKIP for them, exactly like the engine test in CoreHelpersTests.
// The full macOS shape needs a real hardware model: it comes from a cached IPSW in the user's
// ~/.velox/cache/ipsw (read-only), or from Apple's catalog when VELOX_SELFTEST_NETWORK=1.

@MainActor func runMachineBuilderTests() {
    let fm = FileManager.default
    let sandbox = fm.temporaryDirectory.appendingPathComponent("velox-builder-\(getpid())")
    try? fm.removeItem(at: sandbox)
    try? fm.createDirectory(at: sandbox, withIntermediateDirectories: true)
    setenv("VELOX_HOME", sandbox.appendingPathComponent("home").path, 1)
    defer { unsetenv("VELOX_HOME"); try? fm.removeItem(at: sandbox) }
    let root = sandbox.resolvingSymlinksInPath()

    linuxBuilderTests(root)
    secureBootTests(root)
    macBuilderTests(root)
    macInstallerTests(root)
    restoreBlockerTests()
    lockProbeTests(root)
}

/// `InstanceLock.isHeld` is a side-effect-free probe, and `Downloader.waitUntilUnlocked` wakes
/// on the holder's release and returns at once when cancelled.
@MainActor private func lockProbeTests(_ root: URL) {
    section("Lock probe + download wait")
    let fm = FileManager.default
    let url = root.appendingPathComponent("probe.lock")
    check(!InstanceLock.isHeld(at: url), "missing lock file: not held")
    check(!fm.fileExists(atPath: url.path), "the probe never creates the file")
    var lock: InstanceLock? = try? InstanceLock(at: url)
    check(lock != nil, "lock taken")
    check(InstanceLock.isHeld(at: url), "held while the lock is held")
    check((try? InstanceLock(at: url)) == nil, "probing left the lock exclusive")
    lock?.release()
    check(!InstanceLock.isHeld(at: url), "free after release")

    let dest = root.appendingPathComponent("restore.ipsw")
    nonisolated(unsafe) var held = Downloader.tryLock(for: dest)
    check(held != nil, "download lock taken")
    let woke = Locked<Bool?>(nil)
    let sem = DispatchSemaphore(value: 0)
    Task.detached { woke.value = (try? await Downloader.waitUntilUnlocked(dest)) != nil; sem.signal() }
    check(sem.wait(timeout: .now() + 0.3) == .timedOut, "waits while the download lock is held")
    held?.release(); held = nil
    check(sem.wait(timeout: .now() + 5) == .success && woke.value == true, "wakes on release")

    let busy = Downloader.tryLock(for: dest)
    let task = Task.detached { try await Downloader.waitUntilUnlocked(dest) }
    let cancelled = Locked<Bool?>(nil)
    Task.detached {
        do { try await task.value; cancelled.value = false } catch { cancelled.value = error is CancellationError }
        sem.signal()
    }
    task.cancel()
    check(sem.wait(timeout: .now() + 5) == .success && cancelled.value == true, "cancel returns at once")
    busy?.release()
    lock = nil

    // holdInUse: reference-counted in-process, so two installs of one build both stay
    // protected until the last ends; eviction's tryLock fails while any holder remains.
    let first = Downloader.holdInUse(dest)
    let second = Downloader.holdInUse(dest)
    check(first != nil && second != nil, "in-use: two holders in one process share the lock")
    equal(Downloader.inUseCount(dest), 2, "in-use: counted")
    check(Downloader.tryLock(for: dest) == nil, "in-use: eviction can't lock while held")
    first?.release()
    first?.release()
    equal(Downloader.inUseCount(dest), 1, "in-use: release is idempotent")
    check(Downloader.tryLock(for: dest) == nil, "in-use: still protected by the second holder")
    second?.release()
    equal(Downloader.inUseCount(dest), 0, "in-use: last release drops the entry")
    let evict = Downloader.tryLock(for: dest)
    check(evict != nil, "in-use: lock free after the last holder")
    check(Downloader.holdInUse(dest) == nil, "in-use: nil while held outside the table")
    evict?.release()
    do {
        let scoped = Downloader.holdInUse(dest)
        check(scoped != nil, "in-use: taken again")
    }
    equal(Downloader.inUseCount(dest), 0, "in-use: a dropped hold releases on deinit")

    var spec = builderSpec(.linux)
    spec.disks = [.init(sizeBytes: 8 << 30), .init(sizeBytes: 2 << 30)]
    equal(spec.totalDiskBytes, 10 << 30, "totalDiskBytes sums the disks")
}

/// A restore must not silently drop a host-dependent device (SUMMARY 11): the share or
/// Rosetta being gone refuses the restore and keeps the saved state.
@MainActor private func restoreBlockerTests() {
    section("MachineConfigurationBuilder — restore blocker")
    var spec = builderSpec(.linux)
    spec.rosetta = true
    spec.shares = [.init(path: "/Volumes/Gone/src")]
    equal(MachineConfigurationBuilder.restoreBlocker(spec, folderExists: { _ in false },
                                                     rosettaAvailable: { true }),
          "Shared folder missing. Can't resume.", "missing share folder blocks restore")
    equal(MachineConfigurationBuilder.restoreBlocker(spec, folderExists: { _ in true },
                                                     rosettaAvailable: { false }),
          "Rosetta unavailable. Can't resume.", "Rosetta gone blocks restore")
    equal(MachineConfigurationBuilder.restoreBlocker(spec, folderExists: { _ in true },
                                                     rosettaAvailable: { true }),
          nil, "everything present ⇒ restorable")
    spec.shares = []
    spec.rosetta = false
    equal(MachineConfigurationBuilder.restoreBlocker(spec, folderExists: { _ in false },
                                                     rosettaAvailable: { false }),
          nil, "no shares, no Rosetta ⇒ nothing host-dependent")
}

// MARK: - Helpers

private func builderSpec(_ guest: MachineSpec.Guest, name: String = "Builder VM") -> MachineSpec {
    var spec = MachineSpec.defaults(for: guest, name: name, hostCPUs: 8, hostMemory: 16 << 30)
    spec.disks = [MachineSpec.DiskSpec(sizeBytes: MachineSpec.minimumDiskBytes(for: guest))]
    return spec
}

@MainActor private func message(_ body: () throws -> Void) -> String? {
    do { try body(); return nil } catch { return error.localizedDescription }
}

private func isUnsigned(_ error: Error) -> Bool {
    "\(error)".contains("com.apple.security.virtualization")
}

private func diskAttachments(_ config: VZVirtualMachineConfiguration)
    -> [VZDiskImageStorageDeviceAttachment] {
    config.storageDevices.compactMap { $0.attachment as? VZDiskImageStorageDeviceAttachment }
}

/// Every writable disk is the §7 shape, wherever it is attached (block devices and USB).
@MainActor private func checkDurable(_ config: VZVirtualMachineConfiguration, _ what: String) {
    var attachments = diskAttachments(config)
    for c in config.usbControllers {
        for d in c.usbDevices {
            if let ms = d as? VZUSBMassStorageDeviceConfiguration,
               let a = ms.attachment as? VZDiskImageStorageDeviceAttachment { attachments.append(a) }
        }
    }
    let writable = attachments.filter { !$0.isReadOnly }
    check(!writable.isEmpty, "\(what): has writable disks")
    check(writable.allSatisfy { $0.cachingMode == .cached && $0.synchronizationMode == .fsync },
          "\(what): every writable disk .cached + .fsync — NEVER .none (§7)")
    for ro in attachments where ro.isReadOnly {
        check(ro.cachingMode == .cached, "\(what): read-only media page-cached")
    }
}

/// validate() + validateSaveRestoreSupport() on the built config, or SKIP when unsigned.
@MainActor private func checkValidates(_ spec: MachineSpec, _ bundle: MachineBundle, _ what: String) {
    do {
        _ = try MachineConfigurationBuilder.build(spec: spec, bundle: bundle, purpose: .boot)
        check(true, "\(what): boot configuration validates (signed binary)")
        _ = try MachineConfigurationBuilder.build(spec: spec, bundle: bundle, purpose: .restore)
        check(true, "\(what): restore configuration validates")
        let support = try MachineConfigurationBuilder.saveRestoreSupport(spec: spec, bundle: bundle)
        equal(support, .supported, "\(what): validateSaveRestoreSupport passes (S2: 27.2 accepts every device)")
        check(support.blocker == nil, "\(what): no blocker for MachineCapabilities")
    } catch where isUnsigned(error) {
        print("  SKIP \(what) validate(): binary unsigned, no virtualization entitlement")
    } catch {
        check(false, "\(what): validates: \(error)")
    }
}

// MARK: - Linux

@MainActor private func linuxBuilderTests(_ root: URL) {
    section("MachineConfigurationBuilder (Linux)")
    let fm = FileManager.default
    let iso = root.appendingPathComponent("installer.iso")
    try? Storage.createBlankDisk(at: iso, bytes: 1 << 20)
    let share = root.appendingPathComponent("Projects", isDirectory: true)
    try? fm.createDirectory(at: share, withIntermediateDirectories: true)

    var spec = builderSpec(.linux, name: "Fedora")
    spec.disks.append(MachineSpec.DiskSpec(sizeBytes: 2 << 30, bus: .nvme))
    spec.installMedia = .init(path: iso.path, kind: .iso, attached: true)
    spec.shares = [.init(path: share.path, readOnly: true)]
    spec.audioInput = true
    spec.clipboard = true
    let bundle: MachineBundle
    do { bundle = try MachineBundle.create(in: root.appendingPathComponent("vms"), spec: spec) }
    catch { check(false, "Linux bundle created: \(error)"); return }

    // Before prepareForBoot there is no NVRAM: the builder never creates one.
    equal(message { _ = try MachineConfigurationBuilder.assemble(spec: spec, bundle: bundle, purpose: .boot) },
          MachineConfigurationBuilder.firmwareMissingMessage, "no NVRAM ⇒ build fails, never creates it")
    do { try MachineConfigurationBuilder.prepareForBoot(spec: spec, bundle: bundle) }
    catch { check(false, "prepareForBoot creates the NVRAM: \(error)"); return }
    check(fm.fileExists(atPath: bundle.nvramURL.path), "prepareForBoot wrote Bundle/NVRAM")
    equal(BuilderProbes.secureBootEnabled(in: bundle), false, "Secure Boot off by default (S10)")

    let config: VZVirtualMachineConfiguration
    do { config = try MachineConfigurationBuilder.assemble(spec: spec, bundle: bundle, purpose: .boot) }
    catch { check(false, "Linux configuration assembles: \(error)"); return }

    equal(config.label, "Fedora", "label = VM name (S4: Activity Monitor shows it)")
    equal(config.cpuCount, spec.cpuCount, "vCPUs from the spec")
    equal(config.memorySize, spec.memoryBytes, "RAM from the spec")
    let platform = config.platform as? VZGenericPlatformConfiguration
    check(platform != nil, "generic platform")
    equal(platform?.machineIdentifier.dataRepresentation, spec.identity.machineIdentifier,
          "persisted machine identifier — never minted at build (S2)")
    let efi = config.bootLoader as? VZEFIBootLoader
    equal(efi?.variableStore?.url.standardizedFileURL, bundle.nvramURL.standardizedFileURL,
          "EFI boot with the bundle's NVRAM")

    // Disks: two, in spec order, on their buses, never the ISO.
    equal(config.storageDevices.count, 2, "storageDevices = the spec's disks only")
    check(config.storageDevices.first is VZVirtioBlockDeviceConfiguration, "disk 1 virtio-blk")
    check(config.storageDevices.last is VZNVMExpressControllerDeviceConfiguration, "disk 2 NVMe")
    equal((config.storageDevices.first as? VZVirtioBlockDeviceConfiguration)?.blockDeviceIdentifier,
          spec.disks[0].id, "virtio disk carries its id as block-device identifier")
    equal(diskAttachments(config).map { $0.url.standardizedFileURL },
          spec.disks.map { bundle.diskURL($0).standardizedFileURL }, "disks are Bundle/Disks/<id>.img")
    check(!diskAttachments(config).contains { $0.url.standardizedFileURL == iso.standardizedFileURL },
          "ISO is NOT in storageDevices (S10: it could never be ejected)")
    checkDurable(config, "Linux boot")

    // The ISO rides the XHCI controller (S10), read-only.
    equal(config.usbControllers.count, 1, "one XHCI controller")
    let usb = config.usbControllers.first?.usbDevices ?? []
    equal(usb.count, 1, "boot: the ISO as USB mass storage")
    let isoAtt = (usb.first as? VZUSBMassStorageDeviceConfiguration)?.attachment
        as? VZDiskImageStorageDeviceAttachment
    equal(isoAtt?.url.standardizedFileURL, iso.standardizedFileURL, "…on the XHCI controller")
    check(isoAtt?.isReadOnly == true && isoAtt?.synchronizationMode == VZDiskImageSynchronizationMode.none,
          "ISO read-only, no sync")

    equal(config.pointingDevices.count, 1, "exactly one pointing device (S2)")
    check(config.pointingDevices.first is VZUSBScreenCoordinatePointingDeviceConfiguration, "USB pointer")
    check(config.keyboards.first is VZUSBKeyboardConfiguration, "USB keyboard")
    check(config.graphicsDevices.first is VZVirtioGraphicsDeviceConfiguration, "virtio-gpu")
    let nic = config.networkDevices.first
    check(nic?.attachment is VZNATNetworkDeviceAttachment, "NAT NIC")
    equal(nic?.macAddress.string, spec.network.macAddress, "persisted MAC")
    let streams = (config.audioDevices.first as? VZVirtioSoundDeviceConfiguration)?.streams ?? []
    equal(streams.count, 2, "sound: output + microphone")
    let fs = config.directorySharingDevices.compactMap { $0 as? VZVirtioFileSystemDeviceConfiguration }
    let shareDev = fs.first { $0.tag == MachineConfigurationBuilder.linuxShareTag }
    let dirs = (shareDev?.share as? VZMultipleDirectoryShare)?.directories ?? [:]
    equal(dirs.keys.sorted(), ["Projects"], "shares on one VirtioFS device, keyed by folder name")
    check(dirs["Projects"]?.isReadOnly == true, "read-only share stays read-only")
    equal(config.serialPorts.count, 1, "virtio console → console.log")
    let port = (config.consoleDevices.first as? VZVirtioConsoleDeviceConfiguration)?.ports[0]
    equal(port?.name, VZSpiceAgentPortAttachment.spiceAgentPortName, "SPICE clipboard port")
    check((port?.attachment as? VZSpiceAgentPortAttachment)?.sharesClipboard == true, "clipboard shared")

    // Restore: no USB mass storage at all (S2 2e), controller kept for the re-attach.
    if let restore = try? MachineConfigurationBuilder.assemble(spec: spec, bundle: bundle, purpose: .restore) {
        equal(restore.usbControllers.count, 1, "restore: XHCI controller kept")
        equal(restore.usbControllers.first?.usbDevices.count, 0, "restore: USB media left out (S2)")
        equal(restore.storageDevices.count, 2, "restore: same disks")
        checkDurable(restore, "Linux restore")
    } else { check(false, "restore configuration assembles") }

    // Determinism (plan change 11): two builds from one spec are the same hardware.
    let a = try? MachineConfigurationBuilder.assemble(spec: spec, bundle: bundle, purpose: .boot)
    let b = try? MachineConfigurationBuilder.assemble(spec: spec, bundle: bundle, purpose: .boot)
    if let a, let b {
        let sa = BuilderProbes.hardwareSummary(a)
        check(sa == BuilderProbes.hardwareSummary(b), "two builds, identical hardware")
        check(sa.contains { $0.contains(spec.network.macAddress) }, "summary names the MAC")
    } else { check(false, "builds twice") }
    let reloaded = try? bundle.loadSpec()
    if let reloaded, let c = try? MachineConfigurationBuilder.assemble(spec: reloaded, bundle: bundle, purpose: .boot),
       let a {
        check(BuilderProbes.hardwareSummary(c) == BuilderProbes.hardwareSummary(a),
              "spec reloaded from config.json builds the same hardware")
    } else { check(false, "reloaded spec builds") }

    // Trackpad variant: still one pointer.
    var pad = spec
    pad.pointer = .trackpad
    let padConfig = try? MachineConfigurationBuilder.assemble(spec: pad, bundle: bundle, purpose: .boot)
    equal(padConfig?.pointingDevices.count, 1, "trackpad: still one pointing device")
    check(padConfig?.pointingDevices.first is VZMacTrackpadConfiguration, "trackpad on Linux (27)")

    // Failures: loud, short, never a silent fallback.
    var noID = spec
    noID.identity.machineIdentifier = nil
    equal(message { _ = try MachineConfigurationBuilder.assemble(spec: noID, bundle: bundle, purpose: .boot) },
          MachineConfigurationBuilder.damagedMessage, "no identifier ⇒ fails (the builder never mints)")
    var noMAC = spec
    noMAC.network.macAddress = ""
    equal(message { _ = try MachineConfigurationBuilder.assemble(spec: noMAC, bundle: bundle, purpose: .boot) },
          "Invalid MAC address.", "no MAC ⇒ fails (the builder never mints)")
    var vmnet = spec
    vmnet.network.mode = .vmnet
    vmnet.network.networkID = "abcd1234"
    equal(message { _ = try MachineConfigurationBuilder.assemble(spec: vmnet, bundle: bundle, purpose: .boot) },
          "Network not available.", "vmnet without an injected attachment fails")
    // Bridged goes through BridgedNetworking.attachment (§10): its gate and its messages.
    var bridged = spec
    bridged.network.mode = .bridged
    bridged.network.bridgeInterface = "en-velox-none"
    let bridgedMsg = message { _ = try MachineConfigurationBuilder.assemble(spec: bridged, bundle: bundle, purpose: .boot) }
    equal(bridgedMsg, Entitlements.has(.vmNetworking) ? "en-velox-none not available." : Entitlements.unsignedReason,
          "bridged: BridgedNetworking's gate + message, not a second lookup")
    // The installer always gets NAT (same MAC): a vmnet or unplugged-bridge VM stays installable.
    for (what, s) in [("vmnet", vmnet), ("bridged", bridged)] {
        do {
            let config = try MachineConfigurationBuilder.assemble(spec: s, bundle: bundle, purpose: .install)
            let nic = config.networkDevices.first
            check(nic?.attachment is VZNATNetworkDeviceAttachment, "install config: \(what) spec ⇒ NAT NIC")
            equal(nic?.macAddress.string, s.network.macAddress, "…with the spec's MAC")
        } catch {
            check(false, "install config assembles for a \(what) spec: \(error)")
        }
    }
    equal(vmnet.network.mode, .vmnet, "…and the spec's network is unchanged")
    var goneISO = spec
    goneISO.installMedia = .init(path: root.appendingPathComponent("gone.iso").path, kind: .iso)
    equal(message { _ = try MachineConfigurationBuilder.assemble(spec: goneISO, bundle: bundle, purpose: .boot) },
          "Install media not found.", "never-booted VM with a missing ISO fails")
    goneISO.firstBootedAt = Date()
    let booted = try? MachineConfigurationBuilder.assemble(spec: goneISO, bundle: bundle, purpose: .boot)
    equal(booted?.usbControllers.first?.usbDevices.count, 0, "booted VM: a deleted ISO is skipped")
    var detached = spec
    detached.installMedia?.attached = false
    equal((try? MachineConfigurationBuilder.assemble(spec: detached, bundle: bundle, purpose: .boot))?
            .usbControllers.first?.usbDevices.count, 0, "ejected ISO isn't attached at boot")
    var extraDisk = spec
    extraDisk.disks.append(MachineSpec.DiskSpec(sizeBytes: 2 << 30))
    let missing = bundle.diskURL(extraDisk.disks[2])
    do {
        _ = try MachineConfigurationBuilder.assemble(spec: extraDisk, bundle: bundle, purpose: .boot)
        check(false, "missing disk must fail")
    } catch VeloxError.machineDiskMissing(let url) {
        equal(url.standardizedFileURL, missing.standardizedFileURL, "missing disk ⇒ .machineDiskMissing")
    } catch { check(false, "missing disk: wrong error \(error)") }
    check(!fm.fileExists(atPath: missing.path), "…and the builder created no disk")

    // Labels and share names.
    var long = spec
    long.name = String(repeating: "x", count: 64)
    equal(MachineConfigurationBuilder.label(for: long).count, 64, "label ≤ 64 chars")
    equal(MachineConfigurationBuilder.shareName(for: share, taken: ["Projects"]), "Projects 2",
          "share name clash ⇒ suffixed")

    // Save/restore blocker candidates name the settings, microphone first.
    let names = MachineConfigurationBuilder.blockerCandidates(spec).map(\.0)
    equal(names.first, "microphone", "blocker search tries the microphone first")
    check(names.contains("NVMe") && names.contains("clipboard") && names.contains("shared folders"),
          "every optional setting is a blocker candidate")
    for (setting, variant) in MachineConfigurationBuilder.blockerCandidates(spec) {
        check(variant != spec, "candidate '\(setting)' changes the spec")
    }

    checkValidates(spec, bundle, "Linux")
}

// MARK: - Secure Boot

@MainActor private func secureBootTests(_ root: URL) {
    section("MachineConfigurationBuilder (Secure Boot)")
    var spec = builderSpec(.linux, name: "Secure")
    spec.secureBoot = true
    guard let bundle = try? MachineBundle.create(in: root.appendingPathComponent("vms"), spec: spec) else {
        check(false, "Secure Boot bundle created"); return
    }
    do { try MachineConfigurationBuilder.prepareForBoot(spec: spec, bundle: bundle) }
    catch { check(false, "Secure Boot enrolls: \(error)"); return }
    equal(BuilderProbes.secureBootEnabled(in: bundle), true,
          "Secure Boot applied to the store before build (S10)")
    let names = BuilderProbes.enrolledCertificateNames(in: bundle)
    check(names.contains { $0.contains("Microsoft") && $0.contains("2011") }
          && names.contains { $0.contains("Microsoft") && $0.contains("2023") },
          "default db: Microsoft UEFI CA 2011 + 2023 (\(names))")
    let before = try? Data(contentsOf: bundle.nvramURL)
    try? MachineConfigurationBuilder.prepareForBoot(spec: spec, bundle: bundle)
    equal(try? Data(contentsOf: bundle.nvramURL), before, "already enabled ⇒ NVRAM untouched")
    spec.secureBoot = false
    try? MachineConfigurationBuilder.prepareForBoot(spec: spec, bundle: bundle)
    equal(BuilderProbes.secureBootEnabled(in: bundle), false, "toggled off")
    check(!BuilderProbes.enrolledCertificateNames(in: bundle).isEmpty,
          "off keeps the keys (cheap on → off → on)")
    // macOS guests have no NVRAM to prepare.
    let mac = builderSpec(.macOS)
    check((try? MachineConfigurationBuilder.prepareForBoot(spec: mac, bundle: bundle)) != nil,
          "prepareForBoot is a no-op for macOS")
}

// MARK: - macOS

/// A real hardware model: a cached IPSW (read-only), else Apple's catalog on opt-in.
private func hardwareModelSource() async -> MacInstaller.RestoreImage? {
    let cache = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".velox/cache/ipsw")
    let ipsws = ((try? FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)) ?? [])
        .filter { $0.pathExtension == "ipsw" }
    for ipsw in ipsws {
        if let image = try? await MacInstaller.load(ipsw: ipsw), image.isSupported { return image }
    }
    if ProcessInfo.processInfo.environment["VELOX_SELFTEST_NETWORK"] == "1" {
        return try? await MacInstaller.fetchLatestSupported()
    }
    return nil
}

private func blockingHardwareModel() -> MacInstaller.RestoreImage? {
    let result = Locked<MacInstaller.RestoreImage?>(nil)
    let sem = DispatchSemaphore(value: 0)
    Task.detached { result.value = await hardwareModelSource(); sem.signal() }
    sem.wait()
    return result.value
}

@MainActor private func macBuilderTests(_ root: URL) {
    section("MachineConfigurationBuilder (macOS)")
    let spec = builderSpec(.macOS, name: "Sequoia")
    guard let bundle = try? MachineBundle.create(in: root.appendingPathComponent("vms"), spec: spec) else {
        check(false, "macOS bundle created"); return
    }
    equal(message { _ = try MachineConfigurationBuilder.assemble(spec: spec, bundle: bundle, purpose: .boot) },
          "macOS not installed.", "no hardware model ⇒ not installed")

    guard let image = blockingHardwareModel() else {
        print("  SKIP macOS shape: no cached IPSW (set VELOX_SELFTEST_NETWORK=1 to use Apple's catalog)")
        return
    }
    guard let runLock = try? bundle.acquireRunLock(name: spec.name) else {
        check(false, "macOS bundle run lock"); return
    }
    defer { runLock.release() }
    // A writer that takes no run lock lands after the caller read the spec: prepare must
    // re-read under config.lock and keep it (§14), not write back a stale copy.
    _ = try? bundle.updateSpec { $0.notes = "edited meanwhile"; $0.timeMachineExcluded = true }
    var prepared: MachineSpec
    do { prepared = try MacInstaller.prepare(bundle: bundle, image: image, holding: runLock) }
    catch { check(false, "MacInstaller.prepare: \(error)"); return }
    equal(prepared.notes, "edited meanwhile", "prepare keeps a concurrent notes edit")
    check(prepared.timeMachineExcluded, "…and a concurrent Time Machine toggle")
    equal(prepared.identity.hardwareModel, image.hardwareModel, "prepare records the hardware model")
    equal(prepared.identity.machineIdentifier, spec.identity.machineIdentifier, "…keeps the minted identifier")
    check(FileManager.default.fileExists(atPath: bundle.auxiliaryStorageURL.path), "…creates AuxiliaryStorage")
    equal(try? bundle.loadSpec(), prepared, "…and saves the spec durably")

    prepared.shares = [.init(path: root.path)]
    let config: VZVirtualMachineConfiguration
    do { config = try MachineConfigurationBuilder.assemble(spec: prepared, bundle: bundle, purpose: .boot) }
    catch { check(false, "macOS configuration assembles: \(error)"); return }
    let platform = config.platform as? VZMacPlatformConfiguration
    equal(platform?.hardwareModel.dataRepresentation, image.hardwareModel, "Mac platform: stored model")
    equal(platform?.machineIdentifier.dataRepresentation, spec.identity.machineIdentifier, "stored identifier")
    equal(platform?.auxiliaryStorage?.url.standardizedFileURL, bundle.auxiliaryStorageURL.standardizedFileURL,
          "bundle's auxiliary storage")
    check(config.bootLoader is VZMacOSBootLoader, "macOS boot loader")
    let display = (config.graphicsDevices.first as? VZMacGraphicsDeviceConfiguration)?.displays.first
    equal(display.map { [$0.widthInPixels, $0.heightInPixels, $0.pixelsPerInch] },
          [prepared.display.widthPixels, prepared.display.heightPixels, prepared.display.pixelsPerInch],
          "Metal display at the stored size + PPI (never NSScreen at build)")
    // HDR is a pure function of the spec: off unless asked (VZ's own default is on).
    equal(display?.hdrEnabled, MachineHDR.hostSupportsHDR ? prepared.display.hdr : nil,
          "display HDR == spec.display.hdr")
    check(config.keyboards.first is VZMacKeyboardConfiguration, "Mac keyboard")
    equal(config.pointingDevices.count, 1, "one pointer")
    check(config.pointingDevices.first is VZMacTrackpadConfiguration, "Mac trackpad")
    equal(config.usbControllers.first?.usbDevices.count, 0, "XHCI present, empty (IPSW never attached)")
    equal(config.serialPorts.count, 0, "no console for macOS")
    let tags = config.directorySharingDevices.compactMap { ($0 as? VZVirtioFileSystemDeviceConfiguration)?.tag }
    equal(tags, [VZVirtioFileSystemDeviceConfiguration.macOSGuestAutomountTag], "shares automount in macOS")
    checkDurable(config, "macOS boot")
    if let again = try? MachineConfigurationBuilder.assemble(spec: prepared, bundle: bundle, purpose: .restore) {
        check(BuilderProbes.hardwareSummary(again) == BuilderProbes.hardwareSummary(config),
              "macOS: restore config = boot config (no USB media either way)")
    }

    // The guards read the spec on disk, not a caller's copy.
    _ = try? bundle.updateSpec { $0.firstBootedAt = Date() }
    equal(message { _ = try MacInstaller.prepare(bundle: bundle, image: image, holding: runLock) },
          "Already installed.", "prepare refuses a booted VM (identity is final, re-read)")
    _ = try? bundle.updateSpec { $0.firstBootedAt = nil }
    if image.minimumCPUCount > 1 {
        _ = try? bundle.updateSpec { $0.cpuCount = image.minimumCPUCount - 1 }
        equal(message { _ = try MacInstaller.prepare(bundle: bundle, image: image, holding: runLock) },
              "Needs at least \(image.minimumCPUCount) CPUs.", "prepare enforces the image's CPU minimum")
        let unchanged = try? bundle.loadSpec()
        equal(unchanged?.cpuCount, image.minimumCPUCount - 1, "…and a refused prepare writes nothing else")
        _ = try? bundle.updateSpec { $0.cpuCount = prepared.cpuCount }
    }

    checkValidates(prepared, bundle, "macOS")
}

// MARK: - MacInstaller (no VM)

@MainActor private func macInstallerTests(_ root: URL) {
    section("MacInstaller")
    let linux = builderSpec(.linux)
    let mac = builderSpec(.macOS)
    let vms = root.appendingPathComponent("installer-vms")
    guard let linuxBundle = try? MachineBundle.create(in: vms, spec: linux),
          let macBundle = try? MachineBundle.create(in: vms, spec: mac),
          let linuxLock = try? linuxBundle.acquireRunLock(name: linux.name),
          let macLock = try? macBundle.acquireRunLock(name: mac.name) else {
        check(false, "installer bundles created"); return
    }
    defer { linuxLock.release(); macLock.release() }
    let unsupported = MacInstaller.RestoreImage(
        url: URL(string: "https://example.invalid/r.ipsw")!, buildVersion: "26B131",
        majorVersion: 27, minorVersion: 2, patchVersion: 1, hardwareModel: nil,
        minimumCPUCount: 2, minimumMemoryBytes: 4 << 30)
    equal(unsupported.displayName, "macOS 27.2.1 (26B131)", "display name")
    check(!unsupported.isSupported, "no hardware model ⇒ unsupported")
    equal(message { _ = try MacInstaller.prepare(bundle: linuxBundle, image: unsupported, holding: linuxLock) },
          "Not a macOS VM.", "prepare refuses a Linux spec")
    let before = try? macBundle.loadSpec()
    equal(message { _ = try MacInstaller.prepare(bundle: macBundle, image: unsupported, holding: macLock) },
          "Needs a newer macOS on this Mac.", "guest newer than host ⇒ short error")
    equal(try? macBundle.loadSpec(), before, "a refused prepare leaves config.json as it was")

    // checkRequirements: the pure pre-download guard (prepare re-runs it on the disk spec).
    equal(message { try MacInstaller.checkRequirements(spec: linux, image: unsupported) },
          "Not a macOS VM.", "requirements: Linux spec refused")
    equal(message { try MacInstaller.checkRequirements(spec: mac, image: unsupported) },
          "Needs a newer macOS on this Mac.", "requirements: unsupported image refused")
    if let real = blockingHardwareModel() {
        func image(cpus: Int, memory: UInt64) -> MacInstaller.RestoreImage {
            .init(url: real.url, buildVersion: real.buildVersion, majorVersion: real.majorVersion,
                  minorVersion: real.minorVersion, patchVersion: real.patchVersion,
                  hardwareModel: real.hardwareModel, minimumCPUCount: cpus, minimumMemoryBytes: memory)
        }
        equal(message { try MacInstaller.checkRequirements(spec: mac, image: image(cpus: mac.cpuCount,
                                                                                    memory: mac.memoryBytes)) },
              nil, "requirements: exactly the minimum passes")
        equal(message { try MacInstaller.checkRequirements(spec: mac, image: image(cpus: mac.cpuCount + 1,
                                                                                    memory: 0)) },
              "Needs at least \(mac.cpuCount + 1) CPUs.", "requirements: CPU minimum")
        equal(message { try MacInstaller.checkRequirements(spec: mac, image: image(cpus: 1,
                                                                                    memory: mac.memoryBytes + (1 << 30))) },
              "Needs at least \((mac.memoryBytes + (1 << 30) + (1 << 30) - 1) >> 30) GB memory.",
              "requirements: memory minimum")
    } else {
        print("  SKIP requirements CPU/RAM: no cached IPSW (set VELOX_SELFTEST_NETWORK=1)")
    }

    equal(MacInstaller.cacheURL(for: unsupported).lastPathComponent, "26B131.ipsw", "cache: <build>.ipsw")
    check(MacInstaller.cacheURL(for: unsupported).path.hasPrefix(Paths.ipswCache.path), "…under ~/.velox/cache/ipsw")
    equal(MacInstaller.cacheName("../../etc/passwd"), "restore", "catalog build names can't escape the cache")
    equal(MacInstaller.cacheName("26B131"), "26B131", "plain build kept")

    // Provisioning: VZ's own validation, short messages, nothing stored.
    // VZ validates the password against the HOST's account password policy, so a managed Mac
    // (e.g. 16+ chars, 3 of 4 character types) rejected the old "s3cret". Use one that meets
    // any reasonable policy so this passes on every machine, not just CI.
    let good = MacInstaller.Provisioning(fullName: "Velox Test", username: "velox", password: "Velox-Test-12345678")
    equal(good.validationMessage(), nil, "valid account")
    equal(MacInstaller.Provisioning(fullName: "", username: "velox", password: "s3cret").validationMessage(),
          "Enter a full name.", "40001 empty full name")
    equal(MacInstaller.Provisioning(fullName: "V", username: "root", password: "s3cret").validationMessage(),
          "Invalid account name.", "40002 reserved user name")
    equal(MacInstaller.Provisioning(fullName: "V", username: "velox", password: "ab").validationMessage(),
          "Password needs 4+ characters.", "40003 short password")
    do { check(try MacInstaller.startOptions() == nil, "no recovery, no account ⇒ ordinary boot") }
    catch { check(false, "plain start options: \(error)") }
    let options = try? MacInstaller.startOptions(recovery: true, provisioning: good)
    check(options?.startUpFromMacOSRecovery == true, "Recovery start option")
    equal(options?.guestProvisioningOptions?.username, "velox", "provisioning passed through")
    equal(message { _ = try MacInstaller.startOptions(
        provisioning: .init(fullName: "V", username: "", password: "s3cret")) },
          "Invalid account name.", "bad provisioning fails before boot (S7)")

    equal(MacInstaller.message(for: NSError(domain: VZErrorDomain, code: 6)),
          "Two macOS VMs already running.", "VZ code 6 from start() ⇒ the 2-VM limit (S7)")
    equal(MacInstaller.message(for: NSError(domain: VZErrorDomain, code: 9)), MacInstaller.canceledMessage, "cancel")
}
