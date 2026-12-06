"""Shared constants for the PlutoAgentFriend package.

Kept dependency-free so every submodule can import from here without
creating cycles.
"""

import codecs
import os
import pty
import re

# ── File descriptors (match pty module constants) ─────────────────────────────
STDIN_FILENO = pty.STDIN_FILENO   # 0
STDOUT_FILENO = pty.STDOUT_FILENO  # 1

# ── ANSI colour helpers (for stderr messages) ─────────────────────────────────
CYAN = "\033[0;36m"
YELLOW = "\033[0;33m"
GREEN = "\033[0;32m"
DIM = "\033[2m"
BOLD = "\033[1m"
NC = "\033[0m"

# ── Terminal escape sequences for focus event handling ────────────────────────
FOCUS_TRACKING_ENABLE  = b"\x1b[?1004h"
FOCUS_TRACKING_DISABLE = b"\x1b[?1004l"
FOCUS_IN_EVENT  = b"\x1b[I"
FOCUS_OUT_EVENT = b"\x1b[O"

# Bracketed paste mode (DEC private mode 2004).
BRACKETED_PASTE_ENABLE  = b"\x1b[?2004h"
BRACKETED_PASTE_DISABLE = b"\x1b[?2004l"
PASTE_START = b"\x1b[200~"
PASTE_END   = b"\x1b[201~"

# ── Agent state constants ─────────────────────────────────────────────────────
AGENT_STATE_BUSY = "BUSY"
AGENT_STATE_ASKING_USER = "ASKING_USER"
AGENT_STATE_READY = "READY"

# ── ANSI escape stripper ─────────────────────────────────────────────────────
# Covers: CSI (ESC [ ... final), OSC terminated by BEL or ST (ESC \\, e.g.
# OSC-8 hyperlinks), DCS/SOS/PM/APC strings (ESC P/X/^/_ ... ST),
# charset designation (ESC ( B), and two-byte escapes (ESC 7, ESC 8, ESC =).
_ANSI_RE = re.compile(
    r"\x1b\[[0-?]*[ -/]*[@-~]"                 # CSI
    r"|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)"       # OSC ... BEL | ST
    r"|\x1b[PX^_][^\x1b]*\x1b\\"                # DCS / SOS / PM / APC ... ST
    r"|\x1b[ -/]+[0-~]"                         # nF: ESC ( B, ESC # 8, ...
    r"|\x1b[0-~]"                               # Fp / Fe / Fs: ESC 7, ESC 8, ESC =
)
# An escape sequence that has started but not finished at the end of a
# chunk (held back by AnsiStreamDecoder until the rest arrives).
_ANSI_PARTIAL_RE = re.compile(
    r"\x1b(?:\[[0-?]*[ -/]*|\][^\x07\x1b]*\x1b?|[PX^_][^\x1b]*\x1b?|[ -/]*)?\Z"
)
_PARTIAL_MAX = 4096


def strip_ansi(text: str) -> str:
    """Remove ANSI escape sequences from *text* and return the clean string."""
    return _ANSI_RE.sub("", text)


class AnsiStreamDecoder:
    """Decode a PTY byte stream chunk by chunk into ANSI-free text.

    UTF-8 characters and escape sequences split across ``os.read`` chunks
    are held back until complete, instead of being mangled into U+FFFD or
    leaking escape fragments (``]8;;https://...``) into the text.
    """

    def __init__(self):
        self._decoder = codecs.getincrementaldecoder("utf-8")(errors="replace")
        self._tail = ""

    def feed(self, data: bytes) -> str:
        text = self._tail + self._decoder.decode(data)
        self._tail = ""
        m = _ANSI_PARTIAL_RE.search(text)
        if m and len(text) - m.start() <= _PARTIAL_MAX:
            self._tail = text[m.start():]
            text = text[:m.start()]
        return strip_ansi(text)


# ── Default patterns that indicate the agent is asking the user ──────────────
# Matched (case-insensitive) against the LAST non-empty output line only.
DEFAULT_ASK_PATTERNS = [
    r"\?\s*$",
    r"\[y/n\]",
    r"\[yes/no\]",
    r"\(y/n\)",
    r"^\s*enter (?:your )?choice\b",
    r"^\s*(?:please\s+)?select\s+(?:an?|one|the|your)\b.*:\s*$",
    r"^\s*press enter\b",
    r"^\s*type .* to continue",
]

# How long the agent may sit on a question (ASKING_USER, no output, user
# not typing) before injection is allowed anyway. Claude Code prints
# nothing while idle, so a turn that ends with "...update the tests?"
# would otherwise block every Pluto message forever.
ASK_TIMEOUT_S = float(os.environ.get("PLUTO_ASK_TIMEOUT", 120.0))

# How long after last output before considering the agent "idle" (fallback).
SILENCE_TIMEOUT_S = 3.0

# ── Guide-injection timing defaults ──────────────────────────────────────────
GUIDE_STARTUP_DELAY_S = float(os.environ.get("PLUTO_GUIDE_STARTUP_DELAY", 3.0))
GUIDE_READY_GRACE_S = float(os.environ.get("PLUTO_GUIDE_READY_GRACE", 1.5))
GUIDE_MAX_WAIT_S = float(os.environ.get("PLUTO_GUIDE_MAX_WAIT", 60.0))
GUIDE_RETRIES = int(os.environ.get("PLUTO_GUIDE_RETRIES", 2))
GUIDE_RETRY_DELAY_S = float(os.environ.get("PLUTO_GUIDE_RETRY_DELAY", 4.0))
INJECT_SUBMIT_DELAY_S = float(os.environ.get("PLUTO_INJECT_SUBMIT_DELAY", 0.6))
