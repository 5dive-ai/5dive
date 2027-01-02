#!/usr/bin/env bash
# DIVE-5366: `5dive tool set|rm|ls` — the keys the Mini App's Settings -> Tools
# pastes onto the box, and the BASH_ENV line that hands them to every agent.
#   * a saved key is an `export VAR='value'` line a fresh bash picks up through
#     BASH_ENV (the agent's next command), and a removed one is gone the same way
#   * a value that could break out of its quotes, or the wrong number of
#     fields, is refused and nothing is written
#   * the unit points BASH_ENV at a 644 shim that sources that file, and a seat
#     that cannot read it gets no key and no stderr (DIVE-5373)
# Isolation: src/ sourced into a throwaway connectors dir; no root, no network.
# Run: bash tests/tool_keys_unit.sh
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; kill ${CB_PID:-} ${TRY_PID:-} 2>/dev/null; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
TMP="$(mktemp -d /tmp/tool-keys-unit.XXXXXX)"
export FIVEDIVE_CONNECTOR_DIR="$TMP/connectors"
mkdir -p "$FIVEDIVE_CONNECTOR_DIR"
# Never the host's own tailscale (DIVE-7996): its row reads not connected here.
export FIVEDIVE_TAILSCALE_BIN="$TMP/no-tailscale"
# Never a real service (DIVE-12303): nothing answers here, so every key saves, as on a service that is down.
export FIVE_TOOL_TRY_BASE="http://127.0.0.1:1"

for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh cmd_tool.sh; do
  # shellcheck source=/dev/null
  source "src/$f"
done
TOOLS_WRITE_LOCK="$TMP/lock"
TOOL_GCLOUD_CONFIG="$TMP/gcloud"   # never the host's real gcloud login (DIVE-5934)
require_root() { :; }
JSON_MODE=1
set +e
# DIVE-12039: run on an agent's seat, this harness inherited the box's REAL keys,
# failed three arms on them and printed one. None of them belong in here.
for v in $(compgen -e); do
  if [[ "$v" =~ _(KEY|TOKEN|SECRET|PASSWORD)$ || " ${TOOL_ENV[*]} " == *" $v "* ]]; then unset "$v"; fi
done

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }
F="$TOOLS_ENV_FILE"
# `fail` exits, so every verb runs in a subshell.
run() { ( cmd_tool "$@" ) 2>&1; }
seen() { BASH_ENV="$F" /bin/bash -c "printf '%s' \"\${$1:-}\""; }

[[ "$F" == "$FIVEDIVE_CONNECTOR_DIR/tools.sh" ]] && ok_t "T0 the key file lives in the connectors dir" || bad_t "T0 key file path" "$F"

# --- T1: set -> one export line, 640, and a fresh bash sees it -----------------
out=$(printf 'ghp_FAKE1234567890\n' | run set github); rc=$?
[[ $rc -eq 0 && "$out" == *'"connected":true'* ]] && ok_t "T1 set github answers connected" || bad_t "T1 set github" "rc=$rc $out"
[[ "$(grep -c "^export GH_TOKEN='ghp_FAKE1234567890'$" "$F")" == 1 ]] && ok_t "T1 file holds GH_TOKEN as one export line" || bad_t "T1 export line" "$(cat "$F")"
[[ "$(stat -c %a "$F")" == 640 ]] && ok_t "T1 file is 640" || bad_t "T1 mode" "$(stat -c %a "$F")"
[[ "$(seen GH_TOKEN)" == ghp_FAKE1234567890 ]] && ok_t "T1 a fresh bash with BASH_ENV sees GH_TOKEN" || bad_t "T1 BASH_ENV pickup" "$(seen GH_TOKEN)"

# --- T2: ls reports presence only ---------------------------------------------
out=$(run ls)
gh=$(jq -r '.data.tools[] | select(.id=="github") | .connected' <<<"$out")
el=$(jq -r '.data.tools[] | select(.id=="elevenlabs") | .connected' <<<"$out")
n=$(jq -r '.data.tools | length' <<<"$out")
# Every catalog key tool + tailscale + the google sign-in row. Derived from
# TOOL_IDS (DIVE-9959), so a new tile's PR does not rewrite every count here.
ROWS=$(( ${#TOOL_IDS[@]} + 2 ))
[[ "$gh" == true && "$el" == false && "$n" == "$ROWS" ]] && ok_t "T2 ls: github connected, elevenlabs not, every key tool + tailscale + google" || bad_t "T2 ls" "$out"
[[ "$out" != *ghp_FAKE* ]] && ok_t "T2 ls never prints a key" || bad_t "T2 ls leaks" "$out"

# --- T3: replace is idempotent; another tool's line survives -------------------
printf 'ghp_SECOND12345678\n' | run set github >/dev/null
printf 'sk_el_FAKE_123456\n' | run set elevenlabs >/dev/null
[[ "$(grep -c '^export GH_TOKEN=' "$F")" == 1 && "$(seen GH_TOKEN)" == ghp_SECOND12345678 ]] \
  && ok_t "T3 a second save replaces, never duplicates" || bad_t "T3 replace" "$(cat "$F")"
[[ "$(seen ELEVENLABS_API_KEY)" == sk_el_FAKE_123456 ]] && ok_t "T3 elevenlabs saved beside github" || bad_t "T3 elevenlabs" "$(cat "$F")"

# --- T3b (DIVE-9570): the phone platforms save like any key tool -------------
printf 'vapi_FAKE_0123456789\n' | run set vapi >/dev/null
printf 'key_retell_FAKE_42\n' | run set retell >/dev/null
[[ "$(seen VAPI_API_KEY)" == vapi_FAKE_0123456789 && "$(seen RETELL_API_KEY)" == key_retell_FAKE_42 ]] \
  && ok_t "T3b vapi and retell saved under their own variables" || bad_t "T3b phone keys" "$(cat "$F")"
out=$(run ls --json)
[[ "$(jq -r '[.data.tools[] | select(.id=="vapi" or .id=="retell") | .connected] | join(",")' <<<"$out")" == "true,true" ]] \
  && ok_t "T3b tool ls lists vapi and retell as connected" || bad_t "T3b ls" "$out"
run rm vapi >/dev/null; run rm retell >/dev/null
[[ -z "$(seen VAPI_API_KEY)" && -z "$(seen RETELL_API_KEY)" && "$(seen GH_TOKEN)" == ghp_SECOND12345678 ]] \
  && ok_t "T3b rm drops the phone keys, github kept" || bad_t "T3b rm" "$(cat "$F")"

# --- T3c (DIVE-9883): Twilio is two lines, SID then token, both or nothing ----
printf 'ACFAKESIDFIXTURE00000000000000000\nFAKE_TOKEN_FIXTURE_NOT_REAL\n' | run set twilio >/dev/null
[[ "$(seen TWILIO_ACCOUNT_SID)" == ACFAKESIDFIXTURE00000000000000000 && "$(seen TWILIO_AUTH_TOKEN)" == FAKE_TOKEN_FIXTURE_NOT_REAL ]] \
  && ok_t "T3c twilio saves its SID and token in stdin order" || bad_t "T3c twilio" "$(cat "$F")"
out=$(run ls --json)
[[ "$(jq -r '.data.tools[] | select(.id=="twilio") | "\(.connected) \(.env | join(","))"' <<<"$out")" == "true TWILIO_ACCOUNT_SID,TWILIO_AUTH_TOKEN" ]] \
  && ok_t "T3c tool ls lists twilio connected with both variables" || bad_t "T3c ls" "$out"
run rm twilio >/dev/null
before=$(cat "$F")
printf 'ACFAKESIDFIXTURE00000000000000000\n' | run set twilio >/dev/null 2>&1 && rc=0 || rc=$?
[[ $rc != 0 && "$(cat "$F")" == "$before" && -z "$(seen TWILIO_ACCOUNT_SID)" ]] \
  && ok_t "T3c a SID without its token is refused, nothing saved" || bad_t "T3c half" "rc=$rc $(cat "$F")"
# --- T3d (DIVE-9959): Telnyx, one key, saves and drops like the others ---------
printf 'KEY_FAKE_telnyx_0123456789\n' | run set telnyx >/dev/null
[[ "$(seen TELNYX_API_KEY)" == KEY_FAKE_telnyx_0123456789 ]] \
  && ok_t "T3d telnyx saved under TELNYX_API_KEY" || bad_t "T3d telnyx key" "$(cat "$F")"
out=$(run ls --json)
[[ "$(jq -r '.data.tools[] | select(.id=="telnyx") | .connected' <<<"$out")" == true ]] \
  && ok_t "T3d tool ls lists telnyx as connected" || bad_t "T3d ls" "$out"
run rm telnyx >/dev/null
[[ -z "$(seen TELNYX_API_KEY)" && "$(seen GH_TOKEN)" == ghp_SECOND12345678 ]] \
  && ok_t "T3d rm drops the telnyx key, github kept" || bad_t "T3d rm" "$(cat "$F")"

# --- T3e (DIVE-10569): Mailbox.bot, one key, saves and drops like the others ----
printf 'sk_agent_KEY_FAKE_mailbox_0123\n' | run set mailbox >/dev/null
[[ "$(seen MAILBOX_BOT_API_KEY)" == sk_agent_KEY_FAKE_mailbox_0123 ]] \
  && ok_t "T3e mailbox saved under MAILBOX_BOT_API_KEY" || bad_t "T3e mailbox key" "$(cat "$F")"
out=$(run ls --json)
[[ "$(jq -r '.data.tools[] | select(.id=="mailbox") | .connected' <<<"$out")" == true ]] \
  && ok_t "T3e tool ls lists mailbox as connected" || bad_t "T3e ls" "$out"
run rm mailbox >/dev/null
[[ -z "$(seen MAILBOX_BOT_API_KEY)" && "$(seen GH_TOKEN)" == ghp_SECOND12345678 ]] \
  && ok_t "T3e rm drops the mailbox key, github kept" || bad_t "T3e rm" "$(cat "$F")"

# --- T3f (DIVE-10823): iCloud Calendar, an Apple ID then an app-specific password --
printf 'owner@icloud.com\nabcd-efgh-ijkl-mnop\n' | run set icloud-calendar >/dev/null
[[ "$(seen ICLOUD_LOGIN)" == owner@icloud.com && "$(seen ICLOUD_APP_PASSWORD)" == abcd-efgh-ijkl-mnop ]] \
  && ok_t "T3f icloud-calendar saved under ICLOUD_LOGIN and ICLOUD_APP_PASSWORD" || bad_t "T3f icloud keys" "$(cat "$F")"
rc=0; printf 'owner@icloud.com\nMyAppleIdPassword1\n' | run set icloud-calendar >/dev/null 2>&1 || rc=$?
[[ $rc -ne 0 && "$(seen ICLOUD_APP_PASSWORD)" == abcd-efgh-ijkl-mnop ]] \
  && ok_t "T3f the Apple ID's own password (not abcd-efgh-ijkl-mnop) is refused, the saved one kept" || bad_t "T3f shape" "rc=$rc $(cat "$F")"
run rm icloud-calendar >/dev/null
[[ -z "$(seen ICLOUD_LOGIN)" && -z "$(seen ICLOUD_APP_PASSWORD)" && "$(seen GH_TOKEN)" == ghp_SECOND12345678 ]] \
  && ok_t "T3f rm drops both iCloud values, github kept" || bad_t "T3f rm" "$(cat "$F")"

# --- T3g (DIVE-11410): Cloudbeds: checked with the vendor before it is saved ----
# A stub Cloudbeds on loopback answers by key; it logs the header it was sent.
cat > "$TMP/cb.py" <<'PY'
import http.server, json, sys
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        k = self.headers.get("x-api-key", "")
        code, body = 401, {"success": False, "message": "bad key " + k}
        if k == "cbat_GOOD_fixture_1": code, body = 200, {"success": True, "data": [{"propertyID": "1", "propertyName": "Seaside <b>Inn</b>"}]}
        if k == "cbat_SOFT_fixture_2": code, body = 200, {"success": False, "message": "no"}
        if k == "cbat_SCOPE_fixture_3": code, body = 403, {"success": False}
        if k == "cbat_DOWN_fixture_4": code, body = 500, {}
        if k == "cbat_EMPTY_fixture_5": code, body = 200, {"success": True, "data": []}
        b = json.dumps(body).encode()
        self.send_response(code); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
s = http.server.HTTPServer(("127.0.0.1", 0), H)
print(s.server_port, flush=True); s.serve_forever()
PY
python3 -I "$TMP/cb.py" > "$TMP/cb.port" & CB_PID=$!
for _ in $(seq 1 50); do [[ -s "$TMP/cb.port" ]] && break; sleep 0.1; done
export CLOUDBEDS_API_BASE="http://127.0.0.1:$(cat "$TMP/cb.port")"
cat > "$TMP/self-stub" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$PLUGIN_LOG"
[[ "$1 $2" == "tool _install_plugin" ]] && exit 0
[[ "$1 $2" == "plugin add" && -e "$PLUGIN_LOG.missing" ]] && { rm -f "$PLUGIN_LOG.missing"; exit 4; }
exit 0
STUB
chmod +x "$TMP/self-stub"
export PLUGIN_LOG="$TMP/plugin.log" FIVE_TOOL_SKILLS_INLINE=1 FIVE_TOOL_SKILLS_SELF="$TMP/self-stub" FIVE_TOOL_PLUGIN_RETRY_S=0
STATE_DIR="$TMP/state"; mkdir -p "$STATE_DIR"; : > "$PLUGIN_LOG"
before=$(cat "$F"); bad=""
while IFS='|' read -r k want; do
  out=$(printf '%s\n' "$k" | run set cloudbeds); rc=$?
  [[ $rc -ne 0 && "$out" == *"$want"* && "$out" != *"$k"* ]] || bad+="[$k rc=$rc $out] "
done <<'CASES'
cbat_WRONG_fixture_0|did not accept this key
cbat_SOFT_fixture_2|did not accept this key
cbat_SCOPE_fixture_3|may not read your hotel
cbat_DOWN_fixture_4|could not check the key
cbat_EMPTY_fixture_5|opens no hotel
CASES
[[ -z "$bad" && "$(cat "$F")" == "$before" && ! -s "$PLUGIN_LOG" ]] \
  && ok_t "T3g five keys Cloudbeds turns down: each its own plain reason, none saved, no plugin installed, the key in no message" || bad_t "T3g refused keys" "$bad"
out=$(printf 'cbat_GOOD_fixture_1\n' | CLOUDBEDS_API_BASE=http://127.0.0.1:1 run set cloudbeds); rc=$?
[[ $rc -ne 0 && "$out" == *"could not reach Cloudbeds"* && "$(cat "$F")" == "$before" ]] \
  && ok_t "T3g Cloudbeds unreachable: said so, nothing saved" || bad_t "T3g unreachable" "rc=$rc $out"
out=$(printf 'cbat_"GOOD"_fixture\n' | run set cloudbeds); rc=$?
[[ $rc -ne 0 && "$(cat "$F")" == "$before" ]] && ok_t "T3g a key with a quote in it never reaches curl" || bad_t "T3g quote" "rc=$rc $out"
out=$(printf 'cbat_GOOD_fixture_1\n' | run set cloudbeds); rc=$?
[[ $rc -eq 0 && "$(jq -r '.data.account' <<<"$out")" == "Seaside <b>Inn</b>" && "$(seen CLOUDBEDS_API_KEY)" == cbat_GOOD_fixture_1 ]] \
  && ok_t "T3g a good key is saved and answers with the hotel's name" || bad_t "T3g good key" "rc=$rc $out"
[[ "$(cat "$PLUGIN_LOG")" == "tool _install_plugin cloudbeds" ]] \
  && ok_t "T3g the save starts the plugin install" || bad_t "T3g plugin start" "$(cat "$PLUGIN_LOG")"
out=$(run ls)
[[ "$(jq -c '.data.tools[] | select(.id=="cloudbeds") | [.connected, .account]' <<<"$out")" == '[true,"Seaside <b>Inn</b>"]' \
   && "$(jq '[.data.tools[] | select(.kind=="key" and has("account"))] | length' <<<"$out")" == 1 && "$out" != *cbat_* ]] \
  && ok_t "T3g ls shows the hotel's name for cloudbeds alone, never the key" || bad_t "T3g ls" "$out"
: > "$PLUGIN_LOG"; touch "$PLUGIN_LOG.missing"
run _install_plugin cloudbeds >/dev/null; rc=$?
[[ $rc -eq 0 && "$(tr '\n' ';' < "$PLUGIN_LOG")" == "plugin add cloudbeds@5dive-plugins --yes --official-only;plugin marketplace upgrade 5dive-plugins;plugin add cloudbeds@5dive-plugins --yes --official-only;" ]] \
  && ok_t "T3g a plugin list from before cloudbeds is refreshed and the install tried again" || bad_t "T3g plugin retry" "rc=$rc $(cat "$PLUGIN_LOG")"
run _install_plugin github >/dev/null 2>&1 && bad_t "T3g no plugin for github" "accepted" || ok_t "T3g a tool with no plugin installs none"
( _tool_put_var CLOUDBEDS_API_KEY cbat_OTHER_hotel_6 )
[[ "$(run ls | jq -c '.data.tools[] | select(.id=="cloudbeds") | [.connected, has("account")]')" == '[true,false]' ]] \
  && ok_t "T3g a key saved past the check drops the old hotel's name" || bad_t "T3g stale name" "$(run ls)"
printf 'cbat_GOOD_fixture_1\n' | run set cloudbeds >/dev/null
run rm cloudbeds >/dev/null
! grep -q CLOUDBEDS_API_KEY "$F" && [[ "$(seen GH_TOKEN)" == ghp_SECOND12345678 && "$(jq -c . "$FIVEDIVE_CONNECTOR_DIR/tool-accounts.json")" == '{}' ]] \
  && ok_t "T3g rm drops the key and the hotel's name, github kept" || bad_t "T3g rm" "$(cat "$F")"
kill "$CB_PID" 2>/dev/null; wait "$CB_PID" 2>/dev/null
unset CLOUDBEDS_API_BASE

# --- T3h (DIVE-12303): a key the service does not know is refused, and nothing else is ----
# The stub answers each service's own refusal, as measured, to a key with JUNK in it;
# LESS is a good key with fewer rights; any other key is fine.
cat > "$TMP/try.py" <<'PY'
import http.server, json
NO = {
 "github": (401, {"message": "Bad credentials", "status": "401"}),
 "vercel": (403, {"error": {"code": "forbidden", "message": "Not authorized", "invalidToken": True}}),
 "stripe": (401, {"error": {"message": "Invalid API Key provided: sk_test_***0000", "type": "invalid_request_error"}}),
 "elevenlabs": (401, {"detail": {"code": "unauthorized", "message": "Invalid API key", "status": "invalid_api_key"}}),
 "notion": (401, {"object": "error", "status": 401, "code": "unauthorized", "message": "API token is invalid."}),
 "asana": (401, {"errors": [{"message": "Not Authorized"}]}),
 "calendly": (401, {"title": "Unauthenticated", "message": "The access token is invalid"}),
 "slack": (200, {"ok": False, "error": "invalid_auth"}),
 "supabase": (401, {"message": "Invalid access token"}),
 "resend": (400, {"statusCode": 400, "message": "API key is invalid", "name": "validation_error"}),
 "apify": (401, {"error": {"type": "user-or-token-not-found", "message": "User was not found"}}),
 "neon": (401, {"code": "", "message": "supplied credentials do not pass authentication"}),
 "doppler": (401, {"messages": ["Invalid Auth token"], "success": False}),
}
LESS = {
 "elevenlabs": (401, {"detail": {"status": "missing_permissions", "message": "The API key you used is missing the permission user_read"}}),
 "resend": (401, {"statusCode": 401, "message": "This API key is restricted to only send emails", "name": "restricted_api_key"}),
}
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        i = self.path.strip("/")
        k = self.headers.get("xi-api-key", "") if i == "elevenlabs" else self.headers.get("authorization", "")
        code, body = NO[i] if "JUNK" in k or not k else LESS.get(i, (403, {"message": "forbidden"})) if "LESS" in k else (200, {"ok": True})
        b = json.dumps(body).encode()
        self.send_response(code); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
s = http.server.HTTPServer(("127.0.0.1", 0), H)
print(s.server_port, flush=True); s.serve_forever()
PY
python3 -I "$TMP/try.py" > "$TMP/try.port" & TRY_PID=$!
for _ in $(seq 1 50); do [[ -s "$TMP/try.port" ]] && break; sleep 0.1; done
TRY_UP="http://127.0.0.1:$(cat "$TMP/try.port")"
declare -A TRY_VAR=([slack]=SLACK_BOT_TOKEN [supabase]=SUPABASE_ACCESS_TOKEN [resend]=RESEND_API_KEY [apify]=APIFY_TOKEN [neon]=NEON_API_KEY [doppler]=DOPPLER_TOKEN)
tset() {  # <base> <id> <key>
  local e=(); [[ -n "${TRY_VAR[$2]:-}" ]] && e=(--env="${TRY_VAR[$2]}")
  printf '%s\n' "$3" | FIVE_TOOL_TRY_BASE="$1" run set "$2" "${e[@]}"
}
before=$(cat "$F"); bad=""; n=0
for id in "${!TOOL_TRY_URL[@]}"; do
  n=$((n+1)); out=$(tset "$TRY_UP" "$id" JUNK_fixture_12303); rc=$?
  [[ $rc -eq "$E_AUTH_REQUIRED" && "$out" == *"${TOOL_TRY_NAME[$id]} did not accept this key"*"Nothing was saved"* && "$out" != *JUNK_fixture* ]] || bad+="[$id rc=$rc $out] "
done
[[ $n -ge 13 && -z "$bad" && "$(cat "$F")" == "$before" ]] \
  && ok_t "T3h $n services: a key each does not know is refused by name, nothing saved, the key in no message" || bad_t "T3h junk keys" "n=$n $bad"
bad=""
for id in "${!TOOL_TRY_URL[@]}"; do
  for arm in "$TRY_UP GOOD" "$TRY_UP LESS" "http://127.0.0.1:1 JUNK"; do
    out=$(tset "${arm% *}" "$id" "${arm#* }_fixture_12303"); rc=$?
    [[ $rc -eq 0 && "$out" == *'"connected":true'* ]] || bad+="[$id $arm rc=$rc $out] "
    run rm "$id" ${TRY_VAR[$id]:+--env="${TRY_VAR[$id]}"} >/dev/null
  done
done
[[ -z "$bad" ]] && ok_t "T3h a good key, one with fewer rights, and a service that does not answer all save" || bad_t "T3h saved keys" "$bad"
kill "$TRY_PID" 2>/dev/null
printf 'ghp_SECOND12345678\n' | run set github >/dev/null; printf 'sk_el_FAKE_123456\n' | run set elevenlabs >/dev/null

# --- T4: a value that could leave its quotes is refused, nothing written -------
before=$(cat "$F")
# The first has no space, so only the quote rule stands between it and a run.
for bad in "x';touch\${IFS}$TMP/pwned;'" "x'; touch $TMP/pwned; '" 'has space'; do
  out=$(printf '%s\n' "$bad" | run set fal); rc=$?
  [[ $rc -ne 0 && "$(cat "$F")" == "$before" ]] && ok_t "T4 refused: $bad" || bad_t "T4 must refuse: $bad" "rc=$rc"
done
seen FAL_KEY >/dev/null
[[ ! -e "$TMP/pwned" ]] && ok_t "T4 nothing executed on the next bash" || bad_t "T4 injection ran"

# --- T5: two-field tools take exactly two lines ---------------------------------
out=$(printf 'hfkey_only_one\n' | run set higgsfield); rc=$?
[[ $rc -ne 0 && "$out" == *"takes 2 value"* && "$(cat "$F")" == "$before" ]] && ok_t "T5 higgsfield with one line refused" || bad_t "T5 one line" "rc=$rc $out"
out=$(printf 'hf_key_FAKE01\nhf_secret_FAKE02\n' | run set higgsfield); rc=$?
[[ $rc -eq 0 && "$(seen HF_API_KEY)" == hf_key_FAKE01 && "$(seen HF_API_SECRET)" == hf_secret_FAKE02 ]] \
  && ok_t "T5 higgsfield key + secret saved" || bad_t "T5 two lines" "rc=$rc $out"
printf 'EAAB_FAKE_TOKEN1\nact_123456\n' | run set meta >/dev/null
[[ "$(seen ACCESS_TOKEN)" == EAAB_FAKE_TOKEN1 && "$(seen AD_ACCOUNT_ID)" == act_123456 ]] \
  && ok_t "T5 meta fills ACCESS_TOKEN + AD_ACCOUNT_ID (its CLI's names)" || bad_t "T5 meta" "$(cat "$F")"

# --- T6: rm forgets one tool, the next bash no longer has it --------------------
out=$(run rm github); rc=$?
[[ $rc -eq 0 && -z "$(seen GH_TOKEN)" && "$(seen ELEVENLABS_API_KEY)" == sk_el_FAKE_123456 ]] \
  && ok_t "T6 rm github: gone on the next command, elevenlabs kept" || bad_t "T6 rm" "rc=$rc $(cat "$F")"
out=$(run rm higgsfield)
[[ -z "$(seen HF_API_KEY)" && -z "$(seen HF_API_SECRET)" ]] && ok_t "T6 rm clears both higgsfield fields" || bad_t "T6 rm two" "$(cat "$F")"

# --- T7: unknown tool -------------------------------------------------------------
out=$(printf 'x1234567890\n' | run set dropbox); rc=$?
[[ $rc -ne 0 && "$out" == *"unknown tool"* ]] && ok_t "T7 unknown tool refused" || bad_t "T7 unknown" "rc=$rc $out"

# --- T8: the unit hands the keys to every agent, through the shim ------------------
# DIVE-5373: BASH_ENV is the 644 shim install.sh writes, never the key file itself,
# which a sandboxed seat cannot open (bash then prints "Permission denied").
unit_env=$(grep -E '^Environment=BASH_ENV=' systemd/5dive-agent@.service | sed 's/^Environment=BASH_ENV=//')
[[ "$unit_env" == "/usr/local/lib/5dive/tool-env.sh" ]] && ok_t "T8 5dive-agent@.service sets BASH_ENV to the tool-env shim" || bad_t "T8 unit" "got: $unit_env"
shim=$(sed -n "/<<'TOOLENV'$/,/^TOOLENV$/p" install.sh | sed '1d;$d')
[[ "$shim" == *"/etc/5dive/connectors/tools.sh"* ]] && ok_t "T8 install.sh writes a shim that sources the key file" || bad_t "T8 shim body" "$shim"
shim_ln=$(grep -n 'mv -f "$_te_tmp" "$LIB_DIR/tool-env.sh"' install.sh | head -1 | cut -d: -f1)
unit_ln=$(grep -n 'systemd/5dive-agent%40.service" -o' install.sh | head -1 | cut -d: -f1)
[[ -n "$shim_ln" && -n "$unit_ln" ]] && (( shim_ln < unit_ln )) \
  && ok_t "T8 the shim is installed before the unit that points at it" || bad_t "T8 order" "shim@$shim_ln unit@$unit_ln"
grep -qE '^  chmod 644 "\$_te_tmp"$' install.sh && ok_t "T8 the shim is 644" || bad_t "T8 shim mode"
grep -qE '^EnvironmentFile=.*tools' systemd/5dive-agent@.service \
  && bad_t "T8 not an EnvironmentFile (read once at start)" || ok_t "T8 not an EnvironmentFile (read once at start)"

# --- T9: the shipped shim, run as a seat that cannot read the keys ---------------
# The shim from install.sh, re-pointed at this run's key file. "Outsider" is a
# seat outside group claude: as root, a real other uid (root reads anything);
# otherwise this uid against a mode-000 file / dir, which it cannot open either.
SH="$TMP/tool-env.sh"
printf '%s\n' "${shim//\/etc\/5dive\/connectors\/tools.sh/$F}" > "$SH"
[[ "$(cat "$SH")" == *"$F"* ]] && ok_t "T9 shim re-pointed at the test key file" || bad_t "T9 shim rewrite" "$(cat "$SH")"
outsider() {
  if (( EUID == 0 )); then
    chmod 755 "$TMP"; chmod 644 "$SH"
    setpriv --reuid=65534 --regid=65534 --clear-groups env BASH_ENV="$1" /bin/bash -c "$2"
  else
    env BASH_ENV="$1" /bin/bash -c "$2"
  fi
}
printf 'sk_el_FAKE_999999\n' | run set elevenlabs >/dev/null
v=$(BASH_ENV="$SH" /bin/bash -c 'printf %s "${ELEVENLABS_API_KEY:-}"' 2>"$TMP/err0")
[[ "$v" == sk_el_FAKE_999999 && ! -s "$TMP/err0" ]] && ok_t "T9 a seat that can read the keys gets them through the shim, no stderr" || bad_t "T9 reader" "v=$v err=$(cat "$TMP/err0")"
(( EUID == 0 )) || chmod 000 "$F"
# Positive control: the 0.68.0 shape (BASH_ENV = the key file) IS noisy for this seat.
outsider "$F" 'echo ok' >"$TMP/out1" 2>"$TMP/err1"
grep -q 'Permission denied' "$TMP/err1" && ok_t "T9 control: BASH_ENV at the unreadable key file prints Permission denied" || bad_t "T9 control (the arm cannot see the failure)" "$(cat "$TMP/err1")"
outsider "$SH" 'printf %s "${ELEVENLABS_API_KEY:-}"; echo ok' >"$TMP/out2" 2>"$TMP/err2"
[[ ! -s "$TMP/err2" && "$(cat "$TMP/out2")" == ok ]] && ok_t "T9 through the shim, the same seat gets no key and EMPTY stderr" || bad_t "T9 shim noise" "out=$(cat "$TMP/out2") err=$(cat "$TMP/err2")"
(( EUID == 0 )) || chmod 640 "$F"
# Missing file inside a directory the seat cannot traverse (the /etc/5dive case).
(( EUID == 0 )) || chmod 000 "$FIVEDIVE_CONNECTOR_DIR"
(( EUID == 0 )) && chmod 700 "$FIVEDIVE_CONNECTOR_DIR"
outsider "$SH" 'echo ok' >"$TMP/out3" 2>"$TMP/err3"
[[ ! -s "$TMP/err3" && "$(cat "$TMP/out3")" == ok ]] && ok_t "T9 untraversable keys dir: empty stderr, rc 0" || bad_t "T9 dir" "out=$(cat "$TMP/out3") err=$(cat "$TMP/err3")"
chmod 755 "$FIVEDIVE_CONNECTOR_DIR"

# --- T13: a PATH stub of a command the shim calls must not re-enter it (DIVE-6021)
# Only bash reads BASH_ENV, and it reads it in every bash script, a test's
# `#!/bin/bash` stubs included. The 0.x shim ran a bare `$(id -u)`: with an id stub
# first on PATH each level sourced the shim, which ran the stub, which sourced the
# shim... unbounded, and the stub body never ran (a seat hit TasksMax). The depth
# guard prepended below stops a recursing shim at 20 levels instead of letting the
# control fork thousands of processes on the host; a timeout bounds the whole arm.
mkdir -p "$TMP/t13/bin"
printf '#!/bin/bash\nprintf ran >> "$T13_LOG"\necho 4242\n' > "$TMP/t13/bin/id"
chmod +x "$TMP/t13/bin/id"
t13_guard='T13_D=$((${T13_D:-0}+1)); export T13_D; if [ "$T13_D" -gt 20 ]; then printf deep > "$T13_DEEP"; exit 97; fi'
t13_run() { # <shim text> -> "rc=<rc> ran=<stub bodies run> deep=<0|1>"
  printf '%s\n%s\n' "$t13_guard" "$1" > "$TMP/t13/env.sh"
  : > "$TMP/t13/log"; rm -f "$TMP/t13/deep"
  timeout 5 env -u T13_D BASH_ENV="$TMP/t13/env.sh" PATH="$TMP/t13/bin:$PATH" \
    T13_LOG="$TMP/t13/log" T13_DEEP="$TMP/t13/deep" /bin/bash -c 'id -u' >/dev/null 2>&1
  local rc=$?
  printf 'rc=%s ran=%s deep=%s' "$rc" "$(wc -c < "$TMP/t13/log" | tr -d ' ')" "$([[ -e "$TMP/t13/deep" ]] && echo 1 || echo 0)"
}
got=$(t13_run "$shim")
[[ "$got" == "rc=0 ran=3 deep=0" ]] \
  && ok_t "T13 the shipped shim with a bash id stub first on PATH: rc 0, stub body ran once, no recursion" \
  || bad_t "T13 shipped shim recursed or failed" "$got (want rc=0 ran=3 deep=0)"
old_shim="${shim//\$\{EUID:-\$(\/usr\/bin\/id -u)\}/\$(id -u)}"
[[ "$old_shim" != "$shim" && "$old_shim" == *'"$(id -u)"'* ]] \
  && ok_t "T13 control shim: the pre-fix bare \$(id -u) text" || bad_t "T13 control rewrite (shim no longer carries the EUID line)" "$old_shim"
got=$(t13_run "$old_shim")
# (The guard's exit unwinds the chain, so stub bodies do run on the way back up
# here; without it none would: each level blocks on the next.)
[[ "$got" == *"deep=1"* ]] \
  && ok_t "T13 control: the pre-fix shim re-enters itself past 20 levels" \
  || bad_t "T13 control (the arm cannot see the recursion)" "$got"
# Captured first, not piped: a pipe into `grep -q` is an EPIPE site (B3's census).
t13_body=$(grep -vE '^[[:space:]]*#' <<<"$shim")
! grep -qE '\$\((id|whoami|getent|stat|readlink|uname)\b' <<<"$t13_body" \
  && ok_t "T13 no PATH-resolved command substitution left in the shim" \
  || bad_t "T13 shim calls a stubbable command" "$(grep -nE '\$\(' <<<"$shim")"

# --- T10: ls after the LAST key is removed, under the CLI's own errexit ----------
# The harness runs `set +e`, which hides a pipefail exit; the real CLI does not.
for t in elevenlabs meta; do run rm "$t" >/dev/null; done
[[ -e "$F" ]] && ! grep -q '^export ' "$F" && ok_t "T10 precondition: key file exists with no key line left" || bad_t "T10 precondition" "$(cat "$F" 2>&1)"
out=$( ( set -euo pipefail; cmd_tool ls ) 2>&1 ); rc=$?
gh=$(jq -r '.data.tools[] | select(.id=="github") | .connected' <<<"$out" 2>/dev/null)
n=$(jq -r '.data.tools | length' <<<"$out" 2>/dev/null)
[[ $rc -eq 0 && "$gh" == false && "$n" == "$ROWS" ]] && ok_t "T10 ls with every key removed: rc 0, every row, none connected" || bad_t "T10 ls after last rm" "rc=$rc $out"

# --- T11: the business apps (DIVE-5513) -----------------------------------------
# The ten ids, each with its vars in stdin order, after the first nine (aws is
# the ninth since DIVE-5934) and before the google sign-in row.
out=$(run ls)
want='bitrix24=BITRIX24_WEBHOOK_URL amocrm=AMOCRM_DOMAIN,AMOCRM_TOKEN hubspot=HUBSPOT_TOKEN pipedrive=PIPEDRIVE_TOKEN notion=NOTION_TOKEN asana=ASANA_TOKEN calendly=CALENDLY_TOKEN lexoffice=LEXOFFICE_API_KEY sevdesk=SEVDESK_API_TOKEN holded=HOLDED_API_KEY'
got=$(jq -r '[.data.tools[9:19][] | "\(.id)=\(.env | join(","))"] | join(" ")' <<<"$out")
[[ "$got" == "$want" ]] && ok_t "T11 ls lists the 10 business apps after the 9, vars in stdin order" || bad_t "T11 business ids" "got: $got"
url='https://acme.bitrix24.com/rest/1/abc123def456/'
out=$(printf '%s\n' "$url" | run set bitrix24); rc=$?
[[ $rc -eq 0 && "$(grep -c "^export BITRIX24_WEBHOOK_URL='${url}'$" "$F")" == 1 && "$(seen BITRIX24_WEBHOOK_URL)" == "$url" ]] \
  && ok_t "T11 bitrix24: the webhook URL is one export line a fresh bash sees" || bad_t "T11 bitrix24" "rc=$rc $out $(cat "$F")"
c=$(run ls | jq -r '.data.tools[] | select(.id=="bitrix24") | .connected')
[[ "$c" == true ]] && ok_t "T11 ls: bitrix24 connected" || bad_t "T11 bitrix24 ls" "$c"
out=$(printf 'acme.amocrm.com\nlongLivedFAKE.token-123\n' | run set amocrm); rc=$?
[[ $rc -eq 0 && "$(seen AMOCRM_DOMAIN)" == acme.amocrm.com && "$(seen AMOCRM_TOKEN)" == longLivedFAKE.token-123 ]] \
  && ok_t "T11 amocrm: domain then token" || bad_t "T11 amocrm" "rc=$rc $out"
out=$(printf 'only-one-line\n' | run set amocrm); rc=$?
[[ $rc -ne 0 && "$out" == *"takes 2 value"* ]] && ok_t "T11 amocrm with one line refused" || bad_t "T11 amocrm one line" "rc=$rc $out"
out=$(printf 'pdFAKEtoken0123456789\n' | run set pipedrive); rc=$?
[[ $rc -eq 0 && "$(seen PIPEDRIVE_TOKEN)" == pdFAKEtoken0123456789 && -z "$(seen PIPEDRIVE_DOMAIN)" ]] \
  && ok_t "T11 pipedrive: the token alone (no domain)" || bad_t "T11 pipedrive one value" "rc=$rc $out"
out=$(run rm bitrix24); rc=$?
[[ $rc -eq 0 && -z "$(seen BITRIX24_WEBHOOK_URL)" && "$(seen AMOCRM_TOKEN)" == longLivedFAKE.token-123 ]] \
  && ok_t "T11 rm bitrix24 drops its line, amocrm kept" || bad_t "T11 rm bitrix24" "rc=$rc $(cat "$F")"
# DIVE-8380 (report 946): an amoCRM long-lived token is an RS256 JWT that runs
# past 1,024 characters. One of 1,200 is saved whole; one of 5,000 is refused.
jwt_of() {  # a JWT-shaped value of exactly $1 characters: header.payload.signature
  local h='eyJhbGciOiJSUzI1NiIsInR5cCI6IkpXVCJ9' sig='' pay='eyJ'
  while (( ${#sig} < 342 )); do sig+='Qx-9_zK'; done; sig=${sig:0:342}
  while (( ${#pay} < $1 - ${#h} - 344 )); do pay+='aWF0IjoxNzMw'; done
  pay=${pay:0:$(( $1 - ${#h} - 344 ))}
  printf '%s.%s.%s' "$h" "$pay" "$sig"
}
jwt=$(jwt_of 1200); big=$(jwt_of 5000)
[[ ${#jwt} -eq 1200 && ${#big} -eq 5000 ]] || bad_t "T11 amocrm jwt fixture" "${#jwt} ${#big}"
out=$(printf 'acme.amocrm.com\n%s\n' "$jwt" | run set amocrm); rc=$?
[[ $rc -eq 0 && "$(seen AMOCRM_TOKEN)" == "$jwt" && "$(seen AMOCRM_DOMAIN)" == acme.amocrm.com ]] \
  && ok_t "T11 amocrm: a 1,200-char JWT long-lived token is saved whole" || bad_t "T11 amocrm 1200" "rc=$rc ${out:0:200}"
out=$(printf 'acme.amocrm.com\n%s\n' "$big" | run set amocrm); rc=$?
[[ $rc -ne 0 && "$out" == *"AMOCRM_TOKEN must be one line"* && "$(seen AMOCRM_TOKEN)" == "$jwt" ]] \
  && ok_t "T11 amocrm: a 5,000-char value is refused, the saved token kept" || bad_t "T11 amocrm 5000" "rc=$rc ${out:0:200}"

# --- T12: an app outside the catalog, its variables named by the caller (DIVE-5627)
# A partner keeps its own app list; the box stores only the keys.
out=$(printf 'user@example.com\nappPassFAKE16chr\n' | run set acme-cal --env="ACME_LOGIN ACME_CALDAV_PASSWORD"); rc=$?
[[ $rc -eq 0 && "$(seen ACME_LOGIN)" == user@example.com && "$(seen ACME_CALDAV_PASSWORD)" == appPassFAKE16chr \
   && "$(jq -r '.data.env | join(",")' <<<"$out")" == ACME_LOGIN,ACME_CALDAV_PASSWORD ]] \
  && ok_t "T12 set acme-cal --env: login then password, in stdin order" || bad_t "T12 custom set" "rc=$rc $out"
out=$(printf 'stockFAKEtoken\n' | run set acme-stock --env=ACME_STOCK_TOKEN); rc=$?
[[ $rc -eq 0 && "$(seen ACME_STOCK_TOKEN)" == stockFAKEtoken ]] && ok_t "T12 a one-variable custom tool" || bad_t "T12 one var" "rc=$rc $out"
out=$(run ls --tool=acme-cal:ACME_LOGIN,ACME_CALDAV_PASSWORD --tool=acme-stock:ACME_STOCK_TOKEN --tool=acme-crm:ACME_CRM_TOKEN)
got=$(jq -r --argjson k "${#TOOL_IDS[@]}" '[.data.tools[$k:][] | "\(.id)=\(.env | join(","))=\(.connected)"] | join(" ")' <<<"$out")
[[ "$got" == "acme-cal=ACME_LOGIN,ACME_CALDAV_PASSWORD=true acme-stock=ACME_STOCK_TOKEN=true acme-crm=ACME_CRM_TOKEN=false tailscale==false google==false" ]] \
  && ok_t "T12 ls --tool lists custom ids after the catalog, connected from the keys, then tailscale, google last" || bad_t "T12 ls --tool" "got: $got"
n=$(run ls | jq -r '.data.tools | length')
[[ "$n" == "$ROWS" ]] && ok_t "T12 a plain ls lists the catalog only" || bad_t "T12 plain ls" "$n"
n=$(run ls --tool=github:GH_TOKEN | jq -r '.data.tools | length')
[[ "$n" == "$ROWS" ]] && ok_t "T12 --tool on a catalog id adds no second row" || bad_t "T12 catalog --tool" "$n"
out=$(printf 'x\n' | run set acme-x); rc=$?
[[ $rc -ne 0 && "$out" == *"unknown tool"* && "$out" == *"--env"* ]] && ok_t "T12 an unknown id without --env: refused, names --env" || bad_t "T12 no --env" "rc=$rc $out"
before=$(cat "$F")
for bad in "GH_TOKEN" "PATH" "HTTPS_PROXY" "NODE_AUTH_TOKEN" "ANTHROPIC_LOGIN" "acme_token" "AMOCRM_TOKEN"; do
  out=$(printf 'v\n' | run set acme-bad --env="$bad"); rc=$?
  [[ $rc -ne 0 ]] && ok_t "T12 --env=$bad refused" || bad_t "T12 --env=$bad accepted" "$out"
done
out=$(printf 'v\nw\n' | run set acme-bad --env="ACME_TOKEN ACME_TOKEN"); rc=$?
[[ $rc -ne 0 ]] && ok_t "T12 a variable named twice refused" || bad_t "T12 twice" "$out"
out=$(printf 'v\n' | run set Acme --env=ACME_TOKEN); rc=$?
[[ $rc -ne 0 ]] && ok_t "T12 an upper-case id refused" || bad_t "T12 id shape" "$out"
out=$(printf 'v\n' | run set github --env=OTHER_TOKEN); rc=$?
[[ $rc -ne 0 && "$out" == *"catalog tool"* ]] && ok_t "T12 --env on a catalog id that disagrees: refused" || bad_t "T12 catalog --env" "rc=$rc $out"
[[ "$(cat "$F")" == "$before" ]] && ok_t "T12 no refused set touched the key file" || bad_t "T12 file changed on refusal" "$(cat "$F")"
out=$(printf 'ghp_THIRD123456789\n' | run set github --env=GH_TOKEN); rc=$?
[[ $rc -eq 0 && "$(seen GH_TOKEN)" == ghp_THIRD123456789 ]] && ok_t "T12 --env naming a catalog id's own variable is accepted" || bad_t "T12 catalog same --env" "rc=$rc $out"
out=$(run rm acme-cal --env=ACME_LOGIN,ACME_CALDAV_PASSWORD); rc=$?
[[ $rc -eq 0 && -z "$(seen ACME_LOGIN)" && -z "$(seen ACME_CALDAV_PASSWORD)" && "$(seen ACME_STOCK_TOKEN)" == stockFAKEtoken ]] \
  && ok_t "T12 rm acme-cal --env=A,B (commas) drops both lines, acme-stock kept" || bad_t "T12 custom rm" "rc=$rc $(cat "$F")"

# --- T14: DIVE-10121 live-key reads back the owner's live-call Google key only --
out=$(run live-key); rc=$?
[[ $rc -eq 0 && "$(jq -c '.data' <<<"$out")" == '{"key":null,"openai":null}' ]] && ok_t "T14 live-key with none saved: key null" || bad_t "T14 none" "rc=$rc $out"
out=$(printf 'AIzaLIVEfake_0123456789-abc\n' | run set gemini-live --env=LIVE_CALL_GEMINI_KEY); rc=$?
[[ $rc -eq 0 && "$(seen LIVE_CALL_GEMINI_KEY)" == AIzaLIVEfake_0123456789-abc ]] && ok_t "T14 the Mini App's save lands as LIVE_CALL_GEMINI_KEY" || bad_t "T14 save" "rc=$rc $out"
out=$(run live-key); rc=$?
[[ $rc -eq 0 && "$(jq -r '.data.key' <<<"$out")" == AIzaLIVEfake_0123456789-abc ]] && ok_t "T14 live-key answers the saved key" || bad_t "T14 read" "rc=$rc $out"
[[ "$out" != *ghp_* && "$out" != *stockFAKE* ]] && ok_t "T14 live-key prints no other tool's key" || bad_t "T14 leaks another key" "$out"
out=$(run live-key extra); rc=$?
[[ $rc -ne 0 ]] && ok_t "T14 live-key takes no arguments" || bad_t "T14 args" "$out"
out=$( ( require_root() { fail "$E_PERMISSION" "must run as root (5dive $*)"; }; cmd_tool live-key ) 2>&1 ); rc=$?
[[ $rc -ne 0 && "$out" != *AIzaLIVE* ]] && ok_t "T14 live-key is root only" || bad_t "T14 root" "rc=$rc $out"
out=$(run rm gemini-live --env=LIVE_CALL_GEMINI_KEY); rc=$?
[[ $rc -eq 0 && "$(jq -c '.data' <<<"$(run live-key)")" == '{"key":null,"openai":null}' ]] && ok_t "T14 removed: key null again" || bad_t "T14 rm" "rc=$rc $out"

# --- T15: DIVE-10973 live-key also reads back the owner's live-call OpenAI key ---
out=$(printf 'sk-proj-LIVEfake_0123456789abc\n' | run set openai-live --env=LIVE_CALL_OPENAI_KEY); rc=$?
[[ $rc -eq 0 && "$(seen LIVE_CALL_OPENAI_KEY)" == sk-proj-LIVEfake_0123456789abc ]] && ok_t "T15 the Mini App's save lands as LIVE_CALL_OPENAI_KEY" || bad_t "T15 save" "rc=$rc $out"
out=$(run live-key); rc=$?
[[ $rc -eq 0 && "$(jq -c '.data' <<<"$out")" == '{"key":null,"openai":"sk-proj-LIVEfake_0123456789abc"}' ]] && ok_t "T15 live-key answers the OpenAI key, Google still null" || bad_t "T15 read" "rc=$rc $out"
printf 'AIzaLIVEfake_0123456789-abc\n' | run set gemini-live --env=LIVE_CALL_GEMINI_KEY >/dev/null
out=$(run live-key); rc=$?
[[ $rc -eq 0 && "$(jq -r '.data.key + " " + .data.openai' <<<"$out")" == "AIzaLIVEfake_0123456789-abc sk-proj-LIVEfake_0123456789abc" ]] && ok_t "T15 both keys in one answer" || bad_t "T15 both" "rc=$rc $out"
[[ "$out" != *ghp_* && "$out" != *stockFAKE* ]] && ok_t "T15 live-key prints no other tool's key" || bad_t "T15 leaks another key" "$out"
out=$(printf 'v\n' | run set openai-bad --env=OPENAI_API_KEY); rc=$?
[[ $rc -ne 0 ]] && ok_t "T15 OPENAI_API_KEY stays refused (a Codex seat reads it)" || bad_t "T15 reserved" "$out"
run rm gemini-live --env=LIVE_CALL_GEMINI_KEY >/dev/null; run rm openai-live --env=LIVE_CALL_OPENAI_KEY >/dev/null
[[ "$(jq -c '.data' <<<"$(run live-key)")" == '{"key":null,"openai":null}' ]] && ok_t "T15 both removed: both null" || bad_t "T15 rm" "$(run live-key)"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
