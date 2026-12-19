## Unreleased — feat(task): a step carries its latest file

`5dive task file <id> <path>` attaches the step's latest output file (a cut, a report) to the task. A new file replaces the last, so the owner always sees the newest one. The file must be under /home (the app opens files there only). The app's Tasks tab shows the file's name and time on the task's line and opens it from the task. `task file <id>` prints the attached file and `--clear` removes it. `task ls --json` and `task show --json` carry `file_path` and `file_at` (null when none is attached).
