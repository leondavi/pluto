# Coordinated LLM Agent Teams as a Search Engine for Hard Network-Design Problems

### An M.Sc. Research Proposal using Pluto as the Experimental Substrate

**Status:** research / proposal. **Date:** October 2026.
**Field:** Computer Science — Multi-Agent Systems × Combinatorial Optimization × Network Topology.
**Duration:** 12 months (full-time M.Sc. thesis track; an 18-month part-time variant is given in §11).
**Framework:** [Pluto](../../README.md) v0.4.x — Erlang/OTP coordination and messaging server for AI agents.

---

## Abstract

Large language models (LLMs) have recently produced verifiable new results in
combinatorics when embedded in an *evolutionary program-search loop*: FunSearch
improved cap-set lower bounds, and AlphaEvolve improved a range of
constructions and algorithms. These systems share one architecture — a
centralized database of programs, many samplers, and an automatic evaluator —
but the *organization of the compute* (how many agents, in which roles, talking
over which communication graph, under which concurrency discipline) has been
treated as an engineering detail rather than a research variable.

This thesis makes it the research variable. We use Pluto — a coordination server
that gives heterogeneous agents locks, leases, fencing tokens, deadlock
detection, task tracking, topic pub/sub and a durable event log — as a
controllable *laboratory* for multi-agent compute, and we point that laboratory
at a family of hard problems from network design whose quality is cheap to
verify and whose optima are bounded by classical graph theory:

1. **Spectral expander construction** — d-regular graphs on n vertices with
   second eigenvalue as close as possible to the Alon–Boppana bound
   2√(d−1);
2. **The degree–diameter problem** — the largest graph of maximum degree d and
   diameter k, against the Moore bound and the published table of records;
3. **Throughput-optimal data-center topologies** — switch-level graphs of fixed
   radix maximizing max-concurrent-flow throughput and failure resilience,
   against Jellyfish, Xpander, Slim Fly and fat-tree baselines;
4. **Bottleneck discovery** — sparsest cut / minimum bisection of a given
   topology, the dual view of expansion.

The study asks three questions of increasing depth: *(i)* at a fixed token
budget, when does a coordinated team beat a single strong model and
best-of-N independent sampling? *(ii)* does the **communication topology of
the agents themselves** — star, ring, complete, small-world, or a random
expander — change solution quality and diversity, as the theory of rumour
spreading and island-model evolution predicts? *(iii)* which coordination
primitives (fenced writes to a shared elite archive, leases on compute,
deadlock detection) are load-bearing, and which are overhead? The pleasing
self-reference — expander theory is used both as the *object* of search and as
a *design principle* for the searchers — is the thesis's central idea.

Expected contributions are a reproducible benchmark with exact verifiers, an
empirical characterization of compute-organization trade-offs for agentic
discovery, a small set of Pluto extensions (enforced communication topologies,
coordination metrics), and — as a stretch goal — new or matched constructions
on open parameter settings.

---

## 1. Introduction and motivation

### 1.1 Two observations

**Observation 1: agentic discovery works, but its compute organization is
unstudied.** FunSearch [RP24] and AlphaEvolve [N25] demonstrate that pairing an
LLM with an automatic evaluator and an evolutionary archive can discover
constructions that beat decades of human work. PatternBoost [CEWW24] and
Wagner's cross-entropy method [W21] show the same for graph-theoretic
counterexamples with smaller learned models. Every one of these systems
hard-codes a particular organization: islands with periodic resets, a fixed
sampler pool, a fixed prompt-sampling rule. Meanwhile, the LLM multi-agent
literature (debate [D24], "more agents" [L24], MacNet [Q25], GPTSwarm [Z24])
shows that *how agents are wired together* changes outcomes, and that
multi-agent systems fail in characteristic, classifiable ways [C25] — but it
studies mostly QA, coding and reasoning benchmarks whose success signal is
noisy or judged by another LLM.

**Observation 2: network design is an ideal testbed.** Many core problems in
network topology are NP-hard or open, yet every candidate solution is
*verifiable exactly and cheaply* (an eigenvalue computation, a BFS, a linear
program) and is *bounded from above by theory* (Alon–Boppana, the Moore bound,
path-length bounds on throughput). That combination — hard to find, easy to
check, with a known ceiling — is exactly what lets us measure a search process
rather than argue about it. The problems are also practically relevant:
expander-based topologies (Jellyfish [S12], Xpander [V16]) and
degree–diameter-optimal topologies (Slim Fly [BH14]) are serious contenders
for data-center and HPC interconnects.

### 1.2 Why Pluto

Most multi-agent frameworks bundle planning, tool use and communication into a
single runtime, which makes it hard to vary the *coordination layer* while
holding everything else fixed. Pluto is deliberately the opposite: it plans
nothing and provides only coordination primitives over a language-agnostic
TCP/HTTP protocol. That makes it a clean experimental substrate:

| Experimental need | Pluto mechanism (existing) |
|---|---|
| Shared elite archive without lost updates | Exclusive write locks + monotonic **fencing tokens** (`pluto_lock_mgr`, persistent counter) |
| Bounded compute per agent | **Leases** with TTL, heartbeat-driven auto-release (`pluto_lease`, `pluto_heartbeat`) |
| Detecting coordination pathologies | **Wait-for graph** cycle detection with victim selection (`pluto_deadlock`) |
| Controllable communication graph | **Topic pub/sub** — agent *i* publishes on `island.i`, subscribes to its neighbours (`pluto_msg_hub`) |
| Dependency-aware work distribution | Task assign/update/list with DAG gating (`pluto_task_*`) |
| Role specialization | Role library: orchestrator, specialist, experiment-runner, evaluator, reviewer, data-steward (`library/roles/`) |
| Instrumentation for analysis | Durable JSON-lines **event log** and atomic counters (`pluto_event_log`, `pluto_stats`) |
| Heterogeneous agents | Claude Code (MCP), Gemini, Aider/Cursor (PTY), and plain Python clients on one bus |
| Checkpointing long runs | Agent snapshot / restore |

Pluto's own prior experiments (`docs/demos/multiagent_vs_solo.md`) already
found that on well-specified coding tasks a single strong model wins on speed,
while teams pay a "collaboration tax" that buys auditability and review — and
that unrestricted reviewer tools can silently *mask* coordination failures.
Those findings motivate this proposal: we need tasks where the search space is
large enough that parallel exploration can matter, and where success is
measured by an exact verifier rather than by a test suite any single model can
pass.

### 1.3 Research gap

To our knowledge, no prior work jointly:

- treats the **inter-agent communication topology as an independent variable**
  in an LLM-driven *discovery* loop with an exact verifier;
- measures the **marginal value of concrete concurrency primitives** (locks,
  fencing, leases) in such a loop rather than assuming a single-process
  database;
- benchmarks agentic search against **theoretical ceilings** (rather than only
  against other heuristics) on network-design objectives.

---

## 2. Background

### 2.1 Spectral graph theory and expanders

Let G be a d-regular graph on n vertices with adjacency eigenvalues
d = λ₁ ≥ λ₂ ≥ … ≥ λₙ, and let λ(G) = max(|λ₂|, |λₙ|). The **edge expansion**
(Cheeger constant) is

  h(G) = min_{S ⊂ V, |S| ≤ n/2} |∂S| / |S|.

The discrete Cheeger inequality [A86, HLW06] ties it to the spectral gap:

  (d − λ₂) / 2  ≤  h(G)  ≤  √( 2d (d − λ₂) ).

The **Alon–Boppana bound** [Ni91] states λ₂ ≥ 2√(d−1) − o(1) as n → ∞, so no
infinite family can beat 2√(d−1). Graphs attaining λ(G) ≤ 2√(d−1) are
**Ramanujan**. Explicit Ramanujan families exist for d − 1 a prime power
[LPS88, Ma88]; bipartite Ramanujan graphs exist for every degree [MSS15].
Random d-regular graphs are *nearly* Ramanujan, λ ≤ 2√(d−1) + ε with high
probability [F08], and recent work indicates a constant fraction of them
(≈ 69%) are exactly Ramanujan as n grows [HMY24]. Consequently the
interesting regime for search is **finite n and specific (n, d)**, where the
best achievable λ is not known and where random graphs fluctuate above the
bound.

Expansion matters to networking because it lower-bounds bisection bandwidth,
upper-bounds diameter (O(log n / log(d/λ))), controls random-walk mixing time,
and governs resilience to edge failures [HLW06].

### 2.2 The degree–diameter problem

For maximum degree d and diameter k, the **Moore bound** is

  n ≤ M(d, k) = 1 + d · Σ_{i=0}^{k−1} (d−1)^i.

Moore graphs attaining it exist only for a handful of cases (e.g. Petersen,
d = 3, k = 2, n = 10; Hoffman–Singleton, d = 7, k = 2, n = 50 [HS60]; and
possibly d = 57, k = 2). For most (d, k) the largest graph is unknown; a
community-maintained table records the best constructions, many of which are
**Cayley graphs** or **voltage-graph lifts** found by computer search
[MS13]. This problem is the combinatorial core of low-diameter interconnects:
Slim Fly [BH14] builds directly on McKay–Miller–Širáň graphs approaching the
Moore bound for k = 2. A closely related problem is the **cage problem**
(smallest d-regular graph of girth g) [EJ13].

### 2.3 Topology throughput

For a switch graph G with link capacities and a traffic matrix T, the
**throughput** θ(G, T) is the largest scalar such that θ·T is routable — a
max-concurrent multicommodity-flow LP. Under uniform traffic, since each unit
of flow between a pair at distance ℓ consumes at least ℓ units of capacity,

  θ ≤ C_total / ( F · ⟨ℓ⟩ ),

where C_total is the total directed capacity, F the number of flows and ⟨ℓ⟩
the mean shortest-path length; combined with the lower bound on ⟨ℓ⟩ for
d-regular graphs [CCK74] this gives a topology-independent ceiling, and random
regular graphs come within a few percent of it [S12, J16]. Worst-case
(permutation) traffic, oblivious routing [R08] and failure resilience
[K17] make the design problem harder and less studied. Fat-tree [AF08] and
Dragonfly [K08] are the production baselines.

### 2.4 Cuts and partitioning

Computing h(G), the sparsest cut, or the minimum bisection is NP-hard; the
best polynomial approximation for sparsest cut is O(√log n) via SDP [ARV09],
building on the O(log n) multicommodity-flow approach [LR99]. Practical
partitioners (METIS [KK98], spectral bisection) give no optimality guarantee.
Finding the bottleneck of a candidate topology is therefore itself a hard,
verifiable subproblem — and the adversarial counterpart of P1/P3.

### 2.5 LLM-driven discovery and multi-agent systems

- **Program search.** FunSearch [RP24] evolves *programs that generate
  constructions* rather than constructions directly, which compresses the
  search space and yields interpretable outputs; AlphaEvolve [N25] extends the
  loop to whole codebases and an ensemble of models. OPRO [Y24] uses an LLM as
  a black-box optimizer from a trajectory of (solution, score) pairs.
- **Test-time compute scaling.** Repeated sampling with a verifier exhibits
  log-linear coverage gains [B24]; compute-optimal allocation between
  sampling and refinement depends on problem difficulty [Sn24].
- **Multi-agent LLM systems.** Debate improves reasoning [D24]; ensembling via
  sampling-and-voting scales with agent count [L24]; DAG-structured agent
  networks exhibit a collaborative scaling law that depends on topology
  [Q25]; agent graphs can be optimized directly [Z24]; failures cluster into
  specification, inter-agent misalignment and verification categories [C25].
  Engineering frameworks include MetaGPT [H24] and AutoGen [Wu23].
- **Classical precedents.** Blackboard architectures [E80] and asynchronous
  teams (A-Teams) of heuristic agents sharing solution memories [T98] are the
  pre-LLM ancestors of this design; island-model evolutionary algorithms show
  that migration topology governs the diversity/convergence trade-off [AT02];
  quality-diversity archives (MAP-Elites [MC15]) maintain niches rather than a
  single elite.

### 2.6 Information spreading on graphs

If the agents form a communication graph G_c on K nodes and an improvement
discovered at one agent propagates by push–pull gossip, the time for it to
reach all agents is O(log K / φ(G_c)) rounds, where φ is the conductance
[CLP10]; averaging-based consensus converges at a rate set by the spectral gap
of the gossip matrix [BGPS06]. A well-connected G_c propagates good ideas fast
— and, by the same token, homogenizes the population fast. This tension is
the theoretical heart of RQ2.

---

## 3. Research questions and hypotheses

**RQ1 — Compute organization.** At a matched budget B (tokens and wall-clock),
how does solution quality compare across: (a) a single strong model, (b)
best-of-N independent sampling with the same verifier, (c) a single-process
FunSearch-style loop, and (d) a Pluto-coordinated multi-role team?

- *H1a.* On P1–P3, (c) and (d) dominate (a) and (b) beyond a problem-dependent
  budget threshold B*; below B*, (a) wins (consistent with Pluto's prior
  results on small coding tasks).
- *H1b.* A heterogeneous team (cheap proposers, strong refiner/reviewer)
  achieves a better quality-per-dollar Pareto front than any homogeneous team.

**RQ2 — Communication topology.** For K proposer agents organized as islands,
does the topology G_c of the migration graph (empty, ring, 2-D torus,
Watts–Strogatz small-world, random d_c-regular expander, complete, star via an
orchestrator) affect best-found quality and archive diversity?

- *H2a.* Best-found quality is an **inverted-U function of the spectral gap**
  of G_c: the empty graph wastes discoveries, the complete graph collapses
  diversity, and sparse expanders (small degree, large gap) sit near the
  optimum.
- *H2b.* Time-to-adoption of an improvement scales with
  log K / φ(G_c), as the gossip model predicts, and the measured adoption
  curve can be fitted from the Pluto event log.
- *H2c.* The star topology (central orchestrator) — the default for most agent
  frameworks — is dominated by a decentralized expander topology at K ≥ 8.

**RQ3 — Coordination primitives.** Which Pluto primitives are load-bearing?

- *H3a.* Without fenced writes to the shared archive, concurrent updates
  produce measurable lost or stale writes at K ≥ 4, degrading quality.
- *H3b.* Leases on verifier compute reduce idle time relative to a free-for-all,
  with the effect growing with verifier cost (largest on P3's LP).
- *H3c.* Coordination overhead (prompt tokens spent on protocol, messages,
  waits) is a significant but sub-linear fraction of total cost; its share
  can be predicted from K and the degree of G_c.

**RQ4 — Discovery (stretch).** Can the system match the best-known values on
benchmark instances, and produce at least one verified construction that
matches or improves a best-known value on an instance where it was not given
the answer?

---

## 4. Problem suite ("PlutoNet-Bench")

Every problem has (i) an exact, deterministic verifier running in a separate
process the agents cannot modify; (ii) a theoretical bound used to report the
**bound gap**; (iii) classical baselines; (iv) graded instance sizes.

### P1. Spectral expander construction

- **Input:** (n, d), n·d even.
- **Output:** a simple d-regular graph on n vertices (edge list or generator
  program).
- **Objective:** minimize λ(G); secondary: maximize girth.
- **Verifier:** regularity/simplicity check; eigenvalues via dense
  `numpy.linalg.eigvalsh` for n ≤ 2,000, `scipy.sparse.linalg.eigsh` above.
- **Bound / gap:** 2√(d−1) (Alon–Boppana); report λ(G) − 2√(d−1), and the
  finite-n refinement where appropriate.
- **Baselines:** best of M random regular graphs (configuration model); LPS
  where (n, d) permits; random and greedy 2-lifts [BL06]; simulated annealing with
  degree-preserving double-edge swaps [KGV83].
- **Instances:** d ∈ {3, 4, 5, 7, 8}, n ∈ {50, 100, 250, 500, 1000, 2000}.

### P2. Degree–diameter

- **Input:** (d, k).
- **Output:** a graph of max degree ≤ d and diameter ≤ k; ideally a program
  emitting it (e.g. a group and generating set for a Cayley graph, or a base
  graph with voltage assignment).
- **Objective:** maximize n.
- **Verifier:** all-pairs BFS (O(n·m)); isomorphism-invariant hashing via
  `nauty` canonical labelling [MP14] to deduplicate.
- **Bound / gap:** Moore bound M(d, k); best-known table value [MS13].
- **Baselines:** published records; random search over Cayley graphs of small
  groups; greedy vertex addition.
- **Instances:** *calibration* — known optima such as (3, 2) = 10,
  (7, 2) = 50, (3, 3) = 20, (3, 4) = 38; *main* — mid-table entries for
  d ∈ {3, …, 8}, k ∈ {2, …, 5}; *open* — selected entries where the best
  known value is far from the Moore bound.

### P3. Data-center topology design

- **Input:** N switches, radix r, servers per switch s (so r − s network
  ports), optional cost model (cables, port count), failure budget f.
- **Output:** switch-level graph respecting port limits.
- **Objectives:** (a) uniform-traffic throughput θ_U; (b) worst-case
  permutation throughput θ_P (heuristic adversarial matrix, e.g.
  longest-matching); (c) mean θ_U after f random link failures; multi-objective
  front over (θ, cost).
- **Verifier:** max-concurrent-flow LP via HiGHS for N ≤ ~200;
  path-restricted (k-shortest-paths) LP above; same code for every candidate.
- **Bound / gap:** path-length throughput bound of §2.3.
- **Baselines:** fat-tree (where parameters fit), Jellyfish, Xpander,
  Slim Fly, Dragonfly.
- **Instances:** N ∈ {32, 64, 128, 256}, r ∈ {16, 32, 64}.

### P4. Bottleneck discovery (adversarial)

- **Input:** a topology (from the baselines or from another team's archive).
- **Output:** a vertex subset S.
- **Objective:** minimize |∂S|/|S| (or the bisection width).
- **Verifier:** trivial edge count.
- **Bound:** spectral lower bound (d − λ₂)/2 and exact value by ILP for
  n ≤ ~60.
- **Baselines:** spectral sweep cut, METIS, Kernighan–Lin.
- **Role in the thesis:** P4 pits a "red team" against P1/P3 "blue team"
  outputs, testing whether multi-agent attack finds bottlenecks that spectral
  certificates miss — and whether blue teams that read red-team findings
  produce more robust designs.

### 4.1 Contamination control

LLMs may have memorized famous constructions (Petersen, Hoffman–Singleton,
LPS). We control for this by (i) reporting calibration instances separately
from the main results; (ii) running *disguised* variants — the same objective
phrased as "sensor mesh placement" with relabelled parameters — and comparing
performance; (iii) favouring parameters for which no named construction exists.

---

## 5. System design on Pluto

### 5.1 Roles

| Role | Library role | Responsibilities | Tools |
|---|---|---|---|
| **Orchestrator** | `orchestrator.md` | Allocates budget, seeds islands, creates tasks, enforces stopping rules | Pluto tasks, ledger |
| **Proposer** ×K | `specialist.md` | Reads archive samples, writes generator programs or graph mutations | Python sandbox (no network) |
| **Runner** | `experiment-runner.md` | Executes proposals under time/memory limits, emits graph files | Sandbox, `cluster:` / `gpu:` leases |
| **Verifier** | `evaluator.md` | Runs the frozen verifier, canonicalizes, scores, rejects invalid outputs | Read-only on proposals; sole writer of scores |
| **Archivist** | `data-steward.md` | Maintains the elite / MAP-Elites archive `dataset:archive-P<i>@v<n>` | Holds archive write lock |
| **Reviewer** | `reviewer.md` | Checks claimed improvements: re-verifies, checks novelty, inspects generator for reward hacking | **Read-only tools** (lesson from Exp. 2 in `multiagent_vs_solo.md`) |
| **Red team** (P4) | `specialist.md` variant | Attacks archive topologies with cut-finding | Same sandbox |

The verifier is never an LLM. LLMs only *propose* and *review*; numbers come
from code.

### 5.2 Data flow

```
             ┌───────────────────────── Pluto (Erlang/OTP) ─────────────────────────┐
             │  tasks · locks+fencing · leases · topics island.* · event log · stats │
             └────────┬───────────────┬──────────────────┬───────────────┬───────────┘
                      │               │                  │               │
   Orchestrator ──task_assigned──► Proposer_i ──program──► Runner ──graph──► Verifier
        ▲                             ▲   │                                   │
        │                             │   └── publish(island.i, elite) ──►    │ score
        │       subscribe(island.j)   │        neighbours in G_c              ▼
        └──── evaluation_report ◄──── Archivist ◄── fenced write(dataset:archive) ──┘
                                          │
                                          └──► Reviewer (read-only) ── review ──► Orchestrator
```

Messages reuse the existing protocol types (`task_assigned`, `task_result`,
`experiment_result`, `evaluation_report`, `review`) so that agent prompts need
no new schema beyond a `score` field and a `graph_ref`.

### 5.3 Realizing the communication topology G_c

Agent *i* publishes elites on topic `island.i` and subscribes to
`island.j` for every neighbour j ∈ N_{G_c}(i). The orchestrator generates G_c
(e.g. with `networkx.random_regular_graph(d_c, K)`) and assigns
subscriptions at session start. Because `pluto_policy` currently enforces ACLs
only on lock acquisition, compliance on topics is presently prompt-enforced.
**Planned extension E1:** topic-level ACLs in `pluto_policy` so that
publish/subscribe outside G_c is rejected and logged — making the topology a
hard experimental control rather than a request. Violations in the
unenforced condition become a measured outcome in their own right (agent
"protocol drift").

### 5.4 Concurrency discipline on the archive

- Writes to `dataset:archive-P<i>` require an exclusive lock; the archivist
  stamps every record with the **fencing token**, and the archive store rejects
  any write whose token is lower than the last accepted one.
- **Ablation A-lock:** optimistic writes with no lock (last-writer-wins).
- **Ablation A-fence:** locks but no fencing check — exposes stale writes after
  lease expiry (e.g. a proposer whose heartbeat stalled during a long LLM call).
- Verifier compute is gated by leases on `cluster:local:verifier` slots;
  **Ablation A-lease** removes them.

### 5.5 Planned Pluto extensions

| Id | Extension | Rationale |
|---|---|---|
| E1 | Topic ACLs in `pluto_policy` | Enforce G_c (§5.3) |
| E2 | Per-agent token/cost ledger reported via `task_result.metrics`, aggregated in `pluto_stats` | Budget matching across conditions |
| E3 | Event-log export → analysis notebook (adoption curves, wait-for graphs, lock hold times) | RQ2b, RQ3 |
| E4 | Read-only role profile for Reviewer/Verifier in the MCP friend | Prevent the reviewer-does-the-work failure mode |
| E5 | Fenced-write helper for file/dataset resources in the Python client | Reusable beyond this thesis |

Each extension is small (est. < 300 lines), useful upstream, and keeps Pluto's
"coordinates but never plans" design principle intact.

---

## 6. Methodology

### 6.1 Conditions

| Code | Description | Pluto |
|---|---|---|
| S-strong | One frontier model, iterative self-refinement with verifier feedback | no |
| S-bestN | N independent samples from a cheaper model, keep best | no |
| FS-1 | Single-process FunSearch-style loop (islands in one process, in-memory DB) | no |
| T-star | Team, orchestrator hub, proposers never talk directly | yes |
| T-G(d_c) | Team, decentralized islands on topology G_c ∈ {empty, ring, torus, WS, RR(d_c), complete} | yes |
| T-hetero | T-G with mixed model tiers (cheap proposers, strong refiner) | yes |
| + ablations | A-lock, A-fence, A-lease, A-review (no reviewer), A-prog (direct graphs instead of programs), A-tools (no classical local-search tool) | yes |

### 6.2 Budget matching

All conditions on an instance receive the same **budget B** in cost units,
computed from provider-reported input, cached-input and output tokens at list
price, plus verifier CPU-seconds converted at a fixed rate. Coordination
overhead (protocol prompts, messages — quantified for Pluto in
`docs/research/token-efficiency.md`) is *charged to the team*, never
subtracted. Each run records an **anytime curve**: best score vs. cumulative
cost. Primary budgets: B ∈ {0.25, 1, 4} × B₀ with B₀ calibrated in the pilot
so that S-strong plateaus before 4B₀.

### 6.3 Metrics

- **Quality:** best score; bound gap (P1: λ − 2√(d−1); P2: (M(d,k) − n)/M(d,k);
  P3: 1 − θ/θ_bound); normalized area under the anytime curve.
- **Diversity:** number of non-isomorphic archive members within ε of the
  best (via `nauty` canonical forms); spectral-distance dispersion of the
  archive; generator-program diversity (AST edit distance).
- **Propagation (RQ2b):** for each archive improvement, time and hop-count
  until ≥ 50% / 100% of agents have seeded from it, reconstructed from the
  event log.
- **Coordination (RQ3):** lock wait time; lock hold time; lease expiries;
  rejected stale writes; deadlocks detected; messages per improvement;
  coordination-token share of total cost; MAST failure categories [C25] coded
  from transcripts on a sample of runs (two coders, Cohen's κ reported).
- **Cost:** tokens, dollars, wall-clock, verifier CPU.

### 6.4 Statistics

LLM runs are stochastic and expensive, so the design is explicit about power.
Each (condition, instance, budget) cell gets **≥ 5 seeds** in the main study
and ≥ 10 for the key RQ2 comparison on a reduced instance set. We report
medians with bootstrap 95% CIs, use paired Wilcoxon signed-rank tests across
instances with Holm–Bonferroni correction, and fit H2a's inverted-U with a
quadratic in the spectral gap of G_c (with a likelihood-ratio test against the
linear model). The pilot (Phase 1) estimates variance to fix final seed counts.

### 6.5 Validity threats

- *Model drift:* pin model versions; record provider and date; rerun a fixed
  calibration cell monthly.
- *Prompt confounds:* all conditions share the same proposer prompt template;
  only the coordination section differs. Prompts are versioned in the repo.
- *Verifier exploits:* outputs are re-verified by the reviewer path on a
  separate process; generator programs run sandboxed without network or
  write access to the verifier; any score improvement > 3σ over the
  running archive triggers manual inspection.
- *Open-weights replication:* a reduced RQ2 replication with an open-weights
  model served locally, so that the central claim does not depend on a single
  proprietary provider.

---

## 7. A simple analytical model (thesis chapter)

To make H2a precise rather than anecdotal, the thesis will develop and test a
stylized model:

- K agents on G_c; each agent performs local search whose per-step improvement
  probability decays with the age of its current incumbent ("exhaustion").
- Migration: each round, with probability p, an agent adopts the best
  incumbent among its neighbours.
- Diversity: measured by the number of distinct incumbents (basins).

Under push–pull gossip, adoption of a global best takes Θ(log K / φ(G_c))
rounds [CLP10], while the expected number of distinct basins decays at a rate
increasing in the spectral gap. The model predicts an optimal gap
γ*(K, p, exhaustion rate) — the inverted-U of H2a. We will (i) derive γ* in a
mean-field approximation, (ii) validate it by simulation with *non-LLM*
agents (simulated annealing workers on P1) over the same Pluto bus — a cheap
experiment that also stress-tests the infrastructure — and (iii) test whether
LLM agents follow the same curve. A mismatch is itself a finding: it would
indicate that LLM proposers transmit something other than incumbents
(e.g. *ideas* such as "try Cayley graphs of PSL(2,q)") that spreads
differently.

---

## 8. Work plan

| Phase | Months | Work | Deliverable |
|---|---|---|---|
| 0. Foundations | 1 | Literature review; reproduce random-regular and Jellyfish/Xpander baselines; verifier implementations with unit tests against known graphs | Lit-review chapter; `plutonet-bench` verifiers |
| 1. Infrastructure & pilot | 2–3 | Extensions E1–E5; non-LLM SA swarm on Pluto (§7 validation); pilot of S-strong vs T-star on P1 small instances; variance estimate | Working harness; pilot report; final seed counts |
| 2. RQ1 study | 4–5 | All conditions on P1, P2 (calibration + main), P3 small | RQ1 results chapter draft |
| 3. RQ2 study | 6–7 | Topology sweep on P1 and P2; analytical model fit; open-weights replication | RQ2 chapter; workshop paper draft |
| 4. RQ3 study | 8 | Primitive ablations; coordination-cost model; MAST coding | RQ3 chapter |
| 5. Adversarial & discovery | 9–10 | P4 red/blue loop; extended budget runs on open P2/P1 instances (RQ4) | Discovery log; verified constructions (if any) |
| 6. Writing | 11–12 | Thesis writing, artifact packaging, defence | Thesis; public benchmark release; paper submission |

**Milestone gates.** End of month 3: harness reproduces baseline numbers and
the SA swarm shows a measurable topology effect (otherwise RQ2 is reframed
around protocol overhead and RQ1 is expanded). End of month 7: at least one
statistically significant result on RQ1 or RQ2.

---

## 9. Resources and budget

| Item | Estimate | Notes |
|---|---|---|
| LLM API usage | 1.5–3 k USD (planning range) | Dominated by RQ2 sweep; prompt caching of shared role/protocol prefixes reduces repeated input cost substantially; pilot fixes exact figure |
| Compute | One workstation (≥ 16 cores, 64 GB RAM) | Verifiers are CPU-bound; LP for P3 is the heaviest |
| Optional GPU | 1× 24–48 GB GPU | Only for the open-weights replication |
| Software | Pluto, Python 3.10+, NumPy/SciPy, NetworkX, HiGHS, nauty/pynauty, SageMath (group constructions) | All open source |

If the budget is tighter, the RQ2 sweep is moved to a smaller model tier
first (H1b predicts cheap proposers carry most of the search anyway), and
P3 is restricted to N ≤ 64.

---

## 10. Risks and mitigations

| Risk | Likelihood | Impact | Mitigation |
|---|---|---|---|
| Teams never beat S-strong at feasible budgets | Medium | High | That is a publishable negative result if budget-matched; characterize B* and coordination cost; shift emphasis to RQ2/RQ3 which are relative comparisons within teams |
| No topology effect for LLM agents | Medium | Medium | Report the SA-swarm effect and the discrepancy (§7); analyze idea-level vs incumbent-level transmission |
| Cost overrun | Medium | Medium | Hard budget ledger (E2); reduced instance grid; cheaper tiers for sweeps |
| Verifier exploitation / invalid "discoveries" | Low–Med | High | Independent re-verification, canonical forms, sandbox, manual audit of every RQ4 claim |
| Memorization inflates P2 results | Medium | Medium | Calibration vs main split; disguised variants (§4.1) |
| Pluto bugs under load | Low | Medium | Stress demos already exist; SA swarm in Phase 1 exercises the bus before LLM spend |
| No new records (RQ4) | High | Low | RQ4 is explicitly a stretch goal; the thesis stands on RQ1–RQ3 |

---

## 11. Part-time variant (18 months)

Phases 0–1 stretch to months 1–5, each study phase gains one month, and
writing occupies months 16–18. Scope is unchanged; the open-weights
replication becomes optional.

---

## 12. Expected contributions

1. **PlutoNet-Bench:** four network-design problems with exact verifiers,
   theoretical bounds, baselines, graded instances and contamination controls —
   a benchmark for agentic discovery where success is unambiguous.
2. **An empirical map of compute organization** for LLM-driven search:
   budget-matched comparisons of solo, sampling, single-process evolutionary,
   and coordinated-team configurations, with anytime curves.
3. **Evidence on agent communication topology** — whether expander-wired agent
   teams outperform hub-and-spoke ones, with an analytical model connecting
   the result to gossip/conductance theory.
4. **A cost model of coordination primitives**, quantifying what locks,
   fencing and leases buy in a discovery loop and what they cost in tokens.
5. **Upstream Pluto improvements** (E1–E5): enforced topic topologies, cost
   ledger, analysis export, read-only reviewer profiles, fenced-write helper.
6. **Possibly**, new or matched graph constructions, each released with its
   generator program and an independent verification script.

Target venues: a workshop at NeurIPS/ICML on agents or AI-for-math; HotNets for
the topology-design angle; a full paper (AAMAS or a networking venue) if RQ2
yields a clean result.

---

## 13. Ethics, reproducibility and responsible use

- **Reproducibility:** every run stores model id, date, prompts, seeds, Pluto
  version, event log and the full archive; all verifiers and generator
  programs are released. Results that depend on proprietary models are
  flagged, and the open-weights replication covers the main RQ2 claim.
- **Energy and cost:** budgets are reported in tokens, dollars and CPU-hours;
  prompt caching and small model tiers are used wherever the design permits.
- **Agent safety:** generated code runs sandboxed with no network access and
  no write access outside its scratch directory; agents operate under Pluto's
  [CONSENT.md](../../CONSENT.md) terms. No production networks are touched.
- **Attribution:** novelty claims are checked against the literature and the
  public records table before being reported; LLM contribution to any
  construction is stated explicitly.

---

## 14. Thesis outline

1. Introduction
2. Background: spectral graph theory, degree–diameter, topology throughput, LLM discovery, multi-agent systems
3. Pluto as an experimental substrate (design, extensions E1–E5)
4. PlutoNet-Bench: problems, verifiers, bounds, baselines
5. RQ1 — Compute organization
6. RQ2 — Communication topology (incl. analytical model)
7. RQ3 — Coordination primitives and their cost
8. Adversarial loops and discovery attempts
9. Discussion, limitations, future work
10. Conclusion
- Appendices: prompts, verifier specs, full result tables, discovered constructions

---

## 15. Future work beyond the thesis

- **Learned topologies:** let the orchestrator rewire G_c online (GPTSwarm-style
  [Z24]) and ask whether it rediscovers expanders.
- **Routing, not just topology:** semi-oblivious routing schemes [R08] as a
  generator-program target.
- **Other verifiable network problems:** cages [EJ13], coding-theoretic
  constructions for erasure codes, and quantum LDPC codes whose Tanner graphs
  require expansion.
- **Fault-tolerant agent teams:** apply the expansion lens to Pluto's own
  resilience — how many agent crashes a given G_c tolerates before the search
  fragments.

---

## Appendix A. Notation

| Symbol | Meaning |
|---|---|
| G = (V, E), n = \|V\| | Candidate network graph |
| d | Degree (regular) or maximum degree |
| λ₂, λ(G) | Second-largest adjacency eigenvalue; max(\|λ₂\|, \|λₙ\|) |
| h(G) | Edge expansion (Cheeger constant) |
| M(d, k) | Moore bound |
| θ(G, T) | Max-concurrent-flow throughput under traffic T |
| K | Number of proposer agents |
| G_c | Inter-agent communication graph |
| φ(G_c), γ(G_c) | Conductance and spectral gap of G_c |
| B | Budget in cost units |

## Appendix B. Example proposer task payload

```json
{
  "type": "task_assigned",
  "task": {
    "id": "t-p1-n500-d4.017",
    "title": "Propose an improved generator for 4-regular graphs on 500 vertices",
    "problem": "P1",
    "instance": {"n": 500, "d": 4},
    "objective": "minimize lambda(G); bound 2*sqrt(3) = 3.4641",
    "archive_sample": {"resource": "dataset:archive-P1@v42", "k": 4, "policy": "fitness-proportional"},
    "neighbour_topics": ["island.3", "island.7", "island.11"],
    "output": "python function generate() -> list[tuple[int,int]]",
    "limits": {"cpu_s": 60, "mem_mb": 2048, "network": false}
  },
  "constraints": {"budget_units": 120},
  "acceptance_criteria": ["valid d-regular simple graph", "verifier score reported by evaluator only"]
}
```

## Appendix C. Pilot experiment (month 2–3)

- **Instances:** P1 with (n, d) ∈ {(100, 3), (250, 4), (500, 4)}.
- **Conditions:** S-strong, S-bestN, T-star (K = 4), T-RR(3) (K = 8),
  plus the SA swarm on ring / RR(3) / complete with K = 16.
- **Seeds:** 3 per cell.
- **Outputs:** anytime curves, per-cell variance, coordination-cost share,
  first estimate of B*, go/no-go on the milestone gate in §8.

---

## References

- [A86] N. Alon. Eigenvalues and expanders. *Combinatorica* 6(2), 1986.
- [AF08] M. Al-Fares, A. Loukissas, A. Vahdat. A scalable, commodity data center network architecture. *SIGCOMM*, 2008.
- [ARV09] S. Arora, S. Rao, U. Vazirani. Expander flows, geometric embeddings and graph partitioning. *JACM* 56(2), 2009.
- [AT02] E. Alba, M. Tomassini. Parallelism and evolutionary algorithms. *IEEE Trans. Evolutionary Computation* 6(5), 2002.
- [B24] B. Brown et al. Large language monkeys: Scaling inference compute with repeated sampling. arXiv, 2024.
- [BL06] Y. Bilu, N. Linial. Lifts, discrepancy and nearly optimal spectral gap. *Combinatorica* 26(5), 2006.
- [BGPS06] S. Boyd, A. Ghosh, B. Prabhakar, D. Shah. Randomized gossip algorithms. *IEEE Trans. Information Theory* 52(6), 2006.
- [BH14] M. Besta, T. Hoefler. Slim Fly: A cost effective low-diameter network topology. *SC*, 2014.
- [C25] M. Cemri et al. Why do multi-agent LLM systems fail? arXiv, 2025.
- [CCK74] V. G. Cerf, D. D. Cowan, R. C. Mullin, R. G. Stanton. A lower bound on the average shortest path length in regular graphs. *Networks* 4(4), 1974.
- [CEWW24] F. Charton, J. Ellenberg, A. Z. Wagner, G. Williamson. PatternBoost: Constructions in mathematics with a little help from AI. arXiv, 2024.
- [CLP10] F. Chierichetti, S. Lattanzi, A. Panconesi. Rumour spreading and graph conductance. *SODA*, 2010.
- [D24] Y. Du, S. Li, A. Torralba, J. Tenenbaum, I. Mordatch. Improving factuality and reasoning in language models through multiagent debate. *ICML*, 2024.
- [E80] L. Erman, F. Hayes-Roth, V. Lesser, D. R. Reddy. The Hearsay-II speech-understanding system. *ACM Computing Surveys* 12(2), 1980.
- [EJ13] G. Exoo, R. Jajcay. Dynamic cage survey. *Electronic J. Combinatorics*, Dynamic Survey DS16, 2013.
- [F08] J. Friedman. A proof of Alon's second eigenvalue conjecture and related problems. *Memoirs of the AMS* 195(910), 2008.
- [H24] S. Hong et al. MetaGPT: Meta programming for a multi-agent collaborative framework. *ICLR*, 2024.
- [HLW06] S. Hoory, N. Linial, A. Wigderson. Expander graphs and their applications. *Bull. AMS* 43(4), 2006.
- [HMY24] J. Huang, T. McKenzie, H.-T. Yau. Ramanujan property and edge universality of random regular graphs. arXiv, 2024.
- [HS60] A. J. Hoffman, R. R. Singleton. On Moore graphs with diameters 2 and 3. *IBM J. Res. Dev.* 4(5), 1960.
- [J16] S. A. Jyothi, A. Singla, P. B. Godfrey, A. Kolla. Measuring and understanding throughput of network topologies. *SC*, 2016.
- [K08] J. Kim, W. J. Dally, S. Scott, D. Abts. Technology-driven, highly-scalable dragonfly topology. *ISCA*, 2008.
- [K17] S. Kassing, A. Valadarsky, G. Shahaf, M. Schapira, A. Singla. Beyond fat-trees without antennae, mirrors, and disco-balls. *SIGCOMM*, 2017.
- [KGV83] S. Kirkpatrick, C. D. Gelatt, M. P. Vecchi. Optimization by simulated annealing. *Science* 220(4598), 1983.
- [KK98] G. Karypis, V. Kumar. A fast and high quality multilevel scheme for partitioning irregular graphs. *SIAM J. Sci. Comput.* 20(1), 1998.
- [L24] J. Li, Q. Zhang, Y. Yu, Q. Fu, D. Ye. More agents is all you need. *TMLR*, 2024.
- [LPS88] A. Lubotzky, R. Phillips, P. Sarnak. Ramanujan graphs. *Combinatorica* 8(3), 1988.
- [LR99] T. Leighton, S. Rao. Multicommodity max-flow min-cut theorems and their use in designing approximation algorithms. *JACM* 46(6), 1999.
- [Ma88] G. A. Margulis. Explicit group-theoretical constructions of combinatorial schemes and their application to the design of expanders and concentrators. *Problems of Information Transmission* 24(1), 1988.
- [MC15] J.-B. Mouret, J. Clune. Illuminating search spaces by mapping elites. arXiv, 2015.
- [MP14] B. D. McKay, A. Piperno. Practical graph isomorphism, II. *J. Symbolic Computation* 60, 2014.
- [MS13] M. Miller, J. Širáň. Moore graphs and beyond: A survey of the degree/diameter problem. *Electronic J. Combinatorics*, Dynamic Survey DS14, 2013.
- [MSS15] A. Marcus, D. A. Spielman, N. Srivastava. Interlacing families I: Bipartite Ramanujan graphs of all degrees. *Annals of Mathematics* 182(1), 2015.
- [N25] A. Novikov et al. AlphaEvolve: A coding agent for scientific and algorithmic discovery. Google DeepMind / arXiv, 2025.
- [Ni91] A. Nilli. On the second eigenvalue of a graph. *Discrete Mathematics* 91(2), 1991.
- [Q25] C. Qian et al. Scaling large-language-model-based multi-agent collaboration. *ICLR*, 2025.
- [R08] H. Räcke. Optimal hierarchical decompositions for congestion minimization in networks. *STOC*, 2008.
- [RP24] B. Romera-Paredes et al. Mathematical discoveries from program search with large language models. *Nature* 625, 2024.
- [S12] A. Singla, C.-Y. Hong, L. Popa, P. B. Godfrey. Jellyfish: Networking data centers randomly. *NSDI*, 2012.
- [Sn24] C. Snell, J. Lee, K. Xu, A. Kumar. Scaling LLM test-time compute optimally can be more effective than scaling model parameters. arXiv, 2024.
- [T98] S. Talukdar, L. Baerentzen, A. Gove, P. de Souza. Asynchronous teams: Cooperation schemes for autonomous agents. *J. Heuristics* 4(4), 1998.
- [V16] A. Valadarsky, G. Shahaf, M. Dinitz, M. Schapira. Xpander: Towards optimal-performance datacenters. *CoNEXT*, 2016.
- [W21] A. Z. Wagner. Constructions in combinatorics via neural networks. arXiv:2104.14516, 2021.
- [Wu23] Q. Wu et al. AutoGen: Enabling next-gen LLM applications via multi-agent conversation. arXiv, 2023.
- [Y24] C. Yang et al. Large language models as optimizers. *ICLR*, 2024.
- [Z24] M. Zhuge et al. GPTSwarm: Language agents as optimizable graphs. *ICML*, 2024.

**Internal references:** `README.md`; `library/protocol.md`; `library/roles/`;
`docs/demos/multiagent_vs_solo.md`; `docs/research/token-efficiency.md`;
`src_erl/src/pluto_lock_mgr.erl`, `pluto_deadlock.erl`, `pluto_msg_hub.erl`,
`pluto_policy.erl`, `pluto_event_log.erl`, `pluto_stats.erl`.
