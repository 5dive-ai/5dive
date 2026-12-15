#!/usr/bin/env bash
# DIVE-10695: QuickBooks and Xero as SIGN-INS in `5dive tool`, through 5dive's
# own Intuit and Xero apps (src/cmd_tool_ledger.sh).
#   * start asks 5dive's API for the link with the box token (Xero: a PKCE
#     challenge, and the verifier stays on the box) and saves a 0600 session
#   * poll: pending keeps waiting; QuickBooks' tokens arrive from the API (it holds
#     the secret); Xero's CODE arrives and the box swaps it at Xero with the
#     verifier, then reads the organisation. Both save a 0600 ledger file, put
#     the agent variables in tools.sh, write the refresh cron, install the skill
#   * the API's error and an unknown state end the session
#   * ledger-refresh: skips a fresh token, rotates the refresh token (QB through
#     the API, Xero at Xero), and invalid_grant signs that tool out
#   * ls rows {id, kind:"signin", connected, account}; google stays the last row
#   * rm signs every agent out, drops the file and, with nothing left, the cron
#   * rm first disconnects at the vendor (DIVE-10700): QuickBooks through the
#     API's revoke, Xero by DELETE /connections/<id> for its own organisation;
#     a failed revoke still removes everything and says only "signed out"
#   * set refuses them (sign-ins); a custom tool cannot claim their variables
#   * no token, code, verifier or state ever rides curl's argv
#   * every verb is root-only
# Isolation: src/ sourced against throwaway dirs; curl is a fake that answers
# from per-URL reply files. No root, no network.
# Run: bash tests/tool_ledger_signin_unit.sh
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
TMP="$(mktemp -d /tmp/tool-ledger-unit.XXXXXX)"
export FIVEDIVE_CONNECTOR_DIR="$TMP/connectors"
mkdir -p "$FIVEDIVE_CONNECTOR_DIR" "$TMP/bin" "$TMP/state" "$TMP/reply" "$TMP/cron.d"

for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh lib/box_token.sh cmd_tool.sh cmd_tool_ledger.sh; do
  # shellcheck source=/dev/null
  source "src/$f"
done
set +e
TOOLS_WRITE_LOCK="$TMP/lock"
STATE_DIR="$TMP/state"
TOOL_LEDGER_DIR="$FIVEDIVE_CONNECTOR_DIR/ledger"
TOOL_LEDGER_SESSIONS="$TMP/state/ledger-sessions"
TOOL_LEDGER_CRON="$TMP/cron.d/5dive-ledger"
TOOL_LEDGER_LOCK="$TMP/ledger.lock"
export FIVE_API_BASE_FILE="$TMP/no-api-base" FIVE_API_BASE="https://api.test"
export CONNECTORD_TOKEN="box-tok-FAKE-0001"
export PATH="$TMP/bin:$PATH"
JSON_MODE=1

require_root() { :; }
chown() { :; }
connectors_reach_reconcile() { :; }
# The skill path: the specs it would install, and the vars it was named with.
tool_agent_skill_specs() { printf '5dive-ai/skills:chase-invoices\n'; }
_tool_skills_detach() { printf '%s\n' "$*" >>"$TMP/skills.calls"; }

# curl: argv to curl.args, the -K config to curl.cfg, the body to curl.body;
# replies with reply/<key> (first line the HTTP code, then the body).
cat >"$TMP/bin/curl" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$TMP/curl.args"
cfg=\$(cat); printf '%s\n---\n' "\$cfg" >>"$TMP/curl.cfg"
body=""
for a in "\$@"; do [[ "\$a" == @* ]] && body=\$(cat "\${a#@}"); done
url=\$(sed -nE 's/^url = "(.*)"\$/\1/p' <<<"\$cfg")
printf '%s %s\n' "\$url" "\$body" >>"$TMP/curl.body"
case "\$url" in
  */server/tool-oauth/start) k=start ;;
  */server/tool-oauth/result*) k=result ;;
  */server/tool-oauth/quickbooks/refresh) k=qbrefresh ;;
  */server/tool-oauth/quickbooks/revoke) k=qbrevoke ;;
  */connections/*) k=xerodel ;;
  */connect/token) k=xerotoken ;;
  */connections) k=xeroconn ;;
  */companyinfo/*) k=companyinfo ;;
  *) k=none ;;
esac
if [[ -s "$TMP/reply/\$k" ]]; then
  code=\$(head -n1 "$TMP/reply/\$k"); tail -n +2 "$TMP/reply/\$k"; printf '\n%s' "\$code"
else
  printf '\n000'
fi
SH
chmod 755 "$TMP/bin/curl"
reply() { { echo "$2"; printf '%s' "$3"; } >"$TMP/reply/$1"; }

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }
run()  { ( cmd_tool "$@" ) 2>&1; }
runq() { ( cmd_tool "$@" ) 2>/dev/null; }
F="$TOOLS_ENV_FILE"
seen() { BASH_ENV="$F" /bin/bash -c "printf '%s' \"\${$1:-}\""; }
row() { jq -c --arg id "$1" '.data.tools[] | select(.id == $id)' <<<"$(runq ls)"; }
mode() { stat -c '%a' "$1" 2>/dev/null; }
ledger() { jq -r "$2" "$TOOL_LEDGER_DIR/$1.json"; }

# --- L: ls before anything ------------------------------------------------------
r=$(row quickbooks)
[[ "$(jq -c '[.kind, .connected, .account, .env]' <<<"$r")" == '["signin",false,"",["QUICKBOOKS_ACCESS_TOKEN","QUICKBOOKS_REALM_ID","QUICKBOOKS_API_BASE"]]' ]] \
  && ok_t "L1 ls: quickbooks is a signin, not connected" || bad_t "L1 qb row" "$r"
[[ "$(jq -r .connected <<<"$(row xero)")" == false ]] && ok_t "L1 ls: xero not connected" || bad_t "L1 xero row" "$(row xero)"
[[ "$(jq -r '.data.tools[-1].id' <<<"$(runq ls)")" == google ]] && ok_t "L2 google is still the last row" || bad_t "L2 last row"

# --- S: set refuses, custom vars cannot claim theirs ------------------------------
out=$(printf 'x\n' | run set quickbooks); rc=$?
[[ $rc -ne 0 && "$out" == *"signs in"* ]] && ok_t "S1 tool set quickbooks refused: a sign-in" || bad_t "S1" "rc=$rc $out"
out=$(printf 'x\n' | run set myapp --env=XERO_ACCESS_TOKEN); rc=$?
[[ $rc -ne 0 && -z "$(seen XERO_ACCESS_TOKEN)" ]] && ok_t "S2 a custom tool cannot take XERO_ACCESS_TOKEN" || bad_t "S2" "rc=$rc $out"

# --- Q: QuickBooks -------------------------------------------------------------------
reply start 200 '{"url":"https://appcenter.intuit.com/connect/oauth2?client_id=QBCID&state=x","client_id":"QBCID","api_base":"https://sandbox-quickbooks.api.intuit.com"}'
out=$(runq quickbooks start); rc=$?
QS=$(jq -r .data.session <<<"$out")
[[ $rc -eq 0 && "$(jq -r .data.state <<<"$out")" == pending_url && "$(jq -r .data.url <<<"$out")" == https://appcenter.intuit.com/* ]] \
  && ok_t "Q1 start: pending_url with Intuit's link" || bad_t "Q1 start" "rc=$rc $out"
sf="$TOOL_LEDGER_SESSIONS/$QS.json"
[[ "$(mode "$sf")" == 600 ]] && ok_t "Q1 session file is 0600" || bad_t "Q1 mode" "$(mode "$sf")"
sb=$(grep '/server/tool-oauth/start' "$TMP/curl.body" | tail -1)
[[ "$sb" == *'"vendor":"quickbooks"'* && "$sb" != *code_challenge* ]] && ok_t "Q1 start body names the vendor, no PKCE for Intuit" || bad_t "Q1 body" "$sb"
grep -q 'Authorization: Bearer box-tok-FAKE-0001' "$TMP/curl.cfg" && ok_t "Q1 the box token rides the -K config" || bad_t "Q1 token"
QSTATE=$(jq -r .oauthState "$sf")
reply result 200 '{"status":"pending"}'
out=$(runq quickbooks poll "$QS")
[[ "$(jq -r .data.state <<<"$out")" == pending_url ]] && ok_t "Q2 poll while pending: still pending_url" || bad_t "Q2" "$out"
reply result 200 '{"status":"ready","vendor":"quickbooks","realm_id":"9341452","tokens":{"access_token":"QB-ACCESS-1","refresh_token":"QB-REFRESH-1","expires_in":3600,"x_refresh_token_expires_in":8726400}}'
reply companyinfo 200 '{"CompanyInfo":{"CompanyName":"Sandbox Company_US_1"}}'
out=$(runq quickbooks poll "$QS"); rc=$?
[[ $rc -eq 0 && "$(jq -c '[.data.state, .data.account]' <<<"$out")" == '["ok","Sandbox Company_US_1"]' ]] \
  && ok_t "Q3 poll ready: ok, account is the company name" || bad_t "Q3" "rc=$rc $out"
[[ "$(seen QUICKBOOKS_ACCESS_TOKEN)" == QB-ACCESS-1 && "$(seen QUICKBOOKS_REALM_ID)" == 9341452 \
   && "$(seen QUICKBOOKS_API_BASE)" == https://sandbox-quickbooks.api.intuit.com ]] \
  && ok_t "Q3 a fresh bash sees the three QuickBooks variables" || bad_t "Q3 env"
[[ "$(mode "$TOOL_LEDGER_DIR/quickbooks.json")" == 600 && "$(ledger quickbooks .refreshToken)" == QB-REFRESH-1 \
   && "$(ledger quickbooks '.accessToken // "none"')" == none ]] \
  && ok_t "Q3 ledger file 0600 holds the refresh token (the access token only in tools.sh)" || bad_t "Q3 file"
[[ -s "$TOOL_LEDGER_CRON" ]] && grep -q 'tool ledger-refresh' "$TOOL_LEDGER_CRON" && ok_t "Q3 refresh cron written" || bad_t "Q3 cron"
grep -q 'QUICKBOOKS_ACCESS_TOKEN' "$TMP/skills.calls" 2>/dev/null && ok_t "Q3 connect installs the skill with the vars it saved" || bad_t "Q3 skills"
[[ "$(jq -r '.verifier + .oauthState' "$sf")" == "" ]] && ok_t "Q3 the finished session keeps no state" || bad_t "Q3 session"
r=$(row quickbooks)
[[ "$(jq -c '[.connected, .account]' <<<"$r")" == '[true,"Sandbox Company_US_1"]' ]] && ok_t "Q4 ls: quickbooks connected" || bad_t "Q4" "$r"
out=$(runq quickbooks poll "$QS")
[[ "$(jq -r .data.state <<<"$out")" == ok ]] && ok_t "Q4 poll again repeats ok, no new call" || bad_t "Q4 again" "$out"

# --- X: Xero ---------------------------------------------------------------------------
reply start 200 '{"url":"https://login.xero.com/identity/connect/authorize?client_id=XCID","client_id":"XCID-0001","redirect_uri":"https://api.test/tool-oauth/callback"}'
out=$(runq xero start); XS=$(jq -r .data.session <<<"$out")
sf="$TOOL_LEDGER_SESSIONS/$XS.json"
VER=$(jq -r .verifier "$sf"); XSTATE=$(jq -r .oauthState "$sf")
want=$(printf '%s' "$VER" | openssl dgst -sha256 -binary | base64 -w0 | tr '+/' '-_' | tr -d '=')
sb=$(grep '/server/tool-oauth/start' "$TMP/curl.body" | tail -1)
[[ ${#VER} -ge 43 && "$sb" == *"\"code_challenge\":\"$want\""* && "$sb" != *"$VER"* ]] \
  && ok_t "X1 start sends the S256 challenge, never the verifier" || bad_t "X1" "$sb"
reply result 200 '{"status":"ready","vendor":"xero","code":"XERO-CODE-1"}'
reply xerotoken 200 '{"access_token":"XERO-ACCESS-1","refresh_token":"XERO-REFRESH-1","expires_in":1800}'
reply xeroconn 200 '[{"tenantId":"1a2b3c4d-0000-1111-2222-333344445555","tenantType":"ORGANISATION","tenantName":"Demo Company (Global)"}]'
out=$(runq xero poll "$XS"); rc=$?
[[ $rc -eq 0 && "$(jq -c '[.data.state, .data.account]' <<<"$out")" == '["ok","Demo Company (Global)"]' ]] \
  && ok_t "X2 poll ready: code swapped, organisation read" || bad_t "X2" "rc=$rc $out"
tb=$(grep '/connect/token' "$TMP/curl.body" | tail -1)
[[ "$tb" == *grant_type=authorization_code* && "$tb" == *code=XERO-CODE-1* && "$tb" == *"code_verifier=$VER"* \
   && "$tb" == *client_id=XCID-0001* && "$tb" == *redirect_uri=https%3A%2F%2Fapi.test%2Ftool-oauth%2Fcallback* ]] \
  && ok_t "X2 the swap carries code, verifier, client id and the same redirect" || bad_t "X2 swap body" "$tb"
[[ "$(seen XERO_ACCESS_TOKEN)" == XERO-ACCESS-1 && "$(seen XERO_CLIENT_BEARER_TOKEN)" == XERO-ACCESS-1 \
   && "$(seen XERO_TENANT_ID)" == 1a2b3c4d-0000-1111-2222-333344445555 ]] \
  && ok_t "X2 a fresh bash sees the Xero variables (the MCP server's too)" || bad_t "X2 env"
reply result 200 '{"status":"error","reason":"access_denied"}'
out=$(runq xero start); XS2=$(jq -r .data.session <<<"$out")
out=$(runq xero poll "$XS2")
[[ "$(jq -c '[.data.state, .data.reason]' <<<"$out")" == '["error","access_denied"]' ]] && ok_t "X3 the API's error ends the session" || bad_t "X3" "$out"
out=$(runq xero start); XS3=$(jq -r .data.session <<<"$out")
reply result 404 '{"error":"unknown_state"}'
out=$(runq xero poll "$XS3")
[[ "$(jq -r .data.state <<<"$out")" == expired ]] && ok_t "X4 an unknown state reads as expired" || bad_t "X4" "$out"
out=$(runq xero cancel "$XS3")
[[ "$(jq -r .data.state <<<"$out")" == cancelled && ! -e "$TOOL_LEDGER_SESSIONS/$XS3.json" ]] && ok_t "X5 cancel drops the session" || bad_t "X5" "$out"
[[ "$(seen XERO_ACCESS_TOKEN)" == XERO-ACCESS-1 ]] && ok_t "X5 a failed later sign-in leaves the connection" || bad_t "X5 env"

# --- R: refresh ---------------------------------------------------------------------------
: >"$TMP/curl.body"
out=$(runq ledger-refresh)
[[ "$(jq -c '.data.skipped' <<<"$out")" == '["quickbooks","xero"]' && ! -s "$TMP/curl.body" ]] \
  && ok_t "R1 fresh tokens: both skipped, no call" || bad_t "R1" "$out"
reply qbrefresh 200 '{"access_token":"QB-ACCESS-2","refresh_token":"QB-REFRESH-2","expires_in":3600}'
reply xerotoken 200 '{"access_token":"XERO-ACCESS-2","refresh_token":"XERO-REFRESH-2","expires_in":1800}'
out=$(runq ledger-refresh --force)
[[ "$(jq -c '.data.refreshed' <<<"$out")" == '["quickbooks","xero"]' ]] && ok_t "R2 --force refreshes both" || bad_t "R2" "$out"
[[ "$(ledger quickbooks .refreshToken)" == QB-REFRESH-2 && "$(ledger xero .refreshToken)" == XERO-REFRESH-2 \
   && "$(seen QUICKBOOKS_ACCESS_TOKEN)" == QB-ACCESS-2 && "$(seen XERO_CLIENT_BEARER_TOKEN)" == XERO-ACCESS-2 ]] \
  && ok_t "R2 refresh tokens rotated, agents see the new access tokens" || bad_t "R2 rotate"
qb=$(grep '/quickbooks/refresh' "$TMP/curl.body" | tail -1); xb=$(grep '/connect/token' "$TMP/curl.body" | tail -1)
[[ "$qb" == *'"refresh_token":"QB-REFRESH-1"'* && "$xb" == *grant_type=refresh_token* && "$xb" == *refresh_token=XERO-REFRESH-1* && "$xb" == *client_id=XCID-0001* ]] \
  && ok_t "R2 QuickBooks refreshes through the API, Xero at Xero with its client id" || bad_t "R2 bodies" "$qb | $xb"
python3 - "$TOOL_LEDGER_DIR/xero.json" <<'PY'
import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["accessExpires"]=0; json.dump(d,open(p,"w"))
PY
reply xerotoken 400 '{"error":"invalid_grant"}'
out=$(runq ledger-refresh)
[[ "$(jq -c '[.data.needs_signin, .data.skipped]' <<<"$out")" == '[["xero"],["quickbooks"]]' ]] && ok_t "R3 invalid_grant: xero needs sign-in, quickbooks untouched" || bad_t "R3" "$out"
[[ -z "$(seen XERO_ACCESS_TOKEN)" && -z "$(seen XERO_TENANT_ID)" && "$(seen QUICKBOOKS_ACCESS_TOKEN)" == QB-ACCESS-2 ]] \
  && ok_t "R3 Xero variables gone, QuickBooks kept" || bad_t "R3 env"
r=$(row xero)
[[ "$(jq -c '[.connected, .needs_signin]' <<<"$r")" == '[false,true]' && "$(ledger xero .refreshToken)" == "" ]] \
  && ok_t "R3 ls: xero not connected, needs_signin; the dead token is gone" || bad_t "R3 ls" "$r"
reply qbrefresh 502 'bad gateway'
python3 - "$TOOL_LEDGER_DIR/quickbooks.json" <<'PY'
import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["accessExpires"]=0; json.dump(d,open(p,"w"))
PY
out=$(runq ledger-refresh)
[[ "$(jq -c '.data.failed' <<<"$out")" == '["quickbooks"]' && "$(seen QUICKBOOKS_ACCESS_TOKEN)" == QB-ACCESS-2 ]] \
  && ok_t "R4 a 502 is a failure, not a sign-out: the connection stays" || bad_t "R4" "$out"

# --- D: rm -------------------------------------------------------------------------------
: >"$TMP/curl.body"; : >"$TMP/curl.args"
reply qbrevoke 200 '{"revoked":true}'
out=$(runq rm quickbooks); rc=$?
[[ $rc -eq 0 && -z "$(seen QUICKBOOKS_ACCESS_TOKEN)" && ! -e "$TOOL_LEDGER_DIR/quickbooks.json" ]] \
  && ok_t "D1 rm quickbooks: variables and file gone" || bad_t "D1" "rc=$rc $out"
[[ ! -e "$TOOL_LEDGER_CRON" ]] && ok_t "D1 nothing connected: the cron is removed" || bad_t "D1 cron"
qv=$(grep '/quickbooks/revoke' "$TMP/curl.body" | tail -1)
[[ "$qv" == *'"refresh_token":"QB-REFRESH-2"'* && "$(jq -c '[.data.revoked, .data.connected]' <<<"$out")" == '[true,false]' ]] \
  && ok_t "D1 rm quickbooks revokes the saved refresh token through the API" || bad_t "D1 revoke" "$qv | $out"
out=$(runq rm xero)
[[ ! -e "$TOOL_LEDGER_DIR/xero.json" && "$(jq -r .connected <<<"$(row xero)")" == false ]] && ok_t "D2 rm xero after a sign-out" || bad_t "D2" "$out"
[[ "$(jq -r .data.revoked <<<"$out")" == false ]] && ! grep -q 'connect/token\|/connections' "$TMP/curl.body" \
  && ok_t "D2 a signed-out Xero has no token to revoke with: no call" || bad_t "D2 no call" "$out"

# Xero connected again (two organisations on the token), then removed.
xconnect() {
  reply start 200 '{"url":"https://login.xero.com/identity/connect/authorize?client_id=XCID","client_id":"XCID-0001","redirect_uri":"https://api.test/tool-oauth/callback"}'
  local s; s=$(jq -r .data.session <<<"$(runq xero start)")
  reply result 200 '{"status":"ready","vendor":"xero","code":"XERO-CODE-3"}'
  reply xerotoken 200 '{"access_token":"XERO-ACCESS-3","refresh_token":"XERO-REFRESH-3","expires_in":1800}'
  reply xeroconn 200 '[{"id":"c0c0c0c0-0000-4000-8000-000000000001","tenantId":"1a2b3c4d-0000-1111-2222-333344445555","tenantType":"ORGANISATION","tenantName":"Demo Company (US)"}]'
  runq xero poll "$s" >/dev/null
}
xconnect
[[ "$(seen XERO_TENANT_ID)" == 1a2b3c4d-0000-1111-2222-333344445555 ]] && ok_t "D3 xero connected again" || bad_t "D3 connect"
: >"$TMP/curl.body"; : >"$TMP/curl.args"
reply xerotoken 200 '{"access_token":"XERO-ACCESS-4","refresh_token":"XERO-REFRESH-4","expires_in":1800}'
reply xeroconn 200 '[{"id":"0dd0dd00-0000-4000-8000-0000000000ff","tenantId":"ffff0000-0000-1111-2222-333344445555","tenantType":"ORGANISATION"},{"id":"c0c0c0c0-0000-4000-8000-000000000001","tenantId":"1a2b3c4d-0000-1111-2222-333344445555","tenantType":"ORGANISATION"}]'
reply xerodel 204 ''
out=$(runq rm xero); rc=$?
dl=$(grep -c -- '-X DELETE' "$TMP/curl.args")
du=$(grep '/connections/' "$TMP/curl.body" | awk '{print $1}')
[[ $rc -eq 0 && "$(jq -c '[.data.revoked, .data.connected]' <<<"$out")" == '[true,false]' && "$dl" == 1 \
   && "$du" == https://api.xero.com/connections/c0c0c0c0-0000-4000-8000-000000000001 ]] \
  && ok_t "D3 rm xero: DELETE /connections/<id> of ITS organisation only, once" || bad_t "D3 delete" "rc=$rc dl=$dl du=$du $out"
grep -q 'Authorization: Bearer XERO-ACCESS-4' "$TMP/curl.cfg" && grep '/connect/token' "$TMP/curl.body" | grep -q 'refresh_token=XERO-REFRESH-3' \
  && ok_t "D3 the delete rides a fresh access token from the saved refresh token" || bad_t "D3 token"
[[ ! -e "$TOOL_LEDGER_DIR/xero.json" && -z "$(seen XERO_ACCESS_TOKEN)" && ! -e "$TOOL_LEDGER_CRON" ]] \
  && ok_t "D3 then every Xero variable, the file and the cron are gone" || bad_t "D3 local"

# A revoke that fails (token already dead) still removes everything, quietly.
xconnect
reply xerotoken 400 '{"error":"invalid_grant"}'
out=$(run rm xero); rc=$?
[[ $rc -eq 0 && "$out" != *rror* && "$out" != *ail* && ! -e "$TOOL_LEDGER_DIR/xero.json" && -z "$(seen XERO_TENANT_ID)" ]] \
  && ok_t "D4 a dead Xero token: still removed, nothing scary said" || bad_t "D4" "rc=$rc $out"
xconnect
reply xerotoken 200 '{"access_token":"XERO-ACCESS-5","refresh_token":"XERO-REFRESH-5","expires_in":1800}'
reply xeroconn 200 '[]'
: >"$TMP/curl.args"
out=$(runq rm xero)
[[ "$(jq -r .data.revoked <<<"$out")" == true ]] && ! grep -q -- '-X DELETE' "$TMP/curl.args" \
  && ok_t "D5 Xero already lists no such organisation: freed, no DELETE" || bad_t "D5" "$out"
xconnect
reply xeroconn 200 '[{"id":"c0c0c0c0-0000-4000-8000-000000000001","tenantId":"1a2b3c4d-0000-1111-2222-333344445555"}]'
reply xerodel 500 'oops'
out=$(runq rm xero); rc=$?
[[ $rc -eq 0 && "$(jq -r .data.revoked <<<"$out")" == false && ! -e "$TOOL_LEDGER_DIR/xero.json" ]] \
  && ok_t "D6 Xero's 500 on the delete: still removed locally" || bad_t "D6" "rc=$rc $out"
# QuickBooks: the API refuses (old API, dead token): still removed.
python3 - "$TOOL_LEDGER_DIR/quickbooks.json" <<'PY2'
import json,sys; json.dump({"vendor":"quickbooks","refreshToken":"QB-REFRESH-9","realmId":"9341","apiBase":"https://x","account":"Q","needsSignin":False},open(sys.argv[1],"w"))
PY2
reply qbrevoke 404 '{"error":"not_found"}'
out=$( (JSON_MODE=0; cmd_tool rm quickbooks) 2>&1); rc=$?
[[ $rc -eq 0 && "$out" == *"QuickBooks signed out"* && "$out" != *isconnected* && ! -e "$TOOL_LEDGER_DIR/quickbooks.json" ]] \
  && ok_t "D7 QuickBooks revoke refused: still removed, says only signed out" || bad_t "D7" "rc=$rc $out"

# --- A: never in argv ------------------------------------------------------------------------
leak=0
for s in QB-ACCESS QB-REFRESH XERO-ACCESS XERO-REFRESH XERO-CODE c0c0c0c0 box-tok-FAKE "$VER" "$QSTATE" "$XSTATE"; do
  grep -qF -- "$s" "$TMP/curl.args" && { leak=1; echo "   in argv: $s"; }
done
(( leak == 0 )) && ok_t "A1 no token, code, verifier or state in curl's argv" || bad_t "A1 argv leak"

# --- E: API not configured, bad session -------------------------------------------------------
reply start 503 '{"error":"not_available"}'
out=$(run quickbooks start); rc=$?
[[ $rc -ne 0 && "$out" == *"not open yet"* ]] && ok_t "E1 the API's 503: QuickBooks sign-in not open yet" || bad_t "E1" "rc=$rc $out"
out=$(run xero poll '../../etc/passwd'); rc=$?
[[ $rc -ne 0 && "$out" == *"not a sign-in session"* ]] && ok_t "E2 a session id that is not ours is refused" || bad_t "E2" "rc=$rc $out"
out=$( (unset CONNECTORD_TOKEN; FIVE_CONNECTORD_ENV="$TMP/none" cmd_tool xero start) 2>&1); rc=$?
[[ $rc -ne 0 && "$out" == *"no 5dive identity"* ]] && ok_t "E3 no box token: start refused" || bad_t "E3" "rc=$rc $out"

# --- N: root-only ------------------------------------------------------------------------------
nonroot() { ( require_root() { fail "$E_PERMISSION" "must run as root"; }; cmd_tool "$@" ) 2>/dev/null; }
for v in "quickbooks start" "xero poll $XS" "xero cancel $XS" "rm quickbooks" "ledger-refresh"; do
  # shellcheck disable=SC2086
  out=$(nonroot $v); rc=$?
  [[ $rc -eq 10 ]] && ok_t "N1 not root: tool $v refused (10)" || bad_t "N1 tool $v" "rc=$rc $out"
done

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
