#!/usr/bin/env bash
# DIVE-10584 — a Codex seat on its OWN AI provider is never paused by an old
# OpenAI quota reading.
#
# Report 3429 (2026-12-13): seat ada-go runs Codex on the customer's own provider
# (config.toml model_provider = "fivedive-custom"). Its real week was 45%; 5dive
# enforced OpenAI's weekly 95% from an OLDER rollout written while the seat ran
# on a ChatGPT login, remembered it in pace-usage.seat-bound.json, and held the
# box (pace-held 12).
#
# Arms, each against one fixture home (custom provider + an older native rollout
# at 95% weekly with a future reset, and a newer custom-provider rollout):
#   A. codex_quota_read / usage_read_ratelimits: no reading for the custom seat.
#   B. `5dive usage` collector: no 5h/7d for it, and planWindow:false.
#   C. pace seat-bound memory: a remembered 95% for that account is DROPPED once
#      a document says planWindow:false; a document that is merely silent keeps
#      it (DIVE-8512 unchanged).
#   D. account_usage_rows: the account's persisted usage.json is forgotten, not
#      recalled.
#   CONTROL: a native ChatGPT-login seat with the same 95% rollout still reads
#   95% everywhere, and a native seat's older rollout is still searched after a
#   refusal (DIVE-7626).
# Pure / fixture-only: no root, no network.  Run: bash tests/codex_own_provider_quota_unit.sh
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
SRC=src
TMP="$(mktemp -d /tmp/codex-own-provider.XXXXXX)"

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }

NOW=$(date +%s)
FUT=$(( NOW + 3*86400 ))
iso() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%S.000Z; }
meta() { printf '{"timestamp":"%s","type":"session_meta","payload":{"id":"x","model_provider":"%s"}}\n' "$(iso "$1")" "$2"; }
tc() {  # <epoch> <5h%> <7d%>
  printf '{"timestamp":"%s","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":10,"cached_input_tokens":0,"output_tokens":1}},"rate_limits":{"limit_id":"codex","primary":{"used_percent":%s,"window_minutes":300,"resets_at":%s},"secondary":{"used_percent":%s,"window_minutes":10080,"resets_at":%s},"plan_type":"plus"}}}\n' \
    "$(iso "$1")" "$2" "$(( $1 + 3600 ))" "$3" "$FUT"
}
tc_none() { printf '{"timestamp":"%s","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":10,"cached_input_tokens":0,"output_tokens":1}},"rate_limits":null}}\n' "$(iso "$1")"; }
refused() { printf '{"timestamp":"%s","type":"event_msg","payload":{"type":"task_complete","error":{"message":"You have hit your usage limit","codex_error_info":"usage_limit_exceeded"}}}\n' "$(iso "$1")"; }

# <name> <provider-or-empty> <newest-provider> <newest-ends-refused:0|1>
mkseat() {
  local h="$TMP/home/$1" d
  d="$h/.codex/sessions/2026/12/13"; mkdir -p "$d"
  if [[ -n "$2" ]]; then
    printf 'model = "deepseek-v4.1-flash"\nmodel_provider = "%s"\n\n[model_providers.%s]\nname = "x"\nbase_url = "https://example.invalid/v1"\n' "$2" "$2" >"$h/.codex/config.toml"
  else
    printf 'model = "gpt-6"\n' >"$h/.codex/config.toml"
  fi
  # older rollout: native OpenAI, weekly 95% with a future reset
  { meta $((NOW-7200)) openai; tc $((NOW-7000)) 81 95; } >"$d/rollout-old.jsonl"
  touch -d "@$((NOW-6900))" "$d/rollout-old.jsonl"
  # newest rollout: the seat's current provider, no OpenAI window in it
  { meta $((NOW-600)) "$3"; tc_none $((NOW-500)); [[ "$4" == 1 ]] && refused $((NOW-400)); } >"$d/rollout-new.jsonl"
}
mkseat custom fivedive-custom fivedive-custom 1
mkseat native "" openai 1
mkseat native_ok "" openai 0
# native_ok's newest rollout carries its own fresh reading too (control for B)
tc $((NOW-300)) 10 95 >>"$TMP/home/native_ok/.codex/sessions/2026/12/13/rollout-new.jsonl"

# ── A. the quota reader and the account-carrier reader ───────────────────────
# shellcheck disable=SC1090
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/agent_setup.sh lib/state.sh lib/audit.sh lib/registry.sh \
         lib/tasks_db.sh lib/actor.sh lib/quota_wall.sh lib/codex_quota.sh \
         cmd_account.sh; do
  # shellcheck source=/dev/null
  source "$SRC/$f"
done
set +e
STATE_DIR="$TMP/state"; mkdir -p "$STATE_DIR"
usage_agent_home() { printf '%s/home/%s\n' "$TMP" "$1"; }

[[ "$(codex_seat_provider "$TMP/home/custom")" == fivedive-custom ]] \
  && ok_t "A0 provider read from the top-level config line, not the [model_providers] table" \
  || bad_t "A0 provider" "$(codex_seat_provider "$TMP/home/custom")"

m=$(codex_quota_read "$TMP/home/custom")
[[ "$(jq -r '.snapshot' <<<"$m")" == null ]] \
  && ok_t "A1 codex_quota_read: a custom-provider seat's refusal never borrows an older OpenAI rollout's reading" \
  || bad_t "A1 stale older reading read" "$m"
m=$(codex_quota_read "$TMP/home/native")
[[ "$(jq -r '.snapshot.secondary.usedPct' <<<"$m")" == 95 && "$(jq -r '.snapshot.olderFile|test("rollout-old")' <<<"$m")" == true ]] \
  && ok_t "A2 CONTROL: a native seat's refusal still reads its older rollout (DIVE-7626)" \
  || bad_t "A2 native older fallback lost" "$m"
rl=$(usage_read_ratelimits custom codex)
[[ -z "$rl" ]] && ok_t "A3 usage_read_ratelimits: nothing for a Codex seat on its own provider (unmeasured)" \
  || bad_t "A3 custom seat produced a reading" "$rl"
rl=$(usage_read_ratelimits native_ok codex)
[[ "$(jq -r '.sevenDayPct' <<<"$rl")" == 95 ]] && ok_t "A4 CONTROL: a native ChatGPT-login seat still reads its 95%" \
  || bad_t "A4 native reading lost" "$rl"

# ── B. the `5dive usage` collector (the pacing floor's seat document) ────────
awk "/python3 (-I )?- <<'PY'/{f=1;next} f&&/^PY$/{exit} f" "$SRC/cmd_usage.sh" >"$TMP/collect.py"
mkdir -p "$TMP/homes"
for s in custom native_ok; do ln -s "$TMP/home/$s" "$TMP/homes/agent-$s"; done
printf '%s\n' '{"agents":{"custom":{"type":"codex","authProfile":"ada-go"},"native_ok":{"type":"codex","authProfile":"codex"}}}' >"$TMP/reg.json"
OUT=$(REGISTRY="$TMP/reg.json" TASK_DB="$TMP/none.db" USAGE_SINCE="$((NOW-86400))" \
      USAGE_HOME_ROOT="$TMP/homes" python3 "$TMP/collect.py" 2>"$TMP/collect.err")
C=$(jq -c '.agents[]|select(.name=="custom")' <<<"$OUT")
N=$(jq -c '.agents[]|select(.name=="native_ok")' <<<"$OUT")
[[ "$(jq -r '[.sevenDayPct,.fiveHourPct,.planWindow]|@csv' <<<"$C")" == ',,false' ]] \
  && ok_t "B1 collector: custom seat has no 5h/7d and says planWindow:false" \
  || bad_t "B1 custom row" "$C $(head -c 300 "$TMP/collect.err")"
[[ "$(jq -r '[.sevenDayPct,.fiveHourPct,(.planWindow|tostring)]|@csv' <<<"$N")" == '95,10,"null"' ]] \
  && ok_t "B2 CONTROL: native seat still reports 95% (newest reading) and no planWindow field" \
  || bad_t "B2 native row" "$N"

# ── C. the seat-bound memory in pace.sh ──────────────────────────────────────
(
  export FIVE_PACE_CACHE_FILE="$TMP/pace-usage.json" FIVE_PACE_SEAT_BOUND_FILE="$TMP/pace-usage.seat-bound.json"
  export BOX_CONFIG="$TMP/box.json"; printf '{}\n' >"$BOX_CONFIG"
  # shellcheck disable=SC1090
  source "$SRC/lib/pace.sh"
  printf '{"ada-go":{"pct":95,"resets":%s,"asOf":%s},"codex":{"pct":95,"resets":%s,"asOf":%s}}' "$FUT" "$((NOW-60))" "$FUT" "$((NOW-60))" >"$FIVE_PACE_SEAT_BOUND_FILE"
  _pace_seat_bound_remember "$NOW" <<<'{"agents":[{"name":"x","account":"other","sevenDayPct":10,"sevenDayResetsAt":'"$FUT"'}]}'
  printf 'silent=%s\n' "$(jq -r '."ada-go".pct' "$FIVE_PACE_SEAT_BOUND_FILE")"
  _pace_seat_bound_remember "$NOW" <<<"$OUT"
  printf 'after=%s codex=%s bound=%s\n' "$(jq -r '."ada-go".pct // "gone"' "$FIVE_PACE_SEAT_BOUND_FILE")" \
    "$(jq -r '.codex.pct' "$FIVE_PACE_SEAT_BOUND_FILE")" "$(_pace_seat_seven_bound ada-go "$NOW")"
) >"$TMP/c.out" 2>&1
grep -q '^silent=95$' "$TMP/c.out" && ok_t "C1 a document silent about the account keeps its bound (DIVE-8512 unchanged)" \
  || bad_t "C1" "$(cat "$TMP/c.out")"
grep -q '^after=gone codex=95 bound=$' "$TMP/c.out" \
  && ok_t "C2 planWindow:false drops the remembered 95% (no bound, pace cannot hold on it); the native account keeps its own" \
  || bad_t "C2" "$(cat "$TMP/c.out")"

# ── D. the account's persisted usage.json ────────────────────────────────────
AUTH_PROFILES_DIR="$TMP/profiles"; mkdir -p "$AUTH_PROFILES_DIR/ada-go" "$AUTH_PROFILES_DIR/codex"
printf '{"fiveHour":{"pct":81},"sevenDay":{"pct":95,"resetsAt":%s},"asOf":%s,"source":"custom","remembered":false}\n' "$FUT" "$((NOW-7000))" \
  | tee "$AUTH_PROFILES_DIR/ada-go/usage.json" >/dev/null
registry_read() { cat "$TMP/reg.json"; }
account_each() { printf 'ada-go\ncodex\n'; }
account_usage_burn_json() { printf '{}'; }
account_usage_samples_write() { :; }
rows=$(account_usage_rows 2>"$TMP/d.err")
[[ "$(jq -r '.[]|select(.name=="ada-go")|.usage' <<<"$rows")" == null && ! -e "$AUTH_PROFILES_DIR/ada-go/usage.json" ]] \
  && ok_t "D1 the custom-provider account's old reading is forgotten, not recalled" \
  || bad_t "D1" "$rows $(cat "$TMP/d.err")"
[[ "$(jq -r '.[]|select(.name=="codex")|.usage.sevenDay.pct' <<<"$rows")" == 95 ]] \
  && ok_t "D2 CONTROL: the native account still reads 95%" \
  || bad_t "D2" "$rows"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
