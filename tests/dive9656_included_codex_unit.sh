#!/usr/bin/env bash
# DIVE-9656 unit: Codex on the box's included AI (the seeded OpenRouter account).
#
# WHAT IS ASSERTED HERE (graded against the SHIPPED code, sourced or extracted)
#   SAVE.     `account set <acct> --type=codex --provider=openrouter --api-key=-`
#             writes the key to OPENROUTER_API_KEY and the route (provider, base
#             url, key variable, model) to the account; the model defaults to
#             codex_included_model, --model wins, a model with no provider prefix
#             and a call with no account are refused; the replace guard sees the
#             route; an OpenAI key saved later takes the route off. The account
#             does NOT list codex among its logins (it must never become the
#             default every new hire takes), and the logins ledger stays clean.
#   RENDER.   5dive-agent-start's block writes model_provider + model + one
#             [model_providers.fivedive-included] table, keeps the seat's other
#             tables, is byte-identical on a re-run, swaps a ChatGPT id for the
#             account's model, keeps a deliberate OpenRouter pin; off the route
#             it strips exactly what it wrote and maps openai/<id> back to <id>;
#             a seat that never had the route is not touched; «Your own AI» and
#             an empty key both leave the route off. The key is never written.
#   SET-MODEL. `account set-model` moves the Codex route on an OpenAI model or
#             --codex-model, leaves it on any other model, re-pins the codex
#             seats that follow it and restarts them; a pinned seat is left.
#   CONTROLS. With the route branch, the re-pin line or the strip deleted, the
#             matching arms go red.
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
TMP=""
trap 'rc=$?; [[ -n "$TMP" ]] && rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.." || exit 1

for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh lib/models.sh \
         lib/state.sh lib/registry.sh lib/audit.sh cmd_auth.sh cmd_agent.sh cmd_account.sh; do
  # shellcheck source=/dev/null
  source "src/$f"
done
set +e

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

require_root() { :; }
chown() { :; }
step() { :; }
warn() { :; }
secret_file_secure() { :; }
secrets_group() { echo root; }
audit_log() { :; }
normalize_profile_seed_perms() { :; }
registry_read() { cat "$TMP/reg"; }
_restart_decide() { printf 'restart idle\n'; }
systemctl() { local u="${2#*@}"; printf '%s\n' "${u%.service}" >>"$TMP/restarts"; }
# codex_apply_openai_key writes auth.json through Codex itself; only the route
# drop after it is under test here.
codex_apply_openai_key() { mkdir -p "$AUTH_PROFILES_DIR/$2/codex"; printf '{"auth_mode":"apikey"}' >"$AUTH_PROFILES_DIR/$2/codex/auth.json"; }

envv() { profile_env_value "$1" "$2"; }
seat() { # <name> <type> <profile> [codex model]
  mkdir -p "$TMP/home/agent-$1/.codex"
  if [[ -n "${4:-}" ]]; then printf 'model = "%s"\napproval_policy = "never"\n' "$4"; else printf 'approval_policy = "never"\n'; fi \
    >"$TMP/home/agent-$1/.codex/config.toml"
  jq --arg n "$1" --arg t "$2" --arg p "$3" '.agents[$n] = {type:$t, authProfile:$p}' "$TMP/reg" >"$TMP/reg.n" && mv "$TMP/reg.n" "$TMP/reg"
}
cxmodel() { awk '/^[ \t]*\[/ { exit } /^[ \t]*model[ \t]*=/ { v=$0; sub(/^[^=]*=[ \t]*"?/, "", v); sub(/"?[ \t]*$/, "", v); print v; exit }' "$TMP/home/agent-$1/.codex/config.toml"; }
save() { # <account> [args...] -> rc; the key on stdin
  local a="$1"; shift
  : >"$TMP/restarts"
  ( JSON_MODE=1; printf '%s' "$KEY" | cmd_account_set "$a" --type=codex "$@" --api-key=- ) >"$TMP/out" 2>"$TMP/err"; echo $?
}
setmodel() { : >"$TMP/restarts"; ( JSON_MODE=1; cmd_account_set_model "$@" ) >"$TMP/out" 2>"$TMP/err"; echo $?; }
restarted() { sort "$TMP/restarts" | tr '\n' ' ' | sed 's/ $//'; }

fixture() {
  rm -rf "${AUTH_PROFILES_DIR:?}" "${TMP:?}/home"; mkdir -p "$AUTH_PROFILES_DIR/openrouter"
  printf '%s' '{"agents":{}}' >"$TMP/reg"
  # The seeded account as the claude write leaves it (_apply_byo_claude).
  printf 'ANTHROPIC_BASE_URL=https://openrouter.ai/api\nANTHROPIC_AUTH_TOKEN=%s\nANTHROPIC_DEFAULT_OPUS_MODEL=%s\nANTHROPIC_DEFAULT_SONNET_MODEL=%s\nCLAUDE_CODE_OAUTH_TOKEN=\nANTHROPIC_API_KEY=\n' \
    "$KEY" "$FLASH" "$FLASH" >"$AUTH_PROFILES_DIR/openrouter/combined.env"
}

echo '== SAVE =='
fixture
seat cx codex openrouter
seat cl claude openrouter
eq_t 'save rc' 0 "$(save openrouter --provider=openrouter)"
eq_t 'the key lands in FIVEDIVE_CODEX_API_KEY' "$KEY" "$(envv openrouter FIVEDIVE_CODEX_API_KEY)"
eq_t '... not in OPENROUTER_API_KEY (which reads as a pi login)' "" "$(envv openrouter OPENROUTER_API_KEY)"
eq_t 'route: provider' openrouter "$(envv openrouter FIVEDIVE_CODEX_PROVIDER)"
eq_t 'route: base url' https://openrouter.ai/api/v1 "$(envv openrouter FIVEDIVE_CODEX_BASE_URL)"
eq_t 'route: key variable' FIVEDIVE_CODEX_API_KEY "$(envv openrouter FIVEDIVE_CODEX_KEY_VAR)"
eq_t 'route: model defaults to the approved one' "$LUNA" "$(envv openrouter FIVEDIVE_CODEX_MODEL)"
eq_t 'the claude half of the account is untouched' "$FLASH" "$(envv openrouter ANTHROPIC_DEFAULT_OPUS_MODEL)"
eq_t 'only the codex seat on the account restarts' cx "$(restarted)"
eq_t 'the envelope names codex/openrouter and the model' "codex openrouter $LUNA" \
  "$(tail -1 "$TMP/out" | jq -r '[.data.type, .data.provider, .data.model] | join(" ")')"
account_types_authed_arr openrouter
eq_t 'the account does not list codex as a login (never the hire default)' claude "${ACCOUNT_TYPES_AUTHED[*]}"
account_codex_route openrouter && ok_t 'account_codex_route sees the route' || bad_t 'account_codex_route sees the route'
account_logins_sync
eq_t 'the logins ledger holds no codex line for it' 0 "$(grep -c $'\tcodex\t' "$AUTH_PROFILES_DIR/.logins" 2>/dev/null || true)"
eq_t 'a second save without --replace is refused' "$E_CONFLICT" "$(save openrouter --provider=openrouter)"
eq_t 'with --replace and --model it moves' 0 "$(save openrouter --provider=openrouter --model=$TERRA --replace)"
eq_t '... to that model' "$TERRA" "$(envv openrouter FIVEDIVE_CODEX_MODEL)"
eq_t 'one assignment per variable after two saves' 1 "$(grep -c '^FIVEDIVE_CODEX_MODEL=' "$AUTH_PROFILES_DIR/openrouter/combined.env")"
eq_t 'a re-key without --model keeps the account model' 0 "$(save openrouter --provider=openrouter --replace)"
eq_t '... still on it' "$TERRA" "$(envv openrouter FIVEDIVE_CODEX_MODEL)"
eq_t 'a model with no provider prefix is refused' "$E_VALIDATION" "$(save openrouter --provider=openrouter --model=gpt-6-luna --replace)"
eq_t 'no account is refused' "$E_USAGE" "$( ( JSON_MODE=1; printf '%s' "$KEY" | cmd_auth_set codex --provider=openrouter --api-key=- ) >/dev/null 2>&1; echo $?)"
eq_t 'an unknown provider is still refused' "$E_VALIDATION" "$(save openrouter --provider=nosuch --replace)"
eq_t 'an OpenAI key saved on the account: rc' 0 "$(save openrouter --replace)"
eq_t '... takes the route and its key off' "" "$(envv openrouter FIVEDIVE_CODEX_PROVIDER)$(envv openrouter FIVEDIVE_CODEX_MODEL)$(envv openrouter FIVEDIVE_CODEX_API_KEY)"
account_codex_route openrouter && bad_t '... and account_codex_route says so' || ok_t '... and account_codex_route says so'

echo '== RENDER =='
eval "$(sed -n '/^# >>> included-ai codex (DIVE-9656) >>>$/,/^# <<< included-ai codex (DIVE-9656) <<<$/p' bin/5dive-agent-start)"
declare -F included_ai_codex_apply >/dev/null && ok_t 'the block extracts from 5dive-agent-start' || bad_t 'the block extracts from 5dive-agent-start'
H="$TMP/seat/.codex"; CFG="$H/config.toml"
base() { mkdir -p "$H"; printf '%s' "$1" >"$CFG"; }
route() { export FIVEDIVE_CODEX_PROVIDER=openrouter FIVEDIVE_CODEX_BASE_URL=https://openrouter.ai/api/v1 \
                 FIVEDIVE_CODEX_KEY_VAR=FIVEDIVE_CODEX_API_KEY FIVEDIVE_CODEX_MODEL="$LUNA" FIVEDIVE_CODEX_API_KEY="$KEY"; }
noroute() { unset FIVEDIVE_CODEX_PROVIDER FIVEDIVE_CODEX_BASE_URL FIVEDIVE_CODEX_KEY_VAR FIVEDIVE_CODEX_MODEL FIVEDIVE_CODEX_API_KEY FIVEDIVE_CUSTOM_HARNESS; }
top() { awk -v k="$1" '/^[ \t]*\[/ { exit } $0 ~ "^[ \t]*" k "[ \t]*=" { v=$0; sub(/^[^=]*=[ \t]*"?/, "", v); sub(/"?[ \t]*$/, "", v); print v; exit }' "$CFG"; }
BASE=$'model = "gpt-6.2-sol"\napproval_policy = "never"\nsandbox_mode = "danger-full-access"\n\n[projects."/w"]\ntrust_level = "trusted"\n\n[mcp_servers.telegram]\ncommand = "bun"\n'
noroute; route
base "$BASE"; included_ai_codex_apply "$H" 2>"$TMP/err"
eq_t 'on: model_provider is the included route' fivedive-included "$(top model_provider)"
eq_t 'on: a ChatGPT id is swapped for the account model' "$LUNA" "$(top model)"
eq_t 'on: one route table' 1 "$(grep -c '^\[model_providers\.fivedive-included\]$' "$CFG")"
eq_t 'on: the table names the base url, the key VARIABLE and responses' \
  'base_url = "https://openrouter.ai/api/v1"|env_key = "FIVEDIVE_CODEX_API_KEY"|wire_api = "responses"' \
  "$(grep -E '^(base_url|env_key|wire_api) =' "$CFG" | paste -sd'|')"
grep -qF "$KEY" "$CFG" && bad_t 'on: the key itself is never written' || ok_t 'on: the key itself is never written'
eq_t 'on: the seat keeps its other settings and tables' 'never|danger-full-access|1|1' \
  "$(top approval_policy)|$(top sandbox_mode)|$(grep -c '^\[projects\."/w"\]$' "$CFG")|$(grep -c '^\[mcp_servers\.telegram\]$' "$CFG")"
eq_t 'on: the file stays 0600' 600 "$(stat -c %a "$CFG")"
cp "$CFG" "$TMP/once"; included_ai_codex_apply "$H"; included_ai_codex_apply "$H"
cmp -s "$CFG" "$TMP/once" && ok_t 'on: a re-run is byte-identical (no drift, no blank-line creep)' || bad_t 'on: a re-run is byte-identical' "$(diff "$TMP/once" "$CFG")"
base "${BASE/gpt-6.2-sol/z-ai\/glm-4.6}"; included_ai_codex_apply "$H"
eq_t 'on: a deliberate OpenRouter pin is kept' z-ai/glm-4.6 "$(top model)"
base $'approval_policy = "never"\n'; included_ai_codex_apply "$H"
eq_t 'on: a seat with no model gets the account model' "$LUNA" "$(top model)"
rm -f "$CFG"; included_ai_codex_apply "$H"
eq_t 'on: a seat with no config yet gets the route' "fivedive-included $LUNA" "$(top model_provider) $(top model)"
base "$BASE"; included_ai_codex_apply "$H"; noroute; included_ai_codex_apply "$H"
eq_t 'off: model_provider is gone' "" "$(top model_provider)"
eq_t 'off: the route table is gone' 0 "$(grep -c 'fivedive-included' "$CFG")"
eq_t 'off: openai/gpt-6-luna goes back to the id Codex knows on ChatGPT' gpt-6-luna "$(top model)"
eq_t 'off: the other tables stay' '1|1' "$(grep -c '^\[projects\."/w"\]$' "$CFG")|$(grep -c '^\[mcp_servers\.telegram\]$' "$CFG")"
route; FIVEDIVE_CODEX_MODEL=z-ai/glm-4.6; base "$BASE"; included_ai_codex_apply "$H"; noroute; included_ai_codex_apply "$H"
eq_t 'off: a non-OpenAI OpenRouter id is dropped (Codex takes its default)' "" "$(top model)"
base "$BASE"; cp "$CFG" "$TMP/never"; included_ai_codex_apply "$H"
cmp -s "$CFG" "$TMP/never" && ok_t 'off: a seat that never had the route is untouched' || bad_t 'off: a seat that never had the route is untouched' "$(diff "$TMP/never" "$CFG")"
base $'model_provider = "openrouter"\nmodel = "openai/gpt-6.1-terra"\n\n[model_providers.openrouter]\nbase_url = "https://openrouter.ai/api/v1"\n'
cp "$CFG" "$TMP/own"; included_ai_codex_apply "$H"
cmp -s "$CFG" "$TMP/own" && ok_t 'off: a seat on its own OpenRouter key (agent create --provider) is untouched' || bad_t 'off: own OpenRouter seat untouched' "$(diff "$TMP/own" "$CFG")"
route; export FIVEDIVE_CUSTOM_HARNESS=codex; base "$BASE"; included_ai_codex_apply "$H"
eq_t 'your own AI on the account wins: no included route' "" "$(top model_provider)"
noroute; route; FIVEDIVE_CODEX_API_KEY=""; base "$BASE"; included_ai_codex_apply "$H" 2>"$TMP/err"
eq_t 'an empty key leaves the route off' "" "$(top model_provider)"
grep -q 'FIVEDIVE_CODEX_API_KEY, which is empty' "$TMP/err" && ok_t '... and says so in the journal' || bad_t '... and says so in the journal' "$(cat "$TMP/err")"
noroute; route; FIVEDIVE_CODEX_BASE_URL='https://x" y'; base "$BASE"; included_ai_codex_apply "$H" 2>/dev/null
eq_t 'a malformed route value is never written into TOML' "" "$(top model_provider)"
noroute
grep -q 'included_ai_codex_apply "\$HOME/.codex"' bin/5dive-agent-start \
  && [[ $(grep -n 'included_ai_codex_apply "\$HOME/.codex"' bin/5dive-agent-start | cut -d: -f1) -lt $(grep -n '^\[\[ "\$TYPE" == hermes \]\] || custom_ai_apply "\$TYPE"$' bin/5dive-agent-start | cut -d: -f1) ]] \
  && ok_t 'the start runs it for codex seats, before your own AI' || bad_t 'the start runs it for codex seats, before your own AI'

echo '== SET-MODEL =='
setfix() {
  fixture
  { printf 'FIVEDIVE_CODEX_API_KEY=%s\nFIVEDIVE_CODEX_PROVIDER=openrouter\nFIVEDIVE_CODEX_BASE_URL=https://openrouter.ai/api/v1\n' "$KEY"
    printf 'FIVEDIVE_CODEX_KEY_VAR=FIVEDIVE_CODEX_API_KEY\nFIVEDIVE_CODEX_MODEL=%s\n' "$LUNA"; } >>"$AUTH_PROFILES_DIR/openrouter/combined.env"
  seat follow codex openrouter "$LUNA"      # on the route's model: follows
  seat fresh codex openrouter gpt-6.2-sol   # a ChatGPT id: follows
  seat pinned codex openrouter z-ai/glm-4.6 # a deliberate pin: left
  seat other codex client-chatgpt gpt-6.2-sol  # another account: untouched
}
setfix
eq_t 'a non-OpenAI included model: rc' 0 "$(setmodel openrouter --model=$FLASH)"
eq_t '... leaves the Codex route where it is' "$LUNA" "$(envv openrouter FIVEDIVE_CODEX_MODEL)"
eq_t '... re-pins no codex seat' "$LUNA" "$(cxmodel follow)"
eq_t '... restarts no codex seat' "" "$(restarted)"
eq_t '... and reports the route unchanged' "false $LUNA" "$(tail -1 "$TMP/out" | jq -r '[.data.codex.changed, .data.codex.model] | map(tostring) | join(" ")')"
eq_t 'an OpenAI included model: rc' 0 "$(setmodel openrouter --model=$TERRA)"
eq_t '... moves the Codex route' "$TERRA" "$(envv openrouter FIVEDIVE_CODEX_MODEL)"
eq_t '... re-pins the seat on the old route model' "$TERRA" "$(cxmodel follow)"
eq_t '... and the seat on a ChatGPT id' "$TERRA" "$(cxmodel fresh)"
eq_t '... leaves the deliberate pin' z-ai/glm-4.6 "$(cxmodel pinned)"
eq_t '... and the seat on another account' gpt-6.2-sol "$(cxmodel other)"
eq_t '... restarts the two that moved, not the pinned one' "follow fresh" "$(restarted)"
eq_t '... and reports them as codex rows' '{"type":"codex","to":"openai/gpt-6.1-terra","repinned":true}' \
  "$(tail -1 "$TMP/out" | jq -c '.data.agents[] | select(.name == "follow") | {type, to, repinned}')"
setfix
eq_t '--codex-model moves Codex on any included model: rc' 0 "$(setmodel openrouter --model=$FLASH --codex-model=$TERRA)"
eq_t '... to it' "$TERRA" "$(envv openrouter FIVEDIVE_CODEX_MODEL)"
eq_t '... while claude takes --model' "$FLASH" "$(envv openrouter ANTHROPIC_DEFAULT_OPUS_MODEL)"
eq_t 'a --codex-model with no provider prefix is refused' "$E_VALIDATION" "$(setmodel openrouter --model=$FLASH --codex-model=gpt-6-luna)"
fixture; seat cx codex openrouter gpt-6.2-sol
eq_t 'an account with no Codex route: rc' 0 "$(setmodel openrouter --model=$TERRA)"
eq_t '... touches no codex seat' gpt-6.2-sol "$(cxmodel cx)"
eq_t '... and reports no route' null "$(tail -1 "$TMP/out" | jq -c .data.codex)"

echo '== CONTROLS =='
fn=$(declare -f cmd_account_set_model)
grep -q 'write_runtime_model codex "\$agent" "\$want"' <<<"$fn" && ok_t 'the codex re-pin line is present to delete' || bad_t 'codex re-pin line not found; control is void'
eval "$(sed 's/write_runtime_model codex "\$agent" "\$want"/:/' <<<"$fn")"
setfix; setmodel openrouter --model=$TERRA >/dev/null
[[ "$(cxmodel follow)" == "$LUNA" ]] && ok_t 'CONTROL: with the codex re-pin deleted, the follower stays (SET-MODEL would go red)' || bad_t 'CONTROL: codex re-pin deletion changed nothing' "$(cxmodel follow)"
eval "$fn"
afn=$(declare -f cmd_auth_set)
grep -q 'codex_apply_account_provider "\$byo_provider"' <<<"$afn" && ok_t 'the route branch is present to delete' || bad_t 'route branch not found; control is void'
eval "$(sed 's/if \[\[ "\$type" == codex && -n "\$byo_provider" \]\] && codex_provider_var/if false \&\& codex_provider_var/' <<<"$afn")"
fixture
[[ "$(save openrouter --provider=openrouter)" != 0 && -z "$(envv openrouter FIVEDIVE_CODEX_PROVIDER)" ]] \
  && ok_t 'CONTROL: with the route branch deleted, codex on openrouter is refused as before (SAVE would go red)' \
  || bad_t 'CONTROL: route-branch deletion changed nothing'
eval "$afn"
rfn=$(declare -f included_ai_codex_apply)
grep -q 'local mode=off;' <<<"$rfn" && ok_t 'the off branch is present to delete' || bad_t 'off branch not found; control is void'
eval "$(sed 's/local mode=off;/local mode=off; included_ai_codex_on || return 0;/' <<<"$rfn")"
route; base "$BASE"; included_ai_codex_apply "$H"; noroute; included_ai_codex_apply "$H"
[[ "$(top model_provider)" == fivedive-included ]] \
  && ok_t 'CONTROL: with the strip deleted, a seat moved off keeps the dead route (RENDER would go red)' \
  || bad_t 'CONTROL: strip deletion changed nothing' "$(cat "$CFG")"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[[ $FAIL -eq 0 ]]
