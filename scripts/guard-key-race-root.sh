#!/usr/bin/env bash
# DIVE-10817 — real-root arm for the guard `key` step (not run by CI: needs root).
# Root rewrites the key file of an unprivileged account (nobody) while that
# account swaps the file for a symlink to a root-only path just before the
# write, on block and on undo. Fixed tree: "no-file-outside-home" twice.
# `mutant` replays the pre-fix root write and must print OUTSIDE-FILE-CREATED.
# Run: sudo bash scripts/guard-key-race-root.sh [src/cmd_guard.sh] [fixed|mutant]
# Writes only under a fresh /var/tmp/dive10817.* dir, removed at the end.
set -u
[[ $EUID -eq 0 ]] || { echo "needs root: sudo bash $0" >&2; exit 2; }
SRCF="${1:-$(dirname "$0")/../src/cmd_guard.sh}"; MODE="${2:-fixed}"
R=$(mktemp -d /var/tmp/dive10817.XXXXXX); chmod 755 "$R"
HOME_N="$R/home"; mkdir -p "$HOME_N/.ssh" "$R/rootonly"; chmod 700 "$R/rootonly"
ssh-keygen -q -t ed25519 -N '' -C mallory -f "$R/k" >/dev/null
{ echo "# keys"; cat "$R/k.pub"; printf '\n\n'; } >"$HOME_N/.ssh/authorized_keys"
chown -R nobody:nogroup "$HOME_N"; chmod 600 "$HOME_N/.ssh/authorized_keys"
cp "$HOME_N/.ssh/authorized_keys" "$R/before"
FP=$(ssh-keygen -l -E sha256 -f "$R/k.pub" | awk '{print $2}')
source "$SRCF"
_guard_passwd_lines() { printf 'nobody:x:65534:65534::%s:/usr/sbin/nologin\n' "$HOME_N"; }
F="$HOME_N/.ssh/authorized_keys"; T="$R/rootonly/PWNED"
# 1) the plain path, real setpriv: block, then undo, byte for byte, owner+mode kept
_guard_key_rewrite "$F" "$FP" 77 off; rc1=$?
grep -q "^#5dive-guard:77 ssh-ed25519" "$F"; off=$?
_guard_key_rewrite "$F" "$FP" 77 on; rc2=$?
cmp -s "$F" "$R/before"; same=$?
own=$(stat -c '%U:%G %a' "$F")
echo "PLAIN block_rc=$rc1 line_off=$((off==0)) undo_rc=$rc2 byte_for_byte=$((same==0)) owner_mode='$own'"
# 2) the race: the account swaps the file for a link to a root-only path just before the write
if [[ "$MODE" == mutant ]]; then _guard_as() { shift 2; "$@"; }; fi   # pre-fix: root does it
eval "_real_as() $(declare -f _guard_as | tail -n +2)"
_guard_as() {
  if [[ "$3" == tee ]]; then
    setpriv --reuid=65534 --regid=65534 --clear-groups -- sh -c 'mv "$1" "$1.real" && ln -s "$2" "$1"' _ "$F" "$T"
  fi
  _real_as "$@"
}
_guard_key_rewrite "$F" "$FP" 78 off 2>/dev/null; rc3=$?
if [[ -e "$T" ]]; then echo "RACE rc=$rc3 OUTSIDE-FILE-CREATED $(stat -c '%U:%G' "$T") lines=$(wc -l <"$T")"; else echo "RACE rc=$rc3 no-file-outside-home"; fi
# 3) the undo path, same race (Undo tap / 24h timer)
rm -f "$F"; mv "$F.real" "$F"; _guard_as() { _real_as "$@"; }
_guard_key_rewrite "$F" "$FP" 79 off >/dev/null 2>&1
_guard_as() {
  if [[ "$3" == tee ]]; then
    setpriv --reuid=65534 --regid=65534 --clear-groups -- sh -c 'mv "$1" "$1.real" && ln -s "$2" "$1"' _ "$F" "$T.undo"
  fi
  _real_as "$@"
}
_guard_key_rewrite "$F" "$FP" 79 on 2>/dev/null; rc4=$?
if [[ -e "$T.undo" ]]; then echo "UNDO-RACE rc=$rc4 OUTSIDE-FILE-CREATED"; else echo "UNDO-RACE rc=$rc4 no-file-outside-home"; fi
rm -rf "$R"
