# HP Server Scripts

A collection of **Linux server automation scripts, systemd unit files, and configuration snippets** maintained for a self-hosted HP server / homelab environment.

The repository brings together operational tooling for camera recording and archival, system-health monitoring, Immich maintenance, and day-to-day server administration. Most components are intended to be adapted to the paths, hardware, services, and network configuration of the machine on which they run.

> **Note:** This is a personal, environment-specific collection rather than a one-command installer or a fully packaged application. Review each script and service before deploying it.

## Contents

- [Repository layout](#repository-layout)
- [Getting started](#getting-started)
- [Running scripts](#running-scripts)
- [Systemd service files](#systemd-service-files)
- [Scheduled jobs](#scheduled-jobs)
- [Telegram notifications](#telegram-notifications)
- [Camera streaming from Android](#camera-streaming-from-android)
- [Security and operational notes](#security-and-operational-notes)
- [Contributing](#contributing)

## Repository layout

| Path | Purpose |
|---|---|
| [`Camera_Recording/`](Camera_Recording/) | Camera recording and related automation. Review the scripts and configuration in this directory for the recording workflow. |
| [`Cloud_Camera_Restore/`](Cloud_Camera_Restore/) | Tools and scripts related to restoring camera recordings from cloud/archive storage. |
| [`Immich/maintenance/`](Immich/maintenance/) | Maintenance utilities for the self-hosted Immich deployment. |
| [`System_Health_Monitor/`](System_Health_Monitor/) | System monitoring and alerting scripts, including Telegram-based health notifications. |
| [`README-android-rtsp-camera.md`](README-android-rtsp-camera.md) | Guide for opening the server's RTSP camera streams from Android over Tailscale. |
| [`bing_downloader.sh`](bing_downloader.sh) | Bing image downloader utility. |
| [`spotlight_downloader.sh`](spotlight_downloader.sh) | Windows Spotlight image downloader utility. |
| [`disable-hdd-spindown.sh`](disable-hdd-spindown.sh) | Helper script for disabling HDD spindown. |

### System and service configuration

The repository also includes standalone service units and configuration files for selected server functions:

| File | Purpose |
|---|---|
| [`Camera Recording Service tree flow.service`](./Camera%20Recording%20Service%20tree%20flow.service) | Camera recording service definition. |
| [`Camera live stream tailscale proxy.service`](./Camera%20live%20stream%20tailscale%20proxy.service) | Tailscale-facing camera live-stream proxy service. |
| [`Custom CPU frequency governor.service`](./Custom%20CPU%20frequency%20governor.service) | Applies a custom CPU frequency governor configuration. |
| [`Disable CPU Boost at boot.service`](./Disable%20CPU%20Boost%20at%20boot.service) | Disables CPU boost during startup. |
| [`Disable hdd spindown.service`](./Disable%20hdd%20spindown.service) | Applies HDD spindown settings. |
| [`Immich Net Speed Limiter.service`](./Immich%20Net%20Speed%20Limiter.service) | Network speed-limiting service for Immich-related traffic. |
| [`Immich Public Proxy.sevice`](./Immich%20Public%20Proxy.sevice) | Immich public-proxy service definition. |
| [`Immich Tunnel Proxy Service.service`](./Immich%20Tunnel%20Proxy%20Service.service) | Immich tunnel-proxy service definition. |
| [`Immich Update Notifier.service`](./Immich%20Update%20Notifier.service) | Immich update notification service. |
| [`Start Ramdisk at boot.service`](./Start%20Ramdisk%20at%20boot.service) | Creates or starts the configured RAM disk at boot. |
| [`Start whole docker after Tailscale IP assignment.service`](./Start%20whole%20docker%20after%20Tailscale%20IP%20assignment.service) | Starts Docker workloads after Tailscale IP assignment. |
| [`Startup light server monitoring.service`](./Startup%20light%20server%20monitoring.service) | Starts lightweight server monitoring during startup. |
| [`System Health Alert Service.service`](./System%20Health%20Alert%20Service.service) | System-health alert service definition. |
| [`Fix unattended upgrades restarting camera recorders.conf`](./Fix%20unattended%20upgrades%20restarting%20camera%20recorders.conf) | Configuration related to unattended-upgrade handling for camera recorder services. |
| [`Install immich tunnel modification .conf`](./Install%20immich%20tunnel%20modification%20.conf) | Configuration snippet for the Immich tunnel setup. |
| [`Camera Recording Service tree flow.requirements`](./Camera%20Recording%20Service%20tree%20flow.requirements) | Additional requirements and credential setup notes for the camera recording service. |

The directory and file names above reflect the current repository layout. Some names contain spaces or legacy spelling; preserve the exact paths when opening them, and use valid systemd unit names when installing or renaming unit files.

## Getting started

### 1. Clone the repository

```bash
git clone https://github.com/soulbuzzr/hp-server-scripts.git
cd hp-server-scripts
```

### 2. Inspect the component you need

Start with the relevant directory or service file. Before running anything, check:

- absolute paths and usernames;
- disk, mount-point, and device names;
- IP addresses, ports, and Tailscale assumptions;
- environment files and other required credentials;
- commands, packages, and services expected by the script.

### 3. Make a script executable

For a shell script that you intend to run:

```bash
chmod +x path/to/script.sh
```

Run it manually as the intended service user first. Use `sudo` only when the script needs elevated privileges.

## Running scripts

These scripts are not all managed in the same way. Depending on the component, they may be run manually, through a user or system cron job, or as a systemd service.

For a script that uses a Python virtual environment, activate the environment specified by that component before running it. For scripts that depend on system utilities, install and verify those utilities on the target host first.

## Systemd service files

The root of this repository contains service-unit examples for camera recording, CPU settings, disk settings, Docker startup, Immich, and monitoring.

A typical deployment workflow is:

1. Read the complete unit file and any referenced requirements/configuration files.
2. Update executable paths, working directories, users, environment files, and dependencies for your host.
3. Install the adjusted unit under `/etc/systemd/system/` with a valid unit filename.
4. Reload systemd and verify the unit before enabling it.

Example commands (replace the example names and paths with the values you actually use):

```bash
sudo install -m 0644 ./example.service /etc/systemd/system/example.service
sudo systemctl daemon-reload
sudo systemctl start example.service
sudo systemctl status example.service
```

Enable the service at boot only after confirming that it starts and behaves as expected:

```bash
sudo systemctl enable example.service
```

To inspect logs:

```bash
journalctl -u example.service -b --no-pager
```

> **Important:** Do not copy every service into `/etc/systemd/system/` and enable it blindly. Some units are tied to specific hardware, mount points, network addresses, or other services.

## Scheduled jobs

The original repository includes these example schedules for the downloader scripts:

```cron
# m h  dom mon dow   command
# Run Spotlight downloader weekly on Sunday at midnight (up to 6 hours).
0 0 * * 0 timeout 6h /absolute/path/to/spotlight_downloader.sh

# Run Bing downloader daily at midnight.
0 0 * * * /absolute/path/to/bing_downloader.sh
```

If a scheduled script sends Telegram notifications, make sure its cron process receives both **`TG_BOT_TOKEN`** (the bot token) and **`TG_CHAT_ID`** (the destination chat ID). Cron does not automatically load your interactive shell environment. A recommended approach is to keep these values in a protected environment file and source it in each applicable cron command.

For example, create `/absolute/path/to/system_health_bot.env` with:

```bash
export TG_BOT_TOKEN="YOUR_TELEGRAM_BOT_TOKEN"
export TG_CHAT_ID="YOUR_TELEGRAM_CHAT_ID"
```

Restrict the file so only its owner can read it:

```bash
chmod 600 /absolute/path/to/system_health_bot.env
```

Then source the file in the cron entries that need Telegram access:

```cron
# Run Spotlight downloader weekly on Sunday at midnight; load Telegram credentials first.
0 0 * * 0 . /absolute/path/to/system_health_bot.env && timeout 6h /absolute/path/to/spotlight_downloader.sh

# Run Bing downloader daily at midnight; load Telegram credentials first.
0 0 * * * . /absolute/path/to/system_health_bot.env && /absolute/path/to/bing_downloader.sh
```

Replace the example paths and placeholders with your actual values. Do not put real bot tokens directly in a world-readable script or commit them to Git. If a cron job does not use Telegram, it does not need these variables.

Edit the paths for your installation, then add the entries to the appropriate user's crontab:

```bash
crontab -e
```

Check the scripts' permissions and test each command manually before relying on cron. Cron jobs run with a limited environment, so use absolute paths for commands and files where practical.

## Telegram notifications

The system-health monitoring scripts can use a Telegram bot to send alerts. Create the environment file expected by your local `System_Health_Monitor` configuration. In the repository's documented setup, this file is named `system_health_bot.env`.

Example contents:

```bash
export TG_BOT_TOKEN="YOUR_TELEGRAM_BOT_TOKEN"
export TG_CHAT_ID="YOUR_TELEGRAM_CHAT_ID"
```

Restrict access to the file:

```bash
chmod 600 /path/to/system_health_bot.env
```

Keep the real token and chat ID out of Git. Do not commit a populated environment file, bot token, encryption password, API key, or other secret. Use placeholders in examples and keep credentials in a protected location readable only by the account that needs them.

## Camera streaming from Android

For Android setup instructions, including Tailscale, Termux, Termux:Widget, and mpv, see:

**[Android Setup – RTSP Cameras over Tailscale](README-android-rtsp-camera.md)**

That guide assumes the server-side `socat` services are already running and the Android device is connected to the same Tailscale network.

## Security and operational notes

- **Review before execution.** These scripts can change system settings, manage services, access storage, or transmit data.
- **Back up first.** Take a configuration backup before changing disk, boot, Docker, Immich, or camera-recording services.
- **Protect credentials.** Keep Telegram tokens, tunnel credentials, encryption passwords, and API keys outside version control. Apply restrictive file permissions.
- **Verify dependencies.** Tools such as `smartctl`, `nvme`, `sensors`, `mpstat`, `ffmpeg`, `curl`, `jq`, Docker, Tailscale, or `socat` may be needed by individual components. Check the relevant script rather than installing every tool pre-emptively.
- **Check paths and hardware.** Device names, mount points, interface names, IP addresses, and absolute paths may differ between machines.
- **Test changes incrementally.** Start a service manually, inspect its status and journal, and only then enable it at boot or add a scheduled job.

## Contributing

Suggestions, bug fixes, and improvements are welcome. When contributing, please:

1. describe the target Linux distribution and relevant software versions;
2. remove personal paths, IP addresses, tokens, passwords, and other private information from examples and logs;
3. include the required dependencies and configuration changes;
4. explain how the change was tested.

## License

No license is currently documented in this repository. Unless a license is added, do not assume that the code is available for redistribution or reuse under an open-source license.
