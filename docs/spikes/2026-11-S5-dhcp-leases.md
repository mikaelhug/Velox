# Spike S5: guest IP discovery from `/var/db/dhcpd_leases`

Date: 2026-11-28. Host: macOS 27.2.1 (26B131), `/usr/libexec/bootpd` dated Nov 6. Code:
`Spikes/DHCPLeasesSpike/`. It has three targets: the `DHCPLeases` parser library, the
`lease-selftest` runner, and the `lease-spike` harness, which runs the watchers and boots an
Alpine VM over VZNAT.

Guest: Alpine 3.24.4 `virt` aarch64. The kernel was taken from the ISO. `boot/vmlinuz-virt` is an
EFI zboot PE (`MZ..zimg`, gzip payload at offset 51832, size 10353483), so it was decompressed into
a raw arm64 `Image`, which `file` reports as "Linux kernel ARM64 boot executable Image". Boot used
`VZLinuxBootLoader` with `initramfs-virt` and cmdline `ip=dhcp`, 2 vCPU, 512 MiB, the ISO attached
read-only as virtio-blk and `VZNATNetworkDeviceAttachment`. Every MAC was random,
locally-administered and chosen with leading-zero octets.

Toolchain note: this Mac has no Xcode.app (`mdfind kMDItemCFBundleIdentifier == com.apple.dt.Xcode`
returns nothing), so `Scripts/toolchain.sh` refuses to run. It reports "can't compile SwiftUI's
@State … SwiftUIMacros plugin ships only with Xcode". The spike has no SwiftUI, so it was built
with the CLT's Swift 6.4.2 against SDK 27.2.

## Verdicts

| # | Question | Verdict |
|---|---|---|
| 1 | Is the file format understood and parseable? | **go** |
| 2 | MAC formatting: are leading zeros stripped, and what is the `1,` prefix? | **go**. Zeros are stripped and `1,` is the htype. Compare bytes, not strings. |
| 3 | Lease ordering and duplicates | **go**. The file is ordered most-recently-updated first. One MAC normally has one entry, but duplicates are possible (see gotchas), so newest expiry wins. |
| 4 | Is the file updated in place or by write-temp-and-rename? | **go**. It is replaced atomically: every update gets a new inode, so readers never see a torn file. |
| 5 | Which DispatchSource fires, and with which mask? | **go**. The file fd fires only `0x1 delete`, and the source must be re-armed. `/var/db` fires `0x2 write`, 1–2 times per update. |
| 6 | How long after VM start does the lease appear? | **go**. 0.584–0.692 s, median 0.607 s, n=9. |
| 7 | Can an unprivileged user read the file? | **go**. It is `-rw-r--r-- root wheel`, and both `open(O_EVTONLY)` and `read` work as uid 501. |
| 8 | Does `/etc/bootptab` matter? | **partial**. It exists but is empty (0 bytes, root:wheel 0644). It was created at 09:32:34 during the spike runs, apparently by the system's InternetSharing/vmnet path, not by hand. An empty file has no static bindings, so it changes nothing for leases. Per `bootpd(8)`, entries in it would take precedence. A non-empty file on VZNAT is untested because writing it needs root (manual check). |
| 9 | Is the parser a tested pure function? | **go**. 31/31 checks pass. |

## Evidence

### 1. Format and permissions (Q1, Q7)

```
$ ls -li /var/db/dhcpd_leases /etc/bootptab; ls -ld /var/db; id -u   # first run, 08:53
ls: /etc/bootptab: No such file or directory
2254441 -rw-r--r--  1 root  wheel  111 Nov 28 08:53 /var/db/dhcpd_leases
drwxr-xr-x  121 root  wheel  3872 Nov 28 08:53 /var/db
501
$ cat -et /var/db/dhcpd_leases   # MAC/IP redacted
{$
^Iip_address=<IP>$
^Ihw_address=1,<MAC>$
^Iidentifier=1,<MAC>$
^Ilease=0x6b0a9670$
}$
# re-checked later (round 2): the file now exists, see section 8
$ ls -li /etc/bootptab
2297612 -rw-r--r--  1 root  wheel  0 Nov 28 09:41 /etc/bootptab
```

Redacted sample after the spike runs, with two blocks shown:

```
{
	ip_address=<SUBNET>.2
	hw_address=1,<OTHER-MAC>
	identifier=1,<OTHER-MAC>
	lease=0x6b0a9fa0
}
{
	ip_address=<SUBNET>.3
	hw_address=1,<SPIKE-MAC-bootpd>
	identifier=1,<SPIKE-MAC-bootpd>
	lease=0x6b0a9f89
}
```

Format details:
- Each block sits between `{` and `}` lines, with one `\tkey=value` per line.
- The keys seen are `ip_address`, `hw_address`, `identifier` and `lease`.
- `name=` appears only when the client sends option 12. Neither Alpine's initramfs udhcpc nor
  vinit sent it.
- `lease=` is the **absolute expiry** in hex epoch seconds, not a duration. Measured: `lease` minus
  file mtime = 3600 s. Every fresh grant showed `expiresIn=3599s`, which matches the
  `lease_min`/`lease_max` default of 3600 in `bootpd(8)`.
- The file was readable by uid 501 throughout, and `O_EVTONLY` opens of both the file and `/var/db`
  succeeded (`FILE armed` lines below).

### 2. MAC formatting (Q2)

Spike MAC `02:03:00:13:08:d8`:

```
$ grep -c "2:3:0:13:8:d8" /var/db/dhcpd_leases     -> 2   (hw_address + identifier)
$ grep -c "02:03:00:13:08:d8" /var/db/dhcpd_leases -> 0
```

- **Leading zeros are stripped in every octet**, including the first (`02`→`2`, `00`→`0`,
  `08`→`8`).
- `1,` is the DHCP htype: 1 = Ethernet.
- `identifier=` is option 61 verbatim. Both udhcpc and vinit send `1,<mac>`. Other clients can
  send `ff,<IAID+DUID>`; see `bootpd(8)` and the gotchas.
- Velox's own `~/.velox/mac-address` has no zero octets (`222222` digit lengths), so a literal
  string match happens to work for it today. A user VM with a `0x` octet would break that.

### 3. Ordering and duplicates (Q3)

- Rebooting the same MAC reused the same IP. That entry moved to index 0 with expiry bumped to
  3599 s and `dupEntries=1`. In run R1 it moved from index 4 to index 0.
- A new MAC got the next IP (`.6`, `.7`, `.8`) and was prepended at index 0.
- Velox's own lease renewal (vinit DHCP) also rewrote the file and moved its entry to the top:
  inode 2289784 → 2290694 at 09:32.
- Concurrent VMs from other spike units appended `.4` and `.5` while one run was going.

```
run R1: armed ... TARGET ip=<SUBNET>.3 index=4 dupEntries=1 expiresIn=3464s (pre-existing/stale entry, baseline)
        616.7ms FILE 0x1[delete] ino=2305680 ... TARGET ip=<SUBNET>.3 index=0 dupEntries=1 expiresIn=3599s <== FIRST SEEN
```

- Entries for stopped VMs stay in the file. After the runs there were 8 blocks, and only Velox
  and the other units' VMs were still alive.
- `bootpd(8)`: "The server tries to give the same address back to a client by remembering the
  binding even after it has expired" and removes an expired entry only when the pool runs out.
  On DHCP Release it sets the expiry to now.

### 4 and 5. Update mechanism and DispatchSource events (Q4, Q5)

First boot (`run1`, MAC `02:03:00:13:08:d8`):

```
    25.2ms FILE  armed ino=2254441 size=111 blocks=1
     0.0ms VM start() called
   128.6ms VM start completion: running
   638.9ms DIR   0x2[write] ino=2254441 size=111 blocks=1                      <- temp file created; old content
   639.5ms DIR   0x2[write] ino=2289784 size=214 blocks=2 TARGET ip=<IP> index=0 <- rename landed
   639.8ms FILE  0x1[delete] ino=2289784 ...                                    <- old inode unlinked
   639.8ms FILE  re-arming on new inode
   640.1ms FILE  armed ino=2289784 size=214 blocks=2
```

Every one of the 9 boots and 3 observed background rewrites shows the same pattern:
- **A new inode on every update.** The sequence was 2254441 → 2289784 → 2290694 → 2296844 →
  2304043 → 2305081 → 2305411 → … → 2306505.
- The **file** source fires exactly once per update, with mask `0x1 [delete]`. It never fires
  `write`, `extend` or `rename`. The fd still points to the unlinked old inode, so the source is
  dead until it is re-armed.
- The **directory** source fires `0x2 [write]` once or twice per update: the temp file is created,
  then renamed over the real file. The first event can show the *old* content, as at 638.9 ms
  above. It usually precedes the file `delete` by about 0.3–0.5 ms.
- The temp file name could not be caught. `contentsOfDirectory` in the DIR handler only ever
  listed `["dhcpd_leases"]`, because the rename lands within about 1 ms.
- Idle noise on `/var/db`: **0 DIR events and 0 FILE events in 120 s** of `lease-spike watch 120`.
  Other units' VMs were running at the time, but no lease changed in that window. The directory
  vnode fires only on entry changes, not on writes inside other files.

### 6. Time to lease (Q6)

`leaseSeenAt` is measured from `VZVirtualMachine.start()`. "Seen" means the target's lease is
present **with an expiry later than the one recorded before start**, because a stale entry from an
earlier boot is already in the file.

| run | MAC kind | seen at |
|---|---|---|
| 1 | new | 0.640 s |
| 2 | reboot of 1 | 0.692 s |
| 3 | new | 0.598 s |
| 4 | reboot of 3 | 0.591 s |
| 5 | reboot of 3 | 0.620 s |
| R1 | reboot of 1 | 0.617 s |
| R2 | reboot of 1 | 0.594 s |
| 6 | new | 0.607 s |
| 7 | new | 0.584 s |

Across n=9: min 0.584 s, **median 0.607 s**, max 0.692 s. `start()` itself completes in
92–129 ms. Runs 3–5 got the same MAC because of a zsh `$RANDOM`-in-subshell slip, so they count as
reboots.

Run 2's harness predates the stale-baseline fix. It flagged "FIRST SEEN" at arm time on the stale
entry, and the real rewrite came at 692 ms. That is exactly the gotcha below.

The guest console stayed empty, most likely because Alpine `virt` ships `virtio_console` as a
module. So the gap between the guest-side DHCPACK and the file write was not measured. The file is
evidently written by the time the ACK is sent or very soon after.

### 8. `/etc/bootptab` (Q8)

The first `ls` (08:53, section 1) found no `/etc/bootptab`. It exists now:

```
$ stat -f '%SB | %Sm | %z bytes | %Su:%Sg %Sp | inode %i' /etc/bootptab
Nov 28 09:32:34 2026 | Nov 28 09:41:31 2026 | 0 bytes | root:wheel -rw-r--r-- | inode 2297612
$ for f in /usr/libexec/InternetSharing /usr/libexec/bootpd; do echo "$f: $(strings $f | grep -c bootptab)"; done
/usr/libexec/InternetSharing: 2
/usr/libexec/bootpd: 6
$ strings /usr/libexec/InternetSharing | grep -i bootptab
/etc/bootptab
dhcp_bootptab_refresh
$ ps -o pid,lstart,command -p 91349
91349 Sat Nov 28 09:30:59 2026     /usr/libexec/bootpd
$ /usr/bin/log show --start '2026-11-28 09:32:25' --end '2026-11-28 09:32:45' \
    --predicate 'process == "bootpd" OR eventMessage CONTAINS[c] "bootptab"' --style compact
Timestamp               Ty Process[PID:TID]          # no entries
```

- The file was created (birth time 09:32:34) during the spike runs. That matches the 09:32 lease
  rewrite in section 4 (inode 2289784 → 2290694). It was modified again at 09:41:31, during a later
  boot. This spike did not write it: it is root-owned and every run here was uid 501 without `sudo`.
- Who creates it: most likely the system's InternetSharing path (the vmnet shared/NAT mode is
  built on it). `InternetSharing` carries `/etc/bootptab` and a `dhcp_bootptab_refresh` symbol.
  `bootpd` only reads it (strings show its parser messages, such as "Loaded %d entries from
  bootptab"). This is inferred from strings and timing. The unified log has nothing for either
  timestamp, so it is not proven.
- An empty file has no static bindings. Leases still come from the lease DB and pool, and
  `dhcpd_leases` stays the source of truth.
- Velox must never write, truncate or delete this file. The system manages it and may rewrite it
  on each vmnet bring-up.
- `bootpd(8)`: "Static IP address to ethernet address bindings are stored in the /etc/bootptab file
  … take precedence". The allocation order is static binding, then the lease DB, then the pool.
- The man page also says "the server uses the DHCP client identifier (option 61) if it is present
  as the unique client identifier".
- Whether vmnet's bootpd (launched on demand: pid 91349, started 09:30:59) honours a non-empty
  `/etc/bootptab` for the VZNAT subnet is untested, because writing it needs root.
- A statically bound client might not appear in `dhcpd_leases` at all. That is the risk.

### 9. Parser tests (Q9)

```
$ .build/debug/lease-selftest
31/31 checks passed
```

The tests cover:
- padded, stripped and dashed MAC parsing, plus rejection of 5 or 7 octets, 3-digit octets, empty
  octets and non-hex
- the `name` field, `ff,` identifiers, newest expiry winning, order independence, and ties going
  to the first entry
- empty, garbage, an unterminated block (writer mid-write), CRLF, htype ≠ 1, a missing IP, a
  missing `lease`, a short MAC, and a value containing `=`
- the live file: every block parsed

The tests caught one real bug: `UInt64(hex,radix:16).map(Double.init)` resolves to
`Double(bitPattern:)`, which gave an expiry of 8.87e-315. The fix is `.map { Double($0) }`.

## Design recommendation

**Parser** (`Spikes/DHCPLeasesSpike/Sources/DHCPLeases/DHCPLeases.swift`, Foundation-free, pure):
- `parse(text) -> [DHCPLease]`
- `parseMAC` normalises to `[UInt8]`
- `lease(for: mac, in:)` matches htype 1 only, picks the newest expiry, and breaks ties by file
  order
- It returns expired entries too, with `expiry` exposed, and the caller decides what to do.

Lift it as-is into `VeloxCore` `DHCPLeases.swift`.

**Watcher.** Use one `/var/db` directory source as the trigger. Add an optional file-fd source,
re-armed on `delete`.

1. Arm a `DispatchSource.makeFileSystemObjectSource` on `open("/var/db", O_EVTONLY)` with mask
   `.write`.
   - It survives every rewrite with no re-arm.
   - It sees the file being created on a Mac where vmnet has never run (no file yet).
   - It was measured quiet: 0 events in 120 s.
2. On each event, `stat` the file. If (ino, size, mtime) is unchanged, ignore the event; this
   filters the temp-create event and other `/var/db` entry churn. Otherwise re-read and re-parse
   the whole file, which is about 1 KB, and look up every running VM's MAC.
   - Because the update is a rename, a read always sees a complete file.
   - Still tolerate a parse that lacks the MAC and wait for the next event.
3. Before start, record each VM's prior lease expiry (or nil). Show an IP only once the expiry
   moves past that baseline. If it does not appear within a few seconds, fall back to the stale
   entry's IP with a "last known" hint. bootpd reuses the IP for the same client id, so the stale
   IP is right in practice. But a shown-before-boot IP must not claim to be live.
4. A file-fd source adds nothing: it fires about 0.4 ms after the directory event and needs a
   re-arm every time. Do not use it alone.
5. Arm the watcher only while at least one Velox VM without an IP is running, or for the full
   lifetime if the IP column should follow renewals. Cancel it when no VM runs. This is §8
   event-driven, with no timer.

## Gotchas

- **The file vnode dies on every update.** A file-only watcher that never re-arms sees exactly one
  `delete` and then nothing, ever.
- **Stale entries persist across VM stops**, for hours, and are kept even after expiry. Presence
  does not mean the VM is up. Use expiry-after-baseline, or VM state.
- **Leading zeros are stripped** (`02:0a:…` is written as `2:a:…`). String comparison against
  `VZMACAddress.string` fails for any MAC with a zero-leading octet. Compare 6-byte arrays.
- **Duplicates per MAC are possible.** bootpd keys on the option-61 client identifier when one is
  present. A guest that switches client-id, for example a reinstall to systemd-networkd's
  DUID-based `ff,…` id, gets a second entry with the same `hw_address`. Hence newest expiry wins.
  This was not reproduced here: all clients sent `1,<mac>`.
- **`lease=` is an absolute hex expiry, not a duration.** Leases are 1 h, so the file is rewritten
  at least every ~30 min per running guest (T1 renew).
- **`.map(Double.init)` on `UInt64` picks `init(bitPattern:)`.** The test suite caught this.
- **bootpd is on-demand.** No VM traffic means no bootpd process and no events, which is fine.
- **`/etc/bootptab` appears on its own.** It was absent at 08:53 and exists now as an empty
  root-owned file created at 09:32:34, apparently by InternetSharing/vmnet. Don't treat its
  presence as a user configuration, and never modify or delete it. Empty means no static bindings.
- **Non-empty `/etc/bootptab` static bindings take precedence**, and such a client may never appear
  in the lease file. This is unverified on VZNAT.
- **Build environment:** `Scripts/toolchain.sh` fails on this Mac (no Xcode, and its zsh glob
  errors when sourced from zsh). Spikes were built with the CLT.

## Plan changes

1. In the `DHCPLeases.swift` bullet, replace "DispatchSource watcher re-armed on delete/rename"
   with: "DispatchSource on the `/var/db` directory (`.write`), filtered by (ino,size,mtime) of
   `dhcpd_leases`. The file is replaced by rename on every update (new inode), so a file-fd source
   only ever fires `delete` once. MAC match is byte-wise (bootpd strips leading zeros). An IP
   counts as live only when its lease expiry advances past the pre-start value. Stale entries
   persist for stopped VMs and are shown as 'last known' at most."
2. Also in that bullet, change "newest wins" to "newest **expiry** wins (`lease=` is absolute hex
   epoch), ties to file order, htype 1 only".
3. Add to the Verification parser line: "zero-stripped vs padded MAC, `ff,` identifiers, duplicate
   entries per MAC, unterminated block, htype ≠ 1, missing `lease`".
4. Phase 3, IP column: "IP typically appears ~0.6 s after `start()` (measured, Alpine
   initramfs); no timeout shorter than ~10 s before showing 'no lease'".
5. Optionally add to the CLAUDE.md §14 draft: "guest IPs come only from `/var/db/dhcpd_leases`
   (readable unprivileged); never from ARP scanning or a guest agent."

## Manual checks

1. **`/etc/bootptab` on VZNAT (needs root).**
   - The file already exists (empty, created by the system). Back it up first:
     `sudo cp -p /etc/bootptab /etc/bootptab.velox-bak`.
   - Write `/etc/bootptab` (`sudo`) with two lines, a `%%` separator line followed by
     `vmA 1 02:0a:00:5b:0c:01 192.168.64.250`. See `bootptab(5)`, and use the real VZNAT subnet
     from `/var/db/dhcpd_leases`.
   - Run `Spikes/DHCPLeasesSpike/.build/debug/lease-spike boot 02:0a:00:5b:0c:01 <Image> <initramfs> <iso> /tmp/c.log 3`.
     Regenerate `Image` as described at the top of this report.
   - Check whether the guest gets .250, and whether an entry appears in `dhcpd_leases`.
   - Afterwards restore the original and remove the backup:
     `sudo cp -p /etc/bootptab.velox-bak /etc/bootptab && sudo rm /etc/bootptab.velox-bak`.
     Do not `rm /etc/bootptab` itself: the system created it.
2. **Duplicate-per-MAC from a client-id change.**
   - Boot a Debian or Fedora guest using systemd-networkd with `ClientIdentifier=duid`, then switch
     it to `mac`.
   - Confirm that two blocks with the same `hw_address` appear and that the parser picks the newer
     one.
3. **DHCP Release.** In a guest, run `udhcpc -R` or `dhclient -r`. Confirm that the entry's
   `lease=` becomes about now, and that the "live only after expiry advances" rule handles it.
4. **Guest-side timing.** Boot with a kernel that has `virtio_console` built in, for example
   Velox's own, and compare the guest's DHCPACK log time with the file-write time.
