## Unreleased — feat(agent): every change to an agent's setup is kept, and one command puts it back (DIVE-9564)

`5dive agent history <name>` lists every change to an agent's setup, newest first: when, and what changed (instructions, skills, model and effort, who may write to it, settings). A minute tick (`/etc/cron.d/5dive-agent-history`) keeps a new version whenever those files change, whoever changed them.

`5dive agent history <name> --to=<n>` puts the setup back exactly as version `n` had it and restarts the agent if it is running. The current setup is kept first, so a rollback can be undone the same way. Memory, work files, chat history and channel tokens are never kept and never touched, and neither is a skill's `node_modules` or `.git`; only the files that differ from version `n` are rewritten. The app shows this as "Changes to {name}".
