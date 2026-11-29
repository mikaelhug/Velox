import CryptoKit
import Foundation
import VeloxCore
import Virtualization

// A tiny, dependency-free test runner for VeloxCore's pure logic. XCTest isn't
// available under Command Line Tools (this repo's toolchain), so we assert by
// hand and exit non-zero on the first failure. Run: `swift run velox-selftest`.

// Ignore SIGPIPE, exactly as `velox` and `VeloxApp` do at startup. Several tests drive real
// sockets, and writing to one whose peer has already closed must surface as EPIPE rather
// than kill the process. Without this the socket tests are timing-dependent: they passed on
// a developer's Mac and killed the runner with signal 13 (exit 141) in CI, producing a
// failure with no output at all.
signal(SIGPIPE, SIG_IGN)

var failures = 0
@MainActor func check(_ condition: Bool, _ message: String) {
    if condition {
        print("  ok  \(message)")
    } else {
        failures += 1
        print("FAIL  \(message)")
    }
}
@MainActor func equal<T: Equatable>(_ a: T, _ b: T, _ message: String) {
    check(a == b, "\(message) (\(a) == \(b))")
}

func section(_ name: String) { print("\n== \(name) ==") }

// MARK: ANSIParser

section("ANSIParser")
do {
    let plain = ANSIParser.parse("hello")
    equal(plain.count, 1, "plain text is one span")
    check(plain.first?.foreground == nil, "plain text has no color")

    let red = ANSIParser.parse("\u{1B}[31mRED\u{1B}[0m")
    equal(red.first?.text ?? "", "RED", "red span text")
    check(red.first?.foreground == .standard(1), "red is standard(1)")

    let mixed = ANSIParser.parse("\u{1B}[1;92mOK\u{1B}[0mdone")
    equal(mixed.count, 2, "bold-bright then reset → two spans")
    check(mixed[0].bold, "first span is bold")
    check(mixed[0].foreground == .bright(2), "first span is bright green")
    check(mixed[1].foreground == nil, "reset clears color")

    check(ANSIParser.parse("\u{1B}[38;2;10;20;30mX").first?.foreground == .rgb(10, 20, 30), "truecolor fg")
    check(ANSIParser.parse("\u{1B}[38;5;200mY").first?.foreground == .indexed(200), "256-color fg")
    check(ANSIParser.parse("\u{1B}[4;44mU").first?.underline == true, "underline flag")
    equal(ANSIParser.parse("\u{1B}[2K\u{1B}[1AHi").map(\.text).joined(), "Hi", "cursor sequences stripped")
}

// MARK: HTTP response decoding (over a pipe)

section("HTTPCodec")
func pipeWith(_ s: String) -> Int32 {
    var fds = [Int32](repeating: 0, count: 2)
    _ = pipe(&fds)
    Array(s.utf8).withUnsafeBytes { _ = write(fds[1], $0.baseAddress, $0.count) }
    close(fds[1])
    return fds[0]
}
do {
    let clFd = pipeWith("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}")
    let (clStatus, clBody) = try HTTPCodec.readResponse(fd: clFd); close(clFd)
    equal(clStatus, 200, "content-length status")
    equal(String(decoding: clBody, as: UTF8.self), "{}", "content-length body")

    let chFd = pipeWith("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n")
    let (chStatus, chBody) = try HTTPCodec.readResponse(fd: chFd); close(chFd)
    equal(chStatus, 200, "chunked status")
    equal(String(decoding: chBody, as: UTF8.self), "hello world", "chunked body reassembled")

    let eofFd = pipeWith("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\nstreamed")
    let (_, eofBody) = try HTTPCodec.readResponse(fd: eofFd); close(eofFd)
    equal(String(decoding: eofBody, as: UTF8.self), "streamed", "read-to-EOF body")

    let req = String(decoding: HTTPCodec.request(method: "POST", path: "/p", body: Data("{}".utf8)), as: UTF8.self)
    check(req.hasPrefix("POST /p HTTP/1.1\r\n"), "request line")
    check(req.contains("Content-Length: 2\r\n"), "request content-length")
} catch {
    failures += 1
    print("FAIL  HTTPCodec threw: \(error)")
}

// MARK: Log frame parsing

section("LogFrameParser")
func frame(_ stream: UInt8, _ text: String) -> Data {
    var d = Data([stream, 0, 0, 0])
    let p = Array(text.utf8); let n = UInt32(p.count)
    d.append(contentsOf: [UInt8(n >> 24 & 0xFF), UInt8(n >> 16 & 0xFF), UInt8(n >> 8 & 0xFF), UInt8(n & 0xFF)])
    d.append(contentsOf: p)
    return d
}
do {
    let parser = LogFrameParser()
    var acc = frame(1, "out\n") + frame(2, "err\n")
    var frames: [LogFrame] = []
    parser.parse(&acc) { frames.append($0) }
    equal(frames.count, 2, "two multiplexed frames")
    check(frames.first?.stream == .stdout && frames.first?.text == "out\n", "stdout frame")
    check(frames.last?.stream == .stderr && frames.last?.text == "err\n", "stderr frame")
    check(acc.isEmpty, "buffer fully consumed")

    var partial = Data(frame(1, "hello").prefix(10)) // header + 2 of 5 payload bytes
    var none: [LogFrame] = []
    parser.parse(&partial) { none.append($0) }
    check(none.isEmpty, "partial frame yields nothing")
    equal(partial.count, 10, "partial frame preserved")
}

// MARK: Model decoding

section("Models")
do {
    let cjson = """
    [{"Id":"abc123def456","Names":["/web"],"Image":"nginx:latest","ImageID":"sha256:x",
      "State":"running","Status":"Up 2 minutes","Created":1717000000,
      "Ports":[{"PrivatePort":80,"PublicPort":8080,"Type":"tcp"}]}]
    """
    let containers = try JSONDecoder().decode([ContainerSummary].self, from: Data(cjson.utf8))
    equal(containers.first?.displayName ?? "", "web", "container name slash stripped")
    check(containers.first?.isRunning == true, "container running")
    equal(containers.first?.ports.first?.label ?? "", "8080:80/tcp", "port label")

    let ijson = """
    [{"Id":"sha256:deadbeefcafef00d","RepoTags":["ghcr.io/acme/api:2.3"],"Created":1,"Size":92}]
    """
    let images = try JSONDecoder().decode([ImageSummary].self, from: Data(ijson.utf8))
    equal(images.first?.repository ?? "", "ghcr.io/acme/api", "image repository split")
    equal(images.first?.tag ?? "", "2.3", "image tag split")
    equal(images.first?.shortID ?? "", "deadbeefcafe", "image short id")

    let vjson = """
    {"Volumes":[{"Name":"pgdata","Driver":"local","Mountpoint":"/m","UsageData":{"Size":1024,"RefCount":1}}]}
    """
    let vols = try JSONDecoder().decode(VolumeListResponse.self, from: Data(vjson.utf8))
    equal(vols.volumes.first?.size ?? -1, 1024, "volume usage size")

    let njson = """
    [{"Id":"n","Name":"bridge","Driver":"bridge","Scope":"local",
      "IPAM":{"Config":[{"Subnet":"172.17.0.0/16"}]},
      "Containers":{"abc":{"Name":"web","IPv4Address":"172.17.0.2/16"}}}]
    """
    let nets = try JSONDecoder().decode([NetworkSummary].self, from: Data(njson.utf8))
    equal(nets.first?.subnets ?? [], ["172.17.0.0/16"], "network subnet")
    equal(nets.first?.attachedContainers.first?.name ?? "", "web", "attached container")
} catch {
    failures += 1
    print("FAIL  Models threw: \(error)")
}

// MARK: Reference + config + shares

section("Misc")
equal(DockerClient.splitReference("nginx").tag, "latest", "bare ref defaults to latest")
equal(DockerClient.splitReference("nginx:1.25").tag, "1.25", "ref tag parsed")
equal(DockerClient.splitReference("localhost:5000/app").tag, "latest", "registry port not a tag")

do {
    var cfg = VeloxConfig.default
    cfg.cpuCount = 6; cfg.fileShares = ["/opt/data"]
    let round = try JSONDecoder().decode(VeloxConfig.self, from: JSONEncoder().encode(cfg))
    equal(round.cpuCount, 6, "config cpu round-trips")
    equal(round.fileShares, ["/opt/data"], "config shares round-trip")
    equal(round.resources.cpuCount, 6, "config → resources")
} catch {
    failures += 1
    print("FAIL  VeloxConfig threw: \(error)")
}

let adverts = VMConfiguration.shareAdvertisement(for: [
    URL(fileURLWithPath: "/Users"),
    URL(fileURLWithPath: "/definitely/not/here/xyz"),
    URL(fileURLWithPath: "/tmp"),
])
equal(adverts.count, 1, "shareAdvertisement skips /Users and missing dirs")
equal(adverts.first?.path ?? "", "/tmp", "shareAdvertisement keeps existing dir")
check(adverts.first?.tag.hasPrefix("vlx") ?? false, "share tag prefixed vlx")

// MARK: Resources (swap + resource saver)

section("Resources")
do {
    var cfg = VeloxConfig.default
    cfg.swapGiB = 2
    cfg.resourceSaverEnabled = false
    cfg.resourceSaverMinutes = 12
    let round = try JSONDecoder().decode(VeloxConfig.self, from: JSONEncoder().encode(cfg))
    equal(round.swapGiB, 2, "swap round-trips")
    equal(round.resources.swapMiB, 2048, "swapGiB → swapMiB")
    equal(round.resourceSaverEnabled, false, "resource saver toggle round-trips")
    equal(round.resourceSaverMinutes, 12, "resource saver minutes round-trip")

    // swap=0 means no swap advertised.
    var noSwap = VeloxConfig.default; noSwap.swapGiB = 0
    equal(noSwap.resources.swapMiB, 0, "swap off → 0 MiB")

    // Resource Saver floor: ¼ of RAM clamped to [512 MiB, 1 GiB].
    var big = VeloxConfig.default; big.memoryGiB = 16
    equal(big.resourceSaverFloorBytes, 1024 * 1024 * 1024, "floor clamped to 1 GiB ceiling")
    var small = VeloxConfig.default; small.memoryGiB = 1
    equal(small.resourceSaverFloorBytes, 512 * 1024 * 1024, "floor clamped to 512 MiB minimum")
    var mid = VeloxConfig.default; mid.memoryGiB = 3
    equal(mid.resourceSaverFloorBytes, 768 * 1024 * 1024, "floor is ¼ of RAM in the band")
} catch {
    failures += 1
    print("FAIL  Resources threw: \(error)")
}

// MARK: GuestImage share advertising

section("GuestImage.advertising")
do {
    let base = GuestImage(kernelURL: URL(fileURLWithPath: "/k"),
                          rootDiskURL: URL(fileURLWithPath: "/r"),
                          kernelCommandLine: "console=hvc0")
    equal(base.advertising(shares: []).kernelCommandLine, "console=hvc0",
          "no shares → cmdline unchanged")
    let adv = base.advertising(shares: [URL(fileURLWithPath: "/tmp")])
    check(adv.kernelCommandLine.contains(" velox.shares="), "shares → velox.shares on cmdline")
    if let b64 = adv.kernelCommandLine.split(separator: " ")
        .first(where: { $0.hasPrefix("velox.shares=") })?.dropFirst("velox.shares=".count),
       let decoded = Data(base64Encoded: String(b64)),
       let text = String(data: decoded, encoding: .utf8) {
        check(text.hasSuffix("\t/tmp"), "advertised payload maps tag → /tmp")
    } else {
        failures += 1; print("FAIL  could not decode velox.shares payload")
    }
}

// MARK: NameDNSResponder wire format

section("NameDNSResponder")
do {
    /// A minimal DNS query: header (id 0xBEEF, RD) + QNAME labels + qtype/qclass IN.
    func query(_ name: String, qtype: UInt16 = 1) -> [UInt8] {
        NameDNSResponder.query(name: name, qtype: qtype, id: 0xBEEF)
    }
    let registry = NameRegistry()
    registry.update(["web": inet_addr("172.17.0.2")])

    // The one query encoder (also the `velox dns status` probe): exact wire bytes.
    equal(NameDNSResponder.query(name: "velox.local", qtype: 6, id: 0x5645),
          [0x56, 0x45, 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0,
           5, 0x76, 0x65, 0x6C, 0x6F, 0x78, 5, 0x6C, 0x6F, 0x63, 0x61, 0x6C, 0, 0, 6, 0, 1],
          "query builder: header + QNAME + SOA/IN")
    equal(NameDNSResponder.query(name: String(repeating: "a", count: 70) + ".local").count,
          12 + 1 + 63 + 1 + 5 + 1 + 4, "query builder: labels clamped to 63 bytes")

    if let (name, qtype, qend) = NameDNSResponder.parseQName(query("WeB.Velox.Local")) {
        equal(name, "web.velox.local", "qname lowercased")
        equal(qtype, 1, "qtype A")
        equal(qend, 12 + 17 + 4, "qend just past the question")
    } else { failures += 1; print("FAIL  parseQName on valid query") }
    check(NameDNSResponder.parseQName([0xBE, 0xEF, 0x01]) == nil, "short packet → nil")
    check(NameDNSResponder.parseQName(query("web.velox.local").dropLast(3).map { $0 }) == nil,
          "truncated question → nil")

    let a = NameDNSResponder.buildReply(query("web.velox.local"), registry: registry)
    check(a[2] & 0x80 != 0 && a[3] & 0x0F == 0, "known name → QR=1, NOERROR")
    equal(Int(a[7]), 1, "known name → ANCOUNT=1")
    equal(Array(a.suffix(4)), [172, 17, 0, 2], "answer carries the container IP")

    let nx = NameDNSResponder.buildReply(query("ghost.velox.local"), registry: registry)
    equal(Int(nx[3] & 0x0F), 3, "unknown name → NXDOMAIN")
    equal(Int(nx[7]), 0, "unknown name → no answers")

    let aaaa = NameDNSResponder.buildReply(query("web.velox.local", qtype: 28), registry: registry)
    equal(Int(aaaa[3] & 0x0F), 0, "AAAA → NOERROR (so the client falls back to A)")
    equal(Int(aaaa[7]), 0, "AAAA → empty answer section")

    let foreign = NameDNSResponder.buildReply(query("example.com"), registry: registry)
    equal(Int(foreign[3] & 0x0F), 5, "non-velox.local suffix → REFUSED (not our zone)")
}

// MARK: NXDOMAIN carries an SOA so the negative answer is not cached for long

section("NameDNSResponder.nxdomain")
@MainActor func nxdomainSOATest() {
    // A bare NXDOMAIN (no SOA) leaves the negative TTL to the resolver's own default, and
    // mDNSResponder's is long and sticky — which is why a container that happened to be down
    // when a name was first queried stayed unreachable by name long after it came back, while
    // the responder answered it correctly the whole time. RFC 2308: the negative-cache TTL is
    // the SOA MINIMUM in the authority section. Driven through the public entry point, so this
    // is what actually goes on the wire.
    let q = NameDNSResponder.query(name: "nope.velox.local", id: 0x1234)   // QTYPE=A, QCLASS=IN
    let r = NameDNSResponder.buildReply(q, registry: NameRegistry())
    equal(Int(r[3] & 0x0f), 3, "RCODE is NXDOMAIN")
    equal((Int(r[6]) << 8) | Int(r[7]), 0, "ANCOUNT is 0")
    equal((Int(r[8]) << 8) | Int(r[9]), 1, "NSCOUNT is 1 — an SOA is present")
    // Walk to the authority record: header + question, then the owner name, type/class/ttl.
    let qend = q.count
    check(r.count > qend + 11, "the reply carries an authority record after the question")
    if r.count > qend + 11 {
        var p = qend
        while p < r.count, r[p] != 0 { p += Int(r[p]) + 1 }     // skip the owner labels
        p += 1
        equal((Int(r[p]) << 8) | Int(r[p + 1]), 6, "authority record is type SOA")
        let rdlen = (Int(r[p + 8]) << 8) | Int(r[p + 9])
        equal(rdlen, r.count - (p + 10), "SOA RDLENGTH matches the bytes that follow")
        // MINIMUM is the last 4 bytes of the RDATA — the field that bounds negative caching.
        let n = r.count
        let minimum = (UInt32(r[n - 4]) << 24) | (UInt32(r[n - 3]) << 16)
                    | (UInt32(r[n - 2]) << 8)  |  UInt32(r[n - 1])
        equal(minimum, 1, "SOA MINIMUM (negative-cache TTL) is 1 second")
    }
}
nxdomainSOATest()

// MARK: Named-access domain + published bindings (UI affordances)

section("ContainerSummary affordances")
do {
    let running = ContainerSummary(id: "aaa", names: ["Web"], image: "nginx", state: "running",
                                   status: "Up 1 minute",
                                   ports: [PortMapping(ip: "0.0.0.0", privatePort: 80, publicPort: 8080),
                                           PortMapping(ip: "::", privatePort: 80, publicPort: 8080)],
                                   networkIPs: ["172.17.0.2"])
    equal(running.namedAccessDomain ?? "nil", "web.velox.local", "domain lowercased + suffixed")
    equal(running.publishedBindings.count, 1, "v4+v6 of the same publish dedup to one binding")
    equal(running.publishedBindings.first?.publicPort ?? 0, 8080, "binding carries the host port")

    let stopped = ContainerSummary(id: "bbb", names: ["web"], image: "nginx", state: "exited",
                                   status: "", networkIPs: ["172.17.0.2"])
    check(stopped.namedAccessDomain == nil, "stopped container → no domain")

    let multi = ContainerSummary(id: "ccc", names: ["web"], image: "nginx", state: "running",
                                 status: "", networkIPs: ["172.17.0.2", "172.18.0.2"])
    check(multi.namedAccessDomain == nil, "multi-network (ambiguous IP) → no domain")

    // dockerd emits Ports in Go-map order (random per call): decoding must sort them so
    // the UI's port links don't swap places on every re-list.
    let shuffled = """
    [{"Id":"ddd","Names":["/api"],"State":"running","Status":"Up","Ports":[
      {"IP":"::","PrivatePort":443,"PublicPort":8443,"Type":"tcp"},
      {"PrivatePort":9000,"Type":"tcp"},
      {"IP":"0.0.0.0","PrivatePort":80,"PublicPort":8080,"Type":"tcp"},
      {"IP":"0.0.0.0","PrivatePort":443,"PublicPort":8443,"Type":"tcp"},
      {"IP":"0.0.0.0","PrivatePort":53,"PublicPort":5353,"Type":"udp"}]}]
    """
    let a = try JSONDecoder().decode([ContainerSummary].self, from: Data(shuffled.utf8))[0]
    equal(a.publishedBindings.map(\.label).joined(separator: " "),
          "5353:53/udp 8080:80/tcp 8443:443/tcp", "published ports listed low → high")
    equal(a.ports.last?.label ?? "", "9000/tcp", "EXPOSE-only ports sort after published")
    equal(Array(a.ports.reversed()).sorted(), a.ports, "port order is total (ties can't shuffle)")

    // A Swift dictionary's iteration order differs per instance, so one decode can pass by
    // luck — decode repeatedly and require the network-name order every time.
    let multiNet = """
    [{"Id":"eee","Names":["/db"],"State":"running","Status":"Up","NetworkSettings":{"Networks":{
      "zeta":{"IPAddress":"172.23.0.2"},"alpha":{"IPAddress":"172.20.0.2"},
      "mid":{"IPAddress":"172.21.0.2"},"bridge":{"IPAddress":"172.17.0.2"}}}}]
    """
    let orders = try Set((0..<50).map { _ in
        try JSONDecoder().decode([ContainerSummary].self, from: Data(multiNet.utf8))[0].networkIPs
    })
    equal(orders, [["172.20.0.2", "172.17.0.2", "172.21.0.2", "172.23.0.2"]],
          "network IPs in network-name order on every decode")
}

// MARK: DockerRunCommand reconstruction

section("TableSelection")
do {
    // A standalone row "solo" and one Compose project "p" with three members.
    let open = TableSelection(rows: ["solo"],
                              groups: [.init(header: "project:p", members: ["a", "b", "c"], expanded: true)])
    let all: Set<String> = ["solo", "project:p", "a", "b", "c"]
    equal(open.resolve(["project:p"]), ["a", "b", "c"], "header alone → the whole project")
    equal(open.resolve(all), ["solo", "a", "b", "c"], "⌘A → everything")
    equal(open.resolve(all.subtracting(["b"])), ["solo", "a", "c"],
          "⌘A then ⌘-click a member out → that member is spared")
    equal(open.resolve(["project:p", "a"]), ["a"], "header + one member → just that member")
    equal(open.resolve(["solo", "project:p", "a"]), ["solo", "a"],
          "range ending mid-group → only the rows in range")
    equal(open.effective(all.subtracting(["b"])), ["solo", "a", "c"],
          "partial pick un-highlights the header")
    equal(open.effective(all), all, "full pick keeps the header")
    equal(open.effective(["project:p"]), ["project:p"], "header alone keeps the header")

    // Rows nobody can see never count: filtered out, or under a collapsed header.
    equal(open.resolve(["solo", "gone"]), ["solo"], "a row the table doesn't show is ignored")
    let shut = TableSelection(rows: ["solo"],
                              groups: [.init(header: "project:p", members: ["a", "b", "c"], expanded: false)])
    equal(shut.resolve(["a", "c"]), [], "hidden members of a collapsed group are ignored")
    equal(shut.resolve(["project:p", "a", "c"]), ["a", "b", "c"],
          "collapsed header + stale hidden members → the whole project it shows")
    let filtered = TableSelection(rows: ["x"])
    equal(filtered.resolve(["x", "y"]), ["x"], "flat table: rows the filter hides are dropped")
    equal(TableSelection(rows: [], groups: [.init(header: "project:e", members: [], expanded: true)])
            .resolve(["project:e"]), [], "an empty group resolves to nothing")
}

section("DockerRunCommand")
do {
    let inspect = ContainerInspect(
        name: "/web",
        config: .init(image: "nginx:latest", env: ["A=plain", "B=has space"],
                      cmd: ["nginx", "-g", "daemon off;"], workingDir: "/app"),
        hostConfig: .init(binds: ["pgdata:/data"],
                          portBindings: ["80/tcp": [.init(hostPort: "8080")],
                                         "53/udp": [.init(hostPort: "5353")]],
                          restartPolicy: .init(name: "unless-stopped")))
    // `build` returns the SUBCOMMAND only. Naming the daemon — and deciding how many shells
    // will re-parse the result — belongs to the caller, because those differ per target and
    // getting the second one wrong is remote code execution (it happened, twice).
    equal(DockerRunCommand.build(from: inspect),
          "run -d --name web -p 5353:53/udp -p 8080:80 -v pgdata:/data "
        + "-e A=plain -e 'B=has space' --restart unless-stopped -w /app "
        + "nginx:latest nginx -g 'daemon off;'",
          "full docker run reconstruction")
    equal(DockerRunCommand.quote("it's"), "'it'\\''s'", "single-quote escaping")
    let bare = ContainerInspect(name: "/x", config: .init(image: "alpine"), hostConfig: .init())
    equal(DockerRunCommand.build(from: bare), "run -d --name x alpine", "minimal container")

    // The remote wrapper must quote the WHOLE body again. ssh joins its remote-command
    // arguments with spaces and lets the server's shell re-parse them, so a body quoted once
    // arrives unquoted — and container metadata comes from the daemon, a machine the user may
    // not control. A `$(...)` in an env var would otherwise execute ON THE SERVER when the
    // copied command is pasted.
    let hostile = ContainerInspect(
        name: "/x",
        config: .init(image: "alpine", env: ["FOO=$(id -un)"]),
        hostConfig: .init())
    let body = DockerRunCommand.build(from: hostile)
    check(body.contains("'FOO=$(id -un)'"), "the env value is quoted once for the docker CLI")
    let remote = SSHTunnel.sshCommand(running: "docker \(body)",
                                      user: "deploy", hostname: "web1", port: 22)
    equal(remote,
          "ssh 'deploy@web1' 'docker run -d --name x -e '\\''FOO=$(id -un)'\\'' alpine'",
          "…and the whole body is quoted a second time for the server's shell")
    // Structural: everything after the destination is one quoted word.
    check(remote.hasSuffix("'"), "the remote body closes its quoting")
    check(!remote.contains("$(id -un) "), "no unquoted substitution reaches the remote shell")

    // A TTY is requested only where one is needed.
    check(SSHTunnel.sshCommand(running: "x", user: "u", hostname: "h", port: 22,
                               tty: true).hasPrefix("ssh -t "), "tty:true adds -t")
    check(SSHTunnel.sshCommand(running: "x", user: "u", hostname: "h", port: 2222)
            .hasPrefix("ssh -p 2222 "), "a custom port is passed")
}

// MARK: DockerDates (RFC3339 + Go zero-time sentinel)

section("DockerDates")
do {
    let d = DockerDates.parse("2026-06-10T09:15:01.123456789Z")
    check(d != nil, "nanosecond-fraction timestamp parses")
    if let d {
        equal(Int(d.timeIntervalSince1970), 1_781_082_901, "fraction stripped, seconds exact")
    }
    check(DockerDates.parse("2026-06-10T09:15:01Z") != nil, "no-fraction timestamp parses")
    check(DockerDates.parse("0001-01-01T00:00:00Z") == nil, "Go zero time → nil (never)")
    check(DockerDates.parse(nil) == nil && DockerDates.parse("") == nil, "nil/empty → nil")
}

// MARK: DiskUsage (/system/df) category math

section("DiskUsage")
do {
    let json = #"""
    {"LayersSize": 1000,
     "Images": [{"Size": 600, "SharedSize": 100, "Containers": 0},
                {"Size": 400, "SharedSize": 0, "Containers": 2}],
     "Containers": [{"SizeRw": 50, "State": "running"}, {"SizeRw": 30, "State": "exited"}],
     "Volumes": [{"UsageData": {"Size": 200, "RefCount": 1}},
                 {"UsageData": {"Size": 70, "RefCount": 0}}],
     "BuildCache": [{"Size": 90, "InUse": true}, {"Size": 25, "InUse": false}]}
    """#
    if let df = try? JSONDecoder().decode(DiskUsage.self, from: Data(json.utf8)) {
        equal(df.imagesTotal, 1000, "images total = LayersSize")
        equal(df.imagesReclaimable, 500, "unused image minus shared layers")
        equal(df.containersTotal, 80, "container rw layers summed")
        equal(df.containersReclaimable, 30, "only stopped containers reclaimable")
        equal(df.volumesTotal, 270, "volume sizes summed")
        equal(df.volumesReclaimable, 70, "only refcount-0 volumes reclaimable")
        equal(df.buildCacheTotal, 115, "build cache summed")
        equal(df.buildCacheReclaimable, 25, "only not-in-use cache reclaimable")
    } else { failures += 1; print("FAIL  DiskUsage decode") }
}

// MARK: ChurnBreaker state machine

section("ChurnBreaker")
do {
    /// Synthetic clock: milliseconds from an arbitrary base.
    func at(_ ms: UInt64) -> DispatchTime { DispatchTime(uptimeNanoseconds: 1_000_000_000 + ms * 1_000_000) }

    // A continuous empty streak must be sustained ≤100ms apart; brief bursts queue.
    var b = ChurnBreaker()
    equal(b.emptySubmit(now: at(0)), .queue, "first empty submit queues")
    equal(b.emptySubmit(now: at(80)), .queue, "empty at 80ms still queues")
    equal(b.emptySubmit(now: at(160)), .queue, "empty at 160ms still queues")
    equal(b.emptySubmit(now: at(240)), .queue, "empty at 240ms still queues (< 300ms trip)")
    check(!b.isOpen(now: at(250)), "not open before tripping")

    // Sustained continuous emptiness (> 300ms) trips → bypass + 2s cooldown.
    equal(b.emptySubmit(now: at(320)), .bypass, "continuous emptiness past 300ms trips")
    check(b.isOpen(now: at(400)), "open during the 2s cooldown")
    check(b.isOpen(now: at(2300)), "still open at 2.3s (cooldown ends at 2.32s)")
    check(!b.isOpen(now: at(2400)), "closed after the cooldown")

    // Persisting churn backs off: the next trip opens for 4s.
    equal(b.emptySubmit(now: at(2400)), .queue, "post-cooldown empty restarts the streak")
    equal(b.emptySubmit(now: at(2480)), .queue, "still within the streak window")
    equal(b.emptySubmit(now: at(2560)), .queue, "streak building")
    equal(b.emptySubmit(now: at(2640)), .queue, "streak building")
    equal(b.emptySubmit(now: at(2720)), .bypass, "second trip after another 300ms continuous")
    check(b.isOpen(now: at(6600)), "second cooldown backed off to 4s (ends at 6.72s)")
    check(!b.isOpen(now: at(6800)), "second cooldown over")

    // A served submit resets streak AND backoff: the next trip cools down 2s again.
    b.served()
    equal(b.emptySubmit(now: at(7000)), .queue, "served() restarted the streak")
    equal(b.emptySubmit(now: at(7080)), .queue, "streak building")
    equal(b.emptySubmit(now: at(7160)), .queue, "streak building")
    equal(b.emptySubmit(now: at(7240)), .queue, "streak building")
    equal(b.emptySubmit(now: at(7320)), .bypass, "trips again after 300ms continuous")
    check(b.isOpen(now: at(9300)), "cooldown is back to 2s after served() (ends at 9.32s)")
    check(!b.isOpen(now: at(9400)), "and closed after it")

    // A quiet gap (> 100ms with no empty submit) restarts the streak — no trip.
    var g = ChurnBreaker()
    equal(g.emptySubmit(now: at(0)), .queue, "gap test: streak starts")
    equal(g.emptySubmit(now: at(200)), .queue, "150ms+ quiet gap restarted the streak")
    equal(g.emptySubmit(now: at(450)), .queue, "another gap — 450ms total but never 300ms continuous")
}

// MARK: Storage — data-disk move (sparse-preserving)

/// Write a sparse file: 1 MiB of real data at each given offset, then truncate to `logical`.
func mkSparse(at url: URL, logical: off_t, dataAt offsets: [off_t]) {
    FileManager.default.createFile(atPath: url.path, contents: nil)
    let fd = open(url.path, O_WRONLY)
    guard fd >= 0 else { return }
    let block = [UInt8](repeating: 0xAB, count: 1 << 20)
    for off in offsets { block.withUnsafeBytes { _ = pwrite(fd, $0.baseAddress, $0.count, off) } }
    _ = ftruncate(fd, logical)
    close(fd)
}
func allocBytes(_ url: URL) -> Int { (try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? -1 }
func logicalBytes(_ url: URL) -> Int { (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? -1 }
@discardableResult func runTool(_ path: String, _ args: [String]) -> Int32 {
    let p = Process(); p.executableURL = URL(fileURLWithPath: path); p.arguments = args
    p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
    do { try p.run(); p.waitUntilExit(); return p.terminationStatus } catch { return -1 }
}

section("VeloxConfig.dataDiskURL")
do {
    var cfg = VeloxConfig.default
    equal(cfg.dataDiskURL.path, Paths.dataDisk.path, "nil dataDirectory → ~/.velox/data.img")
    cfg.dataDirectory = "/Volumes/Ext/Velox"
    equal(cfg.dataDiskURL.path, "/Volumes/Ext/Velox/data.img", "custom dataDirectory resolves under it")
}

section("Storage.stageDataDiskMove")
do {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent("velox-move-\(getpid())")
    let srcDir = base.appendingPathComponent("a"); let dstDir = base.appendingPathComponent("b")
    try? fm.createDirectory(at: srcDir, withIntermediateDirectories: true)
    try? fm.createDirectory(at: dstDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: base) }

    // Same volume → rename: instant, preserves the (sparse) file exactly.
    let src = srcDir.appendingPathComponent("data.img")
    mkSparse(at: src, logical: 256 << 20, dataAt: [0, 64 << 20, 200 << 20])
    check(allocBytes(src) < 16 << 20, "source is sparse (alloc \(allocBytes(src)) « 256 MiB)")
    let dst = dstDir.appendingPathComponent("data.img")
    do {
        try Storage.stageDataDiskMove(from: src, to: dst)
        check(fm.fileExists(atPath: src.path), "same-vol: stage leaves source intact (crash-safe)")
        equal(logicalBytes(dst), 256 << 20, "same-vol: logical size preserved")
        Storage.removeMovedSource(at: src)
        check(!fm.fileExists(atPath: src.path), "same-vol: source removed after commit")
    } catch { check(false, "same-vol move threw: \(error)") }

    // Refuse to clobber an existing destination (source left intact).
    let src2 = srcDir.appendingPathComponent("again.img")
    mkSparse(at: src2, logical: 8 << 20, dataAt: [0])
    var refused = false
    do { try Storage.stageDataDiskMove(from: src2, to: dst) } catch { refused = true }
    check(refused && fm.fileExists(atPath: src2.path), "refuses existing dst, leaves source intact")

    // Cross volume → sparse-preserving copy onto a real second APFS volume.
    let dmg = base.appendingPathComponent("vol.dmg")
    let vol = "VeloxMove\(getpid())"
    if runTool("/usr/bin/hdiutil", ["create", "-size", "512m", "-fs", "APFS", "-volname", vol, "-quiet", dmg.path]) == 0,
       runTool("/usr/bin/hdiutil", ["attach", "-quiet", dmg.path]) == 0 {
        let volDir = URL(fileURLWithPath: "/Volumes/\(vol)")
        let xsrc = srcDir.appendingPathComponent("cross.img")
        mkSparse(at: xsrc, logical: 256 << 20, dataAt: [0, 100 << 20, 255 << 20])
        let xAlloc = allocBytes(xsrc)
        let xdst = volDir.appendingPathComponent("data.img")
        do {
            try Storage.stageDataDiskMove(from: xsrc, to: xdst)
            equal(logicalBytes(xdst), 256 << 20, "cross-vol: logical size preserved")
            check(allocBytes(xdst) <= xAlloc + (4 << 20),
                  "cross-vol: SPARSE preserved (dst alloc \(allocBytes(xdst)) ≈ src \(xAlloc), not 256 MiB)")
            check(fm.fileExists(atPath: xsrc.path), "cross-vol: stage leaves source intact (crash-safe)")
            Storage.removeMovedSource(at: xsrc)
            check(!fm.fileExists(atPath: xsrc.path), "cross-vol: source removed after commit")
        } catch { check(false, "cross-vol move threw: \(error)") }
        runTool("/usr/bin/hdiutil", ["detach", "-quiet", volDir.path])
    } else {
        print("  skip  cross-volume sparse test (hdiutil unavailable)")
    }
}

// MARK: Workspaces

section("Workspace.dataDiskURL")
do {
    let now = Date()
    let def = Workspace(id: Workspace.defaultID, name: "Default", diskGiB: 64,
                        created: now, lastUsed: now)
    equal(def.dataDiskURL.path, Paths.dataDisk.path,
          "Default keeps the legacy ~/.velox/data.img slot")
    check(!def.ownsDirectory, "Default's folder is ~/.velox — not ours to delete")

    let fresh = Workspace(id: "abc-123", name: "Work", diskGiB: 64, created: now, lastUsed: now)
    equal(fresh.dataDiskURL.path,
          Paths.workspaces.appendingPathComponent("abc-123").appendingPathComponent("data.img").path,
          "a new workspace lands in workspaces/<id>/data.img")
    check(fresh.ownsDirectory, "an owned slot may have its folder removed")

    let moved = Workspace(id: "abc-123", name: "Work", directory: "/Volumes/Ext/Velox",
                          diskGiB: 64, created: now, lastUsed: now)
    equal(moved.dataDiskURL.path, "/Volumes/Ext/Velox/data.img",
          "a relocated workspace resolves under its directory")
    check(!moved.ownsDirectory,
          "a user-chosen folder is NEVER removed on delete (it could be ~/Documents)")
}

section("Workspace.validate")
do {
    check((try? Workspace.validate(name: "  Staging  ")) == "Staging", "names are trimmed")
    check((try? Workspace.validate(name: "   ")) == nil, "blank name rejected")
    check((try? Workspace.validate(name: String(repeating: "x", count: 65))) == nil,
          "over-long name rejected")
    check((try? Workspace.validate(name: "a\nb")) == nil, "newline in name rejected")
    equal(Workspace.normalized(" Staging "), "staging", "names compare case-insensitively")
}

section("WorkspaceStore.validateDiskPaths")
do {
    let now = Date()
    func ws(_ id: String, _ name: String, _ dir: String?) -> Workspace {
        Workspace(id: id, name: name, directory: dir, diskGiB: 64, created: now, lastUsed: now)
    }
    // Two entries resolving to the same file must be refused: they would share one inode,
    // and deleting either would destroy the other.
    var threw = false
    do { try WorkspaceStore.validateDiskPaths([ws("a", "A", "/tmp/velox-x"),
                                               ws("b", "B", "/tmp/velox-x")]) }
    catch { threw = true }
    check(threw, "two workspaces in one folder are rejected")

    // The legacy slot belongs to Default alone.
    threw = false
    do { try WorkspaceStore.validateDiskPaths([ws("other", "Other", Paths.root.path)]) }
    catch { threw = true }
    check(threw, "a non-default workspace may not claim ~/.velox/data.img")

    threw = false
    do { try WorkspaceStore.validateDiskPaths([ws(Workspace.defaultID, "Default", nil),
                                               ws("b", "B", "/tmp/velox-y")]) }
    catch { threw = true }
    check(!threw, "distinct locations are accepted")
}

// MARK: Remote hosts (SSH-tunnelled engines)

section("SystemInfo (/info)")
do {
    // The real payload shape, taken from a Debian 13 host running Docker 29.7.2.
    let full = """
    {"NCPU":4,"MemTotal":12432990208,"OperatingSystem":"Debian GNU/Linux 13 (trixie)",
     "KernelVersion":"6.12.101+deb13-amd64","Architecture":"x86_64",
     "ServerVersion":"29.7.2","Name":"mini","Swarm":{"NodeID":""}}
    """
    let info = try? JSONDecoder().decode(SystemInfo.self, from: Data(full.utf8))
    equal(info?.cpus ?? -1, 4, "NCPU decodes")
    equal(info?.memoryBytes ?? -1, 12_432_990_208, "MemTotal decodes")
    equal(info?.architecture ?? "", "x86_64", "Architecture decodes")
    equal(info?.serverVersion ?? "", "29.7.2", "ServerVersion decodes")
    equal(info?.name ?? "", "mini", "Name decodes")
    check(info?.operatingSystem?.hasPrefix("Debian") == true, "OperatingSystem decodes")
    // `/info` is large and version-dependent; a document missing keys we ask for must
    // still yield the fields it does carry rather than failing outright.
    let sparse = try? JSONDecoder().decode(SystemInfo.self, from: Data("{\"NCPU\":2}".utf8))
    equal(sparse?.cpus ?? -1, 2, "a sparse /info still decodes what it has")
    check(sparse?.memoryBytes == nil, "…and leaves the rest nil rather than throwing")
    check((try? JSONDecoder().decode(SystemInfo.self, from: Data("{}".utf8))) != nil,
          "an empty /info decodes to all-nil, not an error")

    // MemTotal is kernel-usable RAM, not installed RAM: firmware and the kernel image are
    // already subtracted, so a 12 GiB box reports ~11.58 (measured on a real host). We
    // report that honestly rather than rounding to a figure no source gave us — the API
    // cannot tell us the installed size at all.
    equal(info?.memoryDescription ?? "", "11.6 GB", "kernel-usable RAM is reported as measured")
    equal(SystemInfo(cpus: nil, memoryBytes: 16 << 30).memoryDescription ?? "",
          "16 GB", "an exact 16 GiB drops the trailing .0")
    equal(SystemInfo(cpus: nil, memoryBytes: 67_205_476_352).memoryDescription ?? "",
          "62.6 GB", "a large host is not rounded up to 64 either")
    check(SystemInfo(cpus: nil, memoryBytes: nil).memoryDescription == nil,
          "unknown memory yields nil rather than \"0 GB\"")
    check(SystemInfo(cpus: nil, memoryBytes: 0).memoryDescription == nil,
          "zero memory yields nil too")
}

section("UnixSocketAddress")
do {
    // Four call sites used to build this by hand and had already drifted (the rebind
    // capacity argument differed between copies). One helper, pinned here.
    equal(UnixSocketAddress.pathCapacity, 104, "sun_path is 104 bytes on Darwin")
    check(UnixSocketAddress.canRepresent("/tmp/x.sock"), "an ordinary path fits")
    check(UnixSocketAddress.canRepresent(String(repeating: "a", count: 103)),
          "103 bytes fits (leaving room for the NUL)")
    check(!UnixSocketAddress.canRepresent(String(repeating: "a", count: 104)),
          "104 bytes does not fit")

    // The body must not run at all for an unrepresentable path — a caller that mapped the
    // nil to its own error would otherwise have already issued a syscall on a junk address.
    var ran = false
    let over = UnixSocketAddress.withSockaddr(path: String(repeating: "b", count: 200)) { _, _ -> Int in
        ran = true; return 0
    }
    check(over == nil, "an over-long path returns nil")
    check(!ran, "…without invoking the body")

    // The address really is AF_UNIX with the path NUL-terminated in place.
    let observed: (family: Int, path: String, len: Int)? =
        UnixSocketAddress.withSockaddr(path: "/tmp/velox-addr.sock") { ptr, len in
            ptr.withMemoryRebound(to: sockaddr_un.self, capacity: 1) { un in
                var copy = un.pointee
                let path = withUnsafeBytes(of: &copy.sun_path) { raw -> String in
                    String(cString: raw.baseAddress!.assumingMemoryBound(to: CChar.self))
                }
                return (Int(copy.sun_family), path, Int(len))
            }
        }
    equal(observed?.family ?? -1, Int(AF_UNIX), "sun_family is AF_UNIX")
    equal(observed?.path ?? "", "/tmp/velox-addr.sock", "the path round-trips NUL-terminated")
    equal(observed?.len ?? -1, MemoryLayout<sockaddr_un>.size, "the length is sizeof(sockaddr_un)")

    // An empty path is representable (an autobind-style address); it must not trap.
    check(UnixSocketAddress.withSockaddr(path: "") { _, _ in true } == true,
          "an empty path is handled without trapping")
}

section("RemoteHost")
do {
    let host = RemoteHost(id: "abcd1234", name: "prod", user: "deploy", hostname: "web1.example.com")
    equal(host.sshDestination, "deploy@web1.example.com", "ssh destination is user@host")
    equal(host.port, 22, "default ssh port")
    equal(host.socketPath, "/var/run/docker.sock", "default remote socket")
    check(host.localSocketURL.path.hasSuffix("hosts/abcd1234.sock"),
          "the forwarded socket is derived from the id alone")
    equal(host.subtitle, "deploy@web1.example.com", "subtitle hides defaults")

    let odd = RemoteHost(id: "ef01", name: "nas", user: "root", hostname: "nas.lan",
                         port: 2222, socketPath: "/run/docker.sock")
    equal(odd.subtitle, "root@nas.lan:2222 · /run/docker.sock", "subtitle shows non-defaults")

    // The id lands inside sockaddr_un.sun_path (104 bytes) — keep it short.
    check(RemoteHost.newID().count == 8, "generated ids are 8 hex characters")
    check(host.localSocketURL.path.utf8.count < 104, "a forwarded socket path fits in sun_path")

    equal(RemoteHost.clampPort(0), 1, "port clamps up")
    equal(RemoteHost.clampPort(99999), 65535, "port clamps down")

    check(host.deleteConfirmationMatches(" PROD "), "delete confirmation is trimmed + case-insensitive")
    check(!host.deleteConfirmationMatches("prod2"), "a near-miss does not confirm a delete")
}

section("RemoteHost.validate")
do {
    check(RemoteHost.validate(name: "  ") != nil, "blank name rejected")
    check(RemoteHost.validate(name: "prod") == nil, "ordinary name accepted")
    check(RemoteHost.validate(user: "de ploy") != nil, "a space in the username is rejected")
    check(RemoteHost.validate(user: "root@x") != nil, "an @ in the username is rejected")
    check(RemoteHost.validate(user: "deploy") == nil, "ordinary username accepted")
    // A hostname is interpolated into an ssh argument and an AppleScript command; anything
    // that could change their meaning must never reach either.
    check(RemoteHost.validate(hostname: "a b") != nil, "a space in the hostname is rejected")
    check(RemoteHost.validate(hostname: "u@h") != nil, "an @ in the hostname is rejected")
    // A pasted "host:port" is the common mistake, and it must be named — swallowed into
    // the ssh destination it fails with a baffling resolver error instead.
    let portInHost = RemoteHost.validate(hostname: "h:22")
    check(portInHost != nil, "a pasted host:port is rejected")
    check(portInHost?.contains("Port field") == true, "…naming the actual mistake")
    // But a colon is legitimate in an IPv6 literal, which ssh accepts as user@2001:db8::1.
    check(RemoteHost.validate(hostname: "2001:db8::1") == nil, "an IPv6 literal is accepted")
    check(RemoteHost.validate(hostname: "::1") == nil, "IPv6 loopback is accepted")
    check(RemoteHost.isIPv6Literal("2001:db8::1"), "IPv6 detection is the resolver, not a guess")
    check(!RemoteHost.isIPv6Literal("h:22"), "…so host:port is not mistaken for IPv6")
    check(!RemoteHost.isIPv6Literal("192.168.5.4"), "…nor is IPv4")
    // Unbracketed, `http://fe80::1:8080/` is unparseable: the address's colons collide
    // with the URL port separator.
    equal(RemoteHost.urlHost("2001:db8::1"), "[2001:db8::1]", "IPv6 is bracketed for URLs")
    equal(RemoteHost.urlHost("192.168.5.4"), "192.168.5.4", "IPv4 is left alone")
    equal(RemoteHost(name: "v6", user: "root", hostname: "2001:db8::1", port: 2222).subtitle,
          "root@[2001:db8::1]:2222", "an IPv6 subtitle stays readable next to a port")
    check(RemoteHost.validate(hostname: "web1.example.com") == nil, "a plain hostname is accepted")
    check(RemoteHost.validate(hostname: "10.0.0.4") == nil, "an IP address is accepted")
    check(RemoteHost.validate(socketPath: "run/docker.sock") != nil, "a relative socket path is rejected")
    check(RemoteHost.validate(socketPath: "/var/run/docker.sock") == nil, "an absolute socket path is accepted")
    // The socket path is concatenated into ssh's colon-delimited `-L <local>:<remote>`
    // spec, so a colon would silently change what ssh parses.
    check(RemoteHost.validate(socketPath: "/var/run/docker.sock:2375") != nil,
          "a colon in the socket path is rejected")
}

section("RemoteHost hostile input")
do {
    // A pasted multi-line value survived `normalized` (which trims only the ends) and then
    // silently broke every Terminal hand-off: an AppleScript string literal cannot span
    // lines, so osascript failed to compile and the button just did nothing.
    check(RemoteHost.validate(hostname: "web1\nevil") != nil, "an embedded newline is rejected")
    check(RemoteHost.validate(hostname: "web1\tevil") != nil, "a tab is rejected")
    check(RemoteHost.validate(user: "de\nploy") != nil, "…in the username too")
    check(RemoteHost.hasBlankOrControl("a\u{7}b"), "control characters are caught")
    check(!RemoteHost.hasBlankOrControl("web1.example.com"), "an ordinary hostname is clean")

    // A leading dash makes ssh read the value as an OPTION rather than a destination, and
    // `-oProxyCommand=…` is executed through /bin/sh.
    check(RemoteHost.validate(hostname: "-oProxyCommand=id") != nil, "an option-shaped host is rejected")
    check(RemoteHost.validate(user: "-oProxyCommand=id") != nil, "…and an option-shaped user")
    check(RemoteHost.validate(socketPath: "/var/run/docker sock") != nil,
          "whitespace in the socket path is rejected")

    // A hand-edited hosts.json never passes field validation, so the spawn path re-checks
    // the values that change what ssh does.
    let sneaky = RemoteHost(id: "aabbccdd", name: "x", user: "-oProxyCommand=id", hostname: "h")
    check(SSHTunnel.spawnComplaint(for: sneaky) != nil, "spawn refuses an option-shaped user")
    let newline = RemoteHost(id: "aabbccde", name: "x", user: "u", hostname: "h\nevil")
    check(SSHTunnel.spawnComplaint(for: newline) != nil, "spawn refuses an embedded newline")
    let fine = RemoteHost(id: "aabbccdf", name: "x", user: "mikael", hostname: "192.168.5.4")
    check(SSHTunnel.spawnComplaint(for: fine) == nil, "an ordinary host spawns")

    // `-L` is a LOCAL forward, so ExitOnForwardFailure only covers our own listener. A
    // server that refuses the channel leaves ssh alive forever — detected from stderr.
    check(SSHTunnel.isForwardRefusal("channel 0: open failed: administratively prohibited"),
          "a refused forward is recognised")
    check(SSHTunnel.isForwardRefusal("channel 2: open failed: connect failed: No such file"),
          "…including a missing remote socket")
    check(!SSHTunnel.isForwardRefusal("Permission denied (publickey)."),
          "an auth failure is not mistaken for one")
}

section("SSHTunnel.arguments")
do {
    let host = RemoteHost(id: "abcd1234", name: "prod", user: "deploy", hostname: "web1.example.com")
    let args = SSHTunnel.arguments(for: host)

    check(args.contains("-N"), "no remote command — the connection only carries the forward")
    // BatchMode is load-bearing: Velox has no way to render an ssh password prompt, so
    // without it a host needing one hangs invisibly instead of failing with a message.
    check(args.contains("BatchMode=yes"), "ssh never prompts")
    check(args.contains("ExitOnForwardFailure=yes"), "a failed forward exits instead of looking connected")
    check(args.contains("ServerAliveInterval=15"), "a dropped link is noticed")
    equal(args.last ?? "", "deploy@web1.example.com", "the destination is the final argument")

    guard let l = args.firstIndex(of: "-L") else { check(false, "-L present"); exit(1) }
    equal(args[l + 1], "\(host.localSocketURL.path):/var/run/docker.sock",
          "forwards the local socket to the remote docker socket")
    check(!args.contains("-p"), "the default ssh port is not passed explicitly")
    check(!args.contains("-i"), "no identity file unless one was configured")

    let custom = RemoteHost(id: "ef01", name: "nas", user: "root", hostname: "nas.lan",
                            port: 2222, socketPath: "/run/docker.sock",
                            identityFile: "~/.ssh/nas_ed25519")
    let customArgs = SSHTunnel.arguments(for: custom)
    guard let p = customArgs.firstIndex(of: "-p"), let i = customArgs.firstIndex(of: "-i"),
          let cl = customArgs.firstIndex(of: "-L") else { check(false, "-p/-i/-L present"); exit(1) }
    equal(customArgs[p + 1], "2222", "a non-default port is passed")
    check(!customArgs[i + 1].hasPrefix("~"), "the identity path is tilde-expanded for ssh")
    // Ordering matters: options must precede the destination, which ssh requires last.
    check(customArgs.firstIndex(of: "-p")! < customArgs.count - 1, "-p precedes the destination")
    equal(customArgs.last ?? "", "root@nas.lan", "the destination is still last with a custom port")
    check(customArgs[cl + 1].hasSuffix(":/run/docker.sock"), "a non-default remote socket is honoured")
}

section("SSHTunnel.socketPathComplaint")
do {
    // Measured against OpenSSH 10.3 on 2026-09-01: a `-L` unix-socket path of 103 bytes
    // forwards fine, 104 dies instantly with "Bad local forwarding specification" — the
    // `sockaddr_un.sun_path` bound. Without this guard the redial loop repeats that
    // cryptic failure forever; with it the tunnel fails once, clearly, and stops.
    let fm = FileManager.default
    let sandbox = fm.temporaryDirectory.appendingPathComponent("velox-sunpath-\(getpid())")
    setenv("VELOX_HOME", sandbox.path, 1)
    defer { unsetenv("VELOX_HOME") }

    let ok = RemoteHost(id: "aabbccdd", name: "n", user: "u", hostname: "h")
    check(SSHTunnel.socketPathComplaint(for: ok) == nil || ok.localSocketURL.path.utf8.count >= 104,
          "a normal ~/.velox/hosts path is accepted")

    // Force the boundary exactly. `<VELOX_HOME>/hosts/aabbccdd.sock` adds a fixed 20
    // bytes, so the home directory carries the rest. Computed from a constant rather than
    // by measuring the current path, which would drift as each call rewrites VELOX_HOME.
    func hostWithPathLength(_ target: Int) -> RemoteHost? {
        let suffix = "/hosts/aabbccdd.sock".utf8.count      // 20
        let homeLength = target - suffix
        guard homeLength > 5 else { return nil }
        setenv("VELOX_HOME", "/tmp/" + String(repeating: "a", count: homeLength - 5), 1)
        return RemoteHost(id: "aabbccdd", name: "n", user: "u", hostname: "h")
    }
    if let h103 = hostWithPathLength(103) {
        equal(h103.localSocketURL.path.utf8.count, 103, "boundary host path is 103 bytes")
        check(SSHTunnel.socketPathComplaint(for: h103) == nil, "103 bytes is accepted (ssh forwards it)")
    }
    if let h104 = hostWithPathLength(104) {
        equal(h104.localSocketURL.path.utf8.count, 104, "boundary host path is 104 bytes")
        let complaint = SSHTunnel.socketPathComplaint(for: h104)
        check(complaint != nil, "104 bytes is refused before ssh is ever spawned")
        check(complaint?.contains("VELOX_HOME") == true, "…and the message says how to fix it")
    }
}

section("SSHTunnel terminal commands")
do {
    let shell = SSHTunnel.terminalShellCommand(containerID: "abc123", user: "deploy",
                                               hostname: "web1", port: 22)
    equal(shell,
          "ssh -t 'deploy@web1' 'docker exec -it '\\''abc123'\\'' sh -c "
          + "'\\''command -v bash >/dev/null && exec bash || exec sh'\\'''",
          "both quoting levels are present")

    // Level 1 — the remote command must reach the server as ONE word. ssh joins its
    // remote-command arguments with spaces and lets the far shell re-parse them, so
    // unquoted, `exec bash` runs on the SERVER and the user gets a host shell that looks
    // like a container shell. (Measured against a real host before this was fixed.)
    check(shell.contains("exec bash"), "the bash/sh fallback survives quoting")
    guard let firstQuote = shell.firstIndex(of: "'") else { check(false, "quoted"); exit(1) }
    check(!shell[..<firstQuote].contains("exec"), "nothing executable precedes the quoting")

    // Level 2 — values that reach a shell must not be able to leave their quotes. A
    // container id comes from the DAEMON (a machine the user may not control) and a
    // hostname survives a hand-edited hosts.json, which never passes field validation.
    let hostileID = SSHTunnel.terminalShellCommand(containerID: "a\";id;\"b", user: "u",
                                                   hostname: "h", port: 22)
    check(hostileID.contains("'a\";id;\"b'"), "the id stays inside one quoted argument")
    // A double quote is inert inside single quotes; the character that could actually
    // close the argument is a single quote, so that is what must be escaped.
    let quoteInID = SSHTunnel.terminalShellCommand(containerID: "a'; id; '", user: "u",
                                                   hostname: "h", port: 22)
    check(quoteInID.contains("'\\''"),
          "a single quote in a container id is escaped, not left to close the argument")
    check(!quoteInID.contains("; id; ") || quoteInID.contains("'\\''; id; "),
          "…so an injected command cannot reach the shell unquoted")

    let hostileHost = SSHTunnel.terminalLoginCommand(user: "u", hostname: "h;curl x|sh", port: 22)
    equal(hostileHost, "ssh 'u@h;curl x|sh'", "a hostile hostname stays one quoted argument")

    // The classic POSIX escape: close, escaped quote, reopen.
    equal(SSHTunnel.shellQuoted("it's"), "'it'\\''s'", "embedded single quotes are escaped")
    equal(SSHTunnel.shellQuoted("plain"), "'plain'", "ordinary values are simply quoted")

    let custom = SSHTunnel.terminalShellCommand(containerID: "abc123", user: "root",
                                                hostname: "nas.lan", port: 2222)
    check(custom.hasPrefix("ssh -t -p 2222 'root@nas.lan' "), "a non-default port is passed")

    equal(SSHTunnel.terminalLoginCommand(user: "deploy", hostname: "web1", port: 22),
          "ssh 'deploy@web1'", "a plain login omits -p at the default port")
    equal(SSHTunnel.terminalLoginCommand(user: "root", hostname: "nas.lan", port: 2222),
          "ssh -p 2222 'root@nas.lan'", "…and passes a custom one")
}

section("SSHTunnel supervision is globally serialised")
do {
    // Two tunnels for the same host share one forwarded socket path, so their start/stop
    // work MUST be ordered against each other. Per-instance queues let `disconnect()`
    // immediately followed by `select()` interleave, and the old tunnel's cleanup could
    // unlink the new tunnel's live socket — leaving an ssh that never exits and a pane
    // stuck on "Connecting…" with no redial. Same host id => same socket path is the
    // property that makes the shared queue necessary.
    let a = RemoteHost(id: "same0001", name: "a", user: "u", hostname: "h")
    let b = RemoteHost(id: "same0001", name: "b", user: "u", hostname: "h")
    equal(a.localSocketURL.path, b.localSocketURL.path,
          "two hosts with one id resolve to the same socket path")
    // Draining must be safe to call when nothing is running.
    SSHTunnel.drainPendingWork()
    check(true, "drainPendingWork() is safe with no tunnels running")
}

section("SSHTunnel.explain")
do {
    // These three are the failures that actually happen, and none is guessable from a
    // spinner — each is fixed on the server or in ~/.ssh, not in Velox.
    let key = SSHTunnel.explain(diagnostics: ["Host key verification failed."], status: 255,
                                destination: "deploy@web1")
    check(key.contains("ssh deploy@web1"), "an unverified host key tells you the exact command to run")

    let auth = SSHTunnel.explain(diagnostics: ["deploy@web1: Permission denied (publickey)."],
                                 status: 255, destination: "deploy@web1")
    check(auth.lowercased().contains("password"), "an auth failure says Velox never prompts for a password")

    let forward = SSHTunnel.explain(diagnostics: ["channel 0: open failed: administratively prohibited"],
                                    status: 255, destination: "deploy@web1")
    check(forward.contains("docker"), "a refused forward points at docker-group membership")

    // A tunnel killed from outside (pkill, sleep/wake teardown, an agent restart) exits
    // via a signal with no diagnostic, which Foundation reports as status 0 — so without
    // the `killed` branch the user is told "ssh exited with status 0", which is nonsense.
    let signalled = SSHTunnel.explain(diagnostics: [], status: 0,
                                      destination: "deploy@web1", killed: true)
    check(!signalled.contains("status 0"), "a signalled tunnel does not report \"status 0\"")
    check(signalled.lowercased().contains("closed"), "…it says the connection was closed")

    let unknown = SSHTunnel.explain(diagnostics: ["something unusual"], status: 3,
                                    destination: "deploy@web1")
    equal(unknown, "something unusual", "an unrecognised diagnostic passes through verbatim")
    equal(SSHTunnel.explain(diagnostics: [], status: 7, destination: "x"),
          "ssh exited with status 7.", "no diagnostics falls back to the exit status")
}

section("UnixSocketConnector")
do {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent("velox-sock-\(getpid())")
    try? fm.createDirectory(at: base, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: base) }

    // Nothing listening — the common case while a tunnel is still coming up. It must fail
    // fast rather than hang, because DockerResourceStore retries on a 1s loop.
    let missing = base.appendingPathComponent("absent.sock")
    var failed = false
    if case .failure = UnixSocketConnector.connectSync(to: missing.path) { failed = true }
    check(failed, "connecting to a socket nobody is serving fails")

    // sun_path is 104 bytes; a path that cannot be represented must say so, not silently
    // connect to a truncated one.
    let tooLong = "/tmp/" + String(repeating: "x", count: 200) + ".sock"
    failed = false
    if case .failure = UnixSocketConnector.connectSync(to: tooLong) { failed = true }
    check(failed, "an over-long socket path is rejected rather than truncated")

    // A real listener: the fd it returns must be an ordinary socket that HTTPCodec can
    // drive, which is the entire premise of reaching a remote daemon this way.
    let live = base.appendingPathComponent("live.sock")
    let listener = socket(AF_UNIX, SOCK_STREAM, 0)
    check(listener >= 0, "test listener socket created")
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(live.path.utf8)
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in
        raw.copyBytes(from: pathBytes)
        raw[pathBytes.count] = 0
    }
    let size = socklen_t(MemoryLayout<sockaddr_un>.size)
    let bound = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(listener, $0, size) }
    }
    equal(bound, 0, "test listener bound")
    equal(listen(listener, 4), 0, "test listener listening")

    // Serve one canned HTTP response, so the exchange goes through the real codec.
    let server = Thread {
        let client = accept(listener, nil, nil)
        guard client >= 0 else { return }
        // Read the request FIRST. Replying and closing immediately can win the race against
        // the client's write, which then lands on a closed peer — an EPIPE the test has no
        // reason to exercise.
        var scratch = [UInt8](repeating: 0, count: 4096)
        _ = scratch.withUnsafeMutableBytes { read(client, $0.baseAddress, $0.count) }
        let body = "[{\"Id\":\"abc\"}]"
        let response = "HTTP/1.1 200 OK\r\nContent-Length: \(body.utf8.count)\r\n\r\n" + body
        _ = Array(response.utf8).withUnsafeBytes { write(client, $0.baseAddress, $0.count) }
        close(client)
    }
    server.start()

    switch UnixSocketConnector.connectSync(to: live.path) {
    case .failure(let error):
        check(false, "connecting to a live socket succeeds (\(error))")
    case .success(let fd):
        check(fd >= 0, "connecting to a live socket yields an fd")
        let request = HTTPCodec.request(method: "GET", path: "/v1.47/containers/json")
        _ = request.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        let (status, payload) = (try? HTTPCodec.readResponse(fd: fd)) ?? (0, Data())
        equal(status, 200, "HTTPCodec drives a unix-socket fd unchanged")
        equal(String(decoding: payload, as: UTF8.self), "[{\"Id\":\"abc\"}]",
              "…and reads the body back intact")
        close(fd)
    }
    close(listener)
}

section("RemoteHostStore (sandboxed VELOX_HOME)")
do {
    let fm = FileManager.default
    let sandbox = fm.temporaryDirectory.appendingPathComponent("velox-hosts-\(getpid())")
    try? fm.createDirectory(at: sandbox, withIntermediateDirectories: true)
    setenv("VELOX_HOME", sandbox.path, 1)
    defer { unsetenv("VELOX_HOME"); try? fm.removeItem(at: sandbox) }

    // No file yet. Unlike workspaces (where there is always at least one), having no
    // remote host is the normal state and must not read as a fault.
    let empty = (try? RemoteHostStore.load()) ?? RemoteHostManifest(hosts: [
        RemoteHost(name: "sentinel", user: "u", hostname: "h")])
    equal(empty.hosts.count, 0, "a missing hosts.json loads as an empty list")

    let host = RemoteHost(id: "aa11", name: "prod", user: "deploy", hostname: "web1")
    let after = try? RemoteHostStore.create(host)
    equal(after?.hosts.count ?? -1, 1, "create adds a host")
    equal(after?.revision ?? -1, 1, "…and bumps the revision")

    let reloaded = try? RemoteHostStore.load()
    equal(reloaded?.hosts.first?.name ?? "", "prod", "the manifest round-trips through disk")
    equal(reloaded?.hosts.first?.sshDestination ?? "", "deploy@web1", "…with its connection details")

    // Names are how a user tells two servers apart in the sidebar; duplicates must not be
    // silently accepted.
    var threw = false
    do { _ = try RemoteHostStore.create(RemoteHost(id: "bb22", name: "PROD", user: "u", hostname: "h2")) }
    catch { threw = true }
    check(threw, "a duplicate name (case-insensitively) is refused")

    _ = try? RemoteHostStore.rename(id: "aa11", to: "production")
    equal((try? RemoteHostStore.load())?.hosts.first?.name ?? "", "production", "rename persists")

    threw = false
    do { _ = try RemoteHostStore.rename(id: "nope", to: "x") } catch { threw = true }
    check(threw, "renaming a host that is gone fails loudly")

    _ = try? RemoteHostStore.delete(id: "aa11")
    equal((try? RemoteHostStore.load())?.hosts.count ?? -1, 0, "delete removes the host")

    // A hand-edited (or downgrade-written) entry with a bad field must still be
    // removable. Enforcing the per-field rules on every write would make the bad entry
    // permanent: every mutation, including its own delete, would fail.
    let wedged = RemoteHost(id: "cc33", name: "legacy", user: "u", hostname: "bad host:name")
    try? RemoteHostStore.writeDurably(RemoteHostManifest(hosts: [wedged]))
    equal((try? RemoteHostStore.load())?.hosts.count ?? -1, 1, "an entry with a bad field still loads")
    _ = try? RemoteHostStore.create(RemoteHost(id: "dd44", name: "fresh", user: "u", hostname: "h"))
    equal((try? RemoteHostStore.load())?.hosts.count ?? -1, 2, "…and does not block adding another host")
    _ = try? RemoteHostStore.delete(id: "cc33")
    equal((try? RemoteHostStore.load())?.hosts.count ?? -1, 1, "…and can itself be deleted")
    _ = try? RemoteHostStore.delete(id: "dd44")

    // But a host the user just described IS field-validated, so bad input never gets in.
    threw = false
    do { _ = try RemoteHostStore.create(RemoteHost(id: "ee55", name: "x", user: "u", hostname: "a b")) }
    catch { threw = true }
    check(threw, "a newly added host with a bad hostname is refused")

    // A corrupt manifest must throw, not present an empty list: silently showing "no
    // hosts" looks exactly like "you never configured any" while the real list sits
    // unreadable on disk.
    try? Data("{ not json".utf8).write(to: Paths.remoteHostManifest)
    threw = false
    do { _ = try RemoteHostStore.load() } catch { threw = true }
    check(threw, "an unreadable hosts.json throws rather than reading as empty")

    // …and because `mutate` starts with `load()`, a corrupt file fails EVERY mutation,
    // including the delete that would remove the offending entry. Without a way out the
    // host list is wedged with no GUI recourse.
    threw = false
    do { _ = try RemoteHostStore.delete(id: "anything") } catch { threw = true }
    check(threw, "a corrupt manifest wedges even delete — hence the quarantine")

    let quarantined = try? RemoteHostStore.quarantineCorruptManifest()
    check(quarantined != nil, "quarantine moves the unreadable file aside")
    check(quarantined.map { FileManager.default.fileExists(atPath: $0.path) } == true,
          "…preserving it, so a hand-repair is still possible")
    check(quarantined?.lastPathComponent.contains("corrupt-") == true,
          "…under a name that says what it is")
    check(!FileManager.default.fileExists(atPath: Paths.remoteHostManifest.path),
          "…and leaves no manifest behind")
    equal((try? RemoteHostStore.load())?.hosts.count ?? -1, 0, "the list loads clean afterwards")
    _ = try? RemoteHostStore.create(RemoteHost(id: "ff66", name: "after", user: "u", hostname: "h"))
    equal((try? RemoteHostStore.load())?.hosts.count ?? -1, 1, "…and is writable again")
}

section("Storage ext4 probes")
do {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent("velox-sb-\(getpid())")
    try? fm.createDirectory(at: base, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: base) }

    // A blank workspace disk: no ext4 yet, and — critically — not mistaken for a legacy
    // ASIF image, whose detection DELETES the file.
    let blank = base.appendingPathComponent("blank.img")
    try? Storage.createWorkspaceDisk(at: blank, sizeGiB: 1)
    check(fm.fileExists(atPath: blank.path), "createWorkspaceDisk makes the file")
    equal(logicalBytes(blank), 1 << 30, "…at the requested logical size")
    check(allocBytes(blank) < (1 << 20), "…and sparse (allocates ~nothing)")
    check(!Storage.hasExt4Superblock(at: blank), "a blank disk has no ext4 superblock")
    check(Storage.dataDiskIsClean(at: blank), "a never-formatted disk counts as clean")

    // Synthesize a superblock: magic 0xEF53 at 1080, s_state at 1082.
    func writeSuperblock(_ url: URL, state: UInt16) {
        let fd = open(url.path, O_WRONLY)
        guard fd >= 0 else { return }
        let bytes: [UInt8] = [0x53, 0xEF, UInt8(state & 0xFF), UInt8(state >> 8)]
        bytes.withUnsafeBytes { _ = pwrite(fd, $0.baseAddress, 4, 1080) }
        close(fd)
    }
    let clean = base.appendingPathComponent("clean.img")
    try? Storage.createWorkspaceDisk(at: clean, sizeGiB: 1)
    writeSuperblock(clean, state: 0x0001)                   // VALID_FS
    check(Storage.hasExt4Superblock(at: clean), "ext4 magic is detected")
    check(Storage.dataDiskIsClean(at: clean), "VALID_FS set, ERROR_FS clear ⇒ clean")

    // VALID_FS clear is NOT a dirtiness signal for a journaled ext4: the kernel only
    // clears it on mount when there is no journal. Measured on a real data disk, s_state
    // read VALID_FS=1 identically while mounted, after SIGKILL, and after a clean stop —
    // so this predicate must not claim to detect that.
    let mounted = base.appendingPathComponent("mounted.img")
    try? Storage.createWorkspaceDisk(at: mounted, sizeGiB: 1)
    writeSuperblock(mounted, state: 0x0000)
    check(Storage.dataDiskIsClean(at: mounted),
          "VALID_FS clear is NOT treated as unclean (journaled ext4 leaves it set)")

    let errored = base.appendingPathComponent("errored.img")
    try? Storage.createWorkspaceDisk(at: errored, sizeGiB: 1)
    writeSuperblock(errored, state: 0x0003)                 // VALID_FS | ERROR_FS
    check(!Storage.dataDiskIsClean(at: errored),
          "ERROR_FS set ⇒ refuse to duplicate (the one thing s_state really does tell us)")
}

section("Storage.cloneDataDisk")
do {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent("velox-clone-\(getpid())")
    try? fm.createDirectory(at: base, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: base) }

    let src = base.appendingPathComponent("src.img")
    mkSparse(at: src, logical: 256 << 20, dataAt: [0, 64 << 20, 200 << 20])
    let srcAlloc = allocBytes(src)
    let dst = base.appendingPathComponent("dst.img")
    do {
        try Storage.cloneDataDisk(from: src, to: dst)
        equal(logicalBytes(dst), 256 << 20, "clone preserves the logical size")
        check(allocBytes(dst) <= srcAlloc + (4 << 20), "clone preserves sparseness")
        check(fm.fileExists(atPath: src.path), "clone leaves the source in place")

        // Copy-on-write independence: writing through one must not disturb the other.
        let fd = open(dst.path, O_WRONLY)
        if fd >= 0 {
            var byte: UInt8 = 0x5A
            _ = pwrite(fd, &byte, 1, 0)
            close(fd)
        }
        let srcFD = open(src.path, O_RDONLY)
        var first: UInt8 = 0
        if srcFD >= 0 { _ = pread(srcFD, &first, 1, 0); close(srcFD) }
        equal(first, 0xAB, "writing the clone leaves the SOURCE unchanged (COW, not a link)")

        // Two names on one inode would make deleting either destroy both.
        var a = stat(), b = stat()
        stat(src.path, &a); stat(dst.path, &b)
        check(a.st_ino != b.st_ino, "clone is a distinct inode (NOT the move's hard link)")
    } catch { check(false, "clone threw: \(error)") }

    var refused = false
    do { try Storage.cloneDataDisk(from: src, to: dst) } catch { refused = true }
    check(refused, "refuses to clone onto an existing disk")
}

section("Storage.deleteWorkspaceDisk")
do {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent("velox-del-\(getpid())")
    // A user-chosen folder holding the disk AND the user's own files — the ~/Documents case.
    let userDir = base.appendingPathComponent("Documents")
    try? fm.createDirectory(at: userDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: base) }
    let precious = userDir.appendingPathComponent("taxes.pdf")
    fm.createFile(atPath: precious.path, contents: Data("keep me".utf8))
    let disk = userDir.appendingPathComponent("data.img")
    try? Storage.createWorkspaceDisk(at: disk, sizeGiB: 1)

    try? Storage.deleteWorkspaceDisk(at: disk, mayRemoveDirectory: false)
    check(!fm.fileExists(atPath: disk.path), "the disk is removed")
    check(fm.fileExists(atPath: precious.path),
          "the user's OWN files beside it survive (delete is never rm -rf on a chosen folder)")
    check(fm.fileExists(atPath: userDir.path), "…and so does their folder")

    // Even asked to, it refuses on a folder that isn't a Velox-owned workspace slot.
    let disk2 = userDir.appendingPathComponent("data.img")
    try? Storage.createWorkspaceDisk(at: disk2, sizeGiB: 1)
    try? Storage.deleteWorkspaceDisk(at: disk2, mayRemoveDirectory: true)
    check(fm.fileExists(atPath: precious.path),
          "mayRemoveDirectory still won't touch a folder outside ~/.velox/workspaces")
}

section("WorkspaceStore (sandboxed VELOX_HOME)")
do {
    // `Paths.root` reads VELOX_HOME on every access, so the whole store can be exercised
    // against a throwaway tree. NSHomeDirectory() ignores $HOME on macOS, so this env
    // override is the only way to test these paths without writing to the real ~/.velox.
    let fm = FileManager.default
    let sandbox = fm.temporaryDirectory.appendingPathComponent("velox-ws-\(getpid())")
    try? fm.createDirectory(at: sandbox, withIntermediateDirectories: true)
    setenv("VELOX_HOME", sandbox.path, 1)
    defer { unsetenv("VELOX_HOME"); try? fm.removeItem(at: sandbox) }
    equal(Paths.root.path, sandbox.path, "VELOX_HOME redirects Paths.root")

    func resetSandbox() {
        try? fm.removeItem(at: sandbox)
        try? fm.createDirectory(at: sandbox, withIntermediateDirectories: true)
    }

    // --- Migration: an existing install's data.img is adopted, never moved. ---
    resetSandbox()
    let legacy = Paths.dataDisk
    mkSparse(at: legacy, logical: 8 << 20, dataAt: [0])
    var legacyStat = stat(); stat(legacy.path, &legacyStat)
    let legacyInode = legacyStat.st_ino
    try? Data("{\"diskGiB\": 96}".utf8).write(to: Paths.config)

    if let m = try? WorkspaceStore.load() {
        equal(m.workspaces.count, 1, "migration produces exactly one workspace")
        equal(m.active.id, Workspace.defaultID, "…which is the Default one")
        equal(m.active.diskGiB, 96, "…carrying the existing diskGiB")
        equal(m.active.dataDiskURL.path, legacy.path, "…pointing at the existing data.img")
        check(m.active.firstBootedAt != nil,
              "an adopted disk counts as already-booted (a later disappearance is a fault)")
        var after = stat(); stat(legacy.path, &after)
        equal(after.st_ino, legacyInode, "migration does NOT move or recreate data.img")
        check(fm.fileExists(atPath: Paths.workspaceManifest.path), "the manifest is written")
    } else { check(false, "migration failed") }

    // --- Migration honours a relocated dataDirectory. ---
    resetSandbox()
    let ext = sandbox.appendingPathComponent("FakeVolume")
    try? fm.createDirectory(at: ext, withIntermediateDirectories: true)
    try? Data("{\"dataDirectory\":\"\(ext.path)\",\"diskGiB\":32}".utf8).write(to: Paths.config)
    if let m = try? WorkspaceStore.load() {
        equal(m.active.dataDiskURL.path, ext.appendingPathComponent("data.img").path,
              "a relocated dataDirectory carries straight over")
    } else { check(false, "relocated migration failed") }

    // --- M1: a corrupt config.json must NOT be migrated into a wrong pointer. ---
    resetSandbox()
    try? Data("{ this is not json".utf8).write(to: Paths.config)
    var refused = false
    do { _ = try WorkspaceStore.load() } catch { refused = true }
    check(refused, "migration REFUSES on an unreadable config.json (never guesses ~/.velox)")
    check(!fm.fileExists(atPath: Paths.workspaceManifest.path),
          "…and writes no manifest, so the real location is still recoverable")

    // --- A corrupt manifest fails loudly instead of synthesizing a fresh Default. ---
    resetSandbox()
    try? Data("{}".utf8).write(to: Paths.config)
    try? Data("{ broken".utf8).write(to: Paths.workspaceManifest)
    refused = false
    do { _ = try WorkspaceStore.load() } catch { refused = true }
    check(refused, "a corrupt manifest throws (it never hides real workspaces behind a new Default)")

    // --- Create / rename / activate / delete. ---
    resetSandbox()
    try? Data("{}".utf8).write(to: Paths.config)
    _ = try? WorkspaceStore.load()
    let made = try! WorkspaceStore.create(name: "Staging", diskGiB: 8)
    check(made.diskExists, "create makes the workspace's blank disk")
    check(!Storage.hasExt4Superblock(at: made.dataDiskURL),
          "…blank, for vinit to format on first boot")
    equal((try? WorkspaceStore.load())?.workspaces.count ?? 0, 2, "the list now has two")

    var dup = false
    do { _ = try WorkspaceStore.create(name: "staging", diskGiB: 8) } catch { dup = true }
    check(dup, "a duplicate name (case-insensitively) is rejected")

    try? WorkspaceStore.rename(id: made.id, to: "Prod")
    equal((try? WorkspaceStore.load())?.workspace(id: made.id)?.name ?? "", "Prod", "rename works")
    check((try? WorkspaceStore.load())?.workspace(named: "prod") != nil,
          "name lookup is case-insensitive")

    // Deleting the ACTIVE workspace is refused — no implicit switch hidden in a delete.
    var blocked = false
    do { try WorkspaceStore.delete(id: Workspace.defaultID) } catch { blocked = true }
    check(blocked, "the active workspace can't be deleted")

    try? WorkspaceStore.activate(id: made.id)
    equal((try? WorkspaceStore.load())?.activeID ?? "", made.id, "activate repoints the manifest")

    blocked = false
    do { try WorkspaceStore.delete(id: made.id) } catch { blocked = true }
    check(blocked, "…and it's still refused after it BECOMES active")

    try? WorkspaceStore.activate(id: Workspace.defaultID)
    let deletedDisk = made.dataDiskURL
    try? WorkspaceStore.delete(id: made.id)
    equal((try? WorkspaceStore.load())?.workspaces.count ?? 0, 1, "delete removes the entry")
    check(!fm.fileExists(atPath: deletedDisk.path), "…and its disk")
    check(!fm.fileExists(atPath: deletedDisk.deletingLastPathComponent().path),
          "…and its now-empty owned slot folder")

    // The last workspace can never be removed.
    blocked = false
    do { try WorkspaceStore.delete(id: Workspace.defaultID) } catch { blocked = true }
    check(blocked, "the last workspace can't be deleted")

    // --- revision bumps on every write (stale-writer detection). ---
    let before = (try? WorkspaceStore.load())?.revision ?? -1
    try? WorkspaceStore.activate(id: Workspace.defaultID)
    let bumped = (try? WorkspaceStore.load())?.revision ?? -1
    check(bumped > before, "every mutation bumps revision (\(before) → \(bumped))")

    // --- mutate() re-reads from disk, so a stale in-memory copy can't clobber. ---
    let stale = try? WorkspaceStore.load()
    _ = try? WorkspaceStore.create(name: "FromElsewhere", diskGiB: 8)   // "another process"
    try? WorkspaceStore.rename(id: Workspace.defaultID, to: "Renamed")  // stale caller writes
    let merged = try? WorkspaceStore.load()
    check(merged?.workspace(named: "FromElsewhere") != nil,
          "a concurrent workspace SURVIVES a later write (read-modify-write under flock)")
    equal(merged?.workspace(id: Workspace.defaultID)?.name ?? "", "Renamed",
          "…and the later write still lands")
    check(stale != nil, "sanity: the stale snapshot existed")

    // --- Clone through the store: refuses an unclean source. ---
    let src = merged?.workspace(id: Workspace.defaultID)
    if let src {
        mkSparse(at: src.dataDiskURL, logical: 8 << 20, dataAt: [0])
        let fd = open(src.dataDiskURL.path, O_WRONLY)
        if fd >= 0 {
            let sb: [UInt8] = [0x53, 0xEF, 0x03, 0x00]   // ext4 magic, VALID_FS | ERROR_FS
            sb.withUnsafeBytes { _ = pwrite(fd, $0.baseAddress, 4, 1080) }
            close(fd)
        }
        var refusedClone = false
        do { _ = try WorkspaceStore.clone(id: src.id, newName: "Copy") }
        catch { refusedClone = true }
        check(refusedClone, "cloning a disk with recorded filesystem errors is refused")
    }
}

// MARK: Dispatch-source handler isolation

section("DispatchSource handlers from a @MainActor context")
@MainActor
final class CancelHandlerProbe {
    private var source: DispatchSourceRead?
    private(set) var cancelled = false

    /// Mirrors `EngineLogStore.attach` exactly. A cancel handler ALWAYS runs on the
    /// source's own queue, but written inline inside a `@MainActor` method it inherits
    /// `@MainActor` — which `@convention(block)` accepts silently and the runtime then traps
    /// on (`swift_task_isCurrentExecutor` → `dispatch_assert_queue`) when it fires. That is a
    /// hard SIGTRAP on every engine stop the process outlives, so if this regresses the
    /// self-test dies here rather than reporting a failure. That is the intended signal.
    func attach(_ fd0: Int32) {
        let fd = dup(fd0)
        let src = DispatchSource.makeReadSource(
            fileDescriptor: fd, queue: DispatchQueue(label: "velox.selftest.isolation"))
        let handler: @Sendable () -> Void = {
            var b = [UInt8](repeating: 0, count: 8); _ = read(fd, &b, 8)
        }
        src.setEventHandler(handler: handler)
        let onCancel: @Sendable () -> Void = { close(fd) }
        src.setCancelHandler(handler: onCancel)
        src.resume()
        source = src
    }

    func detach() { source?.cancel(); source = nil; cancelled = true }
}

do {
    let pipe = Pipe()
    let probe = CancelHandlerProbe()
    probe.attach(pipe.fileHandleForReading.fileDescriptor)
    usleep(150_000)
    probe.detach()          // fires the cancel handler on the source's queue
    usleep(300_000)         // give it time to run (and trap, if it ever regresses)
    check(probe.cancelled, "a @MainActor-formed cancel handler fires off-main without trapping")
}

section("Workspace.deleteConfirmationMatches")
do {
    let now = Date()
    let w = Workspace(id: "x", name: "Staging", diskGiB: 8, created: now, lastUsed: now)
    check(w.deleteConfirmationMatches("Staging"), "the exact name arms the delete")
    check(w.deleteConfirmationMatches("  staging  "), "case and surrounding space are forgiven")
    check(!w.deleteConfirmationMatches(""), "an EMPTY confirmation never arms it")
    check(!w.deleteConfirmationMatches("   "), "…nor whitespace only")
    check(!w.deleteConfirmationMatches("Stagin"), "a near miss does not arm it")
    check(!w.deleteConfirmationMatches("Staging2"), "a longer name does not arm it")
    let blank = Workspace(id: "y", name: "  ", diskGiB: 8, created: now, lastUsed: now)
    check(!blank.deleteConfirmationMatches(""),
          "a blank-named workspace can't be armed by an empty box")
}

section("Workspace.diskGiB clamping")
do {
    equal(Workspace.clampDiskGiB(4), 8, "below the minimum clamps up")
    equal(Workspace.clampDiskGiB(64), 64, "inside the bounds is untouched")
    equal(Workspace.clampDiskGiB(512), 512, "no arbitrary 256 GB ceiling")
    equal(Workspace.clampDiskGiB(Int.max), Workspace.maxDiskGiB,
          "above vinit's 32-bit ext4 block-count read clamps down")
    // A size set from the CLI or a hand-edited manifest survives decoding; the Settings
    // slider widens its own upper bound to include it.
    let json = Data("""
    {"id":"z","name":"Huge","diskGiB":4096,"created":"2026-01-01T00:00:00Z",
     "lastUsed":"2026-01-01T00:00:00Z"}
    """.utf8)
    let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601
    if let decoded = try? d.decode(Workspace.self, from: json) {
        equal(decoded.diskGiB, 4096, "decoding keeps a large in-bounds size")
    } else { check(false, "decode failed") }
}

section("Storage.maxDataDiskGiB")
do {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent("velox-diskmax-\(getpid())")
    try? fm.createDirectory(at: base, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: base) }
    let disk = base.appendingPathComponent("data.img")
    // Not created yet, inside a folder that doesn't exist either: measured on the volume.
    let missing = Storage.maxDataDiskGiB(at: base.appendingPathComponent("x/y/data.img"))
    check((Workspace.minDiskGiB...Workspace.maxDiskGiB).contains(missing),
          "a not-yet-created disk gets an in-bounds ceiling")
    try? Storage.ensureDataDisk(at: disk, sizeGiB: 8)
    let fits = Storage.maxDataDiskGiB(at: disk)
    check((Workspace.minDiskGiB...Workspace.maxDiskGiB).contains(fits), "in bounds")
    // A sparse 8 GiB image occupies ~nothing, so it must not count its nominal size.
    check(abs(fits - missing) <= 1, "a sparse image counts what it occupies, not its size")
}

section("WorkspaceCapabilities")
do {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent("velox-caps-\(getpid())")
    try? fm.createDirectory(at: base, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: base) }
    let now = Date()
    func ws(_ id: String, _ name: String, dir: URL) -> Workspace {
        Workspace(id: id, name: name, directory: dir.path, diskGiB: 8,
                  created: now, lastUsed: now, firstBootedAt: now)
    }
    let aDir = base.appendingPathComponent("a"), bDir = base.appendingPathComponent("b")
    let a = ws("a", "Alpha", dir: aDir), b = ws("b", "Beta", dir: bDir)
    try? Storage.createWorkspaceDisk(at: a.dataDiskURL, sizeGiB: 1)
    try? Storage.createWorkspaceDisk(at: b.dataDiskURL, sizeGiB: 1)

    func caps(_ w: Workspace, active: String?, count: Int = 2,
              busy: Bool = false, attached: URL? = nil) -> WorkspaceCapabilities {
        WorkspaceCapabilities(workspace: w, activeID: active, workspaceCount: count,
                              engineBusy: busy, attachedDiskURL: attached)
    }

    // The active workspace can't be deleted — that would hide an engine restart in a delete.
    let activeCaps = caps(a, active: "a")
    check(activeCaps.isActive, "the active workspace is marked active")
    check(!activeCaps.canDelete, "the active workspace can't be deleted")
    check(!activeCaps.canSwitch, "…and can't be switched to (already there)")
    check(activeCaps.canDuplicate, "…but CAN be duplicated (the op stops the engine first)")

    let idleCaps = caps(b, active: "a")
    check(idleCaps.canDelete && idleCaps.canSwitch, "an inactive workspace can be deleted and switched to")

    // The last workspace must survive.
    check(!caps(a, active: "a", count: 1).canDelete, "the last workspace can't be deleted")
    check(!caps(b, active: "a", count: 1).canDelete, "…even when it isn't the active one")

    // THE important one: a disk the VM actually has open is off limits, even when the
    // manifest says a different workspace is active (another process can rewrite activeID).
    let attachedButNotActive = caps(b, active: "a", attached: b.dataDiskURL)
    check(!attachedButNotActive.canDelete,
          "a disk the VM HAS OPEN can't be deleted even if activeID says otherwise")
    equal(attachedButNotActive.deleteBlockedReason ?? "",
          "This is the active workspace — switch to another first.",
          "…and says why")

    // Path comparison must survive a non-standardized URL.
    let messy = URL(fileURLWithPath: bDir.path + "/./data.img")
    check(!caps(b, active: "a", attached: messy).canDelete,
          "attachment matching standardizes the path first")

    // Busy engine locks everything down.
    let busy = caps(b, active: "a", busy: true)
    check(!busy.canDelete && !busy.canSwitch && !busy.canDuplicate && !busy.canRename,
          "nothing is offered while an operation owns the engine")

    // A workspace whose disk is gone can't be duplicated or revealed.
    let ghost = ws("g", "Ghost", dir: base.appendingPathComponent("gone"))
    let ghostCaps = caps(ghost, active: "a")
    check(!ghostCaps.canDuplicate, "a workspace with no disk can't be duplicated")
    check(!ghostCaps.canRevealInFinder, "…nor revealed in Finder")
    check(ghostCaps.canDelete, "…but can still be deleted (to clear a dead entry)")

    // A filesystem with recorded errors must not be propagated into a copy.
    let broken = ws("x", "Broken", dir: base.appendingPathComponent("x"))
    try? Storage.createWorkspaceDisk(at: broken.dataDiskURL, sizeGiB: 1)
    let fd = open(broken.dataDiskURL.path, O_WRONLY)
    if fd >= 0 {
        let sb: [UInt8] = [0x53, 0xEF, 0x03, 0x00]   // ext4 magic, VALID_FS | ERROR_FS
        sb.withUnsafeBytes { _ = pwrite(fd, $0.baseAddress, 4, 1080) }
        close(fd)
    }
    check(!caps(broken, active: "a").canDuplicate,
          "a filesystem with recorded errors can't be duplicated")
}

section("Review pass: symlink aliasing + .DS_Store cleanup")
do {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent("velox-review-\(getpid())")
    try? fm.createDirectory(at: base, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: base) }
    let now = Date()

    // Two never-booted workspaces whose folders alias through a symlink: neither disk
    // exists, so the (st_dev, st_ino) cross-check can't see them — only path resolution can.
    let real = base.appendingPathComponent("real")
    try? fm.createDirectory(at: real, withIntermediateDirectories: true)
    let link = base.appendingPathComponent("link")
    try? fm.createSymbolicLink(at: link, withDestinationURL: real)
    let a = Workspace(id: "a", name: "A", directory: real.path, diskGiB: 8,
                      created: now, lastUsed: now)
    let b = Workspace(id: "b", name: "B", directory: link.path, diskGiB: 8,
                      created: now, lastUsed: now)
    var threw = false
    do { try WorkspaceStore.validateDiskPaths([a, b]) } catch { threw = true }
    check(threw, "two DISKLESS workspaces aliasing through a symlink are rejected")

    // Finder drops a .DS_Store into any folder it opens (the sidebar offers Show in
    // Finder), and that must not turn every delete into an orphaned slot directory.
    let sandbox = fm.temporaryDirectory.appendingPathComponent("velox-review-home-\(getpid())")
    try? fm.createDirectory(at: sandbox, withIntermediateDirectories: true)
    setenv("VELOX_HOME", sandbox.path, 1)
    defer { unsetenv("VELOX_HOME"); try? fm.removeItem(at: sandbox) }
    let slot = Paths.workspaces.appendingPathComponent("some-id", isDirectory: true)
    let disk = slot.appendingPathComponent("data.img")
    try? Storage.createWorkspaceDisk(at: disk, sizeGiB: 1)
    fm.createFile(atPath: slot.appendingPathComponent(".DS_Store").path,
                  contents: Data([0x00]))
    try? Storage.deleteWorkspaceDisk(at: disk, mayRemoveDirectory: true)
    check(!fm.fileExists(atPath: slot.path),
          "an owned slot holding only .DS_Store is still removed on delete")

    // But real content beside the disk still blocks the directory removal.
    let slot2 = Paths.workspaces.appendingPathComponent("other-id", isDirectory: true)
    let disk2 = slot2.appendingPathComponent("data.img")
    try? Storage.createWorkspaceDisk(at: disk2, sizeGiB: 1)
    fm.createFile(atPath: slot2.appendingPathComponent("notes.txt").path,
                  contents: Data("mine".utf8))
    try? Storage.deleteWorkspaceDisk(at: disk2, mayRemoveDirectory: true)
    check(fm.fileExists(atPath: slot2.appendingPathComponent("notes.txt").path),
          "…while any real file beside the disk still blocks it")
}

section("Dangling activeID (fallback semantics)")
do {
    let fm = FileManager.default
    let sandbox = fm.temporaryDirectory.appendingPathComponent("velox-fb-\(getpid())")
    try? fm.createDirectory(at: sandbox, withIntermediateDirectories: true)
    setenv("VELOX_HOME", sandbox.path, 1)
    defer { unsetenv("VELOX_HOME"); try? fm.removeItem(at: sandbox) }
    try? Data("{}".utf8).write(to: Paths.config)
    _ = try? WorkspaceStore.load()                       // migrate
    let extra = try! WorkspaceStore.create(name: "Extra", diskGiB: 8)

    // Point the manifest at an id that isn't in the list.
    var manifest = try! WorkspaceStore.loadExisting()!
    manifest = WorkspaceManifest(version: manifest.version, revision: manifest.revision,
                                 activeID: "gone", workspaces: manifest.workspaces)
    try! WorkspaceStore.writeDurably(manifest)

    let loaded = try! WorkspaceStore.load()
    check(loaded.activeIsFallback, "a dangling pointer is reported as a fallback")
    equal(loaded.active.id, Workspace.defaultID, "…and Default is the effective active")

    // THE hole this section exists for: the workspace that will actually boot must be
    // protected by the delete guard even though the raw activeID names something else.
    var refused = false
    do { try WorkspaceStore.delete(id: Workspace.defaultID) } catch { refused = true }
    check(refused, "the EFFECTIVE active workspace can't be deleted while the pointer dangles")

    // Mutations must keep working while the pointer dangles — a frozen manifest would make
    // "switch" the only working verb without ever saying so.
    check((try? WorkspaceStore.create(name: "WhileDangling", diskGiB: 8)) != nil,
          "create still works with a dangling pointer")
    check((try? WorkspaceStore.rename(id: extra.id, to: "Extra2")) != nil,
          "rename still works with a dangling pointer")
    check((try? WorkspaceStore.loadExisting())??.activeIsFallback == true,
          "…and the dangling pointer is preserved through those writes, not silently repaired")

    // Switching is the repair: activate rewrites the pointer to a valid id.
    try? WorkspaceStore.activate(id: extra.id)
    check((try? WorkspaceStore.loadExisting())??.activeIsFallback == false,
          "activate repairs the pointer")

    // Capabilities fed the EFFECTIVE id mark the fallback workspace as active.
    let def = loaded.workspace(id: Workspace.defaultID)!
    let caps = WorkspaceCapabilities(workspace: def, activeID: loaded.active.id,
                                     workspaceCount: loaded.workspaces.count,
                                     engineBusy: false, attachedDiskURL: nil)
    check(caps.isActive && !caps.canDelete,
          "capabilities built from the effective id protect and mark the fallback workspace")
}

// MARK: Updater semver ordering

section("Updater.compareSemver")
do {
    check(Updater.compareSemver("1.2.3", "1.2.3") == 0, "equal versions")
    check(Updater.compareSemver("1.2.10", "1.2.9") > 0, "numeric (not lexical) compare")
    check(Updater.compareSemver("0.3", "0.2.9") > 0, "shorter version padded with zeros")
    check(Updater.compareSemver("1.0.0", "1.0") == 0, "trailing zero segments equal")
    check(Updater.compareSemver("0.9.9", "1.0.0") < 0, "major bump wins")
}

// MARK: Updater OS gate (LSMinimumSystemVersion vs the running macOS)

section("Updater.meetsMinimumSystem")
do {
    let os = OperatingSystemVersion(majorVersion: 26, minorVersion: 3, patchVersion: 1)
    check(Updater.meetsMinimumSystem("26.3.1", running: os), "equal version installs")
    check(Updater.meetsMinimumSystem("15.0", running: os), "older minimum installs")
    check(!Updater.meetsMinimumSystem("27.0", running: os), "newer major refused")
    check(!Updater.meetsMinimumSystem("26.3.2", running: os), "newer patch refused")
    check(!Updater.meetsMinimumSystem("26.10", running: os), "numeric (not lexical) minor compare")
    check(Updater.meetsMinimumSystem("26.3", running: os), "two-part minimum: missing patch = 0")
    check(Updater.meetsMinimumSystem("26", running: os), "one-part minimum: missing minor/patch = 0")
    let exact = OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0)
    check(Updater.meetsMinimumSystem("27.0", running: exact), "two-part equals three-part 27.0.0")
    check(Updater.meetsMinimumSystem("27.0.0", running: exact), "three-part equal")
    check(Updater.meetsMinimumSystem(" 26.3\n", running: os), "surrounding whitespace tolerated")
    for garbage in ["", "abc", "27.x", "26..3", "26.3.", ".26", "26.3.1.0", "+26", "-1", "26.3 beta",
                    "99999999999999999999"] {
        check(!Updater.meetsMinimumSystem(garbage, running: os), "garbage \"\(garbage)\" not installable")
    }
}

// MARK: Ed25519 release-signature verification

section("Updater.ed25519Verify")
do {
    let key = Curve25519.Signing.PrivateKey()
    let pubB64 = key.publicKey.rawRepresentation.base64EncodedString()
    let payload = Data("velox release bytes".utf8)
    let sigB64 = try key.signature(for: payload).base64EncodedString()

    check(Updater.ed25519Verify(data: payload, signatureB64: sigB64, publicKeyB64: pubB64),
          "valid signature verifies")
    check(!Updater.ed25519Verify(data: payload + Data([0]), signatureB64: sigB64, publicKeyB64: pubB64),
          "tampered payload rejected")
    let otherPub = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
    check(!Updater.ed25519Verify(data: payload, signatureB64: sigB64, publicKeyB64: otherPub),
          "wrong public key rejected")
    check(!Updater.ed25519Verify(data: payload, signatureB64: "not-base64!", publicKeyB64: pubB64),
          "garbage signature rejected")
    check(!Updater.ed25519Verify(data: payload, signatureB64: sigB64, publicKeyB64: ""),
          "empty public key rejected")
}

// MARK: Coalescer (leading-edge schedule, trailing fire)

section("Coalescer")
do {
    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func bump() { lock.lock(); n += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return n }
    }
    let runs = Counter()
    let coalescer = Coalescer(delay: .milliseconds(50)) { runs.bump() }
    for _ in 0..<10 { coalescer.trigger() }
    try? await Task.sleep(for: .milliseconds(300))
    equal(runs.value, 1, "burst of 10 triggers coalesces to one run")
    coalescer.trigger()
    coalescer.trigger()
    try? await Task.sleep(for: .milliseconds(300))
    equal(runs.value, 2, "a later burst fires exactly once more")
    coalescer.trigger()
    coalescer.cancel()
    try? await Task.sleep(for: .milliseconds(150))
    equal(runs.value, 2, "cancel() suppresses the pending run")
}

// MARK: NameRegistry

section("NameRegistry")
do {
    let reg = NameRegistry()
    check(reg.address(for: "web") == nil, "empty registry resolves nothing")
    reg.update(["web": inet_addr("172.17.0.2"), "db": inet_addr("172.17.0.3")])
    check(reg.address(for: "web") == inet_addr("172.17.0.2"), "lookup returns the stored address")
    check(reg.address(for: "WEB") == inet_addr("172.17.0.2"), "lookup is case-insensitive")
    check(reg.address(for: "ghost") == nil, "unknown name is nil")
    reg.update(["db": inet_addr("172.17.0.9")])
    check(reg.address(for: "web") == nil, "update replaces (not merges) the map")
    check(reg.address(for: "db") == inet_addr("172.17.0.9"), "replaced entry has the new address")
}

// MARK: PortHelperClient wire protocol (against an in-process fake daemon)

section("PortHelperClient protocol")
do {
    // A fake velox-porthelper: accepts one connection per scripted step, records the
    // request line, replies with a status byte (and an SCM_RIGHTS fd when scripted) —
    // byte-for-byte the daemon's `reply()` layout.
    final class FakeDaemon: @unchecked Sendable {
        let path: String
        private let fd: Int32
        private let lock = NSLock()
        private var received: [String] = []
        /// (status, fd-to-pass or -1) per accepted connection, consumed in order.
        private var script: [(UInt8, Int32)]

        init?(script: [(UInt8, Int32)]) {
            // sockaddr_un paths are capped at 104 bytes — keep it short.
            path = FileManager.default.temporaryDirectory.path + "/velox-selftest-\(getpid()).sock"
            unlink(path)
            self.script = script
            fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return nil }
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(path.utf8)
            guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { close(fd); return nil }
            withUnsafeMutablePointer(to: &addr.sun_path) { p in
                p.withMemoryRebound(to: CChar.self, capacity: bytes.count + 1) { dst in
                    for (i, b) in bytes.enumerated() { dst[i] = CChar(bitPattern: b) }
                    dst[bytes.count] = 0
                }
            }
            let bound = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard bound == 0, listen(fd, 4) == 0 else { close(fd); return nil }
            let steps = script.count
            Thread.detachNewThread { [self] in
                for _ in 0..<steps {
                    let conn = accept(fd, nil, nil)
                    guard conn >= 0 else { return }
                    var line = [UInt8]()
                    var byte: UInt8 = 0
                    while read(conn, &byte, 1) == 1, byte != UInt8(ascii: "\n") { line.append(byte) }
                    lock.lock()
                    received.append(String(decoding: line, as: UTF8.self))
                    let (status, passFd) = self.script.isEmpty ? (UInt8(1), Int32(-1)) : self.script.removeFirst()
                    lock.unlock()
                    reply(conn, status: status, passFd: passFd)
                    close(conn)
                }
            }
        }

        var requests: [String] { lock.lock(); defer { lock.unlock() }; return received }
        func stop() { close(fd); unlink(path) }

        // Mirrors velox-porthelper's reply(): 1 status byte, optional SCM_RIGHTS fd.
        private func reply(_ conn: Int32, status: UInt8, passFd: Int32) {
            let hdrLen = (MemoryLayout<cmsghdr>.size + 3) & ~3
            let cmsgLen = hdrLen + MemoryLayout<Int32>.size
            let space = hdrLen + ((MemoryLayout<Int32>.size + 3) & ~3)
            var statusByte = status
            withUnsafeMutablePointer(to: &statusByte) { sp in
                var iov = iovec(iov_base: UnsafeMutableRawPointer(sp), iov_len: 1)
                withUnsafeMutablePointer(to: &iov) { iovp in
                    var msg = msghdr()
                    msg.msg_iov = iovp
                    msg.msg_iovlen = 1
                    guard passFd >= 0 else { _ = sendmsg(conn, &msg, 0); return }
                    let control = UnsafeMutableRawPointer.allocate(byteCount: space,
                                                                   alignment: MemoryLayout<cmsghdr>.alignment)
                    defer { control.deallocate() }
                    memset(control, 0, space)
                    msg.msg_control = control
                    msg.msg_controllen = socklen_t(space)
                    let cmsg = control.assumingMemoryBound(to: cmsghdr.self)
                    cmsg.pointee.cmsg_len = socklen_t(cmsgLen)
                    cmsg.pointee.cmsg_level = SOL_SOCKET
                    cmsg.pointee.cmsg_type = SCM_RIGHTS
                    (control + hdrLen).assumingMemoryBound(to: Int32.self).pointee = passFd
                    _ = sendmsg(conn, &msg, 0)
                }
            }
        }
    }

    // An fd with a known payload to pass through SCM_RIGHTS (proves real fd passage).
    var pipeFds = [Int32](repeating: 0, count: 2)
    _ = pipe(&pipeFds)
    var marker: UInt8 = 0x42
    _ = write(pipeFds[1], &marker, 1)
    close(pipeFds[1])

    let script: [(UInt8, Int32)] = [
        (0, pipeFds[0]),   // tcp bind → ok + fd
        (2, -1),           // udp bind → EACCES-style failure, no fd
        (0, -1),           // route add → ok
        (1, -1),           // route del → failure
        (0, -1),           // ipfwd → ok
        (2, -1),           // tcp6 bind → failure (asserts the v6 wire verb only)
        (2, -1),           // tcp any bind → failure (asserts the wildcard wire verb only)
        (2, -1),           // udp6 any bind → failure (wildcard + v6 compose)
    ]
    if let daemon = FakeDaemon(script: script) {
        PortHelperClient.socketPath = daemon.path

        let got = PortHelperClient.requestListener(port: 80, proto: .tcp)
        check(got != nil, "bind ok+fd → a descriptor is returned")
        if let got {
            var readBack: UInt8 = 0
            check(read(got, &readBack, 1) == 1 && readBack == 0x42, "passed fd is the real one (payload survives)")
            close(got)
        }
        check(PortHelperClient.requestListener(port: 81, proto: .udp) == nil, "non-zero status → nil, no fd")
        check(PortHelperClient.route(add: true, subnet: "172.18.0.0/16", gateway: "192.168.64.2"), "route add status 0 → true")
        check(!PortHelperClient.route(add: false, subnet: "172.18.0.0/16", gateway: ""), "route del status 1 → false")
        check(PortHelperClient.restoreIPForwarding(), "ipfwd status 0 → true")
        // ipv6:true selects the [::1] loopback bind (privileged-port localhost twin).
        check(PortHelperClient.requestListener(port: 80, proto: .tcp, ipv6: true) == nil, "tcp6 bind failure → nil")
        // wildcard:true appends the `any` argument — an all-interface bind, so a published
        // privileged port is reachable off-box. Absent it, the request MUST stay loopback.
        check(PortHelperClient.requestListener(port: 80, proto: .tcp, wildcard: true) == nil,
              "tcp any bind failure → nil")
        check(PortHelperClient.requestListener(port: 53, proto: .udp, ipv6: true, wildcard: true) == nil,
              "udp6 any bind failure → nil")

        // The wire format is the contract with the root daemon — assert it verbatim.
        equal(daemon.requests, ["tcp 80", "udp 81",
                                "route add 172.18.0.0/16 192.168.64.2",
                                "route del 172.18.0.0/16", "ipfwd", "tcp6 80",
                                "tcp 80 any", "udp6 53 any"],
              "request lines match the daemon protocol")
        daemon.stop()
        close(pipeFds[0])
        PortHelperClient.socketPath = PortHelperClient.productionSocketPath
    } else {
        check(false, "fake daemon failed to start")
    }

    // The upgrade path: a helper installed BEFORE the `any` verb rejects an all-interface
    // request with EINVAL. The manager must then retry the plain loopback verb so the port
    // still works host-locally, rather than dropping it. This runs exactly once per user —
    // on the release that introduces the verb — so it must be right without a second chance.
    var legacyPipe = [Int32](repeating: 0, count: 2)
    _ = pipe(&legacyPipe)
    var mark: UInt8 = 0x77
    _ = write(legacyPipe[1], &mark, 1)
    close(legacyPipe[1])
    if let legacy = FakeDaemon(script: [(UInt8(EINVAL & 0xff), -1),   // "tcp 80 any" → rejected
                                        (0, legacyPipe[0])]) {        // "tcp 80"     → accepted
        PortHelperClient.socketPath = legacy.path
        let mgr = PortHelperManager()
        let fd = mgr.boundListener(port: 80, proto: .tcp, ipv6: false, wildcard: true)
        check(fd != nil, "pre-`any` helper: wildcard rejected → falls back to loopback, port still bound")
        if let fd {
            var back: UInt8 = 0
            check(read(fd, &back, 1) == 1 && back == 0x77, "fallback returns the real descriptor")
            close(fd)
        }
        equal(legacy.requests, ["tcp 80 any", "tcp 80"],
              "fallback tried the wildcard verb FIRST, then the loopback verb")
        legacy.stop()
        close(legacyPipe[0])
    } else {
        check(false, "legacy fake daemon failed to start")
    }

    // Helper absent entirely (not installed, or the user declined the admin prompt):
    // every request must fail soft — nil, no crash, no hang.
    PortHelperClient.socketPath = "/tmp/velox-selftest-absent-\(getpid()).sock"
    let absent = PortHelperManager()
    check(absent.boundListener(port: 80, proto: .tcp, ipv6: false, wildcard: true) == nil,
          "helper absent: wildcard bind returns nil (degrades, never traps)")
    check(absent.boundListener(port: 80, proto: .tcp, ipv6: false, wildcard: false) == nil,
          "helper absent: loopback bind returns nil")
    check(!absent.route(add: true, subnet: "172.18.0.0/16", gateway: "192.168.64.2"),
          "helper absent: route add returns false")
    check(!absent.restoreIPForwarding(), "helper absent: ipfwd returns false")
    PortHelperClient.socketPath = PortHelperClient.productionSocketPath
}

// MARK: EventRelay — data integrity, backpressure re-arm, half-close
//
// This coverage moved here from `SocketPump`, which was a second implementation of the same
// job and has been deleted. The relay now carries BOTH the conduit fast path and the
// Docker-API proxy, so these assertions guard the one splice everything depends on. The
// lazy-buffer change makes the bulk case matter more, not less: the payload below is several
// times the buffer, so it exercises the 32 KiB→256 KiB growth and the drain-coupled re-arm.

// Wrapped in a sync function: top-level script code is an async context, where the
// blocking DispatchSemaphore.wait / NSLock used to drive the relay are unavailable.
@MainActor func socketPumpTest() {
    section("EventRelay")
    func makePair() -> (Int32, Int32) {
        var fds = [Int32](repeating: -1, count: 2)
        _ = socketpair(AF_UNIX, SOCK_STREAM, 0, &fds)
        return (fds[0], fds[1])
    }
    // pump splices pumpA <-> pumpB; the test drives testA/testB (the far ends).
    let (testA, pumpA) = makePair()
    let (testB, pumpB) = makePair()

    let closed = DispatchSemaphore(value: 0)
    // A dedicated relay (not `.shared`) so the test can't be disturbed by, or disturb, a
    // live engine's traffic.
    let relay = EventRelay(workerCount: 2)
    relay.relay(pumpA, pumpB) { closed.signal() }

    // A payload several times the relay buffer, so the read/write re-arm and the
    // backpressure drain-coupling are exercised across many chunks (not a single read).
    let count = 1_000_000
    var sent = [UInt8](repeating: 0, count: count)
    var x: UInt32 = 0x9E37_79B9
    for i in 0..<count { x = x &* 1_664_525 &+ 1_013_904_223; sent[i] = UInt8(truncatingIfNeeded: x >> 24) }

    // Reader: drain testB until EOF, then half-close so the reverse direction can finish.
    let readerDone = DispatchSemaphore(value: 0)
    let recvLock = NSLock()
    nonisolated(unsafe) var received = [UInt8]()
    DispatchQueue.global().async {
        var buf = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = read(testB, &buf, buf.count)
            if n <= 0 { break }
            recvLock.lock(); received.append(contentsOf: buf[0..<n]); recvLock.unlock()
        }
        shutdown(testB, SHUT_WR) // EOF for the B→A direction so the pump can fully close
        readerDone.signal()
    }

    // Writer: send the whole payload, then half-close the A→B direction.
    let sentCopy = sent
    DispatchQueue.global().async {
        var off = 0
        while off < count {
            let n = sentCopy[off...].withUnsafeBytes { write(testA, $0.baseAddress, $0.count) }
            if n <= 0 { break }
            off += n
        }
        shutdown(testA, SHUT_WR)
    }

    check(readerDone.wait(timeout: .now() + 15) == .success, "reader reached EOF (half-close propagated A→B)")
    check(closed.wait(timeout: .now() + 15) == .success, "onClose fired once both directions closed")
    recvLock.lock(); let got = received; recvLock.unlock()
    equal(got.count, count, "every byte forwarded through the relay")
    check(got == sent, "payload survives the relay byte-for-byte across many buffers")

    close(testA); close(testB)
}
socketPumpTest()

// MARK: DockerEventHub — one upstream fanned out, finish-on-drop, reconnect

@MainActor func eventHubTest() {
    section("DockerEventHub")

    func mkEvent(_ action: String) -> DockerEvent {
        try! JSONDecoder().decode(DockerEvent.self,
            from: Data(#"{"Type":"container","Action":"\#(action)"}"#.utf8))
    }
    // The hub starts/stops its upstream task asynchronously — spin-wait for the state.
    func spin(_ cond: @escaping () -> Bool, _ secs: Double = 5) -> Bool {
        let deadline = Date().addingTimeInterval(secs)
        while Date() < deadline { if cond() { return true }; Thread.sleep(forTimeInterval: 0.005) }
        return cond()
    }
    // A controllable upstream: counts connections, yields on demand, finishes on drop().
    final class Upstream: @unchecked Sendable {
        let lock = NSLock()
        var cont: AsyncStream<DockerEvent>.Continuation?
        var connects = 0
        func make() -> AsyncStream<DockerEvent> {
            AsyncStream { c in lock.lock(); cont = c; connects += 1; lock.unlock() }
        }
        func yield(_ e: DockerEvent) { lock.lock(); let c = cont; lock.unlock(); c?.yield(e) }
        func drop() { lock.lock(); let c = cont; cont = nil; lock.unlock(); c?.finish() }
        func count() -> Int { lock.lock(); defer { lock.unlock() }; return connects }
    }
    final class Sink: @unchecked Sendable {
        let lock = NSLock()
        var got = [String](); var finished = false
        func add(_ s: String) { lock.lock(); got.append(s); lock.unlock() }
        func finish() { lock.lock(); finished = true; lock.unlock() }
        func has(_ s: String) -> Bool { lock.lock(); defer { lock.unlock() }; return got.contains(s) }
        func done() -> Bool { lock.lock(); defer { lock.unlock() }; return finished }
    }

    let up = Upstream()
    let hub = DockerEventHub { up.make() }

    let sinkA = Sink(); let sinkB = Sink()
    let taskA = Task.detached { for await e in hub.subscribe() { sinkA.add(e.action ?? "") }; sinkA.finish() }
    let taskB = Task.detached { for await e in hub.subscribe() { sinkB.add(e.action ?? "") }; sinkB.finish() }

    check(spin { up.count() == 1 }, "two subscribers share one upstream connection")
    up.yield(mkEvent("start"))
    check(spin { sinkA.has("start") && sinkB.has("start") }, "event fans out to every subscriber")
    equal(up.count(), 1, "still a single upstream connection after broadcast")

    up.drop() // dockerd restart
    check(spin { sinkA.done() && sinkB.done() },
          "subscriber streams finish on upstream drop (so consumers reconcile)")

    let sinkC = Sink()
    let taskC = Task.detached { for await e in hub.subscribe() { sinkC.add(e.action ?? "") }; sinkC.finish() }
    check(spin { up.count() == 2 }, "re-subscribe reconnects exactly one fresh upstream")
    up.yield(mkEvent("die"))
    check(spin { sinkC.has("die") }, "reconnected subscriber receives events")

    taskA.cancel(); taskB.cancel(); taskC.cancel()
}
eventHubTest()

// MARK: Published-port bind resolution (host-side reachability semantics)

section("PublishBind / PublishedPort")
do {
    // The config knob. An unparseable value must NOT resolve to the wildcard default:
    // the only reason to set this key is to restrict, so a typo has to fail closed.
    check(PublishBind.parse("0.0.0.0").isWildcard, "0.0.0.0 → wildcard")
    check(PublishBind.parse("").isWildcard, "empty → wildcard (the default)")
    check(!PublishBind.parse("127.0.0.1").isWildcard, "127.0.0.1 → host-only")
    check(!PublishBind.parse("192.168.5.243").isWildcard, "specific address → not wildcard")
    equal(PublishBind.parse("192.168.5.243").label, "192.168.5.243", "specific address kept verbatim")
    check(!PublishBind.parse("127.0.0.").isWildcard, "typo fails CLOSED (host-only), never wildcard")
    check(!PublishBind.parse("nonsense").isWildcard, "garbage fails CLOSED (host-only)")

    // isLoopback drives the privileged-port degradation path: the root helper can bind
    // loopback or all-interfaces only, so a *specific* publishHostIP below 1024 must be
    // detected and reported, never silently bound to loopback while logging the address.
    check(PublishBind.loopback.isLoopback, "loopback bind reports isLoopback")
    check(PublishBind.parse("localhost").isLoopback, "localhost normalises to the loopback bind")
    check(!PublishBind.wildcard.isLoopback, "wildcard is not loopback")
    check(!PublishBind.parse("192.168.5.243").isLoopback, "a specific address is neither")
    check(!PublishBind.parse("192.168.5.243").isWildcard, "…and not wildcard → the degraded case")

    // Loopback literals as dockerd reports them in the port list.
    check(PublishBind.isLoopbackLiteral("127.0.0.1"), "127.0.0.1 is a loopback literal")
    check(PublishBind.isLoopbackLiteral("::1"), "::1 is a loopback literal")
    check(!PublishBind.isLoopbackLiteral("0.0.0.0"), "0.0.0.0 is NOT loopback")
    check(!PublishBind.isLoopbackLiteral("::"), ":: is NOT loopback")
    check(!PublishBind.isLoopbackLiteral(nil), "absent IP is NOT loopback")

    // The regression this guards: a container that explicitly published on loopback
    // (`-p 127.0.0.1:5432:5432`) must stay host-only even when the global default is
    // all-interfaces — otherwise turning on Docker-compatible publishing silently
    // exposes every deliberately-private service (a database, an admin port) to the LAN.
    let pinned = PublishedPort(port: 5432, loopbackOnly: true)
    let plain = PublishedPort(port: 8080, loopbackOnly: false)
    check(!pinned.bind(default: .wildcard).isWildcard,
          "explicit -p 127.0.0.1 stays host-only under a wildcard default")
    check(plain.bind(default: .wildcard).isWildcard,
          "plain -p publishes on all interfaces under a wildcard default")
    check(!plain.bind(default: .loopback).isWildcard,
          "a host-only default still narrows a plain -p")

    // A port whose bind flips must compare unequal, or the forwarder's reconcile would
    // keep the stale listener (right port, wrong address) instead of rebinding.
    check(PublishedPort(port: 80, loopbackOnly: true) != PublishedPort(port: 80, loopbackOnly: false),
          "same port, different bind → distinct specs (forces a rebind)")

    // Per-container host-IP publish (`-p <LAN-IP>:…`): bind exactly the requested address,
    // never the wider global default — and never widen when bindings disagree.
    let lan = PublishedPort(port: 18003, hostIP: "192.168.5.243")
    equal(lan.bind(default: .wildcard).label, "192.168.5.243", "-p <LAN-IP> binds exactly that address")
    check(!lan.bind(default: .wildcard).isWildcard, "…not the wildcard default")
    check(!lan.loopbackOnly, "a LAN address is not a loopback pin")
    equal(PublishedPort.resolveHostIP(["0.0.0.0", "::"]), nil, "plain -p (v4+v6 wildcard) → default")
    equal(PublishedPort.resolveHostIP(["127.0.0.1"]), "127.0.0.1", "loopback pin → loopback")
    equal(PublishedPort.resolveHostIP(["192.168.5.243"]), "192.168.5.243", "one LAN address → that address")
    equal(PublishedPort.resolveHostIP(["192.168.5.243", "0.0.0.0"]), nil,
          "a wildcard binding on the same port wins (it already covers the address)")
    equal(PublishedPort.resolveHostIP(["192.168.5.243", "10.0.0.2"]), "127.0.0.1",
          "two different addresses on one port fail CLOSED to loopback")
    equal(PublishedPort.resolveHostIP(["192.168.5.243", "127.0.0.1"]), "127.0.0.1",
          "LAN + loopback on one port fail CLOSED to loopback")
    check(PublishedPort(port: 18003, hostIP: "garbage").bind(default: .wildcard).isLoopback,
          "an unparseable HostIp fails closed to loopback")
    check(PublishedPort(port: 5432, hostIP: "::1").loopbackOnly, "::1 is a loopback pin too")
    check(PublishBind.parse("::").isWildcard, ":: is the v6 spelling of all interfaces")
    check(PublishBind.parse("::1").isLoopback, "::1 is the v6 spelling of loopback")
    check(PublishedPort(port: 8080, hostIP: "fd00::5").bind(default: .wildcard).isLoopback,
          "an IPv6 host address fails closed to loopback (v4-only listeners)")
    let lanBind = PublishBind.parse("192.0.2.77")
    check(lanBind.bindFailure(port: 8080, proto: "port", errno: EADDRNOTAVAIL).contains("not an address of this Mac"),
          "EADDRNOTAVAIL on a specific address names the missing address")
    check(PublishBind.wildcard.bindFailure(port: 8080, proto: "port", errno: EADDRINUSE).contains("errno"),
          "other bind failures keep the generic errno message")
}


// MARK: Guest install stamp

/// The installed guest is refreshed from the app bundle only when this stamp changes.
/// Stamping on the VERSION ALONE silently kept a two-month-old guest across a rebuild and
/// downgraded the running kernel from 7.1.3 to 6.18.35 — invisible, because the versions
/// matched. These assertions pin the content-sensitivity that fixed it.
@MainActor func guestInstallStampTest() {
    section("GuestInstall stamp")
    let dir = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("velox-stamp-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let kernel = dir.appendingPathComponent("kernel")
    let root = dir.appendingPathComponent("root.img")
    FileManager.default.createFile(atPath: kernel.path, contents: Data(repeating: 1, count: 64))
    FileManager.default.createFile(atPath: root.path, contents: Data(repeating: 2, count: 128))

    let base = GuestInstall.stamp(version: "1.0.0", kernel: kernel, root: root)
    check(base == GuestInstall.stamp(version: "1.0.0", kernel: kernel, root: root),
          "same version + same artifacts → identical stamp (no needless reinstall)")
    check(base != GuestInstall.stamp(version: "1.0.1", kernel: kernel, root: root),
          "a version bump alone changes the stamp")

    // The regression: same version, rebuilt artifact. Must NOT compare equal.
    try? Data(repeating: 9, count: 999).write(to: kernel)
    let rebuiltKernel = GuestInstall.stamp(version: "1.0.0", kernel: kernel, root: root)
    check(rebuiltKernel != base, "a rebuilt kernel at the SAME version changes the stamp")

    try? Data(repeating: 9, count: 4242).write(to: root)
    check(GuestInstall.stamp(version: "1.0.0", kernel: kernel, root: root) != rebuiltKernel,
          "a rebuilt rootfs at the SAME version changes the stamp")

    // A touched-but-identical file still changes mtime, so it re-installs — safe direction.
    let touched = dir.appendingPathComponent("missing")
    check(GuestInstall.stamp(version: "1.0.0", kernel: touched, root: root)
          != GuestInstall.stamp(version: "1.0.0", kernel: kernel, root: root),
          "a missing artifact never matches a real one")
}
guestInstallStampTest()

// MARK: Disk-usage error translation

/// One damaged container record fails the whole `/system/df` request, which used to reach
/// the user as a raw 500. It must arrive as something actionable instead.
@MainActor func diskUsageMessageTest() {
    section("Disk usage error")
    let raw = "docker API error 500: failed to retrieve container list: rw layer snapshot "
        + "not found for container 024c634c5abff50b7183208b307e0fbfe18eb96216d8fc4e6f10422d9b1485d5"
    let msg = DockerClient.diskUsageMessage(for: raw)
    check(msg.contains("024c634c5abf"), "names the damaged container (short id)")
    check(msg.contains("docker rm -f"), "tells the user how to fix it")
    check(!msg.contains("API error 500"), "the raw API error is not what the user reads")
    let other = "docker API error 500: something else entirely"
    check(DockerClient.diskUsageMessage(for: other) == other,
          "unrecognised failures pass through unchanged")
}
diskUsageMessageTest()

// MARK: Host routing table (named-access healing)

section("NamedAccessRouter.installedRoutes")
@MainActor func installedRoutesTest() {
    // Parses the raw `sysctl(NET_RT_DUMP)` route dump. It decides whether a route Velox
    // installed is still present, so a parser that silently returns nothing would make every
    // network path change re-apply every route (the churn + no-route window this replaced),
    // and one that returns garbage would make a genuinely flushed route look healthy —
    // silently killing `<name>.velox.local` after VPN churn. Loopback is on every Mac.
    let routes = NamedAccessRouter.installedRoutes()
    check(!routes.isEmpty, "the route dump parses to at least one network route")
    check(routes["127.0.0.0/8"] != nil, "the loopback network route is found")
    check(routes.keys.allSatisfy { r in
        let parts = r.split(separator: "/")
        guard parts.count == 2, let plen = Int(parts[1]), (0...32).contains(plen) else { return false }
        return parts[0].split(separator: ".").count == 4
    }, "every entry is a well-formed IPv4 CIDR")
    // The next hop is what distinguishes "our route is still installed" from "someone else
    // took the prefix", so it has to parse too: either a dotted quad or "" for a link route.
    check(routes.values.allSatisfy { hops in
        hops.allSatisfy { $0.isEmpty || $0.split(separator: ".").count == 4 }
    }, "every next hop is either empty (link route) or a dotted quad")
    // The default route reaches a gateway on any machine with network access, so it is the one
    // entry we can assert carries a real next hop — and it is also the prefix macOS most often
    // holds twice, which is why the value is a set.
    // If Velox is running, its container-subnet routes must carry the guest IP as their next
    // hop — that is exactly the fact `refresh()` uses to tell "our route survived" from
    // "someone else took this prefix", so a parser that lost the gateway would silently make
    // named-access healing a no-op.
    for (cidr, hops) in routes where cidr.hasPrefix("172.1") || cidr.hasPrefix("172.2") {
        check(hops.contains { $0.split(separator: ".").count == 4 },
              "container subnet \(cidr) records a real next hop (\(hops.sorted()))")
    }
    if let viaDefault = routes["0.0.0.0/0"] {
        check(viaDefault.contains { !$0.isEmpty },
              "the default route records a next hop (\(viaDefault.sorted()))")
    }
}
installedRoutesTest()

// MARK: ReconnectBackoff (informer reconnect schedule)

section("ReconnectBackoff")
@MainActor func reconnectBackoffTest() {
    // The three /events informers share this schedule. Readiness at boot depends on the
    // fast start; the 1 s ceiling is what keeps a long outage from becoming a hammer.
    var b = ReconnectBackoff()
    var delays: [Duration] = []
    for _ in 0..<7 { b.passBegan(); delays.append(b.delayAfterPass()) }
    equal(delays, [.milliseconds(50), .milliseconds(100), .milliseconds(200), .milliseconds(400),
                   .milliseconds(800), .seconds(1), .seconds(1)],
          "failed passes back off 50 ms, doubling, to a 1 s ceiling")
    // A pass that lasted at least the ceiling was a real connection: start over at 50 ms.
    let t0 = ContinuousClock.now
    b.passBegan(at: t0)
    equal(b.delayAfterPass(at: t0 + .milliseconds(1_050)), .milliseconds(50), "a long-lived pass resets the backoff")
    b.passBegan(at: t0)
    equal(b.delayAfterPass(at: t0 + .milliseconds(10)), .milliseconds(100), "…and the next fast failure grows it again")
}
reconnectBackoffTest()

// MARK: FileEventBridge (host file changes → guest inotify)

section("FileEventBridge")
@MainActor func fileEventBridgeTest() {
    equal(FileEventBridge.line(mode: 0o100644, path: "/Users/a/src/app.js"), "A 644 /Users/a/src/app.js\n",
          "a change is one line carrying the permission bits only (no file-type bits)")
    equal(FileEventBridge.line(mode: 0o40755, path: "/Users/a/src"), "A 755 /Users/a/src\n",
          "directories are poked with their own mode")
    equal(FileEventBridge.line(mode: 0o4755, path: "/Users/a/bin/x"), "A 4755 /Users/a/bin/x\n",
          "setuid/sticky bits survive, so the guest's chmod is a true no-op")
    check(FileEventBridge.line(mode: 0o644, path: "/Users/a/evil\nA 777 /etc") == nil,
          "a path with a newline can't inject a second line")
    check(FileEventBridge.line(mode: 0o644, path: "relative/path") == nil, "relative paths are refused")

    var f = FileEventBridge.EchoFilter()
    check(f.admit("/p", mtimeSec: 10, mtimeNsec: 5, size: 100), "the first change is forwarded")
    check(!f.admit("/p", mtimeSec: 10, mtimeNsec: 5, size: 100),
          "our own chmod echo (same mtime + size) is dropped — no feedback storm")
    check(f.admit("/p", mtimeSec: 10, mtimeNsec: 6, size: 100), "a new save (mtime moved) is forwarded")
    check(f.admit("/p", mtimeSec: 10, mtimeNsec: 6, size: 101), "a same-mtime size change is forwarded")
    check(f.admit("/q", mtimeSec: 10, mtimeNsec: 6, size: 101), "paths are tracked independently")

    check(FileEventBridge.isTooBroad("/"), "/ is never watched")
    check(FileEventBridge.isTooBroad("/Users"), "/Users is never watched")
    check(!FileEventBridge.isTooBroad("/Users/a"), "a home directory is watched (with exclusions)")
    check(!FileEventBridge.isTooBroad("/tmp/.X11-unix"), "two components is a real bind")
    equal(FileEventBridge.exclusions(roots: ["/Users/a"], home: "/Users/a"),
          ["/Users/a/Library", "/Users/a/.velox"], "a $HOME bind drops ~/Library and ~/.velox")
    equal(FileEventBridge.exclusions(roots: ["/Users/a/src"], home: "/Users/a"), [],
          "a project bind needs no exclusions")
    equal(FileEventBridge.exclusions(roots: ["/Users/a", "/Users/a/Library/App"], home: "/Users/a"),
          ["/Users/a/.velox"], "never exclude a subtree the user bound explicitly")
}
fileEventBridgeTest()

// MARK: Engine nap (Resource Saver on macOS 27)

section("Engine nap")
@MainActor func engineNapTests() async {
    // ActivityCounter signals only the busy/idle EDGES, and carries no value with them: a handler
    // reads `isBusy`, because two edges racing across zero can be delivered in either order.
    let counter = ActivityCounter()
    let edges = Locked<[Bool]>([])
    counter.setOnChange { edges.withLock { $0.append(counter.isBusy) } }
    counter.begin(); counter.begin(); counter.end(); counter.end()
    counter.end()   // unmatched: must not go negative or fire
    equal(edges.value, [true, false], "two overlapping requests are one busy stretch")
    check(!counter.isBusy, "an unmatched end leaves the counter at zero")
    // Regression: the handler used to grow by a pair of thunks per request and overflowed the
    // stack after ~4,000 requests. 100k requests must leave it callable at constant depth.
    let fired = Locked(0)
    let busyCounter = ActivityCounter()
    busyCounter.setOnChange { fired.withLock { $0 += 1 } }
    for _ in 0..<100_000 { busyCounter.begin(); busyCounter.end() }
    equal(fired.value, 200_000, "100k requests fire 200k edges without the handler growing")

    // The guest MAC is minted once and then stable: every boot is the same DHCP client.
    let macURL = FileManager.default.temporaryDirectory.appendingPathComponent("vx-mac-\(getpid())")
    try? FileManager.default.removeItem(at: macURL)
    let mac1 = VMConfiguration.stableMACAddress(at: macURL)
    let mac2 = VMConfiguration.stableMACAddress(at: macURL)
    equal(mac1.string, mac2.string, "the guest MAC survives a reboot")
    check(mac1.isLocallyAdministeredAddress && mac1.isUnicastAddress, "…and is a locally administered unicast MAC")
    try? "not a mac".write(to: macURL, atomically: true, encoding: .utf8)
    check(VMConfiguration.stableMACAddress(at: macURL).isLocallyAdministeredAddress,
          "a damaged file is replaced, not trusted")
    try? FileManager.default.removeItem(at: macURL)

    // DockerSocketProxy hands its listener over and takes one back without the path ever
    // disappearing: a client that connects in between waits in the backlog and is served by the
    // adopter. (Guest port 9999 on a VM-less manager: each bridge fails at once and closes the
    // client — EOF is the proof it was accepted, rather than left hanging.)
    let proxyPath = FileManager.default.temporaryDirectory.path + "/vx-proxy-\(getpid()).sock"
    unlink(proxyPath)
    func dialProxy() -> Int32 {
        let c = socket(AF_UNIX, SOCK_STREAM, 0)
        var tv = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let r = UnixSocketAddress.withSockaddr(path: proxyPath) { connect(c, $0, $1) }
        return r == 0 ? c : -1
    }
    func servedEOF(_ c: Int32) -> Bool {
        var b: UInt8 = 0
        return c >= 0 && read(c, &b, 1) == 0
    }
    let bridge = VsockBridge(manager: VMManager())
    let proxyA = DockerSocketProxy(socketPath: proxyPath, guestPort: 9999, bridge: bridge)
    do { try proxyA.start() } catch { check(false, "proxy starts: \(error)") }
    let first = dialProxy()
    check(servedEOF(first), "the proxy accepts and bridges a client")
    let kept = proxyA.stop(keepListener: true)
    check(kept != nil && FileManager.default.fileExists(atPath: proxyPath),
          "a kept listener is returned and its path stays")
    let waiting = dialProxy()
    check(waiting >= 0, "a client connecting during the handoff is not refused")
    let proxyB = DockerSocketProxy(socketPath: proxyPath, guestPort: 9999, bridge: bridge)
    if let kept { do { try proxyB.start(adopting: kept) } catch { check(false, "adopt: \(error)") } }
    check(servedEOF(waiting), "the adopting proxy serves the client that waited in the backlog")
    proxyB.stop()
    check(!FileManager.default.fileExists(atPath: proxyPath), "a full stop removes the path")
    for fd in [first, waiting] where fd >= 0 { close(fd) }

    // What a fresh dockerd would restart — moby's RestartManager.ShouldRestart.
    check(ResourceSaver.dockerdWouldRestart(policy: "always", exitCode: 0),
          "`always` restarts even a container stopped by hand")
    check(ResourceSaver.dockerdWouldRestart(policy: "on-failure", exitCode: 137),
          "`on-failure` restarts a non-zero exit (retry count resets with the daemon)")
    check(!ResourceSaver.dockerdWouldRestart(policy: "on-failure", exitCode: 0), "…not a clean exit")
    check(!ResourceSaver.dockerdWouldRestart(policy: "unless-stopped", exitCode: 0),
          "a stopped `unless-stopped` container stays stopped")
    check(!ResourceSaver.dockerdWouldRestart(policy: "no", exitCode: 1), "`no` never restarts")
    check(!ResourceSaver.dockerdWouldRestart(policy: nil, exitCode: nil), "no policy never restarts")
    check(ResourceSaver.isActive(state: "paused"), "a paused container lives in guest RAM")
    check(ResourceSaver.isActive(state: "restarting"), "a restarting container is active")
    check(!ResourceSaver.isActive(state: "exited") && !ResourceSaver.isActive(state: "created"),
          "exited and created containers hold nothing in the VM")

    // NapGate: the first client wakes the engine; the handoff carries the listener and the
    // parked client with its request bytes untouched.
    let path = FileManager.default.temporaryDirectory.path + "/vx-nap-\(getpid()).sock"
    unlink(path)
    let listener = socket(AF_UNIX, SOCK_STREAM, 0)
    let bound = UnixSocketAddress.withSockaddr(path: path) { bind(listener, $0, $1) }
    check(bound == 0 && listen(listener, 8) == 0, "test listener is up")
    _ = fcntl(listener, F_SETFL, fcntl(listener, F_GETFL, 0) | O_NONBLOCK)
    let woke = Locked(0)
    let gate = NapGate(listener: listener, socketPath: path) { woke.withLock { $0 += 1 } }
    gate.start()
    func dial() -> Int32 {
        let c = socket(AF_UNIX, SOCK_STREAM, 0)
        _ = UnixSocketAddress.withSockaddr(path: path) { connect(c, $0, $1) }
        return c
    }
    let client1 = dial()
    _ = "GET /_ping HTTP/1.1\r\n\r\n".withCString { write(client1, $0, strlen($0)) }
    let client2 = dial()
    try? await Task.sleep(for: .milliseconds(200))
    equal(woke.value, 1, "two clients wake the engine once")
    let handoff = gate.handOff()
    equal(handoff.listener, listener, "the listener handed on is the one the proxy served")
    equal(handoff.clients.count, 2, "every parked client is handed on")
    var buf = [UInt8](repeating: 0, count: 64)
    let n = handoff.clients.first.map { read($0, &buf, buf.count) } ?? -1
    check(n > 0 && String(decoding: buf[0..<max(n, 0)], as: UTF8.self).hasPrefix("GET /_ping"),
          "a parked client's request bytes wait, unread, for the new engine")
    // A client arriving after the handoff waits in the backlog of the SAME socket — no gap.
    let client3 = dial()
    let late = accept(listener, nil, nil)
    check(late >= 0, "a connect during the handoff lands in the kept listener's backlog")
    check(FileManager.default.fileExists(atPath: path), "the socket path never disappears")
    for fd in [client1, client2, client3, late] + handoff.clients { close(fd) }
    NapGate.discard(handoff, socketPath: path)
    check(!FileManager.default.fileExists(atPath: path), "discard removes the socket file")

    let closing = NapGate(listener: socket(AF_UNIX, SOCK_STREAM, 0), socketPath: path) {}
    closing.close()
    closing.close()   // idempotent

    // ResourceSaver in nap mode, against a scripted daemon (idle threshold 0 → 1 s countdown).
    final class FakeDaemonAPI: DockerClientProtocol, @unchecked Sendable {
        let list = Locked<[ContainerSummary]>([])
        let policies = Locked<[String: (String, Int)]>([:])
        let stream: AsyncStream<DockerEvent>
        let feed: AsyncStream<DockerEvent>.Continuation
        init() { (stream, feed) = AsyncStream<DockerEvent>.makeStream() }
        func containers() async throws -> [ContainerSummary] { list.value }
        func inspectContainer(_ id: String) async throws -> ContainerInspect {
            let (policy, code) = policies.value[id] ?? ("no", 0)
            return ContainerInspect(name: id, config: .init(image: "x"),
                                    hostConfig: .init(restartPolicy: .init(name: policy)),
                                    state: .init(status: "exited", exitCode: code))
        }
        func events() -> AsyncStream<DockerEvent> { stream }
        func images() async throws -> [ImageSummary] { [] }
        func volumes() async throws -> [Volume] { [] }
        func networks() async throws -> [NetworkSummary] { [] }
        func startContainer(_ id: String) async throws {}
        func stopContainer(_ id: String) async throws {}
        func restartContainer(_ id: String) async throws {}
        func pauseContainer(_ id: String) async throws {}
        func unpauseContainer(_ id: String) async throws {}
        func removeContainer(_ id: String, force: Bool) async throws {}
        func pruneContainers() async throws -> UInt64 { 0 }
        func pruneBuildCache() async throws -> UInt64 { 0 }
        func systemDiskUsage() async throws -> DiskUsage { throw DockerError.decoding("unused") }
        func systemInfo() async throws -> SystemInfo { throw DockerError.decoding("unused") }
        func pullImage(_ reference: String) -> AsyncThrowingStream<String, Error> { .init { $0.finish() } }
        func removeImage(_ id: String, force: Bool) async throws {}
        func pruneImages(all: Bool) async throws -> UInt64 { 0 }
        func removeVolume(_ name: String, force: Bool) async throws {}
        func pruneVolumes() async throws -> UInt64 { 0 }
        func stats(container id: String) -> AsyncStream<ContainerStatsSample> { .init { $0.finish() } }
        func logs(container id: String, tail: Int, since: Double?) -> AsyncStream<LogFrame> { .init { $0.finish() } }
    }
    func stopped(_ id: String) -> ContainerSummary {
        ContainerSummary(id: id, names: [id], image: "x", state: "exited", status: "Exited (0)")
    }
    func napSaver(_ api: FakeDaemonAPI, _ activity: ActivityCounter) -> (ResourceSaver, Locked<Int>) {
        let naps = Locked(0)
        let saver = ResourceSaver(manager: VMManager(), docker: api, fullMemoryBytes: 1 << 30,
                                  floorBytes: 1 << 29, idleMinutes: 0, mode: .nap, activity: activity)
        saver.onNap = { naps.withLock { $0 += 1 } }
        return (saver, naps)
    }

    // 1. Idle, a plain stopped container: naps once.
    let api1 = FakeDaemonAPI(); api1.list.value = [stopped("a")]
    let (s1, naps1) = napSaver(api1, ActivityCounter())
    s1.start()
    try? await Task.sleep(for: .milliseconds(1600))
    equal(naps1.value, 1, "an idle engine naps after the countdown")
    try? await Task.sleep(for: .milliseconds(1200))
    equal(naps1.value, 1, "…exactly once")
    s1.stop()

    // 2. A stopped `always` container vetoes the nap.
    let api2 = FakeDaemonAPI(); api2.list.value = [stopped("db")]
    api2.policies.value = ["db": ("always", 0)]
    let (s2, naps2) = napSaver(api2, ActivityCounter())
    s2.start()
    try? await Task.sleep(for: .milliseconds(1600))
    equal(naps2.value, 0, "a container dockerd would restart on boot vetoes the nap")
    s2.stop()

    // 3. An in-flight Docker-API request holds the nap off; it counts down once the work ends.
    let api3 = FakeDaemonAPI(); api3.list.value = []
    let busy = ActivityCounter()
    busy.begin()
    let (s3, naps3) = napSaver(api3, busy)
    s3.start()
    try? await Task.sleep(for: .milliseconds(1600))
    equal(naps3.value, 0, "no nap while a client is connected")
    busy.end()
    try? await Task.sleep(for: .milliseconds(1600))
    equal(naps3.value, 1, "the countdown starts when the last client leaves")
    s3.stop()

    // 3b. A declined nap is retried: rearm() counts down again instead of the saver going quiet.
    let api3b = FakeDaemonAPI(); api3b.list.value = []
    let (s3b, naps3b) = napSaver(api3b, ActivityCounter())
    s3b.start()
    try? await Task.sleep(for: .milliseconds(1600))
    equal(naps3b.value, 1, "the first countdown asks for a nap")
    s3b.rearm()   // the front end declined it
    try? await Task.sleep(for: .milliseconds(1600))
    equal(naps3b.value, 2, "after rearm() the saver asks again")
    s3b.stop()
    s3b.rearm()
    try? await Task.sleep(for: .milliseconds(1600))
    equal(naps3b.value, 2, "a stopped saver can't be revived by rearm()")

    // EngineDockerClient: resolves the engine's live client per call and forwards to it; with no
    // engine every call throws and every stream just finishes (never hangs).
    let liveAPI = FakeDaemonAPI(); liveAPI.list.value = [stopped("x1"), stopped("x2")]
    let resolves = Locked(0)
    let following = EngineDockerClient { resolves.withLock { $0 += 1 }; return liveAPI }
    equal((try? await following.containers())?.count, 2, "calls run on the resolved live client")
    equal(resolves.value, 1, "one resolve per call")
    let inspected = try? await following.inspectContainer("x1")
    equal(inspected?.name, "x1", "inspect is forwarded too")
    let gone = EngineDockerClient { nil }
    var threw = false
    do { _ = try await gone.containers() } catch is EngineDockerClient.Unavailable { threw = true } catch {}
    check(threw, "no engine: calls throw Unavailable")
    var streamed = 0
    for await _ in gone.events() { streamed += 1 }
    equal(streamed, 0, "no engine: streams finish instead of hanging")

    // 4. A paused container is not idle; events restart the countdown.
    let api4 = FakeDaemonAPI()
    api4.list.value = [ContainerSummary(id: "p", names: ["p"], image: "x", state: "paused", status: "Paused")]
    let (s4, naps4) = napSaver(api4, ActivityCounter())
    s4.start()
    try? await Task.sleep(for: .milliseconds(1600))
    equal(naps4.value, 0, "a paused container keeps the engine awake")
    api4.list.value = [stopped("p")]
    let event = try? JSONDecoder().decode(DockerEvent.self,
                                          from: Data(#"{"Type":"container","Action":"die"}"#.utf8))
    if let event { api4.feed.yield(event) }
    try? await Task.sleep(for: .milliseconds(700))
    if let event = try? JSONDecoder().decode(DockerEvent.self, from: Data(#"{"Type":"image","Action":"pull"}"#.utf8)) {
        api4.feed.yield(event)   // activity half-way through the countdown restarts it
    }
    try? await Task.sleep(for: .milliseconds(700))
    equal(naps4.value, 0, "an image event restarts the countdown")
    try? await Task.sleep(for: .milliseconds(1000))
    equal(naps4.value, 1, "…and it naps a full quiet stretch later")
    s4.stop()
}
await engineNapTests()

// MARK: Virtual Machines (Phase 1 core units)

runCoreHelpersTests()
runMachineModelTests()
await runVMManagerTests()
runHostObservationTests()
runMachineBuilderTests()
// A restore refuses a spec whose share folder is gone up front, before any device is built,
// instead of building a config one VirtioFS device short (VZ error 12, state lost); a boot of
// the same spec drops the share and goes on.
do {
    section("MachineConfigurationBuilder — restore with a missing share")
    var spec = MachineSpec.defaults(for: .linux, name: "Restore VM", hostCPUs: 8, hostMemory: 16 << 30)
    spec.rosetta = false
    let gone = FileManager.default.temporaryDirectory
        .appendingPathComponent("velox-gone-share-\(getpid())").path
    try? FileManager.default.removeItem(atPath: gone)
    spec.shares = [.init(path: gone)]
    let bundle = MachineBundle(url: FileManager.default.temporaryDirectory
        .appendingPathComponent("velox-no-bundle-\(getpid()).veloxvm"))
    do {
        _ = try MachineConfigurationBuilder.build(spec: spec, bundle: bundle, purpose: .restore)
        check(false, "restore with a missing share folder must throw")
    } catch let VeloxError.machine(message) {
        equal(message, "Shared folder missing. Can't resume.", "restore: missing share refused up front")
    } catch {
        check(false, "restore: missing share threw the wrong error: \(error)")
    }
}
runSnapshotTests()
runMachineOperationsTests()
runMachineCreationTests()
runMachineNetworksTests()
// Reservations and NICs share one MAC rule (VMConfiguration.validMAC).
equal(MachineNetwork.canonicalMAC("00:1B:63:84:45:E6"), nil,
      "reservation MAC: globally administered rejected")
equal(MachineNetwork.canonicalMAC("03:ab:cd:00:00:01"), nil, "reservation MAC: multicast rejected")
equal(MachineNetwork.canonicalMAC(" 02:AB:cd:00:00:0F "), "02:ab:cd:00:00:0f",
      "reservation MAC: local unicast canonicalized")
runEntitlementsTests()
runMachineHDRTests()
runControllerLifecycleTests()
await runRetainGateTests()
runInFlightJoinTests()
runSessionCheckpointsTests()
runMachineSettingsTests()
runDeepLinkTests()
runFDIOTests()
runNameServiceTests()
runContainerDNSTests()
runManifestRecoveryTests()

// One mechanism decides who serves the DNS port: `names.lock` (§10). The cross-process
// claim/yield/holder handover it replaced must not creep back.
section("NameService: names.lock is the only handover")
do {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../Sources").standardizedFileURL
    func source(_ rel: String) -> String {
        (try? String(contentsOf: root.appendingPathComponent(rel), encoding: .utf8)) ?? ""
    }
    let svc = source("VeloxCore/Proxy/NameService.swift")
    let app = source("VeloxApp/State/EngineController.swift")
    let cli = source("velox/main.swift")
    let runtime = source("VeloxCore/VM/EngineRuntime.swift")
    check(!svc.isEmpty && !app.isEmpty && !cli.isEmpty && !runtime.isEmpty, "sources readable")
    check(svc.contains("flock(fd, LOCK_EX | LOCK_NB)") && svc.contains("flock(fd, LOCK_EX)"),
          "start tries the lock, then one waiter blocks on it")
    check(svc.contains("lockPath: URL = Paths.namesLock"), "the lock is ~/.velox/names.lock")
    for gone in ["claimNotification", "yieldedNotification", "releasedNotification",
                 "holderQueryNotification", "holderNotification", "machinesNotification",
                 "dev.velox.names.", "ProcessExitWatch", "claim(", "releaseAndAnnounce"] {
        check(!svc.contains(gone) && !app.contains(gone) && !cli.contains(gone) && !runtime.contains(gone),
              "no `\(gone)` left")
    }
    check(svc.components(separatedBy: "DistributedNotificationCenter").count == 2,
          "only the setting-change signal is distributed")
}

// MARK: macOS install-completed marker (Install vs Start survives a relaunch)

section("macOS install-completed marker")
do {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("velox-installmark-\(UUID().uuidString)",
                                                           isDirectory: true)
    defer { try? fm.removeItem(at: dir) }
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    let bundle = MachineBundle(url: dir.appendingPathComponent("Mac.veloxvm", isDirectory: true))
    try? fm.createDirectory(at: bundle.url, withIntermediateDirectories: true)
    let fresh = MachineSpec.defaults(for: .macOS, hostCPUs: 8, hostMemory: 16 << 30)
    try? bundle.saveSpec(fresh)
    check(fresh.installCompletedAt == nil && !fresh.isInstalled, "new macOS VM: not installed")
    check(MachineSpec.defaults(for: .linux, hostCPUs: 8, hostMemory: 16 << 30).isInstalled,
          "Linux VM: always installed (its ISO is the installer)")
    // Install finished, first boot failed: only the marker is on disk.
    _ = try? bundle.updateSpec { $0.notes = "kept" }
    let marked = try? MacInstaller.markInstallCompleted(bundle: bundle)
    check(marked?.installCompletedAt != nil, "marker returned in the written spec")
    // "Relaunch": a fresh read of config.json.
    let reread = try? bundle.loadSpec()
    check(reread?.installCompletedAt != nil && reread?.firstBootedAt == nil,
          "marker persisted; never booted")
    check(reread?.isInstalled == true, "installed after relaunch despite the failed first boot")
    equal(reread?.notes, "kept", "marker write is field-wise (updateSpec)")
    let caps = MachineCapabilities(state: .stopped, installed: reread?.isInstalled ?? false)
    check(!caps.needsInstall, "capabilities: Start, not Install, after relaunch")
    check(!MachineCapabilities(state: .stopped, installed: fresh.isInstalled).start.isAllowed,
          "never-installed: Start blocked")
    check(MachineCapabilities(state: .stopped, installed: fresh.isInstalled).needsInstall,
          "never-installed: Install offered")
    // Back-compat: a config.json written before the field decodes it as nil.
    if let data = try? JSONEncoder().encode(fresh),
       var obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        obj.removeValue(forKey: "installCompletedAt")
        if let old = try? JSONSerialization.data(withJSONObject: obj),
           let decoded = try? JSONDecoder().decode(MachineSpec.self, from: old) {
            check(decoded.installCompletedAt == nil, "old config.json: no marker (decodeIfPresent)")
        } else { check(false, "old config.json decodes") }
    }
    // A booted VM is installed without the marker (pre-marker bundles).
    var booted = fresh; booted.firstBootedAt = Date()
    check(booted.isInstalled, "booted macOS VM: installed without a marker")
    // Duplicate carries the installed OS.
    check(reread?.duplicated(name: "Copy").installCompletedAt != nil, "duplicate keeps the marker")
}

// MARK: IPSW cache eviction (MacInstaller owns Paths.ipswCache)

section("MacInstaller IPSW cache")
do {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("velox-ipsw-\(UUID().uuidString)", isDirectory: true)
    MacInstaller.prepareCacheDirectory(dir)
    check((try? dir.resourceValues(forKeys: [.isExcludedFromBackupKey]))?.isExcludedFromBackup == true,
          "cache folder excluded from backups")
    func put(_ name: String, _ bytes: Int = 4096) {
        fm.createFile(atPath: dir.appendingPathComponent(name).path, contents: Data(count: bytes))
    }
    func has(_ name: String) -> Bool { fm.fileExists(atPath: dir.appendingPathComponent(name).path) }
    equal(MacInstaller.cacheOwner(of: dir.appendingPathComponent("A.ipsw.partial.validator"))?.lastPathComponent,
          "A.ipsw", "validator belongs to its image")
    equal(MacInstaller.cacheOwner(of: dir.appendingPathComponent("A.ipsw.lock")), nil, "lock files aren't cache entries")
    put("keep.ipsw"); put("old.ipsw"); put("stale.ipsw.partial"); put("stale.ipsw.partial.validator", 8)
    put("busy.ipsw.partial"); put("notes.txt")
    check(MacInstaller.cacheBytes(in: dir) >= 4 * 4096, "size counts images and partials")
    // A download in flight holds busy.ipsw's lock: eviction must leave it alone.
    let busy = Downloader.tryLock(for: dir.appendingPathComponent("busy.ipsw"))
    check(busy != nil, "test holds the busy entry's download lock")
    let freed = MacInstaller.evictCache(in: dir, keeping: dir.appendingPathComponent("keep.ipsw"))
    check(freed > 0, "eviction reports bytes freed")
    check(has("keep.ipsw"), "eviction keeps the image just verified")
    check(!has("old.ipsw"), "eviction removes an older image")
    check(!has("stale.ipsw.partial") && !has("stale.ipsw.partial.validator"), "…and a stale partial + validator")
    check(has("busy.ipsw.partial"), "…but not a partial whose download lock is held")
    check(has("notes.txt"), "…nor a file that isn't a cache entry")
    busy?.release()
    MacInstaller.evictCache(in: dir, keeping: nil)
    check(!has("keep.ipsw") && !has("busy.ipsw.partial"), "clear (keeping nil) removes every unlocked entry")
    equal(MacInstaller.cacheBytes(in: dir), 0, "cleared cache is empty")
    try? fm.removeItem(at: dir)
}

// MARK: Saved-state discard fails closed

section("MachineSnapshots.resumePlan (discard fails closed)")
do {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent("velox-discard-\(UUID().uuidString)")
    var spec = MachineSpec.defaults(for: .linux, name: "Discard VM", hostCPUs: 8, hostMemory: 16 << 30)
    spec.disks = [MachineSpec.DiskSpec(sizeBytes: MachineSpec.minimumDiskBytes(for: .linux))]
    if let bundle = try? MachineBundle.create(in: base, spec: spec) {
        try? Data("RAM".utf8).write(to: bundle.savedStateStagingURL)
        try? MachineSnapshots.commitSavedState(bundle, spec: spec)
        spec.audioOutput.toggle()   // hardware change: the state no longer fits
        // An unwritable bundle directory: the unlink fails.
        _ = chmod(bundle.url.path, 0o555)
        let plan = MachineSnapshots.resumePlan(bundle, spec: spec)
        _ = chmod(bundle.url.path, 0o755)
        if case .discardFailed = plan {
            check(true, "a mismatch whose discard fails is .discardFailed, never .discarded")
        } else {
            check(false, "a mismatch whose discard fails is .discardFailed (got \(plan))")
        }
        check(bundle.hasSavedState, "…and the state it couldn't remove is reported, not hidden")
        equal(MachineSnapshots.resumePlan(bundle, spec: spec), .discarded,
              "writable again: the mismatch is discarded")
    } else {
        check(false, "discard bundle created")
    }
    try? fm.removeItem(at: base)
}

// MARK: Saved-state fingerprint after a live ISO eject

section("MachineSnapshots.ejectingInstallMedia (Suspend after Eject)")
do {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent("velox-eject-\(UUID().uuidString)")
    var booted = MachineSpec.defaults(for: .linux, name: "Eject VM", hostCPUs: 8, hostMemory: 16 << 30)
    booted.disks = [MachineSpec.DiskSpec(sizeBytes: MachineSpec.minimumDiskBytes(for: .linux))]
    booted.installMedia = MachineSpec.InstallMedia(path: "/tmp/installer.iso", kind: .iso)
    if let bundle = try? MachineBundle.create(in: base, spec: booted) {
        // The live Eject: the disk spec and the boot's spec both lose the ISO.
        let onDisk = MachineSnapshots.ejectingInstallMedia(booted, path: "/tmp/installer.iso")
        equal(onDisk.installMedia?.attached, false, "eject marks the ISO detached")
        check(MachineSnapshots.ejectingInstallMedia(booted, path: "/other.iso") == booted,
              "a different medium leaves the spec unchanged")
        try? bundle.saveSpec(onDisk)
        let current = (try? bundle.loadSpec()) ?? onDisk
        try? Data("RAM".utf8).write(to: bundle.savedStateStagingURL)
        try? MachineSnapshots.commitSavedState(bundle, spec: onDisk)
        equal(MachineSnapshots.resumePlan(bundle, spec: current), .restore(bundle.savedStateURL),
              "state fingerprinted from the post-eject boot spec restores")
        // Regression: fingerprinting the pre-eject boot spec mismatches the disk.
        try? Data("RAM".utf8).write(to: bundle.savedStateStagingURL)
        try? MachineSnapshots.commitSavedState(bundle, spec: booted)
        equal(MachineSnapshots.resumePlan(bundle, spec: current), .discarded,
              "…the pre-eject spec's fingerprint would be discarded as stale")
    } else {
        check(false, "eject bundle created")
    }
    try? fm.removeItem(at: base)
}

// MARK: Storage.flush (absent vs failed)

section("Storage.flush")
do {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("velox-flush-\(UUID().uuidString)")
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appendingPathComponent("disk.img")
    fm.createFile(atPath: file.path, contents: Data(count: 4096))
    equal(Storage.flush(file), .flushed, "an existing file flushes")
    equal(Storage.flush(dir.appendingPathComponent("nvram")), .absent,
          "a missing file is absent, not a failure")
    check(!Storage.fullFsync(dir.appendingPathComponent("nvram")), "fullFsync stays false for it")
    // publishFile refuses to rename what it couldn't flush.
    let dest = dir.appendingPathComponent("Suspended.vzvmsave")
    check((try? Storage.publishFile(dir.appendingPathComponent("missing"), as: dest)) == nil,
          "publishFile throws when the staging file can't be flushed")
    check(!fm.fileExists(atPath: dest.path), "…and publishes nothing")
    // An existing dest is left untouched when the staging file is missing.
    fm.createFile(atPath: dest.path, contents: Data("old".utf8))
    check((try? Storage.publishFile(dir.appendingPathComponent("missing"), as: dest)) == nil,
          "publishFile throws for a missing staging file over an existing dest")
    check(fm.contents(atPath: dest.path) == Data("old".utf8), "…and leaves dest untouched")
    try? fm.removeItem(at: dest)
    try? Storage.publishFile(file, as: dest)
    check(fm.fileExists(atPath: dest.path) && !fm.fileExists(atPath: file.path),
          "a flushed staging file is published")
    try? fm.removeItem(at: dir)
}

// MARK: Checkpoint commit + revert keep the install marker

section("MachineSnapshots revert (install marker)")
do {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent("velox-revert-\(UUID().uuidString)")
    var spec = MachineSpec.defaults(for: .linux, name: "Revert VM", hostCPUs: 8, hostMemory: 16 << 30)
    spec.disks = [MachineSpec.DiskSpec(sizeBytes: MachineSpec.minimumDiskBytes(for: .linux))]
    if let bundle = try? MachineBundle.create(in: base, spec: spec),
       MachineSnapshots.canCheckpoint(bundle) {
        var cpID: String?
        if let lock = try? bundle.acquireRunLock(name: spec.name) {
            if let pending = try? MachineSnapshots.prepare(in: bundle, kind: .poweredOff, holding: lock) {
                do {
                    try pending.captureDisks()
                    cpID = try pending.commit().id
                } catch {
                    pending.abandon()
                    check(false, "poweredOff checkpoint commits (no aux/NVRAM: \(error))")
                }
            }
            lock.release()
        }
        check(cpID != nil, "a Linux checkpoint without aux storage / NVRAM commits")
        let stamp = Date(timeIntervalSince1970: 1_800_000_000)
        _ = try? bundle.updateSpec { $0.installCompletedAt = stamp }
        if let cpID, let outcome = try? MachineSnapshots.revert(in: bundle, to: cpID) {
            equal(outcome.spec.installCompletedAt, stamp,
                  "revert keeps an install marker set after the checkpoint")
            equal((try? bundle.loadSpec())?.installCompletedAt, stamp, "…on disk too")
        } else {
            check(false, "revert to the checkpoint succeeds")
        }
    } else {
        print("  (skipped: temp volume can't clone)")
    }
    try? fm.removeItem(at: base)
}

// MARK: MachineListReloads / MachineListing.comparablePath

section("MachineListReloads")
do {
    var r = MachineListReloads()
    check(r.nextRead() == nil, "nothing requested: no read owed")
    let t1 = r.request()
    let read1 = r.nextRead()
    equal(read1, t1, "a request is owed a read")
    // A second request lands while read1 is in flight (e.g. right after a create).
    let t2 = r.request()
    r.finished(read1 ?? 0)
    check(r.satisfied(t1), "the in-flight read serves the request it started after")
    check(!r.satisfied(t2), "…but not one made while it ran (the stale-coalescing bug)")
    let read2 = r.nextRead()
    equal(read2, t2, "one more read is owed")
    let t3 = r.request()   // coalesces into the next read with t2's leftovers
    r.finished(read2 ?? 0)
    check(r.satisfied(t2) && !r.satisfied(t3), "read2 serves t2 only")
    let read3 = r.nextRead()
    equal(read3, t3, "t3 gets its own read")
    r.finished(read3 ?? 0)
    check(r.satisfied(t3) && r.nextRead() == nil, "every request served, loader idles")
}

section("MachineListing.comparablePath")
do {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent("velox-listing-\(UUID().uuidString)")
    let real = base.appendingPathComponent("real", isDirectory: true)
    let link = base.appendingPathComponent("link")
    try? fm.createDirectory(at: real, withIntermediateDirectories: true)
    try? fm.createSymbolicLink(at: link, withDestinationURL: real)
    let viaLink = link.appendingPathComponent("Gone.veloxvm").path
    let manifest = MachineManifest(machines: [MachineEntry(id: "abc123", path: viaLink)])
    let rows = MachineStore.listings(manifest)
    equal(rows.first?.status, .notFound, "a missing bundle still lists")
    equal(rows.first?.comparablePath,
          Paths.comparablePath(real.appendingPathComponent("Gone.veloxvm", isDirectory: true)),
          "the row's comparable path resolves the symlinked parent, once, at load")
    try? fm.removeItem(at: base)
}

section("MachineCapabilities.install")
do {
    // A macOS VM whose install failed or was cancelled: Install, never Start.
    let fresh = MachineCapabilities(state: .stopped, installed: false)
    check(fresh.needsInstall, "not installed + off ⇒ needs install")
    check(fresh.install.isAllowed, "install allowed when not installed and off")
    equal(fresh.start.reason, "Not installed.", "start refused with nothing to boot")
    // The installer owns the VM: no second install, nothing offered in its place.
    let running = MachineCapabilities(state: .installing, installed: false)
    check(!running.needsInstall, "installing ⇒ no install offer")
    equal(running.install.reason, "Installing.", "install refused while installing")
    // Installed (every Linux VM; a macOS VM once booted or installed this run).
    let done = MachineCapabilities(state: .stopped)
    check(!done.needsInstall && !done.install.isAllowed, "installed ⇒ no install")
    check(done.start.isAllowed, "installed ⇒ start allowed")
    check(!MachineCapabilities(state: .stopped, bundleExists: false, installed: false).needsInstall,
          "a missing bundle offers no install")
    check(!MachineCapabilities(state: .stopped, lockedElsewhere: true, installed: false).install.isAllowed,
          "a bundle another app holds can't be installed into")
}

// MARK: VM quit/restore safety (source-pinned)

// The app target isn't linked into the selftest, so these pin the shape of three §14 rules in
// the source: each regressed once into a silent power cut or a lost suspended session.
section("VM quit & restore safety")
do {
    let state = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../Sources/VeloxApp/State").standardizedFileURL
    func source(_ name: String) -> String {
        (try? String(contentsOf: state.appendingPathComponent(name), encoding: .utf8)) ?? ""
    }
    let session = source("MachineSession.swift") + source("MachineSession+Checkpoints.swift")
        + source("MachineSession+Install.swift")
    let controller = source("MachineController.swift") + source("MachineController+Quit.swift")
    let usb = source("MachineUSBAttachments.swift")
    check(!session.isEmpty && !controller.isEmpty && !usb.isEmpty, "VM state sources readable")
    // 1. Save and hot-plug slots are released off main: the @MainActor session never ends
    //    one itself (a quit from a main-queue drain would wait on it until the watchdog, S8).
    if let range = session.range(of: "final class MachineSession") {
        let mainActor = session[range.upperBound...]
        for call in ["link.beginSuspend(", "link.endSuspend(", "link.endHotPlug("] {
            check(!mainActor.contains(call), "MachineSession (main) never calls \(call)…)")
        }
    } else {
        check(false, "MachineSession class found")
    }
    check(!usb.contains("defer { session.link.endHotPlug() }"),
          "passthrough attach releases its hot-plug slot on the VM queue")
    // 2. The quit waits out a hot-plug before its Suspend, and retries a busy slot.
    check(controller.contains("whenNoHotPlug"), "quit settle waits on whenNoHotPlug")
    check(controller.contains("MachineLink.hotPlugBusy"), "quit retries a Suspend refused USB busy")
    // 3. A restore failure keeps a fingerprint-matched Suspended.vzvmsave (VZ 12 included).
    check(!session.contains("restoreFailureDiscardsState"), "no restore error discards a matched state")
    check(source("MachineSteps.swift").contains("throw fromCheckpoint ? restoreError : ResumeFailedStateKept"),
          "a failed resume of Suspended.vzvmsave keeps it and fails the start")
    check(session.contains("func startFresh()"), "Start Fresh is the explicit discard")
}

// MARK: VM stop errors, failed-start lock, Secure Boot notice

section("VMManager stop outcome")
do {
    struct StopFailed: Error {}
    let failed = StopFailed()
    equal(VMManager.stopOutcome(error: nil, state: .stopped, failures: 0), .stopped,
          "a clean stop drains the waiters")
    equal(VMManager.stopOutcome(error: failed, state: .stopped, failures: 0), .stopped,
          "an error with the machine down still counts as stopped")
    for state in [VZVirtualMachine.State.running, .paused, .error, .stopping] {
        check(VMManager.stopOutcome(error: failed, state: state, failures: 0) != .stopped,
              "a failed stop with the VM \(VMManager.stateName(state)) never drains as stopped")
    }
    equal(VMManager.stopOutcome(error: failed, state: .running, failures: 0), .retry(1),
          "first failure re-attempts after 1 s")
    equal(VMManager.stopOutcome(error: failed, state: .running, failures: 2), .retry(4),
          "backoff doubles")
    equal(VMManager.stopOutcome(error: failed, state: .running, failures: VMManager.stopRetryLimit),
          .parked, "past the limit the waiters stay parked for the state observer")
}

section("Secure Boot block notice")
do {
    func blocked(linux: Bool = true, secureBoot: Bool = true, ranFor: TimeInterval? = 1.2,
                 offset: Int64? = 4096, size: Int64? = 4096) -> Bool {
        var spec = MachineSpec.defaults(for: linux ? .linux : .macOS, name: "SB", hostCPUs: 8,
                                        hostMemory: 16 << 30)
        spec.secureBoot = secureBoot
        return spec.secureBootLikelyBlocked(ranFor: ranFor, consoleOffset: offset, consoleSize: size)
    }
    check(blocked(), "Linux + Secure Boot, ended in 1.2 s, silent console ⇒ notice")
    check(blocked(size: 0), "console truncated or missing counts as silent")
    check(!blocked(size: 4097), "a console that grew ⇒ the loader ran, no notice")
    check(!blocked(ranFor: 6), "a run past the window ⇒ no notice")
    check(!blocked(ranFor: MachineSpec.secureBootBlockWindow), "the window is exclusive")
    check(!blocked(secureBoot: false), "Secure Boot off ⇒ no notice")
    check(!blocked(linux: false), "macOS guest ⇒ no notice")
    check(!blocked(ranFor: nil), "unknown start ⇒ no claim")
    check(!blocked(offset: nil), "unknown console offset ⇒ no claim")
    check(!blocked(size: nil), "unreadable console ⇒ no claim")
}

section("VM failed start & quit Force Stop confirm (source-pinned)")
do {
    let state = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../Sources/VeloxApp/State").standardizedFileURL
    func source(_ name: String) -> String {
        (try? String(contentsOf: state.appendingPathComponent(name), encoding: .utf8)) ?? ""
    }
    let session = source("MachineSession.swift")
    let controller = source("MachineController.swift") + source("MachineController+Quit.swift")
    // failStart releases run.lock only after the VM is confirmed down (§11).
    if let range = session.range(of: "private func failStart("),
       let release = session.range(of: "runLock?.release()", range: range.upperBound..<session.endIndex),
       let wait = session.range(of: "MachineSteps.waitStopped(link", range: range.upperBound..<session.endIndex) {
        check(wait.lowerBound < release.lowerBound, "failStart waits for the stop before releasing run.lock")
    } else {
        check(false, "failStart found with its stop wait and lock release")
    }
    // The quit's Force Stop answer resolves only on a confirmed stop.
    if let range = controller.range(of: "if force {"),
       let end = controller.range(of: "return\n                }", range: range.upperBound..<controller.endIndex) {
        let body = controller[range.upperBound..<end.lowerBound]
        check(body.contains("whenStopped(timeout: MachineSteps.stopConfirmWait)"),
              "Force Stop answer confirms the VM is down")
        check(!body.contains("forceStop(completion: finish)"),
              "Force Stop answer never finishes on the stop request alone")
    } else {
        check(false, "quit Force Stop answer found")
    }
    check(session.contains("noteSecureBootBlock(ranFor: ranFor, consoleOffset: consoleOffset)"),
          "vmEnded checks for a Secure Boot block")
    check(session.contains("\"Secure Boot may have blocked boot.\""), "Secure Boot notice text")
}

// MARK: MachineDNSName.canPublish

section("MachineDNSName.canPublish")
do {
    let mac = "02:00:00:aa:bb:cc"
    let net = MachineNetwork(id: "abcd1234", name: "lab", gateway: "192.168.70.1",
                             reservations: [.init(mac: mac, ip: "192.168.70.100")])
    var loads = 0
    func nets() -> [MachineNetwork] { loads += 1; return [net] }
    check(MachineDNSName.canPublish(.init(mode: .nat, macAddress: mac), networks: nets()),
          "NAT VM can be published")
    check(!MachineDNSName.canPublish(.init(mode: .bridged, bridgeInterface: "en0", macAddress: mac),
                                     networks: nets()), "bridged VM is never published")
    equal(loads, 0, "networks not read for NAT or bridged")
    check(MachineDNSName.canPublish(.init(mode: .vmnet, networkID: "abcd1234", macAddress: mac.uppercased()),
                                    networks: nets()), "vmnet VM with a reservation is published")
    check(!MachineDNSName.canPublish(.init(mode: .vmnet, networkID: "abcd1234", macAddress: "02:00:00:11:22:33"),
                                     networks: nets()), "vmnet VM without a reservation is not")
    check(!MachineDNSName.canPublish(.init(mode: .vmnet, networkID: "ffff0000", macAddress: mac),
                                     networks: nets()), "vmnet VM on an unknown network is not")
    check(!MachineDNSName.canPublish(.init(mode: .vmnet, networkID: nil, macAddress: mac),
                                     networks: nets()), "vmnet VM with no network id is not")
}

// MARK: Lease status after a resume (now baseline)

section("DHCPLeases.status with a resume-time baseline")
do {
    let mac: [UInt8] = [2, 0, 0, 0xaa, 0xbb, 0xcc]
    let now = Date().timeIntervalSince1970
    let lease = { (e: Double?) in [DHCPLease(ipAddress: "192.168.64.9", hardwareType: 1, macAddress: mac, expiry: e)] }
    equal(DHCPLeases.status(for: mac, in: lease(now + 600), baseline: now), .live("192.168.64.9"),
          "resumed: unexpired lease is live")
    equal(DHCPLeases.status(for: mac, in: lease(now - 600), baseline: now), .lastKnown("192.168.64.9"),
          "resumed: expired lease is last-known only")
    equal(DHCPLeases.status(for: mac, in: lease(nil), baseline: now), .lastKnown("192.168.64.9"),
          "resumed: lease without expiry is not live")
}

// MARK: Summary

print("\n----------------------------------------")
if failures == 0 {
    print("All self-tests passed.")
    exit(0)
} else {
    print("\(failures) self-test(s) FAILED.")
    exit(1)
}
