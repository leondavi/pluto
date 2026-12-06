"""TerminalProxy — low-level PTY management for PlutoAgentFriend.

Spawns a child process inside a PTY and proxies I/O to/from the real
terminal.  Handles non-blocking reads/writes, focus-event interception
(for Ink-based TUIs), and deterministic inject-with-echo-confirmation.
"""

import fcntl
import logging
import os
import pty
import re
import select
import signal
import sys
import termios
import threading
import time
import tty

from agent_friend.constants import (
    BRACKETED_PASTE_DISABLE,
    BRACKETED_PASTE_ENABLE,
    FOCUS_IN_EVENT,
    FOCUS_OUT_EVENT,
    FOCUS_TRACKING_DISABLE,
    FOCUS_TRACKING_ENABLE,
    INJECT_SUBMIT_DELAY_S,
    PASTE_END,
    PASTE_START,
    STDIN_FILENO,
    STDOUT_FILENO,
    strip_ansi,
)

logger = logging.getLogger("pluto_agent_friend")


class TerminalProxy:
    """
    Spawn a child process inside a PTY and proxy I/O to/from the real terminal.

    This class mirrors the logic of Python's :func:`pty.spawn` / :func:`pty._copy`
    with two critical improvements over a naive approach:

    * The PTY master fd is set to **non-blocking** so writes never stall the
      event loop (which would freeze keyboard input).
    * Read and write operations are **buffered**: data is accumulated in
      ``_ibuf`` (stdin → master) and ``_obuf`` (master → stdout), and
      ``select()`` is used for *both* read-readiness and write-readiness.

    Subclasses can override :meth:`on_agent_output` to inspect every chunk
    the agent writes to its stdout/stderr.

    Threading: background threads (injectors, the Pluto poller) only append
    to ``_ibuf`` via :meth:`_enqueue` under ``_io_lock``; the copy loop is
    the only writer to the PTY and to the terminal. Status lines from other
    threads go through :meth:`write_status`, which the copy loop emits
    between agent output chunks, so they never land inside an escape
    sequence the TUI is drawing. Whole inject+submit sequences hold
    ``_inject_lock`` so two injectors cannot interleave their text.
    """

    _HIGH_WATER = 4096
    #: Hold status lines until agent output has paused this long ...
    _STATUS_QUIET_S = 0.05
    #: ... but never longer than this.
    _STATUS_MAX_DELAY_S = 1.0

    _ALT_SCREEN_ON = (b"\x1b[?1049h", b"\x1b[?1047h", b"\x1b[?47h")
    _ALT_SCREEN_OFF = (b"\x1b[?1049l", b"\x1b[?1047l", b"\x1b[?47l")
    _CURSOR_HIDE = b"\x1b[?25l"
    _CURSOR_SHOW = b"\x1b[?25h"

    def __init__(self, cmd: list[str]):
        self.cmd = cmd
        self._child_pid: int = 0
        self._master_fd: int = -1
        self._old_tty_attrs = None
        self._running = False

        self._ibuf = b""
        self._obuf = b""
        self._io_lock = threading.Lock()
        self._inject_lock = threading.RLock()
        self._status_buf = b""
        self._status_since = 0.0
        self._last_agent_output = 0.0
        self._loop_active = False

        self._echo_buf: bytes = b""
        self._echo_total: int = 0
        self._echo_buf_max: int = 65536

        self._focus_tracking_active = False
        self._bracketed_paste_active = False
        self._alt_screen_active = False
        self._cursor_hidden = False

    # ── Child lifecycle ───────────────────────────────────────────────────

    def spawn(self) -> None:
        """Fork a PTY and exec *self.cmd* in the child process."""
        parent_attrs = None
        try:
            parent_attrs = termios.tcgetattr(STDIN_FILENO)
        except termios.error:
            pass

        self._child_pid, self._master_fd = pty.fork()
        if self._child_pid == 0:
            if hasattr(self, '_pluto_env'):
                for k, v in self._pluto_env.items():
                    os.environ[k] = v
            os.execvp(self.cmd[0], self.cmd)
            os._exit(127)

        if parent_attrs is not None:
            try:
                termios.tcsetattr(self._master_fd, termios.TCSANOW,
                                  parent_attrs)
            except termios.error:
                pass

    def wait_child(self, timeout: float | None = None,
                   escalate_after: float = 2.0) -> int:
        """Wait for the child to exit and return its exit code.

        If *timeout* is given (seconds), the wait is bounded.  After
        *escalate_after* seconds with no exit, SIGTERM is sent; if the
        child still hasn't exited by *timeout*, SIGKILL is sent.
        """
        if timeout is None:
            try:
                _, status = os.waitpid(self._child_pid, 0)
            except (ChildProcessError, OSError):
                return 1
            if os.WIFEXITED(status):
                return os.WEXITSTATUS(status)
            if os.WIFSIGNALED(status):
                return 128 + os.WTERMSIG(status)
            return 1

        deadline = time.monotonic() + timeout
        sent_term = False
        sent_kill = False
        while True:
            try:
                pid, status = os.waitpid(self._child_pid, os.WNOHANG)
            except (ChildProcessError, OSError):
                return 1
            if pid != 0:
                if os.WIFEXITED(status):
                    return os.WEXITSTATUS(status)
                if os.WIFSIGNALED(status):
                    return 128 + os.WTERMSIG(status)
                return 1
            now = time.monotonic()
            if not sent_term and now >= deadline - (timeout - escalate_after):
                self._signal_child(signal.SIGTERM)
                sent_term = True
            if not sent_kill and now >= deadline:
                self._signal_child(signal.SIGKILL)
                sent_kill = True
                deadline = now + 1.0  # brief reap window after SIGKILL
            time.sleep(0.05)

    def _signal_child(self, sig: int) -> None:
        """Send *sig* to the child process, ignoring failures."""
        if self._child_pid <= 0:
            return
        try:
            os.kill(self._child_pid, sig)
        except (ProcessLookupError, PermissionError, OSError):
            pass

    # ── Terminal setup / teardown ─────────────────────────────────────────

    def enter_raw_mode(self) -> None:
        """Save the current terminal attributes and switch stdin to raw mode."""
        try:
            self._old_tty_attrs = termios.tcgetattr(STDIN_FILENO)
            tty.setraw(STDIN_FILENO)
        except termios.error:
            self._old_tty_attrs = None

    def restore_terminal(self) -> None:
        """Restore the terminal to its state before :meth:`enter_raw_mode`.

        Also undoes modes the child may have left on when it died: the
        alternate screen, bracketed paste and a hidden cursor.
        """
        seq = b""
        if self._bracketed_paste_active:
            seq += BRACKETED_PASTE_DISABLE
            self._bracketed_paste_active = False
        if self._alt_screen_active:
            seq += b"\x1b[?1049l"
            self._alt_screen_active = False
        if self._cursor_hidden:
            seq += self._CURSOR_SHOW
            self._cursor_hidden = False
        if seq:
            try:
                os.write(STDOUT_FILENO, seq)
            except OSError:
                pass
        if self._old_tty_attrs is not None:
            try:
                termios.tcsetattr(STDIN_FILENO, termios.TCSAFLUSH,
                                  self._old_tty_attrs)
            except termios.error:
                pass

    def sync_window_size(self) -> None:
        """Copy the real terminal's window size to the PTY."""
        try:
            ws = fcntl.ioctl(STDOUT_FILENO, termios.TIOCGWINSZ, b"\x00" * 8)
            fcntl.ioctl(self._master_fd, termios.TIOCSWINSZ, ws)
        except (OSError, termios.error):
            pass

    # ── Main I/O loop ─────────────────────────────────────────────────────

    def _filter_agent_output(self, data: bytes) -> bytes:
        """Intercept focus-tracking / bracketed-paste control sequences
        in agent output before forwarding to the real terminal."""
        if FOCUS_TRACKING_ENABLE in data:
            data = data.replace(FOCUS_TRACKING_ENABLE, b"")
            if not self._focus_tracking_active:
                self._focus_tracking_active = True
                self._enqueue(FOCUS_IN_EVENT)
                logger.debug("Intercepted focus-tracking enable; "
                             "sent focus-in to child")
        if FOCUS_TRACKING_DISABLE in data:
            data = data.replace(FOCUS_TRACKING_DISABLE, b"")
            self._focus_tracking_active = False
        if BRACKETED_PASTE_ENABLE in data:
            self._bracketed_paste_active = True
            logger.debug("Bracketed paste mode enabled by agent")
        if BRACKETED_PASTE_DISABLE in data:
            self._bracketed_paste_active = False
            logger.debug("Bracketed paste mode disabled by agent")
        if b"\x1b[?" in data:
            for on in self._ALT_SCREEN_ON:
                if on in data:
                    self._alt_screen_active = True
            for off in self._ALT_SCREEN_OFF:
                if off in data and data.rfind(off) > max(
                        data.rfind(o) for o in self._ALT_SCREEN_ON):
                    self._alt_screen_active = False
            hide, show = data.rfind(self._CURSOR_HIDE), data.rfind(self._CURSOR_SHOW)
            if hide != show:
                self._cursor_hidden = hide > show
        return data

    def _filter_stdin(self, data: bytes) -> bytes:
        """Drop outer-terminal focus-out events before forwarding to the child."""
        if FOCUS_OUT_EVENT in data:
            data = data.replace(FOCUS_OUT_EVENT, b"")
            logger.debug("Filtered focus-out event from stdin")
        return data

    # ── Thread-safe input queue / status output ──────────────────────────

    def _enqueue(self, data: bytes) -> None:
        """Append *data* to the bytes bound for the agent (any thread)."""
        with self._io_lock:
            self._ibuf += data

    def _ibuf_pending(self) -> bool:
        with self._io_lock:
            return bool(self._ibuf)

    def _wait_ibuf_drained(self, deadline: float, poll: float = 0.02) -> bool:
        while self._ibuf_pending():
            if time.monotonic() >= deadline:
                return False
            time.sleep(poll)
        return True

    def write_status(self, text: str) -> None:
        """Show a wrapper status line without corrupting the agent's TUI.

        While the copy loop runs, the line is queued and written by the
        loop between agent output chunks; otherwise it goes straight to
        stderr. *text* should already include its ``\\r\\n`` framing.
        """
        data = text.encode("utf-8", "replace")
        with self._io_lock:
            if self._loop_active:
                if not self._status_buf:
                    self._status_since = time.monotonic()
                self._status_buf += data
                return
        try:
            sys.stderr.write(text)
            sys.stderr.flush()
        except (OSError, ValueError):
            pass

    def _take_status(self, now: float) -> bytes:
        """Return queued status bytes if now is a safe moment to print them."""
        with self._io_lock:
            if not self._status_buf or self._obuf:
                return b""
            quiet = now - self._last_agent_output >= self._STATUS_QUIET_S
            overdue = now - self._status_since >= self._STATUS_MAX_DELAY_S
            if not (quiet or overdue):
                return b""
            data, self._status_buf = self._status_buf, b""
            return data

    # ── Main I/O loop ─────────────────────────────────────────────────────

    def copy_loop(self, timeout: float = 0.5) -> None:
        """Non-blocking copy loop (mirrors :func:`pty._copy`)."""
        master_fd = self._master_fd
        self._running = True

        os.set_blocking(master_fd, False)

        stdin_open = master_fd != STDIN_FILENO
        stdout_open = master_fd != STDOUT_FILENO
        with self._io_lock:
            self._loop_active = True

        try:
            while self._running:
                rfds: list[int] = []
                wfds: list[int] = []
                with self._io_lock:
                    ibuf_len = len(self._ibuf)
                    status_waiting = bool(self._status_buf)

                if stdin_open and ibuf_len < self._HIGH_WATER:
                    rfds.append(STDIN_FILENO)

                if stdout_open and len(self._obuf) < self._HIGH_WATER:
                    rfds.append(master_fd)

                if stdout_open and self._obuf:
                    wfds.append(STDOUT_FILENO)

                if ibuf_len:
                    wfds.append(master_fd)

                wait = min(timeout, self._STATUS_QUIET_S) if status_waiting else timeout
                try:
                    rfds, wfds, _ = select.select(rfds, wfds, [], wait)
                except (OSError, ValueError):
                    break

                if STDOUT_FILENO in wfds:
                    try:
                        n = os.write(STDOUT_FILENO, self._obuf)
                        self._obuf = self._obuf[n:]
                    except OSError:
                        stdout_open = False

                if master_fd in rfds:
                    try:
                        data = os.read(master_fd, 4096)
                    except OSError:
                        data = b""
                    if not data:
                        break
                    self._last_agent_output = time.monotonic()
                    data = self._filter_agent_output(data)
                    self._obuf += data
                    self._record_echo(data)
                    self.on_agent_output(data)

                if master_fd in wfds:
                    with self._io_lock:
                        pending = self._ibuf
                    try:
                        n = os.write(master_fd, pending)
                        with self._io_lock:
                            self._ibuf = self._ibuf[n:]
                    except OSError:
                        pass

                if stdin_open and STDIN_FILENO in rfds:
                    try:
                        data = os.read(STDIN_FILENO, 4096)
                    except OSError:
                        data = b""
                    if not data:
                        stdin_open = False
                    else:
                        data = self._filter_stdin(data)
                        if data:
                            self._enqueue(data)
                            self.on_user_input(data)

                if stdout_open and status_waiting:
                    status = self._take_status(time.monotonic())
                    if status:
                        try:
                            os.write(STDOUT_FILENO, status)
                        except OSError:
                            pass

                if not rfds and not wfds:
                    self.on_idle()

        finally:
            with self._io_lock:
                self._loop_active = False
                leftover, self._status_buf = self._status_buf, b""
            if leftover:
                try:
                    os.write(STDOUT_FILENO, leftover)
                except OSError:
                    pass
            os.set_blocking(master_fd, True)

    def stop(self) -> None:
        """Signal the copy loop to exit on its next iteration."""
        self._running = False

    def inject_input(self, text: str) -> None:
        """Enqueue *text* to be written to the agent's stdin."""
        self._enqueue(text.encode("utf-8"))

    def clear_input_line(self) -> None:
        """Send Ctrl-U: discard whatever sits in the agent's input line.

        Used before re-typing an injection whose echo was not seen, so a
        retry never leaves two copies of the text in the input box.
        """
        self._enqueue(b"\x15")

    # ── Echo-detection helpers ─────────────────────────────────────────────

    def _record_echo(self, data: bytes) -> None:
        """Append agent output to the rolling echo buffer."""
        self._echo_total += len(data)
        if len(data) >= self._echo_buf_max:
            self._echo_buf = data[-self._echo_buf_max:]
        else:
            self._echo_buf = (self._echo_buf + data)[-self._echo_buf_max:]

    def _echo_since(self, marker: int) -> bytes:
        """Return agent output bytes received since ``marker``."""
        available_start = self._echo_total - len(self._echo_buf)
        if marker <= available_start:
            return self._echo_buf
        offset = marker - available_start
        return self._echo_buf[offset:]

    @staticmethod
    def _normalize_for_echo(data: bytes) -> bytes:
        """Strip ANSI escapes and collapse whitespace for echo matching."""
        try:
            text = data.decode("utf-8", errors="replace")
        except Exception:
            return b""
        text = strip_ansi(text)
        return "".join(text.split()).encode("utf-8")

    @staticmethod
    def _sentinel_for(flat_text: str) -> bytes:
        """Last 32 visible characters of *flat_text* (any script), no spaces."""
        visible = "".join(c for c in flat_text if c.isprintable() and not c.isspace())
        return visible[-32:].encode("utf-8")

    def inject_and_submit_when_echoed(
        self,
        text: str,
        sentinel: str | None = None,
        hard_deadline: float = 15.0,
        poll_interval: float = 0.05,
        submit_on_timeout: bool = True,
    ) -> bool:
        """Inject text and send Enter only after echo confirmation.

        See :mod:`pluto_agent_friend` module docstring for the rationale
        (avoids the race where Enter arrives before an Ink TUI's React
        reconciler has committed pasted text to its input state). Enter is
        queued behind the text in the same ordered buffer, so it can never
        overtake it. Returns True if the echo was seen.
        """
        flat_text = text.replace("\r\n", " ").replace("\n", " ")
        flat_text = flat_text.replace("\r", " ").replace("\t", " ")
        flat_text = re.sub(r" {2,}", " ", flat_text).strip()

        if sentinel is None:
            sentinel_norm = self._sentinel_for(flat_text)
        else:
            sentinel_norm = "".join(sentinel.split()).encode("utf-8")

        with self._inject_lock:
            marker = self._echo_total
            payload = flat_text.encode("utf-8")
            pasted = self._bracketed_paste_active
            if pasted:
                self._enqueue(PASTE_START + payload + PASTE_END)
            else:
                self._enqueue(payload)

            deadline = time.monotonic() + hard_deadline
            self._wait_ibuf_drained(deadline, poll_interval)

            detected = False
            if sentinel_norm:
                while time.monotonic() < deadline:
                    echo = self._normalize_for_echo(self._echo_since(marker))
                    # Claude Code collapses a long paste into a
                    # "[Pasted text #N +M lines]" placeholder.
                    if sentinel_norm in echo or (pasted and b"[Pastedtext" in echo):
                        detected = True
                        break
                    time.sleep(poll_interval)

            if detected or submit_on_timeout:
                self._enqueue(b"\r")
                self._wait_ibuf_drained(time.monotonic() + 2.0, poll_interval)
            return detected

    def inject_and_submit(self, text: str, delay: float | None = None) -> None:
        """Inject *text* followed by Enter (``\\r``), with a delay between them."""
        if delay is None:
            delay = INJECT_SUBMIT_DELAY_S

        with self._inject_lock:
            self._enqueue(text.encode("utf-8"))
            self._wait_ibuf_drained(time.monotonic() + 10.0, 0.05)
            time.sleep(delay)
            self._enqueue(b"\r")

    # ── Hooks for subclasses ──────────────────────────────────────────────

    def on_agent_output(self, data: bytes) -> None:
        """Called with every chunk the agent writes.  Override to inspect."""

    def on_user_input(self, data: bytes) -> None:
        """Called with every chunk the user types.  Override to track."""

    def on_idle(self) -> None:
        """Called when ``select()`` times out.  Override for periodic work."""
