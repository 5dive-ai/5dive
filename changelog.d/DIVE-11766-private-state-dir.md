## Unreleased — fix(security): agents can no longer change each other's message queue (DIVE-11766)

An agent's `~/.5dive` folder holds the messages waiting for it. On some boxes other agents could write there and change those messages. The folder is now private to its agent: every start sets it, so an existing box is fixed at the next restart or nightly update.
