"""Lock auto-renewal manager for PlutoMCPFriend.

When an agent calls ``pluto_lock_acquire``, we register the granted lock
with this manager. A background task renews the lock at TTL/3 until the
agent releases it or the MCP server shuts down. A failed renew is
retried with backoff until the lease would really have expired; only a
definitive answer from the server (lock unknown / denied) or running out
of lease time records the lock as lost. This removes the
"remember to renew" burden from the agent — long edits no longer need
manual renewal logic.
"""

from __future__ import annotations

import asyncio
import logging
import time
from dataclasses import dataclass
from typing import Optional

from pluto_client import PlutoHttpClient

logger = logging.getLogger("pluto_mcp_friend.lock_manager")


@dataclass
class _Tracked:
    resource: str
    ttl_ms: int
    task: asyncio.Task
    fencing_token: Optional[int] = None


class LockManager:
    """Tracks held locks and renews each at TTL/3 until released."""

    MIN_RENEW_INTERVAL_S = 1.0
    # Stop retrying this long before the lease would expire: a renew
    # that lands after expiry is refused anyway.
    EXPIRY_MARGIN_S = 1.0
    RETRY_BACKOFF_S = (0.5, 1.0, 2.0, 4.0)

    def __init__(self, client: PlutoHttpClient):
        self._client = client
        self._tracked: dict[str, _Tracked] = {}
        self._lock = asyncio.Lock()
        # Locks whose auto-renew failed. The agent still believes it
        # holds them, so this MUST reach it: tools.py piggybacks
        # take_lost() onto the next tool result as _pluto_lock_lost, and
        # pluto_health surfaces lost_summary().
        self._lost_events: list[dict] = []
        self._lost_total: int = 0
        self._last_lost: Optional[dict] = None

    async def register(self, lock_ref: str, resource: str, ttl_ms: int,
                       fencing_token: Optional[int] = None) -> None:
        """Begin auto-renewing *lock_ref* every TTL/3 until release."""
        async with self._lock:
            existing = self._tracked.pop(lock_ref, None)
        if existing is not None:
            existing.task.cancel()

        task = asyncio.create_task(
            self._renew_loop(lock_ref, ttl_ms),
            name=f"pluto-renew-{lock_ref}",
        )
        async with self._lock:
            self._tracked[lock_ref] = _Tracked(resource, ttl_ms, task,
                                               fencing_token)

    @staticmethod
    async def _reap(task: asyncio.Task) -> None:
        """Await a just-cancelled renew task, swallowing its errors but
        re-raising the *caller's own* cancellation (the bare
        ``except (CancelledError, Exception)`` this replaces silently
        ate it, breaking cooperative shutdown)."""
        try:
            await task
        except asyncio.CancelledError:
            if not task.cancelled():
                raise
        except Exception:
            pass

    async def unregister(self, lock_ref: str) -> None:
        """Stop renewing *lock_ref* (e.g. after release)."""
        async with self._lock:
            tracked = self._tracked.pop(lock_ref, None)
        if tracked is not None:
            tracked.task.cancel()
            await self._reap(tracked.task)

    async def shutdown(self) -> None:
        """Cancel every renewal task on server shutdown."""
        async with self._lock:
            tasks = [t.task for t in self._tracked.values()]
            self._tracked.clear()
        for t in tasks:
            t.cancel()
        for t in tasks:
            await self._reap(t)

    def held_locks(self) -> list[dict]:
        """Snapshot of currently auto-renewed locks (for the locks resource)."""
        return [
            {"lock_ref": ref, "resource": t.resource, "ttl_ms": t.ttl_ms,
             "fencing_token": t.fencing_token}
            for ref, t in self._tracked.items()
        ]

    def take_lost(self) -> list[dict]:
        """Drain-once list of locks whose auto-renew failed since the
        last call. Piggybacked onto tool results as _pluto_lock_lost."""
        lost, self._lost_events = self._lost_events, []
        return lost

    def lost_summary(self) -> dict:
        """Cumulative lost-lock telemetry for pluto_health."""
        return {"lost_total": self._lost_total, "last_lost": self._last_lost}

    async def mark_all_lost(self, reason: str) -> list[dict]:
        """Stop renewing every tracked lock and record each as lost."""
        return await self.mark_lost_except(set(), reason)

    async def mark_lost_except(self, keep: set, reason: str) -> list[dict]:
        """Record every tracked lock not in *keep* as lost.

        Used when the Pluto session was re-registered: locks the server
        freed with the old session must not be written to; locks it
        reports as reclaimed (*keep*) stay tracked and renewed.
        """
        async with self._lock:
            tracked = {r: t for r, t in self._tracked.items() if r not in keep}
            for r in tracked:
                del self._tracked[r]
        for ref, t in tracked.items():
            t.task.cancel()
            await self._reap(t.task)
            self._record_lost(ref, t.resource, reason, t.fencing_token)
        return [{"lock_ref": r, "resource": t.resource}
                for r, t in tracked.items()]

    def _record_lost(self, lock_ref: str, resource: str, reason: str,
                     fencing_token: Optional[int] = None) -> None:
        event = {
            "lock_ref": lock_ref,
            "resource": resource,
            "reason": reason,
            "ts": time.time(),
        }
        if fencing_token is not None:
            event["fencing_token"] = fencing_token
        self._lost_events.append(event)
        self._lost_total += 1
        self._last_lost = event

    async def _renew_loop(self, lock_ref: str, ttl_ms: int) -> None:
        ttl_s = ttl_ms / 1000.0
        interval = max(self.MIN_RENEW_INTERVAL_S, ttl_s / 3.0)
        last_ok = time.monotonic()
        while True:
            await asyncio.sleep(interval)
            attempt = 0
            while True:
                try:
                    resp = await asyncio.to_thread(
                        self._client.renew, lock_ref, ttl_ms
                    )
                except Exception as exc:
                    # Transport trouble (timeout, refused, reset): the
                    # lease may well still be valid, so retry until it
                    # would really have expired.
                    deadline = last_ok + ttl_s - self.EXPIRY_MARGIN_S
                    backoff = self.RETRY_BACKOFF_S[
                        min(attempt, len(self.RETRY_BACKOFF_S) - 1)]
                    if time.monotonic() + backoff >= deadline:
                        logger.warning(
                            "Auto-renew of %s failed until lease expiry: %s",
                            lock_ref, exc,
                        )
                        await self._drop_lost(lock_ref, f"renew_error: {exc}")
                        return
                    attempt += 1
                    logger.info("Auto-renew of %s failed (%s); retry %d",
                                lock_ref, exc, attempt)
                    await asyncio.sleep(backoff)
                    continue
                break
            if resp.get("status") != "ok":
                # The server answered: the lock is gone or not ours.
                logger.warning("Auto-renew of %s returned %s — stopping",
                               lock_ref, resp)
                reason = resp.get("reason") or resp.get("status")
                await self._drop_lost(lock_ref, f"renew_denied: {reason}")
                return
            last_ok = time.monotonic()

    async def _drop_lost(self, lock_ref: str, reason: str) -> None:
        # Can't await self.unregister here: it would await this task.
        async with self._lock:
            tracked = self._tracked.pop(lock_ref, None)
        self._record_lost(
            lock_ref,
            tracked.resource if tracked else "",
            reason,
            tracked.fencing_token if tracked else None,
        )
