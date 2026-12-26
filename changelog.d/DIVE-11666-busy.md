## Unreleased — fix(agents): a question to a busy agent is waited for, and a signed update brings 5dive's own plugins to the server (DIVE-11666)

A question sent to an agent in the middle of other work was queued and answered later, but the sender was told it might not have arrived and stopped waiting. A new hire's first report was lost this way. The queued message now counts as received, so the sender waits for the answer.

`5dive self-update` checked and unpacked 5dive's own plugins, gave them to the agents, and left the server's copy at the old version. The server's copy now moves too, from the same signed file.
