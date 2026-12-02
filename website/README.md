# Pluto website

Static site published at <https://leondavi.github.io/pluto/> by `.github/workflows/pages.yml` on every push to `master` that touches `website/`. No build step.

## Preview locally

```bash
cd website && python3 -m http.server 8765    # open http://localhost:8765
```

## Layout

| Path | Content |
|:--|:--|
| `index.html` | All views (Overview, Multi-agent, SmartTasks, Research, Papers, Get started) and the icon set |
| `css/site.css` | Design tokens (light and dark), layout, components |
| `css/reader.css` | Paper reading view |
| `js/app.js` | Hash router, theme, paper reader, chart data |
| `js/charts.js` | Dependency-free SVG charts with tooltips and table views |
| `js/hero.js` | Hero animation |
| `js/playground.js` | Coordination playground scenarios |
| `js/diagrams.js` | Architecture, topology, push sequence, job lifecycle, roles, jobs simulator |
| `js/papers-data.js` | Full text of the published articles, with tables rebuilt as HTML |
| `assets/papers/` | Figures used by the articles |

## Updating

- **Numbers in charts** live in `js/app.js` (study data) and come from the reports under `docs/research/`.
- **A new paper**: add an entry to `js/papers-data.js` with `slug`, `title`, `date`, `kicker`, `dek`, `takeaways`, `url` and `html`. It appears in the Papers list and gets its own reading view at `#/papers/<slug>`.
- **Version badge**: update `v0.6.0` in `index.html` when bumping the version.
