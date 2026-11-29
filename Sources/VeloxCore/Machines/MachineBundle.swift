import Foundation

/// One VM on disk: a `<name>.veloxvm` package (a folder Finder shows as one file).
///
/// **The only path builder for a bundle** — every other file names a bundle's contents through
/// these properties, never by appending components itself (the `Workspace.dataDiskURL` rule,
/// CLAUDE.md §11). Layout:
///
/// ```
/// Name.veloxvm/
///   config.json            MachineSpec
///   Disks/<disk-id>.img    raw sparse images, attached .cached + .fsync (§7)
///   AuxiliaryStorage       macOS guests: VZMacAuxiliaryStorage
///   NVRAM                  Linux guests: VZEFIVariableStore
///   Suspended.vzvmsave     saved state (Suspend), + Suspended.fingerprint
///   Suspended-saving.vzvmsave  a Suspend still writing; published by rename
///   Checkpoints/<id>/      one clone set per checkpoint
///   Checkpoints/<id>.tmp/  a checkpoint still being taken; swept on open
///   Checkpoints/.lock      held around checkpoint rename, delete, revert journal and Move
///   Revert.journal         an in-flight revert, completed on next open
///   Media.json             hot-plugged media to re-attach after a restore (S2)
///   run.lock               held start → confirmed stop
///   config.lock            held around each `updateSpec` read-modify-write
///   console.log            Linux virtio console
///   Thumbnail.png
/// ```
///
/// A bundle self-describes (its `config.json` carries the id), so a bundle dropped from the
/// manifest can always be re-added.
public struct MachineBundle: Sendable, Equatable, Hashable {
    public static let pathExtension = "veloxvm"

    public let url: URL

    public init(url: URL) {
        self.url = url.standardizedFileURL
    }

    // MARK: - Contents

    public var configURL: URL { url.appendingPathComponent("config.json") }
    public var disksDirectory: URL { url.appendingPathComponent("Disks", isDirectory: true) }
    public func diskURL(_ disk: MachineSpec.DiskSpec) -> URL { diskURL(id: disk.id) }
    public func diskURL(id: String) -> URL { disksDirectory.appendingPathComponent("\(id).img") }
    public var auxiliaryStorageURL: URL { url.appendingPathComponent("AuxiliaryStorage") }
    public var nvramURL: URL { url.appendingPathComponent("NVRAM") }
    public var savedStateURL: URL { url.appendingPathComponent("Suspended.vzvmsave") }
    /// `MachineSpec.hardwareFingerprint` at the time of the save: a resume onto other hardware
    /// is refused and the state discarded.
    public var savedStateFingerprintURL: URL { url.appendingPathComponent("Suspended.fingerprint") }
    /// Where `saveMachineStateTo` writes during a Suspend. `MachineSnapshots.commitSavedState`
    /// publishes it as `savedStateURL` only once it is complete and fingerprinted, so a crash
    /// mid-save never leaves a torn `Suspended.vzvmsave` that a resume would trust.
    public var savedStateStagingURL: URL { url.appendingPathComponent("Suspended-saving.vzvmsave") }
    public var checkpointsDirectory: URL {
        url.appendingPathComponent("Checkpoints", isDirectory: true)
    }
    public func checkpointDirectory(id: String) -> URL {
        checkpointsDirectory.appendingPathComponent(id, isDirectory: true)
    }
    /// A checkpoint still being taken. Never listed; swept on open.
    func stagingCheckpointDirectory(id: String) -> URL {
        checkpointsDirectory.appendingPathComponent("\(id).tmp", isDirectory: true)
    }
    /// `MachineSnapshots.checkpointsLock`. Not a valid checkpoint id, so `list` and the sweep
    /// never see it.
    var checkpointsLockURL: URL { checkpointsDirectory.appendingPathComponent(".lock") }
    public var revertJournalURL: URL { url.appendingPathComponent("Revert.journal") }
    public var hotPluggedMediaURL: URL { url.appendingPathComponent("Media.json") }
    public var runLockURL: URL { url.appendingPathComponent("run.lock") }
    var configLockURL: URL { url.appendingPathComponent("config.lock") }
    public var consoleLogURL: URL { url.appendingPathComponent("console.log") }
    public var thumbnailURL: URL { url.appendingPathComponent("Thumbnail.png") }

    public var exists: Bool {
        FileManager.default.fileExists(atPath: configURL.path)
    }

    public var hasSavedState: Bool {
        FileManager.default.fileExists(atPath: savedStateURL.path)
    }

    // MARK: - Naming

    /// `name` made safe as a file name: no `/` or `:`, no leading dot, at most `MachineSpec.maxNameLength` characters.
    public static func fileName(for name: String) -> String {
        var clean = MachineSpec.normalized(name)
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        while clean.hasPrefix(".") { clean.removeFirst() }
        clean = String(clean.prefix(MachineSpec.maxNameLength)).trimmingCharacters(in: .whitespaces)
        return clean.isEmpty ? "Virtual Machine" : clean
    }

    /// The first free `<name>.veloxvm` in `directory` (`Name 2.veloxvm`, … on a clash).
    /// `taken`: `Paths.comparablePath`s also counted as used — see `availableURL(fileName:…)`.
    public static func availableURL(for name: String, in directory: URL,
                                    taken: Set<String> = []) -> URL {
        availableURL(fileName: fileName(for: name), in: directory, taken: taken)
    }

    /// The first free `<fileName>.veloxvm` in `directory` (`<fileName> 2.veloxvm`, … on a
    /// clash). `fileName` is used as given (already safe, without the `.veloxvm` extension) —
    /// e.g. an existing bundle's name when relocating it.
    ///
    /// A candidate is used if it exists on disk **or** its `Paths.comparablePath` is in
    /// `taken` — the listed VMs' paths. A "Not found" row (an unplugged drive, a bundle moved
    /// by hand) still holds its path, so a free-on-disk name can collide with it and
    /// `MachineStore.validate` would refuse the registration after the bundle was built.
    public static func availableURL(fileName base: String, in directory: URL,
                                    taken: Set<String> = []) -> URL {
        let fm = FileManager.default
        func used(_ url: URL) -> Bool {
            fm.fileExists(atPath: url.path)
                || (!taken.isEmpty && taken.contains(Paths.comparablePath(url)))
        }
        var candidate = directory.appendingPathComponent("\(base).\(pathExtension)", isDirectory: true)
        var n = 2
        while used(candidate) {
            candidate = directory.appendingPathComponent("\(base) \(n).\(pathExtension)",
                                                         isDirectory: true)
            n += 1
        }
        return candidate.standardizedFileURL
    }

    /// Whether `stem` is a name `availableURL(fileName: base, …)` can produce: `base` itself
    /// or `"<base> N"` for N ≥ 2.
    public static func isAvailableURLVariant(_ stem: String, of base: String) -> Bool {
        if stem == base { return true }
        guard stem.hasPrefix(base + " ") else { return false }
        let n = stem.dropFirst(base.count + 1)
        return !n.isEmpty && n.allSatisfy { ("0"..."9").contains($0) } && (Int(n) ?? 0) >= 2
    }

    /// Refuse a URL that isn't a `.veloxvm` package.
    func requirePackageExtension() throws {
        guard url.pathExtension == Self.pathExtension else {
            throw VeloxError.machine("Not a .veloxvm bundle.")
        }
    }

    /// The spec of a bundle being opened from outside the list (Add Existing, register):
    /// a `.veloxvm` package whose `config.json` decodes and carries a valid id.
    public func validatedSpec() throws -> MachineSpec {
        try requirePackageExtension()
        let spec = try loadSpec()
        guard ShortID.isValid(spec.id) else { throw VeloxError.machine("Invalid VM id.") }
        return spec
    }

    // MARK: - Lifecycle

    /// Create a new bundle for `spec` in `directory`: the package folder, `Disks/` with one
    /// blank raw sparse image per disk (`Storage.createBlankDisk` — the only way a Velox disk is
    /// born, never ASIF), then `config.json`. A failure removes the folder this call created —
    /// and only that folder. `taken`: the listed VMs' comparable paths (`availableURL`).
    public static func create(in directory: URL, spec: MachineSpec,
                              taken: Set<String> = []) throws -> MachineBundle {
        try spec.validate()
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let bundle = MachineBundle(url: availableURL(for: spec.name, in: directory, taken: taken))
        // No intermediate directories: the bundle folder must be new, so a failure can remove it.
        try fm.createDirectory(at: bundle.url, withIntermediateDirectories: false)
        do {
            try fm.createDirectory(at: bundle.disksDirectory, withIntermediateDirectories: false)
            for disk in spec.disks {
                try Storage.createBlankDisk(at: bundle.diskURL(disk), bytes: disk.sizeBytes)
            }
            try bundle.saveSpec(spec)
            if spec.timeMachineExcluded { bundle.setTimeMachineExcluded(true) }
        } catch {
            try? fm.removeItem(at: bundle.url)
            throw error
        }
        return bundle
    }

    public func loadSpec() throws -> MachineSpec {
        let data: Data
        do { data = try Data(contentsOf: configURL) }
        catch {
            Log.warn("VM settings unreadable at \(configURL.path): \(error.localizedDescription)")
            throw VeloxError.machine("Can't read VM settings.")
        }
        do { return try JSONManifest.decoder.decode(MachineSpec.self, from: data) }
        catch {
            Log.warn("VM settings damaged at \(configURL.path): \(error)")
            throw VeloxError.machine("VM settings are damaged.")
        }
    }

    /// Durable write (tmp → fsync → rename → dir fsync), shared with every manifest (§10).
    /// Replaces the whole spec: only for a writer that owns the bundle outright (holds the run
    /// lock with the VM off, or just created it). Anything that may write while the VM runs —
    /// its own session, a settings toggle — uses `updateSpec`, so neither reverts the other.
    public func saveSpec(_ spec: MachineSpec) throws {
        try JSONManifest.writeDurably(spec, to: configURL)
    }

    /// Read-modify-write `config.json` under `config.lock`: re-read, apply `change`, write
    /// durably (skipped when nothing changed). Returns the spec as written. The one way to
    /// change a spec while its VM may be running: each writer touches only its own fields,
    /// so a running session's bookkeeping and a Time Machine toggle never undo each other.
    @discardableResult
    public func updateSpec(_ change: (inout MachineSpec) throws -> Void) throws -> MachineSpec {
        let lock = try FileLock(at: configLockURL, what: "VM settings")
        defer { lock.release() }
        let current = try loadSpec()
        var edited = current
        try change(&edited)
        if edited != current { try saveSpec(edited) }
        return edited
    }

    /// Hold the bundle's run lock from start to confirmed stop. Every disk or checkpoint
    /// mutation requires it free (§11: never mutate an open disk). Throws
    /// `.machineInUse(name)` when another holder has it.
    public func acquireRunLock(name: String) throws -> InstanceLock {
        try InstanceLock(at: runLockURL, busy: .machineInUse(name))
    }

    /// True when some process (this one included) holds the run lock. **Status only**
    /// (`InstanceLock.isHeld`): a read-only listing can never make a real start fail. Never
    /// gate a mutation on it — hold `acquireRunLock` across the mutation, as `trash` does.
    public var isRunLocked: Bool { InstanceLock.isHeld(at: runLockURL) }

    /// Move the `.veloxvm` package — and nothing else — to the Trash. Never its parent: a bundle
    /// lives in whatever folder the user picked, routinely `~/Documents` or a drive root.
    /// Refuses while the run lock is held — and holds it across the move, so no VM can start
    /// from the bundle between the check and the trash (no probe race).
    @discardableResult
    public func trash(name: String) throws -> URL? {
        try requirePackageExtension()
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        // The lock fd stays valid while its file moves with the package; released on return.
        let lock = try acquireRunLock(name: name)
        defer { lock.release() }
        var resulting: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &resulting)
        return resulting as URL?
    }

    /// Exclude (or include) the whole package from Time Machine backups. Sticky attribute on the
    /// folder, so it follows the bundle when moved.
    public func setTimeMachineExcluded(_ excluded: Bool) {
        Storage.setExcludedFromBackup(url, excluded)
    }
}
