## Unreleased — fix(agent): Codex seats enrolled before 0.148.0 no longer report "a fresh wake does not work on codex" (DIVE-9757)

0.148.0 (DIVE-9648) let Codex seats start each task fresh, but a seat enrolled earlier kept the old
stored reason, so `agent list --json` told the box's own agents a limit still existed. The list and
`agent show --json` now read that retired reason as "kept from an enrolment before 0.148.0; a Codex
seat can start each task fresh now (sudo 5dive heartbeat on <name> --fresh)". The seat's mode is not
changed and nothing is written: turning fresh on stays the owner's call.
