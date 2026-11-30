## Unreleased — fix(usage): Codex agents show what each day used in "What {name} did"

A Codex agent's day-by-day page showed its work but no cost line on any day: `5dive usage` kept per-day figures only for Claude agents. It now splits a Codex agent's usage by day too, so `5dive agent activity <name>` shows tokens, turns and (when OpenAI reports it) the share of the weekly limit for each day. The days add up to the agent's total for the same window.
