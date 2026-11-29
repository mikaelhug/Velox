import Foundation
import Virtualization
import VeloxCore

// Velox CLI entry point.


private func hostArch() -> String {
    #if arch(arm64)
    return "arm64"
    #else
    return "x86_64"
    #endif
}

func printUsage() {
    print("""
    Velox \(Versions.velox) — lightweight Docker engine host for macOS

    Usage:
      velox start [--bind none|docker] [--workspace <name>]
                      Boot the Linux guest engine (serial console on this terminal)
      velox status    Show host/environment info
      velox workspace Manage workspaces (see below)
      velox vm        List and open virtual machines (see below)
      velox dns status|on|off
                      Container DNS names (<name>.velox.local): show, enable, disable
      velox version   Show Velox and component versions
      velox update    Check GitHub for a newer Velox (--apply to install)
      velox help      Show this help

    Workspaces — each one is a complete, isolated engine state (its own containers,
    images, volumes, networks and build cache). Exactly one is active at a time:
      velox workspace ls                     List workspaces (* marks the active one)
      velox workspace info [<name>]          Show one workspace in detail
      velox workspace new <name> [--size N]  Create an empty workspace (N in GB)
      velox workspace clone <name> <new>     Duplicate one (instant on APFS, no extra space)
      velox workspace use <name>             Make it active (takes effect on next start)
      velox workspace rename <old> <new>     Rename one
      velox workspace resize <name> <N>      Set its maximum disk size (N in GB)
      velox workspace rm <name>              Delete one and its data, permanently
    Everything except container data is shared: the docker socket path never changes,
    so `docker` follows the active workspace with no reconfiguration.

    Virtual machines — macOS and Linux VMs run by the Velox app:
      velox vm ls                            List VMs and their state
      velox vm open <name|id>                Open a VM's window in the Velox app

    Container DNS names — <name>.velox.local resolves to a container's own IP through
    /etc/resolver/velox.local. `velox dns off` removes that file (and nothing else);
    `velox dns on` restores it (one admin prompt if the helper isn't installed yet).
    Using Cloudflare WARP? Connect WARP before Velox (or use its Traffic-only mode) and
    keep 172.16.0.0/12 and 192.168.0.0/16 excluded in WARP's Split Tunnels.

    Velox is a standard Docker engine on a unix socket. Reach it with the plain
    `docker` CLI via the `velox` Docker context (created on start):
      docker context use velox     # then: docker ps / docker run …
      docker --context velox ps    # one-off, without switching
    Or set an env var:  export DOCKER_HOST=unix://~/.velox/docker.sock
    Prefer your own command? Alias it:  alias vdocker='docker --context velox'

    --bind controls the active Docker context on start (default: none):
      none    just create/update the `velox` context; don't change the active one
      docker  switch the active context to `velox` (restored when the engine stops)

    Environment overrides:
      VELOX_KERNEL    path to guest kernel       (default ~/.velox/kernel)
      VELOX_ROOT      path to erofs root image   (default ~/.velox/root.img)
      VELOX_CMDLINE   kernel command line        (default "console=hvc0")
      VELOX_HOME      state directory            (default ~/.velox)
    """)
}

func runVersion() {
    print("Velox        v\(Versions.velox)")
    print("Kernel (OS)  \(Versions.kernelVersion)")
    print("Docker       \(Versions.dockerVersion)")
}

func runStatus() {
    print("Velox \(Versions.velox)")
    print("Host: \(ProcessInfo.processInfo.operatingSystemVersionString) (\(hostArch()))")
    print("State dir: \(Paths.root.path)")
    let config = VZVirtualMachineConfiguration()
    _ = config // proves Virtualization.framework links
    print("Virtualization.framework: linked")
    if ForwardingGuard.forwardingEnabled() == false {
        print("warning: net.inet.ip.forwarding is OFF (a VPN client likely disabled "
              + "it) — containers have no internet until a running engine restores it, "
              + "or: sudo sysctl -w net.inet.ip.forwarding=1")
    }
    #if !arch(arm64)
    print("warning: Velox targets Apple Silicon (arm64) first.")
    #endif
}

func runStart(bind: BindMode, workspaceName: String?) -> Never {
    do {
        // The CLI honors the same ~/.velox/config.json the GUI writes, so
        // resources, swap, and file shares are consistent across both front ends.
        let prefs = VeloxConfig.load()
        try Paths.ensureRoot()
        // Refuse to boot a second engine (the app or another `velox start`): two would
        // attach the same data.img read-write and corrupt it. Held for the whole process.
        try InstanceLock.acquireForProcess(at: Paths.engineLock)
        // Container DNS names: serve the one responder port for the whole process (a napping
        // engine then answers NXDOMAIN fast), or — when the app holds `names.lock` — wait for it
        // in the background. The lock and sockets die with the process; no hand-back.
        NameService.shared.start()

        // `--workspace` sets the active one persistently rather than booting it just for
        // this run: a one-shot would leave the GUI's sidebar showing a different workspace
        // than the one actually running, which is worse than an explicit switch.
        if let workspaceName {
            guard let target = try WorkspaceStore.load().workspace(named: workspaceName) else {
                throw VeloxError.workspace("No workspace named “\(workspaceName)”. "
                    + "Run `velox workspace ls` to see them.")
            }
            try WorkspaceStore.activate(id: target.id)
        }
        let manifest = try WorkspaceStore.load()
        let workspace = manifest.active
        let resources = prefs.resources(diskGiB: workspace.diskGiB)
        let dataDisk = workspace.dataDiskURL
        // A disk that's gone (drive unplugged / deleted) must fail loudly, not be silently
        // recreated empty. A missing disk for a workspace that has NEVER booted is a legit
        // first run — that distinction, not "did the user relocate it", is what tells a
        // brand-new workspace apart from a broken one.
        if workspace.firstBootedAt != nil,
           !FileManager.default.fileExists(atPath: dataDisk.path) {
            throw VeloxError.dataDiskMissing(dataDisk)
        }
        try Storage.ensureDataDisk(at: dataDisk, sizeGiB: resources.diskGiB)
        Log.info("workspace: \(workspace.name) (\(dataDisk.path))")
        // After an app update, refresh the installed guest from the (newer) bundled copy so we
        // never boot a stale ~/.velox kernel/rootfs against a new host.
        GuestInstall.refreshFromBundleIfNeeded()

        let session = CLISession(prefs: prefs, workspace: workspace, resources: resources,
                                 dataDisk: dataDisk, bind: bind)
        let manager = session.manager

        manager.onStop { error in
            session.stopPlumbing()
            exit(error == nil ? 0 : 1)
        }

        // Graceful shutdown on Ctrl-C / SIGTERM: request an ACPI power-off so
        // the guest unmounts and flushes the data disk before exiting.
        var signalSources: [DispatchSourceSignal] = []
        let interrupted = Locked(false)
        // SIGHUP and SIGQUIT too: the engine is normally attached to a terminal, so closing
        // the window (SIGHUP) used to take the default action — killing the process with no
        // guest flush and no host-route cleanup.
        for sig in [SIGINT, SIGTERM, SIGHUP, SIGQUIT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler {
                // Second Ctrl-C escalates. The disposition is SIG_IGN, so without this the
                // terminal is dead to the user for the whole flush window (up to 60 s) with
                // no way out but `kill -9` — and each extra signal would only queue another
                // graceful stop.
                if interrupted.value {
                    Log.warn("second signal — exiting now; the guest may not be flushed")
                    exit(1)
                }
                interrupted.value = true
                Log.info("signal \(sig) — flushing and stopping guest…")
                guard session.stopPlumbing() else { exit(0) }   // napped: nothing left to flush
                manager.stopGracefully { exit(0) }
            }
            source.resume()
            signalSources.append(source)
        }
        _ = signalSources // keep alive

        session.boot(handoff: nil)

        dispatchMain() // park main thread; exits via onStop handler
    } catch {
        Log.error("\(error)")
        exit(1)
    }
}

// MARK: - Workspaces

/// Whether an engine (the app, or another `velox start`) currently holds the instance lock.
/// A side-effect-free `F_GETLK` probe (`InstanceLock.isHeld`): it never takes the lock, so it
/// can't make a concurrent `velox start` fail.
func engineIsRunning() -> Bool { InstanceLock.isHeld(at: Paths.engineLock) }

/// Refuse a mutating workspace command while an engine is running.
///
/// Not merely conservative. There is no `velox stop` — a `velox start` process *is* the
/// engine and is stopped with a signal — so this process cannot restart a running one to
/// apply a switch. And the GUI holds the workspace list in memory, so a write landing
/// underneath it would be overwritten by its next save. (Correctness against genuinely
/// concurrent writers comes from the manifest lock inside `WorkspaceStore`; this is the
/// friendlier refusal that keeps users out of that situation in the first place.)
func requireStoppedEngine(_ action: String) throws {
    guard !engineIsRunning() else {
        throw VeloxError.workspace(
            "Velox is running, so it can't \(action) right now. Stop the engine first "
            + "(quit the Velox app, or press Ctrl-C in the terminal running `velox start`).")
    }
}

func workspaceNamed(_ name: String, in manifest: WorkspaceManifest) throws -> Workspace {
    guard let w = manifest.workspace(named: name) else {
        throw VeloxError.workspace("No workspace named “\(name)”. "
            + "Run `velox workspace ls` to see them.")
    }
    return w
}

/// Parse a disk size in whole GB, clamped to `Workspace`'s technical bounds, and warn when
/// it exceeds what the disk's volume can hold. Allowed anyway: the image is sparse, so the
/// size is a ceiling, not an allocation — but the guest sees I/O errors if the volume fills.
func parseDiskGiB(_ text: String, for disk: URL) throws -> Int {
    guard let n = Int(text) else {
        throw VeloxError.workspace("The size must be a whole number of GB (e.g. 64).")
    }
    let size = Workspace.clampDiskGiB(n)
    if size != n { print("Size clamped to \(size) GB (allowed: \(Workspace.minDiskGiB)–\(Workspace.maxDiskGiB)).") }
    let fits = Storage.maxDataDiskGiB(at: disk)
    if size > fits { print("warning: \(size) GB exceeds the ~\(fits) GB its volume can hold.") }
    return size
}

func runWorkspace(_ args: [String]) -> Never {
    do {
        let manifest = try WorkspaceStore.load()
        switch args.first {
        case "ls", "list", .none:
            // Allocated (not apparent) size: the images are sparse, and on APFS a clone
            // shares its blocks, so this is what the workspace actually occupies today.
            let width = max(4, manifest.workspaces.map(\.name.count).max() ?? 4)
            print("  \(pad("NAME", width))  \(pad("SIZE", 9))  MAX    LOCATION")
            for w in manifest.workspaces.sorted(by: { $0.created < $1.created }) {
                let marker = w.id == manifest.activeID ? "*" : " "
                let dir = (w.dataDiskURL.deletingLastPathComponent().path as NSString)
                    .abbreviatingWithTildeInPath
                print("\(marker) \(pad(w.name, width))  \(pad(w.allocatedDescription, 9))  "
                      + "\(pad("\(w.diskGiB)G", 6)) \(dir)")
            }

        case "info":
            let w = args.count > 1 ? try workspaceNamed(args[1], in: manifest) : manifest.active
            print("Name        \(w.name)")
            print("Active      \(w.id == manifest.activeID ? "yes" : "no")")
            print("Disk        \(w.dataDiskURL.path)")
            print("Used        \(w.allocatedDescription) of \(w.diskGiB) GB max")
            print("Created     \(w.created.formatted())")
            print("Last used   \(w.lastUsed.formatted())")
            print("First boot  \(w.firstBootedAt?.formatted() ?? "never started")")
            if w.diskExists && !Storage.dataDiskIsClean(at: w.dataDiskURL) {
                print("State       not cleanly shut down — start it once before duplicating")
            }

        case "new", "create":
            guard args.count > 1 else { throw VeloxError.workspace("Usage: velox workspace new <name> [--size N]") }
            try requireStoppedEngine("create a workspace")
            var size = manifest.active.diskGiB
            if let i = args.firstIndex(of: "--size") {
                guard i + 1 < args.count else {
                    throw VeloxError.workspace("--size needs a whole number of GB (e.g. --size 64).")
                }
                // New workspaces get the standard slot under ~/.velox, so that's the volume.
                size = try parseDiskGiB(args[i + 1], for: Paths.workspaces.appendingPathComponent("data.img"))
            }
            let created = try WorkspaceStore.create(name: args[1], diskGiB: size)
            print("Created workspace “\(created.name)” (\(size) GB max) at "
                  + "\(created.dataDiskURL.path)")
            print("Run `velox workspace use \(created.name)` to switch to it.")

        case "clone", "duplicate":
            guard args.count > 2 else { throw VeloxError.workspace("Usage: velox workspace clone <name> <new-name>") }
            try requireStoppedEngine("duplicate a workspace")
            let source = try workspaceNamed(args[1], in: manifest)
            let copy = try WorkspaceStore.clone(id: source.id, newName: args[2])
            print("Duplicated “\(source.name)” → “\(copy.name)” at \(copy.dataDiskURL.path)")

        case "use", "switch":
            guard args.count > 1 else { throw VeloxError.workspace("Usage: velox workspace use <name>") }
            try requireStoppedEngine("switch workspaces")
            let target = try workspaceNamed(args[1], in: manifest)
            try WorkspaceStore.activate(id: target.id)
            print("Active workspace is now “\(target.name)”. Start Velox to use it.")

        case "rename":
            guard args.count > 2 else { throw VeloxError.workspace("Usage: velox workspace rename <old> <new>") }
            try requireStoppedEngine("rename a workspace")
            let target = try workspaceNamed(args[1], in: manifest)
            try WorkspaceStore.rename(id: target.id, to: args[2])
            print("Renamed “\(target.name)” → “\(args[2])”")

        case "resize":
            guard args.count > 2 else { throw VeloxError.workspace("Usage: velox workspace resize <name> <N>") }
            try requireStoppedEngine("resize a workspace")
            let target = try workspaceNamed(args[1], in: manifest)
            let size = try parseDiskGiB(args[2], for: target.dataDiskURL)
            try WorkspaceStore.setDiskGiB(id: target.id, size)
            // Applied by the next boot: the host grows the sparse image, vinit resizes the
            // ext4 (online grow, or offline shrink when the used data allows it).
            print("“\(target.name)” is now \(size) GB max. Takes effect on next start.")

        case "rm", "remove", "delete":
            guard args.count > 1 else { throw VeloxError.workspace("Usage: velox workspace rm <name>") }
            try requireStoppedEngine("delete a workspace")
            let target = try workspaceNamed(args[1], in: manifest)
            // Check what would refuse the delete BEFORE asking the user to type the name.
            // `WorkspaceStore.delete` re-checks both under the manifest lock; this is only so
            // nobody is made to confirm a deletion that was never going to happen.
            guard manifest.workspaces.count > 1 else {
                throw VeloxError.workspace(
                    "“\(target.name)” is the only workspace — Velox needs at least one.")
            }
            guard manifest.activeID != target.id else {
                throw VeloxError.workspace("“\(target.name)” is the active workspace. "
                    + "Switch to another one first: velox workspace use <other>")
            }
            // Deleting a workspace destroys its containers, images and volumes with no way
            // back, so make the user type the name rather than accept a bare `-f`.
            print("This permanently deletes “\(target.name)” and everything in it "
                  + "(\(target.allocatedDescription) at \(target.dataDiskURL.path)).")
            print("Type the workspace name to confirm: ", terminator: "")
            let typed = readLine()?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard Workspace.normalized(typed) == Workspace.normalized(target.name) else {
                print("Not deleted.")
                exit(1)
            }
            try WorkspaceStore.delete(id: target.id)
            print("Deleted “\(target.name)”.")

        default:
            Log.error("unknown workspace command: \(args[0])")
            printUsage()
            exit(2)
        }
        exit(0)
    } catch {
        Log.error("\(error)")
        exit(1)
    }
}

// MARK: - Virtual machines

/// What `velox vm ls` shows in its STATE column. Read-only: nothing here keeps a lock,
/// starts a VM or touches a disk.
///
/// - `running`: a VZ process has a file open inside the bundle (`VMProcessProbe`, the same
///   owner classification the GUI uses, so a VM run by any Velox process counts).
/// - `busy`: the run lock is held but no VZ process is up (starting or stopping).
/// - `suspended`: a saved state is on disk.
func machineState(_ listing: MachineListing, running: Set<String>) -> String {
    switch listing.status {
    case .notFound: return "not found"
    case .unreadable: return "unreadable"
    case .mismatched: return "mismatched"
    case .ok:
        let bundle = listing.bundle
        if running.contains(listing.comparablePath) { return "running" }
        if bundle.isRunLocked { return "busy" }
        if bundle.hasSavedState { return "suspended" }
        return "stopped"
    }
}

/// Bundle paths (as `Paths.comparablePath`, since libproc reports resolved paths) of every
/// Velox VM a VZ process has open right now. One probe pass per command: the CLI takes a
/// snapshot, it never watches (§8).
func runningMachineBundles() -> Set<String> {
    var out = Set<String>()
    for process in VMProcessProbe.discover() {
        if case .veloxMachine(let path) = process.owner {
            out.insert(Paths.comparablePath(URL(fileURLWithPath: path, isDirectory: true)))
        }
    }
    return out
}

/// Resolve a VM by exact id first, then by case-insensitive name. Two VMs may share a name
/// (names are labels, ids are identity), so an ambiguous name asks for the id.
func machineListing(_ query: String, in listings: [MachineListing]) throws -> MachineListing {
    let key = query.lowercased()
    if let hit = listings.first(where: { $0.id == key }) { return hit }
    let named = listings.filter { ($0.spec?.name ?? "").lowercased() == key }
    if named.count == 1 { return named[0] }
    if named.count > 1 {
        throw VeloxError.machine("Several VMs are named “\(query)”: "
            + named.map(\.id).joined(separator: ", ") + ". Use the id.")
    }
    throw VeloxError.machine("No VM named “\(query)”. Run `velox vm ls` to see them.")
}

private func pad(_ s: String, _ n: Int) -> String {
    s.padding(toLength: max(n, s.count), withPad: " ", startingAt: 0)
}

func runMachines(_ args: [String]) -> Never {
    do {
        let listings = MachineStore.listings(try MachineStore.load())
        switch args.first {
        case "ls", "list", .none:
            guard !listings.isEmpty else {
                print("No VMs. Create one in the Velox app.")
                exit(0)
            }
            let running = runningMachineBundles()
            let names = listings.map { $0.spec?.name ?? "—" }
            let width = max(4, names.map(\.count).max() ?? 4)
            // `<vm>.vm.velox.local`, only when the resolver names our responder and the app is
            // running: VM names are served only by the app's `names.lock` holder (§14), never by
            // a `velox start`. The CLI can't see who holds the lock, so the footnote says so.
            // Ranked over every listing (as the app publishes), shown only where a NIC can
            // ever be published (`MachineDNSName.canPublish`).
            var hosts: [String: String] = [:]
            if VeloxConfig.load().containerDNSNames
                && ResolverPlan.fileState() == .matches && Updater.appIsRunning() {
                let all = MachineDNSName.hostnames(listings.compactMap { l in l.spec.map { (l.id, $0.name) } })
                var networks: [MachineNetwork]?
                for l in listings {
                    guard let nic = l.spec?.network, let host = all[l.id.lowercased()],
                          MachineDNSName.canPublish(nic, networks: {
                              if networks == nil { networks = (try? MachineNetworkStore.load())?.networks ?? [] }
                              return networks!
                          }()) else { continue }
                    hosts[l.id.lowercased()] = host
                }
            }
            let dnsWidth = hosts.isEmpty ? 0 : max(3, hosts.values.map(\.count).max() ?? 3)
            let dnsHeader = hosts.isEmpty ? "" : "\(pad("DNS", dnsWidth))  "
            print("\(pad("ID", 8))  \(pad("NAME", width))  \(pad("OS", 5))  "
                  + "\(pad("STATE", 10))  CPU  \(pad("MEMORY", 7))  \(dnsHeader)PATH")
            for (listing, name) in zip(listings, names) {
                let spec = listing.spec
                let os = spec?.guest.displayName ?? "—"
                let cpu = spec.map { "\($0.cpuCount)" } ?? "—"
                let mem = spec.map { Storage.formatBytes(Int64($0.memoryBytes)) } ?? "—"
                let path = (listing.entry.path as NSString).abbreviatingWithTildeInPath
                print("\(pad(listing.id, 8))  \(pad(name, width))  \(pad(os, 5))  "
                      + "\(pad(machineState(listing, running: running), 10))  "
                      + "\(pad(cpu, 3))  \(pad(mem, 7))  "
                      + (hosts.isEmpty ? "" : "\(pad(hosts[listing.id.lowercased()] ?? "—", dnsWidth))  ")
                      + path)
            }
            if !hosts.isEmpty {
                print("DNS names resolve while the Velox app serves *.\(NamedAccess.domain) "
                      + "(not while a `velox start` does).")
            }

        case "open":
            guard args.count > 1 else { throw VeloxError.machine("Usage: velox vm open <name|id>") }
            let target = try machineListing(args[1], in: listings)
            guard let link = MachineDeepLink.open(target.id).url else {
                throw VeloxError.machine("Invalid VM id “\(target.id)”.")
            }
            // LaunchServices routes the link to the Velox app (launching it if needed). The
            // app owns the VM and its window; the CLI never boots a VM itself.
            let open = Process()
            open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            open.arguments = [link.absoluteString]
            try open.run()
            open.waitUntilExit()
            guard open.terminationStatus == 0 else {
                throw VeloxError.machine("Couldn't open \(link.absoluteString). "
                    + "Is the Velox app installed?")
            }

        default:
            Log.error("unknown vm command: \(args[0])")
            printUsage()
            exit(2)
        }
        exit(0)
    } catch {
        Log.error("\(error)")
        exit(1)
    }
}

// MARK: - Container DNS names

/// Whether something answers DNS on the fixed named-access port: one `velox.local` SOA query
/// over loopback UDP, 300 ms. Read-only — a snapshot for `velox dns status`, never a watch (§8).
func dnsResponderAnswers(port: UInt16 = NamedAccess.dnsPort) -> Bool {
    let s = socket(AF_INET, SOCK_DGRAM, 0)
    guard s >= 0 else { return false }
    defer { close(s) }
    var tv = timeval(tv_sec: 0, tv_usec: 300_000)
    setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    let query = NameDNSResponder.query(name: NamedAccess.domain, qtype: 6, id: 0x5645) // SOA
    let sent = withUnsafePointer(to: &addr) { p in
        p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            sendto(s, query, query.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard sent == query.count else { return false }
    var reply = [UInt8](repeating: 0, count: 512)
    let n = recv(s, &reply, reply.count, 0)
    return n >= 12 && reply[0] == 0x56 && reply[1] == 0x45
}

/// Persist the setting, then carry it out through the same path the engine and Settings use
/// (`PortHelperManager.applyResolver`). Blocking: the CLI has nothing else to do meanwhile.
func applyContainerDNS(_ enabled: Bool) -> Bool {
    let done = DispatchSemaphore(value: 0)
    let ok = Locked(false)
    Task.detached {
        ok.value = await PortHelperManager().applyResolver(enabled: enabled)
        done.signal()
    }
    done.wait()
    return ok.value
}

func runDNS(_ args: [String]) -> Never {
    do {
        switch args.first {
        case "status", .none:
            let prefs = VeloxConfig.load()
            let file: String
            switch ResolverPlan.fileState() {
            case .matches: file = "installed (127.0.0.1:\(NamedAccess.dnsPort))"
            case .stale: file = "present, points elsewhere"
            case .absent: file = "absent"
            }
            print("Container DNS names  \(prefs.containerDNSNames ? "on" : "off")")
            print("Resolver file        \(file)  \(ResolverPlan.filePath)")
            print("Responder            \(dnsResponderAnswers() ? "answering" : "not answering")"
                  + " on 127.0.0.1:\(NamedAccess.dnsPort)")
            print("Helper               \(PortHelperState.isInstalled ? "installed" : "not installed")")
            switch ResolverPlan.current(enabled: prefs.containerDNSNames) {
            case .none: break
            case .write: print("Run `velox dns on` to restore the resolver file.")
            case .remove: print("Run `velox dns off` to remove the resolver file.")
            }

        case "on", "enable":
            var prefs = try loadConfigForDNSWrite()
            prefs.containerDNSNames = true
            try prefs.save()
            // An open app adopts the value at once, so its next config save keeps it (the
            // apply below can wait seconds on an admin prompt) ...
            NameService.postSettingChanged(adoptOnly: true)
            // ... and re-applies only once this apply has finished, success or not: before
            // then it would race a second install/admin prompt (the apply chain is
            // per-process). After it, the app's plan is `.none`.
            // An explicit request: it may offer the admin prompt again after a decline.
            PortHelperManager.clearDecline()
            let applied = applyContainerDNS(true)
            NameService.postSettingChanged()   // an open app re-applies
            guard applied else {
                Log.error("couldn't write \(ResolverPlan.filePath) (helper not installed or "
                          + "declined). The setting is saved; Velox retries on next start.")
                exit(1)
            }
            print("Container DNS names on: *.\(NamedAccess.domain) resolves via Velox.")

        case "off", "disable":
            var prefs = try loadConfigForDNSWrite()
            prefs.containerDNSNames = false
            try prefs.save()
            NameService.postSettingChanged(adoptOnly: true)   // see `on`
            let applied = applyContainerDNS(false)   // before the re-apply notification
            NameService.postSettingChanged()   // an open app re-applies
            guard applied else {
                Log.error("couldn't remove \(ResolverPlan.filePath) (helper not reachable). "
                          + "The setting is saved.")
                exit(1)
            }
            print("Container DNS names off: \(ResolverPlan.filePath) removed.")

        default:
            Log.error("unknown dns command: \(args[0])")
            printUsage()
            exit(2)
        }
        exit(0)
    } catch {
        Log.error("\(error)")
        exit(1)
    }
}

/// The config `velox dns on|off` read-modify-writes, or exit(1) without saving.
///
/// `VeloxConfig.load()` turns an undecodable file into `.default`, so a save through it would
/// write every default back — CPU/RAM, file shares, `publishHostIP`, and the §11
/// `dataDirectory`/`diskGiB` mirrors. Refuse instead; an absent file is a genuine first run.
func loadConfigForDNSWrite() throws -> VeloxConfig {
    do {
        return try VeloxConfig.loadStrict() ?? .default
    } catch {
        Log.error("\(Paths.config.path) exists but can't be read (\(error.localizedDescription)). "
                  + "Not saving, so your other settings are kept. Fix or remove the file and retry.")
        exit(1)
    }
}

// MARK: - Dispatch

func parseBind(_ args: [String]) -> BindMode {
    if let i = args.firstIndex(of: "--bind"), i + 1 < args.count,
       let mode = BindMode(rawValue: args[i + 1].lowercased()) {
        return mode
    }
    return .none
}

/// `--workspace <name>` for `velox start`.
func parseWorkspace(_ args: [String]) -> String? {
    guard let i = args.firstIndex(of: "--workspace"), i + 1 < args.count else { return nil }
    return args[i + 1]
}

// Ignore SIGPIPE: writing to a socket whose peer has closed must surface as an
// EPIPE error, not terminate the process. Essential for the proxy/relay/watcher.
signal(SIGPIPE, SIG_IGN)

let arguments = Array(CommandLine.arguments.dropFirst())
switch arguments.first {
case "start":
    runStart(bind: parseBind(arguments), workspaceName: parseWorkspace(arguments))
case "status":
    runStatus()
case "workspace", "workspaces", "ws":
    runWorkspace(Array(arguments.dropFirst()))
case "vm", "vms", "machine", "machines":
    runMachines(Array(arguments.dropFirst()))
case "dns":
    runDNS(Array(arguments.dropFirst()))
case "version", "--version", "-v":
    runVersion()
case "update":
    Updater.check(apply: arguments.contains("--apply"))
case "help", "-h", "--help":
    printUsage()
case .none:
    printUsage()
default:
    Log.error("unknown command: \(arguments[0])")
    printUsage()
    exit(2)
}
