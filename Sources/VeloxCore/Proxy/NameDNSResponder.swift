import Foundation

/// A tiny loopback DNS responder for direct (named) container access. macOS routes
/// `*.velox.local` here via `/etc/resolver/velox.local` (`nameserver 127.0.0.1` + `port`),
/// installed once by the porthelper grant. We answer `A` queries for `<name>.velox.local` with the
/// container's real IP (from `NameRegistry`); the host route + the guest firewall allow then carry
/// the traffic straight to the container — any protocol, no proxy. `<vm>.vm.velox.local` answers
/// a Velox VM from the registry's `.machines` map the same way. Unknown name → NXDOMAIN; AAAA /
/// HTTPS / SVCB → NODATA (so the stub resolver falls back to A); the apex → NOERROR; anything
/// outside the zone → REFUSED (see `buildReply`). Binds loopback only: no privilege, no
/// entitlement. The wire-format mirrors the guest's `answer_dns` (guest/vinit/src/main.rs:433).
///
/// Owned by `NameService` (one per process, bound for the whole time Velox runs), never by an
/// engine runtime — so a stopped or napping engine gives a fast NXDOMAIN, not a closed port.
///
/// Served over **UDP *and* TCP**, on the same port. TCP is not optional: RFC 7766 makes it
/// mandatory for a DNS server, and macOS's mDNSResponder does fall back to it — measured, a
/// single name (`hug-caddy-1.velox.local`) resolved over UDP for every other container while
/// mDNSResponder queried that one over TCP, got nothing back from a UDP-only responder, and
/// reported NXDOMAIN indefinitely. Flushing the cache did not help and the responder answered
/// the identical query correctly over UDP the whole time, which made it look like a container
/// fault. The guest's DNS proxy already served both (`handle_dns_tcp`); the host did not.
public final class NameDNSResponder: @unchecked Sendable {
    /// The suffix the resolver file routes to us (matches `NamedAccess.domain`).
    public static let domainSuffix = "." + NamedAccess.domain

    private let port: UInt16
    private let registry: NameRegistry
    private let queue = DispatchQueue(label: "dev.velox.dns")
    private var fd: Int32 = -1
    private var source: DispatchSourceRead?
    private var tcpFd: Int32 = -1
    private var tcpSource: DispatchSourceRead?
    /// One entry per open listening socket, left by its source's cancel handler after `close`.
    private let closed = DispatchGroup()
    /// Concurrent TCP handlers in flight. `:53`-equivalent is reachable by any local process, so
    /// a connection flood must not be able to spawn unbounded work.
    private let tcpInFlight = Locked(0)
    private static let maxTCPInFlight = 16
    /// The port actually bound (the kernel's choice when `port == 0`). Valid after `start()`;
    /// `EngineRuntime` publishes it to `/etc/resolver/<domain>` through the porthelper.
    public private(set) var boundPort: UInt16 = 0

    public init(port: UInt16 = NamedAccess.dnsPort, registry: NameRegistry) {
        self.port = port; self.registry = registry
    }

    /// Bind UDP and TCP on the same port, or neither: a UDP-only responder is a failure, so
    /// `NameService` reports (and releases `names.lock`) instead of serving the silent
    /// NXDOMAIN-forever a TCP-falling-back mDNSResponder gets from one (see above).
    public func start() throws {
        let s = try Self.bindLoopback(SOCK_DGRAM, port: port)
        // Read back the port the kernel actually assigned — with `port == 0` (the default)
        // that is the whole point, and it is what gets published to /etc/resolver.
        var bound = sockaddr_in()
        var blen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let gotName = withUnsafeMutablePointer(to: &bound) { bp in
            bp.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(s, $0, &blen) == 0 }
        }
        guard gotName else { close(s); throw VeloxError.socketSetupFailed("dns getsockname", errno) }
        let udpPort = UInt16(bigEndian: bound.sin_port)
        let t: Int32
        do {
            t = try Self.bindLoopback(SOCK_STREAM, port: udpPort)   // the port UDP actually got
        } catch {
            close(s); throw error
        }
        guard listen(t, 16) == 0 else {
            let e = errno
            close(t); close(s)
            throw VeloxError.socketSetupFailed("dns tcp listen(127.0.0.1:\(udpPort))", e)
        }
        let flags = fcntl(t, F_GETFL, 0)
        _ = fcntl(t, F_SETFL, flags | O_NONBLOCK)
        boundPort = udpPort
        fd = s
        tcpFd = t
        source = makeSource(s) { [weak self] in self?.handleOne() }
        tcpSource = makeSource(t) { [weak self] in self?.acceptTCP() }
        Log.info("named-access DNS responder on 127.0.0.1:\(boundPort) (udp+tcp)")
    }

    /// One loopback socket of `type` bound to `port`, or a throw (nothing left open).
    private static func bindLoopback(_ type: Int32, port: UInt16) throws -> Int32 {
        let proto = type == SOCK_DGRAM ? "udp" : "tcp"
        let s = socket(AF_INET, type, 0)
        guard s >= 0 else { throw VeloxError.socketSetupFailed("dns \(proto) socket()", errno) }
        var yes: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let rc = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else {
            let e = errno
            close(s)
            throw VeloxError.socketSetupFailed("dns \(proto) bind(127.0.0.1:\(port))", e)
        }
        return s
    }

    /// A read source on `queue` that owns `s`: its cancel handler closes it and leaves `closed`,
    /// which is what `stop()` waits on.
    private func makeSource(_ s: Int32, _ handler: @escaping () -> Void) -> DispatchSourceRead {
        let src = DispatchSource.makeReadSource(fileDescriptor: s, queue: queue)
        src.setEventHandler(handler: handler)
        closed.enter()
        src.setCancelHandler { [closed] in close(s); closed.leave() }
        src.resume()
        return src
    }

    private func acceptTCP() {
        while true {
            let c = accept(tcpFd, nil, nil)
            if c < 0 { return }                       // EWOULDBLOCK — drained
            // Darwin's accept() hands back a socket that inherits the listener's O_NONBLOCK.
            // serveTCP reads blocking (bounded by SO_RCVTIMEO, which a non-blocking socket
            // ignores): left non-blocking, the first read() of a length prefix that has not
            // arrived yet returns EAGAIN and the connection closes unanswered. The listener
            // itself stays non-blocking so this loop drains and returns.
            guard Self.makeBlocking(c) else { close(c); continue }
            let n = tcpInFlight.withLock { v -> Int in v += 1; return v }
            guard n <= Self.maxTCPInFlight else {
                tcpInFlight.withLock { $0 -= 1 }
                close(c); continue                    // shed load rather than spawn unbounded work
            }
            // Off `queue`: the reads below block (bounded by SO_RCVTIMEO) and this queue also
            // serves every UDP query.
            DispatchQueue.global().async { [weak self] in
                self?.serveTCP(c)
                self?.tcpInFlight.withLock { $0 -= 1 }
            }
        }
    }

    /// Clear O_NONBLOCK (inherited from the listener on Darwin) and SIGPIPE-proof `c`, so a
    /// client that hangs up mid-reply costs an EPIPE, not the process. False if fcntl fails.
    static func makeBlocking(_ c: Int32) -> Bool {
        let fl = fcntl(c, F_GETFL, 0)
        guard fl >= 0, fcntl(c, F_SETFL, fl & ~O_NONBLOCK) == 0 else { return false }
        var yes: Int32 = 1
        setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        return true
    }

    /// One TCP connection: `[2-byte length][message]`, repeated until EOF (RFC 7766 allows
    /// several queries per connection). Bounded by a receive timeout so a client that opens a
    /// connection and says nothing cannot pin a slot.
    private func serveTCP(_ c: Int32) {
        defer { close(c) }
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(c, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        while true {
            var len = [UInt8](repeating: 0, count: 2)
            guard Self.readFull(c, &len, 2) else { return }
            let want = Int(len[0]) << 8 | Int(len[1])
            guard want >= 12, want <= 4096 else { return }   // 12 = header; cap the allocation
            var msg = [UInt8](repeating: 0, count: want)
            guard Self.readFull(c, &msg, want) else { return }
            let reply = Self.buildReply(msg, registry: registry)
            guard !reply.isEmpty, reply.count <= 0xFFFF else { return }
            var out: [UInt8] = [UInt8((reply.count >> 8) & 0xff), UInt8(reply.count & 0xff)]
            out += reply
            guard FDIO.writeAll(c, out) else { return }
        }
    }

    /// Read exactly `count` bytes, retrying short reads and EINTR. False on EOF/timeout/error.
    private static func readFull(_ fd: Int32, _ buf: inout [UInt8], _ count: Int) -> Bool {
        var got = 0
        while got < count {
            let n = buf.withUnsafeMutableBytes { p -> Int in
                read(fd, p.baseAddress!.advanced(by: got), count - got)
            }
            if n > 0 { got += n; continue }
            if n < 0 && errno == EINTR { continue }
            return false
        }
        return true
    }

    /// Unbind, synchronously: both sockets are closed when this returns, so whoever is told
    /// next (the `names.lock` waiter, once `NameService` releases it) binds at once.
    /// Never call it on the responder's own queue (the wait is for that queue's cancel handlers).
    public func stop() {
        dispatchPrecondition(condition: .notOnQueue(queue))
        queue.sync {
            source?.cancel(); source = nil; fd = -1
            tcpSource?.cancel(); tcpSource = nil; tcpFd = -1
        }
        closed.wait()
    }

    private func handleOne() {
        var buf = [UInt8](repeating: 0, count: 1500)   // EDNS clients may exceed 512
        var from = sockaddr_storage()
        var fromLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let n = withUnsafeMutablePointer(to: &from) { fp in
            fp.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buf, buf.count, 0, $0, &fromLen) }
        }
        guard n >= 12 else { return }
        let reply = Self.buildReply(Array(buf[0..<n]), registry: registry)
        guard !reply.isEmpty else { return }   // not a query we should answer
        _ = withUnsafePointer(to: &from) { fp in
            fp.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                reply.withUnsafeBytes { sendto(fd, $0.baseAddress, reply.count, 0, sa, fromLen) }
            }
        }
    }

    // MARK: wire-format (ported from the guest: parse_qname / build_a_reply / build_empty_reply)

    /// The suffix VM names live under: `<vm>.vm.velox.local`.
    public static let machineSuffix = ".vm" + domainSuffix

    /// Where a query name falls relative to our zone. Pure, so the routing is testable without
    /// a socket.
    public enum Zone: Equatable, Sendable {
        /// Not under `velox.local` — not ours (REFUSED).
        case outOfZone
        /// `velox.local` itself.
        case apex
        /// `vm.velox.local` itself — an empty non-terminal (NODATA, never NXDOMAIN, so a resolver
        /// doesn't conclude every `<vm>.vm.velox.local` below it is gone too; RFC 8020).
        case machinesApex
        /// `<vm>.vm.velox.local` → the `.machines` map.
        case machine(String)
        /// `<name>.velox.local` → the `.engine` (containers) map.
        case container(String)
    }

    public static func zone(of name: String) -> Zone {
        let n = name.lowercased()
        if n == NamedAccess.domain { return .apex }
        guard n.hasSuffix(domainSuffix) else { return .outOfZone }
        if n == "vm" + domainSuffix { return .machinesApex }
        if n.hasSuffix(machineSuffix) { return .machine(String(n.dropLast(machineSuffix.count))) }
        return .container(String(n.dropLast(domainSuffix.count)))
    }

    /// Nil when the header says this isn't a plain single-question query we should answer.
    /// Checked before anything else because answering a *response* creates a self-sustaining
    /// packet loop with any local process that can spoof our own source port, and because
    /// echoing a QDCOUNT we then truncate produces a malformed reply.
    ///   • QR (bit 7 of byte 2) must be 0 — a query, not a response.
    ///   • OPCODE (bits 3-6) must be 0 — a standard query, not NOTIFY/UPDATE.
    ///   • QDCOUNT must be exactly 1 — we only ever copy the first question.
    static func isAnswerableQuery(_ q: [UInt8]) -> Bool {
        guard q.count >= 12 else { return false }
        guard q[2] & 0x80 == 0, (q[2] >> 3) & 0x0F == 0 else { return false }
        return (UInt16(q[4]) << 8 | UInt16(q[5])) == 1
    }

    /// DNS RCODEs we emit.
    enum RCode: UInt8 { case noError = 0, formErr = 1, nxDomain = 3, notImp = 4, refused = 5 }

    /// The reply for one query, or `[]` for a packet that must get none.
    ///
    /// Every well-formed *query* gets an answer — a silently dropped one costs the client its
    /// whole retry/timeout cycle (seconds), which is what made out-of-zone and malformed queries
    /// look like a hang. Only a **response** (QR=1) or a runt is dropped: answering a response is
    /// the packet-loop risk `isAnswerableQuery` documents.
    ///   • not a standard query (OPCODE ≠ 0) → NOTIMP; QDCOUNT ≠ 1 or unparsable question → FORMERR
    ///   • QCLASS ≠ IN, or a name outside `velox.local` → REFUSED (we are authoritative for one zone
    ///     and recurse for nobody — NXDOMAIN there would be a lie a cache keeps)
    ///   • `velox.local` apex → NOERROR: SOA for an SOA query, NODATA (+SOA) otherwise
    ///   • `vm.velox.local` → NODATA (+SOA), unless a container is named `vm`
    ///   • `<x>.vm.velox.local` → the VM `<x>`, else the container `<x>.vm` (compose project `vm`)
    ///   • a known name: A → the address; AAAA / HTTPS / SVCB / anything else → NODATA (+SOA), so
    ///     the stub falls back to A without waiting
    ///   • an unknown name → NXDOMAIN (+SOA, 1 s negative TTL)
    public static func buildReply(_ q: [UInt8], registry: NameRegistry) -> [UInt8] {
        guard q.count >= 12, q[2] & 0x80 == 0 else { return [] }   // runt or a response: silence
        guard (q[2] >> 3) & 0x0F == 0 else { return headerOnly(q, .notImp) }
        guard isAnswerableQuery(q), let (name, qtype, qend) = parseQName(q) else {
            return headerOnly(q, .formErr)
        }
        // QCLASS must be IN (1); a CH/HS question must not get an IN answer.
        guard qclassIsIN(q, qend: qend) else { return rcodeReply(q, qend: qend, .refused) }
        let address: in_addr_t?
        switch zone(of: name) {
        case .outOfZone:
            return rcodeReply(q, qend: qend, .refused)
        case .apex:
            return qtype == 6 ? soaReply(q, qend: qend) : emptyReply(q, qend: qend)
        case .machinesApex:
            // A container named `vm` keeps its record; otherwise the empty non-terminal.
            guard let ip = registry.address(for: "vm", source: .engine) else { return emptyReply(q, qend: qend) }
            address = ip
        case .machine(let bare):
            // A VM wins; a miss falls back to the containers, so a compose project named `vm`
            // (`<service>.vm`) or a container `<x>.vm` resolves exactly as it did before VMs.
            address = registry.address(for: bare, source: .machines)
                ?? registry.address(for: bare + ".vm", source: .engine)
        case .container(let bare):
            address = registry.address(for: bare, source: .engine)
        }
        guard let ip = address else { return nxdomain(q) }
        // A (1) or ANY (255) → the address; every other type of a name that exists is NODATA.
        return qtype == 1 || qtype == 255 ? aReply(q, qend: qend, addr: ip) : emptyReply(q, qend: qend)
    }

    /// QCLASS sits in the two bytes just before `qend`.
    static func qclassIsIN(_ q: [UInt8], qend: Int) -> Bool {
        guard qend >= 2, qend <= q.count else { return false }
        return (UInt16(q[qend - 2]) << 8 | UInt16(q[qend - 1])) == 1
    }

    /// Extract the lowercased query name, qtype, and the offset just past the question.
    public static func parseQName(_ q: [UInt8]) -> (String, UInt16, Int)? {
        guard q.count >= 12 else { return nil }
        var pos = 12, name = ""
        while true {
            guard pos < q.count else { return nil }
            let len = Int(q[pos]); pos += 1
            if len == 0 { break }
            if len & 0xC0 != 0 { return nil }            // compression isn't valid in a question
            guard pos + len <= q.count else { return nil }
            if !name.isEmpty { name += "." }
            name += (String(bytes: q[pos..<pos + len], encoding: .ascii) ?? "").lowercased()
            pos += len
        }
        guard pos + 4 <= q.count else { return nil }
        return (name, (UInt16(q[pos]) << 8) | UInt16(q[pos + 1]), pos + 4)
    }

    /// Header + question copied from the query, flags set for an authoritative reply with
    /// `rcode`, and the given section counts.
    private static func replyHeader(_ q: [UInt8], qend: Int, _ rcode: RCode,
                                    an: UInt8 = 0, ns: UInt8 = 0) -> [UInt8] {
        var r = Array(q[0..<qend])
        r[2] = 0x84 | (q[2] & 0x01)                       // QR=1, AA=1, OPCODE 0, RD copied
        r[3] = 0x80 | rcode.rawValue                      // RA=1, RCODE
        r[6] = 0; r[7] = an; r[8] = 0; r[9] = ns; r[10] = 0; r[11] = 0
        return r
    }

    /// A reply with no question we could trust (FORMERR / NOTIMP): the bare header, QDCOUNT=0.
    static func headerOnly(_ q: [UInt8], _ rcode: RCode) -> [UInt8] {
        guard q.count >= 12 else { return [] }
        var r = Array(q[0..<12])
        r[2] = 0x80 | (q[2] & 0x79)                       // QR=1, OPCODE + RD echoed, AA=0
        r[3] = 0x80 | rcode.rawValue
        for i in 4...11 { r[i] = 0 }
        return r
    }

    /// The question echoed with `rcode` and empty sections (REFUSED).
    static func rcodeReply(_ q: [UInt8], qend: Int, _ rcode: RCode) -> [UInt8] {
        var r = replyHeader(q, qend: qend, rcode)
        r[2] &= ~0x04                                     // not authoritative for what we refuse
        return r
    }

    static func aReply(_ q: [UInt8], qend: Int, addr: in_addr_t) -> [UInt8] {
        var r = replyHeader(q, qend: qend, .noError, an: 1)
        r += [0xC0, 0x0C, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0x02, 0x00, 0x04] // ptr, A, IN, TTL 2s, len 4
        var a = addr                                      // already network byte order
        withUnsafeBytes(of: &a) { r.append(contentsOf: $0) }
        return r
    }

    /// NODATA: NOERROR, no answers, the zone SOA in authority so the empty answer is cached for
    /// 1 s (RFC 2308) rather than the resolver's own, longer default.
    static func emptyReply(_ q: [UInt8], qend: Int) -> [UInt8] {
        replyHeader(q, qend: qend, .noError, ns: 1) + soaAuthority(zone: NamedAccess.domain)
    }

    /// The apex SOA as the answer to an SOA query.
    static func soaReply(_ q: [UInt8], qend: Int) -> [UInt8] {
        replyHeader(q, qend: qend, .noError, an: 1) + soaAuthority(zone: NamedAccess.domain)
    }

    /// A DNS query packet: header (`id`, `flags` — RD by default — and `qdcount`, all other
    /// counts 0), then one question `name`/`qtype`/`qclass`. The single query encoder: the
    /// `velox dns status` probe and the selftests build theirs here, so the wire format can't
    /// drift (§10). `qdcount` is written as given, so a test can declare a count the packet
    /// doesn't carry.
    public static func query(name: String, qtype: UInt16 = 1, qclass: UInt16 = 1,
                             id: UInt16 = 0, flags: UInt16 = 0x0100, qdcount: UInt16 = 1) -> [UInt8] {
        func be(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xff)] }
        return be(id) + be(flags) + be(qdcount) + [0, 0, 0, 0, 0, 0]
            + encodeName(name) + be(qtype) + be(qclass)
    }

    /// Encode a dotted name into DNS wire format (length-prefixed labels, root terminator).
    static func encodeName(_ name: String) -> [UInt8] {
        var out: [UInt8] = []
        for label in name.split(separator: ".") {
            let bytes = Array(label.utf8.prefix(63))
            out.append(UInt8(bytes.count))
            out += bytes
        }
        out.append(0)
        return out
    }

    /// A minimal SOA for the zone, carrying **MINIMUM = 1 second**.
    ///
    /// This is the whole point of the record. Under RFC 2308 a resolver takes its *negative*
    /// cache TTL from the SOA in the authority section of an NXDOMAIN (or NODATA); with no SOA it
    /// falls back to its own default, and mDNSResponder's is both long and sticky. That produced a
    /// recurring, baffling failure: query `<name>.velox.local` while the container happens to
    /// be down (an engine restart, a `compose down`, a recreate), and the name stays dead for
    /// the rest of the cache period even though the responder answers it correctly the whole
    /// time — verifiable only by querying the responder directly. Positive answers already use
    /// a 2 s TTL for the mirror-image reason (container IPs change on recreate).
    static func soaAuthority(zone: String) -> [UInt8] {
        let mname = encodeName("ns." + zone)
        let rname = encodeName("hostmaster." + zone)
        var rec = encodeName(zone)
        rec += [0x00, 0x06, 0x00, 0x01]                   // TYPE=SOA, CLASS=IN
        rec += [0x00, 0x00, 0x00, 0x01]                   // TTL 1s (the record itself)
        let rdlen = mname.count + rname.count + 20
        rec += [UInt8((rdlen >> 8) & 0xff), UInt8(rdlen & 0xff)]
        rec += mname
        rec += rname
        rec += [0, 0, 0, 1]                               // SERIAL
        rec += [0, 0, 0, 60]                              // REFRESH
        rec += [0, 0, 0, 60]                              // RETRY
        rec += [0, 0, 0, 60]                              // EXPIRE
        rec += [0, 0, 0, 1]                               // MINIMUM — the negative-cache TTL
        return rec
    }

    static func nxdomain(_ q: [UInt8]) -> [UInt8] {
        guard q.count >= 12 else { return [] }   // r[2…11] below would be out of range
        let qend = parseQName(q).map { $0.2 } ?? min(q.count, 12)
        return replyHeader(q, qend: qend, .nxDomain, ns: 1) + soaAuthority(zone: NamedAccess.domain)
    }
}
