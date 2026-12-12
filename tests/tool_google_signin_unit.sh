#!/usr/bin/env bash
# DIVE-5934 + DIVE-10474: AWS as a tools-catalog key, and Google as a SIGN-IN in
# `5dive tool`, through Google's own Workspace CLI (gwscli) and the owner's own
# OAuth client file.
#   * `tool set aws` takes the access key id then the secret on stdin; ls lists it
#   * `tool ls` ends with {id:"google", kind:"signin", env:[], connected, account,
#     client, legacy}, read from files only (never by running gwscli or gcloud)
#   * `tool google client` takes the client file on STDIN only, checks its shape
#     (Desktop "installed" client, Google's id, a secret; a Web client is named),
#     installs gwscli when missing, registers it with `gwscli auth setup` from a
#     0600 temp file it then deletes, and never prints the secret
#   * `start` refuses with no client; otherwise runs `gwscli auth login <targets>`
#     as claude against the LOGIN dir (detached install first when gwscli is gone)
#   * poll records the link AND the listener's port (awaiting_code); ok needs a
#     NEW token plus exit 0 or gwscli's "Logged in as" line, publishes the share
#     (640/644 files, a new generation) and installs Google's skill per seat
#   * submit takes the WHOLE address on stdin, refuses anything but
#     http://127.0.0.1|localhost:<the session's port>/?...code&state, and hands
#     only that query to the listener (curl, URL on curl's stdin, never argv)
#   * `tool rm google` logs gwscli out, empties the share with a new generation,
#     keeps the client, and still revokes an old gcloud login
#   * bin/gwscli (the shim every agent calls) copies the share on a new
#     generation, drops its copy on a sign-out, never fails the exec
#   * bin/5dive-ensure-cli gwscli downloads Google's binary and is idempotent
#   * every google verb is root-only; `--enable-gdrive-access` is gone from src/
# Isolation: src/ sourced against throwaway dirs; sudo is a function; tmux,
# gwscli, gcloud, curl and 5dive-ensure-cli are fakes. No root, no network.
# Run: bash tests/tool_google_signin_unit.sh
set -uo pipefail

# DIVE-2211: name the tree this harness grades (tests/lib/grading_tree.sh).
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; chmod -R u+rwx "${TMP:-/nonexistent}" 2>/dev/null; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
TMP="$(mktemp -d /tmp/tool-google-unit.XXXXXX)"
export FIVEDIVE_CONNECTOR_DIR="$TMP/connectors"
mkdir -p "$FIVEDIVE_CONNECTOR_DIR" "$TMP/bin" "$TMP/lib" "$TMP/state" "$TMP/home"

for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh cmd_auth.sh cmd_tool.sh; do
  # shellcheck source=/dev/null
  source "src/$f"
done
set +e
TOOLS_WRITE_LOCK="$TMP/lock"
AUTH_SESSIONS_DIR="$TMP/sessions"
STATE_DIR="$TMP/state"
REGISTRY="$STATE_DIR/agents.json"
AGENT_HOME_ROOT="$TMP/home"
TOOL_GCLOUD_CONFIG="$TMP/gcloud"
TOOL_ENSURE_CLI="$TMP/bin/5dive-ensure-cli"
TOOL_GWS_BIN="$TMP/lib/gwscli"
TOOL_GWS_LOGIN_XDG="$TMP/login"
TOOL_GWS_SHARE_DIR="$TMP/share"
TOOL_GWS_INSTALL_LOCK="$TMP/gws-install.lock"
TOOL_GWS_CLAUDE_HOME="$TMP/claudehome"
LOGIN="$TOOL_GWS_LOGIN_XDG/gwscli"
SHARE="$TOOL_GWS_SHARE_DIR"
export FIVEDIVE_GCLOUD_BIN="$TMP/bin/gcloud"
export FIVE_GWS_SKILL_INLINE=1
export PATH="$TMP/bin:$PATH"
JSON_MODE=1

# --- stubs --------------------------------------------------------------------
require_root() { :; }
require_auth_session_root() { mkdir -p "$AUTH_SESSIONS_DIR"; return 0; }
chown() { :; }
_tool_gws_seat_reads_share() { [[ "$1" != agent-sandy ]]; }
# sudo -u <user> [-H] [-n] <cmd...>: run it as this user, logging who it was for.
sudo() {
  local who=""
  while [[ "${1:-}" == -* ]]; do
    case "$1" in -u) who="$2"; shift 2 ;; *) shift ;; esac
  done
  printf '%s: %s\n' "${who:-root}" "$*" >>"$TMP/sudo.log"
  if [[ "${1:-}" == bash && "${2:-}" == -lc ]]; then bash -c "$3"; return $?; fi
  "$@"
}
# tmux -S <sock> <verb> ...: the session is "alive" while <sock>.alive exists.
cat >"$TMP/bin/tmux" <<'SH'
#!/usr/bin/env bash
sock="$2"; verb="$3"; shift 3
case "$verb" in
  new-session) : >"$sock.alive"; printf '%s\n' "$*" >"$sock.cmd" ;;
  has-session) [[ -e "$sock.alive" ]] ;;
  kill-session|kill-server) rm -f "$sock.alive" ;;
  *) : ;;
esac
SH
# gwscli: records argv (one per line, then ---) and XDG_CONFIG_HOME; acts on files.
cat >"$TMP/gwscli.src" <<SH
#!/usr/bin/env bash
{ printf '%s\n' "\$@"; echo ---; } >>"$TMP/gws.args"
printf '%s\n' "\${XDG_CONFIG_HOME:-}" >>"$TMP/gws.env"
d="\${XDG_CONFIG_HOME:-\$HOME/.config}/gwscli"
case "\$1 \${2:-}" in
  "version "*) echo "gwscli version 1.0.6" ;;
  "auth setup")
    read -r yn
    f="\${3#--oauth_client_file=}"
    stat -c '%a' "\$f" >"$TMP/gws.setup.mode"
    if [[ -e "$TMP/gws.setup.fail" ]]; then echo "Error: bad client \$(jq -r .installed.client_secret "\$f")"; exit 1; fi
    mkdir -p "\$d"; chmod 700 "\$d"; rm -f "\$d/token.json"
    cp "\$f" "\$d/client_credentials.json"
    echo "Successfully configured OAuth client credentials (client_id: \$(jq -r .installed.client_id "\$f"))." ;;
  "auth logout") rm -f "\$d/token.json"; echo "Successfully logged out!" ;;
  "auth status")
    if [[ -s "\$d/token.json" ]]; then printf 'Logged in as the following user:\nStatus Person\n'; else echo "No logged in user found."; fi ;;
  "auth login") : ;;
  "skills install")
    dir="\${3#--dir=}"; mkdir -p "\$dir/gwscli"; echo skill >"\$dir/gwscli/SKILL.md" ;;
esac
SH
chmod 755 "$TMP/gwscli.src"
cat >"$TMP/bin/gcloud" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$TMP/gcloud.args"
printf '%s\n' "\${CLOUDSDK_CONFIG:-}" >>"$TMP/gcloud.env"
SH
cat >"$TMP/ensure.src" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >"$TMP/ensure.args"
cp "$TMP/gwscli.src" "$TOOL_GWS_BIN" && chmod 755 "$TOOL_GWS_BIN"
echo "installed gwscli"
SH
# curl: the listener. Config on stdin (-K -) is recorded, argv too; replies
# with curl.reply and exits with curl.rc.
cat >"$TMP/bin/curl" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$TMP/curl.args"
cat >>"$TMP/curl.cfg"
cat "$TMP/curl.reply" 2>/dev/null
exit "\$(cat "$TMP/curl.rc" 2>/dev/null || echo 0)"
SH
chmod 755 "$TMP/bin/tmux" "$TMP/bin/gcloud" "$TMP/ensure.src" "$TMP/bin/curl"
echo 'Authorization successful!' >"$TMP/curl.reply"

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }
# `fail` exits, so every verb runs in a subshell.
run() { ( cmd_tool "$@" ) 2>&1; }
runq() { ( cmd_tool "$@" ) 2>/dev/null; }
F="$TOOLS_ENV_FILE"
seen() { BASH_ENV="$F" /bin/bash -c "printf '%s' \"\${$1:-}\""; }
row() { jq -c --arg id "$1" '.data.tools[] | select(.id == $id)' <<<"$(runq ls)"; }
meta() { jq -r "$2" "$AUTH_SESSIONS_DIR/$1/meta.json"; }
nsessions() { local n=0 d; for d in "$AUTH_SESSIONS_DIR"/*/; do [[ -d "$d" ]] && n=$((n+1)); done; echo "$n"; return 0; }
mode() { stat -c '%a' "$1" 2>/dev/null; }
gen() { cat "$SHARE/generation" 2>/dev/null; }
wait_install() {
  local i
  for i in $(seq 1 50); do [[ -s "$AUTH_SESSIONS_DIR/$1/install.rc" ]] && return 0; sleep 0.1; done
  return 1
}
SECRET='GOCSPX-fakeSecretValue0000'
CID='123456789012-abcdef0123456789abcdef0123456789.apps.googleusercontent.com'
client_json() { jq -cn --arg id "${1:-$CID}" --arg s "${2-$SECRET}" \
  '{installed: {client_id: $id, project_id: "demo-project-1", auth_uri: "https://accounts.google.com/o/oauth2/auth", token_uri: "https://oauth2.googleapis.com/token", client_secret: $s, redirect_uris: ["http://localhost"]}}'; }

# --- A: aws is a catalog key ---------------------------------------------------
out=$(printf 'AKIAFAKE00000000TEST\nwJalrFAKEsecretKEY0000000000000000000000\n' | run set aws); rc=$?
[[ $rc -eq 0 && "$(seen AWS_ACCESS_KEY_ID)" == AKIAFAKE00000000TEST && "$(seen AWS_SECRET_ACCESS_KEY)" == wJalrFAKEsecretKEY0000000000000000000000 ]] \
  && ok_t "A1 set aws: key id then secret, a fresh bash sees both" || bad_t "A1 set aws" "rc=$rc $out"
r=$(row aws)
[[ "$(jq -c '[.kind, .env, .connected]' <<<"$r")" == '["key",["AWS_ACCESS_KEY_ID","AWS_SECRET_ACCESS_KEY"],true]' ]] \
  && ok_t "A2 ls --json lists aws: kind key, both vars, connected" || bad_t "A2 ls aws" "$r"
[[ "$(runq ls)" != *wJalrFAKE* ]] && ok_t "A2 ls never prints the secret" || bad_t "A2 leak"
out=$(printf 'AKIAONLYONELINE00000\n' | run set aws); rc=$?
[[ $rc -ne 0 && "$out" == *"takes 2 value"* ]] && ok_t "A3 aws with one line refused" || bad_t "A3 one line" "rc=$rc $out"
out=$(run rm aws); rc=$?
[[ $rc -eq 0 && -z "$(seen AWS_ACCESS_KEY_ID)" && "$(jq -r .connected <<<"$(row aws)")" == false ]] \
  && ok_t "A4 rm aws: both gone, ls disconnected" || bad_t "A4 rm aws" "rc=$rc $out"
_tools_var_reserved AWS_ACCESS_KEY_ID && bad_t "A5 a secret gate may write AWS_ACCESS_KEY_ID to tools" \
  || ok_t "A5 a secret gate may write AWS_ACCESS_KEY_ID to tools (catalog extra)"

# --- L: ls ends with the google sign-in, read from files --------------------------
last=$(jq -c '.data.tools[-1]' <<<"$(runq ls)")
[[ "$last" == '{"id":"google","kind":"signin","env":[],"connected":false,"account":"","client":false,"legacy":false}' ]] \
  && ok_t "L1 ls: google is the last row, signin, no client, not connected, not legacy" || bad_t "L1 google row" "$last"
txt=$( ( JSON_MODE=0; cmd_tool ls ) 2>&1 | tail -1)
[[ "$txt" == $'google\t-\t' ]] && ok_t "L1 text ls: google -" || bad_t "L1 text ls" "$txt"
mkdir -p "$TOOL_GCLOUD_CONFIG/configurations"
printf '[core]\naccount = owner@example.com\nproject = demo-1\n' >"$TOOL_GCLOUD_CONFIG/configurations/config_default"
printf 'SQLite format 3\0fake' >"$TOOL_GCLOUD_CONFIG/credentials.db"
[[ "$(jq -c '[.connected, .account, .legacy]' <<<"$(row google)")" == '[false,"",true]' ]] \
  && ok_t "L2 an old gcloud Drive login alone: legacy true, still not connected" || bad_t "L2 legacy" "$(row google)"
out=$(printf 'x\n' | run set google); rc=$?
[[ $rc -ne 0 && "$out" == *"signs in"* ]] && ok_t "L3 tool set google refused: it is a sign-in" || bad_t "L3 set google" "rc=$rc $out"
[[ ! -e "$TMP/sudo.log" && ! -e "$TMP/gws.args" ]] && ok_t "L3 ls ran nothing (no gwscli, nothing as claude)" || bad_t "L3 ls ran" "$(cat "$TMP/sudo.log" 2>/dev/null)"

# --- C: the owner's client file -----------------------------------------------------
out=$(client_json | run google client "$TMP/x.json"); rc=$?
[[ $rc -eq 2 && "$out" == *stdin* ]] && ok_t "C1 a file named in argv is refused (2)" || bad_t "C1 argv" "rc=$rc $out"
out=$(jq -cn '{web: {client_id: "1-a.apps.googleusercontent.com", client_secret: "s"}}' | run google client); rc=$?
[[ $rc -eq 3 && "$out" == *"Web application"*"Desktop app"* ]] && ok_t "C2 a Web client is named as the wrong type (3)" || bad_t "C2 web" "rc=$rc $out"
out=$(client_json 'not-a-google-id' | run google client); rc=$?
[[ $rc -eq 3 && "$out" == *"client ID"* ]] && ok_t "C3 a client id that is not Google's is refused (3)" || bad_t "C3 id" "rc=$rc $out"
out=$(client_json "$CID"$'\n'"x" | run google client); rc=$?
[[ $rc -eq 3 ]] && ok_t "C3 a client id with a newline in it is refused (3)" || bad_t "C3 id newline" "rc=$rc $out"
out=$(client_json "$CID" '' | run google client); rc=$?
[[ $rc -eq 3 && "$out" == *"no client secret"* ]] && ok_t "C4 an empty secret is refused (3)" || bad_t "C4 secret" "rc=$rc $out"
out=$(printf 'not json at all' | run google client); rc=$?
[[ $rc -eq 3 && "$out" == *"not a Google sign-in file"* ]] && ok_t "C5 not JSON: refused (3)" || bad_t "C5 json" "rc=$rc $out"
out=$( { printf '{"installed":{"x":"'; head -c 16400 /dev/zero | tr '\0' a; printf '"}}'; } | run google client); rc=$?
[[ $rc -eq 3 && "$out" == *"too big"* ]] && ok_t "C6 over 16 KiB: refused (3)" || bad_t "C6 size" "rc=$rc ${out:0:200}"
[[ ! -e "$TMP/gws.args" && ! -e "$TMP/ensure.args" ]] && ok_t "C7 no refused file reached gwscli or the installer" || bad_t "C7 reached"
out=$(run google start); rc=$?
[[ $rc -eq 3 && "$out" == *"make your own Google sign-in file first: https://console.cloud.google.com/auth/overview/personal?"*"isAgent=true"* && "$(nsessions)" == 0 ]] \
  && ok_t "C8 start with no client: refused (3) with the setup link, no session" || bad_t "C8 start" "rc=$rc $out"
out=$(client_json | run google client); rc=$?
[[ $rc -eq 7 && "$out" == *"no installer"* ]] && ok_t "C9 no gwscli and no installer: refused (7)" || bad_t "C9 installer" "rc=$rc $out"
mv "$TMP/ensure.src" "$TOOL_ENSURE_CLI"
out=$(client_json | run google client); rc=$?
[[ $rc -eq 0 && "$(jq -c .data <<<"$(tail -1 <<<"$out")")" == "{\"tool\":\"google\",\"client\":true,\"clientId\":\"$CID\",\"project\":\"demo-project-1\"}" ]] \
  && ok_t "C10 a Desktop client file: ok {tool, client:true, clientId, project}" || bad_t "C10 client" "rc=$rc $out"
[[ "$(cat "$TMP/ensure.args")" == gwscli && -x "$TOOL_GWS_BIN" ]] && ok_t "C10 gwscli installed through 5dive-ensure-cli gwscli" || bad_t "C10 install"
[[ "$(cat "$TMP/gws.setup.mode")" == 600 && -z "$(ls -A "$TOOL_GWS_LOGIN_XDG" | grep -v '^gwscli$')" ]] \
  && ok_t "C10 gwscli read a 0600 temp file, and it is gone" || bad_t "C10 temp" "$(cat "$TMP/gws.setup.mode") $(ls -A "$TOOL_GWS_LOGIN_XDG")"
grep -q 'oauth_client_file=' "$TMP/gws.args" && [[ "$(tail -1 "$TMP/gws.env")" == "$TOOL_GWS_LOGIN_XDG" && "$(mode "$TOOL_GWS_LOGIN_XDG")" == 700 ]] \
  && grep -q "^claude: env XDG_CONFIG_HOME=$TOOL_GWS_LOGIN_XDG timeout 60 $TOOL_GWS_BIN auth setup" "$TMP/sudo.log" \
  && ok_t "C10 auth setup ran as claude against the LOGIN dir (0700)" || bad_t "C10 setup env" "$(tail -3 "$TMP/sudo.log")"
[[ "$(jq -r .installed.client_id "$LOGIN/client_credentials.json")" == "$CID" ]] && ok_t "C10 the client is registered" || bad_t "C10 registered"
[[ "$out" != *"$SECRET"* ]] && ! grep -qF "$SECRET" "$TMP/sudo.log" "$TMP/gws.args" \
  && ok_t "C10 the secret is in no output, no argv, no log" || bad_t "C10 secret leak"
[[ -n "$(gen)" && ! -e "$SHARE/token.json" ]] && ok_t "C10 registering signs the agents out (empty share, a generation)" || bad_t "C10 share"
[[ "$(jq -c '[.client, .connected]' <<<"$(row google)")" == '[true,false]' ]] && ok_t "C10 ls: client true, not connected" || bad_t "C10 ls" "$(row google)"
: >"$TMP/gws.setup.fail"
out=$(client_json | run google client); rc=$?
rm -f "$TMP/gws.setup.fail"
[[ $rc -ne 0 && "$out" != *"$SECRET"* && "$out" == *"<secret>"* ]] \
  && ok_t "C11 gwscli refusing (and echoing the secret): the error carries <secret>, never the secret" || bad_t "C11 scrub" "rc=$rc $out"
out=$(client_json | runq google client); rc=$?   # registered again for what follows
[[ $rc -eq 0 ]] && ok_t "C11 registered again" || bad_t "C11 again" "rc=$rc $out"

# --- S: start + the link and its port -------------------------------------------------
out=$(runq google start); rc=$?
S1=$(jq -r '.data.session' <<<"$out"); D1="$AUTH_SESSIONS_DIR/$S1"
[[ $rc -eq 0 && "$S1" =~ ^[0-9a-f]{16}$ && "$(jq -r .data.state <<<"$out")" == pending_url ]] \
  && ok_t "S1 start with a client and gwscli: {session, state:pending_url}" || bad_t "S1 start" "rc=$rc $out"
cmd=$(cat "$D1/tmux.sock.cmd" 2>/dev/null)
[[ "$cmd" == *"env XDG_CONFIG_HOME=$TOOL_GWS_LOGIN_XDG script -q -f -c \"bash $D1/login.sh\""* && "$cmd" == *"-s auth-$S1"* ]] \
  && ok_t "S1 the login runs the session's launcher under script, LOGIN dir as XDG_CONFIG_HOME" || bad_t "S1 cmd" "$cmd"
: >"$TMP/gws.args"
bash "$D1/login.sh"
want=$(printf '%s\n' auth login drive "gmail search_threads" "gmail get_thread" "gmail create_draft" "calendar list_calendars" "calendar list_events" "people get_user_profile" ---)
[[ "$(cat "$TMP/gws.args")" == "$want" ]] && ok_t "S1 launcher: gwscli auth login with the seven targets, each one word" || bad_t "S1 targets" "$(cat "$TMP/gws.args")"
grep -rq -- '--enable-gdrive-access' src/ bin/ && bad_t "S1 --enable-gdrive-access is still in src/ or bin/" \
  || ok_t "S1 --enable-gdrive-access appears nowhere in src/ or bin/"
URL='https://accounts.google.com/o/oauth2/v2/auth?access_type=offline&client_id=123-abc.apps.googleusercontent.com&redirect_uri=http%3A%2F%2F127.0.0.1%3A38123%2F&response_type=code&scope=openid&state=St4te'
printf 'Please open the following URL in your browser to log in:\r\n%s\r\nWaiting for authorization code on localhost:38123...\r\n' "$URL" >"$D1/login.log"
out=$(runq google poll "$S1")
[[ "$(jq -r .data.state <<<"$out")" == awaiting_code && "$(jq -r .data.url <<<"$out")" == "$URL" && "$(meta "$S1" .port)" == 38123 ]] \
  && ok_t "S2 poll: awaiting_code, the whole link, port 38123 recorded" || bad_t "S2 url" "$out $(meta "$S1" .port)"
[[ "$(jq -c '.data | keys' <<<"$out")" == '["account","error","session","state","url"]' ]] \
  && ok_t "S2 poll answers exactly {session, state, url, account, error}" || bad_t "S2 shape" "$out"

# --- U: submit the address --------------------------------------------------------------
GOOD="http://localhost:38123/?state=St4te&code=4/0AbC-def_123&scope=https://www.googleapis.com/auth/drive.file#frag"
out=$(printf '%s\n' "$GOOD" | run google submit "$S1" "$GOOD"); rc=$?
[[ $rc -eq 2 && "$out" == *stdin* ]] && ok_t "U1 an address in argv is refused (2)" || bad_t "U1 argv" "rc=$rc $out"
out=$(printf 'x\n' | run google submit "$S1" --code=4/0AbC); rc=$?
[[ $rc -eq 2 ]] && ok_t "U1 --code= is refused" || bad_t "U1 --code" "rc=$rc $out"
out=$(printf '4/0AbC-def_123\n' | run google submit "$S1"); rc=$?
[[ $rc -eq 3 && "$out" == *"paste the whole address from your browser's address bar, starting with http://127.0.0.1"* ]] \
  && ok_t "U2 a bare code: asked for the whole address (3)" || bad_t "U2 bare" "rc=$rc $out"
long="http://127.0.0.1:38123/?state=a&code=$(head -c 4100 /dev/zero | tr '\0' b)"
for bad in "http://evil.example:38123/?state=a&code=b" "https://127.0.0.1:38123/?state=a&code=b" \
           "http://127.0.0.1@example.com:38123/?state=a&code=b" "http://127.0.0.1/?state=a&code=b" \
           "http://127.0.0.1:38123/?state=a" "http://127.0.0.1:38123/?code=b" "http://127.0.0.1:38123/?state=a&code=" \
           "http://127.0.0.1:38123/?error=access_denied&state=a" "http://127.0.0.1:38123/?state=a&code=b'x" \
           'http://127.0.0.1:38123/?state=a&code=b"x' 'http://127.0.0.1:38123/?state=a&code=b\x' \
           "http://127.0.0.1:38123/?state=a&code=b x" "$long"; do
  out=$(printf '%s\n' "$bad" | run google submit "$S1"); rc=$?
  [[ $rc -eq 3 ]] && ok_t "U3 refused (3): ${bad:0:70}" || bad_t "U3 must refuse: ${bad:0:70}" "rc=$rc $out"
done
out=$(printf '%s\n' "http://127.0.0.1:41000/?state=a&code=b" | run google submit "$S1"); rc=$?
[[ $rc -eq 3 && "$out" == *"older sign-in"* ]] && ok_t "U4 another port: an older sign-in (3)" || bad_t "U4 port" "rc=$rc $out"
out=$(printf '%s\n%s\n' "$GOOD" second | run google submit "$S1"); rc=$?
[[ $rc -eq 3 ]] && ok_t "U4 two lines refused" || bad_t "U4 two lines" "rc=$rc $out"
[[ ! -e "$TMP/curl.cfg" ]] && ok_t "U4 no refused address reached the listener" || bad_t "U4 curl ran" "$(cat "$TMP/curl.cfg")"
out=$(printf '%s\r\n' "$GOOD" | runq google submit "$S1"); rc=$?
[[ $rc -eq 0 && "$(jq -r .data.state <<<"$out")" == submitted ]] && ok_t "U5 the whole address: submitted" || bad_t "U5 submit" "rc=$rc $out"
[[ "$(cat "$TMP/curl.cfg")" == 'url = "http://127.0.0.1:38123/?state=St4te&code=4/0AbC-def_123&scope=https://www.googleapis.com/auth/drive.file"' ]] \
  && ok_t "U5 delivered to 127.0.0.1:<port> with the query only (host rewritten, fragment dropped)" || bad_t "U5 cfg" "$(cat "$TMP/curl.cfg")"
a=$(cat "$TMP/curl.args")
[[ "$a" == *"-g"* && "$a" == *"--max-redirs 0"* && "$a" == *"--noproxy *"* && "$a" == *"-K -"* && "$a" != *4/0AbC* ]] \
  && ok_t "U5 curl: globoff, no redirects, no proxy, URL on stdin (never argv)" || bad_t "U5 args" "$a"
! grep -q '4/0AbC' "$TMP/sudo.log" && ok_t "U5 the code ran as nobody's argv" || bad_t "U5 code in sudo argv"
echo 'Invalid state' >"$TMP/curl.reply"
out=$(printf '%s\n' "$GOOD" | run google submit "$S1"); rc=$?
[[ $rc -eq 3 && "$out" == *"older sign-in"* ]] && ok_t "U6 listener says Invalid state: an older sign-in (3)" || bad_t "U6 invalid" "rc=$rc $out"
echo 'curl: (7) Failed to connect' >"$TMP/curl.reply"; echo 7 >"$TMP/curl.rc"
out=$(printf '%s\n' "$GOOD" | run google submit "$S1"); rc=$?
[[ $rc -eq 8 ]] && ok_t "U6 nothing listening: not running (8)" || bad_t "U6 refused" "rc=$rc $out"
echo 'Authorization successful!' >"$TMP/curl.reply"; rm -f "$TMP/curl.rc"

# --- P: poll ok publishes the share and the skill ------------------------------------------
cat >"$REGISTRY" <<'JSON'
{"agents":{"bob":{"type":"claude"},"cody":{"type":"codex"},"nosk":{"type":"claude","noSkills":true},"sandy":{"type":"claude"}}}
JSON
mkdir -p "$TMP/home/agent-bob" "$TMP/home/agent-cody" "$TMP/home/agent-nosk" "$TMP/home/agent-sandy" "$TOOL_GWS_CLAUDE_HOME/.claude"
G0=$(gen)
printf '{"refresh_token":"1//fakeRefresh","access_token":"ya29.fake"}' >"$LOGIN/token.json"
printf '\r\nAuthorization successful!\r\nLogged in as the following user:\r\nAda Example\r\n\r\nScript done on 2026-12-12 [COMMAND_EXIT_CODE="0"]\r\n' >>"$D1/login.log"
out=$(runq google poll "$S1")
[[ "$(jq -c '[.data.state, .data.account, .data.error]' <<<"$out")" == '["ok","Ada Example",null]' ]] \
  && ok_t "P1 poll: ok with the account from the Logged-in line" || bad_t "P1 ok" "$out"
[[ ! -e "$D1/tmux.sock.alive" ]] && ok_t "P1 the login is torn down" || bad_t "P1 teardown"
[[ "$(cat "$SHARE/token.json")" == "$(cat "$LOGIN/token.json")" && "$(mode "$SHARE/token.json")" == 640 \
   && "$(mode "$SHARE/client_credentials.json")" == 640 && "$(mode "$SHARE/account")" == 644 && "$(cat "$SHARE/account")" == "Ada Example" \
   && "$(mode "$SHARE")" == 2750 ]] \
  && ok_t "P1 share: token + client 640, account 644, dir 2750" || bad_t "P1 share" "$(ls -la "$SHARE")"
[[ -n "$(gen)" && "$(gen)" != "$G0" ]] && ok_t "P1 a new generation" || bad_t "P1 gen" "$(gen) vs $G0"
[[ -f "$TMP/home/agent-bob/.claude/skills/gwscli/SKILL.md" && -f "$TMP/home/agent-cody/.agents/skills/gwscli/SKILL.md" \
   && -f "$TOOL_GWS_CLAUDE_HOME/.claude/skills/gwscli/SKILL.md" && ! -e "$TMP/home/agent-nosk/.claude/skills/gwscli" \
   && ! -e "$TMP/home/agent-sandy/.claude/skills/gwscli" ]] \
  && ok_t "P1 Google's skill per seat (claude, codex dirs, the box's claude seat); not --no-skills, not outside group claude" \
  || bad_t "P1 skill" "$(find "$TMP/home" "$TOOL_GWS_CLAUDE_HOME" -name SKILL.md; cat "$STATE_DIR/tool-skills.log")"
grep -q "^agent-bob: .*skills install --dir=$TMP/home/agent-bob/.claude/skills --overwrite" "$TMP/sudo.log" \
  && ok_t "P1 the skill installs as the seat, --overwrite" || bad_t "P1 skill as seat" "$(grep skills "$TMP/sudo.log")"
[[ "$(jq -c '[.connected, .account, .client, .legacy]' <<<"$(row google)")" == '[true,"Ada Example",true,false]' ]] \
  && ok_t "P1 ls: connected as Ada Example, client, not legacy" || bad_t "P1 ls" "$(row google)"
out=$(printf '%s\n' "$GOOD" | run google submit "$S1"); rc=$?
[[ $rc -eq 3 && "$out" == *"already ended"* ]] && ok_t "P1 submit after ok refused" || bad_t "P1 late submit" "rc=$rc $out"

# Exit 0 but no Logged-in line: the account comes from `auth status`.
S2=$(runq google start | jq -r .data.session); D2="$AUTH_SESSIONS_DIR/$S2"
printf '{"refresh_token":"1//fakeRefresh2"}' >"$LOGIN/token.json"
printf '%s\r\nScript done [COMMAND_EXIT_CODE="0"]\r\n' "$URL" >"$D2/login.log"; rm -f "$D2/tmux.sock.alive"
out=$(runq google poll "$S2")
[[ "$(jq -c '[.data.state, .data.account]' <<<"$out")" == '["ok","Status Person"]' ]] \
  && ok_t "P2 exit 0 with no Logged-in line: ok, account from gwscli auth status" || bad_t "P2 status" "$out"
# A JSON profile gives its name.
S3=$(runq google start | jq -r .data.session); D3="$AUTH_SESSIONS_DIR/$S3"
printf '{"refresh_token":"1//fakeRefresh3"}' >"$LOGIN/token.json"
printf 'Logged in as the following user:\r\n{\r\n  "name": "Ada Json",\r\n  "picture": "x"\r\n}\r\n' >"$D3/login.log"
out=$(runq google poll "$S3")
[[ "$(jq -c '[.data.state, .data.account]' <<<"$out")" == '["ok","Ada Json"]' ]] \
  && ok_t "P3 a JSON profile after the Logged-in line: its name" || bad_t "P3 json" "$out"
# Exit 0 but the token is the one from before: not a sign-in.
S4=$(runq google start | jq -r .data.session); D4="$AUTH_SESSIONS_DIR/$S4"
printf 'Script done [COMMAND_EXIT_CODE="0"]\r\n' >"$D4/login.log"; rm -f "$D4/tmux.sock.alive"
out=$(runq google poll "$S4")
[[ "$(jq -r .data.state <<<"$out")" == error ]] && ok_t "P4 exit 0 with the OLD token: error, not ok" || bad_t "P4 old token" "$out"
# A refused code: the Error line.
S5=$(runq google start | jq -r .data.session); D5="$AUTH_SESSIONS_DIR/$S5"
printf '%s\r\nError: failed to exchange token: oauth2: "invalid_grant" "Bad Request"\r\nScript done [COMMAND_EXIT_CODE="1"]\r\n' "$URL" >"$D5/login.log"
_tg_meta "$D5" '.state = "submitted" | .port = 38123'
out=$(runq google poll "$S5")
[[ "$(jq -r .data.state <<<"$out")" == error && "$(jq -r .data.error <<<"$out")" == *"Error: failed to exchange token"* ]] \
  && ok_t "P5 exit 1 with gwscli's Error line: error carrying it" || bad_t "P5 error" "$out"
# The port from the Waiting line when the link has none.
S6=$(runq google start | jq -r .data.session); D6="$AUTH_SESSIONS_DIR/$S6"
printf 'https://accounts.google.com/o/oauth2/v2/auth?client_id=1&state=x\r\nWaiting for authorization code on localhost:40111...\r\n' >"$D6/login.log"
runq google poll "$S6" >/dev/null
[[ "$(meta "$S6" .state)" == awaiting_code && "$(meta "$S6" .port)" == 40111 ]] && ok_t "P6 port from the Waiting line" || bad_t "P6 port" "$(meta "$S6" .port)"
# A login that dies before a link says why.
S7=$(runq google start | jq -r .data.session)
[[ "$(meta "$S6" .state)" == expired ]] && ok_t "P7 a newer start expires the live session" || bad_t "P7 replace" "$(meta "$S6" .state)"
printf 'Error: failed to load stored client credentials\r\n' >"$AUTH_SESSIONS_DIR/$S7/login.log"; rm -f "$AUTH_SESSIONS_DIR/$S7/tmux.sock.alive"
out=$(runq google poll "$S7")
[[ "$(jq -r .data.state <<<"$out")" == error && "$(jq -r .data.error <<<"$out")" == *"failed to load stored client"* ]] \
  && ok_t "P7 login gone before a link: error carrying its Error line" || bad_t "P7 error" "$out"
out=$(runq google cancel "$S7"); rc=$?
[[ $rc -eq 0 ]] && ok_t "P7 cancel answers" || bad_t "P7 cancel" "rc=$rc $out"

# --- I: client registered but gwscli gone: start installs it detached ------------------------
rm -f "$TOOL_GWS_BIN" "$TMP/ensure.args"
out=$(runq google start); I1=$(jq -r .data.session <<<"$out")
[[ "$(jq -r .data.state <<<"$out")" == installing ]] && ok_t "I1 gwscli missing: installing at once" || bad_t "I1 installing" "$out"
wait_install "$I1" && [[ "$(cat "$TMP/ensure.args")" == gwscli ]] && ok_t "I1 the detached installer ran 5dive-ensure-cli gwscli" || bad_t "I1 installer"
[[ "$(jq -r .data.state <<<"$(runq google poll "$I1")")" == pending_url && -s "$AUTH_SESSIONS_DIR/$I1/tmux.sock.cmd" ]] \
  && ok_t "I1 the poll after the install starts the login" || bad_t "I1 login"

# --- R: rm google signs everyone out, keeps the client ------------------------------------------
G1=$(gen); : >"$TMP/gws.args"; : >"$TMP/gcloud.args"
out=$(run rm google); rc=$?
[[ $rc -eq 0 && "$(jq -c '.data' <<<"$(tail -1 <<<"$out")")" == '{"tool":"google","connected":false}' ]] \
  && ok_t "R1 rm google answers connected:false" || bad_t "R1 rm" "rc=$rc $out"
grep -qx logout "$TMP/gws.args" && [[ "$(tail -1 "$TMP/gws.env")" == "$TOOL_GWS_LOGIN_XDG" && ! -e "$LOGIN/token.json" ]] \
  && ok_t "R1 gwscli auth logout ran against the LOGIN dir; its token is gone" || bad_t "R1 logout" "$(cat "$TMP/gws.args")"
[[ ! -e "$SHARE/token.json" && ! -e "$SHARE/account" && -n "$(gen)" && "$(gen)" != "$G1" ]] \
  && ok_t "R1 the share is empty and has a new generation" || bad_t "R1 share" "$(ls -A "$SHARE")"
[[ "$(cat "$TMP/gcloud.args")" == "auth revoke --all --quiet" && -z "$(_tool_google_account)" ]] \
  && ok_t "R1 the old gcloud login is revoked and unset too" || bad_t "R1 gcloud" "$(cat "$TMP/gcloud.args")"
[[ "$(jq -c '[.connected, .client, .legacy]' <<<"$(row google)")" == '[false,true,false]' ]] \
  && ok_t "R1 ls: not connected, client still registered, not legacy" || bad_t "R1 ls" "$(row google)"

# --- SH: the shim every agent calls ---------------------------------------------------------------
REAL="$TMP/real-gwscli"
printf '#!/usr/bin/env bash\nprintf "real:%%s\\n" "$*"\n' >"$REAL"; chmod 755 "$REAL"
shim() { env -u XDG_CONFIG_HOME FIVEDIVE_GWS_SHARE_DIR="$TMP/sh-share" FIVEDIVE_GWSCLI_REAL="$REAL" HOME="$TMP/agentA" "$@"; }
mkdir -p "$TMP/sh-share" "$TMP/agentA"
out=$(shim bash bin/gwscli drive list 2>&1); rc=$?
[[ $rc -eq 0 && "$out" == "real:drive list" && ! -e "$TMP/agentA/.config" ]] && ok_t "SH1 no generation: runs gwscli, copies nothing" || bad_t "SH1" "rc=$rc $out"
printf 'tok-1' >"$TMP/sh-share/token.json"; printf 'cli' >"$TMP/sh-share/client_credentials.json"; echo g1 >"$TMP/sh-share/generation"
out=$(shim bash bin/gwscli auth status 2>&1); rc=$?
C="$TMP/agentA/.config/gwscli"
[[ $rc -eq 0 && "$out" == "real:auth status" && "$(cat "$C/token.json")" == tok-1 && "$(mode "$C/token.json")" == 600 \
   && "$(mode "$C/client_credentials.json")" == 600 && "$(mode "$C")" == 700 && "$(cat "$C/.5dive-generation")" == g1 ]] \
  && ok_t "SH2 new generation: share copied 0600 into a 0700 dir, marker g1, then gwscli" || bad_t "SH2" "rc=$rc $out $(ls -la "$C")"
printf 'refreshed-by-agent' >"$C/token.json"
shim bash bin/gwscli x >/dev/null 2>&1
[[ "$(cat "$C/token.json")" == refreshed-by-agent ]] && ok_t "SH3 same generation: the agent's own refreshed token is kept" || bad_t "SH3"
printf 'tok-2' >"$TMP/sh-share/token.json"; echo g2 >"$TMP/sh-share/generation"
shim bash bin/gwscli x >/dev/null 2>&1
[[ "$(cat "$C/token.json")" == tok-2 && "$(cat "$C/.5dive-generation")" == g2 ]] && ok_t "SH4 a newer generation re-copies" || bad_t "SH4"
out=$(env FIVEDIVE_GWS_SHARE_DIR="$TMP/sh-share" FIVEDIVE_GWSCLI_REAL="$REAL" HOME="$TMP/agentA" XDG_CONFIG_HOME="$TMP/agentA/xdg" bash bin/gwscli y 2>&1)
[[ "$(cat "$TMP/agentA/xdg/gwscli/token.json" 2>/dev/null)" == tok-2 ]] && ok_t "SH5 XDG_CONFIG_HOME is honoured" || bad_t "SH5" "$out"
rm -f "$TMP/sh-share/token.json"; echo g3 >"$TMP/sh-share/generation"
out=$(shim bash bin/gwscli z 2>&1); rc=$?
[[ $rc -eq 0 && "$out" == "real:z" && ! -e "$C/token.json" && ! -e "$C/.5dive-generation" ]] \
  && ok_t "SH6 signed out on the box: the copy and its marker go, gwscli still runs" || bad_t "SH6" "rc=$rc $out $(ls -A "$C")"
mkdir -p "$TMP/agentB/.config/gwscli"; printf 'own' >"$TMP/agentB/.config/gwscli/token.json"
env -u XDG_CONFIG_HOME FIVEDIVE_GWS_SHARE_DIR="$TMP/sh-share" FIVEDIVE_GWSCLI_REAL="$REAL" HOME="$TMP/agentB" bash bin/gwscli q >/dev/null 2>&1
[[ "$(cat "$TMP/agentB/.config/gwscli/token.json")" == own ]] && ok_t "SH7 an agent's own sign-in (no marker) is left alone" || bad_t "SH7"
if (( EUID != 0 )); then
  printf 'tok-4' >"$TMP/sh-share/token.json"; echo g4 >"$TMP/sh-share/generation"
  mkdir -p "$TMP/agentC"; chmod 500 "$TMP/agentC"
  out=$(env -u XDG_CONFIG_HOME FIVEDIVE_GWS_SHARE_DIR="$TMP/sh-share" FIVEDIVE_GWSCLI_REAL="$REAL" HOME="$TMP/agentC" bash bin/gwscli w 2>&1); rc=$?
  chmod 700 "$TMP/agentC"
  [[ $rc -eq 0 && "$out" == *"running it anyway"* && "$out" == *"real:w"* ]] && ok_t "SH8 a sync it cannot write: warns, still runs gwscli" || bad_t "SH8" "rc=$rc $out"
else
  ok_t "SH8 skipped as root (a 0500 dir does not stop root)"
fi

# --- E: bin/5dive-ensure-cli gwscli ---------------------------------------------------------------
mkdir -p "$TMP/e/bin" "$TMP/e/lib"
cat >"$TMP/e/bin/sudo" <<'SH'
#!/usr/bin/env bash
while [[ "${1:-}" == -* ]]; do shift; done
exec "$@"
SH
cat >"$TMP/e/bin/curl" <<SH
#!/usr/bin/env bash
out=""; url=""
while (( \$# )); do case "\$1" in -o) out="\$2"; shift 2 ;; http*) url="\$1"; shift ;; *) shift ;; esac; done
printf '%s\n' "\$url" >"$TMP/e/url"
if [[ -e "$TMP/e/broken" ]]; then printf '#!/bin/sh\nexit 1\n' >"\$out"; else printf '#!/bin/sh\necho gwscli version 1\n' >"\$out"; fi
SH
chmod 755 "$TMP/e/bin/sudo" "$TMP/e/bin/curl"
ens() { env PATH="$TMP/e/bin:$PATH" FIVEDIVE_GWS_LIB_DIR="$TMP/e/lib" bash bin/5dive-ensure-cli gwscli; }
: >"$TMP/e/broken"
ens >/dev/null 2>&1; rc=$?
[[ $rc -ne 0 && -z "$(ls -A "$TMP/e/lib")" ]] && ok_t "E1 a download that does not run: fails, leaves nothing" || bad_t "E1 broken" "rc=$rc $(ls -A "$TMP/e/lib")"
rm -f "$TMP/e/broken"
ens >/dev/null 2>&1; rc=$?
case "$(uname -m)" in aarch64|arm64) os=linux_arm64 ;; *) os=linux ;; esac
[[ $rc -eq 0 && -x "$TMP/e/lib/gwscli" && "$(mode "$TMP/e/lib/gwscli")" == 755 && "$(cat "$TMP/e/url")" == "https://dl.google.com/workspace-cli/$os/gwscli" \
   && "$(ls -A "$TMP/e/lib")" == gwscli ]] \
  && ok_t "E2 downloads dl.google.com/workspace-cli/$os/gwscli, 755, renamed into place" || bad_t "E2 install" "rc=$rc $(cat "$TMP/e/url") $(ls -la "$TMP/e/lib")"
rm -f "$TMP/e/url"
ens >/dev/null 2>&1; rc=$?
[[ $rc -eq 0 && ! -e "$TMP/e/url" ]] && ok_t "E3 already installed: exit 0, no download" || bad_t "E3 idempotent" "rc=$rc"
grep -qx gwscli bin/host-scripts.manifest && [[ -x bin/gwscli ]] && ok_t "E4 the shim ships: host-scripts.manifest names gwscli" || bad_t "E4 manifest"

# --- X: the real CLI runs under errexit + pipefail; the harness's set +e hides that ---
strict() { ( set -euo pipefail; cmd_tool "$@" ) 2>/dev/null; }
out=$(strict ls); rc=$?
[[ $rc -eq 0 && "$(jq -r '.data.tools[-1].id' <<<"$out")" == google ]] && ok_t "X1 ls under errexit: rc 0" || bad_t "X1 ls" "rc=$rc $out"
out=$(client_json | strict google client); rc=$?
[[ $rc -eq 0 ]] && ok_t "X1 client under errexit: rc 0" || bad_t "X1 client" "rc=$rc $out"
out=$(strict google start); rc=$?
X=$(jq -r '.data.session' <<<"$out")
[[ $rc -eq 0 && "$X" =~ ^[0-9a-f]{16}$ ]] && ok_t "X1 start under errexit: rc 0" || bad_t "X1 start" "rc=$rc $out"
out=$(strict google poll "$X"); rc=$?
[[ $rc -eq 0 && "$(jq -r .data.state <<<"$out")" == pending_url ]] && ok_t "X1 poll (no link yet) under errexit: rc 0" || bad_t "X1 poll" "rc=$rc $out"
printf '%s\r\n' "$URL" >"$AUTH_SESSIONS_DIR/$X/login.log"
out=$(strict google poll "$X"); rc=$?
[[ $rc -eq 0 && "$(jq -r .data.state <<<"$out")" == awaiting_code ]] && ok_t "X1 poll (link) under errexit: rc 0" || bad_t "X1 poll link" "rc=$rc $out"
out=$(printf '%s\n' "$GOOD" | strict google submit "$X"); rc=$?
[[ $rc -eq 0 ]] && ok_t "X1 submit under errexit: rc 0" || bad_t "X1 submit" "rc=$rc $out"
printf '{"refresh_token":"1//x"}' >"$LOGIN/token.json"
printf 'Logged in as the following user:\r\nAda Strict\r\n' >>"$AUTH_SESSIONS_DIR/$X/login.log"
out=$(strict google poll "$X"); rc=$?
[[ $rc -eq 0 && "$(jq -r .data.state <<<"$out")" == ok ]] && ok_t "X1 poll (signed in) under errexit: rc 0, ok" || bad_t "X1 poll ok" "rc=$rc $out"
out=$(strict rm google); rc=$?
[[ $rc -eq 0 ]] && ok_t "X1 rm google under errexit: rc 0" || bad_t "X1 rm" "rc=$rc $out"

# --- N: root-only ---------------------------------------------------------------------------
nonroot() { ( require_root() { fail "$E_PERMISSION" "must run as root"; }; cmd_tool "$@" ) 2>/dev/null; }
before=$(nsessions)
for v in "google client" "google start" "google poll $S1" "google cancel $S1" "rm google" "set aws"; do
  # shellcheck disable=SC2086
  out=$(client_json | nonroot $v); rc=$?
  [[ $rc -eq 10 ]] && ok_t "N1 not root: tool $v refused (10)" || bad_t "N1 tool $v" "rc=$rc $out"
done
out=$(printf '%s\n' "$GOOD" | nonroot google submit "$S1"); rc=$?
[[ $rc -eq 10 ]] && ok_t "N1 not root: tool google submit refused (10)" || bad_t "N1 submit" "rc=$rc $out"
[[ "$(nsessions)" == "$before" ]] && ok_t "N1 no refused start made a session" || bad_t "N1 sessions" "$(nsessions)"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
