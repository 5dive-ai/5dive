## Unreleased — fix(team): hiring a team finishes on the server, and a second import finishes a cut one (DIVE-11402)

A team hired from the app was set up inside one call that the server ends after 5 minutes. On a new server three agents take longer, so the import was cut before its last part: the lead had no team instructions, no first task was opened, and the app said the team could not be added. `team import` now runs as its own job on the server. The caller still sees its progress and its result; if the caller goes away the import carries on, and running it again joins it.

If an import is cut anyway (a reboot, say), importing the same team again finishes it: each half-made agent gets its persona, skills and team instructions, the goals that were never filed are filed, and the lead's first task is opened once. A finished team is left alone, as before.

`project ls --json` now says how each team's last import stands (`imports`: running, done or failed), and `/var/lib/5dive/team-import/<team>.log` (root only) has every step with its time. Agents are also told not to put task numbers or "I'll be woken" in messages to their owner.
