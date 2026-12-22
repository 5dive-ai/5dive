## Unreleased — fix(agent): an agent moved to a Claude login no longer keeps a model that login cannot run (DIVE-11297)

An agent that had run Claude Code on another AI account, then moved to Codex, kept that old model in its settings. Moving it to a Claude login brought the model back, and Claude refused every message, so the agent came up "running" and answered nothing. The switch now checks the kept model against the new account, moves it to Opus when a Claude login cannot run it, and says so in the result. A Claude model you chose stays. Agents already stuck are repaired by the nightly update.

The email channel now follows the move too, and the nightly update adds it to agents that lost it. `5dive agent info` no longer calls a healthy agent's channels "wedged or gone" because of a record its old Codex bridge left behind.

On a server with several AI sign-ins, a switch no longer now and then refuses an account that is signed in.
