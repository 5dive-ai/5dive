## Unreleased — fix(a2a): a message to a busy seat lands when its turn ends, and the seat can read what is waiting (DIVE-10752)

A message sent to a seat that is busy waits in its spool. Until now only the heartbeat delivered it, and only if it caught the seat idle, so a seat its owner was chatting with could hold a teammate's message for hours. Claude seats now get a Stop hook: when a turn ends and something is spooled, one message is typed in as soon as the seat is idle with an empty composer (a half-typed prompt from the owner is never cleared for it). A backlog drains one message per turn. Existing seats are wired at the next update.

`5dive agent spool` lists what is waiting for your own seat, oldest first; it never delivers or deletes. `agent list` now says `mid-turn` instead of `idle (no work)` for a seat whose spool the heartbeat could not deliver because the seat was busy.
