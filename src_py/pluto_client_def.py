"""
pluto_client_def.py — Definitions, constants, and type aliases for pluto_client.

Imported by the pluto_sdk package modules. Apart from the small
:func:`load_pluto_config` / :func:`resolve_endpoint` lookup (the single
place every Python entry point reads the server address from), keep
logic out of this module.
"""

import json
import os
from typing import Callable, Dict, List, Optional

# ── ASCII Logo ───────────────────────────────────────────────────────────────

PLUTO_LOGO = (
    "\n"
    "  ██████╗ ██╗     ██╗   ██╗████████╗ ██████╗ \n"
    "  ██╔══██╗██║     ██║   ██║╚══██╔══╝██╔═══██╗\n"
    "  ██████╔╝██║     ██║   ██║   ██║   ██║   ██║\n"
    "  ██╔═══╝ ██║     ██║   ██║   ██║   ██║   ██║\n"
    "  ██║     ███████╗╚██████╔╝   ██║   ╚██████╔╝\n"
    "  ╚═╝     ╚══════╝ ╚═════╝    ╚═╝    ╚═════╝ \n"
    "\n"
    "  · · ·  Agent Coordination Server  · · ·\n"
)

# ── Network defaults ─────────────────────────────────────────────────────────

# Must match config/pluto_config.json (host_tcp_port / host_http_port).
DEFAULT_HOST: str = "localhost"
DEFAULT_PORT: int = 9200
DEFAULT_HTTP_PORT: int = 9202
DEFAULT_TIMEOUT: float = 10.0  # seconds
DEFAULT_AGENT_ID: str = "pluto-cli"
#: Seconds between TCP keep-alive pings. The server evicts a TCP session
#: after 30 s of silence (heartbeat_timeout_ms) and releases its locks.
DEFAULT_HEARTBEAT_INTERVAL: float = 10.0

# ── Server config lookup ─────────────────────────────────────────────────────

#: Same variable the Erlang server reads (pluto_config.erl).
CONFIG_ENV: str = "PLUTO_CONFIG"
_REPO_ROOT = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))


def load_pluto_config() -> dict:
    """Return the parsed server config, or ``{}`` when none is readable.

    Search order: ``$PLUTO_CONFIG``, ``<repo>/config/pluto_config.json``,
    ``./config/pluto_config.json``.
    """
    candidates = [
        os.environ.get(CONFIG_ENV) or "",
        os.path.join(_REPO_ROOT, "config", "pluto_config.json"),
        os.path.join(os.getcwd(), "config", "pluto_config.json"),
    ]
    for path in candidates:
        if path and os.path.isfile(path):
            try:
                with open(path, encoding="utf-8") as f:
                    cfg = json.load(f)
                if isinstance(cfg, dict):
                    return cfg
            except (OSError, ValueError):
                pass
    return {}


def resolve_endpoint(host: Optional[str] = None, tcp_port: Optional[int] = None,
                     http_port: Optional[int] = None) -> tuple:
    """Fill unset parts of the server address from config, then defaults.

    Returns ``(host, tcp_port, http_port)``. Explicit arguments win.
    """
    srv = load_pluto_config().get("pluto_server", {}) or {}
    return (
        host or srv.get("host_ip") or DEFAULT_HOST,
        int(tcp_port or srv.get("host_tcp_port") or DEFAULT_PORT),
        int(http_port or srv.get("host_http_port") or DEFAULT_HTTP_PORT),
    )

# ── Agent guide ──────────────────────────────────────────────────────────────

DEFAULT_GUIDE_OUTPUT_PATH: str = "/tmp/pluto/agent_guide.md"
# Relative path from src_py/ to the template file
GUIDE_TEMPLATE_RELATIVE: str = "agent_guide_template.md"

# ── Protocol operations ──────────────────────────────────────────────────────

OP_REGISTER    = "register"
OP_ACQUIRE     = "acquire"
OP_RELEASE     = "release"
OP_RENEW       = "renew"
OP_SEND        = "send"
OP_BROADCAST   = "broadcast"
OP_LIST_AGENTS = "list_agents"
OP_PING        = "ping"
OP_STATS       = "stats"

# v0.2.0 operations
OP_ACK           = "ack"
OP_ACK_EVENTS    = "ack_events"
OP_TASK_ASSIGN   = "task_assign"
OP_TASK_UPDATE   = "task_update"
OP_TASK_LIST     = "task_list"
OP_FIND_AGENTS   = "find_agents"
OP_SUBSCRIBE     = "subscribe"
OP_UNSUBSCRIBE   = "unsubscribe"
OP_PUBLISH       = "publish"
OP_TRY_ACQUIRE   = "try_acquire"
OP_AGENT_STATUS  = "agent_status"
OP_TASK_BATCH    = "task_batch"
OP_TASK_PROGRESS = "task_progress"
OP_RESOURCE_INFO = "resource_info"

# v0.2.9 operations
OP_UNREGISTER             = "unregister"
OP_SNAPSHOT_SELF          = "snapshot_self"
OP_RESTORE_FROM_SNAPSHOT  = "restore_from_snapshot"

# ── Lock modes ───────────────────────────────────────────────────────────────

MODE_WRITE = "write"
MODE_READ  = "read"
LOCK_MODES = [MODE_WRITE, MODE_READ]

# ── Response statuses ────────────────────────────────────────────────────────

STATUS_OK    = "ok"
STATUS_WAIT  = "wait"
STATUS_ERROR = "error"
STATUS_PONG  = "pong"
STATUS_UNAVAILABLE = "unavailable"

# ── Event types ──────────────────────────────────────────────────────────────

EVENT_MESSAGE           = "message"
EVENT_BROADCAST         = "broadcast"
EVENT_LOCK_GRANTED      = "lock_granted"
EVENT_LOCK_EXPIRED      = "lock_expired"
EVENT_LOCK_RELEASED     = "lock_released"
EVENT_WAIT_TIMEOUT      = "wait_timeout"
EVENT_DEADLOCK_DETECTED = "deadlock_detected"
EVENT_AGENT_JOINED      = "agent_joined"
EVENT_AGENT_LEFT        = "agent_left"

# v0.2.0 events
EVENT_DELIVERY_ACK   = "delivery_ack"
EVENT_TASK_ASSIGNED  = "task_assigned"
EVENT_TASK_UPDATED   = "task_updated"
EVENT_TOPIC_MESSAGE  = "topic_message"
EVENT_TASKS_ORPHANED = "tasks_orphaned"

ALL_EVENT_TYPES = [
    EVENT_MESSAGE,
    EVENT_BROADCAST,
    EVENT_LOCK_GRANTED,
    EVENT_LOCK_EXPIRED,
    EVENT_LOCK_RELEASED,
    EVENT_WAIT_TIMEOUT,
    EVENT_DEADLOCK_DETECTED,
    EVENT_AGENT_JOINED,
    EVENT_AGENT_LEFT,
    EVENT_DELIVERY_ACK,
    EVENT_TASK_ASSIGNED,
    EVENT_TASK_UPDATED,
    EVENT_TOPIC_MESSAGE,
    EVENT_TASKS_ORPHANED,
]

# ── Error reasons ─────────────────────────────────────────────────────────────

ERR_BAD_REQUEST        = "bad_request"
ERR_UNKNOWN_OP         = "unknown_op"
ERR_UNKNOWN_TARGET     = "unknown_target"
ERR_CONFLICT           = "conflict"
ERR_NOT_FOUND          = "not_found"
ERR_EXPIRED            = "expired"
ERR_WAIT_TIMEOUT       = "wait_timeout"
ERR_DEADLOCK           = "deadlock"
ERR_ALREADY_REGISTERED = "already_registered"
ERR_UNAUTHORIZED       = "unauthorized"
ERR_INTERNAL_ERROR     = "internal_error"

# ── CLI ───────────────────────────────────────────────────────────────────────

CLI_OPS = ["ping", "list", "guide", "stats"]

CLI_DESCRIPTION = """\
Pluto client — interact with a running Pluto coordination server.

Subcommands:
  ping    Verify connectivity (TCP ping; does not register an agent).
  list    List all agent IDs currently connected to the server.
  stats   Query server statistics (does not register an agent).
  guide   Generate the Pluto agent guide to a file (and print it to stdout).
"""

CLI_EPILOG = (
    "Examples:\n"
    "  python pluto_client.py ping\n"
    "  python pluto_client.py list --host 10.0.0.5 --port 9200\n"
    "  python pluto_client.py stats\n"
    "  python pluto_client.py guide\n"
    "  python pluto_client.py guide --output /home/agent/guide.md\n"
    "  python pluto_client.py guide --output ./guide.md --host myhost --port 9200\n"
)

# ── Type aliases ──────────────────────────────────────────────────────────────

LockRef        = str
WaitRef        = str
AgentId        = str
Resource       = str
EventHandler   = Callable[[Dict], None]
EventHandlerMap = Dict[str, List[EventHandler]]
