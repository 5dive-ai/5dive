#!/usr/bin/env bash
# DIVE-10825 unit: Antigravity Google plan quota (5h / weekly) in account usage,
# quota wall, and limit alerts.
#
# Pure, no root, no network:
#   bash tests/antigravity_quota_unit.sh
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
cd "$(dirname "$0")/.."
TMP="$(mktemp -d "${TMPDIR:-/tmp}/antigravity-quota-unit.XXXXXX")"
trap 'rc=$?; rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT

PASS=0; FAIL=0
ok_()  { PASS=$((PASS+1)); printf 'ok   %s\n' "$1"; }
bad_() { FAIL=$((FAIL+1)); printf 'FAIL %s — %s\n' "$1" "${2:-}"; }

SRC=src
# shellcheck disable=SC1090
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/state.sh lib/registry.sh lib/quota_wall.sh lib/antigravity_quota.sh \
         lib/pace.sh lib/box_token.sh lib/limit_alerts.sh cmd_account.sh; do
  source "$SRC/$f"
done

STATE_DIR="$TMP/state"
REGISTRY="$STATE_DIR/agents.json"
AUTH_PROFILES_DIR="$STATE_DIR/auth-profiles"
QUOTA_SNAPSHOT_FILE="$STATE_DIR/account-usage.json"
ANTIGRAVITY_QUOTA_CACHE_DIR="$STATE_DIR/antigravity-quota"
LIMIT_ALERTS_FILE="$STATE_DIR/limit-alerts.json"
mkdir -p "$STATE_DIR" "$AUTH_PROFILES_DIR/agy-test/antigravity/.gemini/antigravity-cli" \
         "$TMP/home/agent-neon/.gemini/antigravity-cli" \
         "$TMP/home/agent-opus/.gemini/antigravity-cli"
: >"$AUTH_PROFILES_DIR/agy-test/combined.env"

usage_agent_home() { printf '%s/home/agent-%s\n' "$TMP" "$1"; }
account_usage_burn_json() { printf '{}'; }

NOW=1797477000
R5_ISO="2026-12-17T08:07:13Z"
R5_EP=$(date -u -d "$R5_ISO" +%s)
R7_ISO="2026-12-23T15:03:34.123456Z"
R7_EP=$(date -u -d "2026-12-23T15:03:34Z" +%s)
R3P7_ISO="2026-12-23T15:02:50Z"
R3P7_EP=$(date -u -d "$R3P7_ISO" +%s)

PAYLOAD_HEALTHY=$(jq -cn --arg r5 "$R5_ISO" --arg r7 "$R7_ISO" --arg r3p7 "$R3P7_ISO" '{
  status: "SUCCESS",
  command: {
    name: "usage",
    data: {
      groups: [
        {
          name: "Gemini Models",
          buckets: [
            { id: "gemini-weekly", window: "weekly", remaining_fraction: 0.932569, reset_time: $r7 },
            { id: "gemini-5h",     window: "5h",     remaining_fraction: 0.962511, reset_time: $r5 }
          ]
        },
        {
          name: "Claude and GPT models",
          buckets: [
            { id: "3p-weekly", window: "weekly", remaining_fraction: 0.80, reset_time: $r3p7 },
            { id: "3p-5h",     window: "5h",     remaining_fraction: 1 }
          ]
        }
      ]
    }
  }
}')

PAYLOAD_WALL=$(jq -cn --arg r5 "$R5_ISO" --arg r7 "$R7_ISO" '{
  status: "SUCCESS",
  command: {
    name: "usage",
    data: {
      groups: [
        {
          name: "Gemini Models",
          buckets: [
            { id: "gemini-weekly", window: "weekly", remaining_fraction: 0.50, reset_time: $r7 },
            { id: "gemini-5h",     window: "5h",     remaining_fraction: 0.0,  reset_time: $r5 }
          ]
        }
      ]
    }
  }
}')

# ── Q1: pure parse for Gemini Models (default) ────────────────────────────────
got=$(antigravity_quota_parse "$NOW" "gemini-4-neon" <<<"$PAYLOAD_HEALTHY")
want="{\"asOf\":${NOW},\"source\":\"antigravity-usage\",\"fiveHourPct\":4,\"fiveResetsAt\":${R5_EP},\"sevenDayPct\":7,\"sevenResetsAt\":${R7_EP}}"
if [[ "$got" == "$want" ]]; then
  ok_ "Q1 parse: Gemini Models remaining_fraction -> used pct (4%/7%) + epoch resets, asOf first"
else
  bad_ Q1 "want=$want got=$got"
fi

# ── Q2: model routing to 3p (Claude/GPT) group + untouched 5h bucket ─────────
got3p=$(antigravity_quota_parse "$NOW" "claude-opus-5-6" <<<"$PAYLOAD_HEALTHY")
want3p="{\"asOf\":${NOW},\"source\":\"antigravity-usage\",\"fiveHourPct\":0,\"fiveResetsAt\":null,\"sevenDayPct\":20,\"sevenResetsAt\":${R3P7_EP}}"
if [[ "$got3p" == "$want3p" ]]; then
  ok_ "Q2 parse: 3p model picks Claude/GPT group, remaining_fraction=1 -> 0% used + null reset"
else
  bad_ Q2 "want=$want3p got=$got3p"
fi

# ── Q3: exhausted bucket (0.0 remaining -> 100% used) + clamping ─────────────
gotw=$(antigravity_quota_parse "$NOW" "" <<<"$PAYLOAD_WALL")
if [[ "$(jq -r '[.fiveHourPct,.sevenDayPct]|join("/")' <<<"$gotw")" == "100/50" ]]; then
  ok_ "Q3 parse: remaining_fraction 0.0 -> 100% used (wall)"
else
  bad_ Q3 "got=$gotw"
fi
got_clamp=$(antigravity_quota_parse "$NOW" "" <<<'{"status":"SUCCESS","command":{"data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":-0.2},{"id":"gemini-weekly","window":"weekly","remaining_fraction":1.4}]}]}}}')
if [[ "$(jq -r '[.fiveHourPct,.sevenDayPct]|join("/")' <<<"$got_clamp")" == "100/0" ]]; then
  ok_ "Q3b parse: out-of-range fractions clamp to [0, 100]"
else
  bad_ Q3b "got=$got_clamp"
fi

# ── Q4: failed / non-SUCCESS / malformed payloads emit nothing ───────────────
e1=$(antigravity_quota_parse "$NOW" "" <<<'{"status":"ERROR","command":{"data":{"groups":[]}}}')
e2=$(antigravity_quota_parse "$NOW" "" <<<'not json')
e3=$(antigravity_quota_parse "$NOW" "" <<<'{"status":"SUCCESS","command":{"data":{"groups":[{"name":"Gemini Models","buckets":[]}]}}}')
if [[ -z "$e1" && -z "$e2" && -z "$e3" ]]; then
  ok_ "Q4 parse: error/malformed/empty payloads emit nothing (never fabricate 0%)"
else
  bad_ Q4 "e1=$e1 e2=$e2 e3=$e3"
fi

# ── Q5: per-seat cache TTL, reset-bypass, binding-switch bypass, fail honesty ─
FETCH_COUNT_FILE="$TMP/fetch-count"
FETCH_MODE_FILE="$TMP/fetch-mode"
echo 0 >"$FETCH_COUNT_FILE"
echo healthy >"$FETCH_MODE_FILE"
BIND_SINCE=0
account_binding_since() { printf '%s\n' "$BIND_SINCE"; }
fake_agy_fetch() {
  local n mode
  n=$(( $(cat "$FETCH_COUNT_FILE") + 1 ))
  echo "$n" >"$FETCH_COUNT_FILE"
  mode=$(cat "$FETCH_MODE_FILE")
  case "$mode" in
    healthy) printf '%s\n' "$PAYLOAD_HEALTHY" ;;
    wall)    printf '%s\n' "$PAYLOAD_WALL" ;;
    fail)    return 1 ;;
  esac
}
ANTIGRAVITY_QUOTA_CMD=fake_agy_fetch
ANTIGRAVITY_QUOTA_CACHE_TTL=180

r1=$(antigravity_quota_read_seat neon "$TMP/home/agent-neon" "$NOW")
r2=$(antigravity_quota_read_seat neon "$TMP/home/agent-neon" "$(( NOW + 60 ))")
c_hit=$(cat "$FETCH_COUNT_FILE")
if [[ "$c_hit" == "1" && "$r1" == "$r2" && "$(jq -r '.fiveHourPct' <<<"$r2")" == "4" ]]; then
  ok_ "Q5a cache: hit within TTL returns cached reading without re-invoking agy (fetches=1)"
else
  bad_ Q5a "fetches=$c_hit r1=$r1 r2=$r2"
fi

r3=$(antigravity_quota_read_seat neon "$TMP/home/agent-neon" "$(( NOW + 200 ))")
c_ttl=$(cat "$FETCH_COUNT_FILE")
if [[ "$c_ttl" == "2" && "$(jq -r '.asOf' <<<"$r3")" == "$(( NOW + 200 ))" ]]; then
  ok_ "Q5b cache: expires past TTL and refreshes (fetches=2)"
else
  bad_ Q5b "fetches=$c_ttl r3=$r3"
fi

# Advance now past fiveResetsAt (even if cache TTL were huge) -> must bypass cache.
ANTIGRAVITY_QUOTA_CACHE_TTL=999999
r4=$(antigravity_quota_read_seat neon "$TMP/home/agent-neon" "$(( R5_EP + 5 ))")
c_rst=$(cat "$FETCH_COUNT_FILE")
if [[ "$c_rst" == "3" && "$(jq -r '.asOf' <<<"$r4")" == "$(( R5_EP + 5 ))" ]]; then
  ok_ "Q5c cache: bypasses cache when cached window reset has passed (fetches=3)"
else
  bad_ Q5c "fetches=$c_rst r4=$r4"
fi

# Seat switched to a new account after cached asOf -> must bypass cache.
BIND_SINCE=$(( R5_EP + 10 ))
r5=$(antigravity_quota_read_seat neon "$TMP/home/agent-neon" "$(( R5_EP + 15 ))")
c_bind=$(cat "$FETCH_COUNT_FILE")
if [[ "$c_bind" == "4" && "$(jq -r '.asOf' <<<"$r5")" == "$(( R5_EP + 15 ))" ]]; then
  ok_ "Q5d cache: bypasses cache after seat re-binding (fetches=4)"
else
  bad_ Q5d "fetches=$c_bind r5=$r5"
fi

# Failed live fetch past TTL emits nothing (never re-stamps stale reading with now).
ANTIGRAVITY_QUOTA_CACHE_TTL=180
echo fail >"$FETCH_MODE_FILE"
r_fail=$(antigravity_quota_read_seat neon "$TMP/home/agent-neon" "$(( R5_EP + 400 ))")
if [[ -z "$r_fail" ]]; then
  ok_ "Q5e cache: failed refresh emits nothing (never stamps stale cache with now)"
else
  bad_ Q5e "r_fail=$r_fail"
fi

# ── Q6: usage_read_ratelimits + account_usage_rows + quota_wall_account ──────
rm -rf "$ANTIGRAVITY_QUOTA_CACHE_DIR"
BIND_SINCE=0
echo healthy >"$FETCH_MODE_FILE"
jq -cn '{agents:{neon:{type:"antigravity",authProfile:"agy-test"}}}' >"$REGISTRY"
# Use current clock so quota_wall_account's freshness fence passes cleanly.
LIVE_NOW=$(date +%s)
LIVE_R5=$(( LIVE_NOW + 7200 ))
LIVE_R7=$(( LIVE_NOW + 86400 * 3 ))
PAYLOAD_HEALTHY=$(jq -cn --argjson r5 "$LIVE_R5" --argjson r7 "$LIVE_R7" '{
  status: "SUCCESS",
  command: { name: "usage", data: { groups: [{
    name: "Gemini Models",
    buckets: [
      { id: "gemini-5h",     window: "5h",     remaining_fraction: 0.96, reset_time: $r5 },
      { id: "gemini-weekly", window: "weekly", remaining_fraction: 0.93, reset_time: $r7 }
    ]
  }]}}
}')
PAYLOAD_WALL=$(jq -cn --argjson r5 "$LIVE_R5" --argjson r7 "$LIVE_R7" '{
  status: "SUCCESS",
  command: { name: "usage", data: { groups: [{
    name: "Gemini Models",
    buckets: [
      { id: "gemini-5h",     window: "5h",     remaining_fraction: 0.0,  reset_time: $r5 },
      { id: "gemini-weekly", window: "weekly", remaining_fraction: 0.50, reset_time: $r7 }
    ]
  }]}}
}')

rows=$(account_usage_rows)
if [[ "$(jq -r '.[0] | [.name, .usage.fiveHour.pct, .usage.sevenDay.pct, .usage.source, .usage.remembered] | map(tostring) | join("|")' <<<"$rows")" == "agy-test|4|7|neon|false" ]]; then
  ok_ "Q6a account_usage_rows: agy-test carries 5h=4%, 7d=7%, source=neon, remembered=false"
else
  bad_ Q6a "rows=$rows"
fi

quota_snapshot_publish "$rows"
wall_ok=$(quota_wall_account agy-test | cut -d$'\037' -f1)
if [[ "$wall_ok" == "clear" ]]; then
  ok_ "Q6b quota_wall_account: healthy agy-test classifies clear (not unmeasured)"
else
  bad_ Q6b "wall_ok=$wall_ok"
fi

# When agy fails after persisting, account_usage_rows falls back to remembered=true.
rm -rf "$ANTIGRAVITY_QUOTA_CACHE_DIR"
echo fail >"$FETCH_MODE_FILE"
rows_rec=$(account_usage_rows)
if [[ "$(jq -r '.[0] | [.usage.fiveHour.pct, .usage.sevenDay.pct, .usage.remembered] | map(tostring) | join("|")' <<<"$rows_rec")" == "4|7|true" ]]; then
  ok_ "Q6c account_usage_rows: transient fetch failure recalls persisted 4%/7% as remembered=true"
else
  bad_ Q6c "rows_rec=$rows_rec"
fi

# ── Q7: limit_alerts_list + limit_alerts_check fire for Antigravity (Gemini) ─
rm -rf "$ANTIGRAVITY_QUOTA_CACHE_DIR"
echo healthy >"$FETCH_MODE_FILE"
LOG="$TMP/la.log"; : >"$LOG"
_la_test_chan()    { return 0; }
_la_test_send()    { printf 'SEND %s\n' "$1" >>"$LOG"; printf 'chat1 42'; }
_la_test_edit()    { printf 'EDIT %s %s %s\n' "$1" "$2" "$3" >>"$LOG"; return 0; }
_la_test_push()    { printf 'PUSH %s %s %s\n' "$1" "$2" "$3" >>"$LOG"; return 0; }
_la_test_waiting() { echo 2; }
_LA_CHANNEL_CMD=_la_test_chan
_LA_SEND_CMD=_la_test_send
_LA_EDIT_CMD=_la_test_edit
_LA_PUSH_CMD=_la_test_push
_LA_WAITING_CMD=_la_test_waiting
# The pass lock lives in cmd_heartbeat.sh (DIVE-11285); take the real one.
_hb_log() { :; }
eval "$(sed -n '/^_hb_gate_renag_lock_take() {/,/^}/p' src/cmd_heartbeat.sh)"
# Keep _LA_ACCOUNTS_CMD=_la_accounts and _LA_READING_CMD=_grader_account_reading_json
# (the real production chain: registry -> account_best_ratelimits -> usage_read_ratelimits -> antigravity_quota_read_seat!)

la_ls=$(limit_alerts_list)
if [[ "$(jq -r '.[0] | [.account, .label, .type, .now.level] | join("|")' <<<"$la_ls")" == "agy-test|Gemini (agy-test)|antigravity|ok" ]]; then
  ok_ "Q7a limit_alerts_list: agy-test resolves as Gemini (agy-test) with level=ok (not unknown)"
else
  bad_ Q7a "la_ls=$la_ls"
fi

limit_alerts_set agy-test waiting=true out=true back=true >/dev/null
rm -rf "$ANTIGRAVITY_QUOTA_CACHE_DIR" "$QUOTA_SNAPSHOT_FILE"
echo wall >"$FETCH_MODE_FILE"
chk_out=$(limit_alerts_check 0)
if [[ "$(jq -r '.fired | map("\(.account):\(.event)") | join(",")' <<<"$chk_out")" == "agy-test:out" ]] \
   && grep -q '^SEND .* paused until .* (Gemini limit)\. 2 tasks are waiting\.$' "$LOG"; then
  ok_ "Q7b limit_alerts_check: fires Gemini (agy-test) 'out' alert when 5h remaining_fraction hits 0"
else
  bad_ Q7b "chk_out=$chk_out log=$(cat "$LOG")"
fi

rm -rf "$ANTIGRAVITY_QUOTA_CACHE_DIR" "$QUOTA_SNAPSHOT_FILE"
echo healthy >"$FETCH_MODE_FILE"
chk_back=$(limit_alerts_check 0)
if [[ "$(jq -r '.fired | map("\(.account):\(.event)") | join(",")' <<<"$chk_back")" == "agy-test:back" ]] \
   && grep -q '^EDIT chat1 42 .* back at work\.$' "$LOG"; then
  ok_ "Q7c limit_alerts_check: edits same message to 'back' when Antigravity quota recovers"
else
  bad_ Q7c "chk_back=$chk_back log=$(cat "$LOG")"
fi

# ── Q8: build.sh manifest + syntax check ─────────────────────────────────────
if grep -qF 'src/lib/antigravity_quota.sh' build.sh && bash -n src/lib/antigravity_quota.sh; then
  ok_ "Q8 build.sh: src/lib/antigravity_quota.sh is registered and passes bash -n"
else
  bad_ Q8 "missing from build.sh or syntax error"
fi

# ── M1: MUTATION / NEGATIVE CONTROL ──────────────────────────────────────────
# Removing the antigravity hook from usage_read_ratelimits must collapse
# agy-test back to usage=null and limit_alerts level=unknown.
_mut_rows=$( (
  unset -f antigravity_quota_read_seat
  rm -rf "$ANTIGRAVITY_QUOTA_CACHE_DIR" "$QUOTA_SNAPSHOT_FILE" "$AUTH_PROFILES_DIR/agy-test/usage.json"
  account_usage_rows
) )
_mut_la=$( (
  unset -f antigravity_quota_read_seat
  rm -rf "$ANTIGRAVITY_QUOTA_CACHE_DIR" "$QUOTA_SNAPSHOT_FILE" "$AUTH_PROFILES_DIR/agy-test/usage.json"
  limit_alerts_list
) )
if [[ "$(jq -r 'length' <<<"$_mut_rows")" == "1" \
   && "$(jq -r '.[0].name' <<<"$_mut_rows")" == "agy-test" \
   && "$(jq -r '.[0].usage' <<<"$_mut_rows")" == "null" \
   && "$(jq -r '.[0].now.level' <<<"$_mut_la")" == "unknown" ]]; then
  ok_ "M1 MUTANT: without antigravity_quota_read_seat, agy-test regresses to usage=null + alerts=unknown"
else
  bad_ M1 "mut_rows=$_mut_rows mut_la=$_mut_la"
fi

echo
printf 'antigravity_quota_unit: %d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
