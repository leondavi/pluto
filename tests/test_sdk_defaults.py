"""SDK defaults fixed in v0.6.1: ports, guide rendering, snapshot paths."""

import importlib
import os
import sys
import tempfile
import unittest
from unittest import mock

_PROJECT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
sys.path.insert(0, os.path.join(_PROJECT, "src_py"))

from pluto_sdk.guide import generate_agent_guide  # noqa: E402
from pluto_sdk.snapshot_files import write_snapshot_files  # noqa: E402


class TestGuideRendering(unittest.TestCase):
    def test_guide_uses_real_http_port_and_no_placeholders(self):
        with tempfile.TemporaryDirectory() as d:
            out = generate_agent_guide(os.path.join(d, "g.md"), "10.0.0.5",
                                       9300, 9302)
        self.assertNotIn("{{", out)
        self.assertIn("10.0.0.5:9302", out)
        self.assertNotIn(":9001", out)


class TestUtilityDefaults(unittest.TestCase):
    def test_tcp_utilities_default_to_9200(self):
        for name in ("ping", "server_info", "server_stats"):
            mod = importlib.import_module(f"utils.{name}")
            self.assertEqual(mod.DEFAULT_PORT, 9200, name)


class TestSnapshotPaths(unittest.TestCase):
    def _reload(self, home):
        import utils.snapshot_helper as sh
        with mock.patch.dict(os.environ, {"PLUTO_HOME": home}):
            return importlib.reload(sh)

    def tearDown(self):
        import utils.snapshot_helper as sh
        importlib.reload(sh)

    def test_pluto_home_overrides_dir(self):
        with tempfile.TemporaryDirectory() as home:
            sh = self._reload(home)
            self.assertEqual(sh.DEFAULT_SNAPSHOT_DIR,
                             os.path.join(home, "snapshots"))

    def test_default_dir_is_durable(self):
        # Without PLUTO_HOME the snapshots live under ~/.pluto, not /tmp.
        import utils.snapshot_helper as sh
        env = {k: v for k, v in os.environ.items() if k != "PLUTO_HOME"}
        env["HOME"] = "/home/someone"
        with mock.patch.dict(os.environ, env, clear=True):
            sh = importlib.reload(sh)
        self.assertEqual(sh.DEFAULT_SNAPSHOT_DIR, "/home/someone/.pluto/snapshots")
        self.assertFalse(sh.DEFAULT_SNAPSHOT_DIR.startswith("/tmp/"))

    def test_resume_falls_back_to_legacy_dir(self):
        with tempfile.TemporaryDirectory() as home, \
                tempfile.TemporaryDirectory() as legacy:
            sh = self._reload(home)
            sh.LEGACY_SNAPSHOT_DIR = legacy
            old = os.path.join(legacy, "coder-1.plut")
            open(old, "w").write("{}")
            self.assertEqual(sh.resolve_resume_path("coder-1"), old)
            # A snapshot in the new home wins.
            os.makedirs(sh.DEFAULT_SNAPSHOT_DIR)
            new = os.path.join(sh.DEFAULT_SNAPSHOT_DIR, "coder-1.plut")
            open(new, "w").write("{}")
            self.assertEqual(sh.resolve_resume_path("coder-1"), new)

    def test_write_snapshot_files_expands_tilde(self):
        with tempfile.TemporaryDirectory() as home:
            with mock.patch.dict(os.environ, {"HOME": home}):
                plut, md = write_snapshot_files(
                    "a1", {"plut": {"agent_id": "a1"}, "prompt": "p"},
                    "~/snaps")
            self.assertTrue(plut.startswith(home))
            self.assertTrue(os.path.isfile(plut) and os.path.isfile(md))


if __name__ == "__main__":
    unittest.main()
