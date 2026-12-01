## Unreleased — feat(agent): see what an agent remembers about you, and delete any line

`5dive agent memory <name>` lists what the agent has stored about you and your business, one plain line per fact, newest first. `--forget=<id>` deletes one fact: its file and its index line go, and the running agent is told to stop using it. The app shows it as «What {name} remembers» in the agent's settings.

Claude Code agents are shown today. For Codex, OpenClaw and Hermes agents it says plainly that the memory cannot be shown here yet.
