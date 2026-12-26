#!/usr/bin/env bash
# DIVE-10952 (H3) — a seat's code dirs are its own.
#
# Seats run UMask=0002, so the dirs a seat's tools made at run time
# (~/.claude/skills, ~/.npm/_npx, ~/.cache...) came out group-writable.
# 5dive-agent-start now runs _seat_home_close "$HOME" as the seat, before
# anything else runs. Contract pinned here (no root, no network):
#   C1 an existing group-writable dir and file under a code path lose g+w
#   C2 a dir made AFTER the close, under the seat's umask 0002, is born
#      without group write (the default ACL replaces the umask)
#   C3 paths that are not code paths keep group write (a drop dir a seat
#      keeps for others; the shared checkouts are not in the home at all)
#   C4 a symlinked code path is not followed (its target keeps its bits)
#   C5 it never stops the start: under set -euo pipefail, with an
#      unreadable dir inside, the caller survives
#   C6 the launcher calls it, on $HOME, before nvm (the first thing it runs)
#   S  ~/.5dive (the message queue) is 0700 on every start: healed on an old
#      seat, made that way on a new one, never through a symlink (DIVE-11766)
#   M1 mutation: with the setfacl step removed, C2 goes red (the arm
#      measures the ACL, not the chmod)
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
cd "$(dirname "$0")/.."
TMP=$(mktemp -d /tmp/seat-home-close.XXXXXX)
trap 'rc=$?; chmod -R u+rwx "$TMP" 2>/dev/null; rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT
PASS=0; FAIL=0
t() {  # t <name> <expected> <got>
  if [[ "$2" == "$3" ]]; then PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"
  else FAIL=$((FAIL+1)); printf 'FAIL - %s\n   expected: %s\n   got:      %s\n' "$1" "$2" "$3"; fi
}

L=bin/5dive-agent-start
fn=$(awk '/^# >>> DIVE-10952/,/^# <<< DIVE-10952/' "$L" | sed '/^_seat_home_close "\${HOME:-}"/d')
[[ -n "$fn" ]] || { echo "FAIL - DIVE-10952 block not found in $L"; exit 1; }
eval "$fn"
declare -F _seat_home_close >/dev/null || { echo "FAIL - _seat_home_close not defined"; exit 1; }
have_acl=1
if ! command -v setfacl >/dev/null 2>&1 || ! setfacl -d -m u::rwx "$TMP" 2>/dev/null; then have_acl=0; fi
setfacl -b "$TMP" 2>/dev/null || true

mk_home() { # <dir>: a seat home in the reported state
  local H="$1"
  ( umask 002
    mkdir -p "$H/.claude/skills/helper" "$H/.npm/_npx/abc/node_modules/pkg" "$H/.cache/uv" "$H/drop"
    printf 'x\n' > "$H/.claude/skills/helper/SKILL.md"
    printf 'x\n' > "$H/.npm/_npx/abc/node_modules/pkg/index.js"
    printf 'x\n' > "$H/.bashrc"
    printf 'x\n' > "$H/drop/note" )
  chmod 750 "$H"
}
mode() { stat -c %a "$1"; }

# --- C1 / C3 / C2 -----------------------------------------------------------
H="$TMP/home"; mk_home "$H"
t 'precondition: skills dir starts 775' 775 "$(mode "$H/.claude/skills/helper")"
_seat_home_close "$H"
t 'C1 skills dir loses group write' 755 "$(mode "$H/.claude/skills/helper")"
t 'C1 skill file loses group write' 644 "$(mode "$H/.claude/skills/helper/SKILL.md")"
t 'C1 npx cache package file loses group write' 644 "$(mode "$H/.npm/_npx/abc/node_modules/pkg/index.js")"
t 'C1 .bashrc loses group write' 644 "$(mode "$H/.bashrc")"
t 'C3 a drop dir outside the code paths keeps group write' 775 "$(mode "$H/drop")"
t 'C3 a file in it keeps group write' 664 "$(mode "$H/drop/note")"
if (( have_acl )); then
  ( umask 002; mkdir -p "$H/.claude/skills/new-one/sub"; printf 'x\n' > "$H/.claude/skills/new-one/sub/f"
    mkdir "$H/.cache/uv/tool-env" )
  t 'C2 a skill dir made later under umask 002 is born 755' 755 "$(mode "$H/.claude/skills/new-one")"
  t 'C2 its subdir too (the default ACL is inherited)' 755 "$(mode "$H/.claude/skills/new-one/sub")"
  t 'C2 a file made in it is born 644' 644 "$(mode "$H/.claude/skills/new-one/sub/f")"
  t 'C2 a tool env made later under ~/.cache is born 755' 755 "$(mode "$H/.cache/uv/tool-env")"
  ( umask 002; mkdir "$H/drop/later" )
  t 'C3 a dir made later in the drop dir keeps the umask (775)' 775 "$(mode "$H/drop/later")"
else
  echo "skip - C2/M1: this filesystem has no ACL support"
fi

# --- C4: a symlinked code path is not followed --------------------------------
H4="$TMP/home4"; mkdir -p "$H4" "$TMP/elsewhere"; chmod 775 "$TMP/elsewhere"
ln -s "$TMP/elsewhere" "$H4/.cache"
_seat_home_close "$H4"
t 'C4 a symlinked ~/.cache target keeps its bits' 775 "$(mode "$TMP/elsewhere")"

# --- C5: never stops a start ----------------------------------------------------
H5="$TMP/home5"; mk_home "$H5"; mkdir -p "$H5/.cache/locked/inner"; chmod 000 "$H5/.cache/locked"
r=$(bash -c 'set -euo pipefail; eval "$1"; _seat_home_close "$2"; echo survived' _ "$fn" "$H5" 2>&1)
t 'C5 survives set -euo pipefail with an unreadable dir inside' survived "${r##*$'\n'}"
chmod 755 "$H5/.cache/locked"

# --- S: ~/.5dive is private to the seat (DIVE-11766) -----------------------------
HS="$TMP/homes"; mk_home "$HS"
( umask 002; mkdir -p "$HS/.5dive/a2a-queue"; printf 'm\n' > "$HS/.5dive/a2a-queue/1.msg" )
t 'S0 precondition: an old box has it 775' 775 "$(mode "$HS/.5dive")"
_seat_home_close "$HS"
t 'S1 an existing ~/.5dive is healed to 700' 700 "$(mode "$HS/.5dive")"
t 'S1 a queued message is still there for the seat' m "$(cat "$HS/.5dive/a2a-queue/1.msg")"
HN="$TMP/homen"; mk_home "$HN"; ( umask 002; _seat_home_close "$HN"; mkdir -p "$HN/.5dive/a2a-queue" )
t 'S2 a new seat gets it 700, and a later mkdir -p keeps it' 700 "$(mode "$HN/.5dive")"
HL="$TMP/homel"; mk_home "$HL"; mkdir -p "$TMP/target"; chmod 775 "$TMP/target"; ln -s "$TMP/target" "$HL/.5dive"
r=$(_seat_home_close "$HL" 2>&1)
t 'S3 a symlinked ~/.5dive is not followed' 775 "$(mode "$TMP/target")"
t 'S3 and it says so' 1 "$(grep -c 'could not make' <<<"$r")"
# The real question: can another uid get in? Needs root to become one.
if [[ $EUID -ne 0 ]] && sudo -n true 2>/dev/null; then
  chmod 755 "$TMP" "$HS"; other=(sudo -n setpriv --reuid=65534 --regid="$(id -g)" --clear-groups)
  "${other[@]}" test -x "$HS"; t 'S4 control: another user in the same group reaches the home' 0 "$?"
  "${other[@]}" test -x "$HS/.5dive"; t 'S4 but cannot enter ~/.5dive' 1 "$?"
  "${other[@]}" test -w "$HS/.5dive"; t 'S4 nor write it' 1 "$?"
else echo 'skip - S4: needs a non-root user with passwordless sudo'; fi

# --- C6: wired into the launcher, before nvm -------------------------------------
call=$(grep -n '^_seat_home_close "\${HOME:-}" || true$' "$L" | head -1 | cut -d: -f1)
nvm=$(grep -n '^export NVM_DIR=' "$L" | head -1 | cut -d: -f1)
t 'C6 the launcher calls it on $HOME' 1 "$([[ -n "$call" ]] && echo 1 || echo 0)"
t 'C6 before the first tool it runs (nvm)' 1 "$([[ -n "$call" && -n "$nvm" && "$call" -lt "$nvm" ]] && echo 1 || echo 0)"
t 'C6 bash -n on the launcher' 0 "$(bash -n "$L" >/dev/null 2>&1; echo $?)"

# --- M1: mutation — no setfacl, C2 goes red ---------------------------------------
if (( have_acl )); then
  mut=$(printf '%s\n' "$fn" | sed '/xargs -0 -r setfacl/d; s/-print0 2>\/dev\/null \\$/-print0 >\/dev\/null 2>\&1 || true/')
  HM="$TMP/homem"; mk_home "$HM"
  ( eval "$mut"; _seat_home_close "$HM" ) >/dev/null 2>&1
  ( umask 002; mkdir "$HM/.claude/skills/new-one" )
  t 'M1 mutation (no default ACL): a later skill dir comes out 775 (C2 would be red)' 775 "$(mode "$HM/.claude/skills/new-one")"
fi

echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
