import Foundation

// MARK: - Checkpoint model

extension CheckpointKind: Codable {}

/// One checkpoint of a Velox VM: a clone set in `Checkpoints/<id>/`.
///
/// What a checkpoint holds (all `clonefile(2)` copies, so they share every block with the live
/// files until one side is written — a checkpoint of a 64 GiB disk costs ~0 bytes up front):
///
/// ```
/// Checkpoints/<id>/
///   checkpoint.json        this struct
///   config.json            the MachineSpec at capture (its hardware is restored on revert)
///   Disks/<disk-id>.img    one clone per disk
///   AuxiliaryStorage       macOS guests (it is the NVRAM — S2b: belongs in the checkpoint)
///   NVRAM                  Linux guests (EFI variable store), when present
///   State.vzvmsave         `.live` only: the saved RAM, paired with exactly these disks
///   Media.json             `.live` only, when the save detached USB media: re-attached on
///                          every resume from this state (the restore config never has it, S2)
///   Thumbnail.png          optional, written by the GUI
/// ```
///
/// The Disk column never sums checkpoints: clones double-count (`Workspace.allocatedBytes`).
public struct MachineCheckpoint: Codable, Sendable, Equatable, Identifiable, Hashable {
    /// 8 hex chars (`ShortID`); also the folder name.
    public let id: String
    public var name: String
    public let created: Date
    /// `.live` holds `State.vzvmsave` (revert resumes); `.diskOnly` is a paused, crash-consistent
    /// clone (revert cold-boots and the guest replays its journal, S3); `.poweredOff` was taken
    /// with the VM off (revert cold-boots).
    public let kind: CheckpointKind
    /// `MachineSpec.hardwareFingerprint` of `config.json` at capture. A live revert restores the
    /// state only while the restored spec still produces this fingerprint (a newer build's
    /// `deviceDefaultsRevision` changes it → cold boot with a notice, never VZErrorDomain 12).
    public let fingerprint: String
    /// The disks cloned, in spec order.
    public let diskIDs: [String]

    public init(id: String, name: String, created: Date, kind: CheckpointKind,
                fingerprint: String, diskIDs: [String]) {
        self.id = id
        self.name = name
        // Whole seconds, like `MachineSpec.created`: ISO-8601 has no fractions, so a checkpoint
        // compares equal to itself after a round trip.
        self.created = created.wholeSeconds
        self.kind = kind
        self.fingerprint = fingerprint
        self.diskIDs = diskIDs
    }
}

/// The files inside one checkpoint folder. A checkpoint is a copy of the bundle's own files, so
/// every shared name comes from `MachineBundle` (the only bundle path builder, §10); only
/// `checkpoint.json` and `State.vzvmsave` are checkpoint-specific and named here. Everything
/// else goes through these.
public struct CheckpointLayout: Sendable, Equatable {
    public let directory: URL

    public init(directory: URL) { self.directory = directory }

    /// The checkpoint folder read as a bundle, for the names the two share.
    private var bundle: MachineBundle { MachineBundle(url: directory) }

    public var metadataURL: URL { directory.appendingPathComponent("checkpoint.json") }
    public var configURL: URL { bundle.configURL }
    public var disksDirectory: URL { bundle.disksDirectory }
    public func diskURL(id: String) -> URL { bundle.diskURL(id: id) }
    public var auxiliaryStorageURL: URL { bundle.auxiliaryStorageURL }
    public var nvramURL: URL { bundle.nvramURL }
    /// The saved RAM of a `.live` checkpoint. Reusable: reverting restores it and keeps it.
    public var stateURL: URL { directory.appendingPathComponent("State.vzvmsave") }
    public var thumbnailURL: URL { bundle.thumbnailURL }
    /// The USB media the `.live` state's save detached (the bundle's `Media.json` name: it is
    /// the same record, for this checkpoint's state). Reusable like `stateURL`.
    public var mediaURL: URL { bundle.hotPluggedMediaURL }
}

extension MachineBundle {
    /// The layout of committed checkpoint `id`.
    public func checkpointLayout(id: String) -> CheckpointLayout {
        CheckpointLayout(directory: checkpointDirectory(id: id))
    }
}

// MARK: - Snapshots

/// Checkpoint and saved-state **file operations** for a `.veloxvm` bundle. Callers own the VM
/// (start/stop/pause/save/restore through `VMManager`); this type only moves bytes, and never
/// while a disk is open by someone else (every mutation holds the bundle's `run.lock` — the
/// caller's, passed as `holding:`, or one taken here).
///
/// Consistency (spike S3, 70/70): **pause + `clonefile` is a consistent disk**. `F_FULLFSYNC`
/// adds host-power-loss durability only. Every clone goes through the one
/// `Storage.cloneDataDisk`, every flush through `Storage.flush` / `Storage.publishFile`
/// (§10: no second flush or clone helper here). Clones are always `requireClone: true` — a
/// volume without APFS clones gets an error, never a silent full copy (check `canCheckpoint`
/// first and disable the UI). A saved state is published by rename, never cloned, so Suspend
/// works on any volume.
///
/// **Pause cost:** `captureDisks` (VM paused) clones with `flush: .after` — the clone alone,
/// 0.1–0.45 ms per disk. Every host flush (the clones, the saved RAM, config, metadata) runs in
/// `commit()`, after the resume, so the pause never waits on the disk.
///
/// ## Taking a checkpoint
/// - VM off: `create(in:name:)` does everything.
/// - VM running, `.live`: `prepare(…, kind: .live, holding: runLock)` → pause → `VMManager.save(to: pending.stateURL)`
///   → `pending.captureDisks()` → resume → `pending.commit()`.
/// - VM running, `.diskOnly` (no save, or the device mix fails `validateSaveRestoreSupport`):
///   `prepare(…, kind: .diskOnly)` → pause → `captureDisks()` → resume → `commit()`.
/// - Any failure after `prepare`: `pending.abandon()` (and resume the VM).
///
/// ## Reverting
/// Stop the VM and release its `VZVirtualMachine` (S2b: VZ reads aux storage at creation), call
/// `revert(in:to:holding:)`, build a **new** configuration from the returned spec, then:
/// `restoreStateURL != nil` → restore from it and resume (keep the file — checkpoint states are
/// reusable); otherwise cold boot (`stateMismatch` → show a short notice). A restore that fails
/// late (error 12 arrives ~2 s in) → cold boot from the same, already-reverted disks.
///
/// ## Saved-state invariant (binding)
/// A saved state matches exactly one set of disk bytes. `Suspended.vzvmsave` is:
/// - published only by `commitSavedState` (complete + fingerprinted);
/// - consulted only through `resumePlan` (a fingerprint mismatch discards it);
/// - **used once**: `discardSavedState` right after a successful restore — VZ will happily
///   restore the same file twice, onto disks that have since moved on (S2);
/// - **deleted before** any cold boot, disk edit (add/grow/remove), hardware edit or revert —
///   `discardSavedState`, the one function for all of these.
public enum MachineSnapshots {

    // MARK: Listing

    /// Committed checkpoints, oldest first. Staging (`*.tmp`) and half-deleted (`.*`) folders,
    /// and folders without readable metadata, are skipped.
    public static func list(in bundle: MachineBundle) -> [MachineCheckpoint] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: bundle.checkpointsDirectory.path)
        else { return [] }
        let all = names.compactMap { name -> MachineCheckpoint? in
            guard ShortID.isValid(name) else { return nil }
            return try? readMetadata(bundle.checkpointLayout(id: name))
        }
        return all.sorted { ($0.created, $0.id) < ($1.created, $1.id) }
    }

    /// One committed checkpoint, or `nil`.
    public static func checkpoint(id: String, in bundle: MachineBundle) -> MachineCheckpoint? {
        guard ShortID.isValid(id) else { return nil }
        return try? readMetadata(bundle.checkpointLayout(id: id))
    }

    /// Whether the bundle's volume can take checkpoints at all (APFS clones). The capability
    /// table's `volumeCanClone`.
    public static func canCheckpoint(_ bundle: MachineBundle) -> Bool {
        Storage.volumeSupportsCloning(bundle.url)
    }

    /// Free space for one saved RAM state of `spec` (the file is as big as the touched RAM,
    /// not sparse — S2). Check before Suspend or a live checkpoint; `false` when unknown.
    public static func hasRoomForSavedState(_ bundle: MachineBundle, spec: MachineSpec) -> Bool {
        UInt64(Storage.volumeFreeBytes(at: bundle.url)) >= spec.memoryBytes
    }

    // MARK: Creating

    /// A checkpoint being taken: a staging folder `Checkpoints/<id>.tmp/` that `commit()`
    /// publishes with one `rename(2)`. All state is on disk, so the value is freely `Sendable`
    /// across the VM queue's completions. A crash at any point leaves only a staging folder,
    /// which `completePendingRevert` (run on bundle open) sweeps.
    public struct PendingCheckpoint: Sendable {
        public let bundle: MachineBundle
        public let id: String
        public let name: String
        public let kind: CheckpointKind
        /// The spec the clones belong to (read in `prepare`).
        public let spec: MachineSpec
        let created: Date
        let staging: CheckpointLayout

        /// `.live` only: pass to `VMManager.save(to:)` while paused, before `captureDisks()`.
        /// A staging name: `commit()` flushes and publishes it as `State.vzvmsave`.
        public var stateURL: URL { staging.directory.appendingPathComponent("State-saving.vzvmsave") }
        /// Optional: the GUI may write a PNG here any time before `commit()`.
        public var thumbnailURL: URL { staging.thumbnailURL }
        /// `.live` only: where the caller records the USB media its save detaches, before the
        /// save. `commit()` publishes it with the folder; a revert re-attaches it on resume.
        public var mediaURL: URL { staging.mediaURL }

        /// Clone every disk, aux storage / NVRAM and `config.json` into the staging folder.
        /// **Call with the VM paused or stopped** — pause + clone is what makes the copy
        /// consistent. 0.1–0.45 ms per disk: nothing is flushed here (`flush: .after`;
        /// `commit()` flushes the clones after the resume).
        public func captureDisks() throws {
            let fm = FileManager.default
            if kind == .live, !fm.fileExists(atPath: stateURL.path) {
                throw VeloxError.machine("Saved state missing.")
            }
            try fm.createDirectory(at: staging.disksDirectory, withIntermediateDirectories: true)
            for disk in spec.disks {
                try MachineSnapshots.clone(bundle.diskURL(disk), to: staging.diskURL(id: disk.id),
                                           flush: .after)
            }
            for (live, copy) in [(bundle.auxiliaryStorageURL, staging.auxiliaryStorageURL),
                                 (bundle.nvramURL, staging.nvramURL)]
            where fm.fileExists(atPath: live.path) {
                try MachineSnapshots.clone(live, to: copy, flush: .after)
            }
            try MachineSnapshots.clone(bundle.configURL, to: staging.configURL, flush: .after)
        }

        /// Make the checkpoint durable and visible. **Call after resuming the VM** — this is the
        /// post-pause half: `F_FULLFSYNC`s every clone `captureDisks` made, publishes the saved
        /// RAM as `State.vzvmsave` (`Storage.publishFile`: flush + rename), writes
        /// `checkpoint.json` durably, renames the staging folder to `Checkpoints/<id>/` and
        /// fsyncs `Checkpoints/`.
        @discardableResult
        public func commit() throws -> MachineCheckpoint {
            let fm = FileManager.default
            let layout = bundle.checkpointLayout(id: id)
            // captureDisks must have run: every disk, and the config it pairs with.
            let complete = spec.disks.allSatisfy {
                fm.fileExists(atPath: staging.diskURL(id: $0.id).path)
            } && fm.fileExists(atPath: staging.configURL.path)
            guard complete else {
                throw VeloxError.machine("Checkpoint is incomplete.")
            }
            // The clones were taken with `flush: .after` (VM paused); flush them now, and fail
            // closed like Suspend: a checkpoint published over a clone still only in host RAM
            // would revert to whatever a crash left. Disks and config are required; aux
            // storage / NVRAM exist only for some guests (absent = nothing to flush).
            let required = spec.disks.map { staging.diskURL(id: $0.id) } + [staging.configURL]
            for url in required where Storage.flush(url) != .flushed {
                throw Self.saveFailed("flush \(url.lastPathComponent)")
            }
            for url in [staging.auxiliaryStorageURL, staging.nvramURL]
            where Storage.flush(url) == .failed {
                throw Self.saveFailed("flush \(url.lastPathComponent)")
            }
            if kind == .live, !fm.fileExists(atPath: staging.stateURL.path) {
                guard fm.fileExists(atPath: stateURL.path) else {
                    throw VeloxError.machine("Saved state missing.")
                }
                try Storage.publishFile(stateURL, as: staging.stateURL)
            }
            let meta = MachineCheckpoint(
                id: id, name: name, created: created, kind: kind,
                fingerprint: spec.hardwareFingerprint, diskIDs: spec.disks.map(\.id))
            try JSONManifest.writeDurably(meta, to: staging.metadataURL)
            Storage.fsyncDirectory(staging.disksDirectory)
            Storage.fsyncDirectory(staging.directory)
            guard Darwin.rename(staging.directory.path, layout.directory.path) == 0 else {
                throw Self.saveFailed("rename \(staging.directory.lastPathComponent)")
            }
            Storage.fsyncDirectory(bundle.checkpointsDirectory)
            Log.info("machine: checkpoint \(id) (\(kind.rawValue)) of \(bundle.url.lastPathComponent)")
            return meta
        }

        /// The one checkpoint-save error; the failing step and errno go to the log.
        private static func saveFailed(_ step: String) -> VeloxError {
            Log.warn("machine: checkpoint save couldn't \(step): \(Storage.errnoText())")
            return VeloxError.machine("Couldn't save the checkpoint.")
        }

        /// Throw the staging folder away (a failed save or clone). Safe to call twice.
        public func abandon() {
            try? FileManager.default.removeItem(at: staging.directory)
        }
    }

    /// Start a checkpoint. Validates the volume (clones only) and reads the current spec; the
    /// caller then drives the VM as in the type's overview. `name` empty → "Checkpoint N".
    ///
    /// - Parameter holding: the bundle's run lock, held by the caller for the whole
    ///   prepare → commit (the running VM's lock, or `create`'s). It is a witness: holding it
    ///   is what keeps another process from starting or reverting the VM mid-checkpoint.
    public static func prepare(in bundle: MachineBundle, name: String = "", kind: CheckpointKind,
                               holding runLock: InstanceLock) throws -> PendingCheckpoint {
        _ = runLock
        // A torn revert leaves disks, NVRAM and config from two points in time; cloning that
        // would commit it as a valid checkpoint. Booting the VM finishes the revert first.
        try refusePendingRevert(bundle)
        let spec = try bundle.loadSpec()
        guard canCheckpoint(bundle) else {
            throw VeloxError.machine(cloneUnsupportedReason)
        }
        let fm = FileManager.default
        var id = ShortID.make()
        while fm.fileExists(atPath: bundle.checkpointDirectory(id: id).path)
                || fm.fileExists(atPath: bundle.stagingCheckpointDirectory(id: id).path) {
            id = ShortID.make()
        }
        var label = MachineSpec.normalized(name)
        if label.isEmpty { label = defaultCheckpointName(taken: list(in: bundle).map(\.name)) }
        let staging = CheckpointLayout(directory: bundle.stagingCheckpointDirectory(id: id))
        try fm.createDirectory(at: staging.directory, withIntermediateDirectories: true)
        return PendingCheckpoint(bundle: bundle, id: id, name: label, kind: kind, spec: spec,
                                 created: Date(), staging: staging)
    }

    /// A checkpoint of a VM that isn't running, in one call. Holds the run lock throughout, so
    /// nothing can boot the bundle mid-clone; throws `.machineInUse` while the VM runs. A
    /// suspended VM's state is cloned with its disks (`.live`); a saved state that no longer
    /// fits is discarded by `resumePlan` and the checkpoint is a powered-off one.
    @discardableResult
    public static func create(in bundle: MachineBundle, name: String = "") throws -> MachineCheckpoint {
        let spec = try bundle.loadSpec()
        let lock = try bundle.acquireRunLock(name: spec.name)
        defer { lock.release() }
        var savedState: URL?
        if bundle.hasSavedState {
            switch resumePlan(bundle, spec: spec) {
            case .restore(let url): savedState = url
            // Still there: a powered-off checkpoint would revert to disks it doesn't fit.
            case .discardFailed(let reason): throw VeloxError.machine(reason)
            case .coldBoot, .discarded: break
            }
        }
        let pending = try prepare(in: bundle, name: name,
                                  kind: savedState == nil ? .poweredOff : .live, holding: lock)
        do {
            if let savedState {
                // A clone, never a move: the suspended state stays for the next Start.
                try clone(savedState, to: pending.stateURL, flush: .after)
                // The media its Suspend detached belongs to that state, so to this copy too.
                // A small cache-grade record (losing it only means no re-attach), copied.
                let fm = FileManager.default
                if fm.fileExists(atPath: bundle.hotPluggedMediaURL.path) {
                    try fm.copyItem(at: bundle.hotPluggedMediaURL, to: pending.mediaURL)
                }
            }
            try pending.captureDisks()
            copyThumbnail(from: bundle.thumbnailURL, to: pending.thumbnailURL)
            return try pending.commit()
        } catch {
            pending.abandon()
            throw error
        }
    }

    /// Replace `target` with a copy of the PNG at `source`; nothing when there is none. Best
    /// effort: a thumbnail is cosmetic.
    public static func copyThumbnail(from source: URL, to target: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: source.path) else { return }
        try? fm.removeItem(at: target)
        try? fm.copyItem(at: source, to: target)
    }

    // MARK: Renaming / deleting

    /// Rename a checkpoint (durable metadata rewrite). Names follow `MachineSpec.validateName`.
    /// Under the checkpoints lock, so it can't race a delete or a Move's copy.
    @discardableResult
    public static func rename(_ id: String, to name: String,
                              in bundle: MachineBundle) throws -> MachineCheckpoint {
        let label = try MachineSpec.validateName(name)
        let lock = try checkpointsLock(bundle)
        defer { lock.release() }
        guard var meta = checkpoint(id: id, in: bundle) else {
            throw VeloxError.machine("Checkpoint not found.")
        }
        meta.name = label
        try JSONManifest.writeDurably(meta, to: bundle.checkpointLayout(id: id).metadataURL)
        return meta
    }

    /// Delete a checkpoint: rename it to a hidden `.<id>.deleting` (atomic: it leaves the list
    /// at once and never appears half-deleted), then remove it. A crash in between leaves a
    /// hidden folder that the next open sweeps. Refused while a revert to it is pending. Never
    /// touches the live disks, so it is allowed while the VM runs.
    ///
    /// Holds the checkpoints lock across check → rename, the same lock `revert` holds across its
    /// check → journal, so a concurrent revert (any process) either journals first (delete is
    /// refused) or finds the checkpoint gone before journaling (the revert is refused). Never a
    /// journal naming a deleted checkpoint.
    public static func delete(_ id: String, in bundle: MachineBundle) throws {
        guard ShortID.isValid(id) else { throw VeloxError.machine("Checkpoint not found.") }
        let lock = try checkpointsLock(bundle)
        defer { lock.release() }
        if let journal = readJournal(bundle), journal.checkpointID == id {
            throw VeloxError.machine("A revert to this checkpoint is pending.")
        }
        let fm = FileManager.default
        let dir = bundle.checkpointDirectory(id: id)
        guard fm.fileExists(atPath: dir.path) else { return }
        let doomed = bundle.checkpointsDirectory.appendingPathComponent(".\(id).deleting")
        try? fm.removeItem(at: doomed)
        guard Darwin.rename(dir.path, doomed.path) == 0 else {
            throw VeloxError.machine("Couldn't delete the checkpoint: \(Storage.errnoText()).")
        }
        Storage.fsyncDirectory(bundle.checkpointsDirectory)
        try? fm.removeItem(at: doomed)
    }

    // MARK: Reverting

    /// What a revert left behind, for the caller to boot from.
    public struct RevertOutcome: Sendable, Equatable {
        public let checkpoint: MachineCheckpoint
        /// The spec now in `config.json`: the checkpoint's hardware, the current name, notes
        /// and view settings. Build the new VZ configuration from this.
        public let spec: MachineSpec
        /// Restore from this, then resume. `nil` → cold boot. Never unlink it: checkpoint
        /// states are reusable (S2b reverted twice from one).
        public let restoreStateURL: URL?
        /// The USB media to re-attach after resuming from `restoreStateURL` (may not exist:
        /// nothing was attached). Nil exactly when `restoreStateURL` is. Never unlinked either.
        public let restoreMediaURL: URL?
        /// A `.live` checkpoint whose state no longer fits this build's hardware (fingerprint
        /// mismatch): cold boot with a short notice.
        public let stateMismatch: Bool
    }

    private struct RevertJournal: Codable {
        let checkpointID: String
        let started: Date
    }

    /// Revert the bundle's disks, aux storage / NVRAM and hardware config to checkpoint `id`.
    ///
    /// **The VM must be stopped and its `VZVirtualMachine` released.** Crash-safe via
    /// `Revert.journal`: journal → discard the suspended state (saved-state invariant) → clone
    /// each file to `<name>.tmp` → `rename` over the live one → restore config → drop disk
    /// files the restored spec no longer has → clear the journal. Every step is idempotent, so
    /// `completePendingRevert` simply runs it again.
    ///
    /// - Parameter holding: the run lock if the caller holds it across stop → revert → boot;
    ///   `nil` → taken here (throws `.machineInUse` while the VM runs).
    @discardableResult
    public static func revert(in bundle: MachineBundle, to id: String,
                              holding runLock: InstanceLock? = nil) throws -> RevertOutcome {
        let current = try bundle.loadSpec()
        let lock = runLock == nil ? try bundle.acquireRunLock(name: current.name) : nil
        defer { lock?.release() }
        guard canCheckpoint(bundle) else {
            throw VeloxError.machine(cloneUnsupportedReason)
        }
        // Check and journal under the checkpoints lock (see `delete`): a journal that can't
        // complete would wedge the bundle. Once journaled, delete refuses this checkpoint.
        let meta: MachineCheckpoint
        do {
            let cpLock = try checkpointsLock(bundle)
            defer { cpLock.release() }
            guard let found = checkpoint(id: id, in: bundle) else {
                throw VeloxError.machine("Checkpoint not found.")
            }
            let layout = bundle.checkpointLayout(id: id)
            let fm = FileManager.default
            guard fm.fileExists(atPath: layout.configURL.path),
                  found.diskIDs.allSatisfy({ fm.fileExists(atPath: layout.diskURL(id: $0).path) })
            else { throw VeloxError.machine("Checkpoint is missing a disk.") }
            try JSONManifest.writeDurably(RevertJournal(checkpointID: id, started: Date()),
                                          to: bundle.revertJournalURL)
            meta = found
        }
        return try runRevert(bundle, meta: meta)
    }

    /// Run on every bundle open, before anything reads the disks: finishes a revert a crash
    /// interrupted (the disks would otherwise be a mix of two points in time) and sweeps
    /// leftovers — staging checkpoints, half-deleted ones, `*.tmp` disk clones, a torn
    /// saved-state staging file. Returns the outcome when a revert was completed (the caller
    /// may restore from `restoreStateURL` or cold boot), `nil` when there was nothing to do.
    ///
    /// A journal naming a checkpoint that is gone throws and keeps the journal: the disks
    /// can't be trusted, and that must stay loud rather than boot a half-reverted machine.
    @discardableResult
    public static func completePendingRevert(_ bundle: MachineBundle,
                                             holding runLock: InstanceLock? = nil)
        throws -> RevertOutcome? {
        let current = try bundle.loadSpec()
        let lock = runLock == nil ? try bundle.acquireRunLock(name: current.name) : nil
        defer { lock?.release() }
        var outcome: RevertOutcome?
        if FileManager.default.fileExists(atPath: bundle.revertJournalURL.path) {
            guard let journal = readJournal(bundle),
                  let meta = checkpoint(id: journal.checkpointID, in: bundle) else {
                throw VeloxError.machine("An interrupted revert can't be finished.")
            }
            Log.warn("machine: finishing interrupted revert of \(bundle.url.lastPathComponent)")
            outcome = try runRevert(bundle, meta: meta)
        }
        sweep(bundle)
        return outcome
    }

    /// Whether a revert is journaled and unfinished.
    public static func hasPendingRevert(_ bundle: MachineBundle) -> Bool {
        FileManager.default.fileExists(atPath: bundle.revertJournalURL.path)
    }

    /// Refuse a disk or checkpoint mutation while a revert is unfinished: booting finishes it.
    static func refusePendingRevert(_ bundle: MachineBundle) throws {
        if hasPendingRevert(bundle) { throw VeloxError.machine("Revert pending. Open the VM first.") }
    }

    private static func runRevert(_ bundle: MachineBundle, meta: MachineCheckpoint) throws
        -> RevertOutcome {
        let fm = FileManager.default
        let layout = bundle.checkpointLayout(id: meta.id)
        let saved = try JSONManifest.decoder.decode(
            MachineSpec.self, from: Data(contentsOf: layout.configURL))

        // Saved-state invariant: the suspended state belongs to the disks we are replacing.
        try discardSavedState(bundle)

        // Clone → .tmp → rename, per file. A missing source in the checkpoint means "this
        // file didn't exist then" (e.g. NVRAM before the first EFI boot) → remove the live one.
        var pairs = meta.diskIDs.map { (layout.diskURL(id: $0), bundle.diskURL(id: $0)) }
        pairs += [(layout.auxiliaryStorageURL, bundle.auxiliaryStorageURL),
                  (layout.nvramURL, bundle.nvramURL)]
        try fm.createDirectory(at: bundle.disksDirectory, withIntermediateDirectories: true)
        for (source, live) in pairs {
            let tmp = live.appendingPathExtension("tmp")
            try? fm.removeItem(at: tmp)
            if fm.fileExists(atPath: source.path) {
                try clone(source, to: tmp)
                // `clone` flushed the (checkpoint) source first; the rename is made durable by
                // the directory fsyncs below.
                guard Darwin.rename(tmp.path, live.path) == 0 else {
                    throw VeloxError.machine("Couldn't revert: \(Storage.errnoText()).")
                }
            } else if meta.diskIDs.contains(where: { bundle.diskURL(id: $0) == live }) {
                throw VeloxError.machine("Checkpoint is missing a disk.")
            } else {
                try? fm.removeItem(at: live)
            }
        }
        Storage.fsyncDirectory(bundle.disksDirectory)
        Storage.fsyncDirectory(bundle.url)

        // The checkpoint's hardware; the user's current labels and view settings — read now,
        // under config.lock (§14), so a field-wise writer or the last session's bookkeeping
        // since the caller first read the spec isn't reverted.
        let spec = try bundle.updateSpec { current in
            var merged = saved
            merged.adoptViewFields(from: current)
            merged.firstBootedAt = current.firstBootedAt ?? saved.firstBootedAt
            merged.installCompletedAt = current.installCompletedAt ?? saved.installCompletedAt
            merged.lastBooted = current.lastBooted
            current = merged
        }

        // Disks added after the checkpoint are no longer in the spec: nothing could ever
        // attach them again, so they go (the revert confirm already says current state is lost).
        let keep = Set(spec.disks.map { bundle.diskURL($0).lastPathComponent })
        for name in (try? fm.contentsOfDirectory(atPath: bundle.disksDirectory.path)) ?? []
        where name.hasSuffix(".img") && !keep.contains(name) {
            try? fm.removeItem(at: bundle.disksDirectory.appendingPathComponent(name))
        }
        Storage.fsyncDirectory(bundle.disksDirectory)

        try? fm.removeItem(at: bundle.revertJournalURL)
        Storage.fsyncDirectory(bundle.url)

        let hasState = meta.kind == .live && fm.fileExists(atPath: layout.stateURL.path)
        let fits = hasState && spec.hardwareFingerprint == meta.fingerprint
        Log.info("machine: reverted \(bundle.url.lastPathComponent) to checkpoint \(meta.id)"
                 + (fits ? " (live)" : ""))
        return RevertOutcome(checkpoint: meta, spec: spec,
                             restoreStateURL: fits ? layout.stateURL : nil,
                             restoreMediaURL: fits ? layout.mediaURL : nil,
                             stateMismatch: hasState && !fits)
    }

    // MARK: Saved state (Suspend)

    /// What to do with a suspended VM's saved state at Start.
    public enum ResumePlan: Sendable, Equatable {
        /// No saved state: cold boot.
        case coldBoot
        /// Restore from this URL, then resume, then `discardSavedState` (use once).
        case restore(URL)
        /// A saved state existed but didn't match the current hardware (or had no
        /// fingerprint); it has been discarded. Cold boot with a short notice.
        case discarded
        /// A saved state didn't match, but removing it failed — it is still there. Start must
        /// fail with this message: a cold boot would move the disks on under a state a later
        /// Start (or a checkpoint) would still pick up.
        case discardFailed(String)
    }

    /// Publish a finished Suspend (call after the VM has stopped): write the fingerprint of
    /// `spec` (the spec the VM was built from) durably, then publish `savedStateStagingURL` as
    /// `Suspended.vzvmsave` with `Storage.publishFile` (`F_FULLFSYNC` + `rename(2)` + directory
    /// fsync). No clone, so Suspend works on any volume — exFAT, HFS+ and SMB included. The
    /// fingerprint lands first, so a published state is never without one; a crash before the
    /// rename leaves the staging file for `resumePlan` / the open sweep.
    public static func commitSavedState(_ bundle: MachineBundle, spec: MachineSpec) throws {
        let fm = FileManager.default
        let staging = bundle.savedStateStagingURL
        guard fm.fileExists(atPath: staging.path) else {
            throw VeloxError.machine("Saved state missing.")
        }
        try JSONManifest.writeDurably(SavedStateStamp(fingerprint: spec.hardwareFingerprint),
                                      to: bundle.savedStateFingerprintURL)
        try Storage.publishFile(staging, as: bundle.savedStateURL)
    }

    /// `spec` with its install ISO at `path` marked detached — what a live Eject writes to
    /// disk, and what the running boot's spec must become too: Suspend fingerprints the boot's
    /// spec, and the next Start compares that against the on-disk one, so leaving the ISO in
    /// the boot's copy would discard the state. Unchanged when the media isn't that ISO.
    public static func ejectingInstallMedia(_ spec: MachineSpec, path: String) -> MachineSpec {
        guard var media = spec.installMedia, media.path == path else { return spec }
        var spec = spec
        media.attached = false
        spec.installMedia = media
        return spec
    }

    /// The contents of `Suspended.fingerprint`.
    private struct SavedStateStamp: Codable { let fingerprint: String }

    /// Decide how Start treats a saved state, enforcing the fingerprint: a state taken with
    /// different hardware is discarded here (`.discarded`), never handed to VZ to fail with
    /// error 12. A torn staging file from a crashed save is removed too.
    public static func resumePlan(_ bundle: MachineBundle, spec: MachineSpec) -> ResumePlan {
        let fm = FileManager.default
        try? fm.removeItem(at: bundle.savedStateStagingURL)
        guard fm.fileExists(atPath: bundle.savedStateURL.path) else {
            try? fm.removeItem(at: bundle.savedStateFingerprintURL)
            return .coldBoot
        }
        let stored = (try? Data(contentsOf: bundle.savedStateFingerprintURL)).flatMap {
            try? JSONManifest.decoder.decode(SavedStateStamp.self, from: $0).fingerprint
        }
        if stored == spec.hardwareFingerprint { return .restore(bundle.savedStateURL) }
        do { try discardSavedState(bundle) } catch {
            Log.warn("VM \(spec.id): stale saved state not removed (\(error.localizedDescription))")
            return .discardFailed("Couldn't remove saved state.")
        }
        return .discarded
    }

    /// Delete the suspended state (+ fingerprint + any staging file), then fsync the bundle
    /// directory so the deletion survives a crash. The **one** call for every point where the
    /// invariant demands it: after a successful restore (use once), after a resume that failed
    /// once the state was consumed (a fingerprint-matched state whose restore failed is kept:
    /// `ResumeFailedStateKept`; only Start Fresh / a mismatch discards it), before a cold boot,
    /// before any disk or hardware edit, and before a revert.
    public static func discardSavedState(_ bundle: MachineBundle) throws {
        let fm = FileManager.default
        var removed = false
        for url in [bundle.savedStateURL, bundle.savedStateFingerprintURL,
                    bundle.savedStateStagingURL] where fm.fileExists(atPath: url.path) {
            try fm.removeItem(at: url)
            removed = true
        }
        if removed { Storage.fsyncDirectory(bundle.url) }
    }

    // MARK: First boot

    /// Whether `spec`'s VM has now provably booted a guest, so `firstBootedAt` may be stamped
    /// (`MachineConfigurationBuilder.bootISO`'s "fail loudly before the first boot" ends then).
    /// - macOS: a VZ start (`started`). Nothing boots a macOS VM before its install completed.
    /// - Linux: a disk holds data (`diskHoldsData`). A VZ start alone proves nothing: a run that
    ///   never left the EFI firmware (a non-bootable ISO, a Secure Boot refusal) starts too.
    ///   A blank disk is sparse (`Storage.createBlankDisk`) — growing it allocates nothing — so
    ///   allocated blocks mean a guest wrote it, or an imported disk came with an OS.
    /// Decided on events only: at a boot (before the hardware is built, from what earlier runs
    /// left) and when a run ends — never polled.
    public static func provesFirstBoot(_ spec: MachineSpec, started: Bool, diskHoldsData: Bool) -> Bool {
        guard spec.firstBootedAt == nil else { return false }
        switch spec.guest {
        case .macOS: return started
        case .linux: return diskHoldsData
        }
    }

    /// Whether any of `spec`'s disks has allocated blocks (`provesFirstBoot`). One `stat` each.
    public static func diskHoldsData(_ bundle: MachineBundle, spec: MachineSpec) -> Bool {
        spec.disks.contains { disk in
            var st = stat()
            return stat(bundle.diskURL(disk).path, &st) == 0 && st.st_blocks > 0
        }
    }

    /// Stamp `firstBootedAt` (only that field, under `config.lock`) when the bundle proves a
    /// boot (`provesFirstBoot` with `started: false` — a run that ended, or the next boot).
    /// Returns the written spec, or nil when nothing was stamped.
    @discardableResult
    public static func recordFirstBootIfProven(_ bundle: MachineBundle, at date: Date = Date()) -> MachineSpec? {
        guard let spec = try? bundle.loadSpec(),
              provesFirstBoot(spec, started: false, diskHoldsData: diskHoldsData(bundle, spec: spec))
        else { return nil }
        return try? bundle.updateSpec { if $0.firstBootedAt == nil { $0.firstBootedAt = date } }
    }

    // MARK: Helpers

    /// Why a checkpoint or revert is refused on a volume without APFS clones.
    public static let cloneUnsupportedReason = Storage.cloneUnsupportedReason

    /// "Checkpoint N" with the smallest N ≥ 1 not in `taken`, so deleting one and taking
    /// another never repeats a name still listed.
    static func defaultCheckpointName(taken: [String]) -> String {
        let used = Set(taken)
        var n = 1
        while used.contains("Checkpoint \(n)") { n += 1 }
        return "Checkpoint \(n)"
    }

    /// `Storage.cloneDataDisk` with no full-copy fallback (§10: the one clone path). The only
    /// clone call in this file. `.after`: the caller `Storage.flush`es the clone later.
    static func clone(_ src: URL, to dst: URL, flush: Storage.CloneFlush = .before) throws {
        try Storage.cloneDataDisk(from: src, to: dst, requireClone: true, flush: flush)
    }

    /// The bundle's checkpoints lock (short-lived `FileLock`, not `run.lock`: delete must work
    /// while the VM runs). Serializes rename and delete against a revert's check-then-journal
    /// and a Move's copy, across processes. Lock order: `run.lock` → `config.lock` → this.
    static func checkpointsLock(_ bundle: MachineBundle) throws -> FileLock {
        try FileManager.default.createDirectory(at: bundle.checkpointsDirectory,
                                                withIntermediateDirectories: true)
        return try FileLock(at: bundle.checkpointsLockURL, what: "checkpoint list")
    }

    private static func readMetadata(_ layout: CheckpointLayout) throws -> MachineCheckpoint {
        try JSONManifest.decoder.decode(MachineCheckpoint.self,
                                        from: Data(contentsOf: layout.metadataURL))
    }

    private static func readJournal(_ bundle: MachineBundle) -> RevertJournal? {
        guard let data = try? Data(contentsOf: bundle.revertJournalURL),
              let journal = try? JSONManifest.decoder.decode(RevertJournal.self, from: data),
              ShortID.isValid(journal.checkpointID) else { return nil }
        return journal
    }

    /// Remove crash leftovers. Call only while holding the run lock with nothing in flight.
    private static func sweep(_ bundle: MachineBundle) {
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: bundle.checkpointsDirectory.path)) ?? []
        where name.hasSuffix(".tmp") || (name.hasPrefix(".") && name.hasSuffix(".deleting")) {
            try? fm.removeItem(at: bundle.checkpointsDirectory.appendingPathComponent(name))
        }
        for name in (try? fm.contentsOfDirectory(atPath: bundle.disksDirectory.path)) ?? []
        where name.hasSuffix(".img.tmp") {
            try? fm.removeItem(at: bundle.disksDirectory.appendingPathComponent(name))
        }
        for url in [bundle.auxiliaryStorageURL, bundle.nvramURL].map({ $0.appendingPathExtension("tmp") })
        + [bundle.savedStateStagingURL] {
            try? fm.removeItem(at: url)
        }
    }
}
