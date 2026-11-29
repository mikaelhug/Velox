#!/usr/bin/env bash
# check-min-os-order.sh — the gate that ENFORCES the minimum-macOS release-ordering rule
# (CLAUDE.md §3/§9, versions.env).
#
# Rule: a release may raise the minimum macOS — `LSMinimumSystemVersion` in
# Scripts/build-app.sh or the `.macOS(...)` platform in Package.swift — only when the
# PREVIOUS published release (the base tag) already carries the updater's OS refusal
# (`Updater.meetsMinimumSystem`). An older client's updater has no OS check: it would install
# an app that can't launch on its Mac and strand it there.
#
# Usage:
#   Scripts/check-min-os-order.sh [--target <rev>] [--base <tag>]
#   Scripts/check-min-os-order.sh --self-test
#
#   --target <rev>  the commit being released (default: the working tree — which IS the
#                   checked-out commit in CI).
#   --base <tag>    the last published release to compare against (default: the newest `v*`
#                   tag on the target's ancestry, EXCLUDING tags on the target commit itself,
#                   so release.yml running on tag vX compares against the release before vX;
#                   a dirty working tree counts as a new commit on HEAD, so HEAD's tag is kept).
#
# Fail-closed: a shallow clone, no base tag, or a value it can't parse is an error, never a
# pass. CI checkouts that run this need `fetch-depth: 0` (full history + tags).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_SCRIPT="Scripts/build-app.sh"
PACKAGE="Package.swift"
UPDATER="Sources/VeloxCore/Support/Updater.swift"
MARKER="meetsMinimumSystem"

die() { echo "check-min-os-order: ERROR: $*" >&2; exit 1; }

# LSMinimumSystemVersion from build-app.sh's Info.plist heredoc, e.g. 27.0.
parse_plist_min() {
    sed -n 's|.*<key>LSMinimumSystemVersion</key>[[:space:]]*<string>\([0-9][0-9.]*\)</string>.*|\1|p' | head -n1
}

# Package.swift's macOS platform, normalized to dotted form:
#   .macOS(.v15) -> 15   .macOS(.v10_15) -> 10.15   .macOS("27.0") -> 27.0
parse_package_min() {
    local raw
    raw="$(sed -n 's|.*\.macOS([[:space:]]*\([^)]*\)).*|\1|p' | head -n1 | tr -d '[:space:]')"
    case "$raw" in
        \"*\") raw="${raw#\"}"; raw="${raw%\"}" ;;
        .v*)   raw="${raw#.v}"; raw="$(printf '%s' "$raw" | tr '_' '.')" ;;
        *)     raw="" ;;
    esac
    printf '%s' "$raw" | grep -Eq '^[0-9]+(\.[0-9]+)*$' && printf '%s\n' "$raw" || true
}

# Exit 0 iff dotted version $1 > $2 (missing components count as 0: 27 == 27.0).
version_gt() {
    local a="$1" b="$2" i x y
    local IFS=.
    # shellcheck disable=SC2206
    local A=($a) B=($b)
    local n=${#A[@]}; [ ${#B[@]} -gt "$n" ] && n=${#B[@]}
    for ((i = 0; i < n; i++)); do
        x=$((10#${A[i]:-0})); y=$((10#${B[i]:-0}))
        [ "$x" -gt "$y" ] && return 0
        [ "$x" -lt "$y" ] && return 1
    done
    return 1
}

self_test() {
    local fails=0
    t() { if [ "$2" = "$3" ]; then :; else echo "FAIL $1: got '$2' want '$3'"; fails=$((fails + 1)); fi; }
    t plist   "$(echo '    <key>LSMinimumSystemVersion</key><string>27.0</string>' | parse_plist_min)" "27.0"
    t plist0  "$(echo 'no key here' | parse_plist_min)" ""
    t pkg-v   "$(echo '        .macOS(.v15)' | parse_package_min)" "15"
    t pkg-v27 "$(echo '        .macOS(.v27)' | parse_package_min)" "27"
    t pkg-v_  "$(echo '        .macOS(.v10_15)' | parse_package_min)" "10.15"
    t pkg-str "$(echo '        .macOS("27.0")' | parse_package_min)" "27.0"
    t pkg-bad "$(echo '        .macOS(someVar)' | parse_package_min)" ""
    gt() { if version_gt "$1" "$2"; then echo y; else echo n; fi; }
    t gt1 "$(gt 27.0 15.0)" y
    t gt2 "$(gt 15 15.0)" n
    t gt3 "$(gt 15.0 27)" n
    t gt4 "$(gt 15.1 15)" y
    t gt5 "$(gt 10.15 10.9)" y
    [ "$fails" -eq 0 ] && { echo "check-min-os-order: self-test OK"; return 0; }
    return 1
}

TARGET="" BASE=""
while [ $# -gt 0 ]; do
    case "$1" in
        --target) TARGET="${2:?--target needs a rev}"; shift 2 ;;
        --base)   BASE="${2:?--base needs a tag}"; shift 2 ;;
        --self-test) self_test; exit $? ;;
        -h|--help) sed -n '2,23p' "${BASH_SOURCE[0]}"; exit 0 ;;
        *) die "unknown argument: $1" ;;
    esac
done

cd "$ROOT"
git rev-parse --git-dir >/dev/null 2>&1 || die "not a git repository"
[ "$(git rev-parse --is-shallow-repository)" = "false" ] \
    || die "shallow clone — the base tag's files can't be read. Check out with fetch-depth: 0."

TARGET_COMMIT="$(git rev-parse --verify -q "${TARGET:-HEAD}^{commit}")" \
    || die "cannot resolve target '${TARGET:-HEAD}'"

if [ -z "$BASE" ]; then
    # Tags ON the target are the release being cut, not its predecessor — skip them. But an
    # uncommitted working tree is a change on top of HEAD, so HEAD's own tag IS the base then.
    excludes=()
    if [ -n "$TARGET" ] || git diff --quiet HEAD --; then
        while IFS= read -r t; do [ -n "$t" ] && excludes+=(--exclude "$t"); done \
            < <(git tag --points-at "$TARGET_COMMIT" --list 'v*')
    fi
    BASE="$(git describe --tags --abbrev=0 --match 'v*' ${excludes[@]+"${excludes[@]}"} "$TARGET_COMMIT" 2>/dev/null)" \
        || die "no earlier v* tag on the ancestry of ${TARGET_COMMIT:0:12} (tags not fetched? use fetch-depth: 0, or pass --base)"
fi
git rev-parse --verify -q "$BASE^{commit}" >/dev/null || die "base '$BASE' does not resolve"

# Target files: the working tree by default, else the given commit.
read_target() { if [ -z "$TARGET" ]; then cat "$1"; else git show "$TARGET_COMMIT:$1"; fi; }
read_base()   { git show "$BASE:$1"; }

new_plist="$(read_target "$APP_SCRIPT" | parse_plist_min)"
new_pkg="$(read_target "$PACKAGE" | parse_package_min)"
old_plist="$(read_base "$APP_SCRIPT" | parse_plist_min)"
old_pkg="$(read_base "$PACKAGE" | parse_package_min)"
for v in new_plist new_pkg old_plist old_pkg; do
    [ -n "${!v}" ] || die "could not parse the minimum macOS ($v) — update this gate's parsers"
done

target_label="${TARGET:-working tree}"
echo "check-min-os-order: base $BASE  LSMinimumSystemVersion $old_plist, Package.swift $old_pkg"
echo "check-min-os-order: target ($target_label)  LSMinimumSystemVersion $new_plist, Package.swift $new_pkg"

raised=""
version_gt "$new_plist" "$old_plist" && raised="LSMinimumSystemVersion $old_plist -> $new_plist ($APP_SCRIPT)"
if version_gt "$new_pkg" "$old_pkg"; then
    raised="${raised:+$raised; }Package.swift .macOS $old_pkg -> $new_pkg"
fi
[ -n "$raised" ] || { echo "check-min-os-order: OK — minimum macOS not raised."; exit 0; }

if git show "$BASE:$UPDATER" 2>/dev/null | grep -q "$MARKER"; then
    echo "check-min-os-order: OK — minimum macOS raised ($raised); $BASE already ships Updater.$MARKER."
    exit 0
fi

cat >&2 <<EOF
check-min-os-order: FAIL — this release raises the minimum macOS:
  $raised
but the previous release $BASE has no Updater.$MARKER in $UPDATER.
Clients on $BASE would install an app their Mac cannot launch (their updater has no OS check).
Required sequence (CLAUDE.md §3): release the updater's minimum-OS refusal FIRST, with the
old minimum unchanged; only after that release is published, release the minimum-OS raise.
EOF
exit 1
