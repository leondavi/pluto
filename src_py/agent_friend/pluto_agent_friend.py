#!/usr/bin/env python3
"""
pluto_agent_friend.py — PTY-based I/O wrapper for AI agent CLIs.

PlutoAgentFriend sits between the user's terminal and an agent CLI process,
transparently proxying all I/O while injecting Pluto coordination messages
when the agent is idle.

Architecture
============

    User terminal  ←→  TerminalProxy  ←→  Agent CLI (via PTY)
                            │
                    AgentStateDetector   (parses stdout → BUSY / ASKING / READY)
                            │
                    PlutoConnection      (peek/ack the Pluto inbox)
                            │
                    MessageFormatter     (formats messages as natural-language)

The implementation is split across several modules inside the
``agent_friend`` package:

    constants.py          Shared ANSI / escape / timing constants
    events.py             Which Pluto events are noise vs. actionable
    terminal_proxy.py     TerminalProxy (low-level PTY management)
    state_detector.py     AgentStateDetector
    message_formatter.py  MessageFormatter
    pluto_connection.py   PlutoConnection (peek/ack + in-flight buffer)
    frameworks.py         Framework detection + config helpers
    startup_injection.py  Guide / role injection on startup
    cli.py                Command-line entry point (main)
    pluto_agent_friend.py (this file) — PlutoAgentFriend orchestrator

Injection Modes
===============

    auto    — Inject as soon as the agent is READY and no user input pending.
    confirm — Announce each new message once; inject it after 10 s with the
              agent idle and no typing (typing postpones it).
    manual  — Show notification only; at-most-once (messages are acked).

Delivery is at-least-once in auto/confirm mode: a message is acked only
after its text was seen echoed in the agent's input and Enter was sent.

Usage
=====

    python3 pluto_agent_friend.py --agent-id coder-1 -- claude
    python3 pluto_agent_friend.py --agent-id coder-1 --framework copilot --mode confirm
    python3 pluto_agent_friend.py --agent-id coder-1 --framework aider
"""

import json
import logging
import os
import signal
import sys
import threading
import time

# ── Package-path bootstrap ────────────────────────────────────────────────────
# Allow running the file as a script (``python3 pluto_agent_friend.py``)
# AND as a package member (``from agent_friend.pluto_agent_friend import …``).
_THIS_DIR = os.path.dirname(os.path.abspath(__file__))
_SRC_PY = os.path.abspath(os.path.join(_THIS_DIR, ".."))
if _SRC_PY not in sys.path:
    sys.path.insert(0, _SRC_PY)


def _read_version() -> str:
    """Read the version string from VERSION.md two levels above this file."""
    for candidate in (
        os.path.join(_THIS_DIR, "..", "..", "VERSION.md"),
        os.path.join(_THIS_DIR, "..", "VERSION.md"),
    ):
        try:
            with open(os.path.normpath(candidate)) as _f:
                v = _f.readline().strip()
                if v:
                    return v
        except OSError:
            pass
    return "unknown"


__version__: str = _read_version()


# ── Re-export public API (backward compatibility) ────────────────────────────
# Tests and external code import many symbols directly from this module.
from agent_friend.constants import (  # noqa: E402,F401
    AGENT_STATE_ASKING_USER,
    AGENT_STATE_BUSY,
    AGENT_STATE_READY,
    ASK_TIMEOUT_S,
    BOLD,
    CYAN,
    DIM,
    FOCUS_IN_EVENT,
    FOCUS_OUT_EVENT,
    FOCUS_TRACKING_DISABLE,
    FOCUS_TRACKING_ENABLE,
    GREEN,
    GUIDE_MAX_WAIT_S,
    GUIDE_READY_GRACE_S,
    GUIDE_RETRIES,
    GUIDE_RETRY_DELAY_S,
    GUIDE_STARTUP_DELAY_S,
    INJECT_SUBMIT_DELAY_S,
    NC,
    SILENCE_TIMEOUT_S,
    YELLOW,
    strip_ansi,
)
from agent_friend.events import is_noise  # noqa: E402
from agent_friend.frameworks import (  # noqa: E402,F401
    KNOWN_FRAMEWORKS,
    check_pluto_status,
    detect_available_frameworks,
    get_framework_cmd,
    get_framework_model_flag,
    get_framework_ready_pattern,
    list_roles,
    load_pluto_config,
    load_role,
)
from agent_friend.message_formatter import (  # noqa: E402,F401
    INJECT_FORMAT_DETERMINISTIC,
    INJECT_FORMAT_NATURAL,
    INJECT_FORMATS,
    MessageFormatter,
)
from agent_friend.pluto_connection import PlutoConnection  # noqa: E402
from agent_friend.startup_injection import StartupInjectionMixin  # noqa: E402
from agent_friend.state_detector import AgentStateDetector  # noqa: E402
from agent_friend.terminal_proxy import TerminalProxy  # noqa: E402
from pluto_client_def import DEFAULT_HTTP_PORT  # noqa: E402
from utils.snapshot_helper import (  # noqa: E402,F401
    DEFAULT_AUTO_SNAPSHOT_INTERVAL_S,
    DEFAULT_SNAPSHOT_DIR,
    AutoSnapshotter,
    clean_snapshots,
    resolve_resume_path,
)

logger = logging.getLogger("pluto_agent_friend")

#: Largest batch typed into the agent at once (oldest first).
MAX_INJECT = 10
#: Confirm mode: idle + no-typing window before a pending batch is typed.
CONFIRM_WINDOW_S = 10.0
#: After this many unconfirmed echoes in a row, try once with Enter anyway.
MAX_UNCONFIRMED_ECHOES = 3
#: How long to watch for the agent reacting to a blind Enter.
SUBMIT_OBSERVE_S = 5.0


class _StatusLogHandler(logging.Handler):
    """Route log records through the proxy's synchronized status writer.

    While the agent's TUI owns the terminal (raw mode), a plain stderr
    StreamHandler would print in the middle of a frame and with bare
    ``\\n`` line ends; this handler goes through ``write_status`` instead.
    """

    def __init__(self, write, level):
        super().__init__(level)
        self._write = write
        self.setFormatter(logging.Formatter("%(name)s: %(message)s"))

    def emit(self, record):
        try:
            text = self.format(record).replace("\n", "\r\n")
            self._write(f"\r\n{DIM}[pluto-friend] {text}{NC}\r\n")
        except Exception:
            self.handleError(record)


# ═══════════════════════════════════════════════════════════════════════════════
#  PlutoAgentFriend — Top-level orchestrator
# ═══════════════════════════════════════════════════════════════════════════════

class PlutoAgentFriend(StartupInjectionMixin, TerminalProxy):
    """
    Launch an agent CLI in a PTY with Pluto coordination.

    Inherits from :class:`TerminalProxy` for the core I/O loop and composes
    :class:`AgentStateDetector`, :class:`PlutoConnection`, and
    :class:`MessageFormatter` for the higher-level behaviour.
    """

    def __init__(
        self,
        cmd: list[str],
        agent_id: str,
        pluto_host: str = "localhost",
        pluto_http_port: int = DEFAULT_HTTP_PORT,
        ready_pattern: str | None = None,
        ask_patterns: list[str] | None = None,
        mode: str = "auto",
        poll_timeout: int = 15,
        silence_timeout: float = SILENCE_TIMEOUT_S,
        guide_file: str | None = None,
        guide_startup_delay: float = GUIDE_STARTUP_DELAY_S,
        guide_ready_grace: float = GUIDE_READY_GRACE_S,
        guide_max_wait: float = GUIDE_MAX_WAIT_S,
        guide_retries: int = GUIDE_RETRIES,
        guide_retry_delay: float = GUIDE_RETRY_DELAY_S,
        inject_submit_delay: float = INJECT_SUBMIT_DELAY_S,
        role_file: str | None = None,
        inject_format: str = INJECT_FORMAT_NATURAL,
        restore_path: str | None = None,
        snapshot_dir: str = DEFAULT_SNAPSHOT_DIR,
        auto_snapshot_enabled: bool = True,
        auto_snapshot_interval_s: int = DEFAULT_AUTO_SNAPSHOT_INTERVAL_S,
        ask_timeout: float = ASK_TIMEOUT_S,
        verbose: bool = False,
    ):
        super().__init__(cmd)

        if inject_format not in INJECT_FORMATS:
            raise ValueError(
                f"inject_format must be one of {INJECT_FORMATS!r}, "
                f"got {inject_format!r}"
            )

        self.agent_id = agent_id
        self.mode = mode
        self.inject_format = inject_format
        self.verbose = verbose
        self.guide_file = guide_file
        self.role_file = role_file
        self.restore_path = restore_path
        self.restore_summary: dict | None = None
        self.snapshot_dir = snapshot_dir
        self.auto_snapshot_enabled = auto_snapshot_enabled
        self.auto_snapshot_interval_s = auto_snapshot_interval_s
        self.autosnap: AutoSnapshotter | None = None
        self.guide_startup_delay = guide_startup_delay
        self.guide_ready_grace = guide_ready_grace
        self.guide_max_wait = guide_max_wait
        self.guide_retries = max(0, guide_retries)
        self.guide_retry_delay = guide_retry_delay
        self.inject_submit_delay = inject_submit_delay

        self.detector = AgentStateDetector(
            ready_pattern=ready_pattern,
            ask_patterns=ask_patterns,
            silence_timeout=silence_timeout,
            ask_timeout=ask_timeout,
            verbose=verbose,
        )
        self.pluto = PlutoConnection(
            agent_id=agent_id,
            host=pluto_host,
            http_port=pluto_http_port,
            poll_timeout=poll_timeout,
            verbose=verbose,
            on_status=self._notify,
            on_reregistered=self._on_pluto_reregistered,
        )
        self.formatter = MessageFormatter()

        self._injection_thread: threading.Thread | None = None
        self._init_startup_injection(
            n_injectors=int(bool(guide_file)) + int(bool(role_file)))
        # Consecutive injections whose echo was not seen (see _inject_text).
        self._inject_failures = 0
        self._inject_retry_at = 0.0
        # Short notices for the agent (new token after a re-register).
        self._notice_lock = threading.Lock()
        self._notice: str | None = None
        # Confirm mode: ids of buffered messages already announced.
        self._confirm_announced: set[int] = set()
        self._confirm_since = 0.0

    # ── Public entry point ────────────────────────────────────────────────

    def run(self) -> int:
        """Run the full PlutoAgentFriend lifecycle.  Returns the child exit code."""
        self._print_banner()

        self._pluto_env = {
            "PLUTO_AGENT_ID": self.agent_id,
            "PLUTO_HOST": str(self.pluto.host),
            "PLUTO_HTTP_PORT": str(self.pluto.http_port),
            "PLUTO_WRAPPER": "PlutoAgentFriend",
        }
        if self.pluto.connect():
            self._info(
                f"Connected to Pluto at {self.pluto.host}:{self.pluto.http_port} "
                f"(token: {self.pluto.token}...)"
            )
            if self.restore_path:
                self._apply_restore_snapshot()
            self._pluto_env["PLUTO_AGENT_ID"] = self.pluto.agent_id
            self._pluto_env["PLUTO_TOKEN"] = self.pluto.full_token
        else:
            self._info(
                f"Pluto not reachable at {self.pluto.host}:{self.pluto.http_port}; "
                f"starting the agent anyway and retrying in the background"
            )

        self.spawn()

        self.sync_window_size()
        signal.signal(signal.SIGWINCH, self._handle_sigwinch)
        # Forward termination signals to the child and tear down cleanly.
        # SIGINT (Ctrl-C) is normally delivered to the child via the PTY when
        # the terminal is in raw mode; these handlers cover the cases where
        # the wrapper process itself receives the signal.
        signal.signal(signal.SIGTERM, self._handle_shutdown_signal)
        signal.signal(signal.SIGHUP, self._handle_shutdown_signal)
        signal.signal(signal.SIGINT, self._handle_shutdown_signal)

        exit_code = 1
        root = logging.getLogger()
        saved_handlers = root.handlers[:]
        root.handlers = [_StatusLogHandler(
            self.write_status, logging.DEBUG if self.verbose else logging.WARNING)]
        try:
            self.enter_raw_mode()
            self._running = True
            self._start_background_threads()
            self.copy_loop(timeout=0.5)
            # Child pipe closed — reap with a bounded wait so a wedged
            # child can never hang the wrapper.
            exit_code = self.wait_child(timeout=5.0, escalate_after=2.0)
        except Exception as exc:
            logger.error("I/O loop error: %s", exc)
        finally:
            self._shutdown()
            root.handlers = saved_handlers
        return exit_code

    def _start_background_threads(self) -> None:
        if self.auto_snapshot_enabled:
            self.autosnap = AutoSnapshotter(
                save_fn=self.pluto.save_snapshot_files,
                snapshot_dir=self.snapshot_dir,
                interval_s=self.auto_snapshot_interval_s,
                label="pluto-agent-auto-snapshot",
            )
            self.autosnap.start()
            self._info(
                f"Auto-snapshot enabled: every {self.autosnap.interval_s}s "
                f"→ {self.snapshot_dir}"
            )

        # Always poll: the poll thread (re)connects with backoff when the
        # server is down at startup or goes away later.
        self.pluto.start_polling()
        self._injection_thread = threading.Thread(
            target=self._injection_loop, daemon=True, name="inject"
        )
        self._injection_thread.start()

        if self.guide_file:
            threading.Thread(
                target=self._guide_injection_loop, daemon=True,
                name="guide-inject",
            ).start()
        if self.role_file:
            threading.Thread(
                target=self._role_injection_loop, daemon=True,
                name="role-inject",
            ).start()

    def _shutdown(self) -> None:
        """Tear down in reverse order; every step tolerates partial startup."""
        if self.autosnap is not None:
            try:
                self.autosnap.stop(take_final=True)
            except Exception as exc:
                logger.debug("auto-snapshot stop failed: %s", exc)
        self.stop()
        self.restore_terminal()
        was_connected = self.pluto.connected
        self.pluto.disconnect()
        if self._master_fd >= 0:
            try:
                os.close(self._master_fd)
            except OSError:
                pass
            self._master_fd = -1
        if was_connected:
            self._info("Disconnected from Pluto")

    # ── TerminalProxy hooks ───────────────────────────────────────────────

    def on_agent_output(self, data: bytes) -> None:
        """Feed agent output to the state detector."""
        self.detector.analyse_output(data)

    def on_user_input(self, data: bytes) -> None:
        """Record that the user is actively typing."""
        self.detector.record_user_input()

    # ── Pluto connection callbacks ────────────────────────────────────────

    def _on_pluto_reregistered(self, info: dict) -> None:
        """Tell the agent its identity/token after a (re)connect.

        The token in the guide and in $PLUTO_TOKEN is dead after the
        server forgot the session; the agent must use the new one.
        """
        host, port = self.pluto.host, self.pluto.http_port
        if info.get("first_connect"):
            text = (
                f"[Pluto] PlutoAgentFriend is now connected to the Pluto server "
                f"at http://{host}:{port}. Your agent ID is \"{info['agent_id']}\" "
                f"and your session token is {info['token']}. Do NOT register "
                f"again. Incoming messages will be injected automatically."
            )
        else:
            why = ("the server restarted" if info.get("epoch_changed")
                   else "the session expired")
            text = (
                f"[Pluto] Your Pluto session was re-established because {why}. "
                f"Your agent ID is \"{info['agent_id']}\" and your NEW session "
                f"token is {info['token']}; the previous token (including "
                f"$PLUTO_TOKEN) no longer works. Do NOT register again. "
                f"Re-acquire any locks you were holding if you still need them."
            )
        if self.mode == "manual":
            self._notify(text)
            return
        with self._notice_lock:
            self._notice = text  # a newer notice supersedes an older one

    # ── Injection logic ───────────────────────────────────────────────────

    def _injection_loop(self) -> None:
        """Background: inject pending notices / Pluto messages when ready."""
        logger.debug("Injection loop started")
        while self._running:
            time.sleep(0.5)
            if not self._startup_done.is_set():
                continue  # never type messages ahead of the guide / role
            with self._notice_lock:
                notice = self._notice
            if notice is None and not self.pluto.has_messages():
                continue
            if time.monotonic() < self._inject_retry_at:
                continue
            if not self.detector.is_ready_for_injection():
                if self.verbose:
                    logger.debug(
                        "Pending input but agent not ready (state=%s, silence=%.1fs)",
                        self.detector.state,
                        time.monotonic() - self.detector._last_output_time,
                    )
                continue

            if notice is not None:
                if self._inject_text(notice):
                    with self._notice_lock:
                        if self._notice is notice:
                            self._notice = None
                continue

            messages = self.pluto.drain_messages()[:MAX_INJECT]
            if not messages:
                continue
            if self.mode == "auto":
                self._do_inject(messages)
            elif self.mode == "confirm":
                self._confirm_then_inject(messages)
            elif self.mode == "manual":
                # Notification-only: at-most-once by design.
                self._notify_pending(messages)
                self.pluto.confirm_delivered(messages)

    def _inject_text(self, prompt: str) -> bool:
        """Type *prompt* into the agent and submit it; True once submitted.

        Submission is only claimed when it was observed: the text's echo
        appeared in the agent's input (then Enter is queued behind it), or,
        after repeated echo misses, Enter was sent blind and the agent
        reacted with new output. A miss clears the input line (Ctrl-U) so
        the next attempt does not stack a second copy, unless the user
        typed meanwhile — their draft is never cleared or submitted.
        """
        started = time.monotonic()
        blind = self._inject_failures >= MAX_UNCONFIRMED_ECHOES
        ok = self.inject_and_submit_when_echoed(prompt, submit_on_timeout=False)
        user_typed = self.detector.user_typed_since(started)
        if not ok and blind and not user_typed:
            # The TUI may not echo text in a recognisable form. Submit once
            # and accept it only if the agent visibly reacts.
            self._enqueue(b"\r")
            self._wait_ibuf_drained(time.monotonic() + 2.0)
            ok = self._agent_reacted_since(time.monotonic())
        if ok:
            self._inject_failures = 0
            self._inject_retry_at = 0.0
            self.detector.state = AGENT_STATE_BUSY
            return True

        self._inject_failures += 1
        if user_typed:
            self._notify("Pluto injection postponed: you typed while it was "
                         "being entered (your input was left untouched)")
        else:
            self.clear_input_line()
        backoff = min(60.0, 2.0 * (2 ** min(self._inject_failures, 5)))
        self._inject_retry_at = time.monotonic() + backoff
        logger.info("Injection not confirmed (attempt %d); retrying in %.0fs",
                       self._inject_failures, backoff)
        return False

    def _agent_reacted_since(self, t: float) -> bool:
        end = t + SUBMIT_OBSERVE_S
        while self._running and time.monotonic() < end:
            if self.detector._last_output_time > t:
                return True
            time.sleep(0.1)
        return False

    def _do_inject(self, messages: list[dict]) -> bool:
        """Format and inject messages; ack only after observed submission."""
        prompt = self.formatter.format(messages, mode=self.inject_format)
        if not prompt:
            # Nothing renders. Only pure noise may be settled; anything else
            # stays buffered (it should not happen: see agent_friend.events).
            noise = [m for m in messages if is_noise(m)]
            if noise:
                self.pluto.confirm_delivered(noise)
            if len(noise) != len(messages):
                logger.warning("%d message(s) rendered empty; left buffered",
                               len(messages) - len(noise))
            return False
        self._info(
            f"Injecting {len(messages)} message(s) from Pluto "
            f"({self.inject_format})"
        )
        if self._inject_text(prompt):
            self.pluto.confirm_delivered(messages)
            for m in messages:
                self._confirm_announced.discard(id(m))
            return True
        return False

    def _notify_pending(self, messages: list[dict]) -> None:
        """Show the user a preview of pending messages."""
        for msg in messages:
            event = msg.get("event", "message")
            sender = msg.get("from", "unknown")
            payload = msg.get("payload", {})
            preview = json.dumps(payload)[:80]
            self._notify(f"Pending [{event}] from {sender}: {preview}")

    def _confirm_then_inject(self, messages: list[dict]) -> None:
        """Confirm mode: announce new messages once, inject after a quiet window.

        Each message is announced a single time. The batch is typed into
        the agent once the agent has been idle and the user has not typed
        for ``CONFIRM_WINDOW_S``; any keystroke restarts the window.
        """
        new = [m for m in messages if id(m) not in self._confirm_announced]
        if new:
            self._notify_pending(new)
            self._notify(
                f"{len(new)} Pluto message(s) will be typed into the agent "
                f"after {CONFIRM_WINDOW_S:.0f}s without typing. Keep typing "
                f"to postpone; run with --mode manual to never inject."
            )
            self._confirm_announced.update(id(m) for m in new)
            self._confirm_since = time.monotonic()
            return
        quiet_since = max(self._confirm_since, self.detector._user_typing_time)
        if time.monotonic() - quiet_since < CONFIRM_WINDOW_S:
            return
        self._do_inject(messages)

    # Backward-compatible name.
    _wait_confirm_then_inject = _confirm_then_inject

    # ── Signals ───────────────────────────────────────────────────────────

    def _handle_sigwinch(self, _signum, _frame) -> None:
        """Propagate terminal resize to the child PTY."""
        self.sync_window_size()
        try:
            os.kill(self._child_pid, signal.SIGWINCH)
        except OSError:
            pass

    def _handle_shutdown_signal(self, signum, _frame) -> None:
        """Forward a shutdown signal to the child and break the copy loop.

        Installed for SIGINT / SIGTERM / SIGHUP.  In raw-mode the user's
        Ctrl-C is delivered to the child via the PTY, so this handler
        only fires for signals sent directly to the wrapper process
        (e.g. ``kill <pid>``, parent shell exit, Ctrl-C before raw mode).
        """
        name = {
            signal.SIGINT: "SIGINT",
            signal.SIGTERM: "SIGTERM",
            signal.SIGHUP: "SIGHUP",
        }.get(signum, str(signum))
        logger.debug("Received %s — shutting down", name)
        sig_to_child = signal.SIGHUP if signum == signal.SIGHUP \
            else signal.SIGTERM if signum == signal.SIGTERM \
            else signal.SIGINT
        self._signal_child(sig_to_child)
        self._running = False

    # ── User-facing output helpers ────────────────────────────────────────

    def _print_banner(self) -> None:
        """Print startup information to stderr."""
        guide_str = os.path.basename(self.guide_file) if self.guide_file else "none"
        self.write_status(
            f"\r\n{CYAN}[pluto-friend]{NC} Agent wrapper starting\r\n"
            f"{CYAN}[pluto-friend]{NC} Agent ID  : {BOLD}{self.agent_id}{NC}\r\n"
            f"{CYAN}[pluto-friend]{NC} Command   : {' '.join(self.cmd)}\r\n"
            f"{CYAN}[pluto-friend]{NC} Mode      : {self.mode}\r\n"
            f"{CYAN}[pluto-friend]{NC} Guide     : {guide_str}\r\n"
            f"{CYAN}[pluto-friend]{NC} Pluto     : "
            f"{self.pluto.host}:{self.pluto.http_port}\r\n"
        )

    def _apply_restore_snapshot(self) -> None:
        """Load --restore .plut and call restore_from_snapshot. Best-effort."""
        try:
            with open(self.restore_path, encoding="utf-8") as f:
                plut = json.load(f)
        except Exception as exc:
            self._info(f"--restore: cannot read {self.restore_path}: {exc}")
            return
        snap_id = plut.get("agent_id")
        if snap_id and snap_id != self.pluto.agent_id:
            self._info(
                f"--restore: snapshot agent_id {snap_id!r} differs from "
                f"registered {self.pluto.agent_id!r} — locks will land in lost_locks."
            )
        try:
            result = self.pluto.restore_from_snapshot(plut)
        except Exception as exc:
            self._info(f"--restore: restore_from_snapshot failed: {exc}")
            return
        self.restore_summary = result
        self._info(
            f"Restored from {self.restore_path} — "
            f"reclaimed={len(result.get('reclaimed_locks', []))} "
            f"lost={len(result.get('lost_locks', []))}"
        )

    def _info(self, msg: str) -> None:
        """Print an informational line without tearing the agent's TUI."""
        self.write_status(f"\r\n{CYAN}[pluto-friend]{NC} {msg}\r\n")

    def _notify(self, msg: str) -> None:
        """Print a notification line without tearing the agent's TUI."""
        self.write_status(f"\r\n{YELLOW}[pluto-friend]{NC} {msg}\r\n")


def main() -> None:
    """Command-line entry point (implemented in :mod:`agent_friend.cli`)."""
    from agent_friend.cli import main as _main
    _main()


if __name__ == "__main__":
    main()
