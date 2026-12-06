"""Agent framework detection, role discovery, and Pluto server status/config helpers."""

import json
import os
import shutil
import sys
import urllib.error
import urllib.request

_THIS_DIR = os.path.dirname(os.path.abspath(__file__))

# Default library/roles directory: two levels up from src_py/agent_friend/
_DEFAULT_ROLES_DIR = os.path.normpath(
    os.path.join(_THIS_DIR, "..", "..", "library", "roles")
)

_SRC_PY = os.path.normpath(os.path.join(_THIS_DIR, ".."))
if _SRC_PY not in sys.path:
    sys.path.insert(0, _SRC_PY)

from pluto_client_def import (  # noqa: E402
    load_pluto_config as _load_pluto_config,
    resolve_endpoint,
)


# Aider (prompt_toolkit) redraws its prompt as "\r\x1b[K> " and uses mode
# prompts such as "architect> ", "ask> ", "code> ", "multi> ".
_AIDER_READY = r"(?:^|[\r\n])(?:[a-z][\w-]* ?)?[>›] ?$"

# ``ready_pattern: None`` means "idle after SILENCE_TIMEOUT_S of no output",
# the conservative choice for TUIs whose idle prompt is not verified.
KNOWN_FRAMEWORKS = {
    "claude": {
        "cmd_names": ["claude"],
        "display": "Claude Code",
        "default_args": [],
        "ready_pattern": None,  # Claude uses silence timeout
        # ``claude --model <name>`` (e.g. ``sonnet``, ``opus``, or a full id).
        "model_flag": "--model",
    },
    "copilot": {
        "cmd_names": ["copilot"],
        "display": "GitHub Copilot CLI",
        "default_args": [],
        "ready_pattern": r"Describe a task to get started",
        # ``copilot --model <name>`` (run ``copilot --help`` for the list).
        "model_flag": "--model",
    },
    "aider": {
        "cmd_names": ["aider"],
        "display": "Aider",
        "default_args": [],
        "ready_pattern": _AIDER_READY,
        # ``aider --model <name>`` (e.g. ``sonnet``, ``gpt-4o``).
        "model_flag": "--model",
    },
    "cursor": {
        # The terminal agent is ``cursor-agent``; ``cursor`` opens the editor.
        "cmd_names": ["cursor-agent"],
        "display": "Cursor Agent CLI",
        "default_args": [],
        "ready_pattern": None,
        "model_flag": "--model",
    },
    "codex": {
        "cmd_names": ["codex"],
        "display": "OpenAI Codex CLI",
        "default_args": [],
        "ready_pattern": None,  # idle prompt unverified: silence timeout
        "model_flag": "--model",
    },
    "gemini": {
        "cmd_names": ["gemini"],
        "display": "Gemini CLI",
        "default_args": [],
        "ready_pattern": None,  # idle prompt unverified: silence timeout
        "model_flag": "-m",
    },
}


def detect_available_frameworks() -> list[dict]:
    """Scan ``$PATH`` for known agent framework executables."""
    available = []
    for key, info in KNOWN_FRAMEWORKS.items():
        for cmd_name in info["cmd_names"]:
            path = shutil.which(cmd_name)
            if path:
                available.append({
                    "key": key,
                    "display": info["display"],
                    "cmd": cmd_name,
                    "path": path,
                })
                break
    return available


def get_framework_cmd(framework: str, model: str | None = None) -> list[str]:
    """Return the command list for a known framework, or ``[framework]``.

    If *model* is supplied and the framework declares a ``model_flag``,
    ``[<flag>, <model>]`` is appended so the underlying CLI starts with the
    requested model.  Unknown frameworks fall back to ``[framework]`` (with
    ``--model <model>`` appended when *model* is given, since most modern
    agent CLIs accept that convention).
    """
    info = KNOWN_FRAMEWORKS.get(framework)
    if not info:
        cmd = [framework]
        if model:
            cmd += ["--model", model]
        return cmd
    cmd = info["cmd_names"][:1] + list(info["default_args"])
    if model:
        flag = info.get("model_flag")
        if flag:
            cmd += [flag, model]
    return cmd


def get_framework_model_flag(framework: str) -> str | None:
    """Return the CLI flag a framework uses to select its model, or ``None``."""
    info = KNOWN_FRAMEWORKS.get(framework)
    return info.get("model_flag") if info else None


def get_framework_ready_pattern(framework: str) -> str | None:
    """Return the prompt-ready regex for a framework, or ``None``."""
    info = KNOWN_FRAMEWORKS.get(framework)
    return info["ready_pattern"] if info else None


def server_supports_peek(host: str, http_port: int) -> bool | None:
    """Probe whether the server has ``GET /agents/peek`` (v0.2.43+).

    Read-only: a tokenless request is answered 400 ("missing token") by a
    server that has the route and 404 by one that does not. Returns
    ``None`` when the answer is inconclusive (unreachable, other status).
    """
    try:
        url = f"http://{host}:{http_port}/agents/peek"
        with urllib.request.urlopen(url, timeout=3):
            return True
    except urllib.error.HTTPError as exc:
        if exc.code == 400:
            return True
        if exc.code == 404:
            return False
        return None
    except Exception:
        return None


def check_pluto_status(host: str, http_port: int) -> dict | None:
    """Hit Pluto's ``/health`` endpoint; return dict or ``None`` if unreachable."""
    try:
        url = f"http://{host}:{http_port}/health"
        req = urllib.request.Request(url, method="GET")
        with urllib.request.urlopen(req, timeout=3) as resp:
            return json.loads(resp.read().decode("utf-8"))
    except Exception:
        return None


def load_pluto_config() -> dict:
    """Load the server config (``$PLUTO_CONFIG`` or ``config/pluto_config.json``).

    Delegates to :func:`pluto_client_def.load_pluto_config`, the one loader
    every Python entry point shares.
    """
    return _load_pluto_config()


def resolve_pluto_endpoint(host: str | None = None,
                           http_port: int | None = None) -> tuple[str, int]:
    """Return ``(host, http_port)``: explicit values, else config, else defaults."""
    h, _tcp, port = resolve_endpoint(host=host, http_port=http_port)
    return h, port


# ── Role discovery ─────────────────────────────────────────────────────────────

def list_roles(roles_dir: str | None = None) -> list[dict]:
    """
    Scan *roles_dir* for ``*.md`` files and return a list of dicts:
    ``{"name": str, "path": str}`` sorted alphabetically by name.

    If *roles_dir* is omitted the default ``library/roles/`` directory
    relative to the project root is used.  Returns an empty list when the
    directory does not exist or contains no ``*.md`` files.
    """
    directory = roles_dir or _DEFAULT_ROLES_DIR
    if not os.path.isdir(directory):
        return []
    roles = []
    for entry in sorted(os.listdir(directory)):
        if not entry.endswith(".md"):
            continue
        if entry.startswith("_") or entry == "README.md":
            continue
        name = entry[:-3]  # strip .md
        roles.append({"name": name, "path": os.path.join(directory, entry)})
    return roles


def load_role(path: str) -> str:
    """
    Read and return the content of a role file.

    Raises ``FileNotFoundError`` if *path* does not exist.
    """
    with open(path, encoding="utf-8") as f:
        return f.read()
