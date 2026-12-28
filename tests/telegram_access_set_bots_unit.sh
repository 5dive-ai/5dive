#!/usr/bin/env bash
# DIVE-11974: `agent telegram-access set` with botToBot also switches Telegram's
# own setting (setMySettings can_communicate_with_bots) on the agent's bot, the
# token never in argv; a refusal while turning it on writes nothing. `get` says
# whether the installed plugin can hear listed bots.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" || true
cd "$(dirname "$0")/.."
SRC=src; TMP=$(mktemp -d /tmp/tg-access-set-bots.XXXXXX)
trap 'rc=$?; rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT
export STATE_DIR="$TMP/state"
mkdir -p "$STATE_DIR"
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh lib/agent_setup.sh \
  lib/state.sh lib/audit.sh lib/registry.sh lib/actor.sh cmd_agent_create.sh lib/box_token.sh cmd_telegram_app.sh cmd_agent_pairing.sh; do
  source "$SRC/$f"
done
set +e
P=0; F=0
check(){ if eval "$2"; then P=$((P+1)); printf 'ok   %s\n' "$1"; else F=$((F+1)); printf 'FAIL %s\n  out: %s\n  err: %s\n  calls: %s\n' "$1" "$(cat "$TMP/out")" "$(cat "$TMP/err")" "$(cat "$TMP/calls")" >&2; fi; }

ensure_state() { :; }
TYPE=claude
registry_read() { printf '{"agents":{"kost":{"type":"%s","channels":"telegram"}}}' "$TYPE"; }
STATE="$TMP/access"
_tg_access_state_dir() { printf '%s' "$STATE"; }
sudo() { [[ "$1" == -u ]] && shift 2; "$@"; }
export FIVEDIVE_CONNECTORD_ENV="$TMP/connectord.env" FIVE_API_BASE="https://api.test"
printf 'CONNECTORD_TOKEN=tok123\n' >"$FIVEDIVE_CONNECTORD_ENV"
CONNECTORS_DIR="$TMP/conn"; mkdir -p "$CONNECTORS_DIR"
printf 'TELEGRAM_BOT_TOKEN=42:SECRET\n' >"$CONNECTORS_DIR/telegram-kost.env"
TG='{"ok":true,"result":true}'
curl() {
  local cfg; cfg=$(cat)
  printf 'ARGV %s | STDIN %s\n' "$*" "$cfg" >>"$TMP/calls"
  if [[ "$cfg" == *setMySettings* ]]; then printf '%s' "$TG"; else printf '{"open":true}\n200'; fi
}
body() { jq -nc --argjson b "$1" '{dmPolicy:"allowlist",allowFrom:["1"],groups:{}} + (if $b == null then {} else {botToBot:$b} end)'; }
setb() { : >"$TMP/calls"; ( set -e; JSON_MODE=1 cmd_telegram_access_set kost <<<"$(body "$1")" ) >"$TMP/out" 2>"$TMP/err"; RC=$?; }
mode() { jq -r .data.bot_mode "$TMP/out" 2>/dev/null; }
b2b() { jq -c .botToBot "$STATE/access.json"; }
tg() { grep -c setMySettings "$TMP/calls"; }
opens() { grep -c '/kost/open' "$TMP/calls"; }

ON='{"enabled":true,"allowFrom":["helper_bot"],"maxPerMin":5}'
setb null
check 'no botToBot in the body: Telegram is not asked' '[[ $RC == 0 && $(mode) == skipped && $(tg) == 0 ]]'

TG='{"ok":false,"description":"Forbidden: nope"}'; before=$(cat "$STATE/access.json")
setb "$ON"
check 'Telegram refuses turning it on: an error with the reason, nothing written' \
  '[[ $RC != 0 && "$(cat "$STATE/access.json")" == "$before" ]] && grep -q "Forbidden: nope" "$TMP/out" "$TMP/err"'
TG=''
setb "$ON"
check 'Telegram unreachable: the same' '[[ $RC != 0 && "$(cat "$STATE/access.json")" == "$before" ]]'

TG='{"ok":true,"result":true}'
setb "$ON"
check 'on: Telegram told true, the file written whole, the owner-only lock lifted' \
  '[[ $RC == 0 && $(mode) == on && "$(b2b)" == "$ON" && $(opens) == 1 ]] && grep -q "can_communicate_with_bots=true" "$TMP/calls"'
check 'the token is on stdin, never argv' 'grep -q "STDIN.*42:SECRET" "$TMP/calls" && ! grep -q "ARGV.*42:SECRET.*| STDIN" "$TMP/calls"'
setb "$ON"
check 'a re-save lets no new bot in: no second lift' '[[ $RC == 0 && $(opens) == 0 ]]'
setb '{"enabled":true,"allowFrom":["@Helper_Bot","two_bot"]}'
check 'a second bot: lifted again' '[[ $RC == 0 && $(opens) == 1 ]]'
TG=''
setb '{"enabled":true,"allowFrom":["two_bot"]}'
check 'already on, Telegram silent: the list is still saved, with a warning' \
  '[[ $RC == 0 && $(mode) == failed && "$(b2b)" == *two_bot* ]] && grep -q "did not switch" "$TMP/err"'
setb '{"enabled":"yes"}'
check 'a bad body: refused, no call' '[[ $RC != 0 && $(tg) == 0 ]]'

setb '{"enabled":false,"allowFrom":["two_bot"]}'
check 'off, Telegram silent: written, and said' '[[ $RC == 0 && $(mode) == failed && "$(b2b)" == *false* ]]'
TG='{"ok":true,"result":true}'
setb '{"enabled":true,"allowFrom":["two_bot"]}'; setb '{"enabled":false,"allowFrom":["two_bot"]}'
check 'off: Telegram told false, no lift' '[[ $RC == 0 && $(mode) == off && $(opens) == 0 ]] && grep -q "can_communicate_with_bots=false" "$TMP/calls"'
rm "$CONNECTORS_DIR/telegram-kost.env"
setb "$ON"
check 'no token on the box: a plain error, still off' '[[ $RC != 0 && "$(b2b)" == *false* ]] && grep -q "no Telegram bot token" "$TMP/out" "$TMP/err"'

# ── get: hearsBots reads the installed plugin ──
export AGENT_HOME_ROOT="$TMP/home"; PLUG="$TMP/plug"
mkdir -p "$PLUG" "$AGENT_HOME_ROOT/agent-kost/.claude/plugins"
jq -nc --arg d "$PLUG" '{plugins:{"telegram@5dive-plugins":[{installPath:$d}]}}' >"$AGENT_HOME_ROOT/agent-kost/.claude/plugins/installed_plugins.json"
codex_plugin_dir() { printf '%s' "$PLUG"; }
getb() { : >"$TMP/calls"; ( set -e; JSON_MODE=1 cmd_telegram_access_get kost ) >"$TMP/out" 2>"$TMP/err"; RC=$?; jq -r .data.hearsBots "$TMP/out"; }
echo 'old plugin' >"$PLUG/botguard.ts"
check 'get: an older plugin says false' '[[ $(getb) == false ]]'
echo 'export function botListed' >"$PLUG/botguard.ts"
check 'get: a plugin with the list says true, claude and codex' '[[ $(getb) == true ]] && TYPE=codex && [[ $(getb) == true ]]'
TYPE=grok
check 'get: a type whose plugin ignores bots says false' '[[ $(getb) == false ]]'

printf '\n%d passed, %d failed\n' "$P" "$F"
(( F == 0 ))
