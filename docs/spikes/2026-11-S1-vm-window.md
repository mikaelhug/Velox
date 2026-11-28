# Spike S1 — VM screen on a private queue (VZVirtualMachineViewAdaptor)

Date: 2026-11-28 · Host: macOS 27.2 (Darwin 27.2.0), Swift 6.4.2, macOS SDK 27.2 (Command Line Tools —
**no Xcode is installed on this Mac**, see Gotchas) · Display: non-Retina (`backingScaleFactor` 1.0).

Code: `Spikes/VMWindowSpike/` (throwaway SwiftPM package, Swift 6 language mode, `-warnings-as-errors`).
Evidence kept in `Spikes/VMWindowSpike/evidence/` (event logs, console logs, framebuffer PNGs). Scratch
disks/NVRAM/identifiers were deleted after the run.

## What was built

- `Machine` — an **actor whose executor is the VM's queue**:
  `nonisolated let queue = DispatchSerialQueue(label: "dev.velox.vm.spike")`,
  `nonisolated var unownedExecutor { queue.asUnownedSerialExecutor() }`, and
  `VZVirtualMachine(configuration:queue: queue)`. Every `vm` access is compiler-checked to be on that queue.
- Config: `VZGenericPlatformConfiguration` + persisted `machineIdentifier` (70-byte `dataRepresentation`),
  `VZEFIBootLoader` + `VZEFIVariableStore` (created once, reopened later), ISO as read-only
  `VZUSBMassStorageDeviceConfiguration` (+ `VZXHCIControllerConfiguration`), raw sparse 4 GiB `disk.img`
  (`.cached` + `.fsync`), virtio-gpu 1 scanout 1280x800, `VZUSBKeyboardConfiguration`,
  `VZUSBScreenCoordinatePointingDeviceConfiguration`, VZNAT with a persisted random MAC, entropy, virtio
  console → `console.log`. `validate()` passes.
- SwiftUI: `Window("Spike Control")` + `WindowGroup(id: "machine", for: String.self)`;
  `NSViewRepresentable` around `VZVirtualMachineView`, bound **only** via `view.adaptor`.
- A FIFO command channel (`scratch/<name>/cmd`) drives everything headlessly: start/stop/requestStop,
  resize/frame, close/open/hide/show/mini, snap (4 thumbnail methods), type/key (synthetic NSEvents),
  offscreen views, `appquit` (real `NSApp.terminate`).
- Built: `swift build` → wrapped in a minimal `.app` (`make-app.sh`) → ad-hoc signed with
  `Resources/Entitlements/velox.entitlements`.

## Verdicts

| # | Question | Verdict |
|---|----------|---------|
| a | Swift 6 strict concurrency compiles cleanly with the adaptor | **go** |
| b | VM boots on the private queue, view renders | **go** |
| c | `automaticallyReconfiguresDisplay` + `VZGraphicsDisplayObserver` on resize (Fedora) | **partial** — VZ side go; GNOME adoption flaky |
| d | Close window → VM keeps running; reopen → view rebinds | **go** |
| e | stop/start and requestStop from the private queue | **go** (mechanics); requestStop ignored by both live guests |
| f | Thumbnail with NO Screen Recording permission | **go** — read the framebuffer IOSurface yourself; every AppKit/CA render path is blank |
| g | `capturesSystemKeys` | **partial** — set and read back; behaviour is a manual check |

### (a) Swift 6 strict concurrency — go

Clean build, zero Swift warnings with `-warnings-as-errors`, and **no** `@unchecked Sendable`,
`nonisolated(unsafe)` or `@preconcurrency` in the spike:

```
$ rm -rf .build && swift build
… ld: warning: search path '/Library/Developer/CommandLineTools/Developer/usr/lib' not found   (CLT linker noise, not Swift)
Build complete! (33,61 sec)
$ grep -rn "@unchecked\|nonisolated(unsafe)\|@preconcurrency" Sources/   → only a comment line
```

How state crosses the boundary:

1. **VM queue → VM actor (sync).** VZ calls delegates/observers/KVO on the VM queue. NSObject shims
   (`VMDelegate`, `DisplayObserver`) re-enter the actor with `owner?.assumeIsolated { $0.didStop(…) }` —
   runtime-checked against the queue (it works because the actor's executor *is* the queue).
   The compiler **rejected** capturing the non-Sendable `VZGraphicsDisplay` into that closure:
   `error: sending 'display' risks causing data races … 'display' is captured by a actor-isolated closure`.
   Fix: read the Sendable `CGSize` first (`let size = display.sizeInPixels`), pass only that.
2. **VM actor → main actor.** A Sendable `MachineEvent` enum (`state(String)`, `displayBegin/End(CGSize)`,
   `stopped(String?)`) is posted with `DispatchQueue.main.async { MainActor.assumeIsolated { deliver(e) } }`
   (strict FIFO; a `Task { @MainActor in }` per event does not promise order).
3. **The view binding.** `VZVirtualMachineViewAdaptor` is `@unchecked Sendable` (SDK swiftinterface:
   `public struct VZVirtualMachineViewAdaptor : @unchecked Swift::Sendable { public init(virtualMachine:) }`,
   `VZVirtualMachineView.adaptor` is `@MainActor`). It is created in an actor-isolated method on the VM
   queue and returned across `await` to the main actor:
   `let a = await machine.makeAdaptor(); model.adaptor = a` → `updateNSView` sets `v.adaptor = model.adaptor`.
   The adaptor is opaque — no way back to the VM or its displays — so display size must be mirrored from
   the VM queue (observer) into the model.
4. **Main → VM.** Plain `await machine.start()` etc.; VZ completion handlers are wrapped in
   `withCheckedThrowingContinuation` inside the actor (they fire on the VM queue).

Thread evidence from the event log (`[thread q=label]` is `__dispatch_queue_get_label(nil)`):

```
    238 ms  [bg   q=dev.velox.vm.spike]  KVO state -> starting
    335 ms  [bg   q=dev.velox.vm.spike]  KVO state -> running
    335 ms  [main q=com.apple.main-thread]  main: state=running (+0.157 s since start())
    336 ms  [bg   q=dev.velox.vm.spike]  makeAdaptor()
    338 ms  [main q=com.apple.main-thread]  main: view bound to adaptor gen=1 (adaptor nil=false)
    338 ms  [bg   q=dev.velox.vm.spike]  display BEGIN reconfiguration sizeInPixels=1280x798
    752 ms  [bg   q=dev.velox.vm.spike]  display END reconfiguration sizeInPixels=1280x798
```

### (b) Boot + render — go

Alpine 3.24.4 (1 GiB, 2 vCPU): framebuffer shows OpenRC boot and `localhost login:` (evidence
`alpine-login-ioSurface-raw.png`). Alpine's live ISO does not run DHCP or write to `hvc0` on its own, so
I logged in **through the view** with synthetic key events and ran
`ip link set eth0 up; udhcpc -i eth0; ip -4 addr show eth0 > /dev/hvc0; echo VELOX-TYPED-OK > /dev/hvc0`:

```
$ cat scratch/alpine/console.log
2: eth0: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 qdisc pfifo_fast state UP qlen 1000
    inet 192.168.64.12/24 scope global eth0
VELOX-TYPED-OK
$ grep -B2 -A3 e6:6e:b8:2f:94:d6 /var/db/dhcpd_leases
	ip_address=192.168.64.12
	hw_address=1,e6:6e:b8:2f:94:d6
$ ping -c 2 192.168.64.12   → 2 packets received, avg 0.356 ms
```

Fedora Workstation Live 45 (3 GiB, 2 vCPU): DHCP without any input, getty on the virtio console:

```
$ grep -B2 -A3 4a:e2:43:8d:bb:32 /var/db/dhcpd_leases
	name=localhost-live
	ip_address=192.168.64.17
	hw_address=1,4a:e2:43:8d:bb:32
$ tail scratch/fedora/console.log
Fedora Linux 45 (Workstation Edition)
Kernel 7.2.11-300.fc45.aarch64 on aarch64 (hvc0)
localhost-live login:
```

`VZGraphicsDisplay.sizeInPixels`: 1280x800 at config time (the scanout), then the auto-reconfigured view
size: Alpine `1280x798` (VM-queue read: `info: VM-queue display.sizeInPixels=1280x798 vm.state=running`),
Fedora `1000x668` (SwiftUI restored the window's previous frame, see Gotchas).

Measured (event-log timestamps):

| | Alpine | Fedora |
|---|---|---|
| `start()` call → `.running` | 0.097–0.157 s (0.585 s once, incl. building the VM) | 0.139 s |
| → first `displayDidEndReconfiguration` | 0.57–1.0 s | 0.94 s |
| → login prompt / GDM on screen | ≤ 8 s (snapshot at 8.2 s app time) | GDM between 117 s and 172 s (2 s GRUB wait + live boot on 2 vCPU) |
| → DHCP lease in `dhcpd_leases` | on demand (typed) | ≤ 81 s |
| force `stop()` → `.stopped` | 46–91 ms | — |
| stop → `start()` → `.running` (same `VZVirtualMachine`) | 99 ms | — |
| spike app `phys_footprint` | 54 MB (peak 112 MB) | 93 MB |
| VZ XPC process | RSS 307 MiB | RSS **102 MiB** but `footprint`: **3109 MB** (3072 MB "App-Specific Tag 1") |

### (c) automaticallyReconfiguresDisplay — partial

`NSWindow.setContentSize` and animated `setFrame(_:display:animate:)` both trigger it (no live-resize
needed). `VZGraphicsDisplayObserver` fires BEGIN/END on the VM queue; BEGIN→END took **0.35–0.80 s**
(Fedora: 751, 800, 404, 427, 443, 434, 425, 399, 461 ms; Alpine 351 ms). Fedora sequence:

```
180071 BEGIN 1440x868 → 180822 END 1440x868
184670 BEGIN 1215x960 → 185471 END 1215x960      ← nobody resized the window (guest/session-initiated)
187089 BEGIN 800x568  → 187889 END 800x568        ← IOSurface stayed 1440x868: guest ignored it
194456 BEGIN 1280x800 → 194860 END 1280x800
201119 BEGIN 1024x736 → 201546 END 1024x736
248265 BEGIN 800x600  → 248690 END 800x600        ← IOSurface 800x600, desktop fills (fedora-resized-800x600.png)
254280 BEGIN 640x480  → 254679 END 640x480
350365 BEGIN 1280x798 → 350743 END 1280x800      ← guest rounded; 1100x668 likewise became a 1096x668 surface
```

Guest side is the weak part: in the GNOME user session the top bar follows each resize but the wallpaper
layer stayed at the session's first size (1000x668) with black margins (`fedora-1280x800-wallpaper-stuck.png`),
and a non-standard height (568) was not adopted although END reported it. Alpine's virtio-gpu fbcon followed
every resize (1000x668 surface after `resize 1000 700`). GRUB/EFI ignore it (Fedora GRUB surface stayed
1280x800 inside a 1000x668 view — scaled). **END means "VZ finished", not "the guest adopted the size".**

### (d) Close / reopen — go

```
123965 cmd> close
123975 main: machine window disappeared
124028 main: dismantleNSView (view unbound)
126276 info: VM-queue display.sizeInPixels=1280x798 vm.state=running
$ ping -c 2 192.168.64.12   → 2 packets received   (while the window was closed)
128986 cmd> open
128995 main: makeNSView (adaptor present=true)
128995 main: view bound to adaptor gen=1           ← same adaptor value reused, no new makeAdaptor()
132789 snap C-IOSurface1-raw: 1280x798 nonBlack=3.6%   ← live content in the new view
```

Same on Fedora (reopen triggered one reconfiguration back to the window size). Also: an **ordered-out**
(`orderOut`) or **minimized** window keeps receiving frames *and* key input — typed while hidden:
console got `HIDDEN-LIVE-1`, framebuffer shows `HIDDEN-LIVE-2` (`alpine-hidden-window-live.png`).

### (e) stop/start/requestStop on the private queue — go

Force stop and restart of the **same** `VZVirtualMachine` from the actor: `stop()` 91 ms, `start()` 99 ms,
fresh boot to `localhost login:`; the already-bound view kept rendering — **no rebind needed after a
restart**. The VZ XPC process is **new** after each start (pid 99112 for the first boot, 5419 after the
restart, its `lstart` = the restart time), and exits on stop/quit (`ps -p 5419` → gone).

`requestStop()` returns without error (`canRequestStop=true`) but neither guest acted: Alpine live has no
ACPI handler (still `running` after 15 s); Fedora GNOME live with a polkit dialog up was still `running`
48 s later. A deadline → `stop()` fallback is mandatory.

**Quit path (`.terminateLater`)** — the plan's premise, now measured. `applicationShouldTerminate` returned
`.terminateLater`, queued a `DispatchQueue.main.async` block and a `Task { @MainActor }`, and stopped the
VM via plain GCD on the VM queue; the reply was sent from `CFRunLoopPerformBlock(main, commonModes)`:

```
10174 terminate: .terminateLater, stopping VM
10174 [bg q=dev.velox.vm.spike] terminate: stopping on VM queue
10220 [bg q=dev.velox.vm.spike] terminate: VM-queue completion: stopped err=nil (+0.046 s)
10220 [main] terminate: CFRunLoopPerformBlock(commonModes) ran -> reply(true) (+0.046 s)
10221 applicationWillTerminate
```

The `DispatchQueue.main` block and the `MainActor` Task **never ran** before the app exited.

### (f) Thumbnails without Screen Recording — go

`CGPreflightScreenCaptureAccess()` = `false` for the spike throughout. Layer tree of the view:

```
view  VZVirtualMachineView  layer=NSViewBackingLayer (contents=nil)
view    _VZFramebufferView  layer=CALayer contents=IOSurface   (1280x798, 'BGRA', bpr 5120)
```

| Method | Result |
|---|---|
| A `bitmapImageRepForCachingDisplay` + `cacheDisplay` | 1.5 ms, **0% non-black** (transparent) |
| B `layer.render(in:)` | 0.7 ms, transparent |
| D `presentation().render(in:)` | 0.8 ms, transparent |
| C1 `CIImage(ioSurface:)` → `CGImage` | 22–715 ms, transparent (alpha byte is 0) |
| **C2 lock the IOSurface, copy bytes, `CGImage` with `.noneSkipFirst` + `byteOrder32Little`** | **0.3–0.7 ms, correct image** (`alpine-login-ioSurface-raw.png`, `fedora-gdm-1000x668.png`) |

The guest framebuffer is XRGB with X = 0, so anything that honours alpha is blank. With the window
**closed**, a `VZVirtualMachineView` bound to the same adaptor works only if it is inside an `NSWindow`:
a bare view (no window) got no layer contents; a **never-ordered-in borderless window** got a live surface
and accepted input — typed `clear; echo OFFWIN-LIVE; date` through it and captured it
(`alpine-offscreen-window-live.png`, `Sat Nov 28 08:54:10 UTC 2026`).

Caveat: this reads `_VZFramebufferView`'s layer contents — not public API. Degrade to "no thumbnail" if the
surface isn't found.

### (g) capturesSystemKeys — partial

Set to `true` in `makeNSView` and read back (`info: … capturesSystemKeys=true`). It applies per view, only
while that view is first responder of the key window. Whether ⌘Tab/⌘Space/⌃←/→ reach the guest needs a
human at the keyboard → Manual checks. Synthetic `keyDown(with:)` events bypass the system-key layer, so they
can't test it.

## Other findings / gotchas

- **Synthetic input works without Accessibility.** `NSEvent.keyEvent(…)` sent straight to
  `view.keyDown(with:)`/`keyUp(with:)` reaches the USB keyboard. Return must carry `characters: "\r"`; with
  `"\n"` keyCode 36 was **dropped**. Shift only worked once the flags carried the device-dependent
  left-shift bit (`rawValue 0x20102`) plus a `flagsChanged` (keyCode 56) around the key. Results through
  `window.sendEvent` / `NSApp.postEvent` were inconclusive. Typing faster than ~30 ms/key while a previous
  burst is still queued garbled input (`roroto`, `^T^H`). Good enough for a "Type Text…" or
  "Send ⌃⌥⌫" menu item, not a test harness.
- **AppKit treats bare positional argv as files to open**, and SwiftUI then opens **no** launch window
  (`NSApp.windows == []`, scene body evaluated but no view). Flag-style args (`-name alpine`, i.e.
  NSArgumentDomain) fixed it. Velox will open `.veloxvm` documents and `velox://` URLs: opening one must not
  leave the app with no window.
- **SwiftUI restores a `WindowGroup` window's last frame** across launches (the Fedora run started at the
  1000x668 left over from the Alpine run). With auto-reconfigure on, the guest's boot resolution follows a
  stale window.
- **RSS is misleading for VZ processes**: Fedora XPC RSS 102 MiB vs `footprint` 3109 MB. Use
  `ri_phys_footprint`.
- **The XPC pid changes on every start of the same `VZVirtualMachine`.**
- **No Xcode on this Mac**, only the CLT. The SDK-27 SwiftUI `@State` macro doesn't build there (Velox's
  `toolchain.sh` probe: "can't compile SwiftUI's @State … ships only with Xcode"). The spike avoids `@State`
  (`@Observable` and `@Environment` build fine), so the GUI itself can't be built on this machine as-is.
  Also, `source Scripts/toolchain.sh` from **zsh** dies on the `Xcode-27*.app` glob (`no matches found`).
  The scripts use bash, so this only bites interactive zsh users.
- The guest clock was right with no injection (`date` in Alpine = host UTC).
- Alpine prints nothing on `hvc0` without `console=hvc0`; Fedora runs `serial-getty@hvc0` by default.

## Plan changes (concrete edits to the approved plan)

1. **`VMManager` VM isolation:** model the per-VM runtime as an `actor` whose `unownedExecutor` is its
   `DispatchSerialQueue` (`dev.velox.vm.<id>`), and create the VM with that queue. VZ delegate/observer/KVO
   shims re-enter with `assumeIsolated` and pass only Sendable values. This gives compile-time "never off
   the VM queue" with zero `@unchecked`. Add to "VMManager — extended": *"VM state lives in an actor on the
   VM queue (custom executor); no `@unchecked Sendable` around `VZVirtualMachine`."*
2. **Quit path (VeloxApp / `QuitPlan` / `shutdownForTerminate`):** while `.terminateLater` is pending,
   neither `DispatchQueue.main.async` nor `MainActor` Tasks run. `shutdownForTerminate(plan:completion:)`
   must drive each VM through plain GCD on its VM queue and deliver `NSApp.reply(toApplicationShouldTerminate:)`
   via `CFRunLoopPerformBlock(CFRunLoopGetMain(), commonModes)` + `CFRunLoopWakeUp`, never via `await`
   or `DispatchQueue.main`. Add this as a binding line in the CLAUDE.md §14 draft.
3. **Thumbnails (MachineBundle "thumbnail", Checkpoints, stopped overlay):** capture by locking
   `_VZFramebufferView`'s `CALayer.contents` IOSurface and copying it as `.noneSkipFirst` BGRA (≈0.5 ms, no
   TCC). Capture on events only (window close, Shut Down/Suspend request before the stop, checkpoint,
   pause), never on a timer (§8). For thumbnails while no window is open (menu-bar VMs tab, table hover), keep
   one never-shown borderless `NSWindow` hosting a `VZVirtualMachineView` bound to the same adaptor,
   `automaticallyReconfiguresDisplay = false`. A bare windowless view gets no frames. Fall back to the last
   saved PNG if the surface lookup fails (private view hierarchy).
4. **Machine window:** closing tears down only the view (`dismantleNSView` → `adaptor = nil`); keep the
   adaptor in `MachineSession` and reuse it on reopen and across stop/start (no rebind needed after a
   restart). Hidden/minimized windows keep rendering. Add "Machine windows that open at a document/URL open
   must still produce a window" to the `.veloxvm`/`velox://vm/` items.
5. **Linux display:** keep `automaticallyReconfiguresDisplay` **opt-in for Linux** (as planned) and add to
   `MachineSpec.display`: an explicit boot size used when auto-resize is off, so a SwiftUI-restored window
   frame doesn't pick the guest's boot resolution. Document that END ≠ guest adopted, and that GNOME may
   leave stale regions.
6. **Shut Down:** `requestStop()` was ignored by both live guests. The plan's "guest shutdown → force after
   deadline" must apply to *every* Shut Down (toolbar, menu bar, quit), with a visible "Force Stop" once the
   deadline passes. Say this in `MachineSession.shutDown(deadline)`.
7. **`VMProcessProbe` / sampler:** report memory as `ri_phys_footprint`, not RSS (102 MiB vs 3.1 GB measured),
   and re-resolve the XPC pid on every start of an own VM (it changes on restart).
8. **Optional "Type Text…" / "Send ⌃⌥⌫" in the Media/Keyboard menu:** feasible in-process via
   `view.keyDown(with:)`, no Accessibility permission. Send `"\r"` for Return and device-dependent modifier bits,
   and pace keys.
9. **Build prerequisite:** Phase 0/1 GUI work needs Xcode 27 on the build Mac (the SDK-27 `@State` macro).
   This Mac has only the CLT.

## Manual checks

1. **Mouse input (absolute pointer):** `cd Spikes/VMWindowSpike && swift build && ./make-app.sh` (it writes
   `scratch/VMWindowSpike.app`), then
   `scratch/VMWindowSpike.app/Contents/MacOS/VMWindowSpike -name fedora -iso ~/.velox/cache/images/Fedora-Workstation-Live-45-1.4.aarch64.iso -mem 3072 -cpus 2`.
   Wait for the GNOME desktop. Move the pointer over the window: the guest cursor must track the host
   cursor 1:1 at all four corners, also after resizing the window. Click "Activities", scroll in it.
2. **Keyboard typing (real HID):** same VM, open Terminal in GNOME (Super key → "Terminal"), type
   `echo Hello_World-123 | sudo tee /dev/hvc0` (the live user has passwordless sudo) with Shift/symbols and press Return. The text must appear in the guest
   and in `scratch/fedora/console.log`. Repeat with a non-US host layout if you use one.
3. **capturesSystemKeys = true:** click into the VM view, press ⌘Tab, ⌘Space, ⌃→ (Space switch) and
   ⌘H. Expected: the guest receives them (GNOME shows its switcher/overview) and macOS does not switch
   apps or Spaces. Then `echo "syskeys off" > scratch/fedora/cmd`, repeat: macOS handles them. Note whether
   ⌘Q quits the host app in both modes.
4. **Retina sizing:** on a Retina display run `echo info > scratch/fedora/cmd` and `resize 1000 700`. Check
   `VM-queue display.sizeInPixels` is 2x the window points (this Mac's display is 1x, untested).
5. **Live resize by drag:** drag the window corner continuously for 3 s. `scratch/fedora/events.log` should show
   BEGIN/END pairs and no stall in the guest. Then full screen (green button) and back.
6. **Cleanup:** `echo quit > scratch/fedora/cmd`, then `rm -rf Spikes/VMWindowSpike/scratch`.
