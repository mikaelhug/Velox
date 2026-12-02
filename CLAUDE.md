# Velox — Project Conventions

Velox is a lightweight, open-source Docker Desktop / OrbStack alternative for macOS.

## North Star — the main objective

Be **as lean, efficient, fast, and small-footprint as possible**, and on every
metric that matters — startup time, RAM, CPU, disk footprint, network throughput,
filesystem I/O — **beat Docker Desktop and OrbStack where it's possible, and be at
least on par otherwise.** Every decision in this repo serves that goal. The five
pillars that deliver it:

1. **Apple's kernel networking (VZNAT).** The container datapath is Apple's
   in-kernel NAT — the fastest networking path on `Virtualization.framework`
   (measured ~14 Gbit/s down / ~80 Gbit/s up, beating Docker Desktop). **No
   userspace netstack:** a host-side `PortForwarder` maps published ports to the
   host address in `VeloxConfig.publishHostIP` — **`0.0.0.0` by default, matching
   Docker's own default**, so a published port is reachable from other machines
   (`"127.0.0.1"` restores host-only; see `PublishBind`). Per-container
   `-p <hostIP>:…` works too: vinit sets `ip_nonlocal_bind` in the guest's root netns so
   dockerd accepts the Mac address and reports it back, the host binds exactly that address
   (`PublishedPort.resolveHostIP`; conflicting addresses on one port fail closed to loopback),
   and every relay path dials the container endpoint directly (`PublishedEndpoints`), since
   docker-proxy then listens on that non-local address, not 127.0.0.1. The cost of
   `ip_nonlocal_bind`: an address the Mac doesn't have is accepted by `docker run` (Docker
   would refuse it), so the failure surfaces at the host bind — a named warning
   (`PublishBind.bindFailure`) plus the port's bind-issue badge — never silently. IPv4 only;
   an IPv6 host address fails closed to loopback. dockerd
   `--host-gateway-ip` wires `host.docker.internal`.
   (Truly *beating* VZNAT on raw throughput would need a custom hypervisor —
   OrbStack's moat, out of scope; VZNAT keeps us on-par-or-better within VZ.)
   **Direct named access** (`<name>.velox.local` → the container's *real* IP, any
   protocol — OrbStack-style, no `-p`) is **pure DNS + routing, never a proxy or
   netstack**: one app-level `NameService` owns the loopback DNS responder
   (`NameDNSResponder`, reached via `/etc/resolver/velox.local`) and the `NameRegistry`
   (per-source maps: `.engine` from `DockerEventsWatcher`, `.machines` from the VM layer →
   `<vm>.vm.velox.local`). **Which process serves the port is decided by ONE lock,
   `~/.velox/names.lock`** (`Paths.namesLock`, `flock` like `engine.lock`): `NameService.start()`
   binds if it gets the lock, else one background thread blocks in `flock(LOCK_EX)` and binds
   when the kernel hands it over (the holder stopped, quit, or was SIGKILLed — an event, §8).
   The app starts it at launch and keeps it for its lifetime (its VMs + its engine's
   containers); a CLI-only `velox start` does the same for its engine. No cross-process
   handover protocol, no name maps posted between processes — don't re-add one (§10).
   **Accepted limitation:** only the lock holder's registry answers, so while the app runs a
   `velox start` engine's containers don't resolve (and while a `velox start` holds it, the
   app's VMs don't) until the holder quits. `<x>.vm.velox.local` falls back to a container `<x>.vm`
   when no VM has that name (compose project `vm`); `velox dns on|off` notifies the app to re-read the setting, and every
   resolver apply in a process is serialized (`PortHelperManager.applyResolver`) — so in the
   serving process a stopped or napping engine answers a fast NXDOMAIN. Apex `velox.local` is NOERROR (SOA/NODATA),
   out-of-zone is REFUSED, and a well-formed query is never dropped. The resolver file is
   optional: `VeloxConfig.containerDNSNames` (Settings, `velox dns on|off`) writes or removes it
   through the one `PortHelperManager.setResolver` path, decided by `ResolverPlan`; off touches
   nothing else (routes, ports, forwarding guard, VMs) — it is the escape hatch for VPNs that
   take over DNS (Cloudflare WARP; README has the Split-Tunnel guidance). Don't change the
   domain, port or resolver-file format. A porthelper-installed host route
   (`NamedAccessRouter`) carries the Mac to the container subnet over VZNAT; and `vinit`
   adds one `nft` allow for the gateway IP in **both** dockerd-29 host→container drop
   chains (`filter-FORWARD` *and* `raw-PREROUTING`), re-asserted event-driven: the
   dockerd supervisor signals on respawn, and a guest-local docker `/events` network
   informer signals on endpoint changes (dockerd rewrites `raw-PREROUTING`'s
   per-container drops on every `docker run`, flushing the allow — measured).
   No entitlement, no ongoing root (one-time grant only — folded into the porthelper).
   Don't replace this with a reverse proxy or re-add `trusted_host_interfaces` (it doesn't
   apply to `docker0`).
2. **A 100% Swift host.** The whole supervisor — VM lifecycle, Docker-API VSOCK
   proxy, port forwarding, clock sync, the SwiftUI GUI — is pure Swift on
   `Virtualization.framework`. **No Go, no host-side Rust, no helper daemons** — with
   **one sanctioned exception**: `velox-porthelper`, a tiny root LaunchDaemon (still
   Swift, `Sources/velox-porthelper/`) that exists *only* for the things macOS gives
   an unprivileged process no other way to do, all **control-plane**: (a) bind a
   port `<1024` — loopback, or all interfaces when the request carries the explicit `any`
   argument, so a published `-p 22:22`/`-p 80:80` is reachable off-box like Docker's
   default — and pass the listening socket fd back over a unix socket, (b) add/remove
   a host route to a container subnet (for direct **named-container access** — `<name>.velox.local`
   → the container's real IP), and (c) restore `net.inet.ip.forwarding=1` — **restore-only,
   it can never switch forwarding off**. (c) exists because some VPN clients (measured:
   the OpenVPN-based AWS VPN Client) zero that sysctl on connect, killing the entire
   vmnet NAT datapath for every container while the routing table stays clean; the
   `ForwardingGuard` (event-driven: NWPathMonitor push → unprivileged sysctl re-read →
   helper restore) heals it instantly, no engine restart. A VPN merely holding the
   default route — e.g. full-tunnel WireGuard — does NOT break vmnet and needs no
   handling (measured); don't add default-route-based VPN gates. It never touches
   connection data, so **root stays out of the datapath**. It is installed on first use with a single admin prompt (no Developer ID ⇒ no
   `SMAppService`; a manual `osascript`-authorized LaunchDaemon install — it does **not** write
   `/etc/resolver/velox.local`: that file is optional and written or removed only through
   `PortHelperManager.applyResolver`, i.e. the "Container DNS names" setting), and the host degrades gracefully (skip privileged ports / no
   named access) if the user declines. Keep it minimal: this is the *only* privileged component,
   nothing else may grow a daemon, and any new helper command must stay control-plane (route/port
   setup, never connection bytes). See `Sources/VeloxCore/Proxy/PortHelper.swift`.
3. **Rust only for the tiny guest `vinit`.** One static-musl Rust binary is the
   guest's PID 1 and entire userland orchestration. Lean and fast by design.
4. **A custom kernel, as lean as possible.** Built from kernel.org source —
   `tinyconfig` + a curated fragment, only what the VM needs, nothing else. Where a
   guest component must be faster or smaller, add a focused high-performance Rust
   piece (like `vinit`) rather than pull in heavyweight userland.
5. **Native-first; if we must build our own, it's Rust.** Prefer a capability that
   `dockerd` (or the kernel) already provides natively over adding another userland
   package — and over rolling our own. Example: dockerd 29's **native nftables
   firewall backend** (`--firewall-backend=nftables`, drives `nft` in-kernel)
   replaces shelling out to the `iptables-nft` compat binary, so the
   `iptables`/`ip6tables` packages are **dropped** from the guest. Only when no
   native option exists and we genuinely must build one do we write it — and then in
   **Rust** (like `vinit`), never Go, never a heavyweight dependency. Fewer packages
   and fewer bespoke components = leaner, faster, smaller.

Concretely: the host supervisor is 100% Swift driving `Virtualization.framework`;
the guest is a minimal custom Linux image (from-source kernel + a compressed `erofs`
rootfs of static binaries — **no LinuxKit, no initramfs**, see §7) running stock
`dockerd`. See `README.md` for status.

The following conventions are **binding** — keep them true in all future work.

> **Releasing is opt-in for humans and the agent, never automatic — with ONE
> exception: the `version-watch` CI pipeline.** Do **not** ship a release on your own
> (you, the agent, or a human by hand): no `VELOX_VERSION` bump in `versions.env`, no
> `release: vX.Y.Z` commit, and above all no `vX.Y.Z` tag or tag push — a `v*` tag push
> triggers the CI release that the updater serves to users. Implement and commit
> requested fixes as normal, but **cut a release only when the user explicitly asks for
> it** ("ship it", "release vX", "tag it"). When in doubt, leave it untagged and ask.
> The sole sanctioned automatic path is `.github/workflows/version-watch.yml`, which
> auto-bumps upstream pins and, on green compile validation, auto-merges and tags a
> release **from CI itself** — see §9. That machine is allowed to; you are not.
>
> **Pre-release gate:** the North Star is comparative, so before a *human-cut* release,
> or any change to datapath/kernel/disk/engine **code**, re-run the benchmark scorecard
> (**`docs/bench/run.sh all`** — the quick ~12 min single round) and check it against
> `docs/benchmarks.md` — a regression vs Docker Desktop is a release blocker, not a footnote.
> Single-shot numbers are noisy: treat a delta smaller than the spreads published in the
> latest `docs/bench/REPORT-*.md` as noise, and re-run the metric before calling it a
> regression. `run.sh` has no default subcommand — name the cadence you want.
>
> **The full head-to-head (`docs/bench/run.sh campaign`, ~4 h) is ANNUAL, not per release.**
> It takes a peer — `BENCH_PEER=dd` (default), `BENCH_PEER=orbstack`, or `BENCH_PEER=all` (all
> three in one order-rotated campaign, ~6 h, `results-3way.csv`) — because the North Star names
> both; the OrbStack run writes `results-orbstack.csv` and `REPORT-<date>-orbstack.md`.
> It bounces both applications repeatedly, needs the Mac to itself and AC power, and produces
> a dated `docs/bench/REPORT-<date>.md`. Run it once a year, when a Docker Desktop major
> lands, or before putting a new performance claim on the README or website — and when you
> do, every number in `README.md`, `docs/benchmarks.md`, `docs/benchmarks.html` and
> `docs/index.html` gets refreshed from it in the same commit, since those four are
> hand-maintained and have drifted apart before. Never publish a number the current report
> doesn't contain. On a `DOCKER_VERSION` major bump,
> also walk the checklist comment above it in `versions.env` (named-access nft chains).
> **The automated `version-watch` releases cannot run this gate** — GitHub CI can't boot
> the VM (no nested Virtualization.framework) or run `docs/bench/run.sh` — so for those
> the benchmark is a **post-release advisory** check with a `rollback.yml` recovery path,
> not a blocker. Keep it a hard blocker for everything else.

## 1. User-facing CLI is the stock `docker`, via a Docker **context**

Velox is "as original as possible": it ships **no wrapper command**. Users drive
it with the plain `docker` CLI, pointed at Velox's socket through a Docker
**context** named `velox` — exactly how Docker Desktop binds its own CLI (the
`desktop-linux` context). This coexists with any other Docker install with no
root and no `/var/run` conflict (like Colima).

- `velox start` creates/updates the `velox` context (`docker context create velox
  --docker host=unix://~/.velox/docker.sock`). Users then run:
  `docker context use velox` (persistent) or `docker --context velox ps` (one-off).
- Examples shown to users use plain `docker`: `docker ps -a`, `docker run …`.
  An env var works too: `export DOCKER_HOST=unix://~/.velox/docker.sock`.
- Want a distinct command? That's a user-side **alias**, not something Velox
  ships: `alias vdocker='docker --context velox'` in `~/.zshrc`.
- Velox never *auto*-hijacks the active `docker` context, but the user may opt in
  at launch: `velox start --bind none|docker`. `--bind docker` switches the active
  context to `velox` and restores the previous one on stop. Default is `none`
  (just create the context; don't change the active one). See `CLIBinding.swift`.
- Internal API/socket naming stays "docker" (it *is* the Docker API):
  `~/.velox/docker.sock`, `DockerSocketProxy`, etc.

## 2. All version numbers live in ONE place: `versions.env`

`versions.env` (repo root) is the single source of truth for **every** version:
Velox's own version, the guest kernel ("OS version"), the Docker Engine static
release shipped in the guest, and the build-stage toolchain images (Rust + Alpine
only — **no Go**, per pillar #2). Nothing else may hard-code a version.

- Swift reads versions via `Sources/VeloxCore/Support/Versions.swift`, which is
  **generated** from `versions.env` by `Scripts/gen-versions.sh` (run by
  `Scripts/build.sh`). Never hand-edit `Versions.swift`.
- The guest image is **built**, not templated: `Scripts/make-guest.sh` sources
  `versions.env` and passes its values to `guest/rootfs/Dockerfile` as Docker
  build-args (`DOCKER_VERSION`, `RUST_BUILD_IMAGE`, `ALPINE_IMAGE`). There is no
  generated guest spec file (no `velox.yml`/`velox.yml.tmpl` — see §7).
- Updating Velox to newer components = editing `versions.env` only.

## 3. Built-in updater pointing at GitHub releases

Velox ships an updater so a future UI "Update" button (and the CLI today) can
pull a newer build. It is backed by `velox update`:

- `velox update` checks `https://api.github.com/repos/<VELOX_GITHUB_REPO>/releases/latest`
  (repo set in `versions.env`) and reports whether a newer version exists.
- `velox update --apply` downloads and installs the new release.
- Any UI added later must wire its "Update" button to this same code path
  (`Updater` in `Sources/VeloxCore/Support/Updater.swift`) — do not fork the logic.
- **Raising the minimum macOS is a two-release sequence** (step-by-step runbook: `docs/RELEASING.md`). The updater refuses a bundle whose
  `LSMinimumSystemVersion` the running Mac can't meet (`Updater.meetsMinimumSystem`). That
  refusal must already be in a **published** release before any release that raises
  `LSMinimumSystemVersion` (`Scripts/build-app.sh`) or `Package.swift`'s platform: an older
  client's updater has no OS check and would install an app that can't launch. Ship the check
  first (own commit, own release), then the bump. Note version-watch (§9) tags `main` weekly,
  so a bump merged to `main` ships within a week whether or not a human cuts a release.
  **Enforced by `Scripts/check-min-os-order.sh`**, run fail-closed in `release.yml` (job
  `min-os-order`, which every build/publish job needs; compares against the previous `v*`
  tag, not the one being released) and in `version-watch.yml` before the tag/fast-forward:
  it fails when either minimum is raised and that base tag's `Updater.swift` lacks
  `meetsMinimumSystem`, and on a shallow clone or missing tag (checkouts use `fetch-depth: 0`).
  Run it locally with `bash Scripts/check-min-os-order.sh` before merging such a change.
  **The sequence does not protect a client that skips the intermediate release.** The updater
  fetches `releases/latest` only, so a client still on a pre-check build (e.g. v1.13.0) that
  first updates after the bump goes straight to the raised-minimum release, and its old
  `Updater` installs any `.zip` with no OS check: on an older Mac that is an app that can't
  launch. The script only proves the check is *published*, not that clients have *taken* it.
  So leave a real gap (weeks, not the next weekly tag) between the check's release and the
  bump, and say in the bump's release notes that a Mac below the new minimum must stay on the
  previous version. Clients that skip the whole gap are not protected; nothing can fix that
  from the new side.

## 4. Custom kernel built from kernel.org source (for VirtioFS / Rosetta)

Apple's Virtualization.framework shares files only via **VirtioFS** and boots a
raw, uncompressed `arch/arm64/boot/Image` (no EFI-zboot stub). So — like Docker
Desktop and OrbStack — Velox builds its **own** bare, fast arm64 kernel straight
from kernel.org source (`Scripts/build-kernel.sh`), under full config control:
`make tinyconfig` + a curated VM fragment (`guest/kernel/velox.fragment`) +
`olddefconfig`, with `CONFIG_VIRTIO_FS`, `CONFIG_VIRTIO_VSOCKETS`, `BINFMT_MISC`,
all cgroup/netfilter container prereqs, etc. built-in (monolithic, no modules).

- The build runs **Linux-to-Linux native** inside a `--platform linux/arm64`
  container, on a Docker **named volume** — never the host APFS (case-insensitive
  collisions + slow bind mounts). Only the final `Image` is copied back to
  `Assets/velox-vmlinux` (and `~/.velox/kernel`).
- **Source patches are the exception, not the norm.** `guest/kernel/patches/*.sh` are applied
  in the tree before config (`build-kernel.sh`). Each checks its anchors and **fails the build**
  if upstream moved the code, so a version-watch kernel bump can never ship a patch silently
  dropped. Today there is exactly one — `10-virtiofs-fast.sh`, enabled by
  `virtiofs.velox_fast=1` on the cmdline — which stops the guest sending FLUSH,
  `security.capability` GETXATTR and chown round trips that Apple's VirtioFS server answers but
  ignores (small-file bind-mount untar 2.45 → 1.67 s). Prefer a fragment option or a cmdline
  knob; add a patch only for a measured win nothing else can deliver, and keep it tiny.
- The kernel version + SHA-256 are pinned in `versions.env`
  (`KERNEL_ORG_VERSION`/`KERNEL_ORG_SHA256`; the kernel.org `v<MAJOR>.x` dir is
  derived from the version). No LinuxKit.
- `Scripts/make-guest.sh` builds **only the erofs root userspace** (no LinuxKit,
  no initramfs); the kernel comes from `Assets/velox-vmlinux`. Both VirtioFS `-v`
  mounts and Rosetta x86 depend on this kernel — don't switch to a stock kernel
  expecting them to work.

## 5. dockerd uses the containerd image store ONLY

dockerd runs with `--feature=containerd-snapshotter=true` (set in vinit's dockerd
launch, `guest/vinit/src/main.rs`) — the containerd image store (overlayfs
snapshotter) is the **only** store, no
classic `overlay2` graph driver. This gives Docker-Desktop parity: native
multi-platform images, attestations/SBOM, and Wasm. Don't re-add `--storage-driver`.

## 6. Guest clock comes from the host (`velox.epoch`)

Apple VZ exposes no RTC, so the guest would boot at 1970 and break registry TLS.
`VMConfiguration.build()` stamps `velox.epoch=<unixtime>` on the kernel cmdline; the
init step (with `CAP_SYS_TIME`) sets the VM clock from it before anything else.
This is host-authoritative time injection (no NTP daemon) — keep it that way.

The same channel also corrects drift: there is no RTC to advance while the Mac
sleeps, so a resumed guest is behind by the sleep duration (enough to break TLS).
The host (`ClockSync`) re-pushes the current epoch to the guest's clock VSOCK port
(`VsockPort.clock`, 2377) at start, on `NSWorkspace.didWake`, and on a slow timer;
vinit re-sets the clock only on large drift. Still host-authoritative, still no NTP.

## 7. NO LinuxKit, NO dind image — the guest is a minimal custom rootfs

Velox is **not** a LinuxKit appliance. Beating OrbStack (and therefore beating
Docker Desktop by a mile) on RAM, boot time, and footprint is a primary goal, and
LinuxKit's "every component is a baked-in OCI image" model is the opposite of lean.
The binding architecture:

- **Host supervisor: 100% Swift** driving `Virtualization.framework`. Keep it that way.
- **Kernel:** built from kernel.org source (convention #4) — already not LinuxKit.
- **Guest root: a read-only, compressed, demand-paged `erofs` image** (`root.img`,
  built by `make-guest.sh` from `guest/rootfs/Dockerfile`). The kernel mounts it
  directly (`root=/dev/vda rootfstype=erofs ro init=/sbin/vinit`, **no initramfs**);
  the data disk is `/dev/vdb` (ext4, `/var/lib/docker`). Because the root is
  demand-paged from disk, the big Docker binaries are NOT all held in RAM.
- **Data disk = a RAW image + `.fsync`, guest barriers ON — NEVER `.none`, ASIF, or
  `barrier=0`.** `Storage.swift` creates `data.img` as a *raw* sparse file (pure-Swift
  `truncate`, no `diskutil`); `VMConfiguration` attaches it `cachingMode: .cached` +
  `synchronizationMode: .fsync`; `vinit` mounts `/var/lib/docker` ext4 with barriers on.
  This is non-negotiable. A sparse **ASIF** image attached `.none` (a past benchmark
  "writeback optimization") never durably commits its allocation map, so the guest reads
  zeros and **reformats on every restart — wiping all containers/images/volumes** (measured
  and reproduced). raw + `.fsync` is fully crash-durable (ext4 journal recovery) *and* beats
  Docker Desktop's durable commit (0.31 ms vs 0.47 ms); periodic `fstrim` hole-punches the
  raw file to reclaim host space. Do **not** trade this back to `.none`/ASIF/`barrier=0` for
  a TPS number — it loses data. (`isLegacyASIF` migrates any old ASIF `data.img` to raw.)
- **`vinit` (`guest/vinit/`, Rust → static musl) IS PID 1**: it does every boot step
  via direct syscalls (`libc`) — mounts, cgroup2, clock from `velox.epoch`, **native
  DHCP via ioctl** (no udhcpc/dhcpcd), data-disk format/mount + swap, VirtioFS,
  binfmt (`setup_binfmt`) — then forks+supervises `dockerd` (on a unix socket, with
  `--host-gateway-ip` for host.docker.internal), runs the vsock agent (ports 2375
  docker / 2374 control+sync / 2376 reverse-port-forward / 2377 clock / 2378
  gateway-probe / 2380 host file events → inotify for bind mounts), and reaps
  zombies. All custom guest code is Rust (pillar #3) — keep it lean.
- The engine ships as Docker's **official static binaries** (`DOCKER_VERSION` in
  `versions.env`). A tiny musl userland (`nftables`, `e2fsprogs`, `ca-certificates`
  — the only tools dockerd shells out to) comes from Alpine packages, so there is a
  small `/lib`. dockerd runs its **native nftables firewall backend** (pillar #5), so
  it drives the `nft` binary directly and the legacy `iptables`/`ip6tables` (iptables-nft)
  packages are **not** shipped. The kernel still carries nft/xt support (fragment)
  for container workloads that run their own `iptables`, plus what Kubernetes-in-Docker
  needs (kube-proxy all modes, ipset, IPVS, policy routing, overlays, tc/BPF for Cilium) —
  built in, since `CONFIG_MODULES` is off. Never the legacy iptables tables: containers use
  iptables-nft over `NFT_COMPAT`. Eliminating the musl `/lib`
  entirely (fully-static nft + mke2fs from source → a pure scratch tree) is a noted
  follow-up toward the leaner footprint.
- **Multi-arch emulation is baked in and registered by `vinit` at boot** — three static
  QEMU user-mode binaries from Debian's `qemu-user` (arm, i386, x86_64), plus Rosetta.
  `setup_binfmt()` is the ONLY place that writes `/proc/sys/fs/binfmt_misc/register`, and
  it registers **either** Rosetta **or** `qemu-x86_64` for linux/amd64, never both: the
  kernel matches the most recently *registered* entry first, so a second x86-64 handler
  registered after Rosetta silently shadows it and makes every amd64 container an order of
  magnitude slower. Don't replace this with a privileged `multiarch/qemu-user-static` /
  `tonistiigi/binfmt` setup container — its entries live in the guest kernel and die with
  the VM, so it must be re-run after every restart. (Same design as Docker Desktop's
  LinuxKit `pkg/binfmt`.)
- **Do NOT reintroduce:** `linuxkit`, the `docker:*-dind` image, `linuxkit/*` package
  images, an initramfs, or any OCI-image-as-guest-component. There is no
  `guest/velox.yml`. (Buildkit gotcha: a `RUN` immediately after `COPY …/sbin/init`
  gets exec'd as that binary — keep binary COPYs last and `init=` at `/sbin/vinit`.)

## 8. Event-driven, never polling

Where a push/notification exists, **use it — never poll for state.** Polling is
slower (you wait out the interval) and, here, actively harmful: each poll opens a
fresh API connection, and under the VSOCK contention of a `docker run` those
connections stall and serialize on the VM queue.

- The published-port watcher (`DockerEventsWatcher`) and Resource Saver
  (`ResourceSaver`) ride the Docker **`/events` stream** via the in-process
  `DockerClient` (one persistent VSOCK connection over `HTTPCodec`, straight to
  dockerd — *not* the unix-socket proxy), reconciling the instant a container
  changes. Result: a published port is reachable in ~0.4s vs 2–28s when polled.
- **Resource Saver stops the idle engine** — a nap is its only behaviour (macOS 27's memory
  balloon returns nothing to the host, so the engine carries no balloon device): after the idle countdown — nothing active (paused/restarting count), no
  Docker-API connection or in-process request in flight (`ActivityCounter`, read live: its edges
  can arrive out of order), no Docker event — the front end calls
  `EngineRuntime.releaseDockerSocketIfIdle()` (stop accepting, then decline if a client got in —
  it is counted from accept) and then the ONE shared `EngineNap.stop` sequence (CLI and app alike):
  the ordinary stop, but `docker.sock`'s listening fd goes to a `NapGate` and back to the next
  runtime (`start(adopting:)`), never closed or re-bound, so a client mid-transition waits in the
  listen backlog. Both serve the socket through the one `AcceptLoop`. The first accept is the
  resume event (§8) — a cold boot, ~0.45 s, with a stable guest MAC (`~/.velox/mac-address`) so
  every boot is the same DHCP client. Not VZ save/restore: that was built and removed (2026-08):
  restore measured 1.8–3.1 s vs a then-1.5 s cold boot, wrote the touched guest RAM to disk per
  sleep, and failed intermittently cross-process (VZErrorDomain 12, never root-caused). The
  instance lock is kept while idle, the GUI's informers are frozen (they would reconnect to
  nothing every second) and thawed in place on resume. In the GUI, **looking never resumes the
  engine; any user action does**: no view may hold a boot's raw `DockerClient` — panes act
  through `EngineController.actionDocker` (resumes first) and the stores read through
  `followingDocker` (waits, never resumes), both `EngineDockerClient`s that outlive every nap.
  And a stopped container dockerd would restart on boot (`always`,
  `on-failure` with a non-zero exit) vetoes the stop rather than being resurrected by it.
  Don't re-add a balloon mode: it was removed (2026-11) because it freed nothing on 27.
- The **informer rule:** the event is only the *trigger*; a full reconcile (the
  `containers()` list) is the source of truth, re-run on every (re)connect — so a
  missed event or a daemon restart self-heals. Never trust event deltas alone.
- Clock sync pushes on `NSWorkspace.didWake`. The **only** timers that remain are
  genuine *delays / corrections with no event source* — DHCP lease renewal, periodic
  `fstrim`, the Resource-Saver idle countdown, clock drift re-push —
  never a status poll. (Even the guest's named-access `nft` re-assert is event-driven — the dockerd
  supervisor signals it on respawn and a local `/events` network informer on endpoint
  changes — and container uptime in the GUI renders from per-transition lifecycle
  anchors via a visible-only minute-tick TimelineView, not a re-list.) If you find yourself
  adding a repeating timer to *check* something, find the event instead.
- **One sanctioned measurement tick: the VM stats sampler** (`MachineStatsSampler`). Another
  process's CPU time has no push, so a ~1 Hz `proc_pid_rusage` of the *known* VM pids runs —
  only while a visible view retains it (`RetainGate`) and at least one pid is known. It
  measures; it never discovers. Which VM processes exist stays event-driven (KVO on
  `NSWorkspace.runningApplications`, a `DispatchSource` exit watch per process, our own
  starts), and nothing reads state off the tick. Off screen, nothing ticks.
- Do NOT hand-roll raw-socket HTTP against the docker socket for streaming; use
  `DockerClient` (it handles persistent streams + cancellation correctly). A
  raw-socket `/events` reader through the proxy churns connections and breaks it.

## 9. Automated upstream maintenance (the one auto-release path)

Keeping the guest kernel and Docker engine current is automated end-to-end by CI —
this is the single exception to "releasing is opt-in" (see the binding blockquote).

- **`Scripts/check-upstream.sh`** is the scout: it reads the current pins from
  `versions.env`, discovers the newest **mainline-stable** kernel (kernel.org
  `releases.json` + `sha256sums.asc`, whose OpenPGP signature is **verified** against the
  vendored `Scripts/keys/kernel.org-autosigner.asc` before a single hash in it is trusted —
  fail closed: an unverifiable sums file makes that whole line "not pinnable". Note the sums
  file is signed by `autosigner@kernel.org`, **not** by the Torvalds/Kroah-Hartman keys that
  sign the tarballs. No tarball download; a version announced in `releases.json` whose
  tarball is not signed/published yet is treated as **not out**, and the newest *pinnable*
  one is taken instead, because that propagation window used to fail the run for days) and the
  newest **static-stable** Docker (the `download.docker.com/.../aarch64/` index, SHAs
  computed by downloading the two tarballs), and the guest's **qemu-user** emulators from
  Debian **stable** only (`packages.debian.org/stable/arm64/qemu-user/download` — the shared
  pool also carries testing/unstable uploads and binNMU rebuilds; Debian's published SHA-256
  is cross-checked against the bytes actually served before anything is pinned), and rewrites
  only the pins that changed.
  Policy: take **any newer release, patches included** — and always the newest upstream
  offers, so a new line beats a patch on the old one (`7.1.3→7.2.0`, never
  `7.1.3→7.1.10` when `7.2.0` exists). In-line patches carry CVE and bugfix content and
  used to be skipped, which left them unshipped until the next minor line; a dockerd
  nftables endpoint-rollback bug (it corrupts a user-defined network and cascades across
  a whole stack) made that cost concrete. `VELOX_VERSION` mirrors the biggest move in the
  batch: **minor** when a kernel/Docker line changed (`0.3.1→0.4.0`), **patch** when the
  batch is only in-line patches (`0.3.1→0.3.2`) — derived from `main` so re-runs are
  idempotent. The weekly cap bounds the extra release volume. `--dry-run` previews
  without writing.
- **`.github/workflows/version-watch.yml`** runs it **weekly** (Mon 07:00 UTC — the
  "max once per week" cap) and, on a change: pushes a bump branch, **compile-validates**
  it (guest kernel `CONFIG_ONLY` gate + full kernel/rootfs build, which verifies
  `DOCKER_STATIC_SHA256`; a mac-client `DOCKER_CLI_MAC_ARM64_SHA256` check; host
  `swift build` + `velox-selftest`), and on green **fast-forwards main to the validated
  commit and pushes the `vX.Y.Z` tag** that fires `release.yml`. All pushes use a
  write-enabled **deploy key** (secret `AUTOMATION_SSH_KEY`) — a tag pushed with the
  default `GITHUB_TOKEN` would not trigger `release.yml` (recursion guard). No PR is
  opened (the run + `release:` commit + tag + release are the audit trail).
- **Accepted limitation:** CI cannot boot the VM, so "green" is compile + config-gate +
  SHA + selftest — **not** a boot/run test. A kernel that compiles but won't boot, or a
  Docker **major** that silently breaks `<name>.velox.local` named access (the
  `assert_direct_access_rules` nft chains — versions.env MAJOR-BUMP CHECKLIST), can ship.
  Recover by rolling **forward**: **`.github/workflows/rollback.yml`** restores a prior
  tag's pins, minor-bumps `VELOX_VERSION`, and re-releases (the updater only moves up). It
  also appends the bad versions to the `*_BLOCKED=` deny lists in `versions.env`, which
  `check-upstream.sh` honours — without that the next weekly run simply re-adopted the exact
  version that had just been rolled back, so the documented recovery lasted one week.
- Reuses, never forks: the same `versions.env` single source of truth (§2), the same
  `gen-versions.sh` codegen, and the same `release.yml` cache-key recipe. Don't add a
  second release path or hard-code versions outside `versions.env`.
- **It releases whatever is on `main`.** A minimum-macOS raise must not land on `main` until
  the release carrying `Updater.meetsMinimumSystem` is already published (§3). The `ship` job
  runs `Scripts/check-min-os-order.sh` on the validated commit before tagging, so such a bump
  now blocks the weekly release instead of shipping — but it also blocks every Docker/kernel
  CVE bump until main is fixed, so don't merge it early. Passing that check is not enough
  either: leave the gap §3 asks for, since a client that skips the check's release is not
  protected.

## 10. One mechanism per job — never a second implementation

**Do not add a second implementation of a capability that already exists. Extend the first
one.** "Small, simple, lean" is not enforceable as a line count; this is the form of it that
is.

The failure this prevents is concrete. Velox once carried **three** independent host
implementations of bidirectional byte relaying — `EventRelay` (kqueue), `SocketPump`
(DispatchIO) and `UDPForwarder.RelayLoop` (kqueue). Each had to solve the same four hard
problems: fd ownership, half-close, backpressure, and teardown ordering. The 2026-08 audit
found each of them had got at least one of the four wrong — differently — and a fix in one
protected none of the others. `SocketPump` is gone; the Docker-API proxy and the VZNAT
conduit path now share `EventRelay`, and the relay's per-connection buffers were made lazy so
the Docker path's many idle hijacked streams don't pay a bulk path's memory cost.

Precedent to follow, not re-derive: `82a7044` folded four copies of an EINTR-retrying
`writeAll` into `FDIO.writeAll` "so the retry semantics can't drift apart", and `d405d9d`
deleted `BulkPump` outright when `EventRelay` superseded it.

Two things this rule does **not** say:

- It is not "write less code". A second *mechanism* is the cost; genuinely new capability is
  not. The VZNAT conduit pool is ~1000 lines across host and guest and earns every one of
  them: published-port throughput was 1.4 Gbit/s over vsock alone — 12–19× behind Docker
  Desktop — versus 59/63 Gbit/s serving and 39/53 ingress with the pool (`9b53fad`). The
  vsock relay it falls back to is a deliberate fallback, not a redundant twin.
- It does not apply across the host/guest boundary. The guest's epoll relay in `vinit` is a
  separate implementation because it is a different language on the other side of the VM
  boundary; that duplication is unavoidable, so keep the two designs deliberately mirrored
  and say so in the comments.

When you find yourself about to write "a simpler/faster version of X for this one case",
that is the moment this rule is for: make X serve the case, or explain in the commit why the
capability is genuinely different in kind.

## 11. Workspaces: one workspace = one `data.img`, one engine at a time

A **Workspace** is one complete, isolated Docker engine state (containers, images, volumes,
networks, build cache). The feature is cheap for exactly one reason and stays cheap only
while these hold:

- **A workspace IS a `data.img`.** All that state already lives in the single raw sparse
  ext4 image attached as `/dev/vdb`. `Workspace.dataDiskURL` is the one resolver; nothing
  else may compose that path. **The guest knows nothing about workspaces** — `vinit` formats
  a positively-blank `/dev/vdb` and never reformats anything else, so a new workspace is one
  sparse file and zero guest changes. A proposed `vinit` change here is a red flag: justify
  it loudly.
- **`~/.velox/data.img` is reserved to the migrated "Default" workspace and is never moved.**
  Migration is one file *created* (`workspaces.json`), so an existing user's containers
  survive an upgrade by construction rather than by care. `docs/bench/run.sh` hardcodes that
  path too.
- **One active workspace, one engine.** The global `InstanceLock` on `~/.velox/engine.lock`
  stays global. Concurrent workspaces would mean concurrent VMs fighting over one
  `docker.sock`, one published-port range and one fixed DNS port. Out of scope.
- **Switching restarts the engine.** VZ builds its block-device list at
  `VMConfiguration.build()` and `VZDiskImageStorageDeviceAttachment` is immutable, so there
  is no hot-swap; dockerd's data-root can't move under a live daemon either. Don't
  re-litigate pre-attached "slots" + a vinit unmount/remount: it buys ~2 s and costs a
  second lifecycle mechanism inside the guest (§10).
- **Never mutate a disk a VM has open.** Operations guard on `EngineController.attachedDiskURL`
  — what the VM was actually given — never on the manifest's `activeID`, which another
  process can rewrite. Unlinking a live disk succeeds silently on macOS and loses everything
  when the guest stops.
- **"Has this workspace ever booted?" decides a missing disk**, not "did the user relocate
  it". `firstBootedAt == nil` ⇒ creating the disk is a legitimate first run; otherwise a
  missing disk is an unplugged drive and start must **fail loudly** (`dataDiskMissing`).
  Never fall back to another workspace's data: the user would believe they are in project A,
  be in project B, and `docker rm` the wrong things.
- **The manifest fails loudly and is written under a lock.** `WorkspaceStore.load()` throws
  on a corrupt `workspaces.json` — it never synthesizes a fresh one, which would hide every
  real workspace behind an empty Default. Every mutation is a read-modify-write under
  `~/.velox/workspaces.lock` (**not** `engine.lock`, which means "an engine is running"), so
  the GUI and a concurrent `velox workspace` can't drop each other's entries.
- **Delete removes `data.img`, never a folder the user chose.** A relocated workspace's
  directory comes from a folder picker and is routinely `~/Documents` or a drive root. Only
  a Velox-owned `~/.velox/workspaces/<id>/` slot may have its folder removed, and only when
  empty.
- **Clone is `clonefile(2)`, not a hard link.** `Storage.stageDataDiskMove`'s same-volume
  path is a hard link — correct for a *move*, catastrophic for a copy. Clone only a cleanly
  unmounted disk (`Storage.dataDiskIsClean`): a clone of a live one captures a journal that
  vinit's preen-`fsck` won't repair, producing a workspace that looks real and never mounts.
- **`VeloxConfig.dataDirectory`/`diskGiB` are now MIRRORS of the active workspace**, kept
  only so a `velox` binary predating workspaces boots the right disk. The manifest is the
  source of truth.

Per-workspace: `data.img`, `diskGiB`, name, timestamps. Global and shared: kernel, `root.img`,
`~/.velox/docker.sock` (so `docker` follows the active workspace with no reconfiguration),
the `velox` context, the porthelper, `/etc/resolver/velox.local`, `publishHostIP`, file
shares, CPU/RAM.

## 12. Remote hosts: SSH only, no stored credentials, one `ssh` child per host

A **Remote Host** is a Docker Engine someone else runs — typically a headless Linux server
— shown in the same GUI as the Mac's own engine. The feature is cheap for one reason and
stays cheap only while these hold:

- **A remote host is a `DockerConnector`, not a second Docker client.** `DockerClient`
  speaks HTTP/1.1 on a bare `Int32` fd and never cared where the fd came from;
  `DockerConnector` names that seam (`VsockConnector` for the guest, `UnixSocketConnector`
  for a host). Every dashboard, `DockerResourceStore` and `StatsStore` was already typed
  against `any DockerClientProtocol`, so they serve remote hosts **unchanged**. Do not add a
  remote-specific client, store, or view (§10) — if a pane needs to differ, branch inside it
  on `DockerTarget`.
- **SSH only, via `ssh -L <local.sock>:<remote.sock>`.** One `/usr/bin/ssh` child per
  *connected* host multiplexes every request, stream and log tail. `ssh(1)` is a system
  binary, transient and per-host — not a helper daemon (pillar #2) — and it carries the
  user's `~/.ssh/config`, keys, `known_hosts` and agent for free. **Don't** add a Swift SSH
  implementation (a large dependency in a package that has *zero*) or a per-request
  `ssh … docker system dial-stdio` (a process spawn per API call).
- **TCP/TLS is deliberately not supported.** TLS has no fd to wrap: it would need
  `NWConnection`, which cannot produce one, so `SocketChannel`, the blocking `ioQueue`
  model and the `shutdown()`-to-cancel trick would all need re-expressing — a second
  transport mechanism for a case SSH already covers with no server-side setup.
- **Velox stores no credentials. Ever.** `RemoteHost` holds user/hostname/port/socket path
  and an optional *path* to a key — never a password, key or passphrase. `SSHTunnel` runs
  with `BatchMode=yes`, so a host that would prompt fails with a message instead of hanging
  on a prompt nobody can see. The repo has no secret-storage mechanism, and under §10
  whatever were added here would become *the* mechanism for the whole project. Host-key
  checking stays at the user's own setting: an unknown host fails with "Host key
  verification failed" and we tell them which `ssh` command to run. **Never** add
  `StrictHostKeyChecking=accept-new` to trust a key on the user's behalf.
- **Readiness is "the daemon answered".** `DockerResourceStore.onReachable` fires on a
  successful `containers()` and flips the tunnel to `.connected`. Reconnection is driven by
  `Process.terminationHandler` — the child's exit *is* the event (§8). Nothing polls
  `/_ping` or watches for the forwarded socket to appear. The informer is **gated on the
  tunnel's state**, not started independently: its own loop retries every second forever,
  so an unreachable host otherwise cost a permanent background probe alongside the tunnel's
  bounded backoff — two retry policies for one connection (§10).
- **Every value that reaches a shell is `SSHTunnel.shellQuoted`.** The Terminal hand-offs
  are re-parsed up to three times (AppleScript literal → local shell → the shell on the far
  side of ssh). Container ids come from the *daemon* and hostnames survive a hand-edited
  `hosts.json` that never passes field validation, so neither is trusted. Escaping only the
  AppleScript layer is not enough and was a live injection hole.
- **All tunnel supervision runs on ONE serial queue.** A host's socket path is a pure
  function of its id, so a tunnel being torn down and one being started for the same host
  contend for it; per-instance queues let a Reconnect unlink the new tunnel's live socket,
  leaving an `ssh` that never exits and a pane wedged on "Connecting…".
- **Workspaces are local-only.** A workspace *is* a `data.img` attached to Velox's VM
  (§11); a remote box runs its own dockerd against its own `/var/lib/docker`. The sidebar
  scopes the section to "Workspaces · This Mac" and dims it while a remote host is
  selected. A remote host takes **no** `InstanceLock` — it attaches no disk and boots no VM.
- **Host specs come from `/info`, disk usage from `/system/df`.** A remote host's CPU
  count, RAM, OS and engine version fill the same Overview slot the local engine uses for
  its configured vCPU/RAM. The Docker API reports no filesystem *capacity*, so the Disk
  card shows what the daemon is using rather than "x of y" — do **not** add a `df` over the
  SSH tunnel to invent the missing number: that is a second data source and a poll (§8).
  Both are fetched once per (re)connect by the informer, never on a timer.
- **Velox never changes anything on the server.** Removing a host removes a row from
  `hosts.json`; nothing is stopped, formatted or deleted on the far side. Provisioning or
  installing anything remotely is out of scope.
- **Sessions are lazy and per-host.** A session (tunnel + client + stores + `PaneUIState`)
  is created on first selection, so launching Velox does not dial every configured server,
  and torn down on quit — `AppTerminationDelegate` must keep calling `disconnectAll()`, or
  `ssh` children are orphaned and their stale sockets block the next connect.

Per-host: name, `user@hostname:port`, remote socket path, optional identity file, and a
forwarded socket at `~/.velox/hosts/<id>.sock` (ids are 8 hex chars because `sun_path` is
104 bytes). The manifest is `~/.velox/hosts.json` under `~/.velox/hosts.lock`, using the
same `FileLock` + durable-write discipline as the workspace manifest.

Row actions route through `DockerTarget` (carried in the SwiftUI environment): the docker
CLI hand-offs swap `--context velox` for `-H unix://<sock>`, published-port links use the
server's hostname, and "Open in Terminal" deliberately spawns its **own** `ssh -t` so the
shell outlives Velox. `.velox.local` named access and the VS Code Dev Containers attach are
local-engine features and are hidden for remote hosts.

## 13. GUI text

- Keep UI text (labels, hints, messages) very short and professional. No long sentences in the GUI.

## 14. Virtual Machines: one bundle = one VM, VZ only, nothing stored but files

A **Virtual Machine** is a user's own macOS or ARM64-Linux guest on `Virtualization.framework`,
shown beside the engine. It stays lean only while these hold:

- **A VM IS a `.veloxvm` bundle.** `MachineBundle` is the one path builder for its contents
  (`config.json`, `Disks/`, aux storage / NVRAM, `Suspended.vzvmsave`, `Checkpoints/`,
  `run.lock`) — nothing else composes those paths (the `Workspace.dataDiskURL` rule, §11).
  `machines.json` (under `machines.lock`, the §11 manifest discipline) only lists bundles; a
  bundle self-describes, so a dropped row can always be re-added. Duplicate checks go through
  `PathCollision` — the one check `WorkspaceStore` uses too.
- **VM disks are §7 disks.** Raw sparse files attached `.cached` + `.fsync`, created through
  `Storage` — never ASIF, never `.none`. Checkpoints and reverts are `clonefile(2)` only
  (`Storage.cloneDataDisk(requireClone: true)`); a volume without clones greys them out.
  Duplicate and Relocate may fall back to a full sparse copy (another or non-APFS volume), but
  the GUI warns first (`duplicateIsInstant` / `relocationPreflight`) — never a silent copy.
- **The bundle's `run.lock` is held from start to confirmed stop.** Every disk, checkpoint,
  revert, duplicate, move or delete takes it first (§11: never mutate a disk a VM has open). A
  writer that may run beside a live VM changes `config.json` only through
  `MachineBundle.updateSpec` (field-wise, under `config.lock`), never a whole in-memory spec.
- **VMs run in the app process, each on its own private serial queue** (`VMManager(label:)`,
  the engine's mechanism — no second VM wrapper, §10). Never form a VM-queue closure in a
  `@MainActor` context (it traps), and pass only Sendable values across. So a crash or Force
  Quit of Velox.app is a power cut for every running VM.
- **Binding quit path.** On the terminate path, `MachineController.settle(_:completion:)`
  settles VMs with plain GCD on each VM queue (beside the engine's `shutdownForTerminate`), and
  `AppTerminationDelegate` replies through `replyOnMainRunLoop` (`RunLoop.main.perform` in
  `.common`/`.modalPanel` + `CFRunLoopWakeUp`); its `armWatchdog` timer runs in `.modalPanel`
  too and re-arms while a macOS guest awaits the user (`awaitingUser`, held for the whole
  ask/keep-waiting loop). Never `DispatchQueue.main` or a MainActor `Task` there — the main
  queue does not drain during termination. Every Shut Down is `requestStop` → deadline → a
  *visible* Force Stop; a VM is never force-stopped silently. A Suspend already in flight is
  waited for (`MachineLink.whenNotSuspending`), never run twice on one VM; a USB hot-plug in
  flight likewise (`whenNoHotPlug`), never refused into a Shut Down. So the save slot (Suspend,
  live checkpoint: `MachineSteps.suspend`/`checkpointLive`) and the hot-plug slot are taken and
  released **off main**, on VM-queue callbacks — a holder that needs main to let go would wait
  out the watchdog and power-cut the guest — and the settle keeps `maybeAsking` raised while it
  waits on either. A second terminate
  request while a VM may still ask is never answered by blocking main (the prompt needs it):
  a logout joins the settle in flight (`.terminateLater`, never `.terminateCancel`), an
  impatient ⌘Q is declined. The updater settles VMs (`settleForUpdate`) *before* stopping the
  engine and relaunching, and abandons the update if one is still up — never two Velox apps
  holding one bundle's `run.lock`.
- **`requestStop` alone is never a stop.** It is a power-button press: a logged-in macOS guest
  shows its own shutdown dialog and does nothing for 90 s+ (S7), and live Linux ISOs ignore it
  (S1). Every UI and `QuitPlan` path keeps both Shut Down and Force Stop, and never waits on
  `requestStop` without a deadline; a VM that can't suspend falls back to `requestStop` →
  deadline → ask the user.
- **Saved-state invariant.** A saved state matches exactly one set of disk bytes:
  `Suspended.vzvmsave` is published only by `MachineSnapshots.commitSavedState`
  (fingerprinted, and only after every disk + NVRAM/aux store is `Storage.fullFsync`ed while
  the VM is still paused — `.cached` disks otherwise hold the writes that RAM describes), consulted only through `resumePlan` (a mismatch discards it), deleted after
  one successful restore, and deleted (`discardSavedState`) before any cold boot, disk or
  hardware edit, or revert. VZ will restore the same file twice onto moved-on disks — don't let it.
  A *failed restore* of a fingerprint-matched state never discards it — VZErrorDomain 12
  included (it is intermittent cross-process, §8): retry a 12 once, then keep the file and fail
  the start (`ResumeFailedStateKept`); only the user's confirmed Start Fresh
  (`MachineSession.startFresh`) gives it up. Automatic discards stay limited to a real
  fingerprint mismatch and a resume failing after the state was consumed.
- **One entry point per VM edit (§10).** The settings window writes through
  `MachineOperations.editSpec` (run lock, pending-revert refusal, saved-state consent) —
  never its own copy of those rules. Add Existing…, a Finder double-click and a drop all go
  through `MachineOperations.addExisting` (a Finder copy gets a new identity); every
  `velox://vm/` link is parsed and built by `MachineDeepLink` (VeloxCore — app and CLI).
- **VM stats are §8's one sanctioned measurement tick** (`MachineStatsSampler`, visible-only
  via `RetainGate`) — see §8. Nothing else in the VM feature may tick.
- **Install media is USB.** A Linux ISO is a `VZUSBMassStorageDeviceConfiguration` on the XHCI
  controller, never in `storageDevices`, so Eject/Insert work at runtime (selftest-pinned).
- **Other apps' VMs (UTM, Tart, VirtualBuddy, Docker Desktop…) are read-only.** Velox shows
  their processes and stats; Apple gives no API to control them, so never signal, attach to
  or edit them. They are discovered by KVO on `NSWorkspace.runningApplications` (plus an exit
  watch per pid), never a process-table scan on a timer (§8).
- **No stored credentials.** macOS provisioning (account name/password) goes straight into
  `VZMacGuestProvisioningOptions` for that one start and is never written anywhere — the §12
  rule. Signed-only features (USB passthrough, bridged networking) come from the entitlements
  the build actually got (`Entitlements`, checked at runtime), never a password prompt.
- **Windows guests are out of scope** — VZ has no TPM and no Windows display driver.
- **`<vm>.vm.velox.local` rides the one `NameService`** (pillar #1): `MachineController` feeds the
  registry's `.machines` map from the vmnet reservations/leases it already has — never a second
  responder, port or resolver file (§10). VM names are served only while the app holds
  `names.lock` (pillar #1's limitation: not while a `velox start` holds it).

## Build / run quick reference

```bash
./Scripts/build.sh          # gen versions + swift build + ad-hoc codesign
./Scripts/make-guest.sh     # build kernel + erofs rootfs guest, install to ~/.velox
velox start                 # boot the engine (creates the `velox` docker context)
docker context use velox    # point the stock docker CLI at Velox
docker ps                   # talk to it
```

Host builds use **Xcode `XCODE_MAJOR`** (versions.env) — its macOS SDK, exactly like the
release CI's `xcode-<N>` runner. Every script that runs `swift` sources `Scripts/toolchain.sh`,
which selects Xcode even when `xcode-select` points at the Command Line Tools and **refuses**
an older SDK or a CLT-only toolchain (the SDK's SwiftUI macros ship only with Xcode). Never
reintroduce a quiet fallback to an older SDK: a local build that differs from the shipped one
hid a SwiftUI behaviour change (`App.init` running twice) that only the SDK-27 build had.

Only `com.apple.security.virtualization` is required for signing (NOT
`com.apple.security.hypervisor`, which is for raw Hypervisor.framework).
