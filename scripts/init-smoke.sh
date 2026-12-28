#!/bin/bash
# init-smoke.sh (DIVE-7337) — take ONE agent type from a fresh box through
# install.sh, `5dive init` (answered on a real terminal) and the agent's first
# reply. harness-smoke (DIVE-7115) stops before sign-in and makes no AI call,
# so it was green on all three things the 2026-10-30 init QA found: a Hermes
# agent dead on arrival (DIVE-7330), Codex/Grok signed out (DIVE-7335) and
# `agent list` broken on 22.04 (DIVE-7331).
#
#   init-smoke.sh list-cells                 print every cell this smoke runs
#   init-smoke.sh run <cell> <os-label>      run the arm (inside the smoke container)
#
# `run` expects docker/harness-smoke.Dockerfile, booted, with the tree staged at
# /opt/5dive-bundle and the driver at /usr/local/sbin/init-smoke-drive. The key
# comes in $INIT_SMOKE_KEY. It writes /init-smoke-result.json; result is pass,
# fail, or skip (no test key, or a test key out of credit or quota: install and init
# still ran, and the reply was not asked or not graded). A red names the cell, the OS and the step:
#
#   install-5dive  install.sh from the tree under test did not finish
#   init           `5dive init` stopped, asked something unexpected, or failed
#   pin            the seat could not be put on the cheapest model
#   reply          the agent's own answer never arrived, or was wrong
#   webchat        (openclaw, codex, hermes) a 5dive app chat message got no answer, or a wrong one,
#                  or one was answered while the web chat was still off (negative control)
#   readme         (claude on 24.04) a command the README shows failed on this box
#                  (DIVE-7370, scripts/init-smoke-readme.py; it runs on a skipped
#                  reply too, since most README commands need no model)
#
# The reply is graded on the agent's TEXT: it is asked a sum and must answer
# it. The self-check and `agent list` both said ready on the dead Hermes seat.
set -uo pipefail

STEP="" CELL="" OS="" DETAIL=""
RESULT=/init-smoke-result.json
NAME=my-agent
PLACEHOLDER=0

# cell -> type, provider key, init answers. Sign-in-only paths (ChatGPT, Grok)
# stay manual: they need a person at a browser.
CELLS=(claude openclaw hermes-sandboxed hermes-standard codex)

list_cells() { printf '%s\n' "${CELLS[@]}"; }

cell_type() { printf '%s' "${1%%-*}"; }

# The key family each cell's provider bills: the workflow passes the matching
# repo secret. DIVE-7417: Hermes and Codex run on the capped OpenRouter test
# key, on OR_MODEL (never a Claude model through OpenRouter).
cell_key() { case "$1" in codex|hermes-*) printf openrouter ;; *) printf anthropic ;; esac; }
OR_MODEL=openai/gpt-6-luna

json_str() { python3 -c 'import json,sys; print(json.dumps(sys.argv[1]))' "$1"; }

finish() {
  local result="$1"
  printf '{"cell":%s,"os":%s,"step":%s,"result":%s,"detail":%s}\n' \
    "$(json_str "$CELL")" "$(json_str "$OS")" "$(json_str "$STEP")" \
    "$(json_str "$result")" "$(json_str "$DETAIL")" > "$RESULT"
  echo "INIT-SMOKE ${result^^} cell=$CELL os=$OS${STEP:+ step=$STEP}${DETAIL:+: $DETAIL}" >&2
  [[ "$result" == fail ]] && exit 1
  exit 0
}

step() { STEP="$1"; echo; echo "=== [$CELL / $OS] $STEP"; }

# init's answers, as a person picks them: by the label on the menu line.
steps_json() {
  local cell="$1" type label auth="" provider="" key="" model="" channel=1 iso=""
  type=$(cell_type "$cell")
  case "$type" in
    claude)   label="Claude Code"; auth="Anthropic API key"; key="Anthropic API key" ;;
    codex)    label="Codex"; auth="OpenRouter"; key="openrouter API key"; model="$OR_MODEL"; channel=0 ;;
    openclaw) label="OpenClaw"; provider="Anthropic"; key="anthropic API key" ;;
    hermes)   label="Hermes"; provider="OpenRouter"; key="openrouter API key" ;;
  esac
  case "$cell" in
    hermes-sandboxed) iso="Sandboxed" ;;
    hermes-standard)  iso="Standard" ;;
  esac
  python3 - "$label" "$auth" "$provider" "$key" "$model" "$channel" "$iso" <<'PY'
import json, re, sys
label, auth, provider, key, model, channel, iso = sys.argv[1:8]
menu = r'[\s\S]*?Choose \[\d+\]: '
s = [{'wait': 'Pick an agent type:' + menu, 'pick': label}]
# The agent tool installs between the type pick and the next prompt.
if auth:
    s.append({'wait': 'How should ' + label + ' authenticate\\?' + menu, 'pick': auth, 'secs': 1500})
else:
    s.append({'wait': 'Choose a provider for ' + label + ':' + menu, 'pick': provider, 'secs': 1500})
s.append({'wait': re.escape(key) + ': ', 'secret': True})
if model:
    s.append({'wait': r'Model \[[^\]]*\]: ', 'send': model + '\n'})
s.append({'wait': r'Agent name \[my-agent\]: ', 'send': '\n', 'secs': 600})
if channel == '1':
    s.append({'wait': r'Where do you want to talk to [a-z0-9-]+\?' + menu, 'pick': 'Terminal only'})
if iso:
    s.append({'wait': 'Pick isolation:' + menu, 'pick': iso})
else:
    s.append({'wait': 'Pick isolation:' + menu, 'send': '\n'})
s.append({'wait': r'Ready to create [a-z0-9-]+\?' + menu, 'pick': 'Create agent'})
# DIVE-7369: the last question, after the agent is made (so behind the create).
s.append({'wait': r'Turn on nightly updates\?' + menu, 'pick': 'Turn on', 'secs': 1200})
print(json.dumps(s, indent=1))
PY
}

seat_up() {
  local unit="5dive-agent@${NAME}.service" _
  for _ in $(seq 1 60); do
    systemctl is-active --quiet "$unit" \
      && sudo -u "agent-${NAME}" tmux has-session -t "agent-${NAME}" 2>/dev/null && return 0
    sleep 3
  done
  return 1
}

# What an AI account says when the test key has no money left (DIVE-7355,
# DIVE-7417, DIVE-8705): Anthropic, OpenRouter's 402, OpenRouter's monthly key
# cap (403), and Hermes' own wording of either.
# DIVE-10488: the claude cells sign in with a subscription token, and a spent
# quota reads "You've hit your weekly limit · resets ..." / "Usage limit
# reached": funding too, so those words skip as well (QUOTA_RE names them, to
# word the skip).
# DIVE-10793: OpenClaw words an empty Anthropic balance as "anthropic
# (claude-haiku-5-5) returned a billing error — check your account's balance
# ..."; the pane wraps after "check", so only the first line's words match.
QUOTA_RE='hit your [a-z0-9 -]*limit|usage limit reached'
CREDIT_RE='credit balance is too low|insufficient credits|requires more credits|key limit exceeded|out of credits|credits, or account entitlement is exhausted|hit your [a-z0-9 -]*limit|usage limit reached|returned a billing error'

# DIVE-11930: the cheapest models get a sum wrong now and then (1063 for
# 443 + 520), and one such answer refused three nightly releases although
# install, init, pin and the round trip had all worked. A reply that IS a number,
# but the wrong one, earns ONE new sum. No reply, an error, any other text, or a
# second wrong number is red as before.
# new_sum [<number>...]: sets the caller's a, b and want; want is none of the
# numbers given, so a late first answer can never pass as the second one.
new_sum() {
  while :; do
    a=$((RANDOM % 400 + 100)) b=$((RANDOM % 400 + 500)) want=$((a + b))
    [[ " $* " == *" $want "* ]] || return 0
  done
}

# wrong_number <text>: prints the number when the last line of <text> is a number
# and nothing else. Call it only after the right sum was not found.
wrong_number() {
  local line
  line=$(grep -v '^[[:space:]]*$' <<<"$1" | tail -1)
  [[ "$line" =~ ^[[:space:]*]*([0-9][0-9,]*)[[:space:]*.]*$ ]] || return 1
  printf '%s' "${BASH_REMATCH[1]//,/}"
}

show_seat() {
  echo "--- pane (agent-$NAME) ---"
  sudo -u "agent-${NAME}" tmux capture-pane -p -t "agent-${NAME}" 2>/dev/null | grep -v '^[[:space:]]*$' | tail -30 || true
  echo "--- journal (5dive-agent@$NAME) ---"
  journalctl -u "5dive-agent@${NAME}" --no-pager -n 40 2>/dev/null || true
  echo "--- agent list ---"
  5dive agent list 2>&1 | tail -5 || true
}

# The cheapest model, set before the first message: a night costs cents.
pin_model() {
  local type="$1" haiku out rc=0
  haiku=$(sed -n '/^model_latest()/,/^}/p' "$(command -v 5dive)" \
    | sed -n 's/^[[:space:]]*haiku)[[:space:]]*printf .%s. "\([^"]*\)".*/\1/p' | head -1)
  [[ -n "$haiku" ]] || { DETAIL="could not read the haiku model id from the installed CLI"; return 1; }
  case "$type" in
    claude)
      # `config set` restarts the seat a moment AFTER it returns. Wait for that
      # restart, or the question goes to the old session and the restart kills
      # it mid-reply (10-30: "tmux session not found", DIVE-7353).
      local inv
      inv=$(systemctl show -p InvocationID --value "5dive-agent@${NAME}.service" 2>/dev/null)
      out=$(5dive agent config "$NAME" set model=haiku 2>&1) || rc=$?
      if (( rc == 0 )); then
        local _
        for _ in $(seq 1 90); do
          [[ "$(systemctl show -p InvocationID --value "5dive-agent@${NAME}.service" 2>/dev/null)" != "$inv" ]] && break
          sleep 1
        done
        [[ "$(systemctl show -p InvocationID --value "5dive-agent@${NAME}.service" 2>/dev/null)" != "$inv" ]] \
          || { out+=$'\n'"the seat was not restarted within 90s of the model pin"; rc=1; }
      fi ;;
    codex)
      # init already chose OR_MODEL; pinned again the way a person switches models.
      out=$(5dive agent config "$NAME" set "model=$OR_MODEL" 2>&1) || rc=$? ;;
    openclaw)
      # openclaw's own CLI, as the seat user, as a person would. DIVE-7911: the
      # restart below used to copy the account's Sonnet back over this pin, and
      # the seat's turns went out as claude-sonnet-5-5; seat_model_arm grades it.
      out=$(sudo -u "agent-${NAME}" -H env "PATH=/home/claude/.local/bin:/usr/local/bin:/usr/bin:/bin" \
        openclaw models set "anthropic/$haiku" 2>&1) || rc=$?
      (( rc == 0 )) && { systemctl restart "5dive-agent@${NAME}" || rc=$?; } ;;
    hermes)
      # The shared config.yaml is authoritative: the seat's start seeds its own
      # copy from it on every boot (bin/5dive-agent-start, seed_one content).
      # Edited as text, so a hermes that cannot run still gets its pin and the
      # reply step, not this one, names what is wrong.
      out=$(python3 - "/home/claude/.hermes/config.yaml" "$OR_MODEL" <<'PY' 2>&1
import re, sys
p, m = sys.argv[1:3]
# DIVE-7417: the Hermes cells run on OpenRouter.
lines = open(p).read().split('\n')
inm, done = False, False
for i, l in enumerate(lines):
    if re.match(r'^model:\s*$', l):
        inm = True; continue
    if inm and re.match(r'^\S', l):
        break
    if inm and re.match(r'^\s+default:', l):
        lines[i] = re.sub(r'default:.*', 'default: ' + m, l); done = True
if not done:
    sys.exit('no model.default in ' + p)
open(p, 'w').write('\n'.join(lines))
print('model.default = ' + m)
PY
) || rc=$?
      (( rc == 0 )) && { systemctl restart "5dive-agent@${NAME}" || rc=$?; } ;;
  esac
  printf '%s\n' "$out" | tail -5
  (( rc == 0 )) || { DETAIL="$type model pin exited $rc: $(printf '%s' "$out" | tail -1)"; return 1; }
  echo "pinned $type to the cheapest model ($haiku for Anthropic, $OR_MODEL on OpenRouter)"
}

# DIVE-7349: the 5dive app chat on hermes and openclaw seats. A message is left
# where the control plane leaves one (the seat's dashboard inbox) and graded on
# what the seat's dashboard bridge posts back. The control plane itself is not
# in the container, so a stand-in on loopback answers the bridge's calls and
# records the reply: everything from the inbox to the outbound POST is real,
# the seat's gateway and model included.
# DIVE-7417 found the hermes gateway up but loading no 5dive platform ("No
# messaging platforms enabled"), and the app turned the Hermes web chat off.
# DIVE-7833: graded again; on a red, hermes_webchat_why shows the gateway's own
# view (plugin link, plugins.enabled, which FIVEDIVE_* names its .env holds).
# DIVE-7724: codex too. Its dashboard adapter is the same plugin, run by the
# Codex dispatcher, so it reads the same .env and drains the same inbox. A Codex
# seat whose ~/.claude is not its own crash-looped that adapter for 14.5 h
# unseen, because this arm was openclaw only.
# DIVE-7911: the model the openclaw seat runs on after the pin and its restart,
# read from the key a turn's model comes from (agents.defaults.model.primary in
# the seat's own openclaw.json), so a pin the boot overwrites fails here, at pin.
seat_model_arm() {
  local home cfg got want
  home=$(getent passwd "agent-${NAME}" | cut -d: -f6)
  cfg="$home/.openclaw/openclaw.json"
  want="anthropic/$(sed -n '/^model_latest()/,/^}/p' "$(command -v 5dive)" \
    | sed -n 's/^[[:space:]]*haiku)[[:space:]]*printf .%s. "\([^"]*\)".*/\1/p' | head -1)"
  got=$(jq -r '(.agents.defaults.model) as $m
    | if ($m|type) == "object" then ($m.primary // "")
      elif ($m|type) == "string" then $m else "" end' "$cfg" 2>/dev/null)
  echo "seat model after the pin and restart: ${got:-<none>} (pinned $want)"
  [[ "$got" == "$want" ]] && return 0
  DETAIL="the openclaw seat was pinned to $want, but after its restart it runs ${got:-no model} ($cfg)"
  return 1
}

# DIVE-7911: the model the turn itself went out on. openclaw names it in a
# refused turn ("anthropic (claude-sonnet-5-5) returned a billing error") and in
# the seat's session transcripts; a Sonnet there means the pin did not hold.
turn_model_arm() {
  local out="$1" home seen
  home=$(getent passwd "agent-${NAME}" | cut -d: -f6)
  seen=$( { printf '%s\n' "$out"; cat "$home"/.openclaw/agents/*/sessions/*.jsonl 2>/dev/null; } \
    | grep -oE 'claude-(opus|sonnet|haiku|fable)-[0-9]+(-[0-9]+)?' | sort | uniq -c | tr -s ' ' | tr '\n' ';')
  echo "models named by the turn (reply + session transcripts): ${seen:-none}"
  [[ "$seen" != *claude-sonnet* && "$seen" != *claude-opus* ]] && return 0
  STEP=pin DETAIL="the openclaw seat is pinned to Haiku, but its turn went out on another model: $seen"
  return 1
}

cell_has_webchat() { case "$(cell_type "$1")" in openclaw|codex|hermes) return 0 ;; *) return 1 ;; esac; }

FAKE_API_PORT=18999
start_fake_api() {
  python3 - "$FAKE_API_PORT" /tmp/webchat-replies.jsonl >/tmp/fake-api.log 2>&1 <<'PY' &
import http.server, json, sys, time, urllib.parse
port, log = int(sys.argv[1]), sys.argv[2]
class H(http.server.BaseHTTPRequestHandler):
    def _ok(self, obj):
        b = json.dumps(obj).encode()
        self.send_response(200); self.send_header('content-type', 'application/json')
        self.send_header('content-length', str(len(b))); self.end_headers(); self.wfile.write(b)
    def _route(self):
        u = urllib.parse.urlparse(self.path)
        n = int(self.headers.get('content-length') or 0)
        body = self.rfile.read(n) if n else b''
        if u.path == '/server/messages/pending':
            # A long poll waits like the real one, so the bridge does not spin.
            wait = int(urllib.parse.parse_qs(u.query).get('wait', ['0'])[0] or 0)
            time.sleep(min(wait, 20)); return self._ok({'pending': []})
        if u.path == '/server/messages/pending/ack': return self._ok({'ok': True, 'acked': 0})
        if u.path == '/server/messages/event':
            with open(log, 'a') as f: f.write(body.decode() + '\n')
            return self._ok({'id': 1})
        return self._ok({})
    do_GET = do_POST = _route
    def log_message(self, *a): pass
http.server.ThreadingHTTPServer(('127.0.0.1', port), H).serve_forever()
PY
}

# drop_inbox <inbox> <text>: the shelld drop contract, a temp name then a rename to *.json.
drop_inbox() {
  jq -cn --arg t "$2" '{text: $t, chat_id: "dashboard"}' \
    | sudo -u "agent-${NAME}" bash -c 'mkdir -p "$1" && cat > "$1/.m.tmp" && mv "$1/.m.tmp" "$1/m.json"' _ "$1"
}

# DIVE-7833: what the hermes gateway was given, never a value from its .env.
hermes_webchat_why() {
  local home="$1"
  echo "--- hermes web chat wiring ---"
  ls -la "$home/.hermes/plugins/" 2>&1 | tail -5
  readlink -f "$home/.hermes/plugins/fivedive" 2>&1
  ls -la "$(readlink -f "$home/.hermes/plugins/fivedive")" 2>&1 | head -8
  sed -n '/^plugins:/,/^[^ ]/p' "$home/.hermes/config.yaml" 2>&1 | head -12
  echo ".env names: $(sed -n 's/^\([A-Z_]*\)=.*/\1/p' "$home/.hermes/.env" 2>/dev/null | tr '\n' ' ')"
  ls -laR "$home/.hermes/channels" 2>&1 | head -20
  ps -eo user,pid,args 2>/dev/null | grep -E 'hermes|server.ts' | grep -v grep | cut -c1-200
  for f in gateway-fallback.log logs/gateway.log logs/errors.log; do
    [[ -r "$home/.hermes/$f" ]] && { echo "--- hermes $f ---"; tail -25 "$home/.hermes/$f"; }
  done
  return 0
}

# webchat_sum <inbox> <seat home>: a sum through the web chat, answered; a wrong
# number earns one new sum (DIVE-11930).
webchat_sum() {
  local inbox="$1" home="$2" a b want _ approvals bodies recent seen said first=""
  webchat_bodies() { jq -r '.body // empty' "$@" 2>/dev/null; }
  new_sum
  while :; do
    drop_inbox "$inbox" "What is $a + $b? Reply with only the number."
    for _ in $(seq 1 100); do
      grep -q . /tmp/webchat-replies.jsonl 2>/dev/null && break
      sleep 3
    done
    # DIVE-7833: a hermes gateway keeps Hermes' approval step (DIVE-7592: only the
    # pane runs approve-all), so the model's first command can come back as "needs
    # your OK ... Reply /approve". The owner answers in the same chat; so does this
    # arm, at most twice, and the sum must still arrive. That grades the approval
    # round trip through the web chat as well.
    # Each reply body is captured first and matched from a herestring: no writer
    # process piped into grep -q (tests/epipe_corpus_guard_unit.sh, B3).
    approvals=0
    bodies=$(webchat_bodies /tmp/webchat-replies.jsonl)
    recent=$bodies; (( ${#recent} > 2000 )) && recent=${recent: -2000}
    while (( approvals < 2 )) && ! grep -qw -- "$want" <<<"$bodies" && grep -q '/approve' <<<"$recent"; do
      approvals=$((approvals + 1))
      echo "web chat: the agent asked for approval; answering /approve in the chat ($approvals)"
      seen=$(wc -l < /tmp/webchat-replies.jsonl)
      drop_inbox "$inbox" "/approve"
      for _ in $(seq 1 100); do
        if (( $(wc -l < /tmp/webchat-replies.jsonl) > seen )); then
          bodies=$(webchat_bodies /tmp/webchat-replies.jsonl)
          grep -qw -- "$want" <<<"$bodies" && break
          recent=$(tail -n +"$((seen + 1))" /tmp/webchat-replies.jsonl | webchat_bodies)
          grep -q '/approve' <<<"$recent" && break
        fi
        sleep 3
      done
    done
    echo "--- web chat replies ---"; cat /tmp/webchat-replies.jsonl
    if ! grep -q . /tmp/webchat-replies.jsonl; then
      # DIVE-7417: on hermes the answer comes from its gateway; show why it is not up.
      [[ "$(cell_type "$CELL")" == hermes ]] && hermes_webchat_why "$home"
      DETAIL="a web chat message got no reply in 300s"; return 1
    fi
    bodies=$(webchat_bodies /tmp/webchat-replies.jsonl)
    grep -qw -- "$want" <<<"$bodies" && { echo "the web chat answered $want"; return 0; }
    DETAIL="web chat: asked $a + $b, the reply did not say $want: $(tail -1 <<<"$bodies" | cut -c1-300)${first:+ (and before that: $first)}"
    [[ -z "$first" ]] && said=$(wrong_number "$bodies") || return 1
    first="asked $a + $b, answered $said"
    echo "web chat: wrong number ($first, not $want); asking one new sum"
    new_sum "$want" "$said"
    : > /tmp/webchat-replies.jsonl
  done
}

webchat_arm() {
  local home inbox a b out
  home=$(getent passwd "agent-${NAME}" | cut -d: -f6)
  start_fake_api
  : > /tmp/webchat-replies.jsonl
  # DIVE-7724: the install -d below would hand a root-owned ~/.claude back to the
  # seat and hide the crash loop it causes, so the owner is graded first.
  if [[ -d "$home/.claude" ]] && [[ "$(stat -c %U "$home/.claude")" != "agent-${NAME}" ]]; then
    DETAIL="$home/.claude is owned by $(stat -c %U "$home/.claude"), not agent-${NAME}: the app chat adapter cannot make its inbox"
    return 1
  fi
  # The bridge's own override file (plugins/dashboard/server.ts reads it at boot).
  install -d -o "agent-${NAME}" -m 700 "$home/.claude" "$home/.claude/channels" "$home/.claude/channels/dashboard"
  printf 'DASHBOARD_API_BASE=http://127.0.0.1:%s\nCONNECTORD_TOKEN=init-smoke-not-a-token\n' "$FAKE_API_PORT" \
    > "$home/.claude/channels/dashboard/.env"
  chown "agent-${NAME}" "$home/.claude/channels/dashboard/.env"
  inbox="$home/.claude/channels/dashboard/agent-inbox"
  # DIVE-7387 negative control: the same drop with the web chat still off must
  # go unanswered, so the answer below came through the web chat and nothing else.
  a=$((RANDOM % 400 + 100)) b=$((RANDOM % 400 + 500))
  drop_inbox "$inbox" "What is $a + $b? Reply with only the number."
  sleep 30
  if grep -q . /tmp/webchat-replies.jsonl; then
    DETAIL="negative control: with the web chat off, a dropped message was still answered: $(jq -r '.body // empty' /tmp/webchat-replies.jsonl | tail -1 | cut -c1-300)"
    return 1
  fi
  # Unanswered, as it should be; gone before the bridge's first look at the inbox.
  rm -f "$inbox/m.json"
  echo "control: with the web chat off, a message asking $a + $b got no reply in 30s"
  out=$(5dive agent config "$NAME" set channels=dashboard 2>&1) || {
    DETAIL="agent config set channels=dashboard failed: $(printf '%s' "$out" | tail -1)"; return 1; }
  printf '%s\n' "$out" | tail -5
  seat_up || { DETAIL="the seat did not come back up with the web chat on"; return 1; }
  sleep 20
  webchat_sum "$inbox" "$home"
}

# first_openclaw_sum <inbox>: the first seat, asked while the second one runs; a
# wrong number earns one new sum (DIVE-11930).
first_openclaw_sum() {
  local inbox="$1" a b want _ bodies said first=""
  new_sum
  while :; do
    : > /tmp/webchat-replies.jsonl
    drop_inbox "$inbox" "What is $a + $b? Reply with only the number."
    bodies=""
    for _ in $(seq 1 100); do
      bodies=$(jq -r '.body // empty' /tmp/webchat-replies.jsonl 2>/dev/null)
      grep -qw -- "$want" <<<"$bodies" && break
      sleep 3
    done
    echo "--- web chat replies (first agent, second running) ---"; cat /tmp/webchat-replies.jsonl
    grep -qw -- "$want" <<<"$bodies" && return 0
    DETAIL="with a second openclaw agent running, the first one's web chat did not answer $a + $b${first:+ (and before that: $first)}"
    [[ -z "$first" ]] && said=$(wrong_number "$bodies") || return 1
    first="asked $a + $b, answered $said"
    echo "first openclaw agent: wrong number ($first, not $want); asking one new sum"
    new_sum "$want" "$said"
  done
}

# DIVE-8294: a second OpenClaw agent on the same box answers too, and the
# first still does. Before per-seat gateway ports both bound 127.0.0.1:18789
# and the second never answered (seen live on DIVE-8283's arm). Same account as
# the first seat, same web chat, both asked after both gateways are up.
second_openclaw_arm() {
  local first="$NAME" second="${NAME}-two" prof out rc=0 p1 p2 _
  prof=$(jq -r --arg n "$first" '.agents[$n].authProfile // empty' /var/lib/5dive/agents.json 2>/dev/null)
  out=$(5dive agent create "$second" --type=openclaw ${prof:+--auth-profile="$prof"} </dev/null 2>&1) || rc=$?
  printf '%s\n' "$out" | tail -5
  (( rc == 0 )) || { DETAIL="a second openclaw agent could not be created (exit $rc): $(printf '%s' "$out" | tail -1)"; return 1; }
  p1=$(sed -n 's/^AGENT_OPENCLAW_PORT=//p' "/var/lib/5dive/agents.d/${first}.env")
  p2=$(sed -n 's/^AGENT_OPENCLAW_PORT=//p' "/var/lib/5dive/agents.d/${second}.env")
  echo "gateway ports: $first=${p1:-none} $second=${p2:-none}"
  [[ -n "$p1" && -n "$p2" && "$p1" != "$p2" ]] \
    || { DETAIL="the two openclaw agents were not given two gateway ports ($first=${p1:-none}, $second=${p2:-none})"; return 1; }
  NAME="$second"
  seat_up || { DETAIL="the second openclaw agent's seat did not come up"; return 1; }
  pin_model openclaw || return 1
  seat_up || { DETAIL="the second openclaw agent did not come back up after the model pin"; return 1; }
  webchat_arm || { DETAIL="second openclaw agent: $DETAIL"; return 1; }
  out=$(ss -ltn 2>/dev/null) || true
  grep -E ":(${p1}|${p2}) " <<<"$out" || true
  # The first seat, asked again with the second one's gateway up.
  NAME="$first"
  local inbox home
  home=$(getent passwd "agent-${NAME}" | cut -d: -f6)
  inbox="$home/.claude/channels/dashboard/agent-inbox"
  first_openclaw_sum "$inbox" || return 1
  echo "both openclaw agents answered (gateway ports $p1 and $p2)"
}

# DIVE-7370: every `5dive` command the README shows, run for real on this box.
# One cell is enough (they share the CLI); Claude Code on 24.04 is the README's
# own quickstart. The tree's README is staged at /opt/init-smoke-README.md.
# DIVE-7451: speech-to-text is offered on first use, never installed unasked.
# After init: nothing is installed, the agent's box-wide instructions carry the
# offer, and `--status` says to ask. Then the owner's yes, as the agent runs it
# (`--on`, `--wait`), and a spoken clip is heard on THIS box (local backend
# forced, and no OpenRouter key here, so nothing else could hear it). Prints the
# measured cost: install time from the yes, disk, and whisper's peak memory.
voice_arm() {
  local t0 t1 st heard vlog=/var/lib/5dive/voice-auto.log
  if [[ -x /usr/local/bin/5dive-transcribe ]] || jq -e 'any(.[]?; .plugin == "voice")' /var/lib/5dive/plugins/installed.json >/dev/null 2>&1 \
     || systemctl is-active --quiet 5dive-voice-auto-setup 2>/dev/null; then
    DETAIL="init installed voice although nobody asked for it"; return 1
  fi
  grep -qF '<!-- 5dive:voice-offer:begin' /home/claude/projects/CLAUDE.md \
    || { DETAIL="projects/CLAUDE.md has no voice-offer block, so the agent would never ask"; return 1; }
  st=$(5dive plugin auto-voice --status 2>&1 | tail -1)
  echo "voice: before the yes: $st"
  grep -q 'voice: ask' <<<"$st" && grep -qF 'Install speech-to-text on your server?' <<<"$st" \
    || { DETAIL="a fresh box's status does not say to ask: $st"; return 1; }
  t0=$(date +%s)
  local out
  out=$(5dive plugin auto-voice --on 2>&1) || { DETAIL="auto-voice --on failed: $out"; tail -30 "$vlog" 2>/dev/null; return 1; }
  echo "voice: yes: $(tail -1 <<<"$out")"
  out=$(5dive plugin auto-voice --wait --timeout=1200 2>&1) \
    || { DETAIL="voice setup did not finish in 20 minutes: $out"; tail -30 "$vlog" 2>/dev/null; return 1; }
  t1=$(date +%s)
  [[ -x /usr/local/bin/5dive-transcribe ]] || { DETAIL="--wait said ready but there is no 5dive-transcribe"; return 1; }
  # Wait for the warm model to answer, then hear a clip spoken by edge-tts.
  for i in $(seq 1 60); do curl -fs -o /dev/null http://127.0.0.1:8765/health 2>/dev/null && break; sleep 2; done
  local clip=/tmp/voice-arm.mp3
  /home/claude/.venv/bin/edge-tts --text "Please water the green plants on Friday morning." --write-media "$clip" >/dev/null 2>&1 \
    || { DETAIL="edge-tts could not make the test clip"; return 1; }
  heard=$(timeout 180 5dive-transcribe --backend=local --lang=en "$clip" 2>&1) || true
  echo "voice: heard on this box: $heard"
  grep -qi 'plants' <<<"$heard" && grep -qi 'friday' <<<"$heard" \
    || { DETAIL="the box's own whisper did not hear the clip: $heard"; return 1; }
  grep -qx 'choice=on' /var/lib/5dive/voice-auto && grep -qx 'source=owner' /var/lib/5dive/voice-auto \
    || { DETAIL="the yes was not recorded as the owner's: $(tr '\n' ' ' < /var/lib/5dive/voice-auto 2>/dev/null)"; return 1; }
  local venv hf apt_kb pkgs pid hwm
  venv=$(du -sm /home/claude/.venv 2>/dev/null | cut -f1)
  hf=$(du -sm /home/claude/.cache/huggingface /root/.cache/huggingface 2>/dev/null | awk '{s+=$1} END{print s+0}')
  pkgs=$(awk '/^Commandline:.*install.*ffmpeg/{f=1; next} f && /^Install:/{print; exit}' /var/log/apt/history.log 2>/dev/null \
    | sed 's/^Install: //; s/([^)]*)//g; s/,/ /g')
  apt_kb=0
  [[ -n "$pkgs" ]] && apt_kb=$(dpkg-query -W -f '${Installed-Size}\n' $pkgs 2>/dev/null | awk '{s+=$1} END{print s+0}')
  pid=$(systemctl show -p MainPID --value whisper-service 2>/dev/null)
  hwm=$(awk '/^VmHWM:/{print int($2/1024)}' "/proc/$pid/status" 2>/dev/null)
  echo "VOICE-COST install=$(( t1 - t0 ))s disk: venv=${venv}MB model=${hf}MB apt=$(( apt_kb / 1024 ))MB total=$(( venv + hf + apt_kb / 1024 ))MB whisper_peak_rss=${hwm:-?}MB"
}

cell_has_readme() { [[ "$1" == claude && "$2" == ubuntu-24.04 ]]; }

# readme_arm [--no-model]: --no-model when the seat cannot answer (no key, or
# a key out of credit); the runner then skips the commands that need a reply.
readme_arm() {
  local rc=0
  step readme
  python3 /usr/local/sbin/init-smoke-readme run /opt/init-smoke-README.md /init-smoke-readme.json "$@" || rc=$?
  (( rc == 0 )) && return 0
  DETAIL="$(jq -r .line /init-smoke-readme.json 2>/dev/null || echo "the README runner exited $rc"): $(jq -r '[.commands[] | select(.status == "fail") | .readme] | join("; ")' /init-smoke-readme.json 2>/dev/null)"
  return 1
}

run_arm() {
  CELL="$1" OS="$2"
  local type rc=0 a b want out said first=""
  type=$(cell_type "$CELL")
  printf '%s\n' "${CELLS[@]}" | grep -qx "$CELL" || { DETAIL="unknown cell '$CELL'"; finish fail; }
  if [[ -z "${INIT_SMOKE_KEY:-}" ]]; then
    # No test key in the repo's secrets: init still runs end to end on a key
    # nobody will accept (no init step checks it), and the reply is not asked.
    PLACEHOLDER=1
    INIT_SMOKE_KEY="sk-init-smoke-placeholder-$(cell_key "$CELL")-not-a-key"
  fi
  export INIT_SMOKE_KEY

  step install-5dive
  timeout 1200 env REPO=file:///opt/5dive-bundle bash /opt/5dive-bundle/install.sh >/tmp/install.log 2>&1 || rc=$?
  tail -5 /tmp/install.log
  (( rc == 0 )) || { DETAIL="install.sh exited $rc: $(tail -1 /tmp/install.log)"; finish fail; }
  command -v 5dive >/dev/null || { DETAIL="install.sh finished but 5dive is not on PATH"; finish fail; }
  echo "5dive $(5dive --version 2>&1 | head -1)"

  step init
  steps_json "$CELL" > /tmp/init-steps.json
  rc=0
  timeout 3000 python3 /usr/local/sbin/init-smoke-drive /tmp/init-steps.json /tmp/init.log /tmp/init-drive.json || rc=$?
  tail -40 /tmp/init.log
  DETAIL=$(jq -r '.detail // empty' /tmp/init-drive.json 2>/dev/null) || DETAIL=""
  [[ -n "$DETAIL" ]] || DETAIL="the init driver exited $rc without a result"
  (( rc == 0 )) || { show_seat; finish fail; }
  echo "init: $DETAIL in $(jq -r .secs /tmp/init-drive.json)s"
  # DIVE-7369: init's last answer was Yes to nightly updates.
  systemctl is-enabled --quiet 5dive-self-update.timer \
    || { DETAIL="init was told Yes to nightly updates, but 5dive-self-update.timer is not enabled"; finish fail; }
  DETAIL=""
  seat_up || { DETAIL="init said ready, but the seat's unit or tmux session is not up"; show_seat; finish fail; }

  # DIVE-7451: speech-to-text on first use, before any key is needed.
  [[ "$CELL" == claude ]] && { step voice; voice_arm || finish fail; }

  step pin
  pin_model "$type" || { show_seat; finish fail; }
  seat_up || { DETAIL="the seat did not come back up after the model pin"; show_seat; finish fail; }
  [[ "$type" == openclaw ]] && { seat_model_arm || { show_seat; finish fail; }; }

  step reply
  if (( PLACEHOLDER )); then
    show_seat
    if cell_has_readme "$CELL" "$OS"; then readme_arm --no-model || finish fail; fi
    STEP=reply DETAIL="no $(cell_key "$CELL") test key in the repo secrets: install, init and pin ran on a placeholder key; the reply was not asked"
    finish skip
  fi
  # A sum, so the answer is in no text the CLI or the question printed: only
  # the agent can have written it.
  new_sum
  sleep 15
  while :; do
    rc=0
    out=$(timeout 400 5dive agent ask "$NAME" "What is $a + $b? Reply with only the number." --timeout=300 2>&1) || rc=$?
    printf '%s\n' "$out" | tail -15
    if [[ "$type" == openclaw ]]; then
      turn_model_arm "$out" || { show_seat; finish fail; }
    fi
    grep -qw -- "$want" <<<"$out" && break
    # DIVE-11930: one wrong number is the model's sum, not the product.
    [[ -z "$first" ]] && (( rc == 0 )) && said=$(wrong_number "$out") || break
    first="asked $a + $b, answered $said"
    echo "wrong number ($first, not $want); asking one new sum"
    new_sum "$want" "$said"
  done
  if grep -qw -- "$want" <<<"$out"; then
    echo "the agent answered $want"
    if cell_has_webchat "$CELL"; then
      step webchat
      webchat_arm || { show_seat; finish fail; }
    fi
    if [[ "$type" == openclaw ]]; then
      step second-openclaw
      second_openclaw_arm || { show_seat; finish fail; }
    fi
    if cell_has_readme "$CELL" "$OS"; then readme_arm || finish fail; fi
    STEP="" DETAIL=""
    finish pass
  fi
  # DIVE-7355: an empty balance on the CI test key is funding, not the product:
  # skip (neutral, like no key) until it is topped up. Anything else stays red.
  # DIVE-7417: OpenRouter says it as a 402, "Insufficient credits" or
  # "requires more credits" (the $5-capped test key).
  # DIVE-8705: a capped OpenRouter key past its monthly limit answers 403 "Key
  # limit exceeded"; Codex and Hermes print that (or Hermes' "Out of credits"
  # box) in the seat's pane only, never in the ask's output. Two nights of 6
  # red cells were this. Read the pane too.
  local pane
  pane=$(sudo -u "agent-${NAME}" tmux capture-pane -p -t "agent-${NAME}" -S -200 2>/dev/null || true)
  if grep -qiE "$CREDIT_RE" <<<"$out"$'\n'"$pane"; then
    DETAIL="the $(cell_key "$CELL") test key is out of credit (the seat's AI account refused the turn): install, init and pin ran; the reply was not graded"
    grep -qiE "$QUOTA_RE" <<<"$out"$'\n'"$pane" \
      && DETAIL="the $(cell_key "$CELL") test account hit its usage limit (the seat's AI account refused the turn until its quota resets): install, init and pin ran; the reply was not graded"
    show_seat
    if cell_has_readme "$CELL" "$OS"; then
      local credit="$DETAIL"
      readme_arm --no-model || finish fail
      STEP=reply DETAIL="$credit"
    fi
    finish skip
  fi
  DETAIL="asked $a + $b, the reply did not say $want (ask exited $rc): $(printf '%s' "$out" | grep -v '^[[:space:]]*$' | tail -1 | cut -c1-300)${first:+ (and before that: $first)}"
  show_seat
  finish fail
}

case "${1:-}" in
  list-cells) list_cells ;;
  steps) shift; steps_json "$1" ;;
  run) shift; [[ $# -eq 2 ]] || { echo "usage: $0 run <cell> <os-label>" >&2; exit 2; }; run_arm "$@" ;;
  *) echo "usage: $0 list-cells | steps <cell> | run <cell> <os-label>" >&2; exit 2 ;;
esac
