# cmd_tool_ledger — QuickBooks and Xero as SIGN-INS in `5dive tool` (DIVE-10695).
#
# Neither has an API key to paste: both are OAuth only, and neither lets a client
# register itself (no dynamic registration, probed 2026-12-15). So 5dive runs one
# Intuit app and one Xero app, and 5dive's API owns the callback
# (https://api.5dive.com/tool-oauth/callback):
#
#   start   the box makes a random `state` (and, for Xero, a PKCE verifier) and
#           asks the API for the vendor's sign-in link (POST
#           /server/tool-oauth/start, the box token). The owner opens it.
#   poll    the box asks the API what came back for its state (GET
#           /server/tool-oauth/result, read once). QuickBooks: Intuit needs a
#           client secret, so the API swapped the code and hands the tokens over.
#           Xero: the app is PKCE (no secret), so the API hands the CODE over and
#           the box swaps it here with the verifier only it holds.
#   refresh `tool ledger-refresh`, from /etc/cron.d/5dive-ledger every 10 min:
#           QuickBooks through the API (POST /server/tool-oauth/quickbooks/refresh:
#           the secret never leaves the API), Xero straight at Xero. Both rotate
#           the refresh token, so the saved one is replaced every time.
#
# The tokens live on the box only: the refresh token and ids in
# ${CONNECTORS_DIR}/ledger/<id>.json (0600 root), and the short-lived access token
# plus what an agent needs to call with it in tools.sh, the file every agent's
# shell loads (cmd_tool.sh):
#   QUICKBOOKS_ACCESS_TOKEN QUICKBOOKS_REALM_ID QUICKBOOKS_API_BASE
#   XERO_ACCESS_TOKEN XERO_CLIENT_BEARER_TOKEN XERO_TENANT_ID
# XERO_CLIENT_BEARER_TOKEN is the variable Xero's own MCP server reads.
#
# Xero's sign-in asks for read-only scopes (the API chooses them), so nothing an
# agent holds can email a Xero invoice. QuickBooks has one accounting scope; the
# draft-only rule for reminders is the Bookkeeper's skill.
#
# Every verb is root-only: the Mini App calls them over the exec tunnel as it
# does `tool google`. Secrets never ride argv: curl reads its URL and headers as
# a config on stdin (-K -) and a body from a 0600 file.

TOOL_LEDGER_IDS=(quickbooks xero)
declare -gA TOOL_LEDGER_ENV=(
  [quickbooks]="QUICKBOOKS_ACCESS_TOKEN QUICKBOOKS_REALM_ID QUICKBOOKS_API_BASE"
  [xero]="XERO_ACCESS_TOKEN XERO_CLIENT_BEARER_TOKEN XERO_TENANT_ID"
)
declare -gA TOOL_LEDGER_NAME=([quickbooks]="QuickBooks" [xero]="Xero")
TOOL_LEDGER_DIR="${FIVE_LEDGER_DIR:-${CONNECTORS_DIR}/ledger}"
TOOL_LEDGER_SESSIONS="${FIVE_LEDGER_SESSIONS:-${STATE_DIR}/ledger-sessions}"
TOOL_LEDGER_CRON="${FIVE_LEDGER_CRON:-/etc/cron.d/5dive-ledger}"
TOOL_LEDGER_LOCK="${FIVE_LEDGER_LOCK:-/run/5dive-ledger.lock}"
TOOL_LEDGER_REDIRECT_DEFAULT="https://api.5dive.com/tool-oauth/callback"
TOOL_LEDGER_SESSION_TTL=900
# Refresh when the access token has less than this left (cron runs every 10 min).
TOOL_LEDGER_REFRESH_MARGIN=900
TOOL_XERO_TOKEN_URL="${FIVE_XERO_TOKEN_URL:-https://identity.xero.com/connect/token}"
TOOL_XERO_CONNECTIONS_URL="${FIVE_XERO_CONNECTIONS_URL:-https://api.xero.com/connections}"

_tool_ledger_is() { [[ " ${TOOL_LEDGER_IDS[*]} " == *" ${1:-} "* ]]; }
# 0 when $1 is one of the sign-ins' agent variables.
_tool_ledger_var() { [[ " ${TOOL_LEDGER_ENV[*]} " == *" ${1:-} "* ]]; }

_tool_ledger_file() { printf '%s/%s.json' "$TOOL_LEDGER_DIR" "$1"; }

# A random base64url string of $1 bytes.
_ledger_rand() {
  head -c "$1" /dev/urandom | base64 -w0 | tr '+/' '-_' | tr -d '='
}

# The value on stdin, form-urlencoded, on stdout (never argv).
_ledger_uri() { jq -sRj @uri; }

# One curl config value, quoted.
_ledger_cfg_q() { local s="${1//\\/\\\\}"; printf '"%s"' "${s//\"/\\\"}"; }

# _ledger_req METHOD URL BODYFILE [HEADER...] -> _LEDGER_CODE, _LEDGER_BODY.
# The URL and headers go to curl as a config on stdin, the body as a file, so no
# token, code or state shows in a process list.
_LEDGER_CODE="" _LEDGER_BODY=""
_ledger_req() {
  local m="$1" u="$2" bf="$3" h cfg out
  shift 3
  cfg="url = $(_ledger_cfg_q "$u")"$'\n'
  for h in "$@"; do cfg+="header = $(_ledger_cfg_q "$h")"$'\n'; done
  if [[ "$m" == POST ]]; then
    out=$(printf '%s' "$cfg" | curl -sS --max-time "${FIVE_LEDGER_HTTP_TIMEOUT:-20}" -X POST \
            --data-binary @"$bf" -w '\n%{http_code}' -K - 2>/dev/null) || true
  elif [[ "$m" == DELETE ]]; then
    out=$(printf '%s' "$cfg" | curl -sS --max-time "${FIVE_LEDGER_HTTP_TIMEOUT:-20}" -X DELETE \
            -w '\n%{http_code}' -K - 2>/dev/null) || true
  else
    out=$(printf '%s' "$cfg" | curl -sS --max-time "${FIVE_LEDGER_HTTP_TIMEOUT:-20}" \
            -w '\n%{http_code}' -K - 2>/dev/null) || true
  fi
  _LEDGER_CODE="${out##*$'\n'}"
  [[ "$_LEDGER_CODE" =~ ^[0-9]{3}$ ]] || _LEDGER_CODE="000"
  if [[ "$out" == *$'\n'* ]]; then _LEDGER_BODY="${out%$'\n'*}"; else _LEDGER_BODY=""; fi
  # An API answer may come wrapped as {ok, data}.
  local inner
  inner=$(jq -c 'if type == "object" and (.data | type) == "object" then .data else . end' <<<"$_LEDGER_BODY" 2>/dev/null) \
    && [[ -n "$inner" ]] && _LEDGER_BODY="$inner"
  return 0
}

# A 0600 temp file in the ledger dir holding stdin; its path on stdout.
_ledger_tmp() {
  local f
  f=$(umask 077; mktemp "${TOOL_LEDGER_DIR}/.tmp.XXXXXX") || return 1
  cat >"$f"
  printf '%s' "$f"
}

_ledger_dirs() {
  [[ -d "$TOOL_LEDGER_DIR" ]] || install -d -m 700 "$TOOL_LEDGER_DIR" 2>/dev/null || mkdir -p "$TOOL_LEDGER_DIR"
  chmod 700 "$TOOL_LEDGER_DIR" 2>/dev/null || true
  [[ -d "$TOOL_LEDGER_SESSIONS" ]] || install -d -m 700 "$TOOL_LEDGER_SESSIONS" 2>/dev/null || mkdir -p "$TOOL_LEDGER_SESSIONS"
  chmod 700 "$TOOL_LEDGER_SESSIONS" 2>/dev/null || true
}

# Write JSON on stdin to $1, 0600, atomically.
_ledger_write() {
  local dst="$1" tmp
  tmp=$(umask 077; mktemp "${dst}.XXXXXX") || fail "$E_GENERIC" "could not stage $dst"
  cat >"$tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" "$dst" || { rm -f "$tmp"; fail "$E_GENERIC" "could not save $dst"; }
}

_tool_ledger() {
  local id="$1" verb="${2:-}"
  shift 2 || shift $#
  case "$verb" in
    start)  _tool_ledger_start "$id" "$@" ;;
    poll)   _tool_ledger_poll "$id" "$@" ;;
    cancel) _tool_ledger_cancel "$id" "$@" ;;
    *) fail "$E_USAGE" "usage: 5dive tool $id start|poll <session>|cancel <session>" ;;
  esac
  return 0
}

_tool_ledger_session_file() {
  local sid="${1:-}"
  [[ "$sid" =~ ^[0-9a-f]{16}$ ]] || fail "$E_USAGE" "not a sign-in session: '${sid:0:40}'"
  printf '%s/%s.json' "$TOOL_LEDGER_SESSIONS" "$sid"
}

_tool_ledger_start() {
  local id="$1"
  require_root tool "$id" start
  (( $# == 1 )) || fail "$E_USAGE" "usage: 5dive tool $id start"
  _ledger_dirs
  local name="${TOOL_LEDGER_NAME[$id]}" tok="" trc=0 state verifier="" challenge="" bf body f
  tok=$(_box_token) || trc=$?
  (( trc == 0 )) || fail "$E_AUTH_REQUIRED" "$name sign-in goes through 5dive, and this server has no 5dive identity to ask with"
  # One live sign-in per tool: a new start drops the old one.
  for f in "$TOOL_LEDGER_SESSIONS"/*.json; do
    [[ -e "$f" ]] || continue
    [[ "$(jq -r '.vendor // ""' "$f" 2>/dev/null)" == "$id" ]] && rm -f "$f"
  done
  state=$(_ledger_rand 32)
  if [[ "$id" == xero ]]; then
    verifier=$(_ledger_rand 48)
    challenge=$(printf '%s' "$verifier" | openssl dgst -sha256 -binary | base64 -w0 | tr '+/' '-_' | tr -d '=')
  fi
  body=$(jq -cn --arg v "$id" --arg s "$state" --arg c "$challenge" \
    '{vendor: $v, state: $s} + (if $c == "" then {} else {code_challenge: $c, code_challenge_method: "S256"} end)')
  bf=$(printf '%s' "$body" | _ledger_tmp) || fail "$E_GENERIC" "could not stage the sign-in"
  _ledger_req POST "$(_box_api_base)/server/tool-oauth/start" "$bf" \
    "Authorization: Bearer $tok" "Content-Type: application/json"
  rm -f "$bf"
  case "$_LEDGER_CODE" in
    200|201) ;;
    503|404) fail "$E_NOT_FOUND" "$name sign-in is not open yet. Nothing changed" ;;
    401|403) fail "$E_AUTH_REQUIRED" "5dive did not recognise this server, so it cannot start the $name sign-in" ;;
    *) fail "$E_GENERIC" "5dive could not start the $name sign-in (HTTP $_LEDGER_CODE). Try again in a minute" ;;
  esac
  local url cid base redir
  url=$(jq -r '.url // empty' <<<"$_LEDGER_BODY" 2>/dev/null)
  cid=$(jq -r '.client_id // .clientId // empty' <<<"$_LEDGER_BODY" 2>/dev/null)
  base=$(jq -r '.api_base // .apiBase // empty' <<<"$_LEDGER_BODY" 2>/dev/null)
  redir=$(jq -r '.redirect_uri // .redirectUri // empty' <<<"$_LEDGER_BODY" 2>/dev/null)
  [[ "$url" =~ ^https:// ]] || fail "$E_GENERIC" "5dive answered the $name sign-in without a link. Try again in a minute"
  [[ "$id" == xero && -z "$cid" ]] && fail "$E_GENERIC" "5dive answered the Xero sign-in without its app id. Try again in a minute"
  [[ -n "$redir" ]] || redir="$TOOL_LEDGER_REDIRECT_DEFAULT"
  local sid; sid=$(gen_session_id)
  jq -n --arg sid "$sid" --arg v "$id" --arg st "$state" --arg ve "$verifier" --arg cid "$cid" \
        --arg b "$base" --arg r "$redir" --arg u "$url" --argjson now "$(date +%s)" '{
    sessionId: $sid, vendor: $v, state: "pending_url", oauthState: $st, verifier: $ve,
    clientId: $cid, apiBase: $b, redirectUri: $r, url: $u, account: null, error: null,
    createdAt: $now
  }' | _ledger_write "$(_tool_ledger_session_file "$sid")"
  ok "open this link to connect $name: $url" '{session: $s, tool: $t, state: "pending_url", url: $u}' \
    --arg s "$sid" --arg t "$id" --arg u "$url"
}

_tool_ledger_cancel() {
  local id="$1"
  require_root tool "$id" cancel
  (( $# == 2 )) || fail "$E_USAGE" "usage: 5dive tool $id cancel <session>"
  rm -f "$(_tool_ledger_session_file "$2")"
  ok "${TOOL_LEDGER_NAME[$id]} sign-in cancelled" '{session: $s, tool: $t, state: "cancelled"}' --arg s "$2" --arg t "$id"
}

# Print the session's current answer.
_tool_ledger_poll_out() {
  local sf="$1"
  local st; st=$(jq -r '.state' "$sf")
  if (( JSON_MODE )); then
    jq -c '{ok: true, data: ({session: .sessionId, tool: .vendor, state: .state}
      + (if .state == "pending_url" then {url: .url} else {} end)
      + (if .state == "ok" then {account: .account} else {} end)
      + (if .state == "error" then {reason: .error} else {} end))}' "$sf"
  else
    case "$st" in
      pending_url) echo "waiting: open $(jq -r .url "$sf")" ;;
      ok) echo "OK — connected: $(jq -r '.account // ""' "$sf")" ;;
      *) echo "$st: $(jq -r '.error // ""' "$sf")" ;;
    esac
  fi
}

_tool_ledger_poll_set() {
  local sf="$1" st="$2" extra="${3:-{\}}"
  jq --arg st "$st" --argjson x "$extra" '.state = $st | . + $x | .verifier = "" | .oauthState = ""' "$sf" \
    | _ledger_write "$sf"
}

_tool_ledger_poll() {
  local id="$1"
  require_root tool "$id" poll
  (( $# == 2 )) || fail "$E_USAGE" "usage: 5dive tool $id poll <session>"
  _ledger_dirs
  local sf; sf=$(_tool_ledger_session_file "$2")
  [[ -s "$sf" ]] || fail "$E_NOT_FOUND" "no such sign-in session (it ended or was cancelled): start again"
  [[ "$(jq -r .vendor "$sf")" == "$id" ]] || fail "$E_USAGE" "that session is not a ${TOOL_LEDGER_NAME[$id]} sign-in"
  local st created name="${TOOL_LEDGER_NAME[$id]}"
  st=$(jq -r .state "$sf"); created=$(jq -r '.createdAt // 0' "$sf")
  if [[ "$st" != pending_url ]]; then _tool_ledger_poll_out "$sf"; return 0; fi
  if (( $(date +%s) - created > TOOL_LEDGER_SESSION_TTL )); then
    _tool_ledger_poll_set "$sf" expired '{"error":"the sign-in link expired: start again"}'
    _tool_ledger_poll_out "$sf"; return 0
  fi
  local tok="" trc=0 oauth
  tok=$(_box_token) || trc=$?
  (( trc == 0 )) || fail "$E_AUTH_REQUIRED" "this server has no 5dive identity to ask with"
  oauth=$(jq -r .oauthState "$sf")
  _ledger_req GET "$(_box_api_base)/server/tool-oauth/result?state=$(printf '%s' "$oauth" | _ledger_uri)" "" \
    "Authorization: Bearer $tok"
  local status
  case "$_LEDGER_CODE" in
    200) status=$(jq -r '.status // "pending"' <<<"$_LEDGER_BODY" 2>/dev/null) ;;
    404|410) status=expired ;;
    *) _tool_ledger_poll_out "$sf"; return 0 ;;   # a blip: still waiting
  esac
  case "$status" in
    pending) _tool_ledger_poll_out "$sf"; return 0 ;;
    expired)
      _tool_ledger_poll_set "$sf" expired '{"error":"the sign-in link expired: start again"}'
      _tool_ledger_poll_out "$sf"; return 0 ;;
    error)
      local why; why=$(jq -c '{error: ((.reason // .error // "the sign-in was not allowed") | tostring | .[0:200])}' <<<"$_LEDGER_BODY")
      _tool_ledger_poll_set "$sf" error "$why"
      _tool_ledger_poll_out "$sf"; return 0 ;;
    ready) ;;
    *) _tool_ledger_poll_out "$sf"; return 0 ;;
  esac
  local ready="$_LEDGER_BODY" saved
  if [[ "$id" == quickbooks ]]; then
    saved=$(_tool_ledger_finish_quickbooks "$sf" "$ready") || {
      _tool_ledger_poll_set "$sf" error "$(jq -cn --arg e "$saved" '{error: $e}')"
      _tool_ledger_poll_out "$sf"; return 0; }
  else
    saved=$(_tool_ledger_finish_xero "$sf" "$ready") || {
      _tool_ledger_poll_set "$sf" error "$(jq -cn --arg e "$saved" '{error: $e}')"
      _tool_ledger_poll_out "$sf"; return 0; }
  fi
  _tool_ledger_poll_set "$sf" ok "$(jq -cn --arg a "$saved" '{account: $a}')"
  _tool_ledger_cron_sync
  # The Bookkeeper's skill (chase-invoices, TOOL_AGENT_SKILLS) on every employee
  # now, as `tool set` does; the nightly refresh is the backstop.
  _tool_skills_detach ${TOOL_LEDGER_ENV[$id]}
  _tool_ledger_poll_out "$sf"
}

# Save a vendor's connection: the ledger file, then the agent env. $1 id, $2 the
# saved-file JSON (holds refreshToken, accessToken, accessExpires, ids, account).
_tool_ledger_save() {
  local id="$1" rec="$2" add="" v val
  printf '%s' "$rec" | jq 'del(.accessToken)' | _ledger_write "$(_tool_ledger_file "$id")"
  for v in ${TOOL_LEDGER_ENV[$id]}; do
    case "$v" in
      QUICKBOOKS_ACCESS_TOKEN|XERO_ACCESS_TOKEN|XERO_CLIENT_BEARER_TOKEN) val=$(jq -r .accessToken <<<"$rec") ;;
      QUICKBOOKS_REALM_ID) val=$(jq -r .realmId <<<"$rec") ;;
      QUICKBOOKS_API_BASE) val=$(jq -r .apiBase <<<"$rec") ;;
      XERO_TENANT_ID) val=$(jq -r .tenantId <<<"$rec") ;;
    esac
    _tool_value_ok "$val" || return 1
    add+="export ${v}='${val}'"$'\n'
  done
  _tool_rewrite "${TOOL_LEDGER_ENV[$id]}" "$add"
}

# QuickBooks: the API already swapped the code. Prints the account (or why not).
_tool_ledger_finish_quickbooks() {
  local sf="$1" r="$2" t realm base access refresh exp rexp account="" now
  t=$(jq -c '.tokens // .' <<<"$r")
  access=$(jq -r '.access_token // empty' <<<"$t"); refresh=$(jq -r '.refresh_token // empty' <<<"$t")
  exp=$(jq -r '.expires_in // 3600' <<<"$t"); rexp=$(jq -r '.x_refresh_token_expires_in // 0' <<<"$t")
  realm=$(jq -r '.realm_id // .realmId // .tokens.realm_id // empty' <<<"$r")
  base=$(jq -r '.api_base // .apiBase // empty' <<<"$r"); [[ -n "$base" ]] || base=$(jq -r '.apiBase // empty' "$sf")
  [[ -n "$base" ]] || base="https://quickbooks.api.intuit.com"
  if [[ -z "$access" || -z "$refresh" || ! "$realm" =~ ^[0-9]{1,32}$ ]]; then
    echo "QuickBooks answered without a company: try again"; return 1
  fi
  _ledger_req GET "${base}/v3/company/${realm}/companyinfo/${realm}" "" \
    "Authorization: Bearer $access" "Accept: application/json"
  [[ "$_LEDGER_CODE" == 200 ]] && account=$(jq -r '.CompanyInfo.CompanyName // empty' <<<"$_LEDGER_BODY" 2>/dev/null | head -c 200)
  [[ -n "$account" ]] || account="QuickBooks company $realm"
  now=$(date +%s)
  local rec
  rec=$(jq -cn --arg a "$access" --arg rt "$refresh" --arg realm "$realm" --arg b "$base" --arg acc "$account" \
    --argjson now "$now" --argjson e "$exp" --argjson re "$rexp" '{
      vendor: "quickbooks", refreshToken: $rt, accessToken: $a, accessExpires: ($now + $e),
      refreshExpires: (if $re > 0 then $now + $re else null end),
      realmId: $realm, apiBase: $b, account: $acc, connectedAt: $now, needsSignin: false }')
  _tool_ledger_save quickbooks "$rec" || { echo "QuickBooks sent a token this server cannot store"; return 1; }
  printf '%s' "$account"
}

# Xero: swap the code with the PKCE verifier, then read which organisation.
_tool_ledger_finish_xero() {
  local sf="$1" r="$2" code cid redir ver bf access refresh exp tenant tname now
  code=$(jq -r '.code // empty' <<<"$r")
  cid=$(jq -r .clientId "$sf"); redir=$(jq -r .redirectUri "$sf"); ver=$(jq -r .verifier "$sf")
  [[ -n "$code" && -n "$ver" ]] || { echo "Xero answered without a code: try again"; return 1; }
  bf=$( { printf 'grant_type=authorization_code&code='; printf '%s' "$code" | _ledger_uri
          printf '&redirect_uri='; printf '%s' "$redir" | _ledger_uri
          printf '&client_id='; printf '%s' "$cid" | _ledger_uri
          printf '&code_verifier='; printf '%s' "$ver" | _ledger_uri; } | _ledger_tmp) \
    || { echo "could not stage the Xero sign-in"; return 1; }
  _ledger_req POST "$TOOL_XERO_TOKEN_URL" "$bf" "Content-Type: application/x-www-form-urlencoded"
  rm -f "$bf"
  access=$(jq -r '.access_token // empty' <<<"$_LEDGER_BODY" 2>/dev/null)
  refresh=$(jq -r '.refresh_token // empty' <<<"$_LEDGER_BODY" 2>/dev/null)
  exp=$(jq -r '.expires_in // 1800' <<<"$_LEDGER_BODY" 2>/dev/null)
  if [[ "$_LEDGER_CODE" != 200 || -z "$access" || -z "$refresh" ]]; then
    echo "Xero did not accept the sign-in (HTTP $_LEDGER_CODE): start again"; return 1
  fi
  _ledger_req GET "$TOOL_XERO_CONNECTIONS_URL" "" "Authorization: Bearer $access" "Accept: application/json"
  tenant=$(jq -r 'if type == "array" then (map(select((.tenantType // "ORGANISATION") == "ORGANISATION")) | .[0].tenantId // empty) else empty end' <<<"$_LEDGER_BODY" 2>/dev/null)
  tname=$(jq -r 'if type == "array" then (map(select((.tenantType // "ORGANISATION") == "ORGANISATION")) | .[0].tenantName // empty) else empty end' <<<"$_LEDGER_BODY" 2>/dev/null | head -c 200)
  [[ "$tenant" =~ ^[0-9a-fA-F-]{8,64}$ ]] || { echo "no Xero organisation was chosen: start again and pick one"; return 1; }
  [[ -n "$tname" ]] || tname="Xero organisation"
  now=$(date +%s)
  local rec
  rec=$(jq -cn --arg a "$access" --arg rt "$refresh" --arg t "$tenant" --arg cid "$cid" --arg acc "$tname" \
    --argjson now "$now" --argjson e "$exp" '{
      vendor: "xero", refreshToken: $rt, accessToken: $a, accessExpires: ($now + $e),
      tenantId: $t, clientId: $cid, account: $acc, connectedAt: $now, needsSignin: false }')
  _tool_ledger_save xero "$rec" || { echo "Xero sent a token this server cannot store"; return 1; }
  printf '%s' "$tname"
}

# The cron line exists exactly while some ledger tool is connected.
_tool_ledger_cron_sync() {
  local id any=0 f
  for id in "${TOOL_LEDGER_IDS[@]}"; do
    f=$(_tool_ledger_file "$id")
    [[ -s "$f" && "$(jq -r '.needsSignin // false' "$f" 2>/dev/null)" == false ]] && any=1
  done
  if (( any )); then
    [[ -s "$TOOL_LEDGER_CRON" ]] && return 0
    [[ -d "$(dirname "$TOOL_LEDGER_CRON")" ]] || return 0
    mkdir -p /var/log/5dive 2>/dev/null || true
    cat >"$TOOL_LEDGER_CRON" <<'LEDGERCRON'
# 5dive QuickBooks/Xero sign-ins (DIVE-10695): keep the agents' access token fresh.
# Written on connect, removed when nothing is connected. Log: /var/log/5dive/ledger-refresh.log
*/10 * * * * root /usr/local/bin/5dive tool ledger-refresh >/dev/null 2>>/var/log/5dive/ledger-refresh.log
LEDGERCRON
    chmod 644 "$TOOL_LEDGER_CRON" 2>/dev/null || true
  else
    rm -f "$TOOL_LEDGER_CRON"
  fi
}

# `tool ledger-refresh [--force]` (root; named in `tool` usage): refresh each connected tool whose
# access token runs out within the margin. A refused refresh token (invalid_grant)
# signs that tool out: its env vars go, the file says needsSignin.
_tool_ledger_refresh() {
  require_root tool ledger-refresh
  local force=0 a
  for a in "$@"; do
    case "$a" in --force) force=1 ;; *) fail "$E_USAGE" "usage: 5dive tool ledger-refresh [--force]" ;; esac
  done
  _ledger_dirs
  exec 8>"$TOOL_LEDGER_LOCK" || fail "$E_GENERIC" "cannot open the ledger lock"
  flock -w 60 8 || fail "$E_GENERIC" "another refresh is running"
  local id f rec now exp done_l=() skip_l=() out_l=() fail_l=()
  now=$(date +%s)
  for id in "${TOOL_LEDGER_IDS[@]}"; do
    f=$(_tool_ledger_file "$id")
    [[ -s "$f" ]] || continue
    rec=$(cat "$f")
    [[ "$(jq -r '.needsSignin // false' <<<"$rec")" == false ]] || continue
    exp=$(jq -r '.accessExpires // 0' <<<"$rec")
    if (( ! force && exp - now > TOOL_LEDGER_REFRESH_MARGIN )); then skip_l+=("$id"); continue; fi
    case "$(_tool_ledger_refresh_one "$id" "$rec")" in
      ok) done_l+=("$id") ;;
      signin) out_l+=("$id") ;;
      *) fail_l+=("$id") ;;
    esac
  done
  exec 8>&-
  _tool_ledger_cron_sync
  ok "refreshed: ${done_l[*]:-none}; needs sign-in: ${out_l[*]:-none}; failed: ${fail_l[*]:-none}" \
    '{refreshed: $r, skipped: $s, needs_signin: $n, failed: $f}' \
    --argjson r "$(_ledger_jarr "${done_l[@]}")" --argjson s "$(_ledger_jarr "${skip_l[@]}")" \
    --argjson n "$(_ledger_jarr "${out_l[@]}")" --argjson f "$(_ledger_jarr "${fail_l[@]}")"
}

# Its args as a JSON array of strings.
_ledger_jarr() { printf '%s\n' "$@" | jq -Rsc 'split("\n") | map(select(. != ""))'; }

# One refresh. Prints ok | signin | failed.
_tool_ledger_refresh_one() {
  local id="$1" rec="$2" rt bf tok="" trc=0 access refresh exp err now
  rt=$(jq -r '.refreshToken // empty' <<<"$rec")
  [[ -n "$rt" ]] || { _tool_ledger_signout "$id" "$rec"; echo signin; return 0; }
  if [[ "$id" == quickbooks ]]; then
    tok=$(_box_token) || trc=$?
    (( trc == 0 )) || { echo failed; return 0; }
    bf=$(printf '%s' "$rt" | jq -Rsc '{refresh_token: .}' | _ledger_tmp) || { echo failed; return 0; }
    _ledger_req POST "$(_box_api_base)/server/tool-oauth/quickbooks/refresh" "$bf" \
      "Authorization: Bearer $tok" "Content-Type: application/json"
  else
    bf=$( { printf 'grant_type=refresh_token&refresh_token='; printf '%s' "$rt" | _ledger_uri
            printf '&client_id='; jq -r .clientId <<<"$rec" | tr -d '\n' | _ledger_uri; } | _ledger_tmp) \
      || { echo failed; return 0; }
    _ledger_req POST "$TOOL_XERO_TOKEN_URL" "$bf" "Content-Type: application/x-www-form-urlencoded"
  fi
  rm -f "$bf"
  access=$(jq -r '.tokens.access_token // .access_token // empty' <<<"$_LEDGER_BODY" 2>/dev/null)
  refresh=$(jq -r '.tokens.refresh_token // .refresh_token // empty' <<<"$_LEDGER_BODY" 2>/dev/null)
  exp=$(jq -r '.tokens.expires_in // .expires_in // 1800' <<<"$_LEDGER_BODY" 2>/dev/null)
  err=$(jq -r '.error // empty' <<<"$_LEDGER_BODY" 2>/dev/null)
  if [[ "$_LEDGER_CODE" == 200 && -n "$access" ]]; then
    now=$(date +%s)
    rec=$(jq -c --arg a "$access" --arg rt "${refresh:-$rt}" --argjson now "$now" --argjson e "$exp" \
      '.accessToken = $a | .refreshToken = $rt | .accessExpires = ($now + $e) | .refreshedAt = $now' <<<"$rec")
    _tool_ledger_save "$id" "$rec" && { echo ok; return 0; }
    echo failed; return 0
  fi
  if [[ "$err" == invalid_grant ]]; then
    _tool_ledger_signout "$id" "$rec"; echo signin; return 0
  fi
  echo failed
}

# The refresh token is dead: agents lose the env, the file says sign in again.
_tool_ledger_signout() {
  local id="$1" rec="$2"
  _tool_rewrite "${TOOL_LEDGER_ENV[$id]}" ""
  jq '.needsSignin = true | .refreshToken = "" | del(.accessToken)' <<<"$rec" | _ledger_write "$(_tool_ledger_file "$id")"
}

# `tool rm quickbooks|xero`: disconnect 5dive at the vendor (DIVE-10700), then
# sign every agent out and forget the tokens. The revoke is best effort: a dead
# token, a blip or an old API still removes everything here, and says only
# "signed out". The ledger lock keeps the refresh cron from rotating the refresh
# token under it.
_tool_ledger_rm() {
  local id="$1" f rec="" revoked=false
  require_root tool rm
  f=$(_tool_ledger_file "$id")
  if [[ -s "$f" ]]; then
    { exec 8>"$TOOL_LEDGER_LOCK" && flock -w 30 8; } 2>/dev/null
    rec=$(cat "$f" 2>/dev/null)
    case "$(_tool_ledger_revoke "$id" "$rec")" in revoked|gone) revoked=true ;; esac
  fi
  [[ -f "$TOOLS_ENV_FILE" ]] && _tool_rewrite "${TOOL_LEDGER_ENV[$id]}" ""
  rm -f "$f"
  exec 8>&-
  _tool_ledger_cron_sync
  local msg="${TOOL_LEDGER_NAME[$id]} signed out"
  [[ "$revoked" == true ]] && msg="${TOOL_LEDGER_NAME[$id]} disconnected and signed out"
  ok "$msg" '{tool: $t, connected: false, revoked: $r}' --arg t "$id" --argjson r "$revoked"
}

# Tell the vendor 5dive no longer holds this connection. Prints revoked, gone
# (the vendor already lists no such connection), none (a signed-out file has no
# refresh token left to revoke with) or failed; it never fails.
#   QuickBooks: Intuit's revoke needs the client secret, so the API does it
#     (POST /server/tool-oauth/quickbooks/revoke {refresh_token}).
#   Xero: a fresh access token from the refresh token (the saved one may have run
#     out), then DELETE /connections/<id> for this organisation. Xero's app has a
#     cap on connected organisations, and only this frees the slot.
_tool_ledger_revoke() {
  local id="$1" rec="$2" rt bf tok="" trc=0 access tenant cid
  local FIVE_LEDGER_HTTP_TIMEOUT="${FIVE_LEDGER_REVOKE_TIMEOUT:-8}"
  rt=$(jq -r '.refreshToken // empty' <<<"$rec" 2>/dev/null)
  [[ -n "$rt" ]] || { echo none; return 0; }
  _ledger_dirs
  if [[ "$id" == quickbooks ]]; then
    tok=$(_box_token) || trc=$?
    (( trc == 0 )) || { echo failed; return 0; }
    bf=$(printf '%s' "$rt" | jq -Rsc '{refresh_token: .}' | _ledger_tmp) || { echo failed; return 0; }
    _ledger_req POST "$(_box_api_base)/server/tool-oauth/quickbooks/revoke" "$bf" \
      "Authorization: Bearer $tok" "Content-Type: application/json"
    rm -f "$bf"
    [[ "$_LEDGER_CODE" == 200 ]] && echo revoked || echo failed
    return 0
  fi
  tenant=$(jq -r '.tenantId // empty' <<<"$rec" 2>/dev/null)
  bf=$( { printf 'grant_type=refresh_token&refresh_token='; printf '%s' "$rt" | _ledger_uri
          printf '&client_id='; jq -r '.clientId // ""' <<<"$rec" | tr -d '\n' | _ledger_uri; } | _ledger_tmp) \
    || { echo failed; return 0; }
  _ledger_req POST "$TOOL_XERO_TOKEN_URL" "$bf" "Content-Type: application/x-www-form-urlencoded"
  rm -f "$bf"
  access=$(jq -r '.access_token // empty' <<<"$_LEDGER_BODY" 2>/dev/null)
  [[ "$_LEDGER_CODE" == 200 && -n "$access" ]] || { echo failed; return 0; }
  _ledger_req GET "$TOOL_XERO_CONNECTIONS_URL" "" "Authorization: Bearer $access" "Accept: application/json"
  [[ "$_LEDGER_CODE" == 200 ]] || { echo failed; return 0; }
  cid=$(jq -r --arg t "$tenant" 'if type == "array" then (map(select(.tenantId == $t)) | .[0].id // empty) else empty end' \
        <<<"$_LEDGER_BODY" 2>/dev/null)
  [[ -n "$cid" ]] || { echo gone; return 0; }
  [[ "$cid" =~ ^[0-9a-fA-F-]{8,64}$ ]] || { echo failed; return 0; }
  _ledger_req DELETE "$TOOL_XERO_CONNECTIONS_URL/$cid" "" "Authorization: Bearer $access"
  case "$_LEDGER_CODE" in 200|204) echo revoked ;; 404) echo gone ;; *) echo failed ;; esac
}

# `tool ls` rows, appended to the JSON array in $1. Files only, no network.
_tool_ledger_ls_rows() {
  local out="$1" id f c account needs
  for id in "${TOOL_LEDGER_IDS[@]}"; do
    f=$(_tool_ledger_file "$id"); c=false; account=""; needs=false
    if [[ -r "$f" && -s "$f" ]]; then
      needs=$(jq -r '.needsSignin // false' "$f" 2>/dev/null || echo false)
      [[ "$needs" == false ]] && c=true
      account=$(jq -r '.account // ""' "$f" 2>/dev/null)
    elif [[ -e "$f" ]]; then
      c=null   # a seat that cannot read the file cannot tell
    fi
    out=$(jq -c --arg id "$id" --arg env "${TOOL_LEDGER_ENV[$id]}" --argjson c "$c" --arg a "$account" \
      --argjson n "$needs" \
      '. + [{id: $id, kind: "signin", env: ($env | split(" ")), connected: $c, account: $a}
            + (if $n then {needs_signin: true} else {} end)]' <<<"$out")
  done
  printf '%s' "$out"
}
