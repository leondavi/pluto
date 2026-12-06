"""PlutoConnection — HTTP session management, peek/ack polling, in-flight buffer."""

import logging
import threading
import time
from typing import Callable, Optional

from pluto_client import PlutoError, PlutoHttpClient
from pluto_client_def import DEFAULT_HTTP_PORT
from agent_friend.events import ACTIONABLE_EVENTS, NOISE_PAYLOAD_EVENTS, is_noise

try:  # pluto_sdk >= the SessionLostError split
    from pluto_sdk.errors import SessionLostError
except ImportError:  # pragma: no cover - older SDK
    SessionLostError = None

logger = logging.getLogger("pluto_agent_friend")

#: Seconds between peeks while healthy.
PEEK_INTERVAL_S = 1.0
#: Reconnect / error backoff: starts here, doubles, capped at the max.
BACKOFF_MIN_S = 1.0
BACKOFF_MAX_S = 30.0
#: Probe /health for a changed server_epoch every N healthy peeks.
EPOCH_CHECK_EVERY = 30


class PlutoConnection:
    """
    Manage a persistent HTTP session with the Pluto coordination server.

    At-least-once delivery: peeked messages stay on the server until the
    wrapper successfully injects them and calls :meth:`confirm_delivered`.

    The poll thread never dies on its own: if the server is unreachable at
    startup or goes away later, it keeps retrying with capped exponential
    backoff and reports state changes through *on_status*. When the server
    forgets the session it re-registers and reports the new identity
    through *on_reregistered*.

    Seq numbers are server-global and restart from 1 when the server
    restarts (new ``server_epoch``). Messages still buffered from the old
    epoch are kept for injection, but their ``seq_token`` is moved to
    ``prev_seq_token`` so they never feed the new session's ack cursor:
    ``ack(501)`` on the new session would delete its messages 1..501.
    """

    # Kept as class attributes for backward compatibility; the single
    # source is agent_friend.events.
    _NOISE_PAYLOAD_EVENTS = NOISE_PAYLOAD_EVENTS
    _ACTIONABLE_EVENTS = ACTIONABLE_EVENTS

    def __init__(
        self,
        agent_id: str,
        host: str = "localhost",
        http_port: int = DEFAULT_HTTP_PORT,
        poll_timeout: int = 15,
        ttl_ms: int = 600_000,
        verbose: bool = False,
        on_status: Optional[Callable[[str], None]] = None,
        on_reregistered: Optional[Callable[[dict], None]] = None,
    ):
        self.agent_id = agent_id
        self.host = host
        self.http_port = http_port
        self.poll_timeout = poll_timeout
        self.ttl_ms = ttl_ms
        self.verbose = verbose
        self.on_status = on_status
        self.on_reregistered = on_reregistered

        self._client: PlutoHttpClient | None = None
        self._poll_thread: threading.Thread | None = None
        self._running = False
        self._messages: list[dict] = []
        self._seen_seqs: set[int] = set()
        self._last_acked_seq: int = 0
        # Highest seq that is settled locally: injected into the agent or
        # classified noise. The server ack trails it, clamped below any
        # message still buffered (see _safe_ack_cursor).
        self._settled_hwm: int = 0
        self._lock = threading.Lock()
        self._ever_connected = False
        #: server_epoch of the last successful registration.
        self._epoch: Optional[str] = None

    # ── Connection lifecycle ──────────────────────────────────────────────

    def connect(self) -> bool:
        """Register with the Pluto server.  Returns ``True`` on success."""
        try:
            client = PlutoHttpClient(
                host=self.host,
                http_port=self.http_port,
                agent_id=self.agent_id,
                mode="http",
                ttl_ms=self.ttl_ms,
            )
            resp = client.register()
            if resp.get("status") != "ok":
                logger.warning("Pluto registration failed: %s", resp)
                self._client = None
                return False

            actual = resp.get("agent_id", self.agent_id)
            if actual != self.agent_id:
                self.agent_id = actual
            self._client = client
            self._epoch = getattr(client, "server_epoch", None)
            self._ever_connected = True
            return True

        except Exception as exc:
            logger.debug("Cannot connect to Pluto: %s", exc)
            self._client = None
            return False

    def restore_from_snapshot(self, plut: dict) -> dict:
        """Apply a previously saved .plut snapshot to this connection.

        Must be called after :py:meth:`connect`. Returns the server response
        (with ``reclaimed_locks`` / ``lost_locks``). Raises if no client.
        """
        if self._client is None:
            raise RuntimeError("not connected to Pluto")
        return self._client.restore_from_snapshot(plut)

    def save_snapshot_files(self, output_dir: str) -> tuple:
        """Take a snapshot and write ``<agent_id>.plut`` + recovery markdown."""
        if self._client is None:
            raise RuntimeError("not connected to Pluto")
        return self._client.save_snapshot_files(output_dir)

    def disconnect(self) -> None:
        """Unregister from the Pluto server and stop polling."""
        self._running = False
        if self._poll_thread and self._poll_thread.is_alive():
            self._poll_thread.join(timeout=5)
        if self._client:
            try:
                self._client.unregister()
            except Exception:
                pass
            self._client = None

    @property
    def connected(self) -> bool:
        return self._client is not None

    @property
    def token(self) -> str:
        """Return the first 12 chars of the session token (for display)."""
        if self._client and self._client.token:
            return self._client.token[:12]
        return "?"

    @property
    def full_token(self) -> str:
        """Return the full session token (for agent API calls)."""
        if self._client and self._client.token:
            return self._client.token
        return ""

    # ── Notifications ─────────────────────────────────────────────────────

    def _status(self, msg: str) -> None:
        logger.info("%s", msg)
        if self.on_status is not None:
            try:
                self.on_status(msg)
            except Exception:
                pass

    # ── Polling ───────────────────────────────────────────────────────────

    def start_polling(self) -> None:
        """Launch the background poll thread (connects first if needed)."""
        self._running = True
        self._poll_thread = threading.Thread(
            target=self._poll_loop, daemon=True, name="pluto-poll"
        )
        self._poll_thread.start()

    @classmethod
    def _is_noise(cls, msg: dict) -> bool:
        """Return True if *msg* is infrastructure noise (delivery_ack etc.)."""
        return is_noise(msg)

    def _should_skip(self, msg: dict) -> bool:
        """Noise, or a task assignment broadcast addressed to another agent.

        The server announces every assignment to every agent; typing other
        agents' assignments into this agent's terminal only distracts it.
        Status updates (``task_updated``) are kept: an orchestrator running
        under the wrapper needs them, and the wrapper cannot tell which
        tasks its agent assigned.
        """
        if is_noise(msg):
            return True
        payload = msg.get("payload")
        return (
            msg.get("event") == "broadcast"
            and isinstance(payload, dict)
            and payload.get("event") == "task_assigned"
            and payload.get("assignee") != self.agent_id
        )

    def _safe_ack_cursor(self, candidate: int) -> int:
        """Clamp an ack cursor below every still-buffered message.

        ``ack(up_to)`` deletes EVERY queued message with seq <= up_to on
        the server. Acking past a message that is buffered here but not yet
        injected would drop it server-side, so a failed injection or a
        wrapper restart would lose it. Caller must hold ``self._lock``.
        Messages from a previous server epoch carry no ``seq_token`` and
        are ignored here.
        """
        pending = [int(m["seq_token"]) for m in self._messages if "seq_token" in m]
        if pending:
            candidate = min(candidate, min(pending) - 1)
        return candidate

    def _ack_up_to(self, up_to: int) -> None:
        """Ack through *up_to* and advance the peek cursor.

        Best effort: on failure the cursor stays put and the next ingest
        or delivery retries, since both recompute from ``_settled_hwm``.
        """
        client = self._client
        if up_to <= self._last_acked_seq or client is None:
            return
        try:
            client.ack(up_to)
            self._last_acked_seq = up_to
        except Exception as exc:
            logger.warning("Pluto ack(up_to=%d) failed: %s — will retry", up_to, exc)

    def _ingest(self, msgs: list[dict]) -> None:
        """Buffer fresh actionable messages from one peek and settle noise.

        Noise is acked only up to the safe cursor; anything above it is
        re-peeked and re-classified next cycle, which is harmless.
        """
        actionable = [m for m in msgs if not self._should_skip(m)]
        noise_seqs = [
            int(m["seq_token"]) for m in msgs
            if self._should_skip(m) and "seq_token" in m
        ]
        fresh = []
        with self._lock:
            for m in actionable:
                seq = m.get("seq_token")
                if seq is None or int(seq) in self._seen_seqs:
                    continue
                self._seen_seqs.add(int(seq))
                fresh.append(m)
            self._messages.extend(fresh)
            if noise_seqs:
                self._settled_hwm = max(self._settled_hwm, max(noise_seqs))
            up_to = self._safe_ack_cursor(self._settled_hwm)
        self._ack_up_to(up_to)
        if self.verbose and (actionable or noise_seqs):
            logger.debug(
                "Pluto peek: %d actionable (+%d fresh), %d noise (acked to %d)",
                len(actionable), len(fresh), len(noise_seqs), up_to,
            )

    @staticmethod
    def _is_session_lost(exc: BaseException) -> bool:
        """Return True if *exc* means the server no longer knows our token.

        The HTTP client raises :class:`SessionLostError` for that (session
        expired or server restarted). The text check covers older SDKs,
        whose message carried the server's ``session_not_found`` reason.
        Status codes alone are not used: a 404 can be an unknown route and
        a 401 an unrelated auth failure.
        """
        if SessionLostError is not None and isinstance(exc, SessionLostError):
            return True
        if not isinstance(exc, PlutoError):
            return False
        reason = getattr(exc, "reason", "") or ""
        text = f"{reason} {exc}".lower()
        return "session_not_found" in text or "not registered" in text

    def _forget_previous_epoch(self) -> None:
        """Detach buffered messages from the dead epoch's seq space.

        Caller must hold ``self._lock``.
        """
        for m in self._messages:
            if "seq_token" in m:
                m["prev_seq_token"] = m.pop("seq_token")
        self._last_acked_seq = 0
        self._settled_hwm = 0
        self._seen_seqs.clear()

    def _reregister(self) -> bool:
        """Drop the current HTTP client and create a fresh registration.

        Used when the server has lost our session. If the server epoch is
        unchanged (session TTL expiry, same server process) seqs continue
        and the cursors stay; otherwise the old seq space is discarded.
        """
        old_epoch = self._epoch
        old_id = self.agent_id
        logger.info("Pluto session lost; re-registering as %s ...", self.agent_id)
        # The old token is already dead on the server: nothing to unregister.
        self._client = None
        if not self.connect():
            return False
        same_epoch = bool(old_epoch) and old_epoch == self._epoch
        if not same_epoch:
            with self._lock:
                self._forget_previous_epoch()
        info = {
            "agent_id": self.agent_id,
            "previous_agent_id": old_id,
            "token": self.full_token,
            "epoch_changed": not same_epoch,
        }
        self._status(
            f"Pluto session re-established as {self.agent_id} "
            f"(token {self.token}..., "
            f"{'server restarted' if not same_epoch else 'session expired'})"
        )
        if self.on_reregistered is not None:
            try:
                self.on_reregistered(info)
            except Exception as exc:
                logger.debug("on_reregistered failed: %s", exc)
        return True

    def _sleep(self, seconds: float) -> None:
        """Sleep in small steps so disconnect() is not delayed."""
        end = time.monotonic() + seconds
        while self._running and time.monotonic() < end:
            time.sleep(min(0.2, max(0.0, end - time.monotonic())))

    def _poll_loop(self) -> None:
        """Background: peek (non-destructive) the inbox until stopped.

        Never exits while ``_running``: connection failures, a server that
        is not up yet, and lost sessions are all retried with backoff.
        """
        backoff = BACKOFF_MIN_S
        healthy_ticks = 0
        reported_down = False
        while self._running:
            if self._client is None:
                was_connected = self._ever_connected
                ok = self._reregister() if was_connected else self.connect()
                if not ok:
                    if not reported_down:
                        self._status(
                            f"Pluto server {self.host}:{self.http_port} "
                            f"unreachable; retrying every <= {BACKOFF_MAX_S:.0f}s "
                            f"(messages resume once it is back)"
                        )
                        reported_down = True
                    self._sleep(backoff)
                    backoff = min(backoff * 2, BACKOFF_MAX_S)
                    continue
                if not was_connected:
                    self._status(
                        f"Connected to Pluto at {self.host}:{self.http_port} "
                        f"as {self.agent_id}"
                    )
                    if self.on_reregistered is not None:
                        try:
                            self.on_reregistered({
                                "agent_id": self.agent_id,
                                "previous_agent_id": self.agent_id,
                                "token": self.full_token,
                                "epoch_changed": False,
                                "first_connect": True,
                            })
                        except Exception as exc:
                            logger.debug("on_reregistered failed: %s", exc)
                reported_down = False
                backoff = BACKOFF_MIN_S

            client = self._client
            if client is None:
                continue
            healthy_ticks += 1
            if healthy_ticks >= EPOCH_CHECK_EVERY and client.server_epoch:
                healthy_ticks = 0
                try:
                    live = client.fetch_server_epoch()
                except Exception:
                    live = None  # the peek below surfaces real errors
                if live and live != client.server_epoch:
                    logger.info(
                        "Pluto server_epoch changed (cached=%s live=%s)",
                        client.server_epoch[:8], live[:8],
                    )
                    self._client = None  # reconnect path re-registers
                    continue
            try:
                msgs = client.peek(since_token=self._last_acked_seq)
                if msgs:
                    self._ingest(msgs)
            except Exception as exc:
                if self._is_session_lost(exc):
                    self._client = None  # reconnect path re-registers
                    continue
                if not reported_down:
                    self._status(f"Pluto peek failed: {exc}; retrying")
                    reported_down = True
                self._sleep(backoff)
                backoff = min(backoff * 2, BACKOFF_MAX_S)
                continue
            if reported_down:
                self._status("Pluto connection restored")
                reported_down = False
            backoff = BACKOFF_MIN_S
            self._sleep(PEEK_INTERVAL_S)

    def drain_messages(self) -> list[dict]:
        """Return all currently buffered messages without acking them."""
        with self._lock:
            return list(self._messages)

    def confirm_delivered(self, messages: list[dict]) -> None:
        """Mark *messages* as successfully injected and ack them.

        They leave the local buffer immediately. The server-side ack is
        clamped below any message still buffered (see
        :meth:`_safe_ack_cursor`), so confirming a later message never
        deletes an earlier one that has not been injected yet. Messages
        from a previous server epoch are removed locally but never acked.
        """
        ids = {id(m) for m in messages}
        seqs = {int(m["seq_token"]) for m in messages if "seq_token" in m}
        with self._lock:
            self._messages = [
                m for m in self._messages
                if id(m) not in ids
                and not ("seq_token" in m and int(m["seq_token"]) in seqs)
            ]
            if not seqs:
                return
            self._settled_hwm = max(self._settled_hwm, max(seqs))
            up_to = self._safe_ack_cursor(self._settled_hwm)
        self._ack_up_to(up_to)

    def abort_delivery(self, messages: list[dict]) -> None:
        """Record that *messages* could not be delivered; keep them in buffer."""
        with self._lock:
            present = {id(m) for m in self._messages}
            for m in messages:
                if id(m) not in present:
                    self._messages.append(m)

    def has_messages(self) -> bool:
        """Check if there are pending (unacked) messages."""
        with self._lock:
            return bool(self._messages)
