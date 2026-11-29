# Benchmark instances

Unmodified copies of standard benchmark instances. `SHA256SUMS` pins the exact bytes.

| File | Benchmark | Downloaded from | Reference value |
|---|---|---|---|
| `pr1002.tsp` | TSPLIB, Padberg & Rinaldi 1002-city problem | TSPLIB95 mirror: `https://raw.githubusercontent.com/mastqe/tsplib/master/pr1002.tsp` (TSPLIB header intact) | optimum 259045 |
| `DSJC250.5.col` | DIMACS graph-coloring challenge, Johnson et al. random graph | `https://mat.tepper.cmu.edu/COLOR04/INSTANCES/DSJC250.5.col`; edges identical to a second mirror (`raw.githubusercontent.com/dynaroars/npbench/...`) | best known 28 colors (lower bound 26) |
| `G1` | G-set (rudy generator) Max-Cut, 800 nodes, 19176 unit edges | `https://web.stanford.edu/~yyye/yyye/Gset/G1` | best known cut 11624 |
| `brock400_2.clq` | DIMACS clique challenge, Brockington & Culberson camouflaged clique | `https://mat.tepper.cmu.edu/COLOR04/INSTANCES/brock400_2.clq` | clique number 29 |

The write-up (`docs/research/llm-teams-coordination-and-optimization.md`) gives citations for each reference value.
