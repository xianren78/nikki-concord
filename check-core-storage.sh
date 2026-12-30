#!/bin/sh
# Local storage transitions with a tiny executable and isolated flash/RAM directories.
set -eu
base=$(mktemp -d)
trap 'rm -rf "$base"' EXIT
export NIKKIC_CORE_DIR="$base/flash" NIKKIC_RUNTIME="$base/ram"
mkdir "$base/flash" "$base/ram" "$base/run" "$base/bin"
export PATH="$base/bin:$PATH"
cat > "$base/core" <<'SCRIPT'
#!/bin/sh
case "${1:-}" in
    --check-openwrt-controller) exit 0 ;;
    -t)
        if [ "${VALID:-}" = 1 ]; then echo '{"warnings":[]}'; exit 0; fi
        echo '{"error":"bad candidate"}'; exit 1 ;;
    *) echo "$0" ;;
esac
SCRIPT
printf '#!/bin/sh\necho false\n' > "$base/bin/yq"
printf '#!/bin/sh\nexit 0\n' > "$base/bin/jsonfilter"
printf '#!/bin/sh\nexit 0\n' > "$base/bin/flock"
cat > "$base/bin/df" <<'SCRIPT'
#!/bin/sh
echo 'Filesystem 1024-blocks Used Available Capacity Mounted'
if [ "$2" = "${FULL:-}" ]; then available=1; else available=100000; fi
echo "disk 100000 0 $available 0% $2"
SCRIPT
chmod +x "$base/bin/"*
payload=$base/flash/concord
gzip -c "$base/core" > "$payload"
wc -c < "$base/core" | awk '{print $1}' > "$base/flash/core-size"
sha256sum "$base/core" | awk '{print $1}' > "$base/flash/core-revision"
launch() {
    NIKKIC_CORE_STORAGE="$1" sh files/core.sh -d "$base/run"
}
reject_candidate() {
    cp -p "$payload" "$base/before"
    if NIKKIC_CORE_STORAGE="$1" sh files/core.sh -d "$base/run" --prepare >/dev/null; then exit 1; fi
    grep -q "bad candidate" "$base/run/config-check.json"
    VALID=1 NIKKIC_CORE_STORAGE="$1" sh files/core.sh -d "$base/run" --prepare >/dev/null
    grep -q '"warnings"' "$base/run/config-check.json"
    cmp "$base/before" "$payload"
    if [ -x "$base/before" ]; then [ -x "$payload" ]; else [ ! -x "$payload" ]; fi
    echo "PASS validation alone never switches storage to $1"
}
[ "$(launch '')" = "$base/ram/concord" ]
reject_candidate flash
cmp "$base/core" "$base/ram/concord"
[ ! -x "$payload" ]
echo 'PASS compressed payload runs from RAM'
if (FULL=$base/flash launch flash) 2>/dev/null; then exit 1; fi
[ "$(launch ram)" = "$base/ram/concord" ]
NIKKIC_CORE_STORAGE=flash sh files/core.sh -d "$base/run" --set-storage
[ "$(launch '')" = "$payload" ]
[ ! -e "$base/ram/concord" ]
cmp "$payload" "$base/core"
[ "$(launch '')" = "$payload" ]
reject_candidate ram
echo 'PASS flash conversion preserves the original on low space and clears the old cache on success'
if (FULL=$base/ram launch ram) 2>/dev/null; then exit 1; fi
if (FULL=$base/flash launch ram) 2>/dev/null; then exit 1; fi
[ ! -e "$base/ram/concord" ]
cmp "$payload" "$base/core"
NIKKIC_CORE_STORAGE=ram sh files/core.sh -d "$base/run" --set-storage
[ "$(launch '')" = "$base/ram/concord" ]
[ ! -x "$payload" ]
gzip -dc "$payload" | cmp - "$base/core"
echo 'PASS RAM conversion checks both filesystems and leaves only a compressed payload on flash'
printf wrong > "$base/ram/concord"
[ "$(launch ram)" = "$base/ram/concord" ]
cmp "$base/core" "$base/ram/concord"
printf 'wrong executable' | gzip -c > "$payload"
cp "$payload" "$base/bad.gz"
if NIKKIC_CORE_STORAGE=flash sh files/core.sh -d "$base/run" --set-storage 2>/dev/null; then exit 1; fi
cmp "$base/bad.gz" "$payload"
cmp "$base/core" "$base/ram/concord"
echo 'PASS mismatched payload cannot replace the existing core'
