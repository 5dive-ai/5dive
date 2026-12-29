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
#   C3 the same for every other path in the home: a script a seat keeps in
#      ~/drop is run from its crontab (DIVE-11955). Siblings still read it.
#      Until DIVE-11955 this arm said the opposite (~/drop stays 775). A drop
#      dir that is meant to be open is sticky now: H9.
#   C4 a symlinked code path is not followed (its target keeps its bits)
#   C5 it never stops the start: under set -euo pipefail, with an
#      unreadable dir inside, the caller survives
#   C6 the launcher calls it, on $HOME, before nvm (the first thing it runs)
#   S  ~/.5dive (the message queue) is 0700 on every start: healed on an old
#      seat, made that way on a new one, never through a symlink (DIVE-11766)
#   M1 mutation: with the setfacl step removed, C2 goes red (the arm
#      measures the ACL, not the chmod)
set -uo pipefail
# The seat's own umask, not the caller's: a delegated push runs this under 077,
# where a plain mkdir makes a private dir, which the close leaves alone on purpose.
umask 0002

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
fn=$(awk '/^# >>> DIVE-10952/,/^# <<< DIVE-10952/' "$L" | sed '/^_seat_home_close "\${HOME:-}"/,$d')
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
t 'C3 any other dir loses group write, and siblings still read it' 755 "$(mode "$H/drop")"
t 'C3 a file in it too' 644 "$(mode "$H/drop/note")"
if (( have_acl )); then
  ( umask 002; mkdir -p "$H/.claude/skills/new-one/sub"; printf 'x\n' > "$H/.claude/skills/new-one/sub/f"
    mkdir "$H/.cache/uv/tool-env" )
  t 'C2 a skill dir made later under umask 002 is born 755' 755 "$(mode "$H/.claude/skills/new-one")"
  t 'C2 its subdir too (the default ACL is inherited)' 755 "$(mode "$H/.claude/skills/new-one/sub")"
  t 'C2 a file made in it is born 644' 644 "$(mode "$H/.claude/skills/new-one/sub/f")"
  t 'C2 a tool env made later under ~/.cache is born 755' 755 "$(mode "$H/.cache/uv/tool-env")"
  ( umask 002; mkdir "$H/drop/later" )
  t 'C3 a dir made later in it is born 755' 755 "$(mode "$H/drop/later")"
  ( umask 002; printf 'x\n' > "$H/new.sh" )
  t 'C3 a script made later in the home itself is born 644' 644 "$(mode "$H/new.sh")"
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

# --- H: the whole home, DIVE-11955 ------------------------------------------------
# H1 links: a link in the home leads nowhere, for the chmod and for the ACL.
HK="$TMP/homek"; mk_home "$HK"; mkdir "$TMP/shared"; printf 'x\n' > "$TMP/shared/f"; chmod 775 "$TMP/shared"; chmod 664 "$TMP/shared/f"
ln -s "$TMP/shared" "$HK/drop/link"; ln -s "$TMP/shared/f" "$HK/flink"
_seat_home_close "$HK"
t 'H1 a linked dir and file outside the home keep their bits' '775 664' "$(mode "$TMP/shared") $(mode "$TMP/shared/f")"
if (( have_acl )); then
  t 'H1 and the linked dir gets no default ACL' '' "$(getfacl -cdp "$TMP/shared" 2>/dev/null)"
  # H2 a dir closed to group and other gets no ACL, so umask 077 still means 600 in it.
  HP="$TMP/homep"; mk_home "$HP"; mkdir -m 700 "$HP/private"; mkdir "$HP/$(printf 'odd \\ na\nme')"
  _seat_home_close "$HP"
  ( umask 077; printf 's\n' > "$HP/private/key" )
  t 'H2 a key made under umask 077 in a private dir stays 600' 600 "$(mode "$HP/private/key")"
  t 'H2 a dir with an odd name gets the ACL too' 1 "$(getfacl -cdp "$HP/$(printf 'odd \\ na\nme')" | grep -c '^group::r-x')"
  # H3 a copied shared checkout carries a named rwx entry: capped.
  HN2="$TMP/homen2"; mk_home "$HN2"; setfacl -d -m "u::rwx,g::rwx,o::r-x,g:$(id -g):rwx" "$HN2/drop"
  _seat_home_close "$HN2"; ( umask 002; printf 'x\n' > "$HN2/drop/later.sh" )
  t 'H3 a file made under a named rwx default entry has no group write' 0 "$(( 0$(mode "$HN2/drop/later.sh") & 022 ))"
  # H4 a healed home costs no setfacl call.
  mkdir -p "$TMP/bin"; printf '#!/bin/sh\necho x >> "%s"\n' "$TMP/setfacl.calls" > "$TMP/bin/setfacl"; chmod +x "$TMP/bin/setfacl"; : > "$TMP/setfacl.calls"
  ( PATH="$TMP/bin:$PATH"; _seat_home_close "$HP"; _seat_home_close "$HN2" )
  t 'H4 a second pass sets nothing' 0 "$(wc -l < "$TMP/setfacl.calls")"
fi
# H5 DIVE-3294: a linked worktree in the closed home is still there for siblings.
HW="$TMP/homew"; mk_home "$HW"
( umask 002; git init -q "$TMP/repo" && cd "$TMP/repo" && git -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m x && git worktree add -q "$HW/wt" ) >/dev/null 2>&1
_seat_home_close "$HW"
t 'H5 git worktree list from the shared repo does not call it prunable' '1 0' \
  "$(git -C "$TMP/repo" worktree list --porcelain | awk '/homew\/wt$/ {n++} /^prunable/ {p++} END {print n+0, p+0}')"
# H9 a drop dir (sticky, the seat's own) stays open to the group; nothing else does.
HD="$TMP/homed"; mk_home "$HD"; mkdir -p "$HD/inbox/plain" "$HD/wide"; printf 'x\n' > "$HD/inbox/mine.watch"
chmod 1775 "$HD/inbox"; chmod 775 "$HD/inbox/plain"; chmod 664 "$HD/inbox/mine.watch"; chmod 1777 "$HD/wide"; chmod 1770 "$HD"
_seat_home_close "$HD"
t 'H9 a sticky drop dir stays 1775' 1775 "$(mode "$HD/inbox")"
t 'H9 a file in it still loses group write' 644 "$(mode "$HD/inbox/mine.watch")"
t 'H9 a plain dir in it and one beside it still become 755' '755 755' "$(mode "$HD/inbox/plain") $(mode "$HD/drop")"
t 'H9 a sticky dir open to everyone closes to others' 1775 "$(mode "$HD/wide")"
t 'H9 a sticky home itself still closes' 1750 "$(mode "$HD")"
if (( have_acl )); then
  ( umask 002; printf 'x\n' > "$HD/inbox/later.watch" )
  t 'H9 a file made in it later is born 644' 644 "$(mode "$HD/inbox/later.watch")"
fi
# H6 the real question, as another uid in the same group. H7 a dir another uid owns.
if [[ $EUID -ne 0 ]] && sudo -n true 2>/dev/null; then
  other=(sudo -n setpriv --reuid=65534 --regid="$(id -g)" --clear-groups)
  HO="$TMP/homeo"; mk_home "$HO"; printf 'echo hi\n' > "$HO/drop/cron.sh"; chmod 664 "$HO/drop/cron.sh"
  "${other[@]}" test -w "$HO/drop/cron.sh"; t 'H6 control: before the pass a sibling can write the script' 0 "$?"
  sudo -n install -d -o 65534 -g "$(id -g)" -m 775 "$HO/drop/theirs"; ln "$HO/drop/note" "$HO/drop/theirs/mine"; chmod 664 "$HO/drop/note"
  mkdir "$HO/drop/theirs/minedir" && chmod 775 "$HO/drop/theirs/minedir"
  _seat_home_close "$HO"
  "${other[@]}" bash -c 'echo evil >> "$1"' _ "$HO/drop/cron.sh" 2>/dev/null; t 'H6 after it the write is refused' 1 "$?"
  "${other[@]}" bash -c 'echo evil > "$1"' _ "$HO/drop/new.sh" 2>/dev/null; t 'H6 and so is a new file beside it' 1 "$?"
  "${other[@]}" test -r "$HO/drop/cron.sh"; t 'H6 reading it still works' 0 "$?"
  if (( have_acl )); then
    ( umask 002; printf 'x\n' > "$HO/drop/born.sh" )
    "${other[@]}" test -w "$HO/drop/born.sh"; t 'H6 a script made after the pass is refused too' 1 "$?"
  fi
  mkdir "$HO/inbox"; printf 'x\n' > "$HO/inbox/mine"; chmod 1775 "$HO/inbox"; chmod 664 "$HO/inbox/mine"; _seat_home_close "$HO"
  "${other[@]}" bash -c 'echo x > "$1"' _ "$HO/inbox/theirs" 2>/dev/null; t 'H9 a sibling can still drop a file in it' 0 "$?"
  "${other[@]}" bash -c 'echo evil >> "$1"' _ "$HO/inbox/mine" 2>/dev/null; t 'H9 but not change the file of the seat in it' 1 "$?"
  "${other[@]}" mv -f "$HO/inbox/theirs" "$HO/inbox/mine" 2>/dev/null; t 'H9 nor replace it' x "$(cat "$HO/inbox/mine")"
  t 'H7 a dir another agent owns is not entered' 775 "$(mode "$HO/drop/theirs/minedir")"
  "${other[@]}" test -e "$HW/wt/.git"; t 'H5 a sibling can stat the worktree' 0 "$?"
  sudo -n rm -rf "$HO/drop/theirs"
else echo 'skip - H6/H7: needs a non-root user with passwordless sudo'; fi
# H8 --close-home: closes and stops, before the seat's env file is asked for.
HC="$TMP/homec"; mk_home "$HC"
if [[ $EUID -ne 0 ]]; then
  HOME="$HC" bash "$L" --close-home >/dev/null 2>&1; t 'H8 --close-home exits 0' 0 "$?"
  t 'H8 and closed the home' '755 644' "$(mode "$HC/drop") $(mode "$HC/drop/note")"
  # H10 (DIVE-12069) from a folder the seat cannot enter, as root's cron starts the
  # update in /root: GNU find ran no -exec there, and the exit code still said 0.
  AL="$PWD/$L"; mkdir "$TMP/noentry"
  from_closed() { ( cd "$TMP/noentry" && chmod 000 . && "$@" ); local rc=$?; chmod 700 "$TMP/noentry"; return "$rc"; }
  HR="$TMP/homer"; mk_home "$HR"
  HOME="$HR" from_closed bash "$AL" --close-home >/dev/null 2>&1; t 'H10 from a closed folder it exits 0' 0 "$?"
  t 'H10 and closed the home' '755 644' "$(mode "$HR/drop") $(mode "$HR/drop/note")"
  sed 's/( cd \/ && find /( find /' "$L" > "$TMP/nocd"; HR="$TMP/homer2"; mk_home "$HR"
  out=$(HOME="$HR" from_closed bash "$TMP/nocd" --close-home 2>&1); t 'M2 mutation (no cd /): it exits 1' 1 "$?"
  t 'M2 and says how much is open' 1 "$(grep -c "can still write [1-9][0-9]* files or folders in $HR" <<<"$out")"
  t 'M2 and the home did stay open' '775 664' "$(mode "$HR/drop") $(mode "$HR/drop/note")"
  # H11 a group drop folder is meant to be open, so it does not count.
  HR="$TMP/homer3"; mk_home "$HR"; mkdir "$HR/inbox"; chmod 1775 "$HR/inbox"
  HOME="$HR" bash "$L" --close-home >/dev/null 2>&1; t 'H11 a sticky drop folder does not make it fail' '0 1775' "$? $(mode "$HR/inbox")"
fi
t 'H8 the update runs it, as the seat, after the launcher is in place' 1 \
  "$(awk '/replace_by_rename "\$BIN_DIR\/5dive-agent-start"/ {a=NR} /runuser -u "\$_hc_user" .*--close-home/ && a {print 1; exit}' install.sh)"

# --- C6: wired into the launcher, before nvm -------------------------------------
call=$(grep -n '^_seat_home_close "\${HOME:-}" || true$' "$L" | head -1 | cut -d: -f1)
nvm=$(grep -n '^export NVM_DIR=' "$L" | head -1 | cut -d: -f1)
t 'C6 the launcher calls it on $HOME' 1 "$([[ -n "$call" ]] && echo 1 || echo 0)"
t 'C6 before the first tool it runs (nvm)' 1 "$([[ -n "$call" && -n "$nvm" && "$call" -lt "$nvm" ]] && echo 1 || echo 0)"
t 'C6 bash -n on the launcher' 0 "$(bash -n "$L" >/dev/null 2>&1; echo $?)"

# --- M1: mutation — no setfacl, C2 goes red ---------------------------------------
if (( have_acl )); then
  mut=$(printf '%s\n' "$fn" | sed 's/command -v setfacl/false/')
  HM="$TMP/homem"; mk_home "$HM"
  ( eval "$mut"; _seat_home_close "$HM" ) >/dev/null 2>&1
  ( umask 002; mkdir "$HM/.claude/skills/new-one" )
  t 'M1 mutation (no default ACL): a later skill dir comes out 775 (C2 would be red)' 775 "$(mode "$HM/.claude/skills/new-one")"
fi

echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
