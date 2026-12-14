#!/usr/bin/env bash
# DIVE-10586 isolated unit harness for `5dive agent context <name>`: what a fresh
# Codex thread sends before it reads a message, part by part (box report 3432).
# A fake codex reads the recorder's address out of the `-c` overrides exactly as
# the real one does, and POSTs a request shaped like Codex 0.173's (tools at the
# top level) or 0.153's (tools as an input item). The arms grade the split, the
# isolation (the seat's own files untouched, no sign-in copied, hooks off, no
# recorder or temp dir left behind) and the refusals.
# Run: bash tests/agent_context_unit.sh (no root, no network beyond 127.0.0.1).
# TIER: nightly — ~3s (python recorder per arm); changed-harnesses runs it on its own PR.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
SRC=src
TMP="$(mktemp -d /tmp/agent-context-unit.XXXXXX)"
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh cmd_agent_context.sh; do
  # shellcheck source=/dev/null
  source "$SRC/$f"
done
REGISTRY="$TMP/agents.json"
printf '{"agents":{"cx":{"type":"codex"},"cl":{"type":"claude"}}}\n' >"$REGISTRY"
require_root() { :; }
_actx_as_seat() { shift; "$@"; }          # the harness is the seat
chown() { :; }                             # no root here
export AGENT_HOME_ROOT="$TMP/home" TMPDIR="$TMP/t"; mkdir -p "$TMPDIR"
H="$AGENT_HOME_ROOT/agent-cx"
mkdir -p "$H/.codex/memories" "$H/.codex/sessions/2026" "$H/.agents/skills/use-browser"
printf 'model = "deepseek-v4.1-flash"\n[features]\nhooks = true\n' >"$H/.codex/config.toml"
printf '# Seat\nbe brief\n' >"$H/.codex/AGENTS.md"
printf '{"token":"SECRET"}\n' >"$H/.codex/auth.json"
printf 'old chat\n' >"$H/.codex/sessions/2026/r.jsonl"
cp "$H/.codex/config.toml" "$TMP/config.before"

# The fake codex. It records what it saw, then sends one request to the base_url
# named in the overrides. FAKE_SHAPE picks the Codex request shape.
FAKE="$TMP/codex"; LOG="$TMP/fake.log"
cat >"$FAKE" <<'SH'
#!/usr/bin/env bash
[[ "${1:-}" == --version ]] && { echo "codex-cli 9.9.9"; exit 0; }
log="$FAKE_LOG"; : >"$log"
url=""; prompt=""
for a in "$@"; do
  case "$a" in
    model_providers.*base_url=*) url=$(sed -E 's/.*base_url="([^"]+)".*/\1/' <<<"$a") ;;
  esac
  prompt="$a"
done
printf 'args=%s\n' "$*" >>"$log"
printf 'home=%s\n' "$HOME" >>"$log"
printf 'auth=%s\n' "$([[ -e "$CODEX_HOME/auth.json" ]] && echo yes || echo no)" >>"$log"
printf 'sessions=%s\n' "$([[ -e "$CODEX_HOME/sessions" ]] && echo yes || echo no)" >>"$log"
printf 'agents=%s\n' "$(cat "$CODEX_HOME/AGENTS.md" 2>/dev/null | head -1)" >>"$log"
printf 'skills=%s\n' "$([[ -d "$HOME/.agents/skills/use-browser" ]] && echo yes || echo no)" >>"$log"
printf 'stdin=%s\n' "$(timeout 1 cat | wc -c)" >>"$log"
[[ "${FAKE_SEND:-1}" == 1 ]] || exit 0
python3 - "$url" "$prompt" "${FAKE_SHAPE:-new}" <<'PY'
import json, sys, urllib.request
url, prompt, shape = sys.argv[1], sys.argv[2], sys.argv[3]
tools = [{"type": "function", "name": "exec_command", "description": "x" * 1500},
         {"type": "function", "name": "view_image", "description": "y" * 300}]
inp = [{"type": "message", "role": "developer", "content": [{"type": "input_text", "text": "You are Codex. " + "b" * 17000}]},
       {"type": "message", "role": "developer", "content": [{"type": "input_text", "text": "## Memory\n" + "m" * 5000}]},
       {"type": "message", "role": "user", "content": [{"type": "input_text", "text": "# AGENTS.md instructions\n<INSTRUCTIONS>" + "a" * 30000}]},
       {"type": "message", "role": "user", "content": [{"type": "input_text", "text": "<environment_context>cwd</environment_context>"}]},
       {"type": "message", "role": "user", "content": [{"type": "input_text", "text": prompt}]}]
body = {"model": "deepseek-v4.1-flash", "input": inp}
if shape == "new":
    body["tools"] = tools
else:
    inp.insert(0, {"type": "additional_tools", "role": "developer", "tools": tools})
def post(b):
    r = urllib.request.Request(url + "/responses", data=json.dumps(b).encode(), headers={"content-type": "application/json"})
    urllib.request.urlopen(r, timeout=5).read()
post({"model": "m", "input": [{"type": "message", "role": "user", "content": [{"type": "input_text", "text": "## Memory Writing Agent " + "z" * 9000}]}]})
post(body)
PY
SH
chmod +x "$FAKE"
export AGENT_CONTEXT_CODEX="$FAKE" FAKE_LOG="$LOG"

set +e
PASS=0; FAIL=0
t()  { if [[ "$2" == "$3" ]]; then PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; else FAIL=$((FAIL+1)); printf 'FAIL - %s\n   want: %s\n   got:  %s\n' "$1" "$2" "$3"; fi; }
tc() { if [[ "$3" == *"$2"* ]]; then PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; else FAIL=$((FAIL+1)); printf 'FAIL - %s\n   want substring: %s\n   got: %s\n' "$1" "$2" "${3:0:400}"; fi; }
ctx() { ( cmd_agent_context "$@" ) 2>"$TMP/err"; }
rc_of() { ( cmd_agent_context "$@" ) >/dev/null 2>&1; echo $?; }
part() { jq -r --arg p "$2" '.parts[] | select(.part == $p) | .bytes' <<<"$1"; }

# --- C1 the split, Codex 0.173 shape (tools at the top level) ---------------------
J=$(JSON_MODE=1 ctx cx <<<"a caller's stdin must never reach codex")
t  'C1 a Codex seat is measured' true "$(jq -r .found <<<"$J" 2>/dev/null)"
t  'C1 ...the request carrying the message is the one split, not the memory one' 2 "$(jq -r .requests <<<"$J")"
t  'C1 ...AGENTS.md is its own part' yes "$([[ $(part "$J" 'AGENTS.md (seat + project)') -gt 30000 ]] && echo yes || echo no)"
t  'C1 ...Codex base instructions are their own part' yes "$([[ $(part "$J" 'Codex base instructions') -gt 17000 ]] && echo yes || echo no)"
t  'C1 ...Codex memories are their own part' yes "$([[ $(part "$J" 'Codex memories') -gt 5000 ]] && echo yes || echo no)"
t  'C1 ...tools are their own part' yes "$([[ $(part "$J" 'Tools (schemas)') -gt 1800 ]] && echo yes || echo no)"
t  'C1 ...the message is the message' 22 "$(part "$J" 'The message itself')"
t  'C1 ...two tools, largest first' 'exec_command' "$(jq -r '.tools[0].name' <<<"$J")"
t  'C1 ...the start-up memory request is reported, outside the thread' 1 "$(jq -r '.other_requests | length' <<<"$J")"
t  'C1 ...the parts add up to no more than the request' yes \
   "$([[ $(jq '[.parts[].bytes] | add' <<<"$J") -le $(jq .total_bytes <<<"$J") ]] && echo yes || echo no)"

# --- C2 the isolation ------------------------------------------------------------
tc 'C2 Codex runs on a temp home, not the seat'"'"'s' "home=$TMPDIR/5dive-agent-context." "$(cat "$LOG")"
tc 'C2 ...with the seat'"'"'s own AGENTS.md' 'agents=# Seat' "$(cat "$LOG")"
tc 'C2 ...and its skills' 'skills=yes' "$(cat "$LOG")"
tc 'C2 ...never its sign-in' 'auth=no' "$(cat "$LOG")"
tc 'C2 ...never its chat history' 'sessions=no' "$(cat "$LOG")"
tc 'C2 ...pointed at the recorder by an override' 'model_provider=fivedive_context_recorder' "$(cat "$LOG")"
tc 'C2 ...on 127.0.0.1 only' 'base_url="http://127.0.0.1:' "$(cat "$LOG")"
tc 'C2 ...with hooks off, so nothing on the box runs' 'features.hooks=false' "$(cat "$LOG")"
tc 'C2 ...and nothing on stdin (codex exec waits on an open one)' 'stdin=0' "$(cat "$LOG")"
t  'C2 the seat'"'"'s config.toml is byte-identical' same "$(cmp -s "$TMP/config.before" "$H/.codex/config.toml" && echo same || echo CHANGED)"
t  'C2 no temp dir is left behind' 0 "$(find "$TMPDIR" -maxdepth 1 -name '5dive-agent-context.*' | wc -l)"
sleep 0.3
t  'C2 no recorder is left running' 0 "$(pgrep -f "$TMPDIR/5dive-agent-context" | wc -l)"

# --- C3 the 0.15x shape: tools ride in the input list ------------------------------
J=$(FAKE_SHAPE=old JSON_MODE=1 ctx cx)
t  'C3 an input-item tool list is counted as tools' 2 "$(jq -r .tool_count <<<"$J")"
t  'C3 ...and as the tools part' yes "$([[ $(part "$J" 'Tools (schemas)') -gt 1800 ]] && echo yes || echo no)"

# --- C4 the human table --------------------------------------------------------------
OUT=$(ctx cx)
tc 'C4 the table names the agent and the Codex version' 'fresh thread of cx' "$OUT"
tc 'C4 ...and the version' 'Codex 9.9.9' "$OUT"
tc 'C4 ...prints a total' 'Total' "$OUT"
tc 'C4 ...says the token figure is an estimate' 'an estimate' "$OUT"
tc 'C4 ...and what a much larger provider count means' 'counting something Codex did not send' "$OUT"
tc 'C4 ...and the start-up request outside the thread' 'outside this thread: 1 request' "$OUT"

# --- C5 refusals ------------------------------------------------------------------
t  'C5 a Claude seat is refused, not guessed at' "$E_VALIDATION" "$(rc_of cl)"
ctx cl >/dev/null; tc 'C5 ...saying why' 'Codex seats only' "$(cat "$TMP/err")"
t  'C5 an unknown agent is not found' "$E_NOT_FOUND" "$(rc_of nobody)"
t  'C5 no name is a usage error' "$E_USAGE" "$(rc_of)"
t  'C5 a bad flag is a usage error' "$E_USAGE" "$(rc_of cx --nope)"
t  'C5 a multi-line prompt is refused' "$E_VALIDATION" "$(rc_of cx "--prompt=$(printf 'a\nb')")"
t  'C5 a codex that sends nothing fails, never prints an empty table' "$E_GENERIC" "$(FAKE_SEND=0 rc_of cx)"
FAKE_SEND=0 ctx cx >/dev/null; tc 'C5 ...and says so' 'Codex sent no request carrying the message' "$(cat "$TMP/err")"
t  'C5 ...leaving no temp dir either' 0 "$(find "$TMPDIR" -maxdepth 1 -name '5dive-agent-context.*' | wc -l)"
t  'C5 no codex binary is not-installed' "$E_NOT_INSTALLED" "$(AGENT_CONTEXT_CODEX="$TMP/none" rc_of cx)"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
