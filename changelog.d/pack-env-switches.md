## Unreleased — fix(pack): a pack can set 5dive's own switches, such as turning the browser finish check off

A pack had no way to set an env switch for its agents (a genealogy pack wanted `FIVEDIVE_BROWSER_FINISH_CHECK=0`). A pack manifest's `config.env` now lands in the agent's settings, for `FIVEDIVE_*` names only: never a credential-shaped name (key, token, secret, password), never a value that is not plain text. A setting the agent already has wins over the pack. Export carries the same switches.
