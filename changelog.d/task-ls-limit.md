## Unreleased — fix(task ls): a board with thousands of tasks can be listed in under a second

`task ls --json --all` read every task with its full text, so on a board with about 9,000 tasks it ran for more than 40 seconds and a partner's Tasks screen did not open. `task ls --limit=<n>` now returns only the newest n rows, newest first, and `--not-assignee=<a,b>` leaves out those employees before the cut. `--no-body` and `--brief` no longer read the text they drop. `task loop ls --json` now says when each loop was created.
