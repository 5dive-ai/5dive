## Unreleased — fix(install): the nightly update adds Codex to an older box's included AI (DIVE-10595)

The step that adds Codex to the included AI of a box built before 2026-12-01 ran only on `sudo 5dive self-update`, which a managed box's nightly update never runs, so those boxes still had no Codex on their included AI. The nightly update (and the app's "Run updates") now runs it too. It changes nothing on a box that already has the route or runs a relay, and an older CLI pin skips it silently.
