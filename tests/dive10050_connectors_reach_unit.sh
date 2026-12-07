#!/usr/bin/env bash
# DIVE-10050: a key saved in Settings > Tools must reach every agent.
# On wavy-bloom the connectors dir sat at 700 root:claude: root's `tool ls`
# said retell connected, every agent read nothing (the BASH_ENV shim's -r guard
# is silent) and told the owner to add a key the box already had.
#   A  connectors_reach_reconcile reopens a 700 dir to group r-x and a 600
#      tools.sh to group r, clears world bits, says what it changed once, and a
#      second pass changes nothing and says nothing
#   B  it keeps the setgid bit, never touches a key file, never follows a symlink
#   C  an ACL that holds the group out (group::--- under a mask) is reopened
#   D  secrets_posture_reconcile (install/upgrade + every root heartbeat tick)
#      and _tool_rewrite (every key save) both run it
#   E  connectors_reach_blocker names the first part a caller cannot pass
#   F  a seat's `tool ls` says "unreadable" (connected:null), not connected:false
#   G  doctor names each blocked non-sandboxed seat and the path part; --fix
#      reopens it and re-asks
# Isolation: src/ sourced against a throwaway dir; no root, no network.
# Run: bash tests/dive10050_connectors_reach_unit.sh
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; chmod -R u+rwx "${TMP:-/nonexistent}" 2>/dev/null; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
TMP="$(mktemp -d /tmp/dive10050-unit.XXXXXX)"
export FIVEDIVE_CONNECTOR_DIR="$TMP/connectors"
export FIVEDIVE_TAILSCALE_BIN="$TMP/no-tailscale"
# The workspace group is the runner's own primary group: no chgrp needed, and
# the reconcile's "group is right" branch is the real one.
export AGENT_SHARED_GROUP; AGENT_SHARED_GROUP="$(id -gn)"

for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh cmd_tool.sh; do
  # shellcheck source=/dev/null
  source "src/$f"
done
TOOLS_WRITE_LOCK="$TMP/lock"
TOOL_GCLOUD_CONFIG="$TMP/gcloud"
require_root() { :; }
set +e

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }
C="$FIVEDIVE_CONNECTOR_DIR"; T="$C/tools.sh"
mode() { stat -c %a "$1"; }
fresh() {   # the wavy-bloom shape: dir 700, tools.sh 640, a key file 600
  chmod -R u+rwx "$C" 2>/dev/null; rm -rf "$C"; mkdir -p "$C"
  printf "export RETELL_API_KEY='k'\n" > "$T"; chmod 640 "$T"
  printf 'K=v\n' > "$C/anthropic.env"; chmod 600 "$C/anthropic.env"
  chmod 700 "$C"
}

echo "== A: a 700 dir is reopened, once =="
fresh
out=$(connectors_reach_reconcile 2>&1); rc=$?
[[ $rc -eq 0 && "$(mode "$C")" == 750 ]] && ok_t "A dir 700 -> 750, rc 0" || bad_t "A dir" "rc=$rc mode=$(mode "$C") $out"
[[ "$out" == *"connectors reach (DIVE-10050)"*"$C (now 750"* ]] && ok_t "A it says which path it reopened" || bad_t "A summary" "$out"
out=$(connectors_reach_reconcile 2>&1); rc=$?
[[ $rc -eq 0 && -z "$out" ]] && ok_t "A second pass: rc 0, says nothing" || bad_t "A second pass" "rc=$rc $out"
connectors_reach_reconcile >/dev/null 2>&1; [[ "$SP_REACH" == 0 ]] && ok_t "A second pass: SP_REACH=0" || bad_t "A SP_REACH" "$SP_REACH"
chmod 600 "$T"; chmod 755 "$C"
connectors_reach_reconcile >/dev/null 2>&1
[[ "$(mode "$T")" == 640 && "$(mode "$C")" == 750 && "$SP_REACH" == 2 ]] \
  && ok_t "A tools.sh 600 -> 640 and a world-readable dir loses o (755 -> 750)" || bad_t "A tools/world" "tools=$(mode "$T") dir=$(mode "$C") n=$SP_REACH"
chmod 644 "$T"; connectors_reach_reconcile >/dev/null 2>&1
[[ "$(mode "$T")" == 640 ]] && ok_t "A a world bit on tools.sh is cleared (644 -> 640)" || bad_t "A tools world" "$(mode "$T")"

echo "== B: setgid kept, key files and symlinks untouched =="
fresh; chmod 2700 "$C"
connectors_reach_reconcile >/dev/null 2>&1
[[ "$(mode "$C")" == 2750 ]] && ok_t "B setgid dir 2700 -> 2750" || bad_t "B setgid" "$(mode "$C")"
[[ "$(mode "$C/anthropic.env")" == 600 ]] && ok_t "B a 600 key file next to tools.sh is not widened" || bad_t "B key widened" "$(mode "$C/anthropic.env")"
fresh; printf 'x\n' > "$TMP/elsewhere"; chmod 600 "$TMP/elsewhere"; rm -f "$T"; ln -s "$TMP/elsewhere" "$T"
connectors_reach_reconcile >/dev/null 2>&1
[[ "$(mode "$TMP/elsewhere")" == 600 ]] && ok_t "B a symlinked tools.sh is never followed" || bad_t "B followed file link" "$(mode "$TMP/elsewhere")"
mkdir -p "$TMP/realdir"; chmod 700 "$TMP/realdir"
( FIVEDIVE_CONNECTOR_DIR="$TMP/linkdir" CONNECTORS_DIR="$TMP/linkdir"; ln -s "$TMP/realdir" "$TMP/linkdir"; connectors_reach_reconcile >/dev/null 2>&1 )
[[ "$(mode "$TMP/realdir")" == 700 ]] && ok_t "B a symlinked connectors dir is never followed" || bad_t "B followed dir link" "$(mode "$TMP/realdir")"
( CONNECTORS_DIR="$TMP/absent"; connectors_reach_reconcile >/dev/null 2>&1 ); rc=$?
[[ $rc -eq 0 && ! -e "$TMP/absent" ]] && ok_t "B no connectors dir: no-op, rc 0, nothing created" || bad_t "B absent dir" "rc=$rc"

echo "== C: an ACL that holds the group out =="
fresh; chmod 750 "$C"
if command -v setfacl >/dev/null && setfacl -m "u:$(id -un):r,g::---" "$T" 2>/dev/null; then
  connectors_reach_reconcile >/dev/null 2>&1
  acl=$(_sp_acl_group "$T")
  [[ "${acl% *}" == r* && "${acl#* }" == r* ]] && ok_t "C group::--- under a mask -> group r, mask r ($acl)" || bad_t "C acl" "$acl"
  [[ "$(getfacl -cp "$T" 2>/dev/null | grep -c '^user:[^:]')" == 1 ]] && ok_t "C the named-user entry is left as it was" || bad_t "C named entry" "$(getfacl -cp "$T" 2>&1)"
  out=$(connectors_reach_reconcile 2>&1)
  [[ -z "$out" ]] && ok_t "C second pass over the ACL says nothing" || bad_t "C acl second pass" "$out"
else
  printf 'skip - C needs setfacl on an ACL-capable filesystem\n'
fi

echo "== D: wired into the posture reconcile and every key save =="
body=$(declare -f secrets_posture_reconcile)
[[ "$body" == *connectors_reach_reconcile* ]] && ok_t "D secrets_posture_reconcile runs it (install/upgrade, every root heartbeat tick)" || bad_t "D reconcile not wired"
fresh
out=$( ( printf 'newkey\n' | cmd_tool set retell ) 2>&1 ); rc=$?
[[ $rc -eq 0 && "$(mode "$C")" == 750 ]] && ok_t "D tool set into a 700 dir saves the key AND reopens the dir" || bad_t "D tool set heal" "rc=$rc mode=$(mode "$C") $out"
grep -q "RETELL_API_KEY='newkey'" "$T" && ok_t "D the key itself landed" || bad_t "D key missing" "$(cat "$T")"

if (( EUID != 0 )); then
  echo "== E: the blocker names the part a caller cannot pass =="
  fresh; chmod 000 "$C"
  b=$(connectors_reach_blocker "$T")
  [[ "$b" == "$C" ]] && ok_t "E a dir the caller cannot enter is named ($C)" || bad_t "E blocker" "'$b'"
  chmod 750 "$C"; chmod 000 "$T"
  b=$(connectors_reach_blocker "$T")
  [[ "$b" == "$T" ]] && ok_t "E a file the caller cannot read is named" || bad_t "E file blocker" "'$b'"
  chmod 640 "$T"
  [[ -z "$(connectors_reach_blocker "$T")" ]] && ok_t "E a readable file: empty" || bad_t "E readable"
  [[ -z "$(connectors_reach_blocker "$C/none.sh")" ]] && ok_t "E an absent file: empty (absent is not blocked)" || bad_t "E absent"

  echo "== F: a seat's tool ls says unreadable, not not-connected =="
  fresh; chmod 000 "$C"
  out=$( ( JSON_MODE=1; cmd_tool ls ) 2>/dev/null )
  [[ "$(jq -r '.data.tools[] | select(.id=="retell") | "\(.connected) \(.unreadable)"' <<<"$out")" == "null true" ]] \
    && ok_t "F JSON: retell connected:null, unreadable:true" || bad_t "F json retell" "$out"
  [[ "$(jq -r '.data.keys_unreadable' <<<"$out")" == "$C" ]] && ok_t "F JSON: data.keys_unreadable names the dir" || bad_t "F json blocker" "$out"
  [[ "$(jq -r '[.data.tools[] | select(.kind=="key" and .connected==false)] | length' <<<"$out")" == 0 ]] \
    && ok_t "F JSON: no key tool claims connected:false" || bad_t "F json false" "$out"
  err=$( ( JSON_MODE=0; cmd_tool ls ) 2>&1 >/dev/null )
  [[ "$err" == *"cannot read the saved tool keys"*"$C"*"not a missing key"* ]] && ok_t "F it says why, and that it is not a missing key" || bad_t "F warn" "$err"
  txt=$( ( JSON_MODE=0; cmd_tool ls ) 2>/dev/null | awk -F'\t' '$1=="retell" {print $2}')
  [[ "$txt" == unreadable ]] && ok_t "F text: retell reads 'unreadable'" || bad_t "F text" "$txt"
  chmod 750 "$C"
  out=$( ( JSON_MODE=1; cmd_tool ls ) 2>&1 )
  [[ "$(jq -r '.data.tools[] | select(.id=="retell") | .connected' <<<"$out")" == true \
     && "$(jq -r '.data.keys_unreadable // "none"' <<<"$out")" == none \
     && "$(jq -r '.data.tools[] | select(.id=="vapi") | .connected' <<<"$out")" == false ]] \
    && ok_t "F readable: retell true, vapi false, no unreadable field (unchanged contract)" || bad_t "F readable" "$out"
else
  printf 'skip - E/F need a non-root runner (root reads every mode)\n'
fi

echo "== G: doctor names each blocked seat and fixes it =="
eval "$(awk '/^_doctor_test_as\(\) \{/,/^}/' src/cmd_doctor.sh)"
for fn in _doctor_path_desc _doctor_seat_reach_blocker _doctor_tool_keys_blocked doctor_check_tool_keys_reach; do
  eval "$(awk -v f="$fn" '$0 ~ "^"f"\\(\\) \\{" {p=1} p {print} p && /^}/ {exit}' src/cmd_doctor.sh)"
  declare -F "$fn" >/dev/null || bad_t "G $fn not found in cmd_doctor.sh"
done
# A seat is in the workspace group: it passes a dir iff group x is set, reads a
# file iff group r is set. Paths outside the fixture pass.
_doctor_test_as() {
  local m; [[ "$3" == "$TMP"/* ]] || return 0
  m=$(stat -c %a "$3") || return 1
  case "$2" in -x) (( (8#$m & 8#010) )) ;; -r) (( (8#$m & 8#040) )) ;; esac
}
_sp_user_exists() { [[ "$1" == agent-pixel || "$1" == agent-theo || "$1" == agent-box ]]; }
DLOG="$TMP/doctor.log"
doctor_add() { printf '%s|%s|%s|%s|%s|%s\n' "$1" "$2" "$3" "$4" "${5:-false}" "${6:-false}" >> "$DLOG"; }
REG='{"agents":{"pixel":{"isolation":"admin"},"theo":{},"box":{"isolation":"sandboxed"}}}'
# EUID is readonly: grade the root branch through a copy whose test reads G_EUID.
eval "$(declare -f doctor_check_tool_keys_reach | sed 's/(( EUID != 0 ))/(( ${G_EUID:-$EUID} != 0 ))/')"
g_run() { : > "$DLOG"; DOCTOR_REPAIR=$1 G_EUID=0 doctor_check_tool_keys_reach "$REG"; }
fresh
g_run 0
line=$(cat "$DLOG")
[[ "$(cut -d'|' -f2,3,5 <<<"$line")" == "tool-keys-reach|error|true" ]] && ok_t "G 700 dir: an error, fixable" || bad_t "G severity" "$line"
[[ "$line" == *"agent-pixel: $C (700 "* && "$line" == *"agent-theo: $C (700 "* ]] && ok_t "G names each seat and the dir with its mode" || bad_t "G names" "$line"
[[ "$line" != *agent-box* ]] && ok_t "G a sandboxed seat is not graded (outside group claude on purpose)" || bad_t "G sandboxed named" "$line"
[[ "$(mode "$C")" == 700 ]] && ok_t "G without --fix nothing changes" || bad_t "G changed without fix" "$(mode "$C")"
g_run 1
[[ "$(cut -d'|' -f3,6 "$DLOG")" == "ok|true" && "$(mode "$C")" == 750 ]] && ok_t "G --fix: reopened, re-asked, ok+repaired" || bad_t "G fix" "$(cat "$DLOG") mode=$(mode "$C")"
g_run 0
[[ "$(cut -d'|' -f3 "$DLOG")" == ok ]] && ok_t "G re-run is ok" || bad_t "G rerun" "$(cat "$DLOG")"
rm -f "$T"; g_run 0
[[ "$(cut -d'|' -f3,4 "$DLOG")" == "ok|no tool keys saved on this box" ]] && ok_t "G no tools.sh: ok, says so" || bad_t "G no file" "$(cat "$DLOG")"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
