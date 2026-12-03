## Unreleased — feat(helper): an agent hires the helper its own pack lists, with no owner tap

A listed agent can now bring in its own helper after the owner says yes in chat: `5dive helpers hire ada --model=sonnet`. It works only for packs the agent's own pack lists under `helpers` in its manifest. The helper gets the same access level as the agent or a narrower one, and it reports to that agent, so `agent skill ada give <skill>` works right away. The hire is refused past the account's plan size, past 3 helpers for one agent, and when the hirer is itself a helper.

`5dive helpers model <name> <model>` switches the AI of a helper you hired, and of no other agent. `5dive helpers list` shows which helpers your pack lists and which ones you have hired. Existing standard seats get the one new sudo line on their next update.
