#!/bin/bash
set -euo pipefail

# ================= RESOLVE HOME =================
if [[ "$HOME" == "/root" ]]; then
  HOME="/home/hpserver"
fi

BASE_DIR="$HOME/Ramdisk/Camera_Recording"

create_tree_for_date() {
    local target_date="$1"
    local start_hour="$2"

    local year_month day
    year_month=$(date -d "$target_date" +%Y-%m)
    day=$(date -d "$target_date" +%d)

    for cam in main mini; do
        for hour in $(seq "$start_hour" 23); do
            printf -v HOUR_PAD "%02d" "$hour"
            mkdir -p "$BASE_DIR/$cam/$year_month/$day/$HOUR_PAD"
        done
    done
}

cleanup_old_empty_dirs() {
    local now cam_dir dir key
    now=$(date +%Y%m%d%H)

    for cam_dir in "$BASE_DIR"/main "$BASE_DIR"/mini; do
        [ -d "$cam_dir" ] || continue

        # -depth lists children before parents, so a month can go in the
        # same pass as the days and hours inside it.
        while IFS= read -r -d '' dir; do
            key="${dir#"$cam_dir"/}"      
            key="${key//[!0-9]/}"        

            # Older than now at this folder's own level (month/day/hour)?
            if [ "$((10#$key))" -lt "$((10#${now:0:${#key}}))" ]; then
                rmdir "$dir" 2>/dev/null || true   # only succeeds if empty
            fi
        done < <(find "$cam_dir" -mindepth 1 -maxdepth 3 -depth -type d -print0)
    done
}

echo "Camera Tree Daemon Started"

while true; do

    now_hour=$(date +%H)
    now_min=$(date +%M)

    today=$(date +%Y-%m-%d)
    tomorrow=$(date -d tomorrow +%Y-%m-%d)

    # ---- Always ensure today's structure ----
    create_tree_for_date "$today" "$now_hour"

    # ---- If time >= 23:30 create tomorrow fully ----
    if [ "$now_hour" -eq 23 ] && [ "$now_min" -ge 30 ]; then
        create_tree_for_date "$tomorrow" 0
    fi

    # ---- Cleanup old empty dirs safely ----
    cleanup_old_empty_dirs

    sleep 900   # 15 minutes
done
