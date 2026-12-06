"""Command-line interface behind ``PlutoClient.sh`` / ``pluto_client.py``.

Subcommands: ``ping``, ``list``, ``stats`` (TCP) and ``guide`` (offline).

``ping`` and ``stats`` use ops the server answers without registration, so
they do not register an agent (no ``agent_joined`` broadcast to the real
agents on the server). Only ``list`` registers. Host and port default to
``config/pluto_config.json`` (see :func:`pluto_client_def.resolve_endpoint`).
"""

import argparse
import sys

from pluto_client_def import (
    CLI_DESCRIPTION,
    CLI_EPILOG,
    DEFAULT_AGENT_ID,
    DEFAULT_GUIDE_OUTPUT_PATH,
    PLUTO_LOGO,
    resolve_endpoint,
)
from pluto_sdk.errors import PlutoError
from pluto_sdk.guide import generate_agent_guide
from pluto_sdk.tcp_client import PlutoClient


def _build_parser() -> argparse.ArgumentParser:
    default_host, default_port, _ = resolve_endpoint()
    parser = argparse.ArgumentParser(
        prog="pluto_client",
        description=CLI_DESCRIPTION,
        epilog=CLI_EPILOG,
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    parser.add_argument("--host", default=default_host, metavar="HOST",
                        help=f"Pluto server host (default: {default_host}, from config)")
    parser.add_argument("--port", type=int, default=default_port, metavar="PORT",
                        help=f"Pluto TCP port (default: {default_port}, from config)")
    parser.add_argument("--agent-id", default=DEFAULT_AGENT_ID, metavar="ID",
                        dest="agent_id",
                        help=f"Agent identifier used for registration (default: {DEFAULT_AGENT_ID})")

    subparsers = parser.add_subparsers(dest="command", metavar="{ping,list,stats,guide}")

    # ping
    subparsers.add_parser(
        "ping",
        help="Verify connectivity to a Pluto server.",
        description="Send a TCP ping (no agent registration) and confirm the server answers.",
    )

    # list
    subparsers.add_parser(
        "list",
        help="List all agent IDs currently connected to the server.",
        description="Connect to the server and return the list of active agents.",
    )

    # stats
    subparsers.add_parser(
        "stats",
        help="Query server statistics (locks, messages, deadlocks, per-agent).",
        description="Retrieve runtime statistics (no agent registration).",
    )

    # guide
    guide_p = subparsers.add_parser(
        "guide",
        help="Generate the Pluto agent guide to a file (and print to stdout).",
        description=(
            "Render the agent guide template with the given host/port values,\n"
            "write the result to OUTPUT, and also print it to stdout."
        ),
    )
    guide_p.add_argument(
        "--output", default=DEFAULT_GUIDE_OUTPUT_PATH, metavar="PATH",
        help=f"Destination file for the rendered guide (default: {DEFAULT_GUIDE_OUTPUT_PATH})",
    )

    return parser


def _print_stats(data):
    """Pretty-print server statistics."""
    counters = data.get("counters", {})
    live = data.get("live", {})
    agent_stats = data.get("agent_stats", {})
    uptime_ms = data.get("uptime_ms", 0)

    uptime_s = uptime_ms / 1000 if uptime_ms else 0
    mins, secs = divmod(int(uptime_s), 60)
    hours, mins = divmod(mins, 60)

    print("\n  ╔══════════════════════════════════════════╗")
    print("  ║         PLUTO SERVER STATISTICS          ║")
    print("  ╠══════════════════════════════════════════╣")
    print(f"  ║  Uptime: {hours:02d}h {mins:02d}m {secs:02d}s" + " " * (26 - len(f"{hours:02d}h {mins:02d}m {secs:02d}s")) + "║")
    print("  ╠══════════════════════════════════════════╣")
    print("  ║  LIVE SNAPSHOT                           ║")
    print(f"  ║    Active locks      : {str(live.get('active_locks', 0)):>16s} ║")
    print(f"  ║    Connected agents  : {str(live.get('connected_agents', 0)):>16s} ║")
    print(f"  ║    Total agents      : {str(live.get('total_agents', 0)):>16s} ║")
    print(f"  ║    Pending waiters   : {str(live.get('pending_waiters', 0)):>16s} ║")
    print(f"  ║    Wait graph edges  : {str(live.get('wait_graph_edges', 0)):>16s} ║")
    print("  ╠══════════════════════════════════════════╣")
    print("  ║  COUNTERS                                ║")
    for key in sorted(counters.keys()):
        val = counters[key]
        label = key.replace("_", " ").title()
        print(f"  ║    {label:<22s}: {str(val):>10s} ║")
    print("  ╠══════════════════════════════════════════╣")
    print("  ║  PER-AGENT STATS                         ║")
    if agent_stats:
        for aid in sorted(agent_stats.keys()):
            stats = agent_stats[aid]
            print(f"  ║  [{aid}]" + " " * max(0, 36 - len(aid)) + "║")
            for k in sorted(stats.keys()):
                label = k.replace("_", " ").title()
                print(f"  ║      {label:<20s}: {str(stats[k]):>8s} ║")
    else:
        print("  ║    (none)                                ║")
    print("  ╚══════════════════════════════════════════╝\n")


def main() -> None:
    """Entry point: parse argv and run the selected subcommand."""
    print(PLUTO_LOGO)

    parser = _build_parser()
    args = parser.parse_args()

    if args.command is None:
        parser.print_help()
        sys.exit(0)

    if args.command == "guide":
        content = generate_agent_guide(
            output_path=args.output,
            host=args.host,
            port=args.port,
            http_port=resolve_endpoint()[2],
        )
        print(content)
        print(f"[pluto] Guide written to: {args.output}")
        return

    # ping and stats need no registration; list does.
    register = args.command == "list"
    client = PlutoClient(host=args.host, port=args.port, agent_id=args.agent_id,
                         heartbeat_interval=0)
    try:
        client.connect(register=register)
        try:
            if args.command == "list":
                print(f"[pluto] Connected  host={args.host}  port={args.port}"
                      f"  session_id={client.session_id}")
                agents = client.list_agents()
                if agents:
                    print(f"[pluto] Connected agents ({len(agents)}):")
                    for agent in agents:
                        print(f"         · {agent}")
                else:
                    print("[pluto] No agents currently connected.")
            elif args.command == "stats":
                _print_stats(client.stats())
            else:
                client.ping()
                print(f"[pluto] Pong from host={args.host} port={args.port}"
                      " — Pluto is reachable.")
        finally:
            client.disconnect()
    except (OSError, PlutoError) as exc:
        print(f"[pluto] Error: {exc}", file=sys.stderr)
        sys.exit(1)
