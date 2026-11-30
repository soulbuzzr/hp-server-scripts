#!/bin/bash
set -Eeuo pipefail

umask 022

TIMER="immich-tunnel-restart.timer"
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

# Check required system utilities.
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

    rm -f -- "$OVERRIDE"

    if ! activate_timer; then
        printf 'WARNING: Unable to restore the original timer.\n' >&2
        return 1
    fi

    return 0
}

extend() {

    local days="$1"
    local timezone
    local current_rotation
    local current_epoch
    local now_epoch
    local proposed
    local actual
    local display_date

    # Validate numeric input.
    [[ "$days" =~ ^[0-9]{1,2}$ ]] ||
        die "Extension must be a numeric number of days."

    days=$((10#$days))

    (( days >= 1 && days <= 30 )) ||
        die "Extension must be between 1 and 30 days."

    # Do not allow multiple pending extensions.
    [[ ! -e "$OVERRIDE" ]] ||
        die "An extension is already pending."

    timezone=$(get_timezone)

    current_rotation=$(get_next_rotation)

    current_epoch=$(
        TZ="$timezone" date --date="$current_rotation" +%s
    ) || die "Unable to parse current rotation date."

    now_epoch=$(TZ="$timezone" date +%s)

    (( current_epoch > now_epoch )) ||
        die "The next scheduled rotation is not in the future."

    # Add calendar days while preserving the local clock time.
    proposed=$(
        TZ="$timezone" date \
            --date="$current_rotation $days days" \
            '+%Y-%m-%d %H:%M:%S'
    ) || die "Unable to calculate proposed rotation date."

    # Write the temporary one-time schedule.
    write_override "$proposed"

    # Activate and verify the new schedule.
    if ! activate_timer; then
        rollback_extension || true
        die "Failed to activate the extension schedule."
    fi

    if ! actual=$(get_next_rotation); then
        rollback_extension || true
        die "Unable to verify the extension schedule."
    fi

    if [[ "$actual" != "$proposed" ]]; then
        rollback_extension || true
        die "Systemd schedule verification failed."
    fi

    display_date=$(
        TZ="$timezone" LC_ALL=C date \
            --date="$proposed" \
            '+%a, %d %b %Y %I:%M %p %Z'
    )

    printf 'Extension successfully scheduled.\n'
    printf 'New rotation: %s\n' "$display_date"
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

    scheduled=$(
        sed -nE \
            's/^OnCalendar=([0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2})$/\1/p' \
            "$OVERRIDE"
    )

    [[ -n "$scheduled" ]] ||
        die "Invalid extension override configuration."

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

    # Remove the temporary override and restore Wednesday schedule.
    rm -f -- "$OVERRIDE"

    if ! activate_timer; then

        # Restore the temporary override if weekly activation fails.
        write_override "$scheduled"

        activate_timer ||
            die "Failed to restore either the weekly or extended schedule."

        die "Unable to restore the original weekly schedule."
    fi

    next_rotation=$(get_next_rotation)

    printf 'Original weekly schedule restored.\n'
    printf 'Next rotation: %s\n' "$next_rotation"
}

main() {

    if [[ "$#" -eq 2 && "$1" == "extend" ]]; then
        extend "$2"

    elif [[ "$#" -eq 1 && "$1" == "restore" ]]; then
        restore

    else
        die "Usage: immich-tunnel-schedule extend <1-30> | restore"
    fi
}

main "$@"
