## Unreleased — feat(agents): Discord on Codex agents

A Codex agent can now be created with `--channels=discord` (or switched to it with `agent config <name> set channels=discord discord.token=<token>`). Before, the CLI refused with "no discord build".

The bot token and the access list live in the agent's `~/.codex/channels/discord/`, in the same shape the Claude Discord plugin uses, so `5dive agent pair <name> --code=<code>` approves a stranger's pairing code the same way. The Codex dispatcher serves the channel through telegram-codex's bundled Discord adapter (5dive-plugins, telegram-codex 0.5.61).

`5dive agent types --json` now says per type whether this box can wire Discord on it (`discord: true|false`), so the app offers Discord on a Codex agent only once the box can.
