<p align="center">
  <img src="assets/pluto.png" alt="Pluto" width="200" />
</p>

<h1 align="center">Pluto</h1>

<p align="center">
  <strong>The coordination runtime for teams of AI agents.</strong><br>
  Locks, leases, fencing tokens, messaging and durable jobs, served by a fault-tolerant Erlang/OTP core.
</p>

<p align="center">
  <a href="VERSION.md"><img alt="Version" src="https://img.shields.io/badge/version-0.6.1-4c1d95?style=flat-square"></a>
  <a href="LICENSE"><img alt="License: MIT" src="https://img.shields.io/badge/license-MIT-1f2937?style=flat-square"></a>
  <img alt="Erlang/OTP" src="https://img.shields.io/badge/Erlang%2FOTP-core-a90533?style=flat-square&logo=erlang&logoColor=white">
  <img alt="Python 3.10+" src="https://img.shields.io/badge/python-3.10%2B-3776ab?style=flat-square&logo=python&logoColor=white">
  <img alt="MCP" src="https://img.shields.io/badge/MCP-native-0f766e?style=flat-square">
</p>

<p align="center">
  <a href="https://leondavi.github.io/pluto/"><b>Website</b></a> &nbsp;·&nbsp;
  <a href="#quick-start"><b>Quick start</b></a> &nbsp;·&nbsp;
  <a href="#plutosmarttasks"><b>SmartTasks</b></a> &nbsp;·&nbsp;
  <a href="#research"><b>Research</b></a> &nbsp;·&nbsp;
  <a href="docs/guide/index.md"><b>Guides</b></a> &nbsp;·&nbsp;
  <a href="CONSENT.md"><b>Disclaimer</b></a>
</p>

---

## Motivation

LLM agents now work in teams: they edit the same repository, run jobs on the same machine and hand work to each other. Working on shared state like this is a concurrency problem, and distributed systems solved it long ago with leases, fencing tokens and deadlock detection. **LLM agents had no access to those guarantees.** Pluto brings them to agents.

## What Pluto brings

- **Safe shared state.** Read/write locks with FIFO fairness and TTL leases. Monotonic **fencing tokens** reject writes from an agent whose lock has expired.
- **Self-healing teams.** Heartbeats release the locks of agents that go silent, and **deadlock detection** breaks circular waits by choosing a victim.
- **Agent-native interface.** Every primitive is a plain tool call (`pluto_lock_acquire`, `pluto_send`, …). Agents don't need a shared runtime, a shared language or the same vendor.
- **Messaging and tasks.** Direct messages, broadcast, topic pub/sub, an agent registry, and task assignment and tracking.
- **Durable jobs.** With [PlutoSmartTasks](#plutosmarttasks), the server owns the processes agents launch, so an agent is woken only when something needs it.
- **Measurable coordination.** A timestamped event log records every operation, so team behaviour can be studied from ground truth.

## Architecture

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/architecture-dark.svg">
  <img alt="Pluto architecture: agents connect through MCP, PTY, pst or the SDK to the Pluto server, which runs the coordination core, PlutoSmartTasks and a durable persistence layer under OTP supervision." src="assets/architecture-light.svg">
</picture>

Each connection is its own isolated Erlang process, and OTP restarts any component that fails. SmartTasks runs under a separate supervisor, so failing jobs can never take down locks or messaging.

## Quick start

```bash
./PlutoInstall.sh                                            # Erlang/OTP, rebar3, Python 3.10+
./PlutoServer.sh --daemon                                    # TCP :9200 · HTTP :9202

./PlutoMCPFriend.sh   --agent-id coder-1 --role specialist   # MCP tools: Claude Code, Copilot, Gemini (--client)
./PlutoAgentFriend.sh --agent-id coder-2                     # any terminal agent
./PlutoSmartTasks.sh                                         # join link: any agent installs pst
```

To build your own client, use the [Python SDK](docs/guide/pluto-client.md) or the [TCP/HTTP protocol](docs/guide/tcp-connection.md). For setup details, see the [Installation guide](docs/guide/installation.md).

## PlutoSmartTasks

Agents increasingly *run* work: test suites, parameter sweeps, simulations. **PlutoSmartTasks (PST)** turns every process an agent launches into a durable job. The server keeps the full output and applies the agent's rules while the agent does other work. Jobs survive the end of a session and can be handed to a teammate.

```bash
pst run -n sweep -e k=1-12 'bin/sim --seed {k}' --idle 60 --stop    # 12 jobs, one command
pst wait sweep -t 600                                               # wake on completion or a rule
pst grep 'ERROR' sweep ; pst give reviewer-1 sweep                  # read on the server; hand over
```

To share it, run `./PlutoSmartTasks.sh`. It prints a link, open for 15 minutes (`--url-duration 5m` to change, `--url-revoke` to close), that any number of agents can join. Each agent runs `curl -sSL <link> | sh -s -- <name>` and gets its own `pst` and key, which keep working after the link closes.

See the [PST guide](docs/guide/pluto-smart-tasks.md) and the [technical overview](docs/research/pst-experiments/TECHNICAL.md).

## Research

Pluto is also a laboratory for multi-agent LLM research. Every study publishes its harness, raw runs and analysis.

| Study | Result |
|:--|:--|
| [Subagents vs. Pluto](docs/research/subagents-vs-pluto-communication.md) · [runs](docs/research/data/subagents-vs-pluto/) | 40 runs. Faster hand-offs (79 s vs. 104 s) and stale-lease recovery (134 s vs. 236 s); more tokens, and slower under heavy contention. |
| [PST vs. native agents](docs/research/pst-experiments/TECHNICAL.md) · [runs](docs/research/pst-experiments/) | 80 pre-registered runs on five scientific tasks. 23% cheaper on heavy workloads, costlier on light ones, 6× fewer stray processes. |
| [Solo vs. team](docs/demos/multiagent_vs_solo.md) | A strong solo model is fastest on small tasks; the team's reviewer caught a real bug. |
| [Token efficiency](docs/research/token-efficiency.md) | Moved waiting out of the model; push delivery shipped in v0.4.0. |
| [Coordination on NP-hard problems](docs/research/llm-teams-coordination-and-optimization.md) | In progress: TSP, graph colouring, Max-Cut, max-clique. |

**Open directions:** communication topology as a design variable, ablations of individual primitives, heterogeneous cheap/strong teams, and cross-host teams. See the [research index](docs/research/) and the [MSc proposal](docs/research/msc-proposal-agent-swarms-network-design.md).

## Documentation

[Installation](docs/guide/installation.md) · [Guide index](docs/guide/index.md) · [MCP adapter](docs/guide/pluto-mcp-friend.md) · [Agent wrapper](docs/guide/pluto-agent-friend.md) · [SmartTasks](docs/guide/pluto-smart-tasks.md) · [Client & SDK](docs/guide/pluto-client.md) · [Server](docs/guide/pluto-server.md) · [Protocol](library/protocol.md) · [Roles](library/roles/) · [Demos](docs/demos/)

## Disclaimer

Pluto is provided **as-is** for research and development, and you are responsible for what your agents do with it. Read [CONSENT.md](CONSENT.md) before use.

## License & citation

[MIT](LICENSE). If you use Pluto in academic work, please cite it ([CITATION.cff](CITATION.cff)):

```bibtex
@software{leon_pluto,
  author  = {Leon, David},
  title   = {Pluto: A coordination and messaging server for AI agents},
  url     = {https://github.com/leondavi/pluto},
  version = {0.6.1},
  year    = {2026}
}
```
