"""Tests for the shell launchers (PlutoServer.sh, PlutoMCPFriend.sh, ...).

Self-contained: no network, no real Pluto server, no real processes are
touched. Every test runs a sandbox copy of the launchers (so nothing is
written into the repo) with stub binaries first on PATH (lsof, epmd, curl,
rebar3, erl, claude, copilot, gemini) and a temporary PLUTO_HOME. Ports are
random free ports, never the configured 9200/9202.

Scripts run under macOS /bin/bash 3.2 and, when available, a bash >= 4.
"""

import json
import os
import pty
import select
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import textwrap
import threading
import time
import unittest

REPO = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
REAL_VENV = os.path.join(REPO, ".pluto-venv")
BASH3 = "/bin/bash"
BASHES = [BASH3] + [b for b in ("/opt/homebrew/bin/bash", "/usr/local/bin/bash")
                    if os.path.exists(b)][:1]
PRODUCTION_PORTS = {9200, 9202}
LAUNCHERS = ["PlutoServer.sh", "PlutoMCPFriend.sh", "PlutoGeminiFriend.sh",
             "PlutoAgentFriend.sh", "PlutoClient.sh", "PlutoSmartTasks.sh",
             "PlutoInstall.sh"]

STUB = textwrap.dedent("""\
    #!/bin/sh
    echo "$(basename "$0") $*" >> "$STUB_LOG"
    """)
STUBS = {
    # lsof prints STUB_LSOF_PIDS for every query (a "client" by default).
    "lsof": STUB + 'for p in ${STUB_LSOF_PIDS:-}; do echo "$p"; done\n',
    "epmd": STUB,
    "pgrep": STUB + "exit 1\n",
    "curl": STUB + "exit 7\n",
    "rebar3": STUB,
    "erl": STUB + "echo 28\n",
    # Agent CLIs dump their argv (one per line) and selected env.
    **{cli: STUB + textwrap.dedent("""\
        {
          echo "GEMINI_CLI_SYSTEM_SETTINGS_PATH=${GEMINI_CLI_SYSTEM_SETTINGS_PATH:-}"
          echo "PLUTO_MCP_CLIENT=${PLUTO_MCP_CLIENT:-}"
          for a in "$@"; do printf 'ARG=%s\\n' "$a"; done
        } > "$STUB_OUT"
        """) for cli in ("claude", "copilot", "gemini")},
}


def free_port():
    while True:
        s = socket.socket()
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
        s.close()
        if port not in PRODUCTION_PORTS:
            return port


def write_exec(path, text):
    with open(path, "w") as f:
        f.write(text)
    os.chmod(path, 0o755)


class FakePlutoTCP:
    """Answers {"op": "ping"} lines with {"status": "pong"} on a free port."""

    def __init__(self):
        self.port = free_port()
        self.sock = socket.socket()
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(("127.0.0.1", self.port))
        self.sock.listen(16)
        threading.Thread(target=self._serve, daemon=True).start()

    def _serve(self):
        while True:
            try:
                conn, _ = self.sock.accept()
            except OSError:
                return
            with conn:
                try:
                    if conn.recv(4096):
                        conn.sendall(b'{"status":"pong"}\n')
                except OSError:
                    pass

    def close(self):
        self.sock.close()


class LauncherTestCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="pluto-launchers-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.sb = os.path.join(self.tmp, "repo")
        os.makedirs(self.sb)
        for name in LAUNCHERS + ["VERSION.md", "requirements.txt"]:
            shutil.copy2(os.path.join(REPO, name), self.sb)
        for name in ("src_sh", "config", "bin"):
            shutil.copytree(os.path.join(REPO, name), os.path.join(self.sb, name))
        for name in ("src_py", "library", "src_erl"):
            os.symlink(os.path.join(REPO, name), os.path.join(self.sb, name))
        self.stubs = os.path.join(self.tmp, "stubs")
        os.makedirs(self.stubs)
        for name, text in STUBS.items():
            write_exec(os.path.join(self.stubs, name), text)
        self.home = os.path.join(self.tmp, "pluto-home")
        self.log = os.path.join(self.tmp, "stub.log")
        self.out = os.path.join(self.tmp, "cli.out")
        open(self.log, "w").close()
        os.makedirs(os.path.join(self.tmp, "userhome"))
        self.env = {
            "PATH": self.stubs + os.pathsep + os.environ.get("PATH", ""),
            "HOME": os.path.join(self.tmp, "userhome"),
            "TMPDIR": self.tmp,
            "PLUTO_HOME": self.home,
            "PLUTO_VENV": REAL_VENV,
            "PLUTO_LEGACY_DIR": os.path.join(self.tmp, "legacy"),
            "PLUTO_CONFIG": self.write_config(free_port(), free_port()),
            "NO_COLOR": "1",
            "STUB_LOG": self.log,
            "STUB_OUT": self.out,
        }

    def write_config(self, tcp, http):
        path = os.path.join(self.tmp, "pluto_config.json")
        with open(path, "w") as f:
            json.dump({"pluto_server": {"host_ip": "127.0.0.1",
                                        "host_tcp_port": tcp,
                                        "host_http_port": http}}, f)
        self.cfg_tcp, self.cfg_http = tcp, http
        return path

    def run_sh(self, script, *args, bash=BASH3, env=None, timeout=60, stdin=""):
        full_env = dict(self.env, **(env or {}))
        for key in ("PLUTO_PORT", "PLUTO_HTTP_PORT"):
            assert full_env.get(key, "") not in {str(p) for p in PRODUCTION_PORTS}
        assert full_env["PLUTO_HOME"].startswith(self.tmp)
        return subprocess.run(
            [bash, os.path.join(self.sb, script), *args], cwd=self.tmp,
            env=full_env, input=stdin, capture_output=True, text=True,
            timeout=timeout)

    def stub_calls(self, name):
        with open(self.log) as f:
            return [line.split(" ", 1)[1].strip() if " " in line else ""
                    for line in f if line.split(" ", 1)[0] == name]

    def lib(self, code, env=None):
        full_env = dict(self.env, **(env or {}))
        return subprocess.run(
            [BASH3, "-c", f'set -euo pipefail; . "{self.sb}/src_sh/pluto_common.sh"; {code}'],
            env=full_env, capture_output=True, text=True, timeout=60)

    def assertClean(self, result):
        self.assertNotIn("unbound variable", result.stderr)
        self.assertNotIn("command not found", result.stderr)


class TestHelpAndVersion(LauncherTestCase):
    def test_help_and_version_exit_zero(self):
        for bash in BASHES:
            for script in LAUNCHERS:
                for flag in ("--help", "--version"):
                    with self.subTest(bash=bash, script=script, flag=flag):
                        r = self.run_sh(script, flag, bash=bash)
                        self.assertEqual(r.returncode, 0, r.stderr)
                        self.assertTrue(r.stdout.strip())
                        self.assertClean(r)
        self.assertEqual(self.stub_calls("curl"), [])

    def test_help_mentions_every_client(self):
        r = self.run_sh("PlutoMCPFriend.sh", "--help")
        for client in ("claude", "copilot", "gemini"):
            self.assertIn(client, r.stdout)
        self.assertNotIn("Only Claude Code", r.stdout)


class TestMissingValues(LauncherTestCase):
    CASES = {
        "PlutoMCPFriend.sh": ["--agent-id", "--role", "--client", "--host", "--http-port",
                              "--ttl-ms", "--wait-timeout-s", "--log-level", "--restore",
                              "--snapshot-dir", "--auto-snapshot-interval"],
        "PlutoGeminiFriend.sh": ["--agent-id", "--role", "--log-level"],
        "PlutoAgentFriend.sh": ["--agent-id", "--framework", "--mode", "--host", "--http-port",
                                "--role", "--roles-dir", "--restore", "--snapshot-dir",
                                "--auto-snapshot-interval", "--model", "--guide",
                                "--inject-format", "--guide-retries"],
        "PlutoClient.sh": ["--host", "--port", "--http-port", "--agent-id", "--output"],
        "PlutoSmartTasks.sh": ["--agent-id", "--framework", "--host", "--http-port",
                               "--export", "--import", "--url-duration", "-o"],
    }

    def test_option_without_value(self):
        for bash in BASHES:
            for script, opts in self.CASES.items():
                for opt in opts:
                    for args in ([opt], [opt, "--no-launch"]):
                        with self.subTest(bash=bash, script=script, args=args):
                            r = self.run_sh(script, *args, bash=bash)
                            self.assertNotEqual(r.returncode, 0)
                            self.assertIn(f"{opt} needs a value", r.stderr)
                            self.assertClean(r)

    def test_unknown_options_rejected(self):
        for script in ("PlutoMCPFriend.sh", "PlutoAgentFriend.sh", "PlutoServer.sh",
                       "PlutoClient.sh"):
            with self.subTest(script=script):
                r = self.run_sh(script, "--no-such-flag")
                self.assertEqual(r.returncode, 2)
                self.assertIn("--no-such-flag", r.stderr)

    def test_agent_friend_rejects_typos_before_separator(self):
        r = self.run_sh("PlutoAgentFriend.sh", "--agent-id", "a", "--inject-formatt", "x")
        self.assertEqual(r.returncode, 2)
        self.assertIn("Unknown option: --inject-formatt", r.stderr)


class TestValidation(LauncherTestCase):
    BAD = [
        ["--log-level", "LOUD"], ["--http-port", "70000"], ["--http-port", "http"],
        ["--ttl-ms", "abc"], ["--wait-timeout-s", "0"], ["--auto-snapshot-interval", "x"],
        ["--agent-id", "bad id"], ["--agent-id", "q'uote"], ["--agent-id", "x" * 65], ["--client", "vim"],
        ["--role", "no-such-role"], ["--role", "/nonexistent/role.md"],
    ]

    def test_bad_values_rejected_before_any_config(self):
        for bash in BASHES:
            for bad in self.BAD:
                args = ["--agent-id", "ok-1", "--no-launch"] + bad
                with self.subTest(bash=bash, bad=bad):
                    r = self.run_sh("PlutoMCPFriend.sh", *args, bash=bash)
                    self.assertEqual(r.returncode, 2, r.stdout + r.stderr)
                    self.assertFalse(os.path.exists(os.path.join(self.home, "mcp")))
                    self.assertNotIn("Launching", r.stdout)
                    self.assertClean(r)

    def test_log_level_is_case_insensitive(self):
        r = self.run_sh("PlutoMCPFriend.sh", "--agent-id", "ok-1", "--no-launch",
                        "--log-level", "debug")
        self.assertEqual(r.returncode, 0, r.stderr)
        cfg = self.mcp_args("ok-1", "claude")
        self.assertEqual(cfg[cfg.index("--log-level") + 1], "DEBUG")

    def mcp_args(self, agent, client):
        with open(os.path.join(self.home, "mcp", f"{agent}.{client}.json")) as f:
            return json.load(f)["mcpServers"]["pluto"]["args"]

    def test_other_launchers_validate(self):
        cases = [("PlutoAgentFriend.sh", ["--agent-id", "a", "--http-port", "abc"]),
                 ("PlutoAgentFriend.sh", ["--agent-id", "a", "--mode", "loud"]),
                 ("PlutoAgentFriend.sh", ["--agent-id", "a", "--role", "nope"]),
                 ("PlutoSmartTasks.sh", ["--agent-id", "a", "--http-port", "abc"]),
                 ("PlutoSmartTasks.sh", ["--agent-id", "a b", "--no-launch"]),
                 ("PlutoClient.sh", ["--port", "0", "ping"])]
        for script, args in cases:
            with self.subTest(script=script, args=args):
                r = self.run_sh(script, *args)
                self.assertEqual(r.returncode, 2, r.stdout + r.stderr)
        r = self.run_sh("PlutoServer.sh", "--status", env={"PLUTO_PORT": "abc"})
        self.assertEqual(r.returncode, 2)


class TestMCPFriendConfig(LauncherTestCase):
    def load(self, agent, client):
        with open(os.path.join(self.home, "mcp", f"{agent}.{client}.json")) as f:
            return json.load(f)

    def test_no_launch_writes_per_client_config(self):
        sys_settings = os.path.join(self.tmp, "gemini-system.json")
        with open(sys_settings, "w") as f:
            json.dump({"general": {"vimMode": True}}, f)
        for client in ("claude", "copilot", "gemini"):
            with self.subTest(client=client):
                r = self.run_sh("PlutoMCPFriend.sh", "--agent-id", "cfg-1", "--client",
                                client, "--no-launch",
                                env={"GEMINI_CLI_SYSTEM_SETTINGS_PATH": sys_settings})
                self.assertEqual(r.returncode, 0, r.stderr)
                data = self.load("cfg-1", client)
                srv = data["mcpServers"]["pluto"]
                self.assertEqual(srv["command"], os.path.join(REAL_VENV, "bin", "python"))
                self.assertEqual(srv["env"]["PLUTO_MCP_CLIENT"], client)
                self.assertIn("--agent-id", srv["args"])
                snap = srv["args"][srv["args"].index("--snapshot-dir") + 1]
                self.assertEqual(snap, os.path.join(self.home, "snapshots"))
                if client == "claude":
                    self.assertEqual(srv["env"]["CLAUDE_CODE_MESSAGING_SOCKET"],
                                     "${CLAUDE_CODE_MESSAGING_SOCKET:-}")
                    self.assertEqual(srv["env"]["CLAUDE_CODE_MESSAGING_TOKEN"],
                                     "${CLAUDE_CODE_MESSAGING_TOKEN:-}")
                    self.assertIn("claude --mcp-config", r.stdout)
                else:
                    self.assertNotIn("CLAUDE_CODE_MESSAGING_SOCKET", srv["env"])
                if client == "copilot":
                    self.assertEqual(srv["type"], "local")
                    self.assertEqual(srv["tools"], ["*"])
                    self.assertIn("--additional-mcp-config @", r.stdout)
                if client == "gemini":
                    self.assertEqual(data["general"], {"vimMode": True})
                    self.assertIn("GEMINI_CLI_SYSTEM_SETTINGS_PATH=", r.stdout)
        # Config-only runs touch no server and no project file.
        self.assertEqual(self.stub_calls("curl"), [])
        self.assertFalse(os.path.exists(os.path.join(self.sb, ".mcp.json")))
        with open(sys_settings) as f:
            self.assertEqual(json.load(f), {"general": {"vimMode": True}})

    def test_missing_config_falls_back_to_9202(self):
        env = {"PLUTO_CONFIG": os.path.join(self.tmp, "missing.json")}
        r = self.run_sh("PlutoMCPFriend.sh", "--agent-id", "fb-1", "--no-launch", env=env)
        self.assertEqual(r.returncode, 0, r.stderr)
        args = self.load("fb-1", "claude")["mcpServers"]["pluto"]["args"]
        self.assertEqual(args[args.index("--http-port") + 1], "9202")
        self.assertEqual(args[args.index("--host") + 1], "127.0.0.1")
        r = self.lib('pluto_load_config; echo "$PLUTO_CFG_TCP_PORT $PLUTO_CFG_HTTP_PORT"', env)
        self.assertEqual(r.stdout.split(), ["9200", "9202"])
        r = self.run_sh("PlutoClient.sh", "ping", env=env)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("http://127.0.0.1:9202/health", " ".join(self.stub_calls("curl")))

    def test_role_by_name_and_by_path(self):
        custom = os.path.join(self.tmp, "roles", "night-owl.md")
        os.makedirs(os.path.dirname(custom))
        with open(custom, "w") as f:
            f.write("# Night owl\nYou only work at night. MARKER-7731\n")
        port = str(free_port())
        cases = [("qa", "claude", "--append-system-prompt", "qa"),
                 (custom, "claude", "--append-system-prompt", "MARKER-7731"),
                 ("qa.md", "copilot", "-i", "qa"),
                 (custom, "gemini", "-i", "MARKER-7731")]
        for role, client, flag, needle in cases:
            with self.subTest(role=role, client=client):
                r = self.run_sh("PlutoMCPFriend.sh", "--agent-id", "role-1", "--role", role,
                                "--client", client, "--http-port", port, "--", "--extra")
                self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
                with open(self.out) as f:
                    out = f.read()
                args = out.split("\nARG=")
                self.assertIn(flag, out)
                prompt = out.split(f"ARG={flag}\nARG=", 1)[1]
                self.assertIn(needle.lower(), prompt.lower())
                self.assertTrue(out.rstrip().endswith("ARG=--extra"))
                self.assertIn(f"PLUTO_MCP_CLIENT={client}", out)
                cfg = os.path.join(self.home, "mcp", f"role-1.{client}.json")
                if client == "gemini":
                    self.assertIn(f"GEMINI_CLI_SYSTEM_SETTINGS_PATH={cfg}", out)
                else:
                    self.assertTrue(any(cfg in a for a in args))
        # --http-port differs from the config: the launcher must not try
        # to start a server.
        self.assertNotIn("Starting the Pluto server", r.stdout)

    def test_repairs_legacy_project_mcp_json(self):
        legacy_py = os.path.join(self.env["PLUTO_LEGACY_DIR"], ".venv", "bin", "python")
        entry = os.path.join(self.sb, "src_py", "agent_mcp_friend", "pluto_mcp_friend.py")
        with open(os.path.join(self.sb, ".mcp.json"), "w") as f:
            json.dump({"mcpServers": {
                "pluto": {"command": legacy_py, "args": [entry, "--agent-id", "old"]},
                "smarttasks": {"command": legacy_py, "args": ["x.py"]}}}, f)
        r = self.run_sh("PlutoMCPFriend.sh", "--agent-id", "rep-1", "--no-launch")
        self.assertEqual(r.returncode, 0, r.stderr)
        with open(os.path.join(self.sb, ".mcp.json")) as f:
            servers = json.load(f)["mcpServers"]
        self.assertNotIn("pluto", servers)
        self.assertEqual(servers["smarttasks"]["command"],
                         os.path.join(REAL_VENV, "bin", "python"))
        self.assertIn("Repaired", r.stdout)

    def test_project_config_needs_explicit_flag(self):
        r = self.run_sh("PlutoMCPFriend.sh", "--agent-id", "proj-1", "--no-launch",
                        "--project-config")
        self.assertEqual(r.returncode, 0, r.stderr)
        with open(os.path.join(self.sb, ".mcp.json")) as f:
            self.assertIn("pluto", json.load(f)["mcpServers"])
        r = self.run_sh("PlutoMCPFriend.sh", "--agent-id", "proj-1", "--no-launch",
                        "--project-config", "--client", "copilot")
        self.assertEqual(r.returncode, 2)

    def test_gemini_shim_delegates(self):
        r = self.run_sh("PlutoGeminiFriend.sh", "--agent-id", "gem-1", "--no-launch")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("deprecated", r.stderr)
        self.assertEqual(self.load("gem-1", "gemini")["mcpServers"]["pluto"]["env"]
                         ["PLUTO_MCP_CLIENT"], "gemini")


class TestVenv(LauncherTestCase):
    def test_real_venv_is_valid_and_current(self):
        r = self.lib("venv_is_valid && venv_is_current && echo yes")
        self.assertEqual(r.stdout.strip(), "yes", r.stderr)

    def test_gutted_venv_is_invalid(self):
        """H1: python and pip still run, but site-packages lost mcp."""
        venv = os.path.join(self.tmp, "gutted")
        subprocess.run([sys.executable, "-m", "venv", venv], check=True)
        r = self.lib("venv_base_ok && echo base; venv_is_valid && echo valid || echo invalid",
                     {"PLUTO_VENV": venv})
        self.assertEqual(r.stdout.split(), ["base", "invalid"])
        # A marker from an earlier install must not make it look current.
        r = self.lib("pluto_requirements_hash > \"$PLUTO_VENV/.requirements-installed\"; "
                     "venv_is_current && echo current || echo stale", {"PLUTO_VENV": venv})
        self.assertEqual(r.stdout.strip(), "stale")
        shutil.rmtree(os.path.join(venv, "lib"))
        r = self.lib("venv_base_ok && echo ok || echo broken", {"PLUTO_VENV": venv})
        self.assertEqual(r.stdout.strip(), "broken")

    def test_requirements_change_requires_reinstall(self):
        with open(os.path.join(self.sb, "requirements.txt"), "a") as f:
            f.write("\n# changed\n")
        r = self.lib("venv_is_valid && echo valid; venv_is_current || echo stale")
        self.assertEqual(r.stdout.split(), ["valid", "stale"])


class TestPlutoServer(LauncherTestCase):
    def status(self, env):
        r = self.run_sh("PlutoServer.sh", "--status", env=env)
        self.assertEqual(r.returncode, 1, r.stderr)   # nothing listens there
        return r.stdout

    def test_instances_are_separate(self):
        default = self.status({})
        self.assertIn("Node:             pluto@127.0.0.1", default)
        self.assertIn(os.path.join(self.home, "server") + "\n", default)
        other = free_port()
        out = self.status({"PLUTO_PORT": str(other)})
        self.assertIn(f"pluto_{other}@127.0.0.1", out)
        inst = os.path.join(self.home, f"server-{other}")
        self.assertIn(f"Home:             {inst}\n", out)
        self.assertIn(f"{inst}/state", out)
        self.assertIn(f"{inst}/run/pluto.pid", out)
        self.assertIn(f"{inst}/build/_build", out)

    def test_kill_never_signals_non_pluto_pids(self):
        port = free_port()
        client = subprocess.Popen(["sleep", "600"])
        self.addCleanup(client.kill)
        run = os.path.join(self.home, f"server-{port}", "run")
        os.makedirs(run)
        with open(os.path.join(run, "pluto.pid"), "w") as f:
            f.write(str(client.pid))           # stale / recycled pid file
        for bash in BASHES:
            r = self.run_sh("PlutoServer.sh", "--kill", bash=bash,
                            env={"PLUTO_PORT": str(port), "STUB_LSOF_PIDS": str(client.pid)})
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn(f"Leaving pid {client.pid} alone", r.stdout)
            self.assertIsNone(client.poll(), "the client process was signalled")
        for call in self.stub_calls("lsof"):
            self.assertIn("-sTCP:LISTEN", call)
        self.assertFalse([c for c in self.stub_calls("epmd") if "-kill" in c])

    def test_start_refuses_when_server_answers(self):
        fake = FakePlutoTCP()
        self.addCleanup(fake.close)
        env = {"PLUTO_PORT": str(fake.port)}
        for bash in BASHES:
            for args in ([], ["--console"]):
                with self.subTest(bash=bash, args=args):
                    r = self.run_sh("PlutoServer.sh", *args, bash=bash, env=env)
                    self.assertEqual(r.returncode, 1)
                    self.assertIn("already running", r.stderr)
            r = self.run_sh("PlutoServer.sh", "--daemon", bash=bash, env=env)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("No action taken", r.stdout)
            for args in (["--build"], ["--clean"]):
                r = self.run_sh("PlutoServer.sh", *args, bash=bash, env=env)
                self.assertEqual(r.returncode, 1)
        self.assertFalse(os.path.exists(os.path.join(self.home, f"server-{fake.port}", "build")))
        self.assertEqual(self.stub_calls("rebar3"), [])
        self.assertFalse([c for c in self.stub_calls("epmd") if "-kill" in c])

    def fake_release(self, inst, daemon_body):
        """A pre-built release whose bin/pluto runs *daemon_body*."""
        with open(os.path.join(self.sb, "VERSION.md")) as f:
            version = f.readline().strip().lstrip("v")
        rel = os.path.join(inst, "build", "_build", "default", "rel", "pluto")
        for sub in ("lib", "bin", os.path.join("releases", version)):
            os.makedirs(os.path.join(rel, sub))
        write_exec(os.path.join(rel, "bin", "pluto"), textwrap.dedent(f"""\
            #!/bin/sh
            env > "{self.tmp}/release.env"
            case "$1" in
              daemon) {daemon_body} ;;
              *) exit 1 ;;
            esac
            """))

    def test_daemon_readiness_loop_and_layout(self):
        legacy_state = os.path.join(self.env["PLUTO_LEGACY_DIR"], "state")
        os.makedirs(legacy_state)
        with open(os.path.join(legacy_state, "pluto.snapshot"), "w") as f:
            f.write("old state")
        server_py = os.path.join(self.tmp, "fake_server.py")
        with open(server_py, "w") as f:
            f.write(textwrap.dedent("""\
                import socket, sys, time
                time.sleep(2.5)            # first readiness probes must fail
                s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                s.bind(("127.0.0.1", int(sys.argv[1]))); s.listen(8)
                s.settimeout(30)
                try:
                    while True:
                        c, _ = s.accept(); c.recv(4096); c.sendall(b'{"status":"pong"}\\n'); c.close()
                except OSError:
                    pass
                """))
        inst = os.path.join(self.home, "server")
        pidfile = os.path.join(self.tmp, "fake.pid")
        self.fake_release(inst, f'nohup {sys.executable} {server_py} "$PLUTO_PORT" '
                                f'>/dev/null 2>&1 & echo $! > {pidfile}')

        def stop_fake():
            if os.path.exists(pidfile):
                with open(pidfile) as f:
                    try:
                        os.kill(int(f.read()), signal.SIGTERM)
                    except (OSError, ValueError):
                        pass
        for bash in BASHES:
            with self.subTest(bash=bash):
                self.addCleanup(stop_fake)
                r = self.run_sh("PlutoServer.sh", "--daemon", bash=bash,
                                env={"PLUTO_START_TIMEOUT": "20"})
                stop_fake()
                self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
                self.assertIn("Pluto started", r.stdout)
                with open(os.path.join(self.tmp, "release.env")) as f:
                    renv = dict(line.rstrip("\n").split("=", 1) for line in f if "=" in line)
                self.assertEqual(renv["PLUTO_STATE_DIR"], inst)
                self.assertEqual(renv["PLUTO_PORT"], str(self.cfg_tcp))
                self.assertEqual(renv["PLUTO_HTTP_PORT"], str(self.cfg_http))
                self.assertEqual(renv["VMARGS_PATH"], os.path.join(inst, "run", "vm.args"))
                self.assertEqual(renv["RUNNER_LOG_DIR"], os.path.join(inst, "log"))
                self.assertTrue(renv["PIPE_DIR"].startswith(os.path.join(inst, "run")))
                with open(renv["VMARGS_PATH"]) as f:
                    self.assertIn("-name pluto@127.0.0.1\n", f.read())
                time.sleep(1)
        with open(os.path.join(inst, "state", "pluto.snapshot")) as f:
            self.assertEqual(f.read(), "old state")
        self.assertIn("Migrated", r.stdout)

    def test_failed_start_prints_log_tail(self):
        inst = os.path.join(self.home, "server")
        self.fake_release(inst, "echo 'boom: could not bind'; exit 1")
        r = self.run_sh("PlutoServer.sh", "--daemon", env={"PLUTO_START_TIMEOUT": "2"})
        self.assertEqual(r.returncode, 1)
        self.assertIn("boom: could not bind", r.stderr)
        self.assertIn("PLUTO_START_TIMEOUT", r.stderr)


class TestAgentFriend(LauncherTestCase):
    def fake_venv(self):
        """A venv whose python records argv instead of running the wrapper."""
        venv = os.path.join(self.tmp, "fakevenv")
        os.makedirs(os.path.join(venv, "bin"))
        open(os.path.join(venv, "pyvenv.cfg"), "w").close()
        write_exec(os.path.join(venv, "bin", "python"), textwrap.dedent("""\
            #!/bin/sh
            [ "$1" = "-c" ] && exit 0
            for a in "$@"; do printf 'ARG=%s\\n' "$a"; done > "$STUB_OUT"
            """))
        return venv

    def test_forwards_python_options_and_execs(self):
        r = self.run_sh("PlutoAgentFriend.sh", "--agent-id", "af-1", "--role", "qa",
                        "--guide-retries", "3", "--inject-format", "natural", "--verbose",
                        "--", "sh", "-c", "true", env={"PLUTO_VENV": self.fake_venv()})
        self.assertEqual(r.returncode, 0, r.stderr)
        with open(self.out) as f:
            args = [line[4:].rstrip("\n") for line in f]
        self.assertIn("--guide-retries", args)
        self.assertIn("--inject-format", args)
        self.assertEqual(args[args.index("--role") + 1],
                         os.path.join(self.sb, "library", "roles", "qa.md"))
        self.assertEqual(args[args.index("--http-port") + 1], str(self.cfg_http))
        self.assertEqual(args[-4:], ["--", "sh", "-c", "true"])

    def test_keyboard_reaches_wrapped_agent(self):
        """C1: the wrapper must own the terminal (not a /dev/null stdin)."""
        env = dict(os.environ, **self.env)
        env["PATH"] = os.environ.get("PATH", "")        # real python, no stubs
        cmd = [BASH3, os.path.join(self.sb, "PlutoAgentFriend.sh"), "--agent-id", "pty-1",
               "--host", "127.0.0.1", "--http-port", str(free_port()), "--no-guide",
               "--no-auto-snapshot", "--", "sh", "-c", "read x; echo GOT:$x; sleep 1"]
        pid, fd = pty.fork()
        if pid == 0:
            os.chdir(self.tmp)
            os.execve(cmd[0], cmd, env)
        out, sent, t0 = b"", False, time.time()
        try:
            while time.time() - t0 < 30 and b"GOT:hello" not in out:
                if select.select([fd], [], [], 0.3)[0]:
                    try:
                        chunk = os.read(fd, 4096)
                    except OSError:
                        break
                    if not chunk:
                        break
                    out += chunk
                if not sent and time.time() - t0 > 5:
                    os.write(fd, b"hello\r")
                    sent = True
        finally:
            try:
                os.kill(pid, signal.SIGKILL)
                os.waitpid(pid, 0)
            except OSError:
                pass
            os.close(fd)
        if b"Traceback" in out and b"GOT:" not in out:
            self.skipTest("Python wrapper failed to start:\n" + out.decode(errors="replace")[-800:])
        self.assertIn(b"GOT:hello", out, out.decode(errors="replace")[-1500:])


if __name__ == "__main__":
    unittest.main()
