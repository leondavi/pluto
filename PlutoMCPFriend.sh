#!/usr/bin/env bash
# ===========================================================================
# PlutoMCPFriend.sh — Guided launcher for the Pluto MCP adapter.
#
# Registers an MCP server adapter with an agent CLI that exposes Pluto
# operations (send / lock / task / ...) as native tool calls. No PTY, no
# curl, no copy-pasted tokens. Supported CLIs (--client):
#
#   claude   Claude Code     --mcp-config <file>, role via --append-system-prompt
#   copilot  GitHub Copilot  --additional-mcp-config @<file>, role via -i
#   gemini   Gemini CLI      session-scoped settings file, role via -i
#
# Nothing in the user's global CLI configuration is modified.
#
#   ./PlutoMCPFriend.sh                                   # guided wizard
#   ./PlutoMCPFriend.sh --agent-id coder-1 --role specialist
#
# See ./PlutoMCPFriend.sh --help for the full option list.
# ===========================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUTO_LOG_TAG="pluto-mcp"
# shellcheck source=src_sh/pluto_common.sh
. "${SCRIPT_DIR}/src_sh/pluto_common.sh"

PY_ENTRY="${SCRIPT_DIR}/src_py/agent_mcp_friend/pluto_mcp_friend.py"
VENV_PY="${PLUTO_VENV}/bin/python"
DEFAULT_WAIT_TIMEOUT_S="60"
DEFAULT_SNAPSHOT_DIR="${PLUTO_HOME}/snapshots"
CLIENTS="claude copilot gemini"
pluto_load_config

# ── Help ────────────────────────────────────────────────────────────────────

show_help() {
    cat <<EOF
PlutoMCPFriend ${PLUTO_VERSION} — Pluto coordination over MCP for Claude Code,
GitHub Copilot CLI and Gemini CLI.

Usage:
  $(basename "$0")                                  # guided wizard
  $(basename "$0") --agent-id <name> [options]      # expert mode

What it does:
  Writes a private MCP config for this agent and starts the agent CLI with
  it, so Pluto operations (messages, locks, tasks) become native tool calls.
  The adapter holds your session token, auto-renews lock TTLs, and surfaces
  inbox messages on every tool result.

Options:
  --agent-id <name>       Agent identity (1-64 of A-Z a-z 0-9 . _ - / : @).
                          Omit it in a terminal to run the wizard.
  --client <cli>          claude | copilot | gemini (default: claude).
  --role <name|path>      Role from library/roles/<name>.md, or a path to a
                          .md file, applied on the first turn.
  --host <ip>             Pluto host (default: config, ${PLUTO_DEFAULT_HOST}).
  --http-port <port>      Pluto HTTP port (default: config, ${PLUTO_DEFAULT_HTTP_PORT}).
  --ttl-ms <ms>           Session TTL in ms (default: 600000).
  --wait-timeout-s <sec>  pluto_wait_for_messages block per call (default: ${DEFAULT_WAIT_TIMEOUT_S};
                          keep <= 120 so the watcher never trips a stream watchdog).
  --log-level <lvl>       DEBUG | INFO | WARNING | ERROR (default: WARNING).
  --no-launch             Write the private config, print how to use it, exit.
  --project-config        Write the project config instead (claude: the repo's
                          .mcp.json; gemini: ./.gemini/settings.json). Every
                          session started there then joins Pluto as this agent.
  --no-wizard             Never prompt; require --agent-id.
  --allow-rename          Launch even if --agent-id is already connected (you
                          get "<id>-<suffix>" and messages to <id> go to the
                          other session). Default: refuse.
  --skip-input            Skip the "Press Enter" prompts in the wizard.
  --restore <path>        Apply a saved .plut snapshot after registering. Its
                          agent_id is authoritative.
  --resume                Restore the latest <agent-id>.plut from --snapshot-dir.
  --snapshot-dir <dir>    Snapshot directory (default: ${DEFAULT_SNAPSHOT_DIR}).
  --no-auto-snapshot      Disable the background snapshot loop.
  --auto-snapshot-interval <s>
                          Auto-snapshot every N seconds (default: 7200).
  --clean-snapshots       Delete .plut + recovery files in --snapshot-dir, exit.
  --version, --help
  -- <args...>            Passed to the agent CLI verbatim.

Files: per-agent configs in ${PLUTO_MCP_DIR}, Python venv in ${PLUTO_VENV}.

Examples:
  $(basename "$0") --agent-id coder-1 --role specialist
  $(basename "$0") --agent-id rev-1 --client copilot --role reviewer
  $(basename "$0") --agent-id qa-1 --client gemini --role qa
  $(basename "$0") --agent-id worker-1 --no-launch
EOF
}

show_banner() {
    cat <<BANNER

    +---------------------------------------------------+
    |   PlutoMCPFriend  ${PLUTO_VERSION}
    |   Pluto coordination via MCP tools                |
    +---------------------------------------------------+
BANNER
}

show_what_it_is() {
    cat <<EOF

  ${BOLD}What is PlutoMCPFriend?${NC}
  An MCP adapter for the Pluto coordination server. Inside the agent CLI
  it adds tools such as ${CYAN}pluto_send${NC}, ${CYAN}pluto_broadcast${NC}, ${CYAN}pluto_recv${NC},
  ${CYAN}pluto_lock_acquire${NC}/${CYAN}release${NC}, ${CYAN}pluto_task_assign${NC}/${CYAN}update${NC} and
  ${CYAN}pluto_list_agents${NC}. Inbound messages ride along on every tool result
  under ${CYAN}_pluto_inbox${NC}. Reference: docs/guide/pluto-mcp-friend.md

EOF
}

show_disclaimer() {
    cat <<EOF
  ${YELLOW}DISCLAIMER${NC}
  Pluto is provided ${BOLD}as-is${NC} for research and development purposes only,
  with no warranty of any kind. You are responsible for any harm, data loss,
  or unintended actions taken by AI agents you coordinate via Pluto. Use
  only in environments you control.

EOF
}

# ── Pluto server ────────────────────────────────────────────────────────────

check_pluto_reachable() {
    local host="$1" port="$2"
    info "Checking Pluto server at ${BOLD}${host}:${port}${NC} ..."
    if pluto_health "${host}" "${port}" >/dev/null; then
        ok "Pluto v$(pluto_server_version "${host}" "${port}") is ${GREEN}ONLINE${NC}"
        return 0
    fi
    warn "Pluto server is ${YELLOW}OFFLINE${NC} at ${host}:${port}"
    if [[ "${host}" == "${PLUTO_CFG_HOST}" && "${port}" != "${PLUTO_CFG_HTTP_PORT}" ]] \
        && pluto_health "${host}" "${PLUTO_CFG_HTTP_PORT}" >/dev/null; then
        warn "A Pluto server answers on the configured HTTP port ${PLUTO_CFG_HTTP_PORT}; did you mean --http-port ${PLUTO_CFG_HTTP_PORT}?"
    fi
    return 1
}

# PlutoServer.sh starts on the configured host/ports only, so offer to
# start it only when that is where this agent is pointed.
can_autostart() {
    [[ "$1" == "${PLUTO_CFG_HOST}" && "$2" == "${PLUTO_CFG_HTTP_PORT}" ]] \
        && [[ -x "${SCRIPT_DIR}/PlutoServer.sh" ]]
}

start_server() {
    info "Starting the Pluto server (./PlutoServer.sh --daemon) ..."
    if ! "${SCRIPT_DIR}/PlutoServer.sh" --daemon; then
        err "Failed to start the Pluto server."
        return 1
    fi
}

SERVER_LATER_MSG="Continuing. The pluto_* tools start working once the server is up; the adapter keeps retrying registration in the background (no /mcp needed)."

offer_to_start_server() {
    local host="$1" port="$2" ans
    if ! can_autostart "${host}" "${port}"; then
        warn "Not offering to start a server: ${host}:${port} is not the configured ${PLUTO_CFG_HOST}:${PLUTO_CFG_HTTP_PORT}."
        return 1
    fi
    [[ -t 0 ]] || return 1
    read -rp "  Start the Pluto server in the background now? [Y/n] " ans < /dev/tty
    case "$(printf '%s' "${ans:-y}" | tr '[:upper:]' '[:lower:]')" in
        y|yes) start_server ;;
        *) return 1 ;;
    esac
}

explain_taken_id() {
    warn "Agent ID ${BOLD}$1${NC} is already connected to this Pluto server."
    cat >&2 <<EOF
  ${DIM}If you continue with this name, the server registers this session as
  $1-<suffix>, and messages other agents send to '$1' reach the OTHER
  session, not this one. If that is a stale window of yours, close it first.${NC}

EOF
}

# ── Config files ────────────────────────────────────────────────────────────

# System settings file that a session-scoped Gemini settings file replaces
# (its content is carried over so admin settings still apply).
gemini_system_settings() {
    if [[ -n "${GEMINI_CLI_SYSTEM_SETTINGS_PATH:-}" ]]; then
        echo "${GEMINI_CLI_SYSTEM_SETTINGS_PATH}"
    elif [[ "$(uname -s)" == "Darwin" ]]; then
        echo "/Library/Application Support/GeminiCli/settings.json"
    else
        echo "/etc/gemini-cli/settings.json"
    fi
}

# config_path <agent_id> <client> <private|project>
config_path() {
    if [[ "$3" == "project" ]]; then
        case "$2" in
            claude) echo "${SCRIPT_DIR}/.mcp.json" ;;
            gemini) echo "${PWD}/.gemini/settings.json" ;;
        esac
        return 0
    fi
    echo "${PLUTO_MCP_DIR}/$(pluto_safe_name "$1").$2.json"
}

# write_client_config <target> <client> <private|project> <adapter args...>
# Project files are merged (other servers kept); private files are ours.
write_client_config() {
    local target="$1" client="$2" mode="$3"; shift 3
    local sys_settings=""
    [[ "${client}" == "gemini" && "${mode}" == "private" ]] && sys_settings=$(gemini_system_settings)
    mkdir -p "$(dirname "${target}")"
    "${VENV_PY}" - "${target}" "${client}" "${mode}" "${VENV_PY}" "${sys_settings}" "$@" <<'PYEOF'
import json, os, sys
target, client, mode, py, sys_settings = sys.argv[1:6]
args = sys.argv[6:]

def load(path):
    try:
        with open(path) as f:
            data = json.load(f)
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}

data = load(target) if mode == "project" else load(sys_settings) if sys_settings else {}
env = {"PLUTO_MCP_CLIENT": client}
if client == "claude":
    # Re-inject Claude's inbox socket for push wakeups in case the host
    # sanitizes the child env; ${VAR:-} expands to "" when it is unset.
    for key in ("CLAUDE_CODE_MESSAGING_SOCKET", "CLAUDE_CODE_MESSAGING_TOKEN"):
        env[key] = "${%s:-}" % key
server = {"command": py, "args": args, "env": env}
if client == "copilot":
    server.update(type="local", tools=["*"])
servers = data.get("mcpServers") or {}
servers["pluto"] = server
data["mcpServers"] = servers
fd = os.open(target, os.O_CREAT | os.O_WRONLY | os.O_TRUNC, 0o600)
with os.fdopen(fd, "w") as f:
    json.dump(data, f, indent=2)
    f.write("\n")
print(target)
PYEOF
}

# Repair the repo .mcp.json: entries still pointing at the removed
# /tmp/pluto/.venv get the current venv; with $1=drop, a 'pluto' entry for
# this repo's adapter is removed (it made every claude session in the repo
# join Pluto as one agent). Prints one line per change.
repair_project_mcp() {
    local target="${SCRIPT_DIR}/.mcp.json"
    [[ -f "${target}" ]] || return 0
    "${VENV_PY}" - "${target}" "${PY_ENTRY}" "${PLUTO_LEGACY_DIR}/.venv/" \
        "${PLUTO_VENV}/" "$1" <<'PYEOF'
import json, os, sys
target, entry, legacy, venv, mode = sys.argv[1:]
legacies = (legacy, "/private" + legacy)
try:
    with open(target) as f:
        data = json.load(f) or {}
    servers = data.get("mcpServers") or {}
except Exception:
    sys.exit(0)                      # not ours to repair
changed = []
for name, srv in list(servers.items()):
    if not isinstance(srv, dict):
        continue
    if mode == "drop" and name == "pluto" and entry in (srv.get("args") or []):
        del servers[name]
        changed.append(f"removed the 'pluto' entry from {target}")
        continue
    cmd = srv.get("command") or ""
    for old in legacies:
        if cmd.startswith(old):
            srv["command"] = venv + cmd[len(old):]
            changed.append(f"{target}: '{name}' now uses {srv['command']}")
if not changed:
    sys.exit(0)
if not servers and set(data) <= {"mcpServers"}:
    os.remove(target)
else:
    data["mcpServers"] = servers
    with open(target, "w") as f:
        json.dump(data, f, indent=2)
        f.write("\n")
print("\n".join(changed))
PYEOF
}

# Global CLI configs are never edited; point out stale venv paths instead.
warn_global_legacy() {
    local f
    for f in "${HOME}/.claude.json" "${HOME}/.copilot/mcp-config.json" "${HOME}/.gemini/settings.json"; do
        [[ -f "${f}" ]] && grep -q "${PLUTO_LEGACY_DIR}/.venv/" "${f}" 2>/dev/null || continue
        warn "${f} references ${PLUTO_LEGACY_DIR}/.venv, which no longer exists."
        warn "  Change that command to ${VENV_PY} (this launcher does not edit global configs)."
    done
}

# ── Role prompt ─────────────────────────────────────────────────────────────

# build_role_prompt <role_file> <agent_id> <host> <port> <wait_s>
build_role_prompt() {
    "${VENV_PY}" - "$@" "${SCRIPT_DIR}" <<'PYEOF'
import os, sys
role_file, agent_id, host, port, wait_s, root = sys.argv[1:]
sys.path.insert(0, os.path.join(root, "src_py"))
from agent_mcp_friend.prompts import build_role_prompt_body
print(build_role_prompt_body(
    os.path.basename(role_file)[:-3], roles_dir=os.path.dirname(role_file),
    host=host, http_port=int(port), agent_id=agent_id, wait_timeout_s=int(wait_s),
))
PYEOF
}

# ── Wizard ──────────────────────────────────────────────────────────────────

installed_clients() {
    local c
    for c in ${CLIENTS}; do command -v "${c}" >/dev/null 2>&1 && echo "${c}"; done
    return 0
}

wizard_intro() {
    show_banner
    show_what_it_is
    show_disclaimer
    [[ "${SCRIPT_DIR}" != "${PWD}" ]] && info "Pluto install dir: ${BOLD}${SCRIPT_DIR}${NC}"
    cat <<EOF
  ${BOLD}This wizard will:${NC}
    1. Check the Pluto server (and offer to start it)
    2. Ask for an agent ID
    3. Ask for a role (optional)
    4. Pick the agent CLI, then write the MCP config and launch it

EOF
    [[ "$1" == "skip" ]] || read -rp "  Press Enter to begin (Ctrl-C to abort) ... " _ < /dev/tty
}

wizard_step_server() {
    section "Step 1/4 - Pluto server"
    check_pluto_reachable "$1" "$2" && return 0
    offer_to_start_server "$1" "$2" && check_pluto_reachable "$1" "$2" && return 0
    warn "${SERVER_LATER_MSG}"
}

# Sets agent_id (and allow_rename) in the caller's scope.
wizard_step_agent_id() {
    local host="$1" port="$2" id ans
    section "Step 2/4 - Agent ID"
    echo "  Other agents address you by this name, e.g. ${CYAN}coder-1${NC}, ${CYAN}reviewer-2${NC}."
    echo "  Allowed: 1-64 of A-Z a-z 0-9 . _ - / : @"
    echo ""
    while :; do
        read -rp "  Agent ID: " id < /dev/tty
        if ! valid_agent_id "${id}"; then
            warn "'${id}' is not a valid agent ID."
            continue
        fi
        if pluto_agent_id_taken "${host}" "${port}" "${id}"; then
            explain_taken_id "${id}"
            read -rp "  [1] choose another name   [2] continue; the server renames me to ${id}-<suffix>   [1]: " ans < /dev/tty
            [[ "${ans}" == "2" ]] || continue
            allow_rename=true
            warn "Continuing; check pluto_session for the id the server assigned."
        fi
        agent_id="${id}"
        return 0
    done
}

# Sets role_file (empty for none) in the caller's scope.
wizard_step_role() {
    section "Step 3/4 - Role"
    local roles=() r i=1 ans
    while IFS= read -r r; do roles+=("${r}"); done < <(pluto_list_roles)
    if (( ${#roles[@]} == 0 )); then
        info "No roles found in ${PLUTO_ROLES_DIR}."
        return 0
    fi
    for r in "${roles[@]}"; do
        printf '    %2d. %s\n' "${i}" "${r}"
        i=$((i + 1))
    done
    echo "  ${DIM}A role is applied on the first turn; you can switch later via /pluto-role-<name>.${NC}"
    while :; do
        read -rp "  Role number (Enter for none): " ans < /dev/tty
        [[ -z "${ans}" ]] && return 0
        if is_uint "${ans}" && (( ans >= 1 && ans <= ${#roles[@]} )); then
            role_file=$(pluto_resolve_role "${roles[$((ans - 1))]}")
            return 0
        fi
        warn "Pick 1-${#roles[@]}, or press Enter for none."
    done
}

# Sets client in the caller's scope; returns 1 when no CLI is installed.
wizard_step_client() {
    section "Step 4/4 - Agent CLI"
    local found=() c i=1 ans
    while IFS= read -r c; do found+=("${c}"); done < <(installed_clients)
    if (( ${#found[@]} == 0 )); then
        warn "None of ${CLIENTS} is on PATH. Install one, or use --no-launch."
        return 1
    fi
    if (( ${#found[@]} == 1 )); then
        client="${found[0]}"
        ok "Using ${client} ($(command -v "${client}"))"
        return 0
    fi
    for c in "${found[@]}"; do
        printf '    %d. %s  %s\n' "${i}" "${c}" "${DIM}$(command -v "${c}")${NC}"
        i=$((i + 1))
    done
    while :; do
        read -rp "  Agent CLI number [1]: " ans < /dev/tty
        ans="${ans:-1}"
        if is_uint "${ans}" && (( ans >= 1 && ans <= ${#found[@]} )); then
            client="${found[$((ans - 1))]}"
            return 0
        fi
    done
}

# ── Launch ──────────────────────────────────────────────────────────────────

# Print how to start the CLI with this config (for --no-launch).
print_usage_line() {
    local client="$1" cfg="$2" mode="$3"
    if [[ "${mode}" == "project" ]]; then
        local dir="${SCRIPT_DIR}"
        [[ "${client}" == "gemini" ]] && dir="${PWD}"
        echo "    Start ${CYAN}${client}${NC} from ${dir}; it loads ${cfg}."
        warn "Every ${client} session started there joins Pluto as this agent; a second one gets a renamed id and misses messages."
        return 0
    fi
    case "${client}" in
        claude)  echo "    ${CYAN}claude --mcp-config ${cfg}${NC}" ;;
        copilot) echo "    ${CYAN}copilot --additional-mcp-config @${cfg}${NC}" ;;
        gemini)  echo "    ${CYAN}GEMINI_CLI_SYSTEM_SETTINGS_PATH=${cfg} gemini${NC}" ;;
    esac
}

print_post_launch_tips() {
    local client="$1" agent_id="$2" host="$3" port="$4" wait_s="$5" r
    cat <<EOF

  ${BOLD}${GREEN}Setup complete.${NC}  Launching ${BOLD}${client}${NC} as ${BOLD}${agent_id}${NC} ...

  ${BOLD}MCP prompts${NC} ${DIM}(slash commands where the CLI supports them)${NC}
    ${DIM}/pluto-check${NC}   drain the inbox now      ${DIM}/pluto-status${NC}  id, peers, locks
    ${DIM}/pluto-watch${NC}   start an inbox watcher   ${DIM}/pluto-protocol${NC}, ${DIM}/pluto-guide${NC}
EOF
    printf '    %s' "${DIM}Roles:${NC}"
    while IFS= read -r r; do printf ' %s' "${DIM}/pluto-role-${r}${NC}"; done < <(pluto_list_roles)
    cat <<EOF

  ${BOLD}Resources${NC}  ${DIM}@pluto://inbox  @pluto://locks  @pluto://agents  @pluto://server${NC}
  ${DIM}Watcher block: ${wait_s}s (--wait-timeout-s).${NC}

  ${BOLD}Smoke test${NC} ${DIM}(from another terminal)${NC}
    curl -X POST http://${host}:${port}/messages/send -H 'Content-Type: application/json' \\
      -d '{"to":"${agent_id}","payload":{"type":"hello","text":"Welcome!"}}'

EOF
}

ROLE_FIRST_TURN="Adopt the following Pluto role for the rest of this session."

# launch_client <client> <config> <role prompt> [extra args...]
launch_client() {
    local client="$1" cfg="$2" prompt="$3"; shift 3
    local cmd=()
    case "${client}" in
        claude)
            cmd=(claude --mcp-config "${cfg}")
            [[ -n "${prompt}" ]] && cmd+=(--append-system-prompt "${prompt}") ;;
        copilot)
            cmd=(copilot --additional-mcp-config "@${cfg}")
            [[ -n "${prompt}" ]] && cmd+=(-i "${ROLE_FIRST_TURN}"$'\n\n'"${prompt}") ;;
        gemini)
            # Session-scoped: replaces the system settings file for this
            # process only (its content was merged into ${cfg}).
            export GEMINI_CLI_SYSTEM_SETTINGS_PATH="${cfg}"
            cmd=(gemini)
            [[ -n "${prompt}" ]] && cmd+=(-i "${ROLE_FIRST_TURN}"$'\n\n'"${prompt}") ;;
    esac
    export PLUTO_MCP_CLIENT="${client}"
    if (( $# > 0 )); then cmd+=("$@"); fi
    exec "${cmd[@]}"
}

# ── Main ────────────────────────────────────────────────────────────────────

main() {
    local agent_id="" role_arg="" role_file="" client="" host="" http_port=""
    local ttl_ms="600000" wait_timeout_s="${DEFAULT_WAIT_TIMEOUT_S}" log_level="WARNING"
    local no_launch=false project_config=false no_wizard=false allow_rename=false
    local restore_path="" resume=false snapshot_dir="" no_auto_snapshot=false
    local auto_snapshot_interval="" clean_snapshots=false skip_input=false
    local extra_cmd=()

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --help|-h) show_help; exit 0 ;;
            --version) echo "PlutoMCPFriend ${PLUTO_VERSION}"; exit 0 ;;
            --agent-id) need_arg "$@"; agent_id="$2"; shift 2 ;;
            --role) need_arg "$@"; role_arg="$2"; shift 2 ;;
            --client|--framework) need_arg "$@"; client="$2"; shift 2 ;;
            --host) need_arg "$@"; host="$2"; shift 2 ;;
            --http-port) need_arg "$@"; http_port="$2"; shift 2 ;;
            --ttl-ms) need_arg "$@"; ttl_ms="$2"; shift 2 ;;
            --wait-timeout-s) need_arg "$@"; wait_timeout_s="$2"; shift 2 ;;
            --log-level) need_arg "$@"; log_level="$2"; shift 2 ;;
            --restore) need_arg "$@"; restore_path="$2"; shift 2 ;;
            --snapshot-dir) need_arg "$@"; snapshot_dir="$2"; shift 2 ;;
            --auto-snapshot-interval) need_arg "$@"; auto_snapshot_interval="$2"; shift 2 ;;
            --no-launch) no_launch=true; shift ;;
            --project-config) project_config=true; shift ;;
            --no-wizard) no_wizard=true; shift ;;
            --allow-rename) allow_rename=true; shift ;;
            --resume) resume=true; shift ;;
            --no-auto-snapshot) no_auto_snapshot=true; shift ;;
            --clean-snapshots) clean_snapshots=true; shift ;;
            --skip-input) skip_input=true; shift ;;
            --) shift; extra_cmd=("$@"); break ;;
            *) err "Unknown option: $1 (see --help)"; exit 2 ;;
        esac
    done

    # ── Validate everything before touching any file ────────────────────────
    [[ -z "${agent_id}" ]] || require_agent_id --agent-id "${agent_id}"
    [[ -z "${http_port}" ]] || require_port --http-port "${http_port}"
    require_uint --ttl-ms "${ttl_ms}" 1000
    require_uint --wait-timeout-s "${wait_timeout_s}" 1
    [[ -z "${auto_snapshot_interval}" ]] || require_uint --auto-snapshot-interval "${auto_snapshot_interval}" 1
    log_level=$(require_log_level --log-level "${log_level}")
    if [[ -n "${client}" && " ${CLIENTS} " != *" ${client} "* ]]; then
        err "--client must be one of: ${CLIENTS} (got '${client}')."; exit 2
    fi
    if [[ -n "${role_arg}" ]]; then
        role_file=$(require_role --role "${role_arg}")
        [[ "${role_file}" == *.md ]] || { err "--role: ${role_file} is not a .md file."; exit 2; }
    fi
    if ${project_config} && [[ "${client}" == "copilot" ]]; then
        err "--project-config is not available for copilot; use the default private config."; exit 2
    fi
    snapshot_dir="${snapshot_dir:-${DEFAULT_SNAPSHOT_DIR}}"
    host="${host:-${PLUTO_HOST:-${PLUTO_CFG_HOST}}}"
    http_port="${http_port:-${PLUTO_HTTP_PORT:-${PLUTO_CFG_HTTP_PORT}}}"

    if ${clean_snapshots}; then
        ensure_venv
        local cs_args=(--clean-snapshots --snapshot-dir "${snapshot_dir}")
        [[ -n "${agent_id}" ]] && cs_args+=(--agent-id "${agent_id}")
        exec "${VENV_PY}" "${PY_ENTRY}" "${cs_args[@]}"
    fi

    # --resume: newest snapshot for this agent; old /tmp/pluto location too.
    if ${resume} && [[ -z "${restore_path}" ]]; then
        local d found=()
        for d in "${snapshot_dir}" "${PLUTO_LEGACY_DIR}/snapshots"; do
            if [[ -n "${agent_id}" ]]; then
                [[ -f "${d}/${agent_id}.plut" ]] && { restore_path="${d}/${agent_id}.plut"; break; }
            elif [[ -d "${d}" ]]; then
                while IFS= read -r f; do found+=("${f}"); done \
                    < <(find "${d}" -maxdepth 1 -type f -name '*.plut' 2>/dev/null)
                (( ${#found[@]} > 0 )) && break
            fi
        done
        if [[ -z "${agent_id}" ]] && (( ${#found[@]} == 1 )); then
            restore_path="${found[0]}"
        elif [[ -z "${agent_id}" ]] && (( ${#found[@]} > 1 )); then
            warn "--resume: several snapshots in ${d}; pass --agent-id to pick one."
        fi
        if [[ -n "${restore_path}" ]]; then
            info "--resume: using ${restore_path}. Re-pick your role after launch (/pluto-role-<name>)."
        else
            warn "--resume: no snapshot found; starting fresh."
        fi
    fi

    # --restore: the .plut file is authoritative for the agent id.
    if [[ -n "${restore_path}" ]]; then
        [[ -f "${restore_path}" ]] || die "--restore: file not found: ${restore_path}"
        local plut_id
        plut_id=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("agent_id",""))' \
            "${restore_path}" 2>/dev/null || true)
        [[ -n "${plut_id}" ]] || die "--restore: ${restore_path} has no agent_id; not a .plut snapshot."
        if [[ -z "${agent_id}" ]]; then
            agent_id="${plut_id}"
            info "Using agent_id from snapshot: ${agent_id}"
        elif [[ "${agent_id}" != "${plut_id}" ]]; then
            die "--agent-id ${agent_id} does not match the snapshot's agent_id ${plut_id}."
        fi
    fi

    ensure_venv

    # ── Interactive wizard, or expert mode ──────────────────────────────────
    if [[ -z "${agent_id}" ]]; then
        ${no_wizard} && { err "--agent-id is required with --no-wizard."; exit 2; }
        [[ -t 0 ]] || { err "--agent-id is required when stdin is not a terminal."; exit 2; }
        local skip=""
        ${skip_input} && skip="skip"
        wizard_intro "${skip}"
        wizard_step_server "${host}" "${http_port}"
        wizard_step_agent_id "${host}" "${http_port}"
        [[ -n "${role_file}" ]] || wizard_step_role
        if [[ -z "${client}" ]] && ! ${no_launch}; then
            wizard_step_client || no_launch=true
        fi
        cat <<EOF

  ${BOLD}Summary${NC}
    Agent ID   : ${CYAN}${agent_id}${NC}
    Pluto      : ${host}:${http_port}
    Agent CLI  : ${client:-claude}$(${no_launch} && echo " (config only)")
    Role       : ${role_file:-none; pick later via /pluto-role-<name>}
    MCP config : $(config_path "${agent_id}" "${client:-claude}" "$(${project_config} && echo project || echo private)")

EOF
        [[ -n "${skip}" ]] || read -rp "  Press Enter to continue (Ctrl-C to abort) ... " _ < /dev/tty
    else
        show_banner
        info "Agent ID:   ${BOLD}${agent_id}${NC}"
        info "Pluto:      ${host}:${http_port}"
        [[ -n "${role_file}" ]] && info "Role:       ${role_file}"
        if ! ${no_launch}; then
            if ! check_pluto_reachable "${host}" "${http_port}"; then
                if can_autostart "${host}" "${http_port}" && start_server \
                    && check_pluto_reachable "${host}" "${http_port}"; then
                    :
                else
                    warn "${SERVER_LATER_MSG}"
                fi
            fi
            if pluto_agent_id_taken "${host}" "${http_port}" "${agent_id}"; then
                explain_taken_id "${agent_id}"
                ${allow_rename} || die "Refusing to launch with a taken agent ID. Pick another --agent-id, or pass --allow-rename."
                warn "--allow-rename given: continuing; check pluto_session for the real id."
            fi
        fi
    fi
    client="${client:-claude}"

    # Build the role prompt now so a broken role fails before launch.
    local role_prompt=""
    if [[ -n "${role_file}" ]]; then
        role_prompt=$(build_role_prompt "${role_file}" "${agent_id}" "${host}" \
            "${http_port}" "${wait_timeout_s}") || die "Could not build the role prompt from ${role_file}."
    fi

    # ── Write the config ────────────────────────────────────────────────────
    local mode=private changes cfg
    ${project_config} && mode=project
    if [[ "${mode}" == "private" ]]; then
        changes=$(repair_project_mcp drop)
    else
        changes=$(repair_project_mcp keep)
    fi
    [[ -n "${changes}" ]] && while IFS= read -r line; do info "Repaired ${line}"; done <<< "${changes}"
    warn_global_legacy

    local adapter_args=("${PY_ENTRY}" --agent-id "${agent_id}" --host "${host}"
        --http-port "${http_port}" --ttl-ms "${ttl_ms}" --wait-timeout-s "${wait_timeout_s}"
        --log-level "${log_level}" --snapshot-dir "${snapshot_dir}")
    [[ -n "${restore_path}" ]] && adapter_args+=(--restore "${restore_path}")
    ${no_auto_snapshot} && adapter_args+=(--no-auto-snapshot)
    [[ -n "${auto_snapshot_interval}" ]] && adapter_args+=(--auto-snapshot-interval "${auto_snapshot_interval}")
    cfg=$(write_client_config "$(config_path "${agent_id}" "${client}" "${mode}")" \
        "${client}" "${mode}" "${adapter_args[@]}")
    ok "Wrote MCP config: ${cfg}"

    if ${no_launch}; then
        echo ""
        echo "  ${BOLD}Use it with ${client}:${NC}"
        print_usage_line "${client}" "${cfg}" "${mode}"
        [[ -n "${role_file}" ]] && echo "  ${DIM}Role: apply it after start with /pluto-role-$(basename "${role_file}" .md).${NC}"
        echo ""
        exit 0
    fi
    command -v "${client}" >/dev/null 2>&1 || die "${client} not found in PATH. Install it, or re-run with --no-launch."

    if [[ -z "${role_file}" ]] && [[ -t 0 ]] && ! ${skip_input}; then
        info "No role: pick one after launch via /pluto-role-<name>."
    fi
    print_post_launch_tips "${client}" "${agent_id}" "${host}" "${http_port}" "${wait_timeout_s}"
    echo "  ${YELLOW}If Pluto restarts during this session:${NC} ${DIM}run /mcp (claude) or relaunch with${NC}"
    echo "    ${CYAN}./PlutoMCPFriend.sh --agent-id ${agent_id} --client ${client} --resume${NC}"
    echo ""
    if (( ${#extra_cmd[@]} > 0 )); then
        launch_client "${client}" "${cfg}" "${role_prompt}" "${extra_cmd[@]}"
    else
        launch_client "${client}" "${cfg}" "${role_prompt}"
    fi
}

main "$@"
