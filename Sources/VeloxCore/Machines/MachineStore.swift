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
    /// A failed registration removes the bundle this call just created.
    @discardableResult
    public static func create(_ spec: MachineSpec, in directory: URL? = nil) throws -> MachineBundle {
        if try load().entry(id: spec.id) != nil { throw VeloxError.machine(idTaken) }
        let bundle = try MachineBundle.create(in: directory ?? Paths.machines, spec: spec)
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
