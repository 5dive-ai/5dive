## Unreleased — fix(cli): run helpers in isolated mode (DIVE-12297)

The small python helpers inside the CLI now start in python's isolated mode, so they behave the same whichever folder you run `5dive` from. Nothing changes in what the commands do.
