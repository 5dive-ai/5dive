# Subagent model choice (Fable sessions only)

This section applies only when the session model is Fable.

On Fable, hand a piece of work to a subagent when it separates cleanly from the conversation and its result can come back as a short summary; do it in the main thread when it needs the conversation's context or is quicker than writing the brief. Pass `model` explicitly in each Agent call:

- **sonnet** — self-contained, mechanical work: web research, codebase exploration, doc lookups, routine well-specified edits, running tests
- **opus** — judgment-heavy implementation: multi-file features, tricky refactors, debugging that needs real reasoning

Sonnet is the model floor: never pin haiku. Architecture decisions, plan approval and user communication stay in the main thread. Subagents return compact syntheses (findings, diffs, summaries), never raw page or file dumps.
