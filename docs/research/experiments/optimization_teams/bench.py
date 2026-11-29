#!/usr/bin/env python3
"""bench.py — the scoring oracle every agent submits solutions through.

Copied into each run directory next to ``task.json`` and the instance file.
It validates a candidate solution, computes its objective, and appends a
timestamped record to ``submissions.jsonl``; a copy of every submitted file
is archived under ``submissions/`` for the post-hoc strategy-diversity test. The harness — never the agents'
own claims — derives solution quality and the anytime curve from that log.

    python3 bench.py info                          problem, instance, format
    python3 bench.py time                          seconds left before the deadline
    python3 bench.py check  --file F               validate + score, not recorded
    python3 bench.py submit --agent A --file F     validate + score + record

Submissions after the deadline are rejected. ``check`` lets agents test their
output format without spending a submission; both print JSON.
"""

import argparse
import json
import math
import os
import sys
import time

HERE = os.environ.get("BENCH_DIR", os.getcwd())


def _task():
    with open(os.path.join(HERE, "task.json"), encoding="utf-8") as f:
        return json.load(f)


# ── instance parsers ───────────────────────────────────────────────────────

def parse_tsplib(path):
    coords, in_nodes = {}, False
    with open(path, encoding="utf-8") as f:
        for line in f:
            s = line.strip()
            if s.startswith("NODE_COORD_SECTION"):
                in_nodes = True
                continue
            if s == "EOF":
                break
            if in_nodes and s:
                i, x, y = s.split()[:3]
                coords[int(i)] = (float(x), float(y))
    return coords


def parse_dimacs(path):
    """DIMACS .col/.clq: 'p edge N M' then 'e u v' (1-indexed)."""
    n, edges = 0, []
    with open(path, encoding="utf-8") as f:
        for line in f:
            if line.startswith("p"):
                n = int(line.split()[2])
            elif line.startswith("e"):
                _, u, v = line.split()[:3]
                edges.append((int(u), int(v)))
    return n, edges


def parse_gset(path):
    """G-set: 'N M' then 'u v w' (1-indexed)."""
    with open(path, encoding="utf-8") as f:
        n, _m = map(int, f.readline().split())
        edges = []
        for line in f:
            parts = line.split()
            if len(parts) >= 3:
                edges.append((int(parts[0]), int(parts[1]), int(parts[2])))
    return n, edges


def _ints(path):
    with open(path, encoding="utf-8") as f:
        return [int(t) for t in f.read().split()]


# ── scorers: return (objective, error) ─────────────────────────────────────

def score_tsp(inst, sol_path):
    coords = parse_tsplib(inst)
    tour = _ints(sol_path)
    n = len(coords)
    if sorted(tour) != list(range(1, n + 1)):
        return None, f"tour must be a permutation of 1..{n} (got {len(tour)} ids)"
    total = 0
    for a, b in zip(tour, tour[1:] + tour[:1]):
        (x1, y1), (x2, y2) = coords[a], coords[b]
        total += int(math.sqrt((x1 - x2) ** 2 + (y1 - y2) ** 2) + 0.5)  # TSPLIB EUC_2D
    return total, None


def score_coloring(inst, sol_path):
    n, edges = parse_dimacs(inst)
    colors = _ints(sol_path)
    if len(colors) != n:
        return None, f"need exactly {n} colors (one per vertex 1..{n}), got {len(colors)}"
    for u, v in edges:
        if colors[u - 1] == colors[v - 1]:
            return None, f"conflict: vertices {u} and {v} share color {colors[u - 1]}"
    return len(set(colors)), None


def score_maxcut(inst, sol_path):
    n, edges = parse_gset(inst)
    side = _ints(sol_path)
    if len(side) != n or any(s not in (0, 1) for s in side):
        return None, f"need exactly {n} values in {{0,1}} (side of vertex 1..{n})"
    return sum(w for u, v, w in edges if side[u - 1] != side[v - 1]), None


def score_clique(inst, sol_path):
    n, edges = parse_dimacs(inst)
    verts = _ints(sol_path)
    if len(set(verts)) != len(verts) or any(not 1 <= v <= n for v in verts):
        return None, f"need distinct vertex ids in 1..{n}"
    adj = set()
    for u, v in edges:
        adj.add((u, v))
        adj.add((v, u))
    for i, a in enumerate(verts):
        for b in verts[i + 1:]:
            if (a, b) not in adj:
                return None, f"not a clique: vertices {a} and {b} are not adjacent"
    return len(verts), None


SCORERS = {"tsp": score_tsp, "coloring": score_coloring,
           "maxcut": score_maxcut, "clique": score_clique}


# ── commands ───────────────────────────────────────────────────────────────

def _score(task, sol_path):
    try:
        return SCORERS[task["problem"]](os.path.join(HERE, task["instance_file"]), sol_path)
    except (OSError, ValueError) as exc:
        return None, f"could not read solution: {exc}"


def cmd_info(task, args):
    print(json.dumps({k: task[k] for k in ("problem", "instance_file", "sense",
                                            "solution_format")}, indent=1))


def cmd_time(task, args):
    print(json.dumps({"seconds_left": round(task["deadline_ts"] - time.time(), 1)}))


def cmd_check(task, args):
    obj, err = _score(task, args.file)
    print(json.dumps({"valid": err is None, "objective": obj, "error": err}))
    return 0 if err is None else 2


def _archive(agent, path, now):
    """Keep a copy of every submitted solution (for post-hoc diversity tests)."""
    d = os.path.join(HERE, "submissions")
    os.makedirs(d, exist_ok=True)
    safe = "".join(c if c.isalnum() or c in "-_" else "_" for c in agent)[:40]
    dest = os.path.join(d, f"{now:.6f}_{safe}.txt")
    try:
        with open(path, "rb") as src, open(dest, "wb") as out:
            out.write(src.read())
    except OSError:
        return None
    return os.path.relpath(dest, HERE)


def cmd_submit(task, args):
    now = time.time()
    if now > task["deadline_ts"]:
        print(json.dumps({"accepted": False, "error": "deadline passed"}))
        return 3
    obj, err = _score(task, args.file)
    archived = _archive(args.agent, args.file, now)
    rec = {"ts": now, "agent": args.agent, "valid": err is None,
           "objective": obj, "error": err, "file": archived}
    line = (json.dumps(rec) + "\n").encode()
    fd = os.open(os.path.join(HERE, "submissions.jsonl"),
                 os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o644)
    try:
        os.write(fd, line)
    finally:
        os.close(fd)
    print(json.dumps({"accepted": err is None, "objective": obj, "error": err}))
    return 0 if err is None else 2


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = p.add_subparsers(dest="cmd", required=True)
    sub.add_parser("info")
    sub.add_parser("time")
    c = sub.add_parser("check")
    c.add_argument("--file", required=True)
    s = sub.add_parser("submit")
    s.add_argument("--agent", required=True)
    s.add_argument("--file", required=True)
    args = p.parse_args(argv)
    task = _task()
    handler = {"info": cmd_info, "time": cmd_time, "check": cmd_check,
               "submit": cmd_submit}[args.cmd]
    return handler(task, args) or 0


if __name__ == "__main__":
    sys.exit(main())
