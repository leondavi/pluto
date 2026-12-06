#!/usr/bin/env bash
# PlutoGeminiFriend.sh — deprecated. Gemini CLI support lives in
# PlutoMCPFriend.sh, which accepts every option this script had.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
echo "PlutoGeminiFriend.sh is deprecated; running: PlutoMCPFriend.sh --client gemini $*" >&2
exec "${SCRIPT_DIR}/PlutoMCPFriend.sh" --client gemini "$@"
