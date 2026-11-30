## Unreleased — feat(agents): Codex agents follow the owner's autonomy mode

Setting an agent to "follow your own calls" (yolo) or Team freedom YOLO (full) used to do nothing on a Codex agent: the start log said "ignored", `agent config set autonomy=` refused it, and Team freedom skipped Codex agents.

A Codex agent now gets the same instruction a Claude agent gets, written into its `~/.codex/AGENTS.md` at every start, so it holds after a restart or a cleared chat. Setting it back to standard removes it and leaves the file exactly as it was. `agent config` and Team freedom set it on Codex agents too.
