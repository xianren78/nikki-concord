recover_subscription() {
    local stage="$1" journal="$2" section token committed subscription_file
    [ -d "$journal" ] || return 0
    { IFS= read -r section && IFS= read -r token; } < "$journal/transaction" || return 1
    case "$section" in ''|*[!a-zA-Z0-9_-]*) return 1 ;; esac
    case "$token" in 0|1) ;; *) return 1 ;; esac

    committed=$(ucode "$UCODE_DIR/subscription-metadata.uc" "$section" token) || return 1
    if [ "$committed" != "$token" ]; then
        subscription_file="$SUBSCRIPTIONS_DIR/$section.yaml"
        if [ -f "$journal/previous" ]; then
            cp -p "$journal/previous" "$stage/restored" &&
                mv -f "$stage/restored" "$subscription_file" || return 1
        else
            rm -f "$subscription_file" || return 1
        fi
    fi
    # Retire the journal atomically so an interrupted cleanup can never lose the backup early.
    mv "$journal" "$stage/recovered.$section.$token"
}

subscription_profile() (
    local section="$1" destination="${2:-}" prefer="${3:-}"
    case "$section" in ''|*[!a-zA-Z0-9_-]*) return 1 ;; esac
    exec 8>"$SUBSCRIPTIONS_DIR/.update.lock" || return 1
    flock -x 8 || return 1
    local stage="$SUBSCRIPTIONS_DIR/.update.work" journal="$SUBSCRIPTIONS_DIR/.update.pending"
    local subscription_file="$SUBSCRIPTIONS_DIR/$section.yaml"
    rm -rf "$stage" && mkdir "$stage" || return 1
    trap 'rm -rf "$stage"' EXIT
    if ! recover_subscription "$stage" "$journal"; then
        log "Profile" "Could not recover the interrupted subscription update."
        return 1
    fi
    if [ -z "$destination" ] || [ "$prefer" = remote ] || [ ! -f "$subscription_file" ]; then
        if ! refresh_subscription "$section" "$stage" "$journal" "$subscription_file"; then
            [ -n "$destination" ] && [ ! -e "$journal" ] || return 1
        fi
    fi
    [ -z "$destination" ] || cp -f "$subscription_file" "$destination"
)

update_subscription() {
    subscription_profile "${1:-}"
}

load_subscription_profile() {
    subscription_profile "$1" "$2" "$3"
}

download_subscription_file() {
    local url="$1" agent="$2" headers="$3" output="$4" pidfile="$5" status=0
    if ! { : > "$headers" && : > "$output"; }; then
        log "Profile" "Could not stage the subscription download."
        return 1
    fi
    set -- -sf -m 120 --connect-timeout 15 --speed-limit 1 --speed-time 15 \
        -L -A "$agent" -D "$headers" -o "$output" -- "$url"
    if [ ! -f "$TEMP_DIR/hijack-guard" ]; then
        curl "$@" || status=$?
        if [ "$status" != 0 ]; then
            log "Profile" "Subscription request failed on the current route (curl exit $status)."
        fi
        # A different route can help transport and HTTP failures; local I/O failures cannot.
        case "$status" in
            0) return 0 ;;
            5|6|7|16|18|22|28|35|52|55|56|60|92|95|96|97) ;;
            *) return "$status" ;;
        esac
        log "Profile" "Subscription request failed on the current route. Retrying directly."
    else
        log "Profile" "Transition guard is active. Downloading subscription directly."
    fi
    : > "$headers" && : > "$output" || return 1
    if start-stop-daemon -S -p "$pidfile" -c "root:$SUBSCRIPTION_DIRECT_GID" -x /usr/bin/curl -- --noproxy '*' "$@"; then
        return 0
    else
        status=$?
        log "Profile" "Direct subscription request failed (exit $status)."
        return "$status"
    fi
}

refresh_subscription() (
    local section="$1" stage="$2" journal="$3" subscription_file="$4"

    commit_metadata() (
        exec 9</etc/config || return 1
        flock -x 9 || return 1
        ucode "$UCODE_DIR/subscription-metadata.uc" "$section" "$@"
    )

    config_load nikkic
    local name info_url url agent
    config_get name "$section" name
    config_get info_url "$section" info_url
    config_get url "$section" url
    config_get agent "$section" user_agent clash
    if [ -z "$url" ]; then
        log "Profile" "The selected subscription has no URL. Check the saved profile selection."
        return 1
    fi
    log "Profile" "Update subscription: $name."

    local headers="$stage/headers" info="$stage/info" pending="$stage/profile.yaml"
    if [ -n "$info_url" ]; then
        if ! download_subscription_file "$info_url" "$agent" "$info" /dev/null "$stage/curl.pid"; then
            rm -f "$info"
        fi
    fi
    if ! download_subscription_file "$url" "$agent" "$headers" "$pending" "$stage/curl.pid"; then
        log "Profile" "Subscription download failed."
        commit_metadata 0 || log "Profile" "Could not save the subscription failure status."
        return 1
    fi
    if ! yq -M -p yaml -o yaml -e 'has("proxies") or has("proxy-providers")' "$pending" >/dev/null 2>&1 ||
        ! prepare_service_profile "$pending"; then
        log "Profile" "Concord rejected the subscription. The previous file was kept."
        commit_metadata 0
        return 1
    fi

    subscription_userinfo() {
        [ -r "$1" ] || return 0
        # curl -L dumps every response block, including redirects and retries.
        awk '
            { sub(/\r$/, "") }
            /^HTTP\/[0-9.]+[ \t]/ { value = ""; next }
            tolower($0) ~ /^subscription-userinfo[ \t]*:/ {
                sub(/^[^:]*:[ \t]*/, "")
                value = $0
            }
            END { print value }
        ' "$1"
    }
    local header expire expires_at upload download total used="" available=""
    local max_bytes=9223372036854775807
    header=$(subscription_userinfo "$info" || :)
    [ -n "$header" ] || header=$(subscription_userinfo "$headers" || :)
    subscription_value() {
        [ -n "$header" ] || return 0
        printf '%s\n' "$header" | LC_ALL=C awk -F ';' -v key="$1" -v max="x$max_bytes" '
            {
                for (i = 1; i <= NF; i++) {
                    if (split($i, pair, "=") != 2) continue
                    gsub(/^[ \t]+|[ \t]+$/, "", pair[1])
                    gsub(/^[ \t]+|[ \t]+$/, "", pair[2])
                    if (tolower(pair[1]) != key || pair[2] !~ /^[0-9]+$/) continue
                    sub(/^0+/, "", pair[2])
                    if (length(pair[2]) >= length(max) ||
                        (length(pair[2]) + 1 == length(max) && ("x" pair[2]) > max)) continue
                    print (pair[2] == "" ? "0" : pair[2])
                    exit
                }
            }
        '
    }
    expire=$(subscription_value expire)
    upload=$(subscription_value upload)
    download=$(subscription_value download)
    total=$(subscription_value total)
    if [ -n "$upload" ] && [ -n "$download" ] &&
        [ "$upload" -le "$((max_bytes - download))" ]; then
        used=$((upload + download))
        if [ -n "$total" ]; then
            available=0
            [ "$total" -le "$used" ] || available=$((total - used))
        fi
    fi

    local token
    token=$(ucode "$UCODE_DIR/subscription-metadata.uc" "$section" token) || return 1
    # The subscription lock serializes updates, so the opposite token identifies this commit.
    if [ "$token" = 1 ]; then token=0; else token=1; fi
    mkdir "$stage/journal" || return 1
    printf '%s\n%s\n' "$section" "$token" > "$stage/journal/transaction" || return 1
    if [ -e "$subscription_file" ] && ! cp -p "$subscription_file" "$stage/journal/previous"; then
        log "Profile" "Could not preserve the previous subscription."
        return 1
    fi
    # Publish the recovery record before changing the active YAML or the UCI metadata.
    mv "$stage/journal" "$journal" || return 1
    trap '' HUP INT TERM
    if ! mv -f "$pending" "$subscription_file"; then
        log "Profile" "Could not publish subscription. The previous file was kept."
        mv "$journal" "$stage/finished" || return 1
        commit_metadata 0
        return 1
    fi
    set -- 1 "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$token"
    if [ -n "$expire" ] && expires_at=$(date '+%Y-%m-%d %H:%M:%S' -d "@$expire" 2>/dev/null); then
        set -- "$@" expire "$expires_at"
    fi
    [ -z "$upload" ] || set -- "$@" upload "$(format_filesize "$upload")"
    [ -z "$download" ] || set -- "$@" download "$(format_filesize "$download")"
    [ -z "$total" ] || set -- "$@" total "$(format_filesize "$total")"
    [ -z "$used" ] || set -- "$@" used "$(format_filesize "$used")"
    [ -z "$available" ] || set -- "$@" avaliable "$(format_filesize "$available")"
    if ! commit_metadata "$@"; then
        log "Profile" "Could not commit subscription metadata."
        recover_subscription "$stage" "$journal" ||
            log "Profile" "Could not recover the subscription. The recovery record was kept."
        return 1
    fi
    mv "$journal" "$stage/finished" || return 1
    log "Profile" "Subscription update successful."
    return 0
)
