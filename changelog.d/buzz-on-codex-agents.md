## Unreleased — feat(buzz): Buzz (Nostr) works on Codex agents

`channels=buzz` was refused on every agent that is not Claude Code. A Codex agent now takes it: `5dive agent buzz enable <agent>` and `5dive agent config <agent> channels=…,buzz` accept it, and the agent's Codex dispatcher runs the buzz plugin as a channel adapter (buzz plugin 0.3.0 or later). A mention arrives as a turn that carries the untrusted-input rule, and the answer is posted back to the same Buzz channel. Grok, pi and the other types are still refused, with a message naming the two that work.
