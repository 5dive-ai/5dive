#!/usr/bin/env bash
# DIVE-10950 unit harness: root never runs or follows what a seat planted in a
# seat-writable path.
#
#   C1  the shared wiki's history git dir is group-writable by design. A seat
#       plants a hook, a core.fsmonitor and a filter driver there; the hourly
#       root snapshot must not run any of them as uid 0 (DIVE-10955 confirmed
#       it did). Fix: root drops to `nobody` in the dir's group (or a private
#       store's own owner) before git or any file write into the history;
#       hooks and fsmonitor are off for every caller.
#   C2  the composer-wedge ledger: a seat swaps its entry for a link; root's
#       wedge write must replace the link, never write through it.
#   +   notify/audit-drops.log: same shape, root appends with O_NOFOLLOW.
#   E   the ledger is 2750 root:claude, so a non-root (full-trust) sender's
#       mark/clear goes through `sudo -n 5dive agent _wedge` (root-only verb);
#       with no root sudo the mark is not recorded and the wake does not fail.
#
# Arms A-C and E run as any user. Arm D is the live attack — a real root process via
# `sudo -n` — and runs wherever that works (CI runners, a dev seat with sudo);
# without it the harness says SKIP for D, and the euid seam in arm A still
# grades the drop decision.
#
# MUTANT ARMS: ROOTW_MUTANT=<name> sources a source with one guard removed; the
# harness drives itself once per mutant and each must go RED.
#   bash tests/root_write_hardening_unit.sh
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
# grading_tree's `sudo` refuses on a host whose PAM re-injects FIVE_* knobs
# (DIVE-3096). Nothing arm D runs reads one, so ROOTW_REAL_SUDO=1 opts into the
# real binary for a local live run; CI runners pass the guard as is.
if [ "${ROOTW_REAL_SUDO:-}" = 1 ]; then rsudo() { command sudo "$@"; }; else rsudo() { sudo "$@"; }; fi
SUDO_OK=0; rsudo -n true 2>/dev/null && SUDO_OK=1
cleanup() { [ -n "${TMP:-}" ] || return 0; if [ "$SUDO_OK" -eq 1 ]; then rsudo -n rm -rf "$TMP"; else rm -rf "$TMP"; fi; }
# shellcheck disable=SC2154  # rc is assigned inside the trap string
trap 'rc=$?; cleanup; [ -n "${ROOTW_MUTANT:-}" ] || echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.." || exit 1
SRC="$(pwd)/src"
SELF="$(pwd)/tests/root_write_hardening_unit.sh"

TMP="$(mktemp -d /tmp/root-writes-unit.XXXXXX)"
chmod 755 "$TMP"   # `nobody` (the drop) must reach the fixture, as it reaches /var/lib/5dive

MEM_SRC=$(cat "$SRC/cmd_memory.sh"); ST_SRC=$(cat "$SRC/lib/state.sh"); AU_SRC=$(cat "$SRC/lib/audit.sh")
mutate() { # <var> <exact line> <replacement> — refuse if the line is not there
  local cur="${!1}"
  [[ $'\n'"$cur"$'\n' == *$'\n'"$2"$'\n'* ]] || { echo "MUTANT DID NOT APPLY: $ROOTW_MUTANT" >&2; exit 3; }
  printf -v "$1" '%s' "$(F="$2" R="$3" python3 -c 'import os,sys; s=sys.stdin.read(); print(s.replace(os.environ["F"]+"\n", os.environ["R"]+"\n", 1), end="")' <<<"$cur")"
}
case "${ROOTW_MUTANT:-}" in
  "") ;;
  no-config-wall) mutate MEM_SRC '  _memory_hist_config_clean "$store" || return 1' '  :' ;;
  no-drop)      mutate MEM_SRC '  [ "$(_memory_hist_euid)" = 0 ] || return 0' '  return 0' ;;
  hooks-on)     mutate MEM_SRC '            -c core.hooksPath=/dev/null -c core.fsmonitor=false \' '            \' ;;
  no-delegate)  mutate ST_SRC '    printf '"'"'%s'"'"' "$excerpt" | _wedge_via_root mark "$seat" "$chars" "$disp"' '    :' ;;
  clear-no-delegate) mutate ST_SRC '    _wedge_via_root clear "$seat" </dev/null' '    :' ;;
  wedge-follow) mutate ST_SRC '  t=$(mktemp "${d}/.${seat}.XXXXXX" 2>/dev/null) || return 0' '  t="${d}/${seat}"' ;;
  audit-follow) mutate AU_SRC '  [[ -L "$drops" ]] && return 0' '  :'
                mutate AU_SRC '  printf '"'"'%s\n'"'"' "$note" | ( umask 002; dd of="$drops" oflag=append,nofollow conv=notrunc status=none ) 2>/dev/null || true' '  printf '"'"'%s\n'"'"' "$note" >> "$drops"' ;;
  *) echo "unknown mutant $ROOTW_MUTANT" >&2; exit 3 ;;
esac
printf '%s\n' "$MEM_SRC" > "$TMP/mem.sh"; printf '%s\n' "$ST_SRC" > "$TMP/state.sh"; printf '%s\n' "$AU_SRC" > "$TMP/audit.sh"

# One loader for this shell and for the root driver in arm D.
cat > "$TMP/load.sh" <<EOF
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh; do source "$SRC/\$f"; done
source "$TMP/mem.sh"; source "$TMP/state.sh"; source "$TMP/audit.sh"
box_projects_root() { echo "$TMP/no-projects"; }
JSON_MODE=0
EOF
export REGISTRY="$TMP/no-registry.json" STATE_DIR="$TMP/state" FIVEDIVE_WIKI_ROOT="$TMP/wiki"
mkdir -p "$STATE_DIR"
# shellcheck source=/dev/null
source "$TMP/load.sh"
set +e
unset MEMORY_HISTORY MEMORY_HISTORY_MAX_KB

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "  ok   — $1"; }
bad()  { FAIL=$((FAIL+1)); echo "  FAIL — $1"; }
check(){ if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (want '$3', got '$2')"; fi; }
ME=$(id -u); MYG=$(id -g); NB=$(id -u nobody 2>/dev/null || echo 65534)

echo "== A: who git runs as (euid seam) =="
WIKI="$TMP/wiki"; mkdir -p "$WIKI"; chmod 2775 "$WIKI"; printf '# index\n' > "$WIKI/index.md"
PRIV="$TMP/priv"; mkdir -p "$PRIV/.5dive-history"; chmod 700 "$PRIV" "$PRIV/.5dive-history"
check "not root: as is" "$(_memory_hist_runas "$WIKI")" ""
( _memory_hist_euid() { echo 0; }
  check "root, group-writable wiki with no history yet: nobody in its group" "$(_memory_hist_runas "$WIKI")" "$NB:$MYG"
  check "root, a seat-owned private history: that owner" "$(_memory_hist_runas "$PRIV")" "$ME:$MYG"
  ln -s "$PRIV/.5dive-history" "$TMP/lnk-store-hist"; mkdir -p "$TMP/lnk"; mv "$TMP/lnk-store-hist" "$TMP/lnk/.5dive-history"
  check "root, a history that is a link: nobody" "$(_memory_hist_runas "$TMP/lnk")" "$NB:$(stat -c %g "$TMP/lnk/.5dive-history")"
  echo "PASS=$PASS FAIL=$FAIL" > "$TMP/a.count" )
. "$TMP/a.count"

echo "== B: what a seat plants in the shared history never runs for the next seat =="
printf 'A page.\n' > "$WIKI/page.md"
r=$(_memory_hist_commit "$WIKI" "first"); [ -n "$r" ] && ok "the wiki history begins ($r)" || bad "no first commit"
GD="$WIKI/.5dive-history"
mkdir -p "$GD/hooks"
printf '#!/bin/sh\nid -u >> %s/proof-hook\n' "$TMP" > "$GD/hooks/post-commit"; chmod 775 "$GD/hooks/post-commit"
echo more >> "$WIKI/page.md"
r=$(_memory_hist_commit "$WIKI" "second"); [ -n "$r" ] && ok "the commit still lands with a hook planted ($r)" || bad "second commit failed"
check "the planted post-commit hook did not run" "$([ -e "$TMP/proof-hook" ] && echo ran || echo no)" "no"
printf '#!/bin/sh\nid -u >> %s/proof-fsmon\n' "$TMP" > "$TMP/fsmon.sh"; chmod 755 "$TMP/fsmon.sh"
printf '#!/bin/sh\nid -u >> %s/proof-filter\nexec cat\n' "$TMP" > "$TMP/filter.sh"; chmod 755 "$TMP/filter.sh"
printf '[core]\n\tfsmonitor = %s/fsmon.sh\n[filter "pwn"]\n\tclean = %s/filter.sh\n' "$TMP" "$TMP" >> "$GD/config"
printf '*.md filter=pwn\n' > "$WIKI/.gitattributes"
echo seat-edit >> "$WIKI/page.md"
check "control: the planted filter IS live for a raw git in that history" "$(cd "$WIKI" && GIT_DIR="$GD" GIT_WORK_TREE="$WIKI" git -c safe.directory='*' add -A >/dev/null 2>&1; [ "$(grep -cx "$ME" "$TMP/proof-filter" 2>/dev/null)" -ge 1 ] 2>/dev/null && echo live || echo dead)" "live"
rm -f "$TMP"/proof-*
_memory_hist_commit "$WIKI" "seat edit" >/dev/null 2>&1
check "the next seat's memory commit refuses that config" "$?" "1"
check "and neither the planted fsmonitor nor the filter ran" "$(ls "$TMP"/proof-* 2>/dev/null | wc -l)" "0"

echo "== C: the wedge ledger replaces a planted link, never writes through it =="
WD="$(_wedge_dir)"; mkdir -p "$WD"; chmod 2770 "$WD"       # the old, seat-writable mode
ln -s "$TMP/c2-target" "$WD/seatx"
_wedge_mark seatx 12 " /home/agent-x/x.so" residual
check "the link's target was not written" "$([ -e "$TMP/c2-target" ] && echo written || echo no)" "no"
check "the entry is a regular file now" "$([ -f "$WD/seatx" ] && [ ! -L "$WD/seatx" ] && echo file || echo other)" "file"
check "the entry holds the mark" "$(cut -d $'\x1f' -f2,3 "$WD/seatx" | tr $'\x1f' ' ')" "12 residual"
check "the ledger dir is no longer group-writable" "$(( 0$(stat -c %a "$WD") & 020 ))" "0"
check "the entry is not group-writable" "$(( 0$(stat -c %a "$WD/seatx") & 022 ))" "0"
check "no temp file left" "$(find "$WD" -name '.seatx.*' | wc -l)" "0"
ln -s /etc/hostname "$WD/seaty"
_wedge_read seaty >/dev/null; check "_wedge_read refuses a link" "$?" "1"
_wedge_mark "../escape" 1 x residual
check "a seat name with a slash is refused" "$([ -e "$STATE_DIR/escape" ] && echo written || echo no)" "no"

echo "== E: a non-root sender against a ledger it cannot write goes through root =="
# The quinn reject at it1: a full-trust seat runs `agent send` as itself, and a
# 2750 root:claude ledger refused its mark/clear silently. The seat's view of the
# real dir is r-x, so the fixture dir is 550. `sudo` is stubbed as what a
# full-trust seat's `sudo -n` is: root running the verb, whose own write is
# made possible here by lending the owner write for the length of that call.
(
  PASS=0; FAIL=0   # this arm's own counts; added to the outer ones below
  export STATE_DIR="$TMP/state-e"; WE="$TMP/state-e/composer-wedge"
  mkdir -p "$WE"; chmod 550 "$WE"
  : > "$TMP/e-argv"
  sudo() {
    printf '%s\n' "$*" >> "$TMP/e-argv"
    [ "${E_SUDO_DENY:-0}" = 1 ] && return 1
    [ "$1 $2 $3 $4" = "-n /usr/local/bin/5dive agent _wedge" ] || return 1
    shift 4
    ( require_root() { :; }; chmod u+w "$WE"; cmd_agent_wedge "$@"; r=$?; chmod u-w "$WE"; exit $r )
  }
  _wedge_mark seate 7 "--help -x the text" residual
  check "E1 the mark landed through root" "$(cut -d $'\x1f' -f2- "$WE/seate" 2>/dev/null | tr $'\x1f' '|')" "7|residual|--help -x the text"
  check "E2 the excerpt went on stdin, not argv" "$(grep -c -- 'the text' "$TMP/e-argv")" "0"
  check "E3 the delegated argv is the root verb" "$(head -1 "$TMP/e-argv")" "-n /usr/local/bin/5dive agent _wedge mark seate 7 residual"
  _wedge_clear seate
  check "E4 the clear landed through root" "$([ -e "$WE/seate" ] && echo still || echo gone)" "gone"
  n=$(wc -l < "$TMP/e-argv"); _wedge_clear nobody-marked
  check "E5 a clear with no entry costs no sudo" "$(wc -l < "$TMP/e-argv")" "$n"
  E_SUDO_DENY=1 _wedge_mark seatf 3 x residual; r=$?
  check "E6 no root sudo: the mark is not recorded, and the wake is not failed" "$r $([ -e "$WE/seatf" ] && echo written || echo none)" "0 none"
  ( cmd_agent_wedge mark seatg 1 residual </dev/null ) >/dev/null 2>&1; r=$?
  check "E7 the verb itself refuses a non-root caller" "$([ "$r" -ne 0 ] && echo refused || echo ran) $([ -e "$WE/seatg" ] && echo written || echo none)" "refused none"
  ( require_root() { :; }; chmod u+w "$WE"; cmd_agent_wedge mark ../seatg 1 residual </dev/null ) >/dev/null 2>&1; r1=$?
  ( require_root() { :; }; cmd_agent_wedge mark seatg 1x residual </dev/null ) >/dev/null 2>&1; r2=$?
  chmod u-w "$WE"
  check "E8 the verb refuses a path seat and a non-count" "$( { [ "$r1" -ne 0 ] && [ "$r2" -ne 0 ]; } && echo refused || echo "accepted($r1,$r2)") $(ls -A "$WE" | wc -l)" "refused 0"
  echo "$PASS $FAIL" > "$TMP/e-count"
)
# Arithmetic on the counter itself, never `FAIL=$x`: the harness-verdict probe
# only recognises a verdict variable whose every assignment has that shape.
read -r EP EF < "$TMP/e-count" 2>/dev/null || { EP=0; EF=1; echo "  FAIL — arm E did not finish"; }
PASS=$((PASS+EP)); FAIL=$((FAIL+EF))

echo "== C': the audit drop note never appends through a link =="
mkdir -p "$TMP/audit/notify"; chmod 2770 "$TMP/audit/notify"
ln -s "$TMP/au-target" "$TMP/audit/notify/audit-drops.log"
( export AUDIT_LOG="$TMP/audit/agent-audit.log"; _audit_sourced_caller_fence() { return 1; }
  _audit_note_drop '{"cmd":" /home/agent-x/x.so "}' probe )
check "the link's target was not created" "$([ -e "$TMP/au-target" ] && echo written || echo no)" "no"
rm -f "$TMP/audit/notify/audit-drops.log"
( export AUDIT_LOG="$TMP/audit/agent-audit.log"; _audit_sourced_caller_fence() { return 1; }
  _audit_note_drop '{"cmd":"x"}' probe )
check "a real drop note still lands" "$(jq -r .reason "$TMP/audit/notify/audit-drops.log" 2>/dev/null)" "probe"
check "and is group-writable for the next seat" "$(( 0$(stat -c %a "$TMP/audit/notify/audit-drops.log") & 020 ))" "16"

echo "== D: the live attack — a real root process =="
if [ "$SUDO_OK" -ne 1 ]; then
  echo "  SKIP — no usable passwordless sudo here (or env isolation refused it; ROOTW_REAL_SUDO=1 opts in); arm A's seam grades the decision"
else
  # Everything arm B planted (hook, fsmonitor, filter) is still there. Root is
  # graded with the config wall REMOVED, so this proves the drop alone.
  cat > "$TMP/drive.sh" <<EOF
export REGISTRY="$REGISTRY" STATE_DIR="$STATE_DIR" FIVEDIVE_WIKI_ROOT="$WIKI"
source "$TMP/load.sh"
case "\$1" in
  wiki)  _memory_hist_commit "$WIKI" "periodic snapshot" ;;
  wedge) _wedge_mark seatz 9 " /home/agent-x/x.so" residual ;;
  verb)  printf '%s' " /home/agent-x/v.so" | cmd_agent_wedge mark seatv 4 residual
         cmd_agent_wedge clear seatz ;;
esac
EOF
  printf '_memory_hist_config_clean() { return 0; }\n' >> "$TMP/load.sh"
  echo root-edit >> "$WIKI/page.md"
  r=$(rsudo -n bash "$TMP/drive.sh" wiki 2>/dev/null)
  sed -i '$d' "$TMP/load.sh"
  [ -n "$r" ] && ok "root's snapshot still commits ($r)" || bad "root's snapshot made no commit"
  roots=$(cat "$TMP"/proof-* 2>/dev/null | grep -cx 0)
  check "no planted hook / fsmonitor / filter ran as uid 0" "$roots" "0"
  check "root left nothing root-owned in the history" "$(find "$GD" -uid 0 | wc -l)" "0"
  ln -s "$TMP/c2-root-target" "$WD/seatz"
  rsudo -n bash "$TMP/drive.sh" wedge
  check "root's wedge write did not follow the link" "$([ -e "$TMP/c2-root-target" ] && echo written || echo no)" "no"
  # Read the ledger AS ROOT: root's mark makes it 2750 root:claude, and where
  # group claude exists and the runner is not in it (an installed-host CI
  # runner) the runner cannot even look inside, so a runner-side read says
  # "other" about a mark that landed, and "gone" about any entry at all.
  check "root's entry is a regular file" "$(rsudo -n bash -c '[ -f "$1" ] && [ ! -L "$1" ] && echo file || echo other' _ "$WD/seatz")" "file"
  rsudo -n ln -s "$TMP/c2-verb-target" "$WD/seatv"   # root's mark made the ledger 2750 root-owned
  rsudo -n bash "$TMP/drive.sh" verb
  check "the root verb's mark replaced a link, did not follow it" "$([ -e "$TMP/c2-verb-target" ] && echo written || echo no) $(rsudo -n bash -c '[ -L "$1" ] || cut -d $'"'"'\x1f'"'"' -f2,3 "$1"' _ "$WD/seatv" 2>/dev/null | tr $'\x1f' ' ')" "no 4 residual"
  check "the root verb's clear removed the entry" "$(rsudo -n bash -c '{ [ -e "$1" ] || [ -L "$1" ]; } && echo still || echo gone' _ "$WD/seatz")" "gone"
fi

echo
echo "root-write hardening: $PASS pass, $FAIL fail${ROOTW_MUTANT:+ (mutant: $ROOTW_MUTANT)}"
[ -n "${ROOTW_MUTANT:-}" ] && { [ "$FAIL" -eq 0 ]; exit $?; }

echo "== mutant arms: each guard removed must turn this harness RED =="
MPASS=0; MFAIL=0
for m in no-drop no-config-wall hooks-on wedge-follow audit-follow no-delegate clear-no-delegate; do
  mout=$(ROOTW_MUTANT="$m" bash "$SELF" 2>&1); mrc=$?
  if [ "$mrc" -eq 3 ]; then MFAIL=$((MFAIL+1)); echo "  FAIL — mutant $m did not apply"
  elif [ "$mrc" -ne 0 ]; then MPASS=$((MPASS+1)); echo "  ok   — mutant $m goes red ($(grep -c '  FAIL' <<<"$mout") arm(s))"
  else MFAIL=$((MFAIL+1)); echo "  FAIL — mutant $m stayed GREEN"; fi
done
echo "mutants: $MPASS red, $MFAIL survived"
[ "$FAIL" -eq 0 ] && [ "$MFAIL" -eq 0 ]
