#!/usr/bin/env bash
# DIVE-10453: `account list --json` names an account's Codex route (DIVE-9656,
# the box's included AI: `account set --type=codex --provider=openrouter`) as
# `codexRoute: {provider, model}`, so the Mini App hire picker can offer
# «Codex · included AI» on it. The route stays OUT of `types` (DIVE-9656: it
# must never become the hire default nor a ChatGPT tile).
#
# WHAT IS ASSERTED (against the shipped cmd_account.sh, sourced)
#   ROUTE.  an account with a route whose key is set carries codexRoute
#           {provider, model}; its types and signins are what they were.
#   EMPTY.  a route whose named key is empty, or names no key, is not offered
#           (the seat's start skips it, so a hire on it would not answer).
#   NONE.   an account with no route has no codexRoute key.
#   SECRET. the key's value appears nowhere in the output.
#   ORDER.  an account that is also «Your own AI» keeps both records, and a
#           signed-in login's signins still parse after the new field.
#   CONTROL. with the field dropped from the record, ROUTE goes red.
# Fixture values identify nothing.
# Run: bash tests/dive10453_account_list_codex_route_unit.sh
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
TMP="$(mktemp -d)"

# shellcheck disable=SC1090
for f in header.sh lib/error_codes.sh lib/output.sh lib/registry.sh lib/tasks_db.sh \
         lib/quota_wall.sh lib/codex_quota.sh lib/account_history.sh cmd_auth.sh; do
  source "src/$f"
done
load() {
  # shellcheck disable=SC1090
  source "$1"
  set +e
  lazy_need() { :; }
  ensure_state_ro() { :; }
  _tasks_store_fence() { :; }
  _self_account_eligible() { return 1; }
  account_default_v() { ACCOUNT_DEFAULT_ACCOUNT=""; ACCOUNT_DEFAULT_TYPE=""; ACCOUNT_DEFAULT_PINNED=0; }
  registry_read() { cat "$REGISTRY"; }
}
load src/cmd_account.sh

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }
check() { if [[ "$2" == "$3" ]]; then ok_t "$1"; else bad_t "$1" "want: $3 | got: $2"; fi; }

AUTH_PROFILES_DIR="$TMP/profiles"; CONNECTORS_DIR="$TMP/connectors"
STATE_DIR="$TMP"; REGISTRY="$TMP/registry.json"; TASKS_DB="$TMP/tasks.db"
mkdir -p "$AUTH_PROFILES_DIR" "$CONNECTORS_DIR"
echo '{"agents":{"ada":{"authProfile":"demo-ai","type":"codex"}}}' >"$REGISTRY"
mk() { mkdir -p "$AUTH_PROFILES_DIR/$1"; printf '%s\n' "${@:2}" >"$AUTH_PROFILES_DIR/$1/combined.env"; }
# What the included-AI seed writes (DIVE-9656 codex_route_save after the Claude key).
mk demo-ai 'ANTHROPIC_BASE_URL=https://openrouter.ai/api' 'ANTHROPIC_AUTH_TOKEN=sk-or-NEVERSHOWN' \
  'FIVEDIVE_CODEX_PROVIDER=openrouter' 'FIVEDIVE_CODEX_BASE_URL=https://openrouter.ai/api/v1' \
  'FIVEDIVE_CODEX_KEY_VAR=FIVEDIVE_CODEX_API_KEY' 'FIVEDIVE_CODEX_MODEL=openai/gpt-6-luna' \
  'FIVEDIVE_CODEX_API_KEY=sk-or-NEVERSHOWN'
mk emptykey 'FIVEDIVE_CODEX_PROVIDER=openrouter' 'FIVEDIVE_CODEX_KEY_VAR=FIVEDIVE_CODEX_API_KEY' \
  'FIVEDIVE_CODEX_MODEL=openai/gpt-6-luna' 'FIVEDIVE_CODEX_API_KEY='
mk nokeyvar 'FIVEDIVE_CODEX_PROVIDER=openrouter' 'FIVEDIVE_CODEX_MODEL=openai/gpt-6-luna'
mk own 'FIVEDIVE_CUSTOM_HARNESS=claude' 'FIVEDIVE_CUSTOM_BASE_URL=http://192.168.1.20:11434' \
  'FIVEDIVE_CUSTOM_MODEL=qwen3:32b' 'FIVEDIVE_CUSTOM_API_KEY=x' 'ANTHROPIC_AUTH_TOKEN=x' \
  'ANTHROPIC_BASE_URL=http://192.168.1.20:11434' \
  'FIVEDIVE_CODEX_PROVIDER=openrouter' 'FIVEDIVE_CODEX_KEY_VAR=FIVEDIVE_CODEX_API_KEY' \
  'FIVEDIVE_CODEX_MODEL=openai/gpt-6-terra' 'FIVEDIVE_CODEX_API_KEY="sk-or-NEVERSHOWN"'
mk plain 'ANTHROPIC_API_KEY=k'

JSON_MODE=1
out=$(cmd_account_list 2>"$TMP/err")
row() { jq -c --arg n "$1" ".data[] | select(.name==\$n) | $2" <<<"$out"; }
check "the envelope is ok" "$(jq -r .ok <<<"$out")" "true"
check "five rows" "$(jq -r '.data | length' <<<"$out")" "5"
check "ROUTE: the included-AI account carries its route" "$(row demo-ai .codexRoute)" '{"provider":"openrouter","model":"openai/gpt-6-luna"}'
check "ROUTE: ... and stays out of types (no codex login)" "$(row demo-ai '.types | index("codex")')" 'null'
check "ROUTE: ... with its agents beside it" "$(row demo-ai .agents)" '["ada"]'
check "EMPTY: a route whose key is empty is not offered" "$(row emptykey 'has("codexRoute")')" "false"
check "EMPTY: a route naming no key is not offered" "$(row nokeyvar 'has("codexRoute")')" "false"
check "NONE: an account with no route has no codexRoute" "$(row plain 'has("codexRoute")')" "false"
check "ORDER: «Your own AI» and a route keep both records" "$(row own '[.custom.harness, .codexRoute.model]')" '["claude","openai/gpt-6-terra"]'
check "ORDER: signins still parse after the new field" "$(row own '.signins | has("claude")')" "true"
if grep -q 'NEVERSHOWN' <<<"$out"; then bad_t "SECRET: a key shows in the output" "$out"
else ok_t "SECRET: no key value appears in the output"; fi

echo "== CONTROLS =="
MUT="$TMP/cmd_account_mut.sh"
sed 's|fields=("$name" "${csv%,}" "$ACCOUNT_CUSTOM" "$ACCOUNT_CODEX_ROUTE")|fields=("$name" "${csv%,}" "$ACCOUNT_CUSTOM" "")|' src/cmd_account.sh >"$MUT"
if cmp -s "$MUT" src/cmd_account.sh; then bad_t "the route field line is present to drop"
else
  ok_t "the route field line is present to drop"
  load "$MUT"
  out=$(cmd_account_list 2>"$TMP/err")
  check "CONTROL: with the field dropped, the included-AI row has no route (ROUTE would go red)" "$(row demo-ai 'has("codexRoute")')" "false"
fi

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
