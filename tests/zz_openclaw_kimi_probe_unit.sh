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
arm() { # <name> <plugin?> <model>
  local n="$1" plug="$2" model="$3" h="$T/$1"; mkdir -p "$h"
  export HOME="$h"
  { echo "##### ARM $n plugin=$plug model=$model"
    if [[ "$plug" == yes ]]; then timeout 90 "$OC" plugins install "@openclaw/moonshot-provider@$V" 2>&1 | tail -5; echo "plugin rc=${PIPESTATUS[0]}"; fi
    for p in moonshot google; do echo "--- list $p"; timeout 60 "$OC" models list --provider "$p" --plain 2>&1 | tail -20; done
    printf 'sk-fake-not-a-key-000000000000\n' | timeout 60 "$OC" models auth --agent main paste-api-key --provider moonshot --profile-id moonshot:manual 2>&1 | tail -4
    timeout 60 "$OC" config set agents.defaults.model.primary "$model" 2>&1 | tail -3
    echo "--- turn"; timeout 90 "$OC" agent --local --agent main --session-id probe --message 'Reply OK' --json 2>&1 | tail -25 | cut -c1-600
    echo "turn rc=${PIPESTATUS[0]}"; } >"$T/$n.out" 2>&1
}
( arm bare-k3 no moonshot/kimi-k3 ) & ( arm bare-k26 no moonshot/kimi-k2.6 ) &
( arm plug-k3 yes moonshot/kimi-k3 ) & ( arm plug-k31pro yes moonshot/kimi-k3.1-pro ) & ( arm plug-k26 yes moonshot/kimi-k2.6 ) &
# An older box: the version our table was first graded on, asked for the new id.
( export HOME="$T/old"; mkdir -p "$HOME"; O="$T/po/bin/openclaw"
  npm --loglevel=error --no-fund --no-audit install -g --prefix "$T/po" openclaw@2026.7.1-2 2>&1 | tail -3
  echo "##### OLD 2026.7.1-2"; timeout 60 "$O" models list --provider moonshot --plain 2>&1 | tail
  printf 'sk-fake-not-a-key-000000000000\n' | timeout 60 "$O" models auth --agent main paste-api-key --provider moonshot --profile-id moonshot:manual 2>&1 | tail -3
  timeout 60 "$O" config set agents.defaults.model.primary moonshot/kimi-k3 2>&1 | tail -3
  timeout 90 "$O" agent --local --agent main --session-id probe --message 'Reply OK' --json 2>&1 | tail -25 | cut -c1-600 ) >"$T/old.out" 2>&1 &
( export HOME="$T/ctl"; mkdir -p "$HOME"; for p in openai anthropic deepseek minimax; do echo "##### CTL $p"; timeout 60 "$OC" models list --provider "$p" --plain 2>&1 | tail -30; done >"$T/ctl.out" 2>&1 ) &
wait
cat "$T"/*.out
echo "probe done: 0 passed, 1 failed (always red, so the lane prints this)"
exit 1
