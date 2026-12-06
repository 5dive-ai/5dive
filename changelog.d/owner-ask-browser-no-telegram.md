## Unreleased — fix(owner-ask): a browser ask reaches the owner in the 5dive app when the agent has no Telegram (DIVE-10009)

When an agent's browser step needs the owner's yes and that agent has no Telegram (the lead agent `claude` never has one), the owner now gets a note in the 5dive app chat saying what is waiting and to approve or decline it in Browser › Waiting for you. It is sent once per ask, and the lead agent's own browser asks are no longer refused as unknown.
