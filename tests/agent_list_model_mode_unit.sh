#!/usr/bin/env bash
# DIVE-9620 unit: `agent list --json` carries modelMode on the PRODUCTION path.
#
# The defect: DIVE-9565 added `modelMode` only to `_cmd_list_legacy`, which
# production never runs (cmd_list takes it only when SUDOERS_D is a fixture
# dir). Production goes agent_list_snapshot -> the embedded Python shaper ->
# _agent_list_hb_json, which had no modelMode, so every box listed agents with
# no key: the app hid the Auto row and the partner API answered 409.
#
# Graded here, through the REAL cmd_list with SUDOERS_D unset (production):
#   A. the legacy path is never taken (it is stubbed to fail loudly);
#   B. an agent with no key lists modelMode "manual";
#   C. after the REAL `cmd_config <n> set model_mode=auto`, it lists "auto";
#   D. `set model_mode=manual` takes it back to "manual";
#   E. NEGATIVE CONTROL: with the shaper's modelMode line cut (the v0.147.0
#      shape), arm C goes red — the key is absent again.
#
# Boundaries only are stubbed: the registry lock, the Claude-login probe, the
# state check, and the snapshot's sudo crossing (it runs the same embedded
# shaper via _agent_list_snapshot_python, against fixture paths).
#
# Run: bash tests/agent_list_model_mode_unit.sh
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
TMP="$(mktemp -d /tmp/agent-list-model-mode-unit.XXXXXX)"
trap 'rc=$?; rm -rf "${TMP:-/nonexistent-9620}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
SRC=src

for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/agent_setup.sh lib/state.sh lib/audit.sh lib/registry.sh lib/models.sh; do
  # shellcheck source=/dev/null
  source "$SRC/$f"
done
# shellcheck source=/dev/null
source "$SRC/cmd_agent_create.sh"
# shellcheck source=/dev/null
source "$SRC/cmd_agent.sh"
# shellcheck source=/dev/null
source "$SRC/cmd_agent_config.sh"
set +e   # header.sh enabled `set -e`; asserts below deliberately probe states

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }
eq()    { [[ "$2" == "$3" ]] && ok_t "$1" || bad_t "$1" "want [$3] got [$2]"; }

STATE_DIR="$TMP"
REGISTRY="$TMP/registry.json"
AUTH_PROFILES_DIR="$TMP/profiles"
CONNECTORS_DIR="$TMP/connectors"
AGENT_HOME_ROOT="$TMP/home"
DEFAULT_WORKDIR=/default
QUOTA_SNAPSHOT_FILE="$TMP/account-usage.json"
QUOTA_WALL_PCT=100
QUOTA_SNAPSHOT_MAX_AGE=600
mkdir -p "$TMP/profiles" "$TMP/connectors" "$TMP/home/agent-alpha" "$TMP/sudoers"
unset SUDOERS_D   # production: cmd_list must take the snapshot path
printf '%s\n' '{"agents":{"alpha":{"type":"claude","channels":"none","workdir":"/work","createdAt":"2026-11-30T00:00:00Z"}}}' >"$REGISTRY"

with_registry_lock() { local fn="$1"; shift; "$fn" "$@"; }
registry_write()     { cat > "$REGISTRY"; }
registry_read()      { cat "$REGISTRY"; }
ensure_state()       { :; }
ensure_state_ro()    { :; }
claude_seat_on_anthropic_login() { return 0; }
LEGACY_HIT=0
_cmd_list_legacy()   { LEGACY_HIT=1; echo '{"ok":false,"legacy":true}'; }
# The sudo crossing is the boundary; the shaper it runs is the real one.
agent_list_snapshot() { SUDOERS_D="$TMP/sudoers" _agent_list_snapshot_python; }

list_mode() { # <name> -> modelMode or "<absent>"
  local out
  out=$(JSON_MODE=1 cmd_list 2>"$TMP/list.err")
  jq -r --arg n "$1" '.data[] | select(.name == $n) | if has("modelMode") then .modelMode else "<absent>" end' <<<"$out" 2>/dev/null
}

eq "B: no key lists manual"           "$(list_mode alpha)" manual
eq "A: legacy path never taken"       "$LEGACY_HIT" 0
( cmd_config alpha set model_mode=auto ) >/dev/null 2>&1; rc=$?
eq "C: config set model_mode=auto exits 0" "$rc" 0
eq "C: list then says auto"           "$(list_mode alpha)" auto
( cmd_config alpha set model_mode=manual ) >/dev/null 2>&1
eq "D: manual lists manual again"     "$(list_mode alpha)" manual
eq "A: legacy path still never taken" "$LEGACY_HIT" 0

# E. Negative control: the v0.147.0 shaper (no modelMode line) must fail arm C.
( cmd_config alpha set model_mode=auto ) >/dev/null 2>&1
_real=$(declare -f _agent_list_snapshot_python)
_mut=$(grep -v '"modelMode": value.get("modelMode")' <<<"$_real")
if [[ "$_mut" == "$_real" ]]; then
  bad_t "E: mutation landed" "the modelMode line was not found in the shaper"
elif eval "$_mut" 2>/dev/null; then
  ok_t "E: mutation landed (shaper without modelMode)"
  _got=$(list_mode alpha)
  # Absent, exactly as on every box: not an empty read from a broken harness.
  [[ "$_got" == "<absent>" ]] \
    && ok_t "E: arm C goes RED on the v0.147.0 shaper (row listed, key absent)" \
    || bad_t "E: arm C goes RED on the v0.147.0 shaper" "want [<absent>] got [$_got]"
else
  bad_t "E: mutation landed" "mutated function does not parse"
fi
eval "$_real"
eq "E: restored shaper lists auto"   "$(list_mode alpha)" auto

echo "-----"
printf 'PASS=%d FAIL=%d\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
