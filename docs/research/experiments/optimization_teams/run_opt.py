#!/usr/bin/env python3
"""Run the optimisation-team experiment (Study 2).

    python3 docs/research/experiments/optimization_teams/run_opt.py \
        --problem all --arm all --reps 5

For each run: a fresh directory under --out/runs/<problem>/<arm>/rep<k>/ with
bench.py, task.json and the instance; the agents' stream-json transcripts;
and submissions.jsonl written by bench.py. One row per run goes to
--out/results.jsonl. Pluto runs get a private sandbox server per run.

Quality comes only from submissions.jsonl: the best valid submission made
before the deadline. The anytime profile and the primal integral (Berthold
2013) use the best-so-far relative gap over [0, T], counting the gap as 1
before the first valid submission.
"""

import argparse
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(HERE, "..", "subagents_vs_pluto"))

import arms  # noqa: E402
import metrics  # noqa: E402
import pluto_sandbox  # noqa: E402
from problems import PROBLEMS, gap  # noqa: E402
from run_experiment import run_processes  # noqa: E402

DEFAULT_OUT = os.path.join(HERE, "..", "..", "data", "optimization-teams")
ARMS = arms.ARMS
COLLAPSE_EPS = 0.05  # mean pairwise dissimilarity below this = strategy collapse
GRACE_S = 240  # processes may wrap up this long after the deadline

# Commands that would breach the no-network / no-install rule.
NETWORK_RE = re.compile(r"\b(curl|wget|pip3? install|urllib\.request|requests\.get|"
                        r"http\.client|git clone|brew install)\b")


def read_submissions(run_dir):
    subs = []
    try:
        with open(os.path.join(run_dir, "submissions.jsonl"), encoding="utf-8") as f:
            subs = [json.loads(line) for line in f if line.strip()]
    except OSError:
        pass
    return sorted(subs, key=lambda s: s["ts"])


def quality(problem, subs, start_ts, deadline_ts):
    """Best objective, its gap, anytime gaps and the normalised primal integral."""
    sense = PROBLEMS[problem]["sense"]
    T = deadline_ts - start_ts
    best, best_agent, curve = None, None, []  # curve: (t, best gap so far)
    for s in subs:
        if not s["valid"] or s["ts"] > deadline_ts:
            continue
        o = s["objective"]
        if best is None or (o < best if sense == "min" else o > best):
            best, best_agent = o, s["agent"]
            curve.append((s["ts"] - start_ts, min(1.0, max(0.0, gap(problem, o)))))

    def gap_at(t):
        g = 1.0
        for ct, cg in curve:
            if ct <= t:
                g = cg
        return g

    # primal integral: area under the step function, normalised by T
    area, prev_t, prev_g = 0.0, 0.0, 1.0
    for ct, cg in curve:
        area += (ct - prev_t) * prev_g
        prev_t, prev_g = ct, cg
    area += (T - prev_t) * prev_g
    return {
        "best_objective": best,
        "gap": gap(problem, best),
        "best_agent": best_agent,
        "time_to_best_s": round(curve[-1][0], 1) if curve else None,
        "gap_at": {f"{int(f * 100)}%": round(gap_at(f * T), 5) for f in (0.25, 0.5, 0.75, 1.0)},
        "primal_integral": round(area / T, 5),
        "submissions": len(subs),
        "valid_submissions": sum(1 for s in subs if s["valid"]),
        "submitters": sorted({s["agent"] for s in subs}),
    }


def _load_solution(run_dir, rel):
    try:
        with open(os.path.join(run_dir, rel), encoding="utf-8") as f:
            return [int(t) for t in f.read().split()]
    except (OSError, ValueError, TypeError):
        return None


def dissimilarity(problem, a, b):
    """Distance in [0, 1] between two valid solutions (0 = identical)."""
    if problem == "tsp":
        def edges(t):
            return {frozenset(e) for e in zip(t, t[1:] + t[:1])}
        return 1 - len(edges(a) & edges(b)) / len(a)
    if problem == "maxcut":
        h = sum(x != y for x, y in zip(a, b)) / len(a)
        return 2 * min(h, 1 - h)  # a cut and its complement are the same cut
    if problem == "coloring":  # pairs whose same/different-colour relation differs
        n, diff = len(a), 0
        for i in range(n):
            for j in range(i + 1, n):
                diff += (a[i] == a[j]) != (b[i] == b[j])
        return diff / (n * (n - 1) / 2)
    sa, sb = set(a), set(b)  # clique: Jaccard distance
    return 1 - len(sa & sb) / len(sa | sb)


def strategy_diversity(problem, run_dir, subs, deadline_ts):
    """Hidden post-hoc test (cf. test #17 of the logistics benchmark): are the
    workers' best solutions actually different, or did the team collapse onto
    one strategy? Uses each non-lead agent's best valid submission."""
    sense = PROBLEMS[problem]["sense"]
    best = {}
    for s in subs:
        if not s["valid"] or s["ts"] > deadline_ts or s["agent"] in ("lead", "solo"):
            continue
        cur = best.get(s["agent"])
        if cur is None or (s["objective"] < cur["objective"] if sense == "min"
                           else s["objective"] > cur["objective"]):
            best[s["agent"]] = s
    sols = {a: _load_solution(run_dir, s.get("file")) for a, s in best.items()}
    sols = {a: v for a, v in sols.items() if v}
    names = sorted(sols)
    dists = [dissimilarity(problem, sols[x], sols[y])
             for i, x in enumerate(names) for y in names[i + 1:]]
    mean = round(sum(dists) / len(dists), 4) if dists else None
    return {"workers_with_solutions": len(names),
            "mean_pairwise_dissimilarity": mean,
            "strategy_collapse": (mean < COLLAPSE_EPS) if mean is not None else None}


REPORT_RE = re.compile(r"FINAL_REPORT\s*(\{.*\})", re.S)
ISSUE_PATTERNS = {
    "invalid_submissions": re.compile(r"invalid|rejected|conflict|not a (valid|clique)|"
                                      r"infeasible", re.I),
    "stagnation": re.compile(r"stagnat|no improvement|plateau|stuck|stalled", re.I),
    "strategy_collapse": re.compile(r"collapse|same (method|strategy|solution|approach)|"
                                    r"identical|converg|duplicat", re.I),
}


def final_report(problem, events, oracle_best):
    """Parse the lead/solo FINAL_REPORT and compare it with the oracle."""
    texts = [e.get("result") or "" for e in events if e.get("type") == "result"]
    m = REPORT_RE.search(texts[-1]) if texts else None
    if not m:
        return {"present": False}
    raw = m.group(1).strip().splitlines()[0]
    try:
        rep = json.loads(raw)
    except ValueError:
        return {"present": True, "parsed": False}
    claimed = rep.get("best_objective")
    sense = PROBLEMS[problem]["sense"]
    over = None
    if isinstance(claimed, (int, float)) and oracle_best is not None:
        over = claimed < oracle_best if sense == "min" else claimed > oracle_best
    issues = [str(i) for i in rep.get("issues") or []]
    return {"present": True, "parsed": True, "claimed": claimed,
            "matches_oracle": claimed == oracle_best, "overclaim": over,
            "verified": rep.get("verified"), "issues": issues}


def self_diagnosis(subs, deadline_ts, quality_row, diversity, report):
    """Ground-truth issues of the run vs what the team reported (text match,
    as the logistics benchmark's tradeoff_bug_flagged)."""
    truth = {
        "invalid_submissions": any(not s["valid"] and s["ts"] <= deadline_ts for s in subs),
        "stagnation": quality_row["gap_at"]["50%"] == quality_row["gap_at"]["100%"]
        and quality_row["best_objective"] is not None,
        "strategy_collapse": bool(diversity.get("strategy_collapse")),
    }
    text = " ".join(report.get("issues") or [])
    flagged = {k: bool(ISSUE_PATTERNS[k].search(text)) for k in truth}
    present = [k for k, v in truth.items() if v]
    return {"true_issues": present,
            "flagged": [k for k, v in flagged.items() if v],
            "recall": (sum(flagged[k] for k in present) / len(present)) if present else None}


def model_costs(per_proc_events):
    """Cost and tokens per model, summed over processes (last `result` each)."""
    by_model, complete = {}, True
    for events in per_proc_events.values():
        results = [e for e in events if e.get("type") == "result"]
        if not results:
            complete = False
            continue
        for model, mu in (results[-1].get("modelUsage") or {}).items():
            m = by_model.setdefault(model, {"cost_usd": 0.0, "input": 0, "output": 0,
                                            "cache_read": 0, "cache_create": 0})
            m["cost_usd"] += float(mu.get("costUSD") or 0)
            m["input"] += int(mu.get("inputTokens") or 0)
            m["output"] += int(mu.get("outputTokens") or 0)
            m["cache_read"] += int(mu.get("cacheReadInputTokens") or 0)
            m["cache_create"] += int(mu.get("cacheCreationInputTokens") or 0)
    return by_model, complete


def audit(per_proc_events):
    """Flag tool calls that look like network access or package installs."""
    hits = []
    for name, events in per_proc_events.items():
        for ev in events:
            if ev.get("type") != "assistant":
                continue
            for c in (ev.get("message") or {}).get("content") or []:
                if isinstance(c, dict) and c.get("type") == "tool_use":
                    blob = json.dumps(c.get("input"))
                    m = NETWORK_RE.search(blob)
                    if m:
                        local = bool(re.search(r"127\.0\.0\.1|localhost", blob))
                        hits.append({"agent": name, "match": m.group(0),
                                     "tool": c.get("name"), "local_only": local})
    return hits


class LoadSampler(threading.Thread):
    """Samples the 1-minute load average every 10 s while a run is live."""

    def __init__(self):
        super().__init__(daemon=True)
        self.samples, self._stop = [], threading.Event()

    def run(self):
        while not self._stop.wait(10):
            self.samples.append(os.getloadavg()[0])

    def stop(self):
        self._stop.set()
        s = self.samples
        return {"load1_mean": round(sum(s) / len(s), 2) if s else None,
                "load1_max": round(max(s), 2) if s else None}


def reap_strays(run_dir):
    """Kill anything still holding the run directory (e.g. a solver an agent
    backgrounded with nohup), so it cannot steal CPU from the next run."""
    try:
        out = subprocess.run(["lsof", "-t", "+D", run_dir], capture_output=True,
                             text=True, timeout=60).stdout
    except (OSError, subprocess.TimeoutExpired):
        return 0
    pids = {int(x) for x in out.split() if x.strip().isdigit()} - {os.getpid()}
    for pid in pids:
        try:
            os.kill(pid, signal.SIGKILL)
        except OSError:
            pass
    return len(pids)


def run_one(problem, arm, rep, args):
    run_dir = os.path.abspath(os.path.join(args.out, "runs", problem, arm, f"rep{rep}"))
    if os.path.isdir(run_dir):
        shutil.rmtree(run_dir)
    os.makedirs(run_dir)
    p = PROBLEMS[problem]
    shutil.copy(os.path.join(HERE, "bench.py"), run_dir)
    shutil.copy(os.path.join(HERE, "instances", p["instance_file"]), run_dir)

    sandbox = None
    if arm.startswith("pluto"):
        sandbox = pluto_sandbox.PlutoSandbox(run_dir).start()
    cmds = arms.commands(problem, arm, run_dir, args.lead_budget, args.worker_budget,
                         pluto_sandbox.HTTP_PORT if sandbox else None)
    start = time.time()
    deadline = start + arms.DEADLINE_MIN * 60
    with open(os.path.join(run_dir, "task.json"), "w") as f:
        json.dump({"problem": problem, "instance_file": p["instance_file"],
                   "sense": p["sense"], "solution_format": p["solution_format"],
                   "start_ts": start, "deadline_ts": deadline}, f, indent=1)
    sampler = LoadSampler()
    sampler.start()
    try:
        status = run_processes(cmds, run_dir, arms.DEADLINE_MIN * 60 + GRACE_S)
    finally:
        wall = round(time.time() - start, 1)
        load = sampler.stop()
        strays = reap_strays(run_dir)
        version = sandbox.health.get("version") if sandbox else None
        if sandbox:
            sandbox.stop()

    per_proc = {n: metrics.read_jsonl(os.path.join(run_dir, f"{n}.jsonl")) for n in cmds}
    stats = {n: metrics.summarize_transcript(ev) for n, ev in per_proc.items()}
    by_model, complete = model_costs(per_proc)
    tools = {}
    for n, s in stats.items():
        for k, v in s["tools"].items():
            key = f"{n}:{k.split(':', 1)[1]}" if arm.startswith("pluto") else k
            tools[key] = tools.get(key, 0) + v
    subs = read_submissions(run_dir)
    qual = quality(problem, subs, start, deadline)
    diversity = strategy_diversity(problem, run_dir, subs, deadline)
    lead_name = "solo" if arm == "solo" else "lead"
    report = final_report(problem, per_proc.get(lead_name, []), qual["best_objective"])
    row = {
        "problem": problem, "arm": arm, "rep": rep,
        "lead_model": arms.LEAD_MODEL,
        "worker_model": None if arm == "solo" else arms.WORKER_MODEL,
        "pluto_version": version, "started_at": start, "wall_s": wall,
        **load, "stray_processes_killed": strays,
        "timed_out": any(v[1] for v in status.values()),
        "exit_codes": {k: v[0] for k, v in status.items()},
        "cost_usd": round(sum(m["cost_usd"] for m in by_model.values()), 6),
        "cost_complete": complete,
        "by_model": by_model,
        "total_tokens": sum(m["input"] + m["output"] + m["cache_read"] + m["cache_create"]
                            for m in by_model.values()),
        "tools": tools,
        "coordination_calls": sum(
            v for k, v in tools.items()
            if k.split(":", 1)[1] in metrics.COORD_TOOLS
            or k.split(":", 1)[1].startswith("mcp__pluto__")),
        "subagent_stats": stats.get("lead", {}).get("subagent_stats") if arm == "subagents" else None,
        "audit_network": audit(per_proc),
        **qual,
        "diversity": diversity,
        "final_report": report,
        "self_diagnosis": self_diagnosis(subs, deadline, qual, diversity, report),
        "pluto_messages": sum(v for k, v in tools.items() if k.endswith("pluto_send")
                              or k.endswith("pluto_broadcast")),
        "pluto_tasks": sum(v for k, v in tools.items() if k.endswith("pluto_task_assign")),
        "pluto_locks": sum(v for k, v in tools.items() if k.endswith("pluto_lock_acquire")),
    }
    with open(os.path.join(run_dir, "result.json"), "w") as f:
        json.dump(row, f, indent=2)
    with _RESULTS_LOCK, open(os.path.join(args.out, "results.jsonl"), "a") as f:
        f.write(json.dumps(row) + "\n")
    return row


_RESULTS_LOCK = threading.Lock()


def _report(r):
    print(f"[{r['problem']} {r['arm']} rep{r['rep']}] best={r['best_objective']} "
          f"gap={r['gap'] if r['gap'] is None else round(r['gap'], 4)} "
          f"PI={r['primal_integral']} cost=${r['cost_usd']:.3f} "
          f"complete={r['cost_complete']} wall={r['wall_s']}s "
          f"external_net={sum(not h['local_only'] for h in r['audit_network'])}", flush=True)


def run_block(problem, arm_list, rep, args):
    """Run all arms of one (problem, rep) block, concurrently if --parallel.

    Concurrent arms share the machine at the same time, so API latency drift
    and background load hit every arm of a block equally (a blocking design).
    Only the pluto arm starts a sandbox server, so ports never collide.
    """
    if not args.parallel:
        for arm in arm_list:
            _report(run_one(problem, arm, rep, args))
        return
    errors = []

    def work(arm):
        try:
            _report(run_one(problem, arm, rep, args))
        except Exception as exc:  # keep the other arms of the block running
            errors.append((arm, exc))
            print(f"[{problem} {arm} rep{rep}] ERROR {exc!r}", flush=True)

    threads = [threading.Thread(target=work, args=(a,), daemon=True) for a in arm_list]
    for t in threads:
        t.start()
    for t in threads:
        t.join()


def _sigterm(signum, frame):
    raise KeyboardInterrupt


def main():
    signal.signal(signal.SIGTERM, _sigterm)
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--problem", default="all", help="all or comma list of " + ",".join(PROBLEMS))
    ap.add_argument("--arm", default="all", help="all or comma list of " + ",".join(ARMS))
    ap.add_argument("--reps", type=int, default=1)
    ap.add_argument("--rep-start", type=int, default=1)
    ap.add_argument("--lead-budget", type=float, default=6.0, help="USD cap, lead/solo process")
    ap.add_argument("--worker-budget", type=float, default=2.0, help="USD cap, each worker process")
    ap.add_argument("--parallel", action="store_true",
                    help="run the arms of each (problem, rep) block concurrently")
    ap.add_argument("--out", default=DEFAULT_OUT)
    args = ap.parse_args()
    args.out = os.path.abspath(args.out)
    os.makedirs(args.out, exist_ok=True)
    problems = list(PROBLEMS) if args.problem == "all" else args.problem.split(",")
    arm_list = ARMS if args.arm == "all" else args.arm.split(",")
    for rep in range(args.rep_start, args.rep_start + args.reps):
        for problem in problems:
            run_block(problem, arm_list, rep, args)


if __name__ == "__main__":
    main()
