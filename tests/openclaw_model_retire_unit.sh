#!/usr/bin/env bash
# DIVE-11709 — `agent _retire_openclaw_models`: Moonshot retires kimi-k2.6 at the
# end of December 2026, and a seat's model is read only at create and `auth set`.
# Each update moves exactly moonshot/kimi-k2.6 to moonshot/kimi-k3, in every file
# the seat's boot reads the model from. Graded against the SHIPPED functions,
# extracted from src/cmd_agent.sh, and against the REAL boot block for the restart.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
TMP=$(mktemp -d)
trap 'rc=$?; rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
ROOT=$PWD
pass=0; fail=0
okt() { printf '  ok   %s\n' "$1"; pass=$((pass+1)); }
no()  { printf '  FAIL %s\n' "$1"; fail=$((fail+1)); }
is()  { [[ "$2" == "$3" ]] && okt "$1" || no "$1 (got '$2', want '$3')"; }

# shellcheck disable=SC1091
source "$ROOT/src/header.sh"; set +eu
# shellcheck disable=SC1091
source "$ROOT/src/lib/models.sh"
for fn in cmd_agent_retire_openclaw_models _openclaw_model_in _openclaw_model_write; do
  sed -n "/^${fn}()/,/^}/p" "$ROOT/src/cmd_agent.sh"
done >"$TMP/fn.sh"
is "functions extracted" "$(grep -cE '^(cmd_agent_retire_openclaw_models|_openclaw_model_in|_openclaw_model_write)\(\)' "$TMP/fn.sh")" "3"
# shellcheck disable=SC1091
source "$TMP/fn.sh"
fail() { printf 'FAIL(%s) %s\n' "$1" "$2" >&2; return "${1:-1}"; }
require_root() { :; }; warn() { :; }
okmsg=""; ok() { okmsg="$1"; }
AGENT_HOME_ROOT="$TMP/home"; AUTH_PROFILES_DIR="$TMP/profiles"; ENV_DIR="$TMP/agents.d"; REGISTRY="$TMP/agents.json"
registry_read() { cat "$REGISTRY"; }
audit_log() { printf '%s\n' "$*" >>"$TMP/audit.log"; }
openclaw_catalog_ids() { echo "$1" >>"$TMP/asked"; cat "$TMP/catalog"; }
OLD=moonshot/kimi-k2.6 NEW=moonshot/kimi-k3
cfg() { mkdir -p "$(dirname "$1")"; printf '%s\n' "$2" >"$1"; chmod 600 "$1"; }
prim() { jq -r '.agents.defaults.model | if type == "object" then .primary else . end' "$1"; }
seat() { printf '%s/agent-%s/.openclaw/openclaw.json' "$AGENT_HOME_ROOT" "$1"; }
stamp() { printf '%s/agent-%s/.openclaw/.5dive-account-model' "$AGENT_HOME_ROOT" "$1"; }

echo "== 1. the successor table =="
is "K2.6 -> K3" "$(openclaw_model_successor $OLD)" "$NEW"
for m in $NEW moonshot/kimi-k2.7-code moonshot/kimi-k2.6-x kimi-k2.6 openrouter/moonshotai/kimi-k2.6 google/gemini-3.5-flash ""; do
  openclaw_model_successor "$m" >/dev/null && no "'$m' has a successor" || okt "'$m': no successor"
done
is "a new seat starts on the id old ones move to" "${OPENCLAW_PROVIDER_MODEL[moonshot]}" "$NEW"

SHARED="$AGENT_HOME_ROOT/claude/.openclaw/openclaw.json"; PROF="$AUTH_PROFILES_DIR/kimi/openclaw/.openclaw/openclaw.json"
setup() {
  rm -rf "$AGENT_HOME_ROOT" "$AUTH_PROFILES_DIR" "$ENV_DIR" "$TMP/audit.log" "$TMP/asked"; mkdir -p "$ENV_DIR"
  cfg "$SHARED" '{"agents":{"defaults":{"model":{"primary":"moonshot/kimi-k2.6"}}}}'
  cfg "$PROF"   '{"agents":{"defaults":{"model":{"primary":"moonshot/kimi-k2.6"}}}}'
  cfg "$(seat a)" '{"channels":{"telegram":{"allowFrom":["1"]}},"agents":{"defaults":{"model":{"primary":"moonshot/kimi-k2.6","fallbacks":["x/y"]},"timeoutSeconds":9}}}'
  printf '%s\n' "$OLD" >"$(stamp a)"
  cfg "$(seat str)"  '{"agents":{"defaults":{"model":"moonshot/kimi-k2.6"}}}'
  cfg "$(seat code)" '{"agents":{"defaults":{"model":{"primary":"moonshot/kimi-k2.7-code"}}}}'
  cfg "$(seat or)"   '{"agents":{"defaults":{"model":{"primary":"openrouter/moonshotai/kimi-k2.6"}}}}'
  cfg "$(seat none)" '{"channels":{}}'
  cfg "$(seat torn)" '{"agents": moonshot/kimi-k2.6'
  cfg "$(seat pin)"  '{"agents":{"defaults":{"model":{"primary":"moonshot/kimi-k2.6"}}}}'
  printf 'AGENT_NAME=pin\nAGENT_MODEL=%s\nAGENT_OPENCLAW_PORT=18790\n' "$OLD" >"$ENV_DIR/pin.env"
  printf 'AGENT_NAME=code\nAGENT_MODEL=moonshot/kimi-k2.7-code\n' >"$ENV_DIR/code.env"
  printf 'AGENT_NAME=herm\nAGENT_MODEL=%s\n' "$OLD" >"$ENV_DIR/herm.env"
  jq -n '{agents: {a:{type:"openclaw"}, pin:{type:"openclaw"}, code:{type:"openclaw"}, herm:{type:"hermes"}}}' >"$REGISTRY"
}

echo "== 2. one run moves every copy of exactly that id =="
setup; printf '%s\n' "$NEW" moonshot/kimi-k2.7-code >"$TMP/catalog"
untouched=$(cat "$(seat code)" "$(seat or)" "$(seat none)" "$(seat torn)" "$ENV_DIR/code.env" "$ENV_DIR/herm.env" | sha256sum)
cmd_agent_retire_openclaw_models 2>"$TMP/err"; is "rc 0" "$?" "0"
is "the box's own copy"      "$(prim "$SHARED")" "$NEW"
is "an account's copy"       "$(prim "$PROF")" "$NEW"
is "the seat's copy"         "$(prim "$(seat a)")" "$NEW"
is "the rest of the seat's file is kept" "$(jq -c '[.channels.telegram.allowFrom, .agents.defaults.model.fallbacks, .agents.defaults.timeoutSeconds]' "$(seat a)")" '[["1"],["x/y"],9]'
is "its mode is kept"        "$(stat -c %a "$(seat a)")" "600"
is "the seat's account stamp" "$(cat "$(stamp a)")" "$NEW"
is "a model written as a bare string" "$(prim "$(seat str)")" "$NEW"
is "a model set with agent config: only that line" "$(cat "$ENV_DIR/pin.env")" $'AGENT_NAME=pin\nAGENT_MODEL=moonshot/kimi-k3\nAGENT_OPENCLAW_PORT=18790'
is "K2.7 Code, OpenRouter's K2.6, no model, a broken file, another agent type: byte for byte the same" \
  "$(cat "$(seat code)" "$(seat or)" "$(seat none)" "$(seat torn)" "$ENV_DIR/code.env" "$ENV_DIR/herm.env" | sha256sum)" "$untouched"
is "summary" "$okmsg" "moved 7 openclaw model setting(s) off a retiring model; 0 kept"
is "one moved: line each" "$(grep -c '^moved: ' "$TMP/err")" "7"
is "one audit row each" "$(grep -c "^agent model-move ok 0 -- .* from=$OLD to=$NEW\$" "$TMP/audit.log")" "7"
is "openclaw's list was read once" "$(wc -l <"$TMP/asked" | tr -d ' ')" "1"
rm -f "$TMP/asked"; cmd_agent_retire_openclaw_models 2>/dev/null
is "a second run moves nothing" "$okmsg" "moved 0 openclaw model setting(s) off a retiring model; 0 kept"
[[ ! -e "$TMP/asked" ]] && okt "and does not start openclaw" || no "openclaw was asked with nothing to move"

echo "== 3. an openclaw that does not know the new model =="
setup; echo moonshot/kimi-k2.6 >"$TMP/catalog"
cmd_agent_retire_openclaw_models 2>"$TMP/err"
is "keeps the old id" "$(prim "$(seat a)")" "$OLD"
grep -qxF "kept: $(seat a) on $OLD (the installed openclaw does not list $NEW)" "$TMP/err" && okt "and says so" || no "no kept: line"
setup; : >"$TMP/catalog"
cmd_agent_retire_openclaw_models 2>/dev/null
is "an empty list is not a no: the seat moves" "$(prim "$(seat a)")" "$NEW"

echo "== 4. the next restart keeps the move, and the seat still follows its account =="
block=$(awk '/Inherit the profile.s model defaults/{on=1} /DIVE-7721: a seat with a channel runs/{exit} on{print}' bin/5dive-agent-start)
[[ "$block" == *OC_ACCOUNT_STAMP* ]] && okt "boot block found" || no "boot block not found"
block="${block//\/home\/claude\/.local\/bin\/openclaw/$TMP/openclaw}"; block="${block//\/home\/claude\/.openclaw\/openclaw.json/$SHARED}"
cat >"$TMP/openclaw" <<'S'
#!/bin/bash
cfg="$HOME/.openclaw/openclaw.json"; p=$(cat); jq --argjson p "$p" '. * $p' "$cfg" >"$cfg.new" && mv "$cfg.new" "$cfg"
S
chmod +x "$TMP/openclaw"
boot() { HOME="$AGENT_HOME_ROOT/agent-a" AGENT_MODEL="" bash -c "$block" 2>/dev/null; }
boot; is "after the restart" "$(prim "$(seat a)")" "$NEW"
# The account had moved on before the update ran: the seat must follow it, not
# read as pinned by hand because only its model moved.
setup; echo "$NEW" >"$TMP/catalog"; cfg "$SHARED" '{"agents":{"defaults":{"model":{"primary":"openai/gpt-5.6"}}}}'
cmd_agent_retire_openclaw_models 2>/dev/null; boot
is "an account already on another model still wins" "$(prim "$(seat a)")" "openai/gpt-5.6"

echo "== 5. wired =="
grep -qF '"$BIN_DIR/5dive" agent _retire_openclaw_models' install.sh && okt "install.sh runs it on every update" || no "install.sh does not run it"
grep -qF 'with_registry_lock cmd_agent_retire_openclaw_models' src/main.sh && okt "the verb is dispatched" || no "verb not wired"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[[ "$fail" -eq 0 ]]
