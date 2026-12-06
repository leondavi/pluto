# PlutoServer.sh — Server Management Guide

`PlutoServer.sh` builds, starts, and manages the Pluto coordination server
(an Erlang/OTP release). Build, run files and state live under
`~/.pluto` (`$PLUTO_HOME`), never in `/tmp`, so OS temp cleaning cannot
remove a running release or its state.

## Quick start

```bash
./PlutoInstall.sh             # one-time: Erlang/OTP, rebar3, Python
./PlutoServer.sh --daemon     # build if needed, start in the background
./PlutoServer.sh --status     # is it up? which node, ports, paths?
./PlutoServer.sh --kill       # stop it
```

## Commands

| Command | Description |
|---------|-------------|
| *(none)* | Build if needed and start in the foreground; logs go to stdout. |
| `--daemon` | Build if needed and start in the background. If the server already answers, prints its pid and does nothing. |
| `--kill` | Stop this instance: graceful release stop, then SIGTERM (SIGKILL after 10 s) to its own BEAM only. |
| `--status` | Status, node name, ports, instance paths, and whether the running release is still intact on disk. |
| `--stats` | Runtime statistics: messages, locks, deadlocks, per-agent counters. |
| `--remote-console` | Erlang shell attached to the running node. Leave with `Ctrl-G q`; the node keeps running. |
| `--console` | Start the server with an interactive Erlang shell (refused if it is already running). |
| `--build` | Compile and assemble the release only. |
| `--clean` | Remove build artefacts. |
| `--version`, `--help` | Print version / usage. |
| `--force` | With a start: stop an unresponsive node of this instance that holds its port, or clear a stale epmd entry. With `--build`/`--clean`: allow them while the server runs. |

Starting never stops a running server. The foreground start and
`--console` refuse with a message when the server answers; use
`--remote-console` to inspect a live node and `--kill` first to restart.
`--build` and `--clean` also refuse while this instance runs, because
they would replace the files of the live release.

`--kill` signals a process only after checking its command line: it must
be a Pluto release started with this instance's node name. Clients
connected to the port, unrelated processes, and recycled PIDs in a stale
pid file are left alone. epmd is never killed.

## Instances and file layout

Each TCP port is a separate instance with its own node name, build,
pid file and state. The port from `config/pluto_config.json` is the
default instance:

| Instance | Node name | Directory |
|----------|-----------|-----------|
| config port (9200) | `pluto@<host_ip>` | `~/.pluto/server/` |
| any other `PLUTO_PORT` | `pluto_<port>@<host_ip>` | `~/.pluto/server-<port>/` |

```bash
PLUTO_PORT=9300 PLUTO_HTTP_PORT=9302 ./PlutoServer.sh --daemon   # second instance
PLUTO_PORT=9300 ./PlutoServer.sh --kill                          # stops only that one
```

Inside an instance directory:

| Path | Contents |
|------|----------|
| `build/` | Source copy and rebar3 output; release in `build/_build/default/rel/pluto/` |
| `run/vm.args` | Node name, cookie, dist binding; rewritten on every start |
| `run/pluto.pid` | PID of the BEAM (written by `--daemon`) |
| `run/pipe/` | run_erl pipes |
| `log/` | `erlang.log.N` (daemon console log), `launcher.log` |
| `state/` | Persistence snapshots |
| `events/` | Event log |

Elsewhere under `~/.pluto`: `mcp/` (per-agent MCP configs written by
`PlutoMCPFriend.sh` and `PlutoSmartTasks.sh`), `snapshots/` (agent
`.plut` snapshots), `smarttasks/` (SmartTasks job store), `run/`
(`PlutoClient.sh register --daemon` sessions). The Python venv shared by
the launchers is `.pluto-venv/` in the repository (`$PLUTO_VENV`).

**Migration from `/tmp/pluto`.** Launchers before v0.6.1 kept everything
in `/tmp/pluto`. On the first start of the default instance, if
`~/.pluto/server/state` (or `events`) is empty and `/tmp/pluto/state`
(or `/tmp/pluto/events`) has files, they are copied over and the
launcher says so. The old copies are left in place. The build is not
migrated; the first start rebuilds the release.

## Environment

| Variable | Default | Meaning |
|----------|---------|---------|
| `PLUTO_HOME` | `~/.pluto` | Root of all durable files |
| `PLUTO_HOST`, `PLUTO_PORT`, `PLUTO_HTTP_PORT` | from `config/pluto_config.json` | Override host and ports; a different TCP port is a different instance |
| `PLUTO_STATE_DIR` | the instance directory | Server state root: `state/` and `events/` below it |
| `PLUTO_CONFIG` | `config/pluto_config.json` | Network config file |
| `PLUTO_START_TIMEOUT` | `30` | Seconds `--daemon` waits for the server to answer |

The launcher exports `PLUTO_HOST`, `PLUTO_PORT`, `PLUTO_HTTP_PORT` and
`PLUTO_STATE_DIR` to the server, which uses them over `sys.config`.

## Configuration

Host and ports come from `config/pluto_config.json`:

```json
{
  "pluto_server": {
    "host_ip": "127.0.0.1",
    "host_tcp_port": 9200,
    "host_http_port": 9202
  }
}
```

Without the file the launchers use 127.0.0.1, 9200 and 9202. Server
behaviour is set in `src_erl/config/sys.config`:

| Parameter | Default | Description |
|-----------|---------|-------------|
| `heartbeat_interval_ms` | `15000` | How often agents must send a ping |
| `heartbeat_timeout_ms` | `30000` | Declare an agent dead after this silence |
| `reconnect_grace_ms` | `30000` | Hold locks for this long after a disconnect |
| `default_max_wait_ms` | `infinity` | Queue deadline for lock requests that give no `max_wait_ms` (ms, or `infinity`) |
| `flush_interval` | `60000` | Snapshot frequency (ms) |
| `event_log_max_entries` | `100000` | Maximum stored events (ring buffer) |
| `session_conflict_policy` | `strict` | `strict` rejects duplicate agent IDs; `takeover` replaces |
| `admin_token` | unset | When set, required for TCP admin ops and HTTP `/admin/*` (body or `?admin_token=`) |
| `http_max_body_bytes` | `8388608` | Larger HTTP bodies get 413 |
| `unregistered_idle_timeout_ms` | `60000` | Close TCP connections that never register |
| `janitor_interval_ms` | `600000` | How often stale state is purged |
| `tombstone_ttl_ms` | 7 days | Purge timed-out agents (and their stats and inbox) after this |
| `task_retention_ms` | 7 days | Purge finished tasks after this |

SmartTasks keys live under `smarttasks` in `config/pluto_config.json`:
`retention_ms` (default 30 days; finished jobs older than this are pruned
hourly, `0` disables) and `env_passthrough` (environment variables a job
inherits beyond `PATH`, `HOME`, `USER`, `LOGNAME`, `LANG`, `LC_*`,
`SHELL`, `TMPDIR`, `TERM`, `TZ`).

### Limits and error replies

Malformed input is rejected instead of crashing a server process:

- `ttl_ms` must be an integer: 1 to 3,600,000 for locks, 1 to 86,400,000
  for HTTP sessions. `max_wait_ms` is an integer of 0 or more,
  `attributes` a JSON object, `limit` 1 to 10,000. Violations get
  `{"status":"error","reason":"bad_request","detail":...}` (HTTP 400).
- A second `register` on one TCP connection gets `already_registered`.
  A request that fails inside the server gets `internal_error`, and the
  connection stays open.
- HTTP: 413 above `http_max_body_bytes`, 431 above 100 headers, 400 for a
  negative `Content-Length`. TCP lines are capped at 1 MB.
- HTTP sessions expire after `ttl_ms` without a request (default 5
  minutes); every poll, peek or heartbeat counts. Before v0.6.1 they never
  expired. PlutoMCPFriend peeks every second and re-registers on its own.

`/health` reports `"smarttasks": "up" | "down"`.

### Durability

The snapshot in `state/` is written to a temporary file, synced and
renamed, with the previous copy kept as `pluto.snapshot.bak` and used if
the main file is unreadable. A final snapshot is written on a clean
stop. Restored locks keep only the lease time they had left. Fencing
tokens are reserved in blocks recorded in `state/fencing.hwm` before
use, so a token is never issued twice, even after a crash; expect tokens
to jump ahead after a restart.

`run/vm.args` is generated on every start; do not edit it:

```
-name pluto@127.0.0.1
-setcookie <random 64 hex chars, new on every start>
-kernel inet_dist_use_interface {127,0,0,1}
+P 1048576
+Q 65536
-smp auto
```

A host_ip other than loopback exposes the server to the network; the
launcher prints a warning. Read [CONSENT.md](../../CONSENT.md) first.

## Prerequisites

- **Erlang/OTP 27+** (the server uses the `json` module; 28 recommended)
- **rebar3**
- **python3**, **lsof**, **rsync**

`./PlutoInstall.sh` installs them. The launcher checks each one up front
and names what is missing.

## Troubleshooting

**`--daemon` reports a timeout.** It prints the last lines of
`log/launcher.log` and `log/erlang.log.N`. Raise `PLUTO_START_TIMEOUT` on
slow machines.

**Port already in use.** The start refuses and names the process. If it
is an unresponsive node of this instance, run `--kill` (or start with
`--force`). Otherwise free the port or use other ports via
`PLUTO_PORT` / `PLUTO_HTTP_PORT`.

**`--status` says the running release is incomplete.** The node was
started from a release whose files were since deleted (typically an old
`/tmp/pluto/build`). It keeps running from memory, but `--kill` has to
fall back to signals and Python helpers under `lib/` may fail. Restart it
when no agents depend on it.

**Build fails.**

```bash
./PlutoServer.sh --clean && ./PlutoServer.sh --build
```

**Inspect a running node.**

```bash
./PlutoServer.sh --remote-console
pluto_lock_mgr:list_locks().
pluto_msg_hub:list_agents().
```

## See also

- [Installation](installation.md)
- [PlutoMCPFriend.sh](pluto-mcp-friend.md) — MCP adapter for Claude Code, Copilot CLI, Gemini CLI
- [PlutoAgentFriend.sh](pluto-agent-friend.md) — PTY wrapper for any agent CLI
- [PlutoClient.sh](pluto-client.md) — verify and inspect
- [TCP / Python guide](tcp-connection.md) — protocol reference
- [Pluto guide index](index.md)
