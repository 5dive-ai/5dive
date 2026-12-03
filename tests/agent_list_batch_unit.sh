#!/usr/bin/env bash
# DIVE-4100 — the fleet survey is one batch, not one privilege/process fan-out
# per seat. This grades the embedded shaper without reading the live fleet.
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d /tmp/agent-list-batch-unit.XXXXXX)"
trap 'rc=$?; chmod -R u+rwX "$TMP" 2>/dev/null; rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT
pass=0
fail=0

ok() { echo "ok: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }
check() { if "$@"; then ok "$1"; else bad "$1"; fi; }

PY="$TMP/snapshot.py"
awk '
  /^# __5DIVE_AGENT_LIST_PY_BEGIN__$/ { emit=1; next }
  /^# __5DIVE_AGENT_LIST_PY_END__$/   { exit }
  emit { print }
' "$ROOT/src/cmd_agent.sh" >"$PY"

[[ -s "$PY" ]] && ok 'embedded snapshot shaper is extractable' || bad 'embedded snapshot shaper is missing'
[[ "$(grep -c '^# __5DIVE_AGENT_LIST_PY_BEGIN__$' "$ROOT/src/cmd_agent.sh")" == 1 &&
   "$(grep -c '^# __5DIVE_AGENT_LIST_PY_END__$' "$ROOT/src/cmd_agent.sh")" == 1 ]] \
  && ok 'shaper has exactly one bounded extraction region' || bad 'shaper extraction markers are ambiguous'

mkdir -p "$TMP/home/agent-alpha" "$TMP/profiles" "$TMP/connectors" "$TMP/sudoers"
printf '%s\n' '{"agents":{"alpha":{"type":"opencode","channels":"none","workdir":"/work","isolation":"sandboxed","heartbeat":{"enabled":false},"createdAt":"2026-09-09T00:00:00Z"}}}' >"$TMP/agents.json"

OUT=$(python3 "$PY" "$TMP/agents.json" "$TMP/profiles" "$TMP/connectors" \
  "$TMP/home" "$TMP/sudoers" /default 2>"$TMP/stderr")
[[ "$(jq 'length' <<<"$OUT")" == 1 ]] && ok 'one registry row produces one snapshot row' || bad 'snapshot changed row cardinality'
[[ "$(jq -r '.[0].name' <<<"$OUT")" == alpha ]] && ok 'snapshot preserves the agent identity' || bad 'snapshot lost the agent identity'
[[ "$(jq -r '.[0].health.auth.state' <<<"$OUT")" == ok ]] && ok 'auth-optional agents remain healthy' || bad 'auth-optional agent was degraded'
[[ "$(jq -r '.[0].sudo.grant' <<<"$OUT")" == none &&
   "$(jq -r '.[0].sudo.measured' <<<"$OUT")" == true ]] \
  && ok 'readable empty sudoers is measured none, not unknown' || bad 'sudo measurement collapsed none into unknown'
[[ "$(jq -r '.[0].health.startup.state' <<<"$OUT")" == clear ]] \
  && ok 'readable absent startup breadcrumb is clear' || bad 'startup health changed'
[[ ! -s "$TMP/stderr" ]] && ok 'batch shaper is quiet on a valid fixture' || bad 'batch shaper wrote unexpected stderr'

# The shaper owns the Python twin of classify_sudo_grant. Exercise both twins
# against the policy the CLI actually writes: an empty sudoers fixture cannot
# detect a known-command rename that was applied to only one whitelist.
# shellcheck source=/dev/null
source "$ROOT/src/cmd_agent_create.sh"
render_standard_sudoers agent-alpha 0 >"$TMP/sudoers/agent-alpha"
SCOPED=$(python3 "$PY" "$TMP/agents.json" "$TMP/profiles" "$TMP/connectors" \
  "$TMP/home" "$TMP/sudoers" /default 2>"$TMP/scoped-stderr")
[[ "$(jq -r '.[0].sudo.grant' <<<"$SCOPED")" == cli-scoped &&
   "$(jq -r '.[0].sudo.extraEntries' <<<"$SCOPED")" == false ]] \
  && ok 'shaper recognises the exact standard-seat policy without inventing extra entries' \
  || bad 'shaper misclassifies a policy emitted by render_standard_sudoers'

SHELL_CLASS=$(render_standard_sudoers agent-alpha 0 | classify_sudo_grant)
PY_CLASS="$(jq -r '.[0].sudo.grant' <<<"$SCOPED")|$(jq -r '.[0].sudo.runas' <<<"$SCOPED")|$([[ "$(jq -r '.[0].sudo.extraEntries' <<<"$SCOPED")" == true ]] && printf 1 || printf 0)"
[[ "$SHELL_CLASS" == 'cli-scoped|root|0' && "$PY_CLASS" == "$SHELL_CLASS" ]] \
  && ok 'shell and Python sudo classifiers agree on the generated scoped grant' \
  || bad "sudo classifier twins disagree: shell=$SHELL_CLASS python=$PY_CLASS"

# DIVE-6888: codex's model and effort. config.toml's values when set; with no
# model there, the dispatcher's live thread as liveModel/liveEffort (the app's
# chat names it, never a blank). A set model and effort never read the live file.
# DIVE-9921: a set model with no effort (every seat agent create makes) reads it too.
mkdir -p "$TMP/home/agent-cx/.codex/channels/dispatcher" "$TMP/home/agent-cy/.codex/channels/dispatcher" "$TMP/home/agent-cz/.codex/channels/dispatcher"
printf '%s\n' '{"agents":{"cx":{"type":"codex","channels":"none"},"cy":{"type":"codex","channels":"none"},"cz":{"type":"codex","channels":"none"}}}' >"$TMP/cx.json"
printf 'model = "gpt-6-astra"\nmodel_reasoning_effort = "high"\n' >"$TMP/home/agent-cx/.codex/config.toml"
printf 'approval_policy = "never"\n' >"$TMP/home/agent-cy/.codex/config.toml"
printf 'model = "gpt-6.2-sol"\n' >"$TMP/home/agent-cz/.codex/config.toml"
for a in cx cy cz; do printf '%s' '{"threadModel":"gpt-6-sol","threadEffort":"medium"}' >"$TMP/home/agent-$a/.codex/channels/dispatcher/health.json"; done
CX=$(python3 "$PY" "$TMP/cx.json" "$TMP/profiles" "$TMP/connectors" "$TMP/home" "$TMP/sudoers" /default 2>/dev/null)
[[ "$(jq -c '[.[] | [.name, .model, .effort, .liveModel, .liveEffort]]' <<<"$CX")" == '[["cx","gpt-6-astra","high",null,null],["cy",null,null,"gpt-6-sol","medium"],["cz","gpt-6.2-sol",null,"gpt-6-sol","medium"]]' ]] \
  && ok 'codex: config model+effort, else the live thread' || bad "codex model/effort/live: $(jq -c '[.[] | [.name, .model, .effort, .liveModel, .liveEffort]]' <<<"$CX")"

retired_private="/usr/local/bin/5dive agent _list"'_private'
! grep -R -Fq "$retired_private" "$ROOT/src" \
  && ok 'retired privileged command name has zero source consumers' \
  || bad 'retired privileged command name still survives in a source consumer'

grep -q '^bundle=/usr/local/bin/5dive$' "$ROOT/bin/5dive-agent-list-snapshot" \
  && ! grep -q '\$@\|\${[1-9]' "$ROOT/bin/5dive-agent-list-snapshot" \
  && ok 'privileged helper uses fixed paths and no caller arguments' || bad 'privileged helper accepts caller-controlled paths'
grep -q "printf '%%claude ALL=(root) NOPASSWD: %s/agent-list-snapshot" "$ROOT/install.sh" \
  && ok 'installer backfills one exact fleet-reader grant' || bad 'installer does not backfill the fleet-reader grant'

echo "agent_list_batch_unit: $pass passed, $fail failed"
(( fail == 0 ))
