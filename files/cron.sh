# Both callers hold the Nikki crontab lock before publishing.
nikkic_save_crontab() (
    local tab="$1" work="$2"
    if { [ ! -f "$tab" ] && [ ! -s "$work/next" ]; } ||
        cmp -s "$work/next" "$tab"; then
        return 0
    fi
    if [ -f "$tab" ]; then cp -p "$tab" "$work/previous" || return 1; fi
    trap '' HUP INT TERM
    mv -f "$work/next" "$tab" || return 1
    # BusyBox crond consumes usernames from this file at its next wake-up.
    if printf '%s\n' "${tab##*/}" >> "${tab%/*}/cron.update"; then
        return 0
    fi
    if [ -f "$work/previous" ]; then
        mv -f "$work/previous" "$tab" || return 1
    else
        rm -f "$tab" || return 1
    fi
    return 1
)

nikkic_service_crontab() (
    umask 077
    local tab=${NIKKIC_CRONTAB:-/etc/crontabs/root} work
    exec 6>>"${NIKKIC_CRON_LOCK:-/var/lock/nikkic-cron.lock}" || return 1
    flock -x 6 || return 1
    mkdir -p "${tab%/*}" || return 1
    work=$(mktemp -d "${tab%/*}/.nikkic-cron.XXXXXX") || return 1
    trap 'rm -rf "$work"' EXIT
    trap 'exit 1' HUP INT TERM
    : > "$work/next" || return 1
    if [ -f "$tab" ]; then
        sed '/#nikkic scheduled restart$/d; /#nikkic log scheduled clear$/d; /# nikki-cn-bypass-sync$/d' "$tab" > "$work/next" || return 1
    fi
    if [ "${1:-0}" = 1 ] && [ -n "${2:-}" ]; then
        printf '%s /etc/init.d/nikkic scheduled_restart #nikkic scheduled restart\n' "$2" >> "$work/next" || return 1
    fi
    if [ "${3:-0}" = 1 ] && [ -n "${4:-}" ]; then
        printf '%s /etc/init.d/nikkic clear_logs #nikkic log scheduled clear\n' "$4" >> "$work/next" || return 1
    fi
    if [ "${5:-0}" = 1 ]; then
        local schedule
        schedule=$("${NIKKIC_CN_BYPASS_SCRIPT:-/etc/nikkic/scripts/cn-bypass.sh}" configured) || return 1
        printf '%s /etc/nikkic/scripts/cn-bypass.sh # nikki-cn-bypass-sync\n' "$schedule" >> "$work/next" || return 1
    fi
    nikkic_save_crontab "$tab" "$work"
)
