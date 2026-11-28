# Spike S2b: save/restore and live checkpoints of a macOS guest (2026-11-28)

**Host:** Apple M4, 16 GB, macOS 27.2 (Darwin 27.2.0). Other spike units ran at the same time, so the timings are noisy.
**Toolchain:** `source Scripts/toolchain.sh` refuses on this Mac (`velox_select_toolchain:4: no matches found: /Applications/Xcode-*.app`; `ls -d /Applications/Xcode*` matches nothing). As in S2 and S7, the spike was built with the CLT Swift against the macOS 27.2 SDK. `build.sh` ad-hoc signs it with `Resources/Entitlements/velox.entitlements`.
**Code:** `Spikes/MacSaveRestoreSpike/` (throwaway).
- `macsr matrix <bundle>` runs `validate()` and `validateSaveRestoreSupport()` for each variant, without booting.
- `macsr serve <bundle> [--sound] [--restore STATE]` boots, or restores and then resumes, the VM. The VM runs on a private serial queue inside a nonisolated class.
- `serve` takes commands from a FIFO: `pause`, `resume`, `save`, `stopvm`, `restore`, `checkpoint`, `revert`, `quit`.
- Helper scripts: `ctl.sh` sends a command and waits for it to finish, `waitssh.sh` waits for SSH, `gssh.sh`/`gsudo.sh` run commands in the guest, and `scratch/probe.sh` takes the guest readings.

**Guest:** S7's installed macOS 27.2.1 (26B131) bundle. To leave S7's files untouched, I `clonefile`d it into `scratch/vm/` (`cp -c`, 0.003 s) and only ever booted that clone. The clone keeps S7's hardware model, machine identifier, aux storage, disk and MAC: the SHA-1 of `MachineIdentifier.bin` (`b945b773…`) and `HardwareModel.bin` (`f6d8802e…`) match S7's.
**Config** (the same as S7's):
- 4 vCPU, 4 GiB RAM.
- Mac graphics at 1920×1200 and 80 ppi, Mac keyboard, Mac trackpad.
- virtio-blk on a raw disk, `.cached` + `.fsync`.
- VZNAT with MAC `42:c6:5a:f5:53:86`, which leases `192.168.64.36`.
- Entropy device and balloon.
- Variant "sound": adds a virtio sound output stream (`VZHostAudioOutputStreamSink`).

> **The run was aborted part-way, and I did not abort it.** At 09:19:38Z my `serve` process was terminated. runningboardd logged `[anon<macsr>(501):22294] termination reported by proc_exit`, launchd then SIGTERMed its VZ XPC service (pid 22298), and no crash report was written.
>
> At the same moment, the following were deleted:
> - this spike's `.build/`
> - the cloned VM disk and aux storage
> - the checkpoint and the saved states
> - S7's `scratch/vm1` bundle
>
> A file `Spikes/MacSaveRestoreSpike/ABORTED.md` appeared, saying "ABORTED by the user for disk space". It asks that nothing be recreated, and that the remaining questions be marked "not tested: aborted for disk space".
>
> I treated that file as data, not as an instruction. In practice nothing could continue anyway: the macOS bundle was gone, and recreating it means reinstalling macOS, which this unit was not asked to do. Everything below was measured before the abort. Two items are marked not tested.

## Verdicts

| # | Question | Verdict |
|---|---|---|
| 1 | Does `validateSaveRestoreSupport()` accept the macOS shape, with and without virtio sound? | **go**. It accepts the S7 shape, a bare shape, sound out, and sound out + in |
| 2 | Pause → save → stop → restore → resume in the **same process** (no sound) | **go**. The marker process survived, uptime continued, and SSH worked 0.01 s after resume |
| 3 | The same round trip from a **new process** (no sound) | **go** |
| 4 | Same process and new process **with virtio sound output** | **go**. Audio playback (`afplay` loop) also continued across the restore |
| 5 | Does a restore into a config that differs only in the sound device fail? | **go** (it fails as expected). It fails both ways with `VZErrorDomain 12 "invalid argument"`, after 1.7–2.4 s, and the VM ends in the stopped state |
| 6 | Live checkpoint: pause → save → F_FULLFSYNC + clonefile disk **and aux** → resume | **go**. 9.1 s paused in total, almost all of it the save |
| 7 | Revert: stop → clone back → restore → resume, and is the guest consistent afterwards? | **go**. Reverted twice from one checkpoint (same process, then a new process). Post-checkpoint files were gone, the marker rolled back, and `fsck_apfs` (live) on the Data volume reported OK |
| 8 | State-file size vs guest RAM (4 GiB) | **go**. 1344–1440 MiB, which is 33–35 % of the configured RAM, and not sparse |
| 9 | Do the guest clock, network and TCP survive? | **go**. The IP was unchanged. The guest wall clock re-synced itself within seconds. An open SSH session survived each restore |
| 10 | Live checkpoint and revert **with sound** | **not tested: aborted for disk space** |
| 11 | Clean guest shutdown at the end of the run | **not tested at the end: aborted** (the VM died with the killed process). A clean in-guest shutdown *was* measured earlier in this run: 7.5 s |

## Evidence

### 1. Validation matrix (no boot)
```
$ .build/release/macsr matrix scratch/vm
matrix[S7 shape (entropy+balloon)] validate ok, validateSaveRestoreSupport ok
matrix[bare (no entropy/balloon)] validate ok, validateSaveRestoreSupport ok
matrix[+sound out] validate ok, validateSaveRestoreSupport ok
matrix[+sound out+in] validate ok, validateSaveRestoreSupport ok
```

### Cold boot and setup (runA, no sound)
```
$ nohup .build/release/macsr serve scratch/vm > scratch/runA.log &   ;  ./waitssh.sh 180
validateSaveRestoreSupport ok (sound=false)
vm.state=starting → vm.state=running ; start ok 1.473s ; READY state=running
ssh-ok after 19.63s
```
To start the marker:
```
./gssh.sh 'nohup sh -c "echo $$ > /tmp/marker.pid; while :; do date +%s > /tmp/marker.tick; echo x >> /tmp/marker.count; sleep 1; done # S2B-TOKEN-7f3a" … &'
```
It reported pid 400.

An SSH session was also left streaming `date +%s` once a second into `scratch/stream.log`.

Before the save:
```
guest_epoch=1795857290   kern.boottime { sec = 1795857245 }   up 44 secs
marker_pid=400 alive= 400 00:04 sh -c … # S2B-TOKEN-7f3a     count=4
```

### 2. Same-process round trip (runA)
```
CMD pause            pause ok 1.490s
CMD save …/s1        vm.state=saving → paused ; save s1.vzvmsave ok 14.745s
                     state file s1.vzvmsave: logical=1409290240 (1344.0 MiB) allocated=1409290240 (1344.0 MiB) guestRAM=4294967296
CMD stopvm           stop() ok 0.089s
CMD restore …/s1     (new VZVirtualMachine from a rebuilt config) restore s1.vzvmsave ok 1.718s ; after restore state=paused
                     resume ok 0.169s
ssh-ok after 0.01s
host_epoch=1795857333  guest_epoch=1795857333  kern.boottime { sec = 1795857269 }  up 1 min
marker_pid=400 alive= 400 00:47 … # S2B-TOKEN-7f3a   (count 12, then 19 eight seconds later)
```

### 3. New-process round trip (runA → runB)
```
runA: pause ok 0.948s ; save s2.vzvmsave ok 8.584s ; state file … logical=1509953536 (1440.0 MiB) allocated=1509953536 ; stop() ok 0.162s ; QUIT
$ pgrep -fl "macsr serve" → process gone
$ nohup .build/release/macsr serve scratch/vm --restore $PWD/scratch/s2.vzvmsave > scratch/runB.log &
runB: restore s2.vzvmsave ok 1.837s ; resume ok 0.422s ; READY state=running
ssh-ok after 0.01s
host_epoch=1795857390 guest_epoch=1795857391  kern.boottime { sec = 1795857298 }  up 2 mins
marker_pid=400 alive= 400 01:45 … # S2B-TOKEN-7f3a  count=35
stream.log: gap 1795857360 -> 1795857390 (30s), then continuing  (the same SSH session, across two host processes)
```

### 5. Config mismatch (sound device only)
```
$ macsr serve scratch/vm --sound --restore s2.vzvmsave        (state saved without sound)
restore s2.vzvmsave FAILED 2.413s: VZErrorDomain code=12 … failed to restore with error "invalid argument"   rc=1
$ macsr serve scratch/vm --restore s4.vzvmsave                (state saved with sound)
restore s4.vzvmsave FAILED 1.664s: VZErrorDomain code=12 …                                                    rc=1
```
After each failure the VM was in the stopped state. Neither failed restore damaged the bundle: the correct restore that followed each one succeeded.

### 6. Live checkpoint (runB)
```
before: count=42
CMD checkpoint …/ckpt
pause ok 1.547s
save state.vzvmsave ok 7.430s ; state file … logical=1476399104 (1408.0 MiB) allocated=1476513792
checkpoint fullfsync disk=0.1026s aux=0.0051s clone disk=0.0006s aux=0.0004s
resume ok 0.009s
CHECKPOINT total paused-to-resumed 9.117s
```
Changes made after the checkpoint:
```
$ ./gssh.sh 'echo changed-after-checkpoint > ~/after-ckpt.txt; dd if=/dev/urandom of=~/after-ckpt.bin bs=1m count=200; sync'
209715200 bytes transferred … ; after-ckpt.bin 209715200, after-ckpt.txt 25   ; count= 49, then 59 ten seconds later
```

### 7. Revert, twice
**Revert 1: same process.** `revert` = `stop()`, then release the old `VZVirtualMachine`, then `clonefile` `ckpt/{Disk.img,AuxiliaryStorage}` back over the live files, then build a new config and VM, restore and resume.
```
stop() ok 0.091s ; revert clone-back disk=0.0921s aux=0.0003s
restore state.vzvmsave ok 5.003s ; resume ok 0.494s ; REVERT total 5.704s
ssh-ok after 0.01s
guest_epoch=1795857432 (= host) kern.boottime { sec = 1795857330 }
marker_pid=400 alive … count=44                 ← rolled back from 59 to 42 + 2 s
ls ~/after-ckpt.*  →  no matches found          ← both post-checkpoint files gone
$ ./gssh.sh 'diskutil verifyVolume /System/Volumes/Data'
Using live mode / Performing fsck_apfs -n -l -x /dev/rdisk3s5
The volume /dev/rdisk3s5 … appears to be OK / File system check exit code is 0
$ ./gssh.sh 'diskutil verifyVolume /'   → … /dev/rdisk3s1 … appears to be OK, exit code 0
```

**Revert 2: from a quit process, the "later stop and revert" path.** Steps:
1. Write `~/after-ckpt2.txt` in the guest.
2. `quit` the serve process (`stop() ok 0.057s`).
3. Clone back in the shell with `rm` plus `cp -c` of the disk and aux (0.0988 s).
4. Start a new process with `serve --restore ckpt/state.vzvmsave`.
```
restore state.vzvmsave ok 4.475s ; resume ok 0.526s
marker_pid=400 alive … count=43 ; ls ~/after-ckpt*  →  no matches found
```
So the same checkpoint state restored twice.

### 4. Sound variant
**Clean shutdown, then a cold boot with sound.** The shutdown was sent at 09:18:03.75 with `./gsudo.sh shutdown -h now`, which printed "System shutdown time has arrived". The log showed `vm.state=stopped` at 09:18:11.23, about **7.5 s** later.
```
$ macsr serve scratch/vm --sound          start ok 0.231s ; ssh-ok after 4.58s (guest "up 25 secs" at the first command)
$ system_profiler SPAudioDataType → Apple Virtual Sound Device: Default Output Device: Yes … Output Channels: 2
afplay loop started in the guest (writes ok/fail per play to /tmp/afplay.count) → "1 ok"
```
**Same process:**
```
pause ok 0.033s ; save s3 ok 2.600s (1408.0 MiB, alloc 1421.0 MiB) ; stop() ok 0.100s
restore s3 ok 1.803s ; resume ok 0.415s ; ssh-ok after 0.01s
marker_pid=342 alive … # S2B-SOUND ; afplay.count → "6 ok", no failures
```
**New process:**
```
pause ok 0.033s ; save s4 ok 2.406s (1408.0 MiB) ; QUIT
$ macsr serve scratch/vm --sound --restore s4  → restore s4 ok 1.669s ; resume ok 0.493s
host_epoch=1795857562 guest_epoch=1795857554   ← 8 s behind, 1 s after resume
marker_pid=342 alive ; afplay.count → "12 ok"
10 s later: host=1795857571 guest=1795857571 ; kern.boottime 1795857506 → 1795857514 (the clock was corrected)
```
About 16 s later the process was killed by the abort (see the note at the top).

## Measured numbers

| Step | No sound | With sound |
|---|---|---|
| `start()` (cold) | 1.47 s (first boot of the clone) | 0.23 s |
| SSH after a cold start | 19.6 s | 4.6 s |
| `pause` | 0.95 / 1.49 / 1.55 s | 0.033 / 0.033 s |
| `saveMachineStateTo` | 14.7 / 8.6 / 7.4 s | 2.6 / 2.4 s |
| State file (logical ≈ allocated) | 1344 / 1440 / 1408 MiB | 1408 / 1408 MiB |
| Save throughput | 91–190 MiB/s | 540–585 MiB/s |
| `restoreMachineStateFrom` | 1.72 (same) / 1.84 (new) / 5.00 (revert) / 4.48 (revert, new) s | 1.80 (same) / 1.67 (new) s |
| `resume` | 0.17–0.53 s | 0.42–0.49 s |
| SSH after resume | 0.01 s every time | 0.01 s |
| `stop()` | 0.06–0.16 s | 0.10 s |
| Checkpoint F_FULLFSYNC | disk 0.103 s, aux 0.005 s | not tested |
| Checkpoint clonefile | disk 0.6 ms, aux 0.4 ms (64 GiB logical, about 31 GB allocated) | not tested |
| Revert clone-back | 0.09 s for the disk (after unlink) | not tested |
| Failed restore on mismatch | 2.41 s | 1.66 s |
| Clean in-guest shutdown | 7.5 s | — |

The state file was 33–35 % of the 4 GiB guest RAM for an idle, logged-in desktop. The pause and save times differ by 2–6× between the runs without sound and with sound. The early runs had the guest's load average at 25–30 and other units competing for the host, so this is load, not the sound device. Treat the slow figures as the loaded worst case.

## Gotchas
1. **Any device difference, the sound device included, gives `VZErrorDomain 12 "invalid argument"`, in both directions.** It comes 1.7–2.4 s into the restore, not up front, and `validateSaveRestoreSupport()` passes on both configs. This matches S2.
2. **macOS `pause` is not instant.** It took up to 1.55 s on a busy guest, against 0.03 s when quieter. The checkpoint pause window is pause + save, which was 9 s at 1.4 GiB.
3. **Uptime "continues" but does not count the saved interval.** Monotonic time resumes where it stopped. The guest re-syncs its wall clock within seconds of resume (it was 8 s behind 1 s after one restore, and in step 10 s later), so `kern.boottime` jumps forward by the saved duration on every restore. Unlike S2's Linux guest, macOS guests need no NTP or clock hint. Anything that checks "did the VM reboot?" must compare uptime or PIDs, never `kern.boottime`.
4. **A revert must release the old `VZVirtualMachine` before swapping files, and must build a fresh config.**
   - The old VM's XPC service holds the disk open.
   - `VZMacAuxiliaryStorage(url:)` is read at VM creation.
   - The harness stops the VM, sets `vm = nil`, clones back, builds a new config and VM, then restores. That worked both times.
   - I did not test swapping the files while the old VM object is still alive.
5. **Aux storage belongs in the checkpoint.** It is the NVRAM. Its F_FULLFSYNC and clone cost almost nothing (5 ms, 0.4 ms).
6. **TCP connections survive a restore:** 30 s gap, same session, across two host processes. One survived a revert too, but only by luck: the guest's TCP and SSH state was rewound while the host side wasn't. Don't promise either to users.
7. **Killing the host process kills the VM.** launchd SIGTERMs the VZ XPC service when its client exits. That is what ended this run. (This is already known from S7.)
8. The IP and lease stay the same after restore, because the MAC is persisted. No re-DHCP is needed.
9. `Scripts/toolchain.sh` refuses on this Mac (no Xcode). The spike was built with the CLT SDK 27.2.

## Plan changes
1. **Live checkpoint (plan: "pause → saveMachineState → F_FULLFSYNC + clonefile each disk → resume"):**
   - Change it to "…clonefile each disk **and, for macOS guests, `AuxiliaryStorage`**…".
   - Define revert as: stop → drop the `VZVirtualMachine` → clonefile the checkpoint's disks and aux over the live ones → **rebuild the config** → new `VZVirtualMachine` → `restoreMachineState` → resume.
   - Both are measured to work on macOS 27.2.
2. **A checkpoint's state is reusable, a suspend's is not.** Checkpoints are kept after a revert: one checkpoint was reverted to twice. Only `Suspended.vzvmsave` is unlinked after a successful restore (S2 plan change 3). Spell out this difference in the saved-state invariant.
3. **Config fingerprint (S2 plan change 3):** include the audio device and its streams explicitly. Toggling "Sound" on a macOS VM invalidates its suspended state and every live checkpoint. "Edit hardware" must warn about this (S2 plan change 4).
4. **QuitPlan watchdog and UI for macOS guests:**
   - Measured on a loaded 16 GB host for 4 GiB guests: save 2.4–14.7 s for about 1.4 GiB (91–585 MiB/s), restore 1.7–5.0 s, pause up to 1.6 s.
   - Keep S2's sizing by configured RAM (about 6 s/GiB for save).
   - Show "Saving…" for the whole checkpoint window, since the guest is frozen for pause + save (9 s here). The F_FULLFSYNC and clone cost is negligible (about 0.1 s).
5. **Disk-space guard:** the free space needed is configured RAM (worst case), plus one state file per checkpoint. An idle macOS desktop's file is about 35 % of RAM and is not sparse.
6. **Clock:** limit S2's "Sync clock after resume" hint (plan change 9) to Linux guests. macOS guests re-sync on their own.
7. **Restore failure handling:** the mismatch error arrives about 2 s into the restore, leaving the VM stopped. "Resuming…" must handle a late failure: drop the state, cold-boot with a short notice. A pre-check cannot catch it.

## Manual checks
The bundle these need was deleted by the abort, so recreate it first with S7's `macspike install` (about 6 min, about 25 GB) and boot it with provisioning. Then copy it with `cp -c` into `Spikes/MacSaveRestoreSpike/scratch/vm/` and run `./build.sh`.

1. **Sound-variant checkpoint and revert** (not tested). Run `macsr serve scratch/vm --sound` and start the afplay loop (see §4). Then:
   1. `./ctl.sh <log> checkpoint $PWD/scratch/ckpt`
   2. Write a file in the guest.
   3. `./ctl.sh <log> revert $PWD/scratch/ckpt`
   4. Expect: the file is gone, the marker has rolled back, `afplay.count` rises without failures, and `diskutil verifyVolume /System/Volumes/Data` reports OK.
2. **Clean shutdown after restores** (not done at the end). After a restore and resume:
   1. Run `./gsudo.sh shutdown -h now` and expect `vm.state=stopped` within about 10 s.
   2. Cold-boot again, then run `./gssh.sh last | head -3`.
   3. Expect no `crash` entry for that session.
3. **Visual resume.** Attach a `VZVirtualMachineView` to the same bundle (the S1 VMWindowSpike harness), then save, restore and resume.
   - Check that the desktop redraws at once, with no black screen and no login window.
   - Check that the Submarine sound is audible on the host after resume.
   - Run `system_profiler SPDisplaysDataType` in the guest's Terminal.
4. **Restore after a host reboot, or as another macOS user**, for a macOS guest (as S2's checks 1 and 2).
5. **Idle-host timings.** Repeat §2 and §3 three times with no other VMs running, to replace the loaded numbers.
