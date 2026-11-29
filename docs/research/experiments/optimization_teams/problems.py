"""Benchmark problems: task statements, solution formats and reference values.

Every instance is a standard published benchmark with a known optimum or
best-known value, so solution quality is an exact relative gap, not a
judgement. Reference values are cited in instances/SOURCES.md and verified
in the write-up.
"""

PROBLEMS = {
    "tsp": {
        "title": "Euclidean TSP (TSPLIB pr1002)",
        "instance_file": "pr1002.tsp",
        "sense": "min",
        "reference": 259045,  # proven optimum
        "reference_kind": "optimum",
        "statement": (
            "Find a shortest closed tour visiting all 1002 cities of the TSPLIB "
            "instance in pr1002.tsp (NODE_COORD_SECTION: id x y). Distances "
            "use TSPLIB EUC_2D: d(i,j) = int(sqrt(dx^2 + dy^2) + 0.5); the tour "
            "length is the sum over consecutive cities including the return "
            "to the start. Minimise the tour length."
        ),
        "solution_format": (
            "a text file with the 1002 city ids (1..1002) in visiting order, "
            "whitespace-separated, each exactly once"
        ),
    },
    "coloring": {
        "title": "Graph coloring (DIMACS DSJC250.5)",
        "instance_file": "DSJC250.5.col",
        "sense": "min",
        "reference": 28,  # best known; chromatic number lower bound 26
        "reference_kind": "best known",
        "statement": (
            "Color the vertices of the graph in DSJC250.5.col (DIMACS format: "
            "'p edge 250 15668', then 'e u v' lines, vertices 1..250) so that "
            "adjacent vertices get different colors. Minimise the number of "
            "distinct colors used."
        ),
        "solution_format": (
            "a text file with 250 integers: the color of vertex 1, vertex 2, "
            "..., vertex 250 in order, whitespace-separated"
        ),
    },
    "maxcut": {
        "title": "Max-Cut (G-set G1)",
        "instance_file": "G1",
        "sense": "max",
        "reference": 11624,  # best known
        "reference_kind": "best known",
        "statement": (
            "Partition the vertices of the graph in G1 (first line 'N M' = "
            "'800 19176', then 'u v w' edge lines, vertices 1..800, all w = 1) "
            "into two sides to maximise the total weight of edges whose "
            "endpoints are on different sides."
        ),
        "solution_format": (
            "a text file with 800 values in {0,1}: the side of vertex 1, "
            "vertex 2, ..., vertex 800 in order, whitespace-separated"
        ),
    },
    "clique": {
        "title": "Maximum clique (DIMACS brock400_2)",
        "instance_file": "brock400_2.clq",
        "sense": "max",
        "reference": 29,  # clique number (proven)
        "reference_kind": "optimum",
        "statement": (
            "Find a largest clique (a set of pairwise-adjacent vertices) in "
            "the graph in brock400_2.clq (DIMACS format: 'p edge 400 59786', "
            "then 'e u v' lines, vertices 1..400). Maximise the clique size."
        ),
        "solution_format": (
            "a text file with the vertex ids of the clique, whitespace-separated"
        ),
    },
}


def gap(problem, objective):
    """Relative gap to the reference value; 0 = matches it, >0 = worse.

    Negative values (beating a best-known value) are possible in principle
    for 'best known' references and are reported as such.
    """
    if objective is None:
        return None
    p = PROBLEMS[problem]
    ref = p["reference"]
    if p["sense"] == "min":
        return (objective - ref) / ref
    return (ref - objective) / ref
