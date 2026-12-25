#!/usr/bin/env bash
# THROWAWAY MEASUREMENT (DIVE-11709), never merged: which moonshot/google ids the
# pinned openclaw resolves, with and without the external Moonshot plugin.
# No real key: the key below is a fake, so a routed turn ends in a 401.
set -uo pipefail
trap 'rc=$?; echo "HARNESS-RC=$rc"' EXIT
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" || echo 'grading tree: UNRESOLVED' >&2
# CI only: it installs openclaw (276 MB), which the agents' host has no room for.
[[ "${GITHUB_ACTIONS:-}" == true ]] || { echo "skipped outside CI: 0 passed, 0 failed"; exit 0; }
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
V=$(sed -n 's/^OPENCLAW_PIN_VERSION=//p' "$ROOT/src/header.sh")
T=$(mktemp -d)
echo "node $(node -v) openclaw pin $V"
npm --loglevel=error --no-fund --no-audit install -g --prefix "$T/p" "openclaw@$V" 2>&1 | tail -3
OC="$T/p/bin/openclaw"
KEY=sk-fake-not-a-key-000000000000
key() { printf '%s\n' "$KEY" | timeout 45 "$OC" models auth --agent main paste-api-key --provider "$1" --profile-id "$1:manual" 2>&1 | tail -1; }
turn() { echo "--- turn on $(jq -c '.agents.defaults.model' "$HOME/.openclaw/openclaw.json" 2>/dev/null)"
  timeout 60 "$OC" agent --local --agent main --session-id probe --message 'Reply OK' --json 2>&1 | grep -iE 'error|fallback|message|provider|status' | tail -7 | cut -c1-420; }
plug() { timeout 90 "$OC" plugins install "@openclaw/moonshot-provider@$V" 2>&1 | grep -E 'Installed|rror' | tail -2; }
run() { local n="$1"; shift; ( mkdir -p "$T/$n"; export HOME="$T/$n"; echo "##### $n"; "$@"; ) >"$T/$n.out" 2>&1 & }
own='{"models":{"mode":"merge","providers":{"moonshot":{"baseUrl":"https://api.moonshot.ai/v1","api":"openai-completions","models":[{"id":"kimi-k3","name":"Kimi K3","reasoning":true,"input":["text","image"],"contextWindow":1048576,"maxTokens":131072}]}}}}'
g_set()    { key google; timeout 45 "$OC" config set agents.defaults.model.primary "google/$1" 2>&1 | tail -1; turn; }
p_refresh(){ plug; key moonshot; timeout 60 "$OC" models list --refresh --provider moonshot --plain 2>&1 | tail -6
             timeout 45 "$OC" config set agents.defaults.model.primary moonshot/kimi-k3 2>&1 | tail -1; turn; }
p_mset()   { plug; key moonshot; timeout 45 "$OC" models set "moonshot/$1" 2>&1 | tail -2; turn; }
p_patch()  { plug; key moonshot; echo '{"agents":{"defaults":{"model":{"primary":"moonshot/kimi-k3"}}}}' | timeout 45 "$OC" config patch --stdin 2>&1 | tail -1; turn; }
o_decl()   { key moonshot; printf '%s' "$own" | timeout 45 "$OC" config patch --stdin 2>&1 | tail -2
             timeout 45 "$OC" config set agents.defaults.model.primary moonshot/kimi-k3 2>&1 | tail -1; turn; }
f_write()  { key moonshot; jq '.agents.defaults.model.primary="moonshot/kimi-k3"' "$HOME/.openclaw/openclaw.json" >"$HOME/n" && cat "$HOME/n" >"$HOME/.openclaw/openclaw.json"; turn; }
run g38 g_set gemini-3.8-flash; run g35 g_set gemini-3.5-flash; run gbad g_set gemini-not-a-model
run plugin-refresh-configset p_refresh; run plugin-modelsset-k3 p_mset kimi-k3; wait
run plugin-modelsset-k31pro p_mset kimi-k3.1-pro; run plugin-patch p_patch; run declared-no-plugin o_decl; run file-write-no-plugin f_write
wait
cat "$T"/*.out
echo "probe done: 0 passed, 1 failed (always red, so the lane prints this)"
exit 1
