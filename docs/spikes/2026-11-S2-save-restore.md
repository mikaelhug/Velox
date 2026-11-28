# Spike S2: save/restore (2026-11-28)

**Host:** Apple M4, 16 GB, macOS 27.2 (Darwin 27.2.0). Other spike units were running at the same time, so the timings are noisy (see §3).
**Code:** `Spikes/SaveRestoreSpike/` (throwaway). `build.sh` builds the spike and ad-hoc signs it with `Resources/Entitlements/velox.entitlements`. `prep.sh` extracts Alpine's kernel and initramfs. `srspike matrix` runs part 1. `srspike run --steps …` runs parts 2 and 3.
**Toolchain:** no Xcode is installed (`ls -d /Applications/Xcode*` matched nothing). `Scripts/toolchain.sh` therefore refuses to run: its SwiftUI `@State` probe fails on the Command Line Tools. The spike has no SwiftUI, so it was built with the CLT's Swift 6.4.2 against the macOS **SDK 27.2** (`PlistBuddy … SDKSettings.plist` → `27.2`).
**Guest:** Alpine virt 3.24.4 aarch64 live ISO, attached as **USB mass storage**, plus a 1 GiB raw scratch disk on virtio-blk (`.cached` + `.fsync`), one VZNAT NIC and a virtio console on `hvc0`. 2 vCPUs. All scratch state was deleted afterwards (`rm -rf scratch .build`), and `pgrep -fl "srspike|othername"` found no spike processes left.

## Verdicts

| # | Question | Verdict |
|---|---|---|
| 1 | Device matrix: does `validateSaveRestoreSupport()` reject any device we plan to use? | **go**. On 27.2 it rejects **nothing** that `validate()` accepts, for either shape. The "reported blockers" (entropy, audio input, USB absolute pointer) all pass. |
| 2a | Save → stop → restore → resume in the same process | **go**. The guest really resumes. |
| 2b | Restore from a new process | **go** |
| 2c | Restore after a rebuild and re-sign (new ad-hoc cdhash), and from a copy with a different signing identifier | **go** |
| 2d | Is VZErrorDomain 12 caused by a non-persisted identity? | **confirmed**. A fresh `machineIdentifier` gives 12 "invalid argument", and so does a fresh MAC. Any config difference (RAM size, one extra vsock device, an extra USB disk) gives the same error. |
| 2e | Save/restore with a hot-plugged USB mass storage device | **partial**. The save succeeds. The restore succeeds **only if the config does not contain the device**, and the guest then sees it unplugged. It can be re-attached after the restore. |
| 2f | EFI-booted (VZEFIBootLoader + variable store) round trip | **partial**. Save and restore across processes succeed and the VM stays running. The guest couldn't be observed, because nothing reaches any virtio serial or console port under EFI/GRUB. |
| 3 | Timings and file size at 1, 2 and 3 GiB | **go**, with caveats. The file size equals the guest RAM the guest has touched, not the configured RAM. Save runs at about 150–640 MiB/s. Restore takes about 1 s at 0.75 GiB and about 35 s at 2.7 GiB on this contended host. |
| — | Restore after a host reboot | **not tested** (the Mac must not be rebooted). See Manual checks. |

## 1. Device matrix (no boot)

`srspike matrix`. The macOS shape uses a `VZMacPlatformConfiguration` with the hardware model from `VZMacOSRestoreImage.latestSupported.mostFeaturefulSupportedConfiguration`, a fresh `VZMacAuxiliaryStorage` in scratch, a fresh `VZMacMachineIdentifier`, `VZMacOSBootLoader`, 2 CPU and 4 GiB. The Linux shape uses `VZGenericPlatformConfiguration` with a fresh identifier, `VZEFIBootLoader` with a new variable store, 2 CPU and 1 GiB. Each device was added alone to a bare config, then in combos.

```
restore image: 26B131 27.2.1 url=UniversalMac_27.2.1_26B131_Restore.ipsw
hardwareModel.isSupported=true minCPU=2 minMem=4096 MiB
Rosetta availability rawValue=2 (2=installed); nestedVirtSupported=true
```

### Single devices

"ok/ok" means both `validate()` and `validateSaveRestoreSupport()` returned without error.

| Device | macOS shape | Linux shape |
|---|---|---|
| bare (platform + boot loader + CPU/RAM) | ok/ok | ok/ok |
| entropy (virtio-rng) | ok/ok | ok/ok |
| memory balloon | ok/ok | ok/ok |
| virtio sound, output only | ok/ok | ok/ok |
| virtio sound, output + input | ok/ok | ok/ok |
| virtio sound, input only | ok/ok | ok/ok |
| USB screen-coordinate pointer | ok/ok | ok/ok |
| USB keyboard | ok/ok | ok/ok |
| Mac keyboard | ok/ok | ok/ok |
| Mac trackpad | ok/ok | ok/ok |
| Mac graphics 1920×1200@144 | ok/ok | **both fail:** `VZErrorDomain 2: … Virtual machines not using the macOS platform cannot use Mac graphics devices.` |
| virtio-gpu 1280×800 | **both fail:** `VZErrorDomain 2: … Virtual machines using the macOS platform can only use Mac graphics devices.` | ok/ok |
| VirtioFS share (rw; automount tag on macOS) | ok/ok | ok/ok |
| Rosetta share | ok/ok (sic: accepted even on the Mac platform) | ok/ok |
| SPICE clipboard port (`VZSpiceAgentPortAttachment`) | ok/ok | ok/ok |
| plain virtio console port (file handle) | ok/ok | ok/ok |
| virtio console serial port (file handle) | ok/ok | ok/ok |
| vsock | ok/ok | ok/ok |
| virtio-blk | ok/ok | ok/ok |
| NVMe | **both fail:** `VZErrorDomain 2: … NVM Express Controller device must be configured with a generic platform.` | ok/ok |
| USB mass storage at boot (ro) | ok/ok | ok/ok |
| xHCI controller (empty) | ok/ok | ok/ok |
| VZNAT NIC | ok/ok | ok/ok |
| two VZNAT NICs | ok/ok | ok/ok |
| nested virtualization | n/a (generic platform only) | ok/ok |

### Combos

Every combo passed both `validate()` and `validateSaveRestoreSupport()`:

- **macOS plan default:** blk + NAT + Mac GPU + Mac keyboard + trackpad + sound out + VirtioFS automount. It also passed with each of these added:
  - entropy
  - mic
  - vsock + balloon
  - xHCI + USB mass storage
  - USB pointer + USB keyboard instead of Mac HID
  - two NICs
- **Linux plan default:** blk + ISO USB + xHCI + NAT + virtio-gpu + USB keyboard + USB pointer + SPICE + VirtioFS + Rosetta + sound out + serial. It also passed with each of these changes:
  - USB pointer removed
  - Mac trackpad instead of the USB pointer
  - entropy added
  - mic added
  - NVMe instead of blk
  - vsock + balloon + nested virtualization added
  - two NICs
- **Spike boot shape:** ok/ok.

Runtime-only limit found later, not in the matrix: two pointing devices (USB pointer + Mac trackpad) fail `validate()` with `VZErrorDomain 2: … Number of pointing devices is greater than the maximum number supported.`

**Conclusion:** on 27.2, `validateSaveRestoreSupport()` is not a useful gate by itself. It never disagreed with `validate()`. Treat it as necessary but not sufficient. The real gate is a save that actually succeeds, plus a restore against an identical config (§2).

## 2. Real round trips (Alpine live)

**Boot method.** The EFI/GRUB path printed **0 bytes** to a `VZVirtioConsoleDeviceSerialPortConfiguration` and also to a `VZVirtioConsolePortConfiguration` with `isConsole = true`. This held with the ISO on USB and on virtio-blk. The result was `timeout waiting for ["GNU GRUB", …]` and `wc -c console.log` → `0`. The ISO's `grub.cfg` has `timeout=1` and `console=tty0 console=ttyAMA0`. So every scripted, observable run boots Alpine's own kernel with `VZLinuxBootLoader`:

- The kernel is decompressed from the EFI-zboot `vmlinuz-virt` (`prep.sh`).
- The command line is `modules=loop,squashfs,sd-mod,usb-storage console=hvc0`.
- The ISO is still attached as USB mass storage, and the initramfs mounts it (`sd 0:0:0:0: [sda] … Write Protect is on`).
- The login prompt appears about 3.6 s after `start`.

The EFI shape itself was tested separately (2f).

**How a real resume was proven.** These guest values were read before the save and after the restore:

- a random marker in `/tmp/marker`, held only in tmpfs RAM
- a 1 Hz background counter in `/tmp/counter`
- `/proc/uptime` and the guest's `date +%s`
- the NIC's IP address

A reboot would lose the marker, reset the counter and uptime, and change nothing else. Each restore also pinged the gateway, and the 2/3 GiB runs compared the sha256 of the filled tmpfs.

### 2a. Same process

`srspike run --mem 1024 --steps boot,setup,save,stop,restore,stop`

```
[before-save] host_epoch=1795855502
    6.16 11.04
    marker=m-1948-0633c110 counter=3 guest_epoch=1795855501
    192.168.64.15/24
save: saveMachineStateTo 0.327 s; file size 58724352 bytes (56 MiB) … guest RAM 1024 MiB
stop: forced stop 0.024 s
restore: restoreMachineStateFrom 0.281 s; state=2 (2=paused)
restore: resume 0.000 s
[after-restore] host_epoch=1795855504
    8.21 15.13
    marker=m-1948-0633c110 counter=5 guest_epoch=1795855504
    192.168.64.15/24
restore: guest net check: gw-ping-ok
```

After the restore, the guest console still works through **brand-new pipes**, because a new `VZFileHandleSerialPortAttachment` was attached to the restored VM.

### 2b. New process, with a 30 s gap

The first process ran `--steps boot,setup,save,stop`. After `sleep 30`, a second process ran `--steps restore,stop`.

```
[before-save] host_epoch=1795855527  marker=m-1947-2dae2fe2 counter=3 guest_epoch=1795855527
srspike build A pid 6869 steps ["restore", "stop"]
restore: restoreMachineStateFrom 0.399 s; state=2 (2=paused)
[after-restore] host_epoch=1795855560
    8.65 15.68
    marker=m-1947-2dae2fe2 counter=5 guest_epoch=1795855529
restore: guest net check: gw-ping-ok
```

**Gotcha:** the guest's wall clock is behind by the whole time it spent saved (31 s here). Uptime and the monotonic clock carry on from the save point. Velox's engine already handles this with the `ClockSync` push. A general-purpose Linux or macOS guest needs its own NTP/chrony, or an equivalent of a host push. Plan the UI copy accordingly.

### 2c. Rebuild + re-sign; different identifier

Binary A (CDHash `dd3fb172…`) saved the VM. Then `buildTag` was edited to `"B"`, the binary rebuilt and re-signed (CDHash `2c203112…`), and B restored it:

```
srspike build B pid 7137 steps ["restore", "stop"]
restore: restoreMachineStateFrom 0.326 s; state=2 (2=paused)
    marker=m-1947-8839ca1f counter=5 guest_epoch=1795855575
restore: guest net check: gw-ping-ok
```

The same save file was also restored by a copy signed `codesign -s - -i dev.other.identifier` (CDHash `faa5fb56…`), which also succeeded. The encryption key therefore does **not** bind to the code identity, so app updates and the CLI and app sharing state are fine. Per the header, it binds to the host (and user). The kernel command line is **not** part of the compatibility check either: a restore with `velox.epoch=123` added succeeded.

### 2d. Identity and config mismatches: the VZErrorDomain 12 cause

All of these ran against the same good save file (`scratch/vm3`):

| Restore config differs by | Result |
|---|---|
| nothing (third restore of the same file) | ok, `restoreMachineStateFrom 0.372 s`, marker intact |
| fresh `VZGenericMachineIdentifier` | `VZErrorDomain 12: … failed to restore with error "invalid argument"` (after 0.189 s) |
| fresh MAC | `VZErrorDomain 12: … "invalid argument"` (0.545 s) |
| fresh identifier + fresh MAC | `VZErrorDomain 12: … "invalid argument"` |
| memory 2048 MiB instead of 1024 | `VZErrorDomain 12: … "invalid argument"` |
| one extra device (vsock) | `VZErrorDomain 12: … "invalid argument"` |
| extra USB mass storage in the config (see 2e) | `VZErrorDomain 12: … "invalid argument"` |
| different kernel command line | ok |
| different binary cdhash or signing identifier | ok |

The engine's past failure matches this. `Sources/VeloxCore/VM/VMConfiguration.swift` never sets `machineIdentifier`: it only creates a `VZGenericPlatformConfiguration` when nested virtualization is on, and the default platform gets a random identifier on every `build()`. The MAC was persisted (`stableMACAddress`), but the identifier was not, so every cross-process restore got error 12 "invalid argument". The error text does not say *what* mismatched. Every mismatch looks identical.

Also notable: **VZ restores the same save file any number of times.** It neither consumes nor invalidates the file. The plan's "used once" saved-state invariant has to be enforced by Velox, because the framework won't.

### 2e. USB mass storage hot-plug

`--steps boot,setup,hotplug,readings,save,stop`:

```
hotplug: attached USB mass storage in 0.001 s; controller.usbDevices=1
hotplug: guest sees: loop0 … sda sdb vda
save: saveMachineStateTo 0.337 s; file size 56627200 bytes (54 MiB)
```

| Restore | Result |
|---|---|
| config without the device | ok. Guest `ls /sys/block` → `… sda vda`, so **sdb is gone** (surprise removal in the guest), and the host `usbDevices` count is 0 |
| config with the same disk as boot-time USB mass storage | `VZErrorDomain 12: … "invalid argument"` |
| config without the device, then `attach` again after resume | ok: `controller.usbDevices=1`, guest sees `sdb` again (`[sdb] Attached SCSI disk`) |

The rule follows: the save keeps only the configuration's devices. Hot-plugged media has to be recorded in the bundle and re-attached after `resume`. It must never be added to the restore config. In the guest this shows up as an unplug and replug, which interrupts any I/O in flight on that device. The UI should eject hot-plugged media before Suspend or a live checkpoint, or warn about it.

### 2f. EFI shape

`SRSPIKE_BOOT=efi` with extras `gpu,usbkbd,usbptr`, i.e. VZEFIBootLoader + variable store + virtio-gpu + USB HID. Steps: start, wait 15 s, save, stop. Then a new process restored and resumed it, waited 5 s, and stopped it.

```
state: 1 (1=running …) console bytes so far 0
save: saveMachineStateTo 0.470 s; file size 90181632 bytes (86 MiB)
restorebare: restore 0.281 s
restorebare: resumed
state: 1 … (after 5 s, still running; no didStopWithError)
```

This is mechanical success only. The guest's display was not visible in a headless run, so "Alpine resumed at the console" is a manual check.

### Extra: every save-validated device at once

These extras were added: `entropy, balloon, soundout, usbptr, usbkbd, gpu, virtiofs, rosetta, spice, vsock, nested, nic2, nvme`. In the guest, VirtioFS was mounted (`share`) with a file held open by a background `sleep < /mnt/s/guest.txt`, and Rosetta was mounted.

The guest saved, stopped, and a new process restored it. While it was saved, the host wrote `share/host.txt`.

```
save: saveMachineStateTo 0.366 s; file size 67112960 bytes (64 MiB)
restore: restoreMachineStateFrom 0.375 s; state=2
    marker=m-2328-d322c117 counter=6 …   gw-ping-ok
checkmounts: before-1795855695
host-wrote-while-saved          <- host-side write visible through the restored VirtioFS mount
rosetta rosettad                <- Rosetta share still readable
event0 event1                   <- USB HID input devices present
host view of guest.txt: before-1795855695 / after-1795855699   <- guest write after restore landed on host
```

Sound out + **in** (`--extras soundout,soundin`) also completed a full save → stop → restore round trip, with the marker intact. Two caveats:

- The Alpine guest has no ALSA userland, so no capture stream was open during the save.
- No microphone prompt was observed, but this was a headless run.

## 3. Timings

Before the save, guest RAM was touched by filling a tmpfs from `/dev/urandom`, which can't be compressed. `restoreMachineStateFrom` was timed with the file on the internal SSD. `pause` and `resume` both took ≤ 0.007 s in every run.

| Guest RAM | Touched | Save file | Save | Restore | Notes |
|---|---|---|---|---|---|
| 1 GiB | ~90 MiB (idle live system) | 52–64 MiB | 0.33–0.36 s | 0.25–0.40 s | many runs |
| 1 GiB | +700 MiB | 752–768 MiB | 1.21 s / 2.16 s | 0.98 s / 1.04 s | 2 runs |
| 2 GiB | +1700 MiB | 1760 MiB | 11.7 s / 7.3 s | 13.4 s / 1.87 s | 2 runs; sha256 of the fill identical after restore (`a513f3148de550b8`) |
| 3 GiB | +2650 MiB | 2752 MiB | 16.4 s / 10.1 s | 33.6 s / 35.1 s | 2 runs; sha256 identical (`cca1856ce75514bf`) |

Findings:

- **The file size equals the guest's touched RAM, not the configured RAM.** 1 GiB idle gave 56 MiB; 3 GiB with 2.65 GiB filled gave 2752 MiB. The file is also not sparse (allocated ≈ size). The plan says "state file ≈ guest RAM"; that is an upper bound. The disk-space check and the quit-watchdog sizing should use the configured RAM as the worst case.
- **Throughput:** 150–640 MiB/s for save. That is far below SSD speed, so it is probably CPU-bound (encryption) and contended. Restore at 2.7 GiB took about 35 s in both runs, while 1.8 GiB took 1.9–13 s.
  - Host state during these runs: memory-free was 39–66% (`memory_pressure`) and swap was at 3 GB of 4 GB used.
  - ~9 concurrent spike units were sharing the host. These numbers are pessimistic, and a re-run on an idle Mac is required (Manual checks).
  - For sizing the quit watchdog, assume a worst case of about **10 s per GiB** for restore and **6 s per GiB** for save on a loaded 16 GB Mac, until the idle re-run gives better numbers.
- The saved Velox engine VM from the 2026-08 notes (restore 1.8–3.1 s) fits the 1–2 GiB rows.

## Gotchas

1. `validateSaveRestoreSupport()` passed for every device on 27.2, including entropy, mic and the USB absolute pointer. It cannot name a "blocking setting" because it finds none. Only the actual `saveMachineStateTo` and `restoreMachineStateFrom` calls fail, and they fail with a generic error 11 or 12 that doesn't name the cause.
2. Every config mismatch produces the same `VZErrorDomain 12 "invalid argument"`. The causes seen were the machine identifier, a MAC, the memory size, an extra device, and a hot-plugged USB device present in the config. The only defence is to rebuild the configuration from a persisted spec byte-for-byte.
3. The same save file can be restored repeatedly, so VZ does not enforce "used once".
4. The guest's wall clock lags by the time spent saved. Linux and macOS guests need NTP, or Velox shows a hint.
5. Hot-plugged USB storage is not part of the saved state. After a restore the guest sees it as removed, and Velox has to re-attach it after `resume`.
6. Under VZ EFI, the firmware and Alpine's GRUB write nothing to virtio serial or console ports. A Linux installer's boot menu is visible only on virtio-gpu, so the console log can't show the menu.
7. A Linux VM allows at most **one** pointing device: a USB pointer plus a Mac trackpad fails `validate()`.
8. Alpine's `vmlinuz-virt` is an EFI-zboot image (`MZ..zimg … gzip`). `VZLinuxBootLoader` needs the decompressed payload, which is not relevant to the ISO/EFI product path.
9. After `stty -echo` the scripted ash session stopped responding. Swift `String` treats `\r\n` as one Character, so `contains("\n…")` fails on raw console output. Strip `\r` before matching. This matters only to whoever writes console-log tooling.
10. `Scripts/toolchain.sh` refuses CLT-only machines even for packages without SwiftUI. Spikes on this Mac were built with the CLT SDK 27.2.

## Plan changes

1. **Framework facts:** replace "reported blockers: entropy device, host audio input, Linux USB absolute pointer on restore" with: "On 27.2 `validateSaveRestoreSupport()` accepts every device in the plan (S2 matrix). Mismatch, not device type, is the failure mode: any config difference → VZErrorDomain 12 'invalid argument'." Keep "always `validateSaveRestoreSupport()`", but as a necessary check only.
2. **`MachineConfigurationBuilder`:** the config must be a **pure function of `MachineSpec` + bundle**. This rules out random identifiers or MACs at build time, defaults drifting between Velox versions, and anything taken from the current screen. The Mac display is the risk: `init(for: NSScreen, sizeInPoints:)` reads the screen. The configured pixel size and PPI must be stored in the spec on first boot, and the persisted values used on restore. Add a selftest that builds the config twice from one spec and compares the devices and identity.
3. **Saved-state invariant:** add "VZ itself allows re-restoring the same file (S2); Velox must unlink it after a successful restore". Also store a **config fingerprint** (a hash of the spec fields that affect hardware, plus the Velox build's device defaults) next to `Suspended.vzvmsave` and in each live checkpoint. If the fingerprint differs, cold-boot with a short notice instead of surfacing error 12. If a restore fails anyway, drop the state and cold-boot, as already planned.
4. **`MachineCapabilities`:** "Edit hardware" while suspended or holding a live checkpoint must discard the saved state, with a confirm. This includes RAM, NICs and adding or removing any device. Any change invalidates it.
5. **USB hot-plug (ISO hot-plug, Phase 3):** hot-attached media is recorded in the bundle, never added to the restore config, and re-attached after `resume`. Suspend and live checkpoints should eject first, or warn that "media will reconnect".
6. **Engine (Phase 0/1 refactor note):** the engine VM's random `machineIdentifier` is confirmed as the cause of the old VZErrorDomain 12. If engine suspend ever returns, persist a `VZGenericMachineIdentifier` (the `~/.velox/mac-address` pattern). No engine change now.
7. **`QuitPlan` watchdog:** size it by the configured RAM, not the touched RAM, at about 6 s/GiB for save on a loaded 16 GB Mac (S2 worst case). Restore at 2.7 GiB took about 35 s, so the "Resuming…" overlay needs progress or indeterminate UI rather than a spinner with a short timeout.
8. **Disk-space guard before Suspend or a live checkpoint:** require free space ≥ the configured RAM. The file isn't sparse, and its size equals the touched RAM, up to the configured RAM.
9. **Linux guests:** add a "Sync clock after resume" note in Help/Settings, since the guest clock lags by the suspended time. Optionally, a future Velox guest agent could push the epoch over vsock, as the engine's `ClockSync` does. Out of scope for the MVP.
10. **Linux console log:** under EFI, the console log captures only what the guest kernel prints on `hvc0`. Don't promise a firmware or boot-menu log.
11. **Linux input:** offer exactly one pointing device: the USB screen-coordinate pointer, or a Mac trackpad on 27 Linux guests. Never both.

## Manual checks

1. **Restore after a host reboot.**
   1. Build the spike (`prep.sh`, then `build.sh`).
   2. Run `srspike run --state scratch/vmR --mem 1024 --steps boot,setup,save,stop`.
   3. Reboot the Mac.
   4. Run `srspike run --state scratch/vmR --mem 1024 --steps restore,stop`.
   5. Expect the marker unchanged and `gw-ping-ok`. Error 12 with "permission denied" would mean the key is per boot.
2. **Restore as a different macOS user** on the same Mac. Repeat check 1 with step 4 run as another user, on a copy of `scratch/vmR` that user can read. The header says the key is tied to the host; this verifies whether it is also tied to the user.
3. **Timings on an idle Mac.** Quit other VMs, then run `srspike run --state scratch/t --mem 3072 --fill 2650 --steps boot,setup,save,stop,restore,stop` three times. Record the save and restore times to confirm or replace the ~35 s restore.
4. **EFI guest resumed visibly.** This needs a window: S1's view adaptor, or the eventual MachineWindow.
   1. Boot the Alpine ISO via EFI with virtio-gpu.
   2. Log in on the screen and run `uptime`.
   3. Suspend and quit, then relaunch and resume.
   4. `uptime` should continue without a reboot.
5. **USB absolute pointer and keyboard after restore, with a live view.** In the same windowed VM, after a resume check that the mouse moves the guest cursor to the right spot and that keys type. This is the reported "Linux USB pointer on restore" issue, which the headless runs cannot exercise.
6. **Mic during save.** In a Linux guest with ALSA (Debian), start `arecord` and Suspend, then resume. Check that the capture continues or errors cleanly. In a bundled, hardened Velox, also check whether a TCC microphone prompt appears on restore.
7. **Clipboard after restore.** In a Debian guest with `spice-vdagent`, copy on the host after a resume and paste in the guest.
