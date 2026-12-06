v0.6.1

## Locations to update when bumping the version

| File | Field | Notes |
|---|---|---|
| `VERSION.md` | first line | canonical version string |
| `src_erl/include/pluto.hrl` | `-define(VERSION, "x.y.z").` | served by HTTP `/health` and `/ping`; checked by `PlutoAgentFriend.sh` client-vs-server mismatch guard |
| `src_erl/src/pluto.app.src` | `{vsn, "x.y.z"},` | OTP application version |
| `src_erl/rebar.config` | `{release, {pluto, "x.y.z"}, [pluto]},` | rebar3 release assembly name |
| `website/index.html` | `v0.6.1` badge in the header, BibTeX `version`, health-check text | website |
| `README.md` | version badge and BibTeX `version` | |
| `CITATION.cff` | `version`, `date-released` | |

After editing all of them, run:

```bash
./PlutoServer.sh --kill && ./PlutoServer.sh --daemon   # rebuilds the release
./PlutoServer.sh --status   # confirm Version: x.y.z
```

`--kill` disconnects every agent on that server, so schedule it. Agents
running PlutoMCPFriend or PlutoAgentFriend re-register on their own once
the server is back; locks they held are reported lost.

