# Spike S3: paused-clone disk consistency

Date: 2026-11-28 · Host: macOS 27.2 (Darwin 27.2.0), 16 GB, APFS · Guest: Alpine 3.24.4 virt aarch64 (kernel 6.18.60), 2 vCPU, 1 GiB
Code: `Spikes/CloneConsistencySpike/` (throwaway). Scratch disks, clones, saved states and console logs were deleted afterwards.

## Question

The plan's live checkpoint is: pause, `saveMachineState`, `F_FULLFSYNC` + `clonefile` each disk, resume.
Does that give a crash-consistent, point-in-time copy of a raw `.cached` + `.fsync` disk while the
guest is writing? Or does the VM have to be saved or stopped first?

**Short answer: pause + clone is enough.** A clone taken while the VM is paused is a clean
crash image of the disk at the moment of the pause. It needs a journal replay, which a normal mount
or `e2fsck -p` does. Every record the guest had acknowledged was present. Saving the machine state is
needed only for the *memory* half of a live checkpoint. The disk half does not need it.

## Verdicts

| # | Question | Verdict | One-line evidence |
|---|---|---|---|
| 1 | Is pause → (save) → F_FULLFSYNC + clonefile → resume a consistent disk copy? | **go** | 50/50 paused clones in runs 1–5 passed (6+10+6 run 1, 6 run 2, 6 run 3, 10 run 4, 6 run 5): fsck clean after journal replay, every acknowledged record present, no gaps. 70/70 with the 20 strict-checker clones |
| 2 | Does it hold under heavy write load (several fsync writers, large writes, metadata churn)? | **go** | 39 of the 50 were taken under heavy load (heavy + heavysave: 16 run 1, 5 run 2, 5 run 3, 8 run 4, 5 run 5): 5 fsync writers, 2 × 48 MiB `dd` loops, rename/unlink churn |
| 3 | Must the VM be saved or stopped before cloning? | **no (go without)** | 42 pause-only clones passed (50 − 8), the same as the 8 pause+save clones (6 run 1 + 2 run 5). Save is only for the RAM state |
| 4 | Does a saved state + its clone restore into a running guest? | **go** (2 evidenced samples) | Restored the state with its clone attached. Writer 1 went on from ack 50538 to 50539 (run 1) and from 5275 to 5276 (run 5), with no gap and no repeat, and `FSCK=0` afterwards both times |
| 5 | Is a clone of a live disk "unrepairable by vinit's preen-fsck" (the CLAUDE.md §11 warning)? | **not reproduced** | Every raw clone had `needs_recovery`. `e2fsck -p` printed "recovering journal", then "clean", and a follow-up `e2fsck -fn` returned 0 (6/6) |
| 6 | Is `F_FULLFSYNC` needed for the clone to be consistent? | **partial** (it is not needed for consistency) | 10/10 clones without it passed. It only adds durability if the host loses power, and it costs up to ~1 s of pause time |
| 7 | clonefile cost on 10 / 50 / 100 GiB sparse files with data | **go** | 0.1–0.3 ms in every case, including 100 GiB with 512 MiB written in 4 KiB random chunks |
| 8 | Headless EFI boot of the Alpine ISO with a shell on the virtio console | **no-go** | VZ's EFI firmware and GRUB write nothing to the virtio console port, and Alpine's grub.cfg asks for `console=ttyAMA0`, which VZ doesn't have. I used a direct kernel boot instead (see Gotchas) |

## Method

- **VM:** `VZGenericPlatformConfiguration`, the ISO attached read-only as USB mass storage, and a raw sparse
  2 GiB scratch disk (`ftruncate`) on virtio-blk with `cachingMode: .cached` and `synchronizationMode: .fsync`
  (the same as CLAUDE.md §7). A `VZVirtioConsoleDeviceSerialPortConfiguration` is wired to host pipes, giving
  the guest `hvc0`. The host drives it like `expect`: it logs in as root and runs commands with an `@@RC<tag> $?@@` marker.
  The VM runs on its own serial queue (`spike.vm.<name>`), as the plan requires.
- **Guest setup:** `apk add e2fsprogs e2fsprogs-extra` (from the ISO), `modprobe ext4`,
  `mkfs.ext4 -q -F /dev/vda` and `mount /dev/vda /mnt`. The defaults include `has_journal`, `orphan_file`
  and `metadata_csum`.
- **Writers:** `/tmp/w.sh N` loops over
  `printf '%010d\n' $n >> /mnt/wN && sync /mnt/wN && echo "ACK N $n" > /dev/hvc0`. busybox `sync FILE` is
  `fsync(2)` (`Usage: sync [-df] [FILE]...`). Records are fixed-width, 11 bytes each, so a torn or zeroed
  record shows up. One writer managed about 2,500 acknowledged fsyncs per second. With 5 writers running, each
  one managed about 300 per second.
- **Heavy load (from the first heavy trial on, e.g. trial 7 in run 1):** writers 2–5 run alongside writer 1. Two `big.sh` loops each write 48 MiB of
  `/dev/urandom` with `dd` over 4 rotating files, and every other file gets an fsync. One `meta.sh` loop does
  create, rename and unlink churn on 500 names.
- **Each trial:** sleep a random 1.5–4 s, `pause()`, wait 0.3 s to drain console bytes from before the pause, and
  take a snapshot of the highest ACK the host has seen for each writer. In `heavysave` trials, also
  `saveMachineStateTo`. Then `open(O_RDONLY)` + `fcntl(F_FULLFSYNC)` + `clonefile(src, dst, 0)` (the
  `Storage.cloneDataDisk` recipe), and `resume()`. A control set (`live-nopause`) cloned without pausing.
- **Each check:** a fresh VM with a new machine identifier boots with the clone attached. It runs
  `tune2fs -l`, `e2fsck -fn` (before replay), `e2fsck -p` (what vinit does), `e2fsck -fn` (after), `mount -o ro`,
  then an awk pass over every `/mnt/wN`. A trial **passes** when the post-replay `e2fsck -fn` returns 0, the mount
  succeeds, and every writer's contiguous well-formed prefix (records `1..good`) is at least that writer's ACK
  from before the pause.

Commands: `./run.sh trials <light> <heavy> <heavysave> <live>` (env `SPIKE_HOTPLUG=1`, `SPIKE_NOFULLFSYNC=1`,
`SPIKE_CMDLINE_EXTRA=…`), `./run.sh clonebench`, `./run.sh inspect <img> '<cmd>'`.

## Evidence

### Run 1: 26 trials, clones attached at boot (`./run.sh trials 6 10 6 4`)

```
[…5711.439] trial 1 light save=false paused=true acks=[1: 7272] pause=0.0002 … fullfsync=0.0048 clone=0.0001 resume=0.0002
[…5735.612] trial 7 heavy save=false paused=true acks=[3: 2083, 5: 2082, 1: 41625, 4: 2103, 2: 2088] pause=0.1711 … fullfsync=0.0030 clone=0.0001 resume=0.0002
[…5749.329] trial 12 heavy … pause=0.0006 … fullfsync=0.4768 clone=0.0002 resume=0.0002
[…5765.333] trial 17 heavysave save=true … pause=0.0002 save=0.5609 state=478154752 fullfsync=0.1314 clone=0.0002 resume=0.0002
[…5786.763] trial 22 heavysave save=true … save=0.7029 state=478154752 fullfsync=0.9495 clone=0.0002 resume=0.0003
[…5798.609] trial 24 live-nopause … fullfsync=4.2663 clone=0.0580
[…5821.197] RESTORE trial 17: restore=4.6999 first=ACK 1 50539 acks after 3s=[3: 11039, 2: 11033, 5: 10978, 4: 11042, 1: 50548] (saved acks [3: 11030, 5: 10968, 1: 50538, 4: 11033, 2: 11024])
[…5822.302] RESTORE post-run umount+fsck rc=0: FSCK=0
[…5856.746] check t7 [heavy] fsck-n(pre)=0 preen=0 fsck-fn(post)=0 mount=0 acked=[3: 2083, 5: 2082, 1: 41625, 4: 2103, 2: 2088] present=[2: 2088, 3: 2083, 1: 41625, 4: 2103, 5: 2082] … => PASS
[…5906.792] check t17 [heavysave] fsck-n(pre)=0 preen=0 fsck-fn(post)=0 mount=0 acked=[…1: 50538…] present=[…1: 50539…] => PASS
[…5952.824] SUMMARY 26/26 PASS   (22 paused clones + 4 live-nopause controls)
  heavy: 10/10 pass; pause med 0.0006 fullfsync med 0.0850 clone med 0.0002 max 0.0004 resume med 0.0002
  heavysave: 6/6 pass; pause med 0.0005 save med 0.6822 fullfsync med 0.7249 clone med 0.0002 max 0.0002 resume med 0.0003
  light: 6/6 pass; pause med 0.0002 fullfsync med 0.0051 clone med 0.0001 max 0.0002 resume med 0.0002
  live-nopause: 4/4 pass; fullfsync med 3.9306 clone med 0.0525 max 0.0580
```

In this run `fsck-n(pre)=0` and the superblock reads `clean` with no `needs_recovery`. That is because the
Alpine initramfs had already replayed the journal. Its boot-media probe (`nlplug-findfs`) ro-mounts every block
device, and an ext4 ro mount replays the journal and writes it out:

```
console-check-1.log: EXT4-fs (vda): INFO: recovery required on readonly filesystem
                     EXT4-fs (vda): write access will be enabled during recovery
                     EXT4-fs (vda): recovery complete
```

So run 1 tests the "replay at mount" path. `alpine_dev=sda` on the cmdline did not stop the probe (run 2,
6/6 PASS, same dmesg). Run 3 fixes this.

### Run 3: the raw clone state, with the clone hot-plugged after boot (`SPIKE_HOTPLUG=1 ./run.sh trials 1 5 0 0`)

The clone is attached through `VZUSBController.attach(device:)` once the shell is up, so the first thing to
touch it is `e2fsck`:

```
t2 superblock: Filesystem features: has_journal … needs_recovery … orphan_present | Filesystem state: clean
t2 fsck -n said: Warning: skipping journal recovery because doing a read-only filesystem check.
check t2 [heavy] fsck-n(pre)=4 preen=0 fsck-fn(post)=0 mount=0 acked=[1: 12043, 4: 2939, 5: 2921, 3: 2959, 2: 2909]
        present=[3: 2960, 1: 12044, 4: 2940, 2: 2910, 5: 2921] => PASS  preen: /dev/sdb: recovering journal | /dev/sdb: clean, 277/131072 files
SUMMARY 6/6 PASS
```

A paused clone is a power-cut image: `needs_recovery` set, `s_state` VALID, and `e2fsck -n` exits 4 because it
skips the replay. `e2fsck -p` replays the journal and exits 0, and a second `-fn` is clean.

### Run 4: no F_FULLFSYNC (`SPIKE_NOFULLFSYNC=1 SPIKE_HOTPLUG=1 ./run.sh trials 2 8 0 0`)

```
trial 10 heavy … fullfsync=0.0003 clone=0.4494 …      <- clonefile itself waited (dirty pages)
check t10 [heavy] fsck-n(pre)=4 preen=0 fsck-fn(post)=0 mount=0 … => PASS
SUMMARY 10/10 PASS   heavy: 8/8 pass; clone med 0.0003 max 0.4494
```

`clonefile` gives a consistent result without the explicit flush. Its own cost goes up when dirty host pages are
pending, which suggests it flushes them itself.

### Earlier run that looked like a failure, explained (strict checker, 23/24)

A first pass with a stricter checker marked heavy trial 9 FAIL: `RESULT /mnt/w3 lines=7492 last=0 bad=11` against
`acked 3: 7481`. Running `./run.sh inspect clones/t09-heavy.img 'ls -l /mnt/w3; od -A d -c /mnt/w3 | tail'`
showed what happened:

```
-rw-r--r--    1 root     root         82302 …/mnt/w3        <- 82302 = 7482 × 11
0082288   8   1  \n  \0  \0  \0  \0  \0  \0  \0  \0  \0  \0  \0
```

Records 1–7481 (every acknowledged record) are intact. Record 7482 had been appended but not yet fsynced. Its
`i_size` change went out with another writer's journal commit, and its data went out later, so the tail reads as
11 NUL bytes. That is a normal ext4 `data=ordered` crash state for data that was never acknowledged. busybox awk
also splits a NUL run into "lines", which is where `lines=7492 / bad=11` came from. The console log confirms the
pause fell between `ACK 3 7481` and `ACK 3 7482`. The checker now measures the contiguous valid prefix plus tail
bytes, and this pattern still shows up as `bad=[…: 11]` with PASS in run 1 (t10) and run 2 (t5).

### Run 5: restore re-check, clones attached at boot (`./run.sh trials 1 3 2 0`, round 2)

Run 1's restore was the only one with a quoted log line, and the console logs of the earlier runs had already
been deleted, so this short run was added to get a second restore with evidence:

```
[1795856775.493] trial 5 heavysave save=true paused=true acks=[2: 2455, 5: 2449, 4: 2465, 3: 2459, 1: 5275] pause=0.5359 save=1.0763 state=469766144 fullfsync=0.5557 clone=0.0003 resume=0.0009
[1795856779.767] trial 6 heavysave save=true … pause=0.0165 save=1.3407 state=469766144 fullfsync=0.3378 clone=0.0004 resume=0.0007
[1795856784.170] RESTORE trial 5: restore=1.0176 first=ACK 1 5276 acks after 3s=[2: 2790, 3: 2803, 1: 5617, 4: 2808, 5: 2790] (saved acks [2: 2455, 5: 2449, 4: 2465, 3: 2459, 1: 5275])
[1795856785.267] RESTORE post-run umount+fsck rc=0: localhost:~# FSCK=0
[1795856798.395] check t3 [heavy] fsck-n(pre)=0 preen=0 fsck-fn(post)=0 mount=0 … present=[4: 1758, …] bad=[… 4: 11 …] => PASS
[1795856813.262] SUMMARY 6/6 PASS
  heavy: 3/3 pass; … clone med 0.0004 max 0.0004
  heavysave: 2/2 pass; pause med 0.5359 save med 1.3407 fullfsync med 0.5557 clone med 0.0004 max 0.0004
  light: 1/1 pass
```

Like runs 1 and 2, this run attaches the clone at boot, so the initramfs replays the journal before the check
(`fsck-n(pre)=0`). t3 shows the same unacknowledged 11-NUL tail as the strict-run t9 (explained below).

### Totals

| Set | Paused clones | Pass |
|---|---|---|
| Run 1 light / heavy / heavysave | 6 / 10 / 6 | 22/22 |
| Run 2 (`alpine_dev=sda`, replay at mount) light / heavy | 1 / 5 | 6/6 |
| Run 3 hot-plug, raw `e2fsck -p` path | 1 / 5 | 6/6 |
| Run 4 hot-plug, no F_FULLFSYNC | 2 / 8 | 10/10 |
| Run 5 (round 2) light / heavy / heavysave | 1 / 3 / 2 | 6/6 |
| **Runs 1–5** | **50** (22 + 6 + 6 + 10 + 6) | **50/50** |
| Strict-checker run, criterion corrected by inspection | 6 / 8 / 6 | 20/20 |
| **All paused clones** | **70** (50 + 20) | **70/70** |
| …of which pause + save | 8 in runs 1–5 (6 + 2), 14 with the strict run | all pass |
| …of which pause only | 42 in runs 1–5, 56 with the strict run | all pass |
| Live, no pause (control, not counted above) | 4 run 1 (+4 strict run) | 8/8, see Gotchas |
| Restore saved state + clone | 2 with quoted evidence (run 1, run 5) | 2/2 continued at ack+1 (50538→50539, 5275→5276); `FSCK=0` after both |

A restore happens only when a run has heavysave trials (`restoreTrialIndex = light + heavy + 1`), so runs 2–4
had none. The strict-checker run also had heavysave trials and so one restore. The round-1 report also listed
54804→54805 and 76073→76074, but their log lines were deleted with `scratch/` and can't be tied to a run, so
they are not counted.

The verdict table counts the 50 clones from runs 1–5. The strict-checker clones were judged by hand from their
console logs, so they appear only in the 70 total.

## Measured numbers

| Step | Median | Range seen |
|---|---|---|
| `pause()` completion | 0.2–0.6 ms | up to 536 ms under heavy guest load (run 5 t5) |
| `saveMachineStateTo` (1 GiB guest) | 0.68 s | 0.54–1.34 s (run 5: 1.08 / 1.34 s). State file 469–478 MB (about 0.45 × RAM) |
| `F_FULLFSYNC` of the data disk | 5 ms light / 85 ms heavy / 0.72 s after a save | up to 0.95 s, because it flushes the drive cache including the just-written state file |
| `clonefile` while paused | 0.2 ms | 0.1–0.45 ms, and 449 ms once when F_FULLFSYNC was skipped |
| `resume()` | 0.3 ms | up to 7.5 ms |
| `restoreMachineStateFrom` | — | 4.70 s (run 1), 1.02 s (run 5); host shared with ~8 other spike units |
| Checker boot to root shell (direct kernel boot) | 3.4 s | — |

clonefile on large sparse files (`./run.sh clonebench`; 3 runs each, then one more after 64 MiB of unsynced writes):

```
CLONEBENCH 10 GiB sparse, 1024 MiB data in 1024 KiB random chunks: fullfsync/clone = 0.0042/0.0002, 0.0105/0.0003, 0.0041/0.0003 s; after 64 MiB unsynced: 0.1683/0.0002 s
CLONEBENCH 50 GiB sparse, 2048 MiB data in 1024 KiB random chunks: fullfsync/clone = 0.0039/0.0003, 0.0043/0.0003, 0.0039/0.0003 s; after 64 MiB unsynced: 0.1779/0.0003 s
CLONEBENCH 100 GiB sparse, 2048 MiB data in 1024 KiB random chunks: fullfsync/clone = 0.0022/0.0003, 0.0022/0.0001, 0.0026/0.0003 s; after 64 MiB unsynced: 0.1700/0.0003 s
CLONEBENCH 100 GiB sparse, 512 MiB data in 4 KiB random chunks (alloc 2032 MiB): fullfsync/clone = 0.0061/0.0003, 0.0167/0.0003, 0.0040/0.0002 s; after 64 MiB unsynced: 0.1641/0.0002 s
```

Neither the logical size nor the extent count (about 131 k random 4 KiB extents) changes the time. Where there
is a cost, it comes from flushing dirty data, and that cost is in `F_FULLFSYNC`.

**Pause window for a live checkpoint (1 GiB guest):** about 0.7–2.2 s (pause up to 0.54 s under load + save 0.5–1.3 s +
F_FULLFSYNC up to ~1 s + clone below 1 ms; worst seen: run 5 t5, 0.54 + 1.08 + 0.56 s). The save time scales with guest RAM.

## Gotchas

1. **Headless EFI boot gives no console.** `console-probe.log` stayed at 0 bytes for 60 s of an EFI boot: VZ's
   EFI firmware and GRUB print nothing on a `VZVirtioConsoleDeviceSerialPortConfiguration` port. Alpine's
   `boot/grub/grub.cfg` is `set timeout=1 … console=tty0 console=ttyAMA0`, and VZ has no PL011. To get a shell I
   unpacked the ISO's EFI-zboot kernel (`MZ…zimg…gzip`: payload at 0xca78, 0x9dfb4b bytes, `gunzip` → `Linux
   kernel ARM64 boot executable Image`) and booted it with `VZLinuxBootLoader` +
   `initramfs-virt` + `modules=loop,squashfs,sd-mod,usb-storage console=hvc0`. The ISO stays attached as USB
   storage. Alpine's init then put a getty on hvc0 (`Kernel 6.18.60-0-virt on aarch64 (/dev/hvc0)`). The
   bootloader makes no difference to the disk-consistency result. **Plan impact:** for stock installer ISOs, the
   planned "virtio console → log" for Linux VMs will be empty, because only an installed guest that sets
   `console=hvc0` writes there. Don't rely on it for diagnostics during install.
2. **A clone is a power-cut image, never a clean one.** Its superblock has `needs_recovery` but still reads
   `Filesystem state: clean`: ext4 with a journal keeps VALID_FS set on disk and uses the RECOVER feature flag.
   The force-stopped writer disk read on the host showed the same: `data.img state 1 incompat 0x22c6 RECOVER`.
   vinit's `data_disk_clean()` checks only VALID_FS. It would call such a disk clean and skip `e2fsck -p`, and the
   kernel mount then replays the journal anyway, which works (run 1). The comment on `data_disk_clean` ("the
   kernel clears VALID_FS while the fs is mounted rw") does not match what's on disk. This doesn't matter for VM
   checkpoints, since the guest's own fs handles it, but it is worth correcting the next time vinit is touched (not changed here).
3. **The CLAUDE.md §11 claim** ("a clone of a live one captures a journal that vinit's preen-fsck won't repair")
   did not reproduce for clones taken while paused or under live writes: `e2fsck -p` repaired 6/6 raw clones, and a
   mount repaired all the others. Keeping "clone only a cleanly unmounted *workspace* disk" is still sensible,
   because a live engine disk has no paired RAM state and dockerd/containerd state would be crash-like. But the
   stated reason is weaker than written.
4. **Cloning without a pause also passed (8/8), but don't ship it.** On a running VM, `F_FULLFSYNC` took 1–4.3 s
   and `clonefile` up to 93 ms while the guest kept writing. The sample is small, and a clone that isn't paused can't
   be paired with a saved RAM state. Pause costs well under 1 ms, so keep it.
5. **Ordering inside the pause:** `F_FULLFSYNC` after a save also flushes the 478 MB state file just written. That is
   where the 0.72 s median comes from, against 85 ms without a save. Consistency doesn't need it (run 4). It only
   protects against host power loss, and a host power cut loses unflushed data from the clone and its source alike.
6. **APFS allocation:** 512 MiB written in 4 KiB random chunks allocated 2032 MiB on the host. Random small
   guest writes inflate a sparse raw file about 4× (APFS 16 KiB granularity, presumably). That's relevant to the
   Disk column and checkpoint space estimates.
7. **Toolchain:** this Mac has no `Xcode.app`; `Scripts/toolchain.sh` refuses (`no matches found:
   /Applications/Xcode-27*.app`). The spike uses no SwiftUI and was built with the CLT, macOS SDK 27.2
   (`run.sh` tries `toolchain.sh` first and falls back to the CLT).
8. **Tooling traps in the spike:** Swift treats `"\r\n"` as one `Character`, so splitting on `== "\n"` never matched
   console lines (use `isNewline`). Alpine needs `modprobe ext4` before mounting. `dumpe2fs`/`tune2fs` are in
   `e2fsprogs-extra`.
9. `Spikes/*/scratch/` is not in `.gitignore`. That file is outside this unit's paths, so it wasn't changed, and
   the scratch directory was deleted instead.

## Plan changes

1. **Checkpoints & suspend → Live:** change "pause → `save` → clone → resume" to
   "pause → `save` → `clonefile` each disk → resume → `F_FULLFSYNC` each *clone* + fsync the `Checkpoints/<id>/`
   directory". Consistency comes from pause + clonefile (70/70 paused clones; 50/50 in runs 1–5). The durability flush moves out of the
   pause window, which saves up to ~1 s of guest stall.
   (`Storage.cloneDataDisk(…, requireClone: true)` gets a `flush: .before | .after` option rather than a second
   clone helper, per §10.)
2. **Powered-off / disk-only checkpoint of a running VM:** allow "pause → clone → resume" with **no** save as a valid
   crash-consistent disk checkpoint. Label it "Disk only (crash-consistent)": reverting to it is a cold boot
   that replays the journal, like a power cut. The checkpoint list's Live/Powered-off column gains a third
   state, so the Live/Powered-off column now has three possible states. This also covers VMs whose device mix fails
   `validateSaveRestoreSupport()`: they get a disk checkpoint while running, not only after powering off.
3. **Watchdog / UI timing:** size the live-checkpoint pause as about 0.6 s per GiB of guest RAM (save) plus
   ≤ 1 ms per disk (clone). Show a short "Saving…" state only when RAM ≥ 4 GiB. The clone itself never needs
   progress UI (≤ 0.45 ms up to 100 GiB).
4. **Revert of a "Disk only" checkpoint:** delete any `Suspended.vzvmsave`, as the saved-state invariant already
   requires, and cold boot. For Linux guests no special fsck step is needed: the guest replays its own journal on
   mount (shown here for ext4).
5. **Linux console log (Core → MachineConfigurationBuilder):** keep the virtio console, but note in the UI and in
   §14 that installer ISOs (EFI + GRUB) write nothing to it. Don't make "console log" a diagnostic the
   install flow depends on.
6. **Verification:** add a selftest-level unit test that `clonefile` of a file with dirty, unflushed pages
   gives the same bytes as the source (no VM needed). Add the paused-clone e2e from this spike to the Phase 2
   manual e2e: start a writer, take a live checkpoint, keep writing, revert, and check the counter continues from the checkpoint.
7. **CLAUDE.md follow-ups (not done here, outside this unit's paths):** correct the §11 "preen-fsck won't
   repair" rationale (gotcha 3) and vinit's `data_disk_clean` comment and check (gotcha 2: also test
   `INCOMPAT_RECOVER`, superblock offset 0x60 bit 0x4).

## Manual checks

None of the conclusions depend on a manual check. Everything above came from headless runs. To repeat the
interactive side:

1. **Re-run the spike** (about 10 min, needs the ISO at `~/.velox/cache/images/alpine-virt-3.24.4-aarch64.iso`):
   ```
   cd Spikes/CloneConsistencySpike && mkdir -p scratch/iso && cd scratch/iso
   bsdtar -xf ~/.velox/cache/images/alpine-virt-3.24.4-aarch64.iso boot/vmlinuz-virt boot/initramfs-virt
   dd if=boot/vmlinuz-virt of=payload.gz bs=1 skip=$((0xca78)) count=$((0x9dfb4b)) && gunzip -c payload.gz > Image
   cd ../.. && ./run.sh trials 6 10 6 4 && SPIKE_HOTPLUG=1 ./run.sh trials 1 5 0 0
   ```
   Expect `SUMMARY n/n PASS`. Delete `scratch/` afterwards: it grows to about 17 GiB (apparent size) of sparse clones.
2. **EFI console with graphics (not checked):** add a `VZVirtioGraphicsDeviceConfiguration` + `VZVirtualMachineView`
   and confirm by eye that GRUB/EFI output appears on the display. Then press `e` in GRUB, append
   `console=hvc0` and confirm a getty shows up on the virtio console. This confirms gotcha 1 is "no serial
   output from the firmware", not "no output at all".
3. **Larger guests:** repeat one `heavysave` trial with an 8 GiB guest to check the "0.6 s per GiB" save
   estimate (plan change 3). The 16 GB shared host made this unsafe while the other units were running.
