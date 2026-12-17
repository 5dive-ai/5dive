#!/usr/bin/env bash
# DIVE-1327: create-time BYO --model propagation for Claude + Hermes.
# No root, network, credentials, users, or runtime state are touched.
set -euo pipefail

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
trap 'rc=$?; rm -f "${capture:-}" "${captured_settings:-}" "${captured_claude_json:-}"; echo "HARNESS-RC=$rc"' EXIT   # DIVE-2692: fires on every exit path (incl. SKIP/precondition-fail early-exits); folds in tempdir cleanup so the two EXIT traps don't clobber each other.
cd "$(dirname "$0")/.."

# shellcheck disable=SC1091
source src/header.sh
# shellcheck disable=SC1091
source src/lib/validation.sh
# shellcheck disable=SC1091
source src/lib/models.sh
# shellcheck disable=SC1091
source src/lib/model_catalog.sh
# DIVE-10882: the defaults now read the provider's live model list; this
# harness grades the literal fallback, so no list is reachable here.
export FIVEDIVE_MODEL_CATALOG_OFFLINE=1 MODEL_CATALOG_DIR=/nonexistent/model-catalog
# shellcheck disable=SC1091
source src/lib/agent_setup.sh
# shellcheck disable=SC1091
source src/cmd_agent_create.sh

capture=$(mktemp)
captured_settings=$(mktemp)
captured_claude_json=$(mktemp)
step() { :; }
warn() { printf 'WARN %s\n' "$*" >>"$capture"; }
profile_set_var() {
  local profile="$1" var="$2" value
  value=$(cat)
  printf 'PROFILE %s %s=%s\n' "$profile" "$var" "$value" >>"$capture"
}

# Claude's shared profile still receives alias translations, while the source
# wiring below verifies the per-agent settings.json selects the exact slug.
_apply_byo_claude openrouter sk-or-test-123456 qa-profile google/gemini-2.5-pro
grep -qxF 'PROFILE qa-profile ANTHROPIC_DEFAULT_OPUS_MODEL=google/gemini-2.5-pro' "$capture"
grep -qxF 'PROFILE qa-profile ANTHROPIC_DEFAULT_SONNET_MODEL=google/gemini-2.5-pro' "$capture"

# Hermes previously lost argument 5 before reaching this helper and therefore
# wrote HERMES_PROVIDER_MODEL[openrouter] (openrouter/auto). Stub sudo so we can
# assert the native config commands without touching ~/.hermes.
: >"$capture"
TYPE_BIN[hermes]="/bin/true"
sudo() {
  cat >/dev/null || true
  printf 'SUDO %s\n' "$*" >>"$capture"
}
_apply_byo_hermes openrouter openrouter sk-or-test-123456 "" google/gemini-2.5-pro
grep -qF 'config set model.provider openrouter' "$capture"
grep -qF 'config set model.default google/gemini-2.5-pro' "$capture"
if grep -qF 'config set model.default openrouter/auto' "$capture"; then
  echo 'FAIL: Hermes ignored the explicit model and used openrouter/auto' >&2
  exit 1
fi

# Exercise the real Claude preseed function and inspect the JSON it sends to
# settings.json. Use a deliberately absent agent home so the harness behaves
# identically on a 5dive VM and a clean GitHub runner; the guarded missing-home
# failure and every write/default-skill operation are stubbed locally.
test_agent="byomodel-ci-${BASHPID}"
expected_settings_path="/home/agent-${test_agent}/.claude/settings.json"
E_GENERIC="${E_GENERIC:-1}"
fail() {
  if [[ "$*" == *"agent home missing: /home/agent-${test_agent}"* ]]; then
    return 0
  fi
  printf 'unexpected fail(): %s\n' "$*" >&2
  return 1
}
sudo() {
  local args="$*"
  if [[ "$args" == *"tee ${expected_settings_path}"* ]]; then
    cat >"$captured_settings"
  elif [[ "$args" == *"tee /home/agent-${test_agent}/.claude.json"* ]]; then
    cat >"$captured_claude_json"
  elif [[ "$args" == *'tee '* ]]; then
    cat >/dev/null
  fi
  return 0
}
chmod() { :; }
install_default_skill_for_agent() { :; }
preseed_claude_agent "$test_agent" none google/gemini-2.5-pro low
jq -e '.model == "google/gemini-2.5-pro"' "$captured_settings" >/dev/null
# DIVE-5255: the auto-mode offer is pre-answered, or a new agent's first
# Telegram message is typed into that dialog and lost (and its Enter says Yes).
jq -e '.hasSeenAutoDefaultNudge == true and .hasCompletedOnboarding == true' "$captured_claude_json" >/dev/null
jq -e '.permissions.defaultMode == "bypassPermissions"' "$captured_settings" >/dev/null
jq -e '.effortLevel == "low"' "$captured_settings" >/dev/null
# DIVE-4863: Claude Code >= 2.1.280 ignores the top-level key for
# claude-opus-5-5 and newer — the create path must also write the per-model one,
# for every current model, so a later /model switch keeps the level.
jq -e --arg o "$(resolve_model_alias opus)" '.modelSettings[$o].effortLevel == "low"' "$captured_settings" >/dev/null
jq -e --arg s "$(resolve_model_alias sonnet)" '.modelSettings[$s].effortLevel == "low"' "$captured_settings" >/dev/null

create_src=$(<src/cmd_agent_create.sh)
setup_src=$(<src/lib/agent_setup.sh)
[[ "$create_src" == *'_apply_byo_hermes "$native" "$canonical" "$api_key" "$profile" "$model"'* ]]
[[ "$create_src" == *'_claude_create_model="$byo_model"'* ]]
[[ "$create_src" == *'preseed_claude_agent "$name" "$channels" "$_claude_create_model" "${byo_effort:-high}"'* ]]
# DIVE-1883: the default pin is no longer a baked literal — it resolves from the
# model catalogue (src/lib/models.sh). Assert the shape, not the id, so a model
# release doesn't have to touch this test; models.sh owns the id and
# tests/model_aliases_unit.sh owns asserting which id that is.
[[ "$setup_src" == *'selected_model="${3:-$(resolve_model_alias opus)}"'* ]]
[[ "$setup_src" == *'model: $model'* ]]

# DIVE-5127: with NO --model, a new OpenRouter agent starts on a concrete model,
# not the openrouter/auto router and not Anthropic Opus. The id is the one the
# acceptance run picked; a later re-pick edits the two table lines and this arm.
or_default="deepseek/deepseek-v4.1-flash"
[[ "${CLAUDE_PROVIDER_OPUS_MODEL[openrouter]}" == "$or_default" ]]
[[ "${CLAUDE_PROVIDER_SONNET_MODEL[openrouter]}" == "$or_default" ]]
[[ "${CLAUDE_PROVIDER_HAIKU_MODEL[openrouter]}" == "$or_default" ]]
[[ "${OPENCLAW_PROVIDER_MODEL[openrouter]}" == "openrouter/$or_default" ]]
# The openclaw pin must pass the create path's own prefix check unchanged.
[[ "$(openclaw_normalize_model openrouter "${OPENCLAW_PROVIDER_MODEL[openrouter]}")" == "openrouter/$or_default" ]]

# Claude, no override: all three tier variables land on the default.
: >"$capture"
_apply_byo_claude openrouter sk-or-test-123456 qa-profile
for tier in OPUS SONNET HAIKU; do
  grep -qxF "PROFILE qa-profile ANTHROPIC_DEFAULT_${tier}_MODEL=$or_default" "$capture"
done

# The STARTUP model. Before DIVE-5127, no --model meant the preseed pinned
# claude-opus-5-5, which OpenRouter serves as anthropic/claude-opus-5.5: the tier
# table above was never consulted.
[[ "$(claude_create_start_model "" openrouter "")" == "$or_default" ]]
# An explicit --model still wins (pinned agents keep their pin).
[[ "$(claude_create_start_model google/gemini-2.5-pro openrouter "")" == "google/gemini-2.5-pro" ]]
# Out of scope, and so unchanged: the direct vendors, a --base-url endpoint, and
# a create with no provider at all. Each still hands the preseed an empty model,
# which resolves to the Anthropic opus id as before.
[[ -z "$(claude_create_start_model "" deepseek "")" ]]
[[ -z "$(claude_create_start_model "" openrouter https://example.invalid/api)" ]]
[[ -z "$(claude_create_start_model "" "" "")" ]]
[[ "$create_src" == *'_claude_create_model=$(claude_create_start_model "$_claude_create_model" "$byo_provider" "$byo_base_url" "$profile")'* ]]

# DIVE-5359: the same default through an EXISTING account. A my.5dive hire is
# `agent import <pack> --auth-profile=demo-ai` with no --provider; a custom
# agent's pack carries no model, so before this the preseed pinned
# claude-opus-5-5 and the $1 demo key paid for real Opus (09-30: 16 requests,
# $1.05). An alias-mapping profile now starts the agent on its opus-tier id.
prof_root=$(mktemp -d)
AUTH_PROFILES_DIR="$prof_root"
mkdir -p "$prof_root/demo-ai" "$prof_root/anth" "$prof_root/bare-url"
printf 'ANTHROPIC_BASE_URL=https://openrouter.ai/api\nANTHROPIC_DEFAULT_OPUS_MODEL=%s\nANTHROPIC_DEFAULT_SONNET_MODEL=%s\n' "$or_default" "$or_default" >"$prof_root/demo-ai/combined.env"
printf 'CLAUDE_CODE_OAUTH_TOKEN=x\n' >"$prof_root/anth/combined.env"
printf 'ANTHROPIC_BASE_URL=https://example.invalid/api\n' >"$prof_root/bare-url/combined.env"
[[ "$(claude_create_start_model "" "" "" demo-ai)" == "$or_default" ]]
# An explicit --model on the same account still wins.
[[ "$(claude_create_start_model sonnet "" "" demo-ai)" == "sonnet" ]]
# An Anthropic account, a base URL with no tier map, and an empty or unknown
# profile hand the preseed an empty model exactly as before.
[[ -z "$(claude_create_start_model "" "" "" anth)" ]]
[[ -z "$(claude_create_start_model "" "" "" bare-url)" ]]
[[ -z "$(claude_create_start_model "" "" "" no-such-profile)" ]]
# A --provider create is the branch above, never the existing account's map.
[[ -z "$(claude_create_start_model "" deepseek "" demo-ai)" ]]
rm -rf "$prof_root"
# The seat remembers the family, so `agent set-account` onto a Claude account
# re-derives real Opus instead of keeping the OpenRouter id.
[[ "$create_src" == *'&& _claude_create_family=opus'* ]]
[[ "$create_src" == *'_model_family="${_claude_create_family:-}"'* ]]

echo 'PASS: explicit BYO model reaches Claude per-agent settings and Hermes config'
echo 'PASS: a new OpenRouter agent defaults to a concrete model in claude and openclaw (DIVE-5127)'
echo 'PASS: an unpinned agent on an existing alias-mapping account starts on its opus-tier id (DIVE-5359)'
