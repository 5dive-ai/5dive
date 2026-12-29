#!/usr/bin/env bash
# DIVE-11187 — a command the caller supplied runs with the caller's own rights.
#
#   O1-O2  the helper: outside the board group it just runs; inside it goes
#          through the one sudo rule; when that is refused the command does not
#          run at all (126).
#   O3     every place that starts a caller-supplied command goes through it.
#   O4     git (and gh) started by a board verb do too.
#   O5     a stored check never gets rights its author lacks.
#   O6     LINT: a new `bash -c "$var"` in src/ that skips the helper fails here.
#   O7     the daily-cap files are root's to write.
#   O8     root started through sudo: git and gh do not see SUDO_UID, everything
#          else still does, and a new `timeout N git` that would is a LINT failure.
# The same call sites through the REAL hop, as a real seat, are the R arm of
# tests/board_cli_only_writer_unit.sh (root, disposable machine).
#
# Run: bash tests/own_rights_unit.sh   (no root, no network)
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; [[ -n "${TMP:-}" ]] && rm -rf "${TMP:?}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
. "$(dirname "${BASH_SOURCE[0]}")/lib/actor_seam.sh"
TMP="$(mktemp -d /tmp/own-rights.XXXXXX)" || exit 1

for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/agent_setup.sh lib/state.sh lib/broker.sh lib/audit.sh lib/registry.sh \
         lib/disk.sh lib/verify_policy.sh lib/tasks_db.sh lib/actor.sh lib/reflex.sh lib/limit_alerts.sh lib/box_token.sh \
         cmd_task.sh cmd_org.sh cmd_project.sh cmd_objective.sh cmd_reflex.sh cmd_reflex_login_marker.sh cmd_usage.sh; do
  # shellcheck source=/dev/null
  source "src/$f"
done
STATE_DIR="$TMP"; TASKS_DIR="$TMP/tasks"; TASKS_DB="$TASKS_DIR/tasks.db"; BOX_CONFIG="$TMP/box.json"
REGISTRY="$TMP/agents.json"
JSON_MODE=1; mkdir -p "$TASKS_DIR"
set +e
PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n       %s\n' "$1" "${2:-}"; }
cmd_send() { :; }
_task_send_owner() { :; }
tasks_db_init >/dev/null 2>&1

# This process "holds" the board group: the group file names a gid it really has.
IN="$TMP/group-in"; OUT="$TMP/group-out"
printf '5dive-board:x:%s:\n' "${GROUPS[0]}" >"$IN"; printf '5dive-board:x:999999:\n' >"$OUT"
_BOARD_EUID=1000
# sudo, recorded: OWN=1 marks what ran through the rule. SUDO_OK=0 = no such rule.
SUDO_LOG="$TMP/sudo.log"; SUDO_OK=1
sudo() {
  [[ "$*" == "-n -g claude -- $FIVEDIVE_OWN_RIGHTS_PATH -c "* ]] || { echo "unexpected sudo: $*" >>"$SUDO_LOG"; return 1; }
  (( SUDO_OK )) || return 1
  shift 5; echo x >>"$SUDO_LOG"
  OWN=1 bash "$@"
}
W='printf %s "${OWN:-0}"'

_BOARD_GROUP_FILE="$OUT"
[[ "$(_own_rights_run bash -c "$W")" == 0 && ! -s "$SUDO_LOG" ]] \
  && ok_t "O1 outside the board group the command just runs" || bad_t "O1 outside the group" "$(cat "$SUDO_LOG" 2>/dev/null)"
_BOARD_GROUP_FILE="$IN"
r=$(printf hi | _own_rights_run bash -c 'read -r x; printf "%s:%s" "$x" "${OWN:-0}"; exit 7'); rc=$?
[[ "$r" == hi:1 && $rc -eq 7 ]] \
  && ok_t "O1 inside it: through the rule, stdin and exit status intact" || bad_t "O1 inside the group" "[$r] rc=$rc"
printf '5dive-board:x:%s:x,%s,y\n' "${GROUPS[0]}" "$(command id -un)" >"$TMP/group-member"
[[ "$(_BOARD_GROUP_FILE="$TMP/group-member"; _own_rights_run bash -c "$W")" == 0 ]] \
  && ok_t "O1 a real member of the group keeps its own groups" || bad_t "O1 real member"
SUDO_OK=0
e=$(_own_rights_run touch "$TMP/ran" 2>&1); rc=$?
[[ $rc -eq 126 && ! -e "$TMP/ran" && "$e" == *"5dive task init"* ]] \
  && ok_t "O2 the rule is missing: 126, the command never ran, and the fix is named" || bad_t "O2 not fail-closed" "rc=$rc [$e]"
SUDO_OK=1

# ── O3 every call site ───────────────────────────────────────────────────────
add()  { local who="$1"; shift; ( actor_seam_as "$who"; cmd_task_add "$@" 2>"$TMP/adderr" | jq -r '.data.ident // empty' ); }
as()   { local who="$1"; shift; ( actor_seam_as "$who"; "$@" ) >"$TMP/out" 2>"$TMP/err"; }
col()  { db "SELECT COALESCE($2,'') FROM tasks WHERE ident=$(sqlq "$1");"; }
# Each site's command writes 1 here when it ran through the helper, 0 when not.
WFILE="$TMP/w"; WF="$W >'$WFILE'"
fresh() { : >"$WFILE"; }
site() {
  [[ "$(<"$WFILE")" == 1 ]] && ok_t "O3 $1" || bad_t "O3 $1" "wrote [$(<"$WFILE")] $(head -c 300 "$TMP/err" 2>/dev/null)"
  fresh
}
fresh
printf '{"verify":"delivered-only"}\n' >"$BOX_CONFIG"
T=$(add maker "own rights verify" --assignee=maker --priority=high)
as maker cmd_task_verify "$T" --no-done --cmd="$WF";              site "task verify --cmd"
as maker cmd_task_verify "$T" --no-done --timeout=20 --cmd="$WF"; site "task verify --cmd --timeout"
T=$(add reviewer "own rights close" --assignee=maker --priority=high --review=reviewer --verify="$WF")
as maker cmd_task_done "$T" --result="Report."
as reviewer cmd_task_done "$T" --result="ok";                     site "the stored check at close"
( FIVEDIVE_LOOP_IMPROVE_AI="$WF"; _loop_improve_ai </dev/null );  site "loop improve's model command"
( _gate_is_root() { return 1; }; _objective_metric_exec "$WF" maker ); site "an objective's metric"
( _loop_seat_user() { command id -un; }; _loop_outcome_exec maker "$WF" ); site "a loop's outcome command"
_reflex_run_backend "$WF" /dev/null 20;                           site "a reflex backend"
T=$(add maker "own rights probe" --assignee=maker --priority=high)
as maker cmd_task_need "$T" --type=access --ask="May I read the shared folder?" --probe="$WF; false"
site "an access gate's --probe"

# ── O4 git ───────────────────────────────────────────────────────────────────
( _board_neutralise_seat_config; : >"$SUDO_LOG"; git --version >/dev/null; [[ -s "$SUDO_LOG" ]] ) \
  && ok_t "O4 in the board group git runs with the seat's own rights" || bad_t "O4 git skipped the helper"
( _BOARD_GROUP_FILE="$OUT"; _board_neutralise_seat_config; ! declare -F git >/dev/null ) \
  && ok_t "O4 outside it git is untouched" || bad_t "O4 git wrapped outside the group"

# ── O5 whose check is it ─────────────────────────────────────────────────────
agent_tier() { case "$1" in lead) echo admin ;; *) echo standard ;; esac; }
ran() { [[ -s "$WFILE" ]]; }
closes() {  # <author> <extra done args...>: sets S to the row's status and T
  local a="$1"; shift
  fresh
  T=$(add "$a" "check by $a" --assignee=maker --priority=high --review=reviewer --verify="$WF")
  as maker cmd_task_done "$T" --result="Report."
  as reviewer cmd_task_done "$T" --result="ok" "$@"
  S=$(col "$T" status)
}
closes lead
[[ "$S" == done ]] && ran && ok_t "O5 an admin seat's check runs at the reviewer's close" \
  || bad_t "O5 admin author" "status=$S $(head -c 300 "$TMP/err")"
closes maker
[[ "$S" != done ]] && ! ran && grep -q -- '--check-cmd=' "$TMP/err" \
  && ok_t "O5 another standard seat's check is NOT run as the reviewer; the refusal names the way on" \
  || bad_t "O5 borrowed closer" "status=$S $(head -c 300 "$TMP/err")"
as reviewer cmd_task_verify "$T" --no-done
! ran && grep -q -- '--cmd=' "$TMP/err" \
  && ok_t "O5 task verify without --cmd holds to the same rule" || bad_t "O5 task verify ran it" "$(head -c 300 "$TMP/err")"
closes maker --check-cmd="$WF"
[[ "$S" == done ]] && ran \
  && ok_t "O5 the reviewer who passes the exact command closes" || bad_t "O5 --check-cmd" "status=$S $(head -c 300 "$TMP/err")"
closes maker --check-cmd=true
[[ "$S" != done ]] && ! ran \
  && ok_t "O5 a different command does not stand in for it" || bad_t "O5 other --check-cmd" "status=$S"
fresh
T=$(add lead "check changed later" --assignee=maker --priority=high --verify=true)
db "UPDATE tasks SET verify_command=$(sqlq "$WF") WHERE ident=$(sqlq "$T");"
as reviewer cmd_task_verify "$T" --no-done
[[ "$(col "$T" verify_command_by)" == '?' ]] && ! ran \
  && ok_t "O5 a check changed after filing does not keep the filer's standing" || bad_t "O5 changed check" "by=$(col "$T" verify_command_by)"
T=$(add maker "root runner" --assignee=maker --priority=high --verify=true)
( _gate_is_root() { return 0; }; _loop_seat_user() { echo "agent-$1"; }
  _task_stored_check_runner "$(col "$T" id)"
  [[ "${_TASK_CHECK_RUNNER[*]}" == "_task_run_as_seat agent-maker" && -z "$_TASK_CHECK_REFUSE" ]] ) \
  && ok_t "O5 as root, a standard seat's check runs as that seat" || bad_t "O5 root runner"

# ── O6 lint ──────────────────────────────────────────────────────────────────
# A shell started on a VARIABLE is a command from outside the source. Each line
# must name the helper or the author runner, or switch to a user on the line.
# The LINT_OK texts are the lines that run the CLI's own script, or already sit
# behind a user switch on the line above.
LINT_OK="$TMP/lint-ok"
cat >"$LINT_OK" <<'LINT'
    sh -c "$script" _ "$f" "$pat"
         -- /bin/bash -c "$wrap" _ "$log"
raw=$(sh -c "$script" _ "$root"
roll=$(sh -c "$script" _ "$croot"
      bash -c "$cmd" )
${runner[@]+"${runner[@]}"} bash -c "$setup_cmd"
    timeout 5 bash -lc "$q --version
    exec="/bin/sh -c $(_pack_app_exec_quote
            bash -c "$(declare -f _guard_timer_read); _guard_timer_read --user" 2>/dev/null
LINT
lint() {  # <file...> -> offending lines
  grep -nHE '(^|[^[:alnum:]_-])(ba|da)?sh -l?c +"?\$' "$@" | grep -vE '^[^:]+:[0-9]+: *#' \
    | grep -vE '_own_rights_(run|or_direct|write)|"\$\{(as_author|runner|_dist_run)\[@\]\}"|sudo (-n )?-u|runuser -u|_rights_as ' \
    | grep -vF -f "$LINT_OK"
}
mapfile -t SRCS < <(find src -name '*.sh')
bad=$(lint "${SRCS[@]}")
[[ -z "$bad" ]] && ok_t "O6 no caller-supplied command skips the helper" || bad_t "O6 use _own_rights_run (src/lib/board_hop.sh)" "$bad"
# ── O8 root started through sudo ─────────────────────────────────────────────
mkdir -p "$TMP/o8"; for x in git gh; do printf '#!/bin/sh\necho "SUDO_UID=${SUDO_UID-none} $*"\n' >"$TMP/o8/$x"; chmod +x "$TMP/o8/$x"; done
# The shipped check is $EUID, which a harness cannot set: the copy graded here reads _BOARD_EUID.
o8_fn="$(declare -f _root_neutralise_caller_repo)"; [[ "$o8_fn" == *'$EUID -eq 0'* ]] || bad_t "O8 the root check moved: these arms grade nothing"
o8() { ( eval "${o8_fn/\$EUID/\$_BOARD_EUID}"; unset -f sudo git gh; PATH="$TMP/o8:$PATH"; export SUDO_UID="$2"; _BOARD_EUID="$1"; _root_neutralise_caller_repo; shift 2; "$@" ); }
got="$(o8 0 1234 git status -s; o8 0 1234 gh pr view)"
[[ "$got" == $'SUDO_UID=none status -s\nSUDO_UID=none pr view' ]] \
  && ok_t "O8 root's git and gh do not see who called sudo" || bad_t "O8 root's git or gh still sees SUDO_UID" "$got"
got="$(o8 0 1234 bash -c 'echo "$SUDO_UID"')"
[[ "$got" == 1234 ]] && ok_t "O8 anything else root starts still does" || bad_t "O8 SUDO_UID was lost for everything" "$got"
got="$(o8 1000 1234 git status; o8 0 0 git status)"
[[ "$got" == $'SUDO_UID=1234 status\nSUDO_UID=0 status' ]] \
  && ok_t "O8 below root, and for root itself, nothing changes" || bad_t "O8 wrapped where it should not" "$got"
awk '/^if \[\[ "\$\{BASH_SOURCE\[0\]-\}" == "\$0" \]\]; then/{t=1} t&&/_root_neutralise_caller_repo/{f=1} END{exit !f}' src/lib/board_hop.sh \
  && ok_t "O8 every run of the CLI sets it, before any verb" || bad_t "O8 the top level never calls it"
# A line root can reach. _disk_as and the skill installers' scripts run as the agent.
# A command continued with a trailing backslash is read as one line, under its first line's number.
o8_lint() { find "$1" -name '*.sh' -print0 | xargs -0 awk '
  FNR==1 { buf="" }
  buf=="" { if ($0 ~ /^[[:space:]]*#/) next; at=FNR }
  { l=$0; if (sub(/\\$/,"",l)) { buf=buf l " "; next } l=buf l; buf="" }
  l ~ /_disk_as|https:\/\/github\.com\/\$SOURCE\.git/ { next }
  { t=l; gsub(/timeout [^#|;&]*env -u SUDO_UID (git|gh) /,"",t); if (t ~ /timeout [^#|;&]*[ \/"](git|gh) /) print FILENAME ":" at ":" l }'; }
got="$(o8_lint src)"
[[ -z "$got" ]] && ok_t "O8 LINT: no \`timeout N git\` that keeps SUDO_UID" || bad_t "O8 LINT: write \`timeout N env -u SUDO_UID git\`" "$got"
o8_new() { rm -rf "$TMP/o8/src"; mkdir -p "$TMP/o8/src"; printf "$1" >"$TMP/o8/src/new.sh"; o8_lint "$TMP/o8/src"; }
[[ -n "$(o8_new '  x=$(timeout 5 git ls-remote "$u")\n')" ]] && ok_t "O8 LINT: a new one is caught" || bad_t "O8 LINT: a new one gets past"
got="$(o8_new 'x\n  A=0 timeout "${T:-10}" \\\\\n     git -C "$d" fetch\n')"
[[ "$got" == *new.sh:2:* ]] && ok_t "O8 LINT: …and one continued on the next line" || bad_t "O8 LINT: a continued one gets past" "$got"
got="$(o8_new '  timeout 5 env -u SUDO_UID git a && timeout 5 \\\\\n  git b\n')"
[[ -n "$got" ]] && ok_t "O8 LINT: …and one beside a call that is written right" || bad_t "O8 LINT: a right call hides a wrong one"
got="$(o8_new '  timeout 5 \\\\\n   env -u SUDO_UID git a\n  # timeout 5 git b\n')"
[[ -z "$got" ]] && ok_t "O8 LINT: a right one and a comment are left alone" || bad_t "O8 LINT: flagged a right one" "$got"

printf 'x() {\n  out=$(timeout 5 bash -c "$cmd" 2>&1)\n}\n' >"$TMP/new.sh"
[[ -n "$(lint "$TMP/new.sh")" ]] && ok_t "O6 the lint catches a new one" || bad_t "O6 the lint is blind"

# ── O7 caps ──────────────────────────────────────────────────────────────────
USAGE_BUDGETS_FILE="$TMP/b.json"; LIMIT_ALERTS_FILE="$TMP/l.json"
( umask 0; echo '{}' >"$USAGE_BUDGETS_FILE"; echo '{}' >"$LIMIT_ALERTS_FILE" )   # what an older CLI left
usage_budget_save '{"a":1}'; _la_save '{"settings":{}}'; usage_private_write "$TMP/s.json" '{}'
m=$(stat -c %a "$USAGE_BUDGETS_FILE" "$LIMIT_ALERTS_FILE" "$TMP/s.json" | tr '\n' ' ')
[[ "$m" == "640 640 640 " && "$(<"$USAGE_BUDGETS_FILE")" == '{"a":1}' ]] \
  && ok_t "O7 caps, cap state and limit alerts are written 0640, over a looser old file too" || bad_t "O7 cap modes" "$m"

echo "pass=$PASS fail=$FAIL"
(( FAIL == 0 ))
