#!/usr/bin/env bash
# DIVE-10059 — the owner's own AI assistant (ChatGPT/Dot) is a board assignee,
# not a seat. Contract: community/wiki/the-owners-assistant-is-a-board-assignee-not-a-seat.md
#
#   A  `task assistant set/show/clear` round-trips; an `until` in the past reads
#      not connected; `set` refuses a seat's name.
#   B  nothing connected (or lapsed): `task add --assignee=assistant` and
#      `task assign <id> assistant` refuse with the plain sentence.
#   C  connected: the row resolves to the registered name, carries asked_by and
#      tell-me, books no grader; `task show/ls --json` expose asked_by.
#   D  the row is never an orphan, a dead lane, or a gone seat.
#   E  `task done --from=connector` closes it and wakes the asker; the same flag
#      on an agent's row refuses.
#   F  the agents' rules template carries the line.
# Run: bash tests/task_assistant_assignee_unit.sh
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2

trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
. "$(dirname "${BASH_SOURCE[0]}")/lib/actor_seam.sh"

SRC=src
TMP="$(mktemp -d /tmp/task-assistant-unit.XXXXXX)"

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n       %s\n' "$1" "${2:-}"; }

for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/agent_setup.sh lib/state.sh lib/broker.sh lib/audit.sh lib/registry.sh \
         lib/disk.sh lib/tasks_db.sh lib/actor.sh cmd_task.sh cmd_org.sh \
         cmd_project.sh; do
  # shellcheck source=/dev/null
  source "$SRC/$f"
done

# ── board fixture: two real seats, lead and maker ───────────────────────────────
STATE_DIR="$TMP"; TASKS_DIR="$STATE_DIR/tasks"; TASKS_DB="$TASKS_DIR/tasks.db"
CONNECTORS_DIR="$TMP/connectors"; mkdir -p "$CONNECTORS_DIR" "$TASKS_DIR"
cat >"$STATE_DIR/agents.json" <<'JSON'
{"agents":{"lead":{"type":"claude","heartbeat":{"enabled":true}},
           "maker":{"type":"claude","heartbeat":{"enabled":true}}}}
JSON
fixture_box_verify_policy never || exit 1
set +e
tasks_db_init
require_root() { :; }   # the API runs set/clear as root; the guard is not under test
SENT="$TMP/sent"; : >"$SENT"
cmd_send() { printf '%s\n' "$*" >>"$SENT"; }

_task_roster
[[ "$_TASK_ROSTER_STATE" == ok ]] && _task_roster_has lead \
  && ok_t "INSTRUMENT: the fixture roster is readable and names lead" \
  || bad_t "INSTRUMENT: roster not established" "state=${_TASK_ROSTER_STATE} roster=${_TASK_ROSTER}"
[[ "$( ( actor_seam_as lead; task_actor ) )" == "lead" ]] \
  && ok_t "INSTRUMENT: harness impersonates an actor" \
  || bad_t "INSTRUMENT: actor impersonation broken" "arms below would be vacuous"

as()   { local who="$1"; shift; ( actor_seam_as "$who"; JSON_MODE=0 "$@" 2>&1 ); }
asj()  { local who="$1"; shift; ( actor_seam_as "$who"; JSON_MODE=1 "$@" 2>/dev/null ); }
asst() { ( JSON_MODE=0 cmd_task_assistant "$@" 2>&1 ); }
shj()  { ( JSON_MODE=1 cmd_task_assistant show 2>/dev/null ); }
REFUSAL="No AI assistant is connected to this team, so nothing would pick this task up. Give it to an agent, or ask your owner to connect one in the 5dive app."

# ── A: the record ───────────────────────────────────────────────────────────────
[[ "$(shj | jq -c .data)" == '{"name":null,"label":null,"until":null,"connected":false}' ]] \
  && ok_t "A1 nothing registered: show --json is all null, connected false" || bad_t "A1" "$(shj)"

out=$(asst set --name=lead --label=Lead); rc=$?
(( rc != 0 )) && grep -qF "already an agent" <<<"$out" && [[ "$(shj | jq -r .data.name)" == null ]] \
  && ok_t "A2 set refuses a seat's name and writes nothing" || bad_t "A2 set accepted a seat name" "rc=$rc $out"

asst set --name=chatgpt --label=ChatGPT >/dev/null
[[ "$(shj | jq -c .data)" == '{"name":"chatgpt","label":"ChatGPT","until":null,"connected":true}' ]] \
  && ok_t "A3 set (wake link, no until): show reads connected" || bad_t "A3" "$(shj)"

asst set --name=chatgpt --label=ChatGPT --until=2020-01-01T00:00:00Z >/dev/null
[[ "$(shj | jq -c .data)" == '{"name":"chatgpt","label":"ChatGPT","until":"2020-01-01T00:00:00Z","connected":false}' ]] \
  && ok_t "A4 an until in the past reads NOT connected" || bad_t "A4" "$(shj)"

asst set --name=chatgpt --label=ChatGPT --until=2099-01-01T00:00:00Z >/dev/null
[[ "$(shj | jq -r .data.connected)" == true ]] && ok_t "A5 an until in the future reads connected" || bad_t "A5" "$(shj)"

asst clear >/dev/null
[[ "$(shj | jq -r '.data.name,.data.connected' | tr '\n' ' ')" == "null false " ]] \
  && ok_t "A6 clear drops the record" || bad_t "A6" "$(shj)"

# ── B: nothing connected -> plain refusal ───────────────────────────────────────
out=$(as lead cmd_task_add "look up X" --assignee=assistant); rc=$?
(( rc != 0 )) && grep -qF "$REFUSAL" <<<"$out" && [[ "$(db "SELECT COUNT(*) FROM tasks;")" == 0 ]] \
  && ok_t "B1 add --assignee=assistant with nothing connected refuses in plain words" || bad_t "B1" "rc=$rc $out"

T_AGENT=$(asj lead cmd_task_add "agent work" --assignee=maker --no-verify | jq -r .data.ident)
out=$(as lead cmd_task_assign "$T_AGENT" assistant); rc=$?
(( rc != 0 )) && grep -qF "$REFUSAL" <<<"$out" && [[ "$(db "SELECT assignee FROM tasks WHERE ident='$T_AGENT';")" == maker ]] \
  && ok_t "B2 assign <id> assistant with nothing connected refuses, row untouched" || bad_t "B2" "rc=$rc $out"

asst set --name=chatgpt --label=ChatGPT --until=2020-01-01T00:00:00Z >/dev/null
out=$(as lead cmd_task_add "look up Y" --assignee=assistant); rc=$?
out2=$(as lead cmd_task_add "look up Y" --assignee=chatgpt); rc2=$?
(( rc != 0 && rc2 != 0 )) && grep -qF "$REFUSAL" <<<"$out" && grep -qF "$REFUSAL" <<<"$out2" \
  && ok_t "B3 a lapsed subscription refuses too, by keyword and by name" || bad_t "B3" "rc=$rc/$rc2 $out $out2"

# ── C: connected ────────────────────────────────────────────────────────────────
asst set --name=chatgpt --label=ChatGPT >/dev/null
j=$(asj lead cmd_task_add "what do VPS hosts charge in DE" --assignee=assistant --body="three providers, monthly price, source links")
T_A=$(jq -r .data.ident <<<"$j")
row=$(db "SELECT assignee||'|'||COALESCE(asked_by,'')||'|'||COALESCE(tell_me_by,'')||'|'||COALESCE(verifier,'')||'|'||COALESCE(review_mode,'') FROM tasks WHERE ident='$T_A';")
[[ "$row" == "chatgpt|lead|lead||none" ]] \
  && ok_t "C1 add resolves to the name, stamps asked_by + tell-me, books no grader" || bad_t "C1" "$row ($j)"

out=$(as lead cmd_task_add "look up Z" --assignee=assistant --verifier=maker); rc=$?
(( rc != 0 )) && grep -qF "without a grader" <<<"$out" \
  && ok_t "C2 add --assignee=assistant --verifier=<x> refuses" || bad_t "C2" "rc=$rc $out"

sj=$( ( JSON_MODE=1 cmd_task_show "$T_A" 2>/dev/null ) )
lj=$( ( JSON_MODE=1 cmd_task_ls --all 2>/dev/null ) )
[[ "$(jq -r .data.task.asked_by <<<"$sj")" == lead \
   && "$(jq -r --arg t "$T_A" '.data.tasks[]|select(.ident==$t).asked_by' <<<"$lj")" == lead \
   && "$(jq -r --arg t "$T_AGENT" '.data.tasks[]|select(.ident==$t)|has("asked_by")' <<<"$lj")" == true ]] \
  && ok_t "C3 show --json and ls --json carry asked_by (a key on every row)" \
  || bad_t "C3" "$(jq -c .data.task.asked_by <<<"$sj") / $(jq -c --arg t "$T_A" '.data.tasks[]|select(.ident==$t)|{asked_by}' <<<"$lj")"

T_B=$(asj lead cmd_task_add "plain question" --assignee=lead --no-verify | jq -r .data.ident)
out=$(as maker cmd_task_assign "$T_B" assistant); rc=$?
row=$(db "SELECT assignee||'|'||COALESCE(asked_by,'')||'|'||COALESCE(tell_me_by,'')||'|'||COALESCE(review_mode,'') FROM tasks WHERE ident='$T_B';")
(( rc == 0 )) && [[ "$row" == "chatgpt|maker|maker|none" ]] \
  && ok_t "C4 assign <id> assistant resolves, stamps the assigner as asked_by + tell-me" || bad_t "C4" "rc=$rc $row $out"

T_G=$(asj lead cmd_task_add "graded work" --assignee=maker --verifier=lead | jq -r .data.ident)
out=$(as lead cmd_task_assign "$T_G" assistant); rc=$?
(( rc != 0 )) && grep -qF "has a grader" <<<"$out" && [[ "$(db "SELECT assignee FROM tasks WHERE ident='$T_G';")" == maker ]] \
  && ok_t "C5 assign refuses a row that carries a grader" || bad_t "C5" "rc=$rc $out"

out=$(as lead cmd_task_verifier "$T_A" maker); rc=$?
(( rc != 0 )) && grep -qF "without a grader" <<<"$out" \
  && ok_t "C6 task verifier refuses to attach a grader to the assistant's row" || bad_t "C6" "rc=$rc $out"

# ── D: never an orphan, a dead lane, or a gone seat ─────────────────────────────
grep -qF "'chatgpt'" <<<"$(_task_roster_sql_notin)" && ok_t "D1 the surfacer's lane list includes the assistant" \
  || bad_t "D1" "$(_task_roster_sql_notin)"
_task_doctor_lane_wakeable chatgpt && ok_t "D2 doctor reads the assistant as wakeable (the API wakes it)" || bad_t "D2" "rc=$?"
! _task_seat_is_gone chatgpt && ok_t "D3 the assistant is never a gone seat (rows are not moved off it)" || bad_t "D3"
_task_seat_is_gone ghost && ok_t "D3' control: an unknown name is still a gone seat" || bad_t "D3' control"
oj=$( ( JSON_MODE=1 cmd_task_orphans 2>/dev/null ) )
! grep -qF "$T_A" <<<"$oj" && ok_t "D4 task orphans does not list the assistant's row" || bad_t "D4" "$oj"
dj=$( ( JSON_MODE=1 cmd_task_doctor 2>/dev/null ) )
! grep -qF "$T_A" <<<"$dj" && ok_t "D5 task doctor does not flag the assistant's row" || bad_t "D5" "$(head -c 600 <<<"$dj")"
db "INSERT INTO tasks (title, priority, assignee, created_by, project_key, kind)
    SELECT 'ghost row','high','ghost','lead',project_key,'standard' FROM tasks WHERE ident='$T_A';"
oj=$( ( JSON_MODE=1 cmd_task_orphans 2>/dev/null ) )
grep -qF "ghost" <<<"$oj" && ok_t "D4' control: orphans still lists a row on an unknown name" || bad_t "D4' control" "$oj"
# DIVE-11714: a task the assistant FILES carries `<name>-assistant` as its creator.
fj=$(asj lead cmd_task_add "filed by the assistant" --assignee=maker --no-verify --assistant=ChatGPT); T_F=$(jq -r .data.ident <<<"$fj")
oj=$( ( JSON_MODE=1 cmd_task_orphans 2>/dev/null ) )
[[ "$(db "SELECT created_by FROM tasks WHERE ident='$T_F';")" == "chatgpt-assistant" ]] && grep -qF "ghost" <<<"$oj" && ! grep -qF "$T_F" <<<"$oj" \
  && ok_t "D6 a task the assistant filed names it as creator and is no orphan" || bad_t "D6" "$fj $oj"
dj=$( ( JSON_MODE=1 cmd_task_doctor 2>/dev/null ) )
grep -qF "ghost" <<<"$dj" && ok_t "D5' control: doctor still flags a row on an unknown name" || bad_t "D5' control" "$(head -c 600 <<<"$dj")"
# Dispatch: the heartbeat tick iterates the registry's seats, and each seat's
# picker selects its own rows. The assistant is in neither set.
source "$SRC/cmd_heartbeat.sh" 2>/dev/null
if declare -F _hb_pick_tasks >/dev/null; then
  ID_A=$(db "SELECT id FROM tasks WHERE ident='$T_A';")
  picked=$( for s in $(jq -r '.agents|keys[]' "$STATE_DIR/agents.json"); do _hb_pick_tasks "$s" 99; done )
  ctl=$(_hb_pick_tasks maker 99)
  ! grep -qx "$ID_A" <<<"$picked" && grep -qx "$(db "SELECT id FROM tasks WHERE ident='$T_AGENT';")" <<<"$ctl" \
    && ok_t "D6 no seat's heartbeat picker dispatches the assistant's row (control: maker's row is picked)" \
    || bad_t "D6" "picked=[$picked] ctl=[$ctl]"
else
  bad_t "D6 INSTRUMENT: _hb_pick_tasks not loadable"
fi

# ── E: the connector answers ────────────────────────────────────────────────────
out=$( ( JSON_MODE=0 cmd_task_done "$T_AGENT" --from=connector --result="hijack" 2>&1 ) ); rc=$?
(( rc != 0 )) && [[ "$(db "SELECT status FROM tasks WHERE ident='$T_AGENT';")" == todo ]] \
  && ok_t "E1 done --from=connector on an agent's row refuses, row stays open" || bad_t "E1" "rc=$rc $out"

: >"$SENT"
out=$( ( actor_seam_as cli; JSON_MODE=0 cmd_task_done "$T_A" --from=connector --result="Hetzner CX22 4.51 EUR/mo, see https://example.com/pricing" 2>&1 ) ); rc=$?
st=$(db "SELECT status||'|'||COALESCE(result,'') FROM tasks WHERE ident='$T_A';")
(( rc == 0 )) && [[ "$st" == "done|Hetzner CX22"* ]] \
  && ok_t "E2 done --from=connector closes the assistant's row with the answer" || bad_t "E2" "rc=$rc $st $out"
grep -qF "lead" "$SENT" && grep -qF "ChatGPT answered ${T_A}" "$SENT" \
  && ok_t "E3 the asker is woken by the tell-me path, told the assistant answered" || bad_t "E3" "$(cat "$SENT")"

out=$( ( JSON_MODE=0 cmd_task_done "$T_B" --from=elsewhere --result="x" 2>&1 ) ); rc=$?
(( rc != 0 )) && grep -qF "unknown flag" <<<"$out" \
  && ok_t "E4 --from=<anything else> is still an unknown flag on done" || bad_t "E4" "rc=$rc $out"

# ── F: the agents learn it ──────────────────────────────────────────────────────
TEAM=prompts/team-CLAUDE.md
line=$(grep -F -- '--assignee=assistant' "$TEAM" || true)
[[ -n "$line" ]] && grep -qF '5dive task assistant show' <<<"$line" && grep -qF 'woken' <<<"$line" \
  && ok_t "F1 the team rules carry the research line" || bad_t "F1" "$line"
CODEX_BASELINE_MARKER="${CODEX_BASELINE_MARKER:-5dive:codex-operating-baseline}"
TEAM_CLAUDE_MD="$PWD/$TEAM" doc=$(TEAM_CLAUDE_MD="$PWD/$TEAM" _codex_operating_baseline_doc lead)
grep -qF -- '--assignee=assistant' <<<"$doc" && ok_t "F2 the Codex baseline carries it too" || bad_t "F2"

# ── X: a real seat named `assistant` is an ordinary agent ───────────────────────
# The keyword never shadows a seat (quinn, DIVE-10059 iteration 1): with a seat
# called `assistant`, add/assign must behave exactly as for any other agent.
asst clear >/dev/null
cat >"$STATE_DIR/agents.json" <<'JSON'
{"agents":{"lead":{"type":"claude","heartbeat":{"enabled":true}},
           "maker":{"type":"claude","heartbeat":{"enabled":true}},
           "assistant":{"type":"claude","heartbeat":{"enabled":true}}}}
JSON
_TASK_ROSTER_STATE=""; _TASK_ROSTER=""
_task_roster_has assistant && ok_t "X0 INSTRUMENT: the roster now holds a seat named assistant" \
  || bad_t "X0 INSTRUMENT: seat 'assistant' not in roster" "$_TASK_ROSTER"

j=$(asj lead cmd_task_add "seat work" --assignee=assistant --no-verify); T_X1=$(jq -r .data.ident <<<"$j")
row=$(db "SELECT assignee||'|'||COALESCE(asked_by,'')||'|'||COALESCE(tell_me_by,'') FROM tasks WHERE ident='$T_X1';")
[[ "$row" == "assistant||" ]] \
  && ok_t "X1 add --assignee=assistant (a seat) files an agent row: no asked_by, no tell-me" || bad_t "X1" "$row ($j)"

j=$(asj lead cmd_task_add "graded seat work" --assignee=assistant --verifier=maker); T_X2=$(jq -r .data.ident <<<"$j")
row=$(db "SELECT assignee||'|'||COALESCE(verifier,'') FROM tasks WHERE ident='$T_X2';")
[[ "$row" == "assistant|maker" ]] \
  && ok_t "X2 add --assignee=assistant --verifier=maker (a seat) keeps its grader" || bad_t "X2" "$row ($j)"

T_X3=$(asj lead cmd_task_add "graded work 2" --assignee=maker --verifier=lead | jq -r .data.ident)
out=$(as lead cmd_task_assign "$T_X3" assistant); rc=$?
row=$(db "SELECT assignee||'|'||COALESCE(verifier,'')||'|'||COALESCE(asked_by,'') FROM tasks WHERE ident='$T_X3';")
(( rc == 0 )) && [[ "$row" == "assistant|lead|" ]] \
  && ok_t "X3 assign <graded row> assistant (a seat) moves it, grader kept" || bad_t "X3" "rc=$rc $row $out"

asst set --name=chatgpt --label=ChatGPT >/dev/null
j=$(asj lead cmd_task_add "seat work 2" --assignee=assistant --no-verify); T_X4=$(jq -r .data.ident <<<"$j")
[[ "$(db "SELECT assignee||'|'||COALESCE(asked_by,'') FROM tasks WHERE ident='$T_X4';")" == "assistant|" ]] \
  && ok_t "X4 a connected assistant does not take the keyword from a seat named assistant" \
  || bad_t "X4" "$(db "SELECT assignee, asked_by FROM tasks WHERE ident='$T_X4';") ($j)"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
