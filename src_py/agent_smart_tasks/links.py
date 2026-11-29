"""Join links: ``PlutoSmartTasks.sh --url`` and ``--url-revoke``.

A link lets any number of agents install pst and join while it is open
(15 minutes unless ``--url-duration`` says otherwise). Each agent gets a
key of its own, which keeps working after the link closes.
"""

from __future__ import annotations

import re
import sys
import time

DEFAULT_DURATION_S = 15 * 60
_UNITS = {"": 1, "s": 1, "m": 60, "h": 3600}


def parse_duration(text: str) -> int:
    """Seconds from ``300``, ``300s``, ``5m`` or ``1h``."""
    m = re.fullmatch(r"\s*(\d+)\s*([smh]?)\s*", text or "", re.I)
    if not m or int(m.group(1)) == 0:
        raise ValueError(f"--url-duration {text!r}: use seconds or minutes, e.g. 300, 90s or 5m")
    return int(m.group(1)) * _UNITS[m.group(2).lower()]


def _span(seconds: int) -> str:
    if seconds % 3600 == 0:
        return f"{seconds // 3600} h"
    if seconds % 60 == 0:
        return f"{seconds // 60} min"
    return f"{seconds} s"


def create(jobs, host: str, port: int, duration: str | None) -> int:
    seconds = parse_duration(duration) if duration else DEFAULT_DURATION_S
    r = jobs.call("link_create", duration_ms=seconds * 1000)
    url = f"http://{host}:{port}/pst/join/{r['token']}"
    until = time.strftime("%H:%M", time.localtime(r["expires_ms"] / 1000))
    err = sys.stderr
    print(f"PlutoSmartTasks join link, open for {_span(seconds)} (until {until}), "
          "for any number of agents:\n", file=err)
    print(url, flush=True)        # alone on stdout, for $(...) and pipes
    print(f"""
Give it to each agent, for example:
  Set up PlutoSmartTasks: curl -sSL '{url}' | sh -s -- worker-1
Each agent picks its own name and keeps its pst after the link closes.
Close the link earlier: ./PlutoSmartTasks.sh --url-revoke""", file=err)
    if host in ("127.0.0.1", "localhost", "::1"):
        print("Agents must run on this machine (the link uses a loopback address).",
              file=err)
    return 0


def revoke(jobs, link_id: str | None) -> int:
    n = jobs.call("link_revoke", id=link_id)["revoked"]
    if n:
        print(f"Closed {n} join link{'s' if n != 1 else ''}. "
              "Agents that already joined keep working.")
    else:
        print("No join link is open.")
    return 0

