## Unreleased — feat(heartbeat): a Codex worker seat starts each task fresh by default, like a Claude one

When an agent is put on a heartbeat, 5dive picks "fresh" (a clean conversation for each task) for a seat that only takes work from another agent and has no chat with a person. Codex seats were always left out, because clearing a Codex conversation did not work. It works now on both kinds of Codex seat, and was checked on a live one, so Codex seats follow the same rule. A Codex seat that chats with a person still keeps its conversation. `--fresh` / `--no-fresh` still override it.
