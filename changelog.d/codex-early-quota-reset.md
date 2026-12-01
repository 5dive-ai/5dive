## Unreleased — fix(heartbeat): a Codex agent goes back to work when its usage limit lifts early

When a Codex agent hit its usage limit, it waited for the reset time the limit message printed, even when OpenAI lifted the limit sooner. Claude agents already had an hourly check for this; Codex agents did not.

Now the same hourly check covers Codex: one short test message per sign-in, sent as the agent itself and saved nowhere. If it goes through, every agent on that sign-in is put back to work on its task right away, and it stays un-paused instead of being paused again on the old reset time.
