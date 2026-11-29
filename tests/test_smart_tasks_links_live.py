"""Join links (PlutoSmartTasks.sh --url) against a live server: agents
install pst from the link, work under keys of their own, and keep working
after the link closes."""

import json
import os
import subprocess
import sys
import time
import urllib.error
import urllib.request

import pytest

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
sys.path.insert(0, os.path.join(ROOT, "tests"))
sys.path.insert(0, os.path.join(ROOT, "src_py"))
from tests.smart_tasks_server import Server  # noqa: E402

from agent_smart_tasks import links  # noqa: E402
from pluto_sdk import PlutoError  # noqa: E402


@pytest.fixture(scope="module")
def srv(tmp_path_factory):
    os.environ["PLUTO_SRC_PY"] = os.path.join(ROOT, "src_py")
    s = Server(tmp_path_factory.mktemp("links")).start()
    yield s
    s.cleanup()


def link(srv, ms=120_000):
    r = srv.jobs(as_user=True).call("link_create", duration_ms=ms)
    return r, f"http://127.0.0.1:{srv.port}/pst/join/{r['token']}"


def get(url, method="GET"):
    try:
        with urllib.request.urlopen(urllib.request.Request(url, method=method)) as r:
            return r.status, r.read()
    except urllib.error.HTTPError as e:
        return e.code, e.read()


def join(url, name, base):
    """What an agent does with the link: curl -sSL URL | sh -s -- NAME."""
    env = dict(os.environ, HOME=str(base), PST_INSTALL_DIR=str(base / "pst"))
    env.pop("PST_KEY", None)
    script = get(url)[1]
    return subprocess.run(["sh", "-s", "--", name], input=script, env=env,
                          capture_output=True, timeout=60)


def pst(base, name, *args, timeout=60):
    return subprocess.run([str(base / "pst" / "agents" / name / "pst"), *args],
                          capture_output=True, text=True, timeout=timeout,
                          env=dict(os.environ, HOME=str(base)), cwd=str(base))


def test_durations():
    assert links.parse_duration("300") == 300
    assert links.parse_duration("90s") == 90
    assert links.parse_duration("5m") == 300
    assert links.parse_duration("1h") == 3600
    for bad in ("", "0", "5d", "-3", "m"):
        with pytest.raises(ValueError):
            links.parse_duration(bad)


def test_several_agents_join_one_link_and_work(srv, tmp_path):
    _, url = link(srv)
    for name in ("w1", "w2"):
        r = join(url, name, tmp_path)
        assert r.returncode == 0, r.stderr.decode()
        assert f"pst is ready for agent '{name}'" in r.stdout.decode()
    keys = [open(tmp_path / "pst" / "agents" / n / "pst").read() for n in ("w1", "w2")]
    assert keys[0] != keys[1]                      # a key of each agent's own
    for name in ("w1", "w2"):
        r = pst(tmp_path, name, "run", "-n", "t", f"echo hello from {name}")
        assert r.returncode == 0, r.stderr
        r = pst(tmp_path, name, "wait", "t", "-t", "30")
        assert r.returncode == 0, r.stderr
        r = pst(tmp_path, name, "grep", "hello", "t")
        assert f"hello from {name}" in r.stdout, r.stdout + r.stderr


def test_the_link_closes_but_joined_agents_keep_working(srv, tmp_path):
    r, url = link(srv)
    assert join(url, "keeper", tmp_path).returncode == 0
    assert srv.jobs(as_user=True).call("link_revoke", id=r["id"])["revoked"] == 1
    status, body = get(url)
    assert status == 410 and b"closed" in body
    late = join(url, "late", tmp_path)
    assert late.returncode != 0 and b"closed" in late.stderr
    assert pst(tmp_path, "keeper", "run", "-n", "after", "true").returncode == 0


def test_a_link_expires_on_its_own(srv):
    _, url = link(srv, ms=1000)
    assert get(url)[0] == 200
    time.sleep(1.5)
    assert get(url)[0] == 410
    assert get(url + "/key?agent=x", "POST")[0] == 410


def test_an_agent_key_is_for_that_agent_only(srv, tmp_path):
    _, url = link(srv)
    assert join(url, "solo", tmp_path).returncode == 0
    wrapper = open(tmp_path / "pst" / "agents" / "solo" / "pst").read()
    key = wrapper.split("PST_KEY='")[1].split("'")[0]

    def call(op, **body):
        req = urllib.request.Request(
            f"http://127.0.0.1:{srv.port}/jobs/{op}", method="POST",
            data=json.dumps(body).encode(),
            headers={"Authorization": f"Bearer {key}", "Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(req) as r:
                return r.status, json.load(r)
        except urllib.error.HTTPError as e:
            return e.code, json.load(e)

    assert call("list", agent_id="solo")[0] == 200
    assert call("list", agent_id="someone-else") == (
        403, {"status": "error", "reason": "agent_key_is_for_another_agent"})
    for op, extra in (("link_create", {}), ("link_revoke", {}), ("prune", {}),
                      ("list", {"as_user": True})):
        assert call(op, agent_id="solo", **extra)[0] == 403, op


def test_bad_names_and_tokens_are_refused(srv):
    _, url = link(srv)
    assert get(url + "/key?agent=bad%20name", "POST")[0] == 400
    assert get(url + "/key?agent=-x", "POST")[0] == 400
    assert get(f"http://127.0.0.1:{srv.port}/pst/join/{'0' * 48}")[0] == 404
    with pytest.raises(PlutoError):
        srv.jobs(as_user=True).call("link_create", duration_ms=10)


def test_the_client_package_runs_without_the_repository(srv, tmp_path):
    _, url = link(srv)
    status, body = get(url + "/client.zip")
    assert status == 200 and body[:2] == b"PK"
    assert join(url, "lone", tmp_path).returncode == 0
    lib = next((tmp_path / "pst" / "lib").iterdir())
    # Only the standard library: python -I ignores the repo and site paths.
    r = subprocess.run([sys.executable, "-I", "-S", str(lib / "agent_smart_tasks" / "cli.py"),
                        "help"], capture_output=True, text=True, timeout=30)
    assert r.returncode == 0 and "pst" in r.stdout, r.stderr
