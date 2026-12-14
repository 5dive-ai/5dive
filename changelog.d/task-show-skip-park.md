## Unreleased — fix(task show): the text view prints a template's skipped runs and a parked row's wake time (DIVE-10646)

`5dive task show` on a recurring template now prints `last_fired`, and `last_skipped` with its reason when a slot was skipped after the last run — the same reason `task ls --recurring` shows. On a parked row it prints one line, `parked = until <time> UTC — <reason>`, so a timed wait no longer looks like a stuck row. Every other row prints exactly as before, and `--json` is unchanged.
