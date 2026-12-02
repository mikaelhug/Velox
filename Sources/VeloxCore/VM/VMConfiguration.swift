import Foundation
import Virtualization

/// Builds a validated `VZVirtualMachineConfiguration` for the Linux guest: the linux
/// boot loader, serial console, entropy source, root + data block
/// devices, VirtioFS shares, VZNAT networking, and the VSOCK device.
public enum VMConfiguration {
    /// The guest NIC's MAC: created once, then the same on every boot.
    ///
    /// VZ otherwise invents a random MAC per configuration, so every boot was a brand-new DHCP
    /// client to macOS's bootpd — a new lease (they last a day) and a new guest IP each time.
    /// Resource Saver's idle stop multiplies boots, and the vmnet pool is 253 addresses: this
    /// Mac's `/var/db/dhcpd_leases` already held a different MAC for every one of them. One MAC
    /// keeps one lease and one guest IP. A missing or unreadable file just mints a new one.
    public static func stableMACAddress(at url: URL = Paths.macAddress) -> VZMACAddress {
        if let text = try? String(contentsOf: url, encoding: .utf8), let mac = validMAC(text) {
            return mac
        }
        let mac = VZMACAddress.randomLocallyAdministered()
        do { try (mac.string + "\n").write(to: url, atomically: true, encoding: .utf8) }
        catch { Log.warn("could not save the guest MAC address (\(error.localizedDescription)) — "
                         + "the next boot will lease a new IP") }
        return mac
    }

    /// `text` as a MAC every Velox VM may use: parseable, locally administered and unicast.
    /// The one check behind the engine's `mac-address` file and a user VM's stored MAC, so a
    /// hand-edited value that VZ would reject (or that could collide with real hardware) is
    /// never attached.
    public static func validMAC(_ text: String) -> VZMACAddress? {
        guard let mac = VZMACAddress(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              mac.isLocallyAdministeredAddress, mac.isUnicastAddress else { return nil }
        return mac
    }

    public struct Resources: Sendable, Codable, Equatable {
        public var cpuCount: Int
        public var memoryBytes: UInt64
        /// Size of the persistent data disk backing /var/lib/docker.
        public var diskGiB: UInt64
        /// Guest swap file size in MiB (0 = no swap). vinit creates a swapfile of
        /// this size on the data disk and `swapon`s it; advertised via the kernel
        /// cmdline as `velox.swap=<MiB>`.
        public var swapMiB: UInt64

        public init(cpuCount: Int, memoryBytes: UInt64, diskGiB: UInt64 = 64, swapMiB: UInt64 = 1024) {
            self.cpuCount = cpuCount
            self.memoryBytes = memoryBytes
            self.diskGiB = diskGiB
            self.swapMiB = swapMiB
        }

        /// Sensible defaults, clamped to the framework's allowed range.
        public static var `default`: Resources {
            Resources(
                // All P-cores by default: vCPUs beyond the P-core count spill onto slow
                // E-cores under host contention, and fewer (the old cap of 4) handicaps
                // `docker build` on Pro/Max machines for no RAM saving (idle vCPUs cost
                // nothing). Falls back to the old conservative cap if the sysctl is
                // missing (non-hybrid CPU).
                cpuCount: max(1, performanceCoreCount
                                 ?? min(4, ProcessInfo.processInfo.activeProcessorCount)),
                memoryBytes: 4 * 1024 * 1024 * 1024, // 4 GiB (headroom for vfs-on-tmpfs)
                // The data disk is a sparse raw image — it only consumes host space as
                // the guest writes to it — so a generous default is ~free and avoids
                // boxing users into an early "no space left on device". Changing this in
                // config re-sizes the ext4 on next start (via `velox.disk` → vinit's
                // planned_resize): raising grows it, lowering shrinks it (down to the
                // used space). The sparse image only ever grows; a shrink just trims the
                // filesystem inside it, which costs nothing.
                diskGiB: 64,
                swapMiB: 1024
            )
        }

        /// Logical P-core count (`hw.perflevel0.logicalcpu`), or nil where the sysctl
        /// doesn't exist. On Apple silicon perflevel0 is the performance cluster.
        private static var performanceCoreCount: Int? {
            var n: Int32 = 0
            var len = MemoryLayout<Int32>.size
            guard sysctlbyname("hw.perflevel0.logicalcpu", &n, &len, nil, 0) == 0, n > 0 else { return nil }
            return Int(n)
        }
    }

    /// Whether this Mac can give the guest nested virtualization (M3+).
    /// Drives the Settings toggle's availability.
    public static var nestedVirtualizationSupported: Bool {
        VZGenericPlatformConfiguration.isNestedVirtualizationSupported
    }

    /// Build the VM configuration.
    ///
    /// `extraShares` lists additional host directories to expose to the guest
    /// over VirtioFS (the File Sharing setting). The host `/Users` share is
    /// always present so `docker run -v /Users/…` keeps working.
    public static func build(image: GuestImage,
                             dataDisk: URL? = nil,
                             resources: Resources = .default,
                             extraShares: [URL] = [],
                             consoleOutput: FileHandle? = nil,
                             nestedVirtualization: Bool = false)
        throws -> VZVirtualMachineConfiguration
    {
        try validated(assemble(image: image, dataDisk: dataDisk, resources: resources,
                               extraShares: extraShares, consoleOutput: consoleOutput,
                               nestedVirtualization: nestedVirtualization))
    }

    /// `config` after VZ's `validate()`; a rejection becomes `.configurationInvalid`. The one
    /// validate wrapper for the engine and every user VM.
    public static func validated(_ config: VZVirtualMachineConfiguration) throws
        -> VZVirtualMachineConfiguration {
        do { try config.validate() } catch {
            throw VeloxError.configurationInvalid(error.localizedDescription)
        }
        return config
    }

    /// `config.label` of the engine VM (pinned by the selftest).
    public static let engineDisplayLabel = "Docker Engine"

    /// The Rosetta VirtioFS tag (`mount -t virtiofs rosetta /media/rosetta`), engine and VMs.
    public static let rosettaTag = "rosetta"

    /// The engine's configuration exactly as `build` attaches it, before `validate()`.
    /// Split out only so the selftest can pin the devices in an unsigned binary: `validate()`
    /// demands the virtualization entitlement, which CI's `swift run velox-selftest` lacks.
    package static func assemble(image: GuestImage,
                                 dataDisk: URL?,
                                 resources: Resources,
                                 extraShares: [URL],
                                 consoleOutput: FileHandle?,
                                 nestedVirtualization: Bool)
        throws -> VZVirtualMachineConfiguration
    {
        let config = VZVirtualMachineConfiguration()
        // The VZ XPC process's name in Activity Monitor — the only label visible from outside
        // the app (S4). User VMs get theirs from `MachineConfigurationBuilder.label(for:)`.
        config.label = Self.engineDisplayLabel

        config.cpuCount = clampCPUCount(resources.cpuCount)
        config.memorySize = clampMemory(resources.memoryBytes)

        // Nested virtualization (opt-in, M3+): the guest kernel boots with EL2 and
        // KVM comes alive — /dev/kvm for containers the user grants it to. Off (the
        // default) sets nothing, so the VM is byte-identical to before the feature
        // existed; unsupported hardware is double-checked so a stale config.json
        // flag can never make the VM fail validation.
        if nestedVirtualization && Self.nestedVirtualizationSupported {
            let platform = VZGenericPlatformConfiguration()
            platform.isNestedVirtualizationEnabled = true
            config.platform = platform
        }

        let bootLoader = VZLinuxBootLoader(kernelURL: image.kernelURL)
        // The kernel mounts the read-only erofs root directly off /dev/vda (the
        // first block device attached below) — no initramfs. Apple VZ exposes no
        // RTC, so we also stamp the host's wall-clock as `velox.epoch` (vinit reads
        // it and sets the guest clock first thing; otherwise the guest boots at
        // 1970 and every registry TLS handshake fails).
        var cmdline = image.kernelCommandLine
            + " velox.epoch=\(Int(Date().timeIntervalSince1970))"
            + (resources.swapMiB > 0 ? " velox.swap=\(resources.swapMiB)" : "")
            // Target data-disk size. vinit resizes the ext4 to match — growing online
            // after mount, or shrinking offline (e2fsck + resize2fs) before mount, since
            // ext4 can only be shrunk while unmounted. Lowering diskGiB therefore
            // actually reduces the filesystem (matching Docker Desktop's behaviour); the
            // sparse raw image stays at its high-water mark, which costs no host space.
            + " velox.disk=\(resources.diskGiB)"
            + " root=/dev/vda rootfstype=erofs ro init=/sbin/vinit"
            // Expedited RCU grace periods. Every `docker run --rm` tears down a veth pair
            // + network namespace, and each deletion makes in-kernel synchronize_net()
            // calls that otherwise block on a *normal* RCU grace period (several ms each).
            // Expedited forces them via IPIs in ~µs — measured to cut `docker run` latency
            // ~23% (≈117 → 93 ms) on this 8-vCPU guest, almost all of it container teardown.
            // Standard container-host tuning; the cost is a few extra IPIs, negligible for
            // an interactive dev engine where launch latency is the metric that matters.
            + " rcupdate.rcu_expedited=1"
            // Normal (non-expedited) grace periods still gate container teardown: deleting a
            // veth runs netdev_run_todo → rcu_barrier(), which waits for call_rcu callbacks, and
            // rcu_expedited does not shorten those. Each grace period ends when the RCU kthread's
            // force-quiescent-state scan finds every idle vCPU quiescent, and that scan runs every
            // 3 jiffies by default at HZ=1000 — ~3 ms of pure waiting per scan round, several
            // rounds per `docker run --rm`. Here the first scan runs as soon as a grace period
            // starts (0; idle vCPUs are found quiescent right there) and later ones every jiffy
            // (1, the minimum). Scans only run while a grace period is in flight, so an idle guest
            // pays nothing (idle CPU measured equal: 0.425–0.433 % either way).
            // Measured, hyperfine n=25: `run --rm alpine true` 84–92 → 76 ms going 3/3 → 1/1
            // (interleaved boots; the start→die span 35.5 → 27 ms), then 79 → 73–74 ms going
            // first 1 → 0 (live, same boot, alternated twice).
            + " rcutree.jiffies_till_first_fqs=0 rcutree.jiffies_till_next_fqs=1"
            // virtiofs fast mode (guest/kernel/patches/10-virtiofs-fast.sh): skip the FLUSH,
            // security.capability and chown round trips that Apple's VirtioFS server answers but
            // ignores — 11 → 6 synchronous requests per extracted file, small-file untar into a
            // bind mount 2.45 → 1.67 s. An older kernel without the patch ignores the unknown
            // parameter; `virtiofs.velox_fast=0` in VELOX_KCMDLINE_EXTRA turns it off.
            + " virtiofs.velox_fast=1"
            // DUMMY and IFB are built in for container workloads (Cilium, tc ingress shaping),
            // and built-in drivers pre-create dummy0 / ifb0 / ifb1 in the root netns, where every
            // `--network host` container sees them. Workloads create their own on demand.
            + " dummy.numdummies=0 ifb.numifbs=0"
        // Optional host-supplied extra kernel parameters, appended LAST so a
        // duplicated key overrides the defaults (kernel takes the last value).
        // Used for scheduler A/B tuning, e.g. VELOX_KCMDLINE_EXTRA="preempt=full".
        if let extra = ProcessInfo.processInfo.environment["VELOX_KCMDLINE_EXTRA"]?
            .trimmingCharacters(in: .whitespaces), !extra.isEmpty {
            cmdline += " " + extra
        }
        bootLoader.commandLine = cmdline
        config.bootLoader = bootLoader

        config.serialPorts = [Console.makeSerialPort(write: consoleOutput ?? .standardOutput)]
        config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]

        // VSOCK device for the Docker API bridge (host ↔ guest). Only one
        // virtio socket device is allowed per VM.
        config.socketDevices = [VZVirtioSocketDeviceConfiguration()]

        // Container data network: Apple's in-kernel NAT (vmnet). This is the
        // fastest datapath on Virtualization.framework — GSO/segmentation offload
        // in the kernel — measured >80 Gbit/s up, >13 Gbit/s down, beating Docker
        // Desktop. The host reaches the guest's vmnet IP directly (port forwarding)
        // and host.docker.internal resolves to the vmnet gateway (dockerd
        // --host-gateway-ip, set by vinit). A userspace stack (smoltcp over a
        // file-handle device) was prototyped but is ~6x slower on this datapath.
        let network = VZVirtioNetworkDeviceConfiguration()
        network.attachment = VZNATNetworkDeviceAttachment()
        network.macAddress = stableMACAddress()
        config.networkDevices = [network]

        // Block devices, in order: /dev/vda = the read-only erofs root (the OS),
        // /dev/vdb = the persistent data disk for /var/lib/docker (formatted +
        // mounted in-guest by vinit). Order matters — it defines the device names.
        var storage: [VZStorageDeviceConfiguration] = []
        // /dev/vda: read-only erofs root, page-cached — see `readOnlyImageAttachment`.
        let rootAttachment = try readOnlyImageAttachment(url: image.rootDiskURL)
        storage.append(VZVirtioBlockDeviceConfiguration(attachment: rootAttachment))
        if let dataDisk, FileManager.default.fileExists(atPath: dataDisk.path) {
            // /var/lib/docker: raw image, `.cached` + `.fsync` — see `durableDiskAttachment`.
            let attachment = try durableDiskAttachment(url: dataDisk)
            storage.append(VZVirtioBlockDeviceConfiguration(attachment: attachment))
        }
        config.storageDevices = storage

        var sharingDevices: [VZDirectorySharingDeviceConfiguration] = []

        // VirtioFS: share the host's /Users at the same path in the guest, so
        // `docker run -v /Users/...:/...` resolves transparently (Docker Desktop
        // model). Tag must match the guest VirtioFS mount in vinit.
        let usersURL = URL(fileURLWithPath: "/Users", isDirectory: true)
        if FileManager.default.fileExists(atPath: usersURL.path) {
            let share = VZSingleDirectoryShare(
                directory: VZSharedDirectory(url: usersURL, readOnly: false))
            let fsDevice = VZVirtioFileSystemDeviceConfiguration(tag: "vlxusers")
            fsDevice.share = share
            sharingDevices.append(fsDevice)
        }

        // User-configured extra shares (File Sharing setting). Each host dir is
        // exposed under its own VirtioFS tag; the guest mounts each tag at its
        // host path (the tag→path map is advertised on the kernel cmdline as
        // `velox.shares=<base64>` — assembled in GuestImage.advertising(shares:),
        // from the same shareAdvertisement, and read by vinit).
        for advert in shareAdvertisement(for: extraShares) {
            let url = URL(fileURLWithPath: advert.path, isDirectory: true)
            let share = VZSingleDirectoryShare(
                directory: VZSharedDirectory(url: url, readOnly: false))
            let fsDevice = VZVirtioFileSystemDeviceConfiguration(tag: advert.tag)
            fsDevice.share = share
            sharingDevices.append(fsDevice)
        }

        // Rosetta: expose the x86-64 translation runtime as a VirtioFS share so
        // the guest can run linux/amd64 images (binfmt registered in-guest).
        if let rosetta = rosettaShareDevice() { sharingDevices.append(rosetta) }

        config.directorySharingDevices = sharingDevices
        return config
    }

    // MARK: - Shared device helpers
    //
    // The engine and every user VM build their devices from these — one home per rule
    // (CLAUDE.md §10), so a user VM's disk can never be attached in a mode the engine has
    // already learned loses data.

    /// A read-write disk image attached the one durable way (CLAUDE.md §7): a **raw** image,
    /// `.cached` + `.fsync`. Each guest FLUSH becomes a host fsync, so the filesystem inside
    /// survives a clean stop AND a crash (journal recovery). On a raw image that fsync is an
    /// fdatasync of the dirty page (~0.3 ms) — measured faster than Docker Desktop's durable
    /// commit (0.31 vs 0.47 ms; 3,216 vs 2,086 durable IOPS; pgbench TPS on par).
    ///
    /// **Never `.none`, never ASIF.** The earlier sparse ASIF disk made the same fsync ~15×
    /// slower (4.6 ms) by also committing its copy-on-write allocation map, and `.none` on
    /// ASIF never committed that map at all — the guest read zeros and reformatted the disk
    /// on every restart. The guest must mount with barriers on so its commits emit the
    /// FLUSHes this mode makes durable (the engine's vinit does).
    public static func durableDiskAttachment(url: URL) throws -> VZDiskImageStorageDeviceAttachment {
        try VZDiskImageStorageDeviceAttachment(url: url, readOnly: false,
                                               cachingMode: .cached, synchronizationMode: .fsync)
    }

    /// A read-only image (the engine's erofs root, an installer ISO) kept in the host page
    /// cache: hot pages are re-read on every container spawn / installer step, so caching
    /// them avoids re-reading (and re-decompressing) the image. `.none` sync — there are no
    /// writes to make durable.
    public static func readOnlyImageAttachment(url: URL) throws -> VZDiskImageStorageDeviceAttachment {
        try VZDiskImageStorageDeviceAttachment(url: url, readOnly: true,
                                               cachingMode: .cached, synchronizationMode: .none)
    }

    /// `requested` vCPUs, clamped to what Virtualization.framework allows on this Mac.
    public static func clampCPUCount(_ requested: Int) -> Int {
        min(max(requested, VZVirtualMachineConfiguration.minimumAllowedCPUCount),
            VZVirtualMachineConfiguration.maximumAllowedCPUCount)
    }

    /// `requested` bytes of guest RAM, clamped to what Virtualization.framework allows.
    public static func clampMemory(_ requested: UInt64) -> UInt64 {
        min(max(requested, VZVirtualMachineConfiguration.minimumAllowedMemorySize),
            VZVirtualMachineConfiguration.maximumAllowedMemorySize)
    }

    /// The Rosetta x86-64 runtime as a VirtioFS device for a Linux guest, or nil where this
    /// Mac can't offer it (not installed — logged with the fix — or not supported).
    public static func rosettaShareDevice() -> VZVirtioFileSystemDeviceConfiguration? {
        switch VZLinuxRosettaDirectoryShare.availability {
        case .installed:
            do {
                let rosetta = try VZLinuxRosettaDirectoryShare()
                // No translation-cache options, deliberately. VZLinuxRosettaCachingOptions does
                // not run a cache on the host: it only tells the guest's Rosetta runtime where a
                // GUEST `rosettad daemon` listens (a unix path or an abstract socket name). The
                // runtime runs inside each container, so it resolves that path in the container's
                // mount namespace and that abstract name in the container's network namespace —
                // a daemon in the guest's init namespaces is unreachable from any bridge-networked
                // container or BuildKit step. Measured (2026-10-10): with `rosettad daemon` running
                // in the init netns, `--network host` amd64 containers start python 18% faster
                // (0.138 → 0.113 s; steady-state compute unchanged), bridge containers not at all;
                // the old host-path option (`~/.velox/rosetta.sock`, a path no guest ever had) was
                // inert: identical timings to no option. Reaching every container would need a
                // per-netns relay that loses the race with the container's first exec, or an
                // OCI-runtime wrapper injecting a bind mount — not worth a new component.
                let device = VZVirtioFileSystemDeviceConfiguration(tag: rosettaTag)
                device.share = rosetta
                return device
            } catch {
                Log.warn("Rosetta share unavailable: \(error.localizedDescription)")
                return nil
            }
        case .notInstalled:
            Log.info("Rosetta not installed — x86 emulation off (run: softwareupdate --install-rosetta)")
            return nil
        case .notSupported:
            return nil
        @unknown default:
            return nil
        }
    }

    /// Resolve the user's extra file shares into (tag, path) pairs, filtering out
    /// nonexistent dirs and anything already covered by the `/Users` share. Both
    /// the host VirtioFS devices and the guest mount cmdline derive from this, so
    /// their tags always agree.
    public static func shareAdvertisement(for shares: [URL]) -> [(tag: String, path: String)] {
        var seen = Set<String>()
        var result: [(tag: String, path: String)] = []
        for dir in shares {
            let path = dir.standardizedFileURL.path
            guard FileManager.default.fileExists(atPath: path),
                  path != "/Users", !path.hasPrefix("/Users/"),
                  seen.insert(path).inserted else { continue }
            result.append((shareTag(for: path), path))
        }
        return result
    }

    /// A stable, valid VirtioFS tag (≤36 chars) derived from a host path. The
    /// guest mounts by this same tag, so it must be deterministic across runs —
    /// hence a fixed djb2 hash rather than Swift's per-process `Hasher`.
    static func shareTag(for path: String) -> String {
        var hash: UInt64 = 5381
        for byte in path.utf8 { hash = (hash &* 33) &+ UInt64(byte) }
        return "vlx" + String(hash, radix: 36)
    }
}
