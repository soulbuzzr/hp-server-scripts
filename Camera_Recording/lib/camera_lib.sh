#!/bin/bash
set -u
set -o pipefail

# ================= RESOLVE HOME DIRECTORY =================
if [[ "$HOME" == "/root" ]]; then
  HOME="/home/hpserver"
fi

BASE_DIR="$HOME/System_Scripts/Camera_Recording"
CONF_FILE="$BASE_DIR/conf/camera.conf"
ENV_FILE="$BASE_DIR/env/camera_bot.env"

# ========== LOAD TELEGRAM ENCRYPTION PASSWORD =================
source /etc/telegram-upload/credentials/encryption-password

# ================= LOAD CONFIG =================
if [ ! -r "$CONF_FILE" ]; then
  echo "ERROR: Missing config file: $CONF_FILE" >&2
  exit 1
fi
# shellcheck source=/dev/null
source "$CONF_FILE"

# ================= LOAD ENV =================
if [ ! -r "$ENV_FILE" ]; then
  echo "ERROR: Missing env file: $ENV_FILE" >&2
  exit 1
fi
# shellcheck source=/dev/null
source "$ENV_FILE"

: "${TG_CHAT_ID:?Missing TG_CHAT_ID}"
: "${TG_MAIN_CAMERA_TOKEN:?Missing TG_MAIN_CAMERA_TOKEN}"
: "${TG_MINI_CAMERA_TOKEN:?Missing TG_MINI_CAMERA_TOKEN}"
: "${TG_CAMERA_STATUS_BOT_TOKEN:?Missing TG_CAMERA_STATUS_BOT_TOKEN}"

# ================= LOGGING =================
LOG_DIR="$HOME/Ramdisk/.logs"
LOG_FILE="$LOG_DIR/camera.log"
mkdir -p "$LOG_DIR"

log() {
  echo "$(date '+%F %T') [$1] $2" >> "$LOG_FILE"
}

# ================= DAY SUFFIX (shared) =================
day_suffix() {
  # Strip any leading zero so "01", "02", "03" match the case patterns
  # the same way "1", "2", "3" do (base-10 forced to avoid octal issues
  # with "08"/"09").
  local d=$((10#$1))
  case "$d" in
    1|21|31) echo "st" ;;
    2|22) echo "nd" ;;
    3|23) echo "rd" ;;
    *) echo "th" ;;
  esac
}

# ================= CAMERA ATTRIBUTE MAP (shared) =================
# Centralizes the main/mini -> folder name / sender-function dispatch that
# was previously duplicated with inline if/else blocks in multiple scripts.
camera_archive_root() {
  case "$1" in
    main) echo "Main-camera" ;;
    mini) echo "Mini-camera" ;;
    *) log "LIB" "Unknown camera type: $1"; return 1 ;;
  esac
}



# ================= TELEGRAM CORE =================
TG_API_BASE="https://api.telegram.org/bot"

cam_tg_api() {
  local token="$1"
  local method="$2"
  shift 2
  [ -n "$token" ] || return 1

  curl -s -X POST "${TG_API_BASE}${token}/${method}" "$@"
}

# ================= TELEGRAM STATUS =================
# Every script only writes its message to this queue on the RAMDISK (no disk
# writes, but pending messages are lost on reboot). The recorders run a
# background sender, and a message is deleted only after HTTP 200.
NOTIFY_QUEUE="$LOG_DIR/notify-queue"
NOTIFY_SEQ=0
NOTIFY_RETRY_SECONDS="${NOTIFY_RETRY_SECONDS:-15}"
NOTIFY_AUTH_RETRY_SECONDS="${NOTIFY_AUTH_RETRY_SECONDS:-300}"

# Sends one message. Prints the response body, then the HTTP status on the
# last line ("000" = network failure).
# Plain text: a "_" or "*" in an error message can't make Telegram reject it.
cam_status_post() {
  cam_tg_api "$TG_CAMERA_STATUS_BOT_TOKEN" sendMessage \
    --data-urlencode "chat_id=$TG_CHAT_ID" \
    --data-urlencode "text=$1" \
    --data-urlencode "disable_web_page_preview=true" \
    --connect-timeout 5 --max-time 15 \
    -w '\n%{http_code}' 2>/dev/null
}

cam_status_send() {
  local text name

  # Stamp the event time, since delivery may be late.
  printf -v text '[%(%F %T)T] %s' -1 "$1"
  NOTIFY_SEQ=$(( NOTIFY_SEQ + 1 ))
  printf -v name '%(%s)T-%s-%06d' -1 "$BASHPID" "$NOTIFY_SEQ"

  # Rename = the sender never reads a half-written file.
  mkdir -p "$NOTIFY_QUEUE" &&
    printf '%s' "$text" > "$NOTIFY_QUEUE/.$name" &&
    mv -f "$NOTIFY_QUEUE/.$name" "$NOTIFY_QUEUE/$name.msg" && return 0
  rm -f "$NOTIFY_QUEUE/.$name"

  # Cannot queue (ramdisk full or unwritable): retry from memory in the
  # background until Telegram accepts it. Lost only if this service stops.
  echo "Cannot queue alert, retrying from memory: $text" >&2    # journal copy
  log "NOTIFY" "cannot queue, retrying from memory: $text"
  (
    until response=$(cam_status_post "$text"); [ "${response##*$'\n'}" = 200 ]; do
      sleep "$NOTIFY_RETRY_SECONDS"
    done
  ) &
}

# Background loop: delivers oldest first. Only one sender works at a time.
notify_sender() {
  local parent="$1" code f response wait_s
  local -a queued

  shopt -s nullglob
  exec 9>"$NOTIFY_QUEUE/.lock"
  until flock -w 5 9; do
    kill -0 "$parent" 2>/dev/null || return
  done

  while kill -0 "$parent" 2>/dev/null; do
    queued=("$NOTIFY_QUEUE"/*.msg)
    wait_s=1

    for f in "${queued[@]}"; do
      response=$(cam_status_post "$(cat "$f")")
      code=${response##*$'\n'}
      case "$code" in
        200) rm -f "$f"; continue ;;
        400) # Only this message is refused: keep it, carry on with the rest.
             log "NOTIFY" "HTTP 400, keeping and retrying: $f"
             wait_s=$NOTIFY_RETRY_SECONDS
             continue ;;
        401|403|404)
             log "NOTIFY" "HTTP $code: check bot token and chat ID, then restart"
             wait_s=$NOTIFY_AUTH_RETRY_SECONDS ;;
        429) wait_s=$(jq -r '.parameters.retry_after // empty' <<< "${response%$'\n'*}" 2>/dev/null)
             [[ "$wait_s" =~ ^[0-9]+$ ]] || wait_s=$NOTIFY_RETRY_SECONDS
             log "NOTIFY" "rate limited, retrying in ${wait_s}s" ;;
        *)   log "NOTIFY" "send failed (HTTP ${code:-000}), will retry"
             wait_s=$NOTIFY_RETRY_SECONDS ;;
      esac
      break
    done

    sleep "$wait_s" 9>&-
  done
}

# ================= TELEGRAM FILE =================
cam_tg_send_file_common() {
  local token="$1"
  local file="$2"
  local caption="$3"

  cam_tg_api "$token" sendDocument \
    -F "chat_id=$TG_CHAT_ID" \
    -F "caption=$caption" \
    -F document=@"$file"
}

cam_main_send_file() { cam_tg_send_file_common "$TG_MAIN_CAMERA_TOKEN" "$1" "$2"; }
cam_mini_send_file() { cam_tg_send_file_common "$TG_MINI_CAMERA_TOKEN" "$1" "$2"; }

# Dispatcher so callers don't need their own main/mini if/else.
cam_send_file() {
  local camera="$1" file="$2" caption="$3"
  case "$camera" in
    main) cam_main_send_file "$file" "$caption" ;;
    mini) cam_mini_send_file "$file" "$caption" ;;
    *) log "LIB" "Unknown camera type: $camera"; return 1 ;;
  esac
}

# ================= NETWORK =================
internet_up() {
  ping -c1 -W1 8.8.8.8 >/dev/null 2>&1
}

wait_for_network() {
  local tag="${1:-NET}"
  until internet_up; do
    log "$tag" "Waiting for internet..."
    sleep 5
  done
}

# ================= CAMERA DISCOVERY =================

# ----- DISCOVER RTSP DEVICES USING NMAP -----
discover_rtsp_devices() {
    local output

    log "DISCOVERY" "Scanning $SUBNET for RTSP port $RTSP_PORT"

    output=$(timeout 60 nmap -n -sT -p "$RTSP_PORT" --open -oG - "$SUBNET" 2>/dev/null) || {
        log "DISCOVERY" "Nmap scan failed"
        return 1
    }

    awk -v port="$RTSP_PORT" '
        $1 == "Host:" {
            for (i = 1; i <= NF; i++) {
                if ($i == "Ports:") {
                    for (j = i + 1; j <= NF; j++) {
                        count = split($j, entries, ",")
                        for (k = 1; k <= count; k++) {
                            if (index(entries[k], port "/open/tcp/") == 1) {
                                print $2
                                next
                            }
                        }
                    }
                }
            }
        }
    ' <<< "$output" | sort -Vu
}

# ----- IDENTIFY CAMERA STREAM -----
identify_camera_stream() {
  local ip="$1"
  local camera="$2"
  local stream_info

  # timeout: ffprobe can hang forever on a half-dead camera
  stream_info=$(timeout 10 ffprobe -v error \
    -rtsp_transport tcp \
    -timeout "$RTSP_TIMEOUT" \
    -show_entries stream=codec_type,codec_name,width,height \
    -of json \
    "rtsp://${ip}:${RTSP_PORT}${CAMERA_RTSP_PATH}" 2>/dev/null) || return 1

  case "$camera" in
    main)
      jq -e '
        [.streams[] |
          select(
            .codec_type == "video" and
            .codec_name == "hevc" and
            .width == 2304 and
            .height == 2592
          )
        ] | length == 1
      ' <<< "$stream_info" >/dev/null
      ;;

    mini)
      jq -e '
        [.streams[] |
          select(
            .codec_type == "video" and
            .codec_name == "h264" and
            .width == 1280 and
            .height == 720
          )
        ] | length == 1
      ' <<< "$stream_info" >/dev/null
      ;;

    *)
      return 1
      ;;
  esac
}


# ----- GET CAMERA IP BY STREAM SIGNATURE -----
get_ip_from_camera_type() {
  local camera="$1"
  local ip
  local -a candidates=()
  local -a matches=()

  local candidate_output

  candidate_output=$(discover_rtsp_devices) || return 2

  if [[ -n "$candidate_output" ]]; then
      mapfile -t candidates <<< "$candidate_output"
  fi
    if ((${#candidates[@]} == 0)); then
      log "DISCOVERY" "No RTSP devices found"
      return 1
    fi

  log "DISCOVERY" "RTSP candidates: ${candidates[*]}"

  for ip in "${candidates[@]}"; do
    if identify_camera_stream "$ip" "$camera"; then
      matches+=("$ip")
      log "DISCOVERY" "$camera camera identified at $ip"
    fi
  done

  if ((${#matches[@]} == 1)); then
    echo "${matches[0]}"
    return 0
  fi

  if ((${#matches[@]} > 1)); then
    log "DISCOVERY" "Multiple $camera camera matches: ${matches[*]}"
    return 2
  else
    log "DISCOVERY" "No matching stream found for $camera"
  fi

  return 1
}


# ----- BUILD RTSP URL -----
build_rtsp_url() {
  local cam="$1"
  local ip

  case "$cam" in
    main|mini) ;;
    *)
      log "LIB" "Unknown camera type: $cam"
      return 1
      ;;
  esac

  ip=$(get_ip_from_camera_type "$cam") || return

  printf 'rtsp://%s:%s%s\n' \
    "$ip" "$RTSP_PORT" "$CAMERA_RTSP_PATH"
}

# ================= FILE EXTENSION =================
file_extension() {
  case "$1" in
    main) echo "$MAIN_CAMERA_FILE_EXTENSION" ;;
    mini) echo "$MINI_CAMERA_FILE_EXTENSION" ;;
    *) return 1 ;;
  esac
}

# ================= CAMERA HEALTH SETTINGS =================
# Override any of these in camera.conf (all values in seconds).
OFFLINE_AFTER_SECONDS="${OFFLINE_AFTER_SECONDS:-60}"   # camera unreachable this long  -> "offline" alert
STALL_SECONDS="${STALL_SECONDS:-60}"                   # no recording progress this long -> "degraded" alert
RECOVERY_SECONDS="${RECOVERY_SECONDS:-30}"             # healthy this long              -> "online" alert
WATCH_INTERVAL="${WATCH_INTERVAL:-5}"                  # how often the watchdog checks
RESTART_DELAY="${RESTART_DELAY:-5}"                    # pause before restarting the recorder
REPEAT_ALERT_SECONDS="${REPEAT_ALERT_SECONDS:-300}"    # re-send the alert this often while NOT online

STARTUP_GRACE_SECONDS="${STARTUP_GRACE_SECONDS:-90}"   # time allowed for the first video/output
ALERT_MIN_GAP="${ALERT_MIN_GAP:-60}"                   # quiet time between two different fault alerts

# ================= CAMERA HEALTH STATE =================
# We only send an alert when the state CHANGES, so a camera that stays down
# does not spam Telegram on every restart.
#   starting  recorder just launched, not yet proven to be recording
#   online    recording normally (video AND recording output moving for RECOVERY_SECONDS)
#   offline   camera cannot be reached on the network
#   degraded  camera connects but no video is being recorded
#   ended     ffmpeg quit by itself with code 0 (the stream just ended)
#   failed    ffmpeg quit by itself with an error
#   unknown   the camera search itself failed, so its status is not known
declare -A CAM_STATE=()
declare -A UNREACHABLE_SINCE=()    # camera -> time it first became unreachable
declare -A DISCOVERY_FAILED_SINCE=()  # camera -> time the search started failing
declare -A STATE_SINCE=()          # camera -> time the fault (or healthy spell) began
declare -A LAST_ALERT_TIME=()      # camera -> time of the last alert we sent
declare -A LAST_ALERT_TEXT=()      # camera -> text of the last alert we sent

# Set by cam_record_common after every attempt:
RECORD_RESULT=""        # unreachable | discovery_error | stalled | exited
STALL_INFO=""           # e.g. "video packets frozen for 70s"
FFMPEG_EXIT_CODE=0
RUN_WAS_HEALTHY=0       # 1 if this run recorded fine for RECOVERY_SECONDS

# Small files holding "the time of the last sign of life" of the current run.
VIDEO_FILE=""           # last time a VIDEO packet arrived
OUTPUT_FILE=""          # last time the recording output moved forward

# Seconds since the server booted. All watchdog timing uses THIS, not the
# wall clock: if NTP jumps the clock (your RTC battery is dead, so that
# happens after every reboot) a wall-clock watchdog would see a fake
# "frozen for 7200s". Uptime never jumps. (Human-readable times in the
# Telegram texts still use `date`.)
now() {
  local up
  read -r up _ < /proc/uptime
  echo "${up%.*}"
}

cam_set_state() {
  local camera="$1" new_state="$2" message="$3"

  # Same state as before: no new alert here (cam_remind repeats it on a timer).
  local old_state="${CAM_STATE[$camera]:-}"
  [ "$old_state" = "$new_state" ] && return 0

  CAM_STATE[$camera]="$new_state"
  LAST_ALERT_TEXT[$camera]="$message"

  # One fault changing into another: keep the fault's start time, and don't
  # alert again right away. cam_remind sends the latest text later.
  case "$old_state" in
    ""|starting|online) STATE_SINCE[$camera]=$(now) ;;
    *)
      if [ "$new_state" != online ]; then
        if (( $(now) - ${LAST_ALERT_TIME[$camera]:-0} < ALERT_MIN_GAP )); then
          log "STATE-$camera" "now $new_state (alert held back)"
          return 0
        fi
      fi ;;
  esac
  LAST_ALERT_TIME[$camera]=$(now)
  log "STATE-$camera" "now $new_state"
  cam_status_send "$message"
}

# While a camera is NOT online, repeat the alert every REPEAT_ALERT_SECONDS
# so a problem can never go quiet. Stops by itself once the state is online.
cam_remind() {
  local camera="$1" bad_for

  [ "${CAM_STATE[$camera]:-online}" = "online" ] && return 0
  (( $(now) - ${LAST_ALERT_TIME[$camera]:-0} < REPEAT_ALERT_SECONDS )) && return 0

  bad_for=$(( $(now) - STATE_SINCE[$camera] ))
  LAST_ALERT_TIME[$camera]=$(now)
  log "STATE-$camera" "reminder: still ${CAM_STATE[$camera]} for ${bad_for}s"
  cam_status_send "🔁 STILL NOT WORKING (${CAM_STATE[$camera]}, ${bad_for}s so far): ${LAST_ALERT_TEXT[$camera]}"
}

# ================= PROGRESS TRACKERS =================
# ffmpeg feeds these two small loops while it records. Each loop saves the
# current time every time it sees real progress.

# Save the current time in file $1. It is written to a temp file and then
# renamed, so the watchdog can never read a half-written (empty) file.
# (A plain "> file" empties the file first, and a read in that instant looks
# like "no activity ever" -> a false "frozen" alarm.)
save_time() {
  local file="$1"
  now > "$file.tmp" && mv -f "$file.tmp" "$file" && return 0

  # Log once a minute at most; stderr reaches the journal if the disk is full.
  if (( SECONDS >= ${SAVE_ERROR_NEXT:-0} )); then
    SAVE_ERROR_NEXT=$(( SECONDS + 60 ))
    echo "Cannot write progress file: $file" >&2
    log "WATCHDOG" "Cannot write progress file: $file"
  fi
  return 1
}

# Reads ffmpeg's "-progress" output. ffmpeg prints out_time_us every second
# and REPEATS the same value while stuck, so only a CHANGED value counts.
track_recording_output() {
  local file="$1" key value last=""

  while IFS='=' read -r key value; do
    [[ "$key" == "out_time_us" && "$value" =~ ^-?[0-9]+$ ]] || continue
    [ "$value" = "$last" ] && continue
    last="$value"
    save_time "$file"
  done
}

# Reads a list with one line per VIDEO packet (lines starting with # are the
# header and are skipped). Audio is not in this list, so audio cannot hide a
# dead video stream. Saves the time at most once per second (a camera sends
# ~30 packets a second; once a second is plenty and much cheaper).
track_video_packets() {
  local file="$1" line this_second last_second=""

  while read -r line; do
    [[ "$line" == \#* ]] && continue
    read -r this_second _ < /proc/uptime      # same clock as now(), without a subprocess
    this_second=${this_second%.*}
    [ "$this_second" = "$last_second" ] && continue
    last_second="$this_second"
    save_time "$file"
  done
}

# How many seconds since the last sign of life saved in file $1.
# Before the first sign of life we count from $2 (when ffmpeg started).
seconds_since_activity() {
  local file="$1" started="$2" last

  last=$(cat "$file" 2>/dev/null)
  last=${last:-0}
  (( last < started )) && last=$started

  echo $(( $(now) - last ))
}

# True only while $1 is still a running child of THIS shell, so a PID reused
# by another process is not mistaken for our ffmpeg.
child_running() {
  local running
  running=$'\n'$(jobs -pr)$'\n'
  [[ "$running" == *$'\n'"$1"$'\n'* ]]
}

stop_ffmpeg() {
  local pid="$1" i

  child_running "$pid" && kill "$pid" 2>/dev/null
  for (( i = 0; i < 10; i++ )); do
    child_running "$pid" || break
    sleep 1
  done
  if child_running "$pid"; then
    log "WATCHDOG" "ffmpeg $pid ignored SIGTERM, sending SIGKILL"
    kill -9 "$pid" 2>/dev/null
  fi
  wait "$pid" 2>/dev/null
}

# "name size" of the newest non-empty recording written since this run started
# (newer than RUN_MARKER). The watchdog looks for this to CHANGE.
recording_signature() {
    local camera="$1"

    find "$OUTPUT_DIR/$camera" \
        -type f \
        -name "*.$(file_extension "$camera")" \
        -size +0c \
        -newer "$RUN_MARKER" \
        -printf '%T@ %p %s\n' 2>/dev/null |
        sort -n |
        tail -n1
}

# ================= WATCHDOG =================
# Watches one running ffmpeg. Returns when ffmpeg is gone (it quit, or we
# killed it because it was stuck) and sets RECORD_RESULT.
watch_ffmpeg() {
  local camera="$1" pid="$2"
  local started healthy_since="" video_age output_age limit
  local signature last_signature="" disk_time disk_age disk_grown=0
  local fresh=$(( WATCH_INTERVAL * 2 ))   # "recent" = seen within the last 2 checks

  started=$(now)
  disk_time=$started

  while child_running "$pid"; do
    sleep "$WATCH_INTERVAL"
    cam_remind "$camera"

    video_age=$(seconds_since_activity "$VIDEO_FILE" "$started")
    output_age=$(seconds_since_activity "$OUTPUT_FILE" "$started")

    # --- Stuck? ---
    # The file must GROW. The first size seen is only the baseline.
    signature=$(recording_signature "$camera")
    if [[ -n "$signature" && "$signature" != "$last_signature" ]]; then
      if [[ -n "$last_signature" ]]; then
        disk_grown=1
        disk_time=$(now)
      fi
      last_signature=$signature
    fi
    disk_age=$(( $(now) - disk_time ))

    # Until all three have shown a first sign of life, allow the startup grace.
    limit=$STALL_SECONDS
    [[ -s "$VIDEO_FILE" && -s "$OUTPUT_FILE" ]] && (( disk_grown )) || limit=$STARTUP_GRACE_SECONDS

    if (( video_age > limit )); then
      STALL_INFO="video packets frozen for ${video_age}s"
    elif (( output_age > limit )); then
      STALL_INFO="recording output frozen for ${output_age}s"
    elif (( disk_age > limit )); then
      STALL_INFO="recording file not growing for ${disk_age}s"
    else
      STALL_INFO=""
    fi

    if [ -n "$STALL_INFO" ]; then
      log "REC-$camera" "$STALL_INFO; killing ffmpeg"
      stop_ffmpeg "$pid"
      RECORD_RESULT="stalled"
      return
    fi

    # --- Recording fine? Only call it "online" after RECOVERY_SECONDS in a row. ---
    # ffmpeg writes the file in blocks, so allow it a longer gap than packets.
    if (( video_age <= fresh && output_age <= fresh &&
          disk_grown && disk_age <= RECOVERY_SECONDS )); then
      healthy_since=${healthy_since:-$(now)}

      if (( $(now) - healthy_since >= RECOVERY_SECONDS )); then
        RUN_WAS_HEALTHY=1
        cam_set_state "$camera" online \
          "🟢 ${camera^} camera online: recording confirmed at $(date '+%F %T')"
      fi
    else
      healthy_since=""    # a gap: start counting again
    fi
  done

  # ffmpeg ended on its own
  wait "$pid"
  FFMPEG_EXIT_CODE=$?
  log "REC-$camera" "ffmpeg exited by itself (code $FFMPEG_EXIT_CODE)"
  RECORD_RESULT="exited"
}

# ================= CAMERA RECORD (COMMON) =================
# One recording attempt. Sets RECORD_RESULT when it ends.
cam_record_common() {
  local camera="$1"
  local rtsp_url ext rc

  RUN_WAS_HEALTHY=0

  # ----- Can we find the camera? -----
  rtsp_url=$(build_rtsp_url "$camera")
  rc=$?
  if (( rc == 2 )); then
    unset "UNREACHABLE_SINCE[$camera]"
    DISCOVERY_FAILED_SINCE[$camera]="${DISCOVERY_FAILED_SINCE[$camera]:-$(now)}"
    RECORD_RESULT="discovery_error"
    return
  fi
  unset "DISCOVERY_FAILED_SINCE[$camera]"
  if (( rc != 0 )); then
    UNREACHABLE_SINCE[$camera]="${UNREACHABLE_SINCE[$camera]:-$(now)}"
    RECORD_RESULT="unreachable"
    return
  fi
  unset "UNREACHABLE_SINCE[$camera]"

  ext=$(file_extension "$camera") || { RECORD_RESULT="exited"; return; }
  mkdir -p "$OUTPUT_DIR/$camera"

  log "REC-$camera" "Starting continuous segmented recording"

  # ----- Codec selection -----
  # Mini must re-encode audio: copying its AAC into MKV writes an empty file.
  local -a codec_opts=(-c copy) movflags_opts
  [ "$camera" = "mini" ] && codec_opts=(-c:v copy -c:a aac -b:a 64k)

  # ----- MP4 specific flags -----
  if [ "$ext" = "mp4" ]; then
    movflags_opts=(-movflags +faststart)
  else
    movflags_opts=()
  fi

  # ----- Progress files for the watchdog (reset for every run) -----
  VIDEO_FILE="$LOG_DIR/.progress-$camera.video"
  OUTPUT_FILE="$LOG_DIR/.progress-$camera.output"
  : > "$VIDEO_FILE"
  : > "$OUTPUT_FILE"
  RUN_MARKER="$LOG_DIR/.run-$camera"
  rm -f "$RUN_MARKER"
  : > "$RUN_MARKER"

  # ----- Start FFmpeg in the background so the watchdog can supervise it -----
  # Output 1 (stdout)  : -progress report -> track_recording_output
  # Output 2 (fd 3)    : video-only packet list -> track_video_packets
  # The real recording is the segment output, unchanged.
  ffmpeg -nostdin -loglevel error \
    -rtsp_transport tcp \
    -timeout "$RTSP_TIMEOUT" \
    -fflags +genpts \
    -use_wallclock_as_timestamps 1 \
    -i "$rtsp_url" \
    "${codec_opts[@]}" \
    -f segment \
    -segment_time "$SEGMENT_DURATION" \
    -segment_atclocktime 1 \
    -reset_timestamps 1 \
    -strftime 1 \
    "${movflags_opts[@]}" \
    -stats_period 1 -progress pipe:1 \
    "$OUTPUT_DIR/$camera/%Y-%m/%d/%H/${camera}_%Y-%m-%d_%H-%M-%S.${ext}" \
    -map 0:v:0 -c copy -flush_packets 1 -f framecrc pipe:3 \
    > >(track_recording_output "$OUTPUT_FILE") \
    3> >(track_video_packets "$VIDEO_FILE") &

  watch_ffmpeg "$camera" "$!"
}

# ================= ALERT FOR THE RESULT OF ONE ATTEMPT =================
report_result() {
  local camera="$1" down_for

  case "$RECORD_RESULT" in
    unreachable)
      # Only call it offline after a sustained outage, not one failed scan.
      down_for=$(( $(now) - UNREACHABLE_SINCE[$camera] ))
      if (( down_for >= OFFLINE_AFTER_SECONDS )); then
        cam_set_state "$camera" offline \
          "🔴 ${camera^} camera offline: cannot be reached for ${down_for}s"
      fi
      ;;
    discovery_error)
      down_for=$(( $(now) - DISCOVERY_FAILED_SINCE[$camera] ))
      if (( down_for >= OFFLINE_AFTER_SECONDS )); then
        cam_set_state "$camera" unknown \
          "⚠️ ${camera^} camera not recording: search has been failing for ${down_for}s (see camera.log)"
      fi
      ;;
    stalled)
      cam_set_state "$camera" degraded \
        "🟠 ${camera^} camera stream degraded: ${STALL_INFO}, restarting recorder"
      ;;
    *)
      if (( FFMPEG_EXIT_CODE == 0 )); then
        cam_set_state "$camera" ended \
          "🟡 ${camera^} camera stream ended unexpectedly (ffmpeg code 0), restarting recorder"
      else
        cam_set_state "$camera" failed \
          "❌ ${camera^} camera recorder failure: ffmpeg error (code ${FFMPEG_EXIT_CODE}), restarting recorder"
      fi
      ;;
  esac
}

# ================= RECORDER LOOP (shared) =================
# Both main_camera_recorder.sh and mini_camera_recorder.sh reduce to a
# single call into this function.
run_camera_recorder() {
  local camera="$1"       # main | mini
  local log_tag="$2"      # e.g. MAIN_CAMERA
  local emoji="${3:-🎥}"

  # No internet wait here: recording only needs the LAN. Alerts queue up
  # until Telegram is reachable.
  mkdir -p "$NOTIFY_QUEUE"
  # Carry over anything left in the earlier queue locations.
  mv "$BASE_DIR/notify-queue"/*.msg "$LOG_DIR/.notify-$camera"/*.msg \
    "$NOTIFY_QUEUE"/ 2>/dev/null
  notify_sender "$$" &

  log "$log_tag" "Starting recording...."
  # NOT online yet: "online" is announced only after video and recording
  # output have both been moving for RECOVERY_SECONDS (see watch_ffmpeg).
  cam_set_state "$camera" starting \
    "${emoji} ${camera^} camera recorder starting at $(date '+%F %T')"

  while true; do
    cam_record_common "$camera"
    report_result "$camera"
    cam_remind "$camera"
    sleep "$RESTART_DELAY"
  done
}

# ================= CAPTION HELPER =================
format_caption() {
  local file="$1"

  # Extract datetime from filename
  dt=$(basename "$file" | grep -o '[0-9]\{4\}-[0-9]\{2\}-[0-9]\{2\}_[0-9-]\{8\}')
  dt="${dt//_/ }"
  dt="${dt//-/ }"

  read -r Y M D H Min S <<< "$dt"

  suffix=$(day_suffix "$D")
  month=$(date -d "$Y-$M-$D" +"%b")

  echo "${D}${suffix} ${month} ${Y} ${H}:${Min}"
}