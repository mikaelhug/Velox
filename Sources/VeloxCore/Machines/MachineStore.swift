import Foundation

/// One row of the VM list: which bundle, where. Everything else lives in the bundle itself.
public struct MachineEntry: Codable, Sendable, Equatable, Identifiable {
    /// `MachineSpec.id` of the bundle.
    public let id: String
    /// Absolute path of the `.veloxvm` package.
    public var path: String
    public var added: Date

    public init(id: String, path: String, added: Date = Date()) {
        self.id = id
        self.path = path
        self.added = added
    }

    public var bundle: MachineBundle { MachineBundle(url: URL(fileURLWithPath: path, isDirectory: true)) }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        path = try c.decode(String.self, forKey: .path)
        added = try c.decodeIfPresent(Date.self, forKey: .added) ?? Date()
    }
}

/// The persisted VM list (`~/.velox/machines.json`): bundle id → path, in display order.
public struct MachineManifest: Codable, Sendable, Equatable, RevisionedManifest {
    public var version: Int
    /// Bumped on every write, so a caller holding a stale snapshot can tell.
    public var revision: Int
    public var machines: [MachineEntry]

    public static let currentVersion = 1

    public init(version: Int = MachineManifest.currentVersion, revision: Int = 0,
                machines: [MachineEntry] = []) {
        self.version = version
        self.revision = revision
        self.machines = machines
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? Self.currentVersion
        revision = try c.decodeIfPresent(Int.self, forKey: .revision) ?? 0
        machines = try c.decodeIfPresent([MachineEntry].self, forKey: .machines) ?? []
    }

    public func entry(id: String) -> MachineEntry? { machines.first { $0.id == id } }
}

/// A manifest row resolved against the filesystem. A missing bundle is a **"Not found" row,
/// never dropped**: it is usually an unplugged drive, and silently forgetting it would lose the
/// only record of where the VM lives.
public struct MachineListing: Sendable, Equatable, Identifiable {
    public enum Status: Sendable, Equatable {
        case ok(MachineSpec)
        /// The bundle (or its `config.json`) isn't there.
        case notFound
        /// `config.json` is there but doesn't decode.
        case unreadable(String)
        /// The bundle at this path describes a different VM (replaced by hand).
        case mismatched(foundID: String)
    }

    public let entry: MachineEntry
    public let status: Status
    /// `Paths.comparablePath` of the bundle, resolved once when the list loads (off main): the
    /// key every bundle-path match compares (process rows, opened documents), so no match
    /// walks the filesystem from a view body or a discovery on the main thread.
    public let comparablePath: String

    public init(entry: MachineEntry, status: Status, comparablePath: String) {
        self.entry = entry
        self.status = status
        self.comparablePath = comparablePath
    }

    public var id: String { entry.id }
    public var bundle: MachineBundle { entry.bundle }
    public var spec: MachineSpec? {
        if case .ok(let spec) = status { return spec }
        return nil
    }

    /// The VM's name, else the bundle's file name (a row whose config can't be read).
    public var displayName: String {
        spec?.name ?? bundle.url.deletingPathExtension().lastPathComponent
    }
}

/// Bookkeeping for re-reading the VM list: a reload requested while a read is in flight is
/// owed a read that *starts after* the request (a row created just before the request would be
/// missing from the older read). `request()` hands out a ticket; the one loader takes
/// `nextRead()` before each read and `finished(_:)` after it, looping while `nextRead()` is
/// non-nil; an awaiter is done once `satisfied(_:)`. Pure, so `velox-selftest` covers it.
public struct MachineListReloads: Sendable, Equatable {
    public private(set) var requested = 0
    public private(set) var completed = 0

    public init() {}

    /// A new request; its ticket is satisfied by the first read that starts after this.
    public mutating func request() -> Int {
        requested &+= 1
        return requested
    }

    /// The generation a read starting now covers, or nil when every request is served.
    public func nextRead() -> Int? { completed < requested ? requested : nil }

    public mutating func finished(_ generation: Int) { completed = max(completed, generation) }

    public func satisfied(_ ticket: Int) -> Bool { completed >= ticket }
}

/// Reads and writes `machines.json` with the discipline of `RemoteHostStore`/`WorkspaceStore`:
/// every mutation is a read-modify-write under an exclusive `FileLock` (`machines.lock`, not
/// `engine.lock`), on a copy re-read from disk inside the lock, written durably through
/// `JSONManifest` with a `.bak` of the last good copy.
///
/// - **Missing file = empty list** — "no VMs yet" is normal.
/// - **Corrupt file = throw**, never an empty list that would look exactly like "you never
///   made a VM". The user may quarantine it (`quarantineCorruptManifest`): safe here, as it
///   is for hosts, because bundles self-describe and can be re-added.
/// - **Never touches a running VM.** Lifecycle belongs to the caller; deleting goes through
///   the bundle's run lock.
public enum MachineStore {

    // MARK: - Load

    /// The shared load/mutate/quarantine skeleton (`JSONManifest.File`, §10).
    static var file: JSONManifest.File<MachineManifest> {
        JSONManifest.File(url: Paths.machineManifest, lockURL: Paths.machineLock,
                          what: "virtual machine list",
                          unreadable: VeloxError.machineManifestUnreadable,
                          readsCorrectly: .machine("List is fine now. Reload."),
                          empty: { MachineManifest() })
    }

    public static func load() throws -> MachineManifest { try file.load() }

    /// Every entry resolved against its bundle, in manifest order. Reads each `config.json` —
    /// call it on (re)load and after a mutation, not per render.
    public static func listings(_ manifest: MachineManifest) -> [MachineListing] {
        manifest.machines.map { entry in
            let bundle = entry.bundle
            let path = Paths.comparablePath(bundle.url)
            func row(_ status: MachineListing.Status) -> MachineListing {
                MachineListing(entry: entry, status: status, comparablePath: path)
            }
            guard bundle.exists else { return row(.notFound) }
            do {
                let spec = try bundle.loadSpec()
                guard spec.id == entry.id else { return row(.mismatched(foundID: spec.id)) }
                return row(.ok(spec))
            } catch {
                return row(.unreadable(error.localizedDescription))
            }
        }
    }

    /// Move an unreadable `machines.json` aside, returning where it went. **User-initiated
    /// only.** Re-checks under the lock and leaves a file that reads correctly now alone.
    @discardableResult
    public static func quarantineCorruptManifest() throws -> URL { try file.quarantineCorrupt() }

    // MARK: - Mutation

    @discardableResult
    public static func mutate(
        _ body: (inout MachineManifest) throws -> Void
    ) throws -> MachineManifest {
        try file.mutate(validate: validate, body)
    }

    /// List invariants only — unique ids, no two entries on one bundle (path or inode), no
    /// bundle inside another. Never per-bundle existence: a "Not found" row must stay
    /// removable.
    public static func validate(_ manifest: MachineManifest) throws {
        var seen = Set<String>()
        for entry in manifest.machines {
            guard seen.insert(entry.id).inserted else {
                throw VeloxError.machine("Duplicate VM id \(entry.id).")
            }
            guard entry.path.hasPrefix("/") else {
                throw VeloxError.machine("VM path must be absolute.")
            }
        }
        let items = manifest.machines.map {
            (url: URL(fileURLWithPath: $0.path, isDirectory: true), name: $0.id)
        }
        if let hit = PathCollision.first(in: items, nested: true) {
            throw VeloxError.machine("VMs \(hit.first) and \(hit.second) share one bundle.")
        }
    }

    // MARK: - Operations

    /// Create a bundle for `spec` in `directory` (default `~/.velox/machines`) and list it.
    /// A failed registration removes the bundle this call just created. The bundle name skips
    /// every listed VM's path as well as what is on disk (a "Not found" row still holds its
    /// path); `validate`, inside the mutate, stays the final guard against a concurrent writer.
    @discardableResult
    public static func create(_ spec: MachineSpec, in directory: URL? = nil) throws -> MachineBundle {
        // Before anything is written: a VM whose installer vanished since it was picked would
        // be built only to fail its first boot ("Install media not found.").
        if let media = spec.installMedia, media.attached {
            try InstallImage.requireReadable(media.url, kind: media.kind)
        }
        let manifest = try load()
        if manifest.entry(id: spec.id) != nil { throw VeloxError.machine(idTaken) }
        let taken = Set(manifest.machines.map { Paths.comparablePath($0.bundle.url) })
        let bundle = try MachineBundle.create(in: directory ?? Paths.machines, spec: spec,
                                              taken: taken)
        do {
            try mutate { manifest in
                guard manifest.entry(id: spec.id) == nil else { throw VeloxError.machine(idTaken) }
                manifest.machines.append(MachineEntry(id: spec.id, path: bundle.url.path))
            }
        } catch {
            try? FileManager.default.removeItem(at: bundle.url)
            throw error
        }
        return bundle
    }

    // MARK: New VM defaults (pure)

    /// The key two VM names collide on: the DNS label Velox publishes the VM under
    /// (`MachineDNSName.label`, so "Linux" and "linux" collide), else the case-folded name.
    static func nameKey(_ name: String) -> String {
        let clean = MachineSpec.normalized(name)
        return MachineDNSName.label(clean) ?? clean.lowercased()
    }

    /// Whether `name` collides with one of `names` (`nameKey`). Advisory: two VMs may share a
    /// name, but the later one then answers DNS only by its id.
    public static func isNameInUse(_ name: String, among names: some Sequence<String>) -> Bool {
        let key = nameKey(name)
        return names.contains { nameKey($0) == key }
    }

    /// `base`, or the first of `base 2`, `base 3`, … that collides with none of `names`
    /// (`nameKey`), within `MachineSpec.maxNameLength`. The New VM sheet's default name.
    public static func unusedName(_ base: String, among names: some Sequence<String>) -> String {
        let keys = Set(names.map(nameKey))
        let clean = MachineSpec.normalized(base)
        guard keys.contains(nameKey(clean)) else { return clean }
        var n = 2
        while true {
            let suffix = " \(n)"
            let stem = String(clean.prefix(MachineSpec.maxNameLength - suffix.count))
                .trimmingCharacters(in: .whitespaces)
            let candidate = stem + suffix
            if !keys.contains(nameKey(candidate)) { return candidate }
            n += 1
        }
    }

    /// Whether a new disk of `diskBytes` leaves under 1 GiB of the `freeBytes` its volume has.
    /// Advisory only — the disk is sparse, so creating it costs nearly nothing; filling it
    /// is what would run the volume out.
    public static func isFreeSpaceLow(freeBytes: Int64, diskBytes: UInt64) -> Bool {
        let needed = Int64(clamping: diskBytes).addingReportingOverflow(1 << 30)
        return needed.overflow || freeBytes < needed.partialValue
    }

    /// The refusal for a bundle that is already a row.
    public static let alreadyListed = "Already in the list."
    /// The refusal for a different bundle carrying a listed VM's id.
    static let idTaken = "A VM with this id exists."

    /// `bundle`'s spec, refusing one that describes another VM (a folder replaced by hand).
    static func loadSpec(of bundle: MachineBundle, expecting id: String) throws -> MachineSpec {
        let spec = try bundle.loadSpec()
        guard spec.id == id else { throw VeloxError.machine("That bundle is a different VM.") }
        return spec
    }

    /// List an existing bundle (Open… / drag-in / re-add after quarantine). Returns its spec.
    /// `spec` is the bundle's already-validated spec, to skip a second decode.
    @discardableResult
    public static func register(bundleAt url: URL, spec loaded: MachineSpec? = nil) throws -> MachineSpec {
        let bundle = MachineBundle(url: url)
        let spec = try loaded ?? bundle.validatedSpec()
        try mutate { manifest in
            if let existing = manifest.entry(id: spec.id) {
                let same = Paths.comparablePath(existing.bundle.url)
                    == Paths.comparablePath(bundle.url)
                throw VeloxError.machine(same ? alreadyListed : idTaken)
            }
            manifest.machines.append(MachineEntry(id: spec.id, path: bundle.url.path))
        }
        return spec
    }

    /// Drop the row. The bundle is left exactly where it is.
    @discardableResult
    public static func remove(id: String) throws -> MachineManifest {
        try mutate { manifest in
            guard manifest.entry(id: id) != nil else { throw VeloxError.machine("VM not found.") }
            manifest.machines.removeAll { $0.id == id }
        }
    }

    /// Trash the bundle (`MachineBundle.trash`, under its run lock), drop the row and free its
    /// vmnet reservation. A missing bundle just drops the row. Refuses a bundle that now
    /// describes another VM, or is unreadable (`loadSpec(of:expecting:)`); those rows stay
    /// removable.
    @discardableResult
    public static func delete(id: String) throws -> URL? {
        guard let entry = try load().entry(id: id) else { throw VeloxError.machine("VM not found.") }
        let bundle = entry.bundle
        var trashed: URL?
        var network: MachineSpec.NetworkSpec?
        if FileManager.default.fileExists(atPath: bundle.url.path) {
            let spec = try loadSpec(of: bundle, expecting: id)
            trashed = try bundle.trash(name: spec.name)
            network = spec.network
        }
        try remove(id: id)
        // Delete frees the vmnet IP reservation (Remove from List keeps it). A bundle put back
        // from the Trash and re-added gets one again at its next start.
        if let network, network.mode == .vmnet, let networkID = network.networkID {
            try? MachineNetworkStore.releaseReservation(networkID: networkID, mac: network.macAddress)
        }
        return trashed
    }

    /// Repoint a row after the bundle moved (relocate, or the user found it elsewhere). The
    /// bundle at `url` must describe the same VM.
    public static func updatePath(id: String, to url: URL) throws {
        let bundle = MachineBundle(url: url)
        _ = try loadSpec(of: bundle, expecting: id)
        try mutate { manifest in
            guard let i = manifest.machines.firstIndex(where: { $0.id == id }) else {
                throw VeloxError.machine("VM not found.")
            }
            manifest.machines[i].path = bundle.url.path
        }
    }
}

/// The installer a new VM boots from: an `.iso` (or raw `.img`) for Linux, an `.ipsw` for
/// macOS. Checked when it is picked or dropped (off main — a few KB read), so the New VM sheet
/// refuses an image this Mac can't boot instead of building a VM that never installs.
public enum InstallImage {

    /// "ISO not found." / "IPSW not found." Short (§13).
    public static func notFound(_ kind: MachineSpec.InstallMedia.Kind) -> String {
        kind == .ipsw ? "IPSW not found." : "ISO not found."
    }
    public static let notISO = "Not an ISO image."
    public static let notArm64 = "Not an Arm64 ISO."
    public static let notIPSW = "Not an IPSW file."

    /// Throw `notFound(kind)` unless `url` is a readable regular file — the last check before
    /// a VM is built from it.
    public static func requireReadable(_ url: URL, kind: MachineSpec.InstallMedia.Kind) throws {
        var st = stat()
        guard stat(url.path, &st) == 0, st.st_mode & S_IFMT == S_IFREG,
              access(url.path, R_OK) == 0 else {
            throw VeloxError.machine(notFound(kind))
        }
    }

    /// Why `url` can't install a VM on this Mac, or nil. An ISO must carry an ISO 9660 volume
    /// descriptor (`CD001` at byte 0x8001; a raw `.img` may be a GPT/MBR disk instead) and must
    /// not be built for another CPU: an `EFI/BOOT` folder without `BOOTAA64.EFI`, or — when the
    /// image has no such folder — a file name that says `amd64`/`x86_64`. An IPSW must be a zip.
    public static func problem(at url: URL, kind: MachineSpec.InstallMedia.Kind) -> String? {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return notFound(kind) }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { return notFound(kind) }

        if kind == .ipsw {
            return read(fd, 4, at: 0) == Data([0x50, 0x4B, 0x03, 0x04]) ? nil : notIPSW
        }
        if read(fd, 5, at: 0x8001) == Data("CD001".utf8) {
            switch ISO9660.efiBootArchitecture(fd) {
            case .arm64: return nil
            case .other: return notArm64
            case .unknown: return nameSaysOtherCPU(url) ? notArm64 : nil
            }
        }
        // A raw disk image (`.img`): a GPT header or an MBR boot signature.
        if url.pathExtension.lowercased() == "img",
           read(fd, 8, at: 512) == Data("EFI PART".utf8)
            || read(fd, 8, at: 4096) == Data("EFI PART".utf8)
            || read(fd, 2, at: 510) == Data([0x55, 0xAA]) {
            return nameSaysOtherCPU(url) ? notArm64 : nil
        }
        return notISO
    }

    /// The file name names another CPU (and not Arm64 too).
    public static func nameSaysOtherCPU(_ url: URL) -> Bool {
        let name = url.lastPathComponent.lowercased()
        if ["arm64", "aarch64"].contains(where: name.contains) { return false }
        return ["amd64", "x86_64", "x86-64", "i386", "i686"].contains(where: name.contains)
    }

    static func read(_ fd: Int32, _ count: Int, at offset: off_t) -> Data? {
        var data = Data(count: count)
        let n = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress, count, offset) }
        return n == count ? data : nil
    }

    /// Just enough ISO 9660 to list `/EFI/BOOT` in the primary volume's directory tree.
    enum ISO9660 {
        enum Architecture { case arm64, other, unknown }

        struct Record { let name: String; let extent: UInt32; let size: UInt32; let isDirectory: Bool }

        /// Which UEFI loaders `/EFI/BOOT` holds: `BOOTAA64.EFI` → Arm64; only another CPU's
        /// (`BOOTX64.EFI`, `BOOTIA32.EFI`, …) → other; no such folder (El Torito only) → unknown.
        static func efiBootArchitecture(_ fd: Int32) -> Architecture {
            guard let pvd = InstallImage.read(fd, 2048, at: 0x8000), pvd[0] == 1 else { return .unknown }
            let blockSize = Int(le16(pvd, 128))
            guard blockSize >= 512, let root = record(in: pvd, at: 156) else { return .unknown }
            var dir = root
            for component in ["EFI", "BOOT"] {
                guard let next = list(fd, dir, blockSize: blockSize)
                    .first(where: { $0.isDirectory && $0.name == component }) else { return .unknown }
                dir = next
            }
            let loaders = list(fd, dir, blockSize: blockSize)
                .filter { !$0.isDirectory && $0.name.hasPrefix("BOOT") && $0.name.hasSuffix(".EFI") }
                .map(\.name)
            if loaders.contains("BOOTAA64.EFI") { return .arm64 }
            return loaders.isEmpty ? .unknown : .other
        }

        /// A directory's records (no `.`/`..`), at most 256 KiB of it.
        static func list(_ fd: Int32, _ dir: Record, blockSize: Int) -> [Record] {
            let size = min(Int(dir.size), 256 << 10)
            guard size > 0, let data = InstallImage.read(fd, size, at: off_t(dir.extent) * off_t(blockSize))
            else { return [] }
            var records: [Record] = []
            var pos = 0
            while pos < data.count {
                let length = Int(data[pos])
                if length == 0 {
                    // Records never straddle a block: the rest of this one is padding.
                    pos = (pos / blockSize + 1) * blockSize
                    continue
                }
                if let r = record(in: data, at: pos), r.name != "\u{0}", r.name != "\u{1}" {
                    records.append(r)
                }
                pos += length
            }
            return records
        }

        /// The directory record at `pos`: extent, size, directory flag, and its name upper-cased
        /// without the `;1` version or a trailing dot.
        static func record(in data: Data, at pos: Int) -> Record? {
            guard pos + 33 <= data.count else { return nil }
            let length = Int(data[pos]), nameLength = Int(data[pos + 32])
            guard length >= 33 + nameLength, pos + 33 + nameLength <= data.count else { return nil }
            let raw = data.subdata(in: (pos + 33)..<(pos + 33 + nameLength))
            var name = String(decoding: raw, as: UTF8.self).uppercased()
            if let semi = name.firstIndex(of: ";") { name = String(name[..<semi]) }
            if name.hasSuffix("."), name.count > 1 { name.removeLast() }
            return Record(name: name, extent: le32(data, pos + 2), size: le32(data, pos + 10),
                          isDirectory: data[pos + 25] & 0x02 != 0)
        }

        static func le16(_ d: Data, _ i: Int) -> UInt16 {
            UInt16(d[d.startIndex + i]) | UInt16(d[d.startIndex + i + 1]) << 8
        }
        static func le32(_ d: Data, _ i: Int) -> UInt32 {
            (0..<4).reduce(UInt32(0)) { $0 | UInt32(d[d.startIndex + i + $1]) << (8 * $1) }
        }
    }
}
