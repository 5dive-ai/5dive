#!/usr/bin/env bash
# TIER: core
# DIVE-10001 — three read-only or human-facing calls that ended in a FALSE error.
#
#   1. `hire --help` / `fire --help` as a non-root seat -> "must run as root", rc 10.
#      Both arms took the registry lock (ensure_state -> require_root) before the
#      leaf's own help arm ran. verb_help_every_verb_unit.sh DENYs hire and fire,
#      so it never asked them. Fixed in main()'s hire) and fire) arms.
#   2. `memory get <missing slug>` -> the "exited 4 without reporting a reason ...
#      bug in the CLI" banner after the real "no atom" line: the wrapper returned
#      rc 4 without mark_reported. Fixed in cmd_memory.sh.
#   3. A `--type=secret` gate whose --ask names the provider page where the key is
#      made (https://openrouter.ai/keys) was refused as a jargon path. Fixed in
#      _gate_is_human_tap (src/task/need.sh).
#
# Each fix has a mutant (its line removed or neutered) that must go red here.
# Arms H and M run the BUILT bundle as a non-root uid (the EXIT-trap banner only
# exists in the bundle); arm S sources the task store like the other gate harnesses.
#
# Run: bash tests/false_error_trio_unit.sh   (no root needed, no network)
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.." || exit 1

TMP="$(mktemp -d /tmp/false-error-trio.XXXXXX)"
chmod 755 "$TMP"

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }
has()   { [[ "$1" == *"$2"* ]]; }

# ============ P. the bundle, its mutants, a non-root uid ==========================
BUNDLE="$TMP/5dive"
if ! BUILD_OUT="$BUNDLE" ./build.sh >"$TMP/build.log" 2>&1; then
  bad_t "P0: a bundle builds" "$(tail -3 "$TMP/build.log")"
  echo "-----"; printf 'PASS=%d FAIL=%d\n' "$PASS" "$FAIL"; exit 1
fi
ok_t "P0: a bundle builds"

HIRE_GUARD='      if _verb_help_wanted "$@"; then cmd_hire --help'
FIRE_GUARD='      if _verb_help_wanted "$@"; then _agent_verb_dispatch rm --help; exit $?; fi'
MEM_GUARD='  [ "$rc" -eq 0 ] || mark_reported'
for g in "$HIRE_GUARD" "$FIRE_GUARD" "$MEM_GUARD"; do
  n=$(grep -c -x -F "$g" "$BUNDLE")
  [[ "$n" == 1 ]] && ok_t "P1: the bundle holds the guard once: ${g#"${g%%[! ]*}"}" \
    || bad_t "P1: guard found $n times (want 1)" "$g"
done
# Help mutant: hire's guard neutered (`if false; then :` keeps the elif chain),
# fire's guard deleted. Memory mutant: the mark_reported line deleted.
MUT_HELP="$TMP/5dive-help-mutant"
awk -v h="$HIRE_GUARD" -v f="$FIRE_GUARD" \
  '$0==h { print "      if false; then :"; next } $0==f { next } { print }' "$BUNDLE" >"$MUT_HELP"
MUT_MEM="$TMP/5dive-memory-mutant"
grep -v -x -F "$MEM_GUARD" "$BUNDLE" >"$MUT_MEM"
chmod +x "$MUT_HELP" "$MUT_MEM"
d=$(diff "$BUNDLE" "$MUT_HELP" | grep -c '^[<>]')
[[ "$d" == 3 ]] && bash -n "$MUT_HELP" \
  && ok_t "P2: help mutant differs only on the two guards, and parses" \
  || bad_t "P2: help mutant diff lines $d (want 3) or does not parse" "$(bash -n "$MUT_HELP" 2>&1 | head -2)"
d=$(diff "$BUNDLE" "$MUT_MEM" | grep -c '^[<>]')
[[ "$d" == 1 ]] && bash -n "$MUT_MEM" \
  && ok_t "P2: memory mutant drops only the mark_reported line, and parses" \
  || bad_t "P2: memory mutant diff lines $d (want 1) or does not parse"

mkdir -p "$TMP/home" "$TMP/state" "$TMP/roots"; chmod 777 "$TMP/home" "$TMP/state"
AS=()
if (( EUID == 0 )); then
  if command -v setpriv >/dev/null 2>&1 && id nobody >/dev/null 2>&1; then
    AS=(setpriv --reuid="$(id -u nobody)" --regid="$(id -g nobody)" --clear-groups --)
  else
    bad_t "P3: a non-root uid to run as" "uid 0 and no setpriv/nobody"
  fi
fi
run() { local b="$1"; shift
  ( HOME="$TMP/home" STATE_DIR="$TMP/state" timeout 30 "${AS[@]}" "$b" "$@" ) </dev/null >"$TMP/out" 2>"$TMP/err"
  printf '%s' "$?"; }
out() { cat "$TMP/out"; }
err() { cat "$TMP/err"; }
ok_t "P3: the bundle runs as uid $( "${AS[@]}" id -u 2>/dev/null || id -u ) (not root)"

# ============ H. hire / fire --help as a non-root seat ============================
# "<args>|<needle>" — needle on stdout, rc 0, no `error:` anywhere.
H_CASES=(
  "hire --help|usage: 5dive hire <name>"
  "hire -h|usage: 5dive hire <name>"
  "hire bob --help|usage: 5dive hire <name>"
  "hire cto --from-market --help|5dive hire <role> --from-market"
  "fire --help|usage: 5dive agent rm <name>"
  "fire -h|usage: 5dive agent rm <name>"
  "fire bob --help|usage: 5dive agent rm <name>"
)
check_h() {   # <bundle> <label> → answered count in $TMP/answered
  local b="$1" label="$2" c args needle rc good answered=0
  for c in "${H_CASES[@]}"; do
    args="${c%%|*}"; needle="${c#*|}"
    # shellcheck disable=SC2086
    rc=$(run "$b" $args)
    good=1
    [[ "$rc" == 0 ]] || good=0
    has "$(out)" "$needle" || good=0
    has "$(err)$(out)" "error:" && good=0
    if [[ "$label" == fixed ]]; then
      (( good )) && ok_t "H1: 5dive $args -> rc 0, prints '$needle'" \
        || bad_t "H1: 5dive $args" "rc=$rc out=$(out | head -2) err=$(err | head -2)"
    fi
    (( good )) && answered=$((answered+1))
  done
  printf '%s' "$answered" >"$TMP/answered"
}
check_h "$BUNDLE" fixed
# Controls: a call that asks nothing still needs root, exactly as before.
for args in "hire bob" "fire bob"; do
  # shellcheck disable=SC2086
  rc=$(run "$BUNDLE" $args)
  [[ "$rc" != 0 ]] && has "$(err)" "must run as root" \
    && ok_t "H2 CONTROL: non-root 5dive $args is still refused for root (rc $rc)" \
    || bad_t "H2 CONTROL: 5dive $args" "rc=$rc err=$(err | head -2)"
done
rc=$(run "$BUNDLE" hire bob --title=--help)
[[ "$rc" != 0 ]] && has "$(err)" "must run as root" \
  && ok_t "H3 CONTROL: --title=--help is a VALUE, not a question (still the root path)" \
  || bad_t "H3 CONTROL: hire bob --title=--help" "rc=$rc err=$(err | head -2)"
check_h "$MUT_HELP" mutant
m=$(cat "$TMP/answered")
[[ "$m" == 0 ]] && ok_t "H4 MUTANT: guards removed, 0 of ${#H_CASES[@]} help cases answer (red on the base)" \
  || bad_t "H4 MUTANT: answered $m of ${#H_CASES[@]}" "arm H cannot tell the fix from the base"

# ============ M. memory get on a missing slug =====================================
cat >"$TMP/roots/reference_real_atom_abc.md" <<'EOF'
---
name: real-atom-abc
description: a fixture atom for the memory get arm
metadata:
  type: reference
---

fixture body
EOF
BANNER="without reporting a reason"
check_m() {   # <bundle> → sets M_MISS_OK (1 = one clean "no atom" line, rc 4, no banner)
  local b="$1" rc
  rc=$(run "$b" memory get no-such-atom-xyz --roots="$TMP/roots")
  M_RC=$rc; M_ALL="$(out)$(err)"
  M_MISS_OK=0
  [[ "$rc" == 4 ]] && has "$M_ALL" "no atom for 'no-such-atom-xyz'" && ! has "$M_ALL" "$BANNER" && M_MISS_OK=1
}
check_m "$BUNDLE"
(( M_MISS_OK )) && ok_t "M1: memory get <missing> -> the one 'no atom' line, rc 4, no banner" \
  || bad_t "M1: memory get <missing>" "rc=$M_RC out=$(printf '%s' "$M_ALL" | head -5)"
n=$(printf '%s' "$M_ALL" | grep -c "no atom for")
[[ "$n" == 1 ]] && ok_t "M2: the miss is reported exactly once" || bad_t "M2: 'no atom' lines: $n (want 1)"
rc=$(run "$BUNDLE" memory get real-atom-abc no-such-atom-xyz --roots="$TMP/roots")
[[ "$rc" == 0 ]] && has "$(out)" "fixture body" && ! has "$(out)$(err)" "$BANNER" \
  && ok_t "M3 CONTROL: a real + a missing slug stays rc 0 and prints the real body" \
  || bad_t "M3 CONTROL: mixed fetch" "rc=$rc out=$(out | head -3) err=$(err | head -3)"
rc=$(run "$BUNDLE" memory get real-atom-abc --roots="$TMP/roots")
[[ "$rc" == 0 ]] && ! has "$(err)" "no atom" \
  && ok_t "M4 CONTROL: a real slug alone is rc 0 with no miss line" \
  || bad_t "M4 CONTROL: real fetch" "rc=$rc err=$(err | head -3)"
check_m "$MUT_MEM"
(( ! M_MISS_OK )) && has "$M_ALL" "$BANNER" \
  && ok_t "M5 MUTANT: mark_reported removed, the banner is back (red on the base)" \
  || bad_t "M5 MUTANT: arm M cannot tell the fix from the base" "rc=$M_RC out=$(printf '%s' "$M_ALL" | tail -2)"

# ============ S. a secret gate may name the key page ==============================
SRC=src
# shellcheck disable=SC1090
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/agent_setup.sh lib/state.sh lib/audit.sh lib/registry.sh \
         lib/tasks_db.sh lib/actor.sh cmd_task.sh cmd_org.sh cmd_agent.sh \
         lib/broker.sh ; do
  # shellcheck source=/dev/null
  source "$SRC/$f"
done
. "$(dirname "${BASH_SOURCE[0]}")/lib/gate_seam.sh" \
  || printf 'gate seam: UNRESOLVED (tests/lib/gate_seam.sh not reachable)\n' >&2
STATE_DIR="$TMP/sstate"; TASKS_DIR="$STATE_DIR/tasks"; TASKS_DB="$TASKS_DIR/tasks.db"
JSON_MODE=1
mkdir -p "$TASKS_DIR"
set +e
tasks_db_init
_tasks_db_migrate
cmd_send()                  { return 0; }
_task_agent_channel()       { return 0; }
_task_send_owner()          { return 0; }
_task_gate_retire_buttons() { return 0; }
audit_log()                 { return 0; }
_task_store_audit_log()     { return 0; }
task_need_notify()          { return 0; }

N=0
seed() { db "INSERT INTO tasks (ident, title, priority, assignee, created_by, kind, status, body)
      VALUES ('$1', 'connect an AI key', 'medium', 'dev', 'main', 'standard', 'todo', 'plain row');"; }
RC=0; OUT=""
file_gate() { local id="$1"; shift; OUT=$( (cmd_task_need "$id" --from=dev "$@") 2>&1 ); RC=$?; }
gate_of()   { db "SELECT COALESCE(need_type,'') FROM tasks WHERE ident='$1';"; }

KEY_ASK="Paste a new OpenRouter key (https://openrouter.ai/keys → Create key)"
# A scheme-less "openrouter.ai/keys" is NOT covered: the DIVE-4329 strip matches
# whole URLs only, and widening it is a different control (out of this row's scope).
KEY_ASK_HTTP="Paste a new OpenRouter key (http://openrouter.ai/keys → Create key)"
PATH_ASK="Paste a new OpenRouter key so src/x.ts can read it"
s_arms() {   # <label> → S_OK count of the two link arms that filed
  local label="$1" id
  S_OK=0; S_JARGON=0
  for pair in "HTTPS|$KEY_ASK" "HTTP|$KEY_ASK_HTTP"; do
    N=$((N+1)); id="SEC-$N"; seed "$id"
    file_gate "$id" --type=secret --secret-key=FIXTURE_TOOL_API_KEY --connector=tools --ask="${pair#*|}"
    if [[ "$RC" == 0 && "$(gate_of "$id")" == secret ]]; then
      S_OK=$((S_OK+1))
      [[ $label == fixed ]] && ok_t "S1: a secret gate naming the key page files (${pair%%|*}: rc 0, gate=secret)"
    elif [[ $label == mutant ]]; then
      has "$OUT" "refusing this gate" && has "$OUT" "openrouter.ai/keys" && S_JARGON=$((S_JARGON+1))
    else
      bad_t "S1: secret gate with ${pair%%|*} key page" "rc=$RC gate=$(gate_of "$id") out=$(printf '%s' "$OUT" | head -3)"
    fi
  done
}
s_arms fixed
seed SEC-901
file_gate SEC-901 --type=secret --secret-key=FIXTURE_TOOL_API_KEY --connector=tools --ask="$PATH_ASK"
[[ "$RC" != 0 ]] && has "$OUT" "refusing this gate" && has "$OUT" "x.ts" \
  && ok_t "S2 CONTROL: a secret ask naming a repo path is still refused, and names it" \
  || bad_t "S2 CONTROL: path in a secret ask" "rc=$RC out=$(printf '%s' "$OUT" | head -3)"
seed SEC-902
file_gate SEC-902 --type=decision --options="Use OpenRouter|Use Anthropic" --recommend="Use OpenRouter" \
  --ask="Which AI provider should we use (see https://openrouter.ai/keys)?"
[[ "$RC" != 0 ]] && has "$OUT" "refusing this gate" && has "$OUT" "openrouter.ai/keys" \
  && ok_t "S3 CONTROL: a URL in a decision ask (not a person at a browser) is still refused" \
  || bad_t "S3 CONTROL: URL in a decision ask" "rc=$RC out=$(printf '%s' "$OUT" | head -3)"
# Mutant: redefine the shipped predicate from its own source minus the new line.
_mut_src=$(sed -n '/^_gate_is_human_tap() {/,/^}/p' "$SRC/task/need.sh")
_mut=$(printf '%s\n' "$_mut_src" | grep -v -x -F '  [[ "$type" == "secret" ]] && return 0')
if [[ "$_mut" != "$_mut_src" && $(( $(wc -l <<<"$_mut_src") - $(wc -l <<<"$_mut") )) == 1 ]]; then
  eval "$_mut"
  s_arms mutant
  [[ "$S_OK" == 0 && "$S_JARGON" == 2 ]] \
    && ok_t "S4 MUTANT: the secret line removed, both link asks are refused as jargon naming the link (red on the base)" \
    || bad_t "S4 MUTANT: $S_OK of 2 link asks filed, $S_JARGON refused as jargon" "arm S cannot tell the fix from the base: $(printf '%s' "$OUT" | head -2)"
else
  bad_t "S4 MUTANT: the secret line was not found once in _gate_is_human_tap"
fi

echo "-----"
printf 'PASS=%d FAIL=%d\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
