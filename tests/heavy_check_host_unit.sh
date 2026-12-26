#!/usr/bin/env bash
# DIVE-11748 — `task verify` and `task done` do not start, on a host the mod
# guard's heavy rules name, a command the guard would refuse if an agent typed it.
#
#   H  the helper: which host, which command, whose setting, unreadable rules
#   V  task verify        D  the stored check at the reviewer's close
#   M  mutation: each part cut out, its arm goes RED
#
# Every heavy command here is a STUB on PATH (or a two-line file) that only
# touches a marker, so the harness is safe on the very host the rule protects.
# The rules are a cut-down guard.json; the real file is graded against the same
# helper in 5dive-plugins (tests/devteam/deliver_heavy_host_unit.sh).
# Run: bash tests/heavy_check_host_unit.sh
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
. "$(dirname "${BASH_SOURCE[0]}")/lib/actor_seam.sh"
TMP="$(mktemp -d /tmp/heavy-host.XXXXXX)" || exit 1

for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/agent_setup.sh lib/state.sh lib/broker.sh lib/audit.sh lib/registry.sh \
         lib/disk.sh lib/verify_policy.sh lib/tasks_db.sh lib/actor.sh cmd_task.sh cmd_org.sh \
         cmd_project.sh; do
  # shellcheck source=/dev/null
  source "src/$f"
done
STATE_DIR="$TMP"; TASKS_DIR="$TMP/tasks"; TASKS_DB="$TASKS_DIR/tasks.db"; BOX_CONFIG="$TMP/box.json"
export HOME="$TMP/home"
JSON_MODE=1; mkdir -p "$TASKS_DIR" "$HOME/.claude" "$TMP/bin" "$TMP/work/tests"
printf '{"verify":"delivered-only"}\n' >"$BOX_CONFIG"
set +e
PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n       %s\n' "$1" "${2:-}"; }
cmd_send() { :; }
_task_send_owner() { :; }
agent_tier() { [[ "$1" == lead ]] && echo admin || echo standard; }
tasks_db_init >/dev/null 2>&1

RAN="$TMP/ran"
for b in npm npx; do printf '#!/bin/sh\necho "%s $*" >>"%s"\nexit 0\n' "$b" "$RAN" >"$TMP/bin/$b"; chmod +x "$TMP/bin/$b"; done
printf 'echo browser >>"%s"\n' "$RAN" >"$TMP/work/tests/browser_x_unit.sh"
export PATH="$TMP/bin:$PATH"
cd "$TMP/work" || exit 1

# The helper's two seams, replaced here and nowhere else.
HOST=box-one; RULES="$TMP/guard.json"; CI="unread"
_heavy_host() { printf '%s' "$HOST"; }
_heavy_rules_file() { printf '%s' "$RULES"; }
_heavy_ci_state() { printf '%s' "$CI"; }
cat >"$RULES" <<'EOF'
{"v":1,"policies":[
 {"id":"other","hosts":["^box-one$"],"checks":[{"id":"o","find":"harmless","say":"not a heavy rule"}]},
 {"id":"heavy-local","hosts":["^box-one$"],"unless_env":"ALLOW_HEAVY","checks":[
  {"id":"suite","find":"(?:^|[;&|\\n])\\s*npm\\s+test(?![^;&|\\n]*\\s(?!-)[^\\s;&|]*[A-Za-z])","unless_any":["\\bssh\\s"],"say":"a full test suite"},
  {"id":"build","find":"(?:^|[;&|\\n])\\s*npx\\s+next\\s+build","say":"an app build"},
  {"id":"inapp","find":"npm\\s+run\\s+build","require_all":["/the-app(?![\\w-])"],"say":"a build of the app"}]},
 {"id":"heavy-local-chrome","hosts":["^box-one$"],"checks":[{"id":"h","find":"tests/browser_\\w+\\.sh","say":"a browser harness"}]}]}
EOF
SUITE='npm test'; NAMED='npm test -- src/x.test.ts'; BUILD='npx next build'; BROWSER='bash tests/browser_x_unit.sh'
heavy() { _heavy_local_refusal "$@"; }

# ── H: the helper ───────────────────────────────────────────────────────────────
for c in "$SUITE" "$BUILD" "$BROWSER" "true && $SUITE" $'npm \\\n test'; do
  heavy "$c" && [[ -n "$_HEAVY_WHY" ]] && ok_t "H refused on the named host: ${c//$'\n'/ }" || bad_t "H refused: $c" "$_HEAVY_WHY"
done
for c in "$NAMED" "bash tests/pace_unit.sh" "harmless" "ssh ci '$SUITE'" ""; do
  heavy "$c" && bad_t "H runs: '$c'" "$_HEAVY_WHY" || ok_t "H not refused: '$c'"
done
heavy "npm run build" /srv/the-app && ! heavy "npm run build" /srv/else \
  && ok_t "H the directory the board runs it in counts, as a typed cd would" || bad_t "H directory" "$_HEAVY_WHY"
HOST=customer-1
heavy "$SUITE" && bad_t "H another host" "$_HEAVY_WHY" || ok_t "H any other host runs it as before"
HOST=box-one
ALLOW_HEAVY=1 heavy "$SUITE" && ok_t "H the opening setting on one command line opens nothing" || bad_t "H env on the line opened the rule"
printf '{"env":{"ALLOW_HEAVY":"1"}}' >"$HOME/.claude/settings.json"
heavy "$SUITE" && bad_t "H the seat's recorded setting" "$_HEAVY_WHY" || ok_t "H the seat's recorded setting opens its rule"
heavy "$BROWSER" && ok_t "H ...and no other rule" || bad_t "H setting opened a second rule"
rm -f "$HOME/.claude/settings.json"

GOOD="$RULES"; devteam_box_default() { [[ "$1" == heavy_local_host ]] && printf box-one; }
printf 'not json' >"$TMP/broken.json"
for RULES in "$TMP/absent.json" "$TMP/broken.json"; do
  n="${RULES##*/}"
  heavy "$SUITE" && heavy "$BROWSER" && heavy "$BUILD" && [[ "$_HEAVY_WHY" == *"could not be read"* ]] \
    && ok_t "H rules $n on the named host: suite, browser harness and build are not run, and it says why" || bad_t "H $n" "$_HEAVY_WHY"
  heavy "$NAMED" && bad_t "H $n: a named file" "$_HEAVY_WHY" || ok_t "H rules $n: a named test file still runs"
  HOST=customer-1
  heavy "$SUITE" && bad_t "H $n elsewhere" "$_HEAVY_WHY" || ok_t "H rules $n on any other host: runs as before"
  HOST=box-one
done
RULES="$GOOD"

# ── V: task verify ──────────────────────────────────────────────────────────────
add() { local who="$1"; shift; ( actor_seam_as "$who"; JSON_MODE=1 cmd_task_add "$@" 2>"$TMP"/adderr | jq -r '.data.ident // empty' ); }
as()  { local who="$1"; shift; ( actor_seam_as "$who"; "$@" ) >"$TMP"/out 2>"$TMP"/err; }
col() { db "SELECT COALESCE($2,'') FROM tasks WHERE ident=$(sqlq "$1");"; }
ran() { [[ -s "$RAN" ]]; }

n=0
for c in "$SUITE" "$BUILD" "$BROWSER"; do
  n=$((n+1)); : >"$RAN"
  T=$(add lead "verify row $n" --assignee=maker --priority=high --verify="$c")
  as lead cmd_task_verify "$T" --no-done; rc=$?
  (( rc != 0 )) && ! ran && [[ -z "$(col "$T" result)" && -z "$(col "$T" graded_verdict)" ]] && grep -q 'CI runs it' "$TMP"/err \
    && ok_t "V not started and nothing recorded: $c" \
    || bad_t "V $c" "rc=$rc ran=$(cat "$RAN") result=$(col "$T" result) err=$(head -c 300 "$TMP"/err)"
done
T=$(add lead "verify named" --assignee=maker --priority=high --verify="$NAMED"); : >"$RAN"
as lead cmd_task_verify "$T" --no-done; ran && [[ "$(col "$T" result)" == *"verify PASS"* ]] \
  && ok_t "V a named test file runs as before" || bad_t "V named" "$(head -c 300 "$TMP"/err)"
HOST=customer-1; T=$(add lead "verify elsewhere" --assignee=maker --priority=high --verify="$SUITE"); : >"$RAN"
as lead cmd_task_verify "$T" --no-done; ran && [[ "$(col "$T" result)" == *"verify PASS"* ]] \
  && ok_t "V another host runs the suite as before" || bad_t "V elsewhere" "$(head -c 300 "$TMP"/err)"
HOST=box-one

# ── D: the stored check at the reviewer's close ─────────────────────────────────
delivered() {  # <title> <check> -> T
  T=$(add lead "$1" --assignee=maker --priority=high --review=reviewer --verify="$2")
  as maker cmd_task_done "$T" --result="Made."; : >"$RAN"
}
for c in "$SUITE" "$BUILD" "$BROWSER"; do
  delivered "close green $c" "$c"; CI=green
  as reviewer cmd_task_done "$T" --result="Read it."
  ! ran && [[ "$(col "$T" status)" == done && "$(col "$T" result)" != *PASS* ]] && grep -q 'NOT run on this host' "$TMP"/err \
    && ok_t "D CI green: closes, not started, nothing reads PASS: $c" \
    || bad_t "D green $c" "status=$(col "$T" status) ran=$(cat "$RAN") err=$(head -c 300 "$TMP"/err)"
done
for CI in red:unit pending:unit; do
  delivered "close $CI" "$SUITE"; as reviewer cmd_task_done "$T" --result="Read it."
  ! ran && [[ "$(col "$T" status)" != done ]] && grep -q "${CI}" "$TMP"/err \
    && ok_t "D CI $CI: the close is held" || bad_t "D $CI" "status=$(col "$T" status) err=$(head -c 300 "$TMP"/err)"
done
CI="no pull request"; delivered "close unread" "$SUITE"; as reviewer cmd_task_done "$T" --result="Read it."
! ran && [[ "$(col "$T" status)" == done ]] && grep -q 'counts as no evidence' "$TMP"/err \
  && ok_t "D CI not readable: left to the reviewer, said out loud" || bad_t "D unread" "status=$(col "$T" status) err=$(head -c 300 "$TMP"/err)"
delivered "close named" "$NAMED"; as reviewer cmd_task_done "$T" --result="Read it."
ran && [[ "$(col "$T" status)" == done ]] && ok_t "D a named test file runs as before" || bad_t "D named" "$(head -c 300 "$TMP"/err)"
HOST=customer-1; delivered "close elsewhere" "$SUITE"; as reviewer cmd_task_done "$T" --result="Read it."
ran && [[ "$(col "$T" status)" == done ]] && ok_t "D another host runs the suite as before" || bad_t "D elsewhere" "$(head -c 300 "$TMP"/err)"
HOST=box-one

# ── M: mutation ─────────────────────────────────────────────────────────────────
mutate() {  # <fn> <sed expr>: redefine fn without the line; 1 if nothing changed
  local b c; b=$(declare -f "$1"); c=$(sed "$2" <<<"$b")
  [[ "$c" != "$b" ]] || { bad_t "MUTANT $1 did not apply"; return 1; }
  eval "$c"
}
O=$(declare -f cmd_task_verify)
if mutate cmd_task_verify 's/_heavy_local_refusal "\$cmd"/false/'; then
  T=$(add lead "mutant verify" --assignee=maker --priority=high --verify="$SUITE"); : >"$RAN"
  as lead cmd_task_verify "$T" --no-done; ran && ok_t "M verify without its check starts the suite" || bad_t "M verify stayed green"
fi; eval "$O"
O=$(declare -f _task_stored_check_at_close)
if mutate _task_stored_check_at_close 's/_heavy_local_refusal "\$cmd"/false/'; then
  CI=green; delivered "mutant close" "$SUITE"; as reviewer cmd_task_done "$T" --result="Read it."
  ran && ok_t "M the close without its check starts the suite" || bad_t "M close stayed green"
fi; eval "$O"
O=$(declare -f _heavy_local_refusal)
if mutate _heavy_local_refusal 's/fb=\$(devteam_box_default heavy_local_host)/fb=/'; then
  RULES="$TMP/absent.json"; heavy "$SUITE" && bad_t "M unreadable rules stayed green" || ok_t "M without the fallback, unreadable rules let the suite run"
  RULES="$GOOD"
fi; eval "$O"
O="$_HEAVY_JQ"; _HEAVY_JQ="${_HEAVY_JQ/map(select(any(.hosts\[\]?; . as \$re | \$host | test(\$re))))/.}"
if [[ "$_HEAVY_JQ" == "$O" ]]; then bad_t "MUTANT host filter did not apply"; else
  HOST=customer-1; heavy "$SUITE" && ok_t "M without the host filter another host is refused" || bad_t "M host filter stayed green"; HOST=box-one
fi; _HEAVY_JQ="$O"

printf 'PASS=%s FAIL=%s\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
