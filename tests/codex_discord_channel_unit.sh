#!/usr/bin/env bash
# DIVE-9658 — Discord on a Codex seat.
#
#   T1-T3  type_has_discord: codex and claude yes; grok/antigravity/opencode no;
#          a type with no channels no. The create refusal reads it, not a list.
#   S1-S3  the boot: channels=discord selects the dispatcher (both copies), and
#          the discord case has a codex arm (no exit 2 for an unknown type)
#   I1-I6  install_discord_for_codex_agent: the token in ~/.codex/channels/discord/.env
#          (0600, one line after a rotation), access.json at dmPolicy=pairing, a
#          rotation keeps the allowlist, given ids are allowlisted, a bad id refused
#   K1-K2  `agent types --json` carries discord per type
#   V1     install_channel_for_codex_agent accepts discord and wants a token
#
# Run: bash tests/codex_discord_channel_unit.sh   (no root, no network)
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
TMP="$(mktemp -d /tmp/d9658.XXXXXX)"
trap 'rc=$?; rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
START=bin/5dive-agent-start
RT=src/cmd_agent_runtime.sh
PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }
fn_of() { sed -n "/^$1() {/,/^}/p" "$2"; }

E_VALIDATION=2 E_GENERIC=1
fail() { echo "FAIL:$1:$2"; exit 1; }   # like the real one: callers run it in ( )
step() { :; }

# --- T: the type rule ---------------------------------------------------------
declare -A TYPE_CHANNELS=([claude]=1 [codex]=1 [grok]=1 [antigravity]=1 [opencode]=1 [hermes]=1 [paperclip]=0)
eval "$(sed -n '/^NO_DISCORD_TYPES=/p' src/lib/validation.sh)"
eval "$(fn_of type_has_discord src/lib/validation.sh)"
for t in claude codex hermes; do type_has_discord "$t" && ok_t "T1 $t has discord" || bad_t "T1 $t"; done
for t in grok antigravity opencode; do type_has_discord "$t" && bad_t "T2 $t must not" || ok_t "T2 $t has no discord build"; done
type_has_discord paperclip && bad_t "T3 a type with no channels" || ok_t "T3 a type with no channels has no discord"
grep -q 'if ! type_has_discord "$type" && channel_in_list discord "$channels"; then' src/cmd_agent_create.sh \
  && ok_t "T4 agent create refuses discord by type_has_discord" || bad_t "T4 the create refusal does not read type_has_discord"

# --- S: the boot --------------------------------------------------------------
eval "$(fn_of codex_dispatcher_enabled "$START")"
for ch in discord telegram,discord discord,buzz; do
  codex_dispatcher_enabled "$ch" && ok_t "S1 channels='$ch' selects the dispatcher" || bad_t "S1 channels='$ch'"
done
b1=$(fn_of codex_dispatcher_enabled "$START" | sed 1d); b2=$(fn_of _codex_dispatcher_enabled "$RT" | sed 1d)
[[ -n "$b1" && "$b1" == "$b2" ]] && ok_t "S2 the delivery copy is byte-identical" || bad_t "S2 parity"
arm=$(sed -n '/^  discord)$/,/esac ;;/p' "$START")
grep -q 'codex) : ;;' <<<"$arm" && ok_t "S3 the discord case has a codex arm" || bad_t "S3 no codex arm in the discord case" "$arm"

# --- I: the per-seat state ----------------------------------------------------
H="$TMP/home"; mkdir -p "$H"
sudo() { shift 3; HOME="$H" "$@"; }   # sudo -u <user> -H bash -s  ->  bash -s, as the seat
eval "$(fn_of valid_telegram_chat_id_list src/lib/validation.sh)"
eval "$(fn_of valid_telegram_chat_id src/lib/validation.sh)"
eval "$(fn_of install_discord_for_codex_agent src/lib/agent_setup.sh)"
D="$H/.codex/channels/discord"
( install_discord_for_codex_agent agent-x tok-one "" ) >/dev/null 2>&1
[[ "$(cat "$D/.env" 2>/dev/null)" == "DISCORD_BOT_TOKEN=tok-one" ]] && ok_t "I1 the token is in .env" || bad_t "I1 .env" "$(cat "$D/.env" 2>&1)"
[[ "$(stat -c %a "$D/.env" 2>/dev/null)" == 600 ]] && ok_t "I2 .env is 0600" || bad_t "I2 mode $(stat -c %a "$D/.env" 2>&1)"
[[ "$(jq -c '[.dmPolicy, .allowFrom, .groups, .pending]' "$D/access.json" 2>/dev/null)" == '["pairing",[],{},{}]' ]] \
  && ok_t "I3 a new access.json starts at pairing" || bad_t "I3 access.json" "$(cat "$D/access.json" 2>&1)"
jq '.allowFrom = ["111111111111"] | .groups = {"222222222222": {"requireMention": true}}' "$D/access.json" >"$TMP/a" && cp "$TMP/a" "$D/access.json"
( install_discord_for_codex_agent agent-x tok-two "333333333333" ) >/dev/null 2>&1
[[ "$(cat "$D/.env")" == "DISCORD_BOT_TOKEN=tok-two" ]] && ok_t "I4 a rotation leaves one token line" || bad_t "I4" "$(cat "$D/.env")"
[[ "$(jq -c '[.allowFrom, (.groups | keys)]' "$D/access.json")" == '[["111111111111","333333333333"],["222222222222"]]' ]] \
  && ok_t "I5 a rotation keeps the allowlist and groups, and adds the given id" || bad_t "I5" "$(cat "$D/access.json")"
out=$(install_discord_for_codex_agent agent-x tok-three "12ab" 2>&1)
[[ "$out" == FAIL:2:* && "$(cat "$D/.env")" == "DISCORD_BOT_TOKEN=tok-two" ]] \
  && ok_t "I6 a bad user id is refused before anything is written" || bad_t "I6" "$out"

# --- K: agent types -----------------------------------------------------------
declare -A TYPE_BIN=([codex]=/bin/true [grok]=/bin/true)
JSON_MODE=1
eval "$(fn_of cmd_types src/cmd_agent_config.sh)"
k=$(cmd_types 2>/dev/null)
[[ "$(jq -r '.data[] | select(.name=="codex") | .discord' <<<"$k")" == true ]] && ok_t "K1 agent types: codex discord=true" || bad_t "K1" "$k"
[[ "$(jq -r '.data[] | select(.name=="grok") | .discord' <<<"$k")" == false ]] && ok_t "K2 agent types: grok discord=false" || bad_t "K2" "$k"

# --- V: the installer gate ----------------------------------------------------
body=$(fn_of install_channel_for_codex_agent src/lib/agent_setup.sh)
grep -q '"$plugin" == "discord" ]] \\$' <<<"$body" && grep -q 'install_discord_for_codex_agent "$user" "$token" "$allowed_users"' <<<"$body" \
  && grep -q '( "$plugin" == "telegram" || "$plugin" == "discord" ) && -z "$token"' <<<"$body" \
  && ok_t "V1 the codex installer takes discord, with a token" || bad_t "V1 the codex installer does not route discord"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
