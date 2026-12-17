#!/usr/bin/env bash
# DIVE-10882 — a new seat starts on the provider's newest model, read from the
# provider's own list, and a seat on a DEFAULTED model moves with it.
#   1. provider_model_candidates / provider_model_latest over a mocked catalog
#      per provider: the newest flagship wins; previews, -luna/-mini/-pro
#      variants, :batch routes and retired codex ids are skipped; versions
#      compare as numbers; no list at all is rc 1 and the caller keeps its
#      literal (codex_model_newest -> codex_model_default).
#   2. The 24 h cache: a fresh cache is read without a fetch, an offline box
#      reads a stale one, and nothing at all is rc 1.
#   3. The runtime defaults: hermes takes the newest; openclaw takes the newest
#      its OWN catalog carries (in its spelling), else the literal; a provider
#      with no literal gets no invented default; moonshot's Claude Code opus and
#      sonnet tiers move, haiku does not.
#   4. `agent _float_provider_models`: a defaulted codex seat moves, a chosen
#      one stays, a legacy seat moves only from the flagship family, another
#      provider and a newer version are never touched, and each move is one
#      audit row and one activity line.
set -uo pipefail

# DIVE-2211: name the tree this harness grades.
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2

TMP=$(mktemp -d)
trap 'rc=$?; rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
ROOT=$PWD
pass=0; fail=0
ok()  { printf '  ok   %s\n' "$1"; pass=$((pass+1)); }
no()  { printf '  FAIL %s\n' "$1"; fail=$((fail+1)); }
is()  { [[ "$2" == "$3" ]] && ok "$1" || no "$1 (got '$2', want '$3')"; }

# shellcheck disable=SC1091
source "$ROOT/src/header.sh"; set +eu
# shellcheck disable=SC1091
source "$ROOT/src/lib/models.sh"
# shellcheck disable=SC1091
source "$ROOT/src/lib/model_catalog.sh"
export MODEL_CATALOG_DIR="$TMP/cache"
FIX="$TMP/fx"; mkdir -p "$FIX"
export MODEL_CATALOG_FIXTURE_DIR="$FIX"

# OpenRouter-shaped catalog: {data:[{id, created}]}.
jq -n '{data: [
  {id:"openai/gpt-6.2-sol",          created:100},
  {id:"openai/gpt-6.9-astra",        created:300},
  {id:"openai/gpt-6.10-sol",         created:200},
  {id:"openai/gpt-7-luna",           created:900},
  {id:"openai/gpt-7-sol-pro",        created:900},
  {id:"openai/gpt-7-sol:batch",      created:900},
  {id:"openai/gpt-7-sol-preview",    created:900},
  {id:"moonshotai/kimi-k3",          created:100},
  {id:"moonshotai/kimi-k3.1-pro",    created:200},
  {id:"moonshotai/kimi-k4-preview",  created:900},
  {id:"moonshotai/kimi-k4-turbo",    created:900},
  {id:"google/gemini-3.8-flash",     created:300},
  {id:"google/gemini-3.9-flash-preview", created:900},
  {id:"google/gemini-4-pro",         created:900},
  {id:"minimax/minimax-m4",          created:300},
  {id:"minimax/minimax-m3.1-flash",  created:900},
  {id:"anthropic/claude-sonnet-5.5", created:300},
  {id:"anthropic/claude-sonnet-5",   created:100},
  {id:"anthropic/claude-opus-9",     created:900},
  {id:"openrouter/moonshotai/kimi-k9", created:999}
]}' >"$FIX/openrouter.json"

echo "== 1. the newest flagship, per provider =="
is "openai via OpenRouter: 6.10 > 6.9, variants skipped" "$(provider_model_latest openai)" "gpt-6.10-sol"
is "moonshot: k3.1-pro, preview/turbo skipped"          "$(provider_model_latest moonshot)" "kimi-k3.1-pro"
is "google: stays on Flash, preview skipped"           "$(provider_model_latest google)" "gemini-3.8-flash"
is "minimax: the m-series, -flash skipped"             "$(provider_model_latest minimax)" "minimax-m4"
is "anthropic: sonnet, dotted version -> dash"         "$(provider_model_latest anthropic)" "claude-sonnet-5-5"
is "deepseek is not resolved (its alias floats)"       "$(provider_model_latest deepseek; echo "rc=$?")" "rc=1"
is "candidates are newest-first"                       "$(provider_model_candidates moonshot | tr '\n' ' ')" "kimi-k3.1-pro kimi-k3 "

# Codex's own list wins over OpenRouter, ranked by OpenAI's priority; hidden and
# retired (upgrade set) entries are not candidates whatever their rank.
jq -n '{fetched_at:"2026-12-17T00:00:00Z", models: [
  {slug:"gpt-5.6-sol",   visibility:"list", priority:0, upgrade:{model:"gpt-6.2-sol"}},
  {slug:"gpt-reserve",   visibility:"hide", priority:0, upgrade:null},
  {slug:"gpt-6.3-astra", visibility:"list", priority:1, upgrade:null},
  {slug:"gpt-6.2-sol",   visibility:"list", priority:2, upgrade:null},
  {slug:"gpt-6-luna",    visibility:"list", priority:3, upgrade:null}
]}' >"$FIX/codex-cache.json"
is "codex: Codex's own list, rank 1, retired/hidden skipped" "$(provider_model_latest codex)" "gpt-6.3-astra"
is "codex_model_newest reads it"                             "$(codex_model_newest)" "gpt-6.3-astra"
mv "$FIX/codex-cache.json" "$TMP/codex-cache.json"
is "codex with no Codex list: OpenRouter's newest GPT"       "$(codex_model_newest)" "gpt-6.10-sol"
mv "$FIX/openrouter.json" "$TMP/openrouter.json"
is "no list at all: rc 1"                                     "$(provider_model_latest codex; echo "rc=$?")" "rc=1"
is "no list at all: codex falls back to the literal"         "$(codex_model_newest)" "$(codex_model_default)"
printf 'not json' >"$FIX/openrouter.json"
is "a garbage list is no list"                                "$(provider_model_latest google; echo "rc=$?")" "rc=1"
mv "$TMP/openrouter.json" "$FIX/openrouter.json"

echo "== 2. the 24 h cache =="
unset MODEL_CATALOG_FIXTURE_DIR
mkdir -p "$MODEL_CATALOG_DIR"
jq -c '{data: [.data[] | {id, created}]}' "$FIX/openrouter.json" >"$MODEL_CATALOG_DIR/openrouter.json"
curl() { echo CURLED >>"$TMP/curl.log"; return 7; }
is "fresh cache: read, no fetch"          "$(provider_model_latest google)" "gemini-3.8-flash"
is "fresh cache: curl never ran"          "$(cat "$TMP/curl.log" 2>/dev/null)" ""
touch -d '3 days ago' "$MODEL_CATALOG_DIR/openrouter.json"
is "stale cache + failed fetch: stale beats nothing" "$(provider_model_latest google)" "gemini-3.8-flash"
is "stale cache: a fetch was tried"       "$(grep -c CURLED "$TMP/curl.log")" "1"
: >"$TMP/curl.log"
is "offline flag: cache only, no fetch"   "$(FIVEDIVE_MODEL_CATALOG_OFFLINE=1 provider_model_latest google)" "gemini-3.8-flash"
is "offline flag: curl never ran"         "$(cat "$TMP/curl.log")" ""
rm -f "$MODEL_CATALOG_DIR/openrouter.json"
is "no cache + no network: rc 1"          "$(provider_model_latest google; echo "rc=$?")" "rc=1"
: >"$TMP/curl.log"
# A fetch that answers is cached for the next create. The key never reaches argv.
curl() { local a; for a in "$@"; do [[ "$a" == *sk-test* ]] && echo KEY-ON-ARGV >>"$TMP/curl.log"; done
         [[ " $* " == *" -K - "* ]] && cat >"$TMP/curl.stdin"
         jq -n '{data:[{id:"kimi-k5",created:1},{id:"kimi-k5-preview",created:2}]}'; }
is "moonshot with a key: Moonshot's own list" "$(provider_model_latest moonshot sk-test)" "kimi-k5"
is "the key is not on curl's argv"            "$(cat "$TMP/curl.log")" ""
grep -q 'Authorization: Bearer sk-test' "$TMP/curl.stdin" && ok "the key rides curl's stdin config" || no "the key did not reach curl's stdin"
ls "$MODEL_CATALOG_DIR"/moonshot-*.json >/dev/null 2>&1 && ok "the answer is cached" || no "the answer was not cached"
unset -f curl
export MODEL_CATALOG_FIXTURE_DIR="$FIX"

echo "== 3. the runtime defaults =="
is "hermes moonshot: the newest Kimi"      "$(byo_runtime_default_model hermes moonshot)" "kimi-k3.1-pro"
is "hermes google: the newest Flash"       "$(byo_runtime_default_model hermes google)" "gemini-3.8-flash"
is "hermes deepseek: the literal (alias)"  "$(byo_runtime_default_model hermes deepseek)" "${HERMES_PROVIDER_MODEL[deepseek]}"
is "hermes minimax: no literal, none invented" "$(byo_runtime_default_model hermes minimax)" ""
openclaw_catalog_ids() { case "$1" in
  moonshot) printf 'moonshot/kimi-k3\nmoonshot/kimi-k2.6\n' ;;
  minimax)  printf 'minimax/MiniMax-M4\nminimax/MiniMax-M2.7\n' ;;
  google)   return 1 ;;
  *) printf '' ;; esac; }
is "openclaw moonshot: newest its catalog carries" "$(byo_runtime_default_model openclaw moonshot)" "moonshot/kimi-k3"
is "openclaw minimax: case-blind, in openclaw's spelling" "$(byo_runtime_default_model openclaw minimax)" "minimax/MiniMax-M4"
is "openclaw google: no catalog readable -> literal" "$(byo_runtime_default_model openclaw google)" "${OPENCLAW_PROVIDER_MODEL[google]}"
is "openclaw openrouter: a cost choice, literal" "$(byo_runtime_default_model openclaw openrouter)" "${OPENCLAW_PROVIDER_MODEL[openrouter]}"
unset -f openclaw_catalog_ids
is "claude on moonshot: opus is the newest"    "$(claude_provider_tier_default opus moonshot)" "kimi-k3.1-pro"
is "claude on moonshot: sonnet is the newest"  "$(claude_provider_tier_default sonnet moonshot)" "kimi-k3.1-pro"
is "claude on moonshot: haiku keeps the literal" "$(claude_provider_tier_default haiku moonshot)" "${CLAUDE_PROVIDER_HAIKU_MODEL[moonshot]}"
is "claude on deepseek: the literal"           "$(claude_provider_tier_default opus deepseek)" "${CLAUDE_PROVIDER_OPUS_MODEL[deepseek]}"
mv "$FIX/openrouter.json" "$TMP/openrouter.json"
is "claude on moonshot offline: the literal"   "$(claude_provider_tier_default opus moonshot)" "${CLAUDE_PROVIDER_OPUS_MODEL[moonshot]}"
is "hermes moonshot offline: the literal"      "$(byo_runtime_default_model hermes moonshot)" "${HERMES_PROVIDER_MODEL[moonshot]}"
mv "$TMP/openrouter.json" "$FIX/openrouter.json"

# The create path reads the resolver, not the tables.
CREATE="$ROOT/src/cmd_agent_create.sh"
grep -qF '_codex_model="${byo_model:-${byo_provider:+openai/}$(codex_model_newest)}"' "$CREATE" \
  && ok "create: codex seeds --model, else codex_model_newest" || no "create: codex does not seed codex_model_newest"
is "create: hermes reads byo_runtime_default_model (both branches)" \
  "$(grep -cF '$(byo_runtime_default_model hermes "$canonical" "$api_key")' "$CREATE")" "2"
is "create: openclaw reads byo_runtime_default_model" \
  "$(grep -cF '$(byo_runtime_default_model openclaw "$canonical" "$api_key")' "$CREATE")" "1"
is "create: no table read left for hermes/openclaw/claude tiers" \
  "$(grep -cE '\$\{(HERMES|OPENCLAW)_PROVIDER_MODEL\[\$canonical\]|CLAUDE_PROVIDER_(OPUS|SONNET|HAIKU)_MODEL\[\$canonical\]' "$CREATE")" "0"
grep -qF -- '--arg ms "$_model_source"' "$CREATE" && grep -qF '[[ -n "$byo_model" ]] && _model_source=chosen' "$CREATE" \
  && ok "create: records modelSource (chosen with --model, else default)" || no "create: modelSource not recorded"

echo "== 4. agent _float_provider_models =="
fail() { printf 'FAIL(%s) %s\n' "$1" "$2" >&2; exit "${1:-1}"; }
E_USAGE=2
{ sed -n '/^cmd_agent_float_provider_models()/,/^}/p' "$ROOT/src/cmd_agent.sh"
  sed -n '/^_codex_toml_top_key()/,/^}/p' "$ROOT/src/cmd_agent.sh"
  sed -n '/^write_runtime_model()/,/^}/p' "$ROOT/src/cmd_agent.sh"; } >"$TMP/fn.sh"
is "functions extracted" "$(grep -cE '^(cmd_agent_float_provider_models|_codex_toml_top_key|write_runtime_model)\(\)' "$TMP/fn.sh")" "3"
# shellcheck disable=SC1091
source "$TMP/fn.sh"
require_root() { :; }; warn() { :; }
msg=""; ok_out() { :; }
export AGENT_HOME_ROOT="$TMP/home" REGISTRY="$TMP/agents.json"
registry_read() { cat "$REGISTRY"; }
registry_write() { local t; t=$(mktemp -p "$TMP"); cat >"$t"; mv "$t" "$REGISTRY"; }
audit_log() { printf '%s\n' "$*" >>"$TMP/audit.log"; }
codex_seat() {  # <name> <modelSource|-> <config.toml body>
  mkdir -p "$AGENT_HOME_ROOT/agent-$1/.codex"
  printf '%s' "$3" >"$AGENT_HOME_ROOT/agent-$1/.codex/config.toml"
}
top() { _codex_toml_top_key "$AGENT_HOME_ROOT/agent-$1/.codex/config.toml" model; }
jq -n '{agents: {
  def:    {type:"codex", modelSource:"default"},
  chosen: {type:"codex", modelSource:"chosen"},
  leo:    {type:"codex"},
  luna:   {type:"codex"},
  orprov: {type:"codex"},
  ahead:  {type:"codex", modelSource:"default"},
  bare:   {type:"codex"},
  cl:     {type:"claude"}
}}' >"$REGISTRY"
codex_seat def    - $'model = "gpt-6.2-sol"\napproval_policy = "never"\n\n[features]\nmodel = "keep-me"\n'
codex_seat chosen - $'model = "gpt-6-astra"\n'
codex_seat leo    - $'model_reasoning_effort = "high"\nmodel = "gpt-6-astra"\n'
codex_seat luna   - $'model = "gpt-6-luna"\n'
codex_seat orprov - $'model = "openai/gpt-6-astra"\nmodel_provider = "openrouter"\n'
codex_seat ahead  - $'model = "gpt-99-sol"\n'
codex_seat bare   - $'approval_policy = "never"\n'
# The seat list is the mocked Codex list from section 1.
mv "$TMP/codex-cache.json" "$FIX/codex-cache.json"
okmsg=""; ok() { if [[ "${1:-}" == moved* || "${1:-}" == "no Codex"* ]]; then okmsg="$1"; else printf '  ok   %s\n' "$1"; pass=$((pass+1)); fi; }
cmd_agent_float_provider_models 2>"$TMP/moves.err"; rc=$?
is "rc 0" "$rc" "0"
is "summary" "$okmsg" "moved 3 codex seat(s) onto gpt-6.3-astra"
is "defaulted seat moved"                   "$(top def)" "gpt-6.3-astra"
grep -q '^model = "keep-me"$' "$AGENT_HOME_ROOT/agent-def/.codex/config.toml" && is "a table's own model key untouched" x x || no "a table's model key was rewritten"
is "chosen seat untouched"                  "$(top chosen)" "gpt-6-astra"
is "legacy flagship seat (leo) moved"       "$(top leo)" "gpt-6.3-astra"
is "legacy -luna seat untouched (a price choice)" "$(top luna)" "gpt-6-luna"
is "another provider untouched"             "$(top orprov)" "openai/gpt-6-astra"
is "never a downgrade"                      "$(top ahead)" "gpt-99-sol"
is "a seat with no model gets the newest"   "$(top bare)" "gpt-6.3-astra"
is "each moved seat is recorded as defaulted"      "$(jq -c '[.agents.leo.modelSource, .agents.bare.modelSource, .agents.chosen.modelSource]' "$REGISTRY")" '["default","default","chosen"]'
is "luna is not re-labelled"                "$(jq -r '.agents.luna.modelSource // "none"' "$REGISTRY")" "none"
is "one audit row per move"                 "$(grep -c '^agent model-move ok 0 -- ' "$TMP/audit.log")" "3"
grep -qF 'agent model-move ok 0 -- leo from=gpt-6-astra to=gpt-6.3-astra' "$TMP/audit.log" && is "leo's row names from and to" x x || no "leo's audit row is wrong"
grep -qF 'moved: leo gpt-6-astra -> gpt-6.3-astra' "$TMP/moves.err" && is "update log line for leo" x x || no "no update log line for leo"
: >"$TMP/audit.log"; okmsg=""
cmd_agent_float_provider_models 2>/dev/null
is "second run: idempotent"                 "$okmsg" "moved 0 codex seat(s) onto gpt-6.3-astra"
is "second run: no audit rows"              "$(wc -l <"$TMP/audit.log" | tr -d ' ')" "0"
rm -f "$FIX/codex-cache.json"; mv "$FIX/openrouter.json" "$TMP/openrouter.json"; okmsg=""
cmd_agent_float_provider_models 2>/dev/null; rc=$?
is "no list readable: rc 0, nothing moved"  "$rc|$okmsg" "0|no Codex model list readable on this box; no seat moved"

# The activity page shows the move (root writes the row; it names the seat).
grep -qF '"agent model-move"' "$ROOT/src/cmd_agent_activity.sh" && grep -qF 'kind=="model_moved"' "$ROOT/src/cmd_agent_activity.sh" \
  && is "activity: reads and renders the move" x x || no "activity does not show the move"
grep -qF 'agent _float_provider_models' "$ROOT/install.sh" && is "install.sh runs the move on every update" x x || no "install.sh does not run the move"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[[ "$fail" -eq 0 ]]
