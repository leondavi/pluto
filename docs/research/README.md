# Pluto Research Notes

Analysis and proposal documents — investigations into how Pluto behaves in the
field and how it should evolve. Nothing here describes shipped behavior; when a
proposal is implemented, its design graduates to `docs/technical/` and the
research doc gains a status note pointing there.

## Contents

| Document | Topic |
|---|---|
| [token-efficiency.md](token-efficiency.md) | Where Pluto-connected agents spend context-window tokens, a survey of state-of-the-art remedies (MCP 2026-07-28, prompt caching, code-mode tool calling, notification-driven delivery), and proposals grouped by whether they eliminate a token class outright (A), shrink what remains (B), or track protocol/interop (C). |
| [msc-proposal-agent-swarms-network-design.md](msc-proposal-agent-swarms-network-design.md) | MSc thesis proposal: Pluto as a laboratory for LLM agent teams working on network-design problems (PlutoNet-Bench), covering conditions, metrics, an analytical model and a 12-month work plan. |
| [subagents-vs-pluto-communication.md](subagents-vs-pluto-communication.md) | A live experiment comparing a 4-worker team coordinated by native Claude Code subagents with one coordinated over Pluto. It measures relay latency, tokens, cost, wall time and correctness under lock contention, stale-lease fencing and dynamic fan-out. It also reports the queued-lock delivery bugs the experiment found, fixed in v0.5.1. |
| [pst-experiments/TECHNICAL.md](pst-experiments/TECHNICAL.md) | PlutoSmartTasks (PST): why it exists, how it is built on Pluto, its features, and the controlled study of four-agent Claude teams with and without PST on five blind scientific tasks (protocol 7, 8 pairs per task, independently audited). Pre-registered pooled decision: inconclusive (load-dependent). Per task: about a quarter cheaper on the heaviest workloads, a quarter to a third more expensive on the lightest, quality mostly unchanged, and far fewer stray processes. The directory holds the result tables, driver logs and transcripts. |
| [llm-teams-coordination-and-optimization.md](llm-teams-coordination-and-optimization.md) | Coordination substrates for LLM agent teams: native subagents against Pluto on coordination micro-benchmarks (Study 1, complete) and on NP-hard optimization under a deadline (Study 2: TSPLIB, DIMACS and G-set instances; results pending). Includes an analytical model of hand-off latency and idle-agent token cost. |
| [claude-code-vs-pluto-coordination.md](claude-code-vs-pluto-coordination.md) | Mutexes, read/write locks, semaphores and barriers: what Claude Code documents, what the Pluto server has, and what PlutoSmartTasks v0.6.0 adds for jobs (`--slot`, `--after`, `--lock`), with live demonstrations and measurements. |

## Conventions

- Date each document and mark its status (`research / proposal`).
- Cite sources as links; cite repo code as `path:line`.
- State measurement methodology so numbers can be reproduced later.
