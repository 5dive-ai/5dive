#!/usr/bin/env bash
# DIVE-9565 — Auto model per agent. One harness for the whole CLI half:
#
#   1. `_task_model_pick` (src/task/routing.sh), the pure classifier: every rule
#      in the design's order (pin, came back, simple, hard, middle), plus a
#      MUTATION arm that cuts the came-back rule out of `declare -f` output of the
#      function that ships and requires its arm to go red.
#   2. `_hb_wake` on a throwaway board with the pane faked (the
#      heartbeat_wake_guard_unit.sh pattern): an Auto seat gets `/model <pick>`
#      between /clear and /goal, the pick and why land on the row, a FAST pick
#      carries the escalate sentence, a Manual seat gets none of it, a failed
#      /model never fails the wake, and a Haiku seat is never switched.
#   3. `task escalate --why=`: once per row, back to todo fresh, re-wake strong.
#   4. The idle restore sweep: an Auto seat left on a cheap pick goes back to its
#      set model once, not every tick.
#   5. `task show` / `task ls --json` carry the three columns, always as keys;
#      `agent config set model_mode=` writes the registry and refuses non-claude.
#   6. DIVE-9622, Codex: the light/strong alias (with a MUTATION arm on the
#      codex branch), `/model <id>` reaching a dispatcher that lists set-model,
#      nothing typed at a Codex seat that cannot switch, the restore sweep, the
#      inbox message the dispatcher reads, and `agent config` on a ChatGPT login.
# Run: bash tests/task_model_pick_unit.sh  (no root, no network, no live pane).
set -uo pipefail

# DIVE-2211: name the tree this harness grades (tests/lib/grading_tree.sh).
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT   # DIVE-2692
cd "$(dirname "$0")/.."
SRC=src

TMP="$(mktemp -d /tmp/task-model-pick-unit.XXXXXX)"

# shellcheck disable=SC1090
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/agent_setup.sh lib/state.sh lib/audit.sh lib/registry.sh lib/models.sh \
         lib/tasks_db.sh lib/actor.sh cmd_task.sh cmd_org.sh cmd_project.sh cmd_heartbeat.sh \
         cmd_agent_config.sh; do
  # shellcheck source=/dev/null
  source "$SRC/$f"
done

STATE_DIR="$TMP"
TASKS_DIR="$STATE_DIR/tasks"
TASKS_DB="$TASKS_DIR/tasks.db"
REGISTRY="$TMP/registry.json"
JSON_MODE=0
mkdir -p "$TASKS_DIR"
set +e   # header.sh enabled `set -e`; asserts below deliberately probe states

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }
eq()    { [[ "$2" == "$3" ]] && ok_t "$1" || bad_t "$1" "want [$3] got [$2]"; }

# ---------------------------------------------------------------------------
# 1. The classifier
# ---------------------------------------------------------------------------
pick() { _task_model_pick "$@"; }
long_body=$(printf 'ordinary words here %.0s' $(seq 1 160))     # ~3200 chars, no hard word
mid_body=$(printf 'ordinary words here %.0s' $(seq 1 40))       # ~800 chars, no hard word

eq "chore title, no body -> fast"         "$(pick 'fix typo in the readme' '' medium 0 0 '')"            $'fast\tsimple chore'
eq "tagged mechanical -> fast"            "$(pick 'Update strings' $'kind: copy\nchange the button label' high 0 0 '')" $'fast\tsimple copy fix'
eq "low priority -> fast"                 "$(pick 'Rework the agent sheet' "$mid_body" low 0 0 '')"       $'fast\tlow priority'
eq "one read-back command -> fast"        "$(pick 'Check the board' '5dive task ls --json' medium 0 0 '')" $'fast\tone command to run'
eq "short body, no hard words -> fast"    "$(pick 'Add a button' 'Put a Save button under the form.' medium 0 0 '')" $'fast\tshort task'
eq "hard word (design) -> strong"         "$(pick 'Auto model' 'Design the signal first.' medium 0 0 '')" $'strong\tdesign work'
# "why" is not a hard word: rows carry a "Why high:" line as boilerplate, and it
# doubled the hard hits on the 300-row dry run (DIVE-9565).
eq "a 'Why high:' line alone stays fast"   "$(pick 'Rename the export button' 'Why high: a customer asked.' medium 0 0 '')" $'fast\tshort task'
eq "hard word (debug) -> strong"          "$(pick 'Debug the wake loop' "$mid_body" medium 0 0 '')"       $'strong\tneeds digging'
eq "long body -> strong"                  "$(pick 'Add a page' "$long_body" medium 0 0 '')"               $'strong\tlong task'
eq "3+ paths -> strong"                   "$(pick 'Wire it' "$mid_body src/a.sh src/b.sh lib/c.sh" medium 0 0 '')" $'strong\ttouches many files'
eq "came back -> strong"                  "$(pick 'fix typo in the readme' '' medium 0 1 '')"            $'strong\tcame back once'
eq "iteration 2 -> strong"                "$(pick 'Add a button' 'short' medium 2 0 '')"                  $'strong\tcame back once'
eq "neutral -> middle"                    "$(pick 'Add a page' "$mid_body" medium 0 0 '')"                $'middle\tordinary task'
eq "pin wins over came back"              "$(pick 'Design it' "$long_body" medium 3 1 sonnet)"            $'sonnet\tyou pinned it'
eq "fast maps to sonnet"                  "$(_task_model_alias fast opus)"   sonnet
eq "middle maps to sonnet"                "$(_task_model_alias middle opus)" sonnet
eq "strong maps to the set model"         "$(_task_model_alias strong claude-opus-4-8)" claude-opus-4-8
eq "strong with no set model -> default"  "$(_task_model_alias strong '')"   default
for _t in fast middle strong; do
  [[ "$(_task_model_alias "$_t" opus)" == *haiku* ]] && bad_t "tier $_t never maps to haiku" || ok_t "tier $_t never maps to haiku"
done

# Mutation: cut the came-back rule out of the function that ships.
_real_pick=$(declare -f _task_model_pick)
# The whole rule, condition to `fi`, as `declare -f` renders it.
_mut=$(sed '/if \[\[ "\$_back" == 1 \]\]/,/fi;/d' <<<"$_real_pick")
if [[ "$_mut" == "$_real_pick" ]]; then
  bad_t "mutation landed: came-back rule" "the sed matched nothing"
elif eval "$_mut" 2>/dev/null; then
  ok_t "mutation landed: came-back rule"
  _got=$(pick 'fix typo in the readme' '' medium 0 1 '')
  [[ "$_got" == $'strong\tcame back once' ]] \
    && bad_t "came-back arm goes RED with the rule cut" "still answered came back" \
    || ok_t "came-back arm goes RED with the rule cut (now: ${_got//$'\t'/ / })"
else
  bad_t "mutation landed: came-back rule" "mutated function does not parse"
fi
eval "$_real_pick"

# ---------------------------------------------------------------------------
# 2. _hb_wake with a faked pane
# ---------------------------------------------------------------------------
tasks_db_init
with_registry_lock() { local fn="$1"; shift; "$fn" "$@"; }
registry_write()     { cat > "$REGISTRY"; }
registry_read()      { cat "$REGISTRY"; }
printf '%s\n' '{"agents":{"auto1":{"type":"claude","modelMode":"auto"},"man1":{"type":"claude"},"cdx":{"type":"codex"},"hk":{"type":"claude","modelMode":"auto"}}}' >"$REGISTRY"

INJECTED="$TMP/injected"; : >"$INJECTED"
LOG="$TMP/log"; : >"$LOG"
FAIL_MODEL=0
systemctl()        { return 0; }
sudo()             { return 0; }
sleep()            { :; }
_hb_send_line()    {
  if [[ "$2" == /model* && "$FAIL_MODEL" == 1 ]]; then _HB_SEND_FAIL_REASON="faked"; return 1; fi
  printf '%s\n' "$2" >>"$INJECTED"; return 0
}
_hb_log()          { printf '%s\n' "$*" >>"$LOG"; }
_hb_recall_cite()  { echo ""; }
_hb_is_knowledge_task() { return 1; }
resolve_agent_model() { case "$2" in hk) echo haiku ;; cdx*) echo gpt-6-astra ;; *) echo opus ;; esac; }

mk() {  # mk <title> <body> <assignee> -> row id
  db "INSERT INTO tasks (title, body, priority, assignee, created_by, kind, status)
      VALUES ($(sqlq "$1"), $(sqlq "$2"), 'medium', $(sqlq "$3"), 'cli', 'standard', 'todo');
      SELECT last_insert_rowid();"
}
col() { db "SELECT COALESCE($2,'') FROM tasks WHERE id=$1;"; }
ident() { db "SELECT ident FROM tasks WHERE id=$1;"; }

# 2a. Auto seat, simple row: /clear, /model sonnet, then /goal with the sentence.
T=$(mk 'fix typo in the readme' '' auto1); I=$(ident "$T")
: >"$INJECTED"
_hb_wake auto1 true "$T" "$I" >/dev/null 2>&1; rc=$?
eq "auto wake returns 0" "$rc" 0
mapfile -t L <"$INJECTED"
eq "auto wake: /clear first"       "${L[0]:-}" "/clear"
eq "auto wake: /model sonnet next" "${L[1]:-}" "/model sonnet"
[[ "${L[2]:-}" == "/goal $I "* ]] && ok_t "auto wake: /goal last" || bad_t "auto wake: /goal last" "${L[2]:-<none>}"
[[ "${L[2]:-}" == *"5dive task escalate $I --why="* ]] && ok_t "fast pick: nudge names task escalate" || bad_t "fast pick: nudge names task escalate"
eq "row model_pick" "$(col "$T" model_pick)" sonnet
eq "row model_why"  "$(col "$T" model_why)"  "simple chore"

# 2b. Manual seat: no /model, no sentence, nothing on the row.
M=$(mk 'fix typo in the readme' '' man1); MI=$(ident "$M")
: >"$INJECTED"
_hb_wake man1 false "$M" "$MI" >/dev/null 2>&1
grep -q '^/model' "$INJECTED" && bad_t "manual seat: no /model" || ok_t "manual seat: no /model"
grep -q 'task escalate' "$INJECTED" && bad_t "manual seat: no escalate sentence" || ok_t "manual seat: no escalate sentence"
eq "manual seat: no pick on the row" "$(col "$M" model_pick)" ""

# 2c. Re-dispatch of a row an Auto turn already ran -> came back -> strong, no sentence.
: >"$INJECTED"
_hb_wake auto1 false "$T" "$I" >/dev/null 2>&1
grep -qx '/model opus' "$INJECTED" && ok_t "second dispatch: /model opus" || bad_t "second dispatch: /model opus" "$(cat "$INJECTED")"
eq "second dispatch: why" "$(col "$T" model_why)" "came back once"
grep -q 'task escalate' "$INJECTED" && bad_t "strong pick: no escalate sentence" || ok_t "strong pick: no escalate sentence"

# 2d. A /model that does not land never fails the wake.
F=$(mk 'Add a button' 'short' auto1); FI=$(ident "$F")
: >"$INJECTED"; FAIL_MODEL=1
_hb_wake auto1 false "$F" "$FI" >/dev/null 2>&1; rc=$?; FAIL_MODEL=0
eq "failed /model: wake still returns 0" "$rc" 0
grep -q "^/goal $FI " "$INJECTED" && ok_t "failed /model: /goal still sent" || bad_t "failed /model: /goal still sent"
eq "failed /model: row says could not switch" "$(col "$F" model_why)" "could not switch"

# 2e. A seat set to Haiku is below the floor: never switched.
H=$(mk 'Design the thing' 'design' hk); HI=$(ident "$H")
: >"$INJECTED"
_hb_wake hk false "$H" "$HI" >/dev/null 2>&1
grep -q '^/model' "$INJECTED" && bad_t "haiku seat: no /model" || ok_t "haiku seat: no /model"

# 2f. A pinned row runs on the pin.
P=$(mk 'fix typo in the readme' '' auto1); PI=$(ident "$P")
db "UPDATE tasks SET model_pick='fable', model_why='you pinned it' WHERE id=$P;"
: >"$INJECTED"
_hb_wake auto1 false "$P" "$PI" >/dev/null 2>&1
grep -qx '/model fable' "$INJECTED" && ok_t "pinned row: /model fable" || bad_t "pinned row: /model fable" "$(cat "$INJECTED")"

# 2g. A grade wake runs on the maker's row: the grader still switches, the
#     maker's model line on the row is left as it was, and the grader is not
#     told to escalate (that would stamp the maker's row).
G=$(mk 'fix typo in the readme' '' auto1); GI=$(ident "$G")
db "UPDATE tasks SET model_pick='opus', model_why='design work' WHERE id=$G;"
_hb_is_grade_wake() { return 0; }
: >"$INJECTED"
_hb_wake auto1 false "$G" "$GI" >/dev/null 2>&1
unset -f _hb_is_grade_wake
grep -q '^/model' "$INJECTED" && ok_t "grade wake: grader switches" || bad_t "grade wake: grader switches" "$(cat "$INJECTED")"
eq "grade wake: maker's model line kept" "$(col "$G" model_pick)/$(col "$G" model_why)" "opus/design work"
grep -q 'task escalate' "$INJECTED" && bad_t "grade wake: no escalate sentence for the grader" "$(cat "$INJECTED")" || ok_t "grade wake: no escalate sentence for the grader"

# ---------------------------------------------------------------------------
# 3. task escalate --why
# ---------------------------------------------------------------------------
E=$(mk 'Add a page' 'short' auto1); EI=$(ident "$E")
db "UPDATE tasks SET status='in_progress', started_at=datetime('now'), model_pick='sonnet', model_why='short task' WHERE id=$E;"
out=$( (cmd_task_escalate "$EI" --why="needs a schema change") 2>&1 ); rc=$?
eq "escalate: exit 0" "$rc" 0
eq "escalate: pick is the set model" "$(col "$E" model_pick)" opus
eq "escalate: why"                   "$(col "$E" model_why)"  "escalated: needs a schema change"
[[ -n "$(col "$E" model_escalated_at)" ]] && ok_t "escalate: stamped" || bad_t "escalate: stamped"
eq "escalate: back to todo"          "$(col "$E" status)" todo
eq "escalate: fresh"                 "$(col "$E" fresh)"  1
eq "escalate: priority untouched"    "$(col "$E" priority)" medium
( cmd_task_escalate "$EI" --why="again" ) >/dev/null 2>&1; rc=$?
[[ "$rc" != 0 ]] && ok_t "escalate: a second time is refused" || bad_t "escalate: a second time is refused"
: >"$INJECTED"
_hb_wake auto1 true "$E" "$EI" >/dev/null 2>&1
grep -qx '/model opus' "$INJECTED" && ok_t "escalated row re-wakes on /model opus" || bad_t "escalated row re-wakes on /model opus" "$(cat "$INJECTED")"
eq "escalated row keeps its why" "$(col "$E" model_why)" "escalated: needs a schema change"

# ---------------------------------------------------------------------------
# 4. Idle restore sweep
# ---------------------------------------------------------------------------
db "UPDATE tasks SET status='done' WHERE assignee='auto1';"
printf 'sonnet\n' >"$(_hb_model_state_file auto1)"
_hb_agent_idle() { return 0; }
: >"$INJECTED"
_hb_model_restore_sweep
grep -qx '/model opus' "$INJECTED" && ok_t "restore: idle auto seat goes back to its set model" || bad_t "restore: idle auto seat goes back to its set model" "$(cat "$INJECTED")"
: >"$INJECTED"
_hb_model_restore_sweep
[[ -s "$INJECTED" ]] && bad_t "restore: not resent on the next tick" "$(cat "$INJECTED")" || ok_t "restore: not resent on the next tick"
printf 'sonnet\n' >"$(_hb_model_state_file auto1)"
R=$(mk 'busy row' 'x' auto1); db "UPDATE tasks SET status='in_progress' WHERE id=$R;"
: >"$INJECTED"
_hb_model_restore_sweep
[[ -s "$INJECTED" ]] && bad_t "restore: a seat holding a claimed row is left alone" || ok_t "restore: a seat holding a claimed row is left alone"

# ---------------------------------------------------------------------------
# 5. Surfaces: task show / ls JSON, the human line, agent config
# ---------------------------------------------------------------------------
JSON_MODE=1
sj=$(cmd_task_show "$I" 2>/dev/null)
eq "show --json: model_pick" "$(jq -r '.data.task.model_pick' <<<"$sj")" opus
sj=$(cmd_task_show "$MI" 2>/dev/null)
eq "show --json: null keys on a manual row" "$(jq -c '.data.task | [has("model_pick"), has("model_why"), has("model_escalated_at")]' <<<"$sj")" '[true,true,true]'
lj=$(cmd_task_ls --all 2>/dev/null)
eq "ls --json: model_why on the escalated row" "$(jq -r --arg i "$EI" '.data.tasks[] | select(.ident==$i) | .model_why' <<<"$lj")" "escalated: needs a schema change"
JSON_MODE=0
hs=$(cmd_task_show "$F" 2>/dev/null)
grep -q 'model = Opus · could not switch' <<<"$hs" && ok_t "show: one human model line" || bad_t "show: one human model line" "$(grep -i model <<<"$hs")"
hs=$(cmd_task_show "$MI" 2>/dev/null)
grep -q ' model = ' <<<"$hs" && bad_t "show: no model line on a manual row" || ok_t "show: no model line on a manual row"

# task add --model= pins the row (rule a); haiku is refused.
( cmd_task_add --model=opus --assignee=auto1 "Pinned row for the harness" ) >/dev/null 2>&1
PN=$(db "SELECT id FROM tasks WHERE title='Pinned row for the harness';")
eq "add --model: pin stored" "$(col "${PN:-0}" model_pick)|$(col "${PN:-0}" model_why)" "opus|you pinned it"
( cmd_task_add --model=haiku "Haiku row for the harness" ) >/dev/null 2>&1; rc=$?
[[ "$rc" != 0 ]] && ok_t "add --model=haiku is refused" || bad_t "add --model=haiku is refused"

ensure_state() { :; }
claude_seat_on_anthropic_login() { return 0; }
( cmd_config man1 set model_mode=auto ) >/dev/null 2>&1; rc=$?
eq "config: model_mode=auto exits 0" "$rc" 0
eq "config: registry says auto" "$(jq -r '.agents.man1.modelMode // "-"' "$REGISTRY")" auto
( cmd_config man1 set model_mode=manual ) >/dev/null 2>&1
eq "config: manual removes the key" "$(jq -r '.agents.man1.modelMode // "-"' "$REGISTRY")" "-"
claude_seat_on_anthropic_login() { return 1; }
( cmd_config man1 set model_mode=auto ) >/dev/null 2>&1; rc=$?
[[ "$rc" != 0 ]] && ok_t "config: auto refused off a Claude login" || bad_t "config: auto refused off a Claude login"

# ---------------------------------------------------------------------------
# 6. DIVE-9622 — Auto model on a Codex seat
# ---------------------------------------------------------------------------
LIGHT=$(codex_model_light)
[[ "$LIGHT" =~ ^gpt- ]] && ok_t "codex light model is an OpenAI id ($LIGHT)" || bad_t "codex light model is an OpenAI id" "$LIGHT"
eq "codex: fast -> light"                  "$(_task_model_alias fast gpt-6-astra codex)"   "$LIGHT"
eq "codex: middle -> light"                "$(_task_model_alias middle gpt-6-astra codex)" "$LIGHT"
eq "codex: strong -> the seat's model"     "$(_task_model_alias strong gpt-6-astra codex)" gpt-6-astra
eq "codex: strong, no set model -> default" "$(_task_model_alias strong '' codex)"         default
eq "codex: a sonnet pin -> light"          "$(_task_model_alias sonnet gpt-6-astra codex)" "$LIGHT"
eq "codex: an opus pin -> the seat's model" "$(_task_model_alias opus gpt-6-astra codex)"  gpt-6-astra
eq "codex: a fable pin -> the seat's model" "$(_task_model_alias fable gpt-6-astra codex)" gpt-6-astra
eq "claude unchanged with the type given"  "$(_task_model_alias fast opus claude)"         sonnet
eq "label: Luna"  "$(_task_model_label gpt-6-luna)"  Luna
eq "label: Astra" "$(_task_model_label gpt-6-astra)" Astra
# Mutation: the alias without its codex branch sends Claude's alias to Codex.
_mut=$(declare -f _task_model_alias | sed '/if \[\[ "${3:-claude}" == codex \]\]; then/,/^    fi;$/d' | sed '0,/return 0;/{/return 0;/d}')
if [[ "$_mut" == "$(declare -f _task_model_alias)" ]]; then
  bad_t "mutation: codex branch cut out" "sed matched nothing — the arm would be vacuous"
else
  _saved=$(declare -f _task_model_alias)
  eval "$_mut"
  [[ "$(_task_model_alias fast gpt-6-astra codex)" == sonnet ]] \
    && ok_t "mutation: without the codex branch, fast on codex goes red (sonnet)" \
    || bad_t "mutation: without the codex branch, fast on codex goes red" "$(_task_model_alias fast gpt-6-astra codex)"
  eval "$_saved"
fi

jq '.agents.cdxa = {"type":"codex","modelMode":"auto"} | .agents.cdxold = {"type":"codex","modelMode":"auto"}' "$REGISTRY" >"$TMP/r" && mv "$TMP/r" "$REGISTRY"
eq "codex auto seat reads auto" "$(_hb_model_mode cdxa)" auto
eq "codex strong is its set model" "$(_hb_model_strong cdxa)" gpt-6-astra
_agent_delivery_inbox() { case "$1" in cdxa|cdxold) printf '%s\n' "$TMP/inbox-$1" ;; *) return 1 ;; esac; }
_agent_dispatch_supports_control() { [[ "$1" == cdxa && "$2" == set-model ]]; }
unset -f _hb_is_grade_wake 2>/dev/null
_hb_is_grade_wake() { return 1; }

# 6a. Simple row on a Codex Auto seat: /model <light>, then /goal; the row says so.
C1=$(mk 'fix typo in the readme' '' cdxa); C1I=$(ident "$C1")
: >"$INJECTED"
_hb_wake cdxa false "$C1" "$C1I" >/dev/null 2>&1; rc=$?
eq "codex simple wake returns 0" "$rc" 0
mapfile -t L <"$INJECTED"
eq "codex simple: /model <light> first" "${L[0]:-}" "/model $LIGHT"
[[ "${L[1]:-}" == "/goal $C1I "* ]] && ok_t "codex simple: /goal next" || bad_t "codex simple: /goal next" "${L[1]:-<none>}"
[[ "${L[1]:-}" == *"5dive task escalate $C1I --why="* ]] && ok_t "codex light pick: nudge names task escalate" || bad_t "codex light pick: nudge names task escalate"
eq "codex simple: row model line" "$(col "$C1" model_pick) · $(col "$C1" model_why)" "$LIGHT · simple chore"
eq "codex simple: task show reads Luna" "$(_task_model_label "$(col "$C1" model_pick)")" Luna

# 6b. Hard row: the seat's own model, no escalate sentence.
C2=$(mk 'Refactor the sync loop' 'refactor the whole thing across src/a.sh src/b.sh src/c.sh' cdxa); C2I=$(ident "$C2")
: >"$INJECTED"
_hb_wake cdxa false "$C2" "$C2I" >/dev/null 2>&1
grep -qx '/model gpt-6-astra' "$INJECTED" && ok_t "codex hard: /model gpt-6-astra" || bad_t "codex hard: /model gpt-6-astra" "$(cat "$INJECTED")"
eq "codex hard: why" "$(col "$C2" model_why)" "a refactor"
grep -q 'task escalate' "$INJECTED" && bad_t "codex hard: no escalate sentence" || ok_t "codex hard: no escalate sentence"

# 6c. A Codex seat whose dispatcher cannot switch: nothing typed but the /goal.
C3=$(mk 'fix typo in the readme' '' cdxold); C3I=$(ident "$C3")
: >"$INJECTED"
_hb_wake cdxold false "$C3" "$C3I" >/dev/null 2>&1; rc=$?
eq "codex no-switch: wake returns 0" "$rc" 0
grep -q '^/model' "$INJECTED" && bad_t "codex no-switch: no /model typed" "$(cat "$INJECTED")" || ok_t "codex no-switch: no /model typed"
grep -q "^/goal $C3I " "$INJECTED" && ok_t "codex no-switch: /goal still sent" || bad_t "codex no-switch: /goal still sent"
eq "codex no-switch: row says it" "$(col "$C3" model_pick) · $(col "$C3" model_why)" "gpt-6-astra · could not switch"
grep -q 'cdxold.*no dispatcher that switches models' "$LOG" && ok_t "codex no-switch: logged with the reason" || bad_t "codex no-switch: logged with the reason"
grep -q 'task escalate' "$INJECTED" && bad_t "codex no-switch: no escalate sentence" || ok_t "codex no-switch: no escalate sentence"

# 6d. Restore sweep: an idle Codex seat left on the light model goes back.
db "UPDATE tasks SET status='done' WHERE assignee IN ('cdxa','cdxold');"
printf '%s\n' "$LIGHT" >"$(_hb_model_state_file cdxa)"
: >"$INJECTED"
_hb_model_restore_sweep
grep -qx '/model gpt-6-astra' "$INJECTED" && ok_t "codex restore: back to its set model" || bad_t "codex restore: back to its set model" "$(cat "$INJECTED")"

# 6e. The dispatcher send path: `/model <id>` is a set-model control carrying
#     the id, never a user turn (real functions from cmd_agent_runtime.sh).
(
  unset -f _agent_delivery_inbox _agent_dispatch_supports_control
  # shellcheck source=/dev/null
  source "$SRC/cmd_agent_runtime.sh" 2>/dev/null
  sudo() { [[ "$1" == -u ]] && shift 2; "$@"; }
  sleep() { command sleep "$@"; }   # the confirm loop really waits for the drain
  _agent_dispatch_is_tui_control "/model gpt-6-luna" && echo "ctl=yes" || echo "ctl=no"
  _agent_dispatch_is_tui_control "/model two words" && echo "ctl2=yes" || echo "ctl2=no"
  _agent_dispatch_is_tui_control "/clear" && echo "clear=yes" || echo "clear=no"
  _agent_dispatch_is_tui_control "please set /model x" && echo "prose=yes" || echo "prose=no"
  echo "verb=$(_agent_dispatch_control_verb '/model gpt-6-luna')"
  echo "cverb=$(_agent_dispatch_control_verb '/clear')"
  mkdir -p "$TMP/ib"
  # Drain like the dispatcher would, so the send confirms.
  ( for _ in 1 2 3 4 5 6 7 8 9 10; do f=$(ls "$TMP/ib"/*.json 2>/dev/null | head -1); [[ -n "$f" ]] && { cp "$f" "$TMP/ib.seen"; rm -f "$f"; break; }; command sleep 0.1; done ) &
  FIVE_DISPATCH_CONFIRM_SLEEP=0.1 _agent_dispatch_inbox_send x "/model gpt-6-luna" "$TMP/ib" set-model; echo "send=$?"
  wait
  echo "json=$(jq -c '{control, model, text}' "$TMP/ib.seen" 2>/dev/null)"
  _agent_dispatch_inbox_send x "/model" "$TMP/ib" set-model; echo "bare=$?"
) >"$TMP/rt.out" 2>&1
grep -qx 'ctl=yes' "$TMP/rt.out"   && ok_t "runtime: /model <id> is a control line" || bad_t "runtime: /model <id> is a control line" "$(cat "$TMP/rt.out")"
grep -qx 'ctl2=no' "$TMP/rt.out"   && ok_t "runtime: /model with two words is not" || bad_t "runtime: /model with two words is not"
grep -qx 'clear=yes' "$TMP/rt.out" && ok_t "runtime: /clear still a control line" || bad_t "runtime: /clear still a control line"
grep -qx 'prose=no' "$TMP/rt.out"  && ok_t "runtime: prose naming /model is a message" || bad_t "runtime: prose naming /model is a message"
grep -qx 'verb=set-model' "$TMP/rt.out" && ok_t "runtime: its verb is set-model" || bad_t "runtime: its verb is set-model" "$(grep verb "$TMP/rt.out")"
grep -qx 'cverb=new-session' "$TMP/rt.out" && ok_t "runtime: /clear still new-session" || bad_t "runtime: /clear still new-session"
grep -qx 'send=0' "$TMP/rt.out" && ok_t "runtime: set-model send confirmed" || bad_t "runtime: set-model send confirmed" "$(cat "$TMP/rt.out")"
grep -qx 'json={"control":"set-model","model":"gpt-6-luna","text":"/model gpt-6-luna"}' "$TMP/rt.out" \
  && ok_t "runtime: inbox message carries control + model" || bad_t "runtime: inbox message carries control + model" "$(grep json "$TMP/rt.out")"
grep -qx 'bare=2' "$TMP/rt.out" && ok_t "runtime: set-model with no id is never written" || bad_t "runtime: set-model with no id is never written" "$(grep bare "$TMP/rt.out")"

# 6f. agent config on a Codex seat: a ChatGPT login takes Auto, another account does not.
codex_seat_on_chatgpt_login() { return 0; }
( cmd_config cdx set model_mode=auto ) >/dev/null 2>&1; rc=$?
eq "config: auto on a codex seat on ChatGPT exits 0" "$rc" 0
eq "config: codex registry says auto" "$(jq -r '.agents.cdx.modelMode // "-"' "$REGISTRY")" auto
( cmd_config cdx set model_mode=manual ) >/dev/null 2>&1
codex_seat_on_chatgpt_login() { return 1; }
out=$( (cmd_config cdx set model_mode=auto) 2>&1 ); rc=$?
[[ "$rc" != 0 && "$out" == *"needs a ChatGPT login"* ]] && ok_t "config: auto refused on a codex seat off ChatGPT" || bad_t "config: auto refused on a codex seat off ChatGPT" "$rc $out"
jq '.agents.grk = {"type":"grok"}' "$REGISTRY" >"$TMP/r" && mv "$TMP/r" "$REGISTRY"
out=$( (cmd_config grk set model_mode=auto) 2>&1 ); rc=$?
[[ "$rc" != 0 && "$out" == *"works on Claude and Codex agents only"* ]] && ok_t "config: auto refused on another harness" || bad_t "config: auto refused on another harness" "$rc $out"

# 6g. The ChatGPT-login check itself, on fixture homes.
unset -f codex_seat_on_chatgpt_login
# shellcheck source=/dev/null
source "$SRC/lib/models.sh"
priv_read() { shift; "$@"; }
AH="$TMP/homes"; mkdir -p "$AH/agent-gpt/.codex" "$AH/agent-key/.codex" "$AH/agent-or/.codex"
printf '%s' '{"tokens":{"refresh_token":"r","account_id":"acct"},"last_refresh":"2026-11-30T00:00:00Z"}' >"$AH/agent-gpt/.codex/auth.json"
printf 'model = "gpt-6-astra"\n' >"$AH/agent-gpt/.codex/config.toml"
printf '%s' '{"OPENAI_API_KEY":"sk-x"}' >"$AH/agent-key/.codex/auth.json"
cp "$AH/agent-gpt/.codex/auth.json" "$AH/agent-or/.codex/auth.json"
printf 'model_provider = "openrouter"\n' >"$AH/agent-or/.codex/config.toml"
AGENT_HOME_ROOT="$AH" codex_seat_on_chatgpt_login gpt && ok_t "login check: ChatGPT seat" || bad_t "login check: ChatGPT seat"
AGENT_HOME_ROOT="$AH" codex_seat_on_chatgpt_login key && bad_t "login check: API key seat refused" || ok_t "login check: API key seat refused"
AGENT_HOME_ROOT="$AH" codex_seat_on_chatgpt_login or  && bad_t "login check: other provider refused" || ok_t "login check: other provider refused"
AGENT_HOME_ROOT="$AH" codex_seat_on_chatgpt_login none && bad_t "login check: no seat refused" || ok_t "login check: no seat refused"

echo "-----"
printf 'PASS=%d FAIL=%d\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
