#!/usr/bin/env bash
# ===========================================================================
# PlutoServer.sh — Build, run, and manage the Pluto coordination server.
#
# Usage:
#   ./PlutoServer.sh                    Start in the foreground
#   ./PlutoServer.sh --daemon           Start in the background
#   ./PlutoServer.sh --kill             Stop this instance
#   ./PlutoServer.sh --status           Show status (and release integrity)
#   ./PlutoServer.sh --stats            Runtime statistics
#   ./PlutoServer.sh --remote-console   Erlang shell attached to the running node
#   ./PlutoServer.sh --help             Everything else
#
# Everything durable lives under $PLUTO_HOME (default ~/.pluto), one
# directory per instance: ~/.pluto/server for the ports in
# config/pluto_config.json, ~/.pluto/server-<tcpport> for any other
# PLUTO_PORT. Instances never share a build, node name, pid file or state.
# ===========================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUTO_LOG_TAG="pluto"
# shellcheck source=src_sh/pluto_common.sh
. "${SCRIPT_DIR}/src_sh/pluto_common.sh"

SRC_DIR="${SCRIPT_DIR}/src_erl"
PING_TOOL="${SCRIPT_DIR}/src_py/utils/ping.py"
INFO_TOOL="${SCRIPT_DIR}/src_py/utils/server_info.py"
STATS_TOOL="${SCRIPT_DIR}/src_py/utils/server_stats.py"
MIN_OTP=27      # the server uses the json module (OTP 27+)

# ── Instance layout ─────────────────────────────────────────────────────────
pluto_load_config
PLUTO_HOST="${PLUTO_HOST:-${PLUTO_CFG_HOST}}"
PLUTO_PORT="${PLUTO_PORT:-${PLUTO_CFG_TCP_PORT}}"
PLUTO_HTTP_PORT="${PLUTO_HTTP_PORT:-${PLUTO_CFG_HTTP_PORT}}"
require_port PLUTO_PORT "${PLUTO_PORT}"
require_port PLUTO_HTTP_PORT "${PLUTO_HTTP_PORT}"

if [[ "${PLUTO_PORT}" == "${PLUTO_CFG_TCP_PORT}" ]]; then
    DEFAULT_INSTANCE=true
    NODE_SHORT="pluto"
    INSTANCE_DIR="${PLUTO_HOME}/server"
else
    DEFAULT_INSTANCE=false
    NODE_SHORT="pluto_${PLUTO_PORT}"
    INSTANCE_DIR="${PLUTO_HOME}/server-${PLUTO_PORT}"
fi
NODE_NAME="${NODE_SHORT}@${PLUTO_HOST}"
# Contract with the server: persistence in $PLUTO_STATE_DIR/state, event
# log in $PLUTO_STATE_DIR/events.
PLUTO_STATE_DIR="${PLUTO_STATE_DIR:-${INSTANCE_DIR}}"
BUILD_DIR="${INSTANCE_DIR}/build"
REL_DIR="${BUILD_DIR}/_build/default/rel/pluto"
RUN_DIR="${INSTANCE_DIR}/run"
LOG_DIR="${INSTANCE_DIR}/log"
PID_FILE="${RUN_DIR}/pluto.pid"
VM_ARGS="${RUN_DIR}/vm.args"
PIPE_DIR="${RUN_DIR}/pipe/"
FORCE=false

# Environment every bin/pluto invocation gets: per-instance vm.args (node
# name + cookie), run_erl pipe and log dirs, and the server settings.
REL_ENV=(
    "VMARGS_PATH=${VM_ARGS}" "PIPE_DIR=${PIPE_DIR}" "RUNNER_LOG_DIR=${LOG_DIR}"
    "PLUTO_CONFIG=${PLUTO_CONFIG_FILE}" "PLUTO_SRC_PY=${SCRIPT_DIR}/src_py"
    "PLUTO_HOST=${PLUTO_HOST}" "PLUTO_PORT=${PLUTO_PORT}"
    "PLUTO_HTTP_PORT=${PLUTO_HTTP_PORT}" "PLUTO_STATE_DIR=${PLUTO_STATE_DIR}"
    "ERL_EPMD_ADDRESS=${PLUTO_HOST}"
)
rel() { env "${REL_ENV[@]}" "${REL_DIR}/bin/pluto" "$@"; }

# ── Helpers ─────────────────────────────────────────────────────────────────

# run_with_timeout <secs> <cmd...> — exit code of cmd, 124-ish on timeout.
run_with_timeout() {
    local secs="$1"; shift
    "$@" &
    local cmd_pid=$!
    ( sleep "${secs}" && kill -TERM "${cmd_pid}" 2>/dev/null ) &
    local watcher=$! rc=0
    wait "${cmd_pid}" 2>/dev/null || rc=$?
    kill "${watcher}" 2>/dev/null || true
    wait "${watcher}" 2>/dev/null || true
    return "${rc}"
}

pluto_ping() {
    python3 "${PING_TOOL}" -q --host "${PLUTO_HOST}" --port "${PLUTO_PORT}" \
        --timeout "${1:-2}" >/dev/null 2>&1
}

# PIDs listening on a TCP port (never clients connected to it).
listen_pids() {
    lsof -nP -t -iTCP:"$1" -sTCP:LISTEN 2>/dev/null | sort -u || true
}

pid_cmd() { ps -o command= -p "$1" 2>/dev/null || true; }

# True only for the BEAM of *this* instance: the command line must carry
# "-name <our node>" and come from a Pluto release. Guards every signal
# this script sends against client processes and recycled PIDs.
is_our_beam() {
    local cmd
    is_uint "$1" || return 1
    cmd=$(pid_cmd "$1")
    [[ " ${cmd} " == *" -name ${NODE_NAME} "* && "${cmd}" == *"/rel/pluto/"* ]]
}

# PID of this instance's running BEAM, or nothing.
server_pid() {
    local pid
    for pid in $(listen_pids "${PLUTO_PORT}"); do
        is_our_beam "${pid}" && { echo "${pid}"; return 0; }
    done
    if [[ -x "${REL_DIR}/bin/pluto" && -f "${VM_ARGS}" ]]; then
        pid=$(run_with_timeout 5 rel pid 2>/dev/null | tail -1 || true)
        is_our_beam "${pid}" && echo "${pid}"
    fi
    return 0
}

# Release root of a running BEAM, from its "-boot <root>/releases/..." arg.
release_root_of() {
    local w prev=""
    for w in $(pid_cmd "$1"); do
        if [[ "${prev}" == "-boot" ]]; then echo "${w%%/releases/*}"; return 0; fi
        prev="${w}"
    done
}

# TERM, wait up to 10 s, then KILL. Only ever called on is_our_beam PIDs.
stop_pid() {
    local pid="$1" i
    kill -TERM "${pid}" 2>/dev/null || return 0
    for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
        kill -0 "${pid}" 2>/dev/null || return 0
        sleep 0.5
    done
    warn "pid ${pid} ignored SIGTERM; sending SIGKILL."
    kill -KILL "${pid}" 2>/dev/null || true
}

# Names registered with epmd (empty when epmd is not running).
epmd_names() {
    command -v epmd >/dev/null 2>&1 || return 0
    epmd -names 2>/dev/null | awk '$1 == "name" {print $2 " " $NF}' || true
}

warn_if_exposed() {
    case "${PLUTO_HOST}" in 127.*|::1|localhost) return 0 ;; esac
    echo ""
    echo "${RED}PLUTO IS EXPOSED TO THE NETWORK${NC}  host_ip = ${BOLD}${PLUTO_HOST}${NC} (TCP ${PLUTO_PORT}, HTTP ${PLUTO_HTTP_PORT})"
    echo "  Any host that can reach this machine on those ports can connect. Pluto's"
    echo "  session-token auth is not hardened against untrusted networks. To restrict"
    echo "  it to this host set ${CYAN}\"host_ip\": \"127.0.0.1\"${NC} in config/pluto_config.json."
    echo ""
}

show_disclaimer() {
    echo "${YELLOW}DISCLAIMER & LIABILITY NOTICE${NC}"
    echo "  Pluto is provided ${BOLD}as-is${NC} for research and development purposes only,"
    echo "  with no warranty of any kind. The maintainers bear ${BOLD}no responsibility or"
    echo "  liability${NC} for damages, losses, security incidents, or harm arising from"
    echo "  its use or misuse. ${BOLD}You are solely responsible${NC} for what happens when you"
    echo "  run this server: exposing it to networks, granting agents access to"
    echo "  resources, or coordinating agents that take destructive actions."
    echo "  Code injection is a powerful action; run only in environments you own."
    echo "  See ${CYAN}CONSENT.md${NC} and ${CYAN}README.md${NC} for the full disclaimer."
    echo ""
}

# ── Build ───────────────────────────────────────────────────────────────────

check_build_deps() {
    pluto_require_cmds rsync erl rebar3
    local otp
    otp=$(erl -noshell -eval 'io:format("~s",[erlang:system_info(otp_release)]),halt().' 2>/dev/null || true)
    if is_uint "${otp}" && (( otp < MIN_OTP )); then
        die "Erlang/OTP ${otp} found; Pluto needs OTP ${MIN_OTP}+ (./PlutoInstall.sh)."
    fi
}

get_built_version() {
    [[ -d "${REL_DIR}/releases" ]] || return 0
    ls -1 "${REL_DIR}/releases" 2>/dev/null | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' \
        | sort -t. -k1,1n -k2,2n -k3,3n | tail -1 || true
}

clean_build() { rm -rf "${BUILD_DIR}/_build" "${BUILD_DIR}/.rebar3"; }

# Compile and assemble the release into this instance's build dir.
# Callers make sure the instance is not running first.
do_build() {
    check_build_deps
    local source_ver="${PLUTO_VERSION#v}" built_ver
    built_ver=$(get_built_version)
    if [[ -n "${built_ver}" && "${built_ver}" != "${source_ver}" ]]; then
        warn "Built release ${built_ver} differs from source ${source_ver}; rebuilding from scratch."
        clean_build
    fi
    info "Syncing source to ${BUILD_DIR} ..."
    mkdir -p "${BUILD_DIR}"
    rsync -a --delete --exclude '_build' --exclude '.rebar3' "${SRC_DIR}/" "${BUILD_DIR}/"
    info "Compiling ..."
    (cd "${BUILD_DIR}" && rebar3 compile)
    info "Assembling release ..."
    (cd "${BUILD_DIR}" && rebar3 release)
    ok "Build complete: ${REL_DIR}"
}

# A release is usable when the start script and the code are both there.
release_intact() { [[ -x "$1/bin/pluto" && -d "$1/lib" ]]; }

# ── Start-up guards ─────────────────────────────────────────────────────────

# Refuse to proceed while this instance is up. Never stops anything.
refuse_if_running() {
    pluto_ping 1 || return 0
    local pid
    pid=$(server_pid)
    err "Pluto is already running on ${PLUTO_HOST}:${PLUTO_PORT}${pid:+ (pid ${pid})}."
    err "Inspect it with --status or --remote-console. To restart, run --kill first."
    exit 1
}

# Ports and node name must be free before we start. Only a BEAM of this
# instance is ever stopped here, and only with --force.
check_conflicts() {
    local port pid name eport
    for port in "${PLUTO_PORT}" "${PLUTO_HTTP_PORT}"; do
        for pid in $(listen_pids "${port}"); do
            if is_our_beam "${pid}" && ${FORCE}; then
                warn "Stopping unresponsive ${NODE_NAME} (pid ${pid}) on port ${port} (--force) ..."
                stop_pid "${pid}"
            elif is_our_beam "${pid}"; then
                die "Port ${port} is held by an unresponsive ${NODE_NAME} (pid ${pid}). Stop it with --kill, or re-run with --force."
            else
                die "Port ${port} is in use by pid ${pid}: $(pid_cmd "${pid}" | cut -c1-100). Free it, or use other ports (PLUTO_PORT / PLUTO_HTTP_PORT)."
            fi
        done
    done
    while read -r name eport; do
        [[ "${name}" == "${NODE_SHORT}" ]] || continue
        [[ -n "$(listen_pids "${eport}")" ]] \
            && die "Erlang node ${NODE_SHORT} is already registered with epmd (port ${eport}) but does not answer on ${PLUTO_PORT}. Stop it with --kill."
        if ${FORCE} && [[ "$(epmd_names | wc -l | tr -d ' ')" == "1" ]]; then
            warn "Clearing stale epmd registration for ${NODE_SHORT} (--force) ..."
            epmd -kill >/dev/null 2>&1 || true
        else
            die "epmd holds a stale registration for ${NODE_SHORT}. Re-run with --force to clear it (only done when no other Erlang node is registered)."
        fi
    done < <(epmd_names)
}

# epmd should listen on PLUTO_HOST only. It is restarted only when no
# Erlang node is registered; otherwise we just warn.
check_epmd_binding() {
    lsof -nP -iTCP:4369 -sTCP:LISTEN 2>/dev/null | grep -q '\*:4369' || return 0
    if [[ -z "$(epmd_names)" ]]; then
        info "Restarting idle epmd so it binds to ${PLUTO_HOST} ..."
        epmd -kill >/dev/null 2>&1 || true
    else
        warn "epmd listens on all interfaces and other Erlang nodes use it; leaving it alone."
    fi
}

# One-time copy of state written by launchers before v0.6.1 (/tmp/pluto)
# into the default instance. The old copy is left in place.
migrate_legacy_state() {
    ${DEFAULT_INSTANCE} || return 0
    local sub from to n
    for sub in state events; do
        from="${PLUTO_LEGACY_DIR}/${sub}"
        to="${PLUTO_STATE_DIR}/${sub}"
        [[ -d "${from}" && -n "$(ls -A "${from}" 2>/dev/null)" ]] || continue
        [[ -d "${to}" && -n "$(ls -A "${to}" 2>/dev/null)" ]] && continue
        mkdir -p "${to}"
        cp -Rp "${from}/." "${to}/"
        n=$(find "${to}" -type f | wc -l | tr -d ' ')
        ok "Migrated ${n} file(s) from ${from} to ${to} (one-time; the old copy is kept)."
    done
}

# Write this instance's vm.args: node name, fresh cookie (a leaked cookie
# dies with the next restart), dist listener bound to PLUTO_HOST.
write_vm_args() {
    local tuple="{127,0,0,1}" cookie
    if [[ "${PLUTO_HOST}" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
        tuple="{${BASH_REMATCH[1]},${BASH_REMATCH[2]},${BASH_REMATCH[3]},${BASH_REMATCH[4]}}"
    else
        warn "host_ip '${PLUTO_HOST}' is not an IPv4 address; binding distribution to 127.0.0.1."
    fi
    if command -v openssl >/dev/null 2>&1; then
        cookie=$(openssl rand -hex 32)
    else
        cookie=$(head -c 32 /dev/urandom | od -An -vtx1 | tr -d ' \n')
    fi
    mkdir -p "${RUN_DIR}"
    ( umask 077; cat > "${VM_ARGS}" <<EOF
## Written by PlutoServer.sh on every start; edits are lost.
-name ${NODE_NAME}
-setcookie ${cookie}
-kernel inet_dist_use_interface ${tuple}
+P 1048576
+Q 65536
-smp auto
EOF
    )
}

# Everything a start needs, in an order that cannot hurt a running server:
# refuse if up, check deps and conflicts, and only then build.
prepare_start() {
    refuse_if_running
    pluto_require_cmds lsof
    check_conflicts
    do_build
    migrate_legacy_state
    mkdir -p "${PLUTO_STATE_DIR}/state" "${PLUTO_STATE_DIR}/events" "${LOG_DIR}" "${PIPE_DIR}"
    write_vm_args
    check_epmd_binding
}

print_log_tail() {
    local f
    for f in "${LOG_DIR}/launcher.log" $(ls -t "${LOG_DIR}"/erlang.log.* 2>/dev/null | head -1); do
        [[ -s "${f}" ]] || continue
        err "Last lines of ${f}:"
        tail -n 25 "${f}" | sed 's/^/    /' >&2
    done
}

# ── Commands ────────────────────────────────────────────────────────────────

cmd_start_foreground() {
    show_disclaimer
    warn_if_exposed
    prepare_start
    info "Starting ${NODE_NAME} in the foreground (TCP ${PLUTO_PORT}, HTTP ${PLUTO_HTTP_PORT}) ..."
    exec env "${REL_ENV[@]}" "${REL_DIR}/bin/pluto" foreground
}

cmd_console() {
    prepare_start
    info "Starting ${NODE_NAME} with an interactive Erlang shell ..."
    exec env "${REL_ENV[@]}" "${REL_DIR}/bin/pluto" console
}

cmd_start_daemon() {
    show_disclaimer
    warn_if_exposed
    if pluto_ping 1; then
        local pid
        pid=$(server_pid)
        ok "Pluto is already running on ${PLUTO_HOST}:${PLUTO_PORT}${pid:+ (pid ${pid})}. No action taken."
        return 0
    fi
    prepare_start
    info "Starting ${NODE_NAME} as a daemon (TCP ${PLUTO_PORT}, HTTP ${PLUTO_HTTP_PORT}) ..."
    # Detached so this script never blocks on descriptors the release
    # start script keeps open; its own output goes to launcher.log.
    nohup env "${REL_ENV[@]}" "${REL_DIR}/bin/pluto" daemon \
        </dev/null >"${LOG_DIR}/launcher.log" 2>&1 &
    disown $! 2>/dev/null || true

    local timeout="${PLUTO_START_TIMEOUT:-30}" waited=0
    require_uint PLUTO_START_TIMEOUT "${timeout}" 1
    while (( waited < timeout )); do
        sleep 1
        waited=$((waited + 1))
        if pluto_ping 1; then
            local pid
            pid=$(server_pid)
            if [[ -n "${pid}" ]]; then
                echo "${pid}" > "${PID_FILE}"
            else
                rm -f "${PID_FILE}"
                warn "Server answers, but its BEAM pid could not be identified."
            fi
            ok "Pluto started${pid:+ (pid ${pid})}. Logs: ${LOG_DIR}"
            return 0
        fi
    done
    err "Pluto did not answer on ${PLUTO_HOST}:${PLUTO_PORT} within ${timeout}s (PLUTO_START_TIMEOUT)."
    print_log_tail
    return 1
}

cmd_kill() {
    info "Stopping ${NODE_NAME} (TCP ${PLUTO_PORT}) ..."
    local stopped=false pid cands=""
    # 1. Graceful stop through the release (needs this instance's cookie).
    if [[ -x "${REL_DIR}/bin/pluto" && -f "${VM_ARGS}" ]] && pluto_ping 1; then
        if run_with_timeout 20 rel stop >/dev/null 2>&1; then
            stopped=true
            ok "Stopped via the release stop command."
        fi
    fi
    # 2. Otherwise signal the BEAM: the recorded pid and the TCP listener,
    #    each only after checking it really is this instance's node.
    if ! ${stopped}; then
        [[ -f "${PID_FILE}" ]] && cands=$(cat "${PID_FILE}" 2>/dev/null || true)
        cands="${cands} $(listen_pids "${PLUTO_PORT}")"
        for pid in $(printf '%s\n' ${cands} | sort -u); do
            kill -0 "${pid}" 2>/dev/null || continue
            if is_our_beam "${pid}"; then
                info "Sending SIGTERM to ${NODE_NAME} (pid ${pid}) ..."
                stop_pid "${pid}"
                stopped=true
            else
                warn "Leaving pid ${pid} alone: not ${NODE_NAME} ($(pid_cmd "${pid}" | cut -c1-80))."
            fi
        done
    fi
    rm -f "${PID_FILE}"
    if ${stopped}; then ok "Pluto server stopped."; else ok "No running ${NODE_NAME} found."; fi
}

print_logo() {
    local colour="$1" label="$2"
    echo ""
    echo "${colour}"
    cat <<LOGO
    +------------------------------------------------+
    |        *  .           .    *                   |
    |     .    ___         .        .                |
    |        /   \\    *        .                     |
    |       /_____\\        .    PLUTO SERVER         |
    |      |=  =  =|  .        Agent Coordination    |
    |      |  ---  |    *                   .        |
    |     /|  | |  |\\       .     *                  |
    |    / |  |_|  | \\  .       .                    |
    |   |  |_______|  |             .  *             |
    |       /   \\                                    |
    |      / ~~~ \\   .        .     *                |
    |                                                |
    |            STATUS:  ${label}                    |
    +------------------------------------------------+
LOGO
    echo "${NC}"
}

print_instance() {
    echo "  ${GREEN}> Instance${NC}"
    echo "    Node:             ${NODE_NAME}"
    echo "    Ports:            TCP ${PLUTO_PORT}, HTTP ${PLUTO_HTTP_PORT}"
    echo "    Home:             ${INSTANCE_DIR}"
    echo "    State:            ${PLUTO_STATE_DIR}/state, ${PLUTO_STATE_DIR}/events"
    echo "    Release:          ${REL_DIR}"
    echo "    PID file:         ${PID_FILE}"
    echo ""
}

cmd_status() {
    if ! pluto_ping; then
        print_logo "${RED}" "OFFLINE"
        print_instance
        if [[ -d "${REL_DIR}" ]] && ! release_intact "${REL_DIR}"; then
            warn "The release at ${REL_DIR} is incomplete; the next start rebuilds it."
        fi
        warn "Pluto server is not running."
        return 1
    fi
    local pid root info_json
    pid=$(server_pid)
    print_logo "${CYAN}" "ONLINE "
    print_instance
    info_json=$(python3 "${INFO_TOOL}" --host "${PLUTO_HOST}" --port "${PLUTO_PORT}" --timeout 3 2>/dev/null || echo "{}")
    PID="${pid:-?}" G="${GREEN}" C="${CYAN}" N="${NC}" python3 - "${info_json}" <<'PYEOF' || true
import json, os, sys
try:
    d = json.loads(sys.argv[1])
except Exception:
    d = {}
g, c, n = os.environ["G"], os.environ["C"], os.environ["N"]
live, mem = d.get("live") or {}, d.get("memory") or {}
s = int(d.get("uptime_ms") or 0) // 1000
dd, s = divmod(s, 86400); h, s = divmod(s, 3600); m, s = divmod(s, 60)
up = " ".join(f"{v}{u}" for v, u in ((dd, "d"), (h, "h"), (m, "m")) if v) + f" {s}s"
mb = lambda k: f"{(mem.get(k) or 0) / 1048576:.1f} MB"
rows = [
    ("Server", [("Version", f"{c}{d.get('version', '?')}{n}"), ("Node", d.get("node", "?")),
                ("Hostname", d.get("hostname", "?")), ("PID", os.environ["PID"]),
                ("Uptime", f"{g}{up.strip()}{n}")]),
    ("Network", [("TCP Port", d.get("tcp_port", "?")), ("HTTP Port", d.get("http_port", "?")),
                 ("IPs", ", ".join(d.get("ips") or []) or "?")]),
    ("Runtime", [("OTP Release", f"OTP {d.get('otp_release', '?')}"), ("ERTS", d.get("erts_version", "?")),
                 ("OS", d.get("os", "?")), ("Schedulers", d.get("schedulers", "?")),
                 ("Processes", f"{d.get('process_count', '?')} / {d.get('process_limit', '?')}"),
                 ("Memory (total)", mb("total")), ("Memory (ETS)", mb("ets"))]),
    ("Live", [("Connected Agents", f"{c}{live.get('connected_agents', '?')}{n}"),
              ("Active Locks", live.get("active_locks", "?")),
              ("Pending Waiters", live.get("pending_waiters", "?"))]),
]
for title, items in rows:
    print(f"  {g}> {title}{n}")
    for k, v in items:
        print(f"    {k + ':':<18}{v}")
    print()
PYEOF
    # The running release must still be on disk: stop/remote_console and
    # the Python helpers under lib/*/priv need it.
    root=""
    [[ -n "${pid}" ]] && root=$(release_root_of "${pid}")
    root="${root:-${REL_DIR}}"
    if release_intact "${root}"; then
        echo "    Release files:    intact (${root})"
    else
        warn "The running release at ${root} is incomplete (bin/pluto or lib/ missing)."
        warn "The node keeps running from memory, but --kill falls back to signals and"
        warn "helpers under lib/ may fail. Restart it when no agents depend on it."
    fi
    echo ""
}

cmd_stats() {
    if ! pluto_ping; then
        err "Pluto server is not running. Start it with: $(basename "$0") --daemon"
        return 1
    fi
    python3 "${STATS_TOOL}" --host "${PLUTO_HOST}" --port "${PLUTO_PORT}" \
        --http-port "${PLUTO_HTTP_PORT}" --timeout 3 --render
}

cmd_remote_console() {
    pluto_ping 1 || die "Pluto is not running on ${PLUTO_HOST}:${PLUTO_PORT}."
    [[ -x "${REL_DIR}/bin/pluto" && -f "${VM_ARGS}" ]] \
        || die "No release or vm.args for ${NODE_NAME} under ${INSTANCE_DIR}; the node was started by an older launcher, so its cookie is unknown."
    info "Attaching to ${NODE_NAME}; leave with Ctrl-G q (the node keeps running)."
    exec env "${REL_ENV[@]}" "${REL_DIR}/bin/pluto" remote_console
}

cmd_build() {
    if pluto_ping 1 && ! ${FORCE}; then
        die "${NODE_NAME} is running; building now would replace its release files. Run --kill first (or --force)."
    fi
    do_build
}

cmd_clean() {
    if pluto_ping 1 && ! ${FORCE}; then
        die "${NODE_NAME} is running from ${REL_DIR}; refusing to delete it. Run --kill first (or --force)."
    fi
    info "Cleaning ${BUILD_DIR} ..."
    clean_build
    ok "Clean."
}

usage() {
    cat <<EOF
${CYAN}PlutoServer.sh${NC} ${PLUTO_VERSION} — build and manage the Pluto coordination server.

Usage:
  $(basename "$0") [COMMAND] [--force]

Commands:
  (none)            Build if needed and start in the foreground.
  --daemon          Build if needed and start in the background.
  --kill            Stop this instance (graceful stop, then SIGTERM to its node).
  --status          Show status, instance paths and release integrity.
  --stats           Runtime statistics (messages, locks, deadlocks, agents).
  --remote-console  Erlang shell attached to the running node.
  --console         Start the server with an interactive Erlang shell.
  --build           Compile and assemble the release (no start).
  --clean           Remove build artefacts.
  --version         Print the version.
  -h, --help        This help.

  --force           Start: stop an unresponsive node of this instance or a
                    stale epmd entry. Build/clean: allow while running.

Starting never stops a running server: it refuses and tells you why.

Environment:
  PLUTO_HOME           ${PLUTO_HOME}
  PLUTO_HOST / PLUTO_PORT / PLUTO_HTTP_PORT
                       override config/pluto_config.json. A TCP port other
                       than the config's runs a separate instance (own node
                       name, build, pid file and state).
  PLUTO_STATE_DIR      state root (default: the instance directory)
  PLUTO_START_TIMEOUT  seconds --daemon waits for the server (default 30)

This instance: ${NODE_NAME}, ${INSTANCE_DIR}
EOF
}

# ── Main ────────────────────────────────────────────────────────────────────

cmd=""
for arg in "$@"; do
    case "${arg}" in
        --force) FORCE=true ;;
        --daemon|--kill|--status|--stats|--build|--clean|--console|--remote-console|--version|-h|--help)
            [[ -z "${cmd}" ]] || { err "Only one command at a time (${cmd}, ${arg})."; exit 2; }
            cmd="${arg}" ;;
        *) err "Unknown option: ${arg}"; usage >&2; exit 2 ;;
    esac
done

case "${cmd}" in
    -h|--help)  usage; exit 0 ;;
    --version)  echo "Pluto ${PLUTO_VERSION}"; exit 0 ;;
esac

pluto_require_cmds python3
case "${cmd}" in
    --daemon)         cmd_start_daemon ;;
    --kill)           pluto_require_cmds lsof; cmd_kill ;;
    --status)         cmd_status ;;
    --stats)          cmd_stats ;;
    --build)          cmd_build ;;
    --clean)          cmd_clean ;;
    --console)        cmd_console ;;
    --remote-console) cmd_remote_console ;;
    "")               cmd_start_foreground ;;
esac
