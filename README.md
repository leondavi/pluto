<p align="center">
  <img src="assets/pluto.png" alt="Pluto" width="220" />
</p>

<h1 align="center">Pluto</h1>

<p align="center">
  <strong>The coordination layer for AI agent teams.</strong><br>
  Locks, leases, fencing tokens, messaging and task routing, served by a fault-tolerant Erlang/OTP core.<br>
  <sub>New in 0.6.0: <a href="#-plutosmarttasks-pst"><b>PlutoSmartTasks</b></a>, durable jobs for agents that run real workloads.</sub>
</p>

<p align="center">
  <a href="VERSION.md"><img alt="Version" src="https://img.shields.io/badge/version-0.6.0-4c1d95?style=flat-square"></a>
  <a href="LICENSE"><img alt="License: MIT" src="https://img.shields.io/badge/license-MIT-1f2937?style=flat-square"></a>
  <img alt="Erlang/OTP" src="https://img.shields.io/badge/Erlang%2FOTP-core-a90533?style=flat-square&logo=erlang&logoColor=white">
  <img alt="Python 3.10+" src="https://img.shields.io/badge/python-3.10%2B-3776ab?style=flat-square&logo=python&logoColor=white">
  <img alt="MCP" src="https://img.shields.io/badge/MCP-native-0f766e?style=flat-square">
  <a href="CITATION.cff"><img alt="Cite" src="https://img.shields.io/badge/cite-CITATION.cff-6b7280?style=flat-square"></a>
</p>

<p align="center">
  <a href="#-quick-start"><b>Quick start</b></a> ·
  <a href="docs/guide/index.md"><b>Guides</b></a> ·
  <a href="docs/demos/"><b>Demos</b></a> ·
  <a href="library/protocol.md"><b>Protocol</b></a> ·
  <a href="docs/research/"><b>Research</b></a> ·
  <a href="CONSENT.md"><b>Disclaimer</b></a>
</p>

---

Agent frameworks like LangGraph, CrewAI, AutoGen, the Claude Agent SDK and the OpenAI Agents SDK are good at **planning and tool use**. What they lack is a shared runtime in which separate agent processes, often from different vendors, can **work on the same state without overwriting each other's changes**.

Pluto is that runtime. It doesn't plan; your agents do. Pluto gives them a small set of coordination primitives that hold up under concurrency, crashes and restarts.

```text
Claude Code ─┐                                    ┌─ lock   file:/src/api.py   → fencing token 42
Cursor ──────┤                                    ├─ send   reviewer-1         → "PR ready"
Aider ───────┼──▶  Pluto (Erlang/OTP)  ◀──────────┼─ task   assign → specialist-2
Copilot ─────┤                                    ├─ watch  heartbeat lost     → auto-release
Your script ─┘                                    └─ detect deadlock cycle     → pick a victim
```

## ✦ Why Pluto

<table>
  <tr>
    <td width="33%" valign="top">
      <h3>🔒 Safe shared state</h3>
      Read/write locks with FIFO fairness, TTL leases and <b>monotonic fencing tokens</b>, so a writer whose lock has been revoked can't apply a stale write.
    </td>
    <td width="33%" valign="top">
      <h3>💓 Crash-tolerant</h3>
      Heartbeat monitoring releases locks held by agents that have gone silent. The fencing counter persists across server restarts, and OTP supervision restarts failed components.
    </td>
    <td width="33%" valign="top">
      <h3>♻️ Deadlock-aware</h3>
      Circular waits are detected and broken by <b>victim selection</b>, so a stuck team recovers without a human.
    </td>
  </tr>
  <tr>
    <td valign="top">
      <h3>📨 Messaging bus</h3>
      Direct messages, broadcast and topic pub/sub over <b>TCP or HTTP</b>, with long-poll delivery and acknowledgements. Any language can connect.
    </td>
    <td valign="top">
      <h3>🧭 Discovery &amp; tasks</h3>
      A live agent registry with attributes, custom status, an event history and built-in <b>task assignment and tracking</b>.
    </td>
    <td valign="top">
      <h3>🧩 Drop-in for agents</h3>
      Native <b>MCP tools</b> for Claude Code, or a PTY wrapper for any terminal agent. Neither requires changes to the agent.
    </td>
  </tr>
</table>

| Problem in multi-agent systems | What Pluto adds |
|:--|:--|
| Agents overwrite each other's work | Distributed read/write locks with FIFO fairness |
| A crashed agent holds a lock forever | Heartbeat monitoring and automatic release |
| Stale writes after a lock was revoked | Monotonically increasing fencing tokens |
| Circular waits stall the team | Deadlock detection with victim selection |
| Agents must share a runtime to talk | Language-agnostic TCP and HTTP messaging bus |
| No live view of who is doing what | Agent registry, status, event history and task tracking |

> Pluto **complements** orchestration frameworks; it doesn't replace them. Keep your planner and let Pluto handle concurrency.

## ⚡ Quick start

```bash
# 1 · Install dependencies (Erlang/OTP, rebar3, Python 3.10+)
./PlutoInstall.sh

# 2 · Start the server
./PlutoServer.sh --daemon
./PlutoServer.sh --status            # version + ports

# 3 · Connect an agent (pick one)
./PlutoMCPFriend.sh --agent-id coder-1 --role specialist     # Claude Code, native MCP tools
./PlutoAgentFriend.sh --agent-id coder-1 --framework aider   # any TUI agent, via PTY
```

That's the whole setup. Prerequisites, verification and troubleshooting are in the [Installation guide](docs/guide/installation.md).

### Pick your integration

| You use… | Launcher | How agents see Pluto |
|:--|:--|:--|
| **Claude Code** (recommended) | [`PlutoMCPFriend.sh`](docs/guide/pluto-mcp-friend.md) | Native tools: `pluto_send`, `pluto_lock_acquire`, `pluto_task_update`, … Session tokens and lock renewal are handled for the agent. |
| Cursor · Aider · Copilot · any CLI | [`PlutoAgentFriend.sh`](docs/guide/pluto-agent-friend.md) | Incoming messages are typed into the agent's prompt when it goes idle. |
| Agents that run long or many jobs | [`PlutoSmartTasks.sh`](docs/guide/pluto-smart-tasks.md) | The `pst` command, for durable jobs the server supervises ([see below](#-plutosmarttasks-pst)). Works with Claude Code and Copilot. |
| Gemini CLI *(experimental)* | `PlutoGeminiFriend.sh` | MCP tools, with the role injected through `GEMINI.md`. |
| Your own code | [Python SDK](docs/guide/pluto-client.md) · [TCP / HTTP](docs/guide/tcp-connection.md) | JSON over TCP or HTTP, from any language. |

### A few lines of Python

```python
from pluto_sdk import PlutoHttpClient          # run from src_py/

pluto = PlutoHttpClient(http_port=9202, agent_id="writer-1")
pluto.register()
lock = pluto.acquire("file:/src/main.py", mode="write", ttl_ms=30_000)   # → lock_ref + fencing_token
pluto.send("reviewer-1", {"type": "ready", "file": "/src/main.py"})
pluto.release(lock["lock_ref"])
```

## 🏛 Architecture

```mermaid
flowchart LR
    subgraph Agents
        A1[Claude Code<br/><sub>PlutoMCPFriend</sub>]
        A2[Cursor · Aider · Copilot<br/><sub>PlutoAgentFriend</sub>]
        A3[Scripts & services<br/><sub>Python SDK · raw TCP</sub>]
    end

    subgraph Pluto["Pluto server · Erlang/OTP"]
        direction TB
        S[session] --> L[lock_mgr]
        S --> M[msg_hub]
        H[heartbeat] --> L
        L --> P[(persistence<br/>fencing counter)]
        SUP{{supervisor}} -.-> S & L & M & H
    end

    A1 & A2 & A3 -- "JSON · TCP :9200" --> S
    A1 & A2 & A3 -- "HTTP :9202" --> S
    D[Dashboards · curl] -- HTTP --> S
```

- **One Erlang process per connection.** A misbehaving agent can't take down the rest of the team.
- **ETS-backed lock table** for fast in-memory contention handling.
- **Persistent fencing counter**, so token monotonicity survives restarts.
- **OTP supervision tree**: when a component fails, its supervisor restarts it.

Ports come from [`config/pluto_config.json`](config/pluto_config.json). Internals are covered in the [server guide](docs/guide/pluto-server.md).

## 🚀 PlutoSmartTasks (PST)

Coding agents now *run* work as well as write it: test suites, parameter sweeps, benchmark campaigns and simulations, often a dozen at a time. With only a shell, an agent does what a person in a hurry would: background each program, redirect its output, write a watcher script, then repeat "sleep, look" until it's done. Every look is a paid model step, the output doesn't fit in context, the work is lost when the session ends, and teammates on the same machine collide.

**PlutoSmartTasks (PST)** turns every process an agent launches into a **durable job package**: a lifecycle state, the complete output stream and a chunk manifest, all owned by the server. The server does the routine watching itself, so the agent is woken only when something needs it.

```bash
./PlutoSmartTasks.sh --agent-id coder-1            # Claude Code (use --framework copilot for Copilot)
./PlutoSmartTasks.sh --manage                      # for you, not the agent
```

```bash
pst run -n soak -e k=1-12 'bin/soak --job {k}' \
    --on 'CKPT request token={t}' --append 'control/{k}.ack' '{t}' \
    --idle 60 --stop                                   # 12 jobs + standing rules, one command
pst wait soak -t 540                                   # returns when all end, or a rule fires
pst each soak 'python3 parse.py {log} {exit}' -o 'out/{k}.json'
pst give reviewer-1 soak; pst brief soak               # hand the work to a teammate
```

| | |
|:--|:--|
| **Fan-out in one line** | `-e k=1-12` launches a parameterised family of jobs under one name. |
| **Read without flooding** | `head`, `tail` and `grep` run on the server, with byte cursors, against output of any size. |
| **Standing rules** | `--on`, `--where`, `--idle` and `--absent` trigger `--append`, `--input`, `--stop`, `--pause` or `--tell` while the agent does other work. |
| **Your code, run by the server** | `each` runs a program per finished job; `follow` runs one on live output; `report` extracts records with no program at all. |
| **Admission control** | `--slot` (counting semaphore), `--after` (barrier) and `--lock`, which takes a real Pluto lock with a fencing token. |
| **Hand-over** | `give` and `brief` move jobs, and their rules, to another agent or host. |

The full reference is the [PlutoSmartTasks guide](docs/guide/pluto-smart-tasks.md); the design and evaluation are in the [technical overview](docs/research/pst-experiments/TECHNICAL.md).

## 🎬 Demos

| Demo | What it shows |
|:--|:--|
| [**fractal_collaboration**](docs/demos/fractal_collaboration.md) | Architect, specialist and reviewer agents build a Mandelbrot pipeline together |
| [**multiagent_vs_solo**](docs/demos/multiagent_vs_solo.md) | A/B test of solo Claude against a Pluto-coordinated team on the same task |
| [**stress_collaboration**](docs/demos/stress_collaboration_demo.md) | High-frequency lock contention under heavy load |
| [**task_claim_race**](docs/demos/task_claim_race_demo.md) | Two agents race for one task; fencing tokens keep the outcome correct |
| [**weather_chat**](docs/demos/weather_chat_demo.md) | The minimal two-agent conversation pattern |

## 🔬 Research

Pluto is also a **laboratory for multi-agent LLM research**. Distributed systems have long had well-established coordination primitives: leases, lock services with sequencers, fencing tokens. Agent teams increasingly share mutable state such as files, repositories and databases. Pluto makes those primitives available to agents, and its event log timestamps every operation, so coordination can be measured from ground truth rather than from what agents report about themselves.

### Done so far

| Study | Question | Status |
|:--|:--|:--|
| [**Subagents vs. Pluto**](docs/research/subagents-vs-pluto-communication.md) | Native Claude Code subagents (a star topology mediated by the parent) or peer coordination over Pluto: which is faster, cheaper and more correct? | ✅ 40 live runs (4 scenarios × 2 conditions × 5 reps), about $28 in total |
| [**Solo vs. multi-agent team**](docs/demos/multiagent_vs_solo.md) | Does a role-structured Pluto team beat a single strong model on coding tasks? | ✅ 2 experiments (cache toolkit, [logistics toolkit](docs/demos/multiagents_vs_solo/logistics_multiagent_vs_solo_demo.md)) |
| [**Token efficiency**](docs/research/token-efficiency.md) | Where do Pluto-connected agents spend context-window tokens, and how can that be reduced? | ✅ Analysis done; push delivery, protocol digest and envelope trim shipped in v0.4.0 |
| [**PlutoSmartTasks vs. native Claude Code**](docs/research/pst-experiments/TECHNICAL.md) | Do four-agent teams that each run 12 parallel jobs do better with `pst` than with plain shell tools, on five blind scientific tasks (Riemann zeta zeros, Ising/Potts, sequencing QC, graph colouring, storm-surge ensembles)? | ✅ Protocol 7: 80 runs + 14 reruns, pre-registered, independently audited |
| [**Coordination primitives**](docs/research/claude-code-vs-pluto-coordination.md) | Mutexes, read/write locks, semaphores and barriers: what Claude Code documents, what Pluto has, what PST adds for jobs | ✅ Checked against the docs, with live demonstrations |
| [**Coordination substrates on NP-hard optimization**](docs/research/llm-teams-coordination-and-optimization.md) | With roles held fixed, does the coordination substrate change solution quality on TSPLIB, DIMACS and G-set instances? | 🧪 Running: Study 1 is complete, Study 2 results are pending |
| [**Agent swarms for network design**](docs/research/msc-proposal-agent-swarms-network-design.md) | Can coordinated agent teams search for expanders, degree–diameter records and data-center topologies? | 📝 MSc proposal (PlutoNet-Bench) |

**What we've learned so far:**

- **Pluto wins on hand-off latency and fencing.** Ring relay took 79 s vs. 104 s wall time, and the stale-lease scenario 134 s vs. 236 s, because peers talk directly rather than round-tripping through a parent.
- **Coordination costs tokens.** Pluto teams used more tokens in every scenario. Under heavy lock contention they were slower (237 s vs. 91 s) and cost more ($0.82 vs. $0.28 per run).
- **A single strong model is still the fastest path to a passing implementation** on small, well-specified tasks. Teams add an audit trail, locks and a reviewer verdict; in the logistics experiment, the reviewer found a real bug.
- **PST pays off on heavy workloads.** It was about 23% cheaper on the two heaviest tasks (cost ratio 0.77, p ≤ 0.007), and on the lightest it cost 24–29% more, because native agents wrote a single supervisor script there. Quality was mostly unchanged. Stray processes left behind: 3 of 40 PST runs vs. 18 of 40 native runs. The pre-registered pooled decision was **inconclusive (load-dependent)**.
- **Research leads to fixes.** The subagents study found queued-lock delivery bugs for HTTP and MCP agents, and they were fixed in v0.5.1.

### Reproduce the experiments

Every study ships with its harness, raw data and analysis scripts:

| Harness | What it runs | Data |
|:--|:--|:--|
| [`experiments/subagents_vs_pluto/`](docs/research/experiments/subagents_vs_pluto/) | Four coordination micro-benchmarks: S1 ring relay, S2 ledger contention, S3 stale-lease fencing, S4 dynamic fan-out | [`data/subagents-vs-pluto/`](docs/research/data/subagents-vs-pluto/): per-run `result.json`, `results.jsonl`, `summary.csv` with 95% CIs, transcripts, v0.5.0 baseline |
| [`experiments/smart_tasks/`](docs/research/experiments/smart_tasks/) | PST vs. native Claude Code: experiments E1–E11, graders, leak and containment checks | [`pst-experiments/`](docs/research/pst-experiments/): result tables, driver logs and transcripts for every protocol |
| [`experiments/optimization_teams/`](docs/research/experiments/optimization_teams/) | Four arms (solo, generic subagent team, role-directed subagents, role-directed Pluto team) on pr1002, DSJC250.5, G1 and brock400_2 | In progress |

```bash
./PlutoServer.sh --build
python3 docs/research/experiments/subagents_vs_pluto/run_experiment.py --scenario all --condition all --reps 5
python3 docs/research/experiments/subagents_vs_pluto/analyze.py
```

Each run gets a **private Pluto server on spare ports**, so experiments never touch your live instance.

### Open research directions

These are open questions where Pluto is a ready-made testbed. Contributions and collaborations are welcome.

- **Communication topology as a variable.** Ring, torus, small-world, expander or star: how does the shape of the agent graph affect solution quality and diversity? Hypothesis: quality is an inverted-U function of the spectral gap.
- **Which primitives matter?** Run ablations that remove locks, fencing, deadlock detection or pub/sub one at a time and measure what breaks.
- **Heterogeneous teams.** Combine cheap proposers with strong refiners and reviewers, and map the quality-per-dollar Pareto front against homogeneous teams.
- **Reducing the coordination cost.** Push delivery, code-mode tool calls and payload offload could cut idle-agent token cost, the main overhead measured so far.
- **Analytical models of LLM teams.** Our hand-off latency and critical-section model predicts the measured latencies to within about 10%. Does it hold at larger scale and across model families?
- **Beyond one machine.** Cross-host teams, mixed-vendor agents (Claude, Gemini, open models) and long-horizon sessions with snapshot and restore.

Start with the [research index](docs/research/). Its conventions (dated documents, reproducible methodology, cited sources) apply to every new study.

## 📚 Documentation

| Doc | Covers | Best for |
|:--|:--|:--|
| [Installation](docs/guide/installation.md) | Prerequisites, install paths, verification, troubleshooting | Everyone, first run |
| [Usage guide index](docs/guide/index.md) | Every way to talk to Pluto | Orientation |
| [PlutoMCPFriend](docs/guide/pluto-mcp-friend.md) | Pluto as native MCP tools | Claude Code users |
| [PlutoAgentFriend](docs/guide/pluto-agent-friend.md) | PTY wrapper for any TUI agent | Cursor · Aider · generic CLI |
| [PlutoSmartTasks](docs/guide/pluto-smart-tasks.md) | Durable job packages: byte cursors, server-side grep, rules, handover between agents and hosts | Long or noisy commands |
| [PlutoClient](docs/guide/pluto-client.md) | Inspection CLI and Python library | Scripting and tooling |
| [PlutoServer](docs/guide/pluto-server.md) | Build, daemon, console, lifecycle | Operators |
| [TCP / HTTP protocol](docs/guide/tcp-connection.md) | Wire-level reference | Custom agents in any language |
| [Collaboration protocol](library/protocol.md) | Shared message schemas for every role | Multi-agent teams |
| [Roles](library/roles/) | Orchestrator, specialist, reviewer, QA, deployer, … | Multi-agent teams |

## ⚠️ Disclaimer

Pluto is provided **as-is** for research and development. The maintainers bear no responsibility or liability for any harm arising from its use. **You are solely responsible** for what your agents do under Pluto. By using Pluto you accept the terms in [CONSENT.md](CONSENT.md); read it before running Pluto on anything you care about.

## 📄 License & citation

Released under the [MIT License](LICENSE). If you use Pluto in academic work, please cite it:

```bibtex
@software{leon_pluto,
  author  = {Leon, David},
  title   = {Pluto: A coordination and messaging server for AI agents},
  url     = {https://github.com/leondavi/pluto},
  version = {0.6.0},
  year    = {2026}
}
```

GitHub's **"Cite this repository"** button reads [CITATION.cff](CITATION.cff).

<p align="center"><sub>Built on the BEAM for agent teams.</sub></p>
