"""Resilience tests for PlutoMCPFriend (v0.6.1 review fixes).

Each class pins one bug found in the v0.6.1 review:

* the event loop froze for a whole watch slice after a drain;
* a dead session looked like an empty inbox, forever;
* a server that was down at startup was never retried;
* one transient renew failure dropped a lock that was still valid;
* a grant that beat its acquire response was never auto-renewed;
* SIGTERM skipped unregister, so the agent id stayed taken;
* tools lacked annotations / host hints, and could block past host limits.
"""

import asyncio
import http.server
import json
import os
import signal
import subprocess
import sys
import threading
import time
import unittest
from unittest import mock

_THIS_DIR = os.path.dirname(os.path.abspath(__file__))
_PROJECT = os.path.abspath(os.path.join(_THIS_DIR, ".."))
sys.path.insert(0, os.path.join(_PROJECT, "src_py"))
sys.path.insert(0, _THIS_DIR)

try:
    from agent_mcp_friend.inbox import InboxManager
    from agent_mcp_friend.lock_manager import LockManager
    from agent_mcp_friend.server import SERVER_INSTRUCTIONS, PlutoMCPServer
    from agent_mcp_friend.tools import register_tools
    from mcp.server.fastmcp import FastMCP
    from mcp.server.fastmcp.exceptions import ToolError
except ImportError as exc:
    raise unittest.SkipTest(f"mcp SDK not installed: {exc}")

from pluto_sdk import PlutoHttpClient, SessionLostError
from test_mcp_friend import FakeHttpClient


def _msg(seq, sender="peer", text="hi"):
    return {"event": "message", "from": sender, "payload": {"text": text},
            "seq_token": seq}


# ── Fake Pluto HTTP server ─────────────────────────────────────────────────


class _FakePluto:
    """Tiny threaded HTTP server; ``routes`` maps path → (code, body)."""

    def __init__(self):
        self.requests = []
        self.routes = {}
        fake = self

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def _reply(self):
                n = int(self.headers.get("Content-Length") or 0)
                body = self.rfile.read(n) if n else b""
                path = self.path.split("?", 1)[0]
                fake.requests.append((self.command, path, body))
                code, payload = fake.routes.get(
                    path, (200, {"status": "ok"}))
                raw = json.dumps(payload).encode()
                self.send_response(code)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)

            do_GET = do_POST = _reply

            def log_message(self, *a):
                pass

        self.httpd = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.port = self.httpd.server_address[1]
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()

    def paths(self):
        return [p for _, p, _ in self.requests]

    def close(self):
        self.httpd.shutdown()
        self.httpd.server_close()


# ── 1. Event-loop freeze ──────────────────────────────────────────────────


class TestWatchDoesNotSpin(unittest.IsolatedAsyncioTestCase):
    async def test_peek_mode_watch_after_drain_yields_to_loop(self):
        client = FakeHttpClient()
        inbox = InboxManager(client)
        await inbox._absorb([_msg(1)])
        # Drain via the long-poll path: empties the buffer.
        self.assertEqual(len(await inbox.wait_for_messages(0.1)), 1)

        ticks = 0

        async def ticker():
            nonlocal ticks
            while True:
                await asyncio.sleep(0.05)
                ticks += 1

        t = asyncio.create_task(ticker())
        started = time.monotonic()
        res = await inbox.watch_durable(wait_timeout_s=0.6, max_total_s=0.6,
                                        drain=False)
        elapsed = time.monotonic() - started
        t.cancel()
        self.assertEqual(res.get("messages", []), [])
        self.assertGreaterEqual(elapsed, 0.5)
        # Before the fix the watcher spun without yielding: 0 ticks.
        self.assertGreater(ticks, 5)

    async def test_peek_mode_still_wakes_on_arrival(self):
        inbox = InboxManager(FakeHttpClient())

        async def later():
            await asyncio.sleep(0.1)
            await inbox._absorb([_msg(7)])

        asyncio.create_task(later())
        got = await inbox.wait_for_messages(2.0, drain=False)
        self.assertEqual([m["seq_token"] for m in got], [7])


# ── 2. Dead sessions are detected (SDK) ───────────────────────────────────


class TestSdkSessionLost(unittest.TestCase):
    def setUp(self):
        self.srv = _FakePluto()
        self.client = PlutoHttpClient("127.0.0.1", self.srv.port,
                                      agent_id="a")
        self.client.token = "dead"

    def tearDown(self):
        self.srv.close()

    def test_peek_404_raises_session_lost(self):
        self.srv.routes["/agents/peek"] = (
            404, {"status": "error", "reason": "session_not_found"})
        with self.assertRaises(SessionLostError) as cm:
            self.client.peek(0)
        self.assertEqual(cm.exception.reason, "session_not_found")
        self.assertIn("session_not_found", str(cm.exception))

    def test_ack_unauthorized_raises_session_lost(self):
        self.srv.routes["/agents/ack"] = (
            401, {"status": "error", "reason": "unauthorized"})
        with self.assertRaises(SessionLostError):
            self.client.ack(3)

    def test_healthy_peek_returns_messages(self):
        self.srv.routes["/agents/peek"] = (
            200, {"status": "ok", "messages": [_msg(1)]})
        self.assertEqual(len(self.client.peek(0)), 1)


# ── 3. Inbox loop recovers the session ────────────────────────────────────


class _LosingClient(FakeHttpClient):
    def __init__(self, lose_times=1):
        super().__init__()
        self.lose_times = lose_times

    def peek(self, since_token=0):
        self._record("peek", since_token)
        if self.lose_times > 0:
            self.lose_times -= 1
            raise SessionLostError("session_not_found")
        if self.peek_responses:
            return self.peek_responses.pop(0)
        return []


class TestInboxRecovery(unittest.IsolatedAsyncioTestCase):
    async def _run_until(self, inbox, cond, timeout=3.0):
        inbox.PEEK_INTERVAL_S = 0.01
        inbox.SESSION_RETRY_BACKOFF_S = 0.01
        inbox.start()
        end = time.monotonic() + timeout
        while time.monotonic() < end and not cond():
            await asyncio.sleep(0.01)
        await inbox.stop()

    async def test_session_lost_calls_recover(self):
        client = _LosingClient()
        inbox = InboxManager(client)
        reasons = []

        async def recover(reason):
            reasons.append(reason)
            return True

        inbox.set_session_recovery(recover)
        await self._run_until(inbox, lambda: inbox._peek_ok_count > 0)
        self.assertEqual(reasons, ["session_not_found"])
        self.assertFalse(inbox.peek_loop_state()["unrecoverable"])

    async def test_without_recover_gives_up(self):
        client = _LosingClient(lose_times=99)
        inbox = InboxManager(client)
        await self._run_until(
            inbox, lambda: inbox.peek_loop_state()["unrecoverable"])
        self.assertTrue(inbox.peek_loop_state()["unrecoverable"])

    async def test_unregistered_start_retries_registration(self):
        client = FakeHttpClient()
        client.token = None
        inbox = InboxManager(client)
        attempts = []

        async def recover(reason):
            attempts.append(reason)
            if len(attempts) >= 3:
                client.token = "T"
                return True
            return False

        inbox.set_session_recovery(recover)
        await self._run_until(inbox, lambda: inbox._peek_ok_count > 0)
        self.assertEqual(attempts, ["not_registered"] * 3)
        self.assertGreater(inbox._peek_ok_count, 0)

    async def test_epoch_reset_never_acks_old_seqs(self):
        client = FakeHttpClient()
        inbox = InboxManager(client)
        await inbox._absorb([_msg(501)])
        inbox._last_acked_seq = 500
        await inbox.reset_for_new_session(epoch_changed=True)
        # New server: seqs restart from 1.
        await inbox._absorb([_msg(1), _msg(2)])
        drained = await inbox.drain()
        self.assertEqual(len(drained), 3)
        self.assertEqual(client.acks, [2])
        self.assertEqual(inbox._last_acked_seq, 2)

    async def test_same_epoch_reset_keeps_cursor(self):
        inbox = InboxManager(FakeHttpClient())
        inbox._last_acked_seq = 40
        await inbox.reset_for_new_session(epoch_changed=False)
        self.assertEqual(inbox._last_acked_seq, 40)


# ── 4. Server-level re-registration ───────────────────────────────────────


class _RegClient(FakeHttpClient):
    def __init__(self):
        super().__init__()
        self.agent_id = "coder-1"
        self.server_epoch = "E1"
        self.next_epoch = "E1"
        self.registrations = 0

    def register(self):
        self.registrations += 1
        self.token = f"T{self.registrations}"
        self.server_epoch = self.next_epoch
        return {"status": "ok", "agent_id": self.agent_id,
                "token": self.token, "server_epoch": self.server_epoch}


class TestServerRecovery(unittest.IsolatedAsyncioTestCase):
    def _server(self):
        srv = PlutoMCPServer(agent_id="coder-1", http_port=1,
                             auto_snapshot_enabled=False)
        srv.client = _RegClient()
        srv.inbox._client = srv.client
        srv.lock_mgr._client = srv.client
        srv._ever_registered = True
        return srv

    async def test_reregister_releases_locks_and_queues_notice(self):
        srv = self._server()
        srv.lock_mgr.MIN_RENEW_INTERVAL_S = 60
        await srv.lock_mgr.register("LOCK-1", "src/a.py", 60000, 7)
        srv.client.next_epoch = "E2"
        self.assertTrue(await srv._recover_session("session_not_found"))
        notice = srv.take_session_notice()
        self.assertEqual(notice["reason"], "server_restarted")
        self.assertEqual(notice["locks_released"][0]["lock_ref"], "LOCK-1")
        self.assertIsNone(srv.take_session_notice())
        lost = srv.lock_mgr.take_lost()
        self.assertEqual(lost[0]["fencing_token"], 7)
        self.assertEqual(srv.lock_mgr.held_locks(), [])

    async def test_reclaimed_locks_stay_held(self):
        srv = self._server()
        srv.lock_mgr.MIN_RENEW_INTERVAL_S = 60
        await srv.lock_mgr.register("LOCK-1", "src/a.py", 60000, 1)
        await srv.lock_mgr.register("LOCK-2", "src/b.py", 60000, 2)
        orig = srv.client.register

        def register_with_reclaim():
            resp = orig()
            resp["reclaimed_locks"] = [{"lock_ref": "LOCK-1",
                                        "resource": "src/a.py"}]
            return resp

        srv.client.register = register_with_reclaim
        self.assertTrue(await srv._recover_session("session_not_found"))
        notice = srv.take_session_notice()
        self.assertEqual(notice["locks_kept"], ["LOCK-1"])
        self.assertEqual([l["lock_ref"] for l in notice["locks_released"]],
                         ["LOCK-2"])
        self.assertEqual([h["lock_ref"] for h in srv.lock_mgr.held_locks()],
                         ["LOCK-1"])
        await srv.lock_mgr.shutdown()

    async def test_session_reset_forgets_pending_waits(self):
        srv = self._server()
        srv.client.acquire = lambda *a, **k: {"status": "wait",
                                              "wait_ref": "WAIT-5"}
        srv.setup_capabilities()
        await srv.mcp.call_tool("pluto_lock_acquire", {"resource": "A"})
        await srv._recover_session("session_not_found")
        # A grant reusing the old wait_ref must not be auto-renewed as "A".
        await srv.inbox._absorb([{"event": "lock_granted",
                                  "wait_ref": "WAIT-5", "lock_ref": "LOCK-9",
                                  "seq_token": 1}])
        self.assertEqual(srv.lock_mgr.held_locks(), [])

    async def test_notice_piggybacks_once_on_tool_result(self):
        srv = self._server()
        srv.setup_capabilities()
        await srv._recover_session("session_not_found")
        first = await srv.mcp.call_tool(
            "pluto_send", {"to": "b", "payload": {"x": 1}})
        self.assertIn("_pluto_session", json.dumps(first, default=str))
        second = await srv.mcp.call_tool(
            "pluto_send", {"to": "b", "payload": {"x": 1}})
        self.assertNotIn("_pluto_session", json.dumps(second, default=str))


# ── 5. Lock renewal tolerates transient failures ──────────────────────────


class _FlakyRenew(FakeHttpClient):
    def __init__(self, script):
        super().__init__()
        self.script = list(script)

    def renew(self, lock_ref, ttl_ms):
        super().renew(lock_ref, ttl_ms)
        step = self.script.pop(0) if self.script else "ok"
        if step == "raise":
            raise TimeoutError("timed out")
        if step == "denied":
            return {"status": "error", "reason": "not_found"}
        return {"status": "ok"}


class TestRenewRetry(unittest.IsolatedAsyncioTestCase):
    async def _mgr(self, script):
        mgr = LockManager(_FlakyRenew(script))
        mgr.MIN_RENEW_INTERVAL_S = 0.01
        mgr.RETRY_BACKOFF_S = (0.01,)
        mgr.EXPIRY_MARGIN_S = 0.0
        return mgr

    async def test_one_timeout_does_not_lose_lock(self):
        mgr = await self._mgr(["raise", "ok", "ok"])
        await mgr.register("L-1", "r", 3000)  # renews every 1 s
        await asyncio.sleep(1.3)
        self.assertEqual(mgr.take_lost(), [])
        self.assertEqual([h["lock_ref"] for h in mgr.held_locks()], ["L-1"])
        self.assertGreaterEqual(len(mgr._client.renew_calls), 2)
        await mgr.shutdown()

    async def test_denial_is_final_immediately(self):
        mgr = await self._mgr(["denied"])
        await mgr.register("L-2", "r", 300, 11)
        for _ in range(100):
            if mgr.lost_summary()["lost_total"]:
                break
            await asyncio.sleep(0.01)
        lost = mgr.take_lost()
        self.assertIn("not_found", lost[0]["reason"])
        self.assertEqual(lost[0]["fencing_token"], 11)
        self.assertEqual(len(mgr._client.renew_calls), 1)


# ── 6. Tool surface ───────────────────────────────────────────────────────


class _GrantRaceClient(FakeHttpClient):
    def acquire(self, resource, mode, ttl_ms, max_wait_ms=None):
        return {"status": "wait", "wait_ref": "W-1"}


class TestToolSurface(unittest.IsolatedAsyncioTestCase):
    def _tools(self, client=None):
        client = client or FakeHttpClient()
        inbox = InboxManager(client)
        lock_mgr = LockManager(client)
        lock_mgr.MIN_RENEW_INTERVAL_S = 60
        mcp = FastMCP(name="t")
        register_tools(mcp, client, inbox, lock_mgr)
        return mcp, inbox, lock_mgr

    async def test_annotations_and_always_load(self):
        mcp, _, _ = self._tools()
        tools = {t.name: t for t in await mcp.list_tools()}
        self.assertTrue(tools["pluto_list_agents"].annotations.readOnlyHint)
        self.assertFalse(tools["pluto_send"].annotations.readOnlyHint)
        self.assertFalse(tools["pluto_send"].annotations.destructiveHint)
        self.assertTrue(tools["pluto_lock_release"].annotations.idempotentHint)
        self.assertEqual(tools["pluto_recv"].meta,
                         {"anthropic/alwaysLoad": True})
        self.assertTrue(all(t.title for t in tools.values()))

    def test_instructions_name_core_tools_and_fit(self):
        for name in ("pluto_recv", "pluto_send", "pluto_lock_acquire",
                     "_pluto_lock_lost", "pluto_health"):
            self.assertIn(name, SERVER_INSTRUCTIONS)
        self.assertLess(len(SERVER_INSTRUCTIONS), 4096)

    async def test_grant_before_wait_response_is_renewed(self):
        mcp, inbox, lock_mgr = self._tools(_GrantRaceClient())
        # The grant reaches the inbox before acquire returns "wait".
        await inbox._absorb([{"event": "lock_granted", "wait_ref": "W-1",
                              "lock_ref": "LOCK-9", "fencing_token": 3,
                              "seq_token": 1}])
        await mcp.call_tool("pluto_lock_acquire", {"resource": "r"})
        held = lock_mgr.held_locks()
        self.assertEqual(held[0]["lock_ref"], "LOCK-9")
        self.assertEqual(held[0]["fencing_token"], 3)
        await lock_mgr.shutdown()

    async def test_invalid_mode_and_ttl_rejected(self):
        mcp, _, _ = self._tools()
        with self.assertRaises(Exception):
            await mcp.call_tool("pluto_lock_acquire",
                                {"resource": "r", "mode": "exclusive"})
        with self.assertRaises(ToolError):
            await mcp.call_tool("pluto_lock_acquire",
                                {"resource": "r", "ttl_ms": 5})

    async def test_unregistered_error_is_actionable(self):
        client = PlutoHttpClient("127.0.0.1", 1, agent_id="a")
        mcp, _, _ = self._tools(client)
        with self.assertRaises(ToolError) as cm:
            await mcp.call_tool("pluto_send", {"to": "b", "payload": {}})
        self.assertIn("PlutoServer.sh", str(cm.exception))

    async def test_unreachable_server_error_is_actionable(self):
        client = PlutoHttpClient("127.0.0.1", 1, agent_id="a")
        client.token = "T"
        mcp, _, _ = self._tools(client)
        with self.assertRaises(ToolError) as cm:
            await mcp.call_tool("pluto_list_agents", {})
        self.assertIn("Cannot reach the Pluto server", str(cm.exception))

    async def test_blocking_calls_capped_per_client(self):
        with mock.patch.dict(os.environ, {"PLUTO_MCP_CLIENT": "copilot"}):
            mcp, inbox, _ = self._tools()
        seen = {}

        async def fake_wait(timeout_s=0, drain=True):
            seen["timeout"] = timeout_s
            return []

        inbox.wait_for_messages = fake_wait
        await mcp.call_tool("pluto_wait_for_messages", {"timeout_s": 300})
        self.assertEqual(seen["timeout"], 25.0)


# ── 7. SIGTERM unregisters ────────────────────────────────────────────────


class TestSigtermUnregisters(unittest.TestCase):
    def test_sigterm_sends_unregister(self):
        srv = _FakePluto()
        srv.routes["/agents/register"] = (200, {
            "status": "ok", "token": "TOK", "agent_id": "sig-1",
            "session_id": "s", "server_epoch": "E"})
        srv.routes["/agents/peek"] = (200, {"status": "ok", "messages": []})
        entry = os.path.join(_PROJECT, "src_py", "agent_mcp_friend",
                             "pluto_mcp_friend.py")
        proc = subprocess.Popen(
            [sys.executable, entry, "--agent-id", "sig-1", "--host",
             "127.0.0.1", "--http-port", str(srv.port),
             "--no-auto-snapshot"],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL)
        try:
            init = {"jsonrpc": "2.0", "id": 1, "method": "initialize",
                    "params": {"protocolVersion": "2025-06-18",
                               "capabilities": {},
                               "clientInfo": {"name": "t", "version": "1"}}}
            proc.stdin.write((json.dumps(init) + "\n").encode())
            proc.stdin.flush()
            end = time.time() + 15
            while time.time() < end and "/agents/peek" not in srv.paths():
                time.sleep(0.05)
            self.assertIn("/agents/register", srv.paths())
            proc.send_signal(signal.SIGTERM)
            proc.wait(timeout=10)
            self.assertIn("/agents/unregister", srv.paths())
        finally:
            if proc.poll() is None:
                proc.kill()
            srv.close()


if __name__ == "__main__":
    unittest.main()
