#!/usr/bin/env bash
# DIVE-9653 unit harness: a Codex seat gets the 5dive memory store a Claude
# seat gets — `memory add` makes the store on first use, and `memory consolidate`
# distils Codex's own session logs (~/.codex/sessions) with Codex's own CLI.
#
# OFFLINE BY CONSTRUCTION: every distiller here is a stub script or a fake
# `codex` on PATH; nothing reaches a model.
#
# The negative controls are the point:
#   - a Claude-shaped home still REFUSES to have a store invented for it;
#   - a store reached through a link is refused, and nothing lands behind it;
#   - a Claude seat never reads ~/.codex/sessions (it would pay to distil them);
#   - the Codex injected context (AGENTS.md, environment block) never reaches
#     the distiller, while the real turns do.
# Run: bash tests/memory_codex_store_unit.sh
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
SRC=src

TMP="$(mktemp -d /tmp/mem-codex-unit.XXXXXX)"

# shellcheck disable=SC1090
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh; do
  source "$SRC/$f"
done
# shellcheck source=/dev/null
source "$SRC/cmd_memory.sh"
JSON_MODE=0
set +e

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "  ok   — $1"; }
bad()  { FAIL=$((FAIL+1)); echo "  FAIL — $1"; }
check(){ if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (want '$3', got '$2')"; fi; }

ME=$(id -un); ME="${ME#agent-}"
# Never the box's real registry: every arm names its own, or none.
export REGISTRY="$TMP/no-registry.json"
unset FIVEDIVE_MEMORY_DISTILLER
DEFAULT_WORKDIR="/srv/work"

addfact() { # <name> — one atom through the real add path; prints the output
  printf 'Invoices go out in EUR.\n' | ( _memory_add --name="$1" --type=user \
    --description="invoices are in EUR" --no-check="unit fixture" --no-dedup ) 2>&1
}

echo "== a Codex seat gets its store made on first add =="
export HOME="$TMP/codex-home"; mkdir -p "$HOME/.codex"
out=$(addfact invoice-currency); rc=$?
check "memory add succeeds on a Codex seat with no store" "$rc" "0"
STORE="$HOME/.claude/projects/-srv-work/memory"
[ -f "$STORE/user_invoice_currency.md" ] && ok "the atom is in ~/.claude/projects/<workdir slug>/memory" \
  || bad "no atom at $STORE ($out)"
grep -q '\[invoice-currency\]' "$STORE/MEMORY.md" 2>/dev/null && ok "its index line is in the new MEMORY.md" \
  || bad "MEMORY.md has no index line"
check "the store is private to the seat" "$(stat -c %a "$STORE")" "700"
_MEM_HARNESS=""
roots=$(_memory_own_roots)
check "search's own-roots now finds that store" "$roots" "$STORE"

echo "== the registry names the workdir and the type =="
export HOME="$TMP/reg-home"; mkdir -p "$HOME"     # no ~/.codex: only the registry says codex
printf '{"agents":{"%s":{"type":"codex","workdir":"/home/claude/projects"}}}' "$ME" > "$TMP/reg.json"
REGISTRY="$TMP/reg.json"
check "the registry type wins over the home's shape" "$(_memory_seat_harness)" "codex"
addfact reg-fact >/dev/null 2>&1
[ -f "$HOME/.claude/projects/-home-claude-projects/memory/user_reg_fact.md" ] \
  && ok "the slug is the registry workdir's (the one agent create seeds into)" \
  || bad "the store was not made under the registry workdir slug"
REGISTRY="$TMP/no-registry.json"

echo "== NEGATIVE CONTROL: a Claude-shaped home still refuses =="
export HOME="$TMP/claude-home"; mkdir -p "$HOME/.claude"
out=$(addfact should-not-exist); rc=$?
[ "$rc" -ne 0 ] && grep -q 'no memory store found' <<<"$out" \
  && ok "add on a Claude seat with no store still refuses with the heartbeat's no-store text" \
  || bad "a Claude seat had a store invented for it (rc=$rc: $out)"
[ ! -e "$HOME/.claude/projects" ] && ok "and nothing was created" || bad "a Claude seat got ~/.claude/projects"

echo "== NEGATIVE CONTROL: a store behind a link is refused =="
export HOME="$TMP/link-home"; mkdir -p "$HOME/.codex" "$TMP/elsewhere"
ln -s "$TMP/elsewhere" "$HOME/.claude"
_MEM_HARNESS=codex
out=$(addfact via-link); rc=$?
_MEM_HARNESS=""
[ "$rc" -ne 0 ] && ok "add refuses when ~/.claude is a link" || bad "add followed a link (rc=$rc)"
[ -z "$(ls -A "$TMP/elsewhere")" ] && ok "nothing was written behind the link" || bad "files landed behind the link"

echo "== consolidate reads a Codex session log =="
export HOME="$TMP/cx2"; mkdir -p "$HOME/.codex/sessions/2026/11/30"
RO="$HOME/.codex/sessions/2026/11/30/rollout-2026-11-30T10-00-00-0000aaaa-1111-2222-3333-444455556666.jsonl"
mk_rollout() { # <path> [first-user-text]
  python3 - "$1" "${2:-keep invoices in EUR}" <<'PY'
import json, sys
p, first = sys.argv[1], sys.argv[2]
recs = [
  {"type":"session_meta","payload":{"id":"0000aaaa","instructions":"I"*20000}},
  {"type":"response_item","payload":{"type":"message","role":"user","content":[
      {"type":"input_text","text":"# AGENTS.md instructions for /srv/work\nSECRET-ISH-INSTRUCTIONS-MARKER"}]}},
  {"type":"response_item","payload":{"type":"message","role":"user","content":[
      {"type":"input_text","text":"<environment_context>ENV-MARKER</environment_context>"}]}},
  {"type":"response_item","payload":{"type":"message","role":"user","content":[
      {"type":"input_text","text":first}]}},
  {"type":"response_item","payload":{"type":"function_call","name":"shell","call_id":"c1",
      "arguments":json.dumps({"command":["bash","-lc","echo x | 5dive memory add --name=invoice-currency --type=user"]})}},
  {"type":"response_item","payload":{"type":"function_call_output","call_id":"c1","output":"TOOL-OUTPUT-MARKER"}},
  {"type":"response_item","payload":{"type":"message","role":"assistant","content":[
      {"type":"output_text","text":"Recorded: invoices go out in EUR."}]}},
  {"type":"event_msg","payload":{"type":"task_complete"}},
]
with open(p, "w") as fh:
    for r in recs: fh.write(json.dumps(r) + "\n")
PY
}
mk_rollout "$RO"
touch -d '3 hours ago' "$RO"
SEEN="$TMP/distiller-stdin"
cat > "$TMP/stub.sh" <<EOF
#!/usr/bin/env bash
cat > "$SEEN"
printf '%s' '{"atoms":[{"type":"user","name":"owner-time-zone","description":"the owner works in CET","body":"The owner works in CET.","confidence":"high"}]}'
EOF
chmod +x "$TMP/stub.sh"
# A store already holding an atom this session wrote by hand: the distiller
# must be told about it (the prior-atoms preface reads Codex tool calls too).
mkdir -p "$HOME/.claude/projects/-srv-work/memory"
printf '# Memory index\n\n' > "$HOME/.claude/projects/-srv-work/memory/MEMORY.md"
printf -- '---\nname: invoice-currency\ndescription: "invoices are in EUR"\nmetadata:\n  type: user\n---\n\nEUR.\n' \
  > "$HOME/.claude/projects/-srv-work/memory/user_invoice_currency.md"
out=$(_memory_consolidate --harness=codex --distiller="$TMP/stub.sh" 2>&1); rc=$?
check "consolidate --harness=codex exits 0" "$rc" "0"
grep -q 'keep invoices in EUR' "$SEEN" && ok "the user's turn reached the distiller" || bad "the user's turn is missing"
grep -q 'Recorded: invoices go out in EUR.' "$SEEN" && ok "the assistant's turn reached the distiller" || bad "the assistant's turn is missing"
grep -q '\[tool: shell\]' "$SEEN" && ok "a tool call is marked, not dumped" || bad "no tool marker"
grep -qE 'SECRET-ISH-INSTRUCTIONS-MARKER|ENV-MARKER|TOOL-OUTPUT-MARKER' "$SEEN" \
  && bad "injected AGENTS.md / environment / tool output reached the distiller" \
  || ok "AGENTS.md, the environment block and tool output stay out"
grep -q '^- invoice-currency — ' "$SEEN" \
  && ok "the atom the session added by hand is named to the distiller (prior atoms via function_call)" \
  || bad "the prior-atoms preface missed the Codex memory add call"
[ -f "$HOME/.claude/projects/-srv-work/memory/user_owner_time_zone.md" ] && ok "the distilled atom was written" \
  || bad "no distilled atom ($out)"
grep -q "^$(basename "$RO" .jsonl)	" "$HOME/.claude/projects/-srv-work/memory/.consolidated.tsv" \
  && ok "the ledger records the Codex session" || bad "no ledger row for the rollout"
: > "$SEEN"
( _memory_consolidate --harness=codex --distiller="$TMP/stub.sh" ) >/dev/null 2>&1
[ ! -s "$SEEN" ] && ok "a second pass skips the already-distilled log (ledger)" || bad "the log was distilled twice"

echo "== NEGATIVE CONTROL: a Claude seat never reads ~/.codex/sessions =="
: > "$SEEN"
out=$( ( _memory_consolidate --harness=claude --distiller="$TMP/stub.sh" --force ) 2>&1); rc=$?
check "the claude pass itself ran clean (not refused by a held lock)" "$rc" "0"
[ ! -s "$SEEN" ] && ok "--harness=claude does not distil Codex logs" || bad "a Claude pass read the Codex logs"
: > "$SEEN"
( _memory_consolidate --harness=codex --distiller="$TMP/stub.sh" --force ) >/dev/null 2>&1
[ -s "$SEEN" ] && ok "...while the same tree with --harness=codex does (the control is live)" \
  || bad "the codex arm did not run either — the negative above proves nothing"

echo "== its own distiller runs are skipped, even past the 8 KB head =="
export HOME="$TMP/cx3"; mkdir -p "$HOME/.codex/sessions/2026/11/30" "$HOME/.claude/projects/-srv-work/memory"
: > "$HOME/.claude/projects/-srv-work/memory/MEMORY.md"
SELFRO="$HOME/.codex/sessions/2026/11/30/rollout-2026-11-30T11-00-00-self.jsonl"
mk_rollout "$SELFRO" "${_MEM_CONSOLIDATE_PROMPT%%$'\n'*}"
touch -d '3 hours ago' "$SELFRO"
: > "$SEEN"
( _memory_consolidate --harness=codex --distiller="$TMP/stub.sh" ) >/dev/null 2>&1
[ ! -s "$SEEN" ] && ok "a rollout whose prompt is the consolidate prompt (after a 20 KB meta line) is skipped" \
  || bad "the pass distilled its own earlier run"

echo "== the default Codex distiller =="
export HOME="$TMP/cx4"; mkdir -p "$HOME/.codex/sessions/2026/11/30" "$TMP/bin"
mk_rollout "$HOME/.codex/sessions/2026/11/30/rollout-2026-11-30T12-00-00-x.jsonl"
touch -d '3 hours ago' "$HOME"/.codex/sessions/2026/11/30/*.jsonl
cat > "$TMP/bin/codex" <<EOF
#!/usr/bin/env bash
if [ "\$*" = "exec --help" ]; then echo "      --ephemeral"; exit 0; fi
printf '%s\n' "\$*" > "$TMP/codex-argv"
cat >/dev/null
printf '%s' '{"atoms":[{"type":"reference","name":"from-codex-cli","description":"d","body":"b","confidence":"high"}]}'
EOF
chmod +x "$TMP/bin/codex"
OLDPATH="$PATH"; PATH="$TMP/bin:$PATH"
out=$(_memory_consolidate --harness=codex 2>&1); rc=$?
PATH="$OLDPATH"
check "the pass with no --distiller exits 0" "$rc" "0"
argv=$(cat "$TMP/codex-argv" 2>/dev/null)
case "$argv" in
  "exec --skip-git-repo-check --sandbox read-only --color never -c mcp_servers={} --ephemeral")
    ok "it runs codex exec read-only, with no MCP servers and --ephemeral" ;;
  *) bad "unexpected codex argv: '$argv'" ;;
esac
[ -f "$HOME/.claude/projects/-srv-work/memory/reference_from_codex_cli.md" ] \
  && ok "and its answer was written into the store it made" || bad "nothing written ($out)"
[ "$(ls -A "$HOME/.claude/projects" 2>/dev/null)" = "-srv-work" ] \
  && ok "no second store was made" || bad "an extra project dir appeared"

echo
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
