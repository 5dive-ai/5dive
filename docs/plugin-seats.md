# How a plugin reaches the agents

`5dive plugin add`, `upgrade` and `enable` change the server, answer, and set the agents up behind the answer.

- `5dive plugin seats [<plugin>]` says how far it is and names any agent that failed. `--wait` returns at the end (non-zero if one failed). `5dive plugin list` shows the same count.
- `--wait` on `add`, `upgrade` or `enable` answers at the end instead. `plugin auto-upgrade` (the nightly) and `install.sh` always wait.
- With `--json`, the answer carries `agents`: `{state, total, ok, failed, pending, failures:[{agent, reason}]}`; `state` is `working`, `done` or `none`.
- A restart half-way is picked up by the next heartbeat tick, from the agents not done yet. After three cut-off starts it stops and reports the rest as failed.

## Three at a time

Each agent costs one `claude plugin` process. Measured 2026-12-26 with Claude Code 2.1.358 on 12 throwaway agent homes, held to 2 CPUs (the smallest server we sell has 2 CPUs and 4 GB, the largest 16 and 32 GB):

| at once | time for all 12 | peak memory (sum of RSS) |
|---|---|---|
| 1 (before; not held to 2 CPUs) | 28 s | not sampled as RSS |
| 2 | 13.4 s | 303 MB |
| **3** | **9.6 s** | **443 MB** |
| 4 | 8.3 s | 591 MB |
| 6 | 6.3 s | 870 MB |

Three is about 11% of a 4 GB server and 1.4% of a 32 GB one; more buys little on 2 CPUs. The number is the same on every size. While under 1 GB is available, agents go one at a time. `FIVEDIVE_PLUGIN_SEAT_JOBS` overrides it.
