## Unreleased — feat(memory): every store keeps an edit-by-edit local history, and any past wording can be seen and brought back

Each agent's memory store and the shared team wiki now keep a local history on the box. Every `memory add`, `memory consolidate` pass, index rebuild and restore is recorded as it happens, and the heartbeat records hand edits once an hour. No model call, nothing leaves the box.

`5dive memory history [<slug>]` lists the revisions (`--at=<rev>` shows a memory's wording then), and `5dive memory restore <slug> --at=<rev>` brings an old wording back as a new revision, so a restore can itself be undone. `5dive memory snapshot` records now.

An agent's history is readable only by that agent, like its store. The wiki's history is readable by whoever can read the wiki. Text files only, each under 8 MB (`MEMORY_HISTORY_MAX_KB`); `MEMORY_HISTORY=off` turns recording off. Existing boxes start their history with the store as it is on the first snapshot after updating.
