#!/usr/bin/env bash
# DIVE-10659 unit: a Codex seat on your own AI or the included AI sets its old
# ChatGPT sign-in aside, gets it back when it returns to ChatGPT, and `agent
# info` / `agent list` grade the route it runs on, not that old file.
#
# Found on a real box (DIVE-10656 arm B): a seat with model_provider
# "fivedive-custom" and a stale ChatGPT ~/.codex/auth.json answered from
# openrouter.ai, but Codex still called chatgpt.com every turn and every
# /compact (401 + failed refresh), and `agent info` said "auth: ok ...
# refreshable". Codex makes no ChatGPT call without that file, so the start
# moves it aside (never deletes it).
#
# Runs the real blocks cut out of bin/5dive-agent-start (the parked-login
# helpers, the codex seed block, the after-route step), the real
# agent_auth_health and the real embedded agent-list shaper. sudo is stubbed to
# fail. Pure, no root, no network:
#   bash tests/dive10659_codex_park_login_unit.sh
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
START=bin/5dive-agent-start
TMP="$(mktemp -d /tmp/dive10659-unit.XXXXXX)"

fail=0
check() { if [[ "$2" == "$3" ]]; then echo "ok: $1"; else echo "FAIL: $1 (want=$3 got=$2)"; fail=1; fi; }

mkdir -p "$TMP/bin"
printf '#!/bin/sh\nexit 1\n' > "$TMP/bin/sudo"; chmod +x "$TMP/bin/sudo"

extract_fn() { # <name>
  awk -v m="$1() {" 'substr($0,1,length(m))==m { on=1 } on { print } on && $0 == "}" { exit }' "$START"
}
HELPER=""
for _fn in cred_seed_breadcrumb_path cred_seed_breadcrumb_write cred_seed_failed cred_seed_ok cred_src_readable cred_seed_why; do
  _def="$(extract_fn "$_fn")"
  [[ -n "$_def" ]] || { echo "FAIL: could not extract $_fn from $START"; exit 1; }
  HELPER+="$_def"$'\n'
done
PARK="$(awk '/^# >>> codex parked login \(DIVE-10659\) >>>$/ { on=1 } on { print } /^# <<< codex parked login \(DIVE-10659\) <<<$/ { exit }' "$START")"
grep -q '^codex_restore_login() ' <<<"$PARK" \
  || { echo "FAIL: could not cut the parked-login block out of $START"; exit 1; }
SEED="$(awk '$0 == "if [[ \"$TYPE\" == \"codex\" ]]; then" { on=1 }
             on { print }
             on && $0 == "  unset _CODEX_SEED_FAILED" { exit }' "$START")"
grep -q 'codex_restore_login' <<<"$SEED" \
  || { echo "FAIL: the codex seed block no longer restores a parked login"; exit 1; }
SEED+=$'\nfi'
AFTER="$(awk '/^# DIVE-10659: the route is now written/ { on=1 } on { print } on && $0 == "fi" { n++; if (n == 2) exit }' "$START")"
grep -q 'codex_park_login "\$HOME/.codex"' <<<"$AFTER" \
  || { echo "FAIL: could not cut the after-route park step out of $START"; exit 1; }
# It must run after the route is written into config.toml, or a seat moved onto
# your own AI keeps its old sign-in for one more start.
_l_route=$(grep -n '^\[\[ "\$TYPE" == hermes \]\] || custom_ai_apply "\$TYPE"$' "$START" | cut -d: -f1)
_l_park=$(grep -n '^# DIVE-10659: the route is now written' "$START" | cut -d: -f1)
check "the park step runs after the route is written" "$(( ${_l_park:-0} > ${_l_route:-999999} ))" 1

# start <home> <profile-dir> <env...> — one codex start: seed, then the route
# step. The route itself is whatever config.toml the case wrote.
start() {
  local home="$1" prof="$2"; shift 2
  env -i PATH="$TMP/bin:$PATH" TYPE=codex HOME="$home" PROFILE_STATE_DIR="$prof" "$@" \
    bash -c "set -euo pipefail
$HELPER
$PARK
$SEED
$AFTER" >"$TMP/last.log" 2>&1
}
chatgpt() { # <account-id> <last-refresh> -> a ChatGPT login
  printf '{"auth_mode":"chatgpt","tokens":{"id_token":"x","access_token":"y","refresh_token":"r-%s-%s","account_id":"%s"},"last_refresh":"%s"}\n' "$1" "$2" "$1" "$2"
}
APIKEY='{"auth_mode":"apikey","OPENAI_API_KEY":"sk-test"}'
seat() { # <name> <route|-> -> a fresh seat home with its old ChatGPT login
  local h="$TMP/home-$1"; mkdir -p "$h/.codex"
  if [[ "$2" != - ]]; then
    printf 'model_provider = "%s"\nmodel = "m"\n\n[model_providers.%s]\nname = "x"\n' "$2" "$2" > "$h/.codex/config.toml"
  else
    printf 'model = "gpt-5"\n' > "$h/.codex/config.toml"
  fi
  chatgpt acctA 2026-12-01T00:00:00Z > "$h/.codex/auth.json"
  printf '%s' "$h"
}
off_route() { printf 'model = "gpt-5"\n' > "$1/.codex/config.toml"; }
sum() { [[ -e "$1" ]] && cksum < "$1" || echo absent; }
EMPTY="$TMP/profile-empty"; mkdir -p "$EMPTY"

# --- the reported case: your own AI with a stale ChatGPT login --------------
H=$(seat custom fivedive-custom); OLD=$(sum "$H/.codex/auth.json")
start "$H" "$EMPTY" FIVEDIVE_CUSTOM_HARNESS=codex FIVEDIVE_CUSTOM_BASE_URL=https://openrouter.ai/api/v1
check "own AI: the start leaves no auth.json for Codex to call chatgpt.com with" "$(sum "$H/.codex/auth.json")" absent
check "own AI: the old login is set aside byte for byte, not deleted" "$(sum "$H/.codex/auth.json.5dive-parked")" "$OLD"
start "$H" "$EMPTY" FIVEDIVE_CUSTOM_HARNESS=codex FIVEDIVE_CUSTOM_BASE_URL=https://openrouter.ai/api/v1
check "own AI: a second start changes nothing" "$(sum "$H/.codex/auth.json")|$(sum "$H/.codex/auth.json.5dive-parked")" "absent|$OLD"

H=$(seat included fivedive-included); OLD=$(sum "$H/.codex/auth.json")
start "$H" "$EMPTY" FIVEDIVE_CODEX_PROVIDER=openrouter FIVEDIVE_CODEX_BASE_URL=https://openrouter.ai/api/v1
check "included AI: same" "$(sum "$H/.codex/auth.json")|$(sum "$H/.codex/auth.json.5dive-parked")" "absent|$OLD"

# CONTROL: a ChatGPT seat keeps its login.
H=$(seat chatgpt -); OLD=$(sum "$H/.codex/auth.json")
start "$H" "$EMPTY"
check "CONTROL: a seat on ChatGPT keeps its auth.json" "$(sum "$H/.codex/auth.json")|$(sum "$H/.codex/auth.json.5dive-parked")" "$OLD|absent"
# CONTROL: an owner's own model_provider that is not one of ours is left alone.
H=$(seat ownprov ollama); OLD=$(sum "$H/.codex/auth.json")
start "$H" "$EMPTY"
check "CONTROL: a provider 5dive did not write keeps its auth.json" "$(sum "$H/.codex/auth.json")" "$OLD"

# --- switching back: the old login comes back -----------------------------
# The account holds the same ChatGPT account, older than the seat's copy.
PROF="$TMP/profile-A"; mkdir -p "$PROF"
chatgpt acctA 2026-11-01T00:00:00Z > "$PROF/auth.json"; touch -d '-2 days' "$PROF/auth.json"
H=$(seat back fivedive-custom); OLD=$(sum "$H/.codex/auth.json")
start "$H" "$PROF" FIVEDIVE_CUSTOM_HARNESS=codex FIVEDIVE_CUSTOM_BASE_URL=https://openrouter.ai/api/v1
off_route "$H"
start "$H" "$PROF"
check "back on ChatGPT: the seat's own login is restored" "$(sum "$H/.codex/auth.json")|$(sum "$H/.codex/auth.json.5dive-parked")" "$OLD|absent"

# The account's copy is newer (another seat refreshed it): the seed takes it.
PROF="$TMP/profile-A-new"; mkdir -p "$PROF"
chatgpt acctA 2026-12-10T00:00:00Z > "$PROF/auth.json"; touch -d '+1 min' "$PROF/auth.json"
H=$(seat backnew fivedive-custom)
start "$H" "$PROF" FIVEDIVE_CUSTOM_HARNESS=codex FIVEDIVE_CUSTOM_BASE_URL=https://openrouter.ai/api/v1
off_route "$H"
start "$H" "$PROF"
check "back on ChatGPT, account copy newer: the account's live login wins" "$(sum "$H/.codex/auth.json")|$(sum "$H/.codex/auth.json.5dive-parked")" "$(sum "$PROF/auth.json")|absent"

# Moved to ANOTHER ChatGPT account: the old one is never put back.
PROF="$TMP/profile-B"; mkdir -p "$PROF"
chatgpt acctB 2026-11-01T00:00:00Z > "$PROF/auth.json"; touch -d '-2 days' "$PROF/auth.json"
H=$(seat other fivedive-custom); OLD=$(sum "$H/.codex/auth.json")
start "$H" "$EMPTY" FIVEDIVE_CUSTOM_HARNESS=codex FIVEDIVE_CUSTOM_BASE_URL=https://openrouter.ai/api/v1
off_route "$H"
start "$H" "$PROF"
check "another ChatGPT account: the seat runs on it, the old login stays aside" "$(sum "$H/.codex/auth.json")|$(sum "$H/.codex/auth.json.5dive-parked")" "$(sum "$PROF/auth.json")|$OLD"

# Moved to an OpenAI key account: the key is the seat's sign-in.
PROF="$TMP/profile-key"; mkdir -p "$PROF"; printf '%s\n' "$APIKEY" > "$PROF/auth.json"; touch -d '-2 days' "$PROF/auth.json"
H=$(seat key fivedive-custom); OLD=$(sum "$H/.codex/auth.json")
start "$H" "$EMPTY" FIVEDIVE_CUSTOM_HARNESS=codex FIVEDIVE_CUSTOM_BASE_URL=https://openrouter.ai/api/v1
off_route "$H"
start "$H" "$PROF"
check "OpenAI key account: the key wins, the old login stays aside" "$(sum "$H/.codex/auth.json")|$(sum "$H/.codex/auth.json.5dive-parked")" "$(sum "$PROF/auth.json")|$OLD"

# No login on the account at all (the after-route step restores it).
H=$(seat bare fivedive-included); OLD=$(sum "$H/.codex/auth.json")
start "$H" "$EMPTY" FIVEDIVE_CODEX_PROVIDER=openrouter FIVEDIVE_CODEX_BASE_URL=https://openrouter.ai/api/v1
off_route "$H"
start "$H" "$EMPTY"
check "no login on the account: the seat's own comes back" "$(sum "$H/.codex/auth.json")" "$OLD"

# --- a file that is not a ChatGPT login never replaces one set aside ------
H=$(seat stray fivedive-custom); OLD=$(sum "$H/.codex/auth.json")
start "$H" "$EMPTY" FIVEDIVE_CUSTOM_HARNESS=codex FIVEDIVE_CUSTOM_BASE_URL=https://openrouter.ai/api/v1
printf '%s\n' "$APIKEY" > "$H/.codex/auth.json"   # Codex wrote one from a stray OPENAI_API_KEY
start "$H" "$EMPTY" FIVEDIVE_CUSTOM_HARNESS=codex FIVEDIVE_CUSTOM_BASE_URL=https://openrouter.ai/api/v1
check "stray key file: moved aside on its own, the ChatGPT login kept" \
  "$(sum "$H/.codex/auth.json")|$(sum "$H/.codex/auth.json.5dive-parked")|$(jq -r .auth_mode "$H/.codex/auth.json.5dive-parked.other" 2>/dev/null)" "absent|$OLD|apikey"

# --- the route reader ------------------------------------------------------
eval "$PARK"
printf '# c\nmodel_provider = "fivedive-custom" # yours\n[profiles.x]\nmodel_provider = "openai"\n' > "$TMP/c1.toml"
check "route: a trailing comment is not part of the id" "$(codex_route_provider "$TMP/c1.toml")" fivedive-custom
printf 'model = "gpt-5"\n[profiles.x]\nmodel_provider = "fivedive-custom"\n' > "$TMP/c2.toml"
check "route: a model_provider inside a table is not the seat's" "$(codex_route_provider "$TMP/c2.toml")" ""
check "route: no config.toml reads as no route" "$(codex_route_provider "$TMP/absent.toml")" ""

# --- agent info: the route's sign-in, not the old file ----------------------
(
  SRC=src
  for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh lib/agent_setup.sh lib/state.sh; do
    # shellcheck source=/dev/null
    source "$SRC/$f"
  done
  AUTH_PROFILES_DIR="$TMP/auth-profiles"; CONNECTORS_DIR="$TMP/connectors"; mkdir -p "$CONNECTORS_DIR" "$AUTH_PROFILES_DIR"
  AGENT_HOME_ROOT="$TMP/home-root"
  declare -A TYPE_AUTH=([codex]="$TMP/home/claude/.codex/auth.json")
  declare -A TYPE_API_FILE=([codex]="openai.env")
  is_known_type() { [[ "$1" == codex ]]; }
  # shellcheck source=/dev/null
  source "$SRC/cmd_auth.sh"
  sudo() { return 1; }
  seat_turn_trouble() { return 1; }
  seat_started_epoch() { echo 0; }
  # A long-expired ChatGPT login with a refresh token: the reported "ok ... refreshable".
  stale='{"auth_mode":"chatgpt","tokens":{"id_token":"e30.eyJleHAiOjEwMDAwMDAwMDB9.x","refresh_token":"r","account_id":"a"}}'
  for n in own inc gpt; do mkdir -p "$AGENT_HOME_ROOT/agent-$n/.codex"; printf '%s\n' "$stale" > "$AGENT_HOME_ROOT/agent-$n/.codex/auth.json"; done
  printf 'model_provider = "fivedive-custom"\n' > "$AGENT_HOME_ROOT/agent-own/.codex/config.toml"
  printf 'model_provider = "fivedive-included"\n' > "$AGENT_HOME_ROOT/agent-inc/.codex/config.toml"
  printf 'model = "gpt-5"\n' > "$AGENT_HOME_ROOT/agent-gpt/.codex/config.toml"
  check "info: own AI seat graded on its route, not the stale ChatGPT file" "$(agent_auth_health codex custom own)" "ok|-|false"
  check "info: included AI seat likewise" "$(agent_auth_health codex inc inc)" "ok|-|false"
  check "CONTROL info: a ChatGPT seat is still graded from its file" "$(agent_auth_health codex p gpt)" "ok|1000000000|true"
  rm -f "$AGENT_HOME_ROOT/agent-own/.codex/auth.json"
  check "info: own AI seat with the login set aside is not 'signed out'" "$(agent_auth_health codex custom own)" "ok|-|false"
  exit "$fail"
) || fail=1

# --- agent list (the embedded shaper production runs) ----------------------
PY="$TMP/snapshot.py"
awk '/^# __5DIVE_AGENT_LIST_PY_BEGIN__$/ { e=1; next } /^# __5DIVE_AGENT_LIST_PY_END__$/ { exit } e { print }' src/cmd_agent.sh > "$PY"
L="$TMP/list"; mkdir -p "$L/home/agent-own/.codex" "$L/home/agent-gpt/.codex" "$L/profiles/custom/codex" "$L/connectors" "$L/sudoers"
printf 'model_provider = "fivedive-custom"\nmodel = "m"\n' > "$L/home/agent-own/.codex/config.toml"
printf 'model = "gpt-5"\n' > "$L/home/agent-gpt/.codex/config.toml"
printf '{"agents":{"own":{"type":"codex","authProfile":"custom","channels":"none","workdir":"/w","isolation":"sandboxed","heartbeat":{"enabled":false}},"gpt":{"type":"codex","authProfile":"custom","channels":"none","workdir":"/w","isolation":"sandboxed","heartbeat":{"enabled":false}}}}\n' > "$L/agents.json"
OUT=$(python3 "$PY" "$L/agents.json" "$L/profiles" "$L/connectors" "$L/home" "$L/sudoers" /default 2>"$TMP/py.err")
check "list: own AI seat on an account with no ChatGPT login reads ok" \
  "$(jq -r '.[] | select(.name=="own") | .health.auth.state' <<<"$OUT" 2>/dev/null)" ok
check "CONTROL list: the same account on a ChatGPT seat still reads signed out" \
  "$(jq -r '.[] | select(.name=="gpt") | .health.auth.state' <<<"$OUT" 2>/dev/null)" needs_login

printf 'dive10659_codex_park_login_unit: %s\n' "$( (( fail == 0 )) && echo PASSED || echo FAILED )"
exit "$fail"
