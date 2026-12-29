#!/usr/bin/env bash
# DIVE-10673 — the owner answers an ask from 5dive.app's Tasks tab, and a
# self-hosted (chat-only) box applies it. 5dive never calls the box: its reporter
# (5dive-chat-report.service, root, no SUDO_UID) pulls the answer and runs
# `task answer <IDENT> --value=<v> --human --from=app`. Under `gate-proof enforce
# on` that caller had no human evidence, so the owner's answer was refused. The
# new form, `owner-app` (_gate_owner_answer_ok), is the sibling of DIVE-7186's
# owner pull. Graded with the REAL `task answer`, as a separate process,
# enforcement on, in the cgroup each arm names:
#   A1-A4  an approval gate (tier 1), a tier-2 approval and a tier-2 decision
#          close from the reporter as a human answer, evidence=owner-app;
#   R1-R6  refused (the gate stays open): a secret gate, a SUDO_UID, an agent's
#          unit, a box not linked to 5dive.app chat, --from other than app, and
#          (predicate) a gate already answered; each differs from A1 by one fact;
#   M1-M3  mutants: drop the cgroup check and R3 must close; drop `_oa_ok` from
#          the evidence sum (A1) or the tier-2 floor (A3) and the gate stays open. A mutant that leaves its arm
#          unchanged means the arm grades nothing.
# Isolation: src/ libs, throwaway STATE_DIR; the live tasks.db is never touched.
# Run: bash tests/selfhost_owner_answer_unit.sh   (no root, no network)
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.." || exit 2
SRC=src
TMP="$(mktemp -d /tmp/selfhost-owner-answer.XXXXXX)"

LIBS="header.sh lib/error_codes.sh lib/output.sh lib/validation.sh lib/agent_setup.sh lib/state.sh lib/audit.sh lib/registry.sh lib/tasks_db.sh lib/actor.sh cmd_task.sh cmd_tool.sh cmd_secret.sh"
# shellcheck disable=SC1090
for f in $LIBS; do
  # shellcheck source=/dev/null
  source "$SRC/$f"
done
. "$(dirname "${BASH_SOURCE[0]}")/lib/gate_seam.sh" \
  || printf 'gate seam: UNRESOLVED (tests/lib/gate_seam.sh not reachable); a refusal inside cmd_task_need will abort this harness\n' >&2
STATE_DIR="$TMP"; TASKS_DIR="$STATE_DIR/tasks"; TASKS_DB="$TASKS_DIR/tasks.db"
REGISTRY="$STATE_DIR/agents.json"   # never the host's: a real agent's gate goes to its team (DIVE-12039)
CONNECTORS_DIR="$TMP/connectors"; mkdir -p "$CONNECTORS_DIR"
export FIVEDIVE_CHAT_ONLY_MARK="$TMP/chat-only"
JSON_MODE=0
mkdir -p "$TASKS_DIR"; set +e

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }

tasks_db_init
task_need_notify() { :; }
registry_read() { printf '%s\n' '{"agents":{"olivia":{"type":"claude"}}}'; }
seed_task() { db "INSERT INTO tasks (ident, title, status, created_by) VALUES ('$1','t','todo','olivia');"; }
col() { db "SELECT COALESCE($2,'') FROM tasks WHERE ident='$1';"; }

# The real verb, as its own process. OA_SRC picks the source tree, so the
# mutants below run the very same wrapper against a mutated copy.
REALBIN="$TMP/realbin"; mkdir -p "$REALBIN"; : > "$TMP/enforce"
export AUDIT_LOG_T="$TMP/audit.log"; : > "$AUDIT_LOG_T"
cat > "$REALBIN/5dive" <<EOF2
#!/usr/bin/env bash
cd "$PWD"; for f in $LIBS; do source "\${OA_SRC:-src}/\$f"; done
STATE_DIR="$STATE_DIR"; TASKS_DIR="$TASKS_DIR"; TASKS_DB="$TASKS_DB"; CONNECTORS_DIR="$CONNECTORS_DIR"; AUDIT_LOG="$AUDIT_LOG_T"
export GATE_PROOF_ENFORCE="$TMP/enforce"
_gate_is_root() { return 0; }; _gate_caller_uid() { printf '0'; }
_gate_caller_cgroup() { printf '%s' "\$CG"; }
registry_read() { printf '%s\n' '{"agents":{"olivia":{"type":"claude"}}}'; }
task_need_notify() { :; }; _task_send_owner() { :; }
_task_answer_ping_unit_ok() { return 1; }
cmd_send() { :; }
_task_store_audit_log() { audit_log "\$@"; }
[[ "\${1:-}" == task ]] && shift
cmd_task "\$@"
EOF2
chmod +x "$REALBIN/5dive"
REPORTER=/system.slice/5dive-chat-report.service
AGENT_CG=/system.slice/system-5dive.slice/agent-felix.service

# answer_as <ident> <cgroup> [SUDO_UID] [--from value] — the reporter's own argv.
answer_as() {
  PATH="$REALBIN:$PATH" CG="$2" SUDO_UID="${3:-}" \
    5dive task answer "$1" --value=yes --human --from="${4:-app}" 2>&1
}
approval() { seed_task "$1"; cmd_task_need "$1" --from=olivia --type=approval --ask="Ship the new price page?" --recommend="approve" "${@:2}" >/dev/null 2>&1; }

: > "$FIVEDIVE_CHAT_ONLY_MARK"

echo '== the owner'"'"'s answer from 5dive.app closes the gate =='
approval DIVE-1
out=$(answer_as DIVE-1 "$REPORTER")
[[ -n "$(col DIVE-1 need_answered_at)" && "$(col DIVE-1 human_evidence)" == owner-app && "$(col DIVE-1 need_answered_by)" == human:* ]] \
  && ok_t "A1 an approval gate closes from the reporter as a human answer (evidence=owner-app)" \
  || bad_t "A1 approval not closed by the owner's app answer" "tier=$(col DIVE-1 tier) at=$(col DIVE-1 need_answered_at) ev=$(col DIVE-1 human_evidence) by=$(col DIVE-1 need_answered_by) out=$out"
grep -E 'task=DIVE-1[^0-9]' "$AUDIT_LOG_T" | grep 'owner_app=1' | grep 'evidence=owner-app' | grep 'enforce=on' >/dev/null \
  && ok_t "A2 the audit row names owner_app=1, evidence=owner-app, under enforce=on" \
  || bad_t "A2 audit" "$(grep -E 'task=DIVE-1[^0-9]' "$AUDIT_LOG_T" | tail -2)"

approval DIVE-2 --tier=2 --needs=human_tap
out=$(answer_as DIVE-2 "$REPORTER")
[[ "$(col DIVE-2 tier)" == 2 && -n "$(col DIVE-2 need_answered_at)" && "$(col DIVE-2 human_evidence)" == owner-app ]] \
  && ok_t "A3 a tier-2 approval passes the tier-2 floor too" \
  || bad_t "A3 tier-2 approval" "tier=$(col DIVE-2 tier) nonce=$([[ -n "$(col DIVE-2 human_nonce_hash)" ]] && echo yes || echo no) at=$(col DIVE-2 need_answered_at) ev=$(col DIVE-2 human_evidence) out=$out"

seed_task DIVE-3
cmd_task_need DIVE-3 --from=olivia --type=decision --ask="Which plan name do we use?" --options="Starter|Basic" --recommend="Starter" --tier=2 --needs=human_tap --rubber-stamp-ok="fixture: this case needs a real hard-human tier-2 gate to grade" >/dev/null 2>&1
out=$(PATH="$REALBIN:$PATH" CG="$REPORTER" SUDO_UID="" 5dive task answer DIVE-3 --value=Starter --human --from=app 2>&1)
[[ "$(col DIVE-3 tier)" == 2 && -n "$(col DIVE-3 need_answered_at)" && "$(col DIVE-3 human_evidence)" == owner-app ]] \
  && ok_t "A4 a tier-2 decision closes too, and records owner-app" \
  || bad_t "A4 tier-2 decision" "tier=$(col DIVE-3 tier) at=$(col DIVE-3 need_answered_at) ev=$(col DIVE-3 human_evidence) out=$out"

echo '== each arm below differs from A1 by one fact, and the gate stays open =='
seed_task DIVE-10
cmd_task_need DIVE-10 --from=olivia --type=secret --ask="Theo's key" --secret-key=THEO_KEY --connector=tools >/dev/null 2>&1
out=$(answer_as DIVE-10 "$REPORTER")
[[ -z "$(col DIVE-10 need_answered_at)" ]] \
  && ok_t "R1 a secret gate is refused (it keeps the owner pull, which proves the value landed)" \
  || bad_t "R1 a secret gate closed on an app answer" "ev=$(col DIVE-10 human_evidence) out=$out"

approval DIVE-11
out=$(answer_as DIVE-11 "$REPORTER" 1001)
[[ -z "$(col DIVE-11 need_answered_at)" ]] && ok_t "R2 a sudo caller (SUDO_UID set) is refused, even in the reporter's unit" \
  || bad_t "R2 a SUDO_UID caller closed the gate" "out=$out"

approval DIVE-12
out=$(answer_as DIVE-12 "$AGENT_CG")
[[ -z "$(col DIVE-12 need_answered_at)" ]] && ok_t "R3 an agent's unit is refused" \
  || bad_t "R3 an agent's unit closed the gate" "out=$out"

approval DIVE-13
rm -f "$FIVEDIVE_CHAT_ONLY_MARK"
out=$(answer_as DIVE-13 "$REPORTER")
[[ -z "$(col DIVE-13 need_answered_at)" ]] && ok_t "R4 a box not linked to 5dive.app chat is refused" \
  || bad_t "R4 closed on an unlinked box" "out=$out"
: > "$FIVEDIVE_CHAT_ONLY_MARK"

approval DIVE-14
out=$(answer_as DIVE-14 "$REPORTER" "" drop)
[[ -z "$(col DIVE-14 need_answered_at)" ]] && ok_t "R5 the reporter with --from=drop (not app) is refused on a non-secret gate" \
  || bad_t "R5 --from=drop closed an approval" "ev=$(col DIVE-14 human_evidence) out=$out"

# R6: answer-once already refuses a second answer upstream, so the predicate is
# graded on its own here: open gate admitted, then the SAME gate once answered.
pred() { ( _gate_is_root() { return 0; }; _gate_caller_cgroup() { printf '%s' "$REPORTER"; }
           SUDO_UID="" _gate_owner_answer_ok "$1" ); }
approval DIVE-15; id15=$(col DIVE-15 id)
pred "$id15"; r_open=$?
db "UPDATE tasks SET need_answered_at=datetime('now') WHERE id=${id15};"
pred "$id15"; r_done=$?
[[ $r_open -eq 0 && $r_done -ne 0 ]] && ok_t "R6 the predicate admits an open gate and refuses the same gate once answered" \
  || bad_t "R6 answered gate" "open=$r_open answered=$r_done"
if pred "$(col DIVE-1 id)"; then bad_t "R6b a gate the owner already answered (A1) is refused" ""
else ok_t "R6b a gate the owner already answered (A1) is refused"; fi
if pred 999999; then bad_t "R6c a row with no gate is refused" ""; else ok_t "R6c a row with no gate is refused"; fi

echo '== mutants: each arm above grades its property =='
mutant() { # <name> <old> <new> <file> — copy src, apply exactly one replacement
  local d="$TMP/mut-$1"; rm -rf "$d"; mkdir -p "$d"; cp -r src "$d/src"
  OLD="$2" NEW="$3" F="$d/src/$4" python3 - <<'PY' || return 1
import os, sys
p, old, new = os.environ["F"], os.environ["OLD"], os.environ["NEW"]
s = open(p).read()
if s.count(old) != 1:
    sys.stderr.write("mutation did not apply: %d occurrences\n" % s.count(old)); sys.exit(1)
open(p, "w").write(s.replace(old, new))
PY
  printf '%s' "$d/src"
}
if M=$(mutant M1 '  [[ "$cg" == "/system.slice/5dive-chat-report.service" ]] || return 1
  [[ "$id" =~ ^[0-9]+$ ]] || return 1' '  [[ "$id" =~ ^[0-9]+$ ]] || return 1' lib/tasks_db.sh); then
  approval DIVE-20
  out=$(OA_SRC="$M" answer_as DIVE-20 "$AGENT_CG")
  [[ -n "$(col DIVE-20 need_answered_at)" ]] && ok_t "M1 without the cgroup check an agent's unit closes the gate (R3 grades it)" \
    || bad_t "M1 mutant left R3's case open: R3 grades nothing" "out=$out"
else bad_t "M1 mutation applies to the current source" "anchor gone: this mutant graded NOTHING"; fi
if M=$(mutant M2 '_dl_ok || _op_ok || _oa_ok ))
    local _caller2' '_dl_ok || _op_ok ))
    local _caller2' task/answer.sh); then
  approval DIVE-21
  out=$(OA_SRC="$M" answer_as DIVE-21 "$REPORTER")
  [[ -z "$(col DIVE-21 need_answered_at)" ]] && ok_t "M2 without owner-app in the evidence sum the owner's answer is refused (A1 grades it)" \
    || bad_t "M2 mutant still closed the gate: A1 grades nothing" "ev=$(col DIVE-21 human_evidence) out=$out"
else bad_t "M2 mutation applies to the current source" "anchor gone: this mutant graded NOTHING"; fi
if M=$(mutant M3 '! _dl_ok && ! _op_ok && ! _oa_ok )); then' '! _dl_ok && ! _op_ok )); then' task/answer.sh); then
  approval DIVE-22 --tier=2 --needs=human_tap
  out=$(OA_SRC="$M" answer_as DIVE-22 "$REPORTER")
  [[ -z "$(col DIVE-22 need_answered_at)" ]] && ok_t "M3 without owner-app at the tier-2 floor a tier-2 approval is refused (A3 grades it)" \
    || bad_t "M3 mutant still closed the tier-2 gate: A3 grades nothing" "ev=$(col DIVE-22 human_evidence) out=$out"
else bad_t "M3 mutation applies to the current source" "anchor gone: this mutant graded NOTHING"; fi

echo
printf 'DIVE-10673 owner answer from 5dive.app: %d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
