#!/bin/sh
set -eu
umask 077

REPO="${NIKKIC_UPDATE_REPO:-xianren78/nikki-concord}"
API_BASE="${NIKKIC_UPDATE_API_BASE:-https://api.github.com}"
DOWNLOAD_PREFIX="${NIKKIC_UPDATE_DOWNLOAD_PREFIX:-https://github.com/${REPO}/releases/download/}"
ARCH_FILE="${NIKKIC_ARCH_FILE:-}"
STATE_FILE="${NIKKIC_UPGRADE_STATE:-/tmp/nikkic-upgrade-state.json}"
LOCK_DIR="${NIKKIC_UPGRADE_LOCK:-/tmp/nikkic-upgrade.lock}"
LOCK_FILE="${LOCK_DIR}.flock"
TMP_PARENT="${NIKKIC_UPGRADE_TMP:-/tmp}"
OVERLAY_DIR="${NIKKIC_OVERLAY_DIR:-/overlay}"
NEED_OVERLAY_KB="${NIKKIC_NEED_OVERLAY_KB:-0}"
APK_WORLD="${NIKKIC_APK_WORLD:-/etc/apk/world}"
APK_DB_LOCK="${NIKKIC_APK_DB_LOCK:-/lib/apk/db/lock}"
APK_RECOVERY="${APK_WORLD}.nikkic-recovery"
APK_FAILED_RECOVERY="${APK_RECOVERY}.failed"
APK_COMPLETED_RECOVERY="${APK_RECOVERY}.completed"

detect_pkg_mgr() {
    if [ -n "${NIKKIC_PKG_MGR:-}" ]; then
        printf '%s' "$NIKKIC_PKG_MGR"
        return 0
    fi
    if command -v apk >/dev/null 2>&1; then
        printf '%s' "apk"
    elif command -v opkg >/dev/null 2>&1; then
        printf '%s' "opkg"
    else
        printf '%s' ""
    fi
}

read_arch() {
    if [ -n "$ARCH_FILE" ] && [ -r "$ARCH_FILE" ]; then
        tr -d ' \t\r\n' < "$ARCH_FILE"
        return 0
    fi
    pkg_mgr=$(detect_pkg_mgr)
    if [ "$pkg_mgr" = "apk" ] && [ -r /etc/apk/arch ]; then
        tr -d ' \t\r\n' < /etc/apk/arch
        return 0
    fi
    if [ "$pkg_mgr" = "opkg" ]; then
        opkg_bin="${NIKKIC_OPKG_BIN:-opkg}"
        "$opkg_bin" print-architecture 2>/dev/null |
            awk '$1=="arch" && $2!="all" && $2!="noarch" {if ($3+0 >= max) {max=$3+0; a=$2}} END {print a}'
    fi
}

installed_version() {
    if [ -n "${NIKKIC_INSTALLED_VERSION:-}" ]; then
        printf '%s' "$NIKKIC_INSTALLED_VERSION"
        return 0
    fi
    pkg_mgr=$(detect_pkg_mgr)
    if [ "$pkg_mgr" = "apk" ]; then
        apk_bin="${NIKKIC_APK_BIN:-apk}"
        "$apk_bin" list -I luci-app-nikki-concord 2>/dev/null |
            awk '{print $1; exit}' |
            sed 's/^luci-app-nikki-concord-//'
    elif [ "$pkg_mgr" = "opkg" ]; then
        opkg_bin="${NIKKIC_OPKG_BIN:-opkg}"
        "$opkg_bin" list-installed luci-app-nikki-concord 2>/dev/null |
            awk -F ' - ' '{print $2; exit}' |
            tr -d '\r\n'
    fi
}

valid_tag() {
    tag="${1:-}"
    [ -z "$tag" ] && return 0
    case "$tag" in
        *[!0-9A-Za-z._-]*) return 1 ;;
    esac
    U_TAG="$tag" ucode -e 'exit(match(getenv("U_TAG"), /^v[0-9]+\.[0-9]+\.[0-9]+(-r[0-9]+)?$/) ? 0 : 1);'
}

write_state() {
    state="$1"
    phase="${2:-}"
    message="${3:-}"
    current="${4:-}"
    latest="${5:-}"
    tag="${6:-}"
    asset="${7:-}"
    worker_pid="${8:-0}"
    tmp_state="${STATE_FILE}.tmp.$$"
    S_STATE="$state" S_PHASE="$phase" S_MSG="$message" \
        S_CUR="$current" S_LAT="$latest" S_TAG="$tag" \
        S_ASSET="$asset" S_PID="$worker_pid" S_OUT="$tmp_state" \
        ucode -e '
            import { writefile } from "fs";
            const data = {
                state: getenv("S_STATE") || "idle",
                phase: getenv("S_PHASE") || "",
                message: getenv("S_MSG") || "",
                current: getenv("S_CUR") || "",
                latest: getenv("S_LAT") || "",
                tag: getenv("S_TAG") || "",
                asset: getenv("S_ASSET") || "",
                pid: int(getenv("S_PID") || "0"),
                updated_at: time(),
            };
            writefile(getenv("S_OUT"), sprintf("%J\n", data));
        '
    mv -f "$tmp_state" "$STATE_FILE"
}

fetch_release_info() {
    target_tag="${1:-}"
    pkg_mgr=$(detect_pkg_mgr)
    arch=$(read_arch)
    current=$(installed_version)
    case "$pkg_mgr" in
        apk) pkg_ext="apk" ;;
        opkg) pkg_ext="ipk" ;;
        *)
            U_CUR="$current" \
                ucode -e 'printf("%J\n", { ok: false, error: "Unsupported package manager (requires apk or opkg)", arch: "", current: getenv("U_CUR") || "" });'
            return 1
            ;;
    esac
    case "$arch" in
        aarch64_cortex-a53|aarch64_cortex-a72|aarch64_generic|x86_64) ;;
        *)
            U_ARCH="$arch" U_CUR="$current" \
                ucode -e 'printf("%J\n", { ok: false, error: "Unsupported architecture: " + (getenv("U_ARCH") || "unknown"), arch: getenv("U_ARCH") || "", current: getenv("U_CUR") || "" });'
            return 1
            ;;
    esac

    api_json=$(mktemp "${TMP_PARENT}/nikkic-rel.XXXXXX")
    if ! curl -fsSL --connect-timeout 10 --max-time 25 \
        -H "Accept: application/vnd.github+json" \
        -H "User-Agent: nikki-concord-updater" \
        "${API_BASE}/repos/${REPO}/releases?per_page=10" -o "$api_json" 2>/dev/null; then
        rm -f "$api_json"
        U_ARCH="$arch" U_CUR="$current" \
            ucode -e 'printf("%J\n", { ok: false, error: "Failed to reach GitHub Releases API", arch: getenv("U_ARCH"), current: getenv("U_CUR") });'
        return 1
    fi

    rc=0
    U_FILE="$api_json" U_ARCH="$arch" U_CUR="$current" U_TAG="$target_tag" U_PREFIX="$DOWNLOAD_PREFIX" U_EXT="$pkg_ext" U_MGR="$pkg_mgr" ucode -e '
        import { readfile } from "fs";

        function parse_ver(v) {
            const m = match(v || "", /^v?([0-9]+)\.([0-9]+)\.([0-9]+)(-r([0-9]+))?$/);
            if (!m) return null;
            return [int(m[1]), int(m[2]), int(m[3]), int(m[5] || "0")];
        }

        function cmp_ver(a, b) {
            const pa = parse_ver(a);
            const pb = parse_ver(b);
            if (!pa || !pb) return (a == b) ? 0 : -1;
            for (let i = 0; i < 4; i++) {
                if (pa[i] != pb[i]) return pa[i] < pb[i] ? -1 : 1;
            }
            return 0;
        }

        function expected_assets(ver, arch, ext) {
            if (arch == "aarch64_cortex-a53") {
                if (ext == "ipk")
                    return [
                        sprintf("luci-app-nikki-concord-%s_aarch64_cortex-a53.ipk", ver),
                        sprintf("luci-app-nikki-concord-%s.ipk", ver),
                    ];
                return [
                    sprintf("luci-app-nikki-concord-%s.apk", ver),
                    sprintf("luci-app-nikki-concord-%s_aarch64_cortex-a53.apk", ver),
                ];
            }
            return [sprintf("luci-app-nikki-concord-%s_%s.%s", ver, arch, ext)];
        }

        const raw = readfile(getenv("U_FILE"));
        const arch = getenv("U_ARCH");
        const cur = getenv("U_CUR");
        const want_tag = getenv("U_TAG") || "";
        const prefix = getenv("U_PREFIX");
        const ext = getenv("U_EXT");
        const pkg_mgr = getenv("U_MGR");
        let releases;
        try {
            releases = json(raw);
        } catch (e) {
            printf("%J\n", { ok: false, error: "Invalid GitHub Releases response", arch, current: cur });
            exit(1);
        }
        if (type(releases) != "array") {
            printf("%J\n", { ok: false, error: "Unexpected GitHub Releases payload", arch, current: cur });
            exit(1);
        }

        let picked = null;
        for (let rel in releases) {
            if (rel.draft) continue;
            const tag = rel.tag_name || "";
            if (want_tag != "" && tag != want_tag) continue;
            const ver = replace(tag, /^v/, "");
            if (!parse_ver(ver)) continue;
            const want_names = expected_assets(ver, arch, ext);
            let pkg_asset = null;
            let sum_all = null;
            let sum_single = null;
            for (let a in (rel.assets || [])) {
                if (!pkg_asset && index(want_names, a.name) >= 0)
                    pkg_asset = a;
                else if (match(a.name, /^SHA256SUMS-r[0-9]+-all$/))
                    sum_all = a;
                else if (match(a.name, /^SHA256SUMS-r[0-9]+$/))
                    sum_single = a;
            }
            const sum_asset = sum_all || (ext == "apk" && arch == "aarch64_cortex-a53" ? sum_single : null);
            if (!pkg_asset || !sum_asset) continue;
            const pkg_url = pkg_asset.browser_download_url || "";
            const sum_url = sum_asset.browser_download_url || "";
            if (index(pkg_url, prefix) != 0 || index(sum_url, prefix) != 0) continue;
            if (picked && cmp_ver(ver, picked.latest) <= 0) continue;
            picked = {
                ok: true,
                pkg_mgr,
                arch,
                current: cur,
                latest: ver,
                tag,
                prerelease: !!rel.prerelease,
                has_update: cmp_ver(cur, ver) < 0,
                asset: pkg_asset.name,
                size: int(pkg_asset.size || 0),
                download_url: pkg_url,
                checksum_asset: sum_asset.name,
                checksum_url: sum_url,
                html_url: rel.html_url || "",
            };
            if (want_tag != "") break;
        }
        if (!picked) {
            printf("%J\n", { ok: false, error: "No matching " + ext + " release asset found for " + arch, arch, current: cur });
            exit(1);
        }
        printf("%J\n", picked);
    ' || rc=$?
    rm -f "$api_json"
    return "$rc"
}

# Read only control entries from the verified package produced by pack.py.
package_control() {
    case "$1" in
        *.ipk) gzip -dc "$1" | tar -xOf - ./control.tar.gz | gzip -dc | tar -xOf - ./control ./postinst ;;
        *.apk) gzip -dc "$1" | tar -xOf - .PKGINFO .post-upgrade ;;
        *) return 1 ;;
    esac
}

package_space() {
    package_control "$1" 2>/dev/null | awk '
        $1 == "Installed-Size:" { bytes = $2; count++ }
        $1 == "size" && $2 == "=" { bytes = $3; count++ }
        $1 == "#" && $2 == "nikkic-space-v1" {
            blocks = $3; runtime = $4; hash = $5; raw = $6; seen++
        }
        END {
            if (count != 1 || bytes !~ /^[1-9][0-9]*$/ || bytes > 2147483647) exit 1
            kb = int((bytes + 1023) / 1024)
            # Older releases lack the per-file rounding estimate.
            if (!seen) { print kb + 1024, "legacy", "-"; exit }
            if (seen != 1 || blocks !~ /^[1-9][0-9]*$/ || blocks + 0 < kb ||
                blocks > 4194304 || runtime !~ /^(0|[1-9][0-9]*)$/ || runtime > 2097152 ||
                length(hash) != 64 || hash !~ /^[a-f0-9]+$/) exit 1
            if (raw != "" && (raw !~ /^[1-9][0-9]*$/ || raw > 2097152 || (runtime && raw != runtime))) exit 1
            print blocks, runtime, hash, raw
        }'
}

# Older packages contain either the plain executable or concord.gz.
legacy_payload() {
    case "$1" in
        *.ipk) gzip -dc "$1" | tar -xOf - ./data.tar.gz | gzip -dc ;;
        *.apk) gzip -dc "$1" ;;
    esac
}

legacy_runtime_kb() {
    local kb prefix=''
    case "$1" in *.ipk) prefix=./ ;; esac
    kb=$(legacy_payload "$1" | tar -xOf - "${prefix}usr/libexec/nikkic/concord.gz" |
        gzip -dc | wc -c | awk '{print int(($1 + 1023) / 1024)}')
    if [ "$kb" = 0 ]; then
        legacy_payload "$1" | tar -tf - | grep -Fxq "${prefix}usr/libexec/nikkic/concord" || return 1
    fi
    printf '%s' "$kb"
}

preflight_error() {
    write_state "error" "preflight" "$1" "$cur" "$latest" "$tag" "$asset" "0"
    exit 1
}

plan_space() {
    local plan running runtime storage package="$1"
    plan=$(package_space "$1") || preflight_error "Cannot read package installation size"
    set -- $plan
    # opkg checks the full installed size. apk stages the new files before
    # replacing the old ones. Keep 2 MiB for package records and filesystem overhead.
    overlay_kb=$(( $1 + 2048 ))
    runtime_kb=$2
    # A local conversion needs both the new package payload and the replacement
    # until verification and rename. Earlier packages cannot switch in place.
    if [ -n "${4:-}" ]; then
        storage=$(uci -q get nikkic.procd.core_storage 2>/dev/null || :)
        if [ "$storage" = flash ] && [ "$runtime_kb" != 0 ]; then
            overlay_kb=$((overlay_kb + $4))
            runtime_kb=0
        elif [ "$storage" = ram ] && [ "$runtime_kb" = 0 ]; then
            overlay_kb=$((overlay_kb + $4 + 1024))
            runtime_kb=$4
        fi
    fi
    case "$NEED_OVERLAY_KB" in
        ''|*[!0-9]*) preflight_error "Invalid overlay space minimum" ;;
    esac
    if [ "$NEED_OVERLAY_KB" -gt "$overlay_kb" ]; then overlay_kb=$NEED_OVERLAY_KB; fi
    [ "$runtime_kb" != 0 ] || return 0
    running=$(ubus -t 3 call service list '{"name":"nikkic"}' 2>/dev/null) || running=''
    if [ -n "$running" ] && [ "$(printf '%s' "$running" | jsonfilter -e '@.nikkic.instances.nikkic.running')" != true ]; then
        runtime_kb=0
        return 0
    fi
    runtime=${NIKKIC_RUNTIME:-/var/run/nikkic}/concord
    if [ "$runtime_kb" = legacy ]; then
        runtime_kb=$(legacy_runtime_kb "$package" 2>/dev/null) || preflight_error "Cannot determine runtime core size"
    elif [ -x "$runtime" ] && printf '%s  %s\n' "$3" "$runtime" | sha256sum -c - >/dev/null 2>&1; then
        runtime_kb=0
    fi
}

# Account for a shared filesystem once, including the case where /var/run
# points into /tmp. The staged download is already reflected in df at install.
check_space() {
    local dir runtime error
    dir=$OVERLAY_DIR
    [ -d "$dir" ] || dir=/
    runtime=${NIKKIC_RUNTIME:-/var/run/nikkic}
    [ -d "$runtime" ] || runtime=${runtime%/*}
    [ "$1" != 0 ] || dir=$TMP_PARENT
    [ "$3" != 0 ] || runtime=$TMP_PARENT
    error=$(
        for path in "$dir" "$TMP_PARENT" "$runtime"; do
            df -Pk "$path" 2>/dev/null | awk 'NR == 2 {print $1, $4}'
        done | awk -v flash="$1" -v tmp="$2" -v core="$3" \
            -v overlay="$dir" -v staging="$TMP_PARENT" -v runtime="$runtime" '
            BEGIN {
                size[1] = flash; size[2] = tmp; size[3] = core
                path[1] = overlay; path[2] = staging; path[3] = runtime
            }
            NF != 2 || $2 !~ /^[0-9]+$/ { bad = 1 }
            {
                need[$1] += size[NR]
                if (size[NR] && !label[$1]) label[$1] = path[NR]
                if (!($1 in free) || $2 + 0 < free[$1]) free[$1] = $2 + 0
            }
            END {
                if (NR != 3 || bad) { print "Cannot determine free space for upgrade"; exit 1 }
                for (dev in need) if (free[dev] < need[dev]) {
                    printf "Insufficient free space in %s (need %d KiB, available %d KiB)", label[dev], need[dev], free[dev]
                    exit 1
                }
            }'
    ) || preflight_error "$error"
}

apk_world_constraints() {
    awk '/^luci-app-nikki(c|-concord)([<>=~@]|$)/' "$APK_WORLD"
}

restore_apk_world_constraints() (
    previous="$1"
    exec 8>>"$APK_DB_LOCK" || return 1
    flock -x 8 || return 1
    saved="$(sed -n '3,$p' "$previous")" || return 1
    if [ ! -f "$APK_WORLD" ]; then
        [ -z "$saved" ]
        return
    fi
    current="$(apk_world_constraints)" || return 1
    [ "$current" != "$saved" ] || return 0
    temp=$(mktemp "${APK_WORLD}.nikkic.XXXXXX") || return 1
    trap 'rm -f "$temp"' EXIT
    cp -p "$APK_WORLD" "$temp" || return 1
    awk '!/^luci-app-nikki(c|-concord)([<>=~@]|$)/' "$APK_WORLD" > "$temp" || return 1
    sed -n '3,$p' "$previous" >> "$temp" || return 1
    mv -f "$temp" "$APK_WORLD"
)

save_apk_recovery() (
    temp=$(mktemp "${APK_RECOVERY}.XXXXXX") || return 1
    trap 'rm -f "$temp"' EXIT
    { printf '%s\n%s\n' "$1" "$2" && cat "$3"; } > "$temp" || return 1
    mv -f "$temp" "$APK_RECOVERY"
)

# The caller holds the upgrade lock, so an interrupted apk can no longer be writing world.
recover_apk_upgrade() (
    record="$APK_RECOVERY"
    failure="APK installation interrupted"
    if [ -f "$APK_FAILED_RECOVERY" ]; then
        record="$APK_FAILED_RECOVERY"
        failure="APK installation failed"
    elif [ -f "$APK_COMPLETED_RECOVERY" ]; then
        record="$APK_COMPLETED_RECOVERY"
        failure="APK installed version does not match the upgrade target"
    fi
    [ -f "$record" ] || return 0
    IFS= read -r target < "$record" || return 1
    [ -n "$target" ] || return 1
    actual=$(installed_version) || return 1
    if [ "$record" = "$APK_COMPLETED_RECOVERY" ] && [ "$actual" = "$target" ]; then
        write_state "done" "completed" "Upgrade completed" "$actual" "$target" || return 1
    else
        restore_apk_world_constraints "$record" || return 1
        write_state "error" "installing" "$failure; previous version constraints restored" "$actual" "$target" || return 1
    fi
    rm -f "$record"
)

apk_recovery_error() {
    ucode -e 'printf("%J\n", { state: "error", phase: "installing", message: "Could not recover the interrupted APK installation" });'
}

# Only run this with the upgrade lock held. The worker's version recovery is stored separately.
recover_upgrade() {
    recover_apk_upgrade || { apk_recovery_error; return 1; }
    local dir
    for dir in "$TMP_PARENT"/nikkic-upgrade.??????; do
        [ -d "$dir" ] && [ ! -L "$dir" ] && [ -O "$dir" ] || continue
        case "${dir##*.}" in *[!A-Za-z0-9]*) continue ;; esac
        if ! rm -rf -- "$dir"; then
            ucode -e 'printf("%J\n", { state: "error", phase: "cleanup", message: "Could not remove the interrupted upgrade staging directory" });'
            return 1
        fi
    done
}

run_worker() {
    trap '' HUP
    target_tag="${1:-}"
    work_dir=$(mktemp -d "${TMP_PARENT}/nikkic-upgrade.XXXXXX")
    apk_installing=0
    cleanup() {
        rm -rf "$work_dir"
    }
    complete_upgrade() {
        cleanup
        new_ver="${1:-$(installed_version)}"
        [ -z "$new_ver" ] && new_ver="$latest"
        write_state "done" "completed" "Upgrade completed" "$new_ver" "$latest" "$tag" "$asset" "0"
    }
    fail_apk_install() {
        trap '' INT TERM
        local err="$1" restored=0 actual
        if [ -f "$APK_RECOVERY" ]; then
            # apk may register the version even though its post-upgrade script failed.
            if mv -f "$APK_RECOVERY" "$APK_FAILED_RECOVERY"; then
                if restore_apk_world_constraints "$APK_FAILED_RECOVERY"; then
                    restored=1
                else
                    err="${err} (could not restore APK version constraints)"
                fi
            else
                err="${err} (could not record the APK installation failure)"
            fi
        fi
        actual=$(installed_version)
        write_state "error" "installing" "$err" "$actual" "$latest" "$tag" "$asset" "0" || exit 1
        [ "$restored" != 1 ] || rm -f "$APK_FAILED_RECOVERY"
        exit 1
    }
    interrupt_worker() {
        trap '' INT TERM
        if [ "$apk_installing" = 1 ] && [ ! -f "$APK_COMPLETED_RECOVERY" ]; then
            fail_apk_install "APK installation interrupted"
        fi
        exit 1
    }
    trap cleanup EXIT
    trap interrupt_worker INT TERM

    cur=$(installed_version)
    write_state "running" "checking" "Checking release metadata..." "$cur" "" "$target_tag" "" "$$"

    info_file="${work_dir}/release.json"
    if ! fetch_release_info "$target_tag" > "$info_file"; then
        err=$(jsonfilter -i "$info_file" -e '@.error' 2>/dev/null || echo "Failed to query release metadata")
        write_state "error" "checking" "$err" "$cur" "" "$target_tag" "" "0"
        exit 1
    fi

    latest=$(jsonfilter -i "$info_file" -e '@.latest')
    tag=$(jsonfilter -i "$info_file" -e '@.tag')
    asset=$(jsonfilter -i "$info_file" -e '@.asset')
    size=$(jsonfilter -i "$info_file" -e '@.size')
    download_url=$(jsonfilter -i "$info_file" -e '@.download_url')
    checksum_url=$(jsonfilter -i "$info_file" -e '@.checksum_url')
    has_update=$(jsonfilter -i "$info_file" -e '@.has_update')

    if [ "$has_update" != "true" ] && [ -z "$target_tag" ]; then
        write_state "done" "up_to_date" "Already up to date" "$cur" "$latest" "$tag" "$asset" "0"
        exit 0
    fi

    need_tmp_kb=$(( (size + 1023) / 1024 + 10240 ))
    [ "$need_tmp_kb" -lt 25600 ] && need_tmp_kb=25600
    check_space 0 "$need_tmp_kb" 0

    write_state "running" "downloading" "Downloading package and checksums..." "$cur" "$latest" "$tag" "$asset" "$$"
    if ! curl -fsSL --connect-timeout 15 --max-time 300 --retry 2 \
        -H "User-Agent: nikki-concord-updater" \
        "$checksum_url" -o "${work_dir}/SHA256SUMS" 2>"${work_dir}/curl.err"; then
        err=$(head -c 240 "${work_dir}/curl.err" 2>/dev/null || echo "Failed to download checksums")
        write_state "error" "downloading" "Checksum download failed: ${err}" "$cur" "$latest" "$tag" "$asset" "0"
        exit 1
    fi
    if ! curl -fsSL --connect-timeout 15 --max-time 300 --retry 2 \
        -H "User-Agent: nikki-concord-updater" \
        "$download_url" -o "${work_dir}/${asset}" 2>"${work_dir}/curl.err"; then
        err=$(head -c 240 "${work_dir}/curl.err" 2>/dev/null || echo "Failed to download package")
        write_state "error" "downloading" "Package download failed: ${err}" "$cur" "$latest" "$tag" "$asset" "0"
        exit 1
    fi

    write_state "running" "verifying" "Verifying SHA256 checksum..." "$cur" "$latest" "$tag" "$asset" "$$"
    expected_sha=$(awk -v f="$asset" '$2==f || $2=="*"f {print tolower($1); exit}' "${work_dir}/SHA256SUMS")
    if ! U_SHA="$expected_sha" ucode -e 'exit(match(getenv("U_SHA"), /^[0-9a-f]{64}$/) ? 0 : 1);'; then
        write_state "error" "verifying" "Checksum entry not found for ${asset}" "$cur" "$latest" "$tag" "$asset" "0"
        exit 1
    fi
    actual_sha=$(sha256sum "${work_dir}/${asset}" | awk '{print tolower($1)}')
    if [ "$actual_sha" != "$expected_sha" ]; then
        write_state "error" "verifying" "SHA256 checksum mismatch" "$cur" "$latest" "$tag" "$asset" "0"
        exit 1
    fi

    plan_space "$work_dir/$asset"
    check_space "$overlay_kb" 10240 "$runtime_kb"
    write_state "running" "installing" "Installing package..." "$cur" "$latest" "$tag" "$asset" "$$"
    pkg_mgr=$(detect_pkg_mgr)
    if [ "$pkg_mgr" = "opkg" ]; then
        opkg_bin="${NIKKIC_OPKG_BIN:-opkg}"
        if ! "$opkg_bin" install --noaction "${work_dir}/${asset}" >"${work_dir}/pkg.log" 2>&1; then
            if ! "$opkg_bin" update >>"${work_dir}/pkg.log" 2>&1; then
                err=$(tail -n 3 "${work_dir}/pkg.log" 2>/dev/null | tr '\n' ' ' | head -c 260)
                write_state "error" "installing" "opkg update failed: ${err}" "$cur" "$latest" "$tag" "$asset" "0"
                exit 1
            fi
            if ! "$opkg_bin" install --noaction "${work_dir}/${asset}" >"${work_dir}/pkg.log" 2>&1; then
                preflight_error "opkg simulation failed: $(tail -n 3 "$work_dir/pkg.log" | head -c 260)"
            fi
        fi
        check_space "$overlay_kb" 10240 "$runtime_kb"
        if ! "$opkg_bin" install "${work_dir}/${asset}" >"${work_dir}/pkg.log" 2>&1; then
            err=$(tail -n 3 "${work_dir}/pkg.log" 2>/dev/null | tr '\n' ' ' | head -c 260)
            write_state "error" "installing" "opkg install failed: ${err}" "$cur" "$latest" "$tag" "$asset" "0"
            exit 1
        fi
    else
        apk_bin="${NIKKIC_APK_BIN:-apk}"
        set -- "${work_dir}/${asset}"
        previous_world="${work_dir}/apk-world-constraints"
        if ! { if [ -f "$APK_WORLD" ]; then apk_world_constraints; fi; } > "$previous_world"; then
            write_state "error" "installing" "Could not read APK version constraints" "$cur" "$latest" "$tag" "$asset" "0"
            exit 1
        fi
        if grep -q '^luci-app-nikkic=' "$previous_world"; then
            # The new package provides this name. Replace its old pin in apk's transaction.
            set -- "$@" luci-app-nikkic
        fi
        if "$apk_bin" add --simulate --allow-untrusted --no-network --repositories-file /dev/null --wait 15 "$@" >"${work_dir}/pkg.log" 2>&1; then
            set -- --no-network --repositories-file /dev/null --wait 15 "$@"
        else
            set -- --cache-predownload --force-missing-repositories --timeout 20 --wait 15 "$@"
            if ! "$apk_bin" add --simulate --allow-untrusted "$@" >"${work_dir}/pkg.log" 2>&1; then
                preflight_error "apk simulation failed: $(tail -n 3 "$work_dir/pkg.log" | head -c 260)"
            fi
        fi
        check_space "$overlay_kb" 10240 "$runtime_kb"
        if ! save_apk_recovery "$latest" "$cur" "$previous_world"; then
            write_state "error" "installing" "Could not save APK version constraints" "$cur" "$latest" "$tag" "$asset" "0"
            exit 1
        fi
        apk_installing=1
        if ! "$apk_bin" add --allow-untrusted "$@" >"${work_dir}/pkg.log" 2>&1; then
            err=$(tail -n 3 "${work_dir}/pkg.log" 2>/dev/null | tr '\n' ' ' | head -c 260)
            fail_apk_install "apk add failed: ${err}"
        fi
        actual=$(installed_version)
        [ "$actual" = "$latest" ] || fail_apk_install "APK installed version does not match the upgrade target"
        # A registered version alone cannot attest that post-upgrade hooks succeeded.
        mv -f "$APK_RECOVERY" "$APK_COMPLETED_RECOVERY" || exit 1
        apk_installing=0
        complete_upgrade "$actual" || exit 1
        rm -f "$APK_COMPLETED_RECOVERY"
        return
    fi

    actual=$(installed_version)
    if [ "$actual" != "$latest" ]; then
        write_state "error" "installing" "opkg installed version does not match the upgrade target" "$actual" "$latest" "$tag" "$asset" "0"
        exit 1
    fi
    complete_upgrade "$actual"
}

legacy_worker_running() {
    local pid
    IFS= read -r pid 2>/dev/null < "${LOCK_DIR}/pid" || return 1
    case "$pid" in ''|*[!0-9]*|0) return 1 ;; esac
    kill -0 "$pid" 2>/dev/null
}

acquire_lock() {
    exec 9>>"$LOCK_FILE" || return 1
    flock -n 9 && ! legacy_worker_running
}

read_status() (
    locked=false
    exec 9>>"$LOCK_FILE" || return 1
    if flock -n 9; then
        # LuCI can load this script before an r32 worker has finished installing it.
        if legacy_worker_running; then
            locked=true
        else
            recover_upgrade || return 0
        fi
    else
        locked=true
    fi
    if [ ! -r "$STATE_FILE" ]; then
        U_CUR="$(installed_version)" \
            ucode -e 'printf("%J\n", { state: "idle", current: getenv("U_CUR") || "" });'
        return 0
    fi
    U_STATE="$STATE_FILE" U_LOCKED="$locked" ucode -e '
        import { readfile } from "fs";
        let data;
        try {
            data = json(readfile(getenv("U_STATE")));
        } catch (e) {
            printf("%J\n", { state: "idle" });
            exit(0);
        }
        if (data?.state == "running" && getenv("U_LOCKED") != "true") {
            data.state = "error";
            data.message = "Upgrade process exited unexpectedly";
        }
        printf("%J\n", data);
    '
)

cmd="${1:-status}"
case "$cmd" in
    check)
        target_tag="${2:-}"
        if ! valid_tag "$target_tag"; then
            ucode -e 'printf("%J\n", { ok: false, error: "Invalid release tag" });'
            exit 0
        fi
        fetch_release_info "$target_tag" || true
        ;;
    status)
        read_status
        ;;
    start)
        target_tag="${2:-}"
        if ! valid_tag "$target_tag"; then
            ucode -e 'printf("%J\n", { ok: false, error: "Invalid release tag" });'
            exit 0
        fi
        if ! acquire_lock; then
            read_status
            exit 0
        fi
        recover_upgrade || exit 0
        cur=$(installed_version)
        write_state "running" "starting" "Starting upgrade..." "$cur" "" "$target_tag" "" "0"
        "$0" _worker "$target_tag" </dev/null >/dev/null 2>&1 &
        worker_pid=$!
        exec 9>&-
        S_CUR="$cur" S_TAG="$target_tag" S_PID="$worker_pid" ucode -e '
            printf("%J\n", {
                state: "running",
                phase: "starting",
                message: "Starting upgrade...",
                current: getenv("S_CUR") || "",
                tag: getenv("S_TAG") || "",
                pid: int(getenv("S_PID") || "0"),
            });
        '
        ;;
    _worker)
        flock -n 9 || exit 1
        run_worker "${2:-}"
        ;;
    *)
        ucode -e 'printf("%J\n", { ok: false, error: "Unknown command" });'
        exit 2
        ;;
esac
