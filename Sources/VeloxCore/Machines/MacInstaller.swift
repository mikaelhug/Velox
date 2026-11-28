import Foundation
@preconcurrency import Virtualization

/// Installs macOS into a Velox VM bundle: find a restore image, cache it, give the bundle its
/// hardware identity, run `VZMacOSInstaller` on the VM's own queue.
///
/// The flow the New VM sheet drives (S7 measured ~6 min from a cached IPSW):
/// ```swift
/// let image = try await MacInstaller.fetchLatestSupported()         // catalog lookup only
/// let ipsw = try await MacInstaller.cachedRestoreImage(image) { p in … }  // resumable download
/// let spec = try MacInstaller.prepare(bundle: bundle, image: image, holding: runLock)
/// try await MacInstaller.install(spec: spec, bundle: bundle, restoreImageAt: ipsw,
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
    public static func fetchLatestSupported() async throws -> RestoreImage {
        do {
            let image = try await withCheckedThrowingContinuation {
                (c: CheckedContinuation<RestoreImage, Error>) in
                VZMacOSRestoreImage.fetchLatestSupported { result in
                    c.resume(with: result.map(RestoreImage.init))
                }
            }
            return image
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

    /// The local IPSW for `image`: itself when it's already a file, the cache entry when one
    /// is complete, otherwise a resumable download into the cache (`Downloader` — the one
    /// download path, §10; cancelling the task keeps the partial file for next time).
    /// `progress` is 0…1, or nil while the size is unknown. The result is re-read with
    /// `load(ipsw:)` so a corrupt download fails here, not 5 minutes into the installer.
    public static func cachedRestoreImage(_ image: RestoreImage,
                                          progress: (@Sendable (Double?) -> Void)? = nil)
        async throws -> URL {
        if image.url.isFileURL { return image.url }
        let dest = cacheURL(for: image)
        prepareCacheDirectory(Paths.ipswCache)
        if !FileManager.default.fileExists(atPath: dest.path) {
            // `reuseExisting`: re-checked under the download lock — a concurrent flow may have
            // finished this build while we looked.
            try await Downloader.download(from: image.url, to: dest, idleTimeout: 120,
                                          reuseExisting: true, progress: progress)
        }
        // Mark `dest` in use while it is verified and the rest evicted (nil: another flow
        // already holds it, which protects it just as well).
        let inUse = Downloader.tryLock(for: dest)
        defer { inUse?.release() }
        let loaded: RestoreImage
        do { loaded = try await load(ipsw: dest) } catch {
            try? FileManager.default.removeItem(at: dest)
            throw VeloxError.machine("Download damaged. Try again.")
        }
        guard loaded.buildVersion == image.buildVersion else {
            try? FileManager.default.removeItem(at: dest)
            throw VeloxError.machine("Download damaged. Try again.")
        }
        // One restore image is worth keeping (~15 GB each): the one just verified.
        evictCache(in: Paths.ipswCache, keeping: dest)
        return dest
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

    /// Create `dir` if needed and keep it out of Time Machine (sticky on the folder, like
    /// `MachineBundle.setTimeMachineExcluded`): it only holds re-downloadable images.
    package static func prepareCacheDirectory(_ dir: URL) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var u = dir
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? u.setResourceValues(values)
    }

    /// The download destination (`<build>.ipsw`) a cache file belongs to: the image itself,
    /// its `.partial`, or its `.partial.validator`. Nil for anything else — lock files are
    /// never unlinked (that races their next holder), and unknown files aren't ours.
    package static func cacheOwner(of file: URL) -> URL? {
        let name = file.lastPathComponent
        let dir = file.deletingLastPathComponent()
        for suffix in [".ipsw.partial.validator", ".ipsw.partial", ".ipsw"] where name.hasSuffix(suffix) {
            let base = name.dropLast(suffix.count)
            guard !base.isEmpty else { return nil }
            return dir.appendingPathComponent(base + ".ipsw")
        }
        return nil
    }

    package static func cacheBytes(in dir: URL) -> Int64 {
        cacheFiles(in: dir).reduce(0) { $0 + allocatedBytes($1) }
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
                let size = allocatedBytes(file)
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

    private static func allocatedBytes(_ url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey])
        return Int64(values?.totalFileAllocatedSize ?? 0)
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
    /// and CPU/RAM below the image's minimum.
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
        return try writeIdentity(bundle: bundle, image: image)
    }

    private static func writeIdentity(bundle: MachineBundle, image: RestoreImage) throws -> MachineSpec {
        try bundle.updateSpec { spec in
            guard spec.guest == .macOS else { throw VeloxError.machine("Not a macOS VM.") }
            guard spec.firstBootedAt == nil else { throw VeloxError.machine("Already installed.") }
            guard let modelData = image.hardwareModel,
                  let model = VZMacHardwareModel(dataRepresentation: modelData), model.isSupported else {
                throw VeloxError.machine("Needs a newer macOS on this Mac.")
            }
            if spec.cpuCount < image.minimumCPUCount {
                throw VeloxError.machine("Needs at least \(image.minimumCPUCount) CPUs.")
            }
            if spec.memoryBytes < image.minimumMemoryBytes {
                throw VeloxError.machine("Needs at least \(image.minimumMemoryBytes >> 30) GB memory.")
            }
            do {
                // Overwrite allowed: the VM never booted, so any old aux file is from a failed
                // install of this same bundle.
                _ = try VZMacAuxiliaryStorage(creatingStorageAt: bundle.auxiliaryStorageURL,
                                              hardwareModel: model, options: [.allowOverwrite])
            } catch {
                throw VeloxError.machine("Can't create auxiliary storage: \(error.localizedDescription)")
            }
            spec.identity.hardwareModel = model.dataRepresentation
            // A (re)install starts: whatever an earlier one left is about to be overwritten.
            spec.installCompletedAt = nil
            if spec.identity.machineIdentifier == nil {
                spec.identity.machineIdentifier = MachineSpec.mintMachineIdentifier(for: .macOS)
            }
        }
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
    public static func install(spec: MachineSpec, bundle: MachineBundle, restoreImageAt ipsw: URL,
                               manager: VMManager,
                               progress: @escaping @Sendable (Double) -> Void) async throws
        -> MachineSpec {
        // Built here and handed off once, never touched again on this side; VMManager forms
        // every queue-side closure itself (S7).
        // A cancel that already landed must not start the install: `cancelInstall` only
        // reaches an installer that exists, and there is none yet.
        try Task.checkCancellation()
        // A cached IPSW is in use for the whole install: hold its download lock so a cache
        // eviction or Clear (both lock-aware) can't delete it mid-install. Nil: another flow
        // holds it, which protects it too.
        let inUse = ipsw.deletingLastPathComponent().standardizedFileURL.path
            == Paths.ipswCache.standardizedFileURL.path ? Downloader.tryLock(for: ipsw) : nil
        defer { inUse?.release() }
        nonisolated(unsafe) let handoff = try MachineConfigurationBuilder.build(
            spec: spec, bundle: bundle, purpose: .boot)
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
        let stamp = Date(timeIntervalSince1970: now.timeIntervalSince1970.rounded(.down))
        do {
            return try bundle.updateSpec { $0.installCompletedAt = stamp }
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

    /// A short user-facing message (§13) for an install or start failure of a macOS VM.
    /// Code 6 arrives from `start()` (never from `validate()`, S7) when the system-wide macOS
    /// guest limit is reached.
    public static func message(for error: Error) -> String {
        if let velox = error as? VeloxError { return velox.description }
        let ns = error as NSError
        guard ns.domain == VZErrorDomain else { return error.localizedDescription }
        switch ns.code {
        case VZError.Code.virtualMachineLimitExceeded.rawValue: return "Two macOS VMs already running."
        case VZError.Code.operationCancelled.rawValue: return "Install cancelled."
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
