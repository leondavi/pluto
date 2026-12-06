#!/usr/bin/env bash
# ===========================================================================
# PlutoAgentFriend.sh — Launch an AI agent with Pluto coordination.
#
# Wraps an agent CLI (Claude, Copilot, Aider, etc.) with a PTY-based I/O
# proxy that monitors the agent's output and injects Pluto messages when
# the agent is idle.
#
# Usage:
#   ./PlutoAgentFriend.sh --agent-id <name> [--framework <name>] [options] [-- cmd...]
#   ./PlutoAgentFriend.sh --help
# ===========================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUTO_LOG_TAG="pluto-friend"
# shellcheck source=src_sh/pluto_common.sh
. "${SCRIPT_DIR}/src_sh/pluto_common.sh"

WRAP_SCRIPT="${SCRIPT_DIR}/src_py/agent_friend/pluto_agent_friend.py"
KNOWN_FRAMEWORKS="claude copilot codex gemini aider cursor"
DEFAULT_SNAPSHOT_DIR="${PLUTO_HOME}/snapshots"
pluto_load_config

show_disclaimer() {
    cat <<EOF
  ${YELLOW}DISCLAIMER${NC}
  Pluto is provided ${BOLD}as-is${NC} for research and development purposes only,
  with no warranty of any kind. The maintainers take no responsibility for
  its use. ${BOLD}You are solely responsible${NC} for any harm, damage, data loss,
  or security incident caused by your use of Pluto, including consenting to
  automated injections, exposing the message bus to untrusted networks, or
  coordinating agents that take destructive actions. Use only in
  environments you control.

EOF
}

show_banner() {
    cat <<EOF

    +-----------------------------------------------+
    |   PlutoAgentFriend  ${PLUTO_VERSION}
    |   AI agent + Pluto coordination wrapper       |
    +-----------------------------------------------+

EOF
    show_disclaimer
    [[ "${SCRIPT_DIR}" == "${PWD}" ]] || info "Pluto install dir: ${BOLD}${SCRIPT_DIR}${NC}"
}

show_help() {
    cat <<EOF
PlutoAgentFriend ${PLUTO_VERSION} — launch AI agents with Pluto coordination.

USAGE
    ./PlutoAgentFriend.sh --agent-id <name> [OPTIONS] [-- command...]

OPTIONS
    --agent-id <name>       Agent ID for Pluto registration (e.g. coder-1)
    --framework <name>      claude, copilot, codex, gemini, aider, cursor (default: scan PATH)
    --model <name>          Model flag forwarded to the agent CLI
    --mode <mode>           auto (default) | confirm | manual
    --host <ip>             Pluto host (default: config, ${PLUTO_DEFAULT_HOST})
    --http-port <port>      Pluto HTTP port (default: config, ${PLUTO_DEFAULT_HTTP_PORT})
    --ready-pattern <regex> Regex matching the agent's "ready for input" prompt
    --silence-timeout <sec> Seconds of silence = agent idle (default: 3.0)
    --poll-timeout <sec>    Pluto long-poll timeout (default: 15)
    --guide <path>          Skill guide to inject on startup
                            (default: agent_friend_guide.md)
    --no-guide              Disable guide injection
    --guide-startup-delay <s> --guide-ready-grace <s> --guide-max-wait <s>
    --guide-retries <n>     --guide-retry-delay <s>
                            Guide delivery tuning (see the Python --help)
    --inject-format <fmt>   natural | deterministic
    --inject-submit-delay <s>
    --role <name|path>      Role to inject after the guide: a name from
                            library/roles/ or a path to a .md file
                            (default: menu when stdin is a terminal)
    --roles-dir <dir>       Directory scanned for roles (default: library/roles)
    --restore <path>        Apply a saved .plut snapshot after registering;
                            its agent_id is authoritative.
    --resume                Restore <agent-id>.plut from --snapshot-dir.
    --snapshot-dir <dir>    Snapshot directory (default: ${DEFAULT_SNAPSHOT_DIR})
    --no-auto-snapshot      Disable the background snapshot loop.
    --auto-snapshot-interval <s>
                            Auto-snapshot every N seconds (default: 7200).
    --clean-snapshots       Delete .plut + recovery files, then exit.
    --verbose               Debug logging
    --version, --help

    Anything after -- (or from the first non-option word on) is the agent
    command. Unknown --options are rejected.

EXAMPLES
    ./PlutoAgentFriend.sh --agent-id coder-1
    ./PlutoAgentFriend.sh --agent-id coder-1 --framework claude --role specialist
    ./PlutoAgentFriend.sh --agent-id worker-1 -- python3 my_agent.py

HOW IT WORKS
    The wrapper runs the agent CLI in a pseudo-terminal and long-polls Pluto.
    When the agent is idle it types pending messages into the agent's input.
    User input always has priority; nothing is injected while the agent is
    asking a question; every injection is shown to the user.

EOF
}

show_pluto_status() {
    info "Checking Pluto server at ${BOLD}$1:$2${NC} ..."
    if pluto_health "$1" "$2" >/dev/null; then
        ok "Pluto server is ${GREEN}ONLINE${NC} (v$(pluto_server_version "$1" "$2")) at $1:$2"
        return 0
    fi
    warn "Pluto server is ${YELLOW}OFFLINE${NC} at $1:$2; the agent starts without Pluto until it is up."
    return 1
}

detect_frameworks() {
    local fw
    for fw in ${KNOWN_FRAMEWORKS}; do
        # `cursor` is the editor; its agent CLI is `cursor-agent`.
        local bin="${fw}"; [[ "${fw}" == "cursor" ]] && bin="cursor-agent"
        command -v "${bin}" >/dev/null 2>&1 && echo "${fw}"
    done
    return 0
}

# choose_framework — numbered menu; sets framework or extra_cmd in caller.
choose_framework() {
    local found=() fw i=1 choice custom
    while IFS= read -r fw; do found+=("${fw}"); done < <(detect_frameworks)
    if (( ${#found[@]} == 0 )); then
        warn "No known agent framework on PATH (${KNOWN_FRAMEWORKS})."
        read -rp "  Enter a custom agent command (Ctrl-C to quit): " custom
        [[ -n "${custom}" ]] || die "No command provided."
        # shellcheck disable=SC2206
        extra_cmd=(${custom})
        return 0
    fi
    if (( ${#found[@]} == 1 )) && [[ "${1:-}" != "menu" ]]; then
        framework="${found[0]}"
        ok "Auto-detected: ${BOLD}${framework}${NC} ($(command -v "${framework}"))"
        return 0
    fi
    info "Available agent frameworks:"
    for fw in "${found[@]}"; do
        echo "    ${BOLD}${i}.${NC} ${fw} ${DIM}($(command -v "${fw}"))${NC}"
        i=$((i + 1))
    done
    echo "    ${BOLD}${i}.${NC} Enter a custom command"
    read -rp "  Select framework (number) or press Enter for #1: " choice
    choice="${choice:-1}"
    is_uint "${choice}" || die "Invalid choice."
    if (( choice >= 1 && choice <= ${#found[@]} )); then
        framework="${found[$((choice - 1))]}"
        ok "Selected: ${BOLD}${framework}${NC}"
    elif (( choice == ${#found[@]} + 1 )); then
        read -rp "  Enter command: " custom
        [[ -n "${custom}" ]] || die "No command provided."
        # shellcheck disable=SC2206
        extra_cmd=(${custom})
    else
        die "Invalid choice."
    fi
}

# choose_role — numbered menu; sets role_file in caller (empty = none).
choose_role() {
    local dir="$1" roles=() r i=1 choice
    while IFS= read -r r; do roles+=("${r}"); done < <(pluto_list_roles "${dir}")
    (( ${#roles[@]} > 0 )) || return 0
    info "Available roles:"
    for r in "${roles[@]}"; do
        echo "    ${BOLD}${i}.${NC} ${r}"
        i=$((i + 1))
    done
    echo "    ${BOLD}${i}.${NC} No role ${DIM}(skip)${NC}"
    read -rp "  Select a role (default: skip): " choice
    if is_uint "${choice}" && (( choice >= 1 && choice < i )); then
        role_file=$(pluto_resolve_role "${roles[$((choice - 1))]}" "${dir}")
        ok "Role: ${roles[$((choice - 1))]} (${role_file})"
    elif [[ -n "${choice}" && "${choice}" != "${i}" ]]; then
        warn "Invalid choice; no role."
    fi
}

copilot_notice() {
    cat <<EOF

  ${RED}COPILOT CLI: NOT SUPPORTED BY PlutoAgentFriend${NC}
  GitHub Copilot CLI rejects text injected into its input stream, even
  with the user's consent, so guides, roles and Pluto messages cannot be
  delivered this way. For Copilot use ${CYAN}./PlutoMCPFriend.sh --client copilot${NC}
  (MCP tools), which needs no injection. Starting Copilot in pass-through
  mode: Pluto still registers the agent, but nothing is injected.

EOF
}

main() {
    local agent_id="" framework="" mode="auto" host="" http_port="" role_arg="" role_file=""
    local roles_dir="" restore_path="" resume=false snapshot_dir="" clean_snapshots=false
    local auto_snapshot_interval="" py_opts=() extra_cmd=()

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --help|-h) show_help; exit 0 ;;
            --version) echo "PlutoAgentFriend ${PLUTO_VERSION}"; exit 0 ;;
            --agent-id) need_arg "$@"; agent_id="$2"; shift 2 ;;
            --framework) need_arg "$@"; framework="$2"; shift 2 ;;
            --mode) need_arg "$@"; mode="$2"; shift 2 ;;
            --host) need_arg "$@"; host="$2"; shift 2 ;;
            --http-port) need_arg "$@"; http_port="$2"; shift 2 ;;
            --role) need_arg "$@"; role_arg="$2"; shift 2 ;;
            --roles-dir) need_arg "$@"; roles_dir="$2"; shift 2 ;;
            --restore) need_arg "$@"; restore_path="$2"; shift 2 ;;
            --snapshot-dir) need_arg "$@"; snapshot_dir="$2"; shift 2 ;;
            --auto-snapshot-interval) need_arg "$@"; auto_snapshot_interval="$2"; shift 2 ;;
            --model|--ready-pattern|--silence-timeout|--poll-timeout|--guide|\
            --guide-startup-delay|--guide-ready-grace|--guide-max-wait|\
            --guide-retries|--guide-retry-delay|--inject-format|--inject-submit-delay)
                need_arg "$@"; py_opts+=("$1" "$2"); shift 2 ;;
            --verbose|--no-guide|--no-auto-snapshot) py_opts+=("$1"); shift ;;
            --resume) resume=true; shift ;;
            --clean-snapshots) clean_snapshots=true; shift ;;
            --) shift; extra_cmd=("$@"); break ;;
            -*) err "Unknown option: $1 (see --help). Put agent commands after --."; exit 2 ;;
            *) extra_cmd=("$@"); break ;;
        esac
    done

    # ── Validate before doing anything ──────────────────────────────────────
    [[ -z "${agent_id}" ]] || require_agent_id --agent-id "${agent_id}"
    [[ -z "${http_port}" ]] || require_port --http-port "${http_port}"
    [[ -z "${auto_snapshot_interval}" ]] || require_uint --auto-snapshot-interval "${auto_snapshot_interval}" 1
    case "${mode}" in auto|confirm|manual) ;; *) err "--mode must be auto, confirm or manual."; exit 2 ;; esac
    if [[ -n "${framework}" && " ${KNOWN_FRAMEWORKS} " != *" ${framework} "* ]]; then
        err "--framework must be one of: ${KNOWN_FRAMEWORKS} (or give a command after --)."; exit 2
    fi
    [[ -z "${role_arg}" ]] || role_file=$(require_role --role "${role_arg}" "${roles_dir}")
    host="${host:-${PLUTO_HOST:-${PLUTO_CFG_HOST}}}"
    http_port="${http_port:-${PLUTO_HTTP_PORT:-${PLUTO_CFG_HTTP_PORT}}}"
    snapshot_dir="${snapshot_dir:-${DEFAULT_SNAPSHOT_DIR}}"
    local py
    py=$(pluto_python)

    if ${clean_snapshots}; then
        local cs=(--clean-snapshots --snapshot-dir "${snapshot_dir}")
        [[ -n "${agent_id}" ]] && cs+=(--agent-id "${agent_id}")
        exec "${py}" "${WRAP_SCRIPT}" "${cs[@]}"
    fi

    # Snapshots written before v0.6.1 live in /tmp/pluto/snapshots.
    if ${resume} && [[ -z "${restore_path}" && -n "${agent_id}" ]] \
        && [[ ! -f "${snapshot_dir}/${agent_id}.plut" && -f "${PLUTO_LEGACY_DIR}/snapshots/${agent_id}.plut" ]]; then
        restore_path="${PLUTO_LEGACY_DIR}/snapshots/${agent_id}.plut"
        resume=false
    fi
    if ${resume}; then
        info "--resume: restoring identity, locks and attributes; re-supply --role for role context."
    fi

    if [[ -n "${restore_path}" ]]; then
        [[ -f "${restore_path}" ]] || die "--restore: file not found: ${restore_path}"
        local plut_id
        plut_id=$("${py}" -c 'import json,sys; print(json.load(open(sys.argv[1])).get("agent_id",""))' \
            "${restore_path}" 2>/dev/null || true)
        [[ -n "${plut_id}" ]] || die "--restore: ${restore_path} has no agent_id; not a .plut snapshot."
        if [[ -z "${agent_id}" ]]; then
            agent_id="${plut_id}"
            info "Using agent_id from snapshot: ${agent_id}"
        elif [[ "${agent_id}" != "${plut_id}" ]]; then
            die "--agent-id ${agent_id} does not match the snapshot's agent_id ${plut_id}."
        fi
    fi

    show_banner
    if [[ -z "${agent_id}" ]]; then
        [[ -t 0 ]] && show_pluto_status "${host}" "${http_port}" || true
        info "No --agent-id provided. Enter one now."
        read -rp "  Agent ID (e.g. coder-1): " agent_id || true
        [[ -n "${agent_id}" ]] || die "Agent ID is required."
        require_agent_id "Agent ID" "${agent_id}"
        if [[ -z "${framework}" ]] && (( ${#extra_cmd[@]} == 0 )); then
            choose_framework menu
        fi
        [[ -n "${role_file}" ]] || choose_role "${roles_dir:-${PLUTO_ROLES_DIR}}"
    else
        show_pluto_status "${host}" "${http_port}" || true
    fi

    if (( ${#extra_cmd[@]} > 0 )); then
        info "Agent command: ${extra_cmd[*]}"
    elif [[ -n "${framework}" ]]; then
        command -v "${framework}" >/dev/null 2>&1 \
            || die "Framework '${framework}' not found on PATH. Install it or give a command after --."
        info "Using framework: ${BOLD}${framework}${NC}"
    else
        choose_framework
    fi
    [[ "${framework}" == "copilot" ]] && copilot_notice

    local args=(--agent-id "${agent_id}" --host "${host}" --http-port "${http_port}"
        --mode "${mode}" --snapshot-dir "${snapshot_dir}")
    [[ -n "${framework}" ]] && args+=(--framework "${framework}")
    [[ -n "${role_file}" ]] && args+=(--role "${role_file}")
    [[ -n "${roles_dir}" ]] && args+=(--roles-dir "${roles_dir}")
    [[ -n "${restore_path}" ]] && args+=(--restore "${restore_path}")
    ${resume} && args+=(--resume)
    [[ -n "${auto_snapshot_interval}" ]] && args+=(--auto-snapshot-interval "${auto_snapshot_interval}")
    (( ${#py_opts[@]} > 0 )) && args+=("${py_opts[@]}")
    (( ${#extra_cmd[@]} > 0 )) && args+=(-- "${extra_cmd[@]}")

    info "Starting agent wrapper ..."
    # exec: the wrapper must own this terminal's stdin (a background job of
    # a non-interactive shell gets /dev/null and drops all keystrokes) and
    # receive signals directly; it restores the terminal itself.
    exec "${py}" "${WRAP_SCRIPT}" "${args[@]}"
}

main "$@"
