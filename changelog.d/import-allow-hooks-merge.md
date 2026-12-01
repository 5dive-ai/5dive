## Unreleased — fix(import): `--allow-hooks` adds the pack's hooks next to 5dive's own instead of replacing them

Importing an agent pack with `--allow-hooks` used to replace the whole hooks block in the new agent's settings, so the agent lost 5dive's own hooks: the one that brings its task and notes back after a restart, and, on an agent with no chat channel, the guard that stops it waiting at a question nobody can see. The pack's hooks are now added beside them, and importing the same pack twice does not add anything twice.

A pack's plugin list is merged the same way, so it can no longer turn off the agent's own chat plugin. Without `--allow-hooks` the pack's hooks are still left out, with a warning.
