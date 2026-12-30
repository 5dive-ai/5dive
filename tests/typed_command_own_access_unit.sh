#!/usr/bin/env bash
# DIVE-12083 — what you type after `sudo 5dive` runs, or is written, with your own
# access.
#
#   H1-H8  the helpers: who the caller is, what a dropped command gets, and what
#          happens when root itself started 5dive.
#   K1-K13 every kind of typed command, driven through its own code as if 5dive
#          were root: it runs as the caller, or, with nobody behind it, not at all.
#   S1-S6  a stored check: whose account it runs as when 5dive is root.
#   W1-W7  every export writes with the caller's access.
#   L1     LINT: no export writes to a caller's path past the helper.
#   R1-R5  the same on a real root (CI, or FIVE_ROOT_ARMS=1 on a throwaway server).
#
# Run: bash tests/typed_command_own_access_unit.sh   (no root, no network)
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; [[ -n "${TMP:-}" ]] && rm -rf "${TMP:?}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."; ROOT="$PWD"
. tests/lib/actor_seam.sh
TMP="$(mktemp -d /tmp/typed-own.XXXXXX)" || exit 1

SRCS=(header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/agent_setup.sh lib/state.sh lib/broker.sh lib/audit.sh lib/registry.sh \
         lib/disk.sh lib/verify_policy.sh lib/tasks_db.sh lib/actor.sh lib/reflex.sh lib/limit_alerts.sh lib/box_token.sh \
         cmd_task.sh cmd_org.sh cmd_project.sh cmd_objective.sh cmd_reflex.sh cmd_reflex_login_marker.sh cmd_usage.sh \
         cmd_constitution.sh cmd_memory.sh cmd_bug.sh cmd_compose.sh)
for f in "${SRCS[@]}"; do
  # shellcheck source=/dev/null
  source "src/$f"
done
STATE_DIR="$TMP/state"; TASKS_DIR="$STATE_DIR/tasks"; TASKS_DB="$TASKS_DIR/tasks.db"; BOX_CONFIG="$STATE_DIR/box.json"
REGISTRY="$STATE_DIR/agents.json"; AUDIT_LOG=""
JSON_MODE=1; mkdir -p "$TASKS_DIR" "$TMP/bin"
set +e
PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n       %s\n' "$1" "${2:-}"; }
cmd_send() { :; }
_task_send_owner() { :; }
tasks_db_init >/dev/null 2>&1

ME=$(id -un); MYUID=$(id -u)
# The drop, recorded: this runuser notes who it was asked for, marks what it starts
# (OWN=1) and runs it.
runuser() { printf '%s\n' "$2" >>"$TMP/drops"; shift 3; OWN=1 "$@"; }
# at_root <SUDO_UID> <SUDO_USER> <cmd...>: as if 5dive were root, started by that account
at_root() {
  local u="$1" n="$2"; shift 2; : >"$TMP/drops"
  ( _gate_is_root() { return 0; }; _own_rights_at_root() { return 0; }; SUDO_UID="$u"; SUDO_USER="$n"; "$@" ) >"$TMP/out" 2>"$TMP/err" </dev/null; RC=$?
  OUT=$(cat "$TMP/out"); ERR=$(cat "$TMP/err"); DROPS=$(sort -u "$TMP/drops")
}
mine()   { at_root "$MYUID" "$ME" "$@"; }
nobody() { at_root "" "" "$@"; }

# ── H the helpers ────────────────────────────────────────────────────────────
who() { ( _gate_is_root() { return 0; }; _own_rights_at_root() { return 0; }; SUDO_UID="$1" SUDO_USER="$2"; _sudo_caller 2>/dev/null ) || echo none; }
[[ "$(who "$MYUID" "$ME")" == "$ME" ]] && ok_t "H1 sudo's stamp names the caller" || bad_t "H1 caller"
[[ "$(who "" "") $(who 0 root) $(who "$MYUID" other) $(who '1;id' "$ME")" == "none none none none" ]] \
  && ok_t "H2 no stamp, root, a name that does not match or a bad number: nobody" || bad_t "H2 nobody"
( SUDO_UID="$MYUID" SUDO_USER="$ME"; _sudo_caller >/dev/null 2>&1 ) && bad_t "H2b the stamp was believed below root" || ok_t "H2b below root the stamp names nobody"
mine _own_rights_run bash -c 'printf "%s" "${OWN:-0}"; exit 7'
[[ "$OUT" == 1 && $RC -eq 7 && "$DROPS" == "$ME" ]] && ok_t "H3 typed text runs as the caller, exit status intact" || bad_t "H3 drop" "[$OUT] rc=$RC drops=$DROPS $ERR"
nobody _own_rights_run touch "$TMP/ran"
[[ $RC -eq 126 && ! -e "$TMP/ran" && -z "$DROPS" ]] && ok_t "H4 nobody behind it: not run" || bad_t "H4 ran" "rc=$RC"
envcheck() { export ROOT_ONLY=secret GIVEN=yes; exec 9</dev/null; _OWN_RIGHTS_PASS=GIVEN
  _own_rights_run bash -c 'printf "%s %s %s %s " "${ROOT_ONLY:-none}" "${GIVEN:-none}" "$HOME" "$USER"; [[ -e /proc/self/fd/9 ]] && echo open || echo closed'; }
mine envcheck
[[ "$OUT" == "none yes $(getent passwd "$ME" | cut -d: -f6) $ME closed" ]] \
  && ok_t "H5 it gets the caller's home, the one variable given to it, and none of root's environment or open files" || bad_t "H5 env" "$OUT $ERR"
nobody _own_rights_or_direct bash -c 'printf "%s" "${OWN:-0}"'; a="$OUT"
mine _own_rights_or_direct bash -c 'printf "%s" "${OWN:-0}"'
[[ "$a$OUT" == 01 ]] && ok_t "H6 text that was not typed: root itself runs it, a caller's runs as the caller" || bad_t "H6" "$a$OUT"
[[ "$(_own_rights_run bash -c 'printf "%s" "${OWN:-0}"')" == 0 ]] && ok_t "H7 without sudo nothing changes" || bad_t "H7"
staged() { _OWN_STAGE_OUT="$TMP/staged"; echo a | _own_rights_write "$TMP/staged"; echo b | _own_rights_write "$TMP/other"; }
mine staged
[[ "$(<"$TMP/staged")$(<"$TMP/other")" == ab && "$(wc -l <"$TMP/drops")" == 1 ]] \
  && ok_t "H8 only the one path 5dive chose itself is written without the drop" || bad_t "H8 stage" "$(cat "$TMP/drops") $ERR"

# ── K typed commands ─────────────────────────────────────────────────────────
add() { local who="$1"; shift; ( actor_seam_as "$who"; cmd_task_add "$@" 2>/dev/null | jq -r '.data.ident // empty' ); }
# The seat seam blanks sudo's stamp, so put it back: the board sees the seat, the drop the caller.
# The seat has the caller's number, so root's reading of the stamp finds the same seat.
seat() { local who="$1" u="$SUDO_UID" n="$SUDO_USER" _ACTOR_SEAM_UID="$MYUID"; shift; actor_seam_as "$who"; SUDO_UID="$u" SUDO_USER="$n"; "$@"; }
W="$TMP/w"; CMD="printf %s \"\${OWN:-0}\" >'$W'"
kind() {  # <label> <cmd...>: as the caller it runs dropped; with nobody behind it, it does not run
  local l="$1"; shift
  : >"$W"; mine "$@"; local got; got=$(<"$W")
  : >"$W"; nobody "$@"
  [[ "$got" == 1 && ! -s "$W" ]] && ok_t "$l" || bad_t "$l" "caller=[$got] nobody=[$(<"$W")] rc=$RC $(head -c 300 "$TMP/err")"
}
printf '{"verify":"delivered-only"}\n' >"$BOX_CONFIG"
T=$(add maker "typed check" --assignee=maker --priority=high)
kind "K1 task verify --cmd" seat maker cmd_task_verify "$T" --no-done --cmd="$CMD"
[[ $RC -eq $E_PERMISSION && "$ERR$OUT" == *"--cmd runs with the access"* && -z "$(db "SELECT COALESCE(result,'') FROM tasks WHERE ident=$(sqlq "$T") AND result LIKE '%FAIL%';")" ]] \
  && ok_t "K2 and that refusal says why and records no verdict" || bad_t "K2 refusal" "rc=$RC $ERR $OUT"
T=$(add maker "typed probe" --assignee=maker --priority=high)
kind "K3 task need --probe" seat maker cmd_task_need "$T" --type=access --ask="May I read the shared folder?" --probe="$CMD"
[[ "$(db "SELECT COALESCE(need_type,'') FROM tasks WHERE ident=$(sqlq "$T");")" == "" ]] \
  && ok_t "K4 a probe that did not run files no gate" || bad_t "K4 gate filed"
closing() { T=$(add other "typed close" --assignee=maker --priority=high --review=reviewer --verify="$CMD")
  ( actor_seam_as maker; cmd_task_done "$T" --result="Report." ) >/dev/null 2>&1; seat reviewer cmd_task_done "$T" --result=ok --check-cmd="$CMD"; }
kind "K5 task done --check-cmd" closing
# The replay reads the board for its cases; the step under it is what starts the backend.
grep -q '_own_rights_need "--backend"' src/cmd_reflex.sh && kind "K6 reflex --backend" _reflex_run_backend "$CMD" /dev/null 20 || bad_t "K6 no refusal before the replay"
kind "K7 reflex login-marker --backend" _reflex_lm_decide "$CMD" 20 "" '{"options":["none"]}'
( FIVEDIVE_LOOP_IMPROVE_AI="$CMD"; export FIVEDIVE_LOOP_IMPROVE_AI; : >"$W"; mine _loop_improve_ai; [[ "$(<"$W")" == 1 ]] ) \
  && ok_t "K8 loop improve's model command runs as the caller" || bad_t "K8 improve" "[$(<"$W")]"
rootseat() { _loop_seat_user() { command id -un; }; _loop_outcome_exec x "$CMD"; }
kind "K9 a loop's outcome command" rootseat

# The distiller, over one finished session in a throwaway home.
export HOME="$TMP/home"; P="$HOME/.claude/projects/-w"; mkdir -p "$P/memory"
for i in 1 2 3 4 5 6; do jq -cn --arg t "a line of talk number $i, long enough to read" '{type:"user",message:{role:"user",content:$t}}'; done >"$P/s1.jsonl"
touch -d '2 hours ago' "$P/s1.jsonl"
# DIVE-12087: through sudo the command starts itself again as the caller, whose home this is.
printf 'cd %q\nfor f in' "$ROOT" >"$TMP/self"; printf ' %q' "${SRCS[@]}" >>"$TMP/self"
printf '%s\n' '; do . "src/$f"; done; set +e; AUDIT_LOG=""; [[ "$1" == memory ]] && shift && cmd_memory "${@/#--json/--force}"' >>"$TMP/self"
_memory_self() { printf '%s' "$TMP/self"; }
getent() { [[ "$*" == "passwd $ME" ]] && printf '%s:x:%s:%s::%s:/bin/bash\n' "$ME" "$MYUID" "$(id -g)" "$TMP/home" || command getent "$@"; }
kind "K10 memory consolidate --distiller" cmd_memory consolidate --force --distiller="$CMD; echo '{\"atoms\":[]}'"

# A check written in a memory file, in a folder the caller names.
M="$TMP/mem"; mkdir -p "$M"; printf -- '---\nname: a\ncheck: %s\n---\nbody\n' "$CMD" >"$M/a.md"
kind "K12 memory check, a line in a file the caller named" cmd_memory check --roots="$M" --dry-run
mine cmd_memory router --root="$M" --write
[[ -s "$M/MEMORY.md" && "$DROPS" == "$ME" ]] && ok_t "K13 memory router --root is written as the caller" || bad_t "K13 router" "rc=$RC [$DROPS] $ERR"

# The editor: it edits the caller's own copy, and what it saved comes back.
printf 'v: 1\n' >"$TMP/doc"; chmod 600 "$TMP/doc"
printf '#!/bin/sh\nprintf "%%s" "${OWN:-0}" >"%s"; [ "$1" != "%s" ] || exit 3; echo edited >>"$1"\n' "$W" "$TMP/doc" >"$TMP/bin/ed"; chmod +x "$TMP/bin/ed"
export EDITOR="$TMP/bin/ed"; : >"$W"; mine _constitution_edit_copy "$TMP/doc"
[[ $RC -eq 0 && "$(<"$W")" == 1 && "$(tail -1 "$TMP/doc")" == edited ]] \
  && ok_t "K11 constitution edit: the editor runs as the caller, on its own copy, and the edit comes back" || bad_t "K11 editor" "rc=$RC w=$(<"$W") $ERR"

# ── S stored checks ──────────────────────────────────────────────────────────
agent_tier() { case "$1" in lead) echo admin ;; *) echo standard ;; esac; }
_loop_seat_user() { case "$1" in lead|maker) echo "agent-$1" ;; claude) [[ -z "${NO_CLAUDE:-}" ]] && echo claude ;; *) return 1 ;; esac; }
runner() {  # <author> <SUDO_UID> <SUDO_USER> -> who runs it when 5dive is root
  local t; t=$(add "$1" "stored by $1" --assignee=maker --priority=high --verify=true)
  db "UPDATE tasks SET verify_command_by=$(sqlq "$1") WHERE ident=$(sqlq "$t");"
  ( _gate_is_root() { return 0; }; _own_rights_at_root() { return 0; }; SUDO_UID="$2"; SUDO_USER="$3"
    _task_stored_check_runner "$(db "SELECT id FROM tasks WHERE ident=$(sqlq "$t");")"
    printf '%s|%s' "${_TASK_CHECK_RUNNER[*]}" "$_TASK_CHECK_REFUSE" )
}
is() { [[ "$2" == "$3" ]] && ok_t "$1" || bad_t "$1" "$2"; }
is "S1 an admin seat's check, through sudo: as the caller"         "$(runner lead "$MYUID" "$ME")" "_own_rights_run|"
is "S2 an admin seat's check, root itself: as that seat, not root" "$(runner lead "" "")"          "_task_run_as_seat agent-lead|"
is "S3 a standard seat's check: as that seat, as before"           "$(runner maker "" "")"         "_task_run_as_seat agent-maker|"
is "S4 the owner's check, root itself: as the admin account"       "$(runner cli "" "")"           "_task_run_as_seat claude|"
r=$(NO_CLAUDE=1 runner cli "" ""); [[ "$r" == *"no 'claude' account"* ]] && ok_t "S5 no such account: refused, never root" || bad_t "S5" "$r"
: >"$W"; nobody _task_run_as_seat "$ME" bash -c "$CMD"
[[ "$(<"$W")" == 1 && "$DROPS" == "$ME" ]] && ok_t "S6 and that runner really switches account" || bad_t "S6" "$(<"$W") $DROPS $ERR"

# ── W exports ────────────────────────────────────────────────────────────────
printf '{"agents":{}}\n' >"$REGISTRY"
wrote() { [[ -s "$2" && "$DROPS" == "$ME" ]] && ok_t "$1" || bad_t "$1" "rc=$RC drops=[$DROPS] $(head -c 300 "$TMP/err")"; }
mine cmd_compose_export -o "$TMP/x.yaml";                    wrote "W1 compose export" "$TMP/x.yaml"
mine cmd_bug --what="a test" --save="$TMP/x.bug";            wrote "W2 bug --save" "$TMP/x.bug"
[[ "$(stat -c %a "$TMP/x.bug" 2>/dev/null)" == 600 ]] && ok_t "W3 and it stays private to its owner" || bad_t "W3 mode"
nobody cmd_compose_export -o "$TMP/y.yaml"
[[ -s "$TMP/y.yaml" && -z "$DROPS" ]] && ok_t "W4 root itself still exports" || bad_t "W4 root" "rc=$RC $DROPS $ERR"
# The three that need a whole seat to export: the line that puts the file there.
# The server script for this change runs them for real.
puts() { [[ "$(grep -c '_own_rights_write "$out"' "$2")" == "$3" ]] && ok_t "$1" || bad_t "$1" "$(grep -n '"\$out"' "$2" | head -5)"; }
puts "W5 agent export: the pack and the single file" src/cmd_pack.sh 2
puts "W6 team export"  src/cmd_team_pack.sh 1
puts "W7 route export" src/cmd_route_app.sh 1

bad=$(grep -nE '(>>?|-czf|-o|cp .*|rm -f|chmod [0-7]+) *"\$(out|save|dump|report|log)"' src/cmd_pack.sh src/cmd_team_pack.sh src/cmd_route_app.sh \
        src/cmd_bug.sh src/cmd_reflex.sh src/cmd_reflex_login_marker.sh src/cmd_selfcheck.sh \
      | grep -vE '_own_rights_write|: *#|out=\$\(mktemp|curl |--max-filesize |-C "\$dl"|-C "\$stage" \. 2>/dev/null \|\| \{ rm -rf "\$stage" "\$out"; return|rm -f "\$out"; return')
[[ -z "$bad" ]] && ok_t "L1 LINT: nothing writes a caller's path past the helper" || bad_t "L1 use _own_rights_write (src/lib/board_hop.sh)" "$bad"

# ── R real root ──────────────────────────────────────────────────────────────
if [[ ( -n "${CI:-}" || "${FIVE_ROOT_ARMS:-}" == 1 ) && "$MYUID" != 0 ]] && sudo -n true 2>/dev/null; then
  chmod 755 "$TMP"; mkdir -m 777 "$TMP/r"
  # Not one printf: identity_stub_guard_unit A7 leaves printf lines alone, and would read a source line in one as this file's own.
  { printf 'cd %q\n' "$ROOT"
    echo '. src/lib/actor.sh; . src/lib/board_hop.sh; "$@"'; } >"$TMP/drive.sh"
  real() { sudo -n bash "$TMP/drive.sh" "$@" 2>"$TMP/err"; }
  got=$(real _own_rights_run id -u);              [[ "$got" == "$MYUID" ]] && ok_t "R1 REAL: a typed command prints the caller's id" || bad_t "R1" "$got $(<"$TMP/err")"
  got=$(sudo -n env -u SUDO_UID -u SUDO_USER bash "$TMP/drive.sh" _own_rights_run id -u 2>"$TMP/err"); rc=$?
  # stderr too: a function missing from drive.sh reads as "nobody", so it ends in 126 as well.
  [[ -z "$got" && $rc -eq 126 && "$(<"$TMP/err")" == "not run: started by root itself"* && "$(<"$TMP/err")" != *"command not found"* ]] \
    && ok_t "R2 REAL: root itself: not run, and it says so" || bad_t "R2" "rc=$rc $got $(<"$TMP/err")"
  echo x | real _own_rights_write "$TMP/r/f";     [[ "$(stat -c %u "$TMP/r/f")" == "$MYUID" ]] && ok_t "R3 REAL: an export belongs to the caller" || bad_t "R3" "$(<"$TMP/err")"
  sudo -n install -d -m 755 "$TMP/r/rootonly"
  ! echo x | real _own_rights_write "$TMP/r/rootonly/f" && [[ ! -e "$TMP/r/rootonly/f" ]] && ok_t "R4 REAL: a folder the caller cannot write stays as it was" || bad_t "R4"
  got=$(real _own_rights_run id -Gn);             [[ -n "$got" && " $got " != *" root "* ]] && ok_t "R5 REAL: and none of root's groups" || bad_t "R5" "[$got] $(<"$TMP/err")"
  sudo -n rm -rf "${TMP:?}/r"
else
  echo "SKIP - R1-R5 real root: runs in CI, or with FIVE_ROOT_ARMS=1 on a throwaway server"
fi

echo "TESTS pass=$PASS fail=$FAIL"
(( FAIL == 0 ))
