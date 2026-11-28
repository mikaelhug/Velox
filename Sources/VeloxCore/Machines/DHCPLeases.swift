import Darwin
import Foundation

// Guest IP discovery for VMs on VZNAT: macOS's own DHCP server (`bootpd`, run on demand by
// vmnet) records every lease in `/var/db/dhcpd_leases`, readable by any user. That file is the
// ONLY source of a guest's IP — never an ARP scan, never a guest agent (spike S5).
//
// Format, one block per client:
//
//   {
//   \tname=alpine                  <- optional, only if the client sent option 12
//   \tip_address=192.168.64.5
//   \thw_address=1,2:a:0:5b:c:1    <- "<htype>," + MAC, leading zeros per octet STRIPPED
//   \tidentifier=1,2:a:0:5b:c:1    <- option 61 client id ("1,<mac>" or "ff,<hex bytes>")
//   \tlease=0x6b0a9670             <- ABSOLUTE expiry, hex seconds since 1970
//   }
//
// Measured facts the code below depends on (S5):
// - bootpd replaces the file by write-temp-and-rename on every update: a new inode each time,
//   so a reader never sees a torn file, and an fd source on the file itself fires `delete`
//   once and is then dead. The watcher therefore watches the `/var/db` DIRECTORY.
// - Entries for stopped VMs persist for hours (bootpd remembers bindings past expiry), so an
//   entry's presence does not mean the guest is up. See `LeaseStatus`.
// - Duplicates per MAC are possible (a guest that changes its client id), so newest expiry wins.
// - Never write, truncate or delete `/etc/bootptab`: the system creates and manages it.

/// One parsed block of `dhcpd_leases`.
public struct DHCPLease: Equatable, Sendable {
    public var name: String?
    public var ipAddress: String
    /// DHCP hardware type from `hw_address` ("1" = Ethernet). nil if the field was absent.
    public var hardwareType: Int?
    /// The 6 MAC bytes, normalised, so "2:a:0:…" and "02:0a:00:…" compare equal.
    public var macAddress: [UInt8]?
    public var identifier: String?
    /// Absolute expiry (the `lease=` field), seconds since 1970. nil if missing or unparseable.
    public var expiry: Double?

    public init(name: String? = nil, ipAddress: String, hardwareType: Int? = nil,
                macAddress: [UInt8]? = nil, identifier: String? = nil, expiry: Double? = nil) {
        self.name = name
        self.ipAddress = ipAddress
        self.hardwareType = hardwareType
        self.macAddress = macAddress
        self.identifier = identifier
        self.expiry = expiry
    }
}

/// What the IP column may claim for one VM.
public enum LeaseStatus: Equatable, Sendable {
    /// The lease was granted or renewed during this run: the guest has this IP now.
    case live(String)
    /// Only an entry from an earlier boot exists. bootpd reuses the IP for the same client in
    /// practice, but it must not be presented as live.
    case lastKnown(String)
    case none

    public var ipAddress: String? {
        switch self {
        case .live(let ip), .lastKnown(let ip): return ip
        case .none: return nil
        }
    }
}

public enum DHCPLeases {
    public static let path = "/var/db/dhcpd_leases"

    /// Parses every well-formed block. Malformed blocks (no `ip_address`, or never closed —
    /// a writer mid-write) are skipped, never thrown: the file belongs to another process.
    public static func parse(_ text: String) -> [DHCPLease] {
        var leases: [DHCPLease] = []
        var fields: [String: String]? = nil
        for rawLine in text.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line == "{" { fields = [:]; continue }
            if line == "}" {
                if let f = fields, let lease = lease(from: f) { leases.append(lease) }
                fields = nil
                continue
            }
            guard fields != nil, let eq = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<eq])
            if fields?[key] == nil {   // first occurrence wins
                fields?[key] = String(line[line.index(after: eq)...])
            }
        }
        return leases
    }

    private static func lease(from f: [String: String]) -> DHCPLease? {
        guard let ip = f["ip_address"], !ip.isEmpty else { return nil }
        var htype: Int? = nil
        var mac: [UInt8]? = nil
        if let hw = f["hw_address"], let comma = hw.firstIndex(of: ",") {
            htype = Int(hw[..<comma], radix: 16)
            mac = parseMAC(String(hw[hw.index(after: comma)...]))
        }
        var expiry: Double? = nil
        if let l = f["lease"] {
            let hex = l.hasPrefix("0x") || l.hasPrefix("0X") ? String(l.dropFirst(2)) : l
            // NOT `.map(Double.init)`: on UInt64 that resolves to `init(bitPattern:)` (S5 bug).
            expiry = UInt64(hex, radix: 16).map { Double($0) }
        }
        return DHCPLease(name: f["name"], ipAddress: ip, hardwareType: htype,
                         macAddress: mac, identifier: f["identifier"], expiry: expiry)
    }

    /// Accepts "02:0a:00:5b:0c:01", bootpd's "2:a:0:5b:c:1" or "02-0A-…"; 6 bytes or nil.
    /// Compare MACs as bytes, never as strings: bootpd strips leading zeros, `VZMACAddress`
    /// doesn't.
    public static func parseMAC(_ s: String) -> [UInt8]? {
        let parts = s.split(omittingEmptySubsequences: false,
                            whereSeparator: { $0 == ":" || $0 == "-" })
        guard parts.count == 6 else { return nil }
        var bytes: [UInt8] = []
        for p in parts {
            guard (1...2).contains(p.count), let b = UInt8(p, radix: 16) else { return nil }
            bytes.append(b)
        }
        return bytes
    }

    /// bootpd's spelling of a MAC: lowercase hex, leading zeros stripped per octet.
    public static func bootpdSpelling(_ mac: [UInt8]) -> String {
        mac.map { String($0, radix: 16) }.joined(separator: ":")
    }

    /// The lease for `mac`: Ethernet (htype 1) entries only, newest expiry wins, ties go to the
    /// entry first in the file (bootpd writes most-recently-updated first). Expired leases are
    /// returned too — the caller judges them (`status`).
    public static func lease(for mac: [UInt8], in leases: [DHCPLease]) -> DHCPLease? {
        var best: DHCPLease? = nil
        for l in leases where l.macAddress == mac && (l.hardwareType ?? 1) == 1 {
            if let b = best, (l.expiry ?? 0) <= (b.expiry ?? 0) { continue }
            best = l
        }
        return best
    }

    /// The expiry to record just before a VM starts: `status` treats a lease as live only once
    /// its expiry moves past this value. nil = no prior entry.
    public static func baseline(for mac: [UInt8], in leases: [DHCPLease]) -> Double? {
        lease(for: mac, in: leases)?.expiry
    }

    /// What may be shown for `mac`, given the expiry recorded before this run's start.
    /// A lease is live only when it was written during this run: no prior entry at all, or an
    /// expiry later than the baseline. Anything else is a stale entry from an earlier boot.
    public static func status(for mac: [UInt8], in leases: [DHCPLease],
                              baseline: Double?) -> LeaseStatus {
        guard let l = lease(for: mac, in: leases) else { return .none }
        guard let base = baseline else { return .live(l.ipAddress) }
        if let e = l.expiry, e > base { return .live(l.ipAddress) }
        return .lastKnown(l.ipAddress)
    }

    /// Reads and parses the lease file. A missing file (vmnet never ran on this Mac) is empty.
    public static func read(at path: String = DHCPLeases.path) -> [DHCPLease] {
        guard let data = FileManager.default.contents(atPath: path) else { return [] }
        return parse(String(decoding: data, as: UTF8.self))
    }
}

/// The identity of one version of the lease file. bootpd's rename gives every update a new
/// inode, so a changed stamp means new content; an unchanged one is `/var/db` entry churn
/// (bootpd's temp file, other daemons' files) and is ignored.
public struct LeaseFileStamp: Equatable, Sendable {
    public var inode: UInt64
    public var size: Int64
    public var mtimeSeconds: Int
    public var mtimeNanos: Int

    public init(inode: UInt64, size: Int64, mtimeSeconds: Int, mtimeNanos: Int) {
        self.inode = inode
        self.size = size
        self.mtimeSeconds = mtimeSeconds
        self.mtimeNanos = mtimeNanos
    }

    /// nil when the file doesn't exist.
    public static func of(path: String) -> LeaseFileStamp? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return LeaseFileStamp(inode: UInt64(st.st_ino), size: Int64(st.st_size),
                              mtimeSeconds: st.st_mtimespec.tv_sec,
                              mtimeNanos: st.st_mtimespec.tv_nsec)
    }
}

/// Event-driven watcher for the lease file (§8): ONE `DispatchSource` on the parent directory
/// (`.write`), which survives every rename with no re-arm and also sees the file appear on a
/// Mac where vmnet never ran. Measured quiet: 0 events in 120 s of idle `/var/db`.
///
/// `onChange` gets the full parsed list on start (the informer's reconcile) and after every
/// update whose `LeaseFileStamp` changed. Arm it only while a Velox VM is running and cancel it
/// when none is; there is no timer.
public final class DHCPLeaseWatcher: @unchecked Sendable {
    private let filePath: String
    private let queue: DispatchQueue
    private let onChange: @Sendable ([DHCPLease]) -> Void
    // Confined to `queue`.
    private var source: DispatchSourceFileSystemObject?
    private var lastStamp: LeaseFileStamp?
    private var hasDelivered = false

    /// `filePath` is overridable for tests; the watched directory is its parent.
    public init(filePath: String = DHCPLeases.path,
                queue: DispatchQueue = DispatchQueue(label: "dev.velox.dhcp-leases"),
                onChange: @escaping @Sendable ([DHCPLease]) -> Void) {
        self.filePath = filePath
        self.queue = queue
        self.onChange = onChange
    }

    deinit { source?.cancel() }

    /// Arms the directory source and delivers the current leases. Idempotent.
    public func start() {
        queue.async { [self] in
            guard source == nil else { return }
            let dir = (filePath as NSString).deletingLastPathComponent
            let fd = open(dir, O_EVTONLY)
            guard fd >= 0 else {
                Log.warn("DHCP lease watcher: can't watch \(dir) (errno \(errno))")
                return
            }
            let src = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd, eventMask: .write, queue: queue)
            src.setEventHandler { [weak self] in self?.reload(force: false) }
            src.setCancelHandler { close(fd) }
            source = src
            src.resume()
            reload(force: true)
        }
    }

    public func cancel() {
        queue.async { [self] in
            source?.cancel()
            source = nil
            lastStamp = nil
            hasDelivered = false
        }
    }

    /// Runs on `queue`.
    private func reload(force: Bool) {
        let stamp = LeaseFileStamp.of(path: filePath)
        if !force, hasDelivered, stamp == lastStamp { return }
        lastStamp = stamp
        hasDelivered = true
        // A rename is atomic, so this read is always a complete file. A read that still lacks
        // a guest's MAC just waits for the next event.
        onChange(stamp == nil ? [] : DHCPLeases.read(at: filePath))
    }
}
