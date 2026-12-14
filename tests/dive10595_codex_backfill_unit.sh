#!/usr/bin/env bash
# DIVE-10595 unit: `account _codex_backfill`, DIVE-9656's owed backfill — the
# Codex route on the included AI of a box built before the route existed.
#
# WHAT IS ASSERTED HERE (graded against the SHIPPED code, sourced)
#   ADD.     A partner box's `openrouter` account (claude login on an OpenRouter
#            key, as the build left it) gains the route: provider, key variable,
#            the account's own key copied, the CLI's Codex default model (the
#            account's model is not an OpenAI one), and `account list --json`
#            then carries codexRoute (what the hire picker reads). The claude
#            half and `types` are untouched.
#   MODEL.   An account on an OpenAI model takes that model for Codex too.
#   DEMO.    A my.5dive box's `demo-ai` account is backfilled the same way.
#   ONCE.    A second run changes no byte and reports has_route.
#   SKIP.    A relay box (5dr- token), «Your own AI», another provider's base
#            URL, an account with a Codex login of its own, and an account that
#            is not the included AI are never touched.
#   WIRING.  main.sh dispatches the verb under the registry lock; self-update
#            runs it in its local pass and never fails on it.
#   CONTROL. With the key-shape check removed, the relay arm goes red.
set -uo pipefail

# DIVE-2211: name the tree this harness grades (tests/lib/grading_tree.sh).
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2

TMP=""
trap 'rc=$?; [[ -n "$TMP" ]] && rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.." || exit 1

# Sourced at the top level, not inside a function: a `declare -A` in a sourced
# file would otherwise be local to that function and gone after it returns.
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh lib/models.sh \
         lib/state.sh lib/registry.sh lib/audit.sh cmd_auth.sh cmd_agent.sh cmd_account.sh; do
  # shellcheck source=/dev/null
  source "src/$f"
done
set +e
stubs() {
  require_root() { :; }
  chown() { :; }
  step() { :; }
  warn() { :; }
  secret_file_secure() { :; }
  secrets_group() { echo root; }
  audit_log() { :; }
  normalize_profile_seed_perms() { :; }
  registry_read() { printf '%s' '{"agents":{}}'; }
  _restart_decide() { printf 'restart idle\n'; }
  systemctl() { :; }
}
stubs

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n       %s\n' "$1" "${2:-}"; }
eq_t()  { [[ "$2" == "$3" ]] && ok_t "$1" || bad_t "$1" "expected [$2], got [$3]"; }

TMP=$(mktemp -d)
KEY="sk-or-v1-test0000000000000000"
FLASH="deepseek/deepseek-v4.1-flash"
LUNA="openai/gpt-6-luna"
TERRA="openai/gpt-6.1-terra"
AUTH_PROFILES_DIR="$TMP/profiles"
AGENT_HOME_ROOT="$TMP/home"
envv() { profile_env_value "$1" "$2"; }

# <account> <base url> <key> <model> [extra lines...] — the claude write the build leaves.
acct() {
  local a="$1" u="$2" k="$3" m="$4"; shift 4
  mkdir -p "$AUTH_PROFILES_DIR/$a"
  { printf 'ANTHROPIC_BASE_URL=%s\nANTHROPIC_AUTH_TOKEN=%s\nANTHROPIC_DEFAULT_OPUS_MODEL=%s\nANTHROPIC_DEFAULT_SONNET_MODEL=%s\nCLAUDE_CODE_OAUTH_TOKEN=\nANTHROPIC_API_KEY=\n' "$u" "$k" "$m" "$m"
    local l; for l in "$@"; do printf '%s\n' "$l"; done; } >"$AUTH_PROFILES_DIR/$a/combined.env"
}
reset() { rm -rf "${AUTH_PROFILES_DIR:?}"; mkdir -p "$AUTH_PROFILES_DIR"; }
run() { ( JSON_MODE=1; cmd_account_codex_backfill ) >"$TMP/out" 2>"$TMP/err"; local r=$?; [[ -n "${DBG:-}" ]] && cat "$TMP/out" "$TMP/err" >&2; echo $r; }
outcome() { jq -r --arg a "$1" '.data.accounts[] | select(.account == $a) | .outcome' <"$TMP/out"; }

echo '== ADD =='
reset; acct openrouter https://openrouter.ai/api "$KEY" "$FLASH"
eq_t 'rc' 0 "$(run)"
eq_t 'outcome: added' added "$(outcome openrouter)"
eq_t 'route: provider' openrouter "$(envv openrouter FIVEDIVE_CODEX_PROVIDER)"
eq_t 'route: key variable' FIVEDIVE_CODEX_API_KEY "$(envv openrouter FIVEDIVE_CODEX_KEY_VAR)"
eq_t "route: the account's own key, copied" "$KEY" "$(envv openrouter FIVEDIVE_CODEX_API_KEY)"
eq_t 'route: a non-OpenAI account model leaves the Codex default' "$LUNA" "$(envv openrouter FIVEDIVE_CODEX_MODEL)"
eq_t 'the claude half is untouched' "$FLASH|$KEY" "$(envv openrouter ANTHROPIC_DEFAULT_OPUS_MODEL)|$(envv openrouter ANTHROPIC_AUTH_TOKEN)"
eq_t 'no demo-ai account on this box' no_account "$(outcome demo-ai)"
if grep -q "$KEY" "$TMP/out" "$TMP/err"; then bad_t 'SECRET: the key shows in the output'; else ok_t 'SECRET: no key in the output'; fi
# account list --json's codexRoute is this value (DIVE-10453's test covers the
# list plumbing around it).
_acct_env_load "$AUTH_PROFILES_DIR/openrouter/combined.env"; account_codex_route_v openrouter
eq_t "account list's codexRoute for it (what the hire picker reads)" "{\"provider\":\"openrouter\",\"model\":\"$LUNA\"}" "$ACCOUNT_CODEX_ROUTE"
account_types_authed_arr openrouter
eq_t '... and its logins stay claude only (never the hire default)' claude "${ACCOUNT_TYPES_AUTHED[*]}"

echo '== ONCE =='
before=$(md5sum <"$AUTH_PROFILES_DIR/openrouter/combined.env")
eq_t 'second run rc' 0 "$(run)"
eq_t 'second run: has_route' has_route "$(outcome openrouter)"
eq_t 'second run changes no byte' "$before" "$(md5sum <"$AUTH_PROFILES_DIR/openrouter/combined.env")"

echo '== MODEL =='
reset; acct openrouter https://openrouter.ai/api "$KEY" "$TERRA"
run >/dev/null
eq_t 'an OpenAI account model is the Codex model too' "$TERRA" "$(envv openrouter FIVEDIVE_CODEX_MODEL)"

echo '== DEMO =='
reset; acct demo-ai https://openrouter.ai/api "$KEY" "$FLASH"
eq_t 'rc' 0 "$(run)"
eq_t 'my.5dive demo-ai: added' added "$(outcome demo-ai)"
eq_t '... with the route' openrouter "$(envv demo-ai FIVEDIVE_CODEX_PROVIDER)"

echo '== SKIP =='
reset
acct openrouter https://openrouter.ai/api "5dr-$(printf '%064d' 0)" "$FLASH"
eq_t 'relay box rc' 0 "$(run)"
eq_t 'relay box: not_openrouter_key' not_openrouter_key "$(outcome openrouter)"
eq_t 'relay box: no route written' "" "$(envv openrouter FIVEDIVE_CODEX_PROVIDER)"
reset; acct openrouter http://192.168.1.20:11434 "$KEY" qwen3 'FIVEDIVE_CUSTOM_HARNESS=claude' 'FIVEDIVE_CUSTOM_BASE_URL=http://192.168.1.20:11434'
run >/dev/null
eq_t '«Your own AI»: not_included, no route' "not_included|" "$(outcome openrouter)|$(envv openrouter FIVEDIVE_CODEX_PROVIDER)"
reset; acct openrouter https://api.deepseek.com/anthropic "$KEY" "$FLASH"
run >/dev/null
eq_t 'another base URL: not_included, no route' "not_included|" "$(outcome openrouter)|$(envv openrouter FIVEDIVE_CODEX_PROVIDER)"
reset; acct openrouter https://openrouter.ai/api "$KEY" "$FLASH"
mkdir -p "$AUTH_PROFILES_DIR/openrouter/codex"; printf '{"auth_mode":"apikey","OPENAI_API_KEY":"sk-x"}' >"$AUTH_PROFILES_DIR/openrouter/codex/auth.json"
run >/dev/null
eq_t 'own Codex login: has_codex_login, no route' "has_codex_login|" "$(outcome openrouter)|$(envv openrouter FIVEDIVE_CODEX_PROVIDER)"
reset; acct client-or https://openrouter.ai/api "$KEY" "$FLASH"
run >/dev/null
eq_t "a client's own OpenRouter account is not the included AI" "" "$(envv client-or FIVEDIVE_CODEX_PROVIDER)"
eq_t 'extra args are refused' "$E_USAGE" "$( ( JSON_MODE=1; cmd_account_codex_backfill x ) >/dev/null 2>&1; echo $?)"

echo '== WIRING =='
main_case=$(grep -A2 -E '^ +_codex_backfill\)$' src/main.sh)
grep -q 'with_registry_lock cmd_account_codex_backfill' <<<"$main_case" \
  && ok_t 'main.sh dispatches it under the registry lock' || bad_t 'main.sh dispatches it under the registry lock'
su_call=$(grep -A1 '5dive" account _codex_backfill' src/cmd_selfupdate.sh)
grep -q '5dive" account _codex_backfill >/dev/null 2>&1 \\$' src/cmd_selfupdate.sh \
  && grep -q '|| warn' <<<"$su_call" \
  && ok_t 'self-update runs it and only warns on failure' || bad_t 'self-update runs it and only warns on failure'

echo '== CONTROL =='
MUT="$TMP/cmd_account_mut.sh"
sed 's|elif \[\[ ! "\$key" =~ ^sk-or-\[A-Za-z0-9_.:-\]{10,250}\$ \]\]; then|elif false; then|' src/cmd_account.sh >"$MUT"
if cmp -s "$MUT" src/cmd_account.sh; then bad_t 'the key-shape check is present to drop'
else
  ok_t 'the key-shape check is present to drop'
  # shellcheck source=/dev/null
  source "$MUT"; set +e; stubs
  reset; acct openrouter https://openrouter.ai/api "5dr-$(printf '%064d' 0)" "$FLASH"
  run >/dev/null
  eq_t 'CONTROL: without it, a relay box gets a route (SKIP would go red)' openrouter "$(envv openrouter FIVEDIVE_CODEX_PROVIDER)"
fi

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
