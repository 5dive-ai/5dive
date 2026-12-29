#!/usr/bin/env bash
# DIVE-11761 — `plugin add` answers when the server has the plugin; the agents
# are set up behind the answer, a few at a time, and nothing is left half-done.
#
# One thing is stubbed: plugin_seat_run_as, the privilege drop into a seat. The
# queue, the worker, the locks, the walk and the list all run for real against a
# temp store and temp homes.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
for f in lib/error_codes lib/output header lib/agent_setup lib/plugin_seats cmd_plugin; do
  # shellcheck source=/dev/null
  source "src/$f.sh"
done
set +e -o pipefail
require_root() { :; }
_plugin_register_registry() { :; }
PASS=0; FAIL=0
t() { if [[ "$2" == "$3" ]]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); printf 'FAIL: %s\n   expected: %s\n   got:      %s\n' "$1" "$2" "$3"; fi; }

TMP="$(mktemp -d)"
K=demo@fx; N=8
registry_read() { jq -n --argjson n "$N" '{agents:([range($n)|{key:"s\(.)",value:{type:"claude"}}]|from_entries)}'; }

reset() {  # a clean store: marketplace fx with plugins demo and two, 8 seats
  export STATE_DIR="$TMP/$1/state" PERSONA_HOME_ROOT="$TMP/$1/home"
  RUNS="$TMP/$1/runs"; mkdir -p "$RUNS"; STUB_SLEEP=0; STUB_FAIL=""
  local i p; for ((i=0;i<N;i++)); do mkdir -p "$PERSONA_HOME_ROOT/agent-s$i"; done
  _plugin_ensure_store
  local m; m="$(_plugin_mkt_dir)/fx"; mkdir -p "$m/.claude-plugin"
  for p in demo two; do
    mkdir -p "$m/plugins/$p/.claude-plugin" "$m/plugins/$p/skills/$p"
    echo x > "$m/plugins/$p/skills/$p/SKILL.md"
    jq -n --arg p "$p" '{name:$p,version:"1.0.0",description:"d",author:{name:"a"},
      fivedive:{contract:"1",capabilities:["skill"],trust:{publisher:"a",review:"community"}}}' \
      > "$m/plugins/$p/.claude-plugin/plugin.json"
  done
  jq -n '{name:"fx",owner:{name:"a"},plugins:[{name:"demo",source:"./plugins/demo"},{name:"two",source:"./plugins/two"}]}' > "$m/.claude-plugin/marketplace.json"
  jq -n '{fx:{source:"https://example.invalid/fx.git",kind:"git",ref:"",added_at:"t"}}' > "$(_plugin_mkt_json)"
}
plugin_seat_run_as() {  # writes what `claude plugin install|uninstall` leaves
  local user="$1" v PLUGIN="" MARKETPLACE="" f body; shift
  for v in "$@"; do case "$v" in PLUGIN=*|MARKETPLACE=*) local "$v" ;; esac; done
  body=$(cat)
  : > "$RUNS/now.$BASHPID"; ls "$RUNS"/now.* 2>/dev/null | wc -l >> "$RUNS/peak"
  echo "$user $PLUGIN" >> "$RUNS/log"
  sleep "$STUB_SLEEP"
  if [[ "$user" != "$STUB_FAIL" ]]; then
    f="$PERSONA_HOME_ROOT/$user/.claude/plugins/installed_plugins.json"; mkdir -p "${f%/*}"
    [[ -f "$f" ]] || echo '{"plugins":{}}' > "$f"
    if [[ "$body" == *'plugin uninstall'* ]]; then v=$(jq --arg k "$PLUGIN@$MARKETPLACE" 'del(.plugins[$k])' "$f")
    else v=$(jq --arg k "$PLUGIN@$MARKETPLACE" '.plugins[$k]=[{version:"1.0.0"}]' "$f"); fi
    printf '%s\n' "$v" > "$f"
  fi
  rm -f "$RUNS/now.$BASHPID"
}
carried() { local i n=0; for ((i=0;i<N;i++)); do plugin_seat_registered "s$i" "${1:-demo}" fx && n=$((n+1)); done; echo "$n"; }
state()   { plugin_seat_progress "${2:-$K}" | jq -r ".$1"; }

# A CLI the queue can start. It only records that it was started: each arm then
# runs the worker itself, so "before" and "after" are two readable moments.
systemd-run() { return 1; }
printf '#!/bin/sh\necho "$*" >> "%s/started"\n' "$TMP" > "$TMP/cli"; chmod +x "$TMP/cli"
started() { local i; for i in 1 2 3 4 5 6 7 8 9 10; do [[ -s "$TMP/started" ]] && break; sleep 0.1; done; cat "$TMP/started" 2>/dev/null; }

# ---- A: the answer comes first ----------------------------------------------
reset a; export FIVEDIVE_PLUGIN_SEATS_CLI="$TMP/cli"
out=$(JSON_MODE=1; cmd_plugin_add "$K" --yes 2>/dev/null | tail -n1)
t "A1 the answer is one ok envelope"                 "true"    "$(jq -r .ok <<<"$out")"
t "A2 ...that says how many are still being set up"  "8"       "$(jq -r .data.agents.pending <<<"$out")"
t "A3 ...and no agent was touched before it"         "0"       "$(carried)"
t "A4 a worker was started for them"                 "plugin seats --run" "$(started)"
t "A5 the plugin itself is on, now"                  "true"    "$(jq -r --arg k "$K" '.[$k].enabled' "$(_plugin_installed_json)")"
t "A6 the list shows it is still going" "working" "$( (JSON_MODE=1; cmd_plugin_list) | jq -r --arg k "$K" '.data[$k].agents.state')"
cmd_plugin_seats --run 2>/dev/null
t "A7 the worker sets every agent up"                "8"       "$(carried)"
t "A8 ...and the list says finished"                 "done 8 0" "$(state state) $(state ok) $(state pending)"
prose=$( (JSON_MODE=0; cmd_plugin_list) ); t "A9 the plain list carries the count" "1" "$(grep -c '8/8' <<<"$prose")"
cmd_plugin_seats "$K" --wait --timeout=5 >/dev/null 2>&1; t "A10 seats --wait is 0 when all are set up" "0" "$?"

# --wait and the nightly's switch: the end comes before the answer.
reset a2; out=$(JSON_MODE=1; cmd_plugin_add "$K" --yes --wait 2>/dev/null | tail -n1)
t "A11 --wait answers with every agent done"  "done 8" "$(jq -r '"\(.data.agents.state) \(.data.agents.ok)"' <<<"$out")"
t "A12 the nightly pass turns waiting on"     "1" "$(declare -f cmd_plugin_auto_upgrade | grep -c 'FIVEDIVE_PLUGIN_SEATS_WAIT=1')"
t "A13 so does install.sh"                    "1" "$(grep -c '^export FIVEDIVE_PLUGIN_SEATS_WAIT=1$' install.sh)"

# enable: an agent created while it was off gets it
cmd_plugin_disable "$K" >/dev/null 2>&1; rm -rf "$PERSONA_HOME_ROOT/agent-s3/.claude"
FIVEDIVE_PLUGIN_SEATS_WAIT=1 cmd_plugin_enable "$K" >/dev/null 2>&1
t "A14 enable sets up the agent that missed it" "8" "$(carried)"

# ---- B: several at once, never more than the limit --------------------------
reset b; STUB_SLEEP=0.3; PLUGIN_SEAT_JOBS=3
cmd_plugin_add "$K" --yes --wait >/dev/null 2>&1
t "B1 three run at once, never four" "3" "$(sort -n "$RUNS/peak" | tail -1)"
t "B2 and all eight are set up"      "8" "$(carried)"
reset b2; STUB_SLEEP=0.1; echo 'MemAvailable: 500000 kB' > "$TMP/low"
PLUGIN_SEAT_MEMINFO="$TMP/low" cmd_plugin_add "$K" --yes --wait >/dev/null 2>&1
t "B3 one at a time while memory is short" "1 8" "$(sort -n "$RUNS/peak" | tail -1) $(carried)"

# ---- C: a restart half-way --------------------------------------------------
reset c; cmd_plugin_add "$K" --yes >/dev/null 2>&1
d="$(_plugin_seat_q_dir)/$K"; mv "$d/request" "$d/running"; echo 1 > "$d/running"
printf 'ok\t\n' > "$d/status/s0"; printf 'running\t\n' > "$d/status/s1"
t "C1 a cut-off walk still reads as unfinished" "working 7" "$(state state) $(state pending)"
: > "$TMP/started"; plugin_seat_resume; t "C2 the tick starts a worker for it" "plugin seats --run" "$(started)"
plugin_seat_drain 2>/dev/null
t "C3 it finishes the ones that were left"      "7" "$(carried)"
t "C4 ...without redoing the finished one"      "0" "$(grep -c 'agent-s0 ' "$RUNS/log")"
t "C5 ...and nothing is owed any more"          "done no" "$(state state) $(_plugin_seat_owed && echo yes || echo no)"
: > "$TMP/started"; plugin_seat_resume; sleep 0.3
t "C6 a quiet box starts nothing"               "" "$(cat "$TMP/started")"
# killed every time: it stops trying and names them
cmd_plugin_add "$K" --yes >/dev/null 2>&1; rm -rf "$PERSONA_HOME_ROOT"/agent-s*/.claude
mv "$d/request" "$d/running"; echo 3 > "$d/running"; rm -rf "$d/status"; plugin_seat_drain 2>/dev/null
t "C7 stopped three times: reported, not retried for ever" "done 8" "$(state state) $(state failed)"
# cut off between the copy and the list
reset c2; mkdir -p "$(_plugin_cache_dir)/fx/demo"; cp -a "$(_plugin_mkt_dir)/fx/plugins/demo" "$(_plugin_cache_dir)/fx/demo/1.0.0"
cmd_plugin_add "$K" --yes --wait >/dev/null 2>&1
t "C8 an add cut off before the list was written is finished by the next add" "true 8" \
  "$(jq -r --arg k "$K" '.[$k].enabled' "$(_plugin_installed_json)") $(carried)"

# ---- D: one agent fails -----------------------------------------------------
reset d; STUB_FAIL=agent-s4
out=$( (JSON_MODE=1; cmd_plugin_add "$K" --yes --wait 2>/dev/null | tail -n1) )
t "D1 the others are set up, the one is named" "7 1 s4" "$(jq -r '.data.agents|"\(.ok) \(.failed) \(.failures[0].agent)"' <<<"$out")"
t "D2 ...with its reason"  "1" "$(jq -r '.data.agents.failures[0].reason' <<<"$out" | grep -c 'NOT registered')"
cmd_plugin_seats "$K" --wait >/dev/null 2>&1; t "D3 seats --wait is not 0" "$E_GENERIC" "$?"
t "D4 the list still reads" "true" "$( (JSON_MODE=1; cmd_plugin_list) | jq -r .ok)"
STUB_FAIL=""; cmd_plugin_add "$K" --yes --wait >/dev/null 2>&1
t "D5 adding it again repairs the one" "8 0" "$(state ok) $(state failed)"

# ---- E: two adds at the same moment, and a remove during the set-up ---------
reset e; STUB_SLEEP=0.05
( cmd_plugin_add demo@fx --yes --wait >/dev/null 2>&1 ) & ( cmd_plugin_add two@fx --yes --wait >/dev/null 2>&1 ) & wait
t "E1 both are in the list"          "demo@fx two@fx" "$(jq -r 'keys|join(" ")' "$(_plugin_installed_json)")"
t "E2 every agent has both"          "8 8" "$(carried demo) $(carried two)"
writes() { local i; for ((i=0;i<12;i++)); do ( _plugin_installed_update --arg k "p$i" '.[$k]={}' ) & done; wait; jq '[keys[]|select(startswith("p"))]|length' "$(_plugin_installed_json)"; }
t "E3 twelve writers at once all land" "12" "$(writes)"
m=$(echo '_plugin_lock() { :; }'; declare -f _plugin_installed_update | sed 's/if (( rc == 0 )) && jq "$@" "$f" > "$tmp"/if jq "$@" "$f" > "$tmp" \&\& sleep 0.2/')
jq 'with_entries(select(.key|startswith("p")|not))' "$(_plugin_installed_json)" > "$TMP/j"; cp "$TMP/j" "$(_plugin_installed_json)"
t "E4 MUTANT without the lock, writes are lost (E3 can fail)" "lost" "$(eval "$m"; n=$(writes); (( n < 12 )) && echo lost || echo "$n")"

reset e2; STUB_SLEEP=0.3; PLUGIN_SEAT_JOBS=2
cmd_plugin_add "$K" --yes >/dev/null 2>&1; ( plugin_seat_drain 2>/dev/null ) & sleep 0.5
t "E5 a second worker is not started over a live one" "live" "$(_plugin_seat_worker_live && echo live || echo no)"
cmd_plugin_remove "$K" >/dev/null 2>&1; wait
t "E6 removed during the set-up: no agent keeps it" "0" "$(carried)"
t "E7 ...and nothing is left in the queue" "no" "$([[ -e "$(_plugin_seat_q_dir)/$K" ]] && echo yes || echo no)"

# ---- F: a marketplace copy cut off half-way in an agent's home --------------
script=$(declare -f plugin_seat_register_claude)
t "F1 the clone is moved in whole" "1" "$(grep -c 'mv -T "$MKT_DIR".5dive-new "$MKT_DIR"' <<<"$script")"

echo "plugin_seat_queue_unit: $PASS passed, $FAIL failed"
(( FAIL == 0 ))
