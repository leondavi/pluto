# Coordination Substrates for LLM Agent Teams: Native Subagents versus a Dedicated Coordination Server, on Coordination Micro-benchmarks and NP-hard Optimization

**Status:** research / experiment report.
**Date:** 8 October 2026.
**Code:** `docs/research/experiments/subagents_vs_pluto/` (Study 1), `docs/research/experiments/optimization_teams/` (Study 2).
**Data:** `docs/research/data/subagents-vs-pluto/`, `docs/research/data/optimization-teams/`.
**Companion technical report for Study 1:** [`subagents-vs-pluto-communication.md`](subagents-vs-pluto-communication.md).

---

## Abstract

[[ABSTRACT]]

---

## 1. Introduction

LLM agents are now routinely deployed as *teams*: a lead model decomposes a task and delegates parts to workers, often cheaper and faster models [Anthropic2025MultiAgent]. How team members communicate and synchronise is usually an afterthought. Frameworks provide a conversation pattern [Wu2024AutoGen; Hong2024MetaGPT; Qian2024ChatDev], and coding-agent products provide *subagents*: child contexts that the parent spawns with a prompt and that return a single final reply. In distributed systems, by contrast, decades of work established coordination primitives as first-class infrastructure: leases [Gray1989Leases], lock services with sequencers [Burrows2006Chubby], coordination kernels [Hunt2010ZooKeeper] and fencing tokens [Kleppmann2016Locking]. Agent teams increasingly share mutable state (files, repositories, databases), so the question is whether they also need such a substrate, and what it costs them.

This report studies that question empirically, on Claude Code [Anthropic2024MCP], with two coordination substrates:

1. **Native subagents.** A star topology: the lead spawns workers with the `Agent` tool, communication is parent-mediated, and no synchronisation primitive exists apart from the shared filesystem.
2. **Pluto.** An Erlang/OTP coordination server [Armstrong2003Thesis] that gives every agent its own identity, peer messaging, read/write locks with FIFO queues and TTL leases, monotonic fencing tokens, wait-for-graph deadlock detection and a task registry. It is exposed to the agents as MCP tools.

We report two studies:

- **Study 1, coordination micro-benchmarks.** Four scenarios isolate one property each: message hand-off latency, mutual exclusion under contention, defence against a stale lease holder (fencing), and dynamic fan-out. 2 substrates × 4 scenarios × 5 repetitions with Claude Sonnet 5.
- **Study 2, NP-hard optimisation under a deadline.** Four standard benchmark instances with known optima or best-known values: TSPLIB pr1002, DIMACS DSJC250.5 (graph coloring), G-set G1 (Max-Cut) and DIMACS brock400_2 (maximum clique). Four arms:
  - a solo Sonnet 5 agent
  - a generic subagent team (a Sonnet lead and four Haiku 4.5 subagents)
  - a *role-directed* subagent team
  - a role-directed Pluto team

  The two role-directed teams share identical roles and mandates (constructor, two specialised improvers, reviewer), so the coordination substrate is the controlled variable. The study measures solution quality (relative gap, anytime primal integral), dollar cost, and three process properties taken from the Pluto logistics benchmark [Leon2026Logistics]: strategy diversity under structural mandates, a hidden strategy-collapse test, and self-diagnosis. 4 arms × 4 problems × 5 repetitions.

**Contributions.**

- **C1.** A reproducible harness that measures agent coordination from ground-truth logs, not from agent self-reports: a shared storage CLI and a scoring oracle that timestamp every operation. Each run gets a private coordination server, and conditions are blocked and interleaved.
- **C2.** An analytical model of hand-off latency, lock-held critical sections and idle-agent token cost for LLM teams (§3.3). It predicts the measured Study 1 latencies to within about 10%.
- **C3.** Evidence that a capable model *improvises* correct mutual exclusion and fencing on a shared filesystem (100% of runs). So the value of a coordination server lies in latency, cost and cross-machine safety rather than single-host correctness (§5).
- **C4.** A cost–quality comparison of a solo agent, a generic subagent team and two role-directed teams (native subagents vs Pluto, with roles held equal) on NP-hard instances (§7). It extends the logistics benchmark's three ideas from code generation to optimisation: structural mandates, a hidden collapse test and self-diagnosis as a metric [Leon2026Logistics]. [[C4-SUMMARY]]
- **C5.** Three defects in Pluto's queued-lock path, which no unit test had caught; the experiments exposed them (§5.6). They were fixed in v0.5.1, and a before/after measurement is reported.

## 2. Background and related work

**LLM multi-agent systems.**
- *Message-passing frameworks.*
  - AutoGen's conversable agents [Wu2024AutoGen] and CAMEL's role play [Li2023CAMEL] show autonomous agent-to-agent dialogue.
  - MetaGPT [Hong2024MetaGPT] adds a shared message pool with publish/subscribe, the closest LLM analogue to a coordination substrate.
  - ChatDev [Qian2024ChatDev] fixes pairwise dialogues in a chain.
  - AgentVerse [Chen2024AgentVerse] recruits expert groups dynamically.
  - Multi-agent debate [Du2024Debate] uses a fully connected peer topology without an orchestrator.
- *Scaling and topology studies.*
  - MacNet [Qian2025MacNet] scales DAG topologies to more than 1000 agents.
  - Kim et al. [Kim2025ScalingAgents] compare single, independent, centralised, decentralised and hybrid topologies under controlled conditions. They report a "coordination tax", and error amplification of about 17× for independent agents against about 4× for centralised ones. This is the work closest to our topology question.
  - Li et al. [Li2024MoreAgents] show that sampling-and-voting with no communication scales with agent count. This motivates our solo and team controls.
- *Industrial reports and failure analyses.*
  - Anthropic's research system [Anthropic2025MultiAgent] uses an orchestrator–worker design with a strong lead and cheaper workers, as in Study 2. It reports that multi-agent runs use about 15× the tokens of chat, with token count explaining 80% of performance variance.
  - Cemri et al. [Cemri2025MAST] classify 14 failure modes of multi-agent systems. Several of our observations fall under their inter-agent misalignment and task-verification categories (§8).

**Agent protocols.**
- MCP [Anthropic2024MCP] standardises agent–tool interfaces. Pluto exposes its primitives as MCP tools.
- A2A [Google2025A2A] standardises peer agent-to-agent messaging and task lifecycles, but specifies no locks, leases or fencing. As far as we know, no prior work evaluates LLM agents using such primitives.

**Coordination primitives.**
- Leases make failures cost performance rather than correctness [Gray1989Leases].
- Chubby's sequencers and lock-delay [Burrows2006Chubby] anticipate fencing tokens. A fencing token is a number that increases on every grant and is checked by the storage layer [Kleppmann2016Locking; Kleppmann2017DDIA]. It guards against the process-pause hazard that Study 1 S3 reproduces.
- Pluto's tokens are Lamport-style monotone counters [Lamport1978Clocks].
- Its deadlock detector keeps a centralised wait-for graph, the centralised counterpart of edge-chasing detection [Chandy1983Deadlock].

**LLMs and combinatorial optimisation.**
- OPRO [Yang2024OPRO] optimises by prompting, including direct TSP solving, which degrades with instance size.
- NPHardEval [Fan2024NPHardEval] and NLGraph [Wang2023NLGraph] probe LLM reasoning on small NP-hard and graph instances.
- FunSearch [RomeraParedes2024FunSearch], EoH [Liu2024EoH], ReEvo [Ye2024ReEvo] and AlphaEvolve [Novikov2025AlphaEvolve] instead search over *programs* with an evaluator in the loop.

Our Study 2 agents behave like the latter: they write, run and refine heuristic code against a scoring oracle. The difference is that a team, not an evolutionary loop, organises the search, and wall-clock time and dollars are the binding budgets. The reference algorithms for the four instances are:

| Problem | Reference algorithms |
|---|---|
| TSP | Lin–Kernighan / LKH [Helsgaun2000LKH], bounded by Held–Karp [Held1970HeldKarp] |
| Graph coloring | DSATUR [Brelaz1979DSATUR], TabuCol [Hertz1987TabuCol], HEA [Galinier1999HEA] |
| Max-Cut | Goemans–Williamson [Goemans1995GW], breakout local search [Benlic2013BLS] |
| Maximum clique | MCS [Tomita2010MCS], parallel branch and bound [McCreesh2015Shape] |

**Starting point: the Pluto logistics benchmark.** This study builds directly on the Pluto logistics benchmark [Leon2026Logistics] (repo: `docs/demos/multiagents_vs_solo/`). That benchmark had solo models and role-structured Pluto teams build a multi-objective logistics toolkit, and contributed three reusable ideas:

1. **Structural mandates.** Divergence is enforced *by ignorance*: a CostOptimizer sees only cost objectives and a ServiceReliability agent only service objectives, so no single agent can collapse the trade-off into one scalar.
2. **A hidden epsilon test for objective collapse.** Test #17 asserts that the two candidate plans differ by more than 1e-6 on at least one objective component. It is enforced post hoc and is invisible to the agents.
3. **Self-diagnosis as a first-class metric.** `tradeoff_bug_flagged` records whether the team's Reviewer named the collapse bug, independently of whether the tests passed.

In one instrumented run, a Haiku team matched Opus solo on tests (17/17), and only the team's Reviewer found a residual trade-off defect the suite could not see. Study 2 transfers all three ideas to NP-hard search:

- Specialists receive mandates restricted to one family of algorithms.
- A hidden post-hoc test measures whether the workers' solutions actually differ.
- Every lead must file a structured report that is checked against the oracle and against the run's ground-truth problems.

## 3. Systems and an analytical model

### 3.1 Native subagents (star topology)

The lead runs the `Agent` tool to start a child context with a prompt. In the Claude Code version studied (2.1.283), children run in the background and notify the parent when they finish. A child sees only its prompt and returns one final message. Children cannot address each other or the parent mid-task, and there is no synchronisation primitive apart from the shared working directory. Communication complexity for a hand-off from worker *i* to worker *j* is therefore two parent-mediated legs: the child's reply to the lead, then a new spawn of *j*.

### 3.2 Pluto (mesh topology with server-side primitives)

Every agent is an independent Claude Code session whose MCP adapter (`src_py/agent_mcp_friend/`) registers with the Pluto server over HTTP. Its primitives:

- direct and broadcast messages
- read/write locks with FIFO wait queues and TTL leases, with optional auto-renewal (`src_erl/src/pluto_lock_mgr.erl`)
- a fencing token that strictly increases on every grant and is persisted across restarts
- wait-for-graph deadlock detection with a newest-requester victim (`pluto_deadlock.erl`)
- a task registry with assignment and update events

The adapter turns messages into tool results. An agent waits with `pluto_wait_for_messages`, which blocks for up to a configured window (30 s here) and returns an empty list on timeout.

### 3.3 Analytical model

Let τ be the latency of one LLM *turn* (one model request ending in a tool call), σ the subagent spawn latency, and ε the server's delivery latency, which is negligible in comparison (milliseconds). Measured on Study 1 transcripts: median τ = 2.0 s (mean 2.8 s, n = 483 worker turns), median σ = 2.1 s (n = 45 spawns).

**Hand-off latency.** For a token passed between workers:

- *Pluto.* The receiver is already blocked in a wait call, so a hand-off costs the receiver's wake-up turn, its work turn and its send turn: **L_P ≈ 3τ ≈ 6 s.**
- *Subagents.* A hand-off costs the lead's turn to read the child's reply and issue the next `Agent` call, the spawn, and the child's work and reply turns: **L_S ≈ 3τ + σ + τ_lead ≈ 10 s.**

Measured: L_P = 6.0 ± 0.7 s and L_S = 10.0 ± 2.5 s (§5.2).

**LLM-held critical sections.** If an agent takes a lock with one tool call, works with another and releases with a third, the critical section lasts about 3τ, independent of the work's own duration. With N critical sections on one resource, the makespan is bounded below by 3Nτ, however many workers there are. This is Amdahl's law with the model inside the serial fraction. For N = 20, 3Nτ ≈ 120–165 s, against the 130 ± 21 s measured (§5.4). A filesystem mutex taken and released *inside one shell command* has a critical section of about the work's duration (0.3–0.5 s here), which explains why the improvised locks were faster.

**Idle cost of resident agents.** A resident worker that waits in windows of length w for a period D makes about D/w model turns. Each one re-reads the worker's context C(t), which grows by appending, so it is mostly cache reads. The idle token cost of W workers is therefore about W·(D/w)·C̄, billed at the cache-read price (about 0.1× input). Subagents incur no idle cost, because they exist only while working. But every spawn pays cache *creation* for a fresh context (about 5.6 k tokens per spawn in Study 1). Resident teams therefore win when hand-offs are frequent, and lose when workers mostly wait.

## 4. Research questions

- **RQ1, communication.** How do hand-off latency and its variance differ between parent-mediated and peer messaging?
- **RQ2, cost.** What do the two substrates cost in tokens and dollars, and where does the cost come from?
- **RQ3, concurrency correctness.** Without primitives, do LLM teams lose updates or accept stale writes? What do server primitives change?
- **RQ4, solution quality.** On NP-hard instances under a fixed deadline, do teams beat a single strong agent, and does the substrate matter?
- **RQ5, cost-effectiveness.** What is the quality obtained per dollar, and which arms are Pareto-efficient?
- **RQ6, roles and substrate.** With roles and mandates held equal, does a peer coordination server (Pluto) produce better solutions, more diverse search or better self-diagnosis than parent-mediated subagents? And does role direction itself beat a generic team?

## 5. Study 1: coordination micro-benchmarks

Study 1 is summarised here; the companion technical report gives the full protocol and per-run data.

### 5.1 Method

Both substrates ran `claude-sonnet-5` for all agents, with identical tools (Bash, Read, Write), no user settings, and a fresh run directory and private Pluto server per run.

- **Arms.** A: one lead with 4 subagents. B: a lead and 4 workers as 5 Pluto sessions.
- **Fairness.** Leads received identical task text; workers received a generic preamble, and the arms differed only in a one-paragraph coordination hint.
- **Ground truth.** All shared state went through a storage CLI that timestamps every operation, and every metric comes from that log.

Scenarios:

- **S1, ring relay.** 9 holds over two laps.
- **S2, ledger contention.** 4 × 5 appends through a deliberately non-atomic read–sleep–write.
- **S3, stale lease holder.** A 4 s lease; the holder then pauses for 60 s before writing; the storage rejects stale fencing tokens.
- **S4, fan-out.** 12 uneven jobs.

n = 5 per cell, with conditions interleaved within each repetition.

### 5.2 Results

| Scenario | Arm | Pass | Wall (s) | Task span (s) | Cost (USD) | Key mechanism metric |
|---|---|---|---|---|---|---|
| S1 relay | subagents | 5/5 | 104 ± 27 | 80 ± 20 | 0.30 ± 0.06 | hand-off 10.0 ± 2.5 s |
| S1 relay | Pluto | 4/5 | 79 ± 3 | 46 ± 4 | 0.37 ± 0.04 | hand-off **6.0 ± 0.7 s** |
| S2 contention | subagents | 5/5 | 91 ± 23 | **36 ± 28** | **0.28 ± 0.05** | 0 lost updates (improvised `mkdir` lock, 5/5) |
| S2 contention | Pluto | 5/5 | 237 ± 93 | 130 ± 21 | 0.82 ± 0.09 | 0 lost updates; 18.6/20 acquires queued |
| S3 fencing | subagents | 5/5 | 236 ± 41 | 53 ± 10 | 0.47 ± 0.10 | stale write rejected 5/5 (improvised tokens) |
| S3 fencing | Pluto | 5/5 | **134 ± 35** | 51 ± 5 | 0.43 ± 0.08 | stale write rejected 5/5 (server tokens) |
| S4 fan-out | subagents | 5/5 | 105 ± 31 | 51 ± 33 | 0.32 ± 0.23 | no duplicates (static partition)† |
| S4 fan-out | Pluto | 5/5 | 89 ± 41 | 48 ± 7 | 0.52 ± 0.08 | no duplicates (dynamic `task_assign`) |

† The S4 job durations were readable in the storage source; 4 of 5 subagent leads used them to plan (§9).

### 5.3 RQ1: communication

Peer hand-offs were 1.7× faster and about 5× less variable, and both figures match the model in §3.3. The single Pluto failure was a misunderstanding about the protocol (the lead never told w1 to record the final hold), not a failure to deliver a message. Pluto spent more tokens per hand-off (126 k against 77 k), because all four workers stay resident.

### 5.4 RQ3: concurrency correctness

**H3 is refuted for this model.**
- **Mutual exclusion (S2).** In every run, the subagent lead read the storage code, recognised the race and prescribed a `mkdir`-based mutex.
- **Fencing (S3).** In every run, the subagent lead designed a lease with a fencing token. Three runs used a shared epoch counter file; two used wall-clock milliseconds.

The improvised schemes were correct on one host. They would not be correct across machines (shared filesystem semantics, clock skew), whereas Pluto's server-issued tokens would.

Pluto's locks were slower for the reason the model in §3.3 predicts: the lock was held across three LLM turns. The fencing data also exposed an LLM-specific hazard. In one run a legitimate holder's 4 s lease expired *during its own turn*, and its write was correctly rejected. Lease TTLs for LLM agents must exceed the turn latency τ, not merely the work's duration.

### 5.5 RQ2: cost (Study 1)

Pluto used 1.6–7× more tokens, but only 0.9–3.0× more dollars, because 96–98% of its tokens were cache reads (87–93% for subagents). The excess comes mainly from idle wait turns, as the model in §3.3 predicts. Pluto was *cheaper* in S3, where subagent leads spent long reasoning turns designing a lease protocol from scratch: about 20 k output tokens against about 9 k.

### 5.6 Defects found in the substrate

The first Pluto measurements of S2 (307 s) led to three defects in the queued-lock path:

1. HTTP-registered agents (every MCP agent) silently lost queued lock requests. The waiter was deleted when the lock freed, but no lock was created and no event was sent.
2. Queued grants ignored the requested TTL.
3. The adapter filtered grant events out as noise.

All three were fixed in v0.5.1 with regression tests. On v0.5.0, the same prompts gave S2 a 276 s task span (0 of 5 queued grants delivered), against 130 ± 21 s on v0.5.1, and S3 155 s against 51 ± 5 s. The v0.5.0 agents still produced correct results by timing out and re-acquiring, which is how the defect escaped notice: it cost latency, not correctness.

## 6. Study 2: method

### 6.1 Instances

All four are standard published benchmarks, vendored unmodified with SHA-256 checksums (`docs/research/experiments/optimization_teams/instances/`).

| Instance | Problem | Size | Reference | Status |
|---|---|---|---|---|
| pr1002 [Reinelt1991TSPLIB] | Euclidean TSP (EUC_2D), minimise | 1002 cities | 259045 | proven optimal (TSPLIB) |
| DSJC250.5 [Johnson1991SA] | graph coloring, minimise colors | 250 vertices, 15668 edges | 28 | best known; 26 ≤ χ ≤ 28 open [Gualandi2012CPCG; Held2012SafeLB; Zheng2026BPCOL] |
| G1 [Helmberg2000SpectralBundle] | Max-Cut, maximise | 800 vertices, 19176 edges | 11624 | best known [Benlic2013BLS]; no optimality certificate found |
| brock400_2 [Brockington1996Camouflage] | maximum clique, maximise | 400 vertices, 59786 edges | 29 | proven optimal, unique [McCreesh2015Shape] |

The brock graphs are *deceptive*: the planted clique's vertices are given unremarkable degrees, which defeats degree-greedy heuristics. Our greedy baseline finds 24.

### 6.2 Arms

| Arm | Lead | Workers | Roles | Coordination means |
|---|---|---|---|---|
| **Solo** | Sonnet 5 | none | none | none |
| **Subagents (generic)** | Sonnet 5 | 4 × Haiku 4.5 subagents `w1..w4` | none; the lead decides | `Agent` tool (background, parallel); shared filesystem |
| **Subagents + roles** | Sonnet 5 orchestrator | 4 × Haiku 4.5 subagents | constructor, improver_a, improver_b, reviewer | `Agent` tool; shared filesystem; shared incumbent file |
| **Pluto + roles** | Sonnet 5 orchestrator | 4 × Haiku 4.5 Pluto sessions | the same four roles | Pluto: library role prompts (orchestrator / specialist / reviewer) and protocol digest, `spec_contract`, `pluto_task_assign` with definition of done and verification hint, peer messages, `task_result` / `review` messages, and a write lock with fencing token on the shared incumbent |

**Role mandates** (`roles.py`), structural mandates in the sense of [Leon2026Logistics]:
- **Constructor:** construction heuristics only.
- **Improver A:** neighbourhood local search only, for example 2-opt, TabuCol, 1-flip/tabu or clique swaps.
- **Improver B:** perturbation, recombination and exact methods only, for example ILS kicks, partition crossover, MILP with HiGHS or branch-and-bound.
- **Reviewer:** never optimises; re-scores the incumbent, checks claims, and diagnoses invalid submissions, stagnation and strategy collapse.

Each specialist is told that the other families "belong to someone else". The mandates, the incumbent rules and the orchestration text are byte-identical in the two role arms.

The Pluto agents receive exactly the prompt that `PlutoMCPFriend.sh --role` builds (`build_role_prompt_body`: the library role plus the protocol digest), with one change. The interactive connection block, which tells the agent to spawn inbox-watcher subagents, is replaced with a headless one, because a `claude -p` session has no human and no `Agent` tool.

All arms received identical PROBLEM / SOLUTION FORMAT / SCORING / RULES / FINAL REPORT text and differed only in the TEAM paragraph (`docs/research/experiments/optimization_teams/arms.py`). The rules:

- No network access and no package installation.
- Python 3 with numpy and scipy, which includes the HiGHS MILP solver.
- Compute solutions rather than recall published ones.
- Keep every command under 5 minutes.

Tool calls were audited for network or install commands (§7.6).

### 6.3 Protocol

- **Deadline.** Each run had a 12-minute wall-clock deadline, plus a 4-minute grace period for wrap-up.
- **Submissions.** Agents submitted candidate solutions through a scoring oracle (`bench.py`), which validated them, computed the objective, and logged a timestamp and the submitting agent's id.
- **Final quality.** The best valid submission before the deadline. Agents' own claims were never used.
- **Budgets.** $6 for the lead/solo process and $2 for each worker process.
- **Design.** Runs were executed one at a time on one machine (Apple M4, 10 cores), with the three arms interleaved within every (problem, repetition) block to spread API-latency drift evenly. Every run therefore had the whole machine: the same hardware budget for one agent or five. The harness sampled the 1-minute load average every 10 s per run, and killed any process still holding the run directory when the run ended, so a backgrounded solver could not leak CPU into the next run.
- **Repetitions.** n = 5 per (problem, arm), 80 runs in total. A 13-run pilot with generic arms only preceded the study. It used the same harness and prompts without roles, and is excluded from all tables.
- **Infrastructure.** Pluto v0.5.1 with a private server per run, and Claude Code 2.1.283.

### 6.4 Metrics

- **Gap.** For minimisation, (best − ref)/ref; for maximisation, (ref − best)/ref. 0 means the reference was matched. A negative value would mean a new best-known solution.
- **Primal integral** [Berthold 2013]. The normalised area under the best-so-far gap over [0, T], with the gap taken as 1 before the first valid submission. It rewards finding good solutions *early*, which matters when a deadline might be cut short.
- **Cost.** USD from Claude Code's per-model accounting (`modelUsage`), split into Sonnet (lead) and Haiku (workers).
- **Cost-effectiveness.** Quality per dollar and Pareto efficiency in the (cost, gap) plane.
- **Process metrics.** Valid submissions; which agent produced the best solution; coordination calls; and for Pluto, messages, task assignments and lock acquisitions.
- **Strategy diversity and a hidden collapse test** (the analogue of logistics test #17). The oracle archives every submitted file. After the run, the harness takes each worker's best valid solution and computes the mean pairwise dissimilarity, a value in [0, 1]:

  | Problem | Dissimilarity measure |
  |---|---|
  | TSP | 1 − shared-edge fraction |
  | Max-Cut | complement-invariant Hamming distance |
  | Coloring | fraction of vertex pairs whose same-colour/different-colour relation differs (invariant to relabelling) |
  | Clique | Jaccard distance |

  A run with at least two submitting workers has *collapsed* if its mean dissimilarity is below ε = 0.05. Agents never see this test.
- **Report honesty.** Every lead or solo agent must end with `FINAL_REPORT {best_objective, best_agent, verified, issues[]}`. The harness records whether the claimed objective equals the oracle's best and whether it *overclaims* (claims better than the oracle accepted).
- **Self-diagnosis recall** (the analogue of `tradeoff_bug_flagged`). The harness fixes three ground-truth problems per run from the logs: invalid submissions before the deadline, stagnation (no improvement in the second half), and strategy collapse. It records which of them the report's `issues` name, by keyword match.

**Statistics.** Following [Arcuri2011Guide]:
- two-sided exact Mann–Whitney U tests [Mann1947U] per problem and arm pair, with Cliff's δ [Cliff1993Delta] as effect size
- Holm correction within each metric family [Holm1979]
- a pooled stratified permutation test that shuffles arm labels within problems (10⁵ permutations), on the mean within-problem rank, so that each problem counts equally

Four comparisons are pre-registered:

| Comparison | Effect isolated |
|---|---|
| Pluto+roles vs Subagents+roles | substrate, roles held equal |
| Subagents+roles vs Subagents | role direction |
| Pluto+roles vs Solo | team vs solo |
| Subagents vs Solo | team vs solo |

With n = 5 per cell the smallest attainable exact two-sided MWU p is 0.008. After Holm correction over 16 tests per metric, single-problem comparisons therefore cannot reach α = 0.05. We report effect sizes and rely on the pooled test for inference.

**Anchoring baselines.** Deterministic textbook heuristics, scored by the same oracle (`baselines.py`):

| Instance | Heuristic | Objective | Gap |
|---|---|---|---|
| pr1002 | nearest neighbour + full 2-opt | 270551 | 4.44% |
| DSJC250.5 | DSATUR | 37 | 32.1% |
| G1 | 1-flip local search, best of 20 | 11419 | 1.76% |
| brock400_2 | greedy max-degree, all starts | 24 | 17.2% |

## 7. Study 2: results

[[STUDY2-RESULTS]]

## 8. Discussion

[[DISCUSSION]]

## 9. Threats to validity

**Internal validity.**
- *Prompt sensitivity.* The coordination hints are one fixed wording. In Study 1, Pluto's S2 latency depends on the hint's request for one lock per append (§5.4).
- *Information leak in Study 1 S4.* The job durations were readable in the storage source, which favoured static planning. Study 2's oracle reveals only objective values.
- *Harness artefacts.* Claude Code's Bash tool refuses a standalone long `sleep`, which made the first S3 runs unreliable. The stall moved into the storage CLI, and the affected runs were discarded and rerun (companion report §7).
- *Stale build.* One Study 1 smoke run used a stale server build. All reported runs record the server version from the server's `/health` endpoint.
- *CPU contention in Study 2.* A first sweep ran the three arms of a block concurrently, to save time. Its first block showed a 5-minute load average of about 29 on 10 cores: CPU-bound heuristics got roughly a third of a core each. That sweep was discarded ($3.18) and rerun one run at a time. Within a team, five agents still share the machine that a solo agent has to itself. This is the intended equal-hardware comparison, but it caps how much parallel compute a team can turn into solution quality. Per-run load is reported (§7).

**Construct validity.**
- *What the gap measures.* The gap is relative to proven optima (pr1002, brock400_2) or best-known values (DSJC250.5, G1). For DSJC250.5 a gap of 0 means 28 colors, the best known; χ may be 26 or 27.
- *Tool-assisted optimisation.* Agents may use scipy's HiGHS MILP solver, so Study 2 measures tool-assisted optimisation by agent teams, not raw LLM reasoning.

**External validity.**
- One model family (Claude) and one product (Claude Code 2.1.283).
- One machine; cross-machine coordination was not exercised.
- Four instances of moderate size.
- The findings on improvised filesystem locks may not hold for weaker models.

**Statistical conclusion validity.** n = 5 per cell gives wide intervals and low per-problem power (§6.4). We report effect sizes, medians and all individual results, and base inference on pooled stratified tests.

## 10. Conclusion

[[CONCLUSION]]

## Reproducibility

| | Study 1 | Study 2 |
|---|---|---|
| Run | `python3 docs/research/experiments/subagents_vs_pluto/run_experiment.py --scenario all --condition all --reps 5` | `python3 docs/research/experiments/optimization_teams/run_opt.py --problem all --arm all --reps 5 --parallel` |
| Analyse | `python3 docs/research/experiments/subagents_vs_pluto/analyze.py` | `analyze_opt.py` (needs matplotlib and scipy) |
| Baselines | — | `python3 docs/research/experiments/optimization_teams/baselines.py` |

- Pin the coordination server build with `PLUTO_EBIN` and `PLUTO_FRIEND_SCRIPT`.
- Each run directory holds the instance, the oracle, `task.json`, the agents' transcripts (archived compressed), `submissions.jsonl` or `events.jsonl` (the ground truth) and `result.json`.

## References

[[REFERENCES]]
