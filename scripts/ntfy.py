#!/usr/bin/env python3
"""
ntfy.py — one notification, for the jobs the server runs from its own clock.

The token comes from the environment: the units in host/ read it from
/etc/nut/kg-ups.env, the file the UPS handler and the disk alert already use.
docs/stacks/host-jobs.md
"""

import os
import sys
import time
import urllib.error
import urllib.request


def send(url, title, body, priority="default", tags="", tries=6, pause=10):
    """True once ntfy has taken the message, False when it never did."""
    token = os.environ.get("NTFY_TOKEN", "")
    if not token:
        print(f"no NTFY_TOKEN: not sent: {title}", file=sys.stderr)
        return False
    request = urllib.request.Request(url, data=body.encode("utf-8"), headers={
        "Authorization": f"Bearer {token}",
        "Title": title, "Priority": priority, "Tags": tags,
    })
    for left in range(tries - 1, -1, -1):
        try:
            with urllib.request.urlopen(request, timeout=10):
                return True
        except (urllib.error.URLError, OSError) as e:
            print(f"ntfy did not take «{title}»: {e}", file=sys.stderr)
            if left:
                time.sleep(pause)
    return False
