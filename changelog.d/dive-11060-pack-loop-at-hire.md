## Unreleased — feat(pack): a standing loop can start at hire (DIVE-11060)

A pack loop may now say `"atHire": true`. Its first run starts the moment the agent is imported,
instead of waiting for the first slot of its schedule. Root's watch uses it to run every 6 hours
and still be watching from the minute it is hired. A re-import does not start it again.
