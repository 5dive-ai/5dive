#!/usr/bin/env bash
# DIVE-10882 — `agent _float_provider_models`: when a reviewed bump of
# codex_model_default reaches a box, a codex seat on an OLDER version of THE
# SAME FAMILY moves to it, after a live probe answers, where the rollout flag
# is on. Graded against the SHIPPED functions, extracted from src/cmd_agent.sh.
#   - flag off: nothing moves; self-update writes `on` where the flag is absent
#     and keeps an explicit `off` (DIVE-10884);
#   - a defaulted / legacy sol seat moves to the newer sol pin;
#   - a sol seat stays on sol when astra is newer (astra is never the target),
#     and an astra seat is never moved to sol (no family crossing either way);
#   - a probe that fails keeps the seat on its model (one `kept:` line, a
#     failed audit row, no activity line);
#   - a chosen model, another provider, -pro, a newer version, no model: untouched;
#   - each move: one audit row, one `moved:` line; a second run is a no-op;
#   - no box path reads a model catalog at create time.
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
{ sed -n '/^cmd_agent_float_provider_models()/,/^}/p' "$ROOT/src/cmd_agent.sh"
  sed -n '/^_codex_model_probe()/,/^}/p' "$ROOT/src/cmd_agent.sh"
  sed -n '/^_codex_toml_top_key()/,/^}/p' "$ROOT/src/cmd_agent.sh"
  sed -n '/^write_runtime_model()/,/^}/p' "$ROOT/src/cmd_agent.sh"; } >"$TMP/fn.sh"
is "functions extracted" "$(grep -cE '^(cmd_agent_float_provider_models|_codex_model_probe|_codex_toml_top_key|write_runtime_model)\(\)' "$TMP/fn.sh")" "4"
# shellcheck disable=SC1091
source "$TMP/fn.sh"
fail() { printf 'FAIL(%s) %s\n' "$1" "$2" >&2; return "${1:-1}"; }
require_root() { :; }; warn() { :; }
okmsg=""; ok() { okmsg="$1"; }
export AGENT_HOME_ROOT="$TMP/home" REGISTRY="$TMP/agents.json"
export FIVEDIVE_MODEL_FLOAT_FLAG="$TMP/model-float"
registry_read() { cat "$REGISTRY"; }
registry_write() { local t; t=$(mktemp -p "$TMP"); cat >"$t"; mv "$t" "$REGISTRY"; }
audit_log() { printf '%s\n' "$*" >>"$TMP/audit.log"; }
# The probe seam: records each probe; a seat named in $TMP/probe-fails fails.
cat >"$TMP/probe" <<'P'
#!/usr/bin/env bash
echo "$1 $2" >>"$PROBE_LOG"
! grep -qxF "$1" "$PROBE_FAILS" 2>/dev/null
P
chmod +x "$TMP/probe"
export FIVEDIVE_MODEL_PROBE_CMD="$TMP/probe" PROBE_LOG="$TMP/probe.log" PROBE_FAILS="$TMP/probe-fails"
seat() { mkdir -p "$AGENT_HOME_ROOT/agent-$1/.codex"; printf '%s' "$2" >"$AGENT_HOME_ROOT/agent-$1/.codex/config.toml"; }
top() { _codex_toml_top_key "$AGENT_HOME_ROOT/agent-$1/.codex/config.toml" model; }
# The box was shipped a bumped pin: gpt-6.4-sol (the PR the loop merged).
codex_model_default() { printf '%s' "gpt-6.4-sol"; }

jq -n '{agents: {
  def:     {type:"codex", modelSource:"default"},
  legacy:  {type:"codex"},
  astra:   {type:"codex", modelSource:"default"},
  chosen:  {type:"codex", modelSource:"chosen"},
  pro:     {type:"codex"},
  orprov:  {type:"codex"},
  ahead:   {type:"codex", modelSource:"default"},
  bare:    {type:"codex"},
  flaky:   {type:"codex", modelSource:"default"},
  cl:      {type:"claude"}
}}' >"$REGISTRY"
seat def    $'model = "gpt-6.2-sol"\napproval_policy = "never"\n\n[features]\nmodel = "keep-me"\n'
seat legacy $'model_reasoning_effort = "high"\nmodel = "gpt-6.1-sol"\n'
seat astra  $'model = "gpt-6-astra"\n'
seat chosen $'model = "gpt-6.2-sol"\n'
seat pro    $'model = "gpt-6.2-sol-pro"\n'
seat orprov $'model = "gpt-6.2-sol"\nmodel_provider = "openrouter"\n'
seat ahead  $'model = "gpt-99-sol"\n'
seat bare   $'approval_policy = "never"\n'
seat flaky  $'model = "gpt-6.2-sol"\n'
echo flaky >"$TMP/probe-fails"

echo "== 1. the rollout flag is off by default =="
cmd_agent_float_provider_models 2>/dev/null; rc=$?
is "flag absent: rc 0, nothing moved" "$rc|$okmsg" "0|model float is off on this box (rollout flag $TMP/model-float); no seat moved"
is "flag absent: no probe ran" "$(cat "$TMP/probe.log" 2>/dev/null)" ""
is "flag absent: def still on 6.2" "$(top def)" "gpt-6.2-sol"
printf 'off\n' >"$FIVEDIVE_MODEL_FLOAT_FLAG"; okmsg=""
cmd_agent_float_provider_models 2>/dev/null
is "flag off: nothing moved" "$(top def)" "gpt-6.2-sol"
cmd_agent_float_provider_models --enable >/dev/null 2>&1
is "--enable writes the flag" "$(cat "$FIVEDIVE_MODEL_FLOAT_FLAG")" "on"

echo "== 2. flag on: same family only, after the probe =="
okmsg=""
cmd_agent_float_provider_models 2>"$TMP/moves.err"; rc=$?
is "rc 0" "$rc" "0"
is "summary" "$okmsg" "moved 2 codex seat(s) onto gpt-6.4-sol; 1 kept after a failed probe"
is "defaulted sol seat -> newer sol"          "$(top def)" "gpt-6.4-sol"
grep -q '^model = "keep-me"$' "$AGENT_HOME_ROOT/agent-def/.codex/config.toml" && okt "a table's own model key untouched" || no "a table's model key was rewritten"
is "legacy sol seat (no record) -> newer sol"  "$(top legacy)" "gpt-6.4-sol"
is "astra seat stays astra (never crosses to sol)" "$(top astra)" "gpt-6-astra"
is "chosen seat untouched"                     "$(top chosen)" "gpt-6.2-sol"
is "-pro seat untouched"                       "$(top pro)" "gpt-6.2-sol-pro"
is "another provider untouched"                "$(top orprov)" "gpt-6.2-sol"
is "never a downgrade"                         "$(top ahead)" "gpt-99-sol"
is "a seat with no model stays on Codex's own default" "$(top bare)" ""
is "probe failed: the seat keeps its model"    "$(top flaky)" "gpt-6.2-sol"
grep -qxF 'kept: flaky on gpt-6.2-sol (a live probe of gpt-6.4-sol did not answer)' "$TMP/moves.err" \
  && okt "probe failed: one kept: line" || no "no kept: line: $(cat "$TMP/moves.err")"
grep -qxF 'agent model-move fail 1 -- flaky from=gpt-6.2-sol to=gpt-6.4-sol probe=failed' "$TMP/audit.log" \
  && okt "probe failed: a failed audit row (not shown as a move)" || no "probe-fail audit row wrong"
is "the probe ran once per candidate seat, on the new id" "$(sort "$TMP/probe.log" | tr '\n' ',')" "def gpt-6.4-sol,flaky gpt-6.4-sol,legacy gpt-6.4-sol,"
is "one ok audit row per move" "$(grep -c '^agent model-move ok 0 -- ' "$TMP/audit.log")" "2"
grep -qxF 'agent model-move ok 0 -- legacy from=gpt-6.1-sol to=gpt-6.4-sol' "$TMP/audit.log" && okt "the row names from and to" || no "legacy's audit row is wrong"
grep -qxF 'moved: legacy gpt-6.1-sol -> gpt-6.4-sol (same family, probe answered)' "$TMP/moves.err" && okt "update log line" || no "no update log line"
is "moved seats recorded as defaulted; chosen stays chosen" "$(jq -c '[.agents.legacy.modelSource, .agents.chosen.modelSource, (.agents.pro.modelSource // "none")]' "$REGISTRY")" '["default","chosen","none"]'

echo "== 3. second run =="
: >"$TMP/audit.log"; : >"$TMP/probe.log"; rm -f "$TMP/probe-fails"; okmsg=""
cmd_agent_float_provider_models 2>/dev/null
is "the flaky seat moves once its probe answers" "$(top flaky)" "gpt-6.4-sol"
is "nothing else moves (idempotent)" "$okmsg" "moved 1 codex seat(s) onto gpt-6.4-sol; 0 kept after a failed probe"

echo "== 4. the pin is box truth: no catalog call on a box =="
hits=$(grep -nE 'openrouter\.ai/api/v1/models|/v1/models|models_cache\.json' "$ROOT"/src/*.sh "$ROOT"/src/lib/*.sh "$ROOT/install.sh" 2>/dev/null \
       | grep -v '^\s*#' | grep -vE ':[0-9]+:\s*#' || true)
is "no src/ or install.sh line reads a model catalog" "$hits" ""
[[ ! -e "$ROOT/src/lib/model_catalog.sh" ]] && okt "the create-time resolver is gone" || no "src/lib/model_catalog.sh still ships"
grep -qF '$(codex_model_default)}"' "$ROOT/src/cmd_agent_create.sh" && okt "a codex create seeds the pinned default" || no "codex create does not seed the pin"
grep -qF '"agent model-move"' "$ROOT/src/cmd_agent_activity.sh" && grep -qF 'kind=="model_moved"' "$ROOT/src/cmd_agent_activity.sh" \
  && okt "activity: reads and renders the move" || no "activity does not show the move"
grep -qF 'agent _float_provider_models' "$ROOT/install.sh" && okt "install.sh runs the move on every update" || no "install.sh does not run the move"

echo "== 5. self-update turns the flag on where it is absent, and keeps an explicit off (DIVE-10884) =="
# The SHIPPED install.sh block, run against a stub 5dive that records its calls.
sed -n "/^  if grep -q 'cmd_agent_float_provider_models'/,/^  fi\$/p" "$ROOT/install.sh" >"$TMP/inst.sh"
is "install.sh block extracted" "$(wc -l <"$TMP/inst.sh" | tr -d ' ')" "9"
mkdir -p "$TMP/bin"
cat >"$TMP/bin/5dive" <<'STUB'
#!/usr/bin/env bash
# cmd_agent_float_provider_models
printf '%s\n' "$*" >>"$STUB_CALLS"
[[ "${3:-}" == --enable ]] && printf 'on\n' >"$FIVEDIVE_MODEL_FLOAT_FLAG"
exit 0
STUB
chmod +x "$TMP/bin/5dive"
run_inst() { : >"$TMP/calls"; ( export BIN_DIR="$TMP/bin" STUB_CALLS="$TMP/calls"; . "$TMP/inst.sh" ) 2>"$TMP/inst.err"; }
rm -f "$FIVEDIVE_MODEL_FLOAT_FLAG"; run_inst
is "absent: flag written on" "$(cat "$FIVEDIVE_MODEL_FLOAT_FLAG" 2>/dev/null)" "on"
is "absent: --enable, then the move" "$(tr '\n' ';' <"$TMP/calls")" "agent _float_provider_models --enable;agent _float_provider_models;"
is "absent: no warning" "$(cat "$TMP/inst.err")" ""
printf 'off\n' >"$FIVEDIVE_MODEL_FLOAT_FLAG"; run_inst
is "explicit off: kept" "$(cat "$FIVEDIVE_MODEL_FLOAT_FLAG")" "off"
is "explicit off: no --enable" "$(tr '\n' ';' <"$TMP/calls")" "agent _float_provider_models;"
printf 'on\n' >"$FIVEDIVE_MODEL_FLOAT_FLAG"; run_inst
is "already on: no --enable" "$(tr '\n' ';' <"$TMP/calls")" "agent _float_provider_models;"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[[ "$fail" -eq 0 ]]
