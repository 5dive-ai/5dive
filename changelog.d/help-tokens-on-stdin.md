## Unreleased — docs(help): tokens go in on stdin, and `project add` names its argument (DIVE-11352)

The help for `agent create`, `agent import` and `agent clone` now shows `--telegram-token=-` and `--discord-token=-`, the form that reads the token from stdin instead of putting it on the command line. `5dive project add` calls its argument `<project>`, so secret scanners stop reading the line as a key. Nothing that worked before stops working.
