#!/usr/bin/env bash
# DIVE-1803 unit harness for the antigravity auth-finalize contract.
#
# Bug: `auth start|poll|submit antigravity` reported session state=ok the moment
# the antigravity-oauth-token sentinel's mtime bumped — but agy blocks in a
# post-login onboarding TUI (theme/model/[Next]) and the token blob isn't
# finalized until onboarding completes, so killing the session on the bare mtime
# bump stranded the profile with an EMPTY/absent token (`auth status` ->
# needs_login). The fix (cmd_auth_poll's dedicated antigravity branch) never
# declares ok until the token file is NON-EMPTY and its mtime has settled.
#
# This locks the underlying usability contract that the poll must respect:
#   - an EMPTY antigravity token file is NOT usable creds (-> needs_login),
#   - a NON-EMPTY one IS,
#   - the sibling file-based types (codex/grok) are unaffected,
# plus a structural canary that the poll's antigravity branch gates state=ok on
# a non-empty, mtime-stable sentinel rather than the bare mtime bump.
# Run: bash tests/antigravity_auth_finalize_unit.sh  (no root, no network, no tmux).
set -uo pipefail

# DIVE-2211: name the tree this harness grades (tests/lib/grading_tree.sh).
# Three-state: if the helper is unreachable (a staged copy that did not carry
# tests/lib/), the log says NO TREE WAS NAMED rather than falling silent, and a
# `set -e` harness is not killed by a failed source.
# NOTE the absence of `2>/dev/null`. The obvious hardening -- redirect the
# source's stderr so bash's "No such file" does not litter the log -- also
# swallows the helper's own stderr line, which IS the payload. That silenced all
# 210 harnesses at once while every other check in this change stayed green.
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT   # DIVE-2692: fires on every exit path (incl. SKIP/precondition-fail early-exits); folds in tempdir cleanup so the two EXIT traps don't clobber each other.
cd "$(dirname "$0")/.."
SRC=src

# shellcheck disable=SC1090
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh cmd_auth.sh; do
  # shellcheck source=/dev/null
  source "$SRC/$f"
done
set +e  # header.sh enabled set -e; asserts below deliberately probe non-zero rc

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }

# Sandbox the profile store so we never touch /var/lib/5dive.
TMP=$(mktemp -d -t agy-finalize.XXXXXX)
AUTH_PROFILES_DIR="$TMP/auth-profiles"

prof="qaagy"
agy_token="$(profile_type_auth_path "$prof" antigravity)"
mkdir -p "$(dirname "$agy_token")"

# --- 1. empty token = not usable (the exact bug: false-ok while needs_login) ---
: > "$agy_token"                    # 0-byte file, mtime freshly bumped
if auth_creds_present antigravity "$prof"; then
  bad_t "empty antigravity token counts as usable" "auth_creds_present returned 0 for a 0-byte token — this is the DIVE-1803 false-ok"
else
  ok_t "empty antigravity token is NOT usable creds (needs_login)"
fi

# --- 2. non-empty token = usable -------------------------------------------
printf 'ya29.some-opaque-token-blob\n' > "$agy_token"
if auth_creds_present antigravity "$prof"; then
  ok_t "non-empty antigravity token is usable creds"
else
  bad_t "non-empty antigravity token not recognized" "auth_creds_present returned non-zero for a populated token"
fi

# --- 3. absent token = not usable ------------------------------------------
rm -f "$agy_token"
if auth_creds_present antigravity "$prof"; then
  bad_t "absent antigravity token counts as usable" "auth_creds_present returned 0 with no token file"
else
  ok_t "absent antigravity token is NOT usable creds"
fi

# --- 4. sibling file-based type (grok) unaffected: present file = usable ----
grok_auth="$(profile_type_auth_path "$prof" grok)"
mkdir -p "$(dirname "$grok_auth")"
printf '{"access_token":"x"}\n' > "$grok_auth"
if auth_creds_present grok "$prof"; then
  ok_t "grok creds file present = usable (sibling type unaffected)"
else
  bad_t "grok present-file regressed" "auth_creds_present returned non-zero for a present grok auth.json"
fi

# --- 5. structural canary: the poll's antigravity branch must gate ok on a
#         NON-EMPTY, mtime-stable sentinel, not the bare mtime bump ----------
agy_branch=$(awk '/^          antigravity\)/{c++} c==2{print} /^          codex\|hermes\|openclaw\|grok\)/{if(c==2) exit}' "$SRC/cmd_auth.sh")
if grep -q 'state="ok"' <<<"$agy_branch" \
   && grep -qE '\[\[ -s "\$sentinel" \]\].*current == stable|current == stable' <<<"$agy_branch" \
   && grep -q '\-s "\$sentinel"' <<<"$agy_branch"; then
  ok_t "poll antigravity branch gates ok on non-empty + stable-mtime sentinel"
else
  bad_t "poll antigravity ok-gate missing" "expected the antigravity poll branch to require [[ -s \$sentinel ]] and current == stable before state=ok"
fi

# --- 6. DIVE-11420: which file counts --------------------------------------
D="$(dirname "$agy_token")"; UNI="$D/antigravity-oauth-token-unified"; OLD="$D/antigravity-oauth-token"
eq_t() { [[ "$2" == "$3" ]] && ok_t "$1" || bad_t "$1" "got [$2] want [$3]"; }
pick() { local p; p=$(profile_type_auth_path "$prof" antigravity); echo "${p##*/}"; }
clean() { rm -f "$OLD" "$UNI" "$UNI-session"; }
clean; eq_t "neither file: the old name" "$(pick)" antigravity-oauth-token
echo u >"$UNI"; eq_t "only -unified: it is the login" "$(pick)" antigravity-oauth-token-unified
auth_creds_present antigravity "$prof" && ok_t "only -unified counts as signed in" || bad_t "only -unified not signed in"
echo o >"$OLD"; touch -d '1 hour ago' "$OLD"; eq_t "both: a stale old-name file loses" "$(pick)" antigravity-oauth-token-unified
touch -d '2 hours ago' "$UNI"; : >"$UNI-session"; eq_t "both: a stale -unified loses" "$(pick)" antigravity-oauth-token
touch -r "$OLD" "$UNI"; eq_t "same age: the marker decides (present)" "$(pick)" antigravity-oauth-token-unified
rm -f "$UNI-session"; eq_t "same age: the marker decides (absent)" "$(pick)" antigravity-oauth-token
: >"$OLD"; eq_t "an empty newer old-name file does not hide -unified" "$(pick)" antigravity-oauth-token-unified
clean; echo o >"$OLD"; eq_t "old-name-only still resolves" "$(pick)" antigravity-oauth-token
clean
# The default (no account) login resolves the same way.
TYPE_AUTH[antigravity]="$OLD"; echo u >"$UNI"
eq_t "no account: -unified resolves too" "$(profile_type_auth_path "" antigravity)" "$UNI"
auth_creds_present antigravity && ok_t "no account: -unified is signed in" || bad_t "no account -unified"
clean

# --- 7. DIVE-11420: cmd_auth_poll itself, on a fake tmux and a fake agy ------
AUTH_SESSIONS_DIR="$TMP/sessions"; KEYS="$TMP/keys"; PANE="$TMP/pane"; WORKS="$TMP/works"
sudo() {
  case "$*" in
    *has-session*) return 0 ;;
    *capture-pane*) cat "$PANE" ;;
    *send-keys*) echo "$*" >>"$KEYS" ;;
    *"usage --json"*) [[ -e "$WORKS" ]] ;;
    *) return 1 ;;
  esac
}
auth_teardown_session() { :; }
restart_profile_agents() { echo "$1" >>"$TMP/restarted"; }
profile_type_env() { printf 'HOME=%s' "$TMP"; }
SID=dddddddddddddddd
begin() { # <pane text>: a session whose code was just submitted
  mkdir -p "$AUTH_SESSIONS_DIR/$SID"; : >"$AUTH_SESSIONS_DIR/$SID/login.log"; : >"$KEYS"; rm -f "$WORKS"; clean
  printf '%b' "$1" >"$PANE"
  jq -n --arg s "$SID" --arg p "$prof" '{sessionId:$s,type:"antigravity",profile:$p,state:"submitted",authBaselineMtime:0}' >"$AUTH_SESSIONS_DIR/$SID/meta.json"
}
poll() { (JSON_MODE=1; cmd_auth_poll "$SID") 2>/dev/null | jq -r "${1:-.data.state}"; }
late() { jq '.agyFinalizeDeadline=1' "$AUTH_SESSIONS_DIR/$SID/meta.json" >"$TMP/m" && cp "$TMP/m" "$AUTH_SESSIONS_DIR/$SID/meta.json"; }
keys() { wc -l <"$KEYS" | tr -d ' '; }

begin 'Welcome\n'; echo o >"$OLD"
eq_t "poll old name: first sighting waits" "$(poll)" submitted
eq_t "poll old name: settled -> ok" "$(poll)" ok
begin 'Welcome\n'; echo u >"$UNI"; : >"$WORKS"; poll >/dev/null
eq_t "poll -unified only -> ok" "$(poll)" ok
begin 'Welcome\n'; echo u >"$UNI"; poll >/dev/null
eq_t "poll -unified agy calls signed out -> not ok yet" "$(poll)" submitted
late; eq_t "poll -unified, nothing asked, agy never answers -> login kept at the deadline" "$(poll)" ok

VURL='https://accounts.google.com/signin/continue?sarp=1&scc=1&plt=AKgnsbt%2Dx'
begin "Sign in: https://accounts.google.com/o/oauth2/auth?client_id=1\nPlease verify your account in your browser to continue:\n\n  $VURL\n\n> Continue\n  Retry  press Enter\n"
now=$(date +%s); out=$(poll '[.data.state,.data.waitingOn,.data.verifyUrl,.data.agyFinalizeDeadline]|@tsv')
eq_t "verification screen: the link is in the poll output" "$(cut -f1-3 <<<"$out")" "$(printf 'submitted\tverify\t%s' "$VURL")"
eq_t "verification screen: no Enter" "$(keys)" 0
(( $(cut -f4 <<<"$out") >= now + 800 )) && ok_t "verification screen: the person gets longer than 240s" || bad_t "deadline not extended" "$out"
d1=$(cut -f4 <<<"$out"); eq_t "verification screen: extended once, not on every poll" "$(poll .data.agyFinalizeDeadline)" "$d1"
(JSON_MODE=0; cmd_auth_poll "$SID") 2>/dev/null | grep -qF "verify:    $VURL" && ok_t "verification link in the plain output" || bad_t "no verify line in plain output"
echo u >"$UNI"; poll >/dev/null; eq_t "verification pending: a saved file is not ok" "$(poll)" submitted
: >"$WORKS"; eq_t "verified: agy says yes -> ok" "$(poll)" ok
eq_t "still no Enter" "$(keys)" 0
begin "Verify your account to continue.\n"; poll >/dev/null; late
eq_t "verification never done -> an error that says so" "$(poll .data.error | grep -c 'wants this account verified')" 1

for scr in 'Select a plan:\n> Google AI Pro\n  Other plan options\nEnter to continue\n' 'Other plan options\n> Gemini Enterprise\npress Enter to select a theme\n'; do
  begin "$scr"; eq_t "plan screen: waits on a person" "$(poll .data.waitingOn)" plan
  eq_t "plan screen: no Enter" "$(keys)" 0
done
begin 'Session will continue\n'; poll >/dev/null; eq_t "a bare 'continue' gets no Enter" "$(keys)" 0
begin 'Choose your color scheme:\n> Dark\n'; poll >/dev/null; eq_t "the colour screen still gets its Enter" "$(keys)" 1

echo
echo "antigravity-auth-finalize: ${PASS} passed, ${FAIL} failed"
[[ "$FAIL" -eq 0 ]]
