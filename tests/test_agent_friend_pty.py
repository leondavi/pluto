"""End-to-end PlutoAgentFriend run in a real PTY against a fake HTTP server.

The fake server speaks the subset of the Pluto HTTP API the wrapper uses
(health, register, peek, ack, unregister) on a spare port; the "agent" is
a tiny line-reading script whose terminal echo drives echo confirmation.
"""

import json
import os
import pty
import select
import socket
import sys
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

_THIS_DIR = os.path.dirname(os.path.abspath(__file__))
_PROJECT = os.path.abspath(os.path.join(_THIS_DIR, ".."))
_WRAPPER = os.path.join(_PROJECT, "src_py", "agent_friend", "pluto_agent_friend.py")

_AGENT = r"""
import sys
print("fake agent ready", flush=True)
for line in sys.stdin:
    print("GOT:" + line.strip(), flush=True)
print("fake agent bye", flush=True)
"""


class FakePluto:
    def __init__(self, port):
        self.port = port
        self.epoch = "E1"
        self.seq = 0
        self.inbox: dict[int, dict] = {}
        self.tokens: set[str] = set()
        self.acks: list[int] = []
        self.registers = 0
        self.lock = threading.Lock()
        self.httpd = None

    def push(self, **msg):
        with self.lock:
            self.seq += 1
            self.inbox[self.seq] = dict(msg, seq_token=self.seq)
            return self.seq

    def restart(self):
        with self.lock:
            self.epoch, self.seq, self.inbox, self.tokens = "E2", 0, {}, set()
            self.acks_before, self.acks = self.acks, []

    def start(self):
        fake = self

        class H(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def _send(self, code, obj):
                body = json.dumps(obj).encode()
                self.send_response(code)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def do_GET(self):
                u = urlparse(self.path)
                q = {k: v[0] for k, v in parse_qs(u.query).items()}
                if u.path == "/health":
                    return self._send(200, {"status": "ok", "version": "x",
                                            "server_epoch": fake.epoch})
                if u.path == "/agents/peek":
                    if "token" not in q:
                        return self._send(400, {"error": "missing token"})
                    with fake.lock:
                        if q["token"] not in fake.tokens:
                            return self._send(404, {"status": "error",
                                                    "reason": "session_not_found"})
                        since = int(q.get("since_token", 0))
                        msgs = [m for s, m in sorted(fake.inbox.items()) if s > since]
                    return self._send(200, {"status": "ok", "messages": msgs})
                self._send(404, {"status": "error", "reason": "unknown_route"})

            def do_POST(self):
                n = int(self.headers.get("Content-Length", 0))
                body = json.loads(self.rfile.read(n) or b"{}")
                with fake.lock:
                    if self.path == "/agents/register":
                        fake.registers += 1
                        tok = f"PLUTO-TOK{fake.registers}"
                        fake.tokens.add(tok)
                        return self._send(200, {"status": "ok", "token": tok,
                                                "agent_id": body["agent_id"],
                                                "server_epoch": fake.epoch})
                    if self.path == "/agents/ack":
                        if body.get("token") not in fake.tokens:
                            return self._send(404, {"status": "error",
                                                    "reason": "session_not_found"})
                        up = int(body["up_to_seq"])
                        fake.acks.append(up)
                        for s in [s for s in fake.inbox if s <= up]:
                            del fake.inbox[s]
                        return self._send(200, {"status": "ok", "drained": 1})
                self._send(200, {"status": "ok"})

            def log_message(self, *a):
                pass

        self.httpd = ThreadingHTTPServer(("127.0.0.1", self.port), H)
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()

    def stop(self):
        if self.httpd:
            self.httpd.shutdown()
            self.httpd.server_close()


def _free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class Driver:
    """Runs the wrapper in a PTY (as a user's terminal would)."""

    def __init__(self, port, agent_path, extra=()):
        argv = [sys.executable, _WRAPPER, "--agent-id", "e2e",
                "--host", "127.0.0.1", "--http-port", str(port),
                "--no-guide", "--no-auto-snapshot", "--silence-timeout", "0.5",
                *extra, "--", sys.executable, agent_path]
        env = dict(os.environ, PLUTO_ASK_TIMEOUT="5")
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            os.execve(argv[0], argv, env)
        self.out = b""
        self.lock = threading.Lock()
        self.done = False
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        while True:
            r, _, _ = select.select([self.fd], [], [], 0.1)
            if r:
                try:
                    d = os.read(self.fd, 4096)
                except OSError:
                    break
                if not d:
                    break
                with self.lock:
                    self.out += d
        self.done = True

    def text(self):
        with self.lock:
            return self.out.decode("utf-8", "replace")

    def wait_for(self, needle, timeout=30):
        end = time.monotonic() + timeout
        while time.monotonic() < end:
            if needle in self.text():
                return True
            time.sleep(0.05)
        return False

    def finish(self):
        try:
            os.write(self.fd, b"\x04")
        except OSError:
            pass
        end = time.monotonic() + 10
        while time.monotonic() < end:
            pid, status = os.waitpid(self.pid, os.WNOHANG)
            if pid:
                time.sleep(0.2)
                return os.waitstatus_to_exitcode(status)
            time.sleep(0.05)
        os.kill(self.pid, 9)
        os.waitpid(self.pid, 0)
        return None


class TestWrapperEndToEnd(unittest.TestCase):

    def setUp(self):
        import tempfile
        self.tmp = tempfile.mkdtemp()
        self.agent = os.path.join(self.tmp, "agent.py")
        with open(self.agent, "w") as f:
            f.write(_AGENT)
        self.port = _free_port()
        self.srv = FakePluto(self.port)

    def tearDown(self):
        self.srv.stop()

    def test_late_server_lock_grant_and_restart(self):
        d = Driver(self.port, self.agent)
        try:
            self.assertTrue(d.wait_for("fake agent ready"), d.text())
            self.assertTrue(d.wait_for("unreachable"), d.text())  # M4: told
            self.srv.start()                                       # server late
            self.assertTrue(d.wait_for("Connected to Pluto"), d.text())
            # First connect: the agent is told its token (M3).
            self.assertTrue(d.wait_for("GOT:[Pluto] PlutoAgentFriend is now connected"),
                            d.text())

            seq = self.srv.push(event="lock_granted", lock_ref="LOCK-42",
                                resource="src/a.py", wait_ref="W-1",
                                fencing_token=3)
            self.assertTrue(d.wait_for("GOT:Pluto coordination msgs"), d.text())
            self.assertIn("LOCK-42", d.text())                     # H2
            self.assertTrue(self._wait(lambda: seq in self.srv.acks))

            self.srv.restart()                                     # C2 / M3
            seq2 = self.srv.push(event="message", **{"from": "bob"},
                                 payload={"text": "after-restart"})
            self.assertTrue(d.wait_for("NEW session token is PLUTO-TOK2"), d.text())
            self.assertTrue(d.wait_for("after-restart"), d.text())
            self.assertTrue(self._wait(lambda: seq2 in self.srv.acks))
            self.assertEqual(self.srv.acks_before, [seq])
            self.assertEqual(self.srv.acks, [seq2])                # no stale ack
            self.assertNotIn("Pluto coordination msgs, process each:\r\n\r\nGOT", d.text())
        finally:
            code = d.finish()
        self.assertEqual(code, 0, d.text()[-2000:])
        self.assertIn("Disconnected from Pluto", d.text())         # Low

    @staticmethod
    def _wait(pred, timeout=15):
        end = time.monotonic() + timeout
        while time.monotonic() < end:
            if pred():
                return True
            time.sleep(0.05)
        return False


if __name__ == "__main__":
    unittest.main()
