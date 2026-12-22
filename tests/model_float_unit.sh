#!/usr/bin/env bash
# DIVE-6788 — a seat we pinned to a model follows each Claude release.
#
# Every hire asking for "sonnet" or "haiku" was pinned at birth to the id
# model_latest held that day, and the catalogue missed the 5.5 releases for a
# week: a partner's seats were still on claude-sonnet-5. Two halves are graded here:
#   1. the create path lands on the current id with the effort it asked for
#      (the REAL preseed_claude_agent, stubbed at its writes);
#   2. `agent _float_models` (run by every self-update) moves a booted seat on a
#      current or previous default id to the bare family alias, keeps the level
#      it ran at, and leaves alone what it must: a never-booted config dir, an
#      alias-mapping account (DIVE-5163), an id somebody chose, a seat whose
#      recorded family says otherwise, a non-claude seat.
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
E_GENERIC="${E_GENERIC:-1}"
# shellcheck disable=SC1091
source "$ROOT/src/lib/validation.sh"
# shellcheck disable=SC1091
source "$ROOT/src/lib/models.sh"
# shellcheck disable=SC1091
source "$ROOT/src/lib/agent_setup.sh"
SONNET=$(model_latest sonnet); HAIKU=$(model_latest haiku)

echo "== 1. create: 'sonnet' lands on the current id with the asked effort =="
is "catalogue sonnet is 5.5"  "$SONNET" "claude-sonnet-5-5"
is "catalogue haiku is 5.5"   "$HAIKU"  "claude-haiku-5-5"
want=$(resolve_model_for_profile sonnet "")
is "Anthropic account resolves sonnet to the current id" "$want" "$SONNET"
agent="float-ci-${BASHPID}"
cap="$TMP/create.json"
fail() { [[ "$*" == *"agent home missing: /home/agent-${agent}"* ]] && return 0; printf 'unexpected fail(): %s\n' "$*" >&2; return 1; }
sudo() { if [[ "$*" == *"tee /home/agent-${agent}/.claude/settings.json"* ]]; then cat >"$cap"; elif [[ "$*" == *'tee '* ]]; then cat >/dev/null; fi; return 0; }
chmod() { :; }; step() { :; }; install_default_skill_for_agent() { :; }
preseed_claude_agent "$agent" none "$want" xhigh
is "settings.json model"      "$(jq -r .model "$cap")" "$SONNET"
is "per-model effort for it"  "$(jq -r --arg s "$SONNET" '.modelSettings[$s].effortLevel' "$cap")" "xhigh"
unset -f sudo chmod fail

echo "== 2. agent _float_models =="
fail() { printf 'FAIL(%s) %s\n' "$1" "$2" >&2; exit "${1:-1}"; }
E_USAGE=2
sed -n '/^cmd_agent_float_models()/,/^}/p' "$ROOT/src/cmd_agent.sh" >"$TMP/fn.sh"
# DIVE-7786: the repair half writes through the real write_runtime_model.
sed -n '/^write_runtime_model()/,/^}/p' "$ROOT/src/cmd_agent.sh" >>"$TMP/fn.sh"
is "function extracted" "$(grep -c '^cmd_agent_float_models()' "$TMP/fn.sh")" "1"
# shellcheck disable=SC1091
source "$TMP/fn.sh"
require_root() { :; }; warn() { :; }
msg=""; ok() { msg="$1"; }
export AGENT_HOME_ROOT="$TMP/home" AUTH_PROFILES_DIR="$TMP/profiles" CONNECTORS_DIR="$TMP/connectors"
mkdir -p "$CONNECTORS_DIR"
priv_read() { shift; "$@"; }
mkdir -p "$AUTH_PROFILES_DIR/or-acct" "$AUTH_PROFILES_DIR/claude-acct"
printf 'ANTHROPIC_BASE_URL=https://openrouter.ai/api\nANTHROPIC_DEFAULT_SONNET_MODEL=deepseek/deepseek-v4.1-flash\n' >"$AUTH_PROFILES_DIR/or-acct/combined.env"
printf 'CLAUDE_CODE_OAUTH_TOKEN=x\n' >"$AUTH_PROFILES_DIR/claude-acct/combined.env"
seat() {  # seat <name> <booted 0|1> <settings json>
  mkdir -p "$AGENT_HOME_ROOT/agent-$1/.claude"
  if [[ "$2" == 1 ]]; then echo '{"migrationVersion":14}' >"$AGENT_HOME_ROOT/agent-$1/.claude.json"
  else echo '{"hasCompletedOnboarding":true}' >"$AGENT_HOME_ROOT/agent-$1/.claude.json"; fi
  printf '%s\n' "$3" >"$AGENT_HOME_ROOT/agent-$1/.claude/settings.json"
  cp "$AGENT_HOME_ROOT/agent-$1/.claude/settings.json" "$TMP/$1.before"
}
S() { cat "$AGENT_HOME_ROOT/agent-$1/.claude/settings.json"; }
same() { cmp -s "$TMP/$1.before" "$AGENT_HOME_ROOT/agent-$1/.claude/settings.json" && echo same || echo changed; }
seat pinned   1 '{"model":"claude-sonnet-5","effortLevel":"high","x":1}'
seat acct    1 '{"model":"claude-sonnet-5","effortLevel":"high"}'
seat orseat  1 '{"model":"claude-sonnet-5","effortLevel":"high"}'
seat fresh   0 "{\"model\":\"$SONNET\",\"effortLevel\":\"high\"}"
seat chosen  1 '{"model":"claude-sonnet-4-5","effortLevel":"high"}'
seat haiku   1 "{\"model\":\"claude-haiku-4-5-20251001\",\"effortLevel\":\"high\",\"modelSettings\":{\"claude-haiku-4-5-20251001\":{\"effortLevel\":\"low\"},\"$HAIKU\":{\"effortLevel\":\"high\"}}}"
seat newhire 1 "{\"model\":\"$SONNET\",\"effortLevel\":\"high\",\"modelSettings\":{\"$SONNET\":{\"effortLevel\":\"xhigh\"}}}"
seat famdiff 1 '{"model":"claude-sonnet-5","effortLevel":"high"}'
seat floats  1 '{"model":"sonnet","effortLevel":"high"}'
seat codex   1 '{"model":"claude-sonnet-5"}'
# DIVE-7786: stuck on the seeded OpenRouter slug under a Claude login.
seat stuck    1 '{"model":"deepseek/deepseek-v4.1-flash-1017","effortLevel":"high"}'
seat stucknew 0 '{"model":"z-ai/glm-4.6"}'
seat orslug   1 '{"model":"deepseek/deepseek-v4.1-flash-1017"}'
seat noacct   1 '{"model":"deepseek/deepseek-v4.1-flash-1017"}'
# DIVE-11297: the unbound seat routed elsewhere by its own settings, and a seat a
# Codex -> Claude switch left on its OpenRouter-era model.
seat noacctbyo 1 '{"model":"deepseek/deepseek-v4.1-flash-1017","env":{"ANTHROPIC_BASE_URL":"https://openrouter.ai/api"}}'
seat switched 1 '{"model":"openai/gpt-6.2-astra"}'
seat opuspin  1 '{"model":"claude-opus-4-1-20250805"}'
jq -n '{agents:{
  pinned:{type:"claude"}, acct:{type:"claude",authProfile:"claude-acct",modelFamily:"sonnet"},
  orseat:{type:"claude",authProfile:"or-acct"}, fresh:{type:"claude"}, chosen:{type:"claude"},
  haiku:{type:"claude"}, newhire:{type:"claude",modelFamily:"sonnet"},
  famdiff:{type:"claude",modelFamily:"opus"}, floats:{type:"claude"}, codex:{type:"codex"},
  stuck:{type:"claude",authProfile:"claude-acct",model:"deepseek/deepseek-v4.1-flash-1017"},
  stucknew:{type:"claude",authProfile:"claude-acct"}, orslug:{type:"claude",authProfile:"or-acct"},
  noacct:{type:"claude"}, noacctbyo:{type:"claude"},
  switched:{type:"claude",authProfile:"claude-acct",harnessSwitch:{from:"codex",to:"claude"}}, opuspin:{type:"claude",authProfile:"claude-acct"}}}' >"$TMP/reg.json"
registry_read() { cat "$TMP/reg.json"; }
registry_write() { cat >"$TMP/reg.json.n" && mv "$TMP/reg.json.n" "$TMP/reg.json"; }
R() { jq -r --arg n "$1" ".agents[\$n].$2 // \"\"" "$TMP/reg.json"; }
cmd_agent_float_models 2>"$TMP/float.err"; rc=$?
first=$msg
ok()  { printf '  ok   %s\n' "$1"; pass=$((pass+1)); }
is "exits 0"                         "$rc" "0"
is "count reported, naming every seat it repaired" "$first" "moved 7 agent(s) onto their model family alias; repaired 4 on a model their Claude login cannot run: stuck stucknew noacct switched"
echo "-- DIVE-7786 repair --"
is "stuck slug on a Claude login: repaired, then floats" "$(S stuck | jq -r .model)" "sonnet"
is "...its effort kept"                "$(S stuck | jq -r .effortLevel)" "high"
is "...registry family recorded"       "$(R stuck modelFamily)" "sonnet"
is "...registry model follows settings" "$(R stuck model)" "$SONNET"
is "never-booted stuck seat: repaired to the full id" "$(S stucknew | jq -r .model)" "$SONNET"
is "...and no registry model is invented" "$(jq -r '.agents.stucknew | has("model")' "$TMP/reg.json")" "false"
is "the update log names each repaired seat" "$(grep -c '^repaired: ' "$TMP/float.err")" "4"
grep -q '^repaired: stuck deepseek/deepseek-v4.1-flash-1017 -> '"$SONNET"' (account claude-acct' "$TMP/float.err" \
  && ok "...with what it was and what it is now" || no "repair line wrong: $(cat "$TMP/float.err")"
is "a slug on the OpenRouter account it belongs to: untouched" "$(same orslug)" "same"
is "an unbound seat on the box's own Claude login: repaired too (DIVE-11297)" "$(S noacct | jq -r .model)" "sonnet"
is "...but not one its own settings route to another vendor" "$(same noacctbyo)" "same"
is "a seat a harness switch left stuck: gets the switch's opus (DIVE-11297)" "$(S switched | jq -r .model)/$(R switched modelFamily)" "opus/opus"
is "an old claude id somebody chose: untouched" "$(same opuspin)" "same"
is "sonnet-5 seat floats"            "$(S pinned | jq -r .model)" "sonnet"
is "...at the level it ran at (id key)"    "$(S pinned | jq -r --arg s "$SONNET" '.modelSettings[$s].effortLevel')" "high"
is "...and under the alias key"      "$(S pinned | jq -r '.modelSettings.sonnet.effortLevel')" "high"
is "...top-level and other keys kept" "$(S pinned | jq -c '[.effortLevel, .x]')" '["high",1]'
is "...and what Claude Code reads is high" "$(S pinned | jq -r --argjson a "$(models_json)" "$MODEL_EFFORT_JQ"'effective_effort($a)')" "high"
is "Anthropic profile seat floats"   "$(S acct | jq -r .model)" "sonnet"
is "OpenRouter-mapped seat untouched" "$(same orseat)" "same"
is "never-booted config dir untouched" "$(same fresh)" "same"
is "a chosen id untouched"           "$(same chosen)" "same"
is "haiku-4.5 seat floats"           "$(S haiku | jq -r .model)" "haiku"
is "...keeping the level it RAN at, not the healed key's" "$(S haiku | jq -r --arg h "$HAIKU" '.modelSettings[$h].effortLevel')" "low"
is "new hire on the current id floats" "$(S newhire | jq -r .model)" "sonnet"
is "...its /effort choice carried to the alias key" "$(S newhire | jq -r '.modelSettings.sonnet.effortLevel')" "xhigh"
is "recorded family disagrees: untouched" "$(same famdiff)" "same"
is "already on the alias: untouched" "$(same floats)" "same"
is "codex seat untouched"            "$(same codex)" "same"
is "mode 600 kept"                   "$(stat -c %a "$AGENT_HOME_ROOT/agent-pinned/.claude/settings.json")" "600"
for n in pinned haiku stuck stucknew; do cp "$AGENT_HOME_ROOT/agent-$n/.claude/settings.json" "$TMP/$n.before"; done
ok() { msg="$1"; }
cmd_agent_float_models 2>"$TMP/float2.err"
second=$msg
ok()  { printf '  ok   %s\n' "$1"; pass=$((pass+1)); }
is "second pass moves nothing"       "$second" "moved 0 agent(s) onto their model family alias"
is "second pass does not rewrite"    "$(same pinned)/$(same haiku)/$(same stuck)/$(same stucknew)" "same/same/same/same"
is "second pass repairs nobody"      "$(grep -c '^repaired: ' "$TMP/float2.err")" "0"

echo "== 3. wiring =="
grep -q '_float_models)' "$ROOT/src/main.sh" && grep -q 'cmd_agent_float_models "\$@"' "$ROOT/src/main.sh" \
  && ok "agent _float_models dispatches" || no "agent _float_models not dispatched in main.sh"
grep -q '"\$BIN_DIR/5dive" agent _float_models' "$ROOT/install.sh" \
  && ok "installer runs the move on every update" || no "installer does not run the move"
grep -q "grep -q 'cmd_agent_float_models' \"\$BIN_DIR/5dive\"" "$ROOT/install.sh" \
  && ok "installer skips a bundle that predates the verb" || no "installer would warn on every older bundle"
h=$(grep -n 'agent _heal_effort >/dev/null' "$ROOT/install.sh" | cut -d: -f1)
f=$(grep -n '"\$BIN_DIR/5dive" agent _float_models' "$ROOT/install.sh" | head -1 | cut -d: -f1)
grep -q "grep '^repaired: '" "$ROOT/install.sh" \
  && ok "installer keeps the repaired lines in the update log" || no "installer drops the repaired lines"
[[ -n "$h" && -n "$f" && "$f" -gt "$h" ]] && ok "the move runs after the effort heal" || no "the move must run after the effort heal (h=$h f=$f)"

echo "-----"
echo "model_float_unit: $pass passed, $fail failed"
(( fail == 0 ))
