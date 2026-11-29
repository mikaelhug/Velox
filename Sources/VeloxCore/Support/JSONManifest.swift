import Foundation

/// The one shared "persist a small JSON manifest under `~/.velox`, durably" helper.
///
/// `WorkspaceStore` and `RemoteHostStore` had byte-identical copies of the encoder, the
/// decoder, `backup()` and `writeDurably()` — differing only in which `Paths` constant they
/// named. That is the duplication CLAUDE.md §10 exists to prevent, and the same shape as the
/// four copies of an EINTR-retrying `writeAll` that `82a7044` folded into `FDIO.writeAll`
/// "so the retry semantics can't drift apart". The durability sequence here is subtle enough
/// that two copies would eventually disagree about it.
///
/// `JSONManifest.File` goes one level up: the **list stores** (`RemoteHostStore`,
/// `MachineStore`, `MachineNetworkStore`) share one load / mutate / quarantine skeleton —
/// missing file = empty, unreadable file = the store's own `…Unreadable` error, every
/// mutation a read-modify-write under the store's `FileLock` with a `.bak`, and a
/// user-initiated quarantine that re-checks under the lock. Each store supplies only its
/// paths, its name, its errors and its validation.
///
/// What stays with each store: its manifest type, its `Paths` constants, its validation
/// rules, and what a missing or unreadable file means — those genuinely differ.
/// `WorkspaceStore` keeps its own load (a workspace manifest always has at least one entry,
/// migrates the legacy disk, and fails loud with no quarantine: it is the only record of
/// where a `data.img` lives), using only the encoder/backup/durable-write pieces here.
enum JSONManifest {
    /// Pretty-printed and key-sorted so a hand-edit produces a small, readable diff, with
    /// ISO-8601 dates so the file stays portable.
    static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }

    static var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    /// Keep the last good copy alongside the live one. Cheap insurance: these files are the
    /// only record of where a relocated workspace's disk lives, and of how to reach a
    /// configured server.
    static func backup(_ target: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: target.path) else { return }
        let bak = backupURL(for: target)
        try? fm.removeItem(at: bak)
        try? fm.copyItem(at: target, to: bak)
    }

    /// Where `backup` keeps `target`'s last good copy.
    static func backupURL(for target: URL) -> URL { target.appendingPathExtension("bak") }

    /// `candidate`, or `candidate-2`, `-3`… — the first name with nothing at it, nor at it plus
    /// the `alsoFree` extension. A quarantine never replaces an earlier one (two resets in the
    /// same second would otherwise delete the first bad file).
    static func unusedURL(_ candidate: URL, alsoFree ext: String) -> URL {
        let fm = FileManager.default
        func taken(_ u: URL) -> Bool {
            fm.fileExists(atPath: u.path) || fm.fileExists(atPath: u.appendingPathExtension(ext).path)
        }
        var url = candidate
        var n = 2
        while taken(url) {
            url = candidate.deletingLastPathComponent()
                .appendingPathComponent(candidate.lastPathComponent + "-\(n)")
            n += 1
        }
        return url
    }

    /// Temp file → fsync → `rename(2)` → fsync the directory.
    ///
    /// `Data.write(.atomic)` gets the rename but **not** the directory fsync, so a crash can
    /// leave the directory entry unwritten even though the bytes are on disk — losing the
    /// only record of where a relocated workspace lives.
    static func writeDurably<T: Encodable>(_ value: T, to target: URL) throws {
        try Paths.ensureRoot()
        let tmp = target.appendingPathExtension("tmp")
        let data = try encoder.encode(value)
        try? FileManager.default.removeItem(at: tmp)
        try data.write(to: tmp)
        if let handle = try? FileHandle(forWritingTo: tmp) {
            try? handle.synchronize()
            try? handle.close()
        }
        guard Darwin.rename(tmp.path, target.path) == 0 else {
            let err = errno
            try? FileManager.default.removeItem(at: tmp)
            throw VeloxError.socketSetupFailed("rename(\(target.lastPathComponent))", err)
        }
        Storage.fsyncDirectory(target.deletingLastPathComponent())
    }

    // MARK: - List stores

    /// One list manifest's on-disk identity and failure policy. Built per call from `Paths`
    /// (computed, so a sandboxed `VELOX_HOME` is honoured).
    struct File<Manifest: RevisionedManifest> {
        /// The manifest file.
        let url: URL
        /// Its own cross-process lock (never `engine.lock`).
        let lockURL: URL
        /// Lower-case noun for lock messages and the log ("remote host list").
        let what: String
        /// The store's "exists but can't be parsed" error, given the underlying cause.
        let unreadable: (String) -> VeloxError
        /// Thrown by `quarantineCorrupt` when the file reads correctly under the lock.
        let readsCorrectly: VeloxError
        /// What a missing file means.
        let empty: () -> Manifest

        /// The manifest as it is on disk: missing → `empty()`, unreadable → `unreadable`.
        func load() throws -> Manifest {
            guard FileManager.default.fileExists(atPath: url.path) else { return empty() }
            let data: Data
            do { data = try Data(contentsOf: url) }
            catch { throw unreadable(error.localizedDescription) }
            do { return try JSONManifest.decoder.decode(Manifest.self, from: data) }
            catch { throw unreadable(error.localizedDescription) }
        }

        /// Apply `body` under the exclusive lock to a copy re-read from disk inside it (so two
        /// processes can't drop each other's entries), validate, bump `revision`, keep a
        /// `.bak` of the last good copy, write durably.
        @discardableResult
        func mutate(validate: (Manifest) throws -> Void,
                    _ body: (inout Manifest) throws -> Void) throws -> Manifest {
            try Paths.ensureRoot()
            let lock = try FileLock(at: lockURL, what: what)
            defer { lock.release() }
            var manifest = try load()
            try body(&manifest)
            try validate(manifest)
            manifest.revision &+= 1
            JSONManifest.backup(url)
            try JSONManifest.writeDurably(manifest, to: url)
            return manifest
        }

        /// Move an unreadable manifest aside (`<name>.corrupt-<unix time>`), returning where it
        /// went. **User-initiated only.** A corrupt file fails every `mutate` — including the
        /// delete that would remove the offending entry — so without this the list is wedged.
        /// Re-checks under the lock: the corruption verdict was reached earlier, and the user
        /// may have fixed the file by hand since; a file that reads correctly now is left alone
        /// (`readsCorrectly`). The bad file is preserved, not deleted, so a hand-repair is still
        /// possible.
        ///
        /// The `.bak` goes aside with it (`<name>.corrupt-<unix time>.bak`): it is the last good
        /// list, and left in place the second write of the new list would overwrite it
        /// (`backup` copies the live file over `.bak`; the first write has no live file to copy).
        /// Neither move ever replaces an earlier quarantine: a name already taken gets a suffix.
        @discardableResult
        func quarantineCorrupt() throws -> URL {
            try Paths.ensureRoot()
            let lock = try FileLock(at: lockURL, what: what)
            defer { lock.release() }
            if (try? load()) != nil { throw readsCorrectly }
            let fm = FileManager.default
            let quarantined = JSONManifest.unusedURL(
                url.appendingPathExtension("corrupt-\(Int(Date().timeIntervalSince1970))"),
                alsoFree: "bak")
            guard fm.fileExists(atPath: url.path) else { return quarantined }
            try fm.moveItem(at: url, to: quarantined)
            Log.warn("\(what): quarantined an unreadable manifest to \(quarantined.lastPathComponent)")
            let bak = JSONManifest.backupURL(for: url)
            if fm.fileExists(atPath: bak.path) {
                let keptBak = quarantined.appendingPathExtension("bak")
                do {
                    try fm.moveItem(at: bak, to: keptBak)
                    Log.warn("\(what): kept the last good copy as \(keptBak.lastPathComponent)")
                } catch {
                    // The live file is already aside; a .bak that couldn't move stays where it
                    // was (the next write may replace it), so say so rather than fail the reset.
                    Log.warn("\(what): couldn't move \(bak.lastPathComponent) aside: \(error.localizedDescription)")
                }
            }
            Storage.fsyncDirectory(url.deletingLastPathComponent())
            return quarantined
        }
    }
}

/// A list manifest whose every write bumps `revision`, so a caller holding a stale snapshot
/// can tell. Adopted by the manifests `JSONManifest.File` manages.
protocol RevisionedManifest: Codable {
    var revision: Int { get set }
}

extension Date {
    /// This date truncated to whole seconds. The manifest coder writes ISO-8601 without
    /// fractions, so a value stamped with this compares equal to itself after a save/load
    /// round trip.
    public var wholeSeconds: Date {
        Date(timeIntervalSince1970: timeIntervalSince1970.rounded(.down))
    }
}
