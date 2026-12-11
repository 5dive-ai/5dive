## Unreleased — fix(auth): `agent auth poll` says no when it cannot update the sign-in (DIVE-10411)

Run without root, `5dive agent auth poll` could not save the sign-in's progress and still answered "ok, waiting for a link" forever, so the Telegram /login never retried with sudo and timed out on every box. It now answers with a clear error that names the `sudo` command, so callers retry with root. A sign-in that has already finished still reads fine without root.
