# Spike S10: EFI installer-ISO boot, EFI variable store, macOS 27 Secure Boot

Date: 2026-11-28 · Host: macOS 27.2.1 (26B131), 16 GB · Spike code: `Spikes/EFIBootSpike/`
(`efispike` executable + `run.sh` matrix driver). Scratch state was deleted when the spike finished.

Round 2 (gauntlet) fixes: the Secure Boot signature listing now pattern-matches the
`VZEFISignature` Swift enum and was re-run on a fresh `fedora on blk` store (see Matrix: real
KEK/db names). It also adds an `--onscreen` flag and exact copy-paste commands for every Manual check.

## Setup (what every run used)

- `VZGenericPlatformConfiguration` with a persisted `machineIdentifier`, `VZEFIBootLoader` +
  `VZEFIVariableStore` (`nvram.bin`), 2 vCPU, 1 GiB RAM (Fedora: 3 GiB, run one at a time).
- The ISO is a read-only `VZUSBMassStorageDeviceConfiguration` on a `VZXHCIControllerConfiguration`.
  The scratch disk is a 16 GiB raw sparse file attached `.cached` + `.fsync` (§7), on
  `VZVirtioBlockDeviceConfiguration` or `VZNVMExpressControllerDeviceConfiguration`.
- NAT NIC with a persisted MAC, virtio-gpu 1280×800, USB keyboard and pointer, and a virtio-console
  serial port (hvc0) logged to a file.
- **Success means a new entry for the VM's MAC in `/var/db/dhcpd_leases`**, followed by `ping -c 3`
  from the host. MACs are compared with leading zeros stripped. Everything ran headless with no
  user interaction.
- Secure Boot on: `try store.enableSecureBootUsingDefaultPlatformKey()` followed by
  `try store.enrollDefaultSecureBootSignatures()`, called on the store before the configuration is
  built.
- Toolchain: no Xcode is installed on this Mac. `Scripts/toolchain.sh` refuses the CLT, and under
  zsh it also fails on the `/Applications/Xcode-27*.app` glob (`no matches found`). The spike uses
  only Virtualization and AppKit, so it was built with the CLT's macOS **27.2** SDK
  (`swift build`), then ad-hoc signed with `Resources/Entitlements/velox.entitlements`.

### How the GRUB menus were driven headlessly (key finding)

The VZ EFI firmware and GRUB print **nothing** to the virtio console. A first Alpine run with no
keys gave `console-first-byte=never console-bytes=0`. None of the three ISOs puts `console=hvc0` on
the kernel command line. On top of that:

- Alpine's GRUB has `timeout=1` and its live system doesn't DHCP.
- Debian's GRUB has **no timeout**, so it sits at the menu forever.
- Fedora boots its default entry ("Test this media", `rd.live.check`) after 10 s.

Snapshots of `VZVirtualMachineView` through `cacheDisplay(in:to:)` are blank: four PNGs taken at
1, 3, 7 and 12 s are byte-identical at 19745 B.

What worked was **typing into the VM in-process**. The spike puts a `VZVirtualMachineView` in an
off-screen `NSWindow` (origin −4000,−4000; app activation policy `.prohibited`, so no focus is
stolen) and calls `view.keyDown/keyUp(with: NSEvent.keyEvent(...))` with US-layout key codes.
Proof: Debian, `s:10|k:<DOWN><DOWN><CR>|s:2|k:<DOWN>x5<CR>` (Advanced options → Automated install)
gave `RESULT lease ip=192.168.64.19 boot-to-lease=36.67 s`.

- **Shift needs the device-dependent modifier bits.** With only `.shift` in `modifierFlags` (plus a
  `flagsChanged` event), `xtest=Ab_($x):1` reached the guest as `xtest=ab-94x0`. Adding
  `NX_DEVICELSHIFTKEYMASK` (0x2) to the flags gave `/proc/cmdline` … `xtest=Ab_():1`. The `$x` is
  missing because GRUB expanded it, which is correct.
- In the GRUB editor, `e` / End / F10 did not work: Debian gave `no-lease after 120 s`. The GRUB
  **command line** (`c`, then `linux …` / `initrd …` / `boot`) worked on all three distros. For
  Alpine, the 1 s countdown is beaten by pressing `c` every 100 ms for 15 s, then 200 × Backspace.
- Kernel arguments added per distro:
  - Alpine: `console=hvc0 ip=dhcp`
  - Debian: `auto=true priority=critical console=hvc0`. Auto mode makes d-i configure the network
    before asking the locale questions.
  - Fedora: `console=hvc0`

## Verdicts

| # | Question | Verdict |
|---|---|---|
| 1 | Fedora 45 Live boots via EFI (ISO as USB mass storage), SB off and on, virtio-blk and NVMe | **go** (4/4 leases, ping 3/3) |
| 2 | Debian 13.8 netinst boots via EFI, SB off and on, virtio-blk and NVMe | **go** for boot + network (4/4 leases). **partial** for an unattended product flow: it stops at GRUB forever until someone uses the keyboard |
| 3 | Alpine 3.24.4 boots with SB off; is refused with SB on | **go** (off: 2/2 leases; on: 2/2 refused, guest powers off in < 1 s) |
| 4 | macOS 27 default PK + default signatures let Microsoft-signed shims boot | **go**: guest kernel reports `secureboot mode enabled` and kernel lockdown. The host API lists the enrolled certs by name: KEK = `Microsoft Corporation KEK CA 2011` + `Microsoft Corporation KEK 2K CA 2023`, db = `Microsoft Corporation UEFI CA 2011` + `Microsoft UEFI CA 2023`, dbx = 26 SHA-256 hashes |
| 5 | NVMe scratch disk works with installer kernels | **go** (`259 0 16777216 nvme0n1` in Alpine; `nvme nvme0` in Debian/Fedora) |
| 6 | EFI variable store persists across restarts (new process, same file) | **go**: a variable written by the guest survives, the SB state survives, and disable/re-enable round-trips |
| 7 | ISO can be ejected at runtime (`VZUSBController.detach`) and the VM keeps running; re-insert works | **go**, but **only when the ISO is configured on `VZXHCIControllerConfiguration.usbDevices`**. An ISO in `config.storageDevices` has no runtime handle (no-go there) |
| 8 | Headless "booted + networking works" via `dhcpd_leases` | **go** for distros that DHCP on their own (Fedora Live: about 32 s unattended). **no-go** for Debian netinst (GRUB has no timeout) and for Alpine live (no DHCP without `ip=dhcp`) unless keys are injected |
| 9 | Virtio console as a useful Linux log for installer ISOs | **no-go** by default: firmware and GRUB never write to it, and no distro ISO passes `console=hvc0` |

## Matrix (12 cases + extras)

The bracketed times in the logs are seconds since `vm.start()` returned. Keyed runs include the
time the scripted typing took (15 s of `c` presses for Alpine, a 10 s wait for Debian, about 13 s of
`UP` presses plus a 15 s initrd wait for Fedora), so **kernel → lease** is the better guest number.
`console-first-byte` marks when the kernel started on hvc0.

| Case | Result | vm.start → lease | kernel (1st hvc0 byte) → lease | guest kernel says |
|---|---|---|---|---|
| alpine off blk | lease .27, ping 3/3 | 34.16 s | 3.1 s | (Alpine kernel prints no SB line) |
| alpine on blk | **refused**: `stopped=guestDidStop` after 1 s, 0 console bytes | — | — | — |
| alpine off nvme | lease .35, ping 3/3 | 33.71 s | 3.1 s | `nvme0n1 16777216` blocks |
| alpine on nvme | **refused**: `guestDidStop` after 1 s, 0 console bytes | — | — | — |
| debian off blk | lease .32, ping 3/3 | 51.99 s | 26.4 s | `integrity: secureboot mode disabled` |
| debian on blk | lease .34, ping 3/3 | 53.49 s (rerun on the kept store: 50.69 s) | 28.3 / 26.0 s | `secureboot mode enabled`, `Lockdown: … hibernation is restricted` |
| debian off nvme | lease .38, ping 3/3 | 50.66 s | 26.3 s | `secureboot mode disabled`, `nvme nvme0` |
| debian on nvme | lease .39, ping 3/3 | 67.98 s | 42.1 s (noise: ~9 VMs on the host) | `secureboot mode enabled`, `nvme nvme0` |
| fedora off blk | lease .43, ping 3/3 | 71.70 s | 22.3 s | `secureboot mode disabled`, `[vda]` |
| fedora on blk | lease .44, ping 3/3 | 71.38 s | 22.1 s | `secureboot mode enabled`, `Lockdown` |
| fedora off nvme | lease .45, ping 3/3 | 61.76 s | 15.4 s | `secureboot mode disabled`, `nvme nvme0` |
| fedora on nvme | lease .46, ping 3/3 | 59.56 s | 13.7 s | `secureboot mode enabled`, `nvme nvme0` |
| **fedora on blk, no keys, no view** | lease .54 | **31.64 s** | — | (default entry, includes the 10 s GRUB countdown) |
| fedora off nvme, no keys | lease .55 | **32.00 s** | — | |
| fedora on blk, no keys, store re-opened | lease .54 (same MAC → same IP) | **32.98 s** | — | store reported `isSecureBootEnabled=true` before start |
| debian on blk, no keys | `no-lease after 90 s`, state running | — | — | (sitting in GRUB) |

Evidence lines (trimmed, from `run.sh <distro> <sb> <bus> <name> --fresh`):

```
alpine on blk:
[   2.66] secure boot: enabled default PK + enrolled default signatures in 805.9 ms
[   2.66] nvram after: isSecureBootEnabled=true KEK=2 db=2 dbx=26 sha=f30bcfb196405170 (131072 B)
[   3.77] RESULT no-lease after 1 s stopped=guestDidStop state=0 console-first-byte=never console-bytes=0
debian on blk:
[  55.51] RESULT lease ip=192.168.64.34 boot-to-lease=53.49 s console-first-byte=25.15 s console-bytes=65220
[  56.17] ping: 3 packets transmitted, 3 packets received, 0.0% packet loss
[    0.292649] integrity: secureboot mode enabled
Loaded X.509 cert 'Microsoft Corporation UEFI CA 2011: 13adbf4309bd82709c8cd54f316ed522988a1bd4'
Loaded X.509 cert 'Microsoft UEFI CA 2023: 81aa6b3244c935bce0d6628af39827421e32497d'
Loaded X.509 cert 'Debian Secure Boot CA: 6ccece7e4c6c0d1f6149f3dd27dfcc5cbb419ea1'
Lockdown: swapper/0: hibernation is restricted; see man kernel_lockdown.7
fedora on nvme:
[  59.90] RESULT lease ip=192.168.64.46 boot-to-lease=59.56 s console-first-byte=45.84 s console-bytes=71687
[    0.228517] integrity: secureboot mode enabled
nvme nvme0: pci function 0000:00:06.0
```

Who signed the boot binaries, from `strings` on the files extracted with `bsdtar -xOf`:

- Debian `EFI/boot/bootaa64.efi`: signed by `Microsoft Corporation UEFI CA 2011` **and**
  `Microsoft UEFI CA 2023`.
- Fedora `EFI/BOOT/BOOTAA64.EFI`: `Microsoft UEFI CA 2023` only.
- Alpine `efi/boot/bootaa64.efi`: no signer strings.

The default db therefore holds both Microsoft UEFI CAs. Fedora's shim is signed by the 2023 CA
only, and it boots.

`enrolledSecureBootSignatures` exposes every entry. In the Swift overlay,
`VZEFISignatureList.signatures` is `[VZEFISignature]`, and `VZEFISignature` is a Swift **enum**
(macOS 27.2 SDK, `Virtualization.swiftmodule/arm64e-apple-macos.swiftinterface`):

```
public enum VZEFISignature : Swift::Sendable {
  case x509Certificate(Security::SecCertificate)
  case sha256(Foundation::Data)
}
```

So the names come from `if case .x509Certificate(let cert) = sig { SecCertificateCopySubjectSummary(cert) }`.
A switch over it needs `@unknown default` (otherwise: `error: switch covers known cases, but
'VZEFISignature' may have additional unknown values`). Round 1 cast to the ObjC type
`__VZEFISignatureX509Certificate`, which always fails (`swift build` warned "cast from
'VZEFISignature' to unrelated type '__VZEFISignatureX509Certificate' always fails"). Its claim that
names are not exposed was a spike bug, now fixed. Re-run on a fresh store
(`./run.sh fedora on blk r2-fedora-sb`, output in `scratch/runs/r2-fedora-sb.txt`):

```
[   0.06] nvram after: isSecureBootEnabled=true KEK=2 db=2 dbx=26 sha=f30bcfb196405170 (131072 B)
[   0.07]    KEK x509: Microsoft Corporation KEK CA 2011
[   0.07]    KEK x509: Microsoft Corporation KEK 2K CA 2023
[   0.07]    KEK totals: x509=2 sha256=0 lists=1
[   0.07]    db x509: Microsoft Corporation UEFI CA 2011
[   0.07]    db x509: Microsoft UEFI CA 2023
[   0.07]    db totals: x509=2 sha256=0 lists=1
[   0.07]    dbx totals: x509=0 sha256=26 lists=1
[  64.43] RESULT lease ip=192.168.64.56 boot-to-lease=64.26 s console-first-byte=46.18 s console-bytes=71214
[  65.07] ping: 3 packets transmitted, 3 packets received, 0.0% packet loss
[    0.2…] integrity: secureboot mode enabled
[    0.255654] Lockdown: swapper/0: hibernation is restricted; see man kernel_lockdown.7
```

The host-side names match what the guest kernel loads into its keyring (the Debian log above).
The dbx is 26 SHA-256 hashes with no revoked certs. A product can therefore show "Secure Boot:
Microsoft UEFI CA 2011 + 2023" from the store alone, without booting the guest. This re-run
(64.26 s, with keys) is within the round-1 spread for `fedora on blk` (71.38 s) and the noise of
~9 concurrent units.

## EFI variable store

- **Create:** 0.9–5.9 ms, a fixed **131072 B** file. Every fresh store has the identical
  SHA-256 prefix `917a5b580af77bae`.
- **Secure Boot enable + enroll:** the first call in a fresh process took **805.9 ms** (cold).
  Later calls took 1.8–36 ms. Every fresh store comes out byte-identical afterwards
  (`f30bcfb196405170`).
- **Firmware writes on every boot:** the file's hash changes after each run (for example
  `917a…` → `4a4c…`). The guest sees `Boot0000`, `Boot0001`, `BootOrder`, `BootCurrent`, `MTC`,
  `ConIn/ConOut`, `PlatformLang` and others in `/sys/firmware/efi/efivars`.
- **A guest write persists across a process restart.** Alpine run 1 executed
  `printf '\007\000\000\000velox' > …/VeloxTest-12345678-…` and `od -c` showed `\a \0 \0 \0 v e l o x`.
  The store hash at exit became `4e99efe2a1886e16`. Run 2, in a new process, re-opened the store
  (`nvram re-opened sha=4e99efe2a1886e16`), booted, and `od -c` on the same variable printed the
  same bytes.
- **Secure Boot state persists.** The re-opened Debian store reported
  `nvram before: isSecureBootEnabled=true` and the guest printed `secureboot mode enabled`. The
  re-opened Fedora store did the same and leased in 32.98 s.
- **Disable / re-enable round-trips** on one store (Alpine):

  | Action | Store reports | Guest |
  |---|---|---|
  | `disableSecureBoot()` | `isSecureBootEnabled=false KEK=2 db=2 dbx=26` (keys kept) | boots, lease .49 |
  | `keep` (reopen) | still `false` | boots |
  | enable + enroll again | `true` | refused again, `guestDidStop` after 1 s |

- `resetSecureBoot()` on a store that never had Secure Boot changes the file's bytes, so don't call
  it gratuitously when the hash matters.

## Runtime ISO eject / re-insert

- **ISO in `config.storageDevices`:** `vm.usbControllers[0].usbDevices.count == 0`
  (`usb devices before eject: 0`). `VZVirtualMachine` has no `storageDevices` property: compiling it
  fails with `value of type 'VZVirtualMachine' has no member 'storageDevices'`. **That ISO can never
  be ejected.**
- **ISO in `VZXHCIControllerConfiguration.usbDevices`:** EFI boots from it exactly the same way.
  Log of the run:
  ```
  [  34.72] detach ok in 2.2 ms; devices now 0
  [  56.54] after eject +20 s: state=1 stopped=no ping: 3 packets transmitted, 3 packets received
  [  56.56] re-attach ok; devices now 1            (new VZUSBMassStorageDevice, same ISO)
  [  62.40] after re-insert +5 s: state=1 ping: 3 packets transmitted, 3 packets received
  ```
  Inside the guest: `usb 4-1: USB disconnect, device number 2`, then the medium is gone from
  `/proc/partitions`. On re-insert: `sd 1:0:0:0: [sdb] 182548 512-byte logical blocks … sdb: sdb1 sdb2 sdb3`.
  The medium comes back as a **new** disk (`sdb`, not `sda`).
- Not tested: ejecting while the guest's root is on the ISO (Fedora Live). See Manual checks.

## Gotchas

1. **Secure Boot rejection looks like a power-off:** `guestDidStop` within about 1 s, zero console
   bytes, and no error object. Only a visual check can confirm what the firmware shows on screen
   (Manual check 1). The product needs a heuristic message, such as "Boot media isn't signed for
   Secure Boot", when a Secure Boot VM stops within a few seconds of its first start.
2. **Firmware and GRUB use only the graphics console and the USB keyboard.** The virtio console
   stays empty until a kernel with `console=hvc0` runs.
3. `cacheDisplay` / `bitmapImageRepForCachingDisplay` on `VZVirtualMachineView` returns blank
   frames, so this API can't produce thumbnails.
4. Synthetic key events need the device-dependent modifier bits (0x2 left shift, 0x1 left control);
   otherwise the VM gets unshifted keys.
5. Debian's GRUB has no timeout. An unattended Debian VM sits at the menu forever, while VZ reports
   it as `running`.
6. A persisted MAC gets the same lease IP every boot (.48 twice, .54 twice), as expected. A "new
   lease" check has to compare the `lease=` field against a baseline, not test for presence.
7. A re-inserted ISO gets a new guest device name (`sdb`).
8. `Scripts/toolchain.sh` breaks under zsh when Xcode isn't installed (glob error). That belongs in
   another unit's area; noted, not fixed.

## Plan changes

1. **MachineConfigurationBuilder (Linux):** attach the install ISO as
   `VZUSBMassStorageDeviceConfiguration` inside `VZXHCIControllerConfiguration.usbDevices`, **never**
   in `config.storageDevices`. Only the former gives a runtime `VZUSBDevice` for the toolbar's
   "Media → Eject / Insert" (`VZUSBController.detach/attach`, about 2 ms, VM keeps running).
   `MachineSession.eject` should keep the `VZUSBMassStorageDevice` it attached. Re-insert means a new
   `VZUSBMassStorageDevice(configuration:)` plus `attach(device:)`.
2. **Secure Boot lives in the NVRAM file, not in `config.json`.** `MachineSpec.secureBoot` is a
   requested value applied to `VZEFIVariableStore` while the VM is stopped:
   - Turning it on: `enableSecureBootUsingDefaultPlatformKey()` + `enrollDefaultSecureBootSignatures()`.
   - Turning it off: `disableSecureBoot()`, which keeps the keys, so on → off → on is cheap.

   The Settings toggle reads `store.isSecureBootEnabled`, so the store is the source of truth. A
   checkpoint revert restores the NVRAM and with it the Secure Boot state. The plan already clones
   NVRAM in checkpoints; say explicitly that Secure Boot is reverted along with it. Do the first
   enrollment off the main actor: it took 806 ms cold.
   Settings → Startup can show the enrolled CAs read from the stopped store
   (`enrolledSecureBootSignatures`; match `VZEFISignature.x509Certificate` and call
   `SecCertificateCopySubjectSummary`; the switch needs `@unknown default`). With the defaults that
   is "Microsoft UEFI CA 2011, Microsoft UEFI CA 2023". Keep any such label to one short line (§13).
3. **Secure Boot default for new Linux VMs: off.** Unsigned media such as Alpine are refused
   silently. Offer the toggle in New VM / Settings → Startup with a short hint ("Signed distros
   only"), and add a `MachineSession` heuristic: Secure Boot on + `guestDidStop` within about 5 s of
   start with zero console bytes → "Secure Boot refused the boot media". Fedora and Debian (MS 2011
   and/or 2023 CA) were verified to boot with it on.
4. **Linux console log is best-effort.** Keep the virtio console port (installed systems can use
   it), but the window/inspector must not promise a boot log for installer ISOs. Firmware and GRUB
   never write to it. Drop "console log" from the MVP Linux acceptance criteria.
5. **Guest IP via `DHCPLeases` is "IP once the guest DHCPs", not a boot-progress signal.** Fedora
   Live: about 32 s. Debian netinst: never until someone acts in GRUB and d-i. Alpine live: never
   without `ip=dhcp`/`setup-alpine`. The IP column shows "—" until then, and that is not an error
   state.
6. **NVMe is a real option.** Installer kernels for all three distros saw it (`nvme0n1`). Keep the
   per-disk `bus: virtio|nvme` field. Default stays virtio-blk (no measured reason to change). All
   12 cases ran with the scratch disk `.cached` + `.fsync`.
7. **Verification:** the "Manual e2e" Ubuntu install remains manual. The selftest could pin the
   builder rule "Linux ISO attachment is on the XHCI controller, not in `storageDevices`" and
   "Secure Boot applied to the store before `validate()`".
8. **Optional (Phase 3+):** in-process keyboard injection into `VZVirtualMachineView` works
   headlessly (off-screen window, `.prohibited` policy). It could power a "Type Text" / "Send
   Ctrl-Alt-Del" menu item and automated installer smoke tests. Not needed for MVP.
9. **Thumbnails:** `cacheDisplay` on the VM view is blank, so the plan's checkpoint/stopped-VM
   thumbnail needs another capture path. That belongs in S1's area (view adaptor) and is flagged
   here.

## Manual checks

All checks need a human at the Mac, because they watch the VM window. Build and sign first,
exactly as the spike was built (the Xcode-27 `toolchain.sh` refuses this Mac's CLT, see Setup, so
call `swift build` directly):

```
cd /Users/mikael/Projects/Velox/Spikes/EFIBootSpike
swift build
codesign --force --sign - --entitlements ../../Resources/Entitlements/velox.entitlements .build/debug/efispike
mkdir -p scratch
```

`--onscreen` (added in round 2) puts the `VZVirtualMachineView` in a normal titled window at
(100,100), makes the process a regular app and activates it, so no source edits are needed.
`--window` alone keeps the round-1 offscreen window used for headless key injection. With no
`--keys`, you drive the VM yourself. Each run stops the VM at `--timeout` (seconds) or as soon as
a lease appears and ping succeeds. Delete `scratch/` afterwards: `rm -rf scratch`.

1. **What the user sees when Secure Boot refuses Alpine.**
   ```
   ./.build/debug/efispike --iso ~/.velox/cache/images/alpine-virt-3.24.4-aarch64.iso --state scratch/m1 --fresh --sb on --onscreen --timeout 15
   ```
   The guest powers off about 1 s after start (`stopped=guestDidStop`), so watch the window from
   the moment it appears. Note any firmware "Access Denied" or security-violation text for the
   product message. If nothing renders before power-off, record "blank, then stop": that is also
   an answer for the product (it needs its own message).
2. **Debian GRUB/d-i in the window.**
   ```
   ./.build/debug/efispike --iso ~/.velox/cache/images/debian-13.8.0-arm64-netinst.iso --state scratch/m2 --fresh --sb on --onscreen --timeout 600
   ```
   Click into the window, pick "Install", and check that the installer renders on virtio-gpu and
   the keyboard works. The run ends by itself with `RESULT lease ip=…` when d-i reaches its
   network step.
3. **Eject while running from the ISO.** Fedora Live (3 GiB, nothing else Fedora-sized running):
   ```
   ./.build/debug/efispike --iso ~/.velox/cache/images/Fedora-Workstation-Live-45-1.4.aarch64.iso --state scratch/m3 --fresh --sb on --bus blk --mem 3072 --iso-on-controller --eject --hold 60 --onscreen --timeout 240
   ```
   Let the default GRUB entry boot (about 32 s to a lease). After the lease, the spike detaches the
   ISO (`detach ok …` in stdout), waits 20 s, prints `after eject +20 s: state=… ping: …`,
   re-attaches the ISO, and then holds the VM for 60 s. Confirm `state=1` in that line, and record
   what GNOME shows during the 20 s window while its root (the ISO) is gone.
4. **Fedora Live desktop.**
   ```
   ./.build/debug/efispike --iso ~/.velox/cache/images/Fedora-Workstation-Live-45-1.4.aarch64.iso --state scratch/m4 --fresh --sb on --mem 3072 --hold 120 --onscreen --timeout 240
   ```
   Confirm by eye that GDM / GNOME Live comes up on virtio-gpu 2D with Secure Boot on. The headless
   runs proved only the kernel, NetworkManager and DHCP.
