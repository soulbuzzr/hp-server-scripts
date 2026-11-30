#!/bin/bash
set -Eeuo pipefail

umask 022

TIMER="immich-tunnel-restart.timer"
TUNNEL="immich-tunnel.service"

DROPIN_DIR="/etc/systemd/system/immich-tunnel-restart.timer.d"
OVERRIDE="$DROPIN_DIR/90-telegram-extension.conf"
LOCK_FILE="/run/lock/immich-tunnel-schedule.lock"

TMP_FILE=""

die() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

cleanup() {
    if [[ -n "$TMP_FILE" && -e "$TMP_FILE" ]]; then
        rm -f -- "$TMP_FILE"
    fi
}

trap cleanup EXIT

# Require root.
[[ "$EUID" -eq 0 ]] || die "This helper must run as root."

# Check required utilities.
for cmd in systemctl timedatectl date sed mktemp install flock; do
    command -v "$cmd" >/dev/null 2>&1 ||
        die "Required command not found: $cmd"
done

# Prevent concurrent scheduling operations.
exec 9>"$LOCK_FILE"
flock -n 9 || die "Another scheduling operation is running."


get_timezone() {

    local timezone

    timezone=$(
        timedatectl show --property=Timezone --value
    ) || die "Unable to determine system timezone."

    [[ -n "$timezone" && -f "/usr/share/zoneinfo/$timezone" ]] ||
        die "Invalid system timezone: $timezone"

    printf '%s\n' "$timezone"
}


get_next_rotation() {

    local output
    local next

    output=$(
        LC_ALL=C systemctl show \
            --property=NextElapseUSecRealtime \
            --value "$TIMER"
    ) || die "Unable to read the next timer execution."

    next=$(
        sed -nE \
            's/^[[:alpha:]]{3} ([0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}).*/\1/p' \
            <<< "$output"
    )

    [[ -n "$next" ]] ||
        die "Unable to parse next rotation date: $output"

    printf '%s\n' "$next"
}


get_override_rotation() {

    local scheduled

    [[ -f "$OVERRIDE" ]] ||
        die "Extension override is missing or invalid."

    scheduled=$(
        sed -nE \
            's/^OnCalendar=([0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2})$/\1/p' \
            "$OVERRIDE"
    )

    [[ "$scheduled" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}\ 03:00:00$ ]] ||
        die "Invalid extension override configuration."

    printf '%s\n' "$scheduled"
}


activate_timer() {

    systemctl daemon-reload &&
        systemctl restart "$TIMER" &&
        systemctl is-active --quiet "$TIMER"
}


write_override() {

    local scheduled="$1"

    install -d -o root -g root -m 0755 "$DROPIN_DIR"

    TMP_FILE=$(
        mktemp "$DROPIN_DIR/.90-telegram-extension.XXXXXX"
    ) || die "Unable to create temporary override."

    printf '[Timer]\nOnCalendar=\nOnCalendar=%s\n' \
        "$scheduled" > "$TMP_FILE"

    chown root:root "$TMP_FILE"
    chmod 0644 "$TMP_FILE"

    mv -f -- "$TMP_FILE" "$OVERRIDE"

    TMP_FILE=""
}


rollback_extension() {

    local previous_schedule="$1"

    if [[ -n "$previous_schedule" ]]; then
        write_override "$previous_schedule"
    else
        rm -f -- "$OVERRIDE"
    fi

    if ! activate_timer; then
        printf 'WARNING: Unable to restore the previous timer configuration.\n' >&2
        return 1
    fi

    return 0
}


extend() {

    local days="$1"
    local timezone
    local current_rotation
    local previous_schedule=""
    local current_epoch
    local now_epoch
    local proposed
    local proposed_epoch
    local today
    local max_date
    local max_rotation
    local max_epoch
    local actual
    local display_date
    local maximum_display

    # Validate requested days.
    [[ "$days" =~ ^[0-9]{1,2}$ ]] ||
        die "Extension must be a numeric number of days."

    days=$((10#$days))

    (( days >= 1 && days <= 30 )) ||
        die "Extension must be between 1 and 30 days."

    timezone=$(get_timezone)

    # Preserve the current extension for rollback.
    if [[ -e "$OVERRIDE" ]]; then
        previous_schedule=$(get_override_rotation)
    fi

    # Read the actual current systemd timer execution.
    current_rotation=$(get_next_rotation)

    [[ "$current_rotation" == *" 03:00:00" ]] ||
        die "Unexpected rotation time. Expected 03:00 AM."

    current_epoch=$(
        TZ="$timezone" date --date="$current_rotation" +%s
    ) || die "Unable to parse current rotation date."

    now_epoch=$(TZ="$timezone" date +%s)

    (( current_epoch > now_epoch )) ||
        die "The next scheduled rotation is not in the future."

    # Calculate rolling maximum: current date + 30 calendar days.
    today=$(TZ="$timezone" date '+%Y-%m-%d')

    max_date=$(
        TZ="$timezone" date --date="$today +30 days" '+%Y-%m-%d'
    ) || die "Unable to calculate maximum rotation date."

    max_rotation="$max_date 03:00:00"

    max_epoch=$(
        TZ="$timezone" date --date="$max_rotation" +%s
    ) || die "Unable to calculate maximum rotation timestamp."

    # Add requested days to the currently scheduled rotation.
    proposed=$(
        TZ="$timezone" date \
            --date="$current_rotation $days days" \
            '+%Y-%m-%d %H:%M:%S'
    ) || die "Unable to calculate proposed rotation date."

    proposed_epoch=$(
        TZ="$timezone" date --date="$proposed" +%s
    ) || die "Unable to parse proposed rotation date."

    # Enforce rolling 30-day limit.
    if (( proposed_epoch > max_epoch )); then

        maximum_display=$(
            TZ="$timezone" LC_ALL=C date \
                --date="$max_rotation" \
                '+%a, %d %b %Y %I:%M %p %Z'
        )

        die "30-day limit reached. Latest permitted rotation: $maximum_display"
    fi

    # Create or update the temporary extension.
    write_override "$proposed"

    # Activate and verify the new schedule.
    if ! activate_timer; then
        rollback_extension "$previous_schedule" || true
        die "Failed to activate extension schedule."
    fi

    if ! actual=$(get_next_rotation); then
        rollback_extension "$previous_schedule" || true
        die "Unable to verify extension schedule."
    fi

    if [[ "$actual" != "$proposed" ]]; then
        rollback_extension "$previous_schedule" || true
        die "Systemd schedule verification failed."
    fi

    display_date=$(
        TZ="$timezone" LC_ALL=C date \
            --date="$proposed" \
            '+%a, %d %b %Y %I:%M %p %Z'
    )

    printf 'Extension successfully scheduled.\n'
    printf 'Added: %s days\n' "$days"
    printf 'New rotation: %s\n' "$display_date"
    printf 'Maximum permitted rotation: %s 03:00 AM\n' "$max_date"
}


restore() {

    local timezone
    local scheduled
    local scheduled_epoch
    local now_epoch
    local next_rotation

    [[ -f "$OVERRIDE" ]] || {
        printf 'No pending extension. Nothing to restore.\n'
        return 0
    }

    timezone=$(get_timezone)

    scheduled=$(get_override_rotation)

    scheduled_epoch=$(
        TZ="$timezone" date --date="$scheduled" +%s
    ) || die "Unable to parse extension date."

    now_epoch=$(TZ="$timezone" date +%s)

    # Do not restore before the extended rotation date.
    if (( now_epoch < scheduled_epoch )); then

        printf 'Extended rotation has not occurred yet: %s\n' \
            "$scheduled"

        return 0
    fi

    # Remove override and restore weekly Wednesday schedule.
    rm -f -- "$OVERRIDE"

    if ! activate_timer; then

        write_override "$scheduled"

        activate_timer ||
            die "Failed to restore either weekly or extended schedule."

        die "Unable to restore original weekly schedule."
    fi

    next_rotation=$(get_next_rotation)

    printf 'Original weekly schedule restored.\n'
    printf 'Next rotation: %s\n' "$next_rotation"
}


rotate() {

    local previous_schedule=""

    # Remember pending extension before restarting the tunnel.
    if [[ -e "$OVERRIDE" ]]; then
        previous_schedule=$(get_override_rotation)
    fi

    printf 'Restarting Immich Cloudflare tunnel...\n'

    # A failed restart must not cancel the pending extension.
    if ! systemctl restart "$TUNNEL"; then
        die "Tunnel restart failed. Pending extension preserved."
    fi

    printf 'Tunnel restarted successfully.\n'

    # Cancel the extension only after successful tunnel restart.
    if [[ -n "$previous_schedule" ]]; then

        rm -f -- "$OVERRIDE"

        if ! activate_timer; then

            write_override "$previous_schedule"

            activate_timer ||
                die "Tunnel restarted, but timer rollback failed."

            die "Tunnel restarted, but extension cancellation failed. Extension preserved."
        fi

        printf 'Pending extension cancelled successfully.\n'

    else

        printf 'No pending extension to cancel.\n'

    fi

    printf 'Next scheduled rotation: %s\n' "$(get_next_rotation)"
}


main() {

    if [[ "$#" -eq 2 && "$1" == "extend" ]]; then

        extend "$2"

    elif [[ "$#" -eq 1 && "$1" == "restore" ]]; then

        restore

    elif [[ "$#" -eq 1 && "$1" == "rotate" ]]; then

        rotate

    else

        die "Usage: immich-tunnel-schedule extend <1-30> | restore | rotate"

    fi
}


main "$@"