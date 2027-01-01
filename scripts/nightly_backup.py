#!/usr/bin/env python3
"""
nightly_backup.py — tonight's backup, its second attempt, and the message.

Started by homelab-backup.timer (host/), at 02:30. It runs scripts/backup.sh,
reads the JSON report on its stdout, and tries once more two hours later when
the first run failed: a storage provider that answers 503 for a quarter of an
hour should cost a delay, not a night. One notification tells the outcome.

Until 0.16.0 this was an n8n flow. It needed Docker, which is root on this
server, for an account n8n logs in to. docs/backup.md

Exit code: 0 when the outcome was told, good or bad; 1 when nobody was told,
and then the unit is `failed` and server_watch.py says so. Whether the backup
itself worked is the report's and the stamp's to say, not this code's.
"""

import json
import os
import subprocess
import sys
import time

import ntfy

BACKUP = os.path.join(os.path.dirname(os.path.abspath(__file__)), "backup.sh")
TOPIC = os.environ.get("NTFY_JOBS_URL", "http://127.0.0.1:8091/homelab-jobs")
RETRY_AFTER = int(os.environ.get("BACKUP_RETRY_AFTER", 2 * 3600))


def attempt():
    """
    One run, and its report. The script prints one JSON document whatever the
    outcome; anything else — killed, no Docker, a syntax error — becomes an
    error too: a backup that cannot report must never look like a quiet
    success. Its progress, on stderr, goes to the journal.
    """
    try:
        run = subprocess.run([BACKUP, "run"], stdout=subprocess.PIPE, text=True)
    except OSError as e:
        return {"status": "error", "errors": [f"backup.sh did not start: {e}"]}
    try:
        report = json.loads(run.stdout)
        ok = report["status"] == "ok"
    except (ValueError, KeyError, TypeError):
        return {"status": "error", "errors": [f"backup.sh exited {run.returncode} without a report"]}
    if ok and run.returncode != 0:
        report.update(status="error", errors=[f"backup.sh reported ok and exited {run.returncode}"])
    return report


def bullets(errors):
    return "\n".join(f"• {e}" for e in errors)


def message(report, first=None):
    """(title, body, priority, tags) — `first` is the failed first attempt."""
    sets = "\n".join(
        f"{s['name']}: snapshot {s['snapshot']}, +{(s.get('data_added') or 0) / 1048576:.1f} MB, {s['duration_s']}s"
        if s.get("status") == "ok" else f"{s['name']}: FAILED (restic exit {s.get('restic_exit')})"
        for s in report.get("sets") or [])
    before = "First attempt failed:\n" + bullets(first.get("errors") or ["no reason given"]) if first else ""

    if report["status"] == "ok":
        # A night that needed the second attempt is worth seeing, not alarming.
        title = "Homelab - Backup OK (second attempt)" if first else "Homelab - Backup OK"
        parts = [f"{sets}\nDumps: {', '.join(report.get('dumps') or [])}", before]
        priority, tags = ("default" if first else "min"), "floppy_disk"
    else:
        title = "Homelab - Backup FAILED twice"
        parts = [bullets(report.get("errors") or ["no reason given"]), sets, before,
                 "On the server: journalctl -u homelab-backup, then `make backup`. docs/backup.md"]
        priority, tags = "urgent", "rotating_light"
    return title, "\n\n".join(p for p in parts if p), priority, tags


def main():
    first, report = None, attempt()
    if report["status"] != "ok":
        first = report
        print(f"first attempt failed, again in {RETRY_AFTER} s:\n{bullets(first.get('errors') or [])}",
              file=sys.stderr)
        time.sleep(RETRY_AFTER)
        report = attempt()
    title, body, priority, tags = message(report, first)
    print(f"{title}\n{body}", file=sys.stderr)
    return 0 if ntfy.send(TOPIC, title, body, priority, tags) else 1


if __name__ == "__main__":
    sys.exit(main())
