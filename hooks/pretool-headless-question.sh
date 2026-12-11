#!/usr/bin/env bash
# PreToolUse hook for HEADLESS claude agents — seats with no channel that can
# carry a question to a person (DIVE-4293).
#
# Why this exists at all, given bypassPermissions: bypass skips PERMISSION
# prompts. AskUserQuestion is not a permission prompt — it is a tool the model
# calls ON PURPOSE, and nothing in permissions.deny, no bypass mode and no
# liveness rule touches it. On a seat with a paired channel the telegram
# plugin's own PreToolUse hook bridges the picker to the phone. On a seat
# WITHOUT one the picker renders into a tmux pane nobody is looking at and the
# session sits at "Enter to select" until a human walks past it.
#
# MEASURED 2026-09-11: dev2 (enabledPlugins {}) called AskUserQuestion at
# ~05:40Z and sat on the picker until lodar noticed at 07:12Z — 92 minutes, two
# rows with finished, committed, gate-cleared work waiting on a push.
#
# The guard that existed was folded INTO the telegram plugin (cmd_doctor.sh:940),
# which is precisely the seat where a human CAN answer. This is the same guard
# for the seat where one cannot.
#
# Wired into $HOME/.claude/settings.json by src/lib/agent_setup.sh's
# preseed_claude_agent, only when the seat has no telegram/discord channel.
# Deliberately NOT installed beside the plugin's copy: two PreToolUse denies on
# the same tool would double-fire.

#
# DIVE-10399: "no channel" is not "nobody watching". On a self-installed box
# the owner talks to the seat in its own terminal (`5dive agent attach`, a
# plain `tmux attach`), and a deny there refuses a choice the owner is sitting
# in front of, then shows them a refusal written for the model (box bug report
# 2879). So the call is ALLOWED when a person is attached to this seat's own
# tmux session right now, and denied otherwise. "A person is attached" counts
# a client only when all three hold, because each one was a real false signal:
#   - it can type (not `attach -r`): `5dive wall --follow` attaches read-only;
#   - it is not itself running inside another tmux server: `5dive wall
#     --follow-rw` keeps a read-write client on every seat from a pane of a
#     DETACHED wall session (poke-two, since 2026-09-18), watched by nobody;
#   - it had input within FIVEDIVE_QUESTION_WATCH_IDLE_S (default 3600s): a
#     terminal left attached overnight is not a person looking.
# Anything unreadable — no $TMUX, tmux missing or failing, no clients — keeps
# the deny. Fail-safe matters: dev2's 92-minute stall had no client attached.

set -u
payload=$(cat)
tool=$(printf "%s" "$payload" | jq -r ".tool_name // empty" 2>/dev/null)

_proc="${FIVEDIVE_PROC_ROOT:-/proc}"

# 0 if <pid> descends from a tmux server process (a nested client), OR if the
# chain cannot be read (hidepid, a vanished pid): an unproven client is not
# counted as a person. 1 only when the walk reaches init cleanly.
_nested_in_tmux() {
  local p=$1 i comm stat
  [[ "$p" =~ ^[0-9]+$ ]] || return 0
  for ((i = 0; i < 64; i++)); do
    (( p > 1 )) || return 1
    comm=$(cat "$_proc/$p/comm" 2>/dev/null) || return 0
    [[ "$comm" == "tmux: server" ]] && return 0
    stat=$(cat "$_proc/$p/stat" 2>/dev/null) || return 0
    stat=${stat##*) }            # drop "pid (comm) " — comm may hold spaces
    p=$(awk '{print $2}' <<<"$stat")
    [[ "$p" =~ ^[0-9]+$ ]] || return 0
  done
  return 0
}

# 0 if a person is attached to this pane's session and can answer a picker.
_owner_watching() {
  [[ -n "${TMUX:-}" ]] || return 1
  command -v tmux >/dev/null 2>&1 || return 1
  local to=() sess now idle ro pid act
  command -v timeout >/dev/null 2>&1 && to=(timeout 3)
  if [[ -n "${TMUX_PANE:-}" ]]; then
    sess=$("${to[@]}" tmux display-message -p -t "$TMUX_PANE" '#{session_name}' 2>/dev/null) || return 1
  else
    sess=$("${to[@]}" tmux display-message -p '#{session_name}' 2>/dev/null) || return 1
  fi
  [[ -n "$sess" ]] || return 1
  now=$(date +%s); idle=${FIVEDIVE_QUESTION_WATCH_IDLE_S:-3600}
  [[ "$idle" =~ ^[0-9]+$ ]] || idle=3600
  while read -r ro pid act; do
    [[ "$ro" == 0 && "$act" =~ ^[0-9]+$ ]] || continue
    (( now - act <= idle )) || continue
    _nested_in_tmux "$pid" && continue
    return 0
  done < <("${to[@]}" tmux list-clients -t "$sess" \
             -F '#{client_readonly} #{client_pid} #{client_activity}' 2>/dev/null)
  return 1
}

case "$tool" in
  AskUserQuestion|ExitPlanMode)
    _owner_watching && exit 0
    jq -n --arg t "$tool" '{
      hookSpecificOutput: {
        hookEventName: "PreToolUse",
        permissionDecision: "deny",
        permissionDecisionReason: ("Nobody is watching the screen of this agent, so it picks the recommended option itself instead of asking.\n\nNo human sits at this keyboard. Take the option you marked Recommended (or the first) and continue; write the alternatives on the task body.\n\nThis seat has no paired channel, so \($t) renders a picker into a tmux pane nobody is reading and the session blocks until someone walks past it. If the choice genuinely needs a person, it is a gate, not a picker: file one with `5dive task need <IDENT> --type=decision --ask=\"...\" --options=\"<first choice spelled out>|<second choice spelled out>\" --recommend=\"<one of those option texts>\"`, which pings the owner and leaves a record. Otherwise proceed on your own recommendation and record the alternatives you did not take in the task body.")
      }
    }'
    ;;
esac

exit 0
