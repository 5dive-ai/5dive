## Unreleased — feat(secrets): the owner chooses which agents can use a key (DIVE-12039)

A saved key used to reach every agent on the server, so one agent that printed its environment gave away all of them. Now a key can be for the agents you name: `5dive tool set github --agents=carol,bob`, or `5dive tool grant` and `5dive tool revoke` for one already saved. `5dive tool ls` shows who can use each key, never the key. After a revoke it names each agent that still holds the key until it is restarted.

A key an agent asks you for now goes to that agent and its team only; it says `--agents=all` when every agent needs it. Keys you saved before stay as they are, and a key you add in the app is still for everyone. An agent with full root can still read any key on the server.
