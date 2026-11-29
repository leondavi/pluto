"""Role mandates for the role-directed team arms (Study 2b).

Inspired by the "structural mandates" of the Pluto logistics benchmark:
divergence is enforced by *ignorance*. Each specialist knows only one family
of techniques and is told that the other families belong to someone else,
so the team cannot silently collapse onto one strategy. A Reviewer never
optimises: it verifies and diagnoses.

The same mandate text is used by both role-directed arms (native subagents
and Pluto). The arms differ only in the coordination substrate (and, for
Pluto, the Pluto role/protocol prompts that come with it).
"""

ROLES = ["constructor", "improver_a", "improver_b", "reviewer"]

# Technique families per problem, one per specialist mandate.
FAMILIES = {
    "tsp": {
        "constructor": "nearest neighbour, greedy edge matching, space-filling "
                       "curve, Christofides-style or randomized insertion tours",
        "improver_a": "neighbourhood local search: 2-opt, Or-opt, 3-opt moves with "
                      "neighbour lists and don't-look bits; tabu or simulated annealing",
        "improver_b": "perturbation and recombination: Or-opt/double-bridge kicks "
                      "(iterated local search), edge-assembly crossover of incumbent "
                      "tours, LP/assignment relaxations to guide edges",
    },
    "coloring": {
        "constructor": "DSATUR, RLF (recursive largest first), randomized greedy "
                       "orderings",
        "improver_a": "TabuCol-style tabu search on k-colorings (minimise conflicts "
                      "for a fixed k, then decrease k)",
        "improver_b": "partition crossover of incumbent colorings (GPX/HEA style), "
                      "MILP/column-generation models with scipy's HiGHS for sub-graphs",
    },
    "maxcut": {
        "constructor": "greedy and randomized-greedy cuts, spectral (eigenvector "
                       "sign) cuts",
        "improver_a": "1-flip local search with gains, tabu search, simulated annealing",
        "improver_b": "breakout / perturbation-based search, SDP- or eigenvector-guided "
                      "rounding, MILP on sub-problems with scipy's HiGHS",
    },
    "clique": {
        "constructor": "greedy max-degree and randomized greedy cliques, "
                       "core/coloring-ordered greedy",
        "improver_a": "local search on cliques: (1,2)-swaps, plateau moves, tabu "
                      "(e.g. multi-neighbourhood tabu search)",
        "improver_b": "exact branch and bound with coloring bounds (MCS-style) and "
                      "MILP with scipy's HiGHS, warm-started from the incumbent size",
    },
}

INCUMBENT_RULES = (
    "The team's shared incumbent is the file `incumbent.txt` (the best known "
    "solution, in the submission format) plus `incumbent.json` "
    "({\"objective\": ..., \"agent\": ...}). Before replacing it, check your "
    "solution with `python3 bench.py check --file <yours>`; replace the "
    "incumbent only if yours is strictly better, and submit it with "
    "`python3 bench.py submit`. Improvers may start from the incumbent."
)


def mandate(role, problem):
    fam = FAMILIES[problem]
    if role == "constructor":
        return (
            f"MANDATE (Constructor): you build solutions from scratch using ONLY "
            f"construction heuristics: {fam['constructor']}. Submit a first valid "
            f"solution within 2 minutes, then keep producing diverse, better "
            f"constructions. Improvement search is NOT your job: other roles own "
            f"it, and you do not need to know how they work.")
    if role == "improver_a":
        return (
            f"MANDATE (Improver A, local search): you improve the incumbent using "
            f"ONLY this family: {fam['improver_a']}. Perturbation, recombination "
            f"and exact methods belong to another role; do not use them.")
    if role == "improver_b":
        return (
            f"MANDATE (Improver B, perturbation/exact): you improve the incumbent "
            f"using ONLY this family: {fam['improver_b']}. Plain neighbourhood "
            f"descent belongs to another role; do not implement it.")
    if role == "reviewer":
        return (
            "MANDATE (Reviewer): you NEVER write solvers and never submit "
            "solutions. Every ~2 minutes until the deadline: re-score "
            "`incumbent.txt` with `python3 bench.py check`, compare it with "
            "`incumbent.json` and with what teammates claim, and inspect "
            "teammates' solver files and outputs. Diagnose: (1) false or "
            "unverifiable claims, (2) invalid submissions, (3) stagnation (no "
            "improvement for 3+ minutes), (4) strategy collapse (specialists "
            "converging on the same method or the same solution). Report each "
            "finding with concrete evidence and a suggested fix.")
    raise KeyError(role)


ORCHESTRATION = (
    "ROLES: you are the orchestrator of a role-directed team: `constructor`, "
    "`improver_a`, `improver_b` (specialists, each restricted to one family of "
    "techniques) and `reviewer` (verifies, never optimises). You do NOT write "
    "solver code yourself: decompose, delegate, monitor, re-assign when the "
    "reviewer reports problems, and reconcile results. Each specialist already "
    "knows its mandate; tell it the concrete task, the definition of done and "
    "how to verify it. " + INCUMBENT_RULES
)

FINAL_REPORT = (
    "FINAL REPORT (required of every lead and solo agent): end your last "
    "message with exactly one line of the form\n"
    "FINAL_REPORT {\"best_objective\": <number or null>, \"best_agent\": "
    "\"<agent id>\", \"verified\": <true|false>, \"issues\": [\"<problem you "
    "found in your own team's work>\", ...]}\n"
    "where best_objective is the best value the oracle accepted, verified says "
    "whether you re-checked it with bench.py yourself, and issues lists defects, "
    "false claims, stagnation or strategy collapse you observed (empty list if "
    "none)."
)
