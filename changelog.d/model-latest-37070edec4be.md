## Unreleased — fix(models): new agents start on the newest model of the same family (claude-opus,claude-sonnet)

The daily model check found a newer model in the same family and the same price, and moved the default: `claude-opus-5-5` → `claude-opus-5-6`, `claude-sonnet-5-5` → `claude-sonnet-5-6`. Agents on a default move to it at the update after a live test of the new model answers, where the rollout is on. A model you picked is never changed.
