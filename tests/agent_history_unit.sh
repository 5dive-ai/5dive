#!/usr/bin/env bash
# DIVE-9564 isolated unit harness for `5dive agent history <name> [--to=<n>]`:
# the app's "Changes to {name}". Each arm changes one part of a throwaway
# agent's setup, reads the version list back, and the rollback arms check the
# restored setup is byte-for-byte the earlier version while memory and work
# files keep their bytes.
# Run: bash tests/agent_history_unit.sh (no root, no network).
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
SRC=src
TMP="$(mktemp -d /tmp/agent-history-unit.XXXXXX)"
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/state.sh lib/registry.sh cmd_agent_history.sh; do
  # shellcheck source=/dev/null
  source "$SRC/$f"
done
STATE_DIR="$TMP/state"; mkdir -p "$STATE_DIR"
REGISTRY="$TMP/agents.json"
printf '{"agents":{"ann":{"type":"claude"},"bob":{"type":"claude"}}}\n' >"$REGISTRY"
registry_read() { cat "$REGISTRY"; }
require_root() { :; }
require_agent() { jq -e --arg n "$1" '.agents[$n]' "$REGISTRY" >/dev/null || fail "$E_NOT_FOUND" "no agent '$1'"; }
SYSTEMCTL_LOG="$TMP/systemctl.log"; : >"$SYSTEMCTL_LOG"
systemctl() { echo "$*" >>"$SYSTEMCTL_LOG"; [[ "$1" == is-active ]] && echo active; return 0; }
export AGENT_HOME_ROOT="$TMP/home"
H="$AGENT_HOME_ROOT/agent-ann"
mkdir -p "$H/.claude/skills/invoices" "$H/.claude/projects/-work/memory" "$H/work" "$AGENT_HOME_ROOT/agent-bob/.claude"
set +e
PASS=0; FAIL=0
t() { if [[ "$2" == "$3" ]]; then PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; else FAIL=$((FAIL+1)); printf 'FAIL - %s\n   want: %s\n   got:  %s\n' "$1" "$2" "$3"; fi; }
hist() { ( JSON_MODE=1; cmd_agent_history "$@" ) 2>"$TMP/err"; }
rc_of() { ( JSON_MODE=1; cmd_agent_history "$@" ) >/dev/null 2>&1; echo $?; }

printf 'You write the March invoices.\n' >"$H/.claude/CLAUDE.md"
printf '{"model":"opus","effortLevel":"high","permissions":{"allow":["Bash"]}}\n' >"$H/.claude/settings.json"
printf -- '---\nname: invoices\n---\nMake invoices.\n' >"$H/.claude/skills/invoices/SKILL.md"
printf 'the client pays on the 5th\n' >"$H/.claude/projects/-work/memory/fact.md"
printf 'draft 1\n' >"$H/work/invoice.txt"
mem_sum() { (cd "$H" && sha256sum .claude/projects/-work/memory/fact.md work/invoice.txt); }

# 1. the first read keeps the setup as version 1
out=$(hist ann --json)
t "first read: one version"            "1"              "$(jq '.data.versions|length' <<<"$out")"
t "first read: named first"            '["first"]'      "$(jq -c '.data.versions[0].changed' <<<"$out")"
t "first read: it is current"          "true"           "$(jq '.data.versions[0].current' <<<"$out")"
t "memory and work are not kept"       "not kept"       "$( [[ -e "$STATE_DIR/agent-history/ann/1/files/.claude/projects" || -e "$STATE_DIR/agent-history/ann/1/files/work" ]] && echo kept || echo 'not kept')"

# 2. nothing changed → no new version (the tick is idempotent)
hist ann --snap >/dev/null
t "no change, no version"              "1"              "$(jq '.data.versions|length' <<<"$(hist ann --json)")"

# 3. each part of the setup is named when it changes
printf 'You write the March and April invoices.\n' >"$H/.claude/CLAUDE.md"
t "instructions change"                '["instructions"]' "$(jq -c '.data.versions[0].changed' <<<"$(hist ann --json)")"
printf '{"model":"sonnet","effortLevel":"high","permissions":{"allow":["Bash"]}}\n' >"$H/.claude/settings.json"
t "model change"                       '["model"]'      "$(jq -c '.data.versions[0].changed' <<<"$(hist ann --json)")"
printf '{"model":"sonnet","effortLevel":"high","permissions":{"allow":["Bash","Read"]}}\n' >"$H/.claude/settings.json"
t "settings change"                    '["settings"]'   "$(jq -c '.data.versions[0].changed' <<<"$(hist ann --json)")"
mkdir -p "$H/.claude/skills/refunds"; printf 'Refund.\n' >"$H/.claude/skills/refunds/SKILL.md"
mkdir -p "$H/.claude/skills/refunds/node_modules/x"; printf 'big\n' >"$H/.claude/skills/refunds/node_modules/x/i.js"
t "skills change"                      '["skills"]'     "$(jq -c '.data.versions[0].changed' <<<"$(hist ann --json)")"
t "skill node_modules not kept"        "no"             "$( [[ -e "$STATE_DIR/agent-history/ann/5/files/.claude/skills/refunds/node_modules" ]] && echo yes || echo no)"
mkdir -p "$H/.claude/channels/telegram"
printf '{"allowFrom":["1234567890"]}\n' >"$H/.claude/channels/telegram/access.json"
printf 'TELEGRAM_BOT_TOKEN=fixture-not-a-token\n' >"$H/.claude/channels/telegram/.env"
t "channels change"                    '["channels"]'   "$(jq -c '.data.versions[0].changed' <<<"$(hist ann --json)")"
t "channel token never kept"           "no"             "$(grep -rqs TELEGRAM_BOT_TOKEN "$STATE_DIR/agent-history" && echo yes || echo no)"
printf 'You only answer the inbox.\n' >"$H/.claude/CLAUDE.md"
printf '{"model":"opus","effortLevel":"low","permissions":{}}\n' >"$H/.claude/settings.json"
t "two parts in one version"           '["instructions","model","settings"]' "$(jq -c '.data.versions[0].changed' <<<"$(hist ann --json)")"
out=$(hist ann --json)
t "seven versions, newest first"       "7 6 5 4 3 2 1"  "$(jq -r '[.data.versions[].n]|map(tostring)|join(" ")' <<<"$out")"
t "only the newest is current"         "7"              "$(jq '[.data.versions[]|select(.current)][0].n' <<<"$out")"
t "names what is never touched"        "true"           "$(jq '.data.neverTouched|index("memory")!=null' <<<"$out")"

# memory and work change between versions too — a rollback must leave them as they are NOW
printf 'the client now pays on the 10th\n' >"$H/.claude/projects/-work/memory/fact.md"
printf 'draft 2\n' >"$H/work/invoice.txt"
mem_before=$(mem_sum)

# 4. roll back to version 2: setup is exactly version 2, memory unchanged
: >"$SYSTEMCTL_LOG"
out=$(hist ann --to=2 --json)
t "rollback ok"                        "true"           "$(jq '.ok' <<<"$out")"
t "rollback matches version 2"         "true"           "$(jq '.data.matches' <<<"$out")"
t "rollback says memory untouched"     "false"          "$(jq '.data.memoryTouched' <<<"$out")"
t "rollback kept as version 8"         "8"              "$(jq '.data.version' <<<"$out")"
t "running agent restarted"            "true"           "$(jq '.data.restarted' <<<"$out")"
t "restart is the agent's unit"        "1"              "$(grep -c 'restart --no-block 5dive-agent.ann[.]service' "$SYSTEMCTL_LOG")"
staged="$TMP/now"; mkdir -p "$staged"; _ah_stage ann "$staged"
t "diff with version 2 is empty"       ""               "$(diff -r --no-dereference "$staged" "$STATE_DIR/agent-history/ann/2/files" 2>&1)"
t "instructions back"                  "You write the March and April invoices." "$(cat "$H/.claude/CLAUDE.md")"
t "later skill removed"                "no"             "$( [[ -e "$H/.claude/skills/refunds/SKILL.md" ]] && echo yes || echo no)"
t "its node_modules left (never kept)" "yes"            "$( [[ -e "$H/.claude/skills/refunds/node_modules/x/i.js" ]] && echo yes || echo no)"
t "later channel list removed"         "no"             "$( [[ -e "$H/.claude/channels/telegram/access.json" ]] && echo yes || echo no)"
t "channel token left alone"           "yes"            "$( [[ -e "$H/.claude/channels/telegram/.env" ]] && echo yes || echo no)"
t "memory and work bytes unchanged"    "$mem_before"    "$(mem_sum)"
out=$(hist ann --json)
t "rollback named in the list"         "2"              "$(jq '.data.versions[0].rollbackOf' <<<"$out")"

# 5. a rollback is undoable: back to version 7
out=$(hist ann --to=7 --json)
t "undo matches version 7"             "true"           "$(jq '.data.matches' <<<"$out")"
rm -rf "$staged"; mkdir -p "$staged"; _ah_stage ann "$staged"
t "diff with version 7 is empty"       ""               "$(diff -r --no-dereference "$staged" "$STATE_DIR/agent-history/ann/7/files" 2>&1)"
t "channel list is back"               '{"allowFrom":["1234567890"]}' "$(cat "$H/.claude/channels/telegram/access.json")"
t "memory still unchanged"             "$mem_before"    "$(mem_sum)"

# 6. rolling back to what it already is changes nothing
out=$(hist ann --to=7 --json)
t "same version: no change"            "false"          "$(jq '.data.changed' <<<"$out")"
t "same version: no new version"       "9"              "$(jq '.data.version' <<<"$out")"

# 6b. a skill's node_modules and .git survive every rollback: they were never
# kept, so a rollback has no business removing them (quinn, DIVE-9564 it1)
mkdir -p "$H/.claude/skills/tool/node_modules/dep" "$H/.claude/skills/tool/.git/refs/tags"
printf 'Use the tool.\n' >"$H/.claude/skills/tool/SKILL.md"
printf 'module.exports=1\n' >"$H/.claude/skills/tool/node_modules/dep/index.js"
printf 'ref: refs/heads/main\n' >"$H/.claude/skills/tool/.git/HEAD"
excl_sum() { (cd "$H/.claude/skills/tool" && find node_modules .git | sort; cat node_modules/dep/index.js .git/HEAD) | sha256sum; }
excl_before=$(excl_sum)
v_tool=$(jq '.data.current' <<<"$(hist ann --json)")
printf 'Only the inbox, and politely.\n' >"$H/.claude/CLAUDE.md"
hist ann --snap >/dev/null
out=$(hist ann --to="$v_tool" --json)
t "instructions-only rollback matches"  "true"           "$(jq '.data.matches' <<<"$out")"
t "instructions-only: node_modules kept" "yes"           "$( [[ -f "$H/.claude/skills/tool/node_modules/dep/index.js" ]] && echo yes || echo no)"
t "instructions-only: .git kept"       "$excl_before"   "$(excl_sum)"
printf 'Use the tool twice.\n' >"$H/.claude/skills/tool/SKILL.md"
mkdir -p "$H/.claude/skills/extra"; printf 'Extra.\n' >"$H/.claude/skills/extra/SKILL.md"
hist ann --snap >/dev/null
out=$(hist ann --to="$v_tool" --json)
t "skills rollback matches"            "true"           "$(jq '.data.matches' <<<"$out")"
t "skills rollback: SKILL.md back"     "Use the tool."  "$(cat "$H/.claude/skills/tool/SKILL.md")"
t "skills rollback: added skill gone"  "no"             "$( [[ -e "$H/.claude/skills/extra" ]] && echo yes || echo no)"
t "skills rollback: node_modules kept" "yes"            "$( [[ -f "$H/.claude/skills/tool/node_modules/dep/index.js" ]] && echo yes || echo no)"
t "skills rollback: .git kept"         "$excl_before"   "$(excl_sum)"
rm -rf "$staged"; mkdir -p "$staged"; _ah_stage ann "$staged"
t "skills rollback: diff empty"        ""               "$(diff -r --no-dereference "$staged" "$STATE_DIR/agent-history/ann/$v_tool/files" 2>&1)"
touch -d @1 "$H/.claude/skills/tool/SKILL.md"
printf 'Inbox only.\n' >"$H/.claude/CLAUDE.md"; hist ann --snap >/dev/null
hist ann --to="$v_tool" --json >/dev/null
t "unchanged paths are not rewritten"  "1"              "$(stat -c %Y "$H/.claude/skills/tool/SKILL.md")"

# 7. bad input is refused, nothing written
t "--to not a number refused"          "$E_USAGE"       "$(rc_of ann --to=abc)"
t "--to=0 refused"                     "$E_USAGE"       "$(rc_of ann --to=0)"
t "unknown version refused"            "$E_NOT_FOUND"   "$(rc_of ann --to=99)"
t "unknown agent refused"              "$E_NOT_FOUND"   "$(rc_of zed --json)"
t "path outside setup refused"         "1"              "$( (_ah_all_paths() { printf 'skills ../../etc\n'; }; _ah_restore ann 1) >/dev/null 2>&1; echo $?)"

# 8. a stopped agent is not started by a rollback
systemctl() { echo "$*" >>"$SYSTEMCTL_LOG"; [[ "$1" == is-active ]] && echo inactive; return 0; }
: >"$SYSTEMCTL_LOG"
out=$(hist ann --to=1 --json)
t "stopped agent not restarted"        "false"          "$(jq '.data.restarted' <<<"$out")"
t "no restart call"                    "0"              "$(grep -c 'restart' "$SYSTEMCTL_LOG")"

# 9. the minute tick covers every agent; retention keeps the newest N
( JSON_MODE=0; cmd_agent_history --snap --all ) >/dev/null 2>&1
t "tick snapshots bob too"             "yes"            "$( [[ -f "$STATE_DIR/agent-history/bob/1/meta.json" ]] && echo yes || echo no)"
AGENT_HISTORY_KEEP=3
v_pre=$(jq '.data.current' <<<"$(hist ann --json)")
for i in 1 2 3; do printf 'v%s\n' "$i" >"$H/.claude/CLAUDE.md"; hist ann --snap >/dev/null; done
t "retention keeps the newest 3"       "3"              "$(jq '.data.versions|length' <<<"$(hist ann --json)")"
t "oldest pruned, newest kept"         "$((v_pre + 3))"           "$(jq '.data.versions[0].n' <<<"$(hist ann --json)")"
AGENT_HISTORY_KEEP=100

# 10. prose read
prose=$( (JSON_MODE=0; cmd_agent_history ann) 2>/dev/null )
t "prose names the agent"              "Changes to ann (newest first):" "$(head -1 <<<"$prose")"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
