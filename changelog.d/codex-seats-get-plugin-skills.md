## Unreleased — feat(plugins): Codex agents get a plugin's skills, not only its notes

When a plugin is added, upgraded or a new agent is hired, a Codex agent (and OpenCode, pi, Antigravity) used to get only the plugin's AGENTS.md notes. A plugin with skills and no notes, like phone, gave a Codex agent nothing.

Now each skill the plugin ships is copied into the agent's own skills folder (`~/.agents/skills`), refreshed on upgrade (a skill the new version no longer ships is taken off) and taken back on `plugin remove`. An agent's own skill with the same name is never touched. `5dive doctor` reports a Codex agent that is missing a plugin's skill.
