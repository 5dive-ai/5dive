## Unreleased — fix(people): a knock remembers whether the agent is writing out or someone is writing in (DIVE-10801)

When an agent's first email to a new address waits for the owner, `people ls --json` now says it is the agent writing out (`kind: "send"`), so the apps can ask "Maya wants to email this address" instead of "this address wants to talk to Maya". The text list says the same.
