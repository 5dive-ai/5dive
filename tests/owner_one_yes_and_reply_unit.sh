#!/usr/bin/env bash
# DIVE-7164 — two gaps from the Dropshipping trial's clean rerun (DIVE-6902), on a
# self-hosted box with no chat channel.
#
#   Y  ONE OWNER YES. The owner said yes on the row's gate and the browser then
#      stopped for its own approval, which only a shell user could give. A gate
#      filed with `task need --type=approval --browser-ask=<id>` is now that
#      approval: the owner's own yes runs `browser approve <id> --human-proof=…`
#      once and wakes the seat; a no declines it; an agent's or a lead's answer,
#      or a cited chat, approves nothing; a non-root answer settles nothing and
#      says the ask is still open.
#   M  THE REPLY. `agent send owner <text>` reaches the owner: the app chat on a
#      linked box, else the owner's inbox here, printed once at their next login
#      and by `task inbox --messages`. A message the owner sends says how to answer.
#
# Real cmd_task_need / cmd_task_answer against a temp tasks DB; the browser CLI,
# the app's API and passwd are seams. No root, no network.
#
# Run: bash tests/owner_one_yes_and_reply_unit.sh
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
exec 8>&2
SUMMARY_PRINTED=0
trap 'rc=$?; rm -rf "${TMP:-}"; [[ "${SUMMARY_PRINTED:-0}" == 1 ]] || printf "ABORTED - owner_one_yes_and_reply_unit exited early (rc=%s) before its summary\n" "$rc" >&8; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
SRC=src
TMP="$(mktemp -d /tmp/owner-one-yes.XXXXXX)"

STATE_DIR="$TMP"
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/agent_setup.sh lib/state.sh lib/audit.sh lib/registry.sh \
         lib/tasks_db.sh lib/actor.sh cmd_agent_runtime.sh cmd_task.sh constitution_kernel.sh \
         lib/box_token.sh cmd_dashboard_relay.sh cmd_owner_ask.sh; do
  # shellcheck source=/dev/null
  source "$SRC/$f"
done
. "$(dirname "${BASH_SOURCE[0]}")/lib/gate_seam.sh" \
  || printf 'gate seam: UNRESOLVED (tests/lib/gate_seam.sh not reachable)\n' >&2
TASKS_DIR="$STATE_DIR/tasks"; TASKS_DB="$TASKS_DIR/tasks.db"
CONNECTORS_DIR="$TMP/connectors"; mkdir -p "$CONNECTORS_DIR"
export FIVEDIVE_CONNECTORD_ENV="$TMP/connectord.env"   # absent = not linked to the app
export FIVEDIVE_CHAT_ONLY_MARK="$TMP/chat-only"
GATE_PROOF_KEY="$STATE_DIR/gate-proof.key"
GATE_PROOF_ENFORCE="$STATE_DIR/gate-proof.enforce"; touch "$GATE_PROOF_ENFORCE"
JSON_MODE=0
mkdir -p "$TASKS_DIR"; set +e

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }

tasks_db_init
audit_log() { :; }
task_need_notify() { return 0; }
_task_human_send_allowed() { return 0; }
_task_answer_ping_detached() { return 0; }

AGENT_UID=987654
AGENT_CG='/system.slice/system-5dive.slice/agent-fixture.service'
_gate_passwd_stream() {
  printf 'agent-fixture:x:%s:%s::/nonexistent:/bin/false\n' "$AGENT_UID" "$AGENT_UID"
  printf '%s\n' "$(</etc/passwd)"
}
getent() {
  if [[ "${1:-}" == passwd && "${2:-}" == "$AGENT_UID" ]]; then
    printf 'agent-fixture:x:%s:%s::/home/agent-fixture:/bin/bash\n' "$AGENT_UID" "$AGENT_UID"; return 0
  fi
  command getent "$@"
}
_gate_is_root() { return 0; }
as_agent() {   # agent-fixture, through its sudo grant
  export SUDO_UID="$AGENT_UID" SUDO_USER=agent-fixture; _gate_caller_uid() { printf '%s' "$AGENT_UID"; }
  _gate_caller_cgroup() { printf '%s' "$AGENT_CG"; }
}
as_root_login() {   # the owner, in root's login shell
  export SUDO_UID=0; unset SUDO_USER; _gate_caller_uid() { printf '0'; }
  _gate_caller_cgroup() { printf '%s' '/user.slice/user-0.slice/session-3.scope'; }
}

# The seat's approvals directory, where 5dive-browser writes an ask.
ME_UID=$(id -u) ME_GID=$(id -g)
: > "$TMP/passwd"
for u in agent-fixture agent-other; do
  mkdir -p "$TMP/home/$u/.5dive/browser-approvals"
  printf '%s:x:%s:%s::%s/home/%s:/bin/bash\n' "$u" "$ME_UID" "$ME_GID" "$TMP" "$u" >> "$TMP/passwd"
done
_owner_ask_passwd() { if (( $# )); then grep "^$1:" "$TMP/passwd"; else cat "$TMP/passwd"; fi; }
_owner_ask_is_root() { return 0; }
_owner_ask_cat_as() { cat -- "$2"; }
# The CLI the settle runs: records the argv, and answers as 5dive-browser would.
RUNLOG="$TMP/run.log"; : > "$RUNLOG"
_owner_ask_run() { shift; printf '%s\n' "$*" >> "$RUNLOG"; return 0; }
mkreq() { # <seat> <hex> <class> -> the ask id
  local d="$TMP/home/$1/.5dive/browser-approvals"
  jq -n --arg id "$1-$2" --arg s "$1" --arg c "$3" --argjson at "$(date +%s)" \
    '{id:$id, seat:$s, site:"strabella.example", hash:"abc", steps:[{op:"click"}], class:$c, label:"Pay now",
      step:"3", asked_at:$at, payload:{payee:"strabella.example", amount:"USD 60.64"}}' > "$d/$1-$2.json"
  printf '%s' "$1-$2"
}
reqf() { printf '%s/home/%s/.5dive/browser-approvals/%s.json' "$TMP" "${1%-*}" "$1"; }
seed_task() { db "INSERT INTO tasks (ident, title, status, created_by, assignee) VALUES ('$1','t','in_progress','fixture','fixture');"; }
idof()      { db "SELECT id FROM tasks WHERE ident='$1';"; }
answered()  { db "SELECT CASE WHEN need_answered_at IS NULL THEN 'open' ELSE 'closed' END FROM tasks WHERE ident='$1';"; }
ASK='Pay 60.64 USD on the supplier checkout for the test order?'

# ── Y: one owner yes ───────────────────────────────────────────────────────
as_agent
seed_task DIVE-2
A2=$(mkreq agent-fixture 0123456789ab pay)
out=$(cmd_task_need DIVE-2 --type=approval --browser-ask="$A2" --ask="$ASK" --from=fixture 2>&1); rc=$?
row=$(db "SELECT COALESCE(tier,'')||' '||COALESCE(needs_capability,'') FROM tasks WHERE ident='DIVE-2';")
[[ $rc -eq 0 && "$row" == "2 spend_authority" && "$(answered DIVE-2)" == open ]] \
  && ok_t "Y1 a pay ask on a gate makes it a person's gate (tier 2, spend_authority)" \
  || bad_t "Y1 pay ask gate" "rc=$rc row=$row out=$out"
B2="$TMP/owner-ask-gates/$(idof DIVE-2).json"
nh=$(jq -r '.nonce_hash // ""' "$(reqf "$A2")"); nonce=$(jq -r '.nonce // ""' "$B2" 2>/dev/null)
[[ "$nh" =~ ^[0-9a-f]{64}$ && "$(_human_nonce_sha "$nonce")" == "$nh" && "$(stat -c %a "$B2")" == 600 && "$out" == *"is on this gate"* ]] \
  && ok_t "Y2 the request carries the proof's hash; the proof is kept root-only beside the row" \
  || bad_t "Y2 proof bound" "nh=$nh mode=$(stat -c %a "$B2" 2>&1) out=$out"
# DIVE-9502: the line the seat reads says which yes counts — the tap — and what to
# do with a typed one, so "the owner's yes" is not read as a yes in chat.
[[ "$out" == *"the owner approves by pressing Approve (or Yes) on the card"* && "$out" == *"A typed yes in chat does not approve."* \
   && "$out" == *"5dive task answer DIVE-2 yes --channel-msg=<message_id> --channel-proof=<chat_id>"* && "$out" != *"the owner's yes approves it"* ]] \
  && ok_t "Y2b the gate line says a tap approves, a typed yes does not, and how to cite one" \
  || bad_t "Y2b typed-yes wording" "out=$out"

: > "$RUNLOG"
out=$( (cmd_task_answer DIVE-2 --value=approve --human --from=fixture) 2>&1); rc=$?
[[ $rc -ne 0 && "$(answered DIVE-2)" == open && ! -s "$RUNLOG" ]] \
  && ok_t "Y3 the seat answering its own gate is refused, and nothing is approved" \
  || bad_t "Y3 seat cannot approve" "rc=$rc state=$(answered DIVE-2) run=$(cat "$RUNLOG")"

as_root_login
out=$( (cmd_task_answer DIVE-2 --value="yes, fill it and pay" --human) 2>&1); rc=$?
[[ $rc -eq 0 && "$(answered DIVE-2)" == closed ]] \
  && ok_t "Y4 the owner's yes from their login shell clears the gate" || bad_t "Y4 owner clears" "rc=$rc out=$out"
[[ "$(grep -c '^browser approve' "$RUNLOG")" == 1 && "$(grep '^browser approve' "$RUNLOG")" == "browser approve $A2 --human-proof=$nonce" ]] \
  && ok_t "Y5 ...and that one yes approves the browser ask, with the owner's proof" \
  || bad_t "Y5 browser approve from the gate" "run=$(cat "$RUNLOG")"
grep -q "^agent send fixture --message=.*--approved=$A2" "$RUNLOG" && [[ ! -e "$B2" ]] \
  && ok_t "Y6 the seat is told to re-run with --approved=<id>, and the proof is spent" \
  || bad_t "Y6 wake + spent" "run=$(cat "$RUNLOG") bind=$(ls "$TMP/owner-ask-gates" 2>&1)"

as_agent; seed_task DIVE-3
A3=$(mkreq agent-fixture 1111111111aa pay)
cmd_task_need DIVE-3 --type=approval --browser-ask="$A3" --ask="$ASK" --from=fixture >/dev/null 2>&1
as_root_login; : > "$RUNLOG"
cmd_task_answer DIVE-3 --value=no --human >/dev/null 2>&1
[[ "$(grep '^browser approve' "$RUNLOG")" == "browser approve $A3 --human-proof="*" --deny" ]] \
  && ok_t "Y7 the owner's no declines the browser ask" || bad_t "Y7 no -> deny" "run=$(cat "$RUNLOG")"

# Answers that are a person's in name only, set on the row as task answer stores them.
settle_as() { # <ident> <answered_by> <evidence> <value>
  local id; id=$(idof "$1")
  db "UPDATE tasks SET need_answered_by='$2', human_evidence='$3' WHERE id=$id;"
  : > "$RUNLOG"; _owner_ask_gate_settle "$id" "$1" "$4" 2>"$TMP/err"
}
bindrow() { # <ident> <hex> — a fresh gate with a bound ask
  as_agent; seed_task "$1"
  local a; a=$(mkreq agent-fixture "$2" pay)
  cmd_task_need "$1" --type=approval --browser-ask="$a" --ask="$ASK" --from=fixture >/dev/null 2>&1
  as_root_login
}
bindrow DIVE-4 2222222222bb
settle_as DIVE-4 lead:clip lead approve
! grep -q '^browser approve' "$RUNLOG" && [[ "$(cat "$TMP/err")" == *"NOT approved"* ]] \
  && ok_t "Y8 a lead's clear approves no browser step, and says so" || bad_t "Y8 lead" "run=$(cat "$RUNLOG") err=$(cat "$TMP/err")"
bindrow DIVE-41 2222222222b1
settle_as DIVE-41 human:lodar channel-session approve
! grep -q '^browser approve' "$RUNLOG" && ok_t "Y9 an agent citing the owner's chat approves nothing either" || bad_t "Y9 cited chat" "run=$(cat "$RUNLOG")"
bindrow DIVE-42 2222222222b2
settle_as DIVE-42 human:lodar sudo-uid "maybe later"
! grep -q '^browser approve' "$RUNLOG" && [[ "$(cat "$TMP/err")" == *"neither a yes nor a no"* ]] \
  && ok_t "Y10 an answer that is neither yes nor no leaves the ask as it was" || bad_t "Y10 unclear" "run=$(cat "$RUNLOG")"
bindrow DIVE-43 2222222222b3
settle_as DIVE-43 human:lodar nonce+channel-session ok
[[ "$(grep -c '^browser approve' "$RUNLOG")" == 1 ]] \
  && ok_t "Y11 the owner's tap (nonce) approves" || bad_t "Y11 tap" "run=$(cat "$RUNLOG")"

# DIVE-10780: the owner's Approve on the 5dive app's Tasks card (owner-app) approves.
bindrow DIVE-44 2222222222b4
settle_as DIVE-44 human:owner owner-app approve
[[ "$(grep -c '^browser approve' "$RUNLOG")" == 1 && "$(grep '^browser approve' "$RUNLOG")" != *"--deny"* ]] \
  && ok_t "Y11b the owner's Approve in the 5dive app (owner-app) approves the browser ask" || bad_t "Y11b owner-app" "run=$(cat "$RUNLOG") err=$(cat "$TMP/err")"
bindrow DIVE-45 2222222222b5
settle_as DIVE-45 lead:clip owner-app approve
! grep -q '^browser approve' "$RUNLOG" \
  && ok_t "Y11c owner-app on a row a non-person answered approves nothing" || bad_t "Y11c owner-app non-human" "run=$(cat "$RUNLOG")"

bindrow DIVE-8 6666666666ff
( _owner_ask_is_root() { return 1; }; settle_as DIVE-8 human:lodar sudo-uid approve )
[[ ! -s "$RUNLOG" && "$(cat "$TMP/err")" == *"browser ask is still open"* ]] \
  && ok_t "Y17 a non-root answer settles no browser ask, and says the ask is still open" || bad_t "Y17 non-root" "run=$(cat "$RUNLOG") err=$(cat "$TMP/err")"

# MUTANT: the evidence check removed — Y9's cited chat then approves a payment.
bindrow DIVE-5 3333333333cc
( eval "$(declare -f _owner_ask_gate_settle | sed 's/|| ! "+${ev}+" =~ [^]]*\]\]/]]/')"
  settle_as DIVE-5 human:lodar channel-session approve; grep -c '^browser approve' "$RUNLOG" ) > "$TMP/mut" 2>/dev/null
[[ "$(tail -1 "$TMP/mut")" == 1 ]] \
  && ok_t "Y12 MUTANT: with the evidence check gone a cited chat approves — Y9 is what catches it" \
  || bad_t "Y12 mutant did not bite" "$(cat "$TMP/mut")"

as_agent; seed_task DIVE-6
AO=$(mkreq agent-other 4444444444dd pay)
out=$( (cmd_task_need DIVE-6 --type=approval --browser-ask="$AO" --ask="$ASK" --from=fixture) 2>&1); rc=$?
[[ $rc -ne 0 && "$(db "SELECT COALESCE(need_type,'') FROM tasks WHERE ident='DIVE-6';")" == "" && "$out" == *"cannot put agent-other"* ]] \
  && ok_t "Y13 a seat cannot put another seat's browser ask on its gate (nothing is filed)" \
  || bad_t "Y13 foreign ask" "rc=$rc out=$out"
out=$( (cmd_task_need DIVE-6 --type=decision --options="a|b" --browser-ask="$A2" --ask="$ASK" --from=fixture) 2>&1); rc=$?
[[ $rc -ne 0 && "$out" == *"approval gate"* ]] && ok_t "Y14 --browser-ask goes on an approval gate only" || bad_t "Y14 decision" "rc=$rc out=$out"
out=$( (cmd_task_need DIVE-6 --type=approval --browser-ask=agent-fixture-ffffffffffff --ask="$ASK" --from=fixture) 2>&1); rc=$?
[[ $rc -ne 0 && "$out" == *"no pending browser ask"* ]] && ok_t "Y15 an ask that is not waiting is refused before the gate is written" || bad_t "Y15 missing ask" "rc=$rc out=$out"
A7=$(mkreq agent-fixture 5555555555ee send); seed_task DIVE-7
cmd_task_need DIVE-7 --type=approval --browser-ask="$A7" --ask="Send the order confirmation to the test buyer?" --from=fixture >/dev/null 2>&1
[[ "$(db "SELECT COALESCE(needs_capability,'') FROM tasks WHERE ident='DIVE-7';")" == human_tap ]] \
  && ok_t "Y16 a non-pay ask declares human_tap" || bad_t "Y16 human_tap" "$(db "SELECT needs_capability FROM tasks WHERE ident='DIVE-7';")"

# ── S (DIVE-11691): a standard seat, with no root, puts its own ask on its gate ──
# Its sudo holds one line for this, `_owner_ask`; the root side runs in a subshell.
as_seat() {
  as_agent; unset SUDO_UID SUDO_USER
  _owner_ask_is_root() { (( ${INNER:-0} )); }
  sudo() {
    printf '%s\n' "$*" >> "$TMP/sudo.log"
    case "$*" in
      "-n -l /usr/local/bin/5dive _owner_ask") (( ${GRANT:-1} )) ;;
      "-n /usr/local/bin/5dive _owner_ask") ( INNER=1; export SUDO_UID="$AGENT_UID" SUDO_USER=agent-fixture; cmd_owner_ask_delegated ) ;;
      *) return 1 ;;
    esac
  }
}
sneed() { ( as_seat; cmd_task_need "$1" --type=approval --browser-ask="$2" --ask="$ASK" --from=fixture ) 2>&1; }
prim() { ( as_seat; INNER=1; export SUDO_UID="$AGENT_UID" SUDO_USER=agent-fixture; cmd_owner_ask_delegated "$@" ) 2>&1; }
needtype() { db "SELECT COALESCE(need_type,'') FROM tasks WHERE ident='$1';"; }
: > "$TMP/sudo.log"
seed_task DIVE-60; A60=$(mkreq agent-fixture 6060606060a0 pay)
out=$(sneed DIVE-60 "$A60"); rc=$?
B60="$TMP/owner-ask-gates/$(idof DIVE-60).json"; n60=$(jq -r '.nonce // ""' "$B60" 2>/dev/null)
[[ $rc -eq 0 && "$(answered DIVE-60) $(needtype DIVE-60)" == "open approval" && "$out" == *"is on this gate"* && -n "$n60" \
   && "$(jq -r .nonce_hash "$(reqf "$A60")")" == "$(_human_nonce_sha "$n60")" && "$(stat -c %a "$B60")" == 600 ]] \
  && ok_t "S1 a standard seat files the gate with no root, and its own ask is bound to it" || bad_t "S1 seat files" "rc=$rc out=$out"
[[ -n "$n60" && "$out$(cat "$TMP/sudo.log" "$(reqf "$A60")")" != *"$n60"* ]] \
  && ok_t "S2 the proof is not in the output, the sudo command line or the request" || bad_t "S2 nonce leaked" "$out"
as_root_login; : > "$RUNLOG"; cmd_task_answer DIVE-60 --value=yes --human >/dev/null 2>&1
[[ "$(grep '^browser approve' "$RUNLOG")" == "browser approve $A60 --human-proof=$n60" ]] && grep -q "^agent send fixture --message=.*--approved=$A60" "$RUNLOG" \
  && ok_t "S3 the owner's yes approves the ask and wakes the seat" || bad_t "S3 yes" "$(cat "$RUNLOG")"
seed_task DIVE-61; A61=$(mkreq agent-fixture 6060606060a1 send); sneed DIVE-61 "$A61" >/dev/null
as_root_login; : > "$RUNLOG"; cmd_task_answer DIVE-61 --value=no --human >/dev/null 2>&1
[[ "$(grep '^browser approve' "$RUNLOG")" == "browser approve $A61 --human-proof="*" --deny" ]] \
  && ok_t "S4 the owner's no declines it" || bad_t "S4 no" "$(cat "$RUNLOG")"
seed_task DIVE-62; A62=$(mkreq agent-fixture 6060606060a2 pay)
out=$(GRANT=0 sneed DIVE-62 "$A62"); rc=$?
[[ $rc -eq "$E_PERMISSION" && -z "$(needtype DIVE-62)" && "$out" == *"No gate was filed"* ]] \
  && ok_t "S5 a seat without the line yet is refused before any gate is written" || bad_t "S5 no line" "rc=$rc type=$(needtype DIVE-62) out=$out"
AF=$(mkreq agent-other 6060606060a3 pay)
out=$(sneed DIVE-62 "$AF"); rc=$?
[[ $rc -eq "$E_PERMISSION" && -z "$(needtype DIVE-62)" && "$out" == *"only agent-other can"* ]] \
  && ok_t "S6 another seat's ask: refused, nothing filed, and it says who files it" || bad_t "S6 foreign" "rc=$rc out=$out"

# The root side called directly.
refused() { # <label> <want text> <ident> <ask>: refused for that reason, and no proof written
  local o r; o=$(printf 'bind\n%s\n%s\n' "$3" "$4" | prim); r=$?
  [[ $r -ne 0 && "$o" == *"$2"* && "$(jq -r '.nonce_hash // "none"' "$(reqf "$4")")" == none ]] && ok_t "$1" || bad_t "$1" "rc=$r out=$o"
}
refused "S7 bind refuses another seat's ask" "only agent-other can" DIVE-62 "$AF"
refused "S8 bind refuses a row with no gate" "no open gate" DIVE-62 "$A62"
refused "S9 bind refuses a gate that was answered" "no open gate" DIVE-61 "$A62"
db "UPDATE tasks SET need_type='approval', status='blocked', gate_filed_by='other' WHERE ident='DIVE-62';"
refused "S10 bind refuses a gate another seat filed" "filed by other, not fixture" DIVE-62 "$A62"
db "UPDATE tasks SET need_type='decision', gate_filed_by='fixture' WHERE ident='DIVE-62';"
refused "S11 bind refuses a gate that is not an approval" "goes on an approval gate" DIVE-62 "$A62"
db "UPDATE tasks SET need_type='approval' WHERE ident='DIVE-62';"
out=$(printf 'bind\nDIVE-62\n%s\n' "$A62" | prim); rc=$?
[[ $rc -eq 0 && -f "$TMP/owner-ask-gates/$(idof DIVE-62).json" ]] && ok_t "S12 control: the same row, its own open approval gate, binds" || bad_t "S12 control" "rc=$rc out=$out"

# ── C (DIVE-8643, box report 1096): an answer that cannot approve the ask still
# reaches the owner. Their typed «да», cited by the seat, cleared the gate and left
# the ask open with nothing to tap: the row sat out the 30-minute page-read window.
# The seat's Telegram is a seam: CARDLOG records what the owner was sent.
CARDLOG="$TMP/card.log"
with_route() { # the seat has a paired owner on Telegram; every send is confirmed
  local_only_on() { return 1; }
  _owner_ask_route() { OA_OWNER_HID="" OA_OWNER_TG=111; return 0; }
  _owner_ask_bot_relays() { return 0; }
  _task_send_gate_owner() { printf 'TEXT %s\nMARKUP %s\n' "$1" "$2" >> "$CARDLOG"; TASK_SEND_DELIVERED=1; TASK_SEND_TARGETS=111; }
  _owner_ask_screenshot() { :; }
}
no_route() { local_only_on() { return 1; }; _owner_ask_route() { OA_ROUTE_WHY="seat fixture has no paired Telegram channel"; return 1; }; }

bindrow DIVE-9 7777777777a1; A9=$(jq -r .ask "$TMP/owner-ask-gates/$(idof DIVE-9).json")
nh0=$(jq -r '.nonce_hash // ""' "$(reqf "$A9")")
( with_route; : > "$CARDLOG"; settle_as DIVE-9 human:owner channel-session "Да"; cat "$TMP/err" > "$TMP/err9" )
nh1=$(jq -r '.nonce_hash // ""' "$(reqf "$A9")")
tapn=$(sed -n 's/.*"callback_data":"bap:7777777777a1:\([^"]*\)".*/\1/p' "$CARDLOG" | head -1)
! grep -q '^browser approve' "$RUNLOG" && grep -q "bap:7777777777a1:" "$CARDLOG" && grep -q "bdn:7777777777a1:" "$CARDLOG" \
  && [[ "$nh1" != "$nh0" && "$(_human_nonce_sha "$tapn")" == "$nh1" ]] \
  && ok_t "C1 the owner's cited «Да» approves nothing, and the owner gets the ask's own Approve / Decline buttons (fresh proof)" \
  || bad_t "C1 card on a cited chat yes" "run=$(cat "$RUNLOG") card=$(cat "$CARDLOG" 2>&1) nh0=$nh0 nh1=$nh1"
grep -q "^agent send fixture --message=.*did not approve browser ask $A9.*Approve / Decline buttons: their tap wakes you" "$RUNLOG" \
  && [[ ! -e "$TMP/owner-ask-gates/$(idof DIVE-9).json" ]] \
  && ok_t "C2 ...the seat is told to wait for that tap, not re-run, and the gate's stale proof is dropped" \
  || bad_t "C2 seat told" "run=$(cat "$RUNLOG") gates=$(ls "$TMP/owner-ask-gates")"
# The tap on that card is what approves: the real `owner-ask tap` path, nonce from the card.
( with_route; _owner_ask_granter_uid() { id -u; }; _owner_ask_tap "bap:7777777777a1:${tapn}" --tap-uid=111 ) >"$TMP/tap3" 2>&1
grep -q "^browser approve $A9 --human-proof=${tapn}\$" "$RUNLOG" \
  && ok_t "C3 the owner's tap on the re-sent card approves the ask with that card's proof" \
  || bad_t "C3 tap approves" "run=$(cat "$RUNLOG")"

bindrow DIVE-10 7777777777a2; A10=$(jq -r .ask "$TMP/owner-ask-gates/$(idof DIVE-10).json")
( no_route; settle_as DIVE-10 human:owner channel-session yes )
! grep -q '^browser approve' "$RUNLOG" \
  && grep -q "^agent send fixture --message=.*nothing reached them to tap (seat fixture has no paired Telegram channel).*--browser-ask=$A10" "$RUNLOG" \
  && ok_t "C4 with no route to the owner the seat is told to put the ask back on the row as a card, not left to re-run into it" \
  || bad_t "C4 no route" "run=$(cat "$RUNLOG")"

bindrow DIVE-11 7777777777a3
( with_route; : > "$CARDLOG"; settle_as DIVE-11 human:owner channel-session no )
! grep -q '^browser approve' "$RUNLOG" && [[ ! -s "$CARDLOG" ]] && ! grep -q '^agent send' "$RUNLOG" \
  && ok_t "C5 a cited no sends no Approve card" || bad_t "C5 no" "run=$(cat "$RUNLOG") card=$(cat "$CARDLOG")"

bindrow DIVE-12 7777777777a4
( with_route; : > "$CARDLOG"; settle_as DIVE-12 human:owner sudo-uid "да, отправляй" )
! grep -q '^browser approve' "$RUNLOG" && grep -q "bap:7777777777a4:" "$CARDLOG" \
  && ok_t "C6 an owner's answer that is neither a recognised yes nor no (Cyrillic «да») also gets the card" \
  || bad_t "C6 unclear gets card" "run=$(cat "$RUNLOG") card=$(cat "$CARDLOG")"

# MUTANT: the card call removed from the refusal — C1/C2 go red (the 1096 silence).
bindrow DIVE-13 7777777777a5
( eval "$(declare -f _owner_ask_gate_settle | sed 's/|| _owner_ask_gate_card [^;]*;/;/')"
  with_route; : > "$CARDLOG"; settle_as DIVE-13 human:owner channel-session yes
  grep -c "bap:7777777777a5:" "$CARDLOG"; grep -c '^agent send' "$RUNLOG" ) > "$TMP/mut2" 2>/dev/null
[[ "$(tr '\n' ' ' < "$TMP/mut2")" == "0 0 " ]] \
  && ok_t "C7 MUTANT: without the card the owner gets nothing and the seat is not told — C1/C2 are what catch it" \
  || bad_t "C7 mutant did not bite" "$(cat "$TMP/mut2")"

# ── M: the reply reaches the owner ─────────────────────────────────────────
as_root_login
out=$(_owner_note_send clip $'Store renamed.\e]0;pwned\a Three drafts are up.' 2>&1)
[[ "$out" == *"waits in their inbox"* && "$(wc -l < "$TMP/owner-inbox.jsonl")" == 1 ]] \
  && ok_t "M1 no chat for the owner: the reply waits in their inbox on this box" || bad_t "M1 inbox" "out=$out"
# DIVE-7236: the real CLI runs under `set -e`; the first view has no .seen file.
rm -f "$TMP/owner-inbox.seen"
out=$(set -e; cmd_task_inbox --messages 2>&1); rc=$?
[[ $rc -eq 0 && "$out" == *"Store renamed."* ]] \
  && ok_t "M1b under set -e, the first --messages (no seen file yet) prints the message" || bad_t "M1b --messages set -e" "rc=$rc out=$out"
out=$(set -e; cmd_task_inbox --login 2>&1); rc=$?
[[ $rc -eq 0 && "$out" == *"1 new message from your agents"* ]] \
  && ok_t "M1c under set -e, the first --login (no seen file yet) prints the message" || bad_t "M1c --login set -e" "rc=$rc out=$out"
rm -f "$TMP/owner-inbox.seen"
out=$(cmd_task_inbox --login 2>&1)
[[ "$out" == *"1 new message from your agents"* && "$out" == *"clip ("*"Store renamed."*"Three drafts are up."* && "$out" == *"agent send <name> --from=owner"* ]] \
  && ok_t "M2 the owner's next login shows it, who sent it, and how to answer" || bad_t "M2 login" "out=$out"
[[ "$out" != *$'\e'* && "$out" != *$'\a'* ]] && ok_t "M3 an agent's control bytes never reach the owner's terminal" || bad_t "M3 control bytes" "$(printf '%q' "$out")"
out=$(cmd_task_inbox --login 2>&1)
[[ "$out" != *"new message"* ]] && ok_t "M4 shown once: the next login is quiet" || bad_t "M4 once" "out=$out"
out=$(cmd_task_inbox --messages 2>&1)
[[ "$out" == *"Store renamed."* ]] && ok_t "M5 task inbox --messages shows it again on demand" || bad_t "M5 --messages" "out=$out"

# A box linked to the app: the reply is an agent message in the app chat.
printf 'CONNECTORD_TOKEN=tok-fixture\n' > "$FIVEDIVE_CONNECTORD_ENV"
printf 'API=https://api.example.test\n' > "$FIVEDIVE_CHAT_ONLY_MARK"
APP_CODE=201
_dash_relay_curl() {   # <method> <url> <token> <out> <maxt> <curl args…>
  printf '%s %s\n' "$1" "$2" >> "$TMP/app.log"; printf '%s' "$3" > "$TMP/app.tok"
  local a; for a in "$@"; do [[ "$a" == @* ]] && cp -- "${a#@}" "$TMP/app.body"; done; printf '%s' "$APP_CODE"; }
: > "$TMP/app.log"; n0=$(wc -l < "$TMP/owner-inbox.jsonl")
out=$(_owner_note_send clip "Currency is USD now." 2>&1)
[[ "$out" == *"app chat"* && "$(cat "$TMP/app.log")" == "POST https://api.example.test/server/messages/event" \
   && "$(jq -r '.agent+"|"+.body' "$TMP/app.body")" == "clip|Currency is USD now." && "$(cat "$TMP/app.tok")" == tok-fixture && "$(wc -l < "$TMP/owner-inbox.jsonl")" == "$n0" ]] \
  && ok_t "M6 linked to the app: the reply is clip's message in the app chat, not the box inbox" \
  || bad_t "M6 app" "out=$out log=$(cat "$TMP/app.log") body=$(cat "$TMP/app.body" 2>&1)"
APP_CODE=502
out=$(_owner_note_send clip "Second note." 2>&1)
[[ "$out" == *"waits in their inbox"* && "$(wc -l < "$TMP/owner-inbox.jsonl")" == $((n0 + 1)) ]] \
  && ok_t "M7 the app refusing it: the reply falls back to the inbox, never dropped" || bad_t "M7 fallback" "out=$out"
# DIVE-11666: an encrypted chat takes only what the seat's own plugin seals.
APP_CODE=409; n1=$(wc -l < "$TMP/owner-inbox.jsonl"); SH="$TMP/sealhome"; mkdir -p "$SH/.claude/channels/dashboard"
m8=$( _dash_relay_curl() { printf '{"error":"x","reason":"e2e_required"}' > "$4"; printf 409; }
  getent() { printf 'agent-clip:x:1:1::%s:/bin/bash\n' "$SH"; }; _owner_note_as() { shift; "$@"; }
  _owner_note_send clip "It holds." 2>&1 )
[[ "$m8" == *"app chat"* && "$(cat "$SH"/.claude/channels/dashboard/notice-outbox/owner-note-*.json | jq -r '.source+"|"+.chat_id+"|"+.text')" == "dashboard|dashboard|It holds." && "$(wc -l < "$TMP/owner-inbox.jsonl")" == "$n1" ]] \
  && ok_t "M7b an encrypted app chat: the reply goes to clip's own chat plugin to seal, not the box inbox" || bad_t "M7b sealed" "out=$m8 $(ls -lA "$SH/.claude/channels/dashboard" 2>&1)"
out=$(_owner_note_send clip "Other conflict." 2>&1)
[[ "$out" == *"waits in their inbox"* ]] && ok_t "M7c any other 409 still falls back to the inbox" || bad_t "M7c 409" "out=$out"
rm -f "$FIVEDIVE_CONNECTORD_ENV" "$FIVEDIVE_CHAT_ONLY_MARK"

# The send verbs: `owner` is the owner unless a seat is really called that.
require_root() { :; }
actor_routing_agent() { printf 'clip'; }
n0=$(wc -l < "$TMP/owner-inbox.jsonl")
out=$( (cmd_deliver owner "From the scoped grant.") 2>&1); rc=$?
[[ $rc -eq 0 && "$(tail -1 "$TMP/owner-inbox.jsonl" | jq -r '.from+"|"+.text')" == "clip|From the scoped grant." ]] \
  && ok_t "M8 a standard seat's send (agent _deliver owner) reaches the owner as itself" || bad_t "M8 _deliver" "rc=$rc out=$out"
printf '{"agents":{"owner":{}}}\n' > "$REGISTRY"
_owner_is_send_target owner && bad_t "M9 an agent named owner" "treated as the box owner" \
  || ok_t "M9 a seat really named 'owner' keeps its name"
rm -f "$REGISTRY"
grep -q '_owner_is_send_target "\$name"' "$SRC/cmd_agent_runtime.sh" \
  && grep -q 'To answer the owner: ${_send_verb} owner' "$SRC/cmd_agent_runtime.sh" \
  && ok_t "M10 agent send routes owner, and a person's message says how to answer" || bad_t "M10 cmd_send wiring" ""
# DIVE-7236: the owner's bare "yes" is an answer, not an ack to drop; an agent's still is.
ACKMSG='every word of it is'
as_root_login
nosudo_send() { ( a2a_needs_scoped() { return 1; }; sudo() { return 1; }; cmd_send nosuchseat "$@" ) 2>&1; }
actor_routing_agent() { return 1; }   # root's login shell is no seat
out=$(nosudo_send --from=owner --message=yes)
[[ "$out" != *"$ACKMSG"* && "$out" == *nosuchseat* ]] && ok_t "M12 the owner's bare yes (--from=owner, root's shell) passes the ack filter" || bad_t "M12 owner yes" "out=$out"
actor_routing_agent() { printf 'clip'; }   # a seat
out=$(nosudo_send --from=owner --message=yes)
[[ "$out" == *"$ACKMSG"* ]] \
  && ok_t "M13 an agent seat claiming --from=owner gets no exemption" || bad_t "M13 agent claims owner" "out=$out"
as_root_login
out=$(nosudo_send --message=yes)
[[ "$out" == *"$ACKMSG"* ]] && ok_t "M14 without --from=owner a bare yes is still refused as an ack" || bad_t "M14 bare yes" "out=$out"
n0=$(wc -l < "$TMP/owner-inbox.jsonl")
out=$( (cmd_send owner --wake --message="Woken?") 2>&1); rc=$?
[[ $rc -ne 0 && "$out" == *"owner is not one"* && "$(wc -l < "$TMP/owner-inbox.jsonl")" == "$n0" ]] \
  && ok_t "M11 agent send owner --wake is refused out loud, nothing sent" || bad_t "M11 owner --wake" "rc=$rc out=$out"
# DIVE-10158: past 400 lines the inbox is trimmed to the last 200. With no
# .seen file yet (the owner never opened it), a bare failing $(cat) under
# set -e killed every send to the owner AFTER it was written, so a seat with
# no chat saw "exited 1 without reporting a reason" on each one.
for i in $(seq 1 401); do printf '{"at":"x","from":"clip","text":"old %s"}\n' "$i"; done > "$TMP/owner-inbox.jsonl"
rm -f "$TMP/owner-inbox.seen"
out=$( (set -e; _owner_note_send clip "Past the cap.") 2>&1); rc=$?
[[ $rc -eq 0 && "$out" == *"waits in their inbox"* && "$(wc -l < "$TMP/owner-inbox.jsonl")" == 200 \
   && "$(tail -1 "$TMP/owner-inbox.jsonl" | jq -r .text)" == "Past the cap." ]] \
  && ok_t "M15 a send that trims a never-opened inbox succeeds and keeps the newest 200" \
  || bad_t "M15 inbox trim, no .seen" "rc=$rc lines=$(wc -l < "$TMP/owner-inbox.jsonl") out=$out"

SUMMARY_PRINTED=1
printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
