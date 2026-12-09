## Unreleased — fix(pack): a pack update reaches the app an agent already has in My apps, and keeps the owner's site in it

A pack's own app (My apps) was installed once and never updated: when the pack changed the app's code, title or icon, agents hired before the change kept the old app. Felix's family app still showed the example family under its old name after his pack had moved on.

`agent pack-sync` (the nightly, and `agent update --from-pack`) now refreshes an app the agent already has. The pack's new files, title and icon land. What belongs to the owner stays: a folder the agent linked into the app (the family's own site), a file the agent edited, a title it renamed, any file the pack does not ship, and the app's address and open link. An app installed before this update has its old files saved next to it before the first refresh.
