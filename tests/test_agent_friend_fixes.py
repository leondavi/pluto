"""Regression tests for PlutoAgentFriend review findings (unit level).

Each class names the finding it covers. No real server is contacted.
"""

import io
import json
import os
import sys
import tempfile
import threading
import time
import unittest
from contextlib import redirect_stderr
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from unittest import mock

_THIS_DIR = os.path.dirname(os.path.abspath(__file__))
_PROJECT = os.path.abspath(os.path.join(_THIS_DIR, ".."))
sys.path.insert(0, os.path.join(_PROJECT, "src_py"))

from agent_friend import cli as af_cli  # noqa: E402
from agent_friend import pluto_connection as pc  # noqa: E402
from agent_friend.constants import AnsiStreamDecoder, strip_ansi  # noqa: E402
from agent_friend.events import ACTIONABLE_EVENTS, is_noise  # noqa: E402
from agent_friend.frameworks import (  # noqa: E402
    get_framework_cmd, get_framework_ready_pattern,
)
from agent_friend.message_formatter import MessageFormatter  # noqa: E402
from agent_friend.pluto_agent_friend import (  # noqa: E402
    AGENT_STATE_ASKING_USER, AGENT_STATE_READY, AgentStateDetector,
    PlutoAgentFriend, PlutoConnection, TerminalProxy,
)
from agent_friend.startup_injection import localize_guide  # noqa: E402
from pluto_sdk.errors import PlutoError, SessionLostError  # noqa: E402


# ── Fakes ─────────────────────────────────────────────────────────────────────

class FakeHttp:
    """Models one server process: global seq counter, per-agent inbox, epoch."""

    def __init__(self, epoch="E1"):
        self.epoch = epoch
        self.inbox: dict[int, dict] = {}
        self.acks: list[int] = []
        self.tokens: set[str] = set()
        self.register_fail = 0
        self.n_tokens = 0

    def push(self, seq, **msg):
        msg.setdefault("event", "message")
        msg.setdefault("from", "alice")
        msg.setdefault("payload", {"text": f"m{seq}"})
        self.inbox[seq] = dict(msg, seq_token=seq)

    def restart(self, epoch):
        self.epoch, self.inbox, self.tokens = epoch, {}, set()


class FakeClient:
    def __init__(self, srv: FakeHttp, agent_id="me", **_kw):
        self.srv, self.agent_id = srv, agent_id
        self.token = None
        self.server_epoch = None

    def register(self):
        if self.srv.register_fail > 0:
            self.srv.register_fail -= 1
            raise ConnectionRefusedError("refused")
        self.srv.n_tokens += 1
        self.token = f"T{self.srv.n_tokens}"
        self.srv.tokens.add(self.token)
        self.server_epoch = self.srv.epoch
        return {"status": "ok", "agent_id": self.agent_id, "token": self.token,
                "server_epoch": self.srv.epoch}

    def _check(self):
        if self.token not in self.srv.tokens:
            raise SessionLostError("session_not_found")

    def peek(self, since_token=0):
        self._check()
        return [dict(m) for s, m in sorted(self.srv.inbox.items()) if s > since_token]

    def ack(self, up_to):
        self._check()
        self.srv.acks.append(up_to)
        for s in [s for s in self.srv.inbox if s <= up_to]:
            del self.srv.inbox[s]
        return 0

    def fetch_server_epoch(self):
        return self.srv.epoch

    def unregister(self):
        self.srv.tokens.discard(self.token)
        return {"status": "ok"}


def _conn_with(srv, **kw):
    factory = lambda **k: FakeClient(srv, agent_id=k.get("agent_id", "me"))  # noqa: E731
    patcher = mock.patch.object(pc, "PlutoHttpClient", factory)
    patcher.start()
    conn = PlutoConnection(agent_id="me", **kw)
    return conn, patcher


def _wait(pred, timeout=5.0):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if pred():
            return True
        time.sleep(0.02)
    return False


def _friend(**kw):
    kw.setdefault("cmd", ["true"])
    kw.setdefault("agent_id", "me")
    f = PlutoAgentFriend(**kw)
    f._running = True
    f.write_status = lambda text: None  # keep test output clean
    return f


# ── C2: seqs from a previous server epoch never feed the ack cursor ──────────

class TestC2EpochAwareReregister(unittest.TestCase):

    def setUp(self):
        self.srv = FakeHttp("E1")
        self.conn, self.patcher = _conn_with(self.srv)
        self.assertTrue(self.conn.connect())

    def tearDown(self):
        self.patcher.stop()

    def test_old_seq_is_never_acked_after_server_restart(self):
        self.srv.push(501)
        self.conn._ingest(self.conn._client.peek(0))
        old = self.conn.drain_messages()
        self.assertEqual([m["seq_token"] for m in old], [501])

        self.srv.restart("E2")            # server restart: seqs restart at 1
        for s in (1, 2, 3):
            self.srv.push(s)
        self.assertTrue(self.conn._reregister())
        self.conn._ingest(self.conn._client.peek(self.conn._last_acked_seq))

        # The old message is still buffered for injection, without a seq.
        buffered = self.conn.drain_messages()
        self.assertEqual(len(buffered), 4)
        self.assertNotIn("seq_token", buffered[0])
        self.assertEqual(buffered[0]["prev_seq_token"], 501)

        self.conn.confirm_delivered([buffered[0]])   # inject the old one
        self.assertEqual(self.srv.acks, [])          # ...never ack(501)
        self.assertEqual(sorted(self.srv.inbox), [1, 2, 3])
        # Peek cursor still sees the new messages.
        self.assertEqual(len(self.conn._client.peek(self.conn._last_acked_seq)), 3)

        self.conn.confirm_delivered(buffered[1:])
        self.assertEqual(self.srv.acks, [3])
        self.assertEqual(self.srv.inbox, {})

    def test_same_epoch_keeps_cursors(self):
        """Session TTL expiry without a restart: seqs continue."""
        self.srv.push(7)
        self.conn._ingest(self.conn._client.peek(0))
        self.conn.confirm_delivered(self.conn.drain_messages())
        self.assertEqual(self.conn._last_acked_seq, 7)
        self.srv.tokens.clear()                      # session expired
        self.assertTrue(self.conn._reregister())
        self.assertEqual(self.conn._last_acked_seq, 7)
        self.assertIn(7, self.conn._seen_seqs)

    def test_reregister_reports_new_identity(self):
        seen = []
        self.conn.on_reregistered = seen.append
        self.srv.restart("E2")
        self.assertTrue(self.conn._reregister())
        self.assertEqual(seen[0]["token"], self.conn.full_token)
        self.assertTrue(seen[0]["epoch_changed"])

    def test_deterministic_frame_for_previous_epoch_uses_seq_zero(self):
        out = MessageFormatter.format_deterministic(
            [{"event": "message", "from": "a", "prev_seq_token": 501,
              "payload": {"x": 1}}])
        self.assertIn("<S<PLUTO seq=0>>", out)
        self.assertNotIn("seq=501", out)


# ── H1 / M4: the poll thread never dies; retries connect with backoff ────────

class TestH1PollLoopSurvives(unittest.TestCase):

    def setUp(self):
        self.p1 = mock.patch.object(pc, "BACKOFF_MIN_S", 0.05)
        self.p2 = mock.patch.object(pc, "BACKOFF_MAX_S", 0.2)
        self.p3 = mock.patch.object(pc, "PEEK_INTERVAL_S", 0.05)
        for p in (self.p1, self.p2, self.p3):
            p.start()

    def tearDown(self):
        for p in (self.p1, self.p2, self.p3):
            p.stop()

    def test_server_up_after_wrapper(self):
        srv = FakeHttp()
        srv.register_fail = 4
        status = []
        conn, patcher = _conn_with(srv, on_status=status.append)
        try:
            self.assertFalse(conn.connect())        # startup: server down
            conn.start_polling()
            srv.push(1)
            self.assertTrue(_wait(lambda: conn.has_messages()))
            self.assertTrue(conn._poll_thread.is_alive())
            self.assertTrue(any("unreachable" in s for s in status), status)
            self.assertTrue(any("Connected to Pluto" in s for s in status), status)
        finally:
            conn.disconnect()
            patcher.stop()

    def test_failed_reregister_keeps_polling(self):
        srv = FakeHttp()
        conn, patcher = _conn_with(srv)
        try:
            self.assertTrue(conn.connect())
            srv.restart("E2")
            srv.register_fail = 3                    # down while restarting
            conn.start_polling()
            time.sleep(0.3)
            self.assertTrue(conn._poll_thread.is_alive())
            srv.push(1)
            self.assertTrue(_wait(lambda: conn.has_messages()))
            self.assertEqual(conn._client.server_epoch, "E2")
        finally:
            conn.disconnect()
            patcher.stop()


class TestLowSessionLostClassification(unittest.TestCase):

    def test_classification(self):
        lost = PlutoConnection._is_session_lost
        self.assertTrue(lost(SessionLostError("session_not_found")))
        self.assertTrue(lost(PlutoError("not registered (no token)")))
        self.assertFalse(lost(PlutoError("HTTP 404 unknown_route")))
        self.assertFalse(lost(OSError("[Errno 401] something")))
        self.assertFalse(lost(ValueError("404")))


# ── H2: every actionable event renders; nothing renders -> "" ────────────────

class TestH2Formatter(unittest.TestCase):

    def test_lock_granted_and_wait_timeout_render(self):
        out = MessageFormatter.format([
            {"event": "lock_granted", "lock_ref": "LOCK-9", "resource": "f.py",
             "wait_ref": "W-1", "fencing_token": 4},
            {"event": "wait_timeout", "wait_ref": "W-2", "resource": "g.py"},
        ])
        self.assertIn("LOCK-9", out)
        self.assertIn("f.py", out)
        self.assertIn("W-2", out)
        self.assertIn("did NOT get", out)

    def test_every_actionable_event_renders(self):
        for ev in ACTIONABLE_EVENTS:
            msg = {"event": ev, "from": "x", "payload": {"k": 1}}
            self.assertFalse(is_noise(msg), ev)
            self.assertTrue(MessageFormatter.format([msg]).strip(), ev)

    def test_header_never_alone(self):
        self.assertEqual(MessageFormatter.format([{"event": "agent_joined"}]), "")

    def test_formatter_and_connection_share_noise_rules(self):
        reminder = {"event": "broadcast", "from": "pluto",
                    "payload": {"type": "heartbeat_reminder"}}
        self.assertTrue(PlutoConnection._is_noise(reminder))
        self.assertEqual(MessageFormatter.format([reminder]), "")

    def test_empty_render_is_not_injected_or_acked(self):
        f = _friend()
        f.pluto = mock.Mock()
        f.inject_and_submit_when_echoed = mock.Mock(return_value=True)
        real = {"event": "message", "from": "a", "payload": {}, "seq_token": 1}
        with mock.patch.object(f.formatter, "format", return_value=""):
            self.assertFalse(f._do_inject([real]))
        f.inject_and_submit_when_echoed.assert_not_called()
        f.pluto.confirm_delivered.assert_not_called()


# ── H5: ordered, locked input queue; flags after completion ──────────────────

class _Drainer:
    """Stands in for the copy loop: drains _ibuf and echoes it."""

    def __init__(self, proxy):
        self.proxy, self.out, self.stop = proxy, b"", False
        self.t = threading.Thread(target=self._run, daemon=True)
        self.t.start()

    def _run(self):
        while not self.stop:
            with self.proxy._io_lock:
                data, self.proxy._ibuf = self.proxy._ibuf, b""
            if data:
                self.out += data
                self.proxy._record_echo(data)
            time.sleep(0.005)


class TestH5InputOrdering(unittest.TestCase):

    def test_enter_is_queued_after_payload(self):
        p = TerminalProxy(["true"])
        p._master_fd = -1  # any direct os.write would fail loudly
        d = _Drainer(p)
        self.assertTrue(p.inject_and_submit_when_echoed("hello world", hard_deadline=2))
        d.stop = True
        self.assertEqual(d.out, b"hello world\r")

    def test_concurrent_injections_do_not_interleave(self):
        p = TerminalProxy(["true"])
        d = _Drainer(p)
        texts = [f"message number {i} " + "x" * 300 for i in range(4)]
        ts = [threading.Thread(target=p.inject_and_submit_when_echoed,
                               args=(t,), kwargs={"hard_deadline": 3})
              for t in texts]
        for t in ts:
            t.start()
        for t in ts:
            t.join()
        d.stop = True
        parts = d.out.split(b"\r")[:-1]
        self.assertEqual(sorted(parts), sorted(t.encode() for t in texts))

    def test_enqueue_is_thread_safe(self):
        p = TerminalProxy(["true"])

        def spam():
            for _ in range(2000):
                p._enqueue(b"a")
        ts = [threading.Thread(target=spam) for _ in range(8)]
        for t in ts:
            t.start()
        for t in ts:
            t.join()
        self.assertEqual(len(p._ibuf), 16000)

    def test_guide_flag_set_only_after_completion(self):
        f = _friend(guide_file=__file__, guide_startup_delay=0,
                    guide_ready_grace=0, guide_retries=0)
        f.detector.ever_ready = True
        gate = threading.Event()
        flags = []

        def slow_inject(*a, **k):
            flags.append(f._guide_injected)
            gate.wait(2)
            return True
        f.inject_and_submit_when_echoed = slow_inject
        t = threading.Thread(target=f._guide_injection_loop)
        t.start()
        self.assertTrue(_wait(lambda: flags))
        self.assertFalse(f._guide_injected)
        gate.set()
        t.join(3)
        self.assertTrue(f._guide_injected)
        self.assertEqual(flags, [False])
        self.assertTrue(f._startup_done.is_set())


# ── H6: ask detection on the last line + ask timeout ─────────────────────────

class TestH6AskingUser(unittest.TestCase):

    def test_question_in_earlier_line_does_not_latch(self):
        d = AgentStateDetector()
        d.analyse_output(b"Should I update the tests?\nDone. All 12 files updated.\n")
        self.assertNotEqual(d.state, AGENT_STATE_ASKING_USER)

    def test_sql_output_is_not_a_question(self):
        d = AgentStateDetector()
        d.analyse_output(b"SELECT id, name: FROM users;\n")
        self.assertNotEqual(d.state, AGENT_STATE_ASKING_USER)
        d.analyse_output(b"Selected rows: 5\n")
        self.assertNotEqual(d.state, AGENT_STATE_ASKING_USER)
        d.analyse_output(b"Select an option:\n")
        self.assertEqual(d.state, AGENT_STATE_ASKING_USER)

    def test_unanswered_question_times_out(self):
        d = AgentStateDetector(ask_timeout=120)
        d.analyse_output(b"Want me to also update the tests?\n")
        self.assertEqual(d.state, AGENT_STATE_ASKING_USER)
        self.assertFalse(d.is_ready_for_injection())
        d._last_output_time -= 121
        self.assertTrue(d.is_ready_for_injection())

    def test_ask_timeout_zero_disables(self):
        d = AgentStateDetector(ask_timeout=0)
        d.analyse_output(b"Proceed?\n")
        d._last_output_time -= 10_000
        self.assertFalse(d.is_ready_for_injection())

    def test_cli_flag(self):
        args = af_cli.build_parser().parse_args(["--agent-id", "a", "--ask-timeout", "30"])
        self.assertEqual(args.ask_timeout, 30.0)


# ── M1: a startup retry clears the line instead of stacking copies ───────────

class TestM1StartupRetry(unittest.TestCase):

    def test_retry_clears_line_first(self):
        f = _friend(guide_retries=2, guide_retry_delay=0.01, guide_ready_grace=0)
        events = []
        f.clear_input_line = lambda: events.append("clear")

        def inject(prompt, **k):
            events.append(("inject", k["submit_on_timeout"]))
            return False
        f.inject_and_submit_when_echoed = inject
        f._inject_startup_prompt("guide text", "startup guide", "g.md")
        self.assertEqual(events, [("inject", False), "clear", ("inject", False),
                                  "clear", ("inject", True)])


# ── M2: at-least-once; user drafts are never submitted ───────────────────────

class TestM2AtLeastOnce(unittest.TestCase):

    def _setup(self):
        f = _friend()
        f.pluto = mock.Mock()
        f._enqueue = mock.Mock()
        f._wait_ibuf_drained = mock.Mock(return_value=True)
        msgs = [{"event": "message", "from": "a", "payload": {"t": 1},
                 "seq_token": 5}]
        return f, msgs

    def test_unconfirmed_echo_is_not_acked_and_line_cleared(self):
        f, msgs = self._setup()
        f.clear_input_line = mock.Mock()
        f.inject_and_submit_when_echoed = mock.Mock(return_value=False)
        self.assertFalse(f._do_inject(msgs))
        f.pluto.confirm_delivered.assert_not_called()
        f.clear_input_line.assert_called_once()
        self.assertGreater(f._inject_retry_at, time.monotonic())

    def test_user_draft_is_left_alone(self):
        f, msgs = self._setup()
        f.clear_input_line = mock.Mock()

        def inject(*a, **k):
            f.detector.record_user_input()   # user types meanwhile
            return False
        f.inject_and_submit_when_echoed = inject
        f._inject_failures = 5               # even in blind mode
        self.assertFalse(f._do_inject(msgs))
        f.clear_input_line.assert_not_called()
        f._enqueue.assert_not_called()       # no Enter on their draft
        f.pluto.confirm_delivered.assert_not_called()

    def test_blind_submit_acked_only_if_agent_reacts(self):
        f, msgs = self._setup()
        f.clear_input_line = mock.Mock()
        f.inject_and_submit_when_echoed = mock.Mock(return_value=False)
        f._inject_failures = 3
        with mock.patch("agent_friend.pluto_agent_friend.SUBMIT_OBSERVE_S", 0.2):
            self.assertFalse(f._do_inject(msgs))           # no reaction
            f.pluto.confirm_delivered.assert_not_called()
            f._enqueue.assert_called_with(b"\r")
            f._inject_failures = 3

            def react(*a, **k):
                f.detector._last_output_time = time.monotonic() + 0.05
                return True
            f._wait_ibuf_drained = react
            self.assertTrue(f._do_inject(msgs))
        f.pluto.confirm_delivered.assert_called_once_with(msgs)

    def test_confirmed_echo_acks(self):
        f, msgs = self._setup()
        f.inject_and_submit_when_echoed = mock.Mock(return_value=True)
        self.assertTrue(f._do_inject(msgs))
        f.pluto.confirm_delivered.assert_called_once_with(msgs)


# ── M3: the agent is told its new token after a re-register ──────────────────

class TestM3ReregisterNotice(unittest.TestCase):

    def test_notice_injected_before_messages(self):
        f = _friend()
        f._on_pluto_reregistered({"agent_id": "me-2", "token": "PLUTO-NEW",
                                  "epoch_changed": True})
        self.assertIn("PLUTO-NEW", f._notice)
        self.assertIn("me-2", f._notice)
        typed = []
        f._inject_text = lambda text: typed.append(text) or True
        f.detector.state = AGENT_STATE_READY
        f.detector._user_typing_time = 0
        t = threading.Thread(target=f._injection_loop, daemon=True)
        t.start()
        self.assertTrue(_wait(lambda: typed))
        f._running = False
        self.assertIn("PLUTO-NEW", typed[0])
        self.assertIsNone(f._notice)

    def test_manual_mode_only_notifies(self):
        f = _friend(mode="manual")
        shown = []
        f._notify = shown.append
        f._on_pluto_reregistered({"agent_id": "me", "token": "T2"})
        self.assertIsNone(f._notice)
        self.assertIn("T2", shown[0])


# ── M5: framework table ──────────────────────────────────────────────────────

class TestM5Frameworks(unittest.TestCase):

    def test_commands(self):
        self.assertEqual(get_framework_cmd("cursor"), ["cursor-agent"])
        self.assertEqual(get_framework_cmd("codex", model="o3"), ["codex", "--model", "o3"])
        self.assertEqual(get_framework_cmd("gemini", model="g"), ["gemini", "-m", "g"])
        self.assertEqual(get_framework_cmd("copilot"), ["copilot"])

    def test_aider_prompts(self):
        for prompt in (b"\r\x1b[K> ", b"architect> ", b"ask> ", b"\xe2\x80\xba "):
            d = AgentStateDetector(ready_pattern=get_framework_ready_pattern("aider"))
            d.analyse_output(b"some output\n" + prompt)
            self.assertEqual(d.state, AGENT_STATE_READY, prompt)
        d = AgentStateDetector(ready_pattern=get_framework_ready_pattern("aider"))
        d.analyse_output(b"<div>text</div>\n")
        self.assertNotEqual(d.state, AGENT_STATE_READY)


# ── M6: ANSI stripping + stream decoding ─────────────────────────────────────

class TestM6Ansi(unittest.TestCase):

    def test_strip_more_sequences(self):
        raw = ("a\x1b]8;;https://x.y\x1b\\link\x1b]8;;\x1b\\b \x1b(Bc\x1b7d\x1b8 "
               "\x1bP1$r0m\x1b\\e \x1b[?25h\x1b[1;31mf\x1b]0;title\x07g")
        self.assertEqual(strip_ansi(raw), "alinkb cd e fg")

    def test_stream_decoder_split_chunks(self):
        raw = "héllo \x1b]8;;http://a\x1b\\L\x1b]8;;\x1b\\ \x1b[31mX שלום".encode()
        d = AnsiStreamDecoder()
        out = "".join(d.feed(raw[i:i + 1]) for i in range(len(raw)))
        self.assertEqual(out, "héllo L X שלום")

    def test_detector_uses_stream_decoder(self):
        d = AgentStateDetector()
        q = "Continue?".encode()
        d.analyse_output(b"\x1b[3")
        d.analyse_output(b"1m" + q[:4])
        d.analyse_output(q[4:] + b"\x1b[0m\n")
        self.assertEqual(d.state, AGENT_STATE_ASKING_USER)


# ── M7: confirm mode ─────────────────────────────────────────────────────────

class TestM7ConfirmMode(unittest.TestCase):

    def test_announce_once_then_inject_after_window(self):
        f = _friend(mode="confirm")
        notes = []
        f._notify = notes.append
        f._do_inject = mock.Mock(return_value=True)
        msgs = [{"event": "message", "from": "a", "payload": {}, "seq_token": 1}]
        f._confirm_then_inject(msgs)
        n = len(notes)
        self.assertTrue(any("without typing" in x for x in notes))
        f._confirm_then_inject(msgs)                 # no re-announcement
        self.assertEqual(len(notes), n)
        f._do_inject.assert_not_called()
        f._confirm_since -= 11
        f.detector._user_typing_time = 0
        f._confirm_then_inject(msgs)
        f._do_inject.assert_called_once_with(msgs)
        self.assertFalse(any("Press Enter" in x for x in notes))

    def test_typing_postpones(self):
        f = _friend(mode="confirm")
        f._notify = lambda m: None
        f._do_inject = mock.Mock()
        msgs = [{"event": "message", "from": "a", "payload": {}, "seq_token": 1}]
        f._confirm_then_inject(msgs)
        f._confirm_since -= 11
        f.detector.record_user_input()
        f._confirm_then_inject(msgs)
        f._do_inject.assert_not_called()


# ── M8: one set of port defaults ─────────────────────────────────────────────

class TestM8Ports(unittest.TestCase):

    def test_defaults_are_9202(self):
        self.assertEqual(PlutoConnection(agent_id="x").http_port, 9202)
        self.assertEqual(PlutoAgentFriend(cmd=["true"], agent_id="x").pluto.http_port, 9202)

    def test_cli_reads_config(self):
        with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as fh:
            json.dump({"pluto_server": {"host_ip": "10.9.9.9",
                                        "host_http_port": 7777}}, fh)
        try:
            with mock.patch.dict(os.environ, {"PLUTO_CONFIG": fh.name}):
                self.assertEqual(af_cli.resolve_pluto_endpoint(None, None),
                                 ("10.9.9.9", 7777))
        finally:
            os.unlink(fh.name)

    def test_guide_urls_localized(self):
        out = localize_guide("curl http://localhost:9001/agents/send", "h", 9202)
        self.assertEqual(out, "curl http://h:9202/agents/send")


# ── M9: --clean-snapshots without --agent-id ─────────────────────────────────

class TestM9CleanSnapshots(unittest.TestCase):

    def test_clean_all_without_agent_id(self):
        d = tempfile.mkdtemp()
        for name in ("a.plut", "a-recovery.md", "b.plut"):
            open(os.path.join(d, name), "w").close()
        with redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as cm:
            af_cli.main(["--clean-snapshots", "--snapshot-dir", d])
        self.assertEqual(cm.exception.code, 0)
        self.assertEqual(os.listdir(d), [])

    def test_agent_id_still_required_to_run(self):
        with redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as cm:
            af_cli.main(["--", "true"])
        self.assertEqual(cm.exception.code, 2)


# ── M10: version mismatch is a warning; only a missing capability refuses ────

class _PeekServer:
    def __init__(self, code):
        class H(BaseHTTPRequestHandler):
            def do_GET(self):
                body = json.dumps({"error": "x"}).encode()
                self.send_response(code)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *a):
                pass
        self.httpd = ThreadingHTTPServer(("127.0.0.1", 0), H)
        self.port = self.httpd.server_address[1]
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()

    def close(self):
        self.httpd.shutdown()
        self.httpd.server_close()


class TestM10VersionGate(unittest.TestCase):

    def test_mismatch_warns_and_continues(self):
        srv = _PeekServer(400)
        err = io.StringIO()
        try:
            with redirect_stderr(err):
                ok = af_cli.check_server_compat("127.0.0.1", srv.port, "v0.5.0", "v0.6.0")
        finally:
            srv.close()
        self.assertTrue(ok)
        self.assertIn("mismatch", err.getvalue())
        self.assertNotIn("--kill", err.getvalue())

    def test_missing_peek_refuses_without_kill_advice(self):
        srv = _PeekServer(404)
        err = io.StringIO()
        try:
            with redirect_stderr(err):
                ok = af_cli.check_server_compat("127.0.0.1", srv.port, "v0.2.1", "v0.6.0")
        finally:
            srv.close()
        self.assertFalse(ok)
        self.assertNotIn("--kill", err.getvalue())
        self.assertNotIn("PlutoServer.sh", err.getvalue())


# ── M12 + Low: synchronized status output, terminal restore, shutdown ────────

class TestM12StatusWriter(unittest.TestCase):

    def test_status_waits_for_quiet_output(self):
        p = TerminalProxy(["true"])
        p._loop_active = True
        p.write_status("\r\n[pluto-friend] hi\r\n")
        now = time.monotonic()
        p._last_agent_output = now
        p._obuf = b"\x1b[2K partial frame"
        self.assertEqual(p._take_status(now), b"")          # mid-frame
        p._obuf = b""
        self.assertEqual(p._take_status(now), b"")          # output not quiet yet
        self.assertEqual(p._take_status(now + 0.1), b"\r\n[pluto-friend] hi\r\n")

    def test_log_records_use_status_writer(self):
        import logging
        from agent_friend.pluto_agent_friend import _StatusLogHandler
        out = []
        h = _StatusLogHandler(out.append, logging.WARNING)
        log = logging.getLogger("test.m12")
        log.addHandler(h)
        log.propagate = False
        try:
            log.warning("line1\nline2")
            log.info("hidden")
        finally:
            log.removeHandler(h)
        self.assertEqual(len(out), 1)
        self.assertIn("line1\r\nline2", out[0])
        self.assertTrue(out[0].startswith("\r\n") and out[0].endswith("\r\n"))

    def test_status_goes_to_stderr_without_loop(self):
        p = TerminalProxy(["true"])
        err = io.StringIO()
        with redirect_stderr(err):
            p.write_status("x\r\n")
        self.assertEqual(err.getvalue(), "x\r\n")


class TestLowTerminalAndShutdown(unittest.TestCase):

    def test_restore_undoes_child_modes(self):
        p = TerminalProxy(["true"])
        p._filter_agent_output(b"\x1b[?1049h\x1b[?2004h\x1b[?25l")
        written = []
        with mock.patch("os.write", lambda fd, b: written.append(b) or len(b)):
            p.restore_terminal()
        out = b"".join(written)
        self.assertIn(b"\x1b[?1049l", out)
        self.assertIn(b"\x1b[?2004l", out)
        self.assertIn(b"\x1b[?25h", out)

    def test_alt_screen_left_by_child_is_not_reset(self):
        p = TerminalProxy(["true"])
        p._filter_agent_output(b"\x1b[?1049h...\x1b[?1049l")
        self.assertFalse(p._alt_screen_active)

    def test_disconnected_message_prints(self):
        f = _friend()
        f._info = mock.Mock()
        f.pluto = mock.Mock(connected=True)
        f.restore_terminal = mock.Mock()
        f._shutdown()
        f._info.assert_called_with("Disconnected from Pluto")

    def test_non_ascii_sentinel(self):
        s = TerminalProxy._sentinel_for("שלום עולם, הודעה מ-Pluto")
        self.assertTrue(s)
        echo = TerminalProxy._normalize_for_echo(
            "\x1b[1mשלום עולם, הודעה מ-Pluto\x1b[0m".encode())
        self.assertIn(s, echo)


if __name__ == "__main__":
    unittest.main()
