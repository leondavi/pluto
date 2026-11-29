#!/usr/bin/env python3
"""Study 1 figures (needs matplotlib): hand-off latency and task span / cost.

    python3 docs/research/experiments/subagents_vs_pluto/figures.py [--data DIR] [--figs DIR]
"""

import argparse
import json
import os
import statistics as st

HERE = os.path.dirname(os.path.abspath(__file__))
DATA = os.path.join(HERE, "..", "..", "data", "subagents-vs-pluto")
FIGS = os.path.join(HERE, "..", "..", "figures")
COLOR = {"subagents": "#eb6834", "pluto": "#1baf7a"}
MARKER = {"subagents": "s", "pluto": "D"}
LABEL = {"subagents": "Subagents", "pluto": "Pluto"}
SCEN = [("s1_ring", "S1 relay"), ("s2_contention", "S2 contention"),
        ("s3_fencing", "S3 fencing"), ("s4_fanout", "S4 fan-out")]
SURFACE, INK, INK2, GRID = "#fcfcfb", "#0b0b0b", "#52514e", "#e4e3df"


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--data", default=DATA)
    ap.add_argument("--figs", default=FIGS)
    args = ap.parse_args()
    rows = {}
    with open(os.path.join(args.data, "results.jsonl")) as f:
        for line in f:
            r = json.loads(line)
            rows[(r["scenario"], r["condition"], r["rep"])] = r
    rows = list(rows.values())

    import matplotlib
    matplotlib.use("Agg")
    import matplotlib.pyplot as plt
    plt.rcParams.update({
        "figure.facecolor": SURFACE, "axes.facecolor": SURFACE, "savefig.facecolor": SURFACE,
        "axes.edgecolor": GRID, "axes.labelcolor": INK2, "xtick.color": INK2,
        "ytick.color": INK2, "text.color": INK, "axes.grid": True, "grid.color": GRID,
        "axes.axisbelow": True, "axes.spines.top": False, "axes.spines.right": False,
        "font.size": 9, "axes.titlesize": 10, "axes.titleweight": "bold",
        "legend.frameon": False})
    os.makedirs(args.figs, exist_ok=True)

    # (a) hand-off latencies, (b) task span, (c) cost — per scenario and arm
    fig, axes = plt.subplots(1, 3, figsize=(11, 3.3))
    ax = axes[0]
    for i, c in enumerate(["subagents", "pluto"]):
        lat = [x for r in rows if r["scenario"] == "s1_ring" and r["condition"] == c
               for x in r["verdict"]["hop_latency_s"]]
        xs = [i + (k % 9 - 4) * 0.03 for k in range(len(lat))]
        ax.scatter(xs, lat, s=14, color=COLOR[c], marker=MARKER[c], alpha=0.8,
                   edgecolor=SURFACE, linewidth=0.8)
        ax.hlines(st.median(lat), i - 0.25, i + 0.25, color=INK, linewidth=2)
    ax.set_xticks([0, 1], ["Subagents", "Pluto"])
    ax.set_ylabel("Seconds per hand-off")
    ax.set_title("S1: hand-off latency (all hops)")
    ax.grid(axis="x", visible=False)
    for ax, metric, title, ylabel in ((axes[1], "span", "Task span by scenario", "Seconds"),
                                      (axes[2], "cost", "Cost by scenario", "USD per run")):
        for j, c in enumerate(["subagents", "pluto"]):
            means, sds = [], []
            for s, _ in SCEN:
                vals = [(r["verdict"].get("task_span_s") if metric == "span" else r["cost_usd"])
                        for r in rows if r["scenario"] == s and r["condition"] == c]
                vals = [v for v in vals if v is not None]
                means.append(st.fmean(vals))
                sds.append(st.stdev(vals))
            xs = [k + (j - 0.5) * 0.36 for k in range(len(SCEN))]
            ax.bar(xs, means, width=0.34, color=COLOR[c], label=LABEL[c],
                   edgecolor=SURFACE, linewidth=2, yerr=sds, ecolor=INK2, capsize=2)
        ax.set_xticks(range(len(SCEN)), [t for _, t in SCEN], fontsize=8)
        ax.set_ylabel(ylabel)
        ax.set_title(title)
        ax.grid(axis="x", visible=False)
    axes[2].legend(loc="upper left")
    fig.tight_layout()
    fig.savefig(os.path.join(args.figs, "s1-coordination.png"), dpi=200)
    plt.close(fig)
    print("wrote", os.path.join(args.figs, "s1-coordination.png"))


if __name__ == "__main__":
    main()
