#!/usr/bin/env bash
# ===========================================================================
# PlutoClient.sh — command-line client for a running Pluto server.
#
#   ./PlutoClient.sh ping            server health (HTTP /health)
#   ./PlutoClient.sh list            connected agents (HTTP /agents)
#   ./PlutoClient.sh stats           server statistics
#   ./PlutoClient.sh guide           generate the agent guide
#   ./PlutoClient.sh register ...    register an agent (see --help)
#
# Host and ports come from config/pluto_config.json (PLUTO_HOST /
# PLUTO_PORT / PLUTO_HTTP_PORT override). ping, list and stats never
# register an agent.
# ===========================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUTO_LOG_TAG="pluto-client"
# shellcheck source=src_sh/pluto_common.sh
. "${SCRIPT_DIR}/src_sh/pluto_common.sh"

CLIENT_PY="${SCRIPT_DIR}/src_py/pluto_client.py"
STATS_TOOL="${SCRIPT_DIR}/src_py/utils/server_stats.py"
pluto_load_config

usage() {
    cat <<EOF
${CYAN}PlutoClient.sh${NC} ${PLUTO_VERSION} — client for the Pluto coordination server.

Usage:
  $(basename "$0") [GLOBAL OPTIONS] COMMAND [COMMAND OPTIONS]

Commands:
  ping                    Check the server (HTTP /health); no registration.
  list                    List connected agents; no registration.
  stats                   Server statistics (locks, messages, deadlocks,
                          per-agent counters); no registration.
  guide [--output PATH]   Generate the Pluto agent guide.
  register [ID]           Register an agent and keep it present (see below).

Global options:
  --host HOST             Pluto host       (default: config, ${PLUTO_DEFAULT_HOST})
  --port PORT             Pluto TCP port   (default: config, ${PLUTO_DEFAULT_TCP_PORT})
  --http-port PORT        Pluto HTTP port  (default: config, ${PLUTO_DEFAULT_HTTP_PORT})
  --agent-id ID           Agent ID for register (default: pluto-cli)

Register options:
  --http                  HTTP registration; prints the session token.
  --stateless             Like --http, as a stateless agent.
  --ttl SECONDS           TTL for --http/--stateless (default: 300).
  --daemon                Background TCP session with heartbeats. Messages
                          sent to the agent are written to its log file
                          (${PLUTO_HOME}/run/client-<id>.log), not acted on.
  (default)               Foreground TCP session; prints incoming messages
                          until Ctrl-C.

Examples:
  $(basename "$0") ping
  $(basename "$0") --host 10.0.1.5 list
  $(basename "$0") register --http --agent-id claude-workspace
  $(basename "$0") guide --output ./agent_guide.md
EOF
}

# One program for every register mode; values arrive as argv, never as
# interpolated source.
REGISTER_PY=$(cat <<'PYEOF'
import json, os, signal, socket, sys, time, urllib.error, urllib.request
mode, host, port, http_port, agent_id, ttl = sys.argv[1:7]

def http_register(stateless):
    body = json.dumps({"agent_id": agent_id, "mode": "stateless" if stateless else "http",
                       "ttl_ms": int(ttl) * 1000}).encode()
    url = f"http://{host}:{http_port}/agents/register"
    req = urllib.request.Request(url, body, {"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=5) as r:
            data = json.load(r)
    except (urllib.error.URLError, OSError, ValueError) as e:
        sys.exit(f"[pluto-client] Cannot register at {url}: {e}")
    if data.get("status") != "ok":
        sys.exit(f"[pluto-client] Registration failed: {json.dumps(data)}")
    tok = data.get("token", "")
    print(f"Registered: agent_id={data.get('agent_id')} mode={'stateless' if stateless else 'http'} ttl={ttl}s")
    print(f"Token: {tok}")
    print(f"Heartbeat: curl -X POST -H 'Content-Type: application/json' "
          f"-d '{json.dumps({'token': tok})}' http://{host}:{http_port}/agents/heartbeat")
    print(f"Poll:      curl 'http://{host}:{http_port}/agents/poll?token={tok}'")

def tcp_session():
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    while True:
        try:
            sock = socket.create_connection((host, int(port)), timeout=5)
            sock.sendall((json.dumps({"op": "register", "agent_id": agent_id}) + "\n").encode())
            sock.settimeout(1)
            buf, registered, last_ping = b"", False, time.time()
            while True:
                try:
                    chunk = sock.recv(65536)
                    if not chunk:
                        raise ConnectionError("server closed the connection")
                    buf += chunk
                except socket.timeout:
                    pass
                while b"\n" in buf:
                    line, buf = buf.split(b"\n", 1)
                    msg = json.loads(line)
                    if not registered:
                        if msg.get("status") != "ok":
                            sys.exit(f"[pluto-client] Registration failed: {json.dumps(msg)}")
                        registered = True
                        print(f"[pluto-client] Registered as {msg.get('agent_id', agent_id)}", flush=True)
                    elif msg.get("status") != "pong":
                        print(json.dumps(msg), flush=True)
                if time.time() - last_ping > 10:
                    sock.sendall(b'{"op":"ping"}\n')
                    last_ping = time.time()
        except (OSError, ConnectionError, ValueError) as e:
            if mode == "tcp":
                sys.exit(f"[pluto-client] Connection lost: {e}")
            print(f"[pluto-client] Connection lost: {e}; reconnecting in 3s", flush=True)
            time.sleep(3)

try:
    if mode in ("http", "stateless"):
        http_register(mode == "stateless")
    else:
        tcp_session()
except KeyboardInterrupt:
    print(f"\n[pluto-client] Disconnecting {agent_id}.")
PYEOF
)

cmd_register() {
    local mode="tcp" ttl=300 positional=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --http) mode="http"; shift ;;
            --stateless) mode="stateless"; shift ;;
            --daemon) mode="daemon"; shift ;;
            --ttl) need_arg "$@"; require_uint --ttl "$2" 1; ttl="$2"; shift 2 ;;
            -*) err "Unknown register option: $1"; exit 2 ;;
            *) [[ -z "${positional}" ]] || { err "Unexpected argument: $1"; exit 2; }
               positional="$1"; shift ;;
        esac
    done
    if [[ -n "${positional}" ]]; then
        if [[ "${agent_id}" != "pluto-cli" ]]; then
            warn "Both --agent-id '${agent_id}' and '${positional}' given; using --agent-id."
        else
            agent_id="${positional}"
        fi
    fi
    require_agent_id "agent id" "${agent_id}"
    local args=("${mode}" "${host}" "${port}" "${http_port}" "${agent_id}" "${ttl}")
    if [[ "${mode}" != "daemon" ]]; then
        [[ "${mode}" == "tcp" ]] && info "Registering '${agent_id}' over TCP; incoming messages print here. Ctrl-C to disconnect."
        exec "${py}" -c "${REGISTER_PY}" "${args[@]}"
    fi
    local run="${PLUTO_HOME}/run" safe pidfile log pid
    safe=$(pluto_safe_name "${agent_id}")
    pidfile="${run}/client-${safe}.pid"
    log="${run}/client-${safe}.log"
    mkdir -p "${run}"
    pid=$(cat "${pidfile}" 2>/dev/null || true)
    if is_uint "${pid}" && kill -0 "${pid}" 2>/dev/null \
        && [[ "$(ps -o command= -p "${pid}" 2>/dev/null)" == *"${agent_id}"* ]]; then
        warn "Daemon for '${agent_id}' already running (pid ${pid})."
        return 0
    fi
    nohup "${py}" -c "${REGISTER_PY}" "${args[@]}" </dev/null >"${log}" 2>&1 &
    echo "$!" > "${pidfile}"
    ok "Daemon started (pid $!). Log: ${log}"
    warn "It only keeps '${agent_id}' present: messages sent to it land in the log, nothing acts on them."
    ok "Stop it with: kill \$(cat ${pidfile})"
}

host="${PLUTO_HOST:-${PLUTO_CFG_HOST}}"
port="${PLUTO_PORT:-${PLUTO_CFG_TCP_PORT}}"
http_port="${PLUTO_HTTP_PORT:-${PLUTO_CFG_HTTP_PORT}}"
agent_id="pluto-cli"
command=""
rest=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --version) echo "Pluto ${PLUTO_VERSION}"; exit 0 ;;
        --host) need_arg "$@"; host="$2"; shift 2 ;;
        --port) need_arg "$@"; require_port --port "$2"; port="$2"; shift 2 ;;
        --http-port) need_arg "$@"; require_port --http-port "$2"; http_port="$2"; shift 2 ;;
        --agent-id) need_arg "$@"; agent_id="$2"; shift 2 ;;
        --output) need_arg "$@"; rest+=("$1" "$2"); shift 2 ;;
        ping|list|stats|guide|register)
            [[ -z "${command}" ]] || { err "Only one command at a time."; exit 2; }
            command="$1"; shift ;;
        *) if [[ "${command}" == "register" ]]; then rest+=("$1"); shift
           else err "Unknown argument: $1 (see --help)"; exit 2; fi ;;
    esac
done
[[ -n "${command}" ]] || { usage >&2; exit 2; }
py=$(pluto_python)

case "${command}" in
    ping)
        if body=$(pluto_health "${host}" "${http_port}"); then
            ok "Pluto $(printf '%s' "${body}" | pluto_json_field version) is up at ${host}:${http_port}"
            printf '%s\n' "${body}"
        else
            die "No Pluto server answers at http://${host}:${http_port}/health"
        fi ;;
    list)
        pluto_health "${host}" "${http_port}" >/dev/null \
            || die "No Pluto server answers at ${host}:${http_port}"
        ids=$(pluto_agent_ids "${host}" "${http_port}")
        if [[ -n "${ids}" ]]; then printf '%s\n' "${ids}"; else info "No agents connected."; fi ;;
    stats)
        exec "${py}" "${STATS_TOOL}" --host "${host}" --port "${port}" \
            --http-port "${http_port}" --timeout 3 --render ;;
    guide)
        exec "${py}" "${CLIENT_PY}" --host "${host}" --port "${port}" guide ${rest[@]+"${rest[@]}"} ;;
    register)
        cmd_register ${rest[@]+"${rest[@]}"} ;;
esac
