#!/usr/bin/env bash
set -Eeuo pipefail

TARGET_IP="100.96.0.105"

echo "Waiting for Tailscale IP: $TARGET_IP"

for ((i=1; i<=60; i++)); do
    if ip -j -4 addr show dev tailscale0 2>/dev/null |
        jq -e --arg ip "$TARGET_IP" \
        '.[0].addr_info // [] | any(.local == $ip)' >/dev/null; then

        echo "Tailscale IP $TARGET_IP is assigned."
        exit 0
    fi

    sleep 2
done

echo "ERROR: Tailscale IP $TARGET_IP was not assigned within 120 seconds." >&2
exit 1