#!/usr/bin/env bash
set -euo pipefail

# --- pull secrets/config from the systemd EnvironmentFile ---
# PROXY_BOT_TOKEN, CHAT_ID, IMMICH_HOST, IMMICH_API_KEY expected in immich_bots.env

source /home/hpserver/System_Scripts/Immich/env/immich_bots.env

send_tg() {
    curl -fsS "https://api.telegram.org/bot${PROXY_BOT_TOKEN}/sendMessage" \
         -d chat_id="${CHAT_ID}" \
         --data-urlencode text="$1" \
         >/dev/null
}


# 1. Extract fresh tunnel URL from the CURRENT cloudflared process only.
#    Initial attempt + 3 retries, 90 seconds per attempt.

main_pid=$(systemctl show \
    --property=MainPID \
    --value immich-tunnel.service)

if [[ ! "$main_pid" =~ ^[0-9]+$ ]] || (( main_pid == 0 )); then
    send_tg "⚠ Immich tunnel process PID unavailable — config NOT updated"
    exit 1
fi

echo "Discovering URL from cloudflared PID: $main_pid"

MAX_ATTEMPTS=4
ATTEMPT_TIMEOUT=90
RETRY_DELAY=5

url=""

for ((attempt=1; attempt<=MAX_ATTEMPTS; attempt++)); do

    echo "Tunnel URL discovery: attempt ${attempt}/${MAX_ATTEMPTS}"

    deadline=$((SECONDS + ATTEMPT_TIMEOUT))

    while (( SECONDS < deadline )); do
        url=$(journalctl -u immich-tunnel.service _PID="$main_pid" --no-pager -o cat |
            grep -oE 'https://[a-z0-9-]+\.trycloudflare\.com' | tail -1) || true
        [[ -n "$url" ]] && break
        sleep 2
    done

    if [[ -n "$url" ]]; then
        echo "Current tunnel URL discovered: $url"
        break
    fi

    echo "Attempt ${attempt} failed: current process URL not found."

    if (( attempt < MAX_ATTEMPTS )); then
        echo "Retrying in ${RETRY_DELAY} seconds..."
        sleep "$RETRY_DELAY"
    fi

done

if [[ -z "$url" ]]; then
    send_tg "⚠ Immich tunnel restarted but no URL found after 4 attempts — config NOT updated"
    exit 1
fi

# 2. Wait for the immich_server container to report healthy
#    (on boot, docker.service and the tunnel come up long before the app does)
ready_deadline=$((SECONDS + 180))
immich_up=false
while (( SECONDS < ready_deadline )); do
    status=$(docker inspect --format='{{.State.Health.Status}}' immich_server 2>/dev/null || echo "missing")
    if [[ "$status" == "healthy" ]]; then
        immich_up=true
        break
    fi
    sleep 5
done

if ! $immich_up; then
    send_tg "⚠ New tunnel URL ${url} but immich_server never became healthy — config NOT updated"
    exit 1
fi

# 3. Push the new URL into Immich's externalDomain via the API
#    (GET full config, patch just externalDomain, PUT the whole thing back —
#    Immich's PUT replaces the entire config, so a partial body would nuke everything else)
tmp_config=$(mktemp)
trap 'rm -f "$tmp_config"' EXIT

if ! curl -fsS "${IMMICH_HOST}/api/admin/config" \
        -H "Accept: application/json" \
        -H "x-api-key: ${IMMICH_API_KEY}" > "$tmp_config"; then
    send_tg "⚠ New tunnel URL ${url} but failed to GET Immich config"
    exit 1
fi

updated_config=$(jq --arg d "$url" '.server.externalDomain = $d' "$tmp_config")

if ! curl -fsS -X PUT "${IMMICH_HOST}/api/admin/config" \
        -H "Content-Type: application/json" \
        -H "x-api-key: ${IMMICH_API_KEY}" \
        -d "$updated_config" > /dev/null; then
    send_tg "⚠ New tunnel URL ${url} but PUT to Immich config failed"
    exit 1
fi

# Verify that Immich saved the new externalDomain

saved_domain=$(curl -fsS "${IMMICH_HOST}/api/admin/config" \
    -H "Accept: application/json" \
    -H "x-api-key: ${IMMICH_API_KEY}" |
    jq -r '.server.externalDomain')

if [[ "$saved_domain" != "$url" ]]; then
    send_tg "⚠ Tunnel URL ${url} but Immich externalDomain verification failed. Found: ${saved_domain}"
    exit 1
fi

echo "Verified Immich externalDomain: $saved_domain"

# 4. Verify public Cloudflare URL reaches IPP

public_health_url="${url}/share/healthcheck"
public_ipp_ok=false
deadline=$((SECONDS + 90))

echo "Checking public IPP endpoint: $public_health_url"

while (( SECONDS < deadline )); do

    response=$(curl -fsS \
        --connect-timeout 5 \
        --max-time 10 \
        "$public_health_url" 2>/dev/null) || response=""

    if [[ "$response" == "ok" ]]; then
        public_ipp_ok=true
        break
    fi

    echo "Public IPP not ready; retrying in 3 seconds..."
    sleep 3
done

if ! $public_ipp_ok; then
    send_tg "⚠ Cloudflare URL ${url} updated, but Immich Public Proxy health check failed."
    exit 1
fi

echo "Public Cloudflare -> IPP health check successful."

# 5. Success notification
send_tg "🔗 Immich tunnel rotated + config updated: ${url}"