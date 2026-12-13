#!/usr/bin/env bash
# DIVE-5925 — `agent list --json` flags a seat whose Claude org policy (the
# server-managed settings Claude Code caches at ~/.claude/remote-settings.json)
# blocks one of the seat's own channel plugins, and never flags a normal account.
# DIVE-5993: and `orgChannelsOff` for a Team/Enterprise login whose effective
# managed policy lacks `channelsEnabled: true` (the org's settings replace the
# box file whenever they hold any key; no merge).
# DIVE-8033: the file is org policy only while the seat logs in with a
# Team/Enterprise subscription; a stale one left after the seat moved to a key,
# a custom endpoint or a pro/max login flags nothing.
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d /tmp/agent-list-org-channels.XXXXXX)"
trap 'rc=$?; rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT
pass=0; fail=0
okk() { echo "ok: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

PY="$TMP/snapshot.py"
awk '/^# __5DIVE_AGENT_LIST_PY_BEGIN__$/{e=1;next} /^# __5DIVE_AGENT_LIST_PY_END__$/{exit} e{print}' \
  "$ROOT/src/cmd_agent.sh" >"$PY"
H="$TMP/home"; E="$TMP/agents.d"
mkdir -p "$TMP/profiles" "$TMP/connectors" "$TMP/sudoers" "$E"
remote() { mkdir -p "$H/agent-$1/.claude"; printf '%s\n' "$2" >"$H/agent-$1/.claude/remote-settings.json"; }
TG='{"marketplace":"5dive-plugins","plugin":"telegram"}'
DB='{"marketplace":"5dive-plugins","plugin":"dashboard"}'
BZ='{"marketplace":"5dive-plugins","plugin":"buzz"}'
UP='{"marketplace":"claude-plugins-official","plugin":"telegram"}'
mkdir -p "$H/agent-nofile/.claude"
remote personal '{}'
remote allowed "{\"channelsEnabled\":true,\"allowedChannelPlugins\":[$TG,$DB]}"
remote mp "{\"allowedChannelPlugins\":[$TG,{\"marketplace\":\"claude-plugins-official\",\"plugin\":\"discord\"}],\"channelsEnabled\":true}"
remote off '{"channelsEnabled":false}'
remote tgonly "{\"channelsEnabled\":true,\"allowedChannelPlugins\":[$TG]}"
remote upstream "{\"channelsEnabled\":true,\"allowedChannelPlugins\":[$TG]}"
remote nochan "{\"allowedChannelPlugins\":[$TG]}"
remote codex "{\"allowedChannelPlugins\":[]}"
remote garbled '{"allowedChannelPlugins": ['
remote other '{"permissions":{"deny":["WebFetch"]}}'
plan() { mkdir -p "$H/agent-$1/.claude"; printf '{"claudeAiOauth":{"accessToken":"x","subscriptionType":"%s"}}\n' "$2" >"$H/agent-$1/.claude/.credentials.json"; }
BOX="$TMP/managed-settings.json"; BOXOFF="$TMP/managed-settings-nochan.json"
printf '{"channelsEnabled":true,"allowedChannelPlugins":[%s,%s]}\n' "$TG" "$DB" >"$BOX"
printf '{"allowedChannelPlugins":[%s,%s]}\n' "$TG" "$DB" >"$BOXOFF"
# Team/Enterprise logins (DIVE-5993)
remote teamnone '{}'; plan teamnone team
remote teampol "{\"allowedChannelPlugins\":[$TG,$DB]}"; plan teampol team
remote teamon "{\"channelsEnabled\":true,\"allowedChannelPlugins\":[$TG,$DB]}"; plan teamon team
remote entprof '{"permissions":{"deny":["WebFetch"]}}'
mkdir -p "$TMP/profiles/corp/claude"; printf '{"claudeAiOauth":{"subscriptionType":"enterprise"}}\n' >"$TMP/profiles/corp/claude/.credentials.json"
remote propol "{\"allowedChannelPlugins\":[$TG,$DB]}"; plan propol pro
# The org's allowlist and switch apply to a Team/Enterprise login only.
for n in allowed mp off tgonly upstream garbled; do plan "$n" team; done
# DIVE-8033: stale org files left after the seat left its Team org.
STALE="{\"allowedChannelPlugins\":[$TG]}"
remote stalekey "$STALE"                                   # API key / custom model: no claudeAiOauth
remote stalekeyoff '{"channelsEnabled":false}'
remote stalepro "$STALE"; plan stalepro pro
remote stalemaxoff '{"channelsEnabled":false}'; plan stalemaxoff max
remote staleincl "$STALE"; plan staleincl team              # old team creds, profile now on the included AI
remote staleincloff '{"channelsEnabled":false}'; plan staleincloff team
mkdir -p "$TMP/profiles/incl"; printf 'ANTHROPIC_BASE_URL=https://llm.example.com/anthropic\nANTHROPIC_AUTH_TOKEN=x\n' >"$TMP/profiles/incl/combined.env"
remote teamenv "{\"allowedChannelPlugins\":[$TG],\"channelsEnabled\":true}"
mkdir -p "$TMP/profiles/subtok/claude"; printf 'CLAUDE_CODE_OAUTH_TOKEN=x\nANTHROPIC_API_KEY=\n' >"$TMP/profiles/subtok/combined.env"
printf '{"claudeAiOauth":{"subscriptionType":"team"}}\n' >"$TMP/profiles/subtok/claude/.credentials.json"
printf 'AGENT_CHANNEL_MARKETPLACE=5dive-plugins\n' >"$E/mp.env"
printf 'AGENT_CHANNEL_MARKETPLACE=5dive-plugins\n' >"$E/tgonly.env"
printf 'AGENT_CHANNEL_MARKETPLACE=5dive-plugins\n' >"$E/off.env"
row() { printf '"%s":{"type":"%s","channels":"%s","authProfile":"%s","heartbeat":{"enabled":false}}' "$1" "$2" "$3" "${4:-}"; }
for n in teamnone teampol teamon entprof propol stalekey stalekeyoff stalepro stalemaxoff staleincl staleincloff teamenv; do printf 'AGENT_CHANNEL_MARKETPLACE=5dive-plugins\n' >"$E/$n.env"; done
{
  printf '{"agents":{'
  row nofile claude dashboard; printf ,
  row personal claude telegram,dashboard; printf ,
  row allowed claude dashboard; printf ,
  row mp claude telegram,dashboard,buzz; printf ,
  row off claude telegram,dashboard; printf ,
  row tgonly claude telegram; printf ,
  row upstream claude telegram; printf ,
  row nochan claude none; printf ,
  row codex codex dashboard; printf ,
  row garbled claude dashboard; printf ,
  row other claude dashboard; printf ,
  row teamnone claude telegram,dashboard; printf ,
  row teampol claude telegram,dashboard; printf ,
  row teamon claude telegram,dashboard; printf ,
  row entprof claude dashboard corp; printf ,
  row propol claude telegram,dashboard; printf ,
  row stalekey claude telegram,dashboard; printf ,
  row stalekeyoff claude telegram,dashboard; printf ,
  row stalepro claude telegram,dashboard; printf ,
  row stalemaxoff claude telegram,dashboard; printf ,
  row staleincl claude telegram,dashboard incl; printf ,
  row staleincloff claude telegram,dashboard incl; printf ,
  row teamenv claude telegram,dashboard subtok
  printf '}}\n'
} >"$TMP/agents.json"
snap() { CLAUDE_MANAGED_SETTINGS="$1" AGENT_ENV_DIR="$E" python3 "$PY" "$TMP/agents.json" "$TMP/profiles" "$TMP/connectors" "$H" "$TMP/sudoers" /default 2>"$TMP/err"; }
OUT=$(CLAUDE_MANAGED_SETTINGS="$BOX" AGENT_ENV_DIR="$E" python3 "$PY" "$TMP/agents.json" "$TMP/profiles" "$TMP/connectors" "$H" "$TMP/sudoers" /default 2>"$TMP/err")
flag() { jq -c --arg n "$1" '.[] | select(.name==$n) | .orgBlocksChannels' <<<"$OUT"; }
[[ -n "$OUT" ]] || { echo "snapshot produced nothing: $(cat "$TMP/err")"; exit 1; }

[[ "$(flag nofile)" == null ]] && okk 'no remote-settings.json: no flag' || bad "nofile: $(flag nofile)"
[[ "$(flag personal)" == null ]] && okk 'a personal account ({}): no flag' || bad "personal: $(flag personal)"
[[ "$(flag allowed)" == null ]] && okk 'an org list that includes dashboard: no flag' || bad "allowed: $(flag allowed)"
[[ "$(flag mp)" == "[$DB,$BZ]" ]] && okk 'an org list without dashboard flags dashboard and buzz, not the allowed telegram' || bad "mp: $(flag mp)"
[[ "$(flag off)" == "[$TG,$DB]" ]] && okk 'channelsEnabled false flags every channel the seat has' || bad "off: $(flag off)"
[[ "$(flag tgonly)" == null ]] && okk 'a telegram seat on our marketplace with telegram allowed: no flag' || bad "tgonly: $(flag tgonly)"
[[ "$(flag upstream)" == "[$UP]" ]] && okk 'a telegram seat on the upstream marketplace is flagged with THAT marketplace, the entry the admin must add' || bad "upstream: $(flag upstream)"
[[ "$(flag nochan)" == null ]] && okk 'a seat with no channels: no flag' || bad "nochan: $(flag nochan)"
[[ "$(flag codex)" == null ]] && okk 'a non-claude seat: no flag' || bad "codex: $(flag codex)"
[[ "$(flag garbled)" == null ]] && okk 'an unreadable policy is no evidence: no flag' || bad "garbled: $(flag garbled)"
[[ "$(flag other)" == null ]] && okk 'an org policy with no channel rule: no flag' || bad "other: $(flag other)"

off() { jq -c --arg n "$1" '.[] | select(.name==$n) | .orgChannelsOff' <<<"$2"; }
[[ "$(off teamnone "$OUT")" == null && "$(flag teamnone)" == null ]] && okk 'a team login whose org set no policy falls back to the box file (channels on): no flag' || bad "teamnone: $(off teamnone "$OUT") $(flag teamnone)"
[[ "$(off teampol "$OUT")" == true && "$(flag teampol)" == "[$TG,$DB]" ]] && okk 'a team org policy without channelsEnabled replaces the box file: channels off, every plugin flagged' || bad "teampol: $(off teampol "$OUT") $(flag teampol)"
[[ "$(off teamon "$OUT")" == null && "$(flag teamon)" == null ]] && okk 'the admin added channelsEnabled true and both plugins: the notice clears' || bad "teamon: $(off teamon "$OUT") $(flag teamon)"
[[ "$(off entprof "$OUT")" == true && "$(flag entprof)" == "[$DB]" ]] && okk 'an enterprise login read from the seat profile, org policy with no channel key: channels off' || bad "entprof: $(off entprof "$OUT") $(flag entprof)"
[[ "$(off propol "$OUT")" == null ]] && okk 'a pro login is never "channels off" (Claude Code gates only team/enterprise)' || bad "propol: $(off propol "$OUT")"
[[ "$(off off "$OUT")" == true ]] && okk 'channelsEnabled false reads as channels off too' || bad "off: $(off off "$OUT")"
[[ "$(off personal "$OUT")" == null && "$(off mp "$OUT")" == null ]] && okk 'personal and allowlist-only seats are not "channels off"' || bad "personal/mp: $(off personal "$OUT") $(off mp "$OUT")"
OUT2=$(snap "$BOXOFF")
[[ "$(off teamnone "$OUT2")" == true ]] && okk 'a team login on a box file without channelsEnabled: channels off' || bad "teamnone/boxoff: $(off teamnone "$OUT2")"
OUT3=$(snap "$TMP/absent.json")
[[ "$(off teamnone "$OUT3")" == null ]] && okk 'an unreadable box file is no evidence: no flag' || bad "teamnone/absent: $(off teamnone "$OUT3")"
remote teampol "{\"channelsEnabled\":true,\"allowedChannelPlugins\":[$TG,$DB]}"
OUT4=$(snap "$BOX")
[[ "$(off teampol "$OUT4")" == null && "$(jq -c '.[] | select(.name=="teampol") | .orgBlocksChannels' <<<"$OUT4")" == null ]] && okk 'the org flips channelsEnabled on (Claude Code re-fetches on restart): the same seat clears' || bad "teampol after flip: $(off teampol "$OUT4")"

# DIVE-8033: a stale org file on a seat that is no longer a Team/Enterprise login
for n in stalekey stalekeyoff stalepro stalemaxoff staleincl staleincloff; do
  [[ "$(flag "$n")" == null && "$(off "$n" "$OUT")" == null ]] && okk "$n: a stale org file on a non-team login flags nothing" || bad "$n: $(flag "$n") $(off "$n" "$OUT")"
done
[[ "$(flag teamenv)" == "[$DB]" ]] && okk 'a team profile with an empty API key line is still a team login: its allowlist still applies' || bad "teamenv: $(flag teamenv)"

# DIVE-10545: Claude Code's own verdict, read from the plugin's newest MCP log,
# counts when the static read finds nothing. Box 845: the owner's own API login
# (no Team/Enterprise plan) whose org allowlist leaves out dashboard and email.
EM='{"marketplace":"5dive-email","plugin":"email"}'
mcplog() { # <seat> <plugin> <file> <debug line>...
  local d="$H/agent-$1/.cache/claude-cli-nodejs/-home-claude-projects/mcp-logs-plugin-$2-$2"; mkdir -p "$d"
  local f="$d/$3.jsonl"; shift 3
  for m in "$@"; do jq -cn --arg m "$m" '{debug:$m,timestamp:"2026-12-13T06:40:00Z"}' >>"$f"; done
}
SKIPA="Channel notifications skipped: plugin dashboard@5dive-plugins is not on your org's approved channels list (set allowedChannelPlugins in managed settings)"
SKIPE="Channel notifications skipped: plugin email@5dive-email is not on your org's approved channels list (set allowedChannelPlugins in managed settings)"
SKIPOFF="Channel notifications skipped: channels not enabled by org policy (set channelsEnabled: true in managed settings)"
REFUSED="Channel notifications skipped: channels feature is not currently available"
mkdir -p "$TMP/profiles/ownkey"; printf 'ANTHROPIC_API_KEY=sk-test\n' >"$TMP/profiles/ownkey/combined.env"
mcplog rtkey dashboard a "$SKIPA"; mcplog rtkey email a "$SKIPE"
mcplog rtheal dashboard old "$SKIPA"; touch -d '2026-12-01' "$H/agent-rtheal/.cache/claude-cli-nodejs/-home-claude-projects/mcp-logs-plugin-dashboard-dashboard/old.jsonl"
mcplog rtheal dashboard new "Channel notifications registered"
mcplog rtlater dashboard a "$SKIPA" "Channel notifications re-registered after reconnect"
mcplog rtoff dashboard a "$SKIPOFF"
mcplog rtrefused dashboard a "$REFUSED"
mcplog rtpersonal dashboard a "Channel notifications registered"
mkdir -p "$H/agent-rtnolog/.claude"
{
  printf '{"agents":{'
  row rtkey claude dashboard,email ownkey; printf ,
  row rtheal claude dashboard ownkey; printf ,
  row rtlater claude dashboard ownkey; printf ,
  row rtoff claude dashboard ownkey; printf ,
  row rtrefused claude dashboard ownkey; printf ,
  row rtpersonal claude dashboard; printf ,
  row rtnolog claude dashboard ownkey; printf ,
  row rtcodex codex dashboard
  printf '}}\n'
} >"$TMP/agents-rt.json"
mcplog rtcodex dashboard a "$SKIPA"
RT=$(CLAUDE_MANAGED_SETTINGS="$BOX" AGENT_ENV_DIR="$E" FIVEDIVE_PLUGIN_CHANNELS='[{"name":"email","marketplace":"5dive-email","plugin":"email"}]' \
  python3 "$PY" "$TMP/agents-rt.json" "$TMP/profiles" "$TMP/connectors" "$H" "$TMP/sudoers" /default 2>"$TMP/err")
[[ -n "$RT" ]] || { echo "runtime snapshot produced nothing: $(cat "$TMP/err")"; exit 1; }
rf() { jq -c --arg n "$1" '.[] | select(.name==$n) | .orgBlocksChannels' <<<"$RT"; }
[[ "$(rf rtkey)" == "[$DB,$EM]" && "$(off rtkey "$RT")" == null ]] && okk 'an API-login seat whose Claude Code skipped dashboard and email by the org list: both flagged, not "channels off" (box 845)' || bad "rtkey: $(rf rtkey) $(off rtkey "$RT")"
[[ "$(rf rtheal)" == null ]] && okk 'the newest log (this start) wins: an older skip followed by a registered start flags nothing' || bad "rtheal: $(rf rtheal)"
[[ "$(rf rtlater)" == null ]] && okk 'the last gate line wins inside one log: re-registered after a skip flags nothing' || bad "rtlater: $(rf rtlater)"
[[ "$(rf rtoff)" == "[$DB]" && "$(off rtoff "$RT")" == true ]] && okk 'a runtime "not enabled by org policy" skip reads as channels off' || bad "rtoff: $(rf rtoff) $(off rtoff "$RT")"
[[ "$(rf rtrefused)" == null ]] && okk 'the feature-flag refusal is not an org block (the plugin types around it)' || bad "rtrefused: $(rf rtrefused)"
[[ "$(rf rtpersonal)" == null && "$(rf rtnolog)" == null ]] && okk 'a registered seat and a seat with no log: no flag' || bad "rtpersonal/rtnolog: $(rf rtpersonal) $(rf rtnolog)"
[[ "$(rf rtcodex)" == null ]] && okk 'a non-claude seat: no runtime flag either' || bad "rtcodex: $(rf rtcodex)"

# DIVE-9659: liteProfile = the seat's Telegram bridge has the partner-client
# bot profile (claude and codex); 5dive-api pushes telegram.profile only there.
lite() { jq -c --arg n "$1" '.[] | select(.name==$n) | .liteProfile' <<<"$OUT"; }
[[ "$(lite personal)" == true && "$(lite codex)" == true ]] && okk 'liteProfile: a claude and a codex seat both report it (DIVE-9659)' || bad "liteProfile: claude=$(lite personal) codex=$(lite codex)"
[[ "$(jq -c '[.[] | select(.type != "claude" and .type != "codex") | .liteProfile] | unique' <<<"$OUT")" =~ ^(\[\]|\[false\])$ ]] \
  && okk 'liteProfile: no other type reports it' || bad "liteProfile others: $(jq -c '[.[] | {name,type,liteProfile}]' <<<"$OUT")"

echo "pass=$pass fail=$fail"
(( fail == 0 ))
