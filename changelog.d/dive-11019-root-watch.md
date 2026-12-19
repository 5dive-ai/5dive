## Unreleased — feat(guard, pack): an agent offers one fix and the owner's tap applies it; a pack declares its standing loops (DIVE-11019)

`5dive guard fix <step> <target> --why="<what was found, the risk, how>"` lets a security agent
offer the fix for something it found that was already there. The owner gets one card: what was
found, the fix, and an Apply button. The tap applies exactly that block, and it stays until the
owner taps Undo. The same list, never-touch rules and hourly limits apply; only the "reaches only
what is new" rule is waived, because the owner said yes to that one thing. The agent that offered
the fix cannot apply it itself.

A character pack's `manifest.json` may now declare `"loops": [{"id", "title", "cron", "prompt"}]`.
`agent import` (and so hiring the agent, alone or in a team) sets each one up as a recurring task
for that agent, with no owner step. Re-importing does not double them. A malformed entry, or one
that names another marketplace pack, is skipped with a warning.
