## Unreleased — fix(agents): `agent list --json` reports each agent's Auto model setting (DIVE-9620)

0.147.0 added Auto model per agent, but the agent list only reported the setting on a path real servers never run. So the app hid the Auto option on every server and partners could not switch it on. The list now says `modelMode` ("auto" or "manual") for every agent.
