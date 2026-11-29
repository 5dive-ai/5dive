## Unreleased — feat(agent): `5dive agent activity <name>` — what an agent did, day by day, and what each day used

A new read-only verb lists one agent's last 7 days, newest first: tasks it started, handed in, finished or had sent back; the messages it sent you and its teammates; how often it used the browser, and every browser step that pays, posts, sends or deletes. Each day also says about how much of the weekly limit it used (the account's own figure, split by plan tokens across the seats on it), or the tokens when the AI reports no limit.

Nothing new is recorded: every line is read from what the box already keeps (the task ledger, the audit log, the Telegram message log, the browser's approvals, the agents' transcripts). `5dive usage --json` agent rows now also carry `days`, the same turns by the box's calendar day. The app's agent page uses this for «What {name} did».
