#!/usr/bin/env bash

set -euo pipefail

shopt -s nullglob

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"

# --------------------------------------------------------------------
# Load configuration
# --------------------------------------------------------------------

set -a
source "$PROJECT_ROOT/env/telegram_app.env"
source "$PROJECT_ROOT/conf/restore_target.conf"
set +a

: "${ENCRYPTION_PASSWORD:?ENCRYPTION_PASSWORD not set}"

if (( $# != 2 )); then
    echo "Usage: $(basename "$0") <YYYY-MM-DD> <HH>"
    exit 1
fi

# Select original recording format for each camera
case "$camera" in
    main)
        VIDEO_EXT="mp4"
        ;;
    mini)
        VIDEO_EXT="mkv"
        ;;
    *)
        echo "Error: Unsupported camera '$camera'"
        exit 1
        ;;
esac

date="$1"
hour="$2"

#
# Validate date
#

if ! date -d "$date" >/dev/null 2>&1; then
    echo "Error: Invalid date '$date'"
    exit 1
fi

#
# Validate hour
#

if ! [[ "$hour" =~ ^([01][0-9]|2[0-3])$ ]]; then
    echo "Error: Hour must be between 00 and 23"
    exit 1
fi

hour_num=$((10#$hour))
hour_dir=$(printf "%02d-%02d" "$hour_num" "$((hour_num + 1))")

DOWNLOAD_DIR="${DOWNLOAD_DIR%/}"

RESTORE_DIR="$DOWNLOAD_DIR/$camera/$date/$hour_dir"

EXTRACT_DIR="$RESTORE_DIR/extracted"

mkdir -p "$EXTRACT_DIR"

echo "Camera        : $camera"
echo "Date          : $date"
echo "Hour          : $hour_dir"
echo "Restore Dir   : $RESTORE_DIR"
echo "Extract Dir   : $EXTRACT_DIR"
echo

# --------------------------------------------------------------------
# Find archives
# --------------------------------------------------------------------

archives=("$RESTORE_DIR"/raw/*.7z)

if (( ${#archives[@]} == 0 )); then
    echo "No archives found."
    exit 1
fi

echo "Found ${#archives[@]} archive(s)."
echo

echo "Beginning decryption..."
echo

THREADS=$(nproc)

for archive in "${archives[@]}"; do
    (
        echo "Decrypting $(basename "$archive")"

        7z x \
            -y \
            -p"$ENCRYPTION_PASSWORD" \
            -o"$EXTRACT_DIR" \
            "$archive" \
            >/dev/null
    ) &

    while (( $(jobs -rp | wc -l) >= THREADS )); do
        wait -n
    done
done

wait
echo
echo "Decryption complete."

echo
echo "Beginning merge..."
echo

videos=("$EXTRACT_DIR"/*."$VIDEO_EXT")

if (( ${#videos[@]} == 0 )); then
    echo "No extracted videos found."
    exit 1
fi

IFS=$'\n' videos=($(printf "%s\n" "${videos[@]}" | sort))
unset IFS

# --------------------------------------------------------------------
# Validate extracted videos
# --------------------------------------------------------------------

valid_videos=()
skipped_videos=()

echo "Validating extracted videos..."
echo

for video in "${videos[@]}"; do
    filename=$(basename "$video")

    if codec_name=$(ffprobe \
        -v error \
        -select_streams v:0 \
        -show_entries stream=codec_name \
        -of default=noprint_wrappers=1:nokey=1 \
        "$video" 2>/dev/null) && [[ -n "$codec_name" ]]; then

        echo "Valid:   $filename"
        valid_videos+=("$video")

    else
        echo "Skipping: $filename (invalid or corrupted video)"
        skipped_videos+=("$filename")
    fi
done

echo
echo "Valid videos   : ${#valid_videos[@]}"
echo "Skipped videos : ${#skipped_videos[@]}"
echo

if (( ${#valid_videos[@]} == 0 )); then
    echo "No valid videos available for merging."
    exit 1
fi

# --------------------------------------------------------------------
# Create FFmpeg concat list
# --------------------------------------------------------------------

LIST_FILE="$RESTORE_DIR/files.txt"
: > "$LIST_FILE"

for video in "${valid_videos[@]}"; do
    printf "file '%s'\n" "$video" >> "$LIST_FILE"
done

OUTPUT="$RESTORE_DIR/${camera}_${date}_${hour_dir}.${VIDEO_EXT}"

# --------------------------------------------------------------------
# Merge videos
# --------------------------------------------------------------------

MERGE_OPTS=()
if [[ "$VIDEO_EXT" == "mp4" ]]; then
    # Move the MP4 moov atom to the beginning for faster remote playback.
    MERGE_OPTS=(-movflags +faststart)
fi

ffmpeg \
    -nostdin \
    -hide_banner \
    -loglevel warning \
    -f concat \
    -safe 0 \
    -i "$LIST_FILE" \
    -c copy \
    "${MERGE_OPTS[@]}" \
    "$OUTPUT"

rm -rf "$EXTRACT_DIR"
rm -rf "$RESTORE_DIR/raw"
rm -f "$LIST_FILE"

echo
echo "Merge complete."
echo "Output:"
echo "  $OUTPUT"

if (( ${#skipped_videos[@]} > 0 )); then
    echo
    echo "Skipped corrupted videos:"
    printf '  - %s\n' "${skipped_videos[@]}"
fi
