#!/usr/bin/env bash
# DIVE-10997: `5dive agent telegram rotate --agent=<n>` resets an agent's bot key.
# A bot 5dive's manager made is rotated by the API (the box asks with its own
# key; the new key comes back to the box on stdin, never in the answer); a bot
# the box's own CoS made goes through `agent cos rotate`; a BotFather bot is
# told to use BotFather.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" || true
cd "$(dirname "$0")/.."
SRC=src; TMP=$(mktemp -d /tmp/telegram-rotate.XXXXXX)
trap 'rc=$?; rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT
export STATE_DIR="$TMP/state"
mkdir -p "$STATE_DIR"
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh lib/agent_setup.sh \
  lib/state.sh lib/audit.sh lib/registry.sh lib/actor.sh lib/box_token.sh cmd_telegram_app.sh cmd_agent_pairing.sh; do
  source "$SRC/$f"
done
set +e
P=0; F=0
pass(){ P=$((P+1)); printf 'ok   %s\n' "$1"; }
nope(){ F=$((F+1)); printf 'FAIL %s\n' "$1" >&2; }

ROOT=1
_gate_is_root() { (( ROOT )); }
ensure_state() { :; }
registry_read() { printf '%s' '{"agents":{"ilon":{"channels":"telegram"},"mail":{"channels":"email"}}}'; }
export FIVEDIVE_CONNECTORD_ENV="$TMP/connectord.env" FIVE_API_BASE="https://api.test" COS_ENV_FILE="$TMP/cos.env"
printf 'CONNECTORD_TOKEN=tok123\n' >"$FIVEDIVE_CONNECTORD_ENV"
ANSWER='{"rotated":true,"botId":"8001"}'; HTTP=200
curl() {
  local cfg; cfg=$(cat)
  printf '%s %s ARGS=%s\n' "${@: -1}" "$cfg" "$*" >>"$TMP/calls"
  printf '%s\n%s' "$ANSWER" "$HTTP"
}
cmd_agent_cos() { printf '%s\n' "$*" >>"$TMP/cos"; return 0; }
run() { ( JSON_MODE=1 cmd_agent_telegram_rotate "$@" ) >"$TMP/out" 2>&1; }
field() { jq -r "$1 // empty" "$TMP/out" 2>/dev/null; }
reset() { : >"$TMP/calls"; : >"$TMP/cos"; rm -f "$COS_ENV_FILE"; }

reset; run --agent=ilon
[[ $? == 0 && "$(field .data.via)" == 5dive && "$(field .data.botId)" == 8001 ]] \
  && pass 'a 5dive-made bot: rotated by the API, via 5dive' || nope "5dive rotate (got $(cat "$TMP/out"))"
grep -qF 'https://api.test/server/telegram/agents/ilon/rotate header = "authorization: Bearer tok123"' "$TMP/calls" \
  && pass 'one POST to the agent'"'"'s rotate URL; the box key rides a curl config, not argv' || nope "rotate URL and key (calls: $(cat "$TMP/calls"))"
! grep -q 'ARGS=.*tok123' "$TMP/calls" && pass 'the box key is not in curl argv' || nope 'box key in argv'
grep -qF -- '--max-time 150' "$TMP/calls" && pass 'curl waits past the API'"'"'s 120s box push' || nope 'curl max-time'
[[ ! -s "$TMP/cos" ]] && pass 'the CoS path is not touched' || nope 'CoS touched on a 5dive bot'

reset; ANSWER='{"rotated":true,"botId":"8001","queued":true}'; run --agent=ilon
[[ $? == 0 && "$(field .data.queued)" == true ]] && pass 'a self-hosted box: queued' || nope "queued (got $(cat "$TMP/out"))"
ANSWER='{"rotated":true,"botId":"8001"}'

reset; ANSWER='{"rotated":false,"reason":"not_managed"}'; printf 'TEST=1\n' >"$COS_ENV_FILE"; run --agent=ilon
[[ $? == 0 ]] && grep -qx 'rotate --agent=ilon' "$TMP/cos" && pass 'not_managed + a CoS: agent cos rotate --agent' || nope "CoS fallback (cos: $(cat "$TMP/cos"); out: $(cat "$TMP/out"))"

reset; run --agent=ilon
[[ $? != 0 && ! -s "$TMP/cos" ]] && grep -q 'BotFather' "$TMP/out" && pass 'not_managed, no CoS: fails pointing to BotFather' || nope "BotFather (got $(cat "$TMP/out"))"
ANSWER='{"rotated":true,"botId":"8001"}'

reset; : >"$FIVEDIVE_CONNECTORD_ENV"; printf 'TEST=1\n' >"$COS_ENV_FILE"; run --agent=ilon
[[ $? == 0 && ! -s "$TMP/calls" ]] && grep -qx 'rotate --agent=ilon' "$TMP/cos" && pass 'no 5dive account: straight to the CoS, no API call' || nope "no account (calls: $(cat "$TMP/calls"))"
printf 'CONNECTORD_TOKEN=tok123\n' >"$FIVEDIVE_CONNECTORD_ENV"

for pair in 'box_refused:502:Run the same command again' 'busy:409:already running' 'partner_box:403:provider' 'telegram_refused:502:Telegram refused' 'manager_bot_not_configured:503:HTTP 503'; do
  IFS=: read -r e c msg <<<"$pair"
  reset; printf 'TEST=1\n' >"$COS_ENV_FILE"; ANSWER="{\"error\":\"$e\"}"; HTTP=$c; run --agent=ilon
  [[ $? != 0 && ! -s "$TMP/cos" ]] && grep -qF "$msg" "$TMP/out" && pass "$e fails, says so, never falls to the CoS" || nope "$e (got $(cat "$TMP/out"))"
done
ANSWER='{"weird":1}'; HTTP=200; reset; run --agent=ilon
[[ $? != 0 ]] && pass 'a 200 that is neither rotated nor not_managed is not success' || nope 'odd 200'
ANSWER=''; HTTP=''; reset; run --agent=ilon
[[ $? != 0 ]] && grep -q 'could not be reached' "$TMP/out" && pass 'API unreachable: fails, nothing changed' || nope "unreachable (got $(cat "$TMP/out"))"
ANSWER='{"rotated":true,"botId":"8001"}'; HTTP=200

reset; run --agent=mail
[[ $? != 0 && ! -s "$TMP/calls" ]] && pass 'an agent without telegram is refused before any call' || nope 'no-telegram agent'
# DIVE-11001: box-api.env's BOX_API_TOKEN is the bearer when the file is there.
printf 'BOX_API_TOKEN=boxapi789\n' >"$TMP/box-api.env"
ANSWER='{"rotated":true,"botId":"8001"}'; HTTP=200
reset; run --agent=ilon
grep -qF 'header = "authorization: Bearer boxapi789"' "$TMP/calls" && ! grep -q 'tok123' "$TMP/calls" \
  && pass 'box-api.env key wins over the dashboard key' || nope "box-api.env key: $(cat "$TMP/calls")"
rm -f "$TMP/box-api.env"

reset; run --agent=nobody
[[ $? != 0 && ! -s "$TMP/calls" ]] && pass 'an unknown agent is refused before any call' || nope 'unknown agent'
reset; run --agent='Ilon;rm'
[[ $? != 0 && ! -s "$TMP/calls" ]] && pass 'a malformed name is refused before any call' || nope 'malformed name'
reset; run
[[ $? != 0 && ! -s "$TMP/calls" ]] && pass 'no --agent: usage' || nope 'usage'
ROOT=0; reset; run --agent=ilon
[[ $? != 0 && ! -s "$TMP/calls" ]] && grep -q 'sudo 5dive agent telegram rotate' "$TMP/out" && pass 'not root: refused with the sudo line, no call' || nope 'not root'
ROOT=1

grep -q 'cmd_agent_telegram_rotate "\$@"' "$SRC/main.sh" && pass 'main.sh dispatches agent telegram rotate' || nope 'dispatch'
grep -q '_telegram_open|telegram|telegram-\*' "$SRC/lib/local_only.sh" && pass 'local-only boxes refuse it (Telegram)' || nope 'local_only'

printf '\n%d passed, %d failed\n' "$P" "$F"
(( F == 0 ))
