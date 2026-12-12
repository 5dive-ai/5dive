#!/usr/bin/env bash
# DIVE-10411: `5dive agent auth poll` run as an agent seat against a root-owned
# session could not write meta.json.tmp, yet still printed
# {ok:true, state:pending_url, url:null} — forever. The Telegram bridge runs 5dive
# unprivileged first and escalates to sudo only on {ok:false}, so it never
# escalated and /login timed out on every box. Poll must say no instead.
#
# Run: bash tests/auth_poll_unwritable_session_unit.sh  (no root, no network, no tmux).
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; chmod -R u+w "${TMP:-/nonexistent}" 2>/dev/null; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh cmd_auth.sh; do
  # shellcheck source=/dev/null
  source "src/$f"
done
set +e

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }

TMP=$(mktemp -d -t auth-poll-unw.XXXXXX)
AUTH_SESSIONS_DIR="$TMP/auth-sessions"
mkdir -p "$AUTH_SESSIONS_DIR"
# The live-session probe shells out to `sudo -u claude tmux`; keep it hermetic.
sudo() { return 1; }
JSON_MODE=1

mk() { # <sid> <state> -> session dir
  local d="$AUTH_SESSIONS_DIR/$1"; mkdir -p "$d"
  jq -n --arg s "$2" '{state:$s, type:"claude", profile:"", created_at:0}' > "$d/meta.json"
  : > "$d/login.log"
}

# 1. A live session the caller cannot write: ok:false, E_PERMISSION, and a message naming sudo.
SID=aaaaaaaaaaaaaaaa; mk "$SID" pending_url; chmod 555 "$AUTH_SESSIONS_DIR/$SID"
if [[ "$(id -u)" -eq 0 ]]; then
  ok_t "SKIP read-only case: root writes any dir (CI runs as a user; this arm is graded there)"
else
  out=$( (cmd_auth_poll "$SID") 2>/dev/null ); rc=$?
  [[ "$rc" -eq "$E_PERMISSION" ]] && ok_t "unwritable live session exits E_PERMISSION ($rc)" \
    || bad_t "unwritable live session exits E_PERMISSION" "rc=$rc out=$out"
  [[ "$(jq -r '.ok' <<<"$out" 2>/dev/null)" == "false" ]] && ok_t "envelope is ok:false (an unprivileged-first caller escalates)" \
    || bad_t "envelope is ok:false" "$out"
  grep -q "sudo 5dive agent auth poll $SID" <<<"$(jq -r '.error.message' <<<"$out" 2>/dev/null)" \
    && ok_t "message names the privileged command" || bad_t "message names the privileged command" "$out"
  grep -q '"ok":true' <<<"$out" && bad_t "no stale ok:true is printed" "$out" || ok_t "no stale ok:true is printed"
fi

# 2. A terminal session stays readable unprivileged: no write is needed to report it.
SID2=bbbbbbbbbbbbbbbb; mk "$SID2" error
jq '.error="login process exited before printing an OAuth URL"' "$AUTH_SESSIONS_DIR/$SID2/meta.json" > "$TMP/m" && mv "$TMP/m" "$AUTH_SESSIONS_DIR/$SID2/meta.json"
chmod 555 "$AUTH_SESSIONS_DIR/$SID2"
out=$( (cmd_auth_poll "$SID2") 2>/dev/null ); rc=$?
[[ "$rc" -eq 0 && "$(jq -r '.data.state' <<<"$out" 2>/dev/null)" == "error" ]] \
  && ok_t "read-only terminal session still answers its state" || bad_t "read-only terminal session still answers its state" "rc=$rc out=$out"

# 3. A writable live session is not refused by the new guard.
SID3=cccccccccccccccc; mk "$SID3" pending_url
out=$( (cmd_auth_poll "$SID3") 2>&1 ); rc=$?
grep -q "auth poll needs root" <<<"$out" && bad_t "writable session passes the guard" "$out" || ok_t "writable session passes the guard (rc=$rc)"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
