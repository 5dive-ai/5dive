#!/usr/bin/env bash
# DIVE-12113: a webhook trigger made with --auth=link takes its secret inside
# the link, POST /hooks/<name>/<secret>, for a service that can neither sign a
# body nor set a header (amoCRM). Its sibling trigger_link_retry_unit.sh holds
# the bodies and the retries.
#   * right link -> one task; wrong or missing secret -> no task, exit 6
#   * only a trigger made with --auth=link takes one; rotate ends the old link
#   * the secret is in no database row, saved call or log line
#   * a slow box still answers inside 2 seconds, and still makes the task
#   * no link is handed out where the web front would log it
# No root, no network: the built artifact against a throwaway STATE_DIR.
set -uo pipefail
trap 'rc=$?; [[ -n "${SRV_PID:-}" ]] && kill "$SRV_PID" 2>/dev/null; echo "HARNESS-RC=$rc"' EXIT
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
cd "$(dirname "$0")/.." || exit 1
# shellcheck disable=SC1091
. tests/lib/trigger_link_fixture.sh
# Set here too: CI's verdict probe looks for the counter in this file.
P=0; F=0; S=0

# --- add --------------------------------------------------------------------------
add amo "$LINK" --auth=link > "$TMP/add.json" 2>/dev/null
chk "link webhook created" link "$(jq -r '.data.auth' "$TMP/add.json")"
chk "add never prints the secret" 0 "$(grep -c "$LINK" "$TMP/add.json")"
chk "auth mode file is owner-only" 600 "$(stat -c %a "$STATE_DIR/triggers/secrets/amo.auth" 2>/dev/null)"
add signed "$LINK" >/dev/null 2>&1
add phone "$LINK" --auth=bearer >/dev/null 2>&1
for bad in short 'has/slash/0123456789abcdef0123456789' 'has space 0123456789abcdef0123456789' "$(printf 'a%.0s' {1..129})"; do
  add "bad-secret" "$bad" --auth=link >/dev/null 2>&1; chk "refused as a link secret: ${bad:0:12}" 3 "$?"
done
printf '%s\n' "$LINK" | "$FIVE" trigger add github --name=gh-link --event=issues.labeled --repo=a/b --assignee=alpha \
  --auth=link --secret-from-stdin --json >/dev/null 2>&1
chk "GitHub refuses --auth=link" 3 "$?"
"$FIVE" trigger ls --json > "$TMP/ls.json" 2>/dev/null
chk "ls says which kind each webhook is" "amo=link phone=bearer signed=hmac" "$(jq -r '[.data.triggers[]|"\(.name)=\(.auth)"]|join(" ")' "$TMP/ls.json")"
chk "ls offers link here" true "$(jq -r '.data.auth_modes|index("link")!=null' "$TMP/ls.json")"
chk "ls never prints a secret" 0 "$(grep -c "$LINK" "$TMP/ls.json")"
chk "show says the kind" link "$("$FIVE" trigger show amo --json 2>/dev/null | jq -r '.data.trigger.auth')"

# --- no link where the web front would log it ---------------------------------------
printf 'box.example {\n    handle /hooks/* {\n        reverse_proxy localhost:3101\n    }\n    handle /x/* {\n        log_skip\n    }\n}\n' > "$TMP/old.Caddyfile"
FIVE_TRIGGER_CADDYFILE="$TMP/old.Caddyfile" add unready "$LINK" --auth=link > "$TMP/unready.json" 2>&1
chk "a front that logs /hooks/ gets no link" 3 "$?"
chk "and says so in the frozen words" 1 "$(has "$(cat "$TMP/unready.json")" 'link webhooks are not ready on this server')"
chk "and ls does not offer it" false "$(FIVE_TRIGGER_CADDYFILE="$TMP/old.Caddyfile" "$FIVE" trigger ls --json 2>/dev/null | jq -r '.data.auth_modes|index("link")!=null')"
FIVE_TRIGGER_CADDYFILE="$TMP/old.Caddyfile" add still-signed "$LINK" >/dev/null 2>&1
chk "a signed webhook is still made there" 0 "$?"
CUT='    log default {\n        format filter {\n            wrap json\n            fields {\n                request>uri regexp "^(/hooks/[^/?]*)[/?].*" "$1/-"\n            }\n        }\n    }'
SITE='box.example {\n    handle /hooks/* {\n        log_skip\n        reverse_proxy localhost:3101\n    }\n}'
printf '%b\n' "$SITE" > "$TMP/half.Caddyfile"
FIVE_TRIGGER_CADDYFILE="$TMP/half.Caddyfile" add half "$LINK" --auth=link >/dev/null 2>&1
chk "one of the two log lines is not enough" 3 "$?"
printf '%b\n' "{\n$CUT\n}\n$SITE" > "$TMP/new.Caddyfile"
FIVE_TRIGGER_CADDYFILE="$TMP/new.Caddyfile" add ready "$LINK" --auth=link >/dev/null 2>&1
chk "a front that keeps links out of both logs gets one" 0 "$?"

# --- wrong secrets, and links on triggers that never asked for one ----------------------
BEFORE="$(tasks_now)"
form "$TMP/x" 'text=let me in'
recv amo "$TMP/x" "${LINK%?}0" >/dev/null 2>&1;      chk "wrong secret is an auth failure" 6 "$?"
recv amo "$TMP/x" "${LINK}0" >/dev/null 2>&1;        chk "a longer one too" 6 "$?"
recv amo "$TMP/x" "" >/dev/null 2>&1;                chk "an empty one too" 6 "$?"
"$FIVE" trigger receive amo --payload-file="$TMP/x" --json >/dev/null 2>&1; chk "none at all too" 6 "$?"
recv signed "$TMP/x" "$LINK" >/dev/null 2>&1;        chk "a signed trigger refuses even its right secret in a link" 6 "$?"
recv phone "$TMP/x" "$LINK" >/dev/null 2>&1;         chk "a bearer trigger refuses it too" 6 "$?"
printf '%s\n' "$LINK" | "$FIVE" trigger receive amo --payload-file="$TMP/x" --bearer-from-stdin --json >/dev/null 2>&1
chk "a link trigger takes no bearer token" 6 "$?"
chk "none of them made a task" "$BEFORE" "$(tasks_now)"
recv amo "$TMP/x" "$LINK" > "$TMP/x.out" 2>/dev/null
chk "a stranger's try with the same bytes does not block the real call" accepted "$(jq -r '.data.outcome' "$TMP/x.out")"

# --- over HTTP: the CLI's own receiver ------------------------------------------------
serve(){ PORT="$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')"
  "$@" trigger serve --listen="127.0.0.1:$PORT" >"$TMP/srv.out" 2>>"$TMP/srv.err" & SRV_PID=$!
  for _ in {1..80}; do python3 -c 'import sys,urllib.request;urllib.request.urlopen("http://127.0.0.1:%s/healthz"%sys.argv[1],timeout=1)' "$PORT" 2>/dev/null && break; sleep .05; done; }
stop(){ kill "$SRV_PID" 2>/dev/null; wait "$SRV_PID" 2>/dev/null; SRV_PID=""; }
post(){ python3 - "$PORT" "$1" "$2" <<'PY'
import sys, time, urllib.request, urllib.error
port, path, f = sys.argv[1:]
t = time.time()
req = urllib.request.Request("http://127.0.0.1:%s%s" % (port, path), data=open(f, "rb").read(), method="POST")
try:
    with urllib.request.urlopen(req, timeout=30) as r: code, body = r.status, r.read().decode()
except urllib.error.HTTPError as e: code, body = e.code, e.read().decode()
print("%d %d %s" % (code, time.time() - t < 2, body))
PY
}
# What each call is answered, not how fast: on a loaded runner a call can take
# longer than the limit and hear "received". The slow arm below grades the limit.
sed 's/^LINK_ANSWER_S = 1\.5$/LINK_ANSWER_S = 25/' "$FIVE" > "$TMP/5dive-patient"; chmod +x "$TMP/5dive-patient"
chk "the patient copy is patched" 1 "$(grep -c '^LINK_ANSWER_S = 25$' "$TMP/5dive-patient")"
serve "$TMP/5dive-patient"
form "$TMP/h1" 'text=over http'
chk "HTTP: the link makes a task" 202 "$(post "/hooks/amo/$LINK" "$TMP/h1" | cut -d' ' -f1)"
chk "HTTP: sent again, 200 and no task" 200 "$(post "/hooks/amo/$LINK" "$TMP/h1" | cut -d' ' -f1)"
UNKNOWN='404 {"ok":false,"error":"not found"}'
no(){ post "$1" "$TMP/h1" | cut -d' ' -f1,3-; }
chk "HTTP: wrong secret reads as an unknown address" "$UNKNOWN" "$(no "/hooks/amo/${LINK%?}0")"
chk "HTTP: no secret, the same" "$UNKNOWN" "$(no "/hooks/amo")"
chk "HTTP: a signed trigger's link, the same" "$UNKNOWN" "$(no "/hooks/signed/$LINK")"
chk "HTTP: an unknown name, the same" "$UNKNOWN" "$(no "/hooks/nobody/$LINK")"
stop
# Started through sudo by someone who can open nothing of root's (DIVE-12087): a
# file you name is read as you, and the receiver's own payload file must not be.
# The copy says it is root, has a caller, and every read as that caller fails.
sed -e 's/^_own_rights_at_root() {.*/_own_rights_at_root() { true; }/' \
    -e 's/^_sudo_caller() {$/_sudo_caller() { printf caller; return 0;/' \
    -e "s|^    runuser -u \"\$who\" -- \"\$@\"\$|    printf 'read as %s\\\\n' \"\$who\" >>\"$TMP/drops\"; exit 1|" \
    "$TMP/5dive-patient" > "$TMP/5dive-sudo"; chmod +x "$TMP/5dive-sudo"
chk "the sudo copy is patched in three places" 3 "$(diff "$TMP/5dive-patient" "$TMP/5dive-sudo" | grep -c '^>')"
form "$TMP/h3" 'text=through sudo'
: > "$TMP/drops"
FIVE="$TMP/5dive-sudo" recv amo "$TMP/h3" "$LINK" > "$TMP/sudo.out" 2>&1
chk "control: a payload the caller names is read as the caller, and refused" "1 read as caller" "$(has "$(cat "$TMP/sudo.out")" 'must name a readable') $(sort -u "$TMP/drops")"
serve "$TMP/5dive-sudo"; : > "$TMP/drops"
chk "HTTP: under sudo the receiver still opens its own payload" 202 "$(post "/hooks/amo/$LINK" "$TMP/h3" | cut -d' ' -f1)"
chk "HTTP: and the task is made" 1 "$(sq "SELECT COUNT(*) FROM tasks WHERE title='through sudo';")"
chk "HTTP: nothing was read as the caller" "" "$(cat "$TMP/drops")"
stop
# a slow box: the answer is on time, the task is still made
printf '#!/usr/bin/env bash\n[[ "$2" == receive ]] && sleep 3\nexec %q "$@"\n' "$FIVE" > "$TMP/slow"; chmod +x "$TMP/slow"
sed "/FIVE_TRIGGER_BIN:-/s|^  local self; self=.*|  local self=\"$TMP/slow\"|" "$FIVE" > "$TMP/5dive-slow"; chmod +x "$TMP/5dive-slow"
chk "the slow stand-in is wired in" 1 "$(grep -c "local self=\"$TMP/slow\"" "$TMP/5dive-slow")"
serve "$TMP/5dive-slow"
form "$TMP/h2" 'text=slow box'
OUT="$(post "/hooks/amo/$LINK" "$TMP/h2")"
chk "HTTP: a slow box answers 202 inside 2 seconds" "202 1" "$(cut -d' ' -f1,2 <<<"$OUT")"
for _ in {1..150}; do [[ "$(sq "SELECT COUNT(*) FROM tasks WHERE title='slow box';")" -ge 1 ]] && break; sleep .2; done
chk "HTTP: and still makes the task" 1 "$(sq "SELECT COUNT(*) FROM tasks WHERE title='slow box';")"
stop

# --- the secret is nowhere but its own file ---------------------------------------------
chk "not in the database" 0 "$(sqlite3 "$DB" .dump | grep -c -- "$LINK")"
chk "not in the receiver's log" 0 "$(grep -c -- "$LINK" "$TMP/srv.err")"
chk "the log still names the hook" 1 "$([[ "$(grep -c 'POST /hooks/amo$' "$TMP/srv.err")" -ge 3 ]] && echo 1 || echo 0)"
chk "on disk only in the secrets folder" "" "$(grep -rl -- "$LINK" "$STATE_DIR" 2>/dev/null | grep -v '/triggers/secrets/')"

# --- rotate ends the old link; rm takes the mode with it ----------------------------------
printf 'too-short\n' | "$FIVE" trigger rotate amo --secret-from-stdin --json >/dev/null 2>&1
chk "rotate refuses a weak link secret" 3 "$?"
printf '%s\n' "$NEW" | "$FIVE" trigger rotate amo --secret-from-stdin --json >/dev/null 2>&1
form "$TMP/z" 'text=after rotate'
recv amo "$TMP/z" "$LINK" >/dev/null 2>&1; chk "the old link is dead" 6 "$?"
recv amo "$TMP/z" "$NEW" > "$TMP/z.out" 2>/dev/null; chk "the new one works" accepted "$(jq -r '.data.outcome' "$TMP/z.out")"
"$FIVE" trigger rm amo --json >/dev/null 2>&1
add amo "$LINK" >/dev/null 2>&1
recv amo "$TMP/z" "$LINK" >/dev/null 2>&1; chk "removed and made again as signed: takes no link" 6 "$?"

rm -rf "$TMP"
summary
(( F == 0 ))
