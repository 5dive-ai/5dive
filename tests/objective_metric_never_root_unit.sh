#!/usr/bin/env bash
# DIVE-10990 — an objective's metric command never runs as root.
#
# THE INCIDENT, 2026-12-19 (teal-fox): with a leaked box key the intruder added a
# 5dive objective whose --metric-cmd was a root script. `objective tick` runs as
# root (heartbeat, cron, sudo 5dive) and ran it with `bash -c` every tick: root that
# survived a key change.
#
# WHAT THIS GRADES: the real `_objective_metric_run` and `cmd_objective_tick` out of
# src/cmd_objective.sh. `runuser` and `getent` are stubbed (a unit run is not root);
# _OBJ_METRIC_FORCE_DROP takes the root path, and it can only ADD the drop.
# RED ON THE PRE-FIX TREE: D1-D5 and T1-T3 fail (no runuser is ever called).
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
SRC=src
TMP="$(mktemp -d /tmp/objective-metric-root.XXXXXX)"

for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/agent_setup.sh lib/state.sh lib/audit.sh lib/registry.sh \
         lib/tasks_db.sh lib/actor.sh cmd_task.sh cmd_org.sh cmd_project.sh cmd_objective.sh; do
  # shellcheck source=/dev/null
  source "$SRC/$f"
done
STATE_DIR="$TMP"; TASKS_DIR="$STATE_DIR/tasks"; TASKS_DB="$TASKS_DIR/tasks.db"; JSON_MODE=1
mkdir -p "$TASKS_DIR"
set +e
tasks_db_init

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }

# Stubs. getent knows two seats and nobody; runuser records who it ran as and then
# runs the command (as us), so the reading itself still flows.
RUNLOG="$TMP/runuser.log"; : >"$RUNLOG"
getent() {
  [[ "$1" == passwd ]] || return 2
  case "$2" in
    agent-ops)   echo "agent-ops:x:1101:1101::/home/agent-ops:/bin/bash" ;;
    agent-dev)   echo "agent-dev:x:1102:1102::/home/agent-dev:/bin/bash" ;;
    nobody)      echo "nobody:x:65534:65534::/nonexistent:/usr/sbin/nologin" ;;
    claude)      echo "claude:x:1000:1000::/home/claude:/bin/bash" ;;
    *) return 2 ;;
  esac
}
runuser() {
  [[ "$1" == -u ]] || { echo "bad runuser argv: $*" >>"$RUNLOG"; return 99; }
  echo "$2" >>"$RUNLOG"; shift 3   # -u <user> --
  "$@"
}
export -f getent runuser 2>/dev/null
last_user() { tail -n1 "$RUNLOG"; }

_OBJ_METRIC_FORCE_DROP=1

res=$(_objective_metric_run "echo 42" "ops")
[[ "$res" == "42|0" && "$(last_user)" == "agent-ops" ]] \
  && ok_t "D1 a seat's metric runs as that seat (agent-ops) and still reads 42" \
  || bad_t "D1 seat owner" "res=$res user=$(last_user)"

res=$(_objective_metric_run "echo 7" "")
[[ "$res" == "7|0" && "$(last_user)" == "nobody" ]] \
  && ok_t "D2 no owner (dashboard/root-made objective) runs as nobody" \
  || bad_t "D2 no owner" "res=$res user=$(last_user)"

_objective_metric_run "echo 1" "claude" >/dev/null
[[ "$(last_user)" == "nobody" ]] \
  && ok_t "D3 owner 'claude' (NOPASSWD sudo = root) runs as nobody, never claude" \
  || bad_t "D3 claude owner" "user=$(last_user)"

_objective_metric_run "echo 1" "cli" >/dev/null
[[ "$(last_user)" == "nobody" ]] \
  && ok_t "D4 the unattributed 'cli' sentinel runs as nobody" \
  || bad_t "D4 cli owner" "user=$(last_user)"

_objective_metric_run "echo 1" '../root' >/dev/null
[[ "$(last_user)" == "nobody" ]] \
  && ok_t "D5 a malformed owner name runs as nobody" \
  || bad_t "D5 malformed owner" "user=$(last_user)"

# The environment is scrubbed: a secret in the caller's env does not reach the metric.
export CONNECTORD_TOKEN=leak-me-0123456789
res=$(_objective_metric_run 'test -z "${CONNECTORD_TOKEN:-}" && echo 1 || echo 0' "ops")
[[ "$res" == "1|0" ]] \
  && ok_t "D6 the metric sees no caller env (CONNECTORD_TOKEN absent)" \
  || bad_t "D6 env scrub" "res=$res"
unset CONNECTORD_TOKEN

# Tick: owner is the planner, else the creator.
db "INSERT INTO objectives (name, metric_cmd, target, direction, planner, created_by)
    VALUES ('planned', 'echo 3', 5, 'up', 'dev', 'ops'),
           ('made-by-ops', 'echo 4', 5, 'up', NULL, 'ops'),
           ('from-dashboard', 'echo 5', 5, 'up', NULL, 'cli');"
: >"$RUNLOG"
out=$( (cmd_objective_tick "planned") 2>/dev/null )
[[ "$(last_user)" == "agent-dev" ]] \
  && ok_t "T1 tick runs a planned objective's metric as its planner seat" \
  || bad_t "T1 planner" "user=$(last_user) out=$out"
out=$( (cmd_objective_tick "made-by-ops") 2>/dev/null )
[[ "$(last_user)" == "agent-ops" ]] \
  && ok_t "T2 no planner: tick runs it as the seat that created it" \
  || bad_t "T2 creator" "user=$(last_user) out=$out"
out=$( (cmd_objective_tick "from-dashboard") 2>/dev/null )
[[ "$(last_user)" == "nobody" ]] \
  && printf '%s' "$out" | jq -e '.data.readings[0].value==5' >/dev/null \
  && ok_t "T3 a root/dashboard-made objective ticks as nobody and still records 5" \
  || bad_t "T3 unattributed" "user=$(last_user) out=$out"

# Non-root without the seam: no runuser at all (nothing to drop).
unset _OBJ_METRIC_FORCE_DROP
if (( EUID != 0 )); then
  : >"$RUNLOG"
  res=$(_objective_metric_run "echo 9" "ops")
  [[ "$res" == "9|0" && ! -s "$RUNLOG" ]] \
    && ok_t "N1 a non-root caller runs the metric as itself" \
    || bad_t "N1 non-root" "res=$res log=$(cat "$RUNLOG")"
fi

echo "$PASS passed, $FAIL failed"
(( FAIL == 0 ))
