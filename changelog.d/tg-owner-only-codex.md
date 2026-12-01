## Unreleased — feat(telegram): "When I call it by name" (answer only the owner in groups) is offered on Codex agents

`agent telegram-access groups` lists `owner` among a Codex agent's answers once its Telegram bridge knows it (telegram-codex 0.5.60, which records the agent's owner and honours owner-only groups). Before, only Claude agents could be set to answer their owner alone in groups. Grok and pi agents are unchanged.
