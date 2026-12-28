## Unreleased — fix(security): agents can no longer change each other's scripts (DIVE-11955)

Files an agent made in its own home could be changed by every other agent on the server, including scripts it runs on a schedule. Now only that agent can change them. The update fixes existing agents, stopped ones too, and new files are made that way. Agents can still read each other's work, and shared project folders work as before.
