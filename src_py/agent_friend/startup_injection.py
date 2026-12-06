"""Startup guide / role injection for PlutoAgentFriend.

Mixed into :class:`~agent_friend.pluto_agent_friend.PlutoAgentFriend`;
relies on its ``detector``, ``pluto``, ``inject_and_submit_when_echoed``,
``clear_input_line`` and ``_info``.
"""

import logging
import os
import re
import threading
import time

from agent_friend.constants import AGENT_STATE_BUSY
from agent_friend.frameworks import load_role

logger = logging.getLogger("pluto_agent_friend")

_THIS_DIR = os.path.dirname(os.path.abspath(__file__))
_PROJECT_ROOT = os.path.normpath(os.path.join(_THIS_DIR, "..", ".."))

# Guide files show example URLs on the historical default port; rewrite
# them to the live server so the agent never curls a dead address.
_GUIDE_URL_RE = re.compile(r"\b(?:localhost|127\.0\.0\.1):9001\b")


def localize_guide(content: str, host: str, http_port: int) -> str:
    """Point example ``localhost:9001`` URLs in a guide at the live server."""
    return _GUIDE_URL_RE.sub(f"{host}:{http_port}", content)


class StartupInjectionMixin:
    """Inject the skill guide, then the role file, once the agent is idle."""

    def _init_startup_injection(self, n_injectors: int) -> None:
        self._guide_injected = False
        self._role_injected = False
        self._guide_done = threading.Event()
        self._startup_done = threading.Event()
        self._startup_pending = n_injectors
        self._startup_lock = threading.Lock()
        if n_injectors == 0:
            self._startup_done.set()
        if not self.guide_file:
            self._guide_done.set()

    def _startup_injector_finished(self) -> None:
        with self._startup_lock:
            self._startup_pending -= 1
            if self._startup_pending <= 0:
                self._startup_done.set()

    # ── Shared helpers ────────────────────────────────────────────────────

    def _wait_for_silence(self, quiet_for: float, deadline: float) -> bool:
        """Block until agent output has been quiet for *quiet_for* seconds."""
        while self._running and time.monotonic() < deadline:
            quiet = time.monotonic() - self.detector._last_output_time
            if quiet >= quiet_for:
                return True
            time.sleep(min(0.2, max(0.05, quiet_for - quiet)))
        return False

    def _wait_until_idle(self, deadline: float) -> bool:
        while self._running and time.monotonic() < deadline:
            if self.detector.ever_ready or self.detector.is_ready_for_injection():
                return True
            time.sleep(0.2)
        return False

    def _inject_startup_prompt(self, prompt: str, label: str, name: str) -> bool:
        """Type *prompt* with echo confirmation, retrying without duplicates.

        A retry first clears the input line (Ctrl-U): the previous attempt's
        text may be sitting in the input box unconfirmed, and typing it
        again would submit two or three copies. The last attempt submits
        even without an echo (best effort). Returns True if echo was seen.
        """
        attempts = 1 + self.guide_retries
        for attempt in range(1, attempts + 1):
            if attempt == 1:
                self._info(f"Injecting {label}: {name}")
            else:
                self._info(f"{label.capitalize()} injection retry "
                           f"{attempt - 1}/{self.guide_retries}: {name}")
                self.clear_input_line()
            is_last = attempt == attempts
            echoed = self.inject_and_submit_when_echoed(
                prompt,
                hard_deadline=max(self.guide_retry_delay, 5.0),
                submit_on_timeout=is_last,
            )
            self.detector.state = AGENT_STATE_BUSY
            if echoed:
                logger.debug("%s injection: echo confirmed", label)
                return True
            if is_last:
                logger.debug("%s injection: echo never confirmed; sent Enter "
                              "as best-effort fallback", label)
                return False
            self._wait_for_silence(
                self.guide_ready_grace,
                time.monotonic() + self.guide_retry_delay * 2,
            )
        return False

    def _server_url(self) -> tuple[str, int]:
        return self.pluto.host, self.pluto.http_port

    # ── Guide ─────────────────────────────────────────────────────────────

    def build_guide_prompt(self) -> str:
        guide_basename = os.path.basename(self.guide_file)
        actual_id = self.pluto.agent_id if self.pluto.connected else self.agent_id
        token = self.pluto.full_token if self.pluto.connected else ""
        token_part = (
            f" Your session token for sending messages via curl is: {token}"
        ) if token else (
            " The wrapper is not connected to Pluto yet; you will be told "
            "your session token once it connects."
        )
        host, port = self._server_url()
        try:
            with open(self.guide_file, encoding="utf-8") as gf:
                guide_content = localize_guide(gf.read().strip(), host, port)
        except OSError:
            guide_content = ""

        if guide_content:
            return (
                f"This is your skill guide ({guide_basename}) for working with "
                f"PlutoAgentFriend — the coordination wrapper you are currently "
                f"running inside. Read and internalize it now:\n\n"
                f"{guide_content}\n\n"
                f"---\n"
                f"Your agent ID is \"{actual_id}\". "
                f"Use this as your identity when interacting with the Pluto server."
                f"{token_part} "
                f"Pluto server: http://{host}:{port} "
                f"(REST API base URL — use this host and port for all /agents/* and /locks/* calls). "
                f"Do NOT register again — the wrapper already did it for you. "
                f"Incoming messages will be injected into your input automatically. "
                f"Confirm briefly when done."
            )
        return (
            f"Your skill guide ({guide_basename}) could not be loaded. "
            f"Your agent ID is \"{actual_id}\". "
            f"Pluto server: http://{host}:{port} "
            f"(use this host and port for all API calls)."
            f"{token_part} "
            f"Incoming messages will be injected automatically. "
            f"Confirm briefly when ready."
        )

    def _guide_injection_loop(self) -> None:
        """Background: wait for idle, then inject the skill-guide prompt."""
        try:
            time.sleep(self.guide_startup_delay)
            deadline = time.monotonic() + self.guide_max_wait
            if not self._wait_until_idle(deadline):
                if self._running:
                    logger.debug("Guide injection: agent never became idle")
                return
            self._wait_for_silence(self.guide_ready_grace, deadline)
            if self._guide_injected or not self._running:
                return
            self._inject_startup_prompt(
                self.build_guide_prompt(), "startup guide",
                os.path.basename(self.guide_file))
            self._guide_injected = True
        finally:
            self._guide_done.set()
            self._startup_injector_finished()

    # ── Role ──────────────────────────────────────────────────────────────

    def build_role_prompt(self, role_content: str) -> str:
        role_basename = os.path.basename(self.role_file)

        # Resolve protocol.md robustly so this works whether Pluto is invoked
        # from the repo root, the install dir, or anywhere else: one level up
        # from the role file's directory, then library/protocol.md in the
        # project root. If found, its content is INLINED so the agent never
        # has to locate the file on disk.
        role_dir = os.path.dirname(os.path.abspath(self.role_file))
        protocol_path = None
        for candidate in (
            os.path.normpath(os.path.join(role_dir, "..", "protocol.md")),
            os.path.join(_PROJECT_ROOT, "library", "protocol.md"),
        ):
            if os.path.isfile(candidate):
                protocol_path = candidate
                break

        protocol_block = ""
        if protocol_path is not None and "protocol.md" in role_content:
            try:
                with open(protocol_path, "r", encoding="utf-8") as pf:
                    protocol_content = pf.read()
                protocol_block = (
                    f"\n\n---\n\n"
                    f"Your role above references `protocol.md`. The full "
                    f"shared coordination protocol is inlined below for "
                    f"convenience (source: {protocol_path}). Treat this as "
                    f"authoritative — do NOT attempt to re-read the file "
                    f"from disk; your CWD may not contain it.\n\n"
                    f"=== BEGIN protocol.md ===\n\n"
                    f"{protocol_content}\n\n"
                    f"=== END protocol.md ==="
                )
            except OSError as exc:
                logger.warning("protocol.md not readable: %s", exc)
                protocol_block = (
                    f"\n\n(Note: your role references `protocol.md` at "
                    f"{protocol_path}, but it could not be read at "
                    f"injection time: {exc}. Ask the user to provide it "
                    f"if you need to consult it.)"
                )

        # Live connection info, so role files never need to hardcode addresses.
        host, http_port = self._server_url()
        connection_block = (
            f"\n\n---\n\n"
            f"**Live Pluto server connection** (injected by PlutoAgentFriend — "
            f"use these values; do not hardcode addresses from the role file):\n"
            f"  Host:      {host}\n"
            f"  HTTP port: {http_port}   (REST API: /agents/*, /locks/*)\n"
            f"  Base URL:  http://{host}:{http_port}"
        )
        return (
            f"You have been assigned a specific role for this session. "
            f"Read and internalize the following role description from "
            f"{role_basename}, then confirm briefly that you understand "
            f"your role and are ready to begin:\n\n"
            f"{role_content}{protocol_block}{connection_block}"
        )

    def _role_injection_loop(self) -> None:
        """Background: after the guide (or idle, without one), inject the role."""
        try:
            deadline = time.monotonic() + self.guide_max_wait + 30.0
            if self.guide_file:
                while self._running and not self._guide_done.wait(0.5) \
                        and time.monotonic() < deadline:
                    pass
            else:
                time.sleep(self.guide_startup_delay)
                self._wait_until_idle(deadline)
            if not self._running:
                return
            # Let the agent finish processing the guide before piling in.
            self._wait_for_silence(self.guide_ready_grace, deadline)
            if self._role_injected or not self._running:
                return
            try:
                role_content = load_role(self.role_file)
            except OSError as exc:
                logger.warning("Role file not readable: %s", exc)
                return
            self._inject_startup_prompt(
                self.build_role_prompt(role_content), "role",
                os.path.basename(self.role_file))
            self._role_injected = True
        finally:
            self._startup_injector_finished()
