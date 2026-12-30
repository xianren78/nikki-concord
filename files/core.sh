#!/bin/sh
set -eu
umask 077
core_dir=${NIKKIC_CORE_DIR:-/usr/libexec/nikkic}
runtime=${NIKKIC_RUNTIME:-/var/run/nikkic}
revision=$(cat "$core_dir/core-revision")
matches_revision() {
    printf '%s  %s\n' "$revision" "$1" | sha256sum -c - >/dev/null 2>&1
}
if [ "${1:-}" = --version ] || [ "${1:-}" = -v ]; then
    if [ -x "$core_dir/concord" ]; then
        matches_revision "$core_dir/concord" || exit 1
        version=$("$core_dir/concord" --version) || exit 1
    else
        version=$(cat "$core_dir/core-version")
    fi
    [ -n "$version" ] || exit 1
    [ "$1" != -v ] || version="Concord $version"
    printf '%s\n' "$version"
    exit 0
fi
[ "${1:-}" = -d ] && [ "$#" -ge 2 ] || exit 2
run=$2
shift 2
if [ "${1:-}" = --prepare ]; then
    storage_failed() {
        echo '{"error":"Could not prepare the core. Check flash and RAM space and the core log."}' > "$run/config-check.json"
    }
    trap storage_failed EXIT
fi
# One package-owned pathname. A non-executable file contains the gzip payload.
payload="$core_dir/concord"
core_bin="$runtime/concord"
mkdir -p "$runtime"
exec 9>"$runtime/core.lock"
flock -x 9
storage=ram
[ ! -x "$payload" ] || storage=flash
target=${NIKKIC_CORE_STORAGE:-$storage}
# Validation must never change the installed payload.
case "${1:-}" in --prepare|-t) target=$storage ;; esac
case "$target" in flash|ram) ;; *) echo 'Invalid core storage mode.' >&2; exit 1 ;; esac

require_space() {
    local free need
    free=$(df -Pk "$1" | awk 'NR == 2 {print $4}')
    case "$free" in ''|*[!0-9]*) echo "Cannot determine free space in $1" >&2; exit 1 ;; esac
    need=$(( ($2 + 1023) / 1024 + 2048 ))
    if [ "$free" -lt "$need" ]; then
        echo "Core storage: $1 needs $need KiB free, only $free KiB available." >&2
        exit 1
    fi
}

# Renaming a verified sibling keeps the old file usable until the last step.
write_core() (
    destination=$1
    format=$2
    require_space "${destination%/*}" "$3"
    tmp=$(mktemp "$destination.XXXXXX")
    trap 'rm -f "$tmp"' EXIT
    case "$format" in
        compress)
            gzip -c "$payload" > "$tmp"
            [ "$(gzip -dc "$tmp" | sha256sum | awk '{print $1}')" = "$revision" ]
            chmod 600 "$tmp"
            ;;
        copy|extract)
            if [ "$format" = copy ]; then
                cp "$payload" "$tmp"
            else
                gzip -dc "$payload" > "$tmp"
            fi
            matches_revision "$tmp"
            chmod 700 "$tmp"
            ;;
    esac
    mv -f "$tmp" "$destination"
)

core_bytes=$(cat "$core_dir/core-size")
case "$core_bytes" in ''|0|*[!0-9]*) echo 'Invalid core size.' >&2; exit 1 ;; esac
if [ "$storage" = flash ] && ! matches_revision "$payload"; then
    echo 'Installed Concord executable failed verification.' >&2
    exit 1
fi
if [ "$target" = flash ]; then
    if [ "$storage" = ram ]; then
        write_core "$payload" extract "$core_bytes"
    fi
    core_bin="$payload"
else
    if [ "$storage" = flash ]; then
        compressed_bytes=$(gzip -c "$payload" | wc -c)
        [ "$compressed_bytes" -gt 0 ] || exit 1
        require_space "$core_dir" "$compressed_bytes"
    fi
    if [ ! -x "$core_bin" ] || ! matches_revision "$core_bin"; then
        if [ "$storage" = flash ]; then
            write_core "$core_bin" copy "$core_bytes"
        else
            write_core "$core_bin" extract "$core_bytes"
        fi
    fi
    if [ "$storage" = flash ]; then
        write_core "$payload" compress "$compressed_bytes"
    fi
fi
flock -u 9
exec 9>&-
trap - EXIT
if [ "${1:-}" = --set-storage ]; then
    exit 0
fi

profile="$run/config.yaml"
core_home="$run/core"
core_profile="$core_home/config.yaml"
controller_profile="$run/controller.json"

if [ "${1:-}" = --prepare ]; then
    [ "$#" -le 2 ] || exit 2
    profile=${2:-$profile}
    mkdir -p "$core_home/providers/rule" "$core_home/providers/proxy"
    config=$(mktemp "$run/core-config.XXXXXX")
    controller=$(mktemp "$run/controller.XXXXXX")
    trap 'rm -f "$config" "$controller"' EXIT
    NIKKIC_RUN="${NIKKIC_PUBLISHED_RUN:-$run}" \
        NIKKIC_DASHBOARD_ROOT="${NIKKIC_DASHBOARD_ROOT:-/usr/share/nikkic/dashboard}" yq -M -o=json '{
        "Listen": (."external-controller" // ""),
        "TLSListen": (."external-controller-tls" // ""),
        "Certificate": (.tls.certificate // ""),
        "Key": (.tls."private-key" // ""),
        "Secret": (.secret // ""),
        "DashboardURL": (."external-ui-url" // ""),
        "DashboardName": (."external-ui-name" // ""),
        "DashboardRoot": strenv(NIKKIC_DASHBOARD_ROOT),
        "Home": strenv(NIKKIC_RUN),
        "StoreSelected": (.profile."store-selected" // false)
    }' "$profile" > "$controller"
    yq -M '
        del(."external-ui", ."external-ui-url", ."external-ui-name", ."external-controller-tls", .tun."auto-redirect")
        | del(."nikkic-proxy-tcp-ipv6-prefer")
    ' "$profile" > "$config"
    if [ "${NIKKIC_PROXY_TCP_IPV6_PREFER:-0}" = 1 ]; then
        yq -M -i '."nikkic-proxy-tcp-ipv6-prefer" = true' "$config"
    fi
    if [ -n "$(jsonfilter -i "$controller" -e '@.TLSListen')" ]; then
        yq -M -i 'del(.tls.certificate, .tls."private-key")' "$config"
    fi
    has_tun=$(yq -M -r 'has("tun")' "$config")
    if [ "$has_tun" = true ]; then
        yq -M -i '.tun."auto-route" = false' "$config"
    fi
    if [ "${NIKKIC_PARALLEL:-0}" = 1 ]; then
        yq -M -i 'del(.tun, ."redir-port", ."tproxy-port")' "$config"
        if [ "$(yq -M -r 'has("listeners") and (.listeners | tag == "!!seq")' "$config")" = true ]; then
            yq -M -i '.listeners |= map(select(.type != "redir" and .type != "tproxy" and .type != "tun"))' "$config"
        fi
        listen=$(yq -M -r '.dns.listen // ""' "$config")
        case "$listen" in
            '[::]:'*|0.0.0.0:*|:*)
                NIKKIC_DNS_LISTEN="127.0.0.1:${listen##*:}" yq -M -i '.dns.listen = strenv(NIKKIC_DNS_LISTEN)' "$config"
                ;;
        esac
    fi
    if ! controller_error=$("$core_bin" --check-openwrt-controller "$controller" 2>&1); then
        printf '%s\n' "$controller_error" >&2
        NIKKIC_CONFIG_ERROR="$controller_error" yq -n -o=json '{"error": strenv(NIKKIC_CONFIG_ERROR)}' > "$run/config-check.json"
        exit 1
    fi
    check_status=0
    check_home="${NIKKIC_PUBLISHED_RUN:-$run}/core"
    "$core_bin" -t -c "$config" --home "$check_home" > "$run/config-check.json" || check_status=$?
    if [ "$check_status" = 0 ]; then
        dns_warning=$(yq -M -r '
            (.dns.enable == true) and ((.dns.fallback | length) > 0) and
            ((.dns."fallback-filter".geoip == null) or
                (.dns."fallback-filter".geoip == true and .dns."fallback-filter"."geoip-code" == null))
        ' "$config")
        if [ "$dns_warning" = true ]; then
            yq -p=json -o=json -I=0 -i '.warnings += [{
                "level": "warning", "code": "mihomo_default_differs", "path": "dns.fallback-filter",
                "message": "Set geoip and geoip-code explicitly. Mihomo defaults to geoip: true and geoip-code: CN. Concord needs a working MMDB to use this filter."
            }]' "$run/config-check.json"
        fi
    fi
    cat "$run/config-check.json"
    [ "$check_status" = 0 ] || exit "$check_status"
    mv -f "$config" "$core_profile"
    mv -f "$controller" "$controller_profile"
    exit
fi
# The core owns its working config under core/. Reloads read the published snapshot.
if [ -r "$run/.profile/core/config.yaml" ]; then
    core_profile="$run/.profile/core/config.yaml"
fi
if [ "${1:-}" = -t ]; then
    exec "$core_bin" -t -c "$core_profile" --home "$core_home"
fi
[ "$#" = 0 ] || exit 2
set -- run -d "$core_home" -c "$core_profile"
# Concord's selected.bin is a JSON map. Import only at real startup,
# never during --prepare, -t, or when an existing native map is empty.
import_selection() (
    old="$run/selections.json"
    new="$core_home/selected.bin"
    [ -f "$old" ] && [ ! -L "$old" ] || exit 0
    [ ! -e "$new" ] && [ ! -L "$new" ] || exit 0
    [ -r "$controller_profile" ] || exit 0
    [ "$(jsonfilter -i "$controller_profile" -e '@.StoreSelected')" = true ] || exit 0
    tmp=$(mktemp "$core_home/.selection.XXXXXX") || exit 1
    trap 'rm -f "$tmp"' EXIT
    cat "$old" > "$tmp" || exit 1
    NIKKIC_IMPORT="$tmp" ucode -e '
        import { readfile } from "fs";
        const picks = json(readfile(getenv("NIKKIC_IMPORT")));
        if (type(picks) != "object") exit(1);
        for (let group, node in picks)
            if (type(node) != "string") exit(1);
    ' || exit 1
    # Publish without clobbering a concurrent startup. Keep the old map for rollback.
    ln "$tmp" "$new" || [ -f "$new" ]
)
if ! import_selection; then
    echo "Could not import selections.json. Original retained, starting with native storage." >&2
fi
if [ "$core_bin" != "$runtime/concord" ]; then
    rm -f "$runtime/concord"
fi
export NIKKIC_CONTROLLER_CONFIG="$controller_profile"
mkdir -p "$runtime/health"
chmod 700 "$runtime/health"
export NIKKIC_STATUS_SOCKET="$runtime/health/status.sock"
exec "$core_bin" "$@"
