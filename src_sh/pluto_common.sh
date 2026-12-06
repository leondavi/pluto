# shellcheck shell=bash
# ===========================================================================
# pluto_common.sh — helpers shared by the Pluto launchers. Source it:
#
#   PLUTO_LOG_TAG="pluto-mcp"            # optional, prefix for messages
#   . "${SCRIPT_DIR}/src_sh/pluto_common.sh"
#
# Works under macOS /bin/bash 3.2 with `set -euo pipefail`.
#
# Environment (all optional):
#   PLUTO_HOME     durable per-user data        (default: ~/.pluto)
#   PLUTO_VENV     Python venv for the adapters (default: <repo>/.pluto-venv)
#   PLUTO_CONFIG   network config file          (default: <repo>/config/pluto_config.json)
#   PLUTO_LOG_FD   fd for info/ok/warn          (default: 1; err always uses 2)
#   NO_COLOR       disable ANSI colours
# ===========================================================================

[[ -n "${_PLUTO_COMMON_LOADED:-}" ]] && return 0
_PLUTO_COMMON_LOADED=1

PLUTO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PLUTO_LOG_TAG="${PLUTO_LOG_TAG:-pluto}"
PLUTO_CONFIG_FILE="${PLUTO_CONFIG:-${PLUTO_ROOT}/config/pluto_config.json}"
PLUTO_HOME="${PLUTO_HOME:-${HOME}/.pluto}"
PLUTO_VENV="${PLUTO_VENV:-${PLUTO_ROOT}/.pluto-venv}"
PLUTO_REQUIREMENTS="${PLUTO_ROOT}/requirements.txt"
PLUTO_MCP_DIR="${PLUTO_HOME}/mcp"
# Where launchers before v0.6.1 kept the build, venv, state and MCP configs.
PLUTO_LEGACY_DIR="${PLUTO_LEGACY_DIR:-/tmp/pluto}"
PLUTO_DEFAULT_HOST="127.0.0.1"
PLUTO_DEFAULT_TCP_PORT="9200"
PLUTO_DEFAULT_HTTP_PORT="9202"
PLUTO_VERSION="$(head -1 "${PLUTO_ROOT}/VERSION.md" 2>/dev/null | tr -d '[:space:]')"
PLUTO_VERSION="${PLUTO_VERSION:-unknown}"

# ── Output ──────────────────────────────────────────────────────────────────
# Real escape bytes, so heredocs and printf '%s' render them too.
if [[ -n "${NO_COLOR:-}" ]]; then
    RED="" GREEN="" YELLOW="" CYAN="" BOLD="" DIM="" NC=""
else
    RED=$(printf '\033[0;31m')
    GREEN=$(printf '\033[0;32m')
    YELLOW=$(printf '\033[0;33m')
    CYAN=$(printf '\033[0;36m')
    BOLD=$(printf '\033[1m')
    DIM=$(printf '\033[2m')
    NC=$(printf '\033[0m')
fi

_pluto_say() {
    local colour="$1" fd="$2"; shift 2
    printf '%b\n' "${colour}[${PLUTO_LOG_TAG}]${NC} $*" >&"${fd}"
}
info()    { _pluto_say "${CYAN}"   "${PLUTO_LOG_FD:-1}" "$@"; }
ok()      { _pluto_say "${GREEN}"  "${PLUTO_LOG_FD:-1}" "$@"; }
warn()    { _pluto_say "${YELLOW}" "${PLUTO_LOG_FD:-1}" "$@"; }
err()     { _pluto_say "${RED}"    2 "$@"; }
die()     { err "$@"; exit 1; }
section() { printf '\n%b\n' "${BOLD}${CYAN}>  $*${NC}" >&"${PLUTO_LOG_FD:-1}"; }

# ── Argument validation ─────────────────────────────────────────────────────

# need_arg "$@" — call inside an option loop before reading $2. Exits 2
# with a clear message when the option is last or followed by another flag.
need_arg() {
    if [[ $# -lt 2 || -z "${2:-}" || "${2:-}" == --* ]]; then
        err "$1 needs a value."
        exit 2
    fi
}

is_uint() { [[ "${1:-}" =~ ^[0-9]+$ ]]; }

# require_uint <option> <value> [min] — exit 2 unless value is an integer >= min.
require_uint() {
    local opt="$1" val="$2" min="${3:-0}"
    if ! is_uint "${val}" || (( 10#${val} < min )); then
        err "${opt} must be an integer >= ${min} (got '${val}')."
        exit 2
    fi
}

require_port() {
    local opt="$1" val="$2"
    if ! is_uint "${val}" || (( 10#${val} < 1 || 10#${val} > 65535 )); then
        err "${opt} must be a port number 1-65535 (got '${val}')."
        exit 2
    fi
}

# require_log_level <option> <value> — prints the upper-cased level.
require_log_level() {
    local up
    up=$(printf '%s' "$2" | tr '[:lower:]' '[:upper:]')
    case "${up}" in
        DEBUG|INFO|WARNING|ERROR) printf '%s\n' "${up}" ;;
        *) err "$1 must be DEBUG, INFO, WARNING or ERROR (got '$2')."; exit 2 ;;
    esac
}

# Agent ids: letters, digits and . _ - / : @ (namespaced ids such as
# team/coder-1 are valid); 1-64 characters, no spaces or quotes. File
# names derived from an id go through pluto_safe_name.
valid_agent_id() { [[ "${1:-}" =~ ^[A-Za-z0-9._/:@-]{1,64}$ ]]; }

require_agent_id() {
    valid_agent_id "$2" && return 0
    err "$1 '$2' is not a valid agent id: use 1-64 of A-Z a-z 0-9 . _ - / : @"
    exit 2
}

# ── Configuration ───────────────────────────────────────────────────────────

# pluto_load_config — sets PLUTO_CFG_HOST / PLUTO_CFG_TCP_PORT /
# PLUTO_CFG_HTTP_PORT from config/pluto_config.json ("pluto_server"
# section), falling back to 127.0.0.1 / 9200 / 9202. Env overrides
# (PLUTO_HOST, ...) are applied by the callers, not here.
pluto_load_config() {
    local host="" tcp="" http=""
    if [[ -f "${PLUTO_CONFIG_FILE}" ]]; then
        if command -v python3 >/dev/null 2>&1; then
            { read -r host; read -r tcp; read -r http; } < <(
                python3 - "${PLUTO_CONFIG_FILE}" 2>/dev/null <<'PYEOF' || true
import json, sys
try:
    s = json.load(open(sys.argv[1])).get("pluto_server") or {}
except Exception:
    s = {}
for k in ("host_ip", "host_tcp_port", "host_http_port"):
    v = s.get(k)
    print("" if v is None or isinstance(v, (dict, list)) else v)
PYEOF
            ) || true
        else
            host=$(_pluto_config_sed host_ip)
            tcp=$(_pluto_config_sed host_tcp_port)
            http=$(_pluto_config_sed host_http_port)
        fi
    fi
    is_uint "${tcp}" || tcp=""
    is_uint "${http}" || http=""
    PLUTO_CFG_HOST="${host:-${PLUTO_DEFAULT_HOST}}"
    PLUTO_CFG_TCP_PORT="${tcp:-${PLUTO_DEFAULT_TCP_PORT}}"
    PLUTO_CFG_HTTP_PORT="${http:-${PLUTO_DEFAULT_HTTP_PORT}}"
}

# Fallback for hosts without python3: flat "key": value lookup.
_pluto_config_sed() {
    sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\"\{0,1\}\([^\",}]*\)\"\{0,1\}.*/\1/p" \
        "${PLUTO_CONFIG_FILE}" 2>/dev/null | head -1 | tr -d '[:space:]'
}

# ── Python venv ─────────────────────────────────────────────────────────────
# One venv for every launcher, at ${PLUTO_VENV}. Valid means: the
# interpreter runs, is isolated from the host Python, and can import pip
# and mcp. The marker file stores a checksum of requirements.txt so an
# edited requirements file triggers a reinstall.

_venv_marker() { printf '%s\n' "${PLUTO_VENV}/.requirements-installed"; }

pluto_requirements_hash() {
    cksum < "${PLUTO_REQUIREMENTS}" 2>/dev/null | awk '{print $1 "-" $2}'
}

# venv_base_ok — interpreter runs, is a real venv, and has pip.
venv_base_ok() {
    local py="${PLUTO_VENV}/bin/python"
    [[ -x "${py}" && -f "${PLUTO_VENV}/pyvenv.cfg" ]] || return 1
    "${py}" -c 'import sys, pip; sys.exit(sys.prefix == sys.base_prefix)' \
        >/dev/null 2>&1
}

# venv_is_valid — base ok and the MCP SDK imports.
venv_is_valid() {
    venv_base_ok || return 1
    "${PLUTO_VENV}/bin/python" -c 'import mcp' >/dev/null 2>&1
}

venv_is_current() {
    venv_is_valid || return 1
    [[ "$(cat "$(_venv_marker)" 2>/dev/null)" == "$(pluto_requirements_hash)" ]]
}

# pluto_python — the venv interpreter if usable, else python3. For tools
# that only need the standard library.
pluto_python() {
    if venv_base_ok; then
        printf '%s\n' "${PLUTO_VENV}/bin/python"
    elif command -v python3 >/dev/null 2>&1; then
        command -v python3
    else
        die "python3 not found on PATH. Install Python 3.10+ (./PlutoInstall.sh)."
    fi
}

# ensure_venv — create / repair ${PLUTO_VENV} and install requirements.txt.
# Concurrent launchers serialise on a mkdir lock next to the venv.
ensure_venv() {
    venv_is_current && return 0
    command -v python3 >/dev/null 2>&1 \
        || die "python3 not found on PATH. Install Python 3.10+ (./PlutoInstall.sh)."
    local lock="${PLUTO_VENV}.lock" waited=0 holder
    mkdir -p "$(dirname "${PLUTO_VENV}")"
    until mkdir "${lock}" 2>/dev/null; do
        holder=$(cat "${lock}/pid" 2>/dev/null || true)
        if [[ -n "${holder}" ]] && ! kill -0 "${holder}" 2>/dev/null; then
            rm -rf "${lock}"          # holder died mid-install
            continue
        fi
        if (( waited == 0 )); then
            info "Another launcher is preparing ${PLUTO_VENV}; waiting ..."
        fi
        if (( waited >= ${PLUTO_VENV_LOCK_TIMEOUT:-300} )); then
            die "Timed out waiting for ${lock}. Remove it if no launcher is running."
        fi
        sleep 1
        waited=$((waited + 1))
    done
    echo "$$" > "${lock}/pid"
    local rc=0
    ( _venv_build ) || rc=$?
    rm -rf "${lock}"
    (( rc == 0 )) || exit "${rc}"
}

# Runs in a subshell under `||`, where errexit is ignored: every step that
# can fail is checked explicitly.
_venv_build() {
    venv_is_current && return 0       # finished by another launcher meanwhile
    local py="${PLUTO_VENV}/bin/python"
    if [[ -e "${PLUTO_VENV}" ]] && ! venv_base_ok; then
        if [[ -f "${PLUTO_VENV}/pyvenv.cfg" || -z "$(ls -A "${PLUTO_VENV}" 2>/dev/null)" ]]; then
            warn "The venv at ${PLUTO_VENV} is broken. Recreating it ..."
            rm -rf "${PLUTO_VENV}"
        else
            die "${PLUTO_VENV} exists but is not a Python venv. Move it away or set PLUTO_VENV."
        fi
    fi
    if [[ ! -e "${PLUTO_VENV}" ]]; then
        info "Creating Python venv at ${PLUTO_VENV} ..."
        python3 -m venv "${PLUTO_VENV}" >&2 \
            || die "python3 -m venv failed. On Debian/Ubuntu: apt install python3-venv"
        venv_base_ok || die "The new venv at ${PLUTO_VENV} is not isolated or has no pip. Check your python3 install (brew reinstall python@3 / apt install python3-venv)."
    fi
    info "Installing Python dependencies from requirements.txt ..."
    local log
    log=$(mktemp "${TMPDIR:-/tmp}/pluto-pip.XXXXXX")
    if ! "${py}" -m pip install -q -r "${PLUTO_REQUIREMENTS}" >"${log}" 2>&1; then
        err "pip install -r ${PLUTO_REQUIREMENTS} failed:"
        tail -20 "${log}" | sed 's/^/    /' >&2
        if grep -q externally-managed-environment "${log}"; then
            err "PEP 668 inside a venv means the host python3 does not create isolated venvs."
        fi
        rm -f "${log}"
        exit 1
    fi
    rm -f "${log}"
    venv_is_valid || die "Installed requirements, but 'import mcp' still fails in ${PLUTO_VENV}."
    pluto_requirements_hash > "$(_venv_marker)"
}

# ── Server probes ───────────────────────────────────────────────────────────

pluto_http_get() {
    local host="$1" port="$2" path="$3"
    curl -fsS --max-time "${PLUTO_HTTP_TIMEOUT:-2}" "http://${host}:${port}${path}" 2>/dev/null
}

pluto_health() { pluto_http_get "$1" "$2" /health; }

# Read JSON on stdin and print the dotted field $1 (or "?" when absent).
pluto_json_field() {
    python3 -c 'import json, sys
try:
    v = json.load(sys.stdin)
    for k in sys.argv[1].split("."):
        v = v[k]
    print(v)
except Exception:
    print("?")' "$1" 2>/dev/null || echo "?"
}

pluto_server_version() { pluto_health "$1" "$2" | pluto_json_field version; }

pluto_tcp_reachable() {
    python3 - "$1" "$2" >/dev/null 2>&1 <<'PYEOF'
import socket, sys
try:
    socket.create_connection((sys.argv[1], int(sys.argv[2])), timeout=2).close()
except OSError:
    sys.exit(1)
PYEOF
}

# Ids of the agents connected to the server, one per line (empty if down).
pluto_agent_ids() {
    pluto_http_get "$1" "$2" /agents | python3 -c 'import json, sys
try:
    for a in json.load(sys.stdin).get("agents", []):
        print(a)
except Exception:
    pass' 2>/dev/null || true
}

pluto_agent_id_taken() { pluto_agent_ids "$1" "$2" | grep -qxF -- "$3"; }

# ── Roles ───────────────────────────────────────────────────────────────────

PLUTO_ROLES_DIR="${PLUTO_ROOT}/library/roles"

# pluto_list_roles [dir] — role names (no .md), one per line.
pluto_list_roles() {
    local dir="${1:-${PLUTO_ROLES_DIR}}" f name
    [[ -d "${dir}" ]] || return 0
    for f in "${dir}"/*.md; do
        [[ -f "${f}" ]] || continue
        name=$(basename "${f}" .md)
        case "${name}" in README|_*) continue ;; esac
        printf '%s\n' "${name}"
    done
}

# pluto_resolve_role <name|path> [dir] — print the absolute path of the
# role file. A bare name is looked up as <dir>/<name>.md first.
pluto_resolve_role() {
    local arg="$1" dir="${2:-${PLUTO_ROLES_DIR}}"
    if [[ "${arg}" != */* && -f "${dir}/${arg%.md}.md" ]]; then
        arg="${dir}/${arg%.md}.md"
    fi
    [[ -f "${arg}" ]] || return 1
    printf '%s/%s\n' "$(cd "$(dirname "${arg}")" && pwd)" "$(basename "${arg}")"
}

# require_role <option> <name|path> [dir] — resolve or exit 2 listing roles.
require_role() {
    local path
    if path=$(pluto_resolve_role "$2" "${3:-}"); then
        printf '%s\n' "${path}"
        return 0
    fi
    err "$1 '$2': no such role file. Available roles:"
    pluto_list_roles "${3:-}" | sed 's/^/    /' >&2
    exit 2
}

# ── Misc ────────────────────────────────────────────────────────────────────

# pluto_require_cmds <cmd>... — exit 1 listing every missing command.
pluto_require_cmds() {
    local c missing=0 hint
    for c in "$@"; do
        command -v "${c}" >/dev/null 2>&1 && continue
        case "${c}" in
            python3)    hint="Python 3.10+: ./PlutoInstall.sh" ;;
            erl|rebar3) hint="Erlang/OTP 27+ and rebar3: ./PlutoInstall.sh" ;;
            lsof)       hint="apt install lsof (Debian/Ubuntu)" ;;
            rsync)      hint="apt install rsync / brew install rsync" ;;
            curl)       hint="apt install curl" ;;
            *)          hint="install it and re-run" ;;
        esac
        err "Required command not found: ${c}  (${hint})"
        missing=1
    done
    (( missing == 0 )) || exit 1
}

# Filesystem-safe form of an agent id.
pluto_safe_name() { printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_'; }
