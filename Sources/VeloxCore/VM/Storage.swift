import Foundation

/// Manages the persistent data disk backing `/var/lib/docker` in the guest — and, through the
/// same primitives, every Velox VM's disks (one raw-image mechanism, CLAUDE.md §7/§10).
public enum Storage {
    /// Ensure the data disk at `url` exists and is at least `sizeGiB`.
    ///
    /// The disk is a **raw** image (a sparse file on APFS). The guest formats it ext4;
    /// VZ honours the guest's `fstrim` (vinit runs it a few seconds after Docker frees
    /// space, plus a boot and an hourly pass) by hole-punching the backing file, so
    /// blocks freed by deleted image layers return to the host (verified: a deleted
    /// 4 GiB file reclaims after a trim pass) — it doesn't grow forever.
    ///
    /// Raw, **not** Apple's ASIF sparse format: ASIF is copy-on-write, so every durable
    /// `fsync` also had to commit its allocation map, making commits ~15× slower (4.6 ms
    /// vs 0.3 ms) — and an unsynced ASIF map is unrecoverable, which silently reformatted
    /// the disk on every restart. Raw fsyncs only the dirty data page at a fixed offset,
    /// so it's fully durable *and* faster than Docker Desktop's `Docker.raw`. See
    /// `VMConfiguration` for the `.fsync` attachment.
    ///
    /// Growing only: raising `diskGiB` extends the file (the guest `resize2fs`-grows the
    /// ext4 on boot). Lowering is honoured guest-side (offline `resize2fs` via the
    /// `velox.disk` cmdline) while the sparse file stays at its high-water mark —
    /// harmless, since only blocks actually in use cost host space. The image is never
    /// shrunk here (that would truncate the guest filesystem and lose data).
    public static func ensureDataDisk(at url: URL, sizeGiB: UInt64) throws {
        let fm = FileManager.default
        let bytes = sizeGiB * 1024 * 1024 * 1024

        if fm.fileExists(atPath: url.path) {
            // A legacy ASIF image can't be attached as raw (the guest would read its
            // "shdw" container header as garbage). Its contents never persisted anyway
            // (ASIF + the old writeback mode reformatted on every boot), so recreate it
            // raw rather than hand the guest a corrupt disk to reformat on first boot.
            if isLegacyASIF(url) {
                Log.warn("replacing legacy ASIF data disk with a raw image (faster, durable commits)")
                try? fm.removeItem(at: url)
            } else {
                growDataDisk(at: url, toBytes: bytes)
                return
            }
        }
        try createRaw(at: url, bytes: bytes)
        Log.info("created \(sizeGiB) GiB raw data disk (sparse, TRIM-reclaimable): \(url.path)")
    }

    /// Create a blank sparse **raw** disk image of `bytes`, making its folder first. Refuses
    /// to replace an existing file. The only way any Velox disk is born: raw, never ASIF
    /// (see `ensureDataDisk`), so `VMConfiguration.durableDiskAttachment` is always safe on it.
    public static func createBlankDisk(at url: URL, bytes: UInt64) throws {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: url.path) else {
            throw VeloxError.diskMove("A disk already exists at \(url.path).")
        }
        try fm.createDirectory(at: url.deletingLastPathComponent(),
                               withIntermediateDirectories: true)
        try createRaw(at: url, bytes: bytes)
    }

    /// Create a blank sparse raw image: an empty file truncated to `bytes`. APFS keeps it
    /// sparse (only written blocks consume space); the guest formats it.
    private static func createRaw(at url: URL, bytes: UInt64) throws {
        let fm = FileManager.default
        guard fm.createFile(atPath: url.path, contents: nil) else {
            throw VeloxError.socketSetupFailed("create disk \(url.lastPathComponent)", errno)
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: bytes)
    }

    /// Enlarge the raw image to `bytes` if it's currently smaller (the guest `resize2fs`
    /// expands the ext4 into it on boot). Safe to call on every start: a no-op when the
    /// image is already ≥ `bytes`. Never shrinks — that would truncate the filesystem.
    private static func growDataDisk(at url: URL, toBytes bytes: UInt64) {
        do {
            if let from = try growDisk(at: url, toBytes: bytes) {
                Log.info("grew data disk \(from >> 30) → \(bytes >> 30) GiB")
            }
        } catch {
            Log.warn("failed to grow data disk: \(error.localizedDescription)")
        }
    }

    /// Extend the raw image at `url` to `bytes` if it is smaller; the guest grows its
    /// filesystem into the new space. **Never shrinks** (that would truncate the guest's
    /// filesystem). Returns the previous size when it grew, nil when it was already large
    /// enough. The caller must hold whatever lock says no VM has the disk open (§11).
    @discardableResult
    public static func growDisk(at url: URL, toBytes bytes: UInt64) throws -> UInt64? {
        let current = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64 ?? 0
        guard bytes > current else { return nil }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: bytes)
        return current
    }

    /// A legacy ASIF image starts with diskutil's `shdw` sparse-container magic. A raw
    /// image starts with the guest's ext4 (zeroed boot block), so this never false-positives.
    ///
    /// The ext4 cross-check is belt-and-braces added with Workspaces. This predicate gates a
    /// **delete** in `ensureDataDisk`, and it now runs against every workspace's disk on
    /// every boot rather than against one. A file cannot be both an ASIF container and an
    /// ext4 filesystem, so requiring the absence of an ext4 superblock costs nothing and
    /// removes the only way a real workspace could be destroyed by a magic-byte collision.
    ///
    /// Deliberately NOT gated on "this workspace never booted": a genuine legacy ASIF disk
    /// *did* boot (it just silently reformatted itself every time, which is why replacing it
    /// is right), so that gate would leave those users handed a disk the guest can't read.
    private static func isLegacyASIF(_ url: URL) -> Bool {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? fh.close() }
        guard (try? fh.read(upToCount: 4)) == Data("shdw".utf8) else { return false }
        return !hasExt4Superblock(at: url)
    }

    /// The largest data-disk size, in GiB, the volume holding `url` could physically back:
    /// what the image already occupies plus the volume's free space. The image is sparse, so
    /// a larger nominal size is *allowed* — but past this the guest would hit I/O errors when
    /// the host volume fills. Clamped to `Workspace`'s technical bounds.
    ///
    /// One-shot read (callers probe on appear, never on a timer). A disk not created yet is
    /// measured against its folder's volume; an unreadable volume reports the minimum.
    public static func maxDataDiskGiB(at url: URL) -> Int {
        let allocated = allocatedBytes(url)
        // Measured at the folder: a relocated workspace's folder may not exist until its
        // first boot creates it (`volumeFreeBytes` walks up to the nearest existing one).
        let free = volumeFreeBytes(at: url.deletingLastPathComponent())
        let gib = (allocated + free) >> 30
        return Workspace.clampDiskGiB(Int(clamping: gib))
    }

    /// Free bytes on the volume holding `url` (or its nearest existing ancestor): the
    /// "important usage" figure (what macOS would free up for a user-initiated write), else the
    /// plain available capacity, else 0. THE free-space read (§10) — every disk, checkpoint,
    /// saved-state and VM-copy size check goes through it, so they all agree.
    public static func volumeFreeBytes(at url: URL) -> Int64 {
        let dir = Paths.nearestExisting(url)
        let vals = try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey,
                                                     .volumeAvailableCapacityKey])
        let free = vals?.volumeAvailableCapacityForImportantUsage
            ?? vals?.volumeAvailableCapacity.map(Int64.init) ?? 0
        return max(0, free)
    }

    /// A byte count for the CLI and logs ("8 GB", binary units) — the one formatter both
    /// `workspace ls` and `vm ls` use. Nonisolated, unlike the GUI's `Format`.
    public static func formatBytes(_ bytes: Int64) -> String {
        let f = ByteCountFormatter()
        f.countStyle = .binary
        f.allowsNonnumericFormatting = false   // "0 bytes", not "Zero KB"
        return f.string(fromByteCount: bytes)
    }

    // MARK: - Filesystem probes
    //
    // Host-side reads of the guest's ext4 superblock. These mirror `is_ext4` and
    // `data_disk_clean` in `guest/vinit/src/main.rs` — the same two fields at the same
    // offsets — because the host has to answer the same questions *before* the guest is
    // running: is this disk real, and is it safe to clone?

    /// True if `url` carries an ext4 superblock (magic `0xEF53` at byte 1080).
    public static func hasExt4Superblock(at url: URL) -> Bool {
        readSuperblockField(at: url, offset: 1080) == 0xEF53
    }

    /// True unless the ext4 superblock records that the filesystem hit errors — `s_state`
    /// (the `__le16` at superblock offset 58, i.e. byte 1082) with ERROR_FS clear.
    ///
    /// **This does NOT detect a mounted or crashed filesystem, and must not be relied on
    /// for that.** `ext4_setup_super()` clears VALID_FS on mount only for a journal-*less*
    /// filesystem; a journaled ext4 — which this always is — leaves VALID_FS set and relies
    /// on the journal for recovery instead. Measured on a real data disk: `s_state` read
    /// VALID_FS=1 identically while mounted, after a SIGKILL of the VM, and after a clean
    /// stop. The same is true of the guest's `data_disk_clean`, which is why its preen-fsck
    /// almost never runs — harmless there, because the journal is replayed at mount anyway.
    ///
    /// What actually protects a clone from being taken of a *live* disk is the engine lock:
    /// `EngineController.attachedDiskURL` in the app (what the VM was really given) and the
    /// `flock` probe in the CLI. A clone of a crashed-but-not-live disk is fine on its own —
    /// it carries a journal, and the guest replays it at mount.
    ///
    /// So this is a genuine but narrow signal: a filesystem that has recorded errors is
    /// worth refusing to duplicate. A disk with no ext4 on it yet, or one we can't read, is
    /// reported clean — never block on a probe.
    public static func dataDiskIsClean(at url: URL) -> Bool {
        guard hasExt4Superblock(at: url) else { return true }
        guard let state = readSuperblockField(at: url, offset: 1082) else { return true }
        return (state & 0x0002) == 0   // ERROR_FS clear
    }

    /// Read a little-endian `UInt16` at an absolute byte offset.
    private static func readSuperblockField(at url: URL, offset: UInt64) -> UInt16? {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        guard (try? fh.seek(toOffset: offset)) != nil,
              let bytes = try? fh.read(upToCount: 2), bytes.count == 2 else { return nil }
        return UInt16(bytes[bytes.startIndex]) | (UInt16(bytes[bytes.startIndex + 1]) << 8)
    }

    // MARK: - Workspaces

    /// Create a blank data disk for a new workspace, making its folder first.
    ///
    /// That is the entire cost of a new workspace: one sparse file. The guest takes it from
    /// there — `vinit` formats a positively-blank `/dev/vdb` on first boot and refuses to
    /// touch anything else.
    public static func createWorkspaceDisk(at url: URL, sizeGiB: UInt64) throws {
        guard !FileManager.default.fileExists(atPath: url.path) else {
            throw VeloxError.workspace("A data disk already exists at \(url.path).")
        }
        try createBlankDisk(at: url, bytes: sizeGiB * 1024 * 1024 * 1024)
        Log.info("workspace: created \(sizeGiB) GiB blank data disk at \(url.path)")
    }

    /// When `cloneDataDisk` pays for host durability (see its `flush`).
    public enum CloneFlush: Sendable { case before, after }

    /// Why a copy that must be a clone is refused on a volume without APFS clones.
    public static let cloneUnsupportedReason = "Needs an APFS volume."

    /// Copy a disk image (a workspace's `data.img`, a VM's disk), preferring an APFS clone.
    ///
    /// `clonefile(2)` makes this instant and free: the copy shares every block with the
    /// original until one of them is written, so "fork my current workspace for a new
    /// project, keep all the base images" costs zero bytes. **The caller MUST have stopped
    /// the engine and checked `dataDiskIsClean`** — see that method for what a clone of a
    /// live disk gets you.
    ///
    /// Falls back to the existing hole-aware cross-volume copy — the same one the data-disk
    /// move uses — rather than growing a second copy path (CLAUDE.md §10). The fallback is
    /// needed more often than `EXDEV` alone suggests: cloning is an APFS feature, so any
    /// non-APFS destination (exFAT, HFS+, SMB) answers `ENOTSUP`.
    ///
    /// `requireClone` refuses that fallback instead (throws), for callers whose copy must be
    /// free and instant — e.g. a checkpoint, which would otherwise silently cost a full disk.
    /// Check `volumeSupportsCloning` first to offer the choice up front.
    ///
    /// `flush` says when host durability is paid for (S3: `clonefile` itself pushes the
    /// source's dirty pages, so the clone is *consistent* either way — the flush only adds
    /// host-power-loss durability). `.before` (default) `F_FULLFSYNC`s the source first.
    /// `.after` skips it here: the caller must `Storage.flush(dst)` itself later — a live
    /// checkpoint clones while the guest is paused and flushes after the resume, so the
    /// flush (up to ~1 s under write load) stays out of the pause.
    ///
    /// Errors are neutral (`VeloxError.diskMove`, no "workspace" wording): callers add context.
    public static func cloneDataDisk(from src: URL, to dst: URL, requireClone: Bool = false,
                                     flush: CloneFlush = .before,
                                     progress: (@Sendable (Double) -> Void)? = nil) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: src.path) else {
            throw VeloxError.diskMove("Source disk not found at \(src.path).")
        }
        guard !fm.fileExists(atPath: dst.path) else {
            throw VeloxError.diskMove("A disk already exists at \(dst.path).")
        }
        try fm.createDirectory(at: dst.deletingLastPathComponent(),
                               withIntermediateDirectories: true)

        // Push the source's dirty pages to stable storage first. The engine has stopped, so
        // its data is already durable via the guest flush + `.fsync` attachment; this covers
        // the host-side tail (e.g. a clone taken right after a move copied the file in).
        if flush == .before { fullFsync(src) }

        if clonefile(src.path, dst.path, 0) == 0 {
            progress?(1.0)
            Log.info("storage: cloned \(src.lastPathComponent) → \(dst.path) "
                     + "(APFS copy-on-write, no extra host space)")
            return
        }
        let err = errno
        // ENOTSUP/EOPNOTSUPP: destination filesystem has no clone support (any non-APFS
        // volume). EXDEV: different filesystem. ENOSYS: no clonefile at all. Anything else
        // is a real failure and must not be papered over with a silent full copy.
        guard err == ENOTSUP || err == EOPNOTSUPP || err == EXDEV || err == ENOSYS else {
            throw VeloxError.diskMove("Couldn't clone the disk: \(errnoText(err)).")
        }
        guard !requireClone else {
            throw VeloxError.diskMove(cloneUnsupportedReason)
        }
        Log.info("storage: destination doesn't support cloning "
                 + "(\(errnoText(err))) — copying used blocks instead")
        try sparseCopyAcrossVolumes(src: src, dst: dst, progress: progress)
    }

    /// What `flush` did to one file.
    public enum FlushOutcome: Equatable, Sendable {
        case flushed
        /// No such file (`ENOENT`): nothing to flush — e.g. no aux store on Linux, no NVRAM
        /// on macOS.
        case absent
        /// The file is there but neither `F_FULLFSYNC` nor `fsync(2)` succeeded (or it
        /// couldn't be opened): its data may still be only in host RAM.
        case failed
    }

    /// `F_FULLFSYNC` one file. THE host flush for disk images and saved states —
    /// `cloneDataDisk`, `publishFile`, Suspend and the checkpoint's post-resume flush all use
    /// it. A caller that must not publish over an unflushed file treats `.failed` as fatal
    /// and `.absent` as "nothing to do".
    ///
    /// Volumes without `F_FULLFSYNC` (exFAT, SMB, some HFS+: `ENOTSUP`) fall back to plain
    /// `fsync(2)` — weaker (the drive's write cache may still hold it), but data does leave
    /// the page cache before the caller publishes or renames.
    public static func flush(_ url: URL) -> FlushOutcome {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return .absent }
            Log.warn("storage: couldn't open \(url.lastPathComponent) to flush: \(errnoText())")
            return .failed
        }
        defer { close(fd) }
        if fcntl(fd, F_FULLFSYNC) == 0 { return .flushed }
        let fullErr = errno
        if fsync(fd) == 0 { return .flushed }
        Log.warn("storage: couldn't flush \(url.lastPathComponent) "
                 + "(F_FULLFSYNC: \(errnoText(fullErr)); fsync: \(errnoText()))")
        return .failed
    }

    /// `flush` for best-effort callers: whether the file was flushed (`false` for a missing
    /// file too).
    @discardableResult
    public static func fullFsync(_ url: URL) -> Bool {
        flush(url) == .flushed
    }

    /// Durably publish `staging` as `dest` in the same directory: `F_FULLFSYNC` the file,
    /// `rename(2)` it over `dest` (atomic: `dest` is the old file or the whole new one, never a
    /// torn one), fsync the directory. Needs no clone support, so it works on any volume.
    ///
    /// Throws without renaming when `staging` can't be flushed (or is missing): publishing it
    /// would put data that may still be only in host RAM under `dest`. `staging` is left in
    /// place for the caller to remove.
    public static func publishFile(_ staging: URL, as dest: URL) throws {
        guard flush(staging) == .flushed else {
            throw VeloxError.diskMove("Couldn't flush \(dest.lastPathComponent).")
        }
        guard Darwin.rename(staging.path, dest.path) == 0 else {
            throw VeloxError.diskMove("Couldn't save \(dest.lastPathComponent): \(errnoText()).")
        }
        fsyncDirectory(dest.deletingLastPathComponent())
    }

    /// Whether the volume holding `url` (or its nearest existing ancestor) supports APFS
    /// clones (`VOLUME_CAP_INT_CLONE`), i.e. whether `cloneDataDisk` will be instant and free
    /// there. False on any non-APFS volume, or when the volume can't be queried.
    public static func volumeSupportsCloning(_ url: URL) -> Bool {
        let dir = Paths.nearestExisting(url)
        var attrs = attrlist()
        attrs.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        attrs.volattr = attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(ATTR_VOL_CAPABILITIES)
        // u_int32_t length + vol_capabilities_attr_t (capabilities[4] + valid[4]).
        struct Reply { var length: UInt32 = 0; var caps = vol_capabilities_attr_t() }
        var reply = Reply()
        let rc = withUnsafeMutablePointer(to: &reply) { ptr in
            getattrlist(dir.path, &attrs, ptr, MemoryLayout<Reply>.size, 0)
        }
        guard rc == 0 else { return false }
        let index = Int(VOL_CAPABILITIES_INTERFACES)
        let flag = UInt32(VOL_CAP_INT_CLONE)
        let valid = withUnsafeBytes(of: reply.caps.valid) { $0.load(fromByteOffset: index * 4, as: UInt32.self) }
        let caps = withUnsafeBytes(of: reply.caps.capabilities) { $0.load(fromByteOffset: index * 4, as: UInt32.self) }
        return valid & flag != 0 && caps & flag != 0
    }

    /// Host bytes `url` really takes (sparse holes and unwritten blocks excluded); 0 when it
    /// can't be read.
    public static func allocatedBytes(_ url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?
            .totalFileAllocatedSize ?? 0)
    }

    /// `url`'s logical size (what a copy costs on a volume without sparse files); 0 when it
    /// can't be read.
    public static func logicalBytes(_ url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
    }

    /// What the volume holding `url` (or its nearest existing ancestor) can store, for a copy
    /// of raw sparse disk images onto it.
    public struct VolumeFileLimits: Sendable, Equatable {
        /// Holes stay holes (APFS, HFS+ does not): a sparse disk costs only its written blocks.
        /// False on FAT32, exFAT and HFS+, where every disk costs its full logical size.
        public let supportsSparseFiles: Bool
        /// The largest file the volume can hold (FAT32: 4 GiB − 1), or nil when unknown.
        public let maxFileSize: Int64?

        public init(supportsSparseFiles: Bool, maxFileSize: Int64?) {
            self.supportsSparseFiles = supportsSparseFiles
            self.maxFileSize = maxFileSize
        }

        /// What `file` costs on this volume: its allocated bytes when holes survive the copy,
        /// else its logical size.
        public func bytesNeeded(for file: URL) -> Int64 {
            supportsSparseFiles ? Storage.allocatedBytes(file) : Storage.logicalBytes(file)
        }

        /// Whether a file of `bytes` (logical) fits under `maxFileSize`.
        public func canHold(fileOfSize bytes: Int64) -> Bool {
            maxFileSize.map { bytes <= $0 } ?? true
        }
    }

    /// One read of the volume's sparse-file support and maximum file size. An unreadable
    /// volume reports no sparse support (the conservative space figure) and no size limit.
    public static func volumeFileLimits(at url: URL) -> VolumeFileLimits {
        let dir = Paths.nearestExisting(url)
        let vals = try? dir.resourceValues(forKeys: [.volumeSupportsSparseFilesKey,
                                                     .volumeMaximumFileSizeKey])
        return VolumeFileLimits(supportsSparseFiles: vals?.volumeSupportsSparseFiles ?? false,
                                maxFileSize: vals?.volumeMaximumFileSize.map(Int64.init))
    }

    /// Exclude (or include) `url` from Time Machine. Sticky on a folder, so it follows a move.
    public static func setExcludedFromBackup(_ url: URL, _ excluded: Bool) {
        var u = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = excluded
        try? u.setResourceValues(values)
    }

    /// Whether `a` and `directory` (or its nearest existing ancestor) are on one volume, i.e.
    /// a rename or hard link between them works.
    public static func isSameVolume(_ a: URL, directory: URL) -> Bool {
        func volID(_ url: URL) -> (NSCopying & NSSecureCoding & NSObjectProtocol)? {
            (try? url.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier
        }
        guard let x = volID(a), let y = volID(Paths.nearestExisting(directory)) else { return false }
        return (x as AnyObject).isEqual(y)
    }

    /// Delete a workspace's disk.
    ///
    /// Removes **exactly `data.img`** — never the folder holding it, unless that folder is
    /// one Velox created for this workspace (`~/.velox/workspaces/<id>/`) and it contains
    /// nothing else. A relocated workspace's `directory` comes from a folder picker that can
    /// choose anything, so it is routinely `~/Documents` or a drive root; "delete the
    /// workspace's folder" there would destroy everything the user keeps beside the disk.
    public static func deleteWorkspaceDisk(at url: URL, mayRemoveDirectory: Bool) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            try fm.removeItem(at: url)
        }
        guard mayRemoveDirectory else { return }
        let dir = url.deletingLastPathComponent()
        // Only an owned slot directly under ~/.velox/workspaces/, and only if now empty.
        // ".DS_Store" doesn't count as content: the sidebar offers "Show in Finder" on a
        // workspace, and Finder drops one into any folder it opens — without this tolerance
        // every workspace ever revealed would leave an orphan directory behind on delete.
        guard dir.deletingLastPathComponent().standardizedFileURL
                == Paths.workspaces.standardizedFileURL,
              let left = try? fm.contentsOfDirectory(atPath: dir.path),
              left.allSatisfy({ $0 == ".DS_Store" })
        else { return }
        try? fm.removeItem(at: dir)
    }

    // MARK: - Move

    /// Relocate `data.img` from `src` to `dst`, preserving sparseness. **The caller MUST have
    /// stopped the engine first** (the VM holds the file open + the guest must have flushed) —
    /// moving a live/torn image corrupts ext4.
    ///
    /// Stage a data-disk move: place the data at `dst` while LEAVING `src` intact, so the
    /// caller can persist the new location *before* the original is dropped — a crash in that
    /// gap then can't orphan the disk (config still points at a disk that exists). Same volume
    /// → an instant hard link (same inode, sparse preserved); different volume → a hole-aware
    /// copy so a mostly-empty 128 GiB disk copies its *used* bytes, fsync'd + atomically
    /// published. Any failure leaves `src` intact. Call `removeMovedSource` once persisted.
    public static func stageDataDiskMove(from src: URL, to dst: URL,
                                         progress: (@Sendable (Double) -> Void)? = nil) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: src.path) else {
            throw VeloxError.diskMove("Source data disk not found at \(src.path).")
        }
        guard !fm.fileExists(atPath: dst.path) else {
            throw VeloxError.diskMove("A data.img already exists in \(dst.deletingLastPathComponent().path).")
        }
        try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)

        if moveIsHardLink(from: src, to: dst) {
            try fm.linkItem(at: src, to: dst)   // hard link: instant, same inode, keeps src
            progress?(1.0)
            return
        }
        try sparseCopyAcrossVolumes(src: src, dst: dst, progress: progress)
    }

    /// Drop the original disk after `stageDataDiskMove` and once the new location has been
    /// persisted. Best-effort: a leftover source only wastes space, it never loses data.
    public static func removeMovedSource(at src: URL) {
        try? FileManager.default.removeItem(at: src)
    }

    /// Whether a move from `src` to `dst` will be an instant same-volume hard link (needing
    /// no free space at all) rather than a copy. Exposed so a caller's free-space preflight
    /// doesn't refuse a link it doesn't need space for.
    public static func moveIsHardLink(from src: URL, to dst: URL) -> Bool {
        isSameVolume(src, directory: dst.deletingLastPathComponent())
    }

    /// Hole-aware copy to `dst.tmp` (only real data extents are read/written; the gaps stay
    /// holes), fsynced and atomically published. The source is left intact for the caller to
    /// remove. Throws leave the source untouched and clean up the partial destination.
    private static func sparseCopyAcrossVolumes(src: URL, dst: URL,
                                                progress: (@Sendable (Double) -> Void)?) throws {
        let fm = FileManager.default
        let tmp = dst.appendingPathExtension("tmp")
        try? fm.removeItem(at: tmp)

        let srcFD = open(src.path, O_RDONLY)
        guard srcFD >= 0 else {
            Log.warn("storage: couldn't open \(src.path): \(errnoText())")
            throw VeloxError.diskMove("Couldn't open \(src.lastPathComponent).")
        }
        defer { close(srcFD) }
        let dstFD = open(tmp.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        guard dstFD >= 0 else {
            Log.warn("storage: couldn't create \(tmp.path): \(errnoText())")
            throw VeloxError.diskMove("Couldn't create the destination.")
        }
        var dstOpen = true
        func closeDst() { if dstOpen { close(dstFD); dstOpen = false } }
        defer { closeDst() }

        let length = lseek(srcFD, 0, SEEK_END)
        guard length >= 0 else {
            Log.warn("storage: couldn't size \(src.path): \(errnoText())")
            throw VeloxError.diskMove("Couldn't size \(src.lastPathComponent).")
        }
        // Progress against the *used* (allocated) bytes — the real work for a sparse image.
        let used = allocatedBytes(src)
        let allocated = used > 0 ? used : Int64(length)

        // Flush, atomic rename and directory fsync via publishFile; verify. The source is left
        // intact — the caller drops it (removeMovedSource) only after persisting the new location.
        var published = false
        do {
            try copyDataExtents(srcFD: srcFD, dstFD: dstFD, length: length,
                                denom: Double(max(allocated, 1)), progress: progress)
            guard ftruncate(dstFD, length) == 0 else {
                Log.warn("storage: couldn't size \(tmp.path): \(errnoText())")
                throw VeloxError.diskMove("Couldn't finalize the destination size.")
            }
            closeDst()
            try publishFile(tmp, as: dst)
            published = true
            let moved = Int64((try dst.resourceValues(forKeys: [.fileSizeKey])).fileSize ?? -1)
            guard moved == Int64(length) else {
                Log.warn("storage: copy size mismatch at \(dst.path): \(moved) of \(length) bytes")
                throw VeloxError.diskMove("Copy failed. Try again.")
            }
        } catch {
            closeDst(); try? fm.removeItem(at: tmp)
            if published { try? fm.removeItem(at: dst) }
            throw error
        }
        progress?(1.0)
    }

    /// Walk `src`'s data extents via `SEEK_DATA`/`SEEK_HOLE`, copying each to the same offset in
    /// `dst` (gaps remain holes). Falls back to a full byte copy on a filesystem that can't report
    /// holes (the destination simply won't be sparse there — inherent).
    private static func copyDataExtents(srcFD: Int32, dstFD: Int32, length: off_t,
                                        denom: Double, progress: (@Sendable (Double) -> Void)?) throws {
        let chunk = 8 * 1024 * 1024
        var buf = [UInt8](repeating: 0, count: chunk)
        var copied: Int64 = 0
        var throttle = PercentThrottle()
        func report() {
            if let progress, let p = throttle.step(Double(copied) / denom) { progress(p) }
        }
        var off: off_t = 0
        while off < length {
            let dataStart = lseek(srcFD, off, SEEK_DATA)
            if dataStart == -1 {
                if errno == ENXIO { break }                       // only holes remain
                if (errno == EINVAL || errno == ENOTSUP) && off == 0 {
                    try fullCopy(srcFD: srcFD, dstFD: dstFD, length: length, progress: progress)
                    return
                }
                Log.warn("storage: SEEK_DATA failed: \(errnoText())")
                throw VeloxError.diskMove("Error reading the disk.")
            }
            var holeStart = lseek(srcFD, dataStart, SEEK_HOLE)
            if holeStart == -1 { holeStart = length }             // data runs to EOF
            try buf.withUnsafeMutableBytes { raw in
                let base = raw.baseAddress!
                var pos = dataStart
                while pos < holeStart {
                    let want = Int(min(off_t(chunk), holeStart - pos))
                    let got = try readFully(srcFD, base, want, at: pos)
                    // 0 inside a known data extent means the file was truncated under us — fail
                    // rather than spin (the source is never touched until a verified publish).
                    guard got > 0 else {
                        Log.warn("storage: unexpected end of data at offset \(pos) of \(length)")
                        throw VeloxError.diskMove("Couldn't read the disk.")
                    }
                    try writeFully(dstFD, base, got, at: pos)
                    pos += off_t(got); copied += Int64(got); report()
                }
            }
            off = holeStart
        }
    }

    /// Plain full-length copy (non-sparse fallback).
    private static func fullCopy(srcFD: Int32, dstFD: Int32, length: off_t,
                                 progress: (@Sendable (Double) -> Void)?) throws {
        let chunk = 8 * 1024 * 1024
        var buf = [UInt8](repeating: 0, count: chunk)
        let denom = Double(max(length, 1))
        var pos: off_t = 0
        var throttle = PercentThrottle()
        try buf.withUnsafeMutableBytes { raw in
            let base = raw.baseAddress!
            while pos < length {
                let want = Int(min(off_t(chunk), length - pos))
                let got = try readFully(srcFD, base, want, at: pos)
                if got == 0 { break }
                try writeFully(dstFD, base, got, at: pos)
                pos += off_t(got)
                if let progress, let p = throttle.step(Double(pos) / denom) { progress(p) }
            }
        }
    }

    private static func readFully(_ fd: Int32, _ base: UnsafeMutableRawPointer, _ want: Int, at off: off_t) throws -> Int {
        var got = 0
        while got < want {
            let n = pread(fd, base + got, want - got, off + off_t(got))
            if n < 0 { if errno == EINTR { continue }; throw VeloxError.diskMove("Read error: \(errnoText()).") }
            if n == 0 { break }   // EOF (only legitimate at end of file)
            got += n
        }
        return got
    }

    private static func writeFully(_ fd: Int32, _ base: UnsafeRawPointer, _ count: Int, at off: off_t) throws {
        var done = 0
        while done < count {
            let n = pwrite(fd, base + done, count - done, off + off_t(done))
            if n < 0 { if errno == EINTR { continue }; throw VeloxError.diskMove("Write error: \(errnoText()).") }
            done += n
        }
    }

    /// Make a `rename(2)` into `dir` durable. Module-visible (not private) so the workspace
    /// manifest's atomic write uses this one implementation rather than growing a second
    /// copy of the same three syscalls (CLAUDE.md §10).
    static func fsyncDirectory(_ dir: URL) {
        let fd = open(dir.path, O_RDONLY)
        guard fd >= 0 else { return }
        defer { close(fd) }
        _ = fsync(fd)
    }

    /// `strerror` text for `code` (default: the current `errno`).
    static func errnoText(_ code: Int32 = errno) -> String { String(cString: strerror(code)) }
}
