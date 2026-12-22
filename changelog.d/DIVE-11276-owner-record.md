## Unreleased — feat(people): the owner's answers have a place of their own

When the owner taps Allow or No on a card from a plugin channel such as email, the answer now goes to `/var/lib/5dive/owner/<agent>/answers/<channel>/`. The agent can read that folder and cannot write to it. The old copy in the agent's own folder is still written, so an older plugin keeps working.

The folder starts with the answers the board already holds, so nothing has to be approved twice. `5dive people knock store <agent>... --channel=<c>` (root) makes it ahead of the first card. Removing an agent removes its folder. (DIVE-11276)
