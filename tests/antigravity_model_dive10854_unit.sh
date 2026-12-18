#!/usr/bin/env bash
# DIVE-10854 unit: Antigravity model selection, plan gating, live model
# discovery, and deferred-restart state reporting.
#
# Covers:
#   1. bin/5dive-agent-start appends `--model <configured>` for antigravity
#      seats so agy resolves slug ids ("gemini-4-hydrogen", "gemini-4-carbon")
#      instead of silently falling back to Neon via settings.json's label table.
#   2. _antigravity_check_model_offered refuses models absent from `agy models`
#      (e.g. Carbon/Neon on a Free/Plus Google plan) and fails open when the
#      list is unreadable.
#   3. agent_list_snapshot (Python) and resolve_antigravity_live_model (shell)
#      read the live selected model from cli.log when settings.json has no
#      `.model`, so the Model sheet ticks Neon before the first tap.
#   4. Deferred `try-restart` writes a short restarting stamp so `agent list`
#      reports `activating` instead of a transient `deactivating`/`inactive`
#      ("Stopped") banner, while never masking `failed` or `desiredState=stopped`.
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
# shellcheck disable=SC2154
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.." || exit 1

TMP="$(mktemp -d /tmp/agy-model-10854.XXXXXX)"
PASS=0
FAIL=0
ok()  { echo "ok   - $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL - $1"; FAIL=$((FAIL+1)); }
eq()  { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1 (want='$3' got='$2')"; fi; }

# ── 1. bin/5dive-agent-start passes --model for antigravity ──────────────────
echo "== 1. 5dive-agent-start --model wiring =="
START_SNIP="$TMP/agy-start-model.sh"
awk '/antigravity_configured_model\(\)/ { on=1 }
     on { print }
     on && /^  fi$/ { exit }' bin/5dive-agent-start > "$START_SNIP"
grep -q 'ARGS+=(--model' "$START_SNIP" \
  && ok "A1 5dive-agent-start appends --model to ARGS" \
  || bad "A1 5dive-agent-start missing ARGS+=(--model ...)"

run_start_model() {
  local settings_json="$1"
  local f="$TMP/s.json"
  printf '%s\n' "$settings_json" > "$f"
  (
    ARGS=(--dangerously-skip-permissions)
    AGY_SETTINGS="$f"
    # shellcheck disable=SC1090
    source "$START_SNIP"
    printf '%s\n' "${ARGS[*]}"
  )
}

eq "A2 bare slug gemini-4-hydrogen passed as --model" \
  "$(run_start_model '{"enableTelemetry":false,"model":"gemini-4-hydrogen"}')" \
  "--dangerously-skip-permissions --model gemini-4-hydrogen"
eq "A3 bare slug gemini-4-carbon passed as --model" \
  "$(run_start_model '{"model":"gemini-4-carbon"}')" \
  "--dangerously-skip-permissions --model gemini-4-carbon"
eq "A4 selectedModel fallback passed as --model" \
  "$(run_start_model '{"selectedModel":"gemini-4-neon-high"}')" \
  "--dangerously-skip-permissions --model gemini-4-neon-high"
eq "A5 absent model leaves ARGS untouched" \
  "$(run_start_model '{"enableTelemetry":false}')" \
  "--dangerously-skip-permissions"
eq "A6 empty/whitespace model leaves ARGS untouched" \
  "$(run_start_model '{"model":"   "}')" \
  "--dangerously-skip-permissions"

# DIVE-10904: 5dive-agent-start runs under `set -euo pipefail`. A6/A5 above
# source the snippet WITHOUT errexit, so a helper that returned 1 on "no model"
# passed here while it killed every fresh antigravity seat at boot. Re-run the
# no-model shapes the way the real script runs them: the sentinel must print.
run_start_model_errexit() {
  local settings_json="$1"
  local f="$TMP/s-e.json"
  printf '%s\n' "$settings_json" > "$f"
  (
    set -euo pipefail
    ARGS=(--dangerously-skip-permissions)
    AGY_SETTINGS="$f"
    # shellcheck disable=SC1090
    source "$START_SNIP"
    printf 'SURVIVED %s\n' "${ARGS[*]}"
  ) 2>/dev/null
}
eq "A7 absent model survives set -e (fresh seat boots)" \
  "$(run_start_model_errexit '{"enableTelemetry":false}')" \
  "SURVIVED --dangerously-skip-permissions"
eq "A8 whitespace model survives set -e" \
  "$(run_start_model_errexit '{"model":"  "}')" \
  "SURVIVED --dangerously-skip-permissions"
eq "A9 missing settings file survives set -e" \
  "$( ( set -euo pipefail; ARGS=(--x); AGY_SETTINGS="$TMP/nope.json"; source "$START_SNIP"; printf 'SURVIVED %s\n' "${ARGS[*]}" ) 2>/dev/null )" \
  "SURVIVED --x"
eq "A10 configured model still passed under set -e" \
  "$(run_start_model_errexit '{"model":"gemini-4-hydrogen"}')" \
  "SURVIVED --dangerously-skip-permissions --model gemini-4-hydrogen"

# ── 2. _antigravity_check_model_offered plan check ───────────────────────────
echo "== 2. Antigravity plan-availability check =="
# Load error codes + fail + _antigravity_check_model_offered
fn_of() { awk -v f="^$1[(][)]" '$0 ~ f { on=1 } on { print } on && /^}$/ { exit }' "$2"; }

run_plan_check() {
  local list_out="$1" want="$2"
  (
    E_VALIDATION=2
    fail() { printf '%s\n' "$2" >&2; exit "$1"; }
    eval "$(fn_of _antigravity_check_model_offered src/cmd_agent_config.sh)"
    _fake_models() { printf '%s' "$list_out"; }
    ANTIGRAVITY_MODELS_CMD=_fake_models
    _antigravity_check_model_offered agy "$want"
  ) 2>&1
}

PRO_LIST=$'gemini-4-neon-high\tGemini 4 Neon (High)\ngemini-4-carbon-high\tGemini 4 Carbon (High)\ngemini-4-hydrogen-medium\tGemini 4 Hydrogen (Medium)\n'
FREE_LIST=$'gemini-4-hydrogen-medium\tGemini 4 Hydrogen (Medium)\ngemini-4-hydrogen-high\tGemini 4 Hydrogen (High)\n'

out=$(run_plan_check "$PRO_LIST" "gemini-4-hydrogen") && ok "P1 Pro accepts gemini-4-hydrogen" || bad "P1 Pro rejected hydrogen: $out"
out=$(run_plan_check "$PRO_LIST" "gemini-4-carbon") && ok "P2 Pro accepts gemini-4-carbon" || bad "P2 Pro rejected carbon: $out"
out=$(run_plan_check "$PRO_LIST" "gemini-4-carbon-high") && ok "P3 Pro accepts gemini-4-carbon-high" || bad "P3 Pro rejected carbon-high: $out"
out=$(run_plan_check "$FREE_LIST" "gemini-4-hydrogen") && ok "P4 Free accepts gemini-4-hydrogen" || bad "P4 Free rejected hydrogen: $out"

if out=$(run_plan_check "$FREE_LIST" "gemini-4-carbon"); then
  bad "P5 Free should refuse gemini-4-carbon"
else
  [[ "$out" == *"Carbon isn't available on this Google plan (needs a higher Google plan)"* ]] \
    && ok "P5 Free refuses Carbon with plan message" \
    || bad "P5 wrong refusal message: $out"
fi
if out=$(run_plan_check "$FREE_LIST" "gemini-4-neon"); then
  bad "P6 Free should refuse gemini-4-neon"
else
  [[ "$out" == *"Neon isn't available on this Google plan (needs a higher Google plan)"* ]] \
    && ok "P6 Free refuses Neon with plan message" \
    || bad "P6 wrong refusal message: $out"
fi
out=$(run_plan_check "" "gemini-4-carbon") && ok "P7 unreadable/empty agy models list fails open" || bad "P7 empty list failed closed: $out"

# ── 3. Antigravity liveModel from cli.log (Python + shell) ───────────────────
echo "== 3. Antigravity liveModel from cli.log =="
HROOT="$TMP/home"
mkdir -p "$HROOT/agent-agy/.gemini/antigravity-cli"
printf '{"enableTelemetry":false}\n' > "$HROOT/agent-agy/.gemini/antigravity-cli/settings.json"
cat > "$HROOT/agent-agy/.gemini/antigravity-cli/cli.log" <<'LOG'
I1217 09:27:02.904632 1 model_config_manager.go:379] Propagating selected model override to backend: label="Gemini 4 Hydrogen (Medium)"
I1217 09:27:03.276535 127 model_config_manager.go:379] Propagating selected model override to backend: label="Gemini 4 Neon (High)"
LOG

# Shell resolver
got_sh=$(
  AGENT_HOME_ROOT="$HROOT"
  priv_read() { shift; "$@"; }
  eval "$(fn_of resolve_antigravity_live_model src/cmd_agent.sh)"
  resolve_antigravity_live_model agy
)
eq "L1 shell resolve_antigravity_live_model returns last selected slug" "$got_sh" "gemini-4-neon-high"

# Head-fallback on >64 KiB log
mkdir -p "$HROOT/agent-big/.gemini/antigravity-cli"
{
  printf 'I1217 09:00:00.000 1 model_config_manager.go:379] Propagating selected model override to backend: label="Gemini 4 Neon (Extra)"\n'
  python3 -c 'print("x" * 70000)'
} > "$HROOT/agent-big/.gemini/antigravity-cli/cli.log"

got_big=$(
  AGENT_HOME_ROOT="$HROOT"
  priv_read() { shift; "$@"; }
  eval "$(fn_of resolve_antigravity_live_model src/cmd_agent.sh)"
  resolve_antigravity_live_model big
)
eq "L2 shell head-fallback maps Extra -> xhigh on >64KiB log" "$got_big" "gemini-4-neon-xhigh"

# Python shaper helpers extracted directly from src/cmd_agent.sh
PY_SNAP="$TMP/snap.py"
sed -n '/^# __5DIVE_AGENT_LIST_PY_BEGIN__/,/^# __5DIVE_AGENT_LIST_PY_END__/p' src/cmd_agent.sh > "$PY_SNAP"

# Test the real Python shaper end-to-end with a stubbed systemctl
STUB_BIN="$TMP/bin"
mkdir -p "$STUB_BIN" "$TMP/state/restarting" "$TMP/profiles" "$TMP/connectors" "$TMP/sudoers"
cat > "$TMP/state/registry.json" <<'JSON'
{
  "agents": {
    "agy":       {"type": "antigravity", "channels": "dashboard", "createdAt": "2026-12-17T00:00:00Z"},
    "big":       {"type": "antigravity", "channels": "dashboard", "createdAt": "2026-12-17T00:00:00Z"},
    "restarting":{"type": "antigravity", "channels": "dashboard", "createdAt": "2026-12-17T00:00:00Z"},
    "stopped":   {"type": "antigravity", "channels": "dashboard", "desiredState": "stopped", "createdAt": "2026-12-17T00:00:00Z"},
    "crashed":   {"type": "antigravity", "channels": "dashboard", "createdAt": "2026-12-17T00:00:00Z"},
    "jobrest":   {"type": "antigravity", "channels": "dashboard", "createdAt": "2026-12-17T00:00:00Z"},
    "jobstop":   {"type": "antigravity", "channels": "dashboard", "createdAt": "2026-12-17T00:00:00Z"},
    "expired":   {"type": "antigravity", "channels": "dashboard", "createdAt": "2026-12-17T00:00:00Z"}
  }
}
JSON

NOW=$(date +%s)
printf '%s\n' "$((NOW + 30))" > "$TMP/state/restarting/restarting"
printf '%s\n' "$((NOW + 30))" > "$TMP/state/restarting/stopped"
printf '%s\n' "$((NOW + 30))" > "$TMP/state/restarting/crashed"
printf '%s\n' "$((NOW - 30))" > "$TMP/state/restarting/expired"

# Patch /usr/bin/systemctl in our temp copy of snap.py to point at a fake script
cat > "$STUB_BIN/systemctl" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  show)
    cat <<'OUT'
Id=5dive-agent@agy.service
ActiveState=active
UnitFileState=enabled
ActiveEnterTimestamp=1797480000

Id=5dive-agent@big.service
ActiveState=active
UnitFileState=enabled
ActiveEnterTimestamp=1797480000

Id=5dive-agent@restarting.service
ActiveState=deactivating
UnitFileState=enabled
ActiveEnterTimestamp=1797480000

Id=5dive-agent@stopped.service
ActiveState=inactive
UnitFileState=enabled
ActiveEnterTimestamp=1797480000

Id=5dive-agent@crashed.service
ActiveState=failed
UnitFileState=enabled
ActiveEnterTimestamp=1797480000

Id=5dive-agent@jobrest.service
ActiveState=deactivating
UnitFileState=enabled
ActiveEnterTimestamp=1797480000

Id=5dive-agent@jobstop.service
ActiveState=deactivating
UnitFileState=enabled
ActiveEnterTimestamp=1797480000

Id=5dive-agent@expired.service
ActiveState=inactive
UnitFileState=enabled
ActiveEnterTimestamp=1797480000
OUT
    ;;
  list-jobs)
    # Real `systemctl list-jobs --no-legend --plain --no-pager 5dive-agent@*.service`
    # prints 4 whitespace-separated columns: JOB UNIT TYPE STATE.
    [[ " $* " == *" --no-legend "* && " $* " == *" --plain "* ]] || exit 2
    cat <<'OUT'
99 5dive-agent@jobrest.service restart running
100 5dive-agent@jobstop.service stop running
OUT
    ;;
  *)
    exit 1
    ;;
esac
SH
chmod +x "$STUB_BIN/systemctl"

sed "s|/usr/bin/systemctl|$STUB_BIN/systemctl|g" "$PY_SNAP" > "$TMP/snap_stub.py"

SNAP_JSON=$(
  QUOTA_SNAPSHOT_FILE="$TMP/no-quota" \
  QUOTA_WALL_PCT=95 \
  QUOTA_SNAPSHOT_MAX_AGE=600 \
  AGENT_ENV_DIR="$TMP/env" \
  FIVEDIVE_PLUGIN_CHANNELS='[]' \
  python3 "$TMP/snap_stub.py" \
    "$TMP/state/registry.json" "$TMP/profiles" "$TMP/connectors" \
    "$HROOT" "$TMP/sudoers" "/tmp"
)

row_field() { jq -r --arg n "$1" --arg k "$2" '.[] | select(.name == $n) | .[$k]' <<<"$SNAP_JSON"; }

eq "L3 Python shaper populates liveModel for unset antigravity seat" "$(row_field agy liveModel)" "gemini-4-neon-high"
eq "L4 Python shaper head-fallback populates liveModel on >64KiB log" "$(row_field big liveModel)" "gemini-4-neon-xhigh"

# ── 4. Deferred restart state masking & safety invariants ────────────────────
echo "== 4. Deferred restart state invariants =="
eq "R1 active restart stamp turns deactivating into activating" "$(row_field restarting active)" "activating"
eq "R2 NEGATIVE: desiredState=stopped stays inactive even with stamp" "$(row_field stopped active)" "inactive"
eq "R3 NEGATIVE: ActiveState=failed stays failed even with stamp" "$(row_field crashed active)" "failed"
eq "R4 systemd list-jobs restart job turns deactivating into activating without stamp" "$(row_field jobrest active)" "activating"
eq "R4b NEGATIVE: systemd list-jobs stop job leaves deactivating as deactivating" "$(row_field jobstop active)" "deactivating"
eq "R5 NEGATIVE: expired restart stamp leaves inactive as inactive" "$(row_field expired active)" "inactive"

# Shell _agent_mark_restarting / _agent_is_restarting + cmd_stop cleanup
(
  STATE_DIR="$TMP/state2"
  eval "$(fn_of _agent_mark_restarting src/cmd_agent_config.sh)"
  eval "$(fn_of _agent_is_restarting src/cmd_agent.sh)"
  _agent_mark_restarting demo 20
  _agent_is_restarting demo
) && ok "R6 _agent_mark_restarting + _agent_is_restarting round-trip" || bad "R6 restart stamp round-trip failed"

grep -q 'restarting/${name}' src/cmd_agent_runtime.sh \
  && ok "R7 cmd_stop clears restarting stamp" \
  || bad "R7 cmd_stop does not clear restarting stamp"

echo
echo "antigravity model & restart (DIVE-10854): ${PASS} passed, ${FAIL} failed"
(( FAIL == 0 ))
