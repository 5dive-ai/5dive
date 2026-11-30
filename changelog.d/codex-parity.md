## Unreleased — fix(codex): a Codex agent gets what a Claude agent gets

A Codex agent with a chat channel now closes the browser it opened at the end of each turn, so a finished turn no longer leaves Chrome running. Its standing instructions carry the same team rules a Claude agent has: how to reach a teammate, that the owner has no terminal, never to ask for a key in chat, and to check a "can't" twice before remembering it.

`agent create --effort` works for a Codex agent, and a team or pack import keeps the effort it asks for on a Codex seat (Codex's highest level stands in for `max`). A pack's non-Claude model now lands there too.

A paired Codex agent whose Telegram connection died is reported like a Claude one, its crash-loop alert reaches its own chats, and a box with only Codex agents gets its budget alerts. The nightly update no longer restarts every Codex agent: it restarts one only when its settings or its plugins changed.
