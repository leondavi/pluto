"""Command-line entry point for PlutoAgentFriend.

``PlutoAgentFriend.sh`` runs ``src_py/agent_friend/pluto_agent_friend.py``,
whose ``main()`` delegates here.
"""

import argparse
import logging
import os
import sys

_THIS_DIR = os.path.dirname(os.path.abspath(__file__))
_SRC_PY = os.path.abspath(os.path.join(_THIS_DIR, ".."))
if _SRC_PY not in sys.path:
    sys.path.insert(0, _SRC_PY)

from agent_friend.constants import (  # noqa: E402
    ASK_TIMEOUT_S,
    BOLD,
    CYAN,
    DIM,
    GREEN,
    GUIDE_MAX_WAIT_S,
    GUIDE_READY_GRACE_S,
    GUIDE_RETRIES,
    GUIDE_RETRY_DELAY_S,
    GUIDE_STARTUP_DELAY_S,
    INJECT_SUBMIT_DELAY_S,
    NC,
    SILENCE_TIMEOUT_S,
    YELLOW,
)
from agent_friend.frameworks import (  # noqa: E402
    KNOWN_FRAMEWORKS,
    check_pluto_status,
    detect_available_frameworks,
    get_framework_cmd,
    get_framework_ready_pattern,
    resolve_pluto_endpoint,
    server_supports_peek,
)
from agent_friend.message_formatter import (  # noqa: E402
    INJECT_FORMAT_DETERMINISTIC,
    INJECT_FORMAT_NATURAL,
    INJECT_FORMATS,
)
from agent_friend.pluto_agent_friend import PlutoAgentFriend, __version__  # noqa: E402
from utils.snapshot_helper import (  # noqa: E402
    DEFAULT_AUTO_SNAPSHOT_INTERVAL_S,
    DEFAULT_SNAPSHOT_DIR,
    clean_snapshots,
    resolve_resume_path,
)

_PROJECT_ROOT = os.path.normpath(os.path.join(_THIS_DIR, "..", ".."))


def _normalize_version(v: str) -> str:
    v = (v or "").strip()
    return v[1:] if v[:1] in ("v", "V") else v


def check_server_compat(host: str, http_port: int, server_version: str,
                        client_version: str = __version__) -> bool:
    """Warn on a version mismatch; return False only if the server cannot work.

    The wrapper needs ``GET /agents/peek`` (+ ``/agents/ack``). A different
    version alone is not a reason to refuse: servers are shared by many
    agents and restarting one to match a client would cut them all off.
    """
    client_v = _normalize_version(client_version)
    server_v = _normalize_version(server_version)
    if client_v and server_v and client_v != server_v:
        print(
            f"{YELLOW}[pluto-friend]{NC} Version mismatch: client v{client_v}, "
            f"server v{server_v}. Continuing; update the older side when "
            f"convenient.",
            file=sys.stderr,
        )
    if server_supports_peek(host, http_port) is False:
        print(
            f"{YELLOW}[pluto-friend]{NC} {BOLD}The Pluto server at "
            f"{host}:{http_port} has no /agents/peek endpoint{NC} (it predates "
            f"v0.2.43), so messages cannot be delivered. Ask whoever runs "
            f"that server to upgrade it, or point --host/--http-port at a "
            f"newer server.",
            file=sys.stderr,
        )
        return False
    return True


def resolve_guide_file(guide: str | None, no_guide: bool) -> str | None:
    """Explicit --guide path, else agent_friend_guide.md in project root / CWD."""
    if no_guide:
        return None
    if guide:
        guide_file = os.path.abspath(guide)
    else:
        guide_file = None
        for candidate in (
            os.path.join(_PROJECT_ROOT, "agent_friend_guide.md"),
            os.path.join(os.getcwd(), "agent_friend_guide.md"),
        ):
            if os.path.isfile(candidate):
                guide_file = candidate
                break
    if guide_file and not os.path.isfile(guide_file):
        print(f"{YELLOW}[pluto-friend]{NC} Guide file not found: {guide_file}",
              file=sys.stderr)
        return None
    if guide_file:
        print(f"{CYAN}[pluto-friend]{NC} Guide: {guide_file}", file=sys.stderr)
    return guide_file


def resolve_role_file(role: str | None, roles_dir: str | None) -> str | None:
    """Path, or a bare name looked up in library/roles/ (works from any CWD)."""
    if not role:
        return None
    if os.sep not in role and "/" not in role and not role.endswith(".md"):
        directory = roles_dir or os.path.join(_PROJECT_ROOT, "library", "roles")
        candidate = os.path.join(directory, role + ".md")
        role_file = candidate if os.path.isfile(candidate) else os.path.abspath(role)
    else:
        role_file = os.path.abspath(role)
    if not os.path.isfile(role_file):
        print(f"{YELLOW}[pluto-friend]{NC} Role file not found: {role_file}",
              file=sys.stderr)
        return None
    role_name = os.path.splitext(os.path.basename(role_file))[0]
    print(f"{CYAN}[pluto-friend]{NC} Role: {role_name} ({role_file})",
          file=sys.stderr)
    return role_file


def _print_logo() -> None:
    dkgray = "\033[1;30m"
    print(
        f"\n"
        f"                    {GREEN}.am######mp.{NC}\n"
        f"                {GREEN}.a################a.{NC}\n"
        f"             {GREEN}.a######################a.{NC}\n"
        f"            {GREEN}a##########################a{NC}\n"
        f"           {GREEN}####                      ####{NC}\n"
        f"          {GREEN}###  {dkgray}########{GREEN}    {dkgray}########{GREEN}  ###{NC}\n"
        f"          {GREEN}##  {dkgray}##########{GREEN}  {dkgray}##########{GREEN}  ##{NC}\n"
        f"          {GREEN}###  {dkgray}########{GREEN}    {dkgray}########{GREEN}  ###{NC}\n"
        f"           {GREEN}####                      ####{NC}\n"
        f"            {GREEN}######    {dkgray}._____{GREEN}.   ######{NC}\n"
        f"             {GREEN}.a######################a.{NC}\n"
        f"                {GREEN}a################a{NC}\n"
        f"                   {GREEN}7##########7{NC}\n"
        f"                      {GREEN}'####'{NC}\n"
        f"                        {GREEN}''{NC}\n"
        f"\n"
        f"    {CYAN}╔═══════════════════════════════════════════════╗{NC}\n"
        f"    {CYAN}║{NC}                                               {CYAN}║{NC}\n"
        f"    {CYAN}║{NC}   {GREEN}★{NC}  {BOLD}PlutoAgentFriend{NC}  {DIM}{__version__}{NC}              {CYAN}║{NC}\n"
        f"    {CYAN}║{NC}      AI Agent + Pluto Coordination Wrapper    {CYAN}║{NC}\n"
        f"    {CYAN}║{NC}                                               {CYAN}║{NC}\n"
        f"    {CYAN}╚═══════════════════════════════════════════════╝{NC}\n",
        file=sys.stderr,
    )


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="pluto_agent_friend",
        description=(
            "PlutoAgentFriend — PTY wrapper that injects Pluto coordination "
            "messages into an AI agent's CLI when the agent is idle."
        ),
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=(
            "Examples:\n"
            "  %(prog)s --agent-id coder-1 -- claude\n"
            "  %(prog)s --agent-id coder-1 --framework copilot --mode confirm\n"
            "  %(prog)s --agent-id coder-1 --framework aider\n"
            "  %(prog)s --clean-snapshots\n"
        ),
    )
    parser.add_argument(
        "--agent-id", default=None,
        help="Agent ID for Pluto registration (e.g. coder-1). Required "
             "except with --clean-snapshots.",
    )
    parser.add_argument(
        "--framework", choices=list(KNOWN_FRAMEWORKS.keys()),
        help="Agent framework: " + ", ".join(KNOWN_FRAMEWORKS) + ". "
             "Auto-detected if omitted.",
    )
    parser.add_argument(
        "--model", default=None, metavar="NAME",
        help="Model to pass to the underlying agent CLI "
             "(e.g. 'sonnet' or 'opus' for claude; see the CLI's own --help "
             "for valid names). Forwarded as the framework's model flag "
             "(--model, or -m for gemini). Ignored when an explicit command "
             "is given after `--`.",
    )
    parser.add_argument(
        "--host", default=None,
        help="Pluto server host (default: from config or localhost)",
    )
    parser.add_argument(
        "--http-port", type=int, default=None,
        help="Pluto HTTP port (default: from config, else 9202)",
    )
    parser.add_argument(
        "--ready-pattern",
        help="Regex matching the agent's 'ready for input' prompt",
    )
    parser.add_argument(
        "--mode", choices=["auto", "confirm", "manual"], default="auto",
        help="Injection mode (default: auto). confirm: announce each "
             "message, type it after 10s without typing. manual: only show "
             "messages, never type them.",
    )
    parser.add_argument(
        "--ask-timeout", type=float, default=ASK_TIMEOUT_S, metavar="SECONDS",
        help=f"If the agent's last line is a question nobody answers for this "
             f"long, inject anyway (default: {ASK_TIMEOUT_S:.0f}, 0 = never, "
             f"env: PLUTO_ASK_TIMEOUT).",
    )
    parser.add_argument(
        "--silence-timeout", type=float, default=SILENCE_TIMEOUT_S,
        help=f"Seconds of silence = agent idle (default: {SILENCE_TIMEOUT_S})",
    )
    parser.add_argument(
        "--poll-timeout", type=int, default=15,
        help="Pluto long-poll timeout in seconds (default: 15)",
    )
    parser.add_argument(
        "--guide", default=None,
        help="Path to a skill-guide file to inject on startup. "
             "Defaults to agent_friend_guide.md if it exists.",
    )
    parser.add_argument(
        "--no-guide", action="store_true",
        help="Disable automatic guide injection even if the file exists.",
    )
    parser.add_argument(
        "--role", default=None, metavar="PATH",
        help="Path to a role file (.md) to inject after the guide. "
             "Default: no role injection.",
    )
    parser.add_argument(
        "--roles-dir", default=None, metavar="DIR",
        help="Directory to scan for role files (default: library/roles/ "
             "under the project root). Used when listing available roles.",
    )
    parser.add_argument(
        "--restore", default=None, metavar="PATH", dest="restore",
        help="Path to a .plut snapshot file. After registering, the wrapper "
             "calls restore_from_snapshot and reattaches saved attributes, "
             "subscriptions, custom status, and reclaimable locks; status "
             "becomes recovered_from_file. The agent_id inside the .plut is "
             "authoritative — pass --agent-id matching it (or omit it; the "
             "shell launcher auto-derives it from the snapshot).",
    )
    parser.add_argument(
        "--resume", action="store_true",
        help=f"Restore from {DEFAULT_SNAPSHOT_DIR}/<agent_id>.plut without "
             "specifying a path. Warns and starts fresh if no snapshot found.",
    )
    parser.add_argument(
        "--snapshot-dir", default=DEFAULT_SNAPSHOT_DIR, metavar="DIR",
        help=f"Directory for auto-snapshots and --resume (default: "
             f"{DEFAULT_SNAPSHOT_DIR}).",
    )
    parser.add_argument(
        "--no-auto-snapshot", action="store_true",
        help="Disable the periodic auto-snapshot loop.",
    )
    parser.add_argument(
        "--auto-snapshot-interval", type=int,
        default=DEFAULT_AUTO_SNAPSHOT_INTERVAL_S, metavar="SECONDS",
        help=f"Auto-snapshot interval in seconds (default: "
             f"{DEFAULT_AUTO_SNAPSHOT_INTERVAL_S} = 2 hours).",
    )
    parser.add_argument(
        "--clean-snapshots", action="store_true",
        help="Delete every .plut + recovery.md in --snapshot-dir, then exit. "
             "Combine with --agent-id to clean only one agent's files.",
    )
    parser.add_argument(
        "--guide-startup-delay", type=float, default=GUIDE_STARTUP_DELAY_S,
        help=f"Seconds to wait after spawn before checking agent readiness "
             f"(default: {GUIDE_STARTUP_DELAY_S}, env: PLUTO_GUIDE_STARTUP_DELAY).",
    )
    parser.add_argument(
        "--guide-ready-grace", type=float, default=GUIDE_READY_GRACE_S,
        help=f"Seconds to wait after the ready pattern matches before "
             f"injecting (default: {GUIDE_READY_GRACE_S}, "
             f"env: PLUTO_GUIDE_READY_GRACE).",
    )
    parser.add_argument(
        "--guide-max-wait", type=float, default=GUIDE_MAX_WAIT_S,
        help=f"Maximum seconds to wait for agent to become ready "
             f"(default: {GUIDE_MAX_WAIT_S}, env: PLUTO_GUIDE_MAX_WAIT).",
    )
    parser.add_argument(
        "--guide-retries", type=int, default=GUIDE_RETRIES,
        help=f"Re-inject the guide prompt this many times if the agent "
             f"does not react (default: {GUIDE_RETRIES}, "
             f"env: PLUTO_GUIDE_RETRIES).",
    )
    parser.add_argument(
        "--guide-retry-delay", type=float, default=GUIDE_RETRY_DELAY_S,
        help=f"Seconds to wait for agent reaction before retrying "
             f"(default: {GUIDE_RETRY_DELAY_S}, "
             f"env: PLUTO_GUIDE_RETRY_DELAY).",
    )
    parser.add_argument(
        "--inject-format", choices=list(INJECT_FORMATS),
        default=INJECT_FORMAT_NATURAL,
        help=(
            f"Wire format used when injecting Pluto messages into the "
            f"agent's stdin (default: {INJECT_FORMAT_NATURAL}). "
            f"'{INJECT_FORMAT_NATURAL}' wraps messages in [Pluto ...] "
            f"headers for any unmodified LLM CLI. "
            f"'{INJECT_FORMAT_DETERMINISTIC}' emits marker-bracketed frames "
            f"<S<PLUTO seq=N>>{{json}}<E<PLUTO seq=N>> for agents that parse "
            f"the protocol (see library/protocol.md §7)."
        ),
    )
    parser.add_argument(
        "--inject-submit-delay", type=float, default=INJECT_SUBMIT_DELAY_S,
        help=f"Seconds between writing injected text and the Enter key "
             f"(default: {INJECT_SUBMIT_DELAY_S}, "
             f"env: PLUTO_INJECT_SUBMIT_DELAY).",
    )
    parser.add_argument(
        "--verbose", action="store_true",
        help="Enable verbose debug logging",
    )
    parser.add_argument(
        "cmd", nargs="*",
        help="Agent command (after --).  Overrides --framework.",
    )

    return parser


def main(argv: list[str] | None = None) -> None:
    parser = build_parser()
    args = parser.parse_args(argv)

    if args.clean_snapshots:
        removed = clean_snapshots(args.agent_id, args.snapshot_dir)
        print(
            f"[pluto-friend] removed {len(removed)} file(s) from "
            f"{args.snapshot_dir}",
            file=sys.stderr,
        )
        for p in removed:
            print(f"  - {p}", file=sys.stderr)
        sys.exit(0)

    if not args.agent_id:
        parser.error("--agent-id is required (except with --clean-snapshots)")

    restore_path = args.restore
    if args.resume and not restore_path:
        restore_path = resolve_resume_path(args.agent_id, args.snapshot_dir)

    _print_logo()

    if args.verbose:
        logging.basicConfig(level=logging.DEBUG, format="%(name)s: %(message)s")

    # --- Load config defaults ---
    host, http_port = resolve_pluto_endpoint(args.host, args.http_port)

    # --- Determine agent command ---
    cmd = args.cmd
    ready_pattern = args.ready_pattern

    if not cmd:
        if args.framework:
            cmd = get_framework_cmd(args.framework, model=args.model)
            if not ready_pattern:
                ready_pattern = get_framework_ready_pattern(args.framework)
        else:
            available = detect_available_frameworks()
            if not available:
                print(
                    "No known agent frameworks found.  "
                    "Specify a command after -- or use --framework.",
                    file=sys.stderr,
                )
                sys.exit(1)
            elif len(available) == 1:
                fw = available[0]
                print(
                    f"Auto-detected: {fw['display']} ({fw['path']})",
                    file=sys.stderr,
                )
                cmd = get_framework_cmd(fw["key"], model=args.model)
                if not ready_pattern:
                    ready_pattern = get_framework_ready_pattern(fw["key"])
            else:
                print("Multiple agent frameworks detected:", file=sys.stderr)
                for i, fw in enumerate(available, 1):
                    print(f"  {i}. {fw['display']} ({fw['path']})",
                          file=sys.stderr)
                print(file=sys.stderr)
                try:
                    choice = input("Select framework (number): ").strip()
                    idx = int(choice) - 1
                    if 0 <= idx < len(available):
                        fw = available[idx]
                        cmd = get_framework_cmd(fw["key"], model=args.model)
                        if not ready_pattern:
                            ready_pattern = get_framework_ready_pattern(
                                fw["key"])
                    else:
                        print("Invalid choice.", file=sys.stderr)
                        sys.exit(1)
                except (ValueError, EOFError):
                    print("Invalid choice.", file=sys.stderr)
                    sys.exit(1)
    elif args.model:
        # Explicit command after `--` was provided; warn that --model is ignored
        # so the user is not surprised when the underlying CLI starts with its
        # default model.
        print(
            f"{YELLOW}[pluto-friend]{NC} --model={args.model} ignored: an "
            f"explicit command was supplied after `--`. Add the model flag "
            f"to the command yourself if needed.",
            file=sys.stderr,
        )

    # --- Show Pluto server status ---
    print(
        f"\n{CYAN}[pluto-friend]{NC} Checking Pluto server at "
        f"{host}:{http_port}...",
        file=sys.stderr,
    )
    status = check_pluto_status(host, http_port)
    if status:
        version = status.get("version", "?")
        print(
            f"{GREEN}[pluto-friend]{NC} Pluto server is {GREEN}ONLINE{NC} "
            f"(v{version}) at {host}:{http_port}",
            file=sys.stderr,
        )
        if not check_server_compat(host, http_port, version):
            sys.exit(2)
    else:
        print(
            f"{YELLOW}[pluto-friend]{NC} Pluto server is {YELLOW}OFFLINE{NC} "
            f"at {host}:{http_port}; the wrapper will keep retrying.",
            file=sys.stderr,
        )

    guide_file = resolve_guide_file(args.guide, args.no_guide)
    role_file = resolve_role_file(args.role, args.roles_dir)

    # --- Launch ---
    friend = PlutoAgentFriend(
        cmd=cmd,
        agent_id=args.agent_id,
        pluto_host=host,
        pluto_http_port=http_port,
        ready_pattern=ready_pattern,
        mode=args.mode,
        poll_timeout=args.poll_timeout,
        silence_timeout=args.silence_timeout,
        guide_file=guide_file,
        guide_startup_delay=args.guide_startup_delay,
        guide_ready_grace=args.guide_ready_grace,
        guide_max_wait=args.guide_max_wait,
        guide_retries=args.guide_retries,
        guide_retry_delay=args.guide_retry_delay,
        inject_submit_delay=args.inject_submit_delay,
        role_file=role_file,
        inject_format=args.inject_format,
        restore_path=restore_path,
        snapshot_dir=args.snapshot_dir,
        auto_snapshot_enabled=not args.no_auto_snapshot,
        auto_snapshot_interval_s=args.auto_snapshot_interval,
        ask_timeout=args.ask_timeout,
        verbose=args.verbose,
    )
    sys.exit(friend.run())

