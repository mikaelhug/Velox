import Foundation
@preconcurrency import Virtualization

/// `MachineSpec` + `MachineBundle` → `VZVirtualMachineConfiguration` for a user VM.
///
/// **A pure function of the spec and the bundle** (S2, plan change 11). Every save/restore
/// mismatch — a fresh machine identifier, a different MAC, one more device, a different RAM
/// size, a display size re-read from the current screen — fails the same way,
/// `VZErrorDomain 12`, ~2 s *into* a restore and with no hint of which field differed. So the
/// builder never mints an identifier or a MAC, never reads `NSScreen`, never creates a disk,
/// and never writes the NVRAM: a spec missing any of those fails here, loudly. The side effects
/// a first boot needs live in `prepareForBoot` (Linux NVRAM + Secure Boot) and in
/// `MacInstaller.prepare` (macOS auxiliary storage + hardware model), both run while stopped.
///
/// Devices come from the shared `VMConfiguration` helpers, never copies (CLAUDE.md §10): every
/// writable disk is `durableDiskAttachment` (raw, `.cached` + `.fsync`, §7), read-only media is
/// `readOnlyImageAttachment`, sizes go through `clampCPUCount`/`clampMemory`, Rosetta is
/// `rosettaShareDevice`, the MAC is checked by `validMAC`.
///
/// Typical session use:
/// ```swift
/// try MachineConfigurationBuilder.prepareForBoot(spec: spec, bundle: bundle)  // off main
/// let config = try MachineConfigurationBuilder.build(spec: spec, bundle: bundle, purpose: .boot)
/// manager.start(configuration: config, options: nil) { … }
/// ```
public enum MachineConfigurationBuilder {
    /// What the configuration is for. The two differ in exactly one way: **USB mass storage**.
    public enum Purpose: Sendable, Equatable {
        /// A cold boot (or the macOS installer). A Linux install ISO marked `attached` is put on
        /// the XHCI controller (S10: only there can it be ejected at runtime).
        case boot
        /// Building the VM a saved state is restored into. **No USB mass storage at all**, the
        /// boot ISO included (S2 2e: a save keeps no USB media, and a restore config carrying
        /// one fails with VZErrorDomain 12). Contract for the session: eject every USB medium
        /// before `VMManager.save`, record it (`MachineBundle.hotPluggedMediaURL`), and
        /// re-attach it with `VMManager.attachUSB` after `resume`. The XHCI controller itself
        /// stays, so the re-attach has somewhere to go.
        case restore
    }

    /// Whether this VM's hardware can be suspended / live-checkpointed.
    public enum SaveRestoreSupport: Sendable, Equatable {
        case supported
        /// `validateSaveRestoreSupport()` refused; `setting` names the setting that blocks it,
        /// lowercase, for "Not supported with <setting>." (§13). "this setup" when no single
        /// setting explains it.
        case blocked(setting: String)

        /// The value `MachineCapabilities(saveRestoreBlocker:)` takes.
        public var blocker: String? {
            if case .blocked(let setting) = self { return setting }
            return nil
        }
    }

    /// The VirtioFS tag a Linux guest mounts its shared folders from
    /// (`mount -t virtiofs velox /mnt/velox`). macOS guests use
    /// `VZVirtioFileSystemDeviceConfiguration.macOSGuestAutomountTag` and see them in
    /// /Volumes/My Shared Files without any guest setup.
    public static let linuxShareTag = "velox"
    /// The Rosetta VirtioFS tag (`mount -t virtiofs rosetta /media/rosetta`).
    public static let rosettaTag = "rosetta"

    // MARK: - Build

    /// Build and `validate()` the configuration. Throws `VeloxError.machine` with a short
    /// message (§13) for anything the spec or bundle lacks, `.machineDiskMissing` for a disk
    /// that isn't there (never created here — an unplugged drive must fail loudly, §11), and
    /// `.configurationInvalid` when VZ itself rejects the result.
    ///
    /// - Parameter networkAttachment: the attachment for a `.vmnet` NIC, owned by the caller's
    ///   network object (the vmnet network lives in the app process, Phase 4). Ignored for
    ///   NAT and bridged. A `.vmnet` spec without it throws.
    public static func build(spec: MachineSpec, bundle: MachineBundle, purpose: Purpose = .boot,
                             networkAttachment: VZNetworkDeviceAttachment? = nil) throws
        -> VZVirtualMachineConfiguration {
        if purpose == .restore { try requireRestorable(spec) }
        return try validated(assemble(spec: spec, bundle: bundle, purpose: purpose,
                                      networkAttachment: networkAttachment))
    }

    private static func validated(_ config: VZVirtualMachineConfiguration) throws
        -> VZVirtualMachineConfiguration {
        do { try config.validate() } catch {
            throw VeloxError.configurationInvalid(error.localizedDescription)
        }
        return config
    }

    /// A restore must get the device list the suspended VM was saved with (S2: any difference
    /// is VZErrorDomain 12, and a failed restore discards the state). The hardware fingerprint
    /// hashes the *spec*, but two devices also depend on the host: the VirtioFS share is left
    /// out when its folders are missing (an unplugged drive), Rosetta when it is unavailable.
    /// Rather than build a different machine and lose the guest's RAM, refuse the restore and
    /// keep the state: the user reconnects the folder and starts again.
    package static func restoreBlocker(_ spec: MachineSpec,
                                       folderExists: (String) -> Bool = { path in
                                           var isDir: ObjCBool = false
                                           return FileManager.default.fileExists(
                                               atPath: path, isDirectory: &isDir) && isDir.boolValue
                                       },
                                       rosettaAvailable: () -> Bool = {
                                           VZLinuxRosettaDirectoryShare.availability == .installed
                                       }) -> String? {
        if spec.shares.contains(where: { !folderExists($0.path) }) {
            return "Reconnect shared folder to resume."
        }
        if spec.guest == .linux, spec.rosetta, !rosettaAvailable() {
            return "Rosetta unavailable. Can't resume."
        }
        return nil
    }

    private static func requireRestorable(_ spec: MachineSpec) throws {
        if let blocker = restoreBlocker(spec) { throw VeloxError.machine(blocker) }
    }

    /// `build` minus `validate()` — split out only so the selftest can pin the devices in an
    /// unsigned binary (validate needs the virtualization entitlement), like
    /// `VMConfiguration.assemble`.
    package static func assemble(spec: MachineSpec, bundle: MachineBundle, purpose: Purpose,
                                 networkAttachment: VZNetworkDeviceAttachment? = nil) throws
        -> VZVirtualMachineConfiguration {
        try spec.validate()
        let config = VZVirtualMachineConfiguration()
        config.label = label(for: spec)
        config.cpuCount = VMConfiguration.clampCPUCount(spec.cpuCount)
        config.memorySize = VMConfiguration.clampMemory(spec.memoryBytes)

        switch spec.guest {
        case .macOS: try assembleMac(spec, bundle, into: config)
        case .linux: try assembleLinux(spec, bundle, into: config)
        }

        // Disks, boot disk first. Never created here (MachineBundle.create is where a disk is born).
        let fm = FileManager.default
        var storage: [VZStorageDeviceConfiguration] = []
        for disk in spec.disks {
            let url = bundle.diskURL(disk)
            guard fm.fileExists(atPath: url.path) else { throw VeloxError.machineDiskMissing(url) }
            let attachment = try VMConfiguration.durableDiskAttachment(url: url)
            switch disk.bus {
            case .virtio:
                let device = VZVirtioBlockDeviceConfiguration(attachment: attachment)
                // Stable /dev/disk/by-id name in the guest: the disk's own id.
                device.blockDeviceIdentifier = disk.id
                storage.append(device)
            case .nvme:
                storage.append(VZNVMExpressControllerDeviceConfiguration(attachment: attachment))
            }
        }
        config.storageDevices = storage

        // USB: one XHCI controller on every VM, so media can be hot-plugged (and the boot ISO
        // ejected) at runtime. Its boot-time devices depend on `purpose` — see `Purpose`.
        let xhci = VZXHCIControllerConfiguration()
        if purpose == .boot, let iso = try bootISO(spec) {
            let attachment = try VMConfiguration.readOnlyImageAttachment(url: iso)
            xhci.usbDevices = [VZUSBMassStorageDeviceConfiguration(attachment: attachment)]
        }
        config.usbControllers = [xhci]

        config.networkDevices = [try networkDevice(spec, attachment: networkAttachment)]
        config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
        config.memoryBalloonDevices = [VZVirtioTraditionalMemoryBalloonDeviceConfiguration()]

        if spec.audioOutput || spec.audioInput {
            let sound = VZVirtioSoundDeviceConfiguration()
            var streams: [VZVirtioSoundDeviceStreamConfiguration] = []
            if spec.audioOutput {
                let out = VZVirtioSoundDeviceOutputStreamConfiguration()
                out.sink = VZHostAudioOutputStreamSink()
                streams.append(out)
            }
            if spec.audioInput {
                let input = VZVirtioSoundDeviceInputStreamConfiguration()
                input.source = VZHostAudioInputStreamSource()
                streams.append(input)
            }
            sound.streams = streams
            config.audioDevices = [sound]
        }

        var sharing: [VZDirectorySharingDeviceConfiguration] = []
        if let shares = shareDevice(spec) { sharing.append(shares) }
        if spec.guest == .linux, spec.rosetta {
            if let rosetta = VMConfiguration.rosettaShareDevice(tag: rosettaTag) {
                sharing.append(rosetta)
            } else {
                Log.warn("VM \(spec.id): Rosetta requested but unavailable on this Mac — left out")
            }
        }
        config.directorySharingDevices = sharing
        return config
    }

    /// `config.label`: VZ wants 1…64 characters with at least one non-whitespace one. Shown by
    /// Activity Monitor for the VM's XPC process (S4).
    public static func label(for spec: MachineSpec) -> String {
        let clean = String(MachineSpec.normalized(spec.name).prefix(64))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty ? "Virtual Machine" : clean
    }

    // MARK: - Guest-specific halves

    private static func assembleMac(_ spec: MachineSpec, _ bundle: MachineBundle,
                                    into config: VZVirtualMachineConfiguration) throws {
        guard let modelData = spec.identity.hardwareModel,
              let model = VZMacHardwareModel(dataRepresentation: modelData) else {
            throw VeloxError.machine("macOS not installed.")
        }
        guard model.isSupported else { throw VeloxError.machine("Needs a newer macOS on this Mac.") }
        guard let idData = spec.identity.machineIdentifier,
              let identifier = VZMacMachineIdentifier(dataRepresentation: idData) else {
            throw VeloxError.machine("Missing machine identity.")
        }
        guard FileManager.default.fileExists(atPath: bundle.auxiliaryStorageURL.path) else {
            throw VeloxError.machine("Missing auxiliary storage.")
        }
        let platform = VZMacPlatformConfiguration()
        platform.hardwareModel = model
        platform.machineIdentifier = identifier
        platform.auxiliaryStorage = VZMacAuxiliaryStorage(url: bundle.auxiliaryStorageURL)
        config.platform = platform
        config.bootLoader = VZMacOSBootLoader()

        // Paravirtual Metal GPU from the spec alone (never NSScreen: S2). HDR is always written
        // explicitly by the P4 helper — VZ defaults `enableHDR` to true on 27.3+ hosts.
        let graphics = VZMacGraphicsDeviceConfiguration()
        graphics.displays = [spec.display.macDisplayConfiguration()]
        config.graphicsDevices = [graphics]
        config.keyboards = [VZMacKeyboardConfiguration()]
        config.pointingDevices = [VZMacTrackpadConfiguration()]
    }

    private static func assembleLinux(_ spec: MachineSpec, _ bundle: MachineBundle,
                                      into config: VZVirtualMachineConfiguration) throws {
        guard let idData = spec.identity.machineIdentifier,
              let identifier = VZGenericMachineIdentifier(dataRepresentation: idData) else {
            throw VeloxError.machine("Missing machine identity.")
        }
        let platform = VZGenericPlatformConfiguration()
        platform.machineIdentifier = identifier
        // Double-checked like the engine: a stale flag on a pre-M3 Mac must not fail validate().
        if spec.nestedVirtualization && VZGenericPlatformConfiguration.isNestedVirtualizationSupported {
            platform.isNestedVirtualizationEnabled = true
        }
        config.platform = platform

        guard FileManager.default.fileExists(atPath: bundle.nvramURL.path) else {
            throw VeloxError.machine("Missing NVRAM. Start the VM to create it.")
        }
        let bootLoader = VZEFIBootLoader()
        bootLoader.variableStore = VZEFIVariableStore(url: bundle.nvramURL)
        config.bootLoader = bootLoader

        let graphics = VZVirtioGraphicsDeviceConfiguration()
        graphics.scanouts = [VZVirtioGraphicsScanoutConfiguration(
            widthInPixels: spec.display.widthPixels, heightInPixels: spec.display.heightPixels)]
        config.graphicsDevices = [graphics]
        config.keyboards = [VZUSBKeyboardConfiguration()]
        // Exactly one pointing device (S2: two fail validate()).
        switch spec.pointer {
        case .usbScreen: config.pointingDevices = [VZUSBScreenCoordinatePointingDeviceConfiguration()]
        case .trackpad: config.pointingDevices = [VZMacTrackpadConfiguration()]
        }

        // hvc0 → console.log. Best-effort (S10: firmware and GRUB never write to it, installer
        // ISOs don't pass console=hvc0); an installed system can use it.
        let serial = VZVirtioConsoleDeviceSerialPortConfiguration()
        serial.attachment = try VZFileSerialPortAttachment(url: bundle.consoleLogURL, append: true)
        config.serialPorts = [serial]

        if spec.clipboard {
            let console = VZVirtioConsoleDeviceConfiguration()
            let port = VZVirtioConsolePortConfiguration()
            port.name = VZSpiceAgentPortAttachment.spiceAgentPortName
            let spice = VZSpiceAgentPortAttachment()
            spice.sharesClipboard = true
            port.attachment = spice
            console.ports[0] = port
            config.consoleDevices = [console]
        }
    }

    // MARK: - Devices shared by both guests

    /// The Linux ISO to attach at boot, if any. A missing ISO fails a VM that never booted
    /// (the install can't run) and is skipped with a log on one that has (the user deleted the
    /// installer after installing).
    private static func bootISO(_ spec: MachineSpec) throws -> URL? {
        guard spec.guest == .linux, let media = spec.installMedia, media.kind == .iso,
              media.attached else { return nil }
        guard FileManager.default.fileExists(atPath: media.path) else {
            if spec.firstBootedAt == nil { throw VeloxError.machine("Install media not found.") }
            Log.warn("VM \(spec.id): install ISO \(media.path) is gone — booting without it")
            return nil
        }
        return media.url
    }

    private static func networkDevice(_ spec: MachineSpec,
                                      attachment injected: VZNetworkDeviceAttachment?) throws
        -> VZVirtioNetworkDeviceConfiguration {
        // Persisted at creation, never minted here (S2: a fresh MAC breaks restore).
        guard let mac = VMConfiguration.validMAC(spec.network.macAddress) else {
            throw VeloxError.machine("Invalid MAC address.")
        }
        let nic = VZVirtioNetworkDeviceConfiguration()
        nic.macAddress = mac
        switch spec.network.mode {
        case .nat:
            nic.attachment = VZNATNetworkDeviceAttachment()
        case .bridged:
            // The one bridged path (§10): entitlement gate + interface lookup live there.
            nic.attachment = try BridgedNetworking.attachment(interface: spec.network.bridgeInterface)
        case .vmnet:
            guard let injected else { throw VeloxError.machine("Network not available.") }
            nic.attachment = injected
        }
        return nic
    }

    /// All shared folders on ONE VirtioFS device (a multiple-directory share keyed by folder
    /// name), so the device count doesn't change as folders come and go — only its contents.
    /// On a boot, a folder that no longer exists is left out with a log rather than failing
    /// it (nil when none is left, so the device goes too). A restore never gets here with a
    /// missing folder: `build` refuses it up front (`restoreBlocker`), because the dropped
    /// device would make VZ reject the saved state (error 12).
    private static func shareDevice(_ spec: MachineSpec) -> VZVirtioFileSystemDeviceConfiguration? {
        let fm = FileManager.default
        var directories: [String: VZSharedDirectory] = [:]
        for share in spec.shares {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: share.path, isDirectory: &isDir), isDir.boolValue else {
                Log.warn("VM \(spec.id): shared folder \(share.path) not found — left out")
                continue
            }
            let url = URL(fileURLWithPath: share.path, isDirectory: true)
            directories[shareName(for: url, taken: Set(directories.keys))] =
                VZSharedDirectory(url: url, readOnly: share.readOnly)
        }
        guard !directories.isEmpty else { return nil }
        let tag = spec.guest == .macOS
            ? VZVirtioFileSystemDeviceConfiguration.macOSGuestAutomountTag : linuxShareTag
        let device = VZVirtioFileSystemDeviceConfiguration(tag: tag)
        device.share = VZMultipleDirectoryShare(directories: directories)
        return device
    }

    /// The folder's name as the guest sees it: its last path component, canonicalized by VZ,
    /// suffixed " 2", " 3"… on a clash. Deterministic for a given share order.
    package static func shareName(for url: URL, taken: Set<String>) -> String {
        let raw = url.lastPathComponent.isEmpty ? "Share" : url.lastPathComponent
        let base = VZMultipleDirectoryShare.canonicalizedName(from: raw) ?? "Share"
        var name = base
        var n = 2
        while taken.contains(name) { name = "\(base) \(n)"; n += 1 }
        return name
    }

    // MARK: - Save / restore support

    /// Can this VM be suspended or live-checkpointed? Builds the `.restore` configuration and
    /// asks VZ (`validateSaveRestoreSupport()`). On 27.2 VZ accepts every device Velox attaches
    /// (S2), so this is necessary, not sufficient — the real gate is a save that succeeds. When
    /// VZ refuses, each optional setting is switched off in turn to name the one that blocks.
    /// Throws when the configuration can't be built or validated at all (an unsigned binary
    /// lacks the virtualization entitlement).
    public static func saveRestoreSupport(spec: MachineSpec, bundle: MachineBundle,
                                          networkAttachment: VZNetworkDeviceAttachment? = nil)
        throws -> SaveRestoreSupport {
        // The device list, not `build`'s restore guard: a share folder offline right now
        // doesn't make this hardware unsuspendable.
        let config = try validated(assemble(spec: spec, bundle: bundle, purpose: .restore,
                                            networkAttachment: networkAttachment))
        if (try? config.validateSaveRestoreSupport()) != nil { return .supported }
        for (setting, variant) in blockerCandidates(spec) {
            guard let candidate = try? validated(assemble(spec: variant, bundle: bundle,
                                                          purpose: .restore,
                                                          networkAttachment: networkAttachment))
            else { continue }
            if (try? candidate.validateSaveRestoreSupport()) != nil { return .blocked(setting: setting) }
        }
        return .blocked(setting: "this setup")
    }

    /// The optional settings, each with a copy of the spec that has only it switched off. In
    /// the order of the "reported blockers" (S2): microphone first.
    package static func blockerCandidates(_ spec: MachineSpec) -> [(String, MachineSpec)] {
        var out: [(String, MachineSpec)] = []
        func add(_ setting: String, _ applies: Bool, _ change: (inout MachineSpec) -> Void) {
            guard applies else { return }
            var copy = spec
            change(&copy)
            out.append((setting, copy))
        }
        add("microphone", spec.audioInput) { $0.audioInput = false }
        add("sound", spec.audioOutput) { $0.audioOutput = false }
        add("clipboard", spec.clipboard) { $0.clipboard = false }
        add("shared folders", !spec.shares.isEmpty) { $0.shares = [] }
        add("Rosetta", spec.rosetta) { $0.rosetta = false }
        add("nested virtualization", spec.nestedVirtualization) { $0.nestedVirtualization = false }
        add("the trackpad", spec.guest == .linux && spec.pointer == .trackpad) { $0.pointer = .usbScreen }
        add("NVMe", spec.disks.contains { $0.bus == .nvme }) { s in
            for i in s.disks.indices { s.disks[i].bus = .virtio }
        }
        return out
    }

    // MARK: - Linux firmware (NVRAM + Secure Boot)

    /// Everything a Linux boot needs written before `build`: create the EFI variable store if
    /// the bundle has none, then make its Secure Boot state match `spec.secureBoot`. Run while
    /// the VM is stopped and **off the main actor** — the first enrollment in a process takes
    /// ~0.8 s (S10). No-op for macOS guests. Never call it before a restore: the NVRAM belongs
    /// to the saved state.
    ///
    /// **The store is the source of truth** (S10): `spec.secureBoot` is the requested value,
    /// applied here. On: default Apple-managed PK + Microsoft's default KEK/db/dbx (boots
    /// MS-signed shims — Fedora, Debian, Ubuntu). Off: `disableSecureBoot()`, which keeps the
    /// keys, so on → off → on is cheap. A checkpoint revert restores the NVRAM, and the
    /// Secure Boot state with it.
    public static func prepareForBoot(spec: MachineSpec, bundle: MachineBundle) throws {
        guard spec.guest == .linux else { return }
        let fm = FileManager.default
        let store: VZEFIVariableStore
        if fm.fileExists(atPath: bundle.nvramURL.path) {
            store = VZEFIVariableStore(url: bundle.nvramURL)
        } else {
            if spec.firstBootedAt != nil {
                Log.warn("VM \(spec.id): NVRAM missing — creating a fresh one (boot entries reset)")
            }
            do { store = try VZEFIVariableStore(creatingVariableStoreAt: bundle.nvramURL) }
            catch { throw VeloxError.machine("Can't create NVRAM: \(error.localizedDescription)") }
        }
        try applySecureBoot(spec.secureBoot, to: store)
    }

    /// Set the store's Secure Boot state, touching the file only when it differs.
    package static func applySecureBoot(_ enabled: Bool, to store: VZEFIVariableStore) throws {
        do {
            guard try store.isSecureBootEnabled != enabled else { return }
            if enabled {
                try store.enableSecureBootUsingDefaultPlatformKey()
                try store.enrollDefaultSecureBootSignatures()
            } else {
                try store.disableSecureBoot()
            }
        } catch {
            throw VeloxError.machine("Secure Boot: \(error.localizedDescription)")
        }
    }

    /// The bundle's actual Secure Boot state, read from its NVRAM (nil: no NVRAM yet, i.e. the
    /// VM never prepared a boot, or the store can't be read). For Settings → Startup. Read
    /// while stopped.
    public static func secureBootEnabled(in bundle: MachineBundle) -> Bool? {
        guard FileManager.default.fileExists(atPath: bundle.nvramURL.path) else { return nil }
        return try? VZEFIVariableStore(url: bundle.nvramURL).isSecureBootEnabled
    }

    /// Names of the certificates enrolled in the store's allowed-signature database (db), e.g.
    /// "Microsoft Corporation UEFI CA 2011", "Microsoft UEFI CA 2023". Empty without NVRAM.
    /// Keep any label built from this to one short line (§13).
    public static func enrolledCertificateNames(in bundle: MachineBundle) -> [String] {
        guard FileManager.default.fileExists(atPath: bundle.nvramURL.path) else { return [] }
        guard let enrolled = try? VZEFIVariableStore(url: bundle.nvramURL)
            .enrolledSecureBootSignatures else { return [] }
        var names: [String] = []
        for list in enrolled.dbSignatures {
            for signature in list.signatures {
                switch signature {
                case .x509Certificate(let cert):
                    if let name = SecCertificateCopySubjectSummary(cert) as String? { names.append(name) }
                case .sha256: break
                @unknown default: break
                }
            }
        }
        return names
    }

    // MARK: - Hardware summary

    /// A canonical, line-per-device description of `config`'s hardware: what restore compares.
    /// Two builds from one spec must produce identical summaries (the selftest pins it); also
    /// handy in a log line when a restore fails with error 12.
    package static func hardwareSummary(_ config: VZVirtualMachineConfiguration) -> [String] {
        var lines: [String] = ["label \(config.label ?? "-")",
                               "cpu \(config.cpuCount)", "memory \(config.memorySize)"]
        if let mac = config.platform as? VZMacPlatformConfiguration {
            lines.append("platform mac model=\(mac.hardwareModel.dataRepresentation.base64EncodedString()) "
                + "id=\(mac.machineIdentifier.dataRepresentation.base64EncodedString()) "
                + "aux=\(mac.auxiliaryStorage?.url.path ?? "-")")
        } else if let generic = config.platform as? VZGenericPlatformConfiguration {
            lines.append("platform generic id=\(generic.machineIdentifier.dataRepresentation.base64EncodedString()) "
                + "nested=\(generic.isNestedVirtualizationEnabled)")
        }
        if let efi = config.bootLoader as? VZEFIBootLoader {
            lines.append("boot efi nvram=\(efi.variableStore?.url.path ?? "-")")
        } else if config.bootLoader is VZMacOSBootLoader {
            lines.append("boot macos")
        }
        for g in config.graphicsDevices {
            if let mac = g as? VZMacGraphicsDeviceConfiguration {
                for d in mac.displays {
                    lines.append("gpu mac \(d.widthInPixels)x\(d.heightInPixels)@\(d.pixelsPerInch)")
                }
            } else if let virtio = g as? VZVirtioGraphicsDeviceConfiguration {
                for s in virtio.scanouts { lines.append("gpu virtio \(s.widthInPixels)x\(s.heightInPixels)") }
            }
        }
        for k in config.keyboards { lines.append("keyboard \(type(of: k))") }
        for p in config.pointingDevices { lines.append("pointer \(type(of: p))") }
        for s in config.storageDevices {
            let att = (s.attachment as? VZDiskImageStorageDeviceAttachment)
            let id = (s as? VZVirtioBlockDeviceConfiguration)?.blockDeviceIdentifier ?? "-"
            lines.append("disk \(type(of: s)) id=\(id) \(att.map(attachmentText) ?? "-")")
        }
        for c in config.usbControllers {
            lines.append("usb \(type(of: c)) devices=\(c.usbDevices.count)")
            for d in c.usbDevices {
                if let ms = d as? VZUSBMassStorageDeviceConfiguration,
                   let att = ms.attachment as? VZDiskImageStorageDeviceAttachment {
                    lines.append("usb-storage \(attachmentText(att))")
                }
            }
        }
        for n in config.networkDevices {
            lines.append("nic \(n.attachment.map { "\(type(of: $0))" } ?? "-") mac=\(n.macAddress.string)")
        }
        lines.append("entropy \(config.entropyDevices.count) balloon \(config.memoryBalloonDevices.count)")
        for a in config.audioDevices {
            let streams = (a as? VZVirtioSoundDeviceConfiguration)?.streams.map { "\(type(of: $0))" } ?? []
            lines.append("audio \(streams.joined(separator: ","))")
        }
        for d in config.directorySharingDevices {
            guard let fs = d as? VZVirtioFileSystemDeviceConfiguration else { continue }
            var detail = fs.share.map { "\(type(of: $0))" } ?? "-"
            if let multi = fs.share as? VZMultipleDirectoryShare {
                detail = multi.directories.keys.sorted().map { key in
                    let dir = multi.directories[key]!
                    return "\(key)=\(dir.url.path)\(dir.isReadOnly ? "(ro)" : "")"
                }.joined(separator: ",")
            }
            lines.append("share \(fs.tag) \(detail)")
        }
        lines.append("serial \(config.serialPorts.count)")
        for c in config.consoleDevices {
            guard let virtio = c as? VZVirtioConsoleDeviceConfiguration else { continue }
            let port = virtio.ports[0]
            lines.append("console port=\(port?.name ?? "-") \(port?.attachment.map { "\(type(of: $0))" } ?? "-")")
        }
        return lines
    }

    private static func attachmentText(_ a: VZDiskImageStorageDeviceAttachment) -> String {
        "\(a.url.path) ro=\(a.isReadOnly) cache=\(a.cachingMode.rawValue) sync=\(a.synchronizationMode.rawValue)"
    }
}
