## Unreleased — feat(agent): switch an agent to and from Antigravity in place (DIVE-10805)

`5dive agent switch <name> --to=antigravity` moves a Claude Code, Codex or Grok agent onto Antigravity (Google's agy) on a Google AI sign-in, and `--to=claude|codex|grok` moves it back. It is the same agent: name, bot, tasks and skills stay; its instructions are carried into `~/.gemini/GEMINI.md`, its memory stays searchable and its index rides along, and the sign-in is put in the agent's own home so it does not start on agy's login screen.

Moving an agent onto a Google AI account (or an Antigravity agent onto another plan) with a plain account change is now refused with the same sentence the app shows, instead of leaving the agent on a login it cannot use. The confirmed form can name the harness: `--switch-harness=antigravity`.

Sections a plugin writes into an agent's instructions (Browser, a2a) are no longer copied across a switch; the new side gets its own.
