from flask import Flask, Response, jsonify, g
import subprocess
import os
import logging
import time
import json
import secrets
import threading

NETWORK_INTERFACE = "enp0s25"
IMMICH_COMPOSE_DIR = "/home/hpserver/immich-app"
MAIN_CAMERA_IP = "192.168.1.202"
MINI_CAMERA_IP = "192.168.1.201"

RECORDING_AGE_LIMIT = 300

CAMERA_RECORDINGS = {
    "main": "/home/hpserver/Ramdisk/Camera_Recording/main",
    "mini": "/home/hpserver/Ramdisk/Camera_Recording/mini"
}

_last_immich_status = None

_last_immich_check = 0

_disk_prev = {}
_disk_map = None

_last_rx = None
_last_tx = None
_last_net_time = None

_last_ts_rx = None
_last_ts_tx = None
_last_ts_time = None

app = Flask(__name__)

log = logging.getLogger("werkzeug")
log.setLevel(logging.ERROR)

_last_idle = None
_last_total = None
_last_cpu = 0.0

_core_prev = {}

# Cache expensive telemetry collection so repeated public requests do not
# repeatedly walk recording directories, ping cameras, and query Docker.
_STATS_CACHE_TTL = 5.0
_stats_cache_lock = threading.Lock()
_stats_cache = None
_stats_cache_time = 0.0

HTML = """
<!DOCTYPE html>
<html>
<head>
<meta charset="utf-8">
<title>Home Server</title>

<style nonce="__CSP_NONCE__">
body {
    background: #0f1117;
    color: #fff;
    font-family: Inter, Arial, sans-serif;
    margin: 0;
    padding: 30px;
}

h1 {
    margin-bottom: 25px;
}

.grid {
    display: grid;
    grid-template-columns: repeat(auto-fit,minmax(250px,1fr));
    gap: 20px;
}

.card {
    background: #1a1d29;
    border-radius: 16px;
    padding: 20px;
    box-shadow: 0 0 15px rgba(0,0,0,.3);
}

.label {
    color: #cbd5e1;
    font-size: 16px;
    font-weight: 400;
    letter-spacing: 0.2px;
}

.value {
    margin-top: 10px;
    font-size: 32px;
    font-weight: bold;
}

.small {
    margin-top: 10px;
    color: #bbb;
}

.core {
    margin-top: 14px;
    font-size: 18px;
    font-weight: 700;
    font-family: "Segoe UI", Inter, Arial, sans-serif;
    letter-spacing: 0.3px;
}

.core-label {
    color: #94a3b8;
    font-size: 15px;
    font-weight: 600;
    margin-right: 8px;
}

.green {
    color: #4ade80;
}

.yellow {
    color: #facc15;
}

.red {
    color: #ff5c5c;
}

.status-good {
    color: #4ade80;
    font-weight: bold;
}

.status-bad {
    color: #ff5c5c;
    font-weight: bold;
}

.disk-read {
    margin-top: 10px;
    font-size: 15px;
    font-weight: 700;
    font-style: italic;
    color: #60a5fa;
}

.disk-write {
    margin-top: 3px;
    font-size: 15px;
    font-weight: 700;
    font-style: italic;
    color: #f59e0b;
}

.session-time {
    margin-top: 10px;
    font-size: 22px;
    font-weight: 700;
    color: #ff5c5c;
    text-shadow: 0 0 12px rgba(239,68,68,0.8);
}

.session-ip-label {
    margin-top: 12px;
    font-size: 12px;
    font-weight: 700;
    letter-spacing: 1px;
    color: #94a3b8;
    text-transform: uppercase;
}

.session-ip {
    margin-top: 4px;
    font-size: 17px;
    font-weight: 700;
    color: #22c55e;
    font-family: Consolas, "Courier New", monospace;
}

.session-status-active {
    margin-top: 12px;
    font-size: 16px;
    font-weight: 800;
    color: #4ade80;
}

.session-status-last {
    margin-top: 12px;
    font-size: 16px;
    font-weight: 800;
    color: #fbbf24;
}

.cmd-list {
    margin-top: 10px;
}

.cmd-line {
    margin-bottom: 12px;
}

.cmd-time {
    color: #67e8f9;
    font-size: 15px;
    font-weight: 700;
    margin-bottom: 4px;
}

.cmd-command {
    color: #f8fafc;
    font-size: 15px;
    font-weight: 600;
    font-family: Consolas, "Courier New", monospace;
    word-break: break-word;
}
.metric-summary { display: block; font-size: 14px; font-weight: 400; }
.core-value { float: right; }
.last-file { margin-top: 8px; overflow-wrap: anywhere; }
</style>
</head>

<body>

<h1>🏠 Home Server</h1>

<div class="grid">

<div class="card">
<div class="label">CPU Usage</div>
<div id="cpu" class="value">--</div>
</div>

<div class="card">
<div class="label">CPU Temperature</div>
<div id="temp" class="value">--</div>
</div>

<div class="card">
<div class="label">GPU Temperature</div>
<div id="gpu_temp" class="value">--</div>
</div>

<div class="card">
<div class="label">RAM Usage</div>
<div id="ram" class="value">--</div>
</div>

<div class="card">
<div class="label">Uptime</div>
<div id="uptime" class="small">--</div>
</div>

<div class="card">
<div class="label">Active Sessions</div>
<div id="session" class="small">--</div>
</div>

<div class="card">
<div class="label">Immich Status</div>
<div id="immich" class="small">--</div>
</div>

<div class="card">
<div class="label">Network In</div>
<div id="net_in" class="value">--</div>
</div>

<div class="card">
<div class="label">Network Out</div>
<div id="net_out" class="value">--</div>
</div>

<div class="card">
<div class="label">Tailscale In</div>
<div id="ts_in" class="value">--</div>
</div>

<div class="card">
<div class="label">Tailscale Out</div>
<div id="ts_out" class="value">--</div>
</div>

<div class="card">
<div class="label">Main Camera</div>
<div id="main_camera" class="small">--</div>
</div>

<div class="card">
<div class="label">Mini Camera</div>
<div id="mini_camera" class="small">--</div>
</div>

<div class="card">
<div class="label">Boot SSD</div>
<div id="boot_ssd" class="value">--</div>
</div>

<div class="card">
<div class="label">Multimedia SSD</div>
<div id="multimedia_ssd" class="value">--</div>
</div>

<div class="card">
<div class="label">Camera HDD</div>
<div id="camera_hdd" class="value">--</div>
</div>

<div class="card">
<div class="label">Data HDD</div>
<div id="data_hdd" class="value">--</div>
</div>

<div class="card">
<div class="label">CPU Cores</div>
<div id="cores" class="small">--</div>
</div>

</div>

<script nonce="__CSP_NONCE__">

function getColorClass(value) {

    if (value < 40)
        return "green";

    if (value < 80)
        return "yellow";

    return "red";
}

function getTempColorClass(value) {

    if (value < 60)
        return "green";

    if (value < 75)
        return "yellow";

    return "red";
}

function getDiskColorClass(value) {

    if (value < 60)
        return "green";

    if (value < 85)
        return "yellow";

    return "red";
}

function appendTextElement(parent, tagName, className, text) {
    const element = document.createElement(tagName);
    if (className) element.className = className;
    element.textContent = String(text ?? "");
    parent.appendChild(element);
    return element;
}

function updateDrive(id, data) {
    const el = document.getElementById(id);
    el.replaceChildren();

    el.appendChild(document.createTextNode(`${data.percent}%`));
    el.appendChild(document.createElement("br"));

    appendTextElement(
        el,
        "span",
        "metric-summary",
        `${data.used_gb} GB used / ${data.free_gb} GB free`
    );

    appendTextElement(
        el,
        "div",
        "disk-read",
        `Disk Read: ${formatDiskRate(data.read_mbps ?? 0)}`
    );

    appendTextElement(
        el,
        "div",
        "disk-write",
        `Disk Write: ${formatDiskRate(data.write_mbps ?? 0)}`
    );

    el.className = "value " + getDiskColorClass(Number(data.percent));
}

function formatRate(bps) {

    if (bps < 1000)
        return bps + " bps";

    if (bps < 1000000)
        return (bps / 1000).toFixed(1) + " Kbps";

    return (bps / 1000000).toFixed(1) + " Mbps";
}

function formatDiskRate(mbps) {

    const bps = mbps * 1024 * 1024;

    if (bps < 1024)
        return bps.toFixed(0) + " B/s";

    if (bps < 1024 * 1024)
        return (bps / 1024).toFixed(1) + " KB/s";

    if (bps < 1024 * 1024 * 1024)
        return (bps / 1024 / 1024).toFixed(1) + " MB/s";

    return (bps / 1024 / 1024 / 1024).toFixed(1) + " GB/s";
}

function renderCamera(id, data) {
    const root = document.getElementById(id);
    root.replaceChildren();

    const liveRow = document.createElement("div");
    liveRow.className = "status-row";
    liveRow.appendChild(document.createTextNode("LIVE: "));
    appendTextElement(liveRow, "span", data.live ? "green" : "red", "●");
    root.appendChild(liveRow);

    const recordingRow = document.createElement("div");
    recordingRow.className = "status-row";
    recordingRow.appendChild(document.createTextNode("RECORDING: "));
    appendTextElement(
        recordingRow,
        "span",
        data.recording ? "green" : "red",
        "●"
    );
    root.appendChild(recordingRow);

    const lastFile = document.createElement("div");
    lastFile.className = "last-file";
    lastFile.appendChild(document.createTextNode("Last File:"));
    lastFile.appendChild(document.createElement("br"));
    appendTextElement(lastFile, "span", "", data.last_file || "N/A");
    root.appendChild(lastFile);
}

async function updateStats() {
    try {
        const response = await fetch('/api/stats', {
            cache: 'no-store',
            headers: { 'Accept': 'application/json' }
        });

        if (!response.ok) {
            throw new Error(`Stats request failed: HTTP ${response.status}`);
        }

        const d = await response.json();

        const cpuEl = document.getElementById("cpu");
        cpuEl.textContent = `${d.cpu}%`;
        cpuEl.className = "value " + getColorClass(Number(d.cpu));

        const tempEl = document.getElementById("temp");
        tempEl.textContent = `${d.temp}°C`;
        tempEl.className = "value " + getTempColorClass(Number(d.temp));

        const gpuTempEl = document.getElementById("gpu_temp");
        gpuTempEl.textContent = `${d.gpu_temp}°C`;
        gpuTempEl.className = "value " + getTempColorClass(Number(d.gpu_temp));

        const ramEl = document.getElementById("ram");
        ramEl.replaceChildren();
        ramEl.appendChild(document.createTextNode(`${d.ram.percent}%`));
        ramEl.appendChild(document.createElement("br"));
        appendTextElement(
            ramEl,
            "span",
            "metric-summary",
            `${d.ram.used_gb} GB used / ${d.ram.free_gb} GB free`
        );
        ramEl.className = "value " + getColorClass(Number(d.ram.percent));

        updateDrive("boot_ssd", {
            ...d.storage.boot_ssd,
            ...d.disk_activity.boot_ssd
        });

        updateDrive("multimedia_ssd", {
            ...d.storage.multimedia_ssd,
            ...d.disk_activity.multimedia_ssd
        });

        updateDrive("camera_hdd", {
            ...d.storage.camera_hdd,
            ...d.disk_activity.camera_hdd
        });

        updateDrive("data_hdd", {
            ...d.storage.data_hdd,
            ...d.disk_activity.data_hdd
        });

        document.getElementById("net_in").textContent =
            formatRate(d.network.rx_bps);
        document.getElementById("net_out").textContent =
            formatRate(d.network.tx_bps);
        document.getElementById("ts_in").textContent =
            formatRate(d.tailscale.rx_bps);
        document.getElementById("ts_out").textContent =
            formatRate(d.tailscale.tx_bps);
        document.getElementById("uptime").textContent = d.uptime;

        const coresRoot = document.getElementById("cores");
        coresRoot.replaceChildren();

        d.cores.forEach((usage, index) => {
            const row = document.createElement("div");
            row.className = `core ${getColorClass(Number(usage))}`;
            row.appendChild(document.createTextNode(`CPU${index}`));
            appendTextElement(row, "span", "core-value", `${usage}%`);
            coresRoot.appendChild(row);
        });

        const immichRoot = document.getElementById("immich");
        immichRoot.replaceChildren();
        appendTextElement(
            immichRoot,
            "div",
            d.immich.healthy ? "status-good" : "status-bad",
            d.immich.healthy ? "● HEALTHY" : "● DEGRADED"
        );
        immichRoot.appendChild(document.createElement("br"));

        for (const [name, status] of Object.entries(d.immich.containers || {})) {
            const cls = status === "Healthy" ? "status-good" : "status-bad";
            appendTextElement(immichRoot, "div", cls, `${name}: ${status}`);
        }

        renderCamera("main_camera", d.cameras.main);
        renderCamera("mini_camera", d.cameras.mini);

        const sessionRoot = document.getElementById("session");
        sessionRoot.replaceChildren();
        const sessionCount = Math.max(0, Number(d.session?.count) || 0);
        appendTextElement(
            sessionRoot,
            "div",
            sessionCount > 0 ? "session-status-active" : "session-status-last",
            `${sessionCount} active session${sessionCount === 1 ? "" : "s"}`
        );
    } catch (error) {
        // Keep the last successful values visible if a poll fails.
        console.warn("Unable to refresh dashboard statistics:", error);
    }
}

updateStats();

// Refresh every five seconds. The server also caches expensive sampling work.
setInterval(updateStats, 5000);

</script>

</body>
</html>
"""


def run(args):
    """Run a fixed, internally constructed command without a shell."""
    try:
        result = subprocess.run(
            args,
            check=True,
            capture_output=True,
            text=True,
            timeout=10
        )
        return result.stdout
    except (OSError, subprocess.SubprocessError):
        return ""


def read_cpu_times():
    with open("/proc/stat", "r") as f:
        fields = list(map(int, f.readline().split()[1:]))

    idle = fields[3] + fields[4]
    total = sum(fields)

    return idle, total


def get_cpu_usage():
    global _last_idle
    global _last_total
    global _last_cpu

    idle, total = read_cpu_times()

    if _last_idle is None:
        _last_idle = idle
        _last_total = total
        return 0.0

    idle_delta = idle - _last_idle
    total_delta = total - _last_total

    _last_idle = idle
    _last_total = total

    if total_delta <= 0:
        return _last_cpu

    _last_cpu = round(
        100.0 * (1.0 - idle_delta / total_delta),
        2
    )

    return _last_cpu


def get_cpu_cores():
    global _core_prev

    cores = []

    with open("/proc/stat") as f:
        lines = f.readlines()

    for line in lines:

        if not line.startswith("cpu"):
            break

        if line.startswith("cpu "):
            continue

        parts = line.split()

        core_name = parts[0]
        vals = list(map(int, parts[1:]))

        idle = vals[3] + vals[4]
        total = sum(vals)

        if core_name not in _core_prev:
            _core_prev[core_name] = (idle, total)
            cores.append(0.0)
            continue

        prev_idle, prev_total = _core_prev[core_name]

        idle_delta = idle - prev_idle
        total_delta = total - prev_total

        _core_prev[core_name] = (idle, total)

        if total_delta <= 0:
            cores.append(0.0)
            continue

        usage = round(
            100.0 * (1.0 - idle_delta / total_delta),
            2
        )

        cores.append(usage)

    return cores


def get_temp():

    for i in range(10):

        zone = f"/sys/class/thermal/thermal_zone{i}"

        if not os.path.exists(zone):
            continue

        try:

            with open(f"{zone}/type") as f:
                if f.read().strip() != "x86_pkg_temp":
                    continue

            with open(f"{zone}/temp") as f:
                return int(f.read().strip()) / 1000

        except Exception:
            continue

    return 0


def get_gpu_temp():

    for name in os.listdir("/sys/class/hwmon"):

        hwmon = f"/sys/class/hwmon/{name}"

        try:

            with open(f"{hwmon}/name") as f:
                if f.read().strip() != "radeon":
                    continue

            with open(f"{hwmon}/temp1_input") as f:
                return round(
                    int(f.read().strip()) / 1000,
                    1
                )

        except Exception:
            continue

    return 0


def get_ram():

    total = None
    available = None

    with open("/proc/meminfo") as f:

        for line in f:

            if line.startswith("MemTotal:"):
                total = int(line.split()[1])

            elif line.startswith("MemAvailable:"):
                available = int(line.split()[1])

            if total is not None and available is not None:
                break

    if total is None or available is None:
        return {
            "used_gb": 0,
            "free_gb": 0,
            "total_gb": 0,
            "percent": 0
        }

    used = total - available

    return {
        "used_gb": round(used / 1024 / 1024, 1),
        "free_gb": round(available / 1024 / 1024, 1),
        "total_gb": round(total / 1024 / 1024, 1),
        "percent": round((used / total) * 100)
    }


def get_storage():

    mounts = {
        "/": "boot_ssd",
        "/mnt/immich": "multimedia_ssd",
        "/mnt/camera": "camera_hdd",
        "/mnt/data": "data_hdd"
    }

    result = {}

    for mount, key in mounts.items():

        try:

            st = os.statvfs(mount)

            total = st.f_blocks * st.f_frsize

            free = st.f_bfree * st.f_frsize
            avail = st.f_bavail * st.f_frsize

            used = total - free

            percent = round(
                (used / (used + avail)) * 100
            )

            result[key] = {
                "used_gb": round(used / 1024**3, 1),
                "free_gb": round(avail / 1024**3, 1),
                "percent": percent
            }

        except Exception:

            result[key] = {
                "used_gb": 0,
                "free_gb": 0,
                "percent": 0
            }

    return result


def get_disk_map():

    mounts = {
        "/": "boot_ssd",
        "/mnt/immich": "multimedia_ssd",
        "/mnt/camera": "camera_hdd",
        "/mnt/data": "data_hdd"
    }

    result = {}

    with open("/proc/mounts") as f:

        for line in f:

            parts = line.split()

            if len(parts) < 2:
                continue

            device = parts[0]
            mount = parts[1]

            if mount not in mounts:
                continue

            part = os.path.basename(device)

            try:

                real = os.path.realpath(
                    f"/sys/class/block/{part}"
                )

                disk = os.path.basename(
                    os.path.dirname(real)
                )

            except Exception:

                disk = part

            result[mounts[mount]] = disk

    return result


def get_disk_activity():

    global _disk_prev
    global _disk_map

    if _disk_map is None:
        _disk_map = get_disk_map()

    result = {}

    now = time.time()

    with open("/proc/diskstats") as f:

        for line in f:

            p = line.split()

            if len(p) < 14:
                continue

            dev = p[2]

            for name, disk in _disk_map.items():

                if dev != disk:
                    continue

                sectors_read = int(p[5])
                sectors_written = int(p[9])

                if disk not in _disk_prev:

                    _disk_prev[disk] = (
                        sectors_read,
                        sectors_written,
                        now
                    )

                    result[name] = {
                        "read_mbps": 0,
                        "write_mbps": 0
                    }

                    continue

                old_r, old_w, old_t = _disk_prev[disk]

                dt = now - old_t

                if dt <= 0:
                    dt = 1

                read_bytes = (
                    sectors_read - old_r
                ) * 512

                write_bytes = (
                    sectors_written - old_w
                ) * 512

                result[name] = {
                    "read_mbps": round(
                        read_bytes /
                        dt /
                        1024 /
                        1024,
                        2
                    ),
                    "write_mbps": round(
                        write_bytes /
                        dt /
                        1024 /
                        1024,
                        2
                    )
                }

                _disk_prev[disk] = (
                    sectors_read,
                    sectors_written,
                    now
                )

    return result


def get_interface_usage(iface):

    global _last_rx
    global _last_tx
    global _last_net_time

    global _last_ts_rx
    global _last_ts_tx
    global _last_ts_time

    try:

        with open(
            f"/sys/class/net/{iface}/statistics/rx_bytes"
        ) as f:
            rx = int(f.read().strip())

        with open(
            f"/sys/class/net/{iface}/statistics/tx_bytes"
        ) as f:
            tx = int(f.read().strip())

    except Exception:

        return {
            "rx_bps": 0,
            "tx_bps": 0
        }

    now = time.time()

    if iface == "tailscale0":

        if _last_ts_rx is None:

            _last_ts_rx = rx
            _last_ts_tx = tx
            _last_ts_time = now

            return {
                "rx_bps": 0,
                "tx_bps": 0
            }

        dt = now - _last_ts_time

        rx_bps = ((rx - _last_ts_rx) * 8) / dt
        tx_bps = ((tx - _last_ts_tx) * 8) / dt

        _last_ts_rx = rx
        _last_ts_tx = tx
        _last_ts_time = now

    else:

        if _last_rx is None:

            _last_rx = rx
            _last_tx = tx
            _last_net_time = now

            return {
                "rx_bps": 0,
                "tx_bps": 0
            }

        dt = now - _last_net_time

        rx_bps = ((rx - _last_rx) * 8) / dt
        tx_bps = ((tx - _last_tx) * 8) / dt

        _last_rx = rx
        _last_tx = tx
        _last_net_time = now

    return {
        "rx_bps": round(rx_bps),
        "tx_bps": round(tx_bps)
    }


def get_immich_status():

    global _last_immich_status
    global _last_immich_check

    now = time.time()

    # refresh every 10 minutes
    if (
        _last_immich_status is not None
        and now - _last_immich_check < 600
    ):
        return _last_immich_status

    out = run([
        "docker", "compose",
        "--project-directory", IMMICH_COMPOSE_DIR,
        "ps", "--format", "json"
    ])

    if not out.strip():

        _last_immich_status = {
            "healthy": False,
            "containers": {}
        }

        _last_immich_check = now

        return _last_immich_status

    containers = {}
    all_healthy = True

    for line in out.splitlines():

        try:

            c = json.loads(line)

            name = c.get("Name", "Unknown")
            state = c.get("State", "Unknown")
            health = c.get("Health", "")

            if state != "running":

                status = state.title()
                all_healthy = False

            elif health and health != "healthy":

                status = health.title()
                all_healthy = False

            else:

                status = "Healthy"

            containers[name] = status

        except Exception:
            pass

    _last_immich_status = {
        "healthy": all_healthy,
        "containers": containers
    }

    _last_immich_check = now

    return _last_immich_status


def ping_camera(ip):

    try:
        result = subprocess.run(
            ["ping", "-c", "1", "-W", "1", ip],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=2,
            check=False
        )
        return result.returncode == 0
    except (OSError, subprocess.SubprocessError):
        return False


def latest_file_age(camera):

    newest = 0

    for root, dirs, files in os.walk(
        CAMERA_RECORDINGS[camera]
    ):

        for f in files:

            if not f.lower().endswith((".mp4", ".mkv")):
                continue

            path = os.path.join(root, f)

            try:

                size = os.path.getsize(path)

                if size < 1024:
                    continue

                mtime = os.path.getmtime(path)

                if mtime > newest:
                    newest = mtime

            except Exception:
                pass

    if newest == 0:
        return None

    return int(time.time() - newest)


def latest_recorded_file(camera):

    files = []

    try:

        for root, dirs, filenames in os.walk(
            CAMERA_RECORDINGS[camera]
        ):

            for f in filenames:

                # Support both main-camera MP4 and mini-camera MKV
                if not f.lower().endswith((".mp4", ".mkv")):
                    continue

                path = os.path.join(root, f)

                try:

                    files.append(
                        (
                            os.path.getmtime(path),
                            f
                        )
                    )

                except Exception:
                    pass

    except Exception:
        return None

    if not files:
        return None

    files.sort(reverse=True)

    # Skip newest file because FFmpeg may still be writing to it
    if len(files) >= 2:
        return files[1][1]

    return files[0][1]


def get_camera_status():

    cameras = {}

    for name, ip in {
        "main": MAIN_CAMERA_IP,
        "mini": MINI_CAMERA_IP
    }.items():

        age = latest_file_age(name)

        cameras[name] = {
            "live": ping_camera(ip),
            "recording": (
                age is not None and
                age < RECORDING_AGE_LIMIT
            ),
            "last_file": latest_recorded_file(name)
        }

    return cameras


def get_current_session():
    """Return only the active session count; do not disclose IPs or login times."""
    out = run(["who", "-u"])
    count = len(out.strip().splitlines()) if out.strip() else 0
    return {"count": count}


def age_string(epoch):

    diff = int(time.time() - epoch)

    if diff < 60:
        return "just now"

    if diff < 3600:
        mins = diff // 60
        return f"{mins} min ago"

    if diff < 86400:
        hrs = diff // 3600
        return f"{hrs} hr ago"

    days = diff // 86400
    return f"{days} day ago"


def get_uptime():

    return run(["uptime", "-p"]).strip()


@app.after_request
def add_security_headers(response):
    """Apply browser security headers to dashboard and API responses."""
    response.headers["X-Content-Type-Options"] = "nosniff"
    response.headers["X-Frame-Options"] = "DENY"
    response.headers["Referrer-Policy"] = "no-referrer"
    response.headers["Permissions-Policy"] = (
        "camera=(), microphone=(), geolocation=()"
    )
    response.headers["Cross-Origin-Resource-Policy"] = "same-origin"

    nonce = getattr(g, "csp_nonce", None)
    if nonce:
        response.headers["Content-Security-Policy"] = (
            "default-src 'none'; "
            f"script-src 'nonce-{nonce}'; "
            f"style-src 'nonce-{nonce}'; "
            "img-src 'self' data:; "
            "connect-src 'self'; "
            "object-src 'none'; "
            "base-uri 'none'; "
            "form-action 'none'; "
            "frame-ancestors 'none'"
        )
    else:
        response.headers["Content-Security-Policy"] = (
            "default-src 'none'; base-uri 'none'; frame-ancestors 'none'"
        )

    return response


@app.route("/", methods=["GET"])
def index():
    nonce = secrets.token_urlsafe(24)
    g.csp_nonce = nonce
    html = HTML.replace("__CSP_NONCE__", nonce)
    response = Response(html, mimetype="text/html")
    response.headers["Cache-Control"] = "no-store"
    return response


@app.route("/api/stats", methods=["GET"])
def stats():
    """Return cached, read-only telemetry without disclosing session details."""
    global _stats_cache
    global _stats_cache_time

    now = time.monotonic()

    try:
        with _stats_cache_lock:
            if (
                _stats_cache is None
                or now - _stats_cache_time >= _STATS_CACHE_TTL
            ):
                _stats_cache = {
                    "cpu": get_cpu_usage(),
                    "cores": get_cpu_cores(),
                    "temp": get_temp(),
                    "gpu_temp": get_gpu_temp(),
                    "ram": get_ram(),
                    "storage": get_storage(),
                    "disk_activity": get_disk_activity(),
                    "network": get_interface_usage(NETWORK_INTERFACE),
                    "tailscale": get_interface_usage("tailscale0"),
                    "immich": get_immich_status(),
                    "cameras": get_camera_status(),
                    "session": get_current_session(),
                    "uptime": get_uptime()
                }
                _stats_cache_time = now

            payload = _stats_cache

        response = jsonify(payload)
        response.headers["Cache-Control"] = "no-store, max-age=0"
        return response

    except Exception:
        app.logger.exception("Dashboard statistics collection failed")
        response = jsonify({"error": "Statistics temporarily unavailable"})
        response.status_code = 503
        response.headers["Cache-Control"] = "no-store, max-age=0"
        return response


idle, total = read_cpu_times()
_last_idle = idle
_last_total = total

get_cpu_cores()

if __name__ == "__main__":

    app.run(
        host="127.0.0.1",
        port=5000,
        debug=False
    )