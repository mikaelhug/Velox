import Foundation

/// File-level operations on a Velox VM's bundle that the GUI's settings, context menus and
/// "Add…" panel drive: **Duplicate**, **Relocate**, **add / grow / remove a disk**, **Time Machine
/// exclusion**, and **Add Existing** (open a `.veloxvm`). Delete is `MachineStore.delete(id:)`
/// (moves only the package to the Trash, under the run lock) — not repeated here (§10).
///
/// Rules every operation keeps (CLAUDE.md §7, §10, §11):
/// - **Never mutate an open disk.** Each operation that reads or writes disks holds the bundle's
///   `run.lock` (`MachineBundle.acquireRunLock`) for its whole duration, so a VM can't start from
///   the bundle mid-operation, and a running VM makes it throw `.machineInUse(name)`. The caller
///   checks `MachineCapabilities` first for the menu state; the lock is the real guard.
/// - **One copy mechanism.** Every byte copied goes through `Storage.cloneDataDisk` —
///   `clonefile(2)` on one APFS volume, the hole-aware sparse copy otherwise. Disks are born
///   only by `Storage.createBlankDisk` and grown only by `Storage.growDisk` (raw, never ASIF).
/// - **The saved-state invariant** (`MachineSnapshots`). A saved state matches exactly one set of
///   disk bytes and one hardware identity, so any disk edit or identity change deletes it first
///   (`MachineSnapshots.discardSavedState`), and only when
///   the caller passes `discardingSavedState: true` (the user confirmed "Discards the
///   suspended state."). Duplicate refuses a suspended VM outright (S7).
/// - **Failures clean up only what the call created.**
///
/// All calls are synchronous file I/O (a cross-volume copy can take minutes): run them off the
/// main actor. `progress` is called from the calling thread with 0…1.
public enum MachineOperations {

    public typealias Progress = @Sendable (Double) -> Void

    // MARK: - Duplicate

    /// The default name for a copy: `"<name> Copy"`, trimmed to `MachineSpec.maxNameLength`.
    public static func duplicateName(for name: String) -> String {
        let suffix = " Copy"
        let base = MachineSpec.normalized(name)
        return String(base.prefix(MachineSpec.maxNameLength - suffix.count)).trimmingCharacters(in: .whitespaces) + suffix
    }

    /// True when Duplicate into `directory` (default: next to the source) is instant and free:
    /// same volume and that volume clones (APFS). False means a full copy of the used bytes —
    /// the GUI should say so before starting.
    public static func duplicateIsInstant(id: String, in directory: URL? = nil) throws -> Bool {
        let (bundle, _) = try resolve(id)
        return isInstantCopy(from: bundle.url, into: directory ?? bundle.url.deletingLastPathComponent())
    }

    /// A copy of `src` into `directory` is an APFS clone: same volume, and that volume clones.
    static func isInstantCopy(from src: URL, into directory: URL) -> Bool {
        Storage.isSameVolume(src, directory: directory) && Storage.volumeSupportsCloning(directory)
    }

    /// Duplicate a **stopped** VM into a new bundle and list it right after the source.
    ///
    /// The copy gets a new VM id, a new MAC, new disk ids and a newly minted machine identifier
    /// (`VZGenericMachineIdentifier` / `VZMacMachineIdentifier`) — `MachineSpec.duplicated` —
    /// so both can run at once without a DHCP or identity clash (S7). The hardware model is
    /// kept (it comes from the restore image). Copied: disks, macOS auxiliary storage, Linux
    /// NVRAM, the thumbnail. Not copied: checkpoints, a saved state (refused), logs, locks.
    ///
    /// - Parameters:
    ///   - name: the copy's name; default `duplicateName(for:)`, made unused among the listed
    ///     VMs (`MachineStore.unusedName`: "Ubuntu Copy 2" beside "Ubuntu Copy").
    ///   - directory: where the copy goes; default the source's folder.
    /// - Returns: the new bundle (already in the manifest).
    /// - Throws: `.machineInUse` while it runs; "Resume and shut down first." when suspended;
    ///   "Not enough disk space." when a cross-volume copy won't fit.
    @discardableResult
    public static func duplicate(id: String, name: String? = nil, in directory: URL? = nil,
                                 progress: Progress? = nil) throws -> MachineBundle {
        let (source, spec) = try resolve(id)
        let lock = try source.acquireRunLock(name: spec.name)
        defer { lock.release() }
        guard !source.hasSavedState else { throw VeloxError.machine("Resume and shut down first.") }
        try MachineSnapshots.refusePendingRevert(source)

        let manifest = try MachineStore.load()
        let copy = spec.duplicated(name: name ?? MachineStore.unusedName(
            duplicateName(for: spec.name), among: listedNames(manifest)))
        try copy.validate()

        // (source file, destination file) pairs, disks first.
        let fm = FileManager.default
        let dir = (directory ?? source.url.deletingLastPathComponent()).standardizedFileURL
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        // Skip every listed path, not only what is on disk: a "Not found" row still holds its
        // path, and `MachineStore.validate` (the final guard) would refuse the row after the copy.
        let target = MachineBundle(url: MachineBundle.availableURL(
            for: copy.name, in: dir, taken: listedPaths(manifest)))

        var files: [(URL, URL)] = []
        for (old, new) in zip(spec.disks, copy.disks) {
            let src = source.diskURL(old)
            guard fm.fileExists(atPath: src.path) else { throw VeloxError.machineDiskMissing(src) }
            files.append((src, target.diskURL(new)))
        }
        for (src, dst) in [(source.auxiliaryStorageURL, target.auxiliaryStorageURL),
                           (source.nvramURL, target.nvramURL)]
        where fm.fileExists(atPath: src.path) {
            files.append((src, dst))
        }

        if !isInstantCopy(from: source.url, into: dir) {
            try requireRoom(for: files.map(\.0), at: dir)
        }

        // A new folder only (no intermediates), so a failure removes exactly what we made.
        try fm.createDirectory(at: target.url, withIntermediateDirectories: false)
        do {
            try fm.createDirectory(at: target.disksDirectory, withIntermediateDirectories: false)
            try copyFiles(files, progress: progress)
            MachineSnapshots.copyThumbnail(from: source.thumbnailURL, to: target.thumbnailURL)
            try target.saveSpec(copy)
            target.setTimeMachineExcluded(copy.timeMachineExcluded)
            Storage.fsyncDirectory(dir)
            try MachineStore.mutate { manifest in
                guard manifest.entry(id: copy.id) == nil else {
                    throw VeloxError.machine(MachineStore.idTaken)
                }
                let entry = MachineEntry(id: copy.id, path: target.url.path)
                if let i = manifest.machines.firstIndex(where: { $0.id == id }) {
                    manifest.machines.insert(entry, at: i + 1)
                } else {
                    manifest.machines.append(entry)
                }
            }
        } catch {
            try? fm.removeItem(at: target.url)
            throw error
        }
        progress?(1)
        Log.info("machines: duplicated \(spec.id) → \(copy.id) at \(target.url.path)")
        return target
    }

    // MARK: - Relocate

    /// What a relocation to a folder would cost, for the GUI to show before it starts.
    public struct RelocationPreflight: Sendable, Equatable {
        /// Same volume: an instant rename that needs no space.
        public let sameVolume: Bool
        /// Bytes a copy writes (0 for a rename): allocated bytes on a volume with sparse files,
        /// logical sizes on one without (FAT32, exFAT, HFS+). Checkpoint clones lose their
        /// sharing on another volume, so this can exceed what the bundle uses now.
        public let bytesNeeded: Int64
        /// Free space on the destination volume.
        public let bytesAvailable: Int64
        /// A file of the bundle is larger than the destination volume's largest file (FAT32).
        public let fileTooLarge: Bool

        public init(sameVolume: Bool, bytesNeeded: Int64, bytesAvailable: Int64,
                    fileTooLarge: Bool = false) {
            self.sameVolume = sameVolume
            self.bytesNeeded = bytesNeeded
            self.bytesAvailable = bytesAvailable
            self.fileTooLarge = fileTooLarge
        }

        public var fits: Bool { problem == nil }

        /// Why the copy can't run, or nil. Short (§13).
        public var problem: String? {
            if sameVolume { return nil }
            if fileTooLarge { return MachineOperations.driveCantHoldDisks }
            return bytesNeeded <= bytesAvailable ? nil : MachineOperations.notEnoughSpace
        }
    }

    public static func relocationPreflight(id: String, to directory: URL) throws -> RelocationPreflight {
        let (bundle, _) = try resolve(id)
        let dir = directory.standardizedFileURL
        let same = Storage.isSameVolume(bundle.url, directory: dir)
        guard !same else {
            return RelocationPreflight(sameVolume: true, bytesNeeded: 0,
                                       bytesAvailable: Storage.volumeFreeBytes(at: dir))
        }
        let cost = copyCost(treeFiles(bundle.url).map { bundle.url.appendingPathComponent($0) },
                            limits: Storage.volumeFileLimits(at: dir))
        return RelocationPreflight(sameVolume: false, bytesNeeded: cost.bytes,
                                   bytesAvailable: Storage.volumeFreeBytes(at: dir),
                                   fileTooLarge: cost.fileTooLarge)
    }

    /// Move a **powered-off** VM's whole bundle into `directory` (checkpoints and a saved
    /// state travel with it; a saved state is bound to the identity, not the path) and repoint
    /// its manifest row. Holds the run lock and `config.lock` throughout, and the checkpoints
    /// lock across a copy.
    ///
    /// Same volume: one `rename(2)`. Another volume: a sparse copy into a hidden
    /// `.<name>.veloxvm.tmp` folder, fsynced, renamed into place, the row repointed — and only
    /// then the source removed, so a crash at any point leaves at least one complete bundle
    /// the row (or Add Existing) can reach.
    ///
    /// - Parameter forceCopy: take the copy path even on one volume (selftest).
    /// - Returns: the bundle at its new location. Callers holding the old `MachineBundle`
    ///   must re-resolve.
    @discardableResult
    public static func relocate(id: String, to directory: URL, forceCopy: Bool = false,
                                progress: Progress? = nil) throws -> MachineBundle {
        let (bundle, resolved) = try resolve(id)
        let fm = FileManager.default
        let dir = directory.standardizedFileURL
        let srcParent = Paths.comparablePath(bundle.url.deletingLastPathComponent())
        if Paths.comparablePath(dir) == srcParent { return bundle }
        let srcPath = Paths.comparablePath(bundle.url)
        let dirPath = Paths.comparablePath(dir)
        guard dirPath != srcPath, !dirPath.hasPrefix(srcPath + "/") else {
            throw VeloxError.machine("Can't move a VM into itself.")
        }

        let lock = try bundle.acquireRunLock(name: resolved.name)
        defer { lock.release() }
        // config.lock too, across copy, repoint and remove: a settings edit or Time Machine
        // toggle (`updateSpec`, allowed without the run lock) made mid-copy would otherwise
        // land in the source's config.json and be deleted with it. A writer waits its bounded
        // 5 s and then fails visibly instead.
        let configLock = try FileLock(at: bundle.configLockURL, what: "VM settings")
        defer { configLock.release() }
        let spec = try bundle.loadSpec()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        // Every other listed path counts as taken (a "Not found" row may hold the free-on-disk
        // name): finding that out at `updatePath`'s validate would throw away a full copy.
        let others = try MachineStore.load().machines.filter { $0.id != id }
        let target = MachineBundle(url: MachineBundle.availableURL(
            fileName: bundle.url.deletingPathExtension().lastPathComponent, in: dir,
            taken: Set(others.map { Paths.comparablePath($0.bundle.url) })))

        if Storage.isSameVolume(bundle.url, directory: dir) && !forceCopy {
            guard rename(bundle.url.path, target.url.path) == 0 else {
                throw VeloxError.machine("Couldn't move: \(Storage.errnoText()).")
            }
            Storage.fsyncDirectory(dir)
            Storage.fsyncDirectory(bundle.url.deletingLastPathComponent())
            do {
                try MachineStore.updatePath(id: id, to: target.url)
            } catch {
                _ = rename(target.url.path, bundle.url.path)
                throw error
            }
            progress?(1)
            Log.info("machines: moved \(id) → \(target.url.path)")
            return target
        }

        // And the checkpoints lock until the source is gone: a checkpoint rename or delete
        // (allowed without the run lock) made mid-copy would be lost or resurrected.
        let checkpointsLock = try MachineSnapshots.checkpointsLock(bundle)
        defer { checkpointsLock.release() }
        let files = treeFiles(bundle.url)
        try requireRoom(for: files.map { bundle.url.appendingPathComponent($0) }, at: dir)
        let staging = dir.appendingPathComponent(".\(target.url.lastPathComponent).tmp",
                                                 isDirectory: true)
        try? fm.removeItem(at: staging)
        do {
            try copyTree(from: bundle.url, to: staging, files: files, progress: progress)
            guard rename(staging.path, target.url.path) == 0 else {
                throw VeloxError.machine("Couldn't move: \(Storage.errnoText()).")
            }
            Storage.fsyncDirectory(dir)
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
        // A file-by-file copy drops the sticky exclusion attribute; re-apply from the spec.
        target.setTimeMachineExcluded(spec.timeMachineExcluded)
        do {
            try MachineStore.updatePath(id: id, to: target.url)
        } catch {
            try? fm.removeItem(at: target.url)
            throw error
        }
        // The new copy is complete and listed; the source is now redundant. Still under its
        // run lock, so nothing can start from it while it goes.
        do { try fm.removeItem(at: bundle.url) }
        catch { Log.warn("machines: moved \(id), but couldn't remove \(bundle.url.path): \(error.localizedDescription)") }
        progress?(1)
        Log.info("machines: copied \(id) → \(target.url.path)")
        return target
    }

    // MARK: - Disks

    /// Add a blank raw sparse disk to a **powered-off** VM. Returns the new disk; its file is
    /// `bundle.diskURL(disk)`. The guest sees it on next boot and must partition it.
    @discardableResult
    public static func addDisk(id: String, sizeBytes: UInt64,
                               bus: MachineSpec.DiskSpec.Bus = .virtio,
                               discardingSavedState: Bool = false) throws -> MachineSpec.DiskSpec {
        let (bundle, resolved) = try resolve(id)
        let lock = try bundle.acquireRunLock(name: resolved.name)
        defer { lock.release() }
        try MachineSnapshots.refusePendingRevert(bundle)

        // Edit the spec as it is *now*, under config.lock (§14): a spec read before the run
        // lock would revert a concurrent field-wise writer and a session that just stopped.
        let disk = MachineSpec.DiskSpec(sizeBytes: sizeBytes, bus: bus)
        let url = bundle.diskURL(disk)
        var created = false
        do {
            try bundle.updateSpec { spec in
                spec.disks.append(disk)
                try spec.validate()
                try discardSavedStateIfAllowed(bundle, discardingSavedState)
                try Storage.createBlankDisk(at: url, bytes: sizeBytes)
                created = true
            }
        } catch {
            if created { try? FileManager.default.removeItem(at: url) }
            throw error
        }
        Log.info("machines: \(id) added disk \(disk.id) (\(sizeBytes >> 30) GiB)")
        return disk
    }

    /// Grow one disk of a **powered-off** VM to `bytes` (whole 512-byte sectors). Never shrinks:
    /// a smaller size throws. The guest must grow its partition and filesystem itself (a macOS
    /// guest: Disk Utility; Linux: `growpart` + `resize2fs`).
    public static func growDisk(id: String, diskID: String, toBytes bytes: UInt64,
                                discardingSavedState: Bool = false) throws {
        let (bundle, resolved) = try resolve(id)
        let lock = try bundle.acquireRunLock(name: resolved.name)
        defer { lock.release() }
        try MachineSnapshots.refusePendingRevert(bundle)

        // Edit the spec as it is *now*, under config.lock (§14) — see `addDisk`.
        try bundle.updateSpec { spec in
            guard let index = spec.disks.firstIndex(where: { $0.id == diskID }) else {
                throw VeloxError.machine("Disk not found.")
            }
            guard bytes > spec.disks[index].sizeBytes else {
                throw VeloxError.machine("Disks can only grow.")
            }
            spec.disks[index].sizeBytes = bytes
            try spec.validate()
            let url = bundle.diskURL(id: diskID)
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw VeloxError.machineDiskMissing(url)
            }
            try discardSavedStateIfAllowed(bundle, discardingSavedState)
            // File first: a larger file than the spec says is harmless (VZ sizes from the
            // file), a spec larger than the file is not.
            try Storage.growDisk(at: url, toBytes: bytes)
        }
        Log.info("machines: \(id) grew disk \(diskID) to \(bytes >> 30) GiB")
    }

    /// Remove a data disk from a **powered-off** VM: out of the spec first, then its file to the
    /// Trash (recoverable, like `MachineBundle.trash`). The boot disk (index 0) is refused.
    /// Returns where the file went in the Trash (nil when it was already gone).
    @discardableResult
    public static func removeDisk(id: String, diskID: String,
                                  discardingSavedState: Bool = false) throws -> URL? {
        let (bundle, resolved) = try resolve(id)
        let lock = try bundle.acquireRunLock(name: resolved.name)
        defer { lock.release() }
        try MachineSnapshots.refusePendingRevert(bundle)

        // Edit the spec as it is *now*, under config.lock (§14) — see `addDisk`.
        try bundle.updateSpec { spec in
            guard let index = spec.disks.firstIndex(where: { $0.id == diskID }) else {
                throw VeloxError.machine("Disk not found.")
            }
            guard index > 0 else { throw VeloxError.machine("Boot disk can't be removed.") }
            spec.disks.remove(at: index)
            try spec.validate()
            try discardSavedStateIfAllowed(bundle, discardingSavedState)
        }
        // Spec first: a stray file is harmless, a spec naming a missing disk is not.
        let url = bundle.diskURL(id: diskID)
        var trashed: NSURL?
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.trashItem(at: url, resultingItemURL: &trashed)
        }
        Log.info("machines: \(id) removed disk \(diskID)")
        return trashed as URL?
    }

    // MARK: - Time Machine

    /// Exclude (or include) the bundle from Time Machine and record it in the spec. Safe while
    /// the VM runs: it touches only a folder attribute and one field of `config.json`, through
    /// `updateSpec` — a running session must write its own fields the same way (never a whole
    /// in-memory spec), or it reverts this one.
    public static func setTimeMachineExcluded(id: String, _ excluded: Bool) throws {
        let (bundle, _) = try resolve(id)
        bundle.setTimeMachineExcluded(excluded)
        guard isTimeMachineExcluded(bundle) == excluded else {
            throw VeloxError.machine("Couldn't change the backup setting.")
        }
        try bundle.updateSpec { $0.timeMachineExcluded = excluded }
    }

    /// The bundle folder's actual exclusion attribute (it can differ from the spec after a
    /// Finder copy or a restore from backup — the GUI can re-apply the spec).
    public static func isTimeMachineExcluded(_ bundle: MachineBundle) -> Bool {
        var url = bundle.url
        url.removeCachedResourceValue(forKey: .isExcludedFromBackupKey)
        return (try? url.resourceValues(forKeys: [.isExcludedFromBackupKey]))?
            .isExcludedFromBackup ?? false
    }

    // MARK: - Settings edit

    /// Write a settings window's edits: only the fields `draft` changed from `base`
    /// (`MachineSpec.mergeSettings`), onto the spec as it is *now*, under config.lock — never a
    /// whole in-memory spec, so a concurrent rename or a session's bookkeeping survives.
    ///
    /// A change to the built hardware (`MachineSpec.settingsChangeHardware`) holds the run lock
    /// for the write (throws `.machineInUse` while the VM runs, here or in another process),
    /// refuses a pending revert, and discards a saved state only with the user's consent — the
    /// same sequence as `addDisk`. A vmnet change moves the IP reservation so it shows before
    /// first boot (start would reserve it anyway).
    @discardableResult
    public static func editSpec(id: String, base: MachineSpec, draft: MachineSpec,
                                discardingSavedState: Bool = false) throws -> MachineSpec {
        let (bundle, _) = try resolve(id)
        let hardware = MachineSpec.settingsChangeHardware(base: base, draft: draft)
        let lock = hardware ? try bundle.acquireRunLock(name: base.name) : nil
        defer { lock?.release() }
        if hardware { try MachineSnapshots.refusePendingRevert(bundle) }
        let written = try bundle.updateSpec { spec in
            spec.mergeSettings(from: base, to: draft)
            spec.name = MachineSpec.normalized(spec.name)
            try spec.validate()
            if hardware { try discardSavedStateIfAllowed(bundle, discardingSavedState) }
        }
        let old = base.network, new = written.network
        if old.mode == .vmnet, let oldID = old.networkID,
           new.mode != .vmnet || new.networkID != oldID {
            try? MachineNetworkStore.releaseReservation(networkID: oldID, mac: old.macAddress)
        }
        if new.mode == .vmnet, let newID = new.networkID,
           old.mode != .vmnet || old.networkID != newID {
            _ = try? MachineNetworkStore.ensureReservation(networkID: newID, mac: new.macAddress)
        }
        return written
    }

    // MARK: - Add Existing

    /// What adding the `.veloxvm` at a URL would do, for the GUI to decide what to ask.
    public enum ExistingBundleStatus: Sendable, Equatable {
        /// Not listed: Add lists it.
        case new(MachineSpec)
        /// Already listed at this path.
        case alreadyListed(MachineSpec)
        /// Listed elsewhere, and that row's bundle is gone (on a mounted volume) or no longer
        /// this VM: the user moved it. Add repoints the row.
        case moved(MachineSpec)
        /// Listed elsewhere, on a volume that is not mounted (an unplugged drive): the listed
        /// bundle may be fine, and this one a Finder copy. Repointing needs the user's consent
        /// (`addExisting(at:replacingUnreachable: true)`), or the real bundle would later be
        /// re-identified as a copy when its drive comes back.
        case listedElsewhereUnreachable(MachineSpec, listedPath: String)
        /// Another listed bundle has the same id: this is a Finder copy. Adding it needs a new
        /// identity (`addExisting(at:asCopy: true)`), or both would share a MAC and identifier.
        /// `hasSavedState`: the copy is suspended, and the new identity discards that state —
        /// the GUI must say so and pass `discardingSavedState: true`.
        case copyOfListed(MachineSpec, listedName: String, hasSavedState: Bool)
    }

    public static func inspectExisting(at url: URL) throws -> ExistingBundleStatus {
        let bundle = MachineBundle(url: url)
        let spec = try bundle.validatedSpec()
        guard let entry = try MachineStore.load().entry(id: spec.id) else { return .new(spec) }
        if Paths.comparablePath(entry.bundle.url) == Paths.comparablePath(bundle.url) {
            return .alreadyListed(spec)
        }
        guard let listed = try? entry.bundle.loadSpec(), listed.id == spec.id else {
            if isOnUnmountedVolume(entry.bundle.url) {
                return .listedElsewhereUnreachable(spec, listedPath: entry.bundle.url.path)
            }
            return .moved(spec)
        }
        return .copyOfListed(spec, listedName: listed.name, hasSavedState: bundle.hasSavedState)
    }

    /// Whether `url` lives under `volumesRoot/<name>` and that volume is not mounted: the
    /// folder is missing, or it is a stale empty mount-point folder (same device as its
    /// parent). A path outside `volumesRoot` is on the boot volume, which is always mounted.
    public static func isOnUnmountedVolume(_ url: URL,
                                           volumesRoot: URL = URL(fileURLWithPath: "/Volumes")) -> Bool {
        let root = volumesRoot.standardizedFileURL.pathComponents
        let parts = url.standardizedFileURL.pathComponents
        guard parts.count > root.count, Array(parts.prefix(root.count)) == root else { return false }
        let mountPoint = volumesRoot.standardizedFileURL.appendingPathComponent(parts[root.count])
        var point = stat(), parent = stat()
        // stat follows symlinks: `/Volumes/Macintosh HD` → `/` is a mount point.
        guard stat(mountPoint.path, &point) == 0 else { return true }
        guard stat(volumesRoot.path, &parent) == 0 else { return false }
        return point.st_dev == parent.st_dev
    }

    /// Add an existing `.veloxvm` (Open…, drag-in, double-click in Finder) to the list.
    ///
    /// - `.new` → listed. `.moved` → the row is repointed here. `.alreadyListed` → no-op.
    /// - `.listedElsewhereUnreachable` → throws unless `replacingUnreachable` (the user agreed
    ///   to use this bundle instead of the one on the disconnected drive), which repoints.
    /// - `.copyOfListed` → throws `MachineStore.alreadyListed` unless `asCopy`, which first gives this
    ///   bundle a new id, MAC and machine identifier (disk ids and files kept) and a name unused
    ///   among the listed VMs. A saved state is discarded only with `discardingSavedState`
    ///   (the user confirmed "Discards the suspended state."); otherwise a suspended copy
    ///   throws. Refused when it has checkpoints: each carries the old identity's
    ///   `config.json`, and a revert would bring it back — use Duplicate on the original.
    ///
    /// Returns the spec as listed.
    @discardableResult
    public static func addExisting(at url: URL, asCopy: Bool = false,
                                   replacingUnreachable: Bool = false,
                                   discardingSavedState: Bool = false) throws -> MachineSpec {
        let bundle = MachineBundle(url: url)
        switch try inspectExisting(at: url) {
        case .new(let spec):
            return try MachineStore.register(bundleAt: bundle.url, spec: spec)
        case .alreadyListed(let spec):
            return spec
        case .moved(let spec):
            try MachineStore.updatePath(id: spec.id, to: bundle.url)
            return spec
        case .listedElsewhereUnreachable(let spec, _):
            guard replacingUnreachable else { throw VeloxError.machine(listedOnUnmountedDisk) }
            try MachineStore.updatePath(id: spec.id, to: bundle.url)
            return spec
        case .copyOfListed(let spec, _, _):
            guard asCopy else { throw VeloxError.machine(MachineStore.alreadyListed) }
            let lock = try bundle.acquireRunLock(name: spec.name)
            defer { lock.release() }
            guard MachineSnapshots.list(in: bundle).isEmpty else {
                throw VeloxError.machine("Has checkpoints. Use Duplicate.")
            }
            try MachineSnapshots.refusePendingRevert(bundle)
            // Two VMs sharing a name would share a DNS label (only one answers by name).
            let names = listedNames(try MachineStore.load())
            // Re-identify the spec as it is *now*, under config.lock (§14): the one inspected
            // above predates the run lock.
            try bundle.updateSpec { current in
                guard current.id == spec.id else { throw VeloxError.machine("VM changed. Try again.") }
                var fresh = current.duplicated(name: MachineStore.unusedName(current.name, among: names))
                fresh.disks = current.disks          // same files, same ids
                fresh.created = current.created
                fresh.lastBooted = current.lastBooted
                try fresh.validate()
                try discardSavedStateIfAllowed(bundle, discardingSavedState)
                current = fresh
            }
            return try MachineStore.register(bundleAt: bundle.url)
        }
    }

    /// `addExisting` refused to repoint a row whose drive is unplugged without consent.
    public static let listedOnUnmountedDisk = "Listed on a disk that isn't connected."

    // MARK: - Internals

    private static func resolve(_ id: String) throws -> (bundle: MachineBundle, spec: MachineSpec) {
        guard let bundle = try MachineStore.load().entry(id: id)?.bundle, bundle.exists else {
            throw VeloxError.machine("VM not found.")
        }
        return (bundle, try MachineStore.loadSpec(of: bundle, expecting: id))
    }

    /// The saved-state invariant: a disk or identity edit deletes the saved state
    /// (`MachineSnapshots.discardSavedState`, the one function for it), but only with the
    /// user's consent.
    private static func discardSavedStateIfAllowed(_ bundle: MachineBundle, _ allowed: Bool) throws {
        guard bundle.hasSavedState else { return }
        guard allowed else { throw VeloxError.machine("VM is suspended. Try again.") }
        try MachineSnapshots.discardSavedState(bundle)
    }

    /// Every regular file under `root` as a path relative to it, except the run lock (held by
    /// the caller). Relative paths, because `FileManager`'s URL enumerator may hand back
    /// `/private/var/…` for a `/var/…` root and break prefix arithmetic.
    private static func treeFiles(_ root: URL) -> [String] {
        entries(under: root, of: .typeRegular)
            .filter { $0 != MachineBundle(url: root).runLockURL.lastPathComponent }
    }

    private static func entries(under root: URL, of type: FileAttributeType) -> [String] {
        guard let walker = FileManager.default.enumerator(atPath: root.path) else { return [] }
        var found: [String] = []
        while let rel = walker.nextObject() as? String {
            if walker.fileAttributes?[.type] as? FileAttributeType == type { found.append(rel) }
        }
        return found
    }

    /// Recreate `root`'s tree under `dest` (a new folder), copying `files` (relative paths)
    /// through `Storage.cloneDataDisk`. Empty folders are kept (an empty `Checkpoints/`).
    private static func copyTree(from root: URL, to dest: URL, files: [String],
                                 progress: Progress?) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dest, withIntermediateDirectories: false)
        let dirs = entries(under: root, of: .typeDirectory)
        for rel in dirs {
            try fm.createDirectory(at: dest.appendingPathComponent(rel, isDirectory: true),
                                   withIntermediateDirectories: true)
        }
        try copyFiles(files.map { (root.appendingPathComponent($0), dest.appendingPathComponent($0)) },
                      progress: progress)
        Storage.fsyncDirectory(dest)
        for rel in dirs { Storage.fsyncDirectory(dest.appendingPathComponent(rel, isDirectory: true)) }
    }

    /// Copy each pair with `Storage.cloneDataDisk`, reporting progress by allocated bytes —
    /// throttled once over the whole copy, so it reports at most one update per percent.
    private static func copyFiles(_ pairs: [(URL, URL)], progress: Progress?) throws {
        let sizes = pairs.map { max(Storage.allocatedBytes($0.0), 1) }
        let total = Double(sizes.reduce(0, +))
        let throttle = Locked(PercentThrottle())
        var done: Int64 = 0
        for (i, (src, dst)) in pairs.enumerated() {
            let before = done
            let size = sizes[i]
            let sub: Progress? = progress.map { report in
                { @Sendable fraction in
                    let overall = (Double(before) + fraction * Double(size)) / total
                    if let step = throttle.withLock({ $0.step(overall) }) { report(step) }
                }
            }
            try Storage.cloneDataDisk(from: src, to: dst, progress: sub)
            done += size
        }
    }

    /// The names the list shows (`MachineListing.displayName`: a "Not found" row by its
    /// bundle's file name), for `MachineStore.unusedName` — the New VM sheet's rule too.
    private static func listedNames(_ manifest: MachineManifest) -> [String] {
        MachineStore.listings(manifest).map(\.displayName)
    }

    /// Every listed bundle's `Paths.comparablePath`, for `MachineBundle.availableURL`'s `taken`.
    private static func listedPaths(_ manifest: MachineManifest) -> Set<String> {
        Set(manifest.machines.map { Paths.comparablePath($0.bundle.url) })
    }

    public static let notEnoughSpace = "Not enough disk space."
    public static let driveCantHoldDisks = "Drive can't hold VM disks."

    /// What copying `files` onto a volume with `limits` costs: bytes written (allocated with
    /// sparse files, logical without — a sparse 64 GB disk costs 64 GB on exFAT), and whether
    /// any file is larger than the volume's largest file (a 64 GB disk on FAT32).
    public static func copyCost(_ files: [URL], limits: Storage.VolumeFileLimits)
        -> (bytes: Int64, fileTooLarge: Bool) {
        var bytes: Int64 = 0
        var tooLarge = false
        for file in files {
            bytes = bytes.addingReportingOverflow(limits.bytesNeeded(for: file)).partialValue
            if !limits.canHold(fileOfSize: Storage.logicalBytes(file)) { tooLarge = true }
        }
        return (bytes, tooLarge)
    }

    /// Refuse a cross-volume copy of `files` into `directory` that can't complete — before a
    /// byte is written, so it never fills the drive and fails mid-copy.
    private static func requireRoom(for files: [URL], at directory: URL) throws {
        let cost = copyCost(files, limits: Storage.volumeFileLimits(at: directory))
        guard !cost.fileTooLarge else { throw VeloxError.machine(driveCantHoldDisks) }
        try requireSpace(cost.bytes, at: directory)
    }

    /// 1 GiB of headroom on top: filling a volume to the last byte breaks everything on it.
    private static func requireSpace(_ bytes: Int64, at directory: URL) throws {
        let needed = bytes.addingReportingOverflow(1 << 30)
        guard !needed.overflow, needed.partialValue <= Storage.volumeFreeBytes(at: directory) else {
            throw VeloxError.machine(notEnoughSpace)
        }
    }
}

// MARK: - Settings merge

extension MachineSpec {
    /// Copy every settings-managed field that `draft` changed from `base` onto `self`.
    /// Fields the settings window doesn't edit — identity, MAC, timestamps, disk sizes and
    /// ids, Time Machine — are never touched; a disk edit carries only its bus.
    public mutating func mergeSettings(from base: MachineSpec, to draft: MachineSpec) {
        func take<T: Equatable>(_ path: WritableKeyPath<MachineSpec, T>) {
            if draft[keyPath: path] != base[keyPath: path] { self[keyPath: path] = draft[keyPath: path] }
        }
        take(\.name); take(\.notes)
        take(\.cpuCount); take(\.memoryBytes)
        take(\.display.widthPixels); take(\.display.heightPixels)
        take(\.display.pixelsPerInch); take(\.display.autoResize); take(\.display.hdr)
        take(\.installMedia)
        take(\.network.mode); take(\.network.networkID); take(\.network.bridgeInterface)
        take(\.shares)
        take(\.audioOutput); take(\.audioInput)
        take(\.clipboard); take(\.rosetta); take(\.nestedVirtualization); take(\.secureBoot)
        take(\.pointer); take(\.capturesSystemKeys)
        for disk in draft.disks {
            guard let old = base.disks.first(where: { $0.id == disk.id }), old.bus != disk.bus,
                  let i = disks.firstIndex(where: { $0.id == disk.id }) else { continue }
            disks[i].bus = disk.bus
        }
    }

    /// The edit from `base` to `draft` changes the built hardware (so it needs the VM off and
    /// invalidates a saved state).
    public static func settingsChangeHardware(base: MachineSpec, draft: MachineSpec) -> Bool {
        var merged = base
        merged.mergeSettings(from: base, to: draft)
        return merged.hardwareKey != base.hardwareKey
    }
}
