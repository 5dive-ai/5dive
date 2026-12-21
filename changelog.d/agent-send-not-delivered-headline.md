## Unreleased — fix(agent): a send that did not go through no longer starts with "OK —", and `--wake` uses the seat's sudo grant (DIVE-11121)

`agent send` (and the `_deliver` path behind it) now prints `error: send to agent '<x>' is unconfirmed — …` when the message could not be confirmed, matching its exit code 12. Before, that line started with `OK —`, so a script reading only the last line counted a lost message as sent. A question `ask` could not confirm now starts with `warn:`. Delivered and queued sends still print `OK —`, and the `--json` receipts are unchanged.

`agent send --wake` from a seat that cannot reach the target directly is now re-run under `sudo -n` when the seat's sudo grant allows it, as other root-only commands are. A seat without that grant is still refused, with the standard "must run as root" message that names who on the box can run it.
