"""PlutoMCPServer — top-level MCP server orchestrator.

Owns the long-lived ``PlutoHttpClient``, the ``InboxManager`` peek loop,
and the ``LockManager`` auto-renewal tasks. Registers every tool,
prompt, and resource on a single :class:`FastMCP` instance and runs it
over stdio.

The server registers with Pluto on startup and unregisters on shutdown —
the agent never sees the session token, never has to ping or ack.
"""

from __future__ import annotations

import asyncio
import logging
import os
from contextlib import asynccontextmanager
from typing import Optional

from mcp.server.fastmcp import FastMCP

from agent_mcp_friend.inbox import InboxManager
from agent_mcp_friend.lock_manager import LockManager
from agent_mcp_friend.notifier import Notifier
from agent_mcp_friend.prompts import (
    build_check_prompt_body,
    build_guide_prompt_body,
    build_protocol_prompt_body,
    build_role_prompt_body,
    build_status_prompt_body,
    build_watch_prompt_body,
    build_watch_stop_prompt_body,
    role_prompt_specs,
)
from agent_mcp_friend.resources import register_resources
from agent_mcp_friend.socket_notifier import SocketNotifier
from agent_mcp_friend.tools import register_tools
from pluto_client import PlutoHttpClient
from utils.snapshot_helper import (
    DEFAULT_AUTO_SNAPSHOT_INTERVAL_S,
    DEFAULT_SNAPSHOT_DIR,
    AutoSnapshotter,
)

logger = logging.getLogger("pluto_mcp_friend.server")

# Sent once at initialize. With tool search on, hosts load only tool
# names plus these instructions up front, so they must say which tool to
# reach for. Keep config-independent (prompt caching) and well under the
# 4096-character truncation limit.
SERVER_INSTRUCTIONS = """Pluto coordinates this agent with other agents: messages, locks, tasks.

Inbox: messages for you arrive on any Pluto tool result as `_pluto_inbox`.
At the start of a turn where you have not called another Pluto tool,
call pluto_recv. To block until something arrives, call
pluto_wait_for_messages (bounded; returns [] on timeout).

Messaging: pluto_send (direct, preferred), pluto_broadcast (everyone),
pluto_publish / pluto_subscribe (topics). Discover peers with
pluto_list_agents or pluto_find_agents.

Shared resources: take pluto_lock_acquire before editing a file or other
resource a peer might touch, and pluto_lock_release when done. Locks are
renewed automatically. If a result carries `_pluto_lock_lost`, stop
writing to that resource: the lock is gone. Use the fencing_token from
the grant when the resource supports it.

Tasks: pluto_task_assign, pluto_task_update (in_progress, completed with
a result, failed with a reason), pluto_task_list.

Health: pluto_session (local, no network) and pluto_health (end to end).
Fields named `_pluto_identity` or `_pluto_session` report identity or
session changes; read and follow them.
"""


class PlutoMCPServer:
    """MCP-server adapter for Pluto.

    Lifecycle:

    1. ``__init__``: build the FastMCP instance and the HTTP client.
    2. ``setup_capabilities()``: register tools, prompts, resources.
    3. ``run()``: register with Pluto, start background loops, run stdio,
       then unregister cleanly on exit.
    """

    def __init__(
        self,
        *,
        agent_id: str,
        host: str = "127.0.0.1",
        http_port: int = 9202,
        ttl_ms: int = 600_000,
        wait_timeout_s: int = 300,
        iterations: int = 15,
        roles_dir: Optional[str] = None,
        protocol_path: Optional[str] = None,
        guide_path: Optional[str] = None,
        restore_path: Optional[str] = None,
        snapshot_dir: str = DEFAULT_SNAPSHOT_DIR,
        auto_snapshot_enabled: bool = True,
        auto_snapshot_interval_s: int = DEFAULT_AUTO_SNAPSHOT_INTERVAL_S,
    ):
        self.agent_id = agent_id
        # Set when the server hands back a different id than requested
        # (name already held by a live agent): the id the user asked for.
        self.requested_agent_id: Optional[str] = None
        self.host = host
        self.http_port = http_port
        self.ttl_ms = ttl_ms
        self.wait_timeout_s = max(1, int(wait_timeout_s))
        self.iterations = max(1, int(iterations))
        self.roles_dir = roles_dir
        self.protocol_path = protocol_path
        self.guide_path = guide_path
        self.restore_path = restore_path
        self.restore_summary = None  # populated after successful restore
        self.snapshot_dir = snapshot_dir
        self.auto_snapshot_enabled = auto_snapshot_enabled
        self.auto_snapshot_interval_s = auto_snapshot_interval_s
        self.autosnap: Optional[AutoSnapshotter] = None

        self.client = PlutoHttpClient(
            host=host,
            http_port=http_port,
            agent_id=agent_id,
            mode="http",
            ttl_ms=ttl_ms,
        )
        self.inbox = InboxManager(self.client)
        self.lock_mgr = LockManager(self.client)
        self.inbox.set_session_recovery(self._recover_session)
        self._ever_registered = False
        self._session_notice: Optional[dict] = None
        self._recover_lock: Optional[asyncio.Lock] = None
        self._last_register_resp: Optional[dict] = None

        # Optional MCP notifications (resources/updated + logging
        # messages), off unless PLUTO_MCP_NOTIFICATIONS is set. Hosts do
        # not show these to the model, and MCP 2026-07-28 forbids
        # unsolicited notifications/message, so push wakeups below are
        # the delivery path that matters.
        self.notifications_enabled = (
            os.environ.get("PLUTO_MCP_NOTIFICATIONS", "").strip().lower()
            in ("1", "true", "yes", "on")
        )
        self.notifier = Notifier(enabled=self.notifications_enabled)
        self.inbox.set_notifier(self.notifier)

        # Claude Code push wakeups: write a metadata-only user message to
        # the host session's inbox socket when actionable messages land,
        # so an idle session wakes without watcher/heartbeat model turns.
        # Auto-enabled when $CLAUDE_CODE_MESSAGING_SOCKET is present;
        # gated by the tri-state PLUTO_MCP_PUSH env var. Inert elsewhere.
        self.push = SocketNotifier.from_env(agent_id)
        self.inbox.set_push_notifier(self.push)
        logger.info(
            "push wakeups: available=%s socket=%s",
            self.push.available, os.environ.get("CLAUDE_CODE_MESSAGING_SOCKET"),
        )

        self.mcp = FastMCP(
            name="pluto",
            instructions=SERVER_INSTRUCTIONS,
            lifespan=self._lifespan,
        )

    # ── Capability registration ───────────────────────────────────────────

    def setup_capabilities(self) -> None:
        register_tools(
            self.mcp, self.client, self.inbox, self.lock_mgr,
            wait_timeout_s=self.wait_timeout_s,
            notifier=self.notifier,
            server=self,
            push=self.push,
        )
        register_resources(
            self.mcp, self.client, self.inbox, self.lock_mgr,
            protocol_path=self.protocol_path,
        )
        self._register_prompts()

    def _register_prompts(self) -> None:
        host = self.host
        port = self.http_port
        agent_id = self.agent_id
        wait_s = self.wait_timeout_s
        iterations = self.iterations
        roles_dir = self.roles_dir
        protocol_path = self.protocol_path
        guide_path = self.guide_path

        # Standalone protocol prompt
        @self.mcp.prompt(
            name="pluto-protocol",
            description=(
                "Inline the shared Pluto coordination protocol "
                "(library/protocol.md) plus live connection info."
            ),
        )
        def pluto_protocol() -> str:
            return build_protocol_prompt_body(
                host=host,
                http_port=port,
                agent_id=agent_id,
                wait_timeout_s=wait_s,
                iterations=iterations,
                protocol_path=protocol_path,
            )

        # Standalone guide prompt
        @self.mcp.prompt(
            name="pluto-guide",
            description=(
                "Inline the PlutoAgentFriend / PlutoMCPFriend skill guide "
                "for working with the Pluto coordination server."
            ),
        )
        def pluto_guide() -> str:
            return build_guide_prompt_body(
                host=host,
                http_port=port,
                agent_id=agent_id,
                wait_timeout_s=wait_s,
                iterations=iterations,
                guide_path=guide_path,
            )

        # Action prompts — one-keystroke shortcuts the user can invoke from
        # Claude Code's slash menu without having to phrase a request to the
        # agent in English.

        @self.mcp.prompt(
            name="pluto-check",
            description=(
                "Drain my Pluto inbox right now and summarize whatever "
                "arrived (one-shot, non-blocking)."
            ),
        )
        def pluto_check() -> str:
            return build_check_prompt_body()

        @self.mcp.prompt(
            name="pluto-watch",
            description=(
                "Start watching the Pluto inbox at chat speed by spawning "
                "a background Task that calls pluto_wait_for_messages."
            ),
        )
        def pluto_watch() -> str:
            return build_watch_prompt_body(
                wait_timeout_s=wait_s, iterations=iterations,
            )

        @self.mcp.prompt(
            name="pluto-watch-stop",
            description=(
                "Engage the watcher_stop kill switch: stop auto-respawning "
                "the inbox watcher Task on drain. Resume with /pluto-watch."
            ),
        )
        def pluto_watch_stop() -> str:
            return build_watch_stop_prompt_body()

        @self.mcp.prompt(
            name="pluto-status",
            description=(
                "Report current Pluto state: my agent_id, connected peers, "
                "inbox depth, and locks I hold."
            ),
        )
        def pluto_status() -> str:
            return build_status_prompt_body()

        # One prompt per role file. Bind via default-arg trick to avoid
        # the late-binding closure pitfall.
        for prompt_name, role_name, description in role_prompt_specs(roles_dir):
            def make_handler(_role: str = role_name):
                def handler() -> str:
                    return build_role_prompt_body(
                        _role,
                        host=host,
                        http_port=port,
                        agent_id=agent_id,
                        wait_timeout_s=wait_s,
                        iterations=iterations,
                        roles_dir=roles_dir,
                        protocol_path=protocol_path,
                    )
                return handler

            self.mcp.prompt(
                name=prompt_name,
                description=description,
            )(make_handler())

    # ── Lifecycle ─────────────────────────────────────────────────────────

    @asynccontextmanager
    async def _lifespan(self, _server):
        """FastMCP lifespan: register, start inbox, then tear down.

        If Pluto is unreachable at startup the inbox loop still starts and
        keeps retrying registration (see ``_recover_session``), so the
        tools start working once the server is up, without /mcp.
        """
        registered = await asyncio.to_thread(self._register_blocking)
        if registered:
            await self._on_first_registration()
        else:
            logger.warning(
                "Pluto at %s:%d unreachable; retrying registration in the "
                "background", self.host, self.http_port,
            )
        try:
            self.inbox.start()
            yield {"agent_id": self.agent_id}
        finally:
            if self.autosnap is not None:
                await asyncio.to_thread(self.autosnap.stop, True)
            # Stop the inbox first so no late absorb can schedule a fresh
            # push flush (or wake the host session) after aclose().
            await self.inbox.stop()
            await self.push.aclose()
            await self.lock_mgr.shutdown()
            if self.client.token:
                try:
                    await asyncio.to_thread(self.client.unregister)
                except Exception as exc:
                    logger.debug("Unregister on shutdown failed: %s", exc)

    async def _on_first_registration(self) -> None:
        self._ever_registered = True
        if self.restore_path:
            await asyncio.to_thread(self._restore_from_file_blocking)
        if self.auto_snapshot_enabled and self.autosnap is None:
            self.autosnap = AutoSnapshotter(
                save_fn=self.client.save_snapshot_files,
                snapshot_dir=self.snapshot_dir,
                interval_s=self.auto_snapshot_interval_s,
            )
            self.autosnap.start()

    async def _recover_session(self, reason: str) -> bool:
        """(Re-)register with Pluto. Called by the inbox loop.

        ``reason`` is ``not_registered`` when the first registration has
        not succeeded yet, else the server's rejection reason. After a
        re-registration every auto-renewed lock is reported lost (the
        server released them with the old session) and a one-shot
        ``_pluto_session`` notice is queued for the agent.
        """
        if self._recover_lock is None:
            self._recover_lock = asyncio.Lock()
        async with self._recover_lock:
            first = not self._ever_registered
            old_epoch = self.client.server_epoch
            # The dead token stays in place until register() replaces it,
            # so concurrent tool calls get "session expired" rather than a
            # misleading "server unreachable".
            self.client.agent_id = self.agent_id
            ok = await asyncio.to_thread(self._register_blocking)
            if not ok:
                return False
            if first:
                await self._on_first_registration()
                logger.warning("Registered with Pluto as %s", self.agent_id)
                return True
            epoch_changed = (old_epoch is not None
                             and self.client.server_epoch != old_epoch)
            # Locks the server still holds for this agent (re-registered
            # within the reconnect grace, or restored from a snapshot) are
            # listed in reclaimed_locks: keep renewing those. Telling the
            # agent to re-acquire them would deadlock against its own lease.
            kept = {str(l.get("lock_ref"))
                    for l in (self._last_register_resp or {}).get(
                        "reclaimed_locks") or []
                    if isinstance(l, dict)}
            lost = await self.lock_mgr.mark_lost_except(
                kept, f"session_reset: {reason}")
            await self.inbox.reset_for_new_session(epoch_changed)
            self._session_notice = {
                "event": "session_reset",
                "reason": ("server_restarted" if epoch_changed
                           else "session_expired"),
                "agent_id": self.agent_id,
                "locks_released": lost,
                "locks_kept": sorted(kept),
                "note": (
                    "Pluto re-registered this session. Locks listed in "
                    "locks_released are no longer held: re-acquire before "
                    "writing. locks_kept are still yours. Messages sent to "
                    "you while the session was down may be missing; ask "
                    "peers to resend if needed."
                ),
            }
            logger.warning("Pluto session re-registered (%s; %d lock(s) "
                           "released)", self._session_notice["reason"],
                           len(lost))
            return True

    def take_session_notice(self) -> Optional[dict]:
        """One-shot ``_pluto_session`` notice for the next tool result."""
        notice, self._session_notice = self._session_notice, None
        return notice

    def _register_blocking(self) -> bool:
        try:
            resp = self.client.register()
        except Exception as exc:
            logger.error(
                "Cannot register with Pluto at %s:%d — %s",
                self.host, self.http_port, exc,
            )
            return False
        if resp.get("status") != "ok":
            logger.error("Pluto registration failed: %s", resp)
            return False
        self._last_register_resp = resp
        actual = resp.get("agent_id", self.agent_id)
        if actual != self.agent_id:
            self.requested_agent_id = self.requested_agent_id or self.agent_id
            self.agent_id = actual
            self.push.set_agent_id(actual)
            logger.error(
                "Pluto renamed this agent: requested %r is already held by a "
                "live agent, so this session registered as %r. Messages "
                "addressed to %r will NOT reach this session — peers must use "
                "%r, or relaunch with a different --agent-id.",
                self.requested_agent_id, actual, self.requested_agent_id, actual,
            )
        logger.info(
            "PlutoMCPFriend registered as %s (token=%s...)",
            self.agent_id,
            (self.client.token or "")[:12],
        )
        return True

    def _restore_from_file_blocking(self) -> None:
        """Load a .plut snapshot file and apply it to the just-registered session."""
        import json
        try:
            with open(self.restore_path, "r", encoding="utf-8") as f:
                plut = json.load(f)
        except Exception as exc:
            logger.error("Cannot read .plut at %s: %s", self.restore_path, exc)
            return
        snap_agent_id = plut.get("agent_id")
        if snap_agent_id and snap_agent_id != self.agent_id:
            logger.warning(
                "Snapshot agent_id %s differs from registered %s — locks will land in lost_locks",
                snap_agent_id, self.agent_id,
            )
        try:
            result = self.client.restore_from_snapshot(plut)
        except Exception as exc:
            logger.error("restore_from_snapshot failed: %s", exc)
            return
        self.restore_summary = result
        logger.info(
            "Restored %s from %s — reclaimed=%d lost=%d",
            self.agent_id, self.restore_path,
            len(result.get("reclaimed_locks", [])),
            len(result.get("lost_locks", [])),
        )

    def run(self) -> None:
        """Run the MCP server over stdio. Blocks until the client disconnects."""
        self.setup_capabilities()
        self.mcp.run(transport="stdio")
