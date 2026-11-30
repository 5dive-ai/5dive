#!/usr/bin/env bash
# DIVE-9643: native run-state for a CODEX seat.
#
# `_hb_agent_native_state` asked `claude agents --json` only, so a codex seat
# never had a native reading: every caller fell to the pane-scrape, which cannot
# read a codex pane. This grades the codex reading built on the shared rollout
# reader (src/lib/codex_rollout.sh, codex_turn_state) and each caller's use:
#   1. the rollout reader: open turn busy, closed/aborted idle, an errored turn
#      (the usage-limit refusal) NO reading, an open turn older than the running
#      codex process NO reading, a silent open turn NO reading, a sub-agent file
#      closing does not close the parent turn;
#   2. the native state: no codex process is no reading; the dispatcher's
#      definite record answers before the rollout;
#   3. _hb_agent_idle: codex busy is busy WITHOUT the Claude status-line re-read;
#   4. _hb_account_has_headroom: an errored (walled) codex peer is not proof;
#   5. _agent_busy_state (nightly update): a codex open turn defers the restart;
#   6. pre-fix tree: the same seat had no native reading at all.
#
# Run: bash tests/heartbeat_codex_native_state_unit.sh   (no root, no network.)
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
# DIVE-2229: the pre-fix arm reads a PINNED commit, never origin/main (that is the post-fix tree once this merges).
. "$(dirname "${BASH_SOURCE[0]}")/lib/pinned_baseline.sh" \
  || printf 'pinned baseline helper: UNRESOLVED (tests/lib/pinned_baseline.sh not reachable)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
SRC=src
TMP="$(mktemp -d /tmp/hb-codex-native.XXXXXX)"

for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/agent_setup.sh lib/state.sh lib/audit.sh lib/registry.sh \
         lib/tasks_db.sh lib/actor.sh lib/codex_rollout.sh cmd_task.sh cmd_org.sh \
         cmd_project.sh cmd_agent_runtime.sh cmd_supervisor.sh cmd_heartbeat.sh \
         cmd_selfupdate.sh; do
  # shellcheck source=/dev/null
  source "$SRC/$f"
done
STATE_DIR="$TMP"; TASKS_DIR="$STATE_DIR/tasks"; TASKS_DB="$TASKS_DIR/tasks.db"
JSON_MODE=1
mkdir -p "$TASKS_DIR"
set +e
tasks_db_init

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }
eq()    { if [[ "$2" == "$3" ]]; then ok_t "$1"; else bad_t "$1" "want [$3] got [$2]"; fi; }

now=$(date +%s)
isots() { date -u -d "@$1" '+%FT%T.000Z'; }

# ---- fixtures: one home per seat under a fake /home -------------------------
export _HB_CODEX_HOME_ROOT="$TMP/home"
rollout() { # <seat> <name-suffix> <mtime-epoch> <line>...
  local seat="$1" suf="$2" mt="$3"; shift 3
  local d="$_HB_CODEX_HOME_ROOT/agent-$seat/.codex/sessions/2026/11/30"
  mkdir -p "$d"
  local f="$d/rollout-2026-11-30T00-00-00-$suf.jsonl"
  printf '{"timestamp":"%s","type":"session_meta","payload":{"id":"%s"}}\n' "$(isots "$mt")" "$suf" > "$f"
  local l; for l in "$@"; do printf '%s\n' "$l" >> "$f"; done
  touch -d "@$mt" "$f"
}
ev() { # <type> <epoch> [extra-json]
  printf '{"timestamp":"%s","type":"event_msg","payload":{"type":"%s"%s}}' "$(isots "$2")" "$1" "${3:+,$3}"
}
ERR='"error":{"message":"You have hit your usage limit.","codex_error_info":"usage_limit_exceeded"}'

py_state() { # <seat> <since> [stale]
  python3 - "$_HB_CODEX_HOME_ROOT/agent-$1" "$2" "$now" "${3:-1800}" <<PY
${CODEX_ROLLOUT_PY}
import sys
st, why = codex_turn_state(sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4]))
print(st if st else "none:" + (why or ""))
PY
}

P0=$((now - 3600))   # the running codex process started an hour ago
rollout open   t1 $((now - 30))  "$(ev task_started $((now - 600)))" "$(ev task_complete $((now - 500)))" "$(ev task_started $((now - 60)))"
rollout closed t2 $((now - 30))  "$(ev task_started $((now - 600)))" "$(ev task_complete $((now - 500)))"
rollout abort  t3 $((now - 30))  "$(ev task_started $((now - 600)))" "$(ev turn_aborted $((now - 500)) '"reason":"interrupted"')"
rollout walled t4 $((now - 30))  "$(ev task_started $((now - 600)))" "$(ev task_complete $((now - 590)) "$ERR")"
rollout predate t5 $((now - 30)) "$(ev task_started $((now - 7200)))"
rollout silent t6 $((now - 2400)) "$(ev task_started $((now - 2500)))"
rollout nomark t7 $((now - 30))
# sub-agent: the parent's file holds an open turn, a NEWER sub-agent file closed
rollout sub parent $((now - 120)) "$(ev task_started $((now - 900)))"
rollout sub child  $((now - 10))  "$(ev task_started $((now - 300)))" "$(ev task_complete $((now - 20)))"

# ---- 1. the rollout reader ----------------------------------------------------
eq "reader: last marker task_started -> busy"              "$(py_state open $P0)" busy
eq "reader: last marker task_complete -> idle"             "$(py_state closed $P0)" idle
eq "reader: last marker turn_aborted -> idle"              "$(py_state abort $P0)" idle
r=$(py_state walled $P0); [[ "$r" == none:*"ended on an error"* ]] && ok_t "reader: usage-limit refusal is NO reading, not idle" || bad_t "reader: walled" "$r"
r=$(py_state predate $P0); [[ "$r" == none:*predates* ]] && ok_t "reader: open turn older than the codex process is NO reading" || bad_t "reader: predate" "$r"
r=$(py_state silent $P0); [[ "$r" == none:*silent* ]] && ok_t "reader: open turn silent past the stale cap is NO reading" || bad_t "reader: silent" "$r"
eq "reader: same silent turn inside a wider cap -> busy"   "$(py_state silent $P0 3600)" busy
r=$(py_state nomark $P0); [[ "$r" == none:*"no turn marker"* ]] && ok_t "reader: no marker is NO reading" || bad_t "reader: nomark" "$r"
eq "reader: newer sub-agent file closing keeps parent busy" "$(py_state sub $P0)" busy
r=$(py_state nobody $P0); [[ "$r" == "none:no codex rollout" ]] && ok_t "reader: seat with no rollouts is NO reading" || bad_t "reader: nobody" "$r"

# ---- 2. native state ------------------------------------------------------------
_hb_claude_pid() { :; }                                   # no claude on any seat
_hb_codex_started() { case "$1" in nocodex) return 1 ;; *) echo "$P0" ;; esac; }
DISP=""; _agent_dispatcher_turn_state() { [[ -n "$DISP" ]] && { echo "$DISP"; return 0; }; return 1; }
id() { if [[ "${1:-}" == -u ]]; then echo 0; else command id "$@"; fi; }   # read fixtures as if root

ns() { local o rc; o=$(_hb_agent_native_state "$1"); rc=$?; printf '%s/%s' "$o" "$rc"; }
eq "native: codex open turn -> busy rc0"       "$(ns open)" "busy/0"
eq "native: codex closed turn -> idle rc0"     "$(ns closed)" "idle/0"
eq "native: codex walled -> no reading rc1"    "$(ns walled)" "/1"
rollout nocodex t8 $((now - 30)) "$(ev task_started $((now - 60)))"
eq "native: no codex process -> no reading"    "$(ns nocodex)" "/1"
DISP=busy; eq "native: dispatcher busy answers before an idle rollout" "$(ns closed)" "busy/0"
DISP=idle; eq "native: dispatcher idle answers before an open rollout" "$(ns open)" "idle/0"
DISP=""
_SAVED_PY="$CODEX_ROLLOUT_PY"; CODEX_ROLLOUT_PY=""
eq "native: reader not loaded -> no reading" "$(ns open)" "/1"
CODEX_ROLLOUT_PY="$_SAVED_PY"

# ---- 3. _hb_agent_idle -----------------------------------------------------------
REREAD=0; _hb_busy_pane_is_done() { REREAD=1; return 0; }
_hb_agent_pane_idle() { return 2; }
_hb_agent_idle open 0; rc=$?
eq "idle: codex busy -> rc1 (working)" "$rc" 1
eq "idle: codex busy never re-reads a Claude status line" "$REREAD" 0
_hb_agent_idle closed 0; eq "idle: codex idle -> rc0" "$?" 0

# ---- 4. _hb_account_has_headroom ------------------------------------------------
REG='{"agents":{"me":{"authProfile":"oa"},"walled":{"authProfile":"oa"},"closed":{"authProfile":"oa2"},"me2":{"authProfile":"oa2"}}}'
_hb_account_has_headroom me oa "$REG"; eq "headroom: a walled codex peer is NOT proof" "$?" 1
_hb_account_has_headroom me2 oa2 "$REG"; eq "headroom: an idle codex peer is proof" "$?" 0

# ---- 5. _agent_busy_state (nightly update restart) ------------------------------
eq "update: codex open turn, board idle -> busy (restart deferred)" "$(_agent_busy_state open)" busy
eq "update: codex closed turn, board idle -> idle"                  "$(_agent_busy_state closed)" idle

# ---- 6. pre-fix tree -------------------------------------------------------------
# DIVE-9668: pinned to main immediately before DIVE-9643 (#1851). Reading origin/main here went red on main
# the moment the fix merged (post-fix compared to post-fix), and baseline_pin_unit.sh fenced it.
PRE_FIX_REF="fdd31b1cadb4e0377edf448d1423df601537a042"   # main immediately before DIVE-9643
if pinned_blob "$PRE_FIX_REF" src/cmd_heartbeat.sh "$TMP/pre_heartbeat.sh"; then
  pre=$(
    eval "$(sed -n '/^_hb_agent_native_state() {/,/^}/p' "$TMP/pre_heartbeat.sh")"
    _hb_agent_native_state open; echo "/$?"
  )
  eq "pre-fix: the same codex seat had NO native reading" "$pre" "/1"
else
  bad_t "pre-fix arm NOT measured" "$(pinned_unavailable_msg "$PRE_FIX_REF")"
fi

printf '\nPASS=%d FAIL=%d\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
