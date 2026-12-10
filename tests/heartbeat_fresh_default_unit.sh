#!/usr/bin/env bash
# DIVE-8189 — a worker seat starts each task fresh by default: heartbeat
# enrolment picks fresh=on from the org chart. DIVE-10326 widened it to every
# worker under a lead, chat or not; only leads keep their context.
#
# lodar, 2026-11-11 (forwarded from his other box): his worker and reviewer
# seats were not fresh, because only a hand-typed `heartbeat on <seat> --fresh`
# made them so. The REAL cmd_heartbeat_on / cmd_org_set / _hb_fresh_default run
# against a scratch registry + tasks.db; only require_root/ensure_state are
# stubbed. Reserved-fake seat names only.
#
# Arms:
#   F1 reports to an agent + channels=none          -> fresh on, reason printed
#   F2 reports to an agent + telegram               -> fresh ON (DIVE-10326)
#   F3 pinned reviewer (review_mode='seat:<name>')   -> fresh on
#   F4 explicit --no-fresh wins over F1's default   -> fresh off
#   F5 an existing enrolment keeps its mode on a re-run with no flag
#   F6 org set re-derives a DEFAULT-sourced mode, never an explicit one
#   F7 codex seat follows the chart like any seat (DIVE-9648): on here;
#   F7b a codex seat with a human chat under a lead -> fresh on (DIVE-10326)
#   F8 org root (reports to no agent)               -> fresh off
#   R1-R6 DIVE-10326 `heartbeat fresh-sync` (what self-update runs): a seat that
#         took the OLD default (worker + telegram, off) flips on and is named; an
#         org root with telegram stays off; a seat reporting to nobody stays off;
#         explicit --no-fresh, a team import's choice and a pre-DIVE-8189
#         enrolment are kept; a second run changes nothing; self-update calls it
#   C1-C3 `agent create`: the enrolment passes --fresh/--no-fresh through, and
#         the line create prints after it names the mode and the reason
#   F9  DIVE-9757: a Codex seat enrolled before 0.148.0 stored the retired
#       "fresh wake does not work on a codex pane" reason; `agent list --json`
#       (the REAL cmd_list, production snapshot path) shows a true reason, the
#       mode stays off, and the registry is not written
#   F9b a seat whose reason is anything else is listed verbatim
#   F9c NEGATIVE CONTROL: with the rewrite neutralised, F9 reads the old text
#   F9d `agent show --json` and the legacy lister apply the same rewrite
set -uo pipefail
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
cd "$(dirname "$0")/.."
SRC=src
command -v sqlite3 >/dev/null 2>&1 || { echo "SKIP: sqlite3 not present"; exit 0; }
command -v jq      >/dev/null 2>&1 || { echo "SKIP: jq not present"; exit 0; }
TMP=$(mktemp -d)
# shellcheck disable=SC1090
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/agent_setup.sh lib/state.sh lib/audit.sh lib/registry.sh \
         lib/tasks_db.sh lib/actor.sh cmd_task.sh cmd_org.sh cmd_agent.sh cmd_heartbeat.sh \
         cmd_agent_create.sh; do
  source "$SRC/$f"
done
set +e
export STATE_DIR="$TMP" TASKS_DIR="$TMP/tasks" TASKS_DB="$TMP/tasks/tasks.db"
export REGISTRY="$TMP/agents.json" REGISTRY_LOCK="$TMP/agents.lock"
export FIVEDIVE_HARNESS=1 FIVEDIVE_NO_HUMAN_SEND=1
mkdir -p "$TASKS_DIR"
require_root() { :; }
ensure_state() { :; }
audit_log() { :; }

pass=0; fail=0
ok_t()  { printf 'ok   - %s\n' "$1"; pass=$((pass+1)); }
bad_t() { printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; fail=$((fail+1)); }

cat > "$REGISTRY" <<'JSON'
{"schemaVersion":2,"agents":{
  "lead-x":   {"type":"claude","channels":"telegram"},
  "worker-x": {"type":"claude","channels":"none"},
  "chatty-x": {"type":"claude","channels":"telegram"},
  "review-x": {"type":"claude","channels":"telegram"},
  "pinned-x": {"type":"claude","channels":"none"},
  "codex-x":  {"type":"codex","channels":"none"},
  "codexchat-x": {"type":"codex","channels":"telegram"},
  "moved-x":  {"type":"claude","channels":"none"},
  "manual-x": {"type":"claude","channels":"none"}
}}
JSON
tasks_db_init >/dev/null 2>&1 || { bad_t 'F0 tasks_db_init failed — every arm is vacuous'; exit 1; }
for s in worker-x chatty-x pinned-x codex-x codexchat-x; do
  cmd_org_set "$s" --manager=lead-x >/dev/null 2>&1
done
db "INSERT INTO tasks (title, review_mode) VALUES ('fixture row', 'seat:review-x');" 2>"$TMP/ins.err" \
  || bad_t 'F0 could not seed a pinned-reviewer row' "$(cat "$TMP/ins.err")"

fresh_of() { jq -r --arg n "$1" '.agents[$n].heartbeat.fresh' "$REGISTRY"; }
src_of()   { jq -r --arg n "$1" '.agents[$n].heartbeat.freshSource // ""' "$REGISTRY"; }
on() { ( with_registry_lock cmd_heartbeat_on "$@" ) 2>&1; }

# F1
out=$(on worker-x)
[[ "$(fresh_of worker-x)" == true && "$out" == *"fresh=on (reports to lead-x: a worker starts every task clean)"* ]] \
  && ok_t 'F1 reports to an agent, no human channel -> fresh=on, and says why' \
  || bad_t 'F1' "fresh=$(fresh_of worker-x) out=$out"

# F2
out=$(on chatty-x)
[[ "$(fresh_of chatty-x)" == true && "$out" == *"fresh=on (reports to lead-x: a worker starts every task clean)"* ]] \
  && ok_t 'F2 reports to an agent and holds a telegram chat -> fresh=on (DIVE-10326: chat or not)' \
  || bad_t 'F2' "fresh=$(fresh_of chatty-x) out=$out"

# F3
out=$(on review-x)
[[ "$(fresh_of review-x)" == true && "$out" == *"pinned reviewer on 1 row(s)"* ]] \
  && ok_t 'F3 pinned reviewer (a row names it with --review=<seat>) -> fresh=on' \
  || bad_t 'F3' "fresh=$(fresh_of review-x) out=$out"

# F4
out=$(on pinned-x --no-fresh)
[[ "$(fresh_of pinned-x)" == false && "$(src_of pinned-x)" == explicit && "$out" == *"fresh=off (--no-fresh)"* ]] \
  && ok_t 'F4 explicit --no-fresh wins over the org-chart default (on)' \
  || bad_t 'F4' "fresh=$(fresh_of pinned-x) src=$(src_of pinned-x) out=$out"

# F5: an existing enrolment is never changed by a flagless re-run
cmd_heartbeat_off pinned-x >/dev/null 2>&1
out=$(on pinned-x)
[[ "$(fresh_of pinned-x)" == false && "$out" == *"kept from the existing enrolment"* ]] \
  && ok_t 'F5 off + on with no flag keeps the existing mode (explicit off stays off)' \
  || bad_t 'F5' "fresh=$(fresh_of pinned-x) out=$out"
# ...and a pre-DIVE-8189 enrolment (fresh:false, no freshSource) also stays
jq '.agents["manual-x"].heartbeat = {enabled:true, everyMin:30, fresh:false, lastRunAt:0}' "$REGISTRY" > "$TMP/r" && mv "$TMP/r" "$REGISTRY"
cmd_org_set manual-x --manager=lead-x >/dev/null 2>&1
on manual-x >/dev/null
[[ "$(fresh_of manual-x)" == false ]] \
  && ok_t 'F5b a pre-existing enrolment is untouched by org set and by a flagless heartbeat on' \
  || bad_t 'F5b' "fresh=$(fresh_of manual-x)"

# F6: org set moves a default-sourced seat, never an explicit one
on moved-x >/dev/null
[[ "$(fresh_of moved-x)" == false ]] || bad_t 'F6 precondition: unparented seat should start off' "$(fresh_of moved-x)"
out=$(cmd_org_set moved-x --manager=lead-x 2>&1)
[[ "$(fresh_of moved-x)" == true && "$out" == *"fresh=on (reports to lead-x: a worker starts every task clean)"* ]] \
  && ok_t 'F6 org set under an agent flips a default-sourced seat to fresh=on and says so' \
  || bad_t 'F6' "fresh=$(fresh_of moved-x) out=$out"
cmd_org_set pinned-x --manager=none >/dev/null 2>&1; cmd_org_set pinned-x --manager=lead-x >/dev/null 2>&1
[[ "$(fresh_of pinned-x)" == false ]] \
  && ok_t 'F6b org set never re-derives an explicit --no-fresh' \
  || bad_t 'F6b' "fresh=$(fresh_of pinned-x)"

# F7
out=$(on codex-x)
[[ "$(fresh_of codex-x)" == true && "$out" == *"a worker starts every task clean"* && "$out" != *"codex seat"* ]] \
  && ok_t 'F7 codex seat reporting to an agent with no chat starts each task fresh (DIVE-9648)' \
  || bad_t 'F7' "fresh=$(fresh_of codex-x) out=$out"
out=$(on codexchat-x)
[[ "$(fresh_of codexchat-x)" == true ]] \
  && ok_t 'F7b codex seat holding a human chat under a lead: fresh=on (DIVE-10326)' \
  || bad_t 'F7b' "fresh=$(fresh_of codexchat-x) out=$out"

# F8
out=$(on lead-x)
[[ "$(fresh_of lead-x)" == false && "$out" == *"reports to no agent"* ]] \
  && ok_t 'F8 an org root (reports to no agent) keeps its context: fresh=off' \
  || bad_t 'F8' "fresh=$(fresh_of lead-x) out=$out"

# C1: the line create prints, for the F1 seat (the body's exact wording)
out=$(_create_heartbeat_fresh_line worker-x 2>&1)
[[ "$out" == *"heartbeat fresh=on (reports to lead-x: a worker starts every task clean)"* && "$out" == *"heartbeat on worker-x --no-fresh"* ]] \
  && ok_t 'C1 create prints "fresh=on (reports to lead-x: a worker starts every task clean)" and the opt-out' \
  || bad_t 'C1' "out=$out"
out=$(_create_heartbeat_fresh_line lead-x 2>&1)
[[ "$out" == *"heartbeat fresh=off (reports to no agent)"* && "$out" == *"heartbeat on lead-x --fresh"* ]] \
  && ok_t 'C2 create prints "fresh=off (reports to no agent)" for a fresh seat with no lead, and the opt-in' \
  || bad_t 'C2' "out=$out"
# C3: cmd_create wires it — flags parsed, passed to the enrolment, line printed after it
body=$(declare -f cmd_create)
[[ "$body" == *'--fresh)'*'heartbeat_fresh="--fresh"'* && "$body" == *'--no-fresh)'*'heartbeat_fresh="--no-fresh"'* \
   && "$body" == *'_hb_args+=("$heartbeat_fresh")'* && "$body" == *'_create_heartbeat_fresh_line "$name"'* ]] \
  && ok_t 'C3 agent create parses --fresh/--no-fresh, hands it to the enrolment, and prints the reason line' \
  || bad_t 'C3 cmd_create is not wired' "$(grep -n 'heartbeat_fresh\|_create_heartbeat_fresh_line' src/cmd_agent_create.sh)"

# F9: an enrolment written by a pre-0.148.0 CLI (DIVE-9648 retired the codex
# branch; the stored reason did not follow). The seat keeps its mode; only the
# reason it reads back changes. Real cmd_list, production path (SUDOERS_D unset),
# the snapshot's sudo crossing replaced by the same embedded shaper.
OLD_WHY='codex seat: a fresh wake does not work on a codex pane yet'
jq --arg w "$OLD_WHY" '.agents["codex-old"] = {type:"codex", channels:"telegram",
    heartbeat:{enabled:true, everyMin:30, fresh:false, lastRunAt:0, freshSource:"default", freshWhy:$w}}' \
  "$REGISTRY" > "$TMP/r" && mv "$TMP/r" "$REGISTRY"
before=$(sha256sum < "$REGISTRY")
export AUTH_PROFILES_DIR="$TMP/profiles" CONNECTORS_DIR="$TMP/connectors" AGENT_HOME_ROOT="$TMP/home" \
       DEFAULT_WORKDIR=/default QUOTA_SNAPSHOT_FILE="$TMP/usage.json" QUOTA_WALL_PCT=100 QUOTA_SNAPSHOT_MAX_AGE=600
mkdir -p "$TMP/profiles" "$TMP/connectors" "$TMP/home" "$TMP/sudoers"
ensure_state_ro() { :; }
claude_seat_on_anthropic_login() { return 0; }
agent_list_snapshot() { SUDOERS_D="$TMP/sudoers" _agent_list_snapshot_python; }
list_hb() { ( unset SUDOERS_D; JSON_MODE=1 cmd_list 2>"$TMP/list.err" ) \
  | jq -c --arg n "$1" '.data[] | select(.name == $n) | .heartbeat'; }
hb=$(list_hb codex-old)
why=$(jq -r '.freshWhy // "<none>"' <<<"$hb" 2>/dev/null)
[[ "$why" == *"kept from an enrolment before 0.148.0"* && "$why" == *"sudo 5dive heartbeat on codex-old --fresh"* \
   && "$why" != *"does not work"* && "$(jq -r '.fresh' <<<"$hb")" == false \
   && "$(jq -r '.freshSource' <<<"$hb")" == default && "$(fresh_of codex-old)" == false \
   && "$(sha256sum < "$REGISTRY")" == "$before" ]] \
  && ok_t 'F9 agent list --json: a pre-0.148.0 codex enrolment reads a true reason, fresh stays off, registry unwritten' \
  || bad_t 'F9' "hb=$hb err=$(head -c 300 "$TMP/list.err")"
# F9b: every other reason is passed through untouched
[[ "$(list_hb chatty-x | jq -r .freshWhy)" == "reports to lead-x: a worker starts every task clean" ]] \
  && ok_t 'F9b a current reason is listed verbatim' \
  || bad_t 'F9b' "hb=$(list_hb chatty-x)"
# F9c: negative control — neutralise the rewrite and the old text is back
saved_def="${_AGENT_HB_FRESH_WHY_DEF:-}"
_AGENT_HB_FRESH_WHY_DEF='def hb_fresh_why_fix($n): .;'
[[ "$(list_hb codex-old | jq -r .freshWhy)" == "$OLD_WHY" ]] \
  && ok_t 'F9c NEGATIVE CONTROL: with the rewrite neutralised, list shows the retired codex reason (F9 discriminates)' \
  || bad_t 'F9c' "hb=$(list_hb codex-old)"
_AGENT_HB_FRESH_WHY_DEF="$saved_def"
# F9d: the other two readers of the stored heartbeat object carry the rewrite
[[ "$(declare -f cmd_info)" == *'hb_fresh_why_fix($n)'* && "$(declare -f _cmd_list_legacy)" == *'hb_fresh_why_fix($k)'* ]] \
  && ok_t 'F9d agent show --json and the legacy lister apply the same rewrite' \
  || bad_t 'F9d' "$(grep -n 'hb_fresh_why_fix' src/cmd_agent.sh)"

# R: DIVE-10326 `heartbeat fresh-sync` — what self-update runs from the fresh
# binary. Each fixture is written in the shape the OLD (DIVE-8189) rule left on
# disk, then the sweep runs once.
old_enrol() { # <name> <fresh> <source> <why>  (source "" = pre-DIVE-8189)
  jq --arg n "$1" --argjson f "$2" --arg s "$3" --arg w "$4" \
    '.agents[$n].heartbeat = ({enabled:true, everyMin:30, fresh:$f, lastRunAt:0}
       + (if $s == "" then {} else {freshSource:$s, freshWhy:$w} end))' \
    "$REGISTRY" > "$TMP/r" && mv "$TMP/r" "$REGISTRY"
}
jq '.agents += {"oldchat-x":{"type":"claude","channels":"telegram"},
                "roottg-x":{"type":"claude","channels":"telegram"},
                "lone-x":{"type":"claude","channels":"none"},
                "keepoff-x":{"type":"claude","channels":"telegram"},
                "teamimp-x":{"type":"claude","channels":"telegram"},
                "legacy-x":{"type":"claude","channels":"telegram"}}' "$REGISTRY" > "$TMP/r" && mv "$TMP/r" "$REGISTRY"
for s in oldchat-x keepoff-x teamimp-x legacy-x; do
  cmd_org_set "$s" --manager=lead-x >/dev/null 2>&1   # no heartbeat yet: the hook is a no-op
done
# lead-x is now a TELEGRAM org root enrolled by the old default (off): stays off.
old_enrol oldchat-x false default 'reports to lead-x but holds a human chat (telegram)'
old_enrol roottg-x  false default 'reports to no agent'
old_enrol lone-x    false default 'reports to no agent'
old_enrol keepoff-x false explicit '--no-fresh'
old_enrol teamimp-x false team-import 'team lead'
old_enrol legacy-x  false '' ''
out=$( ( cmd_heartbeat_fresh_sync ) 2>&1 )
[[ "$(fresh_of oldchat-x)" == true && "$out" == *"heartbeat for 'oldchat-x': fresh=on (reports to lead-x: a worker starts every task clean)"* ]] \
  && ok_t 'R1 a worker with telegram that took the old default (off) flips to fresh=on and is named' \
  || bad_t 'R1' "fresh=$(fresh_of oldchat-x) out=$out"
[[ "$(fresh_of roottg-x)" == false && "$(fresh_of lead-x)" == false && "$out" != *"roottg-x"* ]] \
  && ok_t 'R2 an org root holding telegram stays fresh=off' \
  || bad_t 'R2' "roottg=$(fresh_of roottg-x) lead=$(fresh_of lead-x) out=$out"
[[ "$(fresh_of lone-x)" == false && "$out" != *"lone-x"* ]] \
  && ok_t 'R3 a seat reporting to nobody stays fresh=off' \
  || bad_t 'R3' "fresh=$(fresh_of lone-x)"
[[ "$(fresh_of keepoff-x)" == false && "$(src_of keepoff-x)" == explicit \
   && "$(fresh_of teamimp-x)" == false && "$(fresh_of legacy-x)" == false && "$out" != *"keepoff-x"* ]] \
  && ok_t 'R4 explicit --no-fresh, a team import and a pre-DIVE-8189 enrolment are kept across the re-derive' \
  || bad_t 'R4' "keepoff=$(fresh_of keepoff-x)/$(src_of keepoff-x) teamimp=$(fresh_of teamimp-x) legacy=$(fresh_of legacy-x)"
before=$(sha256sum < "$REGISTRY")
out2=$( ( cmd_heartbeat_fresh_sync ) 2>&1 )
[[ "$(sha256sum < "$REGISTRY")" == "$before" && "$out2" == *"0 of "* ]] \
  && ok_t 'R5 a second fresh-sync changes nothing and says 0 changed' \
  || bad_t 'R5' "out2=$out2"
[[ "$(declare -f cmd_heartbeat)" == *'fresh-sync)'*'cmd_heartbeat_fresh_sync'* ]] \
   && grep -q '5dive" heartbeat fresh-sync' src/cmd_selfupdate.sh \
  && ok_t 'R6 `heartbeat fresh-sync` is a verb and self-update runs it from the fresh binary' \
  || bad_t 'R6' "$(grep -n 'fresh-sync' src/cmd_selfupdate.sh src/cmd_heartbeat.sh)"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 ))
