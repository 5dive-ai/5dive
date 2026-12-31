## Unreleased — fix(auth): the shared login folders keep one writer when a sign-in is linked (DIVE-12078)

The Codex, Hermes and OpenClaw folders in the shared account are set to mode 2750 when a sign-in is linked. Agents still read the login from there.

`codex` typed in the shell of an agent that is not a Codex agent is no longer signed in: servers used to point every shell at the shared Codex login, and now only the shared account uses it. Codex agents are not affected, they keep their own copy.
