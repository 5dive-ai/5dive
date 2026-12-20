#!/usr/bin/env bash
# DIVE-11063: /proc hidepid on every box, from the root posture pass.
#   * a box with plain /proc gets group 5dive-proc (claude, polkitd, admin
#     seats; a standard seat is dropped), an fstab line with its numeric gid,
#     and a live remount; a second pass changes nothing and prints nothing
#   * an existing /proc line in fstab is replaced, not duplicated; other lines
#     and comments are kept
#   * a kernel that refuses `invisible` gets hidepid=2
#   * `off` in /etc/5dive/proc-hidepid takes our fstab line out and remounts
#     hidepid=0
#   * a failed groupadd touches neither fstab nor the mount
#   * proc_blind_to: root, self and a group member see; anyone else is blind,
#     and _sup_true_poller_count then says n/a, never 0
# Isolation: src/ sourced with OS seams; no mount, no group is touched.
# Run: bash tests/proc_hide_unit.sh
set -uo pipefail
# DIVE-2211: name the tree this harness grades (tests/lib/grading_tree.sh).
# Three-state: if the helper is unreachable (a staged copy that did not carry
# tests/lib/), the log says NO TREE WAS NAMED rather than falling silent, and a
# `set -e` harness is not killed by a failed source.
# NOTE the absence of `2>/dev/null`. Redirecting the source's stderr would also
# swallow the helper's own stderr line, which IS the payload.
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
cd "$(dirname "$0")/.."
TMP="$(mktemp -d /tmp/proc-hide-unit.XXXXXX)"
trap 'rc=$?; rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh; do
  # shellcheck source=/dev/null
  source "src/$f"
done
set +e
PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }
check() { if [[ "$2" == "$3" ]]; then ok_t "$1"; else bad_t "$1" "want [$3] got [$2]"; fi; }

OS="$TMP/os"
reset_os() {
  rm -rf "$OS"; mkdir -p "$OS/groups"
  printf '%s\n' claude polkitd agent-main agent-quinn > "$OS/users"
  printf 'UUID=abc / ext4 defaults 0 1\n# keep me\n' > "$OS/fstab"
  printf 'sysfs /sys sysfs rw,nosuid 0 0\nproc /proc proc rw,nosuid,nodev,noexec,relatime 0 0\n' > "$OS/mounts"
  : > "$OS/remounts"
}
_sp_group_exists() { [[ -f "$OS/groups/$1" ]]; }
_sp_groupadd()     { [[ -z "${FAKE_GROUPADD_FAILS:-}" ]] && : > "$OS/groups/$1"; }
_sp_members()      { cat "$OS/groups/$1" 2>/dev/null; }
_sp_member_add()   { printf '%s\n' "$1" >> "$OS/groups/$2"; }
_sp_member_del()   { grep -vxF "$1" "$OS/groups/$2" > "$OS/tmp"; mv "$OS/tmp" "$OS/groups/$2"; }
_sp_user_exists()  { grep -qxF "$1" "$OS/users"; }
_ph_gid()          { [[ -f "$OS/groups/$1" ]] && echo 997; }
_ph_remount() {
  printf '%s\n' "$1" >> "$OS/remounts"
  [[ -n "${FAKE_NO_INVISIBLE:-}" && "$1" == *invisible* ]] && return 1
  sed -i "s|^proc /proc proc .*|proc /proc proc rw,nosuid,nodev,noexec,relatime,$1 0 0|" "$OS/mounts"
}
export PROC_FSTAB="$OS/fstab" PROC_MOUNTS="$OS/mounts" PROC_HIDEPID_FILE="$OS/off"
REG='{"agents":{"main":{"isolation":"admin"},"quinn":{"isolation":"standard"}}}'

# T1 fresh box
reset_os; printf 'agent-quinn\n' > "$OS/groups/5dive-proc.pre"
proc_hide_reconcile --quiet "$REG" > "$TMP/out"; out=$(cat "$TMP/out")
check "T1 state on" "$PH_STATE" on
check "T1 members: claude, polkitd, admin seat" "$(sort "$OS/groups/5dive-proc" | tr '\n' ' ')" "agent-main claude polkitd "
check "T1 fstab line with numeric gid" "$(grep -c '^proc /proc proc defaults,nosuid,nodev,noexec,hidepid=invisible,gid=997 0 0$' "$OS/fstab")" 1
check "T1 other fstab lines kept" "$(grep -c 'UUID=abc\|# keep me' "$OS/fstab")" 2
check "T1 live remount" "$(cat "$OS/remounts")" "hidepid=invisible,gid=997"
[[ "$out" == *"proc hidepid (DIVE-11063): on"* ]] && ok_t "T1 says what changed" || bad_t "T1 says what changed" "$out"
# T2 idempotent
cp "$OS/fstab" "$OS/fstab.1"
out=$(proc_hide_reconcile --quiet "$REG")
check "T2 second pass prints nothing" "$out" ""
check "T2 fstab unchanged" "$(cmp -s "$OS/fstab" "$OS/fstab.1" && echo same)" same
check "T2 no second remount" "$(wc -l < "$OS/remounts" | tr -d ' ')" 1
# T3 standard seat dropped
printf 'agent-quinn\n' >> "$OS/groups/5dive-proc"
proc_hide_reconcile --quiet "$REG" >/dev/null
check "T3 a standard seat is dropped" "$(grep -c agent-quinn "$OS/groups/5dive-proc")" 0
# T4 existing /proc line replaced
reset_os; printf 'proc /proc proc defaults 0 0\n' >> "$OS/fstab"
proc_hide_reconcile --quiet "$REG" >/dev/null
check "T4 one /proc line" "$(awk '$2=="/proc"' "$OS/fstab" | wc -l | tr -d ' ')" 1
check "T4 one tag" "$(grep -cF "$PROC_FSTAB_TAG" "$OS/fstab")" 1
# T5 old kernel
reset_os
FAKE_NO_INVISIBLE=1 proc_hide_reconcile --quiet "$REG" >/dev/null
check "T5 falls back to hidepid=2" "$(tail -1 "$OS/remounts")" "hidepid=2,gid=997"
check "T5 state on" "$PH_STATE" on
FAKE_NO_INVISIBLE=1 proc_hide_reconcile --quiet "$REG" >/dev/null
check "T5 hidepid=2 counts as on (no remount loop)" "$(wc -l < "$OS/remounts" | tr -d ' ')" 2
# T6 opt out
reset_os; proc_hide_reconcile --quiet "$REG" >/dev/null
echo off > "$OS/off"
proc_hide_reconcile --quiet "$REG" >/dev/null; proc_hide_reconcile --quiet "$REG" >/dev/null
check "T6 state off" "$PH_STATE" off
check "T6 fstab line gone" "$(grep -c '/proc\|DIVE-11063' "$OS/fstab")" 0
check "T6 remounted hidepid=0" "$(tail -1 "$OS/remounts")" "hidepid=0"
check "T6 other lines kept" "$(grep -c 'UUID=abc\|# keep me' "$OS/fstab")" 2
# T7 groupadd fails
reset_os
FAKE_GROUPADD_FAILS=1 proc_hide_reconcile --quiet "$REG" >/dev/null; rc=$?
check "T7 rc 1" "$rc" 1
check "T7 fstab untouched" "$(grep -c '/proc' "$OS/fstab")" 0
check "T7 no remount" "$(wc -c < "$OS/remounts" | tr -d ' ')" 0
# T8 no /proc mount at all (a container without one)
reset_os; printf 'sysfs /sys sysfs rw 0 0\n' > "$OS/mounts"
proc_hide_reconcile --quiet "$REG" >/dev/null; rc=$?
check "T8 unsupported, rc 0" "$PH_STATE/$rc" "unsupported/0"
check "T8 fstab untouched" "$(grep -c '/proc' "$OS/fstab")" 0

# T10 the harness switch: nothing is read or written
reset_os
FIVEDIVE_PROC_HIDEPID=skip proc_hide_reconcile "$REG" >/dev/null
check "T10 skip: state skipped, no group, no fstab, no remount" "$PH_STATE/$( [[ -f $OS/groups/5dive-proc ]] && echo g)$(grep -c /proc "$OS/fstab")/$(wc -c < "$OS/remounts" | tr -d ' ')" "skipped/0/0"
# T11 wired into the root posture pass
[[ "$(declare -f secrets_posture_reconcile)" == *proc_hide_reconcile* ]] && ok_t "T11 secrets_posture_reconcile runs it (install + every root tick)" || bad_t "T11 not wired"

# T9 proc_blind_to / the supervisor's poller count
reset_os; proc_hide_reconcile --quiet "$REG" >/dev/null
blind() { ( id() { case "$1" in -un) echo agent-quinn ;; -G) echo "${FAKE_GROUPS:-1001}" ;; esac; }; proc_blind_to "$1" && echo blind || echo sees ); }
if (( EUID == 0 )); then
  check "T9 root sees everyone" "$(proc_blind_to agent-main && echo blind || echo sees)" sees
  ok_t "T9 non-root arms skipped as root"
else
  check "T9 a standard seat is blind to another seat" "$(blind agent-main)" blind
  check "T9 ... but sees itself" "$(blind agent-quinn)" sees
  check "T9 a member of the group sees" "$(FAKE_GROUPS='1001 997' blind agent-main)" sees
  printf 'proc /proc proc rw,nosuid,nodev,noexec,relatime 0 0\n' > "$OS/mounts"
  check "T9 no hidepid: nobody is blind" "$(blind agent-main)" sees
  proc_hide_reconcile --quiet "$REG" >/dev/null
  source src/cmd_supervisor.sh 2>/dev/null; set +e
  out=$( id() { case "$1" in -un) echo agent-quinn ;; -G) echo 1001 ;; esac; }; getent() { return 0; }; pgrep() { return 1; }; _sup_true_poller_count main claude )
  check "T9 poller count from a blind seat is n/a, not 0" "$out" "n/a"
fi

printf '\n%d pass, %d fail\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
