## Unreleased — feat(agent): new agents start on each provider's newest model, and agents on a default move with it (DIVE-10882)

A new Codex agent now starts on the newest GPT on Codex's own model list (today GPT-6.3 Astra), not a model written into the CLI. Kimi, Gemini, MiniMax and Anthropic defaults for Hermes, OpenClaw and Claude Code on Moonshot are read the same way, from the provider's own list, with the seat's key when it has one. The lists are cached for a day; the old ids are kept only for a box that cannot read any list.

Each agent now remembers whether its model was picked by you or given by default. On every update, a Codex agent on a default model moves to the newest GPT and restarts when idle, and its activity page says so. A model you picked is never changed: `5dive agent config <name> set model=default` hands the choice back.
