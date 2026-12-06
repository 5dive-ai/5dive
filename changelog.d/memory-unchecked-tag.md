## Unreleased — fix(memory): an unchecked note says so where the agent reads it

A note the memory pass wrote without checking it (`confidence: low`, or a `no_check:` reason) looked just like a checked fact in `memory search` and `memory get`, and one was passed on to an owner as a fact. Now its search row starts with "UNCHECKED, treat as a lead", and `memory get` prints that line, with the reason, above the note. Ranking is unchanged.
