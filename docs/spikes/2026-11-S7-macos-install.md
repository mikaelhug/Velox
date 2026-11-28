# Spike S7: macOS guest install on a private queue, plus macOS 27 guest provisioning

Date: 2026-11-28. Host: macOS 27.2 (Darwin 27.2.0), Apple silicon, 16 GB. SDK: CLT `MacOSX.sdk` 27.2,
Swift 6.4.2. Restore image: `~/.velox/cache/ipsw/26B131.ipsw` (macOS 27.2.1, 26B131).
Code: `Spikes/MacInstallSpike/` (`macspike` with `probe`, `validate`, `install`, `boot`, `sigtest`;
`build.sh`, `gssh.sh` and `askpass.sh` for SSH without sshpass).

**Kept for the follow-up save/restore unit:** the installed, cleanly shut down bundle at
`/Users/mikael/Projects/Velox/Spikes/MacInstallSpike/scratch/vm1/` (`Disk.img` 64 GiB raw sparse,
31 GB allocated; `AuxiliaryStorage`; `HardwareModel.bin`; `MachineIdentifier.bin`;
`mac-address.txt` = `42:c6:5a:f5:53:86`, which leases `192.168.64.36`). The guest account is
`velox`, an admin, with auto-login and Remote Login on. Its password is in
`scratch/guest-password` (mode 0600). The pinned host keys are in `scratch/known_hosts`.
Boot it with `.build/release/macspike boot scratch/vm1` and run commands with
`./gssh.sh 192.168.64.36 <cmd>`.

## Verdicts

| # | Question | Verdict |
|---|---|---|
| 1 | Does `VZMacOSRestoreImage.load` + `mostFeaturefulSupportedConfiguration` work on the cached IPSW, and what are the minimums? | **go** |
| 2 | Can we build aux storage, identifier and hardware model, persist them, and boot from them again? | **go** |
| 3 | Does `VZMacOSInstaller` work with the VM on a private serial queue, with KVO progress? | **go**: 353.7 s install |
| 4 | Does `VZMacGuestProvisioningOptions` skip Setup Assistant and give auto-login plus SSH? | **go** |
| 5 | Do provisioning errors 40001–40003 surface before boot? | **go**: `validate()` and `setGuestProvisioning` both throw them |
| 6 | Does the guest get a DHCP lease and accept SSH on 22, and do `sw_vers` and `system_profiler SPDisplaysDataType` work in it? | **partial**: lease, SSH and `sw_vers` work; `SPDisplaysDataType` is empty over SSH, while Metal sees the paravirtual GPU |
| 7 | How does the concurrency limit surface? | **go** (measured): `start()` fails with `VZErrorDomain code=6` |
| 8 | Does `requestStop()` shut a logged-in macOS guest down cleanly? | **no-go** as the only stop path: no shutdown within 90 s; a guest-side `shutdown -h now` stopped it in about 7.5 s |

## Evidence

### 1. Restore image and requirements
```
$ .build/release/macspike probe ~/.velox/cache/ipsw/26B131.ipsw
build=26B131 os=27.2.1
hw.isSupported=true minCPU=2 minMem=4294967296 hwBytes=132
host maxCPU=64 maxMem=17179869184
```

### 2 and 3. Bundle creation and install on a private queue
The config uses `VZMacPlatformConfiguration` (hardware model, a new `VZMacMachineIdentifier`, and
`VZMacAuxiliaryStorage(creatingStorageAt:hardwareModel:options: [])`) with `VZMacOSBootLoader`.
It has 4 vCPU, 4 GiB RAM, `VZMacGraphicsDeviceConfiguration` at 1920x1200 and 80 ppi, a Mac
keyboard and trackpad, and virtio-blk on a raw sparse 64 GiB `Disk.img`, created with
`FileHandle.truncate` and attached `.cached` + `.fsync`. It also has VZNAT with a persisted
random locally administered MAC, entropy and a balloon. `config.validate()` passes.
`VZVirtualMachine(configuration:queue:)` and `VZMacOSInstaller(...)` are both created inside
`q.async` on `DispatchQueue(label: "velox.spike.vm")`, and `install` is called there.
```
$ .build/release/macspike install ~/.velox/cache/ipsw/26B131.ipsw scratch/vm1 4 4 64
[08:49:45.292Z +0.40s] req minCPU=2 minMem=4294967296; using cpus=4 mem=4GiB
[08:49:45.299Z +0.41s] bundle written: mac=42:c6:5a:f5:53:86 hwBytes=132 idBytes=68
[08:49:45.319Z +0.43s] progress 0.0000 (0%) thread=bg
[08:49:45.728Z +0.84s] vm.state=4          (starting)
[08:49:48.463Z +3.57s] vm.state=1          (running; the installer boots the VM itself)
...
[08:55:39.013Z +354.12s] INSTALL OK duration=353.7s
[08:55:39.016Z +354.13s] disk logical=68719476736
```
`fractionCompleted` over time (KVO, delivered on a background thread, never main; 73 distinct
whole-percent values):

| t (s) | 0.43 | 74.9 | 82.3 | 116 | 134 | 147 | 166 | 184 | 319 | 322 | 354 |
|---|---|---|---|---|---|---|---|---|---|---|---|
| fraction | 0.00 | 0.09 | 0.20 | 0.30 | 0.40 | 0.50 | 0.60 | 0.70 | 0.80 | 0.90 | 1.00 |

- The first 75 s show 0 %, with no progress updates while the image is prepared. The bar sits
  at about 76–80 % for about 125 s (194 s to 319 s).
- Footprint after install: `du -sh vm1/*` gives Disk.img 25G allocated (64 GiB logical) and
  AuxiliaryStorage 1.4M (33.6 MB logical). HardwareModel.bin is 132 B and
  MachineIdentifier.bin is 68 B.
- In the guest, `df -h /` shows 59Gi with 13Gi used.

### 4 and 6. First boot with provisioning, then DHCP, SSH and guest checks
`boot scratch/vm1 --provision scratch/guest-password` reads the password from the 0600 file
(it is never printed). It sets fullName "Velox Test", username "velox", logsInAutomatically and
enablesRemoteLogin, runs `validate()` and then `startOptions.setGuestProvisioning(_:)`. (In
Swift the ObjC `setGuestProvisioningOptions:error:` is renamed to `setGuestProvisioning(_:)`.)
```
[08:55:58.490Z] provisioning options set (validate ok)
[08:55:58.937Z] vm.state=1 ... START OK 0.45s
lease in /var/db/dhcpd_leases at 08:56:10 (about 12 s): name=AppleViMachine1 ip_address=192.168.64.36 hw_address=1,42:c6:5a:f5:53:86
port 22 open at 08:56:19 (about 21 s after start)
$ ssh-keyscan 192.168.64.36  ->  SSH-2.0-OpenSSH_10.5 (ed25519, ecdsa, rsa pinned to scratch/known_hosts)
$ ./gssh.sh 192.168.64.36 'sw_vers; id; ...'
ProductName: macOS / ProductVersion: 27.2.1 / BuildVersion: 26B131
uid=501(velox) gid=20(staff) groups=...80(admin)...399(com.apple.access_ssh)...
0:56  up 43 secs, 1 user, load averages: 121.41 ...
console=velox ; who -> velox console ; pgrep -> WindowServer, loginwindow, Dock, Finder (no Setup Assistant)
hw.ncpu: 4  hw.memsize: 4294967296  hw.model: VirtualMac2,1
```
- Setup Assistant was skipped, and the user is logged in at the console within 43 s of boot.
- The account is an admin; a later `sudo -S` with the password works.
- Provisioning applies once and persists. The next boot, with no provisioning options, landed
  logged in again (`console=velox`, `last`: `velox console ... still logged in`).
- `system_profiler SPDisplaysDataType` returned an **empty** list over SSH: plain text, and
  `-json` gave `"SPDisplaysDataType" : [ ]`. This held at 43 s, 2 min and 5 min on boot 1 and at
  35 s on boot 3, with rc=0 each time. `SPHardwareDataType` works over SSH:
  `Model Name: Apple Virtual Machine 1 ... Chip: Apple M4 (Virtual) ... Memory: 4 GB`.
  `launchctl asuser 501 system_profiler ...` fails with "Could not switch to audit session".
- The GPU is present and Metal sees it:
  ```
  $ ./gssh.sh … 'osascript -l JavaScript -e "ObjC.import(\"Metal\"); var d=$.MTLCreateSystemDefaultDevice(); …"'
  Apple Paravirtual device argBufTier=1 maxBufLen=2147483648
  $ ioreg -rc AppleParavirtGPU …   MetalPluginName = "AppleParavirtGPUMetalIOGPUFamily", DisplayPortCount = 1
    AppleParavirtDisplay: DisplayWidth = 1920, DisplayHeight = 1200
  ```
  The display data type is probably tied to the GUI session, so this is a manual check (below).
- Later boot without provisioning (boot 5, after two unclean stops): `START OK 0.22s`, port 22
  open 10 s after launch, the same IP `192.168.64.36` (the MAC is stable), uptime 35 s, logged
  in. `last` records the earlier unclean stop as `velox console 00:56 - crash`. APFS recovered
  without trouble.

### 5. Provisioning validation (no VM)
```
$ .build/release/macspike validate
validate[good] ok
validate[emptyFull]   VZErrorDomain code=40001 ... Full name cannot be empty
validate[emptyUser]   VZErrorDomain code=40002 ... Short name '' is not valid
validate[spaceUser]   VZErrorDomain code=40002 ... Short name 'bad user' is not valid
validate[upperUser]   ok        ("Velox")
validate[digitFirstUser] ok     ("1velox")
validate[rootUser]    VZErrorDomain code=40002 ... Short name 'root' is not valid
validate[longUser]    VZErrorDomain code=40002 (300 chars; also logs "Admin.User.isUnixNameValid can not convert to ASCII encoding")
validate[emptyPw]     VZErrorDomain code=40003 ... Password cannot be empty
validate[shortPw]     VZErrorDomain code=40003 ... Enter a password that is four characters or more.
validate[colonFull]   ok   validate[newlineFull] ok
setGuestProvisioning(bad) VZErrorDomain code=40002 ...   (same validation runs inside the setter)
```
No 4000x errors came from the real boot.

### 7. Concurrency limit
Commands:
- VM A: `vm1`, provisioned, running.
- VM B: `cp -c` (clonefile, 0.085 s) of Disk.img and AuxiliaryStorage into `vm2/`, booted with
  the **same** machine identifier and hardware model and a different MAC.
- VM C: a third clone with `--new-id`.
```
boot2: vm.state=4 -> vm.state=1  START OK 0.29s        (2nd macOS VM, same identifier: allowed; leased …:99)
boot3: vm.state=4 -> vm.state=3 (+0.29s)
       START FAILED: VZErrorDomain code=6 The number of virtual machines exceeds the limit.
       The maximum supported number of active virtual machines has been reached.
```
- The limit surfaces only at `start()`. Init and `validate()` succeed, and the state goes
  starting(4) → error(3) about 0.3 s later, with the error passed to the start completion
  handler. Code 6 is `VZErrorVirtualMachineLimitExceeded`.
- The limit is system-wide: A, B and C were separate processes.
- At 08:58 (B running) `ps` showed 4 VZ XPC processes, A and B plus two Linux VMs from other
  units. The limit therefore appears to count macOS guests only. I did not prove that at the
  exact moment C failed.
- Two concurrent VMs with the same `VZMacMachineIdentifier` are not rejected.
- The clones were deleted afterwards. They were taken from a live disk, so they were
  crash-inconsistent and used only for this start test.

### 8. Stopping
- `requestStop()` with `canRequestStop=true`, on a guest logged in for 72 s: no state change
  within 90 s. It acts as a power-button press, and a logged-in macOS guest most likely shows
  its shutdown dialog (not seen; see Manual checks).
- Guest-side clean shutdown:
  `ssh … 'sudo -S -p "" shutdown -h now' < scratch/guest-password` sent at 09:08:01.56 printed
  "System shutdown time has arrived", and `vm.state=0` (stopped) followed at 09:08:09.07, about
  7.5 s. The bundle was left in that clean state.

## Measured numbers
- Install: **353.7 s** (about 5.9 min) from a local IPSW, 4 vCPU / 4 GiB.
- Allocated disk after install: 25 GB; 31 GB after three boots.
- `start()` completion: 0.45 s on the provisioning boot, 0.22–0.29 s on later boots.
- DHCP lease: about 12 s after start (boot 1).
- SSH reachable: about 21 s (provisioning boot) and about 10 s (later boot).
- Logged in and Finder up: under 43 s.
- Guest load average is above 100 for the first 1–2 minutes (Spotlight and first-boot work).
- Host XPC RSS for one running macOS guest: 3.1–4.7 GB with 4 GiB configured.
- Clean shutdown from the guest: about 7.5 s.
- `clonefile` of the 64 GiB disk: 0.085 s.

## Gotchas
1. **Swift 6 isolation trap on the VM queue (crashed the spike twice).**
   - What happened: top-level code is `@MainActor`, and a `DispatchSource.setEventHandler`
     closure created there inherits MainActor isolation. When it runs on the VM queue, Swift 6's
     runtime check raises **SIGTRAP**: `sigtest` exit status 133, and the boot processes died
     silently when signalled. That hard-killed the VM (process death = power pull).
   - Fix: handle on `.main` and hop explicitly with `q.async`, which takes a `@Sendable`
     closure.
   - VZ's own callbacks (KVO `observe`, `start`/`install` completions) are Sendable and ran on
     the queue without trouble.
   - Lesson for `VMManager`: every closure that runs on the VM queue must be formed in a
     nonisolated or `@Sendable` context, or the type must be nonisolated. Otherwise a
     `@MainActor` class's closures trap at runtime, not at compile time.
2. `setGuestProvisioningOptions:error:` is imported into Swift as `setGuestProvisioning(_:)`.
3. **Use `@preconcurrency import Virtualization`.** Without it, Swift 6 rejects capturing a
   `VZVirtualMachineConfiguration` or start options into `q.async`.
4. `requestStop()` does not shut down a logged-in macOS guest. The UI needs both "Shut Down"
   (`requestStop`, which shows the guest's dialog) and "Force Stop" (`stop()`). Per-VM stop
   policy (QuitPlan) must not wait on `requestStop` with no timeout.
5. Killing the host process kills the VM uncleanly. macOS recovered, and `last` shows `crash`.
6. `SPDisplaysDataType` is empty over SSH. Verify the display in the guest GUI instead (manual
   check), or use Metal or `ioreg` for headless evidence.
7. Install progress sits at 0 % for about 75 s and then stalls around 76–80 % for about 2 min.
   The UI should show "Preparing…" before the first non-zero value, and a fraction with elapsed
   time rather than an ETA.
8. `Scripts/toolchain.sh` refuses on this Mac (`no matches found: /Applications/Xcode-27*.app`).
   Spikes build with the CLT 27.2 SDK, as the other spikes did.
9. Provisioning accepts usernames that start with a digit or contain uppercase letters
   (`1velox`, `Velox`). For a professional UI, validate the username in the app with the same
   rules macOS uses, or simply show the VZ error text.
10. The lease name is `AppleViMachine1` for every guest, so look the IP up by MAC, never by name
    (consistent with S5).

## Plan changes
- **`MacInstaller.swift` / `VMManager.install`:**
  - Keep the installer and the VM on the private queue (works as planned).
  - Report `fractionCompleted` via KVO, which arrives off-main, and marshal it to main for
    the UI.
  - Show an indeterminate "Preparing…" state until the first non-zero value.
  - Expected install time: about 6 min from a cached IPSW.
- **Concurrency-limit error:** map `VZError.virtualMachineLimitExceeded` (code 6) from the
  `start()` completion, not from `validate()`, to "Two macOS VMs already running" (short, §13).
  The check cannot be done up front, so pre-count running macOS guests via `VMProcessProbe`
  only as a hint. Note in the plan that this error comes from start.
- **`VMManager` isolation:**
  - Declare it `nonisolated` (or make its queue-side methods `nonisolated`).
  - Form every closure that runs on the VM queue (signal/dispatch sources, `q.async` bodies)
    in a non-MainActor context.
  - Add a selftest or a comment stating that a MainActor-inherited closure on the VM queue
    traps (SIGTRAP) under Swift 6.
- **Stop semantics:** `requestStop()` on a macOS guest shows the guest's dialog. QuitPlan's
  "settle each VM" for macOS guests should be: suspend (save) if supported, otherwise
  `requestStop` with a timeout, then ask the user before `stop()`. Never force-stop silently.
- **Provisioning UI:**
  - Run `VZMacGuestProvisioningOptions.validate()` live as the user types and show its
    `localizedFailureReason` (codes 40001/40002/40003).
  - It is cheap (under 1 ms) and needs no VM.
  - The password is passed straight through and never stored (as planned). The spike confirms
    no secret is needed after first boot: auto-login and Remote Login persist in the guest.
- **E2E check in the plan's test section:** replace "guest `system_profiler SPDisplaysDataType`
  shows the …" (over SSH) with a guest-GUI check, or with the Metal `MTLCreateSystemDefaultDevice`
  name "Apple Paravirtual device" via SSH, which works headless.
- **Clone:** `clonefile` of a macOS bundle (disk + aux) boots as a second VM even with the same
  machine identifier. A user-facing "Clone" should still generate a new `VZMacMachineIdentifier`
  and MAC, and should clone only a stopped VM.

## Manual checks
1. **Display in the guest GUI:**
   - Run `cd Spikes/MacInstallSpike && .build/release/macspike boot scratch/vm1`. It is
     headless, so to see pixels attach a `VZVirtualMachineView` (the VMWindowSpike harness) to
     the same bundle.
   - In the guest, open Terminal and run `system_profiler SPDisplaysDataType`.
   - Expect "Apple Paravirtual device" and a 1920x1200 display.
   - Eyeball that the desktop rendered, with no Setup Assistant.
2. **`requestStop` dialog:**
   - With the guest visible and logged in, send `kill -USR1 <macspike pid>`.
   - Confirm the guest shows its "Shut Down / Restart / Sleep" dialog.
   - Click Shut Down and confirm `vm.state=0` appears in the log.
3. **Auto-login after a password change:** this is outside the spike; if the plan surfaces it,
   confirm that FileVault stays off by default in a provisioned guest
   (`fdesetup status` over SSH needs sudo).
