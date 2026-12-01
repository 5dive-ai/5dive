## Unreleased — feat(pack): an agent's demo page travels with its pack

A pack can carry `demo/`: a short video of real runs and a few real example asks, which the 5dive app shows as «See it work» on the pack's listing. `agent import` now keeps it with the agent (`~/.claude/demo/`) and `agent export` puts it back into the pack, so an author who packs their own agent keeps its demo through export and import. Only plain files travel (no links, no subfolders), at most 12 files and 12 MB. A single-file export says it left the demo out.
