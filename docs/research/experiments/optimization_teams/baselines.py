#!/usr/bin/env python3
"""Deterministic textbook-heuristic baselines for each instance.

They anchor the quality scale of the LLM-team results ("does the team beat a
standard heuristic?") and double as an end-to-end check of bench.py's
scorers: every baseline solution is written to a file and scored by the
same code the agents submit through.

    python3 docs/research/experiments/optimization_teams/baselines.py [--out baselines.json]

Heuristics (all seeded / deterministic):
  tsp       nearest-neighbour tour, then full best-improvement 2-opt until no
            improving move exists (a true 2-opt local optimum)
  coloring  DSATUR (Brélaz 1979)
  maxcut    random start + 1-flip local search to a local optimum, best of 20
  clique    greedy max-degree construction, best start over all vertices
"""

import argparse
import json
import os
import random
import sys
import tempfile
import time

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import bench  # noqa: E402
from problems import PROBLEMS, gap  # noqa: E402

INST = os.path.join(HERE, "instances")


def tsp_baseline():
    coords = bench.parse_tsplib(os.path.join(INST, "pr1002.tsp"))
    ids = sorted(coords)
    pts = np.array([coords[i] for i in ids])
    n = len(ids)

    full = np.hypot(pts[:, None, 0] - pts[None, :, 0], pts[:, None, 1] - pts[None, :, 1])

    # nearest neighbour from city 0
    unvisited = np.ones(n, bool)
    tour = [0]
    unvisited[0] = False
    for _ in range(n - 1):
        dist = np.hypot(*(pts - pts[tour[-1]]).T)
        dist[~unvisited] = np.inf
        nxt = int(dist.argmin())
        tour.append(nxt)
        unvisited[nxt] = False
    # Full best-improvement 2-opt to a true 2-opt local optimum (vectorised:
    # evaluate every move each iteration, apply the best).
    Dm = (full + 0.5).astype(np.int64)
    t = np.array(tour)
    iu = np.triu_indices(n, 2)
    while True:
        a, b = t, np.roll(t, -1)
        dab = Dm[a, b]
        gain = (Dm[a[:, None], a[None, :]] + Dm[b[:, None], b[None, :]]
                - dab[:, None] - dab[None, :])[iu]
        k = int(gain.argmin())
        if gain[k] >= 0:
            break
        i, j = iu[0][k], iu[1][k]
        t[i + 1:j + 1] = t[i + 1:j + 1][::-1].copy()
    tour = t.tolist()
    return [ids[i] for i in tour]


def coloring_baseline():
    n, edges = bench.parse_dimacs(os.path.join(INST, "DSJC250.5.col"))
    adj = [set() for _ in range(n + 1)]
    for u, v in edges:
        adj[u].add(v)
        adj[v].add(u)
    color = [0] * (n + 1)
    sat = [set() for _ in range(n + 1)]
    for _ in range(n):
        v = max((x for x in range(1, n + 1) if not color[x]),
                key=lambda x: (len(sat[x]), len(adj[x]), -x))
        c = 1
        while c in sat[v]:
            c += 1
        color[v] = c
        for w in adj[v]:
            sat[w].add(c)
    return color[1:]


def maxcut_baseline():
    n, edges = bench.parse_gset(os.path.join(INST, "G1"))
    adj = [[] for _ in range(n)]
    for u, v, w in edges:
        adj[u - 1].append((v - 1, w))
        adj[v - 1].append((u - 1, w))
    rng = random.Random(0)
    best, best_side = -1, None
    for _ in range(20):
        side = [rng.randint(0, 1) for _ in range(n)]
        improved = True
        while improved:
            improved = False
            for v in range(n):
                gain = sum(w if side[u] == side[v] else -w for u, w in adj[v])
                if gain > 0:
                    side[v] ^= 1
                    improved = True
        cut = sum(w for u, v, w in edges if side[u - 1] != side[v - 1])
        if cut > best:
            best, best_side = cut, side[:]
    return best_side


def clique_baseline():
    n, edges = bench.parse_dimacs(os.path.join(INST, "brock400_2.clq"))
    adj = [set() for _ in range(n + 1)]
    for u, v in edges:
        adj[u].add(v)
        adj[v].add(u)
    best = []
    for start in range(1, n + 1):
        clique, cand = [start], set(adj[start])
        while cand:
            v = max(cand, key=lambda x: (len(adj[x] & cand), -x))
            clique.append(v)
            cand &= adj[v]
        if len(clique) > len(best):
            best = clique
    return best


BASELINES = {"tsp": tsp_baseline, "coloring": coloring_baseline,
             "maxcut": maxcut_baseline, "clique": clique_baseline}


def main():
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    p.add_argument("--out", default=os.path.join(HERE, "baselines.json"))
    args = p.parse_args()
    results = {}
    for name, fn in BASELINES.items():
        t0 = time.time()
        sol = fn()
        secs = time.time() - t0
        with tempfile.NamedTemporaryFile("w", suffix=".txt", delete=False) as f:
            f.write(" ".join(map(str, sol)))
        obj, err = bench.SCORERS[name](os.path.join(INST, PROBLEMS[name]["instance_file"]), f.name)
        os.unlink(f.name)
        if err:
            raise SystemExit(f"{name}: baseline invalid: {err}")
        results[name] = {"objective": obj, "gap": round(gap(name, obj), 5),
                         "seconds": round(secs, 1), "heuristic": fn.__doc__ or name}
        print(f"{name:9s} objective={obj} gap={gap(name, obj):.2%} ({secs:.1f}s)")
    with open(args.out, "w") as f:
        json.dump(results, f, indent=2)


if __name__ == "__main__":
    main()
