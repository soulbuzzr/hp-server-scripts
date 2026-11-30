#!/usr/bin/env python3

import json
import logging
import os
import time
import subprocess
import re

from datetime import datetime, timedelta
from zoneinfo import ZoneInfo

from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen


# --------------------------------------------------
# Configuration
# --------------------------------------------------

BOT_TOKEN = os.environ.get("PROXY_BOT_TOKEN", "").strip()
AUTHORIZED_USER_ID = os.environ.get("AUTHORIZED_USER_ID", "").strip()

if not BOT_TOKEN:
    raise SystemExit("PROXY_BOT_TOKEN is missing")

if not AUTHORIZED_USER_ID.isdigit():
    raise SystemExit("AUTHORIZED_USER_ID is missing or invalid")

AUTHORIZED_USER_ID = int(AUTHORIZED_USER_ID)

API_URL = f"https://api.telegram.org/bot{BOT_TOKEN}"

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s %(levelname)s: %(message)s"
)


# --------------------------------------------------
# Telegram API
# --------------------------------------------------

def telegram_api(method, payload):

    request = Request(
        f"{API_URL}/{method}",
        data=json.dumps(payload).encode("utf-8"),
        headers={"Content-Type": "application/json"},
        method="POST"
    )

    try:
        with urlopen(request, timeout=40) as response:
            result = json.loads(response.read())

    except HTTPError as exc:
        raise RuntimeError(f"Telegram HTTP error: {exc.code}") from None

    except URLError:
        raise RuntimeError("Telegram connection failed") from None

    if not result.get("ok"):
        raise RuntimeError(
            result.get("description", "Unknown Telegram API error")
        )

    return result.get("result")


def send_message(chat_id, message):

    telegram_api(
        "sendMessage",
        {
            "chat_id": chat_id,
            "text": message
        }
    )


# --------------------------------------------------
# Command handlers
# --------------------------------------------------

def discard_pending_updates():

    logging.info("Discarding pending Telegram updates")

    updates = telegram_api("getUpdates", {
        "timeout": 0,
        "allowed_updates": ["message"]
    })

    while updates:

        offset = updates[-1]["update_id"] + 1

        updates = telegram_api("getUpdates", {
            "offset": offset,
            "timeout": 0,
            "allowed_updates": ["message"]
        })

    logging.info("Pending Telegram updates cleared")


def calculate_extension(days):

    if not isinstance(days, int) or not 1 <= days <= 30:
        raise ValueError("Extension must be between 1 and 30 days")

    # Read system timezone

    tz_result = subprocess.run(
        [
            "timedatectl",
            "show",
            "--property=Timezone",
            "--value"
        ],
        capture_output=True,
        text=True,
        timeout=10,
        check=True
    )

    timezone = ZoneInfo(tz_result.stdout.strip())

    # Read actual next systemd timer execution

    result = subprocess.run(
        [
            "systemctl",
            "show",
            "--property=NextElapseUSecRealtime",
            "--value",
            "immich-tunnel-restart.timer"
        ],
        capture_output=True,
        text=True,
        timeout=10,
        check=True
    )

    match = re.search(
        r"(\d{4}-\d{2}-\d{2})\s+(\d{2}:\d{2}:\d{2})",
        result.stdout
    )

    if not match:
        raise RuntimeError("Unable to determine next rotation")

    next_rotation = datetime.strptime(
        f"{match.group(1)} {match.group(2)}",
        "%Y-%m-%d %H:%M:%S"
    ).replace(tzinfo=timezone)

    # Calculate postponed execution

    proposed_rotation = next_rotation + timedelta(days=days)

    return next_rotation, proposed_rotation


def get_status():

    def run_systemctl(args):
        try:
            result = subprocess.run(
                ["systemctl"] + args,
                capture_output=True,
                text=True,
                timeout=10
            )
            return result.stdout.strip() or "unknown"

        except (subprocess.TimeoutExpired, OSError):
            return "unknown"

    # 1. Tunnel service status

    tunnel = run_systemctl([
        "is-active", "immich-tunnel.service"
    ])

    # 2. Rotation timer status

    timer = run_systemctl([
        "is-active", "immich-tunnel-restart.timer"
    ])

    # 3. Next scheduled rotation

    next_rotation = run_systemctl([
        "list-timers",
        "--no-legend",
        "--no-pager",
        "immich-tunnel-restart.timer"
    ])

    if next_rotation and next_rotation != "unknown":
        next_rotation = " ".join(next_rotation.split()[:4])
    else:
        next_rotation = "Not scheduled"

    # 4. Fetch URL from the current cloudflared process only

    latest_url = "Not found"

    main_pid = run_systemctl([
        "show",
        "--property=MainPID",
        "--value",
        "immich-tunnel.service"
    ])

    if main_pid.isdigit() and int(main_pid) > 0:

        try:
            result = subprocess.run(
                [
                    "journalctl",
                    "-u", "immich-tunnel.service",
                    f"_PID={main_pid}",
                    "--no-pager",
                    "-o", "cat"
                ],
                capture_output=True,
                text=True,
                timeout=15
            )

            urls = re.findall(
                r'https://[a-z0-9-]+\.trycloudflare\.com',
                result.stdout
            )

            if urls:
                latest_url = urls[-1]

        except (subprocess.TimeoutExpired, OSError):
            latest_url = "Fetch failed"

    return (
        "Immich Tunnel Status\n\n"
        f"Tunnel service: {tunnel}\n"
        f"Rotation timer: {timer}\n"
        f"Next rotation: {next_rotation}\n\n"
        f"Latest tunnel URL:\n{latest_url}"
    )

def handle_command(message):

    chat = message.get("chat", {})
    sender = message.get("from", {})

    # Security: private chat and authorized Telegram user only.

    if chat.get("type") != "private":
        logging.warning("Ignoring non-private message")
        return

    if sender.get("id") != AUTHORIZED_USER_ID:
        logging.warning(
            "Authorization rejected: sender_id=%r, authorized_id=%r, chat_type=%r",
            sender.get("id"),
            AUTHORIZED_USER_ID,
            chat.get("type")
        )
        return

    text = message.get("text", "").strip()

    if not text.startswith("/"):
        return

    command = text.split(maxsplit=1)[0]
    command = command.split("@", 1)[0].lower()

    if command == "/start":

        reply = (
            "Welcome to Immich Proxy Notifier!\n\n"
            "Your server management bot is ready.\n"
            "Use /help to see available commands."
        )
    
    elif command == "/status":

        reply = get_status()

    elif command == "/extend":

        parts = text.split()

        if len(parts) != 2:

            reply = (
                "Usage: /extend <days>d\n\n"
                "Examples:\n"
                "/extend 1d\n"
                "/extend 5d\n"
                "/extend 14d\n"
                "/extend 30d\n\n"
                "Maximum extension: 30 days."
            )

        else:

            match = re.fullmatch(r"(\d+)d", parts[1].lower())

            if not match:

                reply = (
                    "Invalid format.\n"
                    "Use /extend <days>d\n"
                    "Example: /extend 5d"
                )

            else:

                days = int(match.group(1))

                if not 1 <= days <= 30:

                    reply = (
                        "Invalid extension.\n"
                        "Minimum: 1 day\n"
                        "Maximum: 30 days."
                    )

                else:

                    try:

                        result = subprocess.run(
                            [
                                "sudo",
                                "-n",
                                "/usr/local/sbin/immich-tunnel-schedule",
                                "extend",
                                str(days)
                            ],
                            capture_output=True,
                            text=True,
                            timeout=30
                        )

                        if result.returncode == 0:

                            reply = result.stdout.strip()

                            logging.info(
                                "Rotation extension scheduled: %s days",
                                days
                            )

                        else:

                            error = (
                                result.stderr.strip()
                                or result.stdout.strip()
                            )

                            reply = (
                                error
                                or "Unable to schedule the extension."
                            )

                            logging.warning(
                                "Extension rejected: %s",
                                error
                            )

                    except subprocess.TimeoutExpired:

                        logging.error(
                            "Extension helper timed out"
                        )

                        reply = (
                            "Scheduling helper timed out. "
                            "Check timer status before retrying."
                        )

                    except OSError as exc:

                        logging.error(
                            "Unable to execute extension helper: %s",
                            type(exc).__name__
                        )

                        reply = (
                            "Unable to execute the scheduling helper."
                        )

    elif command == "/rotate":

        if len(text.split()) != 1:

            reply = "Usage: /rotate"

        else:

            try:

                result = subprocess.run(
                    [
                        "sudo",
                        "-n",
                        "/usr/local/sbin/immich-tunnel-schedule",
                        "rotate"
                    ],
                    capture_output=True,
                    text=True,
                    timeout=120
                )

                output = (
                    result.stdout.strip()
                    or result.stderr.strip()
                )

                if result.returncode == 0:

                    reply = output or "Tunnel rotated successfully."

                    logging.info(
                        "Manual tunnel rotation completed"
                    )

                else:

                    reply = (
                        output
                        or "Tunnel rotation failed."
                    )

                    logging.error(
                        "Tunnel rotation failed: %s",
                        result.returncode
                    )

            except subprocess.TimeoutExpired:

                logging.error(
                    "Tunnel rotation command timed out"
                )

                reply = (
                    "Rotation timed out. The tunnel restart "
                    "may still be in progress. Check /status "
                    "and service logs before retrying."
                )

            except OSError as exc:

                logging.error(
                    "Unable to execute rotation helper: %s",
                    type(exc).__name__
                )

                reply = "Unable to execute the rotation helper."

    elif command == "/help":

        reply = (
            "Immich Proxy Notifier - Commands\n\n"
            "/start - Start the bot\n"
            "/help - Show available commands\n"
            "/status - Show tunnel status and URL\n"
            "/extend <days>d - Extend rotation by 1-30 days\n"
            "/rotate - Rotate tunnel now and cancel pending extension\n\n"
        )

    else:

        reply = (
            "Unknown command.\n"
            "Use /help to see available commands."
        )

    send_message(chat["id"], reply)

    logging.info("Processed command: %s", command)


# --------------------------------------------------
# Long polling
# --------------------------------------------------

def main():

    offset = None
    
    discard_pending_updates()   

    retry_delay = 5

    logging.info("Immich Telegram listener starting")
    logging.info("Long polling enabled")

    while True:

        try:

            payload = {
                "timeout": 25,
                "allowed_updates": ["message"]
            }

            if offset is not None:
                payload["offset"] = offset

            updates = telegram_api("getUpdates", payload)

            retry_delay = 5

            for update in updates:

                try:
                    message = update.get("message")

                    if message:
                        handle_command(message)

                except Exception as exc:

                    logging.error(
                        "Failed to process update %s: %s",
                        update.get("update_id"),
                        type(exc).__name__
                    )

                    time.sleep(2)
                    break

                else:

                    offset = update["update_id"] + 1

        except KeyboardInterrupt:

            logging.info("Telegram listener stopped")
            break

        except Exception as exc:

            logging.error(
                "Polling error: %s. Retrying in %s seconds.",
                type(exc).__name__,
                retry_delay
            )

            time.sleep(retry_delay)
            retry_delay = min(retry_delay * 2, 60)


if __name__ == "__main__":
    main()
