## Unreleased — fix(auth): the shared login folders keep one writer when a sign-in is linked (DIVE-12078)

The Codex, Hermes and OpenClaw folders in the shared account are set to mode 2750 when a sign-in is linked. Agents still read the login from there.
