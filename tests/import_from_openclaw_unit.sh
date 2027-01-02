#!/usr/bin/env bash
# DIVE-12212 — `agent import --from-openclaw=<folder> --as=<name>`: a new Claude
# Code agent from an OpenClaw that was set up without 5dive.
#
# Run against a temp OpenClaw laid out as a stock 2026.12.25 leaves it: the bot
# token behind a "store" reference in state/openclaw.sqlite, the paired owner and
# the jobs only in that database, two agents with a workspace each.
#   R*  what is refused, and that nothing was made
#   M*  what moves, and that the source folder is byte for byte as it was
#   T*  every place a bot token can be, L* links, A* which agent has the bot
#   G*  what counts as a running OpenClaw (the real check, on real processes)
#   P*  what other accounts can read while the skills are copied
#
# `cmd_create`, systemd and the account are stand-ins; the reader, the unpacking,
# the converters and the writers are the real ones.
#
# Run: bash tests/import_from_openclaw_unit.sh (no root, no network).
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
cd "$(dirname "$0")/.."
SRC=src
TMP=$(mktemp -d /tmp/import-openclaw.XXXXXX)
trap 'rc=$?; rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT

# shellcheck disable=SC1090
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh lib/models.sh \
         lib/agent_setup.sh lib/state.sh lib/registry.sh lib/audit.sh lib/board_hop.sh \
         cmd_auth.sh cmd_account.sh cmd_agent_runtime.sh cmd_agent_create.sh cmd_agent_config.sh \
         cmd_pack.sh cmd_agent_switch.sh cmd_import_openclaw.sh; do
  source "$SRC/$f"
done
set +e

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }

export SWITCH_HOME_ROOT="$TMP/home"
AUTH_PROFILES_DIR="$TMP/profiles"; ENV_DIR="$TMP/agents.d"; STATE_DIR="$TMP/state"
CONNECTORS_DIR="$TMP/connectors"
mkdir -p "$AUTH_PROFILES_DIR/claudeacct" "$ENV_DIR" "$STATE_DIR" "$CONNECTORS_DIR" "$SWITCH_HOME_ROOT"
printf '{"agents":{"taken":{"type":"claude"}}}' >"$TMP/reg"
TOKEN='7000000001:AAbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'

# ------------------------------------------------------------------ shims
sudo() { while [[ "${1:-}" == -* ]]; do case "$1" in -u) shift 2 ;; *) shift ;; esac; done
         [[ "${1:-}" == env ]] && shift
         while [[ "${1:-}" == *=* ]]; do export "$1"; shift; done; "$@"; }
install() { local -a a=(); while [[ $# -gt 0 ]]; do case "$1" in -o|-g) shift 2 ;; *) a+=("$1"); shift ;; esac; done; command install "${a[@]}"; }
chown() { :; }
sleep() { :; }
step() { :; }
warn() { printf 'warn %s\n' "$*" >>"$TMP/warns"; }
lazy_need() { :; }
require_root() { :; }
registry_read() { cat "$TMP/reg"; }
registry_write() { cat >"$TMP/reg"; }
systemctl() { printf '%s\n' "$*" >>"$TMP/sysctl"; }
eval "real$(declare -f _oc_gateway_runs)"   # real_oc_gateway_runs, for G*
_oc_gateway_runs() { [[ -f "$TMP/gateway-up" ]]; }
# The real copier, after a look at what is readable at that moment (P1).
eval "real$(declare -f _switch_carry_skills)"
_switch_carry_skills() { [[ -n "$_OWN_STAGE_DIR" ]] && readable_by_others "$_OWN_STAGE_DIR" >"$TMP/readable"; real_switch_carry_skills "$@"; }
# Every file another account could open, through folders it can enter; the one
# folder handed to the agent's account (700) is closed to the rest.
readable_by_others() { # <folder>
  find "$1" -type d ! -perm /011 -prune -o -type f -perm /044 -print
  printf 'looked at %s files\n' "$(find "$1" -type f | wc -l)"
  grep -rlF -- "$TOKEN" "$1" | sed 's/^/token in /'
}
auth_creds_present() { [[ "${2:-}" == claudeacct ]]; }   # never the host's own sign-in
_create_uses_demo_ai() { return 1; }
_import_demo_ai_default() { return 1; }
cmd_create() {
  printf '%s\n' "$@" >"$TMP/create"
  local h="$SWITCH_HOME_ROOT/agent-$1" x allow=""
  for x in "$@"; do [[ "$x" == --telegram-allowed-users=* ]] && allow="${x#*=}"; done
  mkdir -p "$h/.claude/channels/telegram" "$h/.claude/skills"
  printf '# 5dive rules\n' >"$h/.claude/CLAUDE.md"
  jq -n --arg a "$allow" '{allowFrom: ($a | split(",") | map(select(length > 0)))}' >"$h/.claude/channels/telegram/access.json"
  jq --arg n "$1" '.agents[$n] = {type:"claude", authProfile:"claudeacct", workdir:"/home/claude/projects"}' "$TMP/reg" >"$TMP/reg.n" && mv "$TMP/reg.n" "$TMP/reg"
}

# ------------------------------------------------------------------ a stock OpenClaw
stock() { # <root> — writes <root>/.openclaw
  local o="$1/.openclaw"; mkdir -p "$o"/{state,workspace/memory,workspace/skills/tide-table,workspace-deckhand,skills/shared-one}
  jq -n --arg o "$o" '{agents:{defaults:{workspace:($o + "/workspace")}, entries:{main:{workspace:($o + "/workspace")}, deckhand:{workspace:($o + "/workspace-deckhand")}}},
    channels:{telegram:{enabled:true, botToken:{source:"store",provider:"default",id:"CHANNEL_SETUP_1"}}},
    bindings:[{agentId:"main", match:{channel:"telegram", accountId:"*"}}]}' >"$o/openclaw.json"
  printf '# House\nAlways say HERON.\n' >"$o/workspace/AGENTS.md"
  printf '# Soul\nA dry harbour master.\n' >"$o/workspace/SOUL.md"
  printf '# Boat\nThe boat is Quillfeather.\n' >"$o/workspace/MEMORY.md"
  printf 'Berth 47 was painted.\n' >"$o/workspace/memory/2026-12-30.md"
  printf -- '---\nname: tide-table\ndescription: tides\n---\nORMER\n' >"$o/workspace/skills/tide-table/SKILL.md"
  printf -- '---\nname: shared-one\ndescription: shared\n---\nx\n' >"$o/skills/shared-one/SKILL.md"
  printf '# Deck\nSay PUFFIN.\n' >"$o/workspace-deckhand/AGENTS.md"
  python3 -I - "$o/state/openclaw.sqlite" "$TOKEN" <<'PY'
import json, sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.executescript("""CREATE TABLE channel_pairing_allow_entries(channel_key, account_id, entry, sort_order, updated_at);
CREATE TABLE cron_jobs(job_id, enabled, job_json, sort_order);
CREATE TABLE secret_store_entries(name, value, deleted_at_ms);""")
c.execute("INSERT INTO channel_pairing_allow_entries VALUES('telegram','default','1234567890',0,0)")
c.execute("INSERT INTO channel_pairing_allow_entries VALUES('discord','default','11111',0,0)")
c.execute("INSERT INTO secret_store_entries VALUES('CHANNEL_SETUP_1',?,NULL)", (sys.argv[2],))
def job(i, name, agent, sched, on):
    c.execute("INSERT INTO cron_jobs VALUES(?,?,?,?)", (str(i), on, json.dumps(
        {"name": name, "agentId": agent, "schedule": sched, "payload": {"message": "do " + name}}), i))
job(1, "Proactive check", "main", {"kind": "every", "everyMs": 1800000}, 0)
job(2, "Morning tides", "main", {"kind": "cron", "expr": "0 7 * * *", "tz": "Europe/Paris"}, 1)
job(3, "Bilge check", "deckhand", {"kind": "every", "everyMs": 21600000}, 1)
c.commit()
PY
}
snap() { (cd "$1" && { find . -printf '%p %y %m %s %T@ %l\n' | sort; find . -type f -print0 | sort -z | xargs -0 sha256sum; }); }
run() { # <args...> — rc in RC, all output in OUT
  rm -f "$TMP/create" "$TMP/sysctl" "$TMP/warns"
  OUT=$( ( cmd_import "$@" ) 2>&1 </dev/null ); RC=$?
}
made() { [[ -f "$TMP/create" ]]; }
refused() { # <label> <needle> <args...>
  local label="$1" needle="$2"; shift 2; run "$@"
  if (( RC != 0 )) && ! made && [[ "$OUT" == *"$needle"* ]]; then ok_t "$label"; else bad_t "$label" "rc=$RC made=$(made && echo yes) out=$OUT"; fi
}
_oc_reader >"$TMP/reader.py"
meta() { python3 -I "$TMP/reader.py" "$1" "${2:-}" 2>"$TMP/why" | tar -xzO import.json 2>/dev/null; }

stock "$TMP/u"; O="$TMP/u/.openclaw"

# ------------------------------------------------------------------ R: refusals
refused "R1 several agents and none named: refused, with their names" "main, deckhand" --from-openclaw="$O" --as=mate
refused "R2 an agent it does not have" "no OpenClaw agent named 'cook'" --from-openclaw="$O" --as=mate --openclaw-agent=cook
refused "R3 no such folder" "no OpenClaw folder at" --from-openclaw="$TMP/nope" --as=mate
refused "R4 a name that is taken" "already exists" --from-openclaw="$O" --as=taken --openclaw-agent=main
refused "R5 together with a pack" "give ONE of" olivia --from-openclaw="$O" --as=mate
refused "R6 another harness" "Claude Code only" --from-openclaw="$O" --as=mate --type=codex
refused "R7 --openclaw-agent alone" "goes with --from-openclaw" olivia --as=mate --openclaw-agent=main
refused "R7b the usage line names --from-openclaw" "--from-openclaw=<folder>" --as=mate
refused "R8 an account with no Claude sign-in" "Sign in to Claude first" --from-openclaw="$O" --as=mate --openclaw-agent=main --auth-profile=nobody
: >"$TMP/gateway-up"
refused "R9 OpenClaw still running: refused, and says how to stop it" "openclaw gateway stop" --from-openclaw="$O" --as=mate --openclaw-agent=main
run --from-openclaw="$O" --as=nobot --openclaw-agent=main --channels=none
if (( RC == 0 )) && grep -qx -- '--channels=none' "$TMP/create" && ! grep -q -- "$TOKEN" "$TMP/create"; then
  ok_t "R10 --channels=none leaves the bot with a running OpenClaw"
else bad_t "R10 channels none" "rc=$RC $OUT $(cat "$TMP/create" 2>/dev/null)"; fi
rm -f "$TMP/gateway-up"
mkdir -p "$TMP/l"; ln -s "$O" "$TMP/l/.openclaw"
refused "R11 a folder that is a link" "is a link" --from-openclaw="$TMP/l/.openclaw" --as=mate --openclaw-agent=main

# ------------------------------------------------------------------ M: the move
snap "$O" >"$TMP/before"
run --from-openclaw="$O" --as=mate --openclaw-agent=main
snap "$O" >"$TMP/after"
H="$SWITCH_HOME_ROOT/agent-mate"; MEM="$H/.claude/projects/-home-claude-projects/memory"
if (( RC == 0 )) && grep -qx -- "--telegram-token=$TOKEN" "$TMP/create" && grep -qx -- '--type=claude' "$TMP/create" && grep -qx -- '--stopped' "$TMP/create" \
  && grep -qx -- '--auth-profile=claudeacct' "$TMP/create"; then
  ok_t "M1 a Claude Code agent is made on the same bot (token from the database), stopped until its files are in"
else bad_t "M1 create" "rc=$RC $OUT $(cat "$TMP/create" 2>/dev/null)"; fi
if grep -qx -- '--telegram-allowed-users=1234567890' "$TMP/create"; then ok_t "M2 the owner paired by code is allowed; another channel's is not"
else bad_t "M2 allow" "$(cat "$TMP/create")"; fi
if grep -rq 'Quillfeather' "$MEM" && grep -rq 'Berth 47' "$MEM" && [[ -s "$MEM/MEMORY.md" ]]; then ok_t "M3 MEMORY.md and the daily note are memory notes with an index"
else bad_t "M3 memory" "$(ls "$MEM" 2>&1)"; fi
DOC=$(<"$H/.claude/CLAUDE.md")
if [[ "$DOC" == *"# 5dive rules"* && "$DOC" == *HERON* && "$DOC" == *"harbour master"* && "$DOC" != *PUFFIN* ]]; then
  ok_t "M4 its instructions follow 5dive's own, and the other agent's do not come"
else bad_t "M4 instructions" "$DOC"; fi
if [[ -f "$H/.claude/skills/tide-table/SKILL.md" && -f "$H/.claude/skills/shared-one/SKILL.md" ]]; then ok_t "M5 the agent's own skill and OpenClaw's shared one are copied"
else bad_t "M5 skills" "$(ls "$H/.claude/skills")"; fi
if [[ "$OUT" == *"Morning tides (0 7 * * * Europe/Paris)"* && "$OUT" != *"Bilge"* && "$OUT" != *Proactive* ]] && grep -q 'do Morning tides' "$H/.5dive-handoff.md"; then
  ok_t "M6 its live job is named, not one that is off or another agent's; the agent is told too"
else bad_t "M6 jobs" "$OUT"; fi
if (( RC == 0 )) && [[ -s "$TMP/before" ]] && cmp -s "$TMP/before" "$TMP/after"; then ok_t "M7 the OpenClaw folder is byte for byte as it was, times included"
else bad_t "M7 source changed" "$(diff "$TMP/before" "$TMP/after")"; fi
if grep -q -- 'enable --now .*mate' "$TMP/sysctl"; then ok_t "M8 it is started, and at boot"; else bad_t "M8 start" "$(cat "$TMP/sysctl")"; fi
if (( RC == 0 )) && [[ "$OUT" != *"$TOKEN"* ]]; then ok_t "M9 the token is in no output"; else bad_t "M9 token printed" "rc=$RC"; fi

# The token is in a file at that moment (else this arm would prove nothing), and
# nothing at all is open to another account.
if grep -q '^token in ' "$TMP/readable" && ! grep -q '^/' "$TMP/readable"; then ok_t "P1 while the skills are copied, no other account can read the token or the instructions"
else bad_t "P1 readable by others" "$(cat "$TMP/readable" 2>&1)"; fi

JSON_MODE=1; run --from-openclaw="$O" --as=deck --openclaw-agent=deckhand; JSON_MODE=0
if (( RC == 0 )) && ! grep -q -- '--telegram-token' "$TMP/create" && grep -q PUFFIN "$SWITCH_HOME_ROOT/agent-deck/.claude/CLAUDE.md" \
  && [[ "$(jq -c '[.data.telegram.moved, .data.account, (.data.scheduledJobs.jobs | map(.name + " " + .when))]' <<<"$OUT")" == '[false,"claudeacct",["Bilge check every 6 h"]]' ]]; then
  ok_t "A1 the other agent comes with its own files and does not take the first one's bot"
else bad_t "A1 second agent" "rc=$RC $OUT"; fi

# ------------------------------------------------------------------ G: running or not
# The real check against real processes of this account. Where an OpenClaw really
# runs under it, "not running" cannot be shown, so that is said, not passed over.
gw() { ( systemctl() { return 1; }; real_oc_gateway_runs "$(id -un)" ); }
held() { # <want: up|down> <label> <argv0> <args...> — a process with that command line, while the check looks
  local want="$1" label="$2" a0="$3" pid got=down i; shift 3
  ( exec -a "$a0" bash "$@" ) >/dev/null 2>&1 & pid=$!
  for i in {1..50}; do [[ "$(tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null)" == "$a0 $* " ]] && break; command sleep 0.1; done
  (( i < 50 )) || got="never started"
  [[ "$got" != down ]] || { gw && got=up; }
  pkill -P "$pid" 2>/dev/null; kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
  if [[ "$got" == "$want" ]]; then ok_t "$label"; else bad_t "$label" "want $want, got $got"; fi
}
mkdir -p "$TMP/g/openclaw/dist" "$TMP/g/bin"
printf 'command sleep 20\n:\n' | tee "$TMP/g/openclaw/dist/index.js" "$TMP/g/bin/openclaw" >/dev/null
if gw; then bad_t "G0 no OpenClaw of this account runs before the G arms" "one does: stop it, or run this as another account"; fi
held down "G1 the shell that stops OpenClaw and then imports is not a running OpenClaw" bash -c 'command sleep 20; : openclaw gateway stop && openclaw gateway uninstall && 5dive agent import'
held up "G2 a stock gateway (node .../openclaw/dist/index.js) is" node "$TMP/g/openclaw/dist/index.js" gateway --port 18789
held up "G3 so is one started by hand (node .../bin/openclaw gateway)" /usr/bin/node "$TMP/g/bin/openclaw" gateway
held up "G4 and one that retitled itself openclaw-gateway" openclaw-gateway "$TMP/g/bin/openclaw"

# ------------------------------------------------------------------ T: where a token can be
N=0
one() { # <label> <want token> <jq filter on openclaw.json> [shell line run in the folder]
  N=$((N+1)); local label="$1" want="$2" o="$TMP/t$N/.openclaw" got; stock "$TMP/t$N"
  jq --arg t "$TOKEN" "$3" "$o/openclaw.json" >"$o/n" && mv "$o/n" "$o/openclaw.json"
  [[ -z "${4:-}" ]] || ( cd "$o" && eval "$4" )
  got=$(meta "$o" main)
  if [[ -n "$got" && "$(jq -r .token <<<"$got")" == "$want" ]]; then ok_t "$label"
  else bad_t "$label" "$(jq -c 'del(.token)' <<<"$got") $(cat "$TMP/why")"; fi
}
# shellcheck disable=SC2016  # $t is jq's, $TOKEN is for the eval above
{
one "T1 written in openclaw.json" "$TOKEN" '.channels.telegram.botToken = $t'
one "T2 in a tokenFile inside the folder" "$TOKEN" 'del(.channels.telegram.botToken) | .channels.telegram.tokenFile = "~/.openclaw/tg.token"' 'printf "%s\n" "$TOKEN" >tg.token'
one "T3 in .env" "$TOKEN" 'del(.channels.telegram.botToken)' 'printf "TELEGRAM_BOT_TOKEN=\"%s\"\n" "$TOKEN" >.env'
one "T4 a \${NAME} from .env" "$TOKEN" '.channels.telegram.botToken = "${MY_BOT}"' 'printf "MY_BOT=%s\n" "$TOKEN" >.env'
one "T5 a named account through its binding" "$TOKEN" '.channels.telegram = {accounts:{boat:{botToken:$t}}} | .bindings = [{agentId:"main",match:{channel:"telegram",accountId:"boat"}}]'
one "T6 a tokenFile that is a link is not read" "" 'del(.channels.telegram.botToken) | .channels.telegram.tokenFile = "~/.openclaw/tg.token"' 'printf "%s\n" "$TOKEN" >../elsewhere; ln -s ../elsewhere tg.token'
}
stock "$TMP/x"; jq '.channels.telegram.botToken = {source:"exec",id:"x"}' "$O/openclaw.json" >"$TMP/x/.openclaw/openclaw.json"
refused "T7 a token 5dive cannot read: refused, and says where to get it" "@BotFather" --from-openclaw="$TMP/x/.openclaw" --as=late --openclaw-agent=main

# ------------------------------------------------------------------ L: links and copies
cp -a "$TMP/u" "$TMP/k"; K="$TMP/k/.openclaw"; printf 'root only\n' >"$TMP/secret"
rm "$K/workspace/SOUL.md"; ln -s "$TMP/secret" "$K/workspace/SOUL.md"; ln -s "$TMP" "$K/workspace/skills/out"; ln -s "$TMP/secret" "$K/workspace/memory/s.md"
GOT=$(meta "$K" main); ALL=$(python3 -I "$TMP/reader.py" "$K" main | tar -xzO 2>/dev/null)
if [[ -n "$ALL" && "$ALL" != *"root only"* && "$(jq '.links | length' <<<"$GOT")" == 3 ]]; then ok_t "L1 links are not followed, and each is named"
else bad_t "L1 links" "$(jq -c 'del(.token)' <<<"$GOT")"; fi
if [[ "$(jq -r .workspace <<<"$GOT")" == "$K/workspace" ]]; then ok_t "L2 a folder copied from elsewhere uses the workspace beside its settings"
else bad_t "L2 copied folder" "$(jq -c 'del(.token)' <<<"$GOT")"; fi

mkdir -p "$TMP/old/.openclaw/"{workspace,cron,credentials}; P="$TMP/old/.openclaw"
printf '{ // mine\n channels: {telegram: {botToken: '"'%s'"', /* me */ "allowFrom": ["tg:22222", "*"], // both\n }},\n "site": "https://example.com/a,]",\n}\n' "$TOKEN" >"$P/openclaw.json"
printf '{"allowFrom":["1234567890"]}' >"$P/credentials/telegram-default-allowFrom.json"
printf '{"jobs":[{"name":"Old one","enabled":true,"schedule":{"kind":"cron","expr":"5 5 * * *"},"payload":{"message":"m"}}]}' >"$P/cron/jobs.json"
GOT=$(meta "$P")
if [[ "$(jq -c '[.agent, .allow, (.jobs | map(.name))]' <<<"$GOT")" == '["main",["22222","1234567890"],["Old one"]]' && "$(jq -r .token <<<"$GOT")" == "$TOKEN" ]]; then
  ok_t "L3 an older OpenClaw without the database: one agent, hand-edited settings, JSON allowlist and jobs"
else bad_t "L3 older layout" "$(jq -c 'del(.token)' <<<"$GOT") $(cat "$TMP/why")"; fi
printf '{"channels":{"telegram":{"dmPolicy":"allowlist","botToken":"%s","allowFrom":["22222"]}}}' "$TOKEN" >"$P/openclaw.json"
if [[ "$(jq -c .allow <<<"$(meta "$P")")" == '["22222"]' ]]; then ok_t "L4 a bot its owner closed to codes: an old pairing does not count, as in OpenClaw itself"
else bad_t "L4 closed to codes" "$(meta "$P" | jq -c .allow)"; fi
printf '{"channels":{"telegram":{"dmPolicy":"disabled","botToken":"%s","allowFrom":["22222"]}}}' "$TOKEN" >"$P/openclaw.json"; l_off=$(meta "$P" | jq -c .allow)
printf '{"channels":{"telegram":{"$include":"./x.json","botToken":"%s","allowFrom":["22222"]}}}' "$TOKEN" >"$P/openclaw.json"; l_inc=$(meta "$P" | jq -c .allow)
if [[ "$l_off $l_inc" == "[] []" ]]; then ok_t "L5 a disabled bot, or one whose rules are in another file, comes with nobody on its list"
else bad_t "L5 disabled or included" "$l_off $l_inc"; fi
printf '{"channels":{"telegram":{"direct":{"22222":{"enabled":false}},"botToken":"%s","allowFrom":["22222"]}}}' "$TOKEN" >"$P/openclaw.json"; l_out=$(meta "$P" | jq -c .allow)
printf '{"channels":{"telegram":{"direct":{"22222":{"systemPrompt":"x"}},"botToken":"%s","allowFrom":["22222"]}}}' "$TOKEN" >"$P/openclaw.json"; l_in=$(meta "$P" | jq -c .allow)
if [[ "$l_out $l_in" == '[] ["22222","1234567890"]' ]]; then ok_t "L7 somebody shut out by name does not come back in; a setting per person about anything else changes nothing"
else bad_t "L7 settings per person" "$l_out $l_in"; fi
mv "$P/openclaw.json" "$P/real.json"; ln -s real.json "$P/openclaw.json"
refused "L6 openclaw.json is a link: refused, and says so" "not a link to it" --from-openclaw="$P" --as=late

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
