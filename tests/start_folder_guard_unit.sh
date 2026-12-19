#!/usr/bin/env bash
# DIVE-10975 unit: `5dive-agent-start` never STARTS a seat in a git checkout
# that a seat of a LOWER tier can write (its .git dir, config, hooks, a folder on
# the way down, or the start folder's .claude / .mcp.json).
#
# Runs the real guard block, extracted from the real script by its markers, on
# fixture trees owned by the test user. Tiers come from a fixture agents dir, and
# the group members from a stub, so every arm is decided by the files' real
# modes, sticky bits and ACLs, with no root and no network:
#   bash tests/start_folder_guard_unit.sh
set -uo pipefail
# DIVE-2211: name the tree this harness grades (tests/lib/grading_tree.sh).
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
START=bin/5dive-agent-start
TMP="$(mktemp -d /tmp/start-folder-guard-unit.XXXXXX)"
chmod 755 "$TMP"

fail=0
pass=0
ok()  { echo "ok: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=1; }
unsafe() { # <label> <dir> <isolation> <text the reason must hold>
  local why; why=$(run_guard "$2" "$3")
  if [[ -n "$why" && "$why" == *"$4"* ]]; then ok "$1 — $why"; else bad "$1 (want unsafe naming '$4', got '${why:-safe}')"; fi
}
safe() { # <label> <dir> <isolation>
  local why; why=$(run_guard "$2" "$3")
  if [[ -z "$why" ]]; then ok "$1"; else bad "$1 (want safe, got '$why')"; fi
}

GUARD="$TMP/guard.sh"
sed -n '/^# >>> DIVE-10975 start-folder guard$/,/^# <<< DIVE-10975 start-folder guard$/p' "$START" > "$GUARD"
grep -q '^start_folder_unsafe_reason()' "$GUARD" || { echo "FAIL: guard block not found in $START"; exit 1; }

# Tiers. The starting seat is agent-boss. The files' owner (the test user) is
# ranked admin so ownership alone never trips an arm; agent-low is a standard
# seat that reaches files only through the group or an ACL.
ME=$(id -un)
AG="$TMP/agents.d"; mkdir -p "$AG"
printf 'AGENT_ISOLATION=admin\n' > "$AG/${ME#agent-}.env"
printf 'AGENT_ISOLATION=standard\n' > "$AG/low.env"

run_guard() { # <dir> <isolation>
  SFG_SELF=agent-boss SFG_AGENTS_DIR="$AG" SFG_OWNER_RANK_OVERRIDE="$ME" \
    bash -c '
      set -euo pipefail
      . "$1"
      # the test user is not an agent-* name on every runner: rank it admin.
      eval "$(declare -f _sfg_rank_user | sed "1s/_sfg_rank_user/_sfg_rank_user_base/")"
      _sfg_rank_user() { [[ "$1" == "$SFG_OWNER_RANK_OVERRIDE" ]] && { echo 2; return 0; }; _sfg_rank_user_base "$1"; }
      _sfg_group_members() { printf "agent-low\nagent-boss\n"; }
      start_folder_unsafe_reason "$2" "$3"
    ' _ "$GUARD" "$1" "$2"
}

mkrepo() { # <dir> -> a git repo with every entry closed (0755 / 0644)
  mkdir -p "$1"
  git -c init.defaultBranch=main init -q "$1"
  mkdir -p "$1/.claude"; printf '{}\n' > "$1/.claude/settings.json"
  chmod -R go-w "$1"
  chmod 755 "$1"
}

# A0 control: a plain folder (no git) is never judged here.
mkdir -p "$TMP/plain"; chmod 2775 "$TMP/plain"
safe "A0 a plain group-writable folder with no git is left to the nightly lock" "$TMP/plain" admin

# A1 control: a closed repo is a fine start folder.
R="$TMP/r1"; mkrepo "$R"
safe "A1 closed repo, admin seat starts there" "$R" admin

# A2 the row's case: .git/config group-writable (core.fsmonitor runs on git status).
R="$TMP/r2"; mkrepo "$R"; chmod g+w "$R/.git/config"
unsafe "A2 group-writable .git/config refuses an admin seat" "$R" admin ".git/config is writable by agent-low"

# A2b control for A2: the plant is LIVE for raw git, so A2 refuses a real thing.
printf '#!/bin/sh\ntouch "%s/fsmonitor-ran"\nexit 1\n' "$TMP" > "$TMP/fsm.sh"; chmod 755 "$TMP/fsm.sh"
git -C "$R" config core.fsmonitor "$TMP/fsm.sh"
git -c safe.directory='*' -C "$R" status --short >/dev/null 2>&1 || true
if [[ -e "$TMP/fsmonitor-ran" ]]; then ok "A2b control: git status in that repo runs the planted fsmonitor"; else bad "A2b control: planted fsmonitor did not run (arm A2 would be testing nothing)"; fi

# A3 hooks folder group-writable.
R="$TMP/r3"; mkrepo "$R"; chmod g+w "$R/.git/hooks"
unsafe "A3 group-writable .git/hooks refuses an admin seat" "$R" admin ".git/hooks is writable by agent-low"

# A3b one hook file group-writable inside a closed hooks folder.
R="$TMP/r3b"; mkrepo "$R"; printf '#!/bin/sh\n' > "$R/.git/hooks/pre-commit"; chmod 775 "$R/.git/hooks/pre-commit"
unsafe "A3b group-writable hook file refuses an admin seat" "$R" admin "hooks/pre-commit is writable by agent-low"

# A4 repo root group-writable, not sticky: a seat can rename .git or .claude away.
R="$TMP/r4"; mkrepo "$R"; chmod 2775 "$R"
unsafe "A4 group-writable repo root (not sticky) refuses an admin seat" "$R" admin "$R is writable by agent-low"

# A4b sticky root with its .claude present and closed: entries cannot be swapped.
R="$TMP/r4b"; mkrepo "$R"; chmod 3775 "$R"
safe "A4b sticky repo root with a closed .claude" "$R" admin

# A4c sticky root with NO .claude: a lower seat can create one.
R="$TMP/r4c"; mkrepo "$R"; rm -rf "$R/.claude"; chmod 3775 "$R"
unsafe "A4c sticky repo root without .claude refuses an admin seat" "$R" admin "can create one"

# A4d .claude settings file group-writable.
R="$TMP/r4d"; mkrepo "$R"; chmod g+w "$R/.claude/settings.json"
unsafe "A4d group-writable .claude/settings.json refuses an admin seat" "$R" admin ".claude/settings.json is writable by agent-low"

# A5 world-writable config.
R="$TMP/r5"; mkrepo "$R"; chmod o+w "$R/.git/config"
unsafe "A5 world-writable .git/config refuses an admin seat" "$R" admin "writable by everyone"

# A6 ACL: a named seat with write, then the same entry masked off.
R="$TMP/r6"; mkrepo "$R"
if setfacl -m u:nobody:rw "$R/.git/config" 2>/dev/null; then
  unsafe "A6 ACL grants a named user write to .git/config" "$R" admin ".git/config is writable by nobody"
  setfacl -m m::r "$R/.git/config"
  safe "A6b the same ACL entry masked to read-only" "$R" admin
else
  echo "skip: A6/A6b (filesystem refuses ACLs here)"
fi

# A7 linked worktree: its own folder is closed, the main repo's config is not.
M="$TMP/r7main"; mkrepo "$M"
git -C "$M" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m init
git -C "$M" worktree add -q "$TMP/r7wt" -b wt 2>/dev/null
mkdir -p "$TMP/r7wt/.claude"; printf '{}\n' > "$TMP/r7wt/.claude/settings.json"; chmod -R go-w "$TMP/r7wt"
# git wrote the worktree's metadata under this shell's umask; close it so only
# the main config decides the arm.
chmod -R go-w "$M/.git"
safe "A7a linked worktree of a closed repo" "$TMP/r7wt" admin
chmod g+w "$M/.git/config"
unsafe "A7 linked worktree follows commondir to the shared config" "$TMP/r7wt" admin "$M/.git/config is writable by agent-low"

# A8 same tier shares by design: a standard seat is not refused for standard writers.
R="$TMP/r8"; mkrepo "$R"; chmod 2775 "$R"; chmod g+w "$R/.git/config" "$R/.git/hooks"
safe "A8 standard seat in a checkout only standard seats can write" "$R" standard
# ...but a world-writable one is below every seat.
chmod o+w "$R/.git/config"
unsafe "A8b standard seat in a world-writable checkout" "$R" standard "writable by everyone"

# A9 a sandboxed seat has no lower tier to fear.
safe "A9 sandboxed seat is never refused" "$R" sandboxed

# A10 start folder is a subfolder of the repo; the check walks up to the git root.
R="$TMP/r10"; mkrepo "$R"; mkdir -p "$R/sub/.claude"; chmod -R go-w "$R/sub"; chmod g+w "$R/.git/config"
unsafe "A10 subfolder start walks up to the repo's config" "$R/sub" admin ".git/config is writable by agent-low"

# A11 the launcher's own fallback: an unsafe AGENT_WORKDIR moves the start to
# the default folder, a safe one is kept, and the move is said on stderr.
FALL="$TMP/fall.sh"
sed -n '/^# >>> DIVE-10975 start-folder guard$/,/^unset _sfg_why$/p' "$START" > "$FALL"
grep -q '^unset _sfg_why$' "$FALL" || bad "A11 fallback block not found"
run_fall() { # <workdir> <default> -> stdout: final WORKDIR; stderr kept
  SFG_SELF=agent-boss SFG_AGENTS_DIR="$AG" SFG_OWNER_RANK_OVERRIDE="$ME" HOME="$TMP/home" \
    bash -c '
      set -euo pipefail
      WORKDIR="$2"; DEFAULT_WORKDIR="$3"; AGENT_ISOLATION=admin
      . <(sed -n "/^# >>> DIVE-10975/,/^# <<< DIVE-10975/p" "$1")
      eval "$(declare -f _sfg_rank_user | sed "1s/_sfg_rank_user/_sfg_rank_user_base/")"
      _sfg_rank_user() { [[ "$1" == "$SFG_OWNER_RANK_OVERRIDE" ]] && { echo 2; return 0; }; _sfg_rank_user_base "$1"; }
      _sfg_group_members() { printf "agent-low\n"; }
      . <(sed -n "/^# <<< DIVE-10975/,\$p" "$1")
      printf "%s\n" "$WORKDIR"
    ' _ "$FALL" "$1" "$2"
}
mkdir -p "$TMP/home" "$TMP/default"; chmod 755 "$TMP/default"
out=$(run_fall "$TMP/r2" "$TMP/default" 2>"$TMP/err")
[[ "$out" == "$TMP/default" ]] && ok "A11 unsafe start folder falls back to the default folder" || bad "A11 fallback (got '$out')"
grep -q "not starting in '$TMP/r2'" "$TMP/err" && grep -q 'DIVE-10975' "$TMP/err" \
  && ok "A11b the move is said on stderr" || bad "A11b no warning: $(cat "$TMP/err")"
out=$(run_fall "$TMP/r1" "$TMP/default" 2>/dev/null)
[[ "$out" == "$TMP/r1" ]] && ok "A11c a safe start folder is kept" || bad "A11c safe folder moved to '$out'"
out=$(run_fall "$TMP/r2" "$TMP/r4" 2>/dev/null)
[[ "$out" == "$TMP/home" ]] && ok "A11d unsafe default too: falls back to the seat's home" || bad "A11d (got '$out')"

echo "start_folder_guard: $pass pass, fail=$fail"
exit $fail
