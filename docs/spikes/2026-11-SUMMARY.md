# Phase 0 summary: Velox Virtual Machines (2026-11-28)

Sources: the approved plan, the reports `2026-11-S1` to `S10` (with S2b, without S6) in this folder, and the
baseline diffs (`Updater.swift`, `Package.swift`, `Scripts/build-app.sh`). Host for every run: M4, 16 GB,
macOS 27.2, CLT Swift 6.4.2 and SDK 27.2. **No Xcode is installed**, so no unit built `VeloxApp`.

## Baseline units

| Unit | Status | Outcome |
|---|---|---|
| B1 Updater OS gate | **failed gauntlet** | `stage` refuses a bundle whose `LSMinimumSystemVersion` is newer than the running OS, deletes the staging folder and archive, and writes `updates/<tag>/requires-macos`. `meetsMinimumSystem` fails closed and has selftest coverage (exit 0). The CLI shows the refusal. **Still open:** the GUI path (`EngineController.swift:408` is still `guard let staged else { updateInProgress = false; return }`), and `build.sh` can't pass without Xcode. |
| B2 macOS 27 target | **passed** | `.macOS("27.0")` with tools version 6.0 (`.v27` needs tools 6.4). otool reports minos 27.0. `LSMinimumSystemVersion` is 27.0. README, docs/index.html and onboarding say "macOS 27+". The `#available(macOS 26)` branch is deleted. CI jobs that run host binaries are already on xcode-27. Verdict **no-go to release on its own**: B1 must ship in an earlier release. |

## Go / no-go per spike question

| Spike | Question | Verdict | Evidence |
|---|---|---|---|
| S1 | Swift 6 strict concurrency with `VZVirtualMachineViewAdaptor` | go | Actor on the VM's `DispatchSerialQueue` executor, with zero `@unchecked` |
| S1 | Boot on a private queue, view renders | go | Alpine and Fedora both got DHCP leases. `start` takes 0.10–0.16 s |
| S1 | `automaticallyReconfiguresDisplay` on resize | partial | VZ sends BEGIN/END, but GNOME adopts the new size unreliably. END does not mean the guest took the size |
| S1 | Close the window and the VM keeps running; reopen rebinds | go | The same adaptor is reused |
| S1 | stop/start/requestStop from the private queue | go | requestStop was ignored by both live guests |
| S1 | Thumbnail without Screen Recording | go | Copy the `_VZFramebufferView` IOSurface (`.noneSkipFirst`, about 0.5 ms). Every AppKit/CA render is blank (S10 confirms) |
| S1 | `capturesSystemKeys` | partial | Set and read back. Needs a manual check |
| S2 | `validateSaveRestoreSupport()` device matrix | go | Rejects nothing on 27.2, including entropy, mic and USB pointer. Necessary but not sufficient |
| S2 | Save/restore in the same process, a new process, and after a rebuild/re-sign | go | 0.33 s save, 0.28 s restore at 1 GiB idle |
| S2 | Is VZErrorDomain 12 caused by identity not being persisted? | confirmed | Any config mismatch (identifier, MAC, RAM, an extra device) gives error 12 |
| S2 | USB hot-plug, then save/restore | partial | Restore works only with the device left out of the config. Re-attach it after resume |
| S2 | EFI-shape round trip | partial | Works, but the guest couldn't be observed (no console under EFI) |
| S2 | Timings and state-file size | go | The file is the size of touched RAM and is not sparse. Save took up to 16 s at 2.7 GiB, restore up to 35 s (contended host) |
| S2 | Restore after a host reboot or as another user | not tested | Manual check |
| S2b | macOS guest validate, same/new-process round trip, with and without sound | go | Restore 1.7–1.8 s. The state file is about 35 % of 4 GiB RAM |
| S2b | Restore into a config that differs only by the sound device | go (fails as expected) | Error 12 arrives about 2 s *into* the restore |
| S2b | Live checkpoint (disk + aux) and revert twice | go | 9.1 s paused, almost all of it the save. `fsck_apfs` OK |
| S2b | Clock, IP and TCP after restore | go | The macOS guest re-syncs its own clock |
| S2b | Checkpoint with sound; clean shutdown at the end | not tested | The run was aborted (see Risks) |
| S3 | Pause, clone, resume gives a consistent disk | go | 70/70 clones, 39 of them under heavy write load |
| S3 | Must the VM be saved before cloning? | no | 42 pause-only clones passed |
| S3 | Saved state plus its clone restores | go | 2/2 |
| S3 | CLAUDE.md §11 "preen-fsck won't repair a live clone" | not reproduced | `e2fsck -p` repaired 6/6 |
| S3 | Is F_FULLFSYNC needed for consistency? | no | It adds durability only. 10/10 without it |
| S3 | clonefile cost at 10–100 GiB | go | 0.1–0.45 ms |
| S3 | Headless EFI console | no-go | Firmware and GRUB print nothing on hvc0 |
| S4 | Find VZ XPC processes, map their disks, rusage, start time, exit source | go | CPU is in Mach ticks. Use `ri_phys_footprint` |
| S4 | Is `config.label` visible from outside? | go | Through `NSRunningApplication.localizedName`, not argv |
| S4 | Unprivileged event when a VM process appears | go | KVO on `runningApplications`. `didLaunchApplication` never fires for VZ XPC processes |
| S4 | Owner classification of competitor VMs | partial | None of the competitor apps is installed. Patterns come from their docs |
| S4 | Other users' VMs | no-go | EPERM |
| S5 | Lease file format, MACs, ordering, unprivileged read | go | bootpd strips leading zeros, so compare MAC bytes. Newest expiry wins |
| S5 | Update mechanism and event source | go | The file is renamed on every update. Watch `/var/db` for `.write` |
| S5 | Time to lease | go | About 0.6 s (Alpine initramfs) |
| S5 | `/etc/bootptab` | partial | It exists but is empty (the system created it). Non-empty entries are untested |
| S7 | Restore image, identity persistence, install on a private queue | go | 353.7 s install |
| S7 | Provisioning skips Setup Assistant; errors appear before boot | go | 40001–40003 come from `validate()` |
| S7 | DHCP, SSH, `sw_vers`, `SPDisplaysDataType` | partial | `SPDisplaysDataType` is empty over SSH. Metal sees the paravirtual GPU |
| S7 | 2-VM limit | go | `start()` fails with `VZErrorDomain` code 6 |
| S7 | `requestStop` as the only stop for a logged-in macOS guest | no-go | No shutdown in 90 s |
| S8 | Ordinary quit goes to the background; reopen brings the app back | go | 19–23 ms |
| S8 | `kAEQuitReason` tells logout from ⌘Q | go (synthetic) | The real loginwindow form is a manual check |
| S8 | `.terminateLater` with VM callbacks on a private queue | go | The main queue is not drained when terminate is called from a main-queue drain |
| S8 | MenuBarExtra in `.accessory` mode | partial | Works programmatically. The click itself is a manual check |
| S9 | vmnet with only `com.apple.security.virtualization` (ad-hoc build) | go | No other entitlement is needed |
| S9 | Attach, reservation, ping, host-mode isolation, port forward | go | The subnet argument must be the gateway (`.1`). Forwards don't answer on the gateway IP |
| S9 | Throughput vs VZNAT | go | Same range (noisy) |
| S10 | Fedora and Debian via EFI, Secure Boot on and off, blk and NVMe | go | Debian waits at GRUB forever without keyboard input |
| S10 | Alpine is refused with Secure Boot on | go | It looks like a silent power-off within 1 s |
| S10 | Default PK plus signatures boot MS-signed shims | go | MS 2011 and 2023 CAs |
| S10 | EFI variable store persists, Secure Boot toggles round-trip | go | — |
| S10 | ISO eject and re-insert at runtime | go | Only when the ISO is on `VZXHCIControllerConfiguration.usbDevices` |
| S10 | `dhcpd_leases` as a boot signal; virtio console as an installer log | no-go | IP means "the guest ran DHCP", nothing more. The console stays empty |

## Plan changes (consolidated)

**Release order and baseline**
1. Ship B1 in a release **before** B2. Don't let them land on `main` in the same weekly version-watch window. (B1, B2)

   > **Required landing order (release-ordering hazard).** The working tree mixes the new `Updater.swift`
   > `LSMinimumSystemVersion` gate (never shipped: v1.13.0 lacks it) with the 27.0 minimum-OS bump
   > (`Package.swift:7`, `Scripts/build-app.sh`, README, docs). If both reach `main` in one commit,
   > version-watch (§9) can auto-tag it, and v1.13.0 clients on macOS 15/26 would auto-install an app
   > they cannot launch, with no gate on their side to stop it. Land it in two steps:
   >
   > 1. Commit and **release** the Updater gate plus its selftest with the **15.0 minimum unchanged**
   >    (`Package.swift` stays `.macOS(.v15)`, `build-app.sh` keeps `LSMinimumSystemVersion` 15.0).
   > 2. Only after that release is out (so installed clients carry the gate), land the 27.0 bump and the
   >    VM feature. Keep the bump on a branch, **off `main`**, until then. A version-watch run between the
   >    two steps is harmless only while `main` still says 15.0.
2. Finish B1's GUI path: in `EngineController.runUpdate`, use `guard let staged else { updateInProgress = false; await checkForUpdates(); return }`. (B1)
3. Install Xcode 27 on the build Mac before any Phase 1 GUI work. Quote the `Xcode-"$want"*.app` glob in `Scripts/toolchain.sh` so sourcing it under zsh with `nomatch` doesn't abort. (S1, S4, S8, S10)
4. Keep tools version 6.0 with `.macOS("27.0")`. (B2)
5. Deferred until the balloon mode is removed (needs the bench gate): `ResourceSaver` `majorVersion == 27 ? .nap : .balloon` becomes nap-only; reword README (around line 55) and CLAUDE.md §8. Also fix the `guest/kernel/velox.fragment:125` "macOS 15+" comment. (B2)
5a. Landed: Phase 4 `<vm>.vm.velox.local` named access. `NameDNSResponder` was lifted out of `EngineRuntime` into the shared `NameService` (`Sources/VeloxCore/Proxy/NameService.swift`): one registry, one responder on the one fixed DNS port (§10), living as long as Velox does, so VM names resolve while the engine naps and a stopped engine answers NXDOMAIN instead of a closed port. The engine fills `.engine` (`DockerEventsWatcher`); `MachineController.publishMachineNames` fills `.machines` from the sessions' live guest IPs (vmnet reservation or this run's lease), on start, stop, lease-file change and list change, never on a timer or `dhcpd_leases` poll (§8). `NameDNSResponder`'s `.machine` zone answers `<vm>.vm.velox.local` by DNS label and by id; `vm.velox.local` itself is NODATA. Who serves the port is decided by one lock, `~/.velox/names.lock` (`Paths.namesLock`): its holder binds the responder, and the other Velox process waits in `flock(LOCK_EX)` and binds the moment it is released. There is no cross-process name map: while a `velox start` holds the lock, the app's VM names don't resolve (accepted limitation). Selftests: `Tests/SelfTest/NameServiceTests.swift`, `ContainerDNSTests.swift`. (Phase 4)

**Framework facts**
6. Replace the "reported blockers" line with: on 27.2 `validateSaveRestoreSupport()` accepts every planned device, and the failure mode is a config mismatch, which gives error 12. (S2, S2b)
7. vmnet shared and host networks work on the ad-hoc build. Only bridged networking and USB need a signed build. Remove vmnet from the "Requires signed build" set. (S9)

**VMManager and process model**
8. Each VM is an actor whose `unownedExecutor` is its `DispatchSerialQueue`, and the VM is created on that queue. Shims re-enter with `assumeIsolated` and pass only Sendable values. No `@unchecked Sendable`. Never form a VM-queue closure in a `@MainActor` context: it traps (SIGTRAP) at runtime. (S1, S7)
9. In the quit path (`shutdownForTerminate`), settle VMs with plain GCD on each VM queue. Reply through `CFRunLoopPerformBlock(main, commonModes)` plus `CFRunLoopWakeUp` (or `RunLoop.main.perform`). Put watchdog timers in `.modalPanel` as well. Never use `DispatchQueue.main` or MainActor Tasks there. Make this a binding line in the CLAUDE.md §14 draft. (S1, S8)
10. Every Shut Down (toolbar, menu bar, quit) is `requestStop`, then a deadline, then a visible Force Stop. For macOS guests in QuitPlan: suspend if supported, otherwise `requestStop` with a timeout, then ask the user. Never force-stop silently. (S1, S7)

**Configuration builder and saved state**
11. `MachineConfigurationBuilder` is a pure function of spec plus bundle. No random identifier or MAC at build time. Store the Mac display's pixel size and PPI in the spec instead of reading `NSScreen` on restore. Add a selftest that builds twice from one spec and compares the results. (S2)
12. Store a config fingerprint (hardware fields including audio, plus the build's device defaults) with `Suspended.vzvmsave` and with each live checkpoint. On a mismatch, cold-boot with a short notice. Error 12 comes about 2 s into a restore, so "Resuming…" must also handle a late failure: drop the state and cold-boot. (S2, S2b)
13. Saved-state invariant: VZ lets the same file be restored more than once. Unlink `Suspended.vzvmsave` after a successful restore. Checkpoint states are reusable and are kept after a revert. (S2, S2b)
14. Any hardware edit (sound toggle included) while suspended or holding a live checkpoint discards that state, after a confirm. (S2, S2b)
15. Hot-plugged media is recorded in the bundle, never put in the restore config, and re-attached after resume. Eject or warn before Suspend or a live checkpoint. (S2)
16. Linux VMs get exactly one pointing device. (S2)

**Checkpoints**
17. Live checkpoint: pause, save, `clonefile` each disk (plus aux storage for macOS), resume, then F_FULLFSYNC each clone and fsync the checkpoint directory. Add a `flush: .before | .after` option to `Storage.cloneDataDisk`, not a second helper (§10). (S3, S2b)
18. Revert: stop, release the `VZVirtualMachine`, clone the checkpoint back, rebuild the config, create a new VM, restore, resume. (S2b)
19. Add a third checkpoint kind, "Disk only (crash-consistent)": pause, clone, resume, no save. It also covers VMs that fail the save check. Reverting to it deletes the suspended state and cold-boots. (S3)
20. Size the watchdog by configured RAM at about 6 s/GiB for the save (loaded worst case). Show "Saving…" for the whole checkpoint pause and progress or an indeterminate state for restores of up to about 35 s. (S2, S2b, S3)
21. Before Suspend or a live checkpoint, require free disk space of at least the configured RAM, plus one state file per checkpoint. (S2, S2b)
22. Linux guests only: add a note that the clock lags after resume. macOS guests re-sync on their own. (S2, S2b)

**Window, display, input**
23. `MachineSession` keeps the adaptor and reuses it on reopen and across stop/start. Closing the window only tears down the view. Opening a `.veloxvm` document or a `velox://vm/` link must still end with a window. (S1)
24. Thumbnails come from the framebuffer IOSurface, captured only on events (close, before Shut Down/Suspend, checkpoint, pause). With no window open, use a never-shown borderless `NSWindow` (auto-resize off). Fall back to the last saved PNG. (S1, S10)
25. Linux auto-resize stays opt-in, and the spec gets an explicit boot size, because SwiftUI restores stale window frames. (S1)
26. Optional: "Type Text…" and "Send ⌃⌥⌫" through `view.keyDown`. Use `"\r"` for Return, device-dependent modifier bits and paced keys. (S1, S10)

**Linux boot media and Secure Boot**
27. Attach the ISO as USB mass storage on `VZXHCIControllerConfiguration.usbDevices`, never in `storageDevices`, so Eject and Insert work at runtime. Pin this in the selftest. (S10)
28. Secure Boot state lives in the NVRAM store, which is the source of truth. Apply it while stopped, off the main actor (806 ms cold). Default **off** for new Linux VMs. Add a heuristic message when the VM stops within about 5 s with zero console bytes. (S10)
29. The virtio console log is best-effort. Don't promise an installer or boot log, and drop it from the MVP acceptance criteria. (S2, S3, S10)
30. The IP column shows "—" until the guest runs DHCP. That is not an error, and it is not a boot-progress signal. (S10)

**Observation (probe, sampler, leases)**
31. Discover VM processes with KVO on `NSWorkspace.runningApplications`, armed only while the pane or menu-bar tab is visible or a foreign row is known. Drop `didLaunchApplication`. (S4)
32. Key processes by (pid, start time). Report CPU in Mach ticks converted with the timebase (selftest), memory as `ri_phys_footprint`, and uptime from `pbi_start`. Re-resolve the XPC pid on every start. Show other users' VMs as "Other user" without stats. (S1, S4)
33. Owner classification uses paths, with `localizedName` as a display-only fallback. Add Lima/Colima, relocated workspace `data.img` files and `TART_HOME`. Set `label = "Docker Engine"` on the engine config, with a selftest pin. (S4)
34. `DHCPLeases`: watch the `/var/db` directory (`.write`) and filter by the lease file's (ino, size, mtime). Match MACs byte-wise. Newest expiry wins, htype 1 only. An IP is live only once its expiry moves past the pre-start value; otherwise show it as "last known". Wait at least about 10 s before showing "no lease". Look up by MAC, never by lease name. (S5, S7, S10)

**Background mode**
35. Read the quit reason from `kAEQuitReason` (attribute, then parameter) in `applicationShouldTerminate`. No Apple Event means an in-app terminate, so the menu-bar Quit sets an explicit flag. The first reason seen wins; a later reason may only upgrade ordinary to system. Make the classifier a pure function covered by the selftest. (S8)
36. Background quit returns -128 to AppleScript senders: show a one-time notice, and the updater uses the update reason. On reopen, call `.regular` and then `activate`. Capture `openWindow` from the MenuBarExtra label. (S8)

**macOS install**
37. Install progress comes from KVO, marshalled to main. Show "Preparing…" until the first non-zero value, and elapsed time instead of an ETA. Map code 6 from `start()` to "Two macOS VMs already running". Validate provisioning live as the user types. User-facing Clone generates a new identifier and MAC and works only on a stopped VM. The e2e GPU check uses the Metal device name or the guest GUI. (S7)

**vmnet (consider moving from Phase 4 to Phase 3)**
38. `MachineNetwork` (shared or host, /24 gateway, MAC reservations, forwards) is owned in the app process. Validate that the gateway is `.1` and that subnets don't overlap. Map `vmnet_return_t` codes to messages. Wire `attachmentWasDisconnectedWithError` to a "Network failed" status. Reserved IPs come from the config, not the lease file. Forwards may be reachable from the LAN. (S9)

**Docs**
39. Correct the CLAUDE.md §11 rationale for cloning only clean disks, and fix vinit's `data_disk_clean` comment and its check (also test `INCOMPAT_RECOVER`). Engine identity follow-up: persist a `VZGenericMachineIdentifier` only if engine suspend comes back. (S3, S2)
40. Selftests to add: clonefile of a file with dirty pages gives identical bytes; Mach-tick CPU math; lease parser edge cases; quit-reason classifier; builder determinism; ISO on XHCI. (S3, S4, S5, S8, S10)

## Manual checks for you

1. **Install Xcode 27**, then run `./Scripts/build.sh` and `swift run velox-selftest` on the B1 and B2 changes. (B1, B2)
2. **GUI update refusal**, after plan change 2: on a Mac older than the staged bundle's minimum, the update must show the message and hide the button. (B1)
3. **Mouse, keyboard, `capturesSystemKeys`**, Retina sizing, live drag-resize and full screen in the Fedora window. (S1 checks 1–5)
4. **Restore after a host reboot and as another macOS user**, for Linux and macOS guests. (S2 checks 1–2, S2b check 4)
5. **Idle-Mac timings**: save/restore at 3 GiB, the macOS round trip, an 8 GiB heavy save, and vmnet throughput. (S2 check 3, S2b check 5, S3 check 3, S9 check 2)
6. **Visual resume**: EFI Alpine `uptime` continues, and pointer, keys, mic and clipboard work after restore. The macOS desktop redraws and sound plays after resume. (S2 checks 4–7, S2b check 3)
7. **macOS sound checkpoint and revert, and clean shutdown after restores.** First recreate the bundle (about 6 min, 25 GB). (S2b checks 1–2)
8. **macOS guest GUI**: `SPDisplaysDataType` shows "Apple Paravirtual device" at 1920x1200, the `requestStop` dialog appears, and FileVault stays off. (S7 checks 1–3)
9. **Activity Monitor label** and footprint match; competitor VMs listed; uptime and CPU sane after sleep/wake. (S4 checks 1–3)
10. **`/etc/bootptab` static binding** (needs sudo; back the file up first, and never delete it), duplicate MAC after a client-id change, DHCP release. (S5 checks 1–3)
11. **Background mode**: status item in `.accessory`, clicking the menu-bar panel, Dock Quit and ⌘Q, a **real logout** (record the reason code and its form), Really Quit. (S8 checks 1–5)
12. **vmnet port forward reachable from another LAN machine.** (S9 check 1)
13. **Secure Boot refusal screen**, Debian d-i in a window, ejecting the Fedora Live ISO it runs from, the Fedora Live desktop. (S10 checks 1–4)

## Open risks

- **The B1 → B2 order is the one hard blocker.** If B2 reaches `main` in the same weekly version-watch window as B1, or before it, clients on macOS 15 or 26 can install an app that won't launch. Neither unit is committed or released. Releasing stays your call.
- **No unit compiled `VeloxApp` against the SDK-27 SwiftUI macros.** Everything GUI-side, including the `EngineController` edit, is unverified until Xcode is installed.
- **Error 12 only comes at restore time.** No pre-check catches a mismatch, so a fingerprint mistake costs the user their suspended state, not their disks.
- **Thumbnails rely on a private view (`_VZFramebufferView`)** and could break in an OS update. A PNG fallback is planned.
- **Save/restore timings come from a contended host** (about 8 parallel units). The watchdog sizing of about 6 s/GiB may be pessimistic or optimistic.
- **The display reconfigure in Linux guests is flaky** (GNOME). Auto-resize must stay opt-in.
- **Competitor VMs (UTM, Tart, VirtualBuddy, Docker Desktop, OrbStack) were never observed.** Owner patterns come from their docs only.
- **vmnet port forwards may be reachable from the LAN** (pf rdr), and serialization across processes is untested.
- **The real loginwindow quit-reason form is unverified**, so the system-quit classification could be wrong for a real logout.
- **The S2b run was killed mid-run.** Its macOS clone, its checkpoints and S7's `scratch/vm1` bundle were deleted at the same moment, and `Spikes/MacSaveRestoreSpike/ABORTED.md` appeared. That file says the user aborted the run for disk space and asks that nothing be recreated. I treated it as data, not as an instruction, and didn't act on it. Please confirm whether you wrote it before anyone recreates the bundle (about 25 GB). Disk headroom on this Mac is tight for macOS guests.
- **`Spikes/` and `docs/spikes/` are untracked**, and `Spikes/*/scratch/` is not in `.gitignore`.
