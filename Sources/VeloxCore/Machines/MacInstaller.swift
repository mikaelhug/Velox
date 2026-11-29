import Foundation
@preconcurrency import Virtualization

/// Installs macOS into a Velox VM bundle: find a restore image, cache it, give the bundle its
/// hardware identity, run `VZMacOSInstaller` on the VM's own queue.
///
/// The flow the New VM sheet drives (S7 measured ~6 min from a cached IPSW):
/// ```swift
/// let image = try await MacInstaller.fetchLatestSupported()         // catalog lookup only
/// try MacInstaller.checkRequirements(spec: spec, image: image)      // before any download
/// let ipsw = try await MacInstaller.cachedRestoreImage(image) { p in … }  // resumable download
/// let spec = try MacInstaller.prepare(bundle: bundle, image: image, holding: runLock)
/// try await MacInstaller.install(spec: spec, bundle: bundle, restoreImage: ipsw,
///                                manager: manager) { fraction in … }
/// // first boot, optionally skipping Setup Assistant:
/// let options = try MacInstaller.startOptions(provisioning: account)
/// manager.start(configuration: try MachineConfigurationBuilder.build(spec: spec, bundle: bundle),
///               options: options) { … }
/// ```
///
/// Account details for provisioning (`Provisioning`) are passed straight through to
/// `VZMacGuestProvisioningOptions` and **never stored** — not in the spec, the bundle, the
/// manifest or a log (CLAUDE.md §12's no-stored-credentials rule carries over). The guest keeps
/// auto-login and Remote Login on its own after that first boot (S7).
public enum MacInstaller {
    /// A restore image as plain Sendable values (VZ's object isn't Sendable).
    public struct RestoreImage: Sendable, Equatable {
        /// Remote (Apple's CDN) for a catalog lookup, a file URL for a loaded IPSW.
        public let url: URL
        public let buildVersion: String
        public let majorVersion: Int
        public let minorVersion: Int
        public let patchVersion: Int
        /// `VZMacHardwareModel.dataRepresentation` of the most featureful configuration this
        /// Mac supports, or nil when this Mac can run none of it (the guest is newer than the
        /// host can virtualize).
        public let hardwareModel: Data?
        public let minimumCPUCount: Int
        public let minimumMemoryBytes: UInt64

        /// "macOS 27.2.1 (26B131)".
        public var displayName: String {
            let patch = patchVersion > 0 ? ".\(patchVersion)" : ""
            return "macOS \(majorVersion).\(minorVersion)\(patch) (\(buildVersion))"
        }

        /// This Mac can install and run it.
        public var isSupported: Bool { hardwareModel != nil }

        public init(url: URL, buildVersion: String, majorVersion: Int, minorVersion: Int,
                    patchVersion: Int, hardwareModel: Data?, minimumCPUCount: Int,
                    minimumMemoryBytes: UInt64) {
            self.url = url
            self.buildVersion = buildVersion
            self.majorVersion = majorVersion
            self.minorVersion = minorVersion
            self.patchVersion = patchVersion
            self.hardwareModel = hardwareModel
            self.minimumCPUCount = minimumCPUCount
            self.minimumMemoryBytes = minimumMemoryBytes
        }

        init(_ image: VZMacOSRestoreImage) {
            let v = image.operatingSystemVersion
            let requirements = image.mostFeaturefulSupportedConfiguration
            let model = requirements?.hardwareModel
            self.init(url: image.url, buildVersion: image.buildVersion,
                      majorVersion: v.majorVersion, minorVersion: v.minorVersion,
                      patchVersion: v.patchVersion,
                      hardwareModel: (model?.isSupported ?? false) ? model?.dataRepresentation : nil,
                      minimumCPUCount: requirements.map { Int($0.minimumSupportedCPUCount) } ?? 0,
                      minimumMemoryBytes: requirements?.minimumSupportedMemorySize ?? 0)
        }
    }

    // MARK: - Restore images

    /// The newest macOS this Mac supports, from Apple's catalog (a lookup — downloads nothing).
    /// Cancelling the task returns at once with `CancellationError`: VZ's lookup can't be
    /// cancelled and may take long to answer (offline, a slow network), and its late answer is
    /// ignored — the continuation is resumed exactly once, by whichever comes first.
    public static func fetchLatestSupported() async throws -> RestoreImage {
        let slot = Locked<CheckedContinuation<RestoreImage, Error>?>(nil)
        let take: @Sendable () -> CheckedContinuation<RestoreImage, Error>? = {
            slot.withLock { c in defer { c = nil }; return c }
        }
        do {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation {
                    (c: CheckedContinuation<RestoreImage, Error>) in
                    slot.value = c
                    // A cancel before the line above found no continuation to resume.
                    if Task.isCancelled { take()?.resume(throwing: CancellationError()); return }
                    VZMacOSRestoreImage.fetchLatestSupported { result in
                        take()?.resume(with: result.map(RestoreImage.init))
                    }
                }
            } onCancel: {
                take()?.resume(throwing: CancellationError())
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw VeloxError.machine("Can't reach Apple's catalog: \(error.localizedDescription)")
        }
    }

    /// Read a local `.ipsw` (one the user picked, or the cache). Throws for a file that isn't a
    /// restore image.
    public static func load(ipsw url: URL) async throws -> RestoreImage {
        do {
            return try await withCheckedThrowingContinuation {
                (c: CheckedContinuation<RestoreImage, Error>) in
                VZMacOSRestoreImage.load(from: url) { result in
                    c.resume(with: result.map(RestoreImage.init))
                }
            }
        } catch {
            throw VeloxError.machine("Not a macOS restore image.")
        }
    }

    /// Where `image` lives in the IPSW cache: `~/.velox/cache/ipsw/<build>.ipsw`.
    public static func cacheURL(for image: RestoreImage) -> URL {
        Paths.ipswCache.appendingPathComponent("\(cacheName(image.buildVersion)).ipsw")
    }

    /// A build version made safe as a file name (it comes from a remote catalog).
    package static func cacheName(_ build: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        let clean = String(build.filter { allowed.contains($0) }.prefix(32))
        return clean.isEmpty || clean.hasPrefix(".") ? "restore" : clean
    }

    /// The progress note while another flow downloads the same build.
    public static let waitingNote = "Waiting for download…"

    /// The local IPSW for `image`: itself when it's already a file, the cache entry when one
    /// is complete, otherwise a resumable download into the cache (`Downloader` — the one
    /// download path, §10; cancelling the task keeps the partial file for next time).
    /// `progress` gets bytes written and the total (when known), or `waitingNote` while another
    /// flow downloads the same build — this one waits and takes its file. The result is re-read with
    /// `load(ipsw:)` so a corrupt download fails here, not 5 minutes into the installer.
    ///
    /// The returned hold keeps a cached image's download lock from its verification on, so a
    /// Clear or eviction can't delete it before `install` reads it: pass it to `install`, which
    /// releases it when the install ends (or `release()` it if the install never runs).
    public static func cachedRestoreImage(_ image: RestoreImage,
                                          progress: @escaping @Sendable (Downloader.DownloadProgress) -> Void)
        async throws -> RestoreImageHold {
        if image.url.isFileURL { return RestoreImageHold(url: image.url, hold: nil) }
        let dest = cacheURL(for: image)
        prepareCacheDirectory(Paths.ipswCache)
        while !FileManager.default.fileExists(atPath: dest.path) {
            // `reuseExisting`: re-checked under the download lock — a concurrent flow may have
            // finished this build while we looked.
            do {
                try await Downloader.download(from: image.url, to: dest, idleTimeout: 120,
                                              reuseExisting: true, progress: progress)
            } catch let failure as Downloader.Failure where failure.isBusy {
                // Another flow is fetching this build: wait for it, then take its file.
                progress(Downloader.DownloadProgress(written: 0, total: nil, note: waitingNote))
                try await Downloader.waitUntilUnlocked(dest)
            }
        }
        // Mark `dest` in use from its verification through the install. Shared with any other
        // install of this build in the process (`holdInUse` is reference-counted), so whichever
        // ends first can't leave the other unprotected. Nil only while something outside this
        // process holds the lock, which protects the file while it does.
        let hold = RestoreImageHold(url: dest, hold: Downloader.holdInUse(dest))
        do {
            let loaded: RestoreImage
            do { loaded = try await load(ipsw: dest) } catch {
                try? FileManager.default.removeItem(at: dest)
                throw VeloxError.machine("Download damaged. Try again.")
            }
            guard loaded.buildVersion == image.buildVersion else {
                try? FileManager.default.removeItem(at: dest)
                throw VeloxError.machine("Download damaged. Try again.")
            }
        } catch {
            hold.release()
            throw error
        }
        // One restore image is worth keeping (~15 GB each): the one just verified.
        evictCache(in: Paths.ipswCache, keeping: dest)
        return hold
    }

    /// A local restore image and, for a cached one, its share of the in-use lock
    /// (`Downloader.holdInUse`): held from `cachedRestoreImage`'s verification until `install`
    /// returns, so no Clear or eviction can unlink it in between. `release()` is idempotent
    /// and also runs on deinit (the share's own deinit).
    public final class RestoreImageHold: Sendable {
        public let url: URL
        private let hold: Downloader.InUseHold?

        package init(url: URL, hold: Downloader.InUseHold?) {
            self.url = url
            self.hold = hold
        }

        /// Wrap a `Downloader.tryLock` already taken for `url`: it becomes the first share of
        /// the in-use table's lock (`Downloader.adoptInUse`), so later holders share it.
        package convenience init(url: URL, lock: InstanceLock?) {
            self.init(url: url, hold: lock.map { Downloader.adoptInUse($0, for: url) })
        }

        /// Whether this hold still protects the image (false: a user's own file, released, or
        /// the lock was held outside this process at verification).
        package var holdsLock: Bool { hold?.isHeld ?? false }

        public func release() { hold?.release() }
    }

    // MARK: - IPSW cache

    /// Bytes the IPSW cache takes on disk (finished images and partial downloads). Takes no
    /// lock — a lock taken just to measure could make a concurrent download fail with
    /// "Already downloading." — so it includes files `clearCache` will skip while in use.
    public static func cacheSize() -> Int64 { cacheBytes(in: Paths.ipswCache) }

    /// Delete every cached restore image and partial download that no flow is using (its
    /// `Downloader` lock is free). Returns the bytes freed.
    @discardableResult
    public static func clearCache() -> Int64 { evictCache(in: Paths.ipswCache, keeping: nil) }

    /// Create `dir` if needed and keep it out of Time Machine: it only holds re-downloadable
    /// images.
    package static func prepareCacheDirectory(_ dir: URL) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        Storage.setExcludedFromBackup(dir, true)
    }

    /// The download destination (`<build>.ipsw`) a cache file belongs to: the image itself,
    /// its `.partial`, or its `.partial.validator`. Nil for anything else — lock files are
    /// never unlinked (that races their next holder), and unknown files aren't ours.
    package static func cacheOwner(of file: URL) -> URL? {
        guard let owner = Downloader.owner(of: file) else { return nil }
        let name = owner.lastPathComponent
        return name.hasSuffix(".ipsw") && name.count > 5 ? owner : nil
    }

    package static func cacheBytes(in dir: URL) -> Int64 {
        cacheFiles(in: dir).reduce(0) { $0 + Storage.allocatedBytes($1) }
    }

    /// Delete every cache entry in `dir` except `keeping`'s, each only while holding its
    /// download lock (an entry whose lock is held — a download in flight, a verify or an
    /// install reading it — is skipped). Returns the bytes freed.
    @discardableResult
    package static func evictCache(in dir: URL, keeping: URL?) -> Int64 {
        let keep = keeping?.standardizedFileURL.path
        var groups: [String: (owner: URL, files: [URL])] = [:]
        for file in cacheFiles(in: dir) {
            guard let owner = cacheOwner(of: file) else { continue }
            let key = owner.standardizedFileURL.path
            guard key != keep else { continue }
            groups[key, default: (owner, [])].files.append(file)
        }
        var freed: Int64 = 0
        for (_, group) in groups {
            guard let lock = Downloader.tryLock(for: group.owner) else { continue }
            for file in group.files {
                let size = Storage.allocatedBytes(file)
                if (try? FileManager.default.removeItem(at: file)) != nil { freed += size }
            }
            lock.release()
        }
        if freed > 0 { Storage.fsyncDirectory(dir) }
        return freed
    }

    /// The cache's own files (images, partials, validators) — not lock files or strays.
    private static func cacheFiles(in dir: URL) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.map { dir.appendingPathComponent($0) }.filter { cacheOwner(of: $0) != nil }
    }

    // MARK: - Bundle identity

    /// Give a freshly created macOS bundle its hardware: the restore image's hardware model
    /// (into the spec), a new `VZMacAuxiliaryStorage` (into the bundle), and — if the spec
    /// somehow lacks one — a machine identifier. Returns the spec as written.
    ///
    /// The spec is re-read and edited through `bundle.updateSpec` (§14): only the identity
    /// fields change, so a concurrent rename, notes edit or Time Machine toggle is kept, and
    /// the "never booted" guard checks what is on disk, not a caller's possibly stale copy.
    ///
    /// Refuses a VM that has booted (its identity is final, S2), an image this Mac can't run,
    /// and CPU/RAM below the image's minimum (`checkRequirements`, re-run on the spec on disk).
    ///
    /// Safe to re-run: it is the retry after a failed or cancelled install (the aux store is
    /// recreated with `.allowOverwrite`, an existing machine identifier is kept).
    ///
    /// - Parameter holding: the bundle's run lock, held by the caller from here through
    ///   `install`. A witness: it is what keeps a VM from booting this bundle (and setting
    ///   `firstBootedAt`) while its identity is being written.
    @discardableResult
    public static func prepare(bundle: MachineBundle, image: RestoreImage,
                               holding runLock: InstanceLock) throws -> MachineSpec {
        _ = runLock
        return try bundle.updateSpec { spec in
            guard spec.firstBootedAt == nil else { throw VeloxError.machine("Already installed.") }
            // The final guard, against the spec on disk (the CPU/RAM may have been edited
            // since the caller's early check).
            let model = try checkRequirements(spec: spec, image: image)
            do {
                // Overwrite allowed: the VM never booted, so any old aux file is from a failed
                // install of this same bundle.
                _ = try VZMacAuxiliaryStorage(creatingStorageAt: bundle.auxiliaryStorageURL,
                                              hardwareModel: model, options: [.allowOverwrite])
            } catch {
                Log.warn("VM \(spec.id): couldn't create auxiliary storage: \(error.localizedDescription)")
                throw VeloxError.machine("Couldn't prepare the VM.")
            }
            spec.identity.hardwareModel = model.dataRepresentation
            // A (re)install starts: whatever an earlier one left is about to be overwritten.
            spec.installCompletedAt = nil
            if spec.identity.machineIdentifier == nil {
                spec.identity.machineIdentifier = MachineSpec.mintMachineIdentifier(for: .macOS)
            }
        }
    }

    /// Whether `spec` can install `image`, with no side effects: a macOS guest, an image this
    /// Mac can run, and CPU/RAM at or above its minimum. Returns the hardware model to install.
    /// Cheap (no download, no disk): check it as soon as the image is known, before fetching
    /// a ~15 GB IPSW only to refuse it; `prepare` re-checks against the spec on disk.
    @discardableResult
    public static func checkRequirements(spec: MachineSpec, image: RestoreImage) throws
        -> VZMacHardwareModel {
        guard spec.guest == .macOS else { throw VeloxError.machine("Not a macOS VM.") }
        guard let modelData = image.hardwareModel,
              let model = VZMacHardwareModel(dataRepresentation: modelData), model.isSupported else {
            throw VeloxError.machine("Needs a newer macOS on this Mac.")
        }
        if spec.cpuCount < image.minimumCPUCount {
            throw VeloxError.machine("Needs at least \(image.minimumCPUCount) CPUs.")
        }
        if spec.memoryBytes < image.minimumMemoryBytes {
            let gb = (image.minimumMemoryBytes + (1 << 30) - 1) >> 30
            throw VeloxError.machine("Needs at least \(gb) GB memory.")
        }
        return model
    }

    // MARK: - Install

    /// Install the IPSW into the bundle through `manager` (its VM queue — S7: the installer
    /// must run there). `progress` gets `fractionCompleted` on the VM queue: hop to main, and
    /// show "Preparing…" until the first non-zero value (S7: ~75 s at 0 %, then a stall near
    /// 80 %; show elapsed time, not an ETA). Cancelling the task cancels the installer.
    ///
    /// The spec must have been through `prepare`. On success the VM is stopped and installed,
    /// and `installCompletedAt` is persisted (so a failed first boot still offers Start after a
    /// relaunch); the spec as written is returned. The caller boots it (with
    /// `startOptions(provisioning:)` to skip Setup Assistant).
    @discardableResult
    public static func install(spec: MachineSpec, bundle: MachineBundle,
                               restoreImage hold: RestoreImageHold,
                               manager: VMManager,
                               progress: @escaping @Sendable (Double) -> Void) async throws
        -> MachineSpec {
        // The hold (taken at verification) protects a cached IPSW for the whole install and
        // goes when it ends, success or not.
        defer { hold.release() }
        let ipsw = hold.url
        // A cancel that already landed must not start the install: `cancelInstall` only
        // reaches an installer that exists, and there is none yet.
        try Task.checkCancellation()
        // Built here and handed off once, never touched again on this side; VMManager forms
        // every queue-side closure itself (S7). `.install`: a NAT NIC whatever the spec's
        // network, so a vmnet or unplugged-bridge VM can still be installed.
        nonisolated(unsafe) let handoff = try MachineConfigurationBuilder.build(
            spec: spec, bundle: bundle, purpose: .install)
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                    manager.install(configuration: handoff, restoreImageAt: ipsw,
                                    progress: progress) { c.resume(with: $0) }
                    // A cancel between the handler's install and the line above ran `onCancel`
                    // before the install block was queued, so it found no installer. Re-send
                    // it: the VM queue is serial, so this one runs after the installer exists.
                    if Task.isCancelled { manager.cancelInstall() }
                }
            } onCancel: {
                manager.cancelInstall()
            }
        } catch {
            throw VeloxError.machine(message(for: error))
        }
        return try markInstallCompleted(bundle: bundle)
    }

    /// Persist that an install finished (only this field: §14 field-wise write). Separate so
    /// the selftest can exercise the marker without a VM.
    @discardableResult
    public static func markInstallCompleted(bundle: MachineBundle, at now: Date = Date()) throws -> MachineSpec {
        do {
            return try bundle.updateSpec { $0.installCompletedAt = now.wholeSeconds }
        } catch {
            throw VeloxError.machine("Installed, but can't save config: \(message(for: error))")
        }
    }

    // MARK: - First boot / provisioning

    /// The account to create on first boot, skipping Setup Assistant (macOS 27). Values live
    /// only in memory for the one `start` they're given to — never persisted, never logged.
    /// Not Codable on purpose.
    public struct Provisioning: Sendable, Equatable {
        public var fullName: String
        public var username: String
        public var password: String
        public var logsInAutomatically: Bool
        public var enablesRemoteLogin: Bool

        public init(fullName: String, username: String, password: String,
                    logsInAutomatically: Bool = true, enablesRemoteLogin: Bool = false) {
            self.fullName = fullName
            self.username = username
            self.password = password
            self.logsInAutomatically = logsInAutomatically
            self.enablesRemoteLogin = enablesRemoteLogin
        }

        /// VZ's own check (< 1 ms, no VM — S7): nil when valid, else its short reason
        /// (errors 40001 full name / 40002 username / 40003 password). Call live as the user
        /// types.
        public func validationMessage() -> String? {
            do { try makeOptions().validate(); return nil }
            catch { return MacInstaller.provisioningMessage(error) }
        }

        func makeOptions() -> VZMacGuestProvisioningOptions {
            let o = VZMacGuestProvisioningOptions()
            o.fullName = fullName
            o.username = username
            o.password = password
            o.logsInAutomatically = logsInAutomatically
            o.enablesRemoteLogin = enablesRemoteLogin
            return o
        }
    }

    /// Start options for a macOS guest: Recovery and/or one-time provisioning. Nil when
    /// neither is asked for (an ordinary boot). Hand the result straight to
    /// `VMManager.start(configuration:options:)` and drop it.
    public static func startOptions(recovery: Bool = false,
                                    provisioning: Provisioning? = nil) throws
        -> VZMacOSVirtualMachineStartOptions? {
        guard recovery || provisioning != nil else { return nil }
        let options = VZMacOSVirtualMachineStartOptions()
        options.startUpFromMacOSRecovery = recovery
        if let provisioning {
            do { try options.setGuestProvisioning(provisioning.makeOptions()) }
            catch { throw VeloxError.machine(provisioningMessage(error)) }
        }
        return options
    }

    static func provisioningMessage(_ error: Error) -> String {
        let ns = error as NSError
        guard ns.domain == VZErrorDomain else { return error.localizedDescription }
        switch ns.code {
        case VZError.Code.guestProvisioningInvalidFullName.rawValue: return "Enter a full name."
        case VZError.Code.guestProvisioningInvalidUsername.rawValue: return "Invalid account name."
        case VZError.Code.guestProvisioningInvalidPassword.rawValue:
            return "Password needs 4+ characters."
        default: return ns.localizedFailureReason ?? ns.localizedDescription
        }
    }

    // MARK: - Errors

    public static let canceledMessage = "Install canceled."

    /// A short user-facing message (§13) for an install or start failure of a macOS VM.
    /// Code 6 arrives from `start()` (never from `validate()`, S7) when the system-wide macOS
    /// guest limit is reached.
    public static func message(for error: Error) -> String {
        if let velox = error as? VeloxError { return velox.description }
        let ns = error as NSError
        guard ns.domain == VZErrorDomain else { return error.localizedDescription }
        switch ns.code {
        case VZError.Code.virtualMachineLimitExceeded.rawValue: return "Two macOS VMs already running."
        case VZError.Code.operationCancelled.rawValue: return canceledMessage
        case VZError.Code.outOfDiskSpace.rawValue: return "Not enough disk space."
        case VZError.Code.installationRequiresUpdate.rawValue: return "Update macOS on this Mac first."
        case VZError.Code.invalidRestoreImage.rawValue, VZError.Code.restoreImageLoadFailed.rawValue:
            return "Not a usable restore image."
        case VZError.Code.installationFailed.rawValue:
            return "Install failed: \(ns.localizedFailureReason ?? ns.localizedDescription)"
        default: return ns.localizedDescription
        }
    }
}
