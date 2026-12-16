#!/usr/bin/env bash
# Stop hook: deliver a spooled a2a message at the seat's own TURN END (DIVE-10752).
#
# WHY. A message sent to a busy seat waits in its spool (~/.5dive/a2a-queue,
# DIVE-4214). Until this hook, only the heartbeat tick drained it, and only when
# it caught the seat idle inside its drain budget. A seat its owner is chatting
# with is busy at nearly every tick, so the spool starved for hours (box report
# 3661: two messages spooled at 17:53Z, delivered 19:25Z and ~19:45Z).
#
# WHAT IT DOES. Fires on Stop, as this seat's own uid. When the spool holds a
# message, it starts `sudo -n 5dive agent _a2a_turn_end` DETACHED and returns at
# once: the turn is not over until this hook returns, so the drain has to run
# after it. The verb waits for the seat to read idle with an empty composer and
# types ONE message (same rules as the heartbeat drain). Its turn's own end fires
# this hook again, so a backlog drains one message per turn.
#
# COST WHEN THERE IS NOTHING SPOOLED: one glob, no process, no sudo.
# Exit code is always 0 and nothing is printed: this hook must never block a Stop
# or feed text back to the model.
set -u

dir="${HOME:-}/.5dive/a2a-queue"
[[ -n "${HOME:-}" && -d "$dir" ]] || exit 0
compgen -G "$dir/*.msg" >/dev/null 2>&1 || exit 0
[[ "$(id -un 2>/dev/null)" == agent-* ]] || exit 0

FIVEDIVE_BIN="${FIVEDIVE_BIN:-/usr/local/bin/5dive}"
[[ -x "$FIVEDIVE_BIN" ]] || exit 0
command -v setsid >/dev/null 2>&1 || exit 0
# All three standard streams closed: Claude Code waits for the hook's pipes to
# close, so a child holding one would hold the turn open.
setsid -f sudo -n "$FIVEDIVE_BIN" agent _a2a_turn_end </dev/null >/dev/null 2>&1 || true
exit 0
