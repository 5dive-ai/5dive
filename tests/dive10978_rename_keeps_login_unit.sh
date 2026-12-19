#!/usr/bin/env bash
# DIVE-10978 — renaming an AI account in the app made it the Default. The
# ledger is keyed "<account>\t<type>"; `account rename` moved the directory
# but not the ledger line, so the next sync dropped the old name and stamped
# the new one `added` now: the newest login, so the default. Graded through the
# REAL cmd_account_rename (root, state and the agent lookup stubbed) and the
# REAL credential readers:
#   1. A added at t1, B at t2>t1, no pin: rename A -> C, B stays the default,
#      C keeps t1 and `added`;
#   2. renaming the default itself keeps it the default, on its old stamp;
#   3. a `seen` (seeded) login stays `seen` after a rename, an `undone` one
#      stays `undone`;
#   4. a pinned default still follows the rename (unchanged behaviour);
#   5. MUTANT: without the re-key, arm 1 goes red (the renamed login wins).
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
TMP=""
trap 'rc=$?; [[ -n "$TMP" ]] && { chmod -R u+w "$TMP" 2>/dev/null; rm -rf "$TMP"; }; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.." || exit 1

# shellcheck disable=SC1091
source src/header.sh
# shellcheck disable=SC1091
source src/lib/output.sh
# shellcheck disable=SC1091
source src/lib/error_codes.sh
# shellcheck disable=SC1091
source src/lib/validation.sh
# shellcheck disable=SC1091
source src/lib/models.sh
# shellcheck disable=SC1091
source src/lib/agent_setup.sh
STATE_DIR="$(mktemp -d)"   # cmd_auth.sh reads it at source time; never the live /var/lib/5dive
# shellcheck disable=SC1091
source src/cmd_auth.sh
# shellcheck disable=SC1091
source src/cmd_account.sh
set +e

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n       %s\n' "$1" "${2:-}"; }
eq_t()  { [[ "$2" == "$3" ]] && ok_t "$1" || bad_t "$1" "expected [$2], got [$3]"; }

TMP=$(mktemp -d); rm -rf "$STATE_DIR"
AUTH_PROFILES_DIR="$TMP/auth-profiles"
CONNECTORS_DIR="$TMP/connectors"
TYPE_AUTH[claude]="$CONNECTORS_DIR/anthropic.env:CLAUDE_CODE_OAUTH_TOKEN"
TYPE_AUTH[codex]="$CONNECTORS_DIR/codex-auth.json"
mkdir -p "$TMP/bin"
for _t in claude codex; do
  printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/$_t"; chmod +x "$TMP/bin/$_t"
  TYPE_BIN[$_t]="$TMP/bin/$_t"
done
LEDGER="$AUTH_PROFILES_DIR/.logins"

# The rename's root/state/registry seams: no agent is bound in these fixtures.
require_root() { :; }
ensure_state() { :; }
account_agents_bound() { echo '[]'; }
rename() { ( cmd_account_rename "$1" "$2" ) >/dev/null 2>&1; }

fresh_box() { rm -rf "$AUTH_PROFILES_DIR" "$CONNECTORS_DIR"; mkdir -p "$AUTH_PROFILES_DIR" "$CONNECTORS_DIR"; }
claude_login() { mkdir -p "$AUTH_PROFILES_DIR/$1"; printf 'CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat-fixture-%s\n' "$1" > "$AUTH_PROFILES_DIR/$1/combined.env"; }
chatgpt_login() {
  mkdir -p "$AUTH_PROFILES_DIR/$1/codex"; : > "$AUTH_PROFILES_DIR/$1/combined.env"
  printf '{"tokens":{"access_token":"fixture"}}\n' > "$AUTH_PROFILES_DIR/$1/codex/auth.json"
}
age() { awk -v a="$1" -v t="$2" -v d="$3" 'BEGIN{FS=OFS="\t"} $2==a && $3==t {$1-=d} 1' "$LEDGER" > "$LEDGER.x" && mv "$LEDGER.x" "$LEDGER"; }
pick() { if account_default_v "${1:-}"; then printf '%s:%s' "$ACCOUNT_DEFAULT_ACCOUNT" "$ACCOUNT_DEFAULT_TYPE"; else echo none; fi; }
line() { awk -v a="$1" -v t="$2" 'BEGIN{FS="\t"} $2==a && $3==t {print $1" "$4}' "$LEDGER"; }
set_state() { awk -v a="$1" -v t="$2" -v s="$3" 'BEGIN{FS=OFS="\t"} $2==a && $3==t {$4=s} 1' "$LEDGER" > "$LEDGER.x" && mv "$LEDGER.x" "$LEDGER"; }

# A box with a ledger already (mp seeded `seen`), then A at t1 and B at t2 > t1.
two_logins() {
  fresh_box; claude_login mp; pick >/dev/null
  chatgpt_login a; pick >/dev/null; age a codex 200
  chatgpt_login b; pick >/dev/null; age b codex 100
}

echo '== 1. rename an older login: the default does not move =='
two_logins
eq_t 'before: the newest login (b) is the default' b:codex "$(pick)"
_a=$(line a codex)
rename a c
eq_t 'the rename went through on disk' yes "$([[ -d $AUTH_PROFILES_DIR/c && ! -e $AUTH_PROFILES_DIR/a ]] && echo yes || echo no)"
eq_t 'after a -> c: b is still the default' b:codex "$(pick)"
eq_t '...c keeps a'"'"'s stamp and state' "$_a" "$(line c codex)"
eq_t '...and the old name has no line left' '' "$(line a codex)"
eq_t '...`account default --json` agrees' b "$(JSON_MODE=1 _account_default_json | jq -r '.account // empty')"

echo '== 2. rename the default itself: it stays the default =='
two_logins
_b=$(line b codex)
rename b z
eq_t 'after b -> z: z is the default' z:codex "$(pick)"
eq_t '...on b'"'"'s old stamp' "$_b" "$(line z codex)"

echo '== 3. seen and undone survive a rename =='
two_logins
_mp=$(line mp claude)
eq_t 'mp was seeded seen' seen "${_mp#* }"
rename mp mp2
eq_t 'mp -> mp2 keeps stamp and `seen`' "$_mp" "$(line mp2 claude)"
eq_t '...and is never the default' b:codex "$(pick)"
set_state b codex undone
eq_t 'b undone: a is the default' a:codex "$(pick)"
_b=$(line b codex)
rename b b2
eq_t 'b -> b2 keeps stamp and `undone`' "$_b" "$(line b2 codex)"
eq_t '...so a is still the default' a:codex "$(pick)"

echo '== 4. a pinned default still follows the rename =='
two_logins
_account_default_pin_write a codex 1
eq_t 'a pinned: a is the default' a:codex "$(pick)"
rename a c
eq_t 'a -> c: the pin moved, c is the default' c:codex "$(pick)"
account_default_v; eq_t '...pinned' 1 "$ACCOUNT_DEFAULT_PINNED"

echo '== 5. MUTANT: no re-key, the renamed login wins (the reported bug) =='
two_logins
_real=$(declare -f account_logins_rename)
account_logins_rename() { :; }
rename a c
eq_t 'without the re-key, c reads as just added and takes the default' c:codex "$(pick)"
eval "$_real"

echo
printf 'PASS=%d FAIL=%d\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
