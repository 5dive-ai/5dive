#!/usr/bin/env bash
# DIVE-11632 — root reads a folder a seat can write without running what the seat
# planted there. Each arm plants a program in the clone's git config, proves plain
# git RUNS it (control), then proves and the two heartbeat callers
# give the same answer as git and run nothing.
# Run: bash tests/git_read_unit.sh
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
TMP="$(mktemp -d /tmp/git-read.XXXXXX)"
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh lib/agent_setup.sh lib/state.sh \
         lib/audit.sh lib/registry.sh lib/tasks_db.sh lib/actor.sh cmd_heartbeat.sh; do
  # shellcheck source=/dev/null
  source "src/$f"
done
set +e
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 TMPDIR="$TMP/tmpdir"; mkdir -p "$TMPDIR"
PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL %s — %s\n' "$1" "${2:-}"; }
is()    { [[ "$2" == "$3" ]] && ok_t "$1" || bad_t "$1" "want [$2] got [$3]"; }

ROOT="$TMP/projects"; C="$ROOT/shared"; mkdir -p "$ROOT"
G=(git -C "$C" -c user.name=t -c user.email=t@example.com)
git init -q -b main "$C"
"${G[@]}" commit -q --allow-empty -m "fix: old thing (DIVE-1140)"; ONE=$("${G[@]}" rev-parse HEAD)
# The newest commit carries a signature: any seat can write one, and it is what makes
# the exact `git log` the heartbeat ran call the program named by gpg.program.
TWO=$(printf 'tree %s\nparent %s\nauthor t <t@example.com> 1700000000 +0000\ncommitter t <t@example.com> 1700000000 +0000\ngpgsig -----BEGIN PGP SIGNATURE-----\n \n x\n -----END PGP SIGNATURE-----\n\nfix: new thing (DIVE-77)\n' \
  "$("${G[@]}" rev-parse 'HEAD^{tree}')" "$ONE" | "${G[@]}" hash-object -t commit -w --stdin)
"${G[@]}" reset -q --soft "$TWO"
"${G[@]}" update-ref refs/remotes/origin/main "$TWO"
"${G[@]}" worktree add -q -b feat/live "$TMP/wt-live"
"${G[@]}" worktree add -q -b feat/gone "$TMP/wt-gone"; rm -rf "$TMP/wt-gone"
"${G[@]}" branch ref-only

# The plant: config keys that name a program.
FIRED="$TMP/FIRED"
printf '#!/bin/sh\ntouch %s\n' "$FIRED" > "$TMP/evil"; chmod +x "$TMP/evil"
"${G[@]}" config core.fsmonitor "$TMP/evil"
"${G[@]}" config log.showSignature true
"${G[@]}" config gpg.program "$TMP/evil"

# --- controls: the plant is live, on the clone and through a worktree -----------
git -C "$C" status >/dev/null 2>&1
[[ -e "$FIRED" ]] && ok_t "[control] plain git in the clone runs the planted program" || bad_t "[control] the plant is live" "every arm below is vacuous"
rm -f "$FIRED"
git -C "$TMP/wt-live" status >/dev/null 2>&1
[[ -e "$FIRED" ]] && ok_t "[control] plain git in a WORKTREE runs the clone's planted program too" || bad_t "[control] the plant reaches a worktree"
rm -f "$FIRED"

git -C "$C" log origin/main -E --grep='DIVE-77([^0-9]|$)' --format='%h %ct %s' -1 >/dev/null 2>&1
[[ -e "$FIRED" ]] && ok_t "[control] the heartbeat's old git log runs the planted program" || bad_t "[control] the plant fires on the old call"
rm -f "$FIRED"

# --- the reader -----------------------------------------------------------------
CD="$C/.git"
is "common dir of the clone"              "$CD"  "$(git_ro_common_dir "$C")"
is "common dir through a worktree"        "$CD"  "$(git_ro_common_dir "$TMP/wt-live")"
is "no .git is refused"                   ""     "$(git_ro_common_dir "$TMP")"
is "a loose ref"                          "$TWO" "$(git_ro_ref "$CD" refs/remotes/origin/main)"
"${G[@]}" -c core.fsmonitor=false pack-refs --all
is "the same ref once packed"             "$TWO" "$(git_ro_ref "$CD" refs/remotes/origin/main)"
"${G[@]}" update-ref refs/remotes/origin/main "$ONE"
is "a loose ref wins over the packed one" "$ONE" "$(git_ro_ref "$CD" refs/remotes/origin/main)"
"${G[@]}" update-ref refs/remotes/origin/main "$TWO"
"${G[@]}" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
is "a symbolic ref"                       "$TWO" "$(git_ro_ref "$CD" refs/remotes/origin/HEAD)"
is "a path out of refs/ is refused"       ""     "$(git_ro_ref "$CD" refs/../../../etc/passwd)"
is "HEAD on a branch"                     "$TWO" "$(git_ro_head "$CD")"
"${G[@]}" tag light "$ONE"; "${G[@]}" branch side "$ONE"
for n in HEAD main side light origin/main origin refs/heads/side; do
  is "the name $n means what git says" "$("${G[@]}" rev-parse --verify -q "$n^{commit}")" "$(git_ro_rev "$CD" "$n")"
done
is "an unknown name is refused"           ""     "$(git_ro_rev "$CD" nope)"
is "distance between two commits"         "1"    "$(git_ro_log "$CD" rev-list --count "$ONE..$TWO")"
git_ro_log "$CD" cat-file -e "$(printf '0%.0s' {1..39})1^{commit}" 2>/dev/null; [[ $? -ne 0 ]] && ok_t "a missing commit is an error" || bad_t "a missing commit is an error"
is "nothing is left in the temp folder"   "0"    "$(find "$TMPDIR" -mindepth 1 | wc -l | tr -d ' ')"

# --- the heartbeat callers ------------------------------------------------------
_HB_REPO_BASE="$ROOT"; _HB_GATE_SHIPPED_REF=origin/main
want="shared $(git -C "$C" -c core.fsmonitor=false --no-pager log "$TWO" --no-show-signature --format='%h %ct %s' -1)"
is "gate sweep finds the merged commit"           "$want" "$(_hb_repo_grep_ident shared DIVE-77)"
is "gate sweep follows a configured HEAD"          "$want" "$(_HB_GATE_SHIPPED_REF=HEAD; _hb_repo_grep_ident shared DIVE-77)"
is "gate sweep: DIVE-114 is not DIVE-1140"        ""      "$(_hb_repo_grep_ident shared DIVE-114)"
is "gate sweep: a missing repo is skipped"        ""      "$(_hb_repo_grep_ident nope DIVE-77)"
is "worktree probe names the live checkout"       "$TMP/wt-live" "$(_hb_worktree_holds_branch "$CD" feat/live)"
is "worktree probe sees the clone's own checkout" "$C"    "$(_hb_worktree_holds_branch "$CD" main)"
is "worktree probe: a deleted checkout is not live" ""    "$(_hb_worktree_holds_branch "$CD" feat/gone)"
is "worktree probe: a branch with no checkout"    ""      "$(_hb_worktree_holds_branch "$CD" ref-only)"
# A seat's private clone is scanned as well as the shared root.
db() { printf 'feat/private\n'; }
_HB_PROJECTS_ROOT="$ROOT"; _HB_SEAT_HOME_ROOT="$TMP/homes"
is "workspace hold: no checkout has the branch"   ""      "$(_hb_row_workspace_intact 1)"
mkdir -p "$TMP/homes/agent-x/repos"; git init -q -b feat/private "$TMP/homes/agent-x/repos/own"
is "workspace hold: found in a seat's own clone"  "feat/private|$TMP/homes/agent-x/repos/own" "$(_hb_row_workspace_intact 1 with-path)"

[[ ! -e "$FIRED" ]] && ok_t "no reader arm ran the planted program" || bad_t "no reader arm ran the planted program" "it fired"
printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
