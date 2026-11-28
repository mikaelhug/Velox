# Spike S4: observing VZ VM processes without privileges (libproc)

Date: 2026-11-28 · Host: Darwin 27.2.0, Apple silicon · Code: `Spikes/HostProbeSpike/` (throwaway)

The probe is a CLI, `HostProbe`, with these subcommands: `list`, `cpu <pid> <s>`, `units`, `wait-exit <pid>`,
`watch-spawn <s>`, `boot-alpine <label> <s>` and `classify-selftest`. It uses public libproc,
sysctl and AppKit only, with no root and no Endpoint Security.

**Toolchain gotcha:** this Mac has no Xcode, only the Command Line Tools (SDK 27.2, Swift 6.4.2).
`Scripts/toolchain.sh` fails in two ways:
- In zsh it aborts on the unmatched glob `/Applications/Xcode-27*.app` (`no matches found`, rc=126).
- In bash it refuses the CLT because the SwiftUI `@State` probe fails.

The spike uses no SwiftUI, so it was built straight with the CLT. That is fine for a spike, but it is the
reason this spike could not be built "through" toolchain.sh.

## Verdicts

| # | Question | Verdict |
|---|---|---|
| 1 | Find every `com.apple.Virtualization.VirtualMachine` process (`proc_listallpids` + `proc_pidpath`) | **go** |
| 2 | Map a VM to its disk images (`PROC_PIDLISTFDS` + `PROC_PIDFDVNODEPATHINFO`) | **go** |
| 3 | `proc_pid_rusage(V6)`: footprint + CPU time; unit established | **go**, unit = Mach ticks |
| 4 | Start time via `PROC_PIDTBSDINFO` | **go** |
| 5 | `DispatchSource.makeProcessSource(.exit)` on a non-child pid | **go** |
| 6 | Is `config.label` visible from outside? | **go**, via `NSRunningApplication.localizedName` / `lsappinfo`, not ps/argv/launchctl |
| 7 | An unprivileged event when a new VZ process appears | **go**: KVO on `NSWorkspace.shared.runningApplications` (precise); `EVFILT_PROC NOTE_FORK` on launchd works too but is noisy |
| 8 | UTM / Tart / VirtualBuddy / Docker Desktop / OrbStack installed? | **n/a**: none installed, so their patterns are from docs/source only |
| 9 | Owner classification by path | **partial**: Velox patterns verified live; third-party patterns come from docs and are unit-tested, not observed |
| 10 | Other users' VMs | **no-go** (EPERM), as expected |

## Evidence

### 1. Discovery and exact executable path
```
$ HostProbe list
timebase numer/denom = 125/3; all pids scanned in 5.95 ms; VZ pids: [92976, 92977]
== pid 92976
  path: /System/Library/Frameworks/Virtualization.framework/Versions/A/XPCServices/com.apple.Virtualization.VirtualMachine.xpc/Contents/MacOS/com.apple.Virtualization.VirtualMachine
  ppid=1 uid=501 comm=com.apple.Virtu name=com.apple.Virtualization.Virtua start=2026-11-28 08:32:15 +0000
```
- The exact path is `/System/Library/Frameworks/Virtualization.framework/Versions/A/XPCServices/com.apple.Virtualization.VirtualMachine.xpc/Contents/MacOS/com.apple.Virtualization.VirtualMachine`. Match on its suffix `/com.apple.Virtualization.VirtualMachine.xpc/Contents/MacOS/com.apple.Virtualization.VirtualMachine`, which survives a cryptex or framework relocation.
- **ppid is always 1 (launchd).** The VM process is never a child of the app that created it.
- A scan of every pid (~600 processes) takes **6–11 ms** across runs, so it is cheap but should not run on every tick.
- `pbi_comm` is truncated to 15 chars (`com.apple.Virtu`), so don't match on comm.

### 2. Open vnodes → disk image
The Velox engine VM (woken with `docker --context velox version` → `29.10.0`):
```
== pid 92977
  open vnodes (12, 0.09 ms):
    fd 3 ro /Users/mikael/.velox/kernel
    fd 4 ro /Users                      <- VirtioFS share
    fd 6 ro /Users/mikael/.velox/root.img
    fd 7 rw /Users/mikael/.velox/data.img
    fd 9 ro /Library/Apple/usr/libexec/oah/RosettaLinux   <- Rosetta share
    fd 11 ro /Library/Apple/usr/libexec/oah/RosettaLinux/rosetta
  owner: Velox (engine)
```
My labelled Alpine EFI VM:
```
== pid 92976
  open vnodes (7, 0.19 ms):
    fd 3 rw .../HostProbeSpike/scratch/probe-nvram.fd      <- EFI variable store
    fd 4 rw .../HostProbeSpike/scratch/probe-console.log   <- serial attachment file
    fd 5 ro /Users/mikael/.velox/cache/images/alpine-virt-3.24.4-aarch64.iso
    fd 6 rw .../HostProbeSpike/scratch/probe-disk.img
```
Another unit's `VZLinuxBootLoader` VM also kept its kernel and initramfs open
(`fd 3 ro .../DHCPLeasesSpike/scratch/Image`, `fd 4 ro .../initramfs-virt`).

What the VM process holds open:
- The disk images.
- The ISO.
- The NVRAM/EFI store.
- The serial log file.
- The kernel and initrd.
- The VirtioFS share roots, as directory vnodes.

`fi_openflags & FWRITE` tells writable disks apart from read-only media. The lookup costs
**0.07–0.19 ms per process**. Paths are absolute and canonical, as seen above, so they can be
compared with `comparablePath`.

### 3. rusage, the unit, and CPU %
Unit test against `CLOCK_PROCESS_CPUTIME_ID` on a 1 s self-spin:
```
$ HostProbe units
spin x=0 CLOCK_PROCESS_CPUTIME_ID delta = 991837000 ns; rusage delta raw = 23804238
raw/ns = 0.0240; raw*numer/denom/ns = 1.0000
```
- **`ri_user_time` / `ri_system_time` are Mach absolute-time ticks**, not ns. On this Mac the
  timebase is 125/3, so 1 tick = 41.67 ns (24 MHz).
- To convert: `ns = ticks * numer / denom`.
- Reading the ticks as nanoseconds understates CPU by 41.7×.

CPU % against `ps`/`top` on a 100% spinner (`yes > /dev/null`):
```
HostProbe cpu 94486 5 -> cpu%(ticks)=99.95 cpu%(ns)=2.3989
top -l 2 -s 5         -> 95.5
ps -o %cpu            -> 100.0
```
The VMs, idle (5 s interval, run at the same moment as `top -l 2 -s 5`):

| pid | probe CPU% | top CPU% | probe footprint | top MEM | footprint(1) | ps RSS |
|---|---|---|---|---|---|---|
| 92976 Alpine (1 GiB guest) | 0.12 | 0.1 | 265.3 MiB | 265M | 265 MB | 134 MiB |
| 92977 Velox engine | 0.21 | 0.2 | 403.3 MiB | 403M | 403 MB | 336 MiB |

- **`ri_phys_footprint` matches `top` MEM and `footprint(1)` exactly.** This is Activity Monitor's
  Memory column, so it is the right Memory number.
- RSS is not the right number. It moves with page residency: it went from 306 to 134 MiB on the same VM within a minute.
- Formula: CPU% = Δ(user+system) ticks → ns, divided by the Δ`mach_absolute_time` wall time, × 100.
  100% means one core.

### 4. Start time
- `pbi_start_tvsec/usec` gives `start=2026-11-28 08:32:15 +0000`. That matches `lsappinfo` `checkin time = 2026/11/28 09:32:15` (local time, UTC+1) and the `boot-alpine` log `09:32:15.786 start: success()`.
- Use this wall-clock value for uptime.
- **Don't use `ri_proc_start_abstime`.** `mach_absolute_time` stops while the Mac sleeps, so an uptime computed from it comes out short after a wake.

### 5. Exit source on a non-child pid
```
09:33:38.002 armed exit source on pid 92976 (my pid 94748, its ppid 1)
09:33:41.005 TERM boot 92972          (the VM's owner; it calls vm.stop)
09:33:41.037 stopped err=nil           (owner's completion handler)
09:33:41.039 exit source fired for pid 92976 (data=2147483648); kill(pid,0) alive=false
```
- It fires about **2 ms after** VZ reports the stop, from a process that is neither the VM's parent nor its creator.
- Gotcha: arm the source, then re-check `kill(pid,0)` for ESRCH. A source armed on a pid that is already gone never fires.

### 6. Is the label visible?
`config.label = "S4 Probe Alpine"`, booted by binary `HostProbe`:
```
$ lsappinfo list
86) "Virtual Machine Service for HostProbe (S4 Probe Alpine)"  bundleID="com.apple.Virtualization.VirtualMachine" pid = 92976 type="UIElement" fileType="XPC!"
87) "Virtual Machine Service for Velox"  pid = 92977
88) "Virtual Machine Service for lease-spike"
$ ./ra 92976 92977       (NSRunningApplication(processIdentifier:))
92976 localizedName=Virtual Machine Service for HostProbe (S4 Probe Alpine) bundleID=com.apple.Virtualization.VirtualMachine policy=1 launchDate=nil
92977 localizedName=Virtual Machine Service for Velox ...
```
- **Visible:** `NSRunningApplication.localizedName` and `lsappinfo`. The format is
  `Virtual Machine Service for <creating process name>[ (<label>)]`.
  - This also gives an **owner hint for free**, for example "for Velox", "for tart" or "for UTM".
  - Velox's engine sets no label today.
- **Not visible:**
  - `ps -E -ww -o comm,args`: the args are only the executable path, and the environment is empty.
  - `KERN_PROCARGS2`: argv is the path alone, with no env.
  - `launchctl print pid/92976`: it shows `originator = …VirtualMachine.xpc`, a generic env, and no label.
- **Activity Monitor** almost certainly shows the same LaunchServices name, but that was not eyeballed (see Manual checks).
- Gotchas:
  - At the moment of insertion `localizedName` is still the bare bundle id `'com.apple.Virtualization.VirtualMachine'`. The display name arrives later (see the KVO log in §7), so re-read the name after the insertion or on the next sample.
  - The name is a localized string (this user: `("en-US","sv-SE")`). Use it for display only, never parse it for classification.

### 7. Event when a VZ process appears or disappears
`HostProbe watch-spawn 45` ran while one VM stopped and four started (mine plus other units'):
```
kevent EVFILT_PROC(NOTE_FORK|NOTE_EXEC) on pid 1: rc=0 errno=0        <- allowed unprivileged
09:33:41.046 [KVO runningApplications] VZ new=[] gone=[92976]
09:33:45.250 [launchd NOTE_FORK] VZ new=[94880] gone=[]
09:33:45.250 KVO runningApplications kind=2 +["94880 'com.apple.Virtualization.VirtualMachine'"]
09:33:49.052 KVO runningApplications kind=2 +["94940 'com.apple.Virtualization.VirtualMachine'"]
09:33:50.847 KVO runningApplications kind=2 +["94965 'com.apple.Virtualization.VirtualMachine'"]
09:34:00.649 [KVO runningApplications] VZ new=[] gone=[93159]
09:34:09.138 KVO runningApplications kind=3 +[] -["94940"]
09:34:23.018 KVO callbacks total=8
done; launchd kevents=21 distributed=0; VZ pids in NSWorkspace.runningApplications: ["92977 Virtual Machine Service for Velox", "94682 …for VmnetSpike", "94683 …VmnetSpike", "94880 …for BackgroundModeSpike", "94965 …for srspike"]
```
- **KVO on `NSWorkspace.shared.runningApplications`** (public and documented KVO-compliant) fired for **every** VZ arrival and departure in the window. That was 8 callbacks in 45 s on a busy Mac, each about 0–5 ms after the event. This is the event to use (§8).
  - On removal, the `NSRunningApplication` in `oldValue` sometimes has `bundleIdentifier == nil` (92976 and 93159 were caught only by the pid diff). So treat the KVO as a trigger and rescan libproc (the informer rule).
- `EVFILT_PROC NOTE_FORK` on **pid 1** (also `DispatchSource.makeProcessSource(1, [.fork])`) is allowed without root. It fires on every launchd spawn: 21 in 45 s. It works as a fallback trigger but is noisy, and each event costs a 6–11 ms rescan.
- `NSWorkspace.didLaunchApplicationNotification` fires for regular apps only (`dev.velox.spike.background`), **not** for VZ XPC services.
- `DistributedNotificationCenter` observing with `name: nil` received **0** notifications, as expected (restricted).

### 8. Competitors on this Mac
```
$ ls /Applications | grep -i -E 'utm|tart|virtualbuddy|docker|orbstack|parallels|vmware'   -> (none; only Velox.app)
$ ls -d ~/.tart ~/.orbstack ~/Library/Containers/com.utmapp.UTM ~/Library/Containers/com.docker.docker -> No such file or directory (all)
$ which tart utmctl orb -> not found;  mdfind for their bundle ids -> no results
```
Nothing to launch, and nothing was launched.

### 9. Owner classification: path patterns
`HostProbe classify-selftest` → 13/13 ok (`fails=0`). Rules, checked first match wins per open path:

| Owner | Pattern | Source |
|---|---|---|
| Velox engine | `~/.velox/root.img`, `~/.velox/data.img`, `~/.velox/workspaces/<id>/data.img`, **plus every `data.img` in `workspaces.json`** (relocated workspaces live anywhere) | observed live (pid 92977) |
| Velox VM | any path containing `.veloxvm/` (disks, NVRAM, aux, console log) | planned bundle layout |
| UTM | `*.utm/` (bundle; config.plist inside), default under `~/Library/Containers/com.utmapp.UTM/Data/Documents/` | UTM GitHub discussions / third-party guides; no official doc page found (docs.getutm.app/advanced/storage 404) |
| Tart | `$TART_HOME` (default `~/.tart/`): `vms/<name>/{config.json,disk.img,nvram.bin,state.vzvmsave}` (also `overlay.asif`), pulled images `~/.tart/cache/OCIs/` | tart.run FAQ + `Sources/tart/VMDirectory.swift` |
| VirtualBuddy | any path containing `.vbvm/` (`Config.plist`, `AuxiliaryStorage`, `MachineIdentifier`, `HardwareModel`, `.vbdata/`). Default library dir not confirmed from source | `VirtualCore/Source/Models/VBVirtualMachine.swift` |
| Docker Desktop | `~/Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw`, `/Applications/Docker.app/` (kernel/initrd). **Only with the "Apple Virtualization framework" VMM**: the "Docker VMM" (beta) option does not use VZ and shows no VZ process | docs.docker.com Mac FAQ + Settings page |
| OrbStack | `~/Library/Group Containers/HUAQ24HBR6.dev.orbstack/data/data.img` (sparse) | docs.orbstack.dev FAQ (the docs don't name VZ explicitly) |

Notes:
- `TART_HOME` relocates Tart's whole tree. A Tart VM outside `~/.tart` falls back to Unknown, but the localizedName still says "for tart".
- Using two signals is the robust approach: classify by **path**, and fall back to the creator name from `localizedName` for display ("Other: <name>").

### 10. Other users' processes
For `dev.velox.porthelper` (uid 0):
```
proc_pidpath rc= 51 /Library/PrivilegedHelperTools/dev.velox.porthelper
TBSDINFO rc= 0 errno= 1;  LISTFDS rc= 0 errno= 1;  rusage rc= -1 errno= 1
```
So for another uid, only the path is visible. VMs run by `sudo tart` or by another login session
would be listed but could not be measured. Show them as "Other user" with no stats, or hide them.

## Gotchas (summary)
1. The CPU fields are Mach ticks, so multiply by timebase numer/denom.
2. `ppid` is always 1. There is no public responsible-pid or coalition API: coalition appears only in `lsappinfo`'s text output, and `PROC_PIDCOALITIONINFO` is not in the public header. The owner therefore comes from paths and the creator name.
3. `localizedName` is the bundle id at insertion and is localized, so use it for display only.
4. An exit source armed on a dead pid never fires, so re-check ESRCH after arming.
5. Pids get reused. Key a process by `(pid, pbi_start_tvsec/usec)`, not by the pid alone.
6. Uptime: use `pbi_start` wall time, not `ri_proc_start_abstime`.
7. RSS is not Memory; use `ri_phys_footprint`.
8. Toolchain: `Scripts/toolchain.sh` breaks under zsh with an unmatched glob, and refuses CLT-only Macs.

## Plan changes (edits to the approved plan)
1. **`VMProcessProbe.swift`, the discovery trigger:** add **KVO on `NSWorkspace.shared.runningApplications`**
   (filtered to bundle id `com.apple.Virtualization.VirtualMachine`, then a full libproc rescan) as the primary
   event in `MachineController`. It replaces "pane appear, app activation, `didLaunchApplication`, own VM start,
   Refresh". `didLaunchApplication` **never fires for VZ XPC** and should be removed from the list. Keep the
   pane-appear rescan as the informer's (re)connect reconcile. Arm the KVO only while the Machines pane or
   menu-bar VMs tab is visible (or a foreign row is known), so §8 holds with no polling.
2. **`VMProcessProbe.swift`, the CPU math:** document that `ri_user_time/ri_system_time` are Mach ticks
   (verified 1.0000 ratio), and add a selftest that applies timebase 125/3 to 24 000 000 ticks over 1 s wall
   and gets 100%.
3. **`VMProcessProbe.swift`:** key processes by `(pid, start time)`, record `fi_openflags & FWRITE`, and also
   treat NVRAM, ISO, serial-log and VirtioFS-share vnodes as classification inputs, not just disks.
4. **Owner classification:** add the creator name from `NSRunningApplication.localizedName` as a
   display-only fallback ("Other: <name>"), never parsed for logic. Add Lima/Colima (`~/.lima/`,
   `~/.colima/`) to the known owners. Add every workspace `data.img` from `workspaces.json`, because
   relocated workspaces don't match `~/.velox/`. Tart's location honours `TART_HOME`. Docker Desktop
   is listed only when it uses the VZ VMM.
5. **Velox's own VMs:** `MachineConfigurationBuilder` already sets `label`. Also set it for the engine
   (`VMConfiguration.build()`, for example `label = "Docker Engine"`), so Activity Monitor and `lsappinfo` show
   "Virtual Machine Service for Velox (Docker Engine)". Today it shows only "for Velox", which is
   indistinguishable from a Velox VM. This is a zero-cost config field (macOS 27), but it touches engine
   config, so it needs a selftest pin.
6. **Rows from other uids:** `proc_pidinfo`/`proc_pid_rusage` return EPERM for them. Show "Other user" with no stats, or skip them.
7. **Toolchain:** quote the glob in `Scripts/toolchain.sh` (`/Applications/Xcode-"$want"*.app` aborts zsh's
   `source` under `nomatch`). This is out of scope for this unit, so it is only flagged here.

## Manual checks
1. **Activity Monitor naming:**
   1. Run `cd Spikes/HostProbeSpike && swift build && codesign --force --sign - --entitlements ../../Resources/Entitlements/velox.entitlements .build/debug/HostProbe && SCRATCH=$PWD/scratch .build/debug/HostProbe boot-alpine "Label Check" 120`.
   2. Open Activity Monitor → CPU tab and search "Virtual Machine".
   3. Expect "Virtual Machine Service for HostProbe (Label Check)".
   4. Confirm its Memory column equals `HostProbe list`'s footprint.
   5. Delete `scratch/*` afterwards.
2. **Competitor VMs:** on a Mac with UTM (Apple backend), Tart, VirtualBuddy, Docker Desktop (VZ VMM) and OrbStack, start one VM each and run `HostProbe list`. Confirm the open paths match the table in §9 and that `localizedName` shows the creator name. Docker Desktop and OrbStack may run their VZ client from a helper binary with a different name, such as `com.docker.virtualization`.
3. **Sleep/wake:** start a VM, sleep the Mac for 2 minutes, then wake it. Check that uptime from `pbi_start` includes the sleep and that the first CPU% sample after wake is sane.
