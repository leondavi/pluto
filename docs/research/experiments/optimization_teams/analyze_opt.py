#!/usr/bin/env python3
"""Statistics and figures for Study 2 (needs numpy, scipy, matplotlib).

    python3 docs/research/experiments/optimization_teams/analyze_opt.py [--data DIR] [--figs DIR]

Writes DIR/summary.md, DIR/summary.csv, DIR/tests.md and PNG figures.

Statistics (small-sample, distribution-free, following Arcuri & Briand 2011):
  * per problem and arm pair: two-sided exact Mann-Whitney U on the gap and
    on the cost, with Cliff's delta as effect size;
  * Holm correction within each metric family (4 problems x 3 pairs);
  * pooled over problems: a stratified permutation test that shuffles arm
    labels within each problem (10^5 permutations) on the mean
    within-problem rank, so the 4 problems contribute equally.
"""

import argparse
import csv
import json
import os
import statistics as st

import numpy as np
from scipy.stats import mannwhitneyu

HERE = os.path.dirname(os.path.abspath(__file__))
DEFAULT_DATA = os.path.join(HERE, "..", "..", "data", "optimization-teams")
DEFAULT_FIGS = os.path.join(HERE, "..", "..", "figures")

PROBLEMS = ["tsp", "coloring", "maxcut", "clique"]
TITLES = {"tsp": "TSP pr1002", "coloring": "Coloring DSJC250.5",
          "maxcut": "Max-Cut G1", "clique": "Max clique brock400_2"}
ARMS = ["solo", "subagents", "subagents_roles", "pluto_roles"]
SHORT = {"solo": "Solo", "subagents": "Subagents", "subagents_roles": "Sub+roles",
         "pluto_roles": "Pluto+roles"}
LABEL = {"solo": "Solo (Sonnet)", "subagents": "Subagents, generic (Sonnet + 4 Haiku)",
         "subagents_roles": "Subagents, role-directed (Sonnet + 4 Haiku)",
         "pluto_roles": "Pluto, role-directed (Sonnet + 4 Haiku)"}
# Reference palette slots 1-4 in fixed order. Slot 4 fails the all-pairs
# floors, so scatters never rely on colour: arms sit on their own x position
# or carry a direct text label; colour is redundant encoding.
COLOR = {"solo": "#2a78d6", "subagents": "#eb6834", "subagents_roles": "#1baf7a",
         "pluto_roles": "#eda100"}
MARKER = {"solo": "o", "subagents": "s", "subagents_roles": "^", "pluto_roles": "D"}
PAIRS = [("pluto_roles", "subagents_roles"),  # substrate effect, roles held equal
         ("subagents_roles", "subagents"),    # role-direction effect
         ("pluto_roles", "solo"), ("subagents", "solo")]
SURFACE, INK, INK2, GRID = "#fcfcfb", "#0b0b0b", "#52514e", "#e4e3df"


def load(data):
    latest = {}
    with open(os.path.join(data, "results.jsonl"), encoding="utf-8") as f:
        for line in f:
            if line.strip():
                r = json.loads(line)
                latest[(r["problem"], r["arm"], r["rep"])] = r
    return list(latest.values())


def cliffs_delta(a, b):
    gt = sum(1 for x in a for y in b if x > y)
    lt = sum(1 for x in a for y in b if x < y)
    return (gt - lt) / (len(a) * len(b))


def holm(pvals):
    order = sorted(range(len(pvals)), key=lambda i: pvals[i])
    adj, running = [0.0] * len(pvals), 0.0
    for rank, i in enumerate(order):
        running = max(running, min(1.0, (len(pvals) - rank) * pvals[i]))
        adj[i] = running
    return adj


def stratified_perm(rows, metric, a, b, n_perm=100_000, seed=0):
    """Mean within-problem rank difference (a - b) and its permutation p."""
    rng = np.random.default_rng(seed)
    strata = []
    for p in PROBLEMS:
        vals = [(r[metric], r["arm"]) for r in rows
                if r["problem"] == p and r["arm"] in (a, b) and r[metric] is not None]
        if len({arm for _, arm in vals}) < 2:
            continue
        x = np.array([v for v, _ in vals], float)
        ranks = st_ranks(x)
        strata.append((ranks, np.array([arm == a for _, arm in vals])))
    if not strata:
        return None, None

    def stat(masks):
        return np.mean([rk[m].mean() - rk[~m].mean() for (rk, _), m in zip(strata, masks)])

    obs = stat([m for _, m in strata])
    count = 0
    for _ in range(n_perm):
        if abs(stat([rng.permutation(m) for _, m in strata])) >= abs(obs) - 1e-12:
            count += 1
    return obs, (count + 1) / (n_perm + 1)


def st_ranks(x):
    order = x.argsort(kind="mergesort")
    ranks = np.empty(len(x))
    ranks[order] = np.arange(1, len(x) + 1)
    for v in np.unique(x):  # average ties
        idx = x == v
        ranks[idx] = ranks[idx].mean()
    return ranks


def describe(xs):
    xs = [x for x in xs if x is not None]
    if not xs:
        return None
    return {"n": len(xs), "mean": st.fmean(xs), "sd": st.stdev(xs) if len(xs) > 1 else 0.0,
            "median": st.median(xs), "min": min(xs), "max": max(xs)}


def model_cost(r, prefix):
    return sum(m["cost_usd"] for k, m in r["by_model"].items() if prefix in k)


def summarise(rows):
    out = {}
    for p in PROBLEMS:
        for a in ARMS:
            rs = [r for r in rows if r["problem"] == p and r["arm"] == a]
            if not rs:
                continue
            out[(p, a)] = {
                "rows": rs,
                "gap": describe([r["gap"] for r in rs]),
                "objective": describe([r["best_objective"] for r in rs]),
                "pi": describe([r["primal_integral"] for r in rs]),
                "cost": describe([r["cost_usd"] for r in rs]),
                "cost_sonnet": describe([model_cost(r, "sonnet") for r in rs]),
                "cost_haiku": describe([model_cost(r, "haiku") for r in rs]),
                "wall": describe([r["wall_s"] for r in rs]),
                "tokens": describe([r["total_tokens"] for r in rs]),
                "coord": describe([r["coordination_calls"] for r in rs]),
                "valid_subs": describe([r["valid_submissions"] for r in rs]),
                "worker_best": sum(1 for r in rs if r["best_agent"] not in ("lead", "solo", None)),
                "no_solution": sum(1 for r in rs if r["best_objective"] is None),
                "audit": sum(len(r["audit_network"]) for r in rs),
                "incomplete_cost": sum(1 for r in rs if not r["cost_complete"]),
                "diversity": describe([r["diversity"]["mean_pairwise_dissimilarity"]
                                       for r in rs]),
                "collapse": sum(1 for r in rs if r["diversity"]["strategy_collapse"]),
                "collapse_n": sum(1 for r in rs
                                  if r["diversity"]["strategy_collapse"] is not None),
                "report_ok": sum(1 for r in rs if r["final_report"].get("matches_oracle")),
                "overclaim": sum(1 for r in rs if r["final_report"].get("overclaim")),
                "diag_recall": describe([r["self_diagnosis"]["recall"] for r in rs]),
            }
    return out


def f(d, key="mean", digits=2, pct=False):
    if not d:
        return "–"
    if pct:
        return f"{d['mean'] * 100:.{digits}f} ± {d['sd'] * 100:.{digits}f}"
    return f"{d[key]:.{digits}f} ± {d['sd']:.{digits}f}"


def process_table(summary):
    lines = ["| Problem | Arm | Worker diversity (mean pairwise dissimilarity) "
             "| Strategy collapse | Report matches oracle | Overclaims "
             "| Self-diagnosis recall | Pluto msgs / tasks / locks |",
             "|---|---|---|---|---|---|---|---|"]
    for p in PROBLEMS:
        for a in ARMS:
            s = summary.get((p, a))
            if not s:
                continue
            rs = s["rows"]
            pl = " / ".join(f"{st.fmean(r[k] for r in rs):.1f}"
                            for k in ("pluto_messages", "pluto_tasks", "pluto_locks")) \
                if a == "pluto_roles" else "–"
            lines.append(
                f"| {TITLES[p]} | {a} | {f(s['diversity'], digits=3)} "
                f"| {s['collapse']}/{s['collapse_n']} | {s['report_ok']}/{len(rs)} "
                f"| {s['overclaim']}/{len(rs)} | {f(s['diag_recall'])} | {pl} |")
    return "\n".join(lines)


def tables(summary):
    lines = ["| Problem | Arm | n | Gap % (mean ± sd) | Best objectives | Primal integral "
             "| Cost USD | Sonnet USD | Haiku USD | Wall s | Coord. calls | Best by worker |",
             "|---|---|---|---|---|---|---|---|---|---|---|---|"]
    for p in PROBLEMS:
        for a in ARMS:
            s = summary.get((p, a))
            if not s:
                continue
            objs = sorted((r["best_objective"] for r in s["rows"]),
                          key=lambda v: (v is None, v))
            lines.append(
                f"| {TITLES[p]} | {a} | {len(s['rows'])} | {f(s['gap'], pct=True)} "
                f"| {', '.join('–' if o is None else str(o) for o in objs)} "
                f"| {f(s['pi'], digits=3)} | {f(s['cost'])} | {f(s['cost_sonnet'])} "
                f"| {f(s['cost_haiku'])} | {f(s['wall'], digits=0)} | {f(s['coord'], digits=1)} "
                f"| {s['worker_best']}/{len(s['rows'])} |")
    return "\n".join(lines)


def tests(rows):
    pairs = PAIRS
    out = []
    for metric, label in (("gap", "Gap"), ("primal_integral", "Primal integral"),
                          ("cost_usd", "Cost")):
        recs = []
        for p in PROBLEMS:
            for a, b in pairs:
                xa = [r[metric] for r in rows if r["problem"] == p and r["arm"] == a
                      and r[metric] is not None]
                xb = [r[metric] for r in rows if r["problem"] == p and r["arm"] == b
                      and r[metric] is not None]
                if len(xa) < 2 or len(xb) < 2:
                    continue
                pv = mannwhitneyu(xa, xb, alternative="two-sided",
                                  method="exact" if len(set(xa + xb)) == len(xa + xb) else "asymptotic").pvalue
                recs.append([p, a, b, st.median(xa), st.median(xb), cliffs_delta(xa, xb), pv])
        adj = holm([r[-1] for r in recs])
        out.append(f"\n**{label}** (Cliff's δ > 0 means the first arm is larger; lower is better "
                   f"for all three metrics)\n")
        out.append("| Problem | A vs B | median A | median B | Cliff's δ | p (MWU) | p (Holm) |")
        out.append("|---|---|---|---|---|---|---|")
        for rec, pa in zip(recs, adj):
            p, a, b, ma, mb, d, pv = rec
            out.append(f"| {TITLES[p]} | {a} vs {b} | {ma:.4g} | {mb:.4g} | {d:+.2f} "
                       f"| {pv:.3f} | {pa:.3f} |")
        out.append("\nPooled over problems (stratified permutation, mean within-problem rank "
                   "difference; negative = first arm better):\n")
        out.append("| A vs B | Δ mean rank | p |")
        out.append("|---|---|---|")
        for a, b in pairs:
            d, pv = stratified_perm(rows, metric, a, b)
            if d is not None:
                out.append(f"| {a} vs {b} | {d:+.2f} | {pv:.4f} |")
    return "\n".join(out)


# ── figures ─────────────────────────────────────────────────────────────────

def _style(plt):
    plt.rcParams.update({
        "figure.facecolor": SURFACE, "axes.facecolor": SURFACE, "savefig.facecolor": SURFACE,
        "axes.edgecolor": GRID, "axes.labelcolor": INK2, "xtick.color": INK2,
        "ytick.color": INK2, "text.color": INK, "axes.grid": True, "grid.color": GRID,
        "grid.linewidth": 0.8, "axes.spines.top": False, "axes.spines.right": False,
        "font.size": 9, "axes.titlesize": 10, "axes.titleweight": "bold",
        "legend.frameon": False, "lines.linewidth": 2, "axes.axisbelow": True,
    })


def fig_gap(rows, figs, plt):
    fig, axes = plt.subplots(1, 4, figsize=(12, 3.4))
    for ax, p in zip(axes, PROBLEMS):
        for i, a in enumerate(ARMS):
            g = [r["gap"] * 100 for r in rows if r["problem"] == p and r["arm"] == a
                 and r["gap"] is not None]
            if not g:
                continue
            jitter = np.linspace(-0.12, 0.12, len(g))
            ax.scatter(i + jitter, g, s=36, color=COLOR[a], marker=MARKER[a],
                       edgecolor=SURFACE, linewidth=1.5, zorder=3)
            ax.hlines(st.median(g), i - 0.25, i + 0.25, color=INK, linewidth=2, zorder=4)
        ax.set_xticks(range(len(ARMS)), [SHORT[a] for a in ARMS], rotation=20, fontsize=8)
        ax.grid(axis="x", visible=False)
        ax.set_title(TITLES[p])
        ax.set_ylim(bottom=min(0, ax.get_ylim()[0]))
    axes[0].set_ylabel("Gap to reference (%) — lower is better")
    fig.suptitle("Final solution quality by arm (dots = runs, bar = median)", x=0.01,
                 ha="left", fontsize=10, color=INK2)
    fig.tight_layout()
    fig.savefig(os.path.join(figs, "opt-gap-by-arm.png"), dpi=200)
    plt.close(fig)


def fig_cost_quality(rows, figs, plt):
    """Per arm: median cost vs median gap, IQR whiskers, direct text labels."""
    fig, axes = plt.subplots(1, 4, figsize=(12, 3.4))
    for ax, p in zip(axes, PROBLEMS):
        for a in ARMS:
            pts = [(r["cost_usd"], r["gap"] * 100) for r in rows
                   if r["problem"] == p and r["arm"] == a and r["gap"] is not None]
            if not pts:
                continue
            c, g = np.array(pts).T
            mc, mg = np.median(c), np.median(g)
            ax.errorbar(mc, mg, xerr=[[mc - np.percentile(c, 25)], [np.percentile(c, 75) - mc]],
                        yerr=[[mg - np.percentile(g, 25)], [np.percentile(g, 75) - mg]],
                        fmt=MARKER[a], color=COLOR[a], ms=8, mec=SURFACE, mew=1.5,
                        ecolor=COLOR[a], elinewidth=1.5, capsize=0, zorder=3)
            ax.annotate(SHORT[a], (mc, mg), xytext=(6, 4), textcoords="offset points",
                        fontsize=8, color=INK2)
        ax.set_title(TITLES[p])
        ax.set_xlabel("Cost per run (USD)")
    axes[0].set_ylabel("Gap (%), median and IQR")
    fig.tight_layout()
    fig.savefig(os.path.join(figs, "opt-cost-vs-quality.png"), dpi=200)
    plt.close(fig)


def fig_anytime(rows, data, figs, plt):
    import run_opt  # noqa: E402  (reads submissions with the harness's own logic)
    grid = np.linspace(0, 720, 145)
    fig, axes = plt.subplots(1, 4, figsize=(12, 3.4), sharex=True)
    for ax, p in zip(axes, PROBLEMS):
        for a in ARMS:
            curves = []
            for r in rows:
                if r["problem"] != p or r["arm"] != a:
                    continue
                rd = os.path.join(data, "runs", p, a, f"rep{r['rep']}")
                with open(os.path.join(rd, "task.json")) as fh:
                    task = json.load(fh)
                subs = run_opt.read_submissions(rd)
                curves.append([run_opt.quality(p, [s for s in subs if s["ts"] <= task["start_ts"] + t],
                                               task["start_ts"], task["start_ts"] + max(t, 1e-6))
                               ["gap_at"]["100%"] * 100 for t in grid])
            if curves:
                med = np.median(np.array(curves), axis=0)
                ax.step(grid / 60, med, where="post", color=COLOR[a], label=LABEL[a])
        ax.set_title(TITLES[p])
        ax.set_xlabel("Minutes since start")
        ax.set_yscale("symlog", linthresh=1)
    axes[0].set_ylabel("Median best-so-far gap (%)")
    handles, labels = axes[0].get_legend_handles_labels()
    fig.legend(handles, labels, loc="upper center", ncol=2, bbox_to_anchor=(0.5, 1.04))
    fig.tight_layout(rect=(0, 0, 1, 0.86))
    fig.savefig(os.path.join(figs, "opt-anytime.png"), dpi=200)
    plt.close(fig)


def fig_cost_by_model(summary, figs, plt):
    fig, ax = plt.subplots(figsize=(10, 3.6))
    x, labels = 0, []
    for p in PROBLEMS:
        for a in ARMS:
            s = summary.get((p, a))
            if not s:
                continue
            son = s["cost_sonnet"]["mean"]
            hai = s["cost_haiku"]["mean"] if s["cost_haiku"] else 0.0
            ax.bar(x, son, width=0.7, color=COLOR[a], edgecolor=SURFACE, linewidth=2)
            ax.bar(x, hai, bottom=son, width=0.7, color=COLOR[a], alpha=0.45,
                   edgecolor=SURFACE, linewidth=2, hatch="///")
            labels.append((x, a))
            x += 1
        x += 0.6
    ax.set_xticks([lx for lx, _ in labels], [SHORT[a] for _, a in labels],
                  rotation=35, fontsize=7, ha="right")
    for i, p in enumerate(PROBLEMS):
        ax.text(i * 4.6 + 1.5, ax.get_ylim()[1] * 0.98, TITLES[p], ha="center", va="top",
                color=INK2, fontsize=8)
    ax.grid(axis="x", visible=False)
    ax.set_ylabel("Mean cost per run (USD)")
    ax.set_title("Cost split by model: solid = Sonnet (lead/solo), hatched = Haiku (workers)",
                 loc="left", fontsize=9, color=INK2, fontweight="normal")
    fig.tight_layout()
    fig.savefig(os.path.join(figs, "opt-cost-by-model.png"), dpi=200)
    plt.close(fig)


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--data", default=DEFAULT_DATA)
    ap.add_argument("--figs", default=DEFAULT_FIGS)
    args = ap.parse_args()
    rows = load(args.data)
    summary = summarise(rows)
    md = tables(summary) + "\n\n" + process_table(summary)
    tmd = tests(rows)
    with open(os.path.join(args.data, "summary.md"), "w") as fh:
        fh.write(md + "\n")
    with open(os.path.join(args.data, "tests.md"), "w") as fh:
        fh.write(tmd + "\n")
    with open(os.path.join(args.data, "summary.csv"), "w", newline="") as fh:
        w = csv.writer(fh)
        w.writerow(["problem", "arm", "metric", "n", "mean", "sd", "median", "min", "max"])
        for (p, a), s in sorted(summary.items()):
            for k in ("gap", "objective", "pi", "cost", "cost_sonnet", "cost_haiku",
                      "wall", "tokens", "coord", "valid_subs"):
                d = s[k]
                if d:
                    w.writerow([p, a, k, d["n"], d["mean"], d["sd"], d["median"], d["min"], d["max"]])
    os.makedirs(args.figs, exist_ok=True)
    import matplotlib
    matplotlib.use("Agg")
    import matplotlib.pyplot as plt
    _style(plt)
    fig_gap(rows, args.figs, plt)
    fig_cost_quality(rows, args.figs, plt)
    fig_anytime(rows, args.data, args.figs, plt)
    fig_cost_by_model(summary, args.figs, plt)
    print(md)
    print(tmd)


if __name__ == "__main__":
    main()
