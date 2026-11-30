## Unreleased — fix(heartbeat): tell when a Codex agent is working

The heartbeat and the nightly update had no direct way to tell whether a Codex agent was mid-task: the check they trust asks Claude only, so for a Codex agent they guessed from its screen.

Now they read the start and end marks a Codex agent writes for every turn. A Codex agent mid-turn is left alone and its restart waits; a finished one gets its next task. A turn that ended on a usage limit, or one cut off by a restart, gives no answer, and the older checks decide as before.
