# HP Server Scripts — Personal Runbook

> **Purpose:** This README is my own operating note for maintaining the scripts and services on the HP EliteBook 8460p server. It records where the active scripts live, how I schedule them, where credentials are supplied, and which commands I use to check them. It is not a general-purpose installer.

Update this file whenever a script path, service, cron schedule, mount point, or credential source changes. Before copying any command, verify that the path and service name still match the server.

## Contents

- [Server paths and conventions](#server-paths-and-conventions)
- [Repository layout](#repository-layout)
- [Cron jobs](#cron-jobs)
- [Telegram credentials](#telegram-credentials)
- [System health monitoring](#system-health-monitoring)
- [Immich backup and maintenance](#immich-backup-and-maintenance)
- [Camera recording and Android access](#camera-recording-and-android-access)
- [Systemd service files](#systemd-service-files)
- [Useful checks and troubleshooting](#useful-checks-and-troubleshooting)
- [Changes and maintenance checklist](#changes-and-maintenance-checklist)

---

## Server paths and conventions

The examples below reflect the current HP server setup. They are deliberately written with absolute paths because cron and systemd do not run with the same environment as an interactive terminal.

| Item | Current path / value |
|---|---|
| Server hostname | `hpelitebook8460p` |
| Server account | `hpserver` |
| System Health Monitor scripts | `/home/hpserver/System_Scripts/System_Health_Monitor/` |
| System Health Telegram scripts | `/home/hpserver/System_Scripts/System_Health_Monitor/monitors/telegram/` |
| System Health environment file | `/home/hpserver/System_Scripts/System_Health_Monitor/env/system_health_bot.env` |
| Immich monthly backup script | `/root/immich-backup-scripts/immich_monthly_backup.sh` |
| Immich monthly backup cron log | `/var/log/monthly-backup.log` |

The Git repository may be cloned separately from the live script directories. A change made in the clone does not automatically update a script already deployed under `~/System_Scripts/` or `/root/`. After editing a script, check which copy the cron entry or systemd unit actually executes.

### Path rules

- Use absolute paths in cron entries and systemd unit files.
- Use the intended account for each task. The cron examples below are from **root's crontab**.
- Do not assume that a mounted disk is available just because its mount-point directory exists. Check the mount before writing backups or recordings.
- Use the log location configured in the crontab. For the current Immich monthly backup, output is written to `/var/log/monthly-backup.log`; `/var/log/` is the system log directory.

## Repository layout

The main folders and files in this repository are grouped by the task they support.

| Path | What I use it for |
|---|---|
| [`Camera_Recording/`](Camera_Recording/) | Camera recording scripts and their related configuration. |
| [`Cloud_Camera_Restore/`](Cloud_Camera_Restore/) | Scripts and notes for restoring camera recordings from cloud/archive storage. |
| [`Immich/maintenance/`](Immich/maintenance/) | Utilities for maintaining the self-hosted Immich deployment. |
| [`System_Health_Monitor/`](System_Health_Monitor/) | CPU, temperature, disk/SSD, battery, cooling and Telegram health-monitoring scripts. |
| [`README-android-rtsp-camera.md`](README-android-rtsp-camera.md) | My Android instructions for accessing RTSP camera streams over Tailscale. |
| [`disable-hdd-spindown.sh`](disable-hdd-spindown.sh) | Helper for applying the HDD spindown setting. |

### Root-level service and configuration files

These files are reference copies of service units or configuration snippets. They are not all necessarily enabled on the server. Check the unit currently installed under `/etc/systemd/system/` before changing or enabling anything.

| File | Purpose |
|---|---|
| [`Camera Recording Service tree flow.service`](./Camera%20Recording%20Service%20tree%20flow.service) | Camera recording service. |
| [`Camera live stream tailscale proxy.service`](./Camera%20live%20stream%20tailscale%20proxy.service) | Tailscale-facing camera live-stream proxy. |
| [`Custom CPU frequency governor.service`](./Custom%20CPU%20frequency%20governor.service) | Applies the configured CPU frequency governor. |
| [`Disable CPU Boost at boot.service`](./Disable%20CPU%20Boost%20at%20boot.service) | Disables CPU boost during startup. |
| [`Disable hdd spindown.service`](./Disable%20hdd%20spindown.service) | Applies the HDD spindown setting. |
| [`Immich Net Speed Limiter.service`](./Immich%20Net%20Speed%20Limiter.service) | Network speed-limiting service for Immich traffic. |
| [`Immich Public Proxy.sevice`](./Immich%20Public%20Proxy.sevice) | Immich public-proxy unit; keep the existing filename spelling when referring to this repository file. |
| [`Immich Tunnel Proxy Service.service`](./Immich%20Tunnel%20Proxy%20Service.service) | Immich tunnel-proxy service. |
| [`Immich Update Notifier.service`](./Immich%20Update%20Notifier.service) | Immich update notification service. |
| [`Start Ramdisk at boot.service`](./Start%20Ramdisk%20at%20boot.service) | Creates or starts the configured RAM disk at boot. |
| [`Start whole docker after Tailscale IP assignment.service`](./Start%20whole%20docker%20after%20Tailscale%20IP%20assignment.service) | Starts Docker workloads after Tailscale IP assignment. |
| [`Startup light server monitoring.service`](./Startup%20light%20server%20monitoring.service) | Starts lightweight server monitoring at boot. |
| [`System Health Alert Service.service`](./System%20Health%20Alert%20Service.service) | System-health alert service. |
| [`Fix unattended upgrades restarting camera recorders.conf`](./Fix%20unattended%20upgrades%20restarting%20camera%20recorders.conf) | Configuration related to unattended-upgrade handling for camera recorder services. |
| [`Install immich tunnel modification .conf`](./Install%20immich%20tunnel%20modification%20.conf) | Immich tunnel configuration snippet. |
| [`Camera Recording Service tree flow.requirements`](./Camera%20Recording%20Service%20tree%20flow.requirements) | Additional requirements and setup notes for the camera recording service. |

## Cron jobs

### Important: these jobs are in root's crontab

The live schedule is managed with:

```bash
sudo crontab -e   # edit root's crontab
sudo crontab -l   # display root's crontab
```

Do not use plain `crontab -e` for these entries: that edits the logged-in user's crontab, not root's. Jobs in root's crontab run with root privileges unless the command explicitly switches user.

### Current cron layout

Use this as the template for the current schedule. Replace the placeholder values with the real Telegram values on the server; never commit real values to this repository.

```cron
# Telegram destination for the scheduled jobs below
TG_CHAT_ID="YOUR_TELEGRAM_CHAT_ID"

# Send the hourly system health summary
0 * * * * /home/hpserver/System_Scripts/System_Health_Monitor/monitors/telegram/system_health_hourly_telegram_stats.sh

# Run the Immich monthly backup at 01:00 on the first day of each month.
# Pass the bot token to this backup process only; add timestamps to its log.
0 1 1 * * TG_BOT_TOKEN="YOUR_TELEGRAM_BOT_TOKEN" /bin/bash /root/immich-backup-scripts/immich_monthly_backup.sh 2>&1 | ts '[%Y-%m-%d %H:%M:%S]' >> /var/log/monthly-backup.log
```

### How the Telegram variables work in this crontab

- `TG_CHAT_ID="..."` is an environment assignment in the crontab. It applies to the cron commands listed after it, until another assignment changes it. This is how the destination chat ID is made available to the scheduled scripts.
- `TG_BOT_TOKEN="..."` at the beginning of the Immich backup command is an inline environment assignment. It is passed to that command for this run; it does not set the token globally for every cron job.
- For any additional scheduled script that needs a bot token, set `TG_BOT_TOKEN="..."` on that job's command line, or make sure that the script reads the protected environment file itself.
- The hourly health-summary line above does not set `TG_BOT_TOKEN` inline. The script must therefore obtain its bot token from its own configured environment file or another source. Check that this is working before relying on Telegram delivery.
- `xxx` in a copied crontab or terminal example is only a placeholder. Put the actual values in the server's crontab, not in this README.

### Schedule meaning

| Cron expression | Meaning |
|---|---|
| `0 * * * *` | At minute 0 of every hour. |
| `0 1 1 * *` | At 01:00 on day 1 of every month. |

Cron uses the server's configured timezone. Check the server clock if a job runs at an unexpected time:

```bash
timedatectl
```

### Log handling for the Immich backup

The cron command shown above sends the backup process's standard output and standard error through `ts`, then appends that timestamped console output to the following file:

```text
/var/log/monthly-backup.log
```

`/var/log/monthly-backup.log` is only the log-redirection target written in the crontab example. It is **not** the Immich backup destination and this README does not assume that the backup script itself creates or uses that directory. The `/var/log/` directory is expected to exist on the host, and this job runs from root’s crontab so root can write the log file. The shell creates `monthly-backup.log` when the cron command first runs, provided root can write to `/var/log/`.

Check the exact target configured on the server:

```bash
command -v ts
sudo ls -ld /var/log
sudo test -w /var/log && echo "/var/log is writable by the current privileged shell"
sudo test -f /var/log/monthly-backup.log && sudo tail -n 100 /var/log/monthly-backup.log || echo "Monthly backup log has not been created yet"
```

The current root crontab redirects timestamped output to `/var/log/monthly-backup.log`. Keep this documentation in sync if that command or log path changes. Cron has a limited environment, so verify that `ts` is available to cron and test the backup script manually before depending on the monthly schedule.

## Telegram credentials

The System Health Monitor scripts use Telegram bot credentials. The configured environment file for the current layout is:

```text
/home/hpserver/System_Scripts/System_Health_Monitor/env/system_health_bot.env
```

The file should contain the values expected by the scripts, for example:

```bash
TG_BOT_TOKEN="YOUR_TELEGRAM_BOT_TOKEN"
TG_CHAT_ID="YOUR_TELEGRAM_CHAT_ID"
```

Check how the script loads this file before changing the variable names or adding `export`. Keep the real values in the server's protected environment file or crontab only; keep placeholders in Git.

Restrict the environment file:

```bash
chmod 600 /home/hpserver/System_Scripts/System_Health_Monitor/env/system_health_bot.env
```

Because the scheduled entries shown here are in root's crontab, verify that root can read any environment file the scripts source. Do not assume that an environment loaded by an interactive `hpserver` shell is available to root's cron process.

## System health monitoring

The monitoring scripts live under:

```text
/home/hpserver/System_Scripts/System_Health_Monitor/
```

The Telegram monitor scripts are under `monitors/telegram/`. The scripts maintained for this setup include the following areas:

| Monitor / script | What it checks or records |
|---|---|
| `battery_monitor.sh` | Battery status and health. |
| `cpu_load.sh` | CPU activity/load. |
| `cpu_temp.sh` | CPU temperature. |
| `gpu_temp.sh` | GPU temperature, where supported by the hardware and available sensor interface. |
| `dust_cooling.sh` | Cooling/fan-dust trend detection using CPU activity and temperature behaviour. |
| `nvme_ssd_health.sh` | NVMe SSD wear/health information. |
| `nvme_ssd_temp.sh` | NVMe SSD temperature. |
| `ssd_daily_writes_update.sh` | Updates the daily SSD-write baseline/statistics. |
| `ssd_trim_log_update.sh` | Records the latest SSD trim status. |
| `ssd_trim_reminder.sh` | Reminds when the recorded trim date is overdue. |
| `system_health_hourly_telegram_stats.sh` | Sends the hourly system-health summary to Telegram. |

The exact monitor set can differ by machine. Check the script and its configuration before enabling it on another host. Hardware sensor names, NVMe device numbering, and disk device paths can change or differ between machines.

### Health-monitor configuration

Review the configuration file before changing alert thresholds:

```text
System_Health_Monitor/conf/system_limits.conf
```

The configuration can contain host-specific values such as CPU/GPU temperature thresholds, SSD wear thresholds, disk temperature warnings, and cooling/dust detection parameters. Keep each machine's values appropriate to its hardware; do not copy thresholds from another server without checking.

When troubleshooting a monitor:

1. Run the script manually with the same user and environment it expects.
2. Check whether the required sensor/tool is available (`sensors`, `mpstat`, `nvme`, `smartctl`, or another utility used by that script).
3. Check the configured threshold and the actual sensor value.
4. Inspect the systemd journal or the script's own log output.
5. Confirm Telegram delivery separately from the sensor-reading logic.

## Immich backup and maintenance

The monthly backup script currently scheduled in root's crontab is:

```text
/root/immich-backup-scripts/immich_monthly_backup.sh
```

It runs at 01:00 on the first day of each month. Its Telegram bot token is passed inline as `TG_BOT_TOKEN="..."` in the cron command, while `TG_CHAT_ID` is assigned earlier in the crontab.

Before relying on the scheduled backup, check:

- the backup script exists and is executable or is being invoked explicitly with `/bin/bash`;
- the destination disk is mounted and has sufficient free space;
- Docker/Immich services are in the expected state for the backup procedure;
- the `/var/log/` directory is available and writable by root for the `>> /var/log/monthly-backup.log` redirection;
- the bot token and chat ID are valid if the script sends Telegram notifications.

Useful checks:

```bash
sudo test -f /root/immich-backup-scripts/immich_monthly_backup.sh && echo "Backup script exists"
df -h /mnt/data
docker ps
sudo tail -n 100 /var/log/monthly-backup.log
```

Maintenance utilities kept in the repository are under [`Immich/maintenance/`](Immich/maintenance/). Read each utility before running it against the live Immich instance.

## Camera recording and Android access

Camera recording scripts and related files are kept under [`Camera_Recording/`](Camera_Recording/). Cloud/archive restore helpers are under [`Cloud_Camera_Restore/`](Cloud_Camera_Restore/).

For the Android-side RTSP access workflow (Tailscale, Termux, Termux:Widget and mpv), use the separate guide:

**[Android RTSP camera access over Tailscale](README-android-rtsp-camera.md)**

Before troubleshooting a camera stream, check the server-side recording/proxy service, the camera's RTSP URL, and Tailscale connectivity. Do not paste camera credentials or private stream URLs into Git commits or public issue reports.

## Systemd service files

The `.service` files in this repository are reference unit files. For a service that is actually installed, inspect the live unit and its status:

```bash
sudo systemctl status name.service
sudo systemctl cat name.service
```

After changing an installed unit:

```bash
sudo systemctl daemon-reload
sudo systemctl restart name.service
sudo systemctl status name.service --no-pager
```

Enable a service at boot only after confirming that it starts correctly:

```bash
sudo systemctl enable name.service
```

To inspect its current-boot logs:

```bash
sudo journalctl -u name.service -b --no-pager
```

Do not install or enable every unit in the repository. Some units depend on specific hardware, mount points, network interfaces, Tailscale addresses, Docker services, or other units. Check `ExecStart`, `WorkingDirectory`, `User`, `EnvironmentFile`, `After`, `Requires`, and restart behaviour before installing a unit.

## Useful checks and troubleshooting

### Check cron service and root's schedule

```bash
sudo systemctl status cron --no-pager
sudo crontab -l
sudo journalctl -u cron -b --no-pager
```

On systems where cron writes job messages to syslog, also check:

```bash
sudo grep CRON /var/log/syslog | tail -n 100
```

### Check storage and mounts

```bash
lsblk -f
df -h
findmnt /mnt/data
```

Confirm that the expected filesystem is mounted before running backup, recording, or archive jobs. A directory existing under `/mnt/data` does not prove that the intended disk is mounted.

### Check script permissions and syntax

```bash
ls -l /path/to/script.sh
bash -n /path/to/script.sh
```

For a Python script, use the virtual environment associated with that script and verify its dependencies before running it from cron.

### Check environment variables without displaying secrets

Avoid printing bot tokens to terminal logs or screenshots. To check whether a variable is set without revealing its value:

```bash
[ -n "$TG_BOT_TOKEN" ] && echo "TG_BOT_TOKEN is set" || echo "TG_BOT_TOKEN is missing"
[ -n "$TG_CHAT_ID" ] && echo "TG_CHAT_ID is set" || echo "TG_CHAT_ID is missing"
```

### Common cron problems

- **Works in terminal but not cron:** use absolute paths and explicitly load the required environment.
- **Telegram message is not sent:** verify both `TG_BOT_TOKEN` and `TG_CHAT_ID` are available to the process that sends the message.
- **Backup log is empty:** check the cron schedule, script path, permissions, whether `ts` is installed, and whether the job has run.
- **Cron cannot write the backup log:** confirm that `/var/log/` exists and is writable by root.
- **Job runs as the wrong user:** check whether it was added with `sudo crontab -e` or plain `crontab -e`.
- **Service does not start after editing:** run `systemctl daemon-reload`, inspect the unit with `systemctl cat`, and read its journal.

## Changes and maintenance checklist

Whenever I modify or add a scheduled script or service:

1. Update the script in the repository and identify the live deployed copy.
2. Check absolute paths, permissions, dependencies, environment files, and mount points.
3. Run shell syntax checks (`bash -n`) where applicable.
4. Test the script manually using the same account and environment as the scheduled job.
5. Update root's crontab or the systemd unit only after the manual test succeeds.
6. Check the logs and confirm the expected result, including Telegram delivery if used.
7. Update this README so the documented paths and schedule match the server again.

**Credential rule:** never commit real Telegram bot tokens, chat IDs, passwords, API keys, camera credentials, or encryption passphrases. This README must contain placeholders only.
