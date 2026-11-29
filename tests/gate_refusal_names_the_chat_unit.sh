#!/usr/bin/env bash
# DIVE-9535 (box report 1652) — a gate refusal must not send an AGENT round in a
# circle, and must say WHICH chat holds the button.
#
# THE LOOP (customer box, 2026-11-28/29): researcher filed a tier-2 manual gate; its
# card went to the owner through the ceo bot. The owner was talking to felix. felix
# ran `task need --withdraw` (refused, correctly: not filer/lead/coordinator), the
# refusal told it to run `task answer <id>` with NO --value, and that was refused
# too: "a human: tap the button in Telegram". Two correct refusals, one closed loop,
# and no word on which of the box's bots held the button.
#
# Arms:
#   A1-A4  felix (agent, not filer/lead/coordinator) withdraws a manual tier-2 gate:
#          refused, names NO `task answer` route, names researcher + ceo + the card's
#          bot. A secret gate takes the same wording (A4).
#   H1     a non-agent caller the resolver cannot name still gets the answer route
#          (the DIVE-3340 regression arm; a resolvable human is ALLOWED to withdraw,
#          so the human-reader route is only ever printed to this caller).
#   D1     a decision gate's withdraw refusal is unchanged: `task answer --value=`.
#   R1     with the routed reviewer below tier 2 the agent CAN answer, so the route stays.
#   B1-B3  `task answer` refusal: live card via=ceo names "ceo's Telegram chat" and
#          its time; no live card names the dashboard only; a struck card is not live.
#   B4     a box without Telegram keeps the shell/dashboard wording (DIVE-7077).
# A1 and B1 are red on the pre-fix tree.
# Run: bash tests/gate_refusal_names_the_chat_unit.sh
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
exec 8>&2
SUMMARY_PRINTED=0
trap 'rc=$?; rm -rf "${TMP:-}"; [[ "${SUMMARY_PRINTED:-0}" == 1 ]] || printf "ABORTED - gate_refusal_names_the_chat_unit exited early (rc=%s) before its summary\n" "$rc" >&8; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
SRC=src
TMP="$(mktemp -d /tmp/gate-names-chat.XXXXXX)"

STATE_DIR="$TMP"
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/agent_setup.sh lib/state.sh lib/audit.sh lib/registry.sh \
         lib/tasks_db.sh lib/actor.sh cmd_task.sh constitution_kernel.sh; do
  # shellcheck source=/dev/null
  source "$SRC/$f"
done
. "$(dirname "${BASH_SOURCE[0]}")/lib/gate_seam.sh" \
  || printf 'gate seam: UNRESOLVED (tests/lib/gate_seam.sh not reachable)\n' >&2
TASKS_DIR="$STATE_DIR/tasks"; TASKS_DB="$TASKS_DIR/tasks.db"
CONNECTORS_DIR="$TMP/connectors"; mkdir -p "$CONNECTORS_DIR"
export FIVEDIVE_CONNECTORD_ENV="$TMP/connectord.env"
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
cmd_send() { return 0; }
# Wakeability is not this harness's subject: every fixture seat counts as live.
_task_verify_excluded()   { return 1; }
_task_verify_unwakeable() { return 1; }

# Callers. Seams only what cannot be reassigned in-process (EUID, caller uid, cgroup).
FELIX_UID=987654 NOBODY_UID=987999
_gate_passwd_stream() {
  printf 'agent-felix:x:%s:%s::/nonexistent:/bin/false\n' "$FELIX_UID" "$FELIX_UID"
  printf '%s\n' "$(</etc/passwd)"
}
getent() {
  if [[ "${1:-}" == passwd && "${2:-}" == "$FELIX_UID" ]]; then
    printf 'agent-felix:x:%s:%s::/home/agent-felix:/bin/bash\n' "$FELIX_UID" "$FELIX_UID"; return 0
  fi
  command getent "$@"
}
as_felix() {
  _gate_is_root() { return 0; }
  export SUDO_USER=agent-felix SUDO_UID="$FELIX_UID"
  _gate_caller_uid() { printf '%s' "$FELIX_UID"; }
  _gate_caller_cgroup() { printf '%s' '/system.slice/system-5dive.slice/agent-felix.service'; }
}
# A uid in no passwd line: _gate_withdraw_actor answers "none" (neither agent nor human).
as_unnamed() {
  _gate_is_root() { return 1; }
  unset SUDO_USER SUDO_UID
  _gate_caller_uid() { printf '%s' "$NOBODY_UID"; }
  _gate_caller_cgroup() { printf '%s' '/user.slice/user-987999.slice/session-9.scope'; }
}

# Org, as on the box: researcher reports to ceo; ceo is the coordinator; felix is
# not in the chart at all.
db "INSERT INTO agents_org (name, role, reports_to) VALUES ('ceo','coordinator',NULL);" 2>/dev/null \
  || { db "CREATE TABLE IF NOT EXISTS agents_org (name TEXT PRIMARY KEY, role TEXT, title TEXT, reports_to TEXT);"
       db "INSERT INTO agents_org (name, role, reports_to) VALUES ('ceo','coordinator',NULL);"; }
db "INSERT INTO agents_org (name, role, reports_to) VALUES ('researcher',NULL,'ceo');"

gate_row() { # <ident> <need_type> <tier> [routed_reviewer]
  db "INSERT INTO tasks (ident, title, status, created_by, assignee, need_type, ask, tier, gate_filed_by, routed_reviewer)
      VALUES ('$1','t','blocked','researcher','researcher','$2','New FamilySearch login needed',$3,'researcher',$(sqlq "${4:-}"));"
}
tid_of()   { db "SELECT id FROM tasks WHERE ident='$1';"; }
gate_of()  { db "SELECT COALESCE(need_type,'') FROM tasks WHERE ident='$1';"; }
card() {   # <ident> <via> <state> [minted_at]
  db "INSERT INTO gate_cards (task_id, ident, chat_id, message_id, via, state, minted_at)
      VALUES ($(tid_of "$1"), '$1', '111', '4673', '$2', '$3', $(sqlq "${4:-$(date -u '+%F %T')}"));"
}

touch "$CONNECTORS_DIR/telegram-ceo.env" "$CONNECTORS_DIR/telegram-felix.env"

# ── precondition: the routes resolve as on the box ──────────────────────────
lead=$(_gate_route_reviewer researcher); coord=$(_task_resolve_coordinator)
[[ "$lead" == "ceo" && "$coord" == "ceo" ]] \
  && ok_t "precond: researcher's lead and the coordinator both resolve to ceo" \
  || bad_t "precond: org routes" "lead='$lead' coord='$coord'"
as_felix
[[ "$(_gate_withdraw_actor)" == "agent felix" ]] \
  && ok_t "precond: the caller resolves to agent felix" \
  || bad_t "precond: caller" "got '$(_gate_withdraw_actor)'"

# ── A: felix withdraws a manual tier-2 gate ─────────────────────────────────
gate_row DIVE-1093 manual 2
card DIVE-1093 ceo live "$(date -u +%F) 20:31:05"
out=$( (cmd_task_need DIVE-1093 --withdraw) 2>&1); rc=$?
[[ $rc -ne 0 && "$(gate_of DIVE-1093)" == "manual" ]] \
  && ok_t "A0 the withdraw is refused and the gate survives (rc=$rc)" \
  || bad_t "A0 not refused — every A arm grades nothing" "rc=$rc out=$out"
[[ "$out" != *"task answer"* ]] \
  && ok_t "A1 the refusal names no 'task answer' route (felix cannot take it)" \
  || bad_t "A1 the refusal still sends felix to task answer" "out=$out"
[[ "$out" == *"tell the filer (researcher) or their lead (ceo) to withdraw it"* ]] \
  && ok_t "A2 it names who can withdraw a settled ask: researcher and ceo" \
  || bad_t "A2 filer/lead not named" "out=$out"
[[ "$out" == *"card in ceo's Telegram chat (sent 20:31 UTC)"* ]] \
  && ok_t "A3 it names the bot whose chat holds the button, and when it was sent" \
  || bad_t "A3 card's chat not named" "out=$out"
gate_row DIVE-1094 secret 2
out=$( (cmd_task_need DIVE-1094 --withdraw) 2>&1)
[[ "$out" != *"task answer"* && "$out" == *"'secret' gate needs a person"* && "$out" == *"no card has reached a chat yet, so answer it on the dashboard"* ]] \
  && ok_t "A4 a secret gate with no card: no answer route, dashboard only" \
  || bad_t "A4 secret gate wording" "out=$out"

# ── H: a caller that is not an agent keeps the human-reader route ───────────
as_unnamed
[[ "$(_gate_withdraw_actor)" == "none" ]] || bad_t "H precond: unnamed caller" "got '$(_gate_withdraw_actor)'"
out=$( (cmd_task_need DIVE-1093 --withdraw) 2>&1); rc=$?
[[ $rc -ne 0 && "$out" == *"5dive task answer DIVE-1093' with NO --value"* ]] \
  && ok_t "H1 a non-agent caller still gets the DIVE-3340 answer route" \
  || bad_t "H1 human-reader route regressed" "rc=$rc out=$out"
as_felix

# ── D: a decision gate is unchanged ─────────────────────────────────────────
gate_row DIVE-1095 decision 1
out=$( (cmd_task_need DIVE-1095 --withdraw) 2>&1); rc=$?
[[ $rc -ne 0 && "$out" == *"5dive task answer DIVE-1095 --value=<answer>"* && "$out" != *"needs a person"* ]] \
  && ok_t "D1 a decision gate's withdraw refusal keeps the answer route" \
  || bad_t "D1 decision wording changed" "rc=$rc out=$out"

# ── R: felix as the routed reviewer below tier 2 can answer, so the route stays ─
gate_row DIVE-1096 approval 1 felix
out=$( (cmd_task_need DIVE-1096 --withdraw) 2>&1); rc=$?
[[ $rc -ne 0 && "$out" == *"5dive task answer DIVE-1096"* && "$out" != *"needs a person"* ]] \
  && ok_t "R1 the routed reviewer (tier 1) keeps the answer route it can take" \
  || bad_t "R1 routed reviewer lost its route" "rc=$rc out=$out"

# ── B: the `task answer` refusal names the chat ─────────────────────────────
out=$( (cmd_task_answer DIVE-1093 --value=handled) 2>&1); rc=$?
[[ $rc -ne 0 && "$out" == *"tap the button on the card in ceo's Telegram chat (sent 20:31 UTC), or use the dashboard"* ]] \
  && ok_t "B1 the answer refusal names ceo's Telegram chat" \
  || bad_t "B1 answer refusal does not name the chat" "rc=$rc out=$out"
gate_row DIVE-1097 manual 2   # still inside the lead-review hold: no card yet
out=$( (cmd_task_answer DIVE-1097 --value=handled) 2>&1)
[[ "$out" == *"no card has reached a chat yet, so answer it on the dashboard"* && "$out" != *"Telegram chat"* ]] \
  && ok_t "B2 no live card: the dashboard only" \
  || bad_t "B2 no-card wording" "out=$out"
db "UPDATE gate_cards SET state='struck' WHERE ident='DIVE-1093';"
card DIVE-1093 felix live "2026-11-27 09:05:00"
out=$( (cmd_task_answer DIVE-1093 --value=handled) 2>&1)
[[ "$out" == *"card in felix's Telegram chat (sent 11-27 09:05 UTC)"* && "$out" != *"ceo's"* ]] \
  && ok_t "B3 only the LIVE card is named, with its date when not today" \
  || bad_t "B3 live-card selection" "out=$out"
rm -f "$CONNECTORS_DIR"/telegram-*.env
out=$( (cmd_task_answer DIVE-1093 --value=handled) 2>&1)
[[ "$out" == *"login shell on this box"* && "$out" != *Telegram* ]] \
  && ok_t "B4 a box without Telegram keeps the shell wording" \
  || bad_t "B4 channel-less wording" "out=$out"

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
SUMMARY_PRINTED=1
(( FAIL == 0 ))
