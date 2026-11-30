# 5dive hooks

Claude Code hooks installed into `/usr/local/lib/5dive/` by `install.sh` and
wired into a new agent's `~/.claude/settings.json` by `preseed_claude_agent`
in the bundle. They're claude-only and only get wired when the agent's
`channels=telegram` — two of them unblock known deadlocks in Anthropic's
official Telegram plugin, the rest mirror inter-agent traffic into a shared
group.

| File | Hook event | What it fixes |
| --- | --- | --- |
| `pretool-telegram-question.sh` | `PreToolUse` | **Deadlock: invisible pickers.** Denies `AskUserQuestion` and `ExitPlanMode`. Both render numbered-option pickers in the local tmux pane only — a Telegram user never sees them, and the agent blocks forever waiting on keyboard input. The hook tells claude to inline the question as a normal Telegram reply instead. |
| `pretool-headless-question.sh` | `PreToolUse` | **Deadlock: nobody at the keyboard.** The same deny, for a seat with NO channel — `bypassPermissions` does not cover `AskUserQuestion`/`ExitPlanMode` (they are tool calls, not permission prompts), so a headless seat sits at `Enter to select` until a human walks past the pane (DIVE-4293). Tells claude to take its own Recommended option and write the alternatives on the task body. Wired only when the seat has no telegram/discord channel, so it never double-fires with the plugin's copy. |
| — | `Stop` | **The Telegram reply/relay hooks are not here.** The Stop-hook auto-relay and reply check live in [5dive-ai/5dive-plugins `plugins/telegram/hooks/`](https://github.com/5dive-ai/5dive-plugins/tree/main/plugins/telegram/hooks) (`stop-reply-check.ts`). Send fixes there; the shell copy that used to sit in this folder was wired by no seat and was removed (DIVE-4889). |
| `stop-failure-telegram.sh` | `StopFailure` | **Deadlock: 5h rate limit.** Relays failure details to the paired chat. On rate-limit specifically: auto-presses "1" (wait) on the blocking tmux prompt (the agent never sees it otherwise) and spawns `resume-after-reset.sh` so the session wakes itself when the limit clears. |
| `resume-after-reset.sh` | — (helper) | Detached helper for the 5h-rate-limit deadlock fix above. Not a hook — spawned by `stop-failure-telegram.sh`. Sleeps until the parsed reset epoch, sends `continue` + Enter to the original tmux pane, then pings Telegram so the user knows the agent is back. |
| `userprompt-mirror-inter-agent.sh` | `UserPromptSubmit` | Receiver-side mirror: when an inbound `[5dive-msg from=X id=Y]` envelope lands in this agent's session, post the body to the shared Telegram group so the operator can watch agent-to-agent traffic. Replaces an earlier sender-side `PreToolUse` hook that couldn't see heredoc-built bodies. Silent when no group is configured. |
| `stop-browser-teardown.sh` | `Stop` | **Frozen seat: leaked Chrome.** `agent-browser` never closes the headless Chrome tree it launches, and Claude Code reports native status `busy` while any background shell lives — so a finished turn keeps the seat undispatchable for as long as that Chrome runs (measured 2026-09-11: 1h20m). Closes the tree at turn end (`agent-browser close --all`, then uid-scoped TERM/KILL of survivors). Channel-independent; wired at boot by `5dive-agent-start` (Claude: settings.json; a Codex seat with a channel: a config.toml Stop hook its dispatcher trusts, DIVE-9623), so existing seats pick it up on one restart. A turn that needs the browser to outlive it writes an expiry epoch to `~/.5dive/browser-lease`. |
| `stop-mirror-inter-agent.sh` | `Stop` | Receiver-side reply mirror: at end-of-turn, if the inbound was a `[5dive-msg]` envelope, post the agent's reply text to the same group. Pairs with `userprompt-mirror-inter-agent.sh` to put both halves of an inter-agent exchange in one room. |

## Lifecycle

```
agent create … --channels=telegram --type=claude
        │
        ▼
preseed_claude_agent (in 5dive bundle)
        │
        ├─ writes ~/.claude/settings.json with hook paths pointing at /usr/local/lib/5dive/
        └─ writes /etc/5dive/connectors/telegram-<agent>.env with TELEGRAM_BOT_TOKEN

5dive-agent@<name>.service exports the connector env, then starts claude.
Hooks fire on every PreToolUse / Stop / StopFailure within that session.
```

## Editing

Edit the file in `hooks/` and commit — `install.sh` curls these from `$REPO`
on every install/upgrade, so the next `5dive agent create` (or
`install.sh --upgrade` on an existing host) picks up the change. Existing
agents keep running the version on disk until their host runs upgrade.

There is no per-agent override path — these are global hooks. If you need
agent-specific behavior, branch on environment variables the connector env
file exports, not on file paths.
