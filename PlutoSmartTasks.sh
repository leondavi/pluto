#!/usr/bin/env bash
# ===========================================================================
# PlutoSmartTasks.sh — durable job packages over Pluto, for Claude Code and
# GitHub Copilot CLI. Run without arguments for a join link that agents
# install pst from; --help lists every option. Guide: docs/guide/pluto-smart-tasks.md
# ===========================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Everything goes to stderr: --export may be writing an archive to stdout.
PLUTO_LOG_TAG="smarttasks"
PLUTO_LOG_FD=2
# shellcheck source=src_sh/pluto_common.sh
. "${SCRIPT_DIR}/src_sh/pluto_common.sh"

ENTRY="${SCRIPT_DIR}/src_py/agent_smart_tasks/smart_tasks.py"
MCP_CONFIG_TOOL="${SCRIPT_DIR}/src_py/agent_smart_tasks/mcp_config.py"
PLUTO_ENTRY="${SCRIPT_DIR}/src_py/agent_mcp_friend/pluto_mcp_friend.py"
PY="${PLUTO_VENV}/bin/python"
VERSION="${PLUTO_VERSION}"
pluto_load_config

usage() {
    cat <<EOF
PlutoSmartTasks ${VERSION} — jobs with durable output, byte cursors and
server-side grep, as MCP tools.

Share a join link (also what running it without arguments does):
  $(basename "$0") --url [--url-duration 5m]   open a link for 15 min (or the
                                 given seconds/minutes: 300, 90s, 5m, 1h); any
                                 number of agents install pst from it with
                                 curl -sSL <link> | sh -s -- <name>
  $(basename "$0") --url-revoke [id]            close open links now; agents that
                                 joined keep working

Launch an agent with the tools ready:
  $(basename "$0") --wizard                     short wizard
  $(basename "$0") --agent-id <id> [options] [-- <args for the CLI>]
    --framework claude|copilot   agent CLI (default: claude)
    --with-pluto                 also load the Pluto coordination tools
    --allow-rename               launch even if the id is already connected
    --no-launch                  write the MCP config and print how to use it

Manage jobs:
  --manage                       interactive: view, grep, move, export, pause,
                                 resume, cancel (plain table without a terminal)
  --history [--agent X] [--state S] [--since 7d] [--json]
  --stats [--json]
  --export <job> [-o file]       portable .pjob (stdout when piped)
  --import <file|->              never runs anything
  --prune [--older-than 30d] [--yes]   delete finished jobs

Common: --host <ip>  --http-port <port>  --version  --help

Move a job to another machine:
  $(basename "$0") --export J-... | ssh host pluto/$(basename "$0") --import -
EOF
}

health() { pluto_health "${host}" "${port}"; }

ensure_server() {
    if ! health >/dev/null; then
        # PlutoServer.sh starts on the configured host/ports only.
        [[ "${host}" == "${PLUTO_CFG_HOST}" && "${port}" == "${PLUTO_CFG_HTTP_PORT}" ]] \
            || die "No Pluto server at ${host}:${port}, and that is not the configured ${PLUTO_CFG_HOST}:${PLUTO_CFG_HTTP_PORT} this script could start."
        info "Pluto is not running at ${host}:${port}; starting it ..."
        "${SCRIPT_DIR}/PlutoServer.sh" --daemon >&2 || die "Could not start Pluto."
        sleep 1
        health >/dev/null || die "Pluto did not come up at ${host}:${port}."
    fi
    # Never restart a server that other agents may be using.
    health | grep -q '"smarttasks"' || die \
        "The Pluto server at ${host}:${port} is too old for SmartTasks. Restart it on the current version once no agents depend on it."
}

agent_id_taken() { pluto_agent_id_taken "${host}" "${port}" "$1"; }

write_config() {
    local safe target
    safe=$(pluto_safe_name "${agent_id}")
    target="${PLUTO_MCP_DIR}/${safe}.smarttasks.json"
    local extra=()
    ${with_pluto} && extra=(--pluto-entry "${PLUTO_ENTRY}")
    python3 "${MCP_CONFIG_TOOL}" --out "${target}" --python "${PY}" \
        --entry "${ENTRY}" --agent-id "${agent_id}" --host "${host}" \
        --port "${port}" --framework "${framework}" ${extra[@]+"${extra[@]}"}
}

agent_id="" framework="" host="" port="" mode="" with_pluto=false
no_launch=false allow_rename=false
user_args=() cli_args=()

# No arguments: open a join link.
[[ $# -gt 0 ]] || set -- --url

while [[ $# -gt 0 ]]; do
    case "$1" in
        --wizard)   shift ;;
        --url)      mode=user; user_args+=("$1"); shift ;;
        --url-duration) need_arg "$@"; mode=user; user_args+=(--url "$1" "$2"); shift 2 ;;
        --url-revoke)
            mode=user; user_args+=("$1"); shift
            if [[ $# -gt 0 && "$1" != -* ]]; then user_args+=("$1"); shift; fi ;;
        --help|-h)  usage; exit 0 ;;
        --version)  echo "PlutoSmartTasks ${VERSION}"; exit 0 ;;
        --agent-id) need_arg "$@"; agent_id="$2"; shift 2 ;;
        --framework) need_arg "$@"; framework="$2"; shift 2 ;;
        --host)     need_arg "$@"; host="$2"; shift 2 ;;
        --http-port) need_arg "$@"; port="$2"; shift 2 ;;
        --with-pluto) with_pluto=true; shift ;;
        --no-launch) no_launch=true; shift ;;
        --allow-rename) allow_rename=true; shift ;;
        --manage|--history|--stats|--prune) mode=user; user_args+=("$1"); shift ;;
        --export|--import) need_arg "$@"; mode=user; user_args+=("$1" "$2"); shift 2 ;;
        -o|--output|--agent|--state|--since|--older-than)
            need_arg "$@"; user_args+=("$1" "$2"); shift 2 ;;
        --json|--yes) user_args+=("$1"); shift ;;
        --) shift; cli_args=("$@"); break ;;
        *)  usage >&2; die "Unknown option: $1" ;;
    esac
done

[[ -n "${host}" ]] || host="${PLUTO_HOST:-${PLUTO_CFG_HOST}}"
[[ -n "${port}" ]] || port="${PLUTO_HTTP_PORT:-${PLUTO_CFG_HTTP_PORT}}"
require_port --http-port "${port}"
[[ -z "${agent_id}" ]] || require_agent_id --agent-id "${agent_id}"

if [[ "${mode}" == "user" ]]; then
    ensure_server
    ensure_venv
    exec "${PY}" "${ENTRY}" --host "${host}" --http-port "${port}" "${user_args[@]}"
fi
[[ ${#user_args[@]} -eq 0 ]] || die "${user_args[0]} only works with a management option."

if [[ -z "${agent_id}" ]]; then
    [[ -t 0 ]] || { usage >&2; die "--agent-id is required without a terminal."; }
    info "PlutoSmartTasks ${VERSION} — by using Pluto you accept CONSENT.md."
    while ! valid_agent_id "${agent_id}"; do read -rp "  Agent ID (A-Z a-z 0-9 . _ - / : @): " agent_id; done
    if [[ -z "${framework}" ]]; then
        read -rp "  Agent CLI (claude/copilot) [claude]: " framework
    fi
fi
framework="${framework:-claude}"
case "${framework}" in
    claude)  flag=(--mcp-config) ; prefix="" ;;
    copilot) flag=(--additional-mcp-config) ; prefix="@" ;;
    *) die "--framework must be claude or copilot." ;;
esac

ensure_server
ensure_venv
if agent_id_taken "${agent_id}" && ! ${allow_rename}; then
    die "Agent ID '${agent_id}' is already connected. Pick another, or pass --allow-rename."
fi

config="$(write_config)"
info "MCP config: ${config}"
cmd=("${framework}" "${flag[@]}" "${prefix}${config}")
if ${no_launch}; then
    printf '%s\n' "${cmd[*]}"
    exit 0
fi
command -v "${framework}" >/dev/null || die "${framework} is not in PATH (use --no-launch)."
export PST_AGENT="${agent_id}" PST_HOST="${host}" PST_PORT="${port}"
export PATH="${SCRIPT_DIR}/bin:${PATH}"
if (( ${#cli_args[@]} > 0 )); then cmd+=("${cli_args[@]}"); fi
exec "${cmd[@]}"
