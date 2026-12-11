#!/usr/bin/env bash
# Build a BARE, FAST arm64 Linux kernel for Velox straight from kernel.org source
# (no LinuxKit), under full config control — the OrbStack-style "macvirt" path.
#
# Apple's Virtualization.framework boots a raw, uncompressed arch/arm64/boot/Image
# via VZLinuxBootLoader (it cannot run an EFI-zboot self-decompression stub). So we
# compile our own minimal kernel: everything the VM actually uses built-in (=y),
# nothing else. The result lands at Assets/velox-vmlinux and ~/.velox/kernel; the
# Swift host loads it with `console=hvc0` and boots the erofs root directly off
# /dev/vda — no initramfs.
#
# The kernel source tree is NEVER written to the Mac filesystem: APFS is
# case-insensitive (netfilter headers collide by case) and bind-mounting millions
# of tiny kernel files is catastrophically slow. Extraction AND compilation happen
# inside a Docker named volume (ext4/overlay); only the final Image is copied back.
#
# Requires: Docker (with linux/arm64 support — native on Apple Silicon). No Swift,
# no linuxkit, no Go. Version + checksum are pinned in versions.env.
#
# Usage:
#   ./Scripts/build-kernel.sh          # build (incremental; reuses the volume)
#   CLEAN=1 ./Scripts/build-kernel.sh  # wipe the source/object volume first
#   VERIFY_GPG=1 ./Scripts/build-kernel.sh   # also PGP-verify the tarball
set -euo pipefail
cd "$(dirname "$0")/.."
set -a; . ./versions.env; set +a

# --- Modular knobs ---------------------------------------------------------
KERNEL_VERSION="${KERNEL_ORG_VERSION:?set KERNEL_ORG_VERSION in versions.env}"
KERNEL_SHA256="${KERNEL_ORG_SHA256:?set KERNEL_ORG_SHA256 in versions.env}"
OUTPUT="${OUTPUT:-Assets/velox-vmlinux}"
INSTALL_DEST="${INSTALL_DEST:-$HOME/.velox/kernel}"
JOBS="${JOBS:-$(sysctl -n hw.ncpu 2>/dev/null || nproc)}"
VOLUME="${VOLUME:-velox-kernel-build}"
BUILDER_TAG="${BUILDER_TAG:-velox-kernel-builder}"
KERNEL_BUILDER_IMAGE="${KERNEL_BUILDER_IMAGE:?set KERNEL_BUILDER_IMAGE in versions.env}"
FRAGMENT="guest/kernel/velox.fragment"
DOCKERFILE="guest/kernel/Dockerfile.builder"
PLATFORM="linux/arm64"
# kernel.org major dir is v<MAJOR>.x (e.g. 6.12.92 -> v6.x).
KERNEL_MAJOR="${KERNEL_VERSION%%.*}"
TARBALL="linux-${KERNEL_VERSION}.tar.xz"
TARBALL_URL="https://cdn.kernel.org/pub/linux/kernel/v${KERNEL_MAJOR}.x/${TARBALL}"
# moby's container-host config validator, pinned to a commit AND hashed (see versions.env).
# Both come from versions.env and neither is env-overridable: overriding the ref alone could
# only ever fail the hash check below, and overriding both would defeat the pin's whole point.
CHECKCONFIG_REF="${MOBY_CHECKCONFIG_REF:?set MOBY_CHECKCONFIG_REF in versions.env}"
CHECKCONFIG_SHA256="${MOBY_CHECKCONFIG_SHA256:?set MOBY_CHECKCONFIG_SHA256 in versions.env}"
CHECKCONFIG_URL="https://raw.githubusercontent.com/moby/moby/${CHECKCONFIG_REF}/contrib/check-config.sh"
VERIFY_GPG="${VERIFY_GPG:-0}"

# Critical symbols whose silent loss (unmet dep after olddefconfig) would mean a
# kernel that won't boot under VZ, won't host stock dockerd, or would silently drop
# declared container-workload parity (the group comments carry each group's "why").
# Asserted post-merge; a failed assert is always build-blocking.
REQUIRED_SYMBOLS=(
    PCI PCI_HOST_GENERIC VIRTIO VIRTIO_PCI
    VIRTIO_BLK VIRTIO_NET VIRTIO_CONSOLE VIRTIO_BALLOON HW_RANDOM_VIRTIO
    VSOCKETS VIRTIO_VSOCKETS
    FUSE_FS VIRTIO_FS BINFMT_MISC
    FILE_LOCKING FHANDLE INOTIFY_USER
    EROFS_FS EROFS_FS_ZIP EXT4_FS EXT4_FS_SECURITY EXT4_FS_POSIX_ACL OVERLAY_FS TMPFS TMPFS_XATTR TMPFS_POSIX_ACL DEVTMPFS DEVTMPFS_MOUNT BINFMT_ELF SWAP
    NET INET BRIDGE VETH BRIDGE_NETFILTER
    NETFILTER NF_CONNTRACK NF_NAT NF_TABLES NFT_NAT NFT_MASQ NFT_COMPAT
    NFT_FIB_IPV4 NFT_FIB_IPV6 NFT_FIB_INET NFT_REDIR
    NAMESPACES NET_NS PID_NS IPC_NS UTS_NS USER_NS
    CGROUPS MEMCG BLK_CGROUP CGROUP_PIDS CGROUP_DEVICE CFS_BANDWIDTH
    SECCOMP SECCOMP_FILTER BPF_SYSCALL
    RANDOMIZE_BASE STACKPROTECTOR_STRONG FORTIFY_SOURCE SLAB_FREELIST_HARDENED SLAB_FREELIST_RANDOM
    CC_OPTIMIZE_FOR_PERFORMANCE TRANSPARENT_HUGEPAGE
    KVM
    # Kubernetes-in-Docker / CNI (kube-proxy all modes, Cilium) — see the fragment section.
    NFT_NUMGEN NETFILTER_XT_MATCH_COMMENT NETFILTER_XT_MATCH_STATISTIC NETFILTER_XT_TARGET_CT
    IP_SET IP_VS IP_MULTIPLE_TABLES FIB_RULES VXLAN NET_SCH_INGRESS NET_CLS_BPF
    INET_UDP_DIAG XFRM_USER DEBUG_INFO_BTF CGROUP_NET_CLASSID
    IP_NF_MATCH_RPFILTER IP6_NF_MATCH_RPFILTER IP_VS_IPV6
    # Container workload extras — logging, tc fault injection, virtual NICs, SCTP, storage.
    NFT_LOG NETFILTER_XT_TARGET_LOG IP_NF_TARGET_REJECT IP6_NF_TARGET_REJECT NET_SCH_NETEM NET_SCH_TBF
    TUN MACVLAN IPVLAN IP_SCTP CGROUP_HUGETLB BLK_DEV_THROTTLING BLK_DEV_DM DM_THIN_PROVISIONING
    NFS_FS NFS_V4 CONFIGFS_FS BLK_DEV_LOOP
    # Container storage filesystems — XFS (incl. reflink block sharing) + btrfs.
    # Docker Desktop parity; see the fragment section for the deliberate offs.
    XFS_FS XFS_QUOTA XFS_POSIX_ACL
    BTRFS_FS BTRFS_FS_POSIX_ACL
)
# Deliberate-off symbols: default-y-class pins ("# not set" in the fragment) asserted
# OFF after the merge below so no upstream default, rename or dep change can silently
# resurrect one. Resurrection = turned back on — fail. Vanished = the pin dropped out
# of .config entirely (upstream removal OR rename; from .config alone they are
# indistinguishable, and a renamed default-y successor would otherwise come back
# unnoticed) — also fail: the weekly auto-release has no human to read a note.
# XFS_ONLINE_SCRUB (default y), XFS_RT (default-chained to BLK_DEV_ZONED),
# RAID6_PQ_BENCHMARK (default y), EROFS_FS_ZIP_LZMA (default y; the XZ decoder
# chain), WLAN (menuconfig default y), MQ_IOSCHED_DEADLINE (default y).
REQUIRED_OFF_SYMBOLS="XFS_ONLINE_SCRUB XFS_RT RAID6_PQ_BENCHMARK EROFS_FS_ZIP_LZMA WLAN MQ_IOSCHED_DEADLINE"

if ! command -v docker >/dev/null 2>&1; then
    echo "error: docker not found — required to build the kernel in an arm64 container" >&2
    exit 1
fi
[ -f "$FRAGMENT" ]   || { echo "error: missing $FRAGMENT" >&2; exit 1; }
[ -f "$DOCKERFILE" ] || { echo "error: missing $DOCKERFILE" >&2; exit 1; }

# === Phase 1/2: build container + named volume (idempotent) ================
if [ "${CLEAN:-0}" = "1" ]; then
    echo "==> CLEAN=1: removing build volume $VOLUME"
    docker volume rm "$VOLUME" >/dev/null 2>&1 || true
fi
docker volume inspect "$VOLUME" >/dev/null 2>&1 || {
    echo "==> creating build volume $VOLUME"
    docker volume create "$VOLUME" >/dev/null
}

echo "==> building builder image $BUILDER_TAG ($PLATFORM)"
docker build --platform "$PLATFORM" --build-arg KERNEL_BUILDER_IMAGE="$KERNEL_BUILDER_IMAGE" \
    -t "$BUILDER_TAG" -f "$DOCKERFILE" guest/kernel

# Output dir on the Mac receives ONLY the final Image (one file — APFS-safe).
mkdir -p "$(dirname "$OUTPUT")"
OUT_ABS="$(cd "$(dirname "$OUTPUT")" && pwd)"
OUT_NAME="$(basename "$OUTPUT")"

# === Phases 1,3,4: everything that touches the kernel tree runs in-container,
# writing only to the named volume (/build). The fragment is bind-mounted
# read-only (a single small file on APFS is fine); the Image is written to /out.
IN_CONTAINER='
set -euo pipefail
cd /build

SRC="linux-${KERNEL_VERSION}"
# --- Phase 1: fetch + verify + extract (idempotent) ---
if [ ! -d "$SRC" ]; then
    echo "==> [container] fetching ${TARBALL_URL}"
    curl -fSL -o "${TARBALL}" "${TARBALL_URL}"
    echo "==> [container] verifying SHA-256"
    echo "${KERNEL_SHA256}  ${TARBALL}" | sha256sum -c -
    if [ "${VERIFY_GPG}" = "1" ]; then
        echo "==> [container] PGP-verifying tarball signature"
        curl -fSL -o "${TARBALL%.xz}.sign" "${TARBALL_URL%.xz}.sign"
        export GNUPGHOME="$(mktemp -d)"
        # Greg Kroah-Hartman (stable) + Linus Torvalds release keys.
        gpg --batch --keyserver hkps://keyserver.ubuntu.com --recv-keys \
            647F28654894E3BD457199BE38DBBDC86092693E \
            ABAF11C65A2970B130ABE3C479BE3E4300411886
        xz -dc "${TARBALL}" > "${TARBALL%.xz}"
        gpg --batch --verify "${TARBALL%.xz}.sign" "${TARBALL%.xz}"
        rm -f "${TARBALL%.xz}"
    fi
    echo "==> [container] extracting (onto the ext4 volume, never APFS)"
    tar -xJf "${TARBALL}"
    rm -f "${TARBALL}"
fi
cd "$SRC"

# --- Phase 2b: Velox source patches (guest/kernel/patches/*.sh, name order) ---
# Each script checks its own anchors and exits non-zero if upstream moved the code, which
# fails this build — a kernel bump can never ship with a patch silently missing. A patch
# saves the pristine copy of each file as `<file>.velox-orig` the first time it edits it.
#
# The tree lives on a persistent volume, so this phase owns two things no single script can:
#  - EVERY saved original is restored before any patch runs. Restoring per script left a
#    deleted (or renamed) patch with its edits compiled in forever.
#  - A file whose patched result is byte-identical to last build keeps the previous copy
#    and mtime (`<file>.velox-prev`), so an unchanged patch costs no recompile. An original
#    no patch edits any more is dropped once its file is back to pristine.
origs=$(find . -name "*.velox-orig" -not -path "./.git/*")
for o in $origs; do
    f="${o%.velox-orig}"
    cp -p "$f" "$f.velox-prev"
    cp "$o" "$f"
done
for p in /tmp/patches/*.sh; do
    [ -f "$p" ] || continue
    echo "==> [container] applying $(basename "$p")"
    sh "$p"
done
for o in $(find . -name "*.velox-orig" -not -path "./.git/*"); do
    f="${o%.velox-orig}"
    if [ -f "$f.velox-prev" ] && cmp -s "$f" "$f.velox-prev"; then
        mv "$f.velox-prev" "$f"
    else
        rm -f "$f.velox-prev"
    fi
    if cmp -s "$f" "$o"; then
        echo "==> [container] $f: no patch edits it any more — pristine"
        rm -f "$o"
    fi
done

# --- Phase 3: tinyconfig + curated fragment + olddefconfig ---
echo "==> [container] make tinyconfig"
make ARCH=arm64 tinyconfig >/dev/null
echo "==> [container] merge fragment + olddefconfig"
./scripts/kconfig/merge_config.sh -m .config /tmp/velox.fragment >/dev/null
make ARCH=arm64 olddefconfig >/dev/null

# --- Phase 3: assert every required symbol actually resolved to =y ---
echo "==> [container] asserting required CONFIG symbols"
missing=""
for sym in ${REQUIRED_SYMBOLS}; do
    grep -q "^CONFIG_${sym}=y" .config || missing="${missing} ${sym}"
done
if [ -n "$missing" ]; then
    echo "error: required CONFIG symbols dropped after olddefconfig:" >&2
    for s in $missing; do echo "  CONFIG_$s" >&2; done
    echo "(check the fragment + its Kconfig deps; nothing was built)" >&2
    exit 1
fi
echo "    all required symbols present."

# INT-valued pin the =y gate above cannot see: MIN_COUNT=8 is the measured
# container-workload fix (see the fragment loop section); an upstream default
# change here would otherwise ship broken in-container mount -o loop through
# a green gate.
if ! grep -q "^CONFIG_BLK_DEV_LOOP_MIN_COUNT=8$" .config; then
    echo "error: CONFIG_BLK_DEV_LOOP_MIN_COUNT is not 8 in .config (upstream default change?)" >&2
    exit 1
fi

# Deliberate offs (default-y or chained): a rename or dep change can make
# olddefconfig drop the "# CONFIG_x is not set" pin, and the upstream default
# silently re-enables a feature the fragment records as excluded — the positive
# asserts above can never see it. Both terminal states fail the build: the symbol
# resolved on (=y/=m: the exclusion came back), or vanished from .config
# (upstream removal OR rename — indistinguishable here, and a renamed default-y
# successor would otherwise resurrect). A vanished pin needs a human: one fragment
# edit before the next green run.
echo "==> [container] asserting deliberate-off CONFIG symbols"
resurrected=""
vanished=""
for sym in ${REQUIRED_OFF_SYMBOLS}; do
    if grep -q "^CONFIG_${sym}=" .config; then
        resurrected="${resurrected} ${sym}"
    elif ! grep -q "^# CONFIG_${sym} is not set" .config; then
        vanished="${vanished} ${sym}"
    fi
done
if [ -n "$resurrected" ]; then
    echo "error: deliberate-off CONFIG symbols turned back ON after olddefconfig:" >&2
    for s in $resurrected; do echo "  CONFIG_$s" >&2; done
    echo "(the fragment pins them off; check upstream Kconfig renames/defaults — nothing was built)" >&2
    exit 1
fi
if [ -n "$vanished" ]; then
    echo "error: deliberate-off CONFIG symbols vanished from .config after olddefconfig:" >&2
    for s in $vanished; do echo "  CONFIG_$s" >&2; done
    echo "(upstream removal OR rename — indistinguishable from .config alone. If removed:" >&2
    echo "drop the pin here and in the fragment — but first check the release notes for a" >&2
    echo "default-y successor under a new name before the next build. Nothing was built.)" >&2
    exit 1
fi
echo "    all deliberate-off symbols still off."

# --- Phase 3: moby check-config.sh; hard-fail on Generally Necessary misses ---
echo "==> [container] running moby check-config.sh"
# The build volume is the cache: keep the last fetched copy of the pinned script
# (in /build) so local rebuilds do not depend on github CDN reachability, which is
# flaky on locked-down corporate networks. A MOBY_CHECKCONFIG_* bump in versions.env
# changes the pin, the cached copy stops matching, and the fetch happens fresh —
# and every fetched copy is re-verified below before use, either way.
if [ -f /build/cache/check-config.sh ] \
   && [ "$(sha256sum /build/cache/check-config.sh | cut -c1-64)" = "$CHECKCONFIG_SHA256" ]; then
    cp /build/cache/check-config.sh /tmp/check-config.sh
    echo "    using cached copy (sha256 matches the versions.env pin)"
else
    curl -fSL -o /tmp/check-config.sh "${CHECKCONFIG_URL}"
    mkdir -p /build/cache
    cp /tmp/check-config.sh /build/cache/check-config.sh.tmp
    mv /build/cache/check-config.sh.tmp /build/cache/check-config.sh
fi
# Verify BEFORE executing, both paths. This runs as root in a container that
# bind-mounts Assets/ read-write and holds the kernel source, so unverified script
# bytes here are root RCE into the artifact users install — and CI would then sign
# the result as authentic. Verifying the /tmp copy (not the cache source) makes the
# executed file the verified file on every path — including a torn or raced cp
# from the shared volume — and the tmp+mv cache write above makes a half-written
# cache unobservable to another build.
echo "${CHECKCONFIG_SHA256}  /tmp/check-config.sh" | sha256sum -c -
chmod +x /tmp/check-config.sh
report="$(CONFIG=.config bash /tmp/check-config.sh .config 2>&1 || true)"
echo "$report"
# Symbols moby check-config still lists as "generally necessary" but that Velox
# deliberately omits: the legacy iptables/ip6tables xtables TABLES (we run the
# nftables firewall backend; containers use iptables-nft). Their absence must NOT
# fail the build. IPVS is carried (kube-proxy ipvs mode), so a loss of it does.
expected_missing="CONFIG_(IP_NF_(IPTABLES|FILTER|MANGLE|RAW|NAT|TARGET_MASQUERADE)|IP6_NF_(IPTABLES|FILTER|MANGLE|RAW|NAT|TARGET_MASQUERADE))"
# Strip ANSI, isolate the "Generally Necessary" block, and flag only missing
# CONFIG_ symbols (the real kernel-config gaps). Never host-tooling lines such as
# "apparmor: enabled, but apparmor_parser missing": those reflect the build-host
# AppArmor state plus a userland tool we do not ship (the guest is seccomp-only),
# not our kernel. Then drop the intentionally-omitted symbols above.
# (No apostrophes in this block: it lives inside a single-quoted heredoc.)
necessary_missing="$(printf "%s\n" "$report" \
    | sed -E "s/\x1b\[[0-9;]*m//g" \
    | awk "/Generally Necessary/{f=1;next} /Optional Features/{f=0} f" \
    | grep -iE "CONFIG_[A-Z0-9_]+.*missing" \
    | grep -vE "$expected_missing" || true)"
if [ -n "$necessary_missing" ]; then
    echo "error: check-config.sh reports Generally-Necessary items missing:" >&2
    echo "$necessary_missing" >&2
    exit 1
fi

# CONFIG_ONLY: validate the fragment/symbols/check-config without the long compile.
if [ "${CONFIG_ONLY}" = "1" ]; then
    echo "==> [container] CONFIG_ONLY=1 — config validated, skipping make Image"
    exit 0
fi

# --- Phase 4: build the uncompressed Image ---
echo "==> [container] make -j${JOBS} Image"
make -j"${JOBS}" ARCH=arm64 Image
cp arch/arm64/boot/Image "/out/${OUT_NAME}"
echo "==> [container] wrote /out/${OUT_NAME} ($(du -h arch/arm64/boot/Image | cut -f1))"
'

echo "==> compiling kernel ${KERNEL_VERSION} in $VOLUME (jobs=$JOBS) — first run is slow"
docker run --rm --platform "$PLATFORM" \
    -e KERNEL_VERSION="$KERNEL_VERSION" \
    -e TARBALL="$TARBALL" \
    -e TARBALL_URL="$TARBALL_URL" \
    -e KERNEL_SHA256="$KERNEL_SHA256" \
    -e CHECKCONFIG_URL="$CHECKCONFIG_URL" \
    -e CHECKCONFIG_SHA256="$CHECKCONFIG_SHA256" \
    -e VERIFY_GPG="$VERIFY_GPG" \
    -e JOBS="$JOBS" \
    -e OUT_NAME="$OUT_NAME" \
    -e CONFIG_ONLY="${CONFIG_ONLY:-0}" \
    -e REQUIRED_SYMBOLS="${REQUIRED_SYMBOLS[*]}" \
    -e REQUIRED_OFF_SYMBOLS="$REQUIRED_OFF_SYMBOLS" \
    -v "$VOLUME":/build \
    -v "$PWD/$FRAGMENT":/tmp/velox.fragment:ro \
    -v "$PWD/guest/kernel/patches":/tmp/patches:ro \
    -v "$OUT_ABS":/out \
    "$BUILDER_TAG" bash -c "$IN_CONTAINER"

if [ "${CONFIG_ONLY:-0}" = "1" ]; then
    echo "==> CONFIG_ONLY=1: config validated; no Image produced. Re-run without CONFIG_ONLY to build."
    exit 0
fi

# === Phase 4: install + Phase 5: verify the artifact on the host ===========
mkdir -p "$(dirname "$INSTALL_DEST")"
# Temp + rename (as make-guest.sh / GuestInstall do): never rewrite a file in place under a
# running engine.
cp "$OUTPUT" "$INSTALL_DEST.tmp" && mv -f "$INSTALL_DEST.tmp" "$INSTALL_DEST"
echo "==> installed kernel → $INSTALL_DEST"

echo "==> verifying artifact"
# arm64 raw boot Image carries the ASCII magic "ARM\x64" at offset 0x38; an
# EFI-zboot wrapper would instead show "zimg" at 0x04. We want the raw Image.
magic="$(dd if="$OUTPUT" bs=1 skip=56 count=4 2>/dev/null | tr -d '\0')"
if [ "$magic" != "ARM" ] && [ "${magic:0:3}" != "ARM" ]; then
    echo "error: $OUTPUT does not look like a raw arm64 Image (magic='$magic')" >&2
    exit 1
fi
size_bytes=$(wc -c < "$OUTPUT" | tr -d ' ')
size_mb=$(( size_bytes / 1024 / 1024 ))
if [ "$size_mb" -lt 4 ] || [ "$size_mb" -gt 64 ]; then
    echo "error: $OUTPUT size ${size_mb}MB is outside the sane 4–64MB band" >&2
    exit 1
fi
echo "==> done: $OUTPUT (${size_mb}MB), installed to $INSTALL_DEST"
echo "    smoke-boot: ./Scripts/make-guest.sh && velox start  (expect console=hvc0 output)"
