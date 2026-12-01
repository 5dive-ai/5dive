#!/usr/bin/env bash
# DIVE-9660: the background-shell reaper on a CODEX seat.
#
# _hb_bg_shell_sweep (DIVE-4298) decides WHEN to reap from Claude's done line
# ("done 8:09 AM · 2 shells still running"). A Codex pane never prints one, so
# the sweep never fired on a Codex seat: a shell left running by a finished turn
# lived until the seat restarted. The sweep now asks the seat's native reading
# (DIVE-9643, the rollout reader) first. These arms drive the REAL reading on
# rollout fixtures, through the sweep:
#   1. an open codex turn never reaps, and resets the tick count;
#   2. an idle seat with no shell past the reaper's grace never reaps;
#   3. an idle seat with shells reaps on the _HB_DONE_SHELL_REAP_TICKS'th tick,
#      naming DIVE-9660; a busy tick in between starts the count again;
#   4. no codex reading, or a claude process, keeps the pane path unchanged;
#   5. the owed-restart reap does not take its 24h pass over an open codex turn;
#   6. pre-fix tree: the same idle codex seat with shells never reaped.
#
# Run: bash tests/heartbeat_codex_bg_shell_sweep_unit.sh   (no root, no network, no tmux.)
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
. "$(dirname "${BASH_SOURCE[0]}")/lib/pinned_baseline.sh" \
  || printf 'pinned baseline helper: UNRESOLVED (tests/lib/pinned_baseline.sh not reachable)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
SRC=src
TMP="$(mktemp -d /tmp/hb-codex-sweep.XXXXXX)"

for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/agent_setup.sh lib/state.sh lib/audit.sh lib/registry.sh \
         lib/tasks_db.sh lib/actor.sh lib/codex_rollout.sh cmd_task.sh cmd_org.sh \
         cmd_project.sh cmd_agent_runtime.sh cmd_supervisor.sh cmd_heartbeat.sh; do
  # shellcheck source=/dev/null
  source "$SRC/$f"
done
set +e

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }
eq()    { if [[ "$2" == "$3" ]]; then ok_t "$1"; else bad_t "$1" "want [$3] got [$2]"; fi; }

now=$(date +%s)
isots() { date -u -d "@$1" '+%FT%T.000Z'; }
export _HB_CODEX_HOME_ROOT="$TMP/home"
rollout() { # <seat> <mtime-epoch> <line>...
  local seat="$1" mt="$2"; shift 2
  local d="$_HB_CODEX_HOME_ROOT/agent-$seat/.codex/sessions/2026/11/30"
  mkdir -p "$d"; rm -f "$d"/*.jsonl
  local f="$d/rollout-2026-11-30T00-00-00-$seat.jsonl"
  printf '{"timestamp":"%s","type":"session_meta","payload":{"id":"%s"}}\n' "$(isots "$mt")" "$seat" > "$f"
  local l; for l in "$@"; do printf '%s\n' "$l" >> "$f"; done
  touch -d "@$mt" "$f"
}
ev() { printf '{"timestamp":"%s","type":"event_msg","payload":{"type":"%s"}}' "$(isots "$2")" "$1"; }
turn_open()   { rollout "$1" $((now - 30)) "$(ev task_started $((now - 60)))"; }
turn_closed() { rollout "$1" $((now - 30)) "$(ev task_started $((now - 600)))" "$(ev task_complete $((now - 500)))"; }

P0=$((now - 3600))
CLAUDE_PID=""
_hb_claude_pid()   { printf '%s' "$CLAUDE_PID"; }
_hb_codex_started() { case "$1" in nocodex) return 1 ;; *) echo "$P0" ;; esac; }
_agent_dispatcher_turn_state() { return 1; }               # no dispatcher record: the rollout answers
id() { if [[ "${1:-}" == -u ]]; then echo 0; else command id "$@"; fi; }   # read fixtures as if root

# Tick counter and reaper are FILE-backed: the sweep reads both inside $( ).
TICKF="$TMP/tick"; printf '0' > "$TICKF"
with_registry_lock()   { "$@"; }
_hb_mark_done_shells() { local n; n=$(( $(cat "$TICKF") + 1 )); printf '%s' "$n" > "$TICKF"; printf '%s' "$n"; }
_hb_clear_done_shells(){ printf '0' > "$TICKF"; }
SHELLS=0; REAPF="$TMP/reap"; : > "$REAPF"
_reap_stale_shells() {
  local a; for a in "$@"; do [[ "$a" == --dry-run ]] && { printf '%s' "$SHELLS"; return 0; }; done
  printf '%s\n' "$*" >> "$REAPF"; printf '%s' "$SHELLS"
}
reaps() { grep -c . "$REAPF"; }
LOGGED=""; _hb_log() { LOGGED+="$1"$'\n'; }
PANEF="$TMP/pane"; : > "$PANEF"                            # file-backed: read inside $( ) too
_hb_pane_capture() { echo x >> "$PANEF"; printf ''; }
pane_reads() { grep -c . "$PANEF"; }
reset() { printf '0' > "$TICKF"; : > "$REAPF"; : > "$PANEF"; LOGGED=""; }

# ---- 1. an open turn never reaps ----------------------------------------------
reset; SHELLS=3; turn_open s1
_hb_bg_shell_sweep s1; _hb_bg_shell_sweep s1; _hb_bg_shell_sweep s1
eq "open codex turn: no reap across 3 ticks"           "$(reaps)" 0
eq "open codex turn: says why"                         "$_HB_SWEEP_WHY" "native: a codex turn is open"
eq "open codex turn: the pane is never read"           "$(pane_reads)" 0

# ---- 2. idle, nothing past the grace ------------------------------------------
reset; SHELLS=0; turn_closed s2
_hb_bg_shell_sweep s2; _hb_bg_shell_sweep s2
eq "idle codex seat, no stale shell: no reap"          "$(reaps)" 0
eq "idle codex seat, no stale shell: says why"         "$_HB_SWEEP_WHY" "native: codex idle, no agent shell past the reaper's grace"

# ---- 3. idle with shells: reap on the threshold tick ---------------------------
reset; SHELLS=2; turn_closed s3
_hb_bg_shell_sweep s3
eq "idle + 2 shells, tick 1: counting, no reap"        "$(reaps):$_HB_SWEEP_WHY" "0:counting:2:1"
_hb_bg_shell_sweep s3
eq "idle + 2 shells, tick ${_HB_DONE_SHELL_REAP_TICKS}: reaped once" "$(reaps):$_HB_SWEEP_WHY" "1:reaped"
grep -q 'DIVE-9660' "$REAPF" && grep -q 'native idle' "$REAPF" && ok_t "the reap names DIVE-9660 and the native reading" \
  || bad_t "reap reason" "$(cat "$REAPF")"
[[ "$LOGGED" == *"codex turn ended with 2 agent shell(s)"* ]] && ok_t "the tick log names the codex shells" || bad_t "log" "$LOGGED"
eq "the count is cleared after the reap"               "$(cat "$TICKF")" 0
# a busy tick between two idle ticks starts the count again
reset; SHELLS=2; turn_closed s3; _hb_bg_shell_sweep s3
turn_open s3;   _hb_bg_shell_sweep s3
turn_closed s3; _hb_bg_shell_sweep s3
eq "idle, busy, idle: no reap (the open turn reset the count)" "$(reaps):$_HB_SWEEP_WHY" "0:counting:2:1"

# ---- 4. the pane path is untouched for everything else ------------------------
reset; SHELLS=2
_hb_bg_shell_sweep nocodex
[[ "$_HB_SWEEP_WHY" == pane:* ]] && ok_t "no codex process: the pane path, as before" || bad_t "nocodex path" "$_HB_SWEEP_WHY"
eq "no codex process: the pane was read"               "$(pane_reads)" 1
reset; CLAUDE_PID=4242; turn_closed s4
_hb_bg_shell_sweep s4; _hb_bg_shell_sweep s4
[[ "$_HB_SWEEP_WHY" == pane:* && "$(reaps)" == 0 ]] && ok_t "a claude process: the pane path even with an idle rollout" \
  || bad_t "claude path" "$_HB_SWEEP_WHY reaps=$(reaps)"
CLAUDE_PID=""

# ---- 5. owed restart: no 24h pass over an open codex turn ----------------------
reset; SHELLS=1; turn_open s5
db() { echo 0; }; sqlq() { printf "'%s'" "$1"; }          # no open row
_hb_owed_seat_reap s5
eq "owed restart, codex turn open: no reap"            "$(reaps)" 0
[[ "$LOGGED" == *"a codex turn is open"* ]] && ok_t "owed restart, codex turn open: says so" || bad_t "owed log" "$LOGGED"
reset; SHELLS=1; turn_closed s5
_hb_owed_seat_reap s5
[[ "$LOGGED" == *"done-shell tick 1 of"* && "$(reaps)" == 0 ]] && ok_t "owed restart, codex idle + shell: counts toward the reap" \
  || bad_t "owed idle" "$LOGGED reaps=$(reaps)"

# ---- 6. pre-fix tree -------------------------------------------------------------
# DIVE-9717: pinned to main immediately before DIVE-9660 (#1862). Reading origin/main here went red on
# main the moment the fix merged (baseline_pin_unit.sh fences branch-named baselines), and on main the
# arm only ever skipped, because origin/main already carried the fix.
PRE_FIX_REF="9f7eed3df5f661edbd7eae7c757ae1e008e34722"   # main immediately before DIVE-9660
if pinned_blob "$PRE_FIX_REF" src/cmd_heartbeat.sh "$TMP/pre_heartbeat.sh"; then
  pre=$(
    eval "$(sed -n '/^_hb_bg_shell_sweep() {/,/^}/p' "$TMP/pre_heartbeat.sh")"
    printf '0' > "$TICKF"; : > "$REAPF"; SHELLS=2; turn_closed s6
    _hb_bg_shell_sweep s6; _hb_bg_shell_sweep s6; _hb_bg_shell_sweep s6
    echo "$(grep -c . "$REAPF")"
  )
  eq "pre-fix: the same idle codex seat with 2 shells never reaped in 3 ticks" "$pre" 0
else
  bad_t "pre-fix arm NOT measured" "$(pinned_unavailable_msg "$PRE_FIX_REF")"
fi

printf '\nPASS=%d FAIL=%d\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
