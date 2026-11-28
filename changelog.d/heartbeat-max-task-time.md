## Unreleased — feat(heartbeat): set the longest a task may run apart from how often the agent wakes

Until now the wake interval also set the time limit: a task still running after 3x the interval (at least 45 minutes) was stopped and put back in the queue. An agent that woke every 15 minutes could never finish a task longer than 45 minutes.

`sudo 5dive heartbeat set <agent> --max-task=4h` now sets that limit on its own, from 15 minutes to 24 hours. `--max-task=default` goes back to the old rule, which is still what every agent uses until someone sets it. `5dive heartbeat ls` shows the limit in a new last column, MAX-TASK (`90m(auto)` while it still follows the wake interval; `maxTaskMin` and `taskBudgetMin` in `--json`).
