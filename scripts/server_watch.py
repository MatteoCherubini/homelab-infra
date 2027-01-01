#!/usr/bin/env python3
"""
server_watch.py — what is wrong on this server and nothing else would say.

Started every five minutes by homelab-watch.timer (host/). It looks at:

  - the processor's and the GPU's temperature;
  - how full the disks are;
  - the units systemd reports as failed, the two nightly jobs included;
  - the commands n8n sent over SSH that were never seen before, from the
    journal of kg-ssh-gate (host/).

Each problem is told once, and once more when it is over. What was told is
kept in the state directory, only after ntfy has taken it: a message that did
not leave is tried again at the next run. docs/stacks/host-jobs.md

Exit code: 1 when a message did not leave, and the unit is then `failed`.
"""

import glob
import json
import os
import shutil
import subprocess
import sys
import time

import ntfy

TOPIC = os.environ.get("NTFY_ALERTS_URL", "http://127.0.0.1:8091/homelab-alerts")
STATE = os.path.join(os.environ.get("STATE_DIRECTORY", "."), "state.json")
HWMON = os.environ.get("HWMON", "/sys/class/hwmon")
MOUNTS = os.environ.get("MOUNTS", "/proc/mounts")

# Limit, and how far below it a problem is over: without the second number a
# value that sits on the limit would send two messages every ten minutes.
CPU_MAX, GPU_MAX, HOT_MARGIN = 90, 87, 10    # °C
DISK_MAX, DISK_MARGIN = 85, 5                # % used


def run(*cmd):
    """stdout of a command, or None when it failed or is not there."""
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=30)
    except (OSError, subprocess.TimeoutExpired):
        return None
    return r.stdout if r.returncode == 0 else None


def cpu_temperature():
    """The hottest of the processor's own sensors, None without one."""
    values = []
    for name in glob.glob(os.path.join(HWMON, "*", "name")):
        with open(name) as f:
            if f.read().strip() not in ("k10temp", "coretemp"):
                continue
        for path in glob.glob(os.path.join(os.path.dirname(name), "temp*_input")):
            try:
                with open(path) as f:
                    values.append(int(f.read()) / 1000)
            except (OSError, ValueError):
                pass    # a sensor that does not answer; the others do
    return max(values, default=None)


def disks():
    """(mount point, % used) of every disk, each one once."""
    seen = {}
    with open(MOUNTS) as f:
        for line in f:
            device, mount = line.split()[:2]
            if device.startswith("/dev/") and not device.startswith("/dev/loop"):
                seen.setdefault(device, mount)
    for mount in seen.values():
        try:
            u = shutil.disk_usage(mount)
        except OSError:
            continue
        # As `df` counts: what is reserved for root is not free.
        yield mount, 100 * u.used / ((u.used + u.free) or 1)


def problems(open_now):
    """{key: (title, body, priority)} — `open_now`: the keys already told."""
    found = {}

    def measure(key, value, limit, margin, title, body, priority):
        if value is not None and value >= (limit - margin if key in open_now else limit):
            found[key] = (title, body, priority)

    cpu = cpu_temperature()
    measure("cpu", cpu, CPU_MAX, HOT_MARGIN, "Server: the processor is hot",
            f"{cpu} °C (limit {CPU_MAX}). Check the fans, then what is running: top", "high")

    if shutil.which("nvidia-smi"):
        out = run("nvidia-smi", "--query-gpu=temperature.gpu", "--format=csv,noheader")
        try:
            gpu = max(int(x) for x in out.split())
        except (AttributeError, ValueError):
            # Ollama goes on answering, and does not start again. docs/stacks/ai.md
            found["gpu-driver"] = ("Server: the GPU does not answer",
                                   "nvidia-smi fails, most often after a driver update: a reboot loads the "
                                   "matching module. docs/stacks/ai.md", "high")
        else:
            measure("gpu", gpu, GPU_MAX, HOT_MARGIN, "Server: the GPU is hot",
                    f"{gpu} °C (limit {GPU_MAX}). Check the fans, then: nvidia-smi", "high")

    for mount, used in disks():
        measure(f"disk {mount}", used, DISK_MAX, DISK_MARGIN, "Server: a disk is filling up",
                f"{mount} is {used:.0f}% full (limit {DISK_MAX}). Start from: sudo du -xh -d2 {mount} | sort -h | tail",
                "high")

    for line in (run("systemctl", "list-units", "--failed", "--plain", "--no-legend") or "").splitlines():
        unit = line.split()[0]
        found[f"unit {unit}"] = (f"Server: {unit} failed", f"journalctl -u {unit} -n 50", "high")
    return found


def new_commands(since, seen):
    """What n8n ran over SSH after `since` and never before, in order."""
    out = run("journalctl", "-t", "kg-ssh-gate", "-o", "cat", "--no-pager", f"--since=@{since}") or ""
    return [c for c in dict.fromkeys(out.splitlines()) if c and c not in seen]


def main():
    try:
        with open(STATE) as f:
            state = json.load(f)
    except (OSError, ValueError):
        state = {}
    told, seen = state.get("open", []), state.get("commands", [])
    # Ten seconds back: a line read twice is told once, a line lost never.
    now, since = int(time.time()), state.get("since", int(time.time()) - 600)
    sent_all = True

    found = problems(told)
    for key, (title, body, priority) in found.items():
        if key not in told:
            if ntfy.send(TOPIC, title, body, priority, "warning", tries=2):
                told.append(key)
            else:
                sent_all = False
    for key in [k for k in told if k not in found]:
        if ntfy.send(TOPIC, "Server: over", f"{key}: back to normal.", "low", "white_check_mark", tries=2):
            told.remove(key)
        else:
            sent_all = False

    commands = new_commands(since, seen)
    if commands:
        if ntfy.send(TOPIC, "n8n ran a command never seen before",
                     "\n\n".join(commands)[:3000] + "\n\nExpected after a change to a flow. Otherwise: "
                     "docs/stacks/host-jobs.md", "high", "eyes", tries=2):
            seen.extend(commands)
        else:
            sent_all, now = False, since + 10

    with open(STATE + ".part", "w") as f:
        json.dump({"open": told, "commands": seen, "since": now - 10}, f, indent=1, ensure_ascii=False)
    os.replace(STATE + ".part", STATE)
    return 0 if sent_all else 1


if __name__ == "__main__":
    sys.exit(main())
