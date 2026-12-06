# Installing Pluto

This guide covers installing Pluto and its dependencies on macOS, Debian,
or Ubuntu. If you are new to Erlang or multi-agent tooling, follow the
**Guided install** path. If you already have Erlang and Python set up,
jump to [Verify](#verify-the-install).

## Prerequisites

Pluto needs three things on the host:

| Tool | Version | Used by |
|-|-|-|
| **Erlang/OTP** | 27 or newer (28 recommended) | The Pluto server |
| **rebar3** | 3.20+ | Building the server |
| **Python** | 3.10+ | The launchers, client and adapters |
| **lsof**, **rsync** | any | `PlutoServer.sh` (port checks, build) |

Optional, only if you plan to wrap a particular agent:

- `claude` (Claude Code), `copilot` (GitHub Copilot CLI) or `gemini`
  (Gemini CLI) for `PlutoMCPFriend.sh`; `aider` or `cursor` for
  `PlutoAgentFriend.sh`.

## Guided install (recommended)

Pluto ships a one-shot installer that detects your OS, asks before each
step, and verifies the result. From the repository root:

```bash
./PlutoInstall.sh            # interactive
./PlutoInstall.sh --yes      # non-interactive (auto-accept all prompts)
./PlutoInstall.sh --check    # print what is installed / missing, then exit
```

The installer:

1. Detects macOS (Homebrew) or Debian/Ubuntu (apt) and installs Erlang/OTP.
2. Installs `rebar3` (via Homebrew, apt, or a single `curl | bash` if neither has it).
3. Verifies Python 3.10+ is on `PATH`.
4. Creates the Python venv `.pluto-venv/` and installs `requirements.txt`.
5. Offers to build the Pluto release via `./PlutoServer.sh --build`.

If a step fails, the installer prints the exact command it tried so you
can retry manually. None of the steps modify your shell profile or `PATH`
without asking first.

## Manual install

If you prefer to install dependencies yourself:

### macOS (Homebrew)

```bash
brew install erlang rebar3 python@3.12
```

### Debian / Ubuntu

```bash
sudo apt update
sudo apt install erlang erlang-dev python3 python3-pip
# rebar3 from upstream (apt's version may be old)
curl -fsSL https://s3.amazonaws.com/rebar3/rebar3 -o /usr/local/bin/rebar3
sudo chmod +x /usr/local/bin/rebar3
```

### Other Linux / from source

Build Erlang from source via [kerl](https://github.com/kerl/kerl) or
[asdf](https://asdf-vm.com/), then install rebar3 with the `curl` command
above. Python is available from your package manager or via
[pyenv](https://github.com/pyenv/pyenv).

## Build the Pluto server

After dependencies are in place:

```bash
./PlutoServer.sh --build
```

This compiles every Erlang module and assembles a release under
`~/.pluto/server/build` (`$PLUTO_HOME`). Pluto has no dependencies beyond
the OTP standard library; later builds are incremental. See
[PlutoServer.sh](pluto-server.md) for the full layout under `~/.pluto`.

## Python venv

All launchers share one venv at `.pluto-venv/` in the repository
(override with `PLUTO_VENV`). The first launcher that needs it creates it
and installs `requirements.txt`; it is reinstalled when
`requirements.txt` changes or when `import mcp` fails. Concurrent
launchers wait for each other.

## Verify the install

Three checks confirm the install is healthy:

```bash
# 1. Server starts and responds
./PlutoServer.sh --daemon
./PlutoClient.sh ping
# Expected: "Pluto <version> is up at 127.0.0.1:9202"

# 2. Server reports the version you just built, and its release is intact
./PlutoServer.sh --status

# 3. Launcher tests pass (no server needed)
.pluto-venv/bin/python -m pytest tests/test_launchers.py -q
```

If any of these fail, see [Troubleshooting](#troubleshooting) below.

## Configure ports and host

All Pluto components read network settings from
`config/pluto_config.json`:

```json
{
  "pluto_server": {
    "host_ip": "127.0.0.1",
    "host_tcp_port": 9200,
    "host_http_port": 9202
  }
}
```

Without the file, every launcher uses 127.0.0.1, 9200 and 9202. The
defaults bind to localhost only. If you want Pluto reachable on the
LAN, set `host_ip` to your interface address — but read
[CONSENT.md](../../CONSENT.md) first; an open Pluto port lets any client
inject prompts into the agents you've wrapped.

Environment overrides take precedence over the config file:

- `PLUTO_HOST`, `PLUTO_PORT`, `PLUTO_HTTP_PORT`
- `PLUTO_CONFIG` (another config file), `PLUTO_HOME` (default `~/.pluto`),
  `PLUTO_VENV` (default `.pluto-venv`)

## Troubleshooting

**`rebar3: command not found`** — the installer tried to add it to
`/usr/local/bin`; check it's on your `PATH`. On macOS with Homebrew,
`brew install rebar3` is the most reliable form.

**`Erlang/OTP version too old`** — Pluto needs OTP 27 or newer (it uses
the `json` module). Distros sometimes ship older releases; install via
Homebrew/kerl/asdf.

**`./PlutoServer.sh --daemon` times out** — it prints the tail of the
server log. A stale epmd entry is reported by name; `--force` clears it
when no other Erlang node is registered.

**`./PlutoServer.sh --status` shows the wrong version** — the build
auto-cleans when the source version differs from the built release; run
`./PlutoServer.sh --clean` then rebuild if in doubt.

**Port already in use** — the start refuses and names the process.
Change `host_tcp_port` / `host_http_port` in `config/pluto_config.json`,
or set `PLUTO_PORT` / `PLUTO_HTTP_PORT` for a separate instance.

**MCP tools fail with "Connection closed"** — the adapter's venv is
broken. Run any launcher (for example
`./PlutoMCPFriend.sh --agent-id x --no-launch`): it rebuilds
`.pluto-venv` and repairs the repo `.mcp.json`. Global configs
(`~/.claude.json`, `~/.copilot/mcp-config.json`, `~/.gemini/settings.json`)
that still point at `/tmp/pluto/.venv` are reported, not edited.

## What to read next

- [Pluto Usage Guide](index.md) — overview of every way to talk to Pluto.
- [PlutoMCPFriend](pluto-mcp-friend.md) — recommended for Claude Code users.
- [PlutoAgentFriend](pluto-agent-friend.md) — wraps any TUI agent CLI.
- [PlutoClient](pluto-client.md) — inspection and operations CLI.
- [TCP / Python protocol](tcp-connection.md) — wire-level reference.
