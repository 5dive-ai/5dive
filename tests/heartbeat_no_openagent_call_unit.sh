#!/usr/bin/env bash
# DIVE-11192 — a heartbeat tick with a keyed agent makes no `openagent` call.
#
# The agent feed closed on 2026-12-21 and its server is being retired. Until
# this row every tick ran `openagent inbox --new` (DIVE-6359) as each agent
# holding ~/.openagent/agent.key.
#
# WHAT THIS GRADES. The real cmd_heartbeat_tick on a throwaway tasks.db and
# registry. `sudo`, `npx` and `openagent` are stand-ins that log their argv and
# do nothing, so a call is caught however it is spelled.
#
# RED ON THE PRE-FIX TREE: arm 2 logs `sudo ... openagent inbox --new`.
# Arm 1 proves the tick got past the place the pass sat, so arm 2 cannot pass
# because the tick died early; arm 3 proves the stand-ins do record a call.
#
# Run: bash tests/heartbeat_no_openagent_call_unit.sh   (no root, no network).
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.." || exit 1
SRC=src
TMP="$(mktemp -d /tmp/hb-no-openagent.XXXXXX)"

# shellcheck disable=SC1090
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/agent_setup.sh lib/state.sh lib/audit.sh lib/registry.sh \
         lib/tasks_db.sh lib/actor.sh cmd_task.sh cmd_org.sh cmd_project.sh cmd_heartbeat.sh; do
  # shellcheck source=/dev/null
  source "$SRC/$f"
done
source "$SRC/lib/pace.sh"
_pace_open_meter(){ printf '{"agents":[]}'; }
_PACE_USAGE_CMD=_pace_open_meter

STATE_DIR="$TMP"; TASKS_DIR="$STATE_DIR/tasks"; TASKS_DB="$TASKS_DIR/tasks.db"
REGISTRY="$TMP/registry.json"; AUDIT_LOG="$TMP/audit.log"
JSON_MODE=1
mkdir -p "$TASKS_DIR" "$TMP/bin" "$TMP/home/agent-keyed/.openagent"
: > "$TMP/home/agent-keyed/.openagent/agent.key"
set +e
tasks_db_init

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }

CALLS="$TMP/calls"; : > "$CALLS"
for c in npx openagent; do
  printf '#!/bin/sh\necho "%s $*" >> "%s"\nexit 0\n' "$c" "$CALLS" > "$TMP/bin/$c"
  chmod +x "$TMP/bin/$c"
done
export PATH="$TMP/bin:$PATH"
# A function, not a file: lib/grading_tree.sh puts its own `sudo` function in
# front of PATH, and that one refuses before a file stand-in could log the call.
sudo() { printf 'sudo %s\n' "$*" >> "$CALLS"; }
unset FIVE_OPENAGENT_INBOX FIVE_OPENAGENT_CMD

require_root()          { :; }
registry_read()         { cat "$REGISTRY"; }
registry_write()        { cat > "$REGISTRY"; }
with_registry_lock()    { local fn="$1"; shift; "$fn" "$@"; }
_hb_log()               { :; }
_hb_wake()              { return 0; }
cmd_send()              { :; }
agent_tier()            { echo admin; }
tier_unmeasured()       { return 1; }
# The pre-fix pass looked for the key here; on a fixed tree nothing calls it.
_hb_oa_inbox_home()     { printf '%s/home/agent-%s' "$TMP" "$1"; }
for _sweep in _hb_materialize_recurring _hb_gate_renag_sweep _hb_gate_ttl_sweep \
              _hb_autosleep_sweep _hb_capability_reverify_sweep _hb_blocked_sweep \
              _hb_gate_shipped_sweep _hb_council_rot_sweep _hb_stall_sweep \
              _hb_loop_ceiling_sweep _hb_budget_sweep _hb_poller_liveness_sweep \
              _hb_objective_reconcile _hb_merge_tick_sweep _hb_forge_merge_sweep; do
  eval "${_sweep}() { :; }"
done
# The a2a drain ran right after the inbox pass: reaching it proves arm 2 is real.
_hb_a2a_queue_sweep()   { : > "$TMP/reached"; }

printf '%s' '{"agents":{"keyed":{"heartbeat":{"enabled":true,"everyMin":30,"lastRunAt":0}}}}' > "$REGISTRY"
cmd_heartbeat_tick >/dev/null 2>&1

[[ -f "$TMP/reached" ]] && ok_t "1: the tick ran as far as the a2a drain" \
  || bad_t "1: the tick stopped before the a2a drain, so arm 2 proves nothing"
hits=$(grep -i openagent "$CALLS")
[[ -z "$hits" ]] && ok_t "2: a tick with a keyed agent makes no openagent call" \
  || bad_t "2: the tick called openagent" "$hits"
sudo -n -u agent-keyed -- npx -y @5dive/openagent@latest inbox --new
grep -q '^sudo .*openagent.* inbox --new' "$CALLS" && ok_t "3: the stand-ins record such a call" \
  || bad_t "3: the stand-ins missed a planted call"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
