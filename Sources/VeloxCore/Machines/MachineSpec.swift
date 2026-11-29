import CryptoKit
import Foundation
import Virtualization

/// Everything Velox knows about one virtual machine: the bundle's `config.json`.
///
/// Hardware identity (machine identifier, MAC, display size) is minted once here and replayed
/// on every build; see `MachineConfigurationBuilder` for why (S2).
///
/// Decoding is tolerant like `VeloxConfig`: a missing key takes its default, so a spec written
/// by an older or newer Velox still opens. `validate()` is where the rules live — enforced where
/// the user edits a value, never on decode, so a hand-edited field can't wedge a bundle.
///
/// Guests are macOS and ARM64 Linux only. Windows is out of scope: Apple states VZ doesn't
/// support it (no TPM, no Windows display driver).
public struct MachineSpec: Codable, Sendable, Equatable, Identifiable {
    public enum Guest: String, Codable, Sendable, CaseIterable {
        case macOS
        case linux

        public var displayName: String {
            switch self {
            case .macOS: return "macOS"
            case .linux: return "Linux"
            }
        }
    }

    public static let currentVersion = 1

    public var version: Int
    /// 8 lowercase hex chars — short like a remote host id, never derived from the name.
    public let id: String
    public var name: String
    public var guest: Guest
    public var cpuCount: Int
    public var memoryBytes: UInt64
    public var display: DisplaySpec
    /// The first disk is the boot disk.
    public var disks: [DiskSpec]
    /// Installer image: an `.ipsw` for macOS (used once, by the installer), an `.iso` for Linux
    /// (attached as USB mass storage while `attached`).
    public var installMedia: InstallMedia?
    public var network: NetworkSpec
    public var shares: [ShareSpec]
    public var audioOutput: Bool
    public var audioInput: Bool
    /// SPICE clipboard sharing. Linux only — a macOS guest would need a guest agent.
    public var clipboard: Bool
    /// The Rosetta x86-64 runtime as a VirtioFS share. Linux only.
    public var rosetta: Bool
    /// Expose KVM inside the guest. Linux only (generic platform, M3+).
    public var nestedVirtualization: Bool
    /// EFI Secure Boot (macOS 27). Linux only — macOS guests boot through `VZMacOSBootLoader`.
    public var secureBoot: Bool
    /// The one pointing device (S2: offer exactly one, never both).
    public var pointer: PointingDevice
    /// View setting: send ⌘-Tab, ⌘-Space… to the guest while its window is key.
    public var capturesSystemKeys: Bool
    public var timeMachineExcluded: Bool
    /// Persisted hardware identity — the half of the spec VZ checks hardest on restore.
    public var identity: Identity
    public var notes: String
    public var created: Date
    /// When this VM first booted, or nil if it never has. A missing disk on a VM that has booted
    /// is an unplugged drive (fail loudly), never an invitation to create a blank one.
    public var firstBootedAt: Date?
    /// macOS: when an install into this bundle last finished, or nil if none has (never
    /// attempted, failed, cancelled, or a reinstall in progress — `MacInstaller.prepare` clears
    /// it). Persisted so an install whose first boot failed still offers Start, not Install,
    /// after a relaunch.
    public var installCompletedAt: Date?
    public var lastBooted: Date?

    /// Something bootable is in the bundle: a Linux VM always (its ISO is the installer); a
    /// macOS VM once it has booted or an install into it completed. The one rule every surface
    /// keys Install-vs-Start on.
    public var isInstalled: Bool {
        guest != .macOS || firstBootedAt != nil || installCompletedAt != nil
    }

    public init(id: String = ShortID.make(), name: String, guest: Guest,
                cpuCount: Int, memoryBytes: UInt64, display: DisplaySpec,
                disks: [DiskSpec], installMedia: InstallMedia? = nil,
                network: NetworkSpec, shares: [ShareSpec] = [],
                audioOutput: Bool = true, audioInput: Bool = false, clipboard: Bool = false,
                rosetta: Bool = false, nestedVirtualization: Bool = false,
                secureBoot: Bool = false, pointer: PointingDevice? = nil,
                capturesSystemKeys: Bool = false, timeMachineExcluded: Bool = true,
                identity: Identity = Identity(), notes: String = "",
                created: Date = Date(), firstBootedAt: Date? = nil,
                installCompletedAt: Date? = nil, lastBooted: Date? = nil) {
        self.version = Self.currentVersion
        self.id = id
        self.name = name
        self.guest = guest
        self.cpuCount = cpuCount
        self.memoryBytes = memoryBytes
        self.display = display
        self.disks = disks
        self.installMedia = installMedia
        self.network = network
        self.shares = shares
        self.audioOutput = audioOutput
        self.audioInput = audioInput
        self.clipboard = clipboard
        self.rosetta = rosetta
        self.nestedVirtualization = nestedVirtualization
        self.secureBoot = secureBoot
        self.pointer = pointer ?? PointingDevice.default(for: guest)
        self.capturesSystemKeys = capturesSystemKeys
        self.timeMachineExcluded = timeMachineExcluded
        self.identity = identity
        self.notes = notes
        self.created = created.wholeSeconds
        self.firstBootedAt = firstBootedAt
        self.installCompletedAt = installCompletedAt
        self.lastBooted = lastBooted
    }

    // MARK: - Nested value types

    /// The VM's single display (VZ offers one per VM for either guest).
    public struct DisplaySpec: Codable, Sendable, Equatable {
        public var widthPixels: Int
        public var heightPixels: Int
        /// Used by the macOS Metal display only; virtio-gpu has no PPI.
        public var pixelsPerInch: Int
        /// `VZVirtualMachineView.automaticallyReconfiguresDisplay`: on for macOS, opt-in for
        /// Linux (GNOME's adoption of a resize is flaky, S1).
        public var autoResize: Bool
        /// macOS guests, 27.3+ only (`enableHDR`).
        public var hdr: Bool

        public static let minPixels = 640
        public static let maxPixels = 8192

        public init(widthPixels: Int, heightPixels: Int, pixelsPerInch: Int,
                    autoResize: Bool, hdr: Bool = false) {
            self.widthPixels = widthPixels
            self.heightPixels = heightPixels
            self.pixelsPerInch = pixelsPerInch
            self.autoResize = autoResize
            self.hdr = hdr
        }

        public static func `default`(for guest: Guest) -> DisplaySpec {
            switch guest {
            // S7's install ran at 1920x1200 / 80 ppi. Kept for every later boot: the display
            // is not re-sized from the host screen (S2).
            case .macOS: return DisplaySpec(widthPixels: 1920, heightPixels: 1200,
                                            pixelsPerInch: 80, autoResize: true)
            case .linux: return DisplaySpec(widthPixels: 1280, heightPixels: 800,
                                            pixelsPerInch: 80, autoResize: false)
            }
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let d = DisplaySpec.default(for: .linux)
            widthPixels = try c.decodeIfPresent(Int.self, forKey: .widthPixels) ?? d.widthPixels
            heightPixels = try c.decodeIfPresent(Int.self, forKey: .heightPixels) ?? d.heightPixels
            pixelsPerInch = try c.decodeIfPresent(Int.self, forKey: .pixelsPerInch) ?? d.pixelsPerInch
            autoResize = try c.decodeIfPresent(Bool.self, forKey: .autoResize) ?? d.autoResize
            hdr = try c.decodeIfPresent(Bool.self, forKey: .hdr) ?? false
        }
    }

    public struct DiskSpec: Codable, Sendable, Equatable, Identifiable {
        public enum Bus: String, Codable, Sendable, CaseIterable {
            case virtio
            case nvme

            public var displayName: String {
                switch self {
                case .virtio: return "VirtIO"
                case .nvme: return "NVMe"
                }
            }
        }

        /// 8 hex chars; the file is `Disks/<id>.img` (`MachineBundle.diskURL`).
        public let id: String
        public var sizeBytes: UInt64
        public var bus: Bus

        public init(id: String = ShortID.make(), sizeBytes: UInt64, bus: Bus = .virtio) {
            self.id = id
            self.sizeBytes = sizeBytes
            self.bus = bus
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            sizeBytes = try c.decodeIfPresent(UInt64.self, forKey: .sizeBytes) ?? 64 << 30
            bus = (try? c.decodeIfPresent(Bus.self, forKey: .bus)) ?? .virtio
        }
    }

    public struct InstallMedia: Codable, Sendable, Equatable {
        public enum Kind: String, Codable, Sendable {
            case ipsw
            case iso
        }

        public var path: String
        public var kind: Kind
        /// Linux ISO: attached at boot (the installer's USB stick). Ignored for an IPSW.
        public var attached: Bool

        public init(path: String, kind: Kind, attached: Bool = true) {
            self.path = path
            self.kind = kind
            self.attached = attached
        }

        public var url: URL { URL(fileURLWithPath: path) }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            path = try c.decode(String.self, forKey: .path)
            kind = (try? c.decodeIfPresent(Kind.self, forKey: .kind))
                ?? (path.lowercased().hasSuffix(".ipsw") ? .ipsw : .iso)
            attached = try c.decodeIfPresent(Bool.self, forKey: .attached) ?? true
        }
    }

    /// The NIC. Flat rather than an enum-with-payload so a hand-edit stays obvious and an
    /// unknown mode decodes to NAT instead of failing the whole spec.
    public struct NetworkSpec: Codable, Sendable, Equatable {
        public enum Mode: String, Codable, Sendable, CaseIterable {
            /// VZNAT — the engine's path; no entitlement.
            case nat
            /// A Velox vmnet network (`networkID`); works on the ad-hoc build (S9).
            case vmnet
            /// Bridged to `bridgeInterface`; needs `com.apple.vm.networking` (signed builds).
            case bridged

            public var displayName: String {
                switch self {
                case .nat: return "NAT"
                case .vmnet: return "Velox Network"
                case .bridged: return "Bridged"
                }
            }
        }

        public var mode: Mode
        public var networkID: String?
        public var bridgeInterface: String?
        /// Locally administered unicast; persisted (S2: a fresh MAC breaks restore).
        public var macAddress: String

        public init(mode: Mode = .nat, networkID: String? = nil, bridgeInterface: String? = nil,
                    macAddress: String = VZMACAddress.randomLocallyAdministered().string) {
            self.mode = mode
            self.networkID = networkID
            self.bridgeInterface = bridgeInterface
            self.macAddress = macAddress
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            mode = (try? c.decodeIfPresent(Mode.self, forKey: .mode)) ?? .nat
            networkID = try c.decodeIfPresent(String.self, forKey: .networkID)
            bridgeInterface = try c.decodeIfPresent(String.self, forKey: .bridgeInterface)
            // No fallback mint here: a decode that invented a MAC would silently change the
            // hardware of an existing VM (new DHCP lease, broken restore). `validate()` flags it.
            macAddress = try c.decodeIfPresent(String.self, forKey: .macAddress) ?? ""
        }

        /// The NIC after the Settings Connection picker chooses `mode`. Only the chosen mode's
        /// field changes; every inactive field goes back to `baseline`'s (nil without one), so
        /// switching away and back (NAT → network → NAT) yields exactly the baseline again.
        /// `networkID` is the vmnet choice; `defaultBridge` fills a bridged NIC with no interface.
        public func choosing(_ mode: Mode, networkID: String? = nil, defaultBridge: String? = nil,
                             baseline: NetworkSpec?) -> NetworkSpec {
            var next = self
            next.mode = mode
            next.networkID = mode == .vmnet ? networkID : baseline?.networkID
            next.bridgeInterface = mode == .bridged
                ? bridgeInterface ?? baseline?.bridgeInterface ?? defaultBridge
                : baseline?.bridgeInterface
            return next
        }
    }

    public struct ShareSpec: Codable, Sendable, Equatable {
        public var path: String
        public var readOnly: Bool

        public init(path: String, readOnly: Bool = false) {
            self.path = path
            self.readOnly = readOnly
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            path = try c.decode(String.self, forKey: .path)
            readOnly = try c.decodeIfPresent(Bool.self, forKey: .readOnly) ?? false
        }
    }

    public enum PointingDevice: String, Codable, Sendable, CaseIterable {
        /// USB screen-coordinate pointer — absolute, works with every Linux installer.
        case usbScreen
        /// Mac trackpad: macOS guests, and Linux guests on macOS 27.
        case trackpad

        public var displayName: String {
            switch self {
            case .usbScreen: return "USB Pointer"
            case .trackpad: return "Trackpad"
            }
        }

        public static func `default`(for guest: Guest) -> PointingDevice {
            guest == .macOS ? .trackpad : .usbScreen
        }
    }

    /// Hardware identity blobs, base64 in the JSON (`Data`'s default Codable form).
    ///
    /// macOS: `hardwareModel` (`VZMacHardwareModel.dataRepresentation`, from the restore image)
    /// and `machineIdentifier` (`VZMacMachineIdentifier`). Linux: `machineIdentifier`
    /// (`VZGenericMachineIdentifier`). Minted once and never regenerated — except by Duplicate,
    /// which must mint a new identifier *and* MAC (S7).
    public struct Identity: Codable, Sendable, Equatable {
        public var hardwareModel: Data?
        public var machineIdentifier: Data?

        public init(hardwareModel: Data? = nil, machineIdentifier: Data? = nil) {
            self.hardwareModel = hardwareModel
            self.machineIdentifier = machineIdentifier
        }
    }

    // MARK: - Tolerant decode

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? Self.currentVersion
        id = try c.decode(String.self, forKey: .id)
        guest = try c.decode(Guest.self, forKey: .guest)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? guest.displayName
        cpuCount = try c.decodeIfPresent(Int.self, forKey: .cpuCount) ?? 2
        memoryBytes = try c.decodeIfPresent(UInt64.self, forKey: .memoryBytes) ?? 4 << 30
        display = try c.decodeIfPresent(DisplaySpec.self, forKey: .display)
            ?? DisplaySpec.default(for: guest)
        disks = try c.decodeIfPresent([DiskSpec].self, forKey: .disks) ?? []
        installMedia = try c.decodeIfPresent(InstallMedia.self, forKey: .installMedia)
        network = try c.decodeIfPresent(NetworkSpec.self, forKey: .network)
            ?? NetworkSpec(macAddress: "")
        shares = try c.decodeIfPresent([ShareSpec].self, forKey: .shares) ?? []
        audioOutput = try c.decodeIfPresent(Bool.self, forKey: .audioOutput) ?? true
        audioInput = try c.decodeIfPresent(Bool.self, forKey: .audioInput) ?? false
        clipboard = try c.decodeIfPresent(Bool.self, forKey: .clipboard) ?? false
        rosetta = try c.decodeIfPresent(Bool.self, forKey: .rosetta) ?? false
        nestedVirtualization = try c.decodeIfPresent(Bool.self, forKey: .nestedVirtualization) ?? false
        secureBoot = try c.decodeIfPresent(Bool.self, forKey: .secureBoot) ?? false
        pointer = (try? c.decodeIfPresent(PointingDevice.self, forKey: .pointer))
            ?? PointingDevice.default(for: guest)
        capturesSystemKeys = try c.decodeIfPresent(Bool.self, forKey: .capturesSystemKeys) ?? false
        timeMachineExcluded = try c.decodeIfPresent(Bool.self, forKey: .timeMachineExcluded) ?? true
        identity = try c.decodeIfPresent(Identity.self, forKey: .identity) ?? Identity()
        notes = try c.decodeIfPresent(String.self, forKey: .notes) ?? ""
        created = try c.decodeIfPresent(Date.self, forKey: .created) ?? Date()
        firstBootedAt = try c.decodeIfPresent(Date.self, forKey: .firstBootedAt)
        installCompletedAt = try c.decodeIfPresent(Date.self, forKey: .installCompletedAt)
        lastBooted = try c.decodeIfPresent(Date.self, forKey: .lastBooted)
    }

    // MARK: - Defaults

    public static let gib: UInt64 = 1 << 30

    /// The disks' combined virtual size (sparse: a ceiling, not what they use).
    public var totalDiskBytes: UInt64 { disks.reduce(0) { $0 + $1.sizeBytes } }

    /// Minimums. macOS: what the restore images ask for (S7: 2 CPU, 4 GiB) and room for the OS.
    public static func minimumMemory(for guest: Guest) -> UInt64 {
        guest == .macOS ? 4 * gib : 1 * gib
    }

    public static func minimumDiskBytes(for guest: Guest) -> UInt64 {
        guest == .macOS ? 32 * gib : 8 * gib
    }

    /// A ready-to-create spec with a fresh id, MAC and disk. Host values are parameters so the
    /// selftest can pin the arithmetic.
    public static func defaults(for guest: Guest, name: String? = nil,
                                hostCPUs: Int = ProcessInfo.processInfo.activeProcessorCount,
                                hostMemory: UInt64 = ProcessInfo.processInfo.physicalMemory)
        -> MachineSpec {
        // Half the host, at least 2, at most 8 vCPUs.
        let cpus = min(max(hostCPUs / 2, 2), 8)
        // A quarter of the host RAM, within [minimum, 8 GiB] for macOS / [2, 4] GiB for Linux.
        let quarter = (hostMemory / 4) / gib * gib
        let memory: UInt64
        switch guest {
        case .macOS: memory = min(max(quarter, minimumMemory(for: .macOS)), 8 * gib)
        case .linux: memory = min(max(quarter, 2 * gib), 4 * gib)
        }
        let disk: UInt64 = guest == .macOS ? 80 * gib : 64 * gib
        return MachineSpec(
            name: name ?? guest.displayName, guest: guest, cpuCount: cpus, memoryBytes: memory,
            display: .default(for: guest), disks: [DiskSpec(sizeBytes: disk)],
            network: NetworkSpec(), audioOutput: true,
            clipboard: guest == .linux,
            identity: Identity(machineIdentifier: mintMachineIdentifier(for: guest)))
    }

    /// A fresh machine identifier's `dataRepresentation`: `VZMacMachineIdentifier` for macOS,
    /// `VZGenericMachineIdentifier` for Linux. Called only at creation and by Duplicate (S7).
    public static func mintMachineIdentifier(for guest: Guest) -> Data {
        switch guest {
        case .macOS: return VZMacMachineIdentifier().dataRepresentation
        case .linux: return VZGenericMachineIdentifier().dataRepresentation
        }
    }

    public static func normalized(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The longest name `validateName` accepts, in characters.
    public static let maxNameLength = 64

    /// The one name rule (VMs, networks, checkpoints): returns the normalized name.
    public static func validateName(_ name: String) throws -> String {
        let clean = normalized(name)
        if clean.isEmpty { throw VeloxError.machine("Name can't be empty.") }
        if clean.count > maxNameLength { throw VeloxError.machine("Name is too long.") }
        return clean
    }

    // MARK: - Validation

    /// The rules, as short user-facing messages (§13). Throws `VeloxError.machine`.
    ///
    /// Bounds use VZ's own limits (`VMConfiguration.clampCPUCount`/`clampMemory`, the shared
    /// helpers) so a spec that passes here can't be rejected for its size by `validate()` of the
    /// built configuration.
    public func validate() throws {
        func fail(_ message: String) throws -> Never { throw VeloxError.machine(message) }

        guard ShortID.isValid(id) else { try fail("Invalid VM id.") }
        _ = try Self.validateName(name)
        // Any characters are fine: the bundle's file name is sanitized (`MachineBundle.fileName`).

        if cpuCount < 1 || cpuCount != VMConfiguration.clampCPUCount(cpuCount) {
            try fail("CPU count out of range.")
        }
        if memoryBytes < Self.minimumMemory(for: guest)
            || memoryBytes != VMConfiguration.clampMemory(memoryBytes) {
            try fail("Memory out of range.")
        }
        // VZ wants guest RAM in whole MiB.
        if memoryBytes % (1 << 20) != 0 { try fail("Memory must be whole MiB.") }

        let range = DisplaySpec.minPixels ... DisplaySpec.maxPixels
        if !range.contains(display.widthPixels) || !range.contains(display.heightPixels) {
            try fail("Display size out of range.")
        }
        if display.pixelsPerInch < 72 || display.pixelsPerInch > 400 {
            try fail("Display PPI out of range.")
        }
        if display.hdr && guest != .macOS { try fail("HDR needs a macOS guest.") }

        if disks.isEmpty { try fail("No disk.") }
        var diskIDs = Set<String>()
        for disk in disks {
            guard ShortID.isValid(disk.id) else { try fail("Invalid disk id.") }
            guard diskIDs.insert(disk.id).inserted else { try fail("Duplicate disk id.") }
            // Raw images are sized in 512-byte sectors.
            if disk.sizeBytes < 1 << 30 || disk.sizeBytes % 512 != 0 {
                try fail("Disk size out of range.")
            }
        }
        if disks[0].sizeBytes < Self.minimumDiskBytes(for: guest) { try fail("Boot disk too small.") }
        if guest == .macOS && disks.contains(where: { $0.bus == .nvme }) {
            try fail("NVMe needs a Linux guest.")
        }

        if VMConfiguration.validMAC(network.macAddress) == nil { try fail("Invalid MAC address.") }
        switch network.mode {
        case .nat: break
        case .vmnet:
            if (network.networkID ?? "").isEmpty { try fail("No network selected.") }
        case .bridged:
            if (network.bridgeInterface ?? "").isEmpty { try fail("No interface selected.") }
        }

        var sharePaths = Set<String>()
        for share in shares {
            guard share.path.hasPrefix("/") else { try fail("Share path must be absolute.") }
            guard sharePaths.insert(URL(fileURLWithPath: share.path).standardizedFileURL.path)
                .inserted else { try fail("Duplicate share.") }
        }

        if let media = installMedia {
            guard media.path.hasPrefix("/") else { try fail("Media path must be absolute.") }
            switch (guest, media.kind) {
            case (.macOS, .iso): try fail("macOS installs from an IPSW.")
            case (.linux, .ipsw): try fail("Linux installs from an ISO.")
            default: break
            }
        }

        if guest == .macOS {
            if clipboard { try fail("Clipboard needs a Linux guest.") }
            if rosetta { try fail("Rosetta needs a Linux guest.") }
            if nestedVirtualization { try fail("Nested virtualization needs a Linux guest.") }
            if secureBoot { try fail("Secure Boot needs a Linux guest.") }
            if pointer != .trackpad { try fail("macOS uses the trackpad.") }
        }
    }

    // MARK: - Hardware fingerprint

    /// Bump when the configuration builder's device defaults change in a way that alters the
    /// built hardware for an unchanged spec (an added device, a new default). A saved state from
    /// the old build then cold-boots with a notice instead of failing with VZErrorDomain 12.
    public static let deviceDefaultsRevision = 1

    /// Every spec field that shapes the built hardware, plus `deviceDefaultsRevision`.
    ///
    /// Deliberately excluded — they don't reach the VZ configuration: timestamps and the
    /// `adoptViewFields` set (name, notes, view settings, `timeMachineExcluded`).
    struct HardwareKey: Equatable, Encodable {
        let revision: Int
        let guest: Guest
        let cpuCount: Int
        let memoryBytes: UInt64
        let width: Int, height: Int, ppi: Int, hdr: Bool
        let disks: [DiskSpec]
        let media: String?
        let mode: NetworkSpec.Mode, networkID: String?, bridge: String?, mac: String
        let shares: [ShareSpec]
        let audioOutput: Bool, audioInput: Bool, clipboard: Bool, rosetta: Bool
        let nested: Bool, secureBoot: Bool, pointer: PointingDevice
        let identity: Identity
    }

    var hardwareKey: HardwareKey {
        HardwareKey(
            revision: Self.deviceDefaultsRevision, guest: guest, cpuCount: cpuCount,
            memoryBytes: memoryBytes, width: display.widthPixels, height: display.heightPixels,
            ppi: display.pixelsPerInch, hdr: display.hdr, disks: disks,
            media: installMedia.flatMap { $0.kind == .iso && $0.attached ? $0.path : nil },
            // Only the active mode's field is hardware: a stale inactive one (left by switching
            // the NIC away and back) must not read as a change. Nil is omitted from the JSON, so
            // the fingerprints of existing VMs are unchanged.
            mode: network.mode,
            networkID: network.mode == .vmnet ? network.networkID : nil,
            bridge: network.mode == .bridged ? network.bridgeInterface : nil,
            mac: network.macAddress.lowercased(), shares: shares,
            audioOutput: audioOutput, audioInput: audioInput, clipboard: clipboard,
            rosetta: rosetta, nested: nestedVirtualization, secureBoot: secureBoot,
            pointer: pointer, identity: identity)
    }

    /// Copy the fields that never reach the VZ configuration — name, notes, view settings,
    /// `timeMachineExcluded` — leaving `hardwareKey` untouched. The one list of them.
    public mutating func adoptViewFields(from other: MachineSpec) {
        name = other.name
        notes = other.notes
        capturesSystemKeys = other.capturesSystemKeys
        display.autoResize = other.display.autoResize
        timeMachineExcluded = other.timeMachineExcluded
    }

    /// SHA-256 (hex) of `hardwareKey`'s sorted-keys JSON. Stored next to a saved state and in
    /// each live checkpoint; a mismatch at resume means "cold boot", never "attempt the restore".
    public var hardwareFingerprint: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = (try? encoder.encode(hardwareKey)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// The spec a Duplicate starts from: new id, new MAC, new disk ids, a newly minted machine
    /// identifier (S7: a clone must not share identity), fresh timestamps. The hardware model is kept — it
    /// comes from the restore image, not from the instance.
    public func duplicated(name: String) -> MachineSpec {
        MachineSpec(
            name: name, guest: guest, cpuCount: cpuCount, memoryBytes: memoryBytes,
            display: display, disks: disks.map { DiskSpec(sizeBytes: $0.sizeBytes, bus: $0.bus) },
            installMedia: installMedia, network: NetworkSpec(
                mode: network.mode, networkID: network.networkID,
                bridgeInterface: network.bridgeInterface),
            shares: shares, audioOutput: audioOutput, audioInput: audioInput,
            clipboard: clipboard, rosetta: rosetta, nestedVirtualization: nestedVirtualization,
            secureBoot: secureBoot, pointer: pointer, capturesSystemKeys: capturesSystemKeys,
            timeMachineExcluded: timeMachineExcluded,
            identity: Identity(hardwareModel: identity.hardwareModel,
                              machineIdentifier: Self.mintMachineIdentifier(for: guest)),
            notes: notes, created: Date(),
            // The copy carries the source's installed OS, so it counts as booted: a missing
            // disk later must fail loudly.
            firstBootedAt: firstBootedAt, installCompletedAt: installCompletedAt)
    }
}

// MARK: - Secure Boot refusal

extension MachineSpec {
    /// A run shorter than this that printed nothing reads as a firmware refusal.
    public static let secureBootBlockWindow: TimeInterval = 5

    /// Whether a run that just ended looks like Secure Boot refused its loader: a Linux guest
    /// with Secure Boot on, over within `secureBootBlockWindow` of starting, and not one byte
    /// written to the console past where this run began (an unsigned loader is rejected before
    /// it can print). Unknown start time, offset or console size: no claim.
    public func secureBootLikelyBlocked(ranFor: TimeInterval?, consoleOffset: Int64?,
                                        consoleSize: Int64?) -> Bool {
        guard guest == .linux, secureBoot, let ranFor, let consoleOffset, let consoleSize
        else { return false }
        return ranFor >= 0 && ranFor < Self.secureBootBlockWindow && consoleSize <= consoleOffset
    }
}
