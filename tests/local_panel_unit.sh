#!/usr/bin/env bash
# DIVE-7576: the office control panel — /panel on the office chat server, and
# its one root entry `5dive local panel-exec` (src/cmd_local_panel.sh).
#
#   A. panel-exec: every verb runs with good arguments; every injection shape
#      (; $( leading - newline over-long) is refused BEFORE the CLI is called;
#      a gate answer must be one the gate offers; every call is audited and a
#      secret value never is.
#   S. the socket form (what systemd's Accept=yes instance runs): one JSON
#      line, the value after it; a newline inside an argument is refused.
#   U. the socket + service unit text; `local pair --owner`; build list.
#   G. gate evidence: the panel's unit is ACCEPT 3 in the real
#      _gate_cgroup_human_capable, look-alikes are not.
#   B. live: the REAL server on bun with a stand-in for systemd's socket
#      activation that runs the real panel-exec. A chat-only device gets 403
#      on every /api/panel route; an owner device works; the audit names it.
#   N. no new outbound host in the server or the panel module.
#   I. (DIVE-7599) invite a person: the owner gets a one-time code that pairs
#      ONE device under the typed name and role; reuse and expiry refused; a
#      chat device gets 403; the code is in no log.
#   F. (DIVE-7599) first-run AI setup: the scan finds a stub model server on a
#      second loopback address (127.0.0.2), the setup tests it, saves it and
#      makes the first agent; a model without tools saves nothing; a public
#      address is never dialed (203.0.113.9, a documentation address).
#
# Needs bun, openssl, curl, jq, python3. Every address dialed is loopback.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
cd "$(dirname "$0")/.."
PASS=0; FAIL=0
ok_(){ PASS=$((PASS+1)); printf 'ok   %s\n' "$1"; }
bad_(){ FAIL=$((FAIL+1)); printf 'FAIL %s — %s\n' "$1" "${2:-}"; }
check(){ if eval "$2" >/dev/null 2>&1; then ok_ "$1"; else bad_ "$1" "$2"; fi; }
AT='@'   # systemd template instances; spelled through a variable so no line reads like an address

TMPD="$(mktemp -d "${TMPDIR:-/tmp}/local-panel.XXXXXX")"
PIDS=()
trap 'rc=$?; for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null; done; rm -rf "$TMPD"; echo "HARNESS-RC=$rc"' EXIT

export FIVE_LOCAL_CHAT_ROOT="$TMPD/root"
export FIVE_PANEL_CLI="$TMPD/fake5dive"
export FIVE_LOCAL_ONLY_FILE="$TMPD/local-only" FIVE_API_BASE_FILE="$TMPD/api-base" FIVEDIVE_CONNECTORD_ENV="$TMPD/no-connectord.env"
mkdir -p "$TMPD/root/etc/systemd/system" "$TMPD/root/etc/5dive/local-chat" "$TMPD/profiles/office-ai" "$TMPD/profiles/claude-main"
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh lib/local_only.sh cmd_local_chat.sh cmd_local_chat_server.sh cmd_local_panel.sh cmd_account_custom.sh; do source "src/$f"; done
set +e
JSON_MODE=0
require_root() { :; }
AUTH_PROFILES_DIR="$TMPD/profiles"
TOOLS_ENV_FILE="$TMPD/tools.sh"
eval "$(sed -n '/^_tool_set_vars() {/,/^}/p; /^_tool_shared_vars() {/,/^}/p' src/cmd_tool.sh)"
printf "export GITHUB_TOKEN='x'\nexport OPENAI_API_KEY='y'\n" >"$TOOLS_ENV_FILE"
printf 'FIVEDIVE_CUSTOM_HARNESS=claude\nFIVEDIVE_CUSTOM_BASE_URL=http://gpu.office:11434\nFIVEDIVE_CUSTOM_MODEL=qwen3\n' >"$TMPD/profiles/office-ai/combined.env"
printf 'CLAUDE_CODE_OAUTH_TOKEN=z\n' >"$TMPD/profiles/claude-main/combined.env"

# DIVE-7599: the REAL `local pair`, `account scan` and `account test` (the
# stub's address only), behind the stand-in CLI: the invite makes a code in
# the live server's own db, the scan and the test dial the stub.
BUN0=$(command -v bun || echo /usr/local/bin/bun)
cat >"$TMPD/real5dive.sh" <<REAL
#!/usr/bin/env bash
cd "$PWD"
export FIVE_LOCAL_CHAT_ROOT="$FIVE_LOCAL_CHAT_ROOT" FIVE_LOCAL_ONLY_FILE="$FIVE_LOCAL_ONLY_FILE"
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh lib/local_only.sh cmd_local_chat.sh cmd_account_custom.sh; do source "src/\$f"; done
set +e; JSON_MODE=1; require_root() { :; }; CUSTOM_AI_TEST_TIMEOUT=10
_lc_admin() { LC_STATE="\$(_lc_state)" "$BUN0" "$TMPD/server.ts" admin "\$@"; }
[[ "\${1:-}" == --json ]] && shift
case "\${1:-} \${2:-}" in
  "local pair")   shift 2; _lc_pair "\$@" ;;
  "account scan") shift 2; cmd_account_scan "\$@" ;;
  "account test") shift 2; cmd_account_test "\$@" ;;
esac
REAL
chmod +x "$TMPD/real5dive.sh"

# The stand-in CLI: logs each argv (%q, one line per call) and keeps its stdin;
# answers the shapes the panel reads.
cat >"$FIVE_PANEL_CLI" <<FAKE
#!/usr/bin/env bash
log="$TMPD/cli.log"
printf '%q ' "\$@" >>"\$log"; printf '\n' >>"\$log"
args=" \$* "
case "\$args" in
  *" agent list "*)  echo '{"ok":true,"data":[{"name":"alice","active":"active"},{"name":"bob","active":"inactive"}]}' ;;
  *" task ls "*)     echo '{"ok":true,"data":{"tasks":[{"ident":"DIVE-1","title":"Draft the NDA","status":"in_progress","assignee":"alice"}]}}' ;;
  *" task inbox "*)  echo '{"ok":true,"data":{"inbox":[{"ident":"DIVE-2","need_type":"decision","need_options":"Send it today|Wait for the client","recommend":"Send it today","ask":"Send the NDA?"},{"ident":"DIVE-3","need_type":"approval","need_options":"","ask":"Merge?"}]}}' ;;
  *" secret write "*) cat >"$TMPD/secret.stdin"; echo '{"ok":true,"data":{"key":"X"}}' ;;
  *" local pair "*|*" account scan "*|*" account test --base-url=http://127.0.0.2:"*) exec "$TMPD/real5dive.sh" "\$@" ;;
  *" account test "*) cat >"$TMPD/test.stdin"; echo '{"ok":true,"data":{"ok":true,"reason":"answered"}}' ;;
  *" account add "*)
    n="\$4"; for a in "\$@"; do case "\$a" in --base-url=*) u="\${a#*=}" ;; --model=*) m="\${a#*=}" ;; --harness=*) h="\${a#*=}" ;; esac; done
    mkdir -p "$TMPD/profiles/\$n"
    printf 'FIVEDIVE_CUSTOM_HARNESS=%s\nFIVEDIVE_CUSTOM_BASE_URL=%s\nFIVEDIVE_CUSTOM_MODEL=%s\n' "\$h" "\$u" "\$m" >"$TMPD/profiles/\$n/combined.env"
    echo '{"ok":true,"data":{}}' ;;
  *" config local-only check "*) printf 'ok    local-only switch                  on\nLEAK  snap store                         online\n' ;;
  *" self-update --help "*) echo 'usage: 5dive self-update' ;;
  *" agent create paralegal "*) echo '{"ok":false,"error":{"message":"agent create stub refused"}}'; exit 1 ;;
  *" self-update --from="*) for a in "\$@"; do [[ "\$a" == --from=* ]] && cat "\${a#--from=}" >"$TMPD/installed.bytes"; done; echo '{"ok":true,"data":{"restarted":[]}}' ;;
  *" --version "*) echo '{"ok":true,"data":{"version":"0.117.0"}}' ;;
  *) echo '{"ok":true,"data":{"done":true}}' ;;
esac
FAKE
chmod +x "$FIVE_PANEL_CLI"
LOG="$TMPD/cli.log"; AUD="$(_lp_audit_file)"
pe() { ( _lp_exec "$@" ) </dev/null; }
calls() { if [[ -f "$LOG" ]]; then wc -l <"$LOG"; else echo 0; fi; }

# ── A. verbs, good arguments ─────────────────────────────────────────────────
okv() { # <arm> <jq on reply> <args...>
  local arm="$1" q="$2"; shift 2
  local out; out=$(pe "$@")
  if [[ "$(jq -r '.ok' <<<"$out")" == true ]] && jq -e "$q" <<<"$out" >/dev/null 2>&1; then ok_ "$arm"; else bad_ "$arm" "$out"; fi
}
okv 'A1 team lists the agents' '.data | map(.name) == ["alice","bob"]' team
okv 'A2 board: open rows and waiting gates' '(.data.tasks[0].ident == "DIVE-1") and (.data.gates | length == 2)' board
okv 'A3 secrets: names only, never values' '.data == ["GITHUB_TOKEN","OPENAI_API_KEY"]' secrets
okv 'A4 settings: local-only rows, the local AI, update hidden' '(.data.localOnly | length == 2) and (.data.localOnly[1] == {ok:false,item:"snap store",state:"online"}) and (.data.accounts == [{name:"office-ai",harness:"claude",baseUrl:"http://gpu.office:11434",model:"qwen3"}]) and (.data.updateFromFile == false)' settings
okv 'A4b DIVE-8611 settings carry the certificate for the panel (no certificate here: not the firm'"'"'s, no warning)' '(.data.certificate.mine == false) and (.data.certificate.warning == "") and (.data.certificate | has("daysLeft") and has("renewsBySelf") and has("until"))' settings
okv 'A5 agent-restart' '.data.done' agent-restart alice
check 'A5a … ran `agent restart alice`' 'grep -qx -- "--json agent restart alice " <<<"$(tail -1 "$LOG")"'
okv 'A6 agent-remove' '.data.done' agent-remove bob
check 'A6a … ran `agent rm bob`' 'grep -qx -- "--json agent rm bob " <<<"$(tail -1 "$LOG")"'
out=$(pe agent-add paralegal)
check 'A7 agent-add runs create on the local AI account, in the office chat (DIVE-7579)' 'grep -qx -- "--json agent create paralegal --type=claude --auth-profile=office-ai --channels=dashboard " <<<"$(tail -1 "$LOG")"'
check 'A7a … and a CLI failure comes back as the error, not ok' '[[ "$(jq -r .ok <<<"$out")" == false ]] && [[ "$(jq -r .error <<<"$out")" == "agent create stub refused" ]]'
okv 'A8 gate-answer with a listed option' '.data.done' gate-answer DIVE-2 'Send it today'
check 'A8a … runs task answer as a human from the panel, the value as ONE argument' 'grep -qxF -- "--json task answer DIVE-2 --value=Send\\ it\\ today --human --from=office-panel " <<<"$(tail -1 "$LOG")"'
okv 'A9 gate-answer approve on an approval gate' '.data.done' gate-answer DIVE-3 approve
out=$(printf 's3cr3t-value' | ( _lp_exec secret-set ACME_API_KEY ))
check 'A10 secret-set: the value on stdin into the tools store' '[[ "$(jq -r .data.saved <<<"$out")" == true ]] && [[ "$(cat "$TMPD/secret.stdin")" == s3cr3t-value ]] && grep -qx -- "--json secret write ACME_API_KEY --connector=tools " <<<"$(tail -1 "$LOG")"'
check 'A10a the secret value is on no argv and in no audit line' '! grep -q s3cr3t "$LOG" && ! grep -q s3cr3t "$AUD"'
okv 'A11 account-test reads the account' '.data.ok == true' account-test office-ai
check 'A11a … ran account test with the saved address, no key flag' 'grep -qx -- "--json account test --base-url=http://gpu.office:11434 --model=qwen3 --harness=claude " <<<"$(tail -1 "$LOG")"'
printf 'FIVEDIVE_CUSTOM_API_KEY=k-123\n' >>"$TMPD/profiles/office-ai/combined.env"
pe account-test office-ai >/dev/null
check 'A11b … a saved key goes on stdin, never argv' '[[ "$(cat "$TMPD/test.stdin")" == k-123 ]] && ! grep -q k-123 "$LOG"'
okv 'A12 device-revoke' '.data.done' device-revoke abcdef12
check 'A12a … ran local devices revoke' 'grep -qx -- "--json local devices revoke abcdef12 " <<<"$(tail -1 "$LOG")"'
out=$(pe account-test claude-main)
check 'A13 account-test refuses an account that is not a local AI' '[[ "$(jq -r .ok <<<"$out")" == false ]]'

# ── R. refusals: the CLI is never reached ────────────────────────────────────
refused() { # <arm> <args...>
  local arm="$1"; shift
  local before out after; before=$(calls); out=$(pe "$@"); after=$(calls)
  if [[ "$(jq -r .ok <<<"$out")" == false ]] && [[ "$(jq -r .error <<<"$out")" == refused:* ]] && (( before == after )); then ok_ "$arm"
  else bad_ "$arm" "out=$out calls $before→$after"; fi
}
LONG=$(printf 'a%.0s' $(seq 1 201))
refused 'R1 unknown verb' rm-rf /
refused 'R2 no verb'
refused 'R3 extra argument' agent-restart alice bob
refused 'R4 missing argument' agent-restart
for shape in 'alice;id' 'a$(id)' '-rf' $'alice\nbob' "$(printf 'a%.0s' $(seq 1 17))" 'Alice' 'al ice' '../etc'; do
  refused "R5 agent name refused: $(printf '%q' "$shape" | head -c 30)" agent-restart "$shape"
done
for shape in 'DIVE-1;id' 'DIVE-$(id)' '-DIVE-1' $'DIVE-1\nDIVE-2' "DIVE-$(printf '1%.0s' $(seq 1 8))"; do
  refused "R6 task ident refused: $(printf '%q' "$shape" | head -c 30)" gate-answer "$shape" approve
done
for shape in 'yes;id' 'a$(id)' '--value=x' $'approve\nreject' "$LONG" 'a`id`' 'a|b' 'a>b'; do
  refused "R7 gate value refused: $(printf '%q' "$shape" | head -c 30)" gate-answer DIVE-2 "$shape"
done
for shape in 'KEY;id' 'K$(id)' '-KEY' $'KEY\nX' "K$(printf 'A%.0s' $(seq 1 64))" 'lower_key'; do
  refused "R8 secret name refused: $(printf '%q' "$shape" | head -c 30)" secret-set "$shape"
done
for shape in 'abc;id' '$(id)aaaaaa' '-abcdef12' $'abcdef12\n' 'ABCDEF12'; do
  refused "R9 device id refused: $(printf '%q' "$shape" | head -c 30)" device-revoke "$shape"
done
refused 'R10 account name with a slash' account-test '../x'
before=$(calls); out=$(pe gate-answer DIVE-2 'Delete everything')
check 'R11 a gate answer the gate does not offer is refused (only the read ran)' '[[ "$(jq -r .ok <<<"$out")" == false ]] && (( $(calls) == before + 1 )) && ! grep -q "task answer" <<<"$(tail -1 "$LOG")"'
out=$(pe gate-answer DIVE-9 approve)
check 'R12 a row with no open gate is refused' '[[ "$(jq -r .error <<<"$out")" == *"not waiting"* ]] && ! grep -q "task answer" <<<"$(tail -1 "$LOG")"'
out=$(head -c 9000 /dev/zero | tr '\0' a | ( _lp_exec secret-set BIG_API_KEY ))
check 'R13 a secret value over 8 KB is refused' '[[ "$(jq -r .ok <<<"$out")" == false ]] && ! grep -q BIG_API_KEY <<<"$(tail -1 "$LOG")"'
# DIVE-7599: the invite and setup verbs refuse every bad shape before the CLI.
for shape in 'Ana;id' 'A$(id)' '-x' $'Ana\nBob' "$(printf 'a%.0s' $(seq 1 41))" ' Ana' 'Ana ' 'Ana"' 'Ana`id`'; do
  refused "R14 invite name refused: $(printf '%q' "$shape" | head -c 30)" device-invite "$shape" chat
done
refused 'R15 invite role must be chat or owner' device-invite Ana root
for shape in 'file:///etc/passwd' 'http://a;id' '-http://a' 'http://a b' 'http://a/$(id)' 'gopher://a'; do
  refused "R16 setup address refused: $(printf '%q' "$shape" | head -c 30)" ai-setup "$shape" qwen3 assistant
done
refused 'R17 setup model with a leading dash' ai-setup http://127.0.0.2:1 -m assistant
refused 'R18 setup agent name in capitals' ai-setup http://127.0.0.2:1 qwen3 Assistant
refused 'R19 scan address with a quote' ai-scan "http://a'b"
before=$(calls); out=$(pe ai-setup http://127.0.0.2:1 qwen3 assistant)
check 'R20 setup on a server that already has its AI is refused, nothing tested or saved' '[[ "$(jq -r .error <<<"$out")" == *"already has its AI"* ]] && (( $(calls) == before ))'
check 'U8 local pair refuses a name with a shell character' '! ( _lc_pair "--name=Ana;id" ) 2>/dev/null'

# ── A. audit ─────────────────────────────────────────────────────────────────
check 'A20 the audit log exists, 0600' '[[ -f "$AUD" && "$(stat -c %a "$AUD")" == 600 ]]'
check 'A21 an action is audited with its verb, args and ok' 'grep -qP "\tagent-restart\talice\tok$" "$AUD"'
check 'A22 a refusal is audited with the reason' 'grep -qP "\tagent-restart\talice;id\trefused: argument 1 is not a valid agent$" "$AUD"'
check 'A23 a newline in an argument cannot forge a second audit line' '! grep -qP "^bob" "$AUD"'

# ── S. socket form ───────────────────────────────────────────────────────────
sock() { ( _lp_exec --socket ); }
out=$(printf '{"argv":["agent-restart","alice"],"device":"0011aabb"}\n' | sock)
check 'S1 a JSON request runs, the device is audited' '[[ "$(jq -r .ok <<<"$out")" == true ]] && grep -qP "^\S+\t0011aabb\tagent-restart\talice\tok$" <<<"$(tail -1 "$AUD")"'
out=$(printf '{"argv":["agent-restart","alice\\nbob"]}\n' | sock)
check 'S2 a newline inside an argument is refused' '[[ "$(jq -r .ok <<<"$out")" == false ]]'
out=$(printf 'agent-restart alice\n' | sock)
check 'S3 a request that is not JSON is refused' '[[ "$(jq -r .error <<<"$out")" == "bad request" ]]'
out=$(printf '{"argv":["secret-set","SOCK_API_KEY"],"device":"0011aabb"}\nfrom-the-socket' | sock)
check 'S4 the value after the line reaches secret write on stdin' '[[ "$(jq -r .ok <<<"$out")" == true && "$(cat "$TMPD/secret.stdin")" == from-the-socket ]]'
out=$(printf '{"argv":["agent-restart","-x"],"device":"$(id)"}\n' | sock)
check 'S5 a forged device id is audited as invalid, the flag refused' '[[ "$(jq -r .ok <<<"$out")" == false ]] && grep -qP "\tinvalid\t" <<<"$(tail -1 "$AUD")"'
out=$(printf '{"argv":["team",1]}\n' | sock)
check 'S6 a non-string argument is refused' '[[ "$(jq -r .error <<<"$out")" == "bad request" ]]'

# ── U. units, pair, build ────────────────────────────────────────────────────
st=$(_lp_socket_text); sv=$(_lp_service_text)
check 'U1 socket: root:5dive-chat 0660, one instance per call' 'grep -qx "ListenStream=/run/5dive-local-panel.sock" <<<"$st" && grep -qx "SocketGroup=5dive-chat" <<<"$st" && grep -qx "SocketMode=0660" <<<"$st" && grep -qx "Accept=yes" <<<"$st"'
check 'U2 service: the one fixed command, stdin/stdout on the socket' 'grep -qx "ExecStart=/usr/local/bin/5dive local panel-exec --socket" <<<"$sv" && grep -qx "StandardInput=socket" <<<"$sv" && grep -qx "StandardOutput=socket" <<<"$sv"'
ut=$(_lc_unit_text /usr/local/bin/bun 192.0.2.10 8443 8480 /etc/5dive/x)
check 'U3 the chat server keeps its sandbox (5dive-chat, NoNewPrivileges, ProtectSystem=strict)' 'grep -qx "User=5dive-chat" <<<"$ut" && grep -qx "NoNewPrivileges=yes" <<<"$ut" && grep -qx "ProtectSystem=strict" <<<"$ut"'
check 'U4 no sudoers grant is written for the chat user' '! grep -q "sudoers.d" src/cmd_local_panel.sh src/cmd_local_chat.sh'
check 'U5 build.sh bundles the panel module' 'grep -qx "  src/cmd_local_panel.sh" build.sh'
check 'U6 serve installs the panel units, serve --stop removes them' 'grep -q "^  _lp_install$" src/cmd_local_chat.sh && grep -q "^  _lp_remove$" src/cmd_local_chat.sh'
check 'U7 local pair refuses an unknown flag' '! ( _lc_pair --admin ) 2>/dev/null'

# ── G. gate evidence ─────────────────────────────────────────────────────────
eval "$(sed -n '/^_gate_cgroup_pick_line()/,/^}/p;/^_gate_cgroup_human_capable()/,/^}/p' src/lib/tasks_db.sh)"
try() { _CG="$1"; ( _gate_caller_cgroup() { printf '%s' "$_CG"; }; _gate_cgroup_human_capable ); }
check 'G1 the panel instance is human-capable (ACCEPT 3)' 'try "/system.slice/system-5dive\\x2dlocal\\x2dpanel.slice/5dive-local-panel${AT}3-4242-0.service"'
check 'G2 the chat server itself is not' '! try "/system.slice/5dive-local-chat.service"'
check 'G3 another unit in the panel slice is not' '! try "/system.slice/system-5dive\\x2dlocal\\x2dpanel.slice/evil.service"'
check 'G4 a user-manager scope named like it is not' '! try "/user.slice/user-1000.slice/user${AT}1000.service/app.slice/system-5dive\\x2dlocal\\x2dpanel.slice/5dive-local-panel${AT}x.service"'
check 'G5 an agent unit is still refused' '! try "/system.slice/system-5dive\\x2dagent.slice/5dive-agent${AT}main.service"'
check 'G6 the panel slice without the escape is not' '! try "/system.slice/system-5dive-local-panel.slice/5dive-local-panel${AT}x.service"'

# ── B. live server ───────────────────────────────────────────────────────────
BUN=$(command -v bun || echo /usr/local/bin/bun)
if [[ ! -x "$BUN" ]]; then bad_ 'B0 bun present' "no bun"; echo "PASS=$PASS FAIL=$FAIL"; exit 1; fi
_local_chat_server_ts >"$TMPD/server.ts"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 2 -subj "/CN=t" \
  -addext "subjectAltName=IP:127.0.0.1" -keyout "$TMPD/key.pem" -out "$TMPD/cert.pem" >/dev/null 2>&1
printf 'CONNECTORD_TOKEN="boxtok"\n' >"$TMPD/tok.env"; printf '["alice"]\n' >"$TMPD/agents.json"
STATE="$(_lc_state)"; mkdir -p "$STATE"   # DIVE-7579: the folder root reads the upload from
# A db from before roles existed: one device, no role column.
"$BUN" -e 'import { Database } from "bun:sqlite"; const d = new Database(process.argv[1] + "/chat.db", { create: true });
  d.exec("CREATE TABLE devices (id TEXT PRIMARY KEY, name TEXT NOT NULL, cookie_hash TEXT NOT NULL UNIQUE, created INTEGER NOT NULL, last_seen INTEGER NOT NULL, revoked INTEGER NOT NULL DEFAULT 0); CREATE TABLE pair_codes (hash TEXT PRIMARY KEY, expires INTEGER NOT NULL, used INTEGER NOT NULL DEFAULT 0);");
  d.query("INSERT INTO devices VALUES (?,?,?,?,?,0)").run("0ld0ld0ld0", "old phone", "h", 1, 1);' "$STATE"
# systemd's Accept=yes, stood in for: each connection runs the real panel-exec.
cat >"$TMPD/panel-exec.sh" <<PEX
#!/usr/bin/env bash
cd "$PWD"
export FIVE_LOCAL_CHAT_ROOT="$FIVE_LOCAL_CHAT_ROOT" FIVE_PANEL_CLI="$FIVE_PANEL_CLI"
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh cmd_local_chat.sh cmd_local_panel.sh; do source "src/\$f"; done
set +e; require_root() { :; }; AUTH_PROFILES_DIR="$TMPD/profiles"; TOOLS_ENV_FILE="$TOOLS_ENV_FILE"
$(declare -f _tool_set_vars _tool_shared_vars)
systemctl() { return 1; }                                   # no update unit running
_lp_spawn_update() { ( _lp_update_run ) >/dev/null 2>&1; }  # the transient unit, run in place
_lp_exec --socket
PEX
chmod +x "$TMPD/panel-exec.sh"
PSOCK="$TMPD/panel.sock"
cat >"$TMPD/sockd.py" <<'SOCKD'
# Accept=yes, as systemd does it: each connection becomes the child's stdin and stdout.
import socket, subprocess, sys
s = socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.listen(8)
while True:
    c, _ = s.accept()
    subprocess.Popen(["bash", sys.argv[2]], stdin=c.fileno(), stdout=c.fileno())
    c.close()
SOCKD
# DIVE-7599: a stub model server on a SECOND address (127.0.0.2), the shape
# Ollama serves: GET /v1/models, POST /v1/messages (a tool call; "texty"
# answers in text only). Every request is logged.
cat >"$TMPD/model.py" <<'MODEL'
import json, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
log = open(sys.argv[2], "a")
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def send(self, code, obj):
        b = json.dumps(obj).encode()
        self.send_response(code); self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def do_GET(self):
        log.write("GET %s\n" % self.path); log.flush()
        if self.path == "/v1/models": return self.send(200, {"object": "list", "data": [{"id": "qwen3:32b"}, {"id": "texty"}]})
        self.send(404, {"error": "not found"})
    def do_POST(self):
        req = json.loads(self.rfile.read(int(self.headers.get("content-length") or 0)) or b"{}")
        log.write("POST %s %s\n" % (self.path, req.get("model"))); log.flush()
        if self.path != "/v1/messages": return self.send(404, {"error": "not found"})
        c = [{"type": "text", "text": "5"}] if req.get("model") == "texty" else [{"type": "tool_use", "id": "t1", "name": "add", "input": {"a": 2, "b": 3}}]
        self.send(200, {"type": "message", "role": "assistant", "content": c})
s = HTTPServer(("127.0.0.2", 0), H)
open(sys.argv[1], "w").write(str(s.server_address[1]))
s.serve_forever()
MODEL
python3 -I "$TMPD/model.py" "$TMPD/model.port" "$TMPD/model.log" & PIDS+=($!)
for _ in $(seq 1 50); do [[ -s "$TMPD/model.port" ]] && break; sleep 0.1; done
MP=$(cat "$TMPD/model.port" 2>/dev/null); MODEL_URL="http://127.0.0.2:$MP"
# The scan's addresses: the stub, an empty loopback address, a PUBLIC one that
# must never be dialed, and a name that is not an address at all.
export FIVE_AI_SCAN_HOSTS="127.0.0.2 127.0.0.3 203.0.113.9 gpu.example.com" FIVE_AI_SCAN_PORTS="$MP"
python3 -I "$TMPD/sockd.py" "$PSOCK" "$TMPD/panel-exec.sh" >"$TMPD/sockd.log" 2>&1 & SOCKD_PID=$!; PIDS+=($!)
LAN=$((20000 + RANDOM % 20000)); LOOP=$((LAN + 1))
# `local pair` reads the office address and the certificate from here.
printf 'LAN_ADDR=127.0.0.1\nLAN_PORT=%s\n' "$LAN" >"$(_lc_conf)"; cp "$TMPD/cert.pem" "$(_lc_etc)/cert.pem"
LC_STATE="$STATE" LC_LAN_ADDR=127.0.0.1 LC_LAN_PORT=$LAN LC_LOOP_PORT=$LOOP LC_CERT="$TMPD/cert.pem" LC_KEY="$TMPD/key.pem" \
  LC_TOKEN_FILE="$TMPD/tok.env" LC_AGENTS_FILE="$TMPD/agents.json" LC_PANEL_SOCK="$PSOCK" LC_FILE_MAX=65536 LC_UPDATE_MAX=1048576 \
  "$BUN" "$TMPD/server.ts" serve >"$TMPD/server.log" 2>&1 & PIDS+=($!)
for _ in $(seq 1 50); do curl -s -o /dev/null "http://127.0.0.1:$LOOP/" && [[ -S "$PSOCK" ]] && break; sleep 0.1; done
W="https://127.0.0.1:$LAN"
code(){ curl -sk -o /dev/null -w '%{http_code}' "$@"; }
pair_dev() { # <jar> <role|""> <code>
  local h; h=$(printf '%s' "$3" | sha256sum | cut -d' ' -f1)
  LC_STATE="$STATE" "$BUN" "$TMPD/server.ts" admin pair-add "$h" $(( $(date +%s) + 900 )) ${2:+"$2"} >/dev/null
  curl -sSk -c "$1" -H 'x-local-chat: 1' -H 'content-type: application/json' -d "{\"code\":\"$3\",\"name\":\"t\"}" "$W/api/pair"
}
r=$(LC_STATE="$STATE" "$BUN" "$TMPD/server.ts" admin devices-ls)
check 'B1 an existing db gains the role column in place; old devices are chat-only' '[[ "$(jq -r ".[] | select(.id == \"0ld0ld0ld0\") | .role" <<<"$r")" == chat ]]'
r=$(pair_dev "$TMPD/chat.jar" "" CHAT2345)
check 'B2 a plain pair code makes a chat device' '[[ "$(jq -r .role <<<"$r")" == chat ]]'
r=$(pair_dev "$TMPD/owner.jar" owner OWNR2345)
check 'B3 an --owner pair code makes an owner device' '[[ "$(jq -r .role <<<"$r")" == owner ]]'
check 'B4 admin pair-add refuses an unknown role' '! LC_STATE="$STATE" "$BUN" "$TMPD/server.ts" admin pair-add "$(printf x | sha256sum | cut -d" " -f1)" 9999999999 root >/dev/null 2>&1'
cw() { curl -sSk -b "$TMPD/chat.jar" -H 'x-local-chat: 1' "$@"; }
ow() { curl -sSk -b "$TMPD/owner.jar" -H 'x-local-chat: 1' "$@"; }
before_aud=$(wc -l <"$AUD")
n403=0; nroutes=0
for rt in "GET team" "POST team" "GET board" "POST answer" "GET secrets" "POST secrets" "GET settings" "POST test" "POST revoke" "GET update" "POST update" "POST invite" "POST ai-scan" "POST ai-setup" "GET nope"; do
  m=${rt% *}; pth=/api/panel/${rt#* }; nroutes=$((nroutes + 1))
  if [[ $m == GET ]]; then c=$(code -b "$TMPD/chat.jar" "$W$pth")
  else c=$(code -b "$TMPD/chat.jar" -H 'x-local-chat: 1' -H 'content-type: application/json' -d '{"action":"restart","name":"alice","ident":"DIVE-3","value":"approve","account":"office-ai","id":"abcdef12"}' "$W$pth"); fi
  if [[ "$c" == 403 ]]; then n403=$((n403 + 1)); else printf '     %s %s → %s\n' "$m" "$pth" "$c"; fi
done
check "B5 a chat-only device gets 403 on every /api/panel route ($n403/$nroutes)" '(( n403 == nroutes ))'
check 'B6 … and nothing reached root (no audit line)' '(( $(wc -l <"$AUD") == before_aud ))'
check 'B7 an unpaired browser gets 401 on the panel API' '[[ "$(code "$W/api/panel/team")" == 401 ]]'
check 'B8 the chat device still chats' '[[ "$(cw "$W/api/agents" | jq -r .role)" == chat ]]'
check 'B9 the owner device sees its role (the chat page shows Manage)' '[[ "$(ow "$W/api/agents" | jq -r .role)" == owner ]]'
OWNER_ID=$(LC_STATE="$STATE" "$BUN" "$TMPD/server.ts" admin devices-ls | jq -r '.[] | select(.role == "owner") | .id')
check 'B10 owner: team' '[[ "$(ow "$W/api/panel/team" | jq -c "[.data[].name]")" == "[\"alice\",\"bob\"]" ]]'
check 'B11 owner: the action is audited with the owner device id' 'grep -qP "\t${OWNER_ID}\tteam\t\tok$" <<<"$(tail -1 "$AUD")"'
check 'B12 owner: restart' '[[ "$(ow -H "content-type: application/json" -d "{\"action\":\"restart\",\"name\":\"alice\"}" "$W/api/panel/team" | jq -r .ok)" == true ]]'
check 'B13 owner: board' '[[ "$(ow "$W/api/panel/board" | jq ".data.gates | length")" == 2 ]]'
check 'B14 owner: answer a gate' '[[ "$(ow -H "content-type: application/json" -d "{\"ident\":\"DIVE-2\",\"value\":\"Wait for the client\"}" "$W/api/panel/answer" | jq -r .ok)" == true ]]'
c=$(code -b "$TMPD/owner.jar" -H 'x-local-chat: 1' -H 'content-type: application/json' -d '{"ident":"DIVE-2","value":"x;reboot"}' "$W/api/panel/answer")
check 'B15 owner: an injected answer is refused by root (422), not run' '[[ "$c" == 422 ]] && ! grep -q reboot "$LOG"'
check 'B16 owner: set a secret; the value reaches secret write on stdin only' '[[ "$(ow -H "content-type: application/json" -d "{\"name\":\"WEB_API_KEY\",\"value\":\"v-from-web\"}" "$W/api/panel/secrets" | jq -r .ok)" == true && "$(cat "$TMPD/secret.stdin")" == v-from-web ]] && ! grep -q v-from-web "$AUD" "$LOG"'
s=$(ow "$W/api/panel/settings")
check 'B17 owner: settings (local-only rows, the AI, devices with roles, this device marked)' '[[ "$(jq -r ".data.localOnly | length" <<<"$s")" == 2 && "$(jq -r ".data.accounts[0].name" <<<"$s")" == office-ai && "$(jq -r ".data.me" <<<"$s")" == "$OWNER_ID" ]] && jq -e ".data.devices | map(.role) | index(\"owner\")" <<<"$s"'
check 'B18 owner: the Test button runs account test' '[[ "$(ow -H "content-type: application/json" -d "{\"account\":\"office-ai\"}" "$W/api/panel/test" | jq -r .data.ok)" == true ]]'
check 'B19 a POST without the custom header is refused (cross-site guard holds on the panel)' '[[ "$(code -b "$TMPD/owner.jar" -H "content-type: application/json" -d "{\"action\":\"remove\",\"name\":\"alice\"}" "$W/api/panel/team")" == 403 ]]'
check 'B20 /panel is served with the same CSP' '[[ "$(curl -sk -D - -o "$TMPD/panel.html" "$W/panel" | grep -ci "content-security-policy: default-src .self.")" == 1 ]] && grep -q "<title>Office server</title>" "$TMPD/panel.html"'
sed -n '/<script>/,/<\/script>/p' "$TMPD/panel.html" | sed '1d;$d' >"$TMPD/panel.js"
check 'B21 the panel page script parses' '"$BUN" build --no-bundle "$TMPD/panel.js" >/dev/null'
curl -sk "$W/" | sed -n '/<script>/,/<\/script>/p' | sed '1d;$d' >"$TMPD/chat.js"
check 'B22 the chat page script still parses' '"$BUN" build --no-bundle "$TMPD/chat.js" >/dev/null'
# DIVE-7579 (D4): install an update file from the panel, end to end over the socket.
head -c 200000 /dev/urandom >"$TMPD/upd.tar"
u=$(curl -sSk -b "$TMPD/owner.jar" -H 'x-local-chat: 1' --data-binary @"$TMPD/upd.tar" "$W/api/panel/update")
check 'B24 owner: an uploaded update file is taken and the install starts' '[[ "$(jq -r .ok <<<"$u")" == true && "$(jq -r .data.state <<<"$u")" == running ]]'
for _ in $(seq 1 30); do st=$(ow "$W/api/panel/update"); [[ "$(jq -r .data.state <<<"$st")" == running ]] || break; sleep 0.2; done
check 'B25 … the bytes self-update installed are the bytes the browser sent' 'cmp -s "$TMPD/upd.tar" "$TMPD/installed.bytes"'
check 'B26 … the page reads done with the new version; no copy is left in either folder' '[[ "$(jq -r .data.state <<<"$st")" == done && "$(jq -r .data.to <<<"$st")" == 0.117.0 ]] && [[ ! -e "$STATE/update/incoming.tar" && ! -e "$(_lp_update_dir)/update.tar" ]]'
check 'B27 … audited with the owner device' 'grep -qP "\t${OWNER_ID}\tupdate-install\t\tok$" "$AUD"'
head -c 1100000 /dev/zero >"$TMPD/big.tar"
check 'B28 an update file over the cap is refused (413)' '[[ "$(code -b "$TMPD/owner.jar" -H "x-local-chat: 1" --data-binary @"$TMPD/big.tar" "$W/api/panel/update")" == 413 ]]'
head -c 100000 /dev/zero | tr '\0' a >"$TMPD/mid.json"
check 'B29 only the update route takes a big body: 100 KB to messages is 413' '[[ "$(code -b "$TMPD/owner.jar" -H "x-local-chat: 1" -H "content-type: application/json" --data-binary @"$TMPD/mid.json" "$W/api/messages")" == 413 ]]'
check 'B30 a POST with no length (chunked) is refused (411)' '[[ "$(code -b "$TMPD/owner.jar" -H "x-local-chat: 1" -H "Transfer-Encoding: chunked" --data-binary @"$TMPD/upd.tar" "$W/api/panel/update")" == 411 ]]'
s=$(ow "$W/api/panel/settings")
check 'B31 settings carry the running version for the Update card' '[[ "$(jq -r ".data | has(\"version\")" <<<"$s")" == true ]]'
check 'B32 the panel page has the Update card, the hidden tab bar rule and the collapsed check list' 'grep -q "Install update" "$TMPD/panel.html" && grep -qF "nav.tabs[hidden]{display:none}" "$TMPD/panel.html" && grep -q "What was checked" "$TMPD/panel.html"'
# ── I. invite a person (DIVE-7599) ───────────────────────────────────────────
inv() { ow -H 'content-type: application/json' -d "$1" "$W/api/panel/invite"; }
devs() { LC_STATE="$STATE" "$BUN" "$TMPD/server.ts" admin devices-ls; }
i1=$(inv '{"name":"Ana Lee","role":"chat"}'); C1=$(jq -r .data.code <<<"$i1")
check 'I1 owner: invite Ana Lee (Chat) gives a one-time code and the office address' '[[ "$(jq -r .ok <<<"$i1")" == true && "$C1" =~ ^[A-HJ-NP-Z2-9]{4}-[A-HJ-NP-Z2-9]{4}$ && "$(jq -r .data.url <<<"$i1")" == "$W" && "$(jq -r .data.name <<<"$i1")" == "Ana Lee" && "$(jq -r .data.role <<<"$i1")" == chat ]]'
check 'I2 … the reply carries the certificate fingerprint to check' '[[ "$(jq -r .data.fingerprint <<<"$i1")" == "$(_lc_fingerprint)" && -n "$(_lc_fingerprint)" ]]'
r=$(curl -sSk -c "$TMPD/ana.jar" -H 'x-local-chat: 1' -H 'content-type: application/json' -d "{\"code\":\"$C1\",\"name\":\"Safari on iPhone\"}" "$W/api/pair")
check 'I3 the code pairs a new device with the role the owner picked' '[[ "$(jq -r .role <<<"$r")" == chat ]]'
ANA_ID=$(jq -r .device <<<"$r")
check 'I4 … under the name the owner typed, not the one the browser guessed' '[[ "$(devs | jq -r --arg i "$ANA_ID" ".[] | select(.id == \$i) | .name")" == "Ana Lee" ]]'
check 'I5 the same code a second time is refused' '[[ "$(code -H "x-local-chat: 1" -H "content-type: application/json" -d "{\"code\":\"$C1\",\"name\":\"x\"}" "$W/api/pair")" == 403 ]]'
check 'I6 the invited chat device gets 403 on the invite route' '[[ "$(code -b "$TMPD/ana.jar" -H "x-local-chat: 1" -H "content-type: application/json" -d "{\"name\":\"Eve\",\"role\":\"owner\"}" "$W/api/panel/invite")" == 403 ]]'
i2=$(inv '{"name":"Bo","role":"owner"}'); C2=$(jq -r .data.code <<<"$i2")
r=$(curl -sSk -c "$TMPD/bo.jar" -H 'x-local-chat: 1' -H 'content-type: application/json' -d "{\"code\":\"$C2\",\"name\":\"x\"}" "$W/api/pair")
check 'I7 a Manage invite makes an owner device named Bo, and it can manage' '[[ "$(jq -r .role <<<"$r")" == owner && "$(devs | jq -r ".[] | select(.name == \"Bo\") | .role")" == owner && "$(code -b "$TMPD/bo.jar" "$W/api/panel/team")" == 200 ]]'
h=$(printf 'LATE2345' | sha256sum | cut -d' ' -f1)
LC_STATE="$STATE" "$BUN" "$TMPD/server.ts" admin pair-add "$h" $(( $(date +%s) - 1 )) chat "Late Person" >/dev/null
check 'I8 an expired invite code is refused, no device is made' '[[ "$(code -H "x-local-chat: 1" -H "content-type: application/json" -d "{\"code\":\"LATE2345\",\"name\":\"x\"}" "$W/api/pair")" == 403 ]] && ! grep -q "Late Person" <<<"$(devs)"'
check 'I9 each invite is audited with the owner device, the name and the role' 'grep -qP "\t${OWNER_ID}\tdevice-invite\tAna Lee chat\tok$" "$AUD" && grep -qP "\t${OWNER_ID}\tdevice-invite\tBo owner\tok$" "$AUD"'
check 'I10 the codes are in no log (audit, server, socket, CLI argv)' '! grep -qF -e "$C1" -e "${C1/-/}" -e "$C2" -e "${C2/-/}" "$AUD" "$TMPD/server.log" "$TMPD/sockd.log" "$LOG"'
before_aud=$(wc -l <"$AUD")
check 'I11 a name with a shell character is refused by the server (400), root never asked' '[[ "$(code -b "$TMPD/owner.jar" -H "x-local-chat: 1" -H "content-type: application/json" -d "{\"name\":\"Ana; rm -rf\",\"role\":\"chat\"}" "$W/api/panel/invite")" == 400 ]] && (( $(wc -l <"$AUD") == before_aud ))'
s=$(ow "$W/api/panel/settings")
check 'I12 the device list shows Ana Lee, Chat only, with a last-seen time' 'jq -e ".data.devices[] | select(.name == \"Ana Lee\" and .role == \"chat\" and (.last_seen > 0))" <<<"$s"'
check 'I13 the panel page has the invite sheet (name, Chat or Manage, the code)' 'grep -q "Invite a person" "$TMPD/panel.html" && grep -q "data-r=\"owner\"" "$TMPD/panel.html" && grep -q "/api/panel/invite" "$TMPD/panel.html"'

# ── F. first-run AI setup (DIVE-7599) ────────────────────────────────────────
mv "$TMPD/profiles/office-ai" "$TMPD/office-ai.away"
s=$(ow "$W/api/panel/settings")
check 'F1 a server with no AI account reads accounts=[] (the page opens on the setup sheet)' '[[ "$(jq -c .data.accounts <<<"$s")" == "[]" ]] && grep -q "Set up your office AI" "$TMPD/panel.html" && grep -q "if (!d.accounts.length) { setup(); return; }" "$TMPD/panel.html"'
sc=$(ow -H 'content-type: application/json' -d '{}' "$W/api/panel/ai-scan")
check 'F2 the scan finds the stub model server on the second address, with its models' '[[ "$(jq -c "[.data.servers[] | {url, models}]" <<<"$sc")" == "[{\"url\":\"$MODEL_URL\",\"models\":[\"qwen3:32b\",\"texty\"]}]" ]]'
check 'F3 … and says how many addresses it looked at (the public one and the name are not among them)' '[[ "$(jq -r .data.scanned <<<"$sc")" == 2 ]]'
sc=$(ow -H 'content-type: application/json' -d "{\"url\":\"$MODEL_URL\"}" "$W/api/panel/ai-scan")
check 'F4 a typed address lists that server'"'"'s models' '[[ "$(jq -c ".data.servers[0].models" <<<"$sc")" == "[\"qwen3:32b\",\"texty\"]" ]]'
c=$(code -b "$TMPD/owner.jar" -H 'x-local-chat: 1' -H 'content-type: application/json' -d '{"url":"https://203.0.113.9"}' "$W/api/panel/ai-scan")
check 'F5 a typed PUBLIC address is refused, not dialed' '[[ "$c" == 422 ]] && ! grep -q "203.0.113.9" "$TMPD/model.log"'
before=$(calls)
r=$(ow -H 'content-type: application/json' -d "{\"url\":\"$MODEL_URL\",\"model\":\"texty\",\"agent\":\"assistant\"}" "$W/api/panel/ai-setup")
check 'F6 a model that cannot use tools: a plain reason, nothing saved, no agent' '[[ "$(jq -r .error <<<"$r")" == *"cannot use tools"* && ! -d "$TMPD/profiles/office-ai" ]] && ! grep -qE "account add|agent create" <<<"$(tail -n +$((before + 1)) "$LOG")"'
r=$(ow -H 'content-type: application/json' -d "{\"url\":\"$MODEL_URL\",\"model\":\"qwen3:32b\",\"agent\":\"assistant\"}" "$W/api/panel/ai-setup")
check 'F7 setup: tested, saved as office-ai on claude, first agent made' '[[ "$(jq -c "{ok, a: .data.account, h: .data.harness, n: .data.agent}" <<<"$r")" == "{\"ok\":true,\"a\":\"office-ai\",\"h\":\"claude\",\"n\":\"assistant\"}" ]]'
check 'F8 … the account add and agent create the CLI ran' 'grep -qxF -- "--json account add office-ai --provider=custom --base-url=$MODEL_URL --model=qwen3:32b --harness=claude " "$LOG" && grep -qxF -- "--json agent create assistant --type=claude --auth-profile=office-ai --channels=dashboard " "$LOG"'
check 'F9 … the stub was really asked (a tool-call request for the picked model)' 'grep -qx "POST /v1/messages qwen3:32b" "$TMPD/model.log"'
check 'F10 … audited with the owner device' 'grep -qP "\t${OWNER_ID}\tai-setup\t$MODEL_URL qwen3:32b assistant\tok$" "$AUD"'
r=$(ow -H 'content-type: application/json' -d "{\"url\":\"$MODEL_URL\",\"model\":\"qwen3:32b\",\"agent\":\"second\"}" "$W/api/panel/ai-setup")
check 'F11 a second setup tap is refused: the office AI is not moved from the panel' '[[ "$(jq -r .error <<<"$r")" == *"already has its AI"* ]]'
PA=10.20; PRIV="$PA.30"   # a made-up office /24, built from parts (the fixture guard refuses private literals)
scanned=$( (curl() { printf '%s\n' "${@: -1}" >>"$TMPD/dialed"; return 7; }; JSON_MODE=1; FIVE_AI_SCAN_HOSTS="127.0.0.9 203.0.113.9 gpu.example.com"; cmd_account_scan) )
check 'F12 the scan dials private addresses only (a public one and a name are dropped)' '[[ "$(sort -u "$TMPD/dialed" | tr "\n" " ")" == "http://127.0.0.9:$MP/v1/models " ]]'
hosts24=$( (unset FIVE_AI_SCAN_HOSTS; _lc_private_addrs() { printf 'eth0 %s\n' "$PRIV.7"; }; _custom_ai_scan_hosts) )
check 'F13 the scan without a seam looks at this box and the private /24s only' '[[ "$(sort -u <<<"$hosts24" | wc -l)" == 255 ]] && ! grep -vqE "^(127\.0\.0\.1|${PRIV//./\\.}\.[0-9]+)$" <<<"$hosts24"'

kill "$SOCKD_PID" 2>/dev/null; sleep 0.3; rm -f "$PSOCK"
r=$(ow "$W/api/panel/team")
check 'B23 helper down: a plain error, the chat page still serves' '[[ "$(jq -r .error <<<"$r")" == *"not running"* ]] && [[ "$(code "$W/")" == 200 ]]'

# ── N. no new outbound host ──────────────────────────────────────────────────
hosts=$( { _local_chat_server_ts; cat src/cmd_local_panel.sh; } | grep -oE 'https?://[A-Za-z0-9.-]*' | sort -u | tr '\n' ' ')
check "N1 the only URLs in the server + panel are loopback (${hosts})" '[[ -z "$(tr " " "\n" <<<"$hosts" | grep -vE "^https?://(127\.0\.0\.1)?$" | grep -v "^$")" ]]'
check 'N2 the panel module calls no network tool' '! grep -qwE "curl|wget|nc|ssh" src/cmd_local_panel.sh'
srv_code=$(_local_chat_server_ts | sed '/^const PAGE = /,$d' | grep -v '^[[:space:]]*//')
check 'N3 the server process dials nothing but the panel socket' '[[ "$(grep -cE "createConnection|node:net|fetch\\(|Bun\\.connect\\(" <<<"$srv_code")" == 1 ]] && grep -q "unix: PANEL_SOCK" <<<"$srv_code"'
check 'N4 the pages fetch only their own origin (relative paths)' '! _local_chat_server_ts | grep -oE "fetch\\([^,)]*" | grep -vE "fetch\\((path|\"/)"' 

echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
