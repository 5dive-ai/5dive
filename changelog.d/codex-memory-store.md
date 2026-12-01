## Unreleased — feat(memory): Codex agents get the same 5dive memory as Claude agents

A Codex agent could not save to its 5dive memory: `5dive memory add` answered "no memory store found", and the nightly pass that turns finished sessions into memories skipped Codex agents as having nothing to read.

Now a Codex agent's store is made the first time it is needed, in the same place Claude agents and team seeding already use, so search, seeding and sharing all see it. The nightly pass reads Codex's own session logs and runs on the agent's Codex sign-in. Codex agents are also told in their standing instructions how to search and save memories.
