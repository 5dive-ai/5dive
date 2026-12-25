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
for fn in cmd_agent_retire_openclaw_models _openclaw_model_in _openclaw_model_write _openclaw_kimi_declare _openclaw_file_swap _openclaw_takes_kimi; do
  sed -n "/^${fn}()/,/^}/p" "$ROOT/src/cmd_agent.sh"
done >"$TMP/fn.sh"
is "functions extracted" "$(grep -cE '^(cmd_agent_retire_openclaw_models|_openclaw_model_in|_openclaw_model_write|_openclaw_kimi_declare|_openclaw_file_swap|_openclaw_takes_kimi)\(\)' "$TMP/fn.sh")" "6"
# shellcheck disable=SC1091
source "$TMP/fn.sh"
fail() { printf 'FAIL(%s) %s\n' "$1" "$2" >&2; return "${1:-1}"; }
require_root() { :; }; warn() { :; }
okmsg=""; ok() { okmsg="$1"; }
AGENT_HOME_ROOT="$TMP/home"; AUTH_PROFILES_DIR="$TMP/profiles"; ENV_DIR="$TMP/agents.d"; REGISTRY="$TMP/agents.json"
registry_read() { cat "$REGISTRY"; }
audit_log() { printf '%s\n' "$*" >>"$TMP/audit.log"; }
sudo() { shift 2; "$@"; }
# With a home: the list once our Moonshot models are in that home's config
# ($TMP/with). Without one: the list openclaw has on its own ($TMP/catalog).
openclaw_catalog_ids() {
  echo "$1" >>"$TMP/asked"; [[ -n "${2:-}" ]] || { cat "$TMP/catalog"; return; }
  echo "$2" >"$TMP/askhome"; jq -c '[.models.providers.moonshot.models[].id]' "$2/.openclaw/openclaw.json" >"$TMP/askcfg"; cat "$TMP/with"
}
OLD=moonshot/kimi-k2.6 NEW=moonshot/kimi-k3
cfg() { mkdir -p "$(dirname "$1")"; printf '%s\n' "$2" >"$1"; chmod 600 "$1"; }
prim() { jq -r '.agents.defaults.model | if type == "object" then .primary else . end' "$1"; }
kimi() { jq -r '[.models.providers.moonshot.models[]?.id] | join(" ")' "$1"; }
ALL3="kimi-k3 kimi-k2.7-code kimi-k2.7-code-highspeed"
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
setup; : >"$TMP/catalog"; printf '%s\n' "$NEW" moonshot/kimi-k2.7-code >"$TMP/with"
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

echo "== 3. which openclaw keeps the old id =="
try() { setup; printf '%s' "$1" >"$TMP/catalog"; printf '%s' "$2" >"$TMP/with"; cmd_agent_retire_openclaw_models 2>"$TMP/err"; }
try $'moonshot/kimi-k2.6\nmoonshot/kimi-k2.7-code\n' $'moonshot/kimi-k2.6\nmoonshot/kimi-k3\n'
is "an older openclaw whose own list has no K3, but takes ours: moves" "$(prim "$(seat a)")" "$NEW"
is "it was asked with our models in the config" "$(cat "$TMP/askcfg")" '["kimi-k3","kimi-k2.7-code","kimi-k2.7-code-highspeed"]'
[[ -s "$TMP/askhome" && ! -e "$(cat "$TMP/askhome")" ]] && okt "the throwaway home is gone" || no "throwaway home left behind"
try $'moonshot/kimi-k2.6\n' ''
is "one that refuses our config: keeps the old id" "$(prim "$(seat a)")" "$OLD"
grep -qxF "kept: $(seat a) on $OLD (the installed openclaw does not accept $NEW)" "$TMP/err" && okt "and says so" || no "no kept: line"
is "and its file gets nothing" "$(jq -c '.models // "none"' "$(seat a)")" '"none"'
is "asked once, not once per file" "$(wc -l <"$TMP/asked" | tr -d ' ')" "2"
try $'moonshot/kimi-k2.6\n' $'moonshot/kimi-k2.6\n'
is "one that reads our config but drops K3: keeps the old id" "$(prim "$(seat a)")" "$OLD"
try '' ''
is "one that cannot be asked at all: moves" "$(prim "$(seat a)")" "$NEW"
printf '%s\n' "$NEW" >"$TMP/with"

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

is "a restart does not drop the Kimi models" "$(kimi "$(seat a)")" "$ALL3"

echo "== 5. openclaw 2026.11.x knows no Moonshot model: every moved file names them =="
setup; echo "$NEW" >"$TMP/catalog"
# This seat's file is on another model; only its env file pins Kimi.
cfg "$(seat pin)" '{"agents":{"defaults":{"model":{"primary":"openai/gpt-5.6"}}}}'
cfg "$PROF" '{"agents":{"defaults":{"model":{"primary":"moonshot/kimi-k2.6"}}},"models":{"mode":"merge","providers":{"zai":{"baseUrl":"z"},"moonshot":{"baseUrl":"https://api.moonshot.cn/v1","models":[{"id":"kimi-k3","name":"mine"},{"id":"own","name":"own"}]}}}}'
cmd_agent_retire_openclaw_models 2>/dev/null
is "the box's own copy" "$(kimi "$SHARED")" "$ALL3"
is "the seat's copy"    "$(kimi "$(seat a)")" "$ALL3"
is "a seat pinned in its env file" "$(kimi "$(seat pin)") $(prim "$(seat pin)")" "$ALL3 openai/gpt-5.6"
is "with the endpoint and the API" "$(jq -c '.models.providers.moonshot | [.baseUrl, .api]' "$(seat a)")" '["https://api.moonshot.ai/v1","openai-completions"]'
is "the owner's endpoint, rows and other vendors win" \
  "$(jq -c '.models | [.mode, .providers.zai.baseUrl, .providers.moonshot.baseUrl, (.providers.moonshot.models | map(.name))]' "$PROF")" \
  '["merge","z","https://api.moonshot.cn/v1",["mine","own","Kimi K2.7 Code","Kimi K2.7 Code HighSpeed"]]'
is "a seat that does not move gets nothing" "$(jq -c '.models // "none"' "$(seat code)")" '"none"'
jq -e --arg m "${NEW#*/}" 'any(.id == $m)' <<<"$OPENCLAW_MOONSHOT_MODELS" >/dev/null \
  && okt "the default Moonshot model is one we declare" || no "the default is not in OPENCLAW_MOONSHOT_MODELS"

is "no codeMode: an older openclaw rejects the whole config over it" "$(jq '[.. | objects | select(has("codeMode"))] | length' <<<"$OPENCLAW_MOONSHOT_MODELS")" "0"

echo "== 6. a new seat on a Kimi key: the real create step, against an openclaw that refuses a model it does not know =="
mkdir -p "$TMP/bin"; NODE="$TMP/bin/node"
printf '#!/bin/bash\nexec "$@"\n' >"$NODE"
cat >"$TMP/bin/openclaw" <<'S'
#!/bin/bash
cfg="$HOME/.openclaw/openclaw.json"; [[ -s "$cfg" ]] || echo '{}' >"$cfg"
put() { jq "$@" "$cfg" >"$cfg.new" && mv "$cfg.new" "$cfg"; }
case "$*" in
  *paste-api-key*) cat >/dev/null ;;
  *"--agent main list") echo moonshot:manual ;;
  "config patch --stdin") p=$(cat); put --argjson p "$p" '. * $p' ;;
  "config set agents.defaults.model.primary "*)
    jq -e --arg m "${4#*/}" 'any(.models.providers.moonshot.models[]?; .id == $m)' "$cfg" >/dev/null \
      || { echo "Unknown model: $4"; exit 1; }
    put --arg m "$4" '.agents.defaults.model.primary = $m' ;;
  *) exit 2 ;;
esac
S
chmod +x "$NODE" "$TMP/bin/openclaw"
{ sed -n '/^openclaw_normalize_model()/,/^}/p;/^_apply_byo_openclaw()/,/^}/p' src/cmd_agent_create.sh; } | sed "s|/home/claude/.local/bin/node|$NODE|" >"$TMP/create.sh"
create() ( # <model>: runs the step in an empty account, prints the config it leaves
  source "$TMP/create.sh"; TYPE_BIN[openclaw]="$TMP/bin/openclaw"; B="$TMP/acct"
  profile_type_dir() { echo "$B"; }; install() { mkdir -p "${@: -1}" "$B/.openclaw"; }; step() { :; }
  sudo() { shift 2; [[ "$1" != -H ]] || shift; "$@"; }
  fail() { echo "REFUSED: $2" >&2; exit 1; }
  _apply_byo_openclaw moonshot moonshot sk-x acct "$1" 2>"$TMP/err" || exit 1
  jq -r '"\(.agents.defaults.model.primary) \([.models.providers.moonshot.models[].id] | length) \(.models.providers.moonshot.baseUrl)"' "$B/.openclaw/openclaw.json" )
rm -rf "$TMP/acct"
is "the default model" "$(create "")" "$NEW 3 https://api.moonshot.ai/v1"
is "run again: no duplicate rows" "$(create "")" "$NEW 3 https://api.moonshot.ai/v1"
is "K2.7 Code, asked for by name" "$(create kimi-k2.7-code)" "moonshot/kimi-k2.7-code 3 https://api.moonshot.ai/v1"
jq '.models.providers.moonshot.baseUrl = "https://api.moonshot.cn/v1"' "$TMP/acct/.openclaw/openclaw.json" >"$TMP/cn" && cp "$TMP/cn" "$TMP/acct/.openclaw/openclaw.json"
is "an account on the .cn endpoint stays on it" "$(create "")" "$NEW 3 https://api.moonshot.cn/v1"
create kimi-nope >/dev/null; is "an unknown Kimi id is still refused" "$(grep -c '^REFUSED: openclaw model pin failed' "$TMP/err")" "1"

echo "== 7. a restart carries the Kimi models with the account's model =="
rm -rf "$AGENT_HOME_ROOT/agent-a"; cfg "$(seat a)" '{"channels":{}}'; cp "$TMP/acct/.openclaw/openclaw.json" "$SHARED"
boot; is "a seat with neither gets both" "$(prim "$(seat a)") $(kimi "$(seat a)")" "$NEW $ALL3"

echo "== 8. wired =="
grep -qF '"$BIN_DIR/5dive" agent _retire_openclaw_models' install.sh && okt "install.sh runs it on every update" || no "install.sh does not run it"
grep -qF 'with_registry_lock cmd_agent_retire_openclaw_models' src/main.sh && okt "the verb is dispatched" || no "verb not wired"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[[ "$fail" -eq 0 ]]
