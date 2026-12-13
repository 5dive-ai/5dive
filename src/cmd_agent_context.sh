# -------- agent context (DIVE-10586) --------
#
# "Where did my context go?" A customer's fresh Codex thread answered "Reply
# with READY only." with 133,419 input tokens, half its window, and asked for a
# per-component breakdown (box report 3432). The provider bills what it is sent,
# so the only honest breakdown is the request itself. This verb captures it:
#
#   1. copy the seat's Codex setup (~/.codex minus sessions, logs, databases and
#      sign-in; ~/.agents/skills) into a temp home owned by the seat;
#   2. start a local recorder that answers like a model ("READY") and keeps
#      every request body;
#   3. run that seat's Codex, as the seat, on the copy, pointed at the recorder
#      by `-c` overrides only (the seat's own config.toml is never edited), with
#      its hooks off so nothing on the box is touched;
#   4. split the request that carries the prompt into its parts and print them.
#
# No AI call is made and no token is spent: the recorder is the model. What it
# cannot see is what the provider adds or counts on its side, so a provider that
# reports far more than "total" is counting something Codex did not send.
#
# Codex seats only. A Claude seat's request is built by Claude Code, not by
# anything this box can point at a recorder.

AGENT_CONTEXT_TIMEOUT="${AGENT_CONTEXT_TIMEOUT:-90}"

_actx_home() { printf '%s/agent-%s' "${AGENT_HOME_ROOT:-/home}" "$1"; }
_actx_type() { jq -r --arg n "$1" '.agents[$n].type // "claude"' "$REGISTRY" 2>/dev/null || printf 'claude\n'; }

# Stop the recorder: by the pid it wrote itself, because $! is the subshell
# around runuser and killing that leaves the server running (measured: one
# orphan per run until its own watchdog fired).
_actx_stop() { # <tmp> <bg-pid>
  local p; p=$(cat "$1/cap/pid" 2>/dev/null || true)
  if [[ "$p" =~ ^[0-9]+$ ]]; then kill "$p" 2>/dev/null || true; fi
  kill "$2" 2>/dev/null || true
  wait "$2" 2>/dev/null || true   # 143 by design; set -e must not read it as a failure
  return 0
}

# Run a command as the seat. A seam so the harness can run it as itself.
_actx_as_seat() { local user="$1"; shift; runuser -u "$user" -- "$@"; }

# The recorder: answers /v1/responses with a one-word reply and keeps each
# request body as req<N>.json. Prints its port to <dir>/port once listening.
_actx_recorder_py() {
  cat <<'PY'
import http.server, json, os, sys, threading
out = sys.argv[1]
threading.Timer(float(sys.argv[2]), os._exit, [0]).start()  # never outlives the run
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        self.send_response(200); self.send_header("content-type", "application/json"); self.end_headers()
        self.wfile.write(b'{"object":"list","data":[]}')
    def do_POST(self):
        n = int(self.headers.get("content-length") or 0)
        body = self.rfile.read(n)
        i = len([f for f in os.listdir(out) if f.startswith("req")])
        with open(os.path.join(out, "req%03d.json" % i), "wb") as f:
            f.write(body)
        self.send_response(200); self.send_header("content-type", "text/event-stream"); self.end_headers()
        def ev(o):
            self.wfile.write(("event: %s\ndata: %s\n\n" % (o["type"], json.dumps(o))).encode())
        ev({"type": "response.created", "response": {"id": "r%d" % i}})
        ev({"type": "response.output_item.done", "item": {"type": "message", "role": "assistant", "id": "m%d" % i,
            "content": [{"type": "output_text", "text": "READY"}]}})
        ev({"type": "response.completed", "response": {"id": "r%d" % i,
            "usage": {"input_tokens": 0, "output_tokens": 1, "total_tokens": 1}}})
s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
with open(os.path.join(out, "pid"), "w") as f:
    f.write(str(os.getpid()))
with open(os.path.join(out, "port.tmp"), "w") as f:
    f.write(str(s.server_address[1]))
os.rename(os.path.join(out, "port.tmp"), os.path.join(out, "port"))
s.serve_forever()
PY
}

# Split the captured requests into components. Prints one JSON object.
_actx_breakdown_py() {
  cat <<'PY'
import json, os, sys
cap, prompt = sys.argv[1], sys.argv[2]
reqs = []
for f in sorted(os.listdir(cap)):
    if f.startswith("req") and f.endswith(".json"):
        raw = open(os.path.join(cap, f), "rb").read()
        try:
            reqs.append((len(raw), json.loads(raw)))
        except ValueError:
            pass
def text_of(item):
    c = item.get("content")
    if isinstance(c, str):
        return c
    return "".join(p.get("text", "") for p in (c or []) if isinstance(p, dict))
def jl(o):
    return len(json.dumps(o, ensure_ascii=False).encode())
main = None
for size, d in reqs:
    if any(prompt in text_of(it) for it in (d.get("input") or []) if isinstance(it, dict)):
        main = (size, d)
        break
if main is None:
    print("NOT-FOUND %d" % len(reqs))
    sys.exit(3)
size, d = main
parts = {}
def add(name, n):
    parts[name] = parts.get(name, 0) + n
if d.get("instructions"):
    add("Codex base instructions", len(d["instructions"].encode()))
tools = list(d.get("tools") or [])
if tools:
    add("Tools (schemas)", jl(tools))
for it in d.get("input") or []:
    if not isinstance(it, dict):
        continue
    role, typ, n = it.get("role"), it.get("type"), jl(it)
    if typ != "message":
        add("Tools (schemas)" if "tool" in (typ or "") else "Other (%s)" % typ, n)
        for x in it.get("tools") or []:   # Codex <=0.15x sends tools as an input item
            if isinstance(x, dict):
                tools.append(x)
        continue
    c = it.get("content")
    segs = [c] if isinstance(c, str) else [p.get("text", "") for p in (c or []) if isinstance(p, dict)]
    for s in segs:
        b, t = len(s.encode()), s.lstrip()
        if prompt in s:
            add("The message itself", b)
        elif t.startswith("# AGENTS.md instructions") or "<INSTRUCTIONS>" in t[:200]:
            add("AGENTS.md (seat + project)", b)
        elif t.startswith("<skills_instructions>") or t.startswith("## Skills"):
            add("Skills list", b)
        elif t.startswith("<environment_context>"):
            add("Environment", b)
        elif t.startswith("## Memory") or "<memory" in t[:200]:
            add("Codex memories", b)
        elif t.startswith("You are") and b > 4000:
            add("Codex base instructions", b)
        elif role == "developer":
            add("Developer instructions (dispatcher, permissions)", b)
        else:
            add("Other (%s)" % (role or "?"), b)
tool_list = sorted(({"name": t.get("name") or t.get("server_label") or t.get("type") or "?", "bytes": jl(t)}
                    for t in tools), key=lambda t: -t["bytes"])
others = [{"bytes": s} for s, r in reqs if r is not d]
res = {"found": True, "agent": sys.argv[3], "codex": sys.argv[4], "requests": len(reqs), "total_bytes": size,
       "model": d.get("model"), "tool_count": len(tools), "tools": tool_list[:8], "other_requests": others,
       "parts": sorted(({"part": k, "bytes": v} for k, v in parts.items()), key=lambda p: -p["bytes"])}
if sys.argv[5] == "json":
    print(json.dumps(res)); sys.exit(0)
print("What a fresh thread of %s sends before it reads a message (Codex %s, model %s):" % (res["agent"], res["codex"] or "?", res["model"] or "?"))
print("")
for p in res["parts"] + [{"part": "Total", "bytes": size}]:
    print("  %-50s %8d bytes  ~%d tokens" % (p["part"], p["bytes"], p["bytes"] // 4))
print("")
if tool_list:
    print("Largest tools (%d in all): %s" % (len(tools), ", ".join("%s %d" % (t["name"], t["bytes"]) for t in tool_list[:5])))
if others:
    print("Also sent at start, outside this thread: %d request(s), %d bytes (Codex memories, when they are on)." % (len(others), sum(o["bytes"] for o in others)))
print("")
print("Tokens are bytes / 4, an estimate: the provider counts with its own tokenizer.")
print("A provider that reports far more than the total is counting something Codex did not send.")
PY
}

cmd_agent_context() {
  local name="" prompt="Reply with READY only." cwd=""
  while (( $# )); do
    case "$1" in
      --json) JSON_MODE=1 ;;
      --prompt=*) prompt="${1#*=}" ;;
      --cwd=*) cwd="${1#*=}" ;;
      -h|--help)
        printf 'Usage: 5dive agent context <name> [--prompt=<text>] [--cwd=<dir>] [--json]\n'
        printf '  What a fresh Codex thread of <name> sends before it reads a message, part by part.\n'
        printf '  Runs the seat'"'"'s Codex against a local recorder: no AI call, no tokens.\n'
        return 0 ;;
      -*) fail "$E_USAGE" "unknown flag: $1" ;;
      *) [[ -z "$name" ]] || fail "$E_USAGE" "one agent at a time: 5dive agent context <name>"; name="$1" ;;
    esac
    shift
  done
  [[ -n "$name" ]] || fail "$E_USAGE" "name the agent: 5dive agent context <name>"
  [[ "$name" =~ ^[a-z0-9][a-z0-9_-]{0,63}$ ]] || fail "$E_VALIDATION" "not an agent name: $name"
  [[ "$prompt" != *[[:cntrl:]]* && ${#prompt} -le 400 ]] || fail "$E_VALIDATION" "--prompt takes one line of text, at most 400 characters"
  require_root
  jq -e --arg n "$name" '.agents[$n] != null' "$REGISTRY" >/dev/null 2>&1 \
    || fail "$E_NOT_FOUND" "no agent named ${name} on this box"
  local type; type=$(_actx_type "$name")
  [[ "$type" == codex ]] \
    || fail "$E_VALIDATION" "${name} runs on ${type}; this measures Codex seats only (a ${type} request is built where this box cannot record it)"

  local home user cx
  home=$(_actx_home "$name"); user="agent-${name}"
  [[ -d "$home/.codex" ]] || fail "$E_NOT_FOUND" "${name} has no Codex setup at $home/.codex"
  cx="${AGENT_CONTEXT_CODEX:-$(command -v codex 2>/dev/null)}"
  [[ -n "$cx" && -x "$cx" ]] || fail "$E_NOT_INSTALLED" "no codex binary on this box"
  command -v python3 >/dev/null 2>&1 || fail "$E_NOT_INSTALLED" "python3 is needed to record the request"
  [[ -n "$cwd" ]] || cwd="$home"
  [[ -d "$cwd" ]] || fail "$E_NOT_FOUND" "no such directory: $cwd"

  local tmp; tmp=$(mktemp -d "${TMPDIR:-/tmp}/5dive-agent-context.XXXXXX") || fail "$E_GENERIC" "could not make a temp dir"
  mkdir -p "$tmp/home/.codex" "$tmp/cap"
  # The seat's setup, never its history or its sign-in.
  rsync -a --exclude='/sessions/' --exclude='/archived_sessions/' --exclude='/log/' --exclude='/shell_snapshots/' \
        --exclude='/generated_images/' --exclude='/cache/' --exclude='*.sqlite*' --exclude='auth.json*' \
        --exclude='*.bak' --exclude='*.lock' "$home/.codex/" "$tmp/home/.codex/" 2>/dev/null \
    || { rm -rf "$tmp"; fail "$E_GENERIC" "could not copy ${name}'s Codex setup"; }
  [[ -d "$home/.agents" ]] && rsync -a "$home/.agents/" "$tmp/home/.agents/" 2>/dev/null
  _actx_recorder_py >"$tmp/recorder.py"; _actx_breakdown_py >"$tmp/breakdown.py"
  chown -R "$user" "$tmp" 2>/dev/null || true
  chmod 0700 "$tmp"

  _actx_as_seat "$user" python3 -I "$tmp/recorder.py" "$tmp/cap" "$((AGENT_CONTEXT_TIMEOUT + 15))" >/dev/null 2>&1 &
  local rpid=$! port="" i
  for i in $(seq 1 50); do [[ -s "$tmp/cap/port" ]] && { port=$(cat "$tmp/cap/port"); break; }; sleep 0.1; done
  if [[ -z "$port" ]]; then _actx_stop "$tmp" "$rpid"; rm -rf "$tmp"; fail "$E_GENERIC" "the local recorder did not start"; fi

  local rc=0
  ( cd "$cwd" && _actx_as_seat "$user" env HOME="$tmp/home" CODEX_HOME="$tmp/home/.codex" OPENAI_API_KEY=recorder \
      timeout "$AGENT_CONTEXT_TIMEOUT" "$cx" exec --skip-git-repo-check \
      -c model_provider=fivedive_context_recorder \
      -c "model_providers.fivedive_context_recorder={name=\"recorder\",base_url=\"http://127.0.0.1:${port}/v1\",wire_api=\"responses\"}" \
      -c features.hooks=false \
      "$prompt" ) </dev/null >"$tmp/run.out" 2>&1 || rc=$?
  _actx_stop "$tmp" "$rpid"

  local mode=text ver out
  [[ "${JSON_MODE:-0}" == 1 ]] && mode=json
  ver=$("$cx" --version 2>/dev/null | awk '{print $NF}')
  if ! out=$(python3 -I "$tmp/breakdown.py" "$tmp/cap" "$prompt" "$name" "$ver" "$mode" 2>&1); then
    local why; why=$(tail -c 300 "$tmp/run.out" 2>/dev/null | tr '\n' ' ')
    rm -rf "$tmp"
    fail "$E_GENERIC" "Codex sent no request carrying the message (codex exit ${rc}): ${why}"
  fi
  rm -rf "$tmp"
  printf '%s\n' "$out"
}
