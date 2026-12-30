#!/bin/sh
set -eu
umask 077

source_url='https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/meta/geo/geoip/cn.list'
base=${NIKKIC_CN_STATE:-/etc/nikkic/cn-bypass}
defaults=${NIKKIC_CN_DEFAULTS:-/usr/share/nikkic/cn-bypass}
run=${NIKKIC_CN_RUN:-/etc/nikkic/run}
runtime=${NIKKIC_CN_RUNTIME:-/var/run/nikkic}
crontab=${NIKKIC_CN_CRONTAB:-/etc/crontabs/root}
cron_lock=${NIKKIC_CN_CRON_LOCK:-/var/lock/nikkic-cron.lock}
script='/etc/nikkic/scripts/cn-bypass.sh'
legacy='/etc/nikkic/scripts/update-cn-bypass.sh'
marker='# nikki-cn-bypass-sync'

fail() {
    logger -t nikkic-cn-bypass "$*" || :
    printf '%s\n' "$*" >&2
    exit 1
}

valid_time() {
    [ "${#1}" -eq 5 ] || return 1
    printf '%s\n' "$1" | grep -Eq '^([01][0-9]|2[0-3]):[0-5][0-9]$'
}

normalize_cron() {
    [ "${#1}" -le 256 ] || return 1
    printf '%s\n' "$1" | LC_ALL=C awk '
        BEGIN {
            split("jan feb mar apr may jun jul aug sep oct nov dec", months)
            split("sun mon tue wed thu fri sat", days)
            for (i = 1; i <= 12; i++) names[4, months[i]] = i
            for (i = 1; i <= 7; i++) names[5, days[i]] = i - 1
        }
        function value(s, field) {
            if (s ~ /^[0-9][0-9]?$/) return s + 0
            s = tolower(s)
            return (field, s) in names ? names[field, s] : -1
        }
        function valid(field, lowest, highest, column,    items, parts, bounds, n, i, p, b, j, number) {
            n = split(field, items, ",")
            for (i = 1; i <= n; i++) {
                p = split(items[i], parts, "/")
                if (p > 2 || (p == 2 && (parts[2] !~ /^[0-9]+$/ || parts[2] < 1 || parts[2] > 2147483647)))
                    return 0
                if (parts[1] == "*") continue
                b = split(parts[1], bounds, "-")
                if (b < 1 || b > 2) return 0
                for (j = 1; j <= b; j++) {
                    number = value(bounds[j], column)
                    if (number < lowest || number > highest) return 0
                }
            }
            return n > 0
        }
        NR != 1 || NF != 5 || $0 !~ /^[0-9a-zA-Z*,\/[:blank:]-]+$/ { invalid = 1; next }
        valid($1, 0, 59, 1) && valid($2, 0, 23, 2) && valid($3, 1, 31, 3) &&
        valid($4, 1, 12, 4) && valid($5, 0, 6, 5) { cron = $1 " " $2 " " $3 " " $4 " " $5 }
        END { if (invalid || !length(cron)) exit 1; print cron }
    '
}

cron_lines() {
    [ -f "$crontab" ] || return 0
    awk -v path="$script" -v legacy="$legacy" -v marker="$marker" -v mode="$1" '
        index($0, marker) && ($6 == path || $6 == legacy) {
            if (mode == "cron") { print $1, $2, $3, $4, $5; exit }
            next
        }
        mode == "keep" { print }
    ' "$crontab"
}

status() {
    cron=$(normalize_cron "$(cron_lines cron)" || :)
    time=$(printf '%s\n' "$cron" | awk '
        $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && $3 == "*" && $4 == "*" && $5 == "*" {
            printf "%02d:%02d", $2, $1
        }
    ')
    printf '{"source":"%s","cron":"%s","time":"%s"}\n' "$source_url" "$cron" "$time"
}

schedule() (
    requested=$1
    . "${NIKKIC_CRON_HELPER:-/etc/nikkic/scripts/cron.sh}"
    exec 6>>"$cron_lock"
    flock -x 6
    migrating=0
    if [ "$requested" = migrate ]; then
        migrating=1
        requested=$(normalize_cron "$(cron_lines cron)" || :)
        [ -n "$requested" ] || exit 0
    fi
    if valid_time "$requested"; then
        minute=${requested#*:}
        hour=${requested%:*}
        requested="${minute#0} ${hour#0} * * *"
    fi
    if [ "$requested" != off ]; then
        requested=$(normalize_cron "$requested") || fail 'Invalid Cron expression'
    fi
    mkdir -p "$(dirname "$crontab")"
    work=$(mktemp -d "$(dirname "$crontab")/.nikkic-cn-cron.XXXXXX")
    trap 'rm -rf "$work"' EXIT
    trap 'exit 1' HUP INT TERM
    cron_lines keep > "$work/next"
    if [ "$requested" = off ]; then
        rm -f "$base/schedule"
    else
        mkdir -p "$base"
        printf '%s\n' "$requested" > "$base/schedule.new"
        mv -f "$base/schedule.new" "$base/schedule"
        if [ "$migrating" = 1 ] && [ ! -f "$runtime/started.flag" ]; then
            requested=off
        fi
    fi
    if [ "$requested" != off ]; then
        printf '%s %s %s\n' "$requested" "$script" "$marker" >> "$work/next"
    fi
    nikkic_save_crontab "$crontab" "$work" || fail 'Could not save the new schedule and notify cron'
    status
)

current_slot() {
    slot=$(readlink "$base/current" 2>/dev/null) || return 1
    case "$slot" in slot-a|slot-b) ;; *) return 1 ;; esac
    [ -s "$base/$slot/geoip_cn.nft" ] && [ -s "$base/$slot/geoip6_cn.nft" ] || return 1
    printf '%s\n' "$slot"
}

rules_path() {
    slot=$(current_slot) || { printf '%s\n' "$defaults"; return; }
    printf '%s/%s\n' "$base" "$slot"
}

rules_batch() {
    if [ "$live4" = 1 ]; then
        printf '%s\n' 'flush set inet nikkic china_ip'
        cat "$1/geoip_cn.nft"
    fi
    if [ "$live6" = 1 ]; then
        printf '%s\n' 'flush set inet nikkic china_ip6'
        cat "$1/geoip6_cn.nft"
    fi
}

update() {
    mkdir -p "$base"
    exec 9>>"$base/update.lock"
    flock -n 9 || exit 0
    work=$(mktemp -d "${TMPDIR:-/tmp}/nikkic-cn-bypass.XXXXXX")
    trap 'rm -rf "$work"' EXIT
    trap 'exit 1' HUP INT TERM
    curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
        --connect-timeout 15 --max-time 120 --max-filesize 2000000 "$source_url" -o "$work/cn.list" ||
        fail 'Download failed; existing mainland IP rules retained'
    [ "$(wc -c < "$work/cn.list")" -le 2000000 ] || fail 'Unexpected list size'
    awk -v v4="$work/v4" -v v6="$work/v6" '
        /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
        {
            sub(/\r$/, "")
            if ($0 !~ /^[0-9a-fA-F:.]+\/[0-9]+$/) exit 1
            if (index($0, ":")) print > v6
            else print > v4
        }
    ' "$work/cn.list" || fail 'Invalid mainland IP list'
    for family in 4 6; do
        [ -f "$work/v$family" ] || fail "Missing IPv$family addresses"
        count=$(wc -l < "$work/v$family")
        [ "$count" -ge 500 ] && [ "$count" -le 50000 ] || fail "Unexpected IPv$family entry count"
        if [ "$family" = 4 ]; then setname=china_ip; filename=geoip_cn.nft
        else setname=china_ip6; filename=geoip6_cn.nft
        fi
        {
            printf 'table inet nikkic {\nset %s {\ntype ipv%s_addr\nflags interval\nauto-merge\nelements = {\n' "$setname" "$family"
            sed 's/$/,/' "$work/v$family"
            printf '}\n}\n}\n'
        } > "$work/$filename"
    done

    # Validate both families even when a family (or the entire proxy) is disabled.
    {
        sed '1s/table inet nikkic {/table inet nikkic_cn_check {/' "$work/geoip_cn.nft"
        sed '1s/table inet nikkic {/table inet nikkic_cn_check {/' "$work/geoip6_cn.nft"
        printf '%s\n' 'delete table inet nikkic_cn_check'
    } > "$work/check.nft"
    nft -c -f "$work/check.nft" || fail 'Invalid mainland IP prefixes; existing rules retained'

    mkdir -p "$run"
    exec 8>>"$run/.profile.lock"
    flock -x 8
    previous=$(rules_path)
    if cmp -s "$previous/geoip_cn.nft" "$work/geoip_cn.nft" &&
        cmp -s "$previous/geoip6_cn.nft" "$work/geoip6_cn.nft"; then
        return
    fi
    old=$(current_slot || :)
    next=slot-a
    [ "$old" != slot-a ] || next=slot-b
    mkdir -p "$base/$next"
    cp "$work/geoip_cn.nft" "$work/geoip6_cn.nft" "$base/$next/"
    rm -f "$base/current.new"
    ln -s "$next" "$base/current.new"

    live4=0 live6=0
    activation="$run/.profile/uci"
    if [ -f "$runtime/started.flag" ] && [ -f "$activation/nikkic_activation" ]; then
        if [ ! -f "$runtime/hijack-guard" ]; then
            tables=$(nft list tables) || fail 'Could not read firewall tables'
            if printf '%s\n' "$tables" | grep -Fxq 'table inet nikkic'; then
                live4=$(uci -c "$activation" -P "$activation" -q get nikkic_activation.proxy.bypass_china_mainland_ip || :)
                live6=$(uci -c "$activation" -P "$activation" -q get nikkic_activation.proxy.bypass_china_mainland_ip6 || :)
            fi
        fi
    fi
    rules_batch "$base/$next" > "$work/apply.nft"
    if [ -s "$work/apply.nft" ]; then
        rules_batch "$previous" > "$work/rollback.nft"
        nft -f "$work/apply.nft" || fail 'Firewall update failed; existing rules retained'
    fi
    if ! mv -Tf "$base/current.new" "$base/current"; then
        if [ -s "$work/apply.nft" ]; then
            nft -f "$work/rollback.nft" || fail 'Could not restore the previous live firewall rules'
        fi
        fail 'Could not save updated mainland IP rules'
    fi
    logger -t nikkic-cn-bypass 'Updated mainland IPv4 and IPv6 bypass rules' || :
}

case "${1:-update}" in
    status) status ;;
    configured) normalize_cron "$(cat "$base/schedule" 2>/dev/null || :)" || printf '%s\n' '0 3 * * *' ;;
    schedule) [ "$#" = 2 ]; schedule "$2" ;;
    migrate) schedule migrate >/dev/null ;;
    path) rules_path ;;
    update) update ;;
    *) exit 2 ;;
esac
