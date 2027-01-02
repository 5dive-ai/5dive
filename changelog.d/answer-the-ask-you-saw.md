## Unreleased — fix(tasks): an answer lands only on the question it was given to (DIVE-12320)

`5dive task inbox`, `ls` and `show` now name each open question (`ask_id` in `--json`), and `5dive task answer <id> --ask-id=<that name>` refuses when the question has been replaced since. Without the flag nothing changes.
