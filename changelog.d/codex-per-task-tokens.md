## Unreleased — feat(tasks): count a Codex agent's tokens per task

A task worked by a Codex agent showed no token figure: its work record never named the Codex conversation, and the loop's spend ceiling skipped Codex agents entirely, so a token budget on their work never moved.

Now `task start` on a Codex agent records which Codex conversation did the work, and both per-task token counters read Codex's own session files. Each task is charged only its own turns, with cached input left out, the same rule as for Claude agents. A Codex session file that cannot be read says "not reached", never zero.
