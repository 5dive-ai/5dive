## Unreleased — feat(task): Codex agents get the "reply to answer" line on high-stakes gates (DIVE-9627)

A high-stakes gate sent through a Codex agent's Telegram now carries the same "or reply `DIVE-N approved`" line a Claude agent's does, in the first alert and in every reminder. telegram-codex 0.5.59 answers that typed reply, so the line is no longer withheld from Codex. Grok and Antigravity still get the buttons only.
