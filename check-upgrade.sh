#!/bin/sh
# Exercise the real updater with local packages, simulated filesystems and no router access.
set -eu
test_dir=$(mktemp -d)
trap 'rm -rf "$test_dir"' EXIT
mkdir -p "$test_dir/overlay" "$test_dir/run" "$test_dir/tmp"
export NIKKIC_UPGRADE_TMP="$test_dir/tmp" NIKKIC_OVERLAY_DIR="$test_dir/overlay"
export NIKKIC_RUNTIME="$test_dir/run" NIKKIC_APK_WORLD="$test_dir/world"
export NIKKIC_APK_DB_LOCK="$test_dir/db-lock" NIKKIC_NEED_OVERLAY_KB=0
flock() { :; }
export NIKKIC_OPKG_BIN=mock_manager NIKKIC_APK_BIN=mock_manager
sed '/^cmd=/,$d' files/upgrade.sh > "$test_dir/worker"
. "$test_dir/worker"

# Minimal local ELF headers for pack.py's architecture check. Never executed.
python3 - "$test_dir" <<'PY'
from pathlib import Path
import gzip, sys
base = Path(sys.argv[1])
elf = b'\x7fELF\x02\x01' + bytes(12) + bytes([183, 0])
for mode in ('zip', 'direct'):
    root = base / mode / 'usr/libexec'
    (root / 'nikkic').mkdir(parents=True)
    (root / 'nikkic-log').write_bytes(elf)
    core = elf + bytes(32 * 1024 * 1024)
    if mode == 'zip':
        (root / 'nikkic/concord.gz').write_bytes(gzip.compress(core))
    else:
        (root / 'nikkic/concord').write_bytes(core)
PY

fetch_release_info() { echo '{}'; }
installed_version() { cat "$test_dir/version"; }
detect_pkg_mgr() { echo "$manager"; }
write_state() { echo "$1 $2 $3" > "$test_dir/state"; }
uci() { echo "${mock_storage:-}"; }
ubus() { echo '{}'; }
jsonfilter() {
    case "$*" in
        *instances.nikkic.running*) cat >/dev/null; echo "$mock_running" ;;
        *@.latest) echo new ;;
        *@.asset) echo "target.$ext" ;;
        *@.size) wc -c < "$package" ;;
        *@.has_update) echo true ;;
        *) echo local ;;
    esac
}
ucode() { [ "${#U_SHA}" = 64 ]; }
curl() {
    while [ "$1" != -o ]; do shift; done
    case "${2:-}" in
        */SHA256SUMS) echo "$(sha256sum "$package" | awk '{print $1}')  target.$ext" > "$2" ;;
        *) cp "$package" "$2" ;;
    esac
}
df() {
    echo 'Filesystem 1024-blocks Used Available Capacity Mounted'
    case "${2:-}" in
        "$OVERLAY_DIR")
            if [ "$scenario" = drop ] && [ -f "$test_dir/simulated" ]; then flash=1; fi
            echo "flash 99999 0 $flash 0% /overlay" ;;
        *) echo "tmpfs 99999 0 $ram 0% /tmp" ;;
    esac
}
mock_manager() {
    case "${2:-}" in
        --noaction|--simulate) touch "$test_dir/simulated"; [ "$scenario" != reject ]; return ;;
    esac
    [ "$1" != update ] || return 0
    case "$scenario" in
        stale) return 0 ;;
        fail) return 1 ;;
    esac
    echo new > "$test_dir/version"
}

check() {
    scenario=$1 flash=$2 ram=$3 mock_running=$4
    echo old > "$test_dir/version"
    rm -f "$test_dir/simulated" "$test_dir/state"
    (run_worker) && result=ok || result=blocked
    if [ "$result" != "$5" ]; then cat "$test_dir/state"; exit 1; fi
    if [ "$result" = ok ]; then
        grep -q '^done completed' "$test_dir/state"
    else
        case "$scenario" in
            fail|stale) phase=installing ;;
            *) phase=preflight ;;
        esac
        grep -q "^error $phase" "$test_dir/state"
        grep -qx old "$test_dir/version"
        [ ! -f "$APK_RECOVERY" ]
    fi
    echo "PASS $manager $scenario"
}

for ext in apk ipk; do
    manager=apk
    [ "$ext" != ipk ] || manager=opkg
    package="$test_dir/luci-app-nikki-concord-1.0.0-r1.$ext"
    python3 pack.py "$test_dir/zip" "$package"
    set -- $(package_space "$package")
    need=$(( $1 + 2048 ))
    temp=$(( $2 + 10240 ))
    NEED_OVERLAY_KB=50000
    check override "$need" "$temp" true blocked
    NEED_OVERLAY_KB=0
    check fail "$need" "$temp" true blocked
    check stale "$need" "$temp" true blocked
    mock_storage=flash
    check flash-conversion "$need" "$temp" true blocked
    check flash-exact "$((need + temp - 10240))" 30000 true ok
    mock_storage=''
    check exact "$need" "$temp" true ok
    check short "$((need - 1))" "$temp" true blocked
    check restart "$need" "$((temp - 1))" true blocked
    check stopped "$need" 30000 false ok
    check drop "$need" "$temp" true blocked
    check reject "$need" "$temp" true blocked
    check unreadable unknown "$temp" true blocked
    cp "$test_dir/direct/usr/libexec/nikkic/concord" "$NIKKIC_RUNTIME/concord"
    chmod 700 "$NIKKIC_RUNTIME/concord"
    check cached "$need" 30000 true ok
    printf bad > "$NIKKIC_RUNTIME/concord"
    check corrupt-cache "$need" 30000 true blocked
    python3 pack.py "$test_dir/direct" "$package"
    check direct-short 32768 30000 true blocked
    check direct 40000 30000 true ok
    printf bad > "$package"
    check malformed 60000 60000 true blocked
done
