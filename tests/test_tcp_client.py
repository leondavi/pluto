"""Tests for the TCP client (pluto_sdk.tcp_client.PlutoClient).

A scripted in-process TCP server covers reply pairing, heartbeats, server
close and registration failures. One test runs against a private Erlang
server on spare ports to check that the heartbeat really keeps a session
(and its lock) alive past the server's eviction timeout.
"""

import json
import os
import shutil
import socket
import subprocess
import sys
import threading
import time
import unittest
from unittest import mock

_ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
sys.path.insert(0, os.path.join(_ROOT, "src_py"))

from pluto_sdk import cli as pluto_cli  # noqa: E402
from pluto_sdk.errors import PlutoError  # noqa: E402
from pluto_sdk.tcp_client import PlutoClient  # noqa: E402
import pluto_client_def  # noqa: E402


class FakeServer:
    """Line-JSON TCP server; *handler(req, conn)* returns a reply dict,
    None (no reply), or ("delay", seconds, reply), or "close"."""

    def __init__(self, handler):
        self.handler = handler
        self.requests: list[dict] = []
        self.sock = socket.socket()
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(8)
        self.port = self.sock.getsockname()[1]
        self.conns = []
        threading.Thread(target=self._accept, daemon=True).start()

    def _accept(self):
        while True:
            try:
                conn, _ = self.sock.accept()
            except OSError:
                return
            self.conns.append(conn)
            threading.Thread(target=self._serve, args=(conn,), daemon=True).start()

    def _serve(self, conn):
        buf = b""
        lock = threading.Lock()

        def send(obj):
            with lock:
                try:
                    conn.sendall((json.dumps(obj) + "\n").encode())
                except OSError:
                    pass

        while True:
            try:
                chunk = conn.recv(4096)
            except OSError:
                return
            if not chunk:
                return
            buf += chunk
            while b"\n" in buf:
                line, buf = buf.split(b"\n", 1)
                req = json.loads(line)
                self.requests.append(req)
                if req.get("op") == "register":
                    send({"status": "ok", "session_id": "S1",
                          "agent_id": req["agent_id"]})
                    continue
                out = self.handler(req)
                if out == "close":
                    conn.close()
                    return
                if isinstance(out, bytes):
                    with lock:
                        conn.sendall(out)
                    continue
                if isinstance(out, tuple) and out[0] == "delay":
                    _, secs, reply = out
                    threading.Timer(secs, send, args=(reply,)).start()
                elif out is not None:
                    send(out)

    def ops(self):
        return [r.get("op") for r in self.requests]

    def close(self):
        for c in self.conns:
            try:
                c.close()
            except OSError:
                pass
        self.sock.close()


def _client(port, **kw):
    kw.setdefault("heartbeat_interval", 0)
    return PlutoClient(host="127.0.0.1", port=port, agent_id="t1", **kw)


class TestReplyPairing(unittest.TestCase):
    """H3: a timed-out request's late reply must never reach the next caller."""

    def test_late_reply_is_not_returned_to_next_call(self):
        def handler(req):
            if req["op"] == "acquire":
                return ("delay", 0.4, {"status": "ok", "lock_ref": "LOCK-1"})
            if req["op"] == "stats":
                return {"status": "ok", "counters": {"x": 1}}
            return {"status": "ok"}

        srv = FakeServer(handler)
        c = _client(srv.port, timeout=0.15)
        c.connect()
        try:
            with self.assertRaises(PlutoError):
                c.acquire("r")
            time.sleep(0.5)  # the late LOCK-1 reply arrives now
            c.timeout = 2.0
            stats = c.stats()
            self.assertNotIn("lock_ref", stats)
            self.assertEqual(stats.get("counters"), {"x": 1})
        finally:
            c.disconnect()
            srv.close()

    def test_malformed_reply_keeps_pairing_aligned(self):
        def handler(req):
            if req["op"] == "set_status":
                return b"not json\n"
            return {"status": "ok", "counters": {"x": 2}}

        srv = FakeServer(handler)
        c = _client(srv.port, timeout=2.0)
        c.connect()
        try:
            bad = c._send_and_wait({"op": "set_status",
                                    "custom_status": "busy"})
            self.assertEqual(bad.get("reason"), "malformed_reply")
            # The next request still gets its own reply.
            self.assertEqual(c.stats().get("counters"), {"x": 2})
        finally:
            c.disconnect()
            srv.close()

    def test_concurrent_callers_get_their_own_reply(self):
        def handler(req):
            time.sleep(0.01)
            return {"status": "ok", "echo": req.get("custom_status")
                    or req.get("agent_id")}

        srv = FakeServer(handler)
        c = _client(srv.port, timeout=5)
        c.connect()
        bad = []

        def worker(tag):
            for i in range(15):
                key = f"{tag}-{i}"
                resp = c.agent_status(key)
                if resp.get("echo") != key:
                    bad.append((key, resp))

        threads = [threading.Thread(target=worker, args=(t,)) for t in "abcd"]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
        c.disconnect()
        srv.close()
        self.assertEqual(bad, [])


class TestHeartbeatAndLifecycle(unittest.TestCase):
    """H4: keep-alive pings, server close, register status, cleanup."""

    def test_ping(self):
        srv = FakeServer(lambda r: {"status": "pong", "ts": 1})
        c = _client(srv.port)
        c.connect()
        self.assertEqual(c.ping()["status"], "pong")
        c.disconnect()
        srv.close()

    def test_heartbeat_pings_when_idle_and_stops_on_disconnect(self):
        srv = FakeServer(lambda r: {"status": "pong"})
        c = _client(srv.port, heartbeat_interval=0.2)
        c.connect()
        time.sleep(2.5)
        pings = srv.ops().count("ping")
        self.assertGreaterEqual(pings, 2)
        hb = c._heartbeat_thread
        c.disconnect()
        self.assertFalse(hb.is_alive())
        self.assertFalse(c._reader_thread.is_alive())
        srv.close()

    def test_heartbeat_on_by_default(self):
        self.assertEqual(PlutoClient().heartbeat_interval,
                         pluto_client_def.DEFAULT_HEARTBEAT_INTERVAL)

    def test_server_close_wakes_waiting_caller(self):
        srv = FakeServer(lambda r: "close" if r["op"] == "stats" else None)
        c = _client(srv.port, timeout=10)
        c.connect()
        t0 = time.monotonic()
        with self.assertRaises(PlutoError) as ctx:
            c.stats()
        self.assertLess(time.monotonic() - t0, 3.0)
        self.assertIn("closed", str(ctx.exception))
        with self.assertRaises(PlutoError):
            c.stats()  # later calls fail fast too
        self.assertFalse(c.connected)
        c.disconnect()
        srv.close()

    def test_register_failure_raises_and_cleans_up(self):
        srv = FakeServer(lambda r: None)
        srv_handler_register = {"status": "error", "reason": "bad_request"}

        orig = srv._serve

        def serve(conn):
            buf = b""
            while True:
                chunk = conn.recv(4096)
                if not chunk:
                    return
                buf += chunk
                if b"\n" in buf:
                    conn.sendall((json.dumps(srv_handler_register) + "\n").encode())
                    buf = b""
        srv._serve = serve
        c = _client(srv.port, timeout=2)
        with self.assertRaises(PlutoError) as ctx:
            c.connect()
        self.assertIn("bad_request", str(ctx.exception))
        self.assertIsNone(c._sock)
        time.sleep(0.1)
        self.assertFalse(c._reader_thread.is_alive())
        srv._serve = orig
        srv.close()

    def test_connect_uses_timeout(self):
        seen = {}

        def fake_create(addr, timeout=None):
            seen["timeout"] = timeout
            raise socket.timeout("timed out")

        c = PlutoClient(host="127.0.0.1", port=1, timeout=3, connect_timeout=1.5)
        with mock.patch("socket.create_connection", fake_create):
            with self.assertRaises(OSError):
                c.connect()
        self.assertEqual(seen["timeout"], 1.5)
        self.assertIsNone(c._heartbeat_thread)


class TestCliDoesNotRegister(unittest.TestCase):
    """`ping` / `stats` must not register (no agent_joined broadcast)."""

    def _run(self, command, handler):
        srv = FakeServer(handler)
        argv = ["pluto_client", "--host", "127.0.0.1", "--port", str(srv.port),
                command]
        with mock.patch.object(sys, "argv", argv), \
                mock.patch("builtins.print"):
            try:
                pluto_cli.main()
            except SystemExit as exc:
                self.assertIn(exc.code, (0, None))
        srv.close()
        return srv.ops()

    def test_ping(self):
        ops = self._run("ping", lambda r: {"status": "pong"})
        self.assertEqual(ops, ["ping"])

    def test_stats(self):
        ops = self._run("stats", lambda r: {"status": "ok", "counters": {}})
        self.assertEqual(ops, ["stats"])

    def test_list_registers(self):
        ops = self._run("list", lambda r: {"status": "ok", "agents": []})
        self.assertEqual(ops[0], "register")


class TestDefaults(unittest.TestCase):
    """M8: one set of defaults matching config/pluto_config.json."""

    def test_defaults_match_tracked_config(self):
        with open(os.path.join(_ROOT, "config", "pluto_config.json")) as f:
            srv = json.load(f)["pluto_server"]
        self.assertEqual(pluto_client_def.DEFAULT_PORT, srv["host_tcp_port"])
        self.assertEqual(pluto_client_def.DEFAULT_HTTP_PORT, srv["host_http_port"])

    def test_resolve_endpoint_prefers_env_config(self):
        import tempfile
        with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as f:
            json.dump({"pluto_server": {"host_ip": "10.1.2.3",
                                        "host_tcp_port": 7100,
                                        "host_http_port": 7102}}, f)
        try:
            with mock.patch.dict(os.environ, {"PLUTO_CONFIG": f.name}):
                self.assertEqual(pluto_client_def.resolve_endpoint(),
                                 ("10.1.2.3", 7100, 7102))
                self.assertEqual(
                    pluto_client_def.resolve_endpoint("h", 1, 2), ("h", 1, 2))
        finally:
            os.unlink(f.name)


_EBIN = os.path.join(_ROOT, "src_erl", "_build", "default", "lib", "pluto", "ebin")


def _free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


@unittest.skipUnless(shutil.which("erl") and os.path.isdir(_EBIN),
                     "erl or compiled ebin not available")
class TestHeartbeatLive(unittest.TestCase):
    """Private server (spare ports) with a 2 s heartbeat timeout."""

    @classmethod
    def setUpClass(cls):
        import tempfile
        cls.base = tempfile.mkdtemp(prefix="pluto-tcp-")
        cls.tcp, cls.http = _free_port(), _free_port()
        cfg = os.path.join(cls.base, "config.json")
        with open(cfg, "w") as f:
            json.dump({"pluto_server": {"host_ip": "127.0.0.1",
                                        "host_tcp_port": cls.tcp,
                                        "host_http_port": cls.http}}, f)
        env = dict(os.environ, PLUTO_CONFIG=cfg,
                   PLUTO_SMARTTASKS_HOME=os.path.join(cls.base, "home"))
        cls.log = open(os.path.join(cls.base, "server.log"), "ab")
        cls.proc = subprocess.Popen(
            ["erl", "-noshell", "-pa", _EBIN,
             "-pluto", "persistence_dir", f'"{cls.base}/state"',
             "-pluto", "event_log_dir", f'"{cls.base}/events"',
             "-pluto", "signal_dir", f'"{cls.base}/signals"',
             "-pluto", "heartbeat_timeout_ms", "2000",
             "-pluto", "heartbeat_sweep_ms", "300",
             "-eval", "{ok,_}=application:ensure_all_started(pluto)."],
            env=env, stdin=subprocess.DEVNULL, stdout=cls.log,
            stderr=cls.log, cwd=cls.base)
        end = time.time() + 20
        while time.time() < end:
            try:
                socket.create_connection(("127.0.0.1", cls.tcp), 0.5).close()
                return
            except OSError:
                time.sleep(0.1)
        cls.proc.kill()
        raise RuntimeError("private server did not start")

    @classmethod
    def tearDownClass(cls):
        cls.proc.kill()
        cls.proc.wait()
        cls.log.close()
        shutil.rmtree(cls.base, ignore_errors=True)

    def _holder(self, resource):
        probe = PlutoClient("127.0.0.1", self.tcp, agent_id="probe",
                            heartbeat_interval=0)
        probe.connect()
        try:
            return probe.resource_info(resource).get("current_holders")
        finally:
            probe.disconnect()

    def test_heartbeat_keeps_session_and_lock(self):
        c = PlutoClient("127.0.0.1", self.tcp, agent_id="hb-on",
                        heartbeat_interval=0.5)
        c.connect()
        try:
            c.acquire("res-hb-on", ttl_ms=60000)
            time.sleep(4.0)
            self.assertTrue(c.connected, c.closed_reason)
            self.assertTrue(self._holder("res-hb-on"))
            self.assertEqual(c.ping()["status"], "pong")
        finally:
            c.disconnect()

    def test_without_heartbeat_server_evicts_and_caller_is_told(self):
        c = PlutoClient("127.0.0.1", self.tcp, agent_id="hb-off",
                        heartbeat_interval=0, timeout=5)
        c.connect()
        c.acquire("res-hb-off", ttl_ms=60000)
        time.sleep(4.0)
        # The server killed the silent session (its locks enter the
        # reconnect grace period); the client noticed the close.
        self.assertFalse(c.connected)
        self.assertEqual(c.closed_reason, "closed by server")
        t0 = time.monotonic()
        with self.assertRaises(PlutoError):
            c.stats()
        self.assertLess(time.monotonic() - t0, 2.0)
        c.disconnect()


if __name__ == "__main__":
    unittest.main()
