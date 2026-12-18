#!/usr/bin/env bash
# DIVE-10899 — `agent _retire_codex_models`: OpenAI retires gpt-5.6-terra and
# gpt-5.6-sol from Codex on 2026-12-23T20:00Z, and its catalog names the switch
# (gpt-6.1-terra, gpt-6.2-sol). A codex seat still on one moves to it at the
# update, chosen or defaulted, after a live probe answers. Graded against the
# SHIPPED functions, extracted from src/cmd_agent.sh and src/lib/models.sh.
#   - the successor table: Terra -> 6.1 Terra, Sol -> 6.2 Sol, anything else none;
#   - a chosen Terra seat and a defaulted Sol seat both move; modelSource is kept;
#   - no rollout flag: it runs with the float's flag absent;
#   - a probe that fails keeps the seat (one `kept:` line, a failed audit row);
#   - another provider, a current id, Astra, no model: untouched;
#   - each move: one audit row, one `moved:` line; a second run is a no-op;
#   - install.sh runs it on every update, and the verb is wired.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
TMP=$(mktemp -d)
trap 'rc=$?; rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
ROOT=$PWD
pass=0; fail=0
okt() { printf '  ok   %s\n' "$1"; pass=$((pass+1)); }
no()  { printf '  FAIL %s\n' "$1"; fail=$((fail+1)); }
is()  { [[ "$2" == "$3" ]] && okt "$1" || no "$1 (got '$2', want '$3')"; }

# shellcheck disable=SC1091
source "$ROOT/src/header.sh"; set +eu
# shellcheck disable=SC1091
source "$ROOT/src/lib/models.sh"
{ sed -n '/^cmd_agent_retire_codex_models()/,/^}/p' "$ROOT/src/cmd_agent.sh"
  sed -n '/^_codex_model_probe()/,/^}/p' "$ROOT/src/cmd_agent.sh"
  sed -n '/^_codex_toml_top_key()/,/^}/p' "$ROOT/src/cmd_agent.sh"
  sed -n '/^write_runtime_model()/,/^}/p' "$ROOT/src/cmd_agent.sh"; } >"$TMP/fn.sh"
is "functions extracted" "$(grep -cE '^(cmd_agent_retire_codex_models|_codex_model_probe|_codex_toml_top_key|write_runtime_model)\(\)' "$TMP/fn.sh")" "4"
# shellcheck disable=SC1091
source "$TMP/fn.sh"
fail() { printf 'FAIL(%s) %s\n' "$1" "$2" >&2; return "${1:-1}"; }
require_root() { :; }; warn() { :; }
okmsg=""; ok() { okmsg="$1"; }
export AGENT_HOME_ROOT="$TMP/home" REGISTRY="$TMP/agents.json"
export FIVEDIVE_MODEL_FLOAT_FLAG="$TMP/model-float-absent"
registry_read() { cat "$REGISTRY"; }
registry_write() { local t; t=$(mktemp -p "$TMP"); cat >"$t"; mv "$t" "$REGISTRY"; }
audit_log() { printf '%s\n' "$*" >>"$TMP/audit.log"; }
cat >"$TMP/probe" <<'P'
#!/usr/bin/env bash
echo "$1 $2" >>"$PROBE_LOG"
! grep -qxF "$1" "$PROBE_FAILS" 2>/dev/null
P
chmod +x "$TMP/probe"
export FIVEDIVE_MODEL_PROBE_CMD="$TMP/probe" PROBE_LOG="$TMP/probe.log" PROBE_FAILS="$TMP/probe-fails"
seat() { mkdir -p "$AGENT_HOME_ROOT/agent-$1/.codex"; printf '%s' "$2" >"$AGENT_HOME_ROOT/agent-$1/.codex/config.toml"; }
top() { _codex_toml_top_key "$AGENT_HOME_ROOT/agent-$1/.codex/config.toml" model; }

echo "== 1. the successor table =="
is "Terra 5.6 -> 6.1 Terra" "$(codex_model_successor gpt-5.6-terra)" "gpt-6.1-terra"
is "Sol 5.6 -> 6.2 Sol"     "$(codex_model_successor gpt-5.6-sol)" "gpt-6.2-sol"
for m in gpt-6.1-terra gpt-6-astra gpt-6.3-astra gpt-6-luna gpt-5.6-terra-pro ""; do
  codex_model_successor "$m" >/dev/null && no "'$m' has a successor" || okt "'$m': no successor"
done

jq -n '{agents: {
  terra:  {type:"codex", modelSource:"chosen"},
  sol:    {type:"codex", modelSource:"default"},
  legacy: {type:"codex"},
  orprov: {type:"codex", modelSource:"chosen"},
  cur:    {type:"codex", modelSource:"chosen"},
  astra:  {type:"codex", modelSource:"chosen"},
  bare:   {type:"codex"},
  flaky:  {type:"codex", modelSource:"chosen"},
  cl:     {type:"claude"}
}}' >"$REGISTRY"
seat terra  $'model = "gpt-5.6-terra"\nmodel_reasoning_effort = "xhigh"\n\n[features]\nmodel = "keep-me"\n'
seat sol    $'model = "gpt-5.6-sol"\n'
seat legacy $'approval_policy = "never"\nmodel = "gpt-5.6-terra"\n'
seat orprov $'model = "gpt-5.6-terra"\nmodel_provider = "openrouter"\n'
seat cur    $'model = "gpt-6.1-terra"\n'
seat astra  $'model = "gpt-6-astra"\n'
seat bare   $'approval_policy = "never"\n'
seat flaky  $'model = "gpt-5.6-terra"\n'
echo flaky >"$TMP/probe-fails"

echo "== 2. one run, no rollout flag =="
cmd_agent_retire_codex_models 2>"$TMP/moves.err"; rc=$?
is "rc 0" "$rc" "0"
is "summary" "$okmsg" "moved 3 codex seat(s) off a retiring model; 1 kept after a failed probe"
is "chosen Terra seat -> 6.1 Terra"      "$(top terra)" "gpt-6.1-terra"
grep -q '^model = "keep-me"$' "$AGENT_HOME_ROOT/agent-terra/.codex/config.toml" && okt "a table's own model key untouched" || no "a table's model key was rewritten"
grep -q '^model_reasoning_effort = "xhigh"$' "$AGENT_HOME_ROOT/agent-terra/.codex/config.toml" && okt "its effort kept" || no "effort lost"
is "defaulted Sol seat -> 6.2 Sol"       "$(top sol)" "gpt-6.2-sol"
is "legacy (no record) Terra -> 6.1"     "$(top legacy)" "gpt-6.1-terra"
is "another provider untouched"          "$(top orprov)" "gpt-5.6-terra"
is "a current Terra untouched"           "$(top cur)" "gpt-6.1-terra"
is "Astra untouched"                     "$(top astra)" "gpt-6-astra"
is "no model: untouched"                 "$(top bare)" ""
is "probe failed: keeps its model"       "$(top flaky)" "gpt-5.6-terra"
grep -qxF 'kept: flaky on gpt-5.6-terra (a live probe of gpt-6.1-terra did not answer)' "$TMP/moves.err" \
  && okt "probe failed: one kept: line" || no "no kept: line: $(cat "$TMP/moves.err")"
grep -qxF 'agent model-move fail 1 -- flaky from=gpt-5.6-terra to=gpt-6.1-terra probe=failed' "$TMP/audit.log" \
  && okt "probe failed: a failed audit row" || no "probe-fail audit row wrong"
is "the probe ran once per candidate, on the new id" "$(sort "$TMP/probe.log" | tr '\n' ',')" "flaky gpt-6.1-terra,legacy gpt-6.1-terra,sol gpt-6.2-sol,terra gpt-6.1-terra,"
grep -qxF 'agent model-move ok 0 -- terra from=gpt-5.6-terra to=gpt-6.1-terra' "$TMP/audit.log" && okt "the audit row names from and to" || no "terra's audit row is wrong"
grep -qxF 'moved: terra gpt-5.6-terra -> gpt-6.1-terra (OpenAI retires gpt-5.6-terra, probe answered)' "$TMP/moves.err" && okt "update log line" || no "no update log line: $(cat "$TMP/moves.err")"
is "modelSource left as it was" "$(jq -c '[.agents.terra.modelSource, .agents.sol.modelSource, (.agents.legacy.modelSource // "none")]' "$REGISTRY")" '["chosen","default","none"]'

echo "== 3. second run =="
: >"$TMP/audit.log"; : >"$TMP/probe.log"; rm -f "$TMP/probe-fails"; okmsg=""
cmd_agent_retire_codex_models 2>/dev/null
is "the flaky seat moves once its probe answers" "$(top flaky)" "gpt-6.1-terra"
is "nothing else moves (idempotent)" "$okmsg" "moved 1 codex seat(s) off a retiring model; 0 kept after a failed probe"
is "only flaky was probed" "$(cat "$TMP/probe.log")" "flaky gpt-6.1-terra"

echo "== 4. wired =="
grep -qF 'agent _retire_codex_models' "$ROOT/install.sh" && okt "install.sh runs it on every update" || no "install.sh does not run it"
grep -qF 'with_registry_lock cmd_agent_retire_codex_models' "$ROOT/src/main.sh" && okt "the verb is dispatched under the registry lock" || no "verb not wired"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[[ "$fail" -eq 0 ]]
