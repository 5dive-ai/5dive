# ── DIVE-10442: `5dive calls` — the call minutes a plan includes ───────────────
#
# Some plans include phone calls on 5dive's own phone account (Market
# Publishers' all-in plan: 30 minutes a week). The API serves them on the box
# identity (DIVE-10269, 5dive-api src/routes/supplier-calls.ts):
#   GET  /server/calls/allowance   included, ready, minutes left, the reset
#   POST /server/calls             place one call: the call's words only
#   GET  /server/calls/<id>        that call's status, summary and transcript
# The phone key stays on the API; the box never holds it. This verb is the
# phone-assistant skill's way in when the box has no phone key of its own.
#
#   5dive calls allowance [--json]
#   5dive calls place [--json]       the call as one JSON object on stdin:
#                                    {to, owner_name, goal, opening_line, facts?, language?}
#   5dive calls status <id> [--json]
#
# A standard seat cannot read the box identity (DIVE-5690), so it re-runs this
# verb as root through its exact-path grant (`5dive calls *`, render_standard_sudoers).
# The wildcard is safe for the DIVE-5690 reason: one API call to a fixed URL, the
# id is digits only, the body is rebuilt from six named string fields by jq, and
# nothing is written on the box. sudo resets the environment, so the caller
# cannot redirect the API base.
#
# Every definitive answer is ok:true with data.status:
#   allowance  ready | not_included | not_ready, with limit/used/left minutes and resets_at
#   place      placed (data.id, max_seconds) | bad_call (data.why) | not_included |
#              week_used_up (data.resets_at) | not_ready | failed
#   status     data.call_status, ended_reason, summary, transcript, seconds; or not_found
#   any        unavailable (no box identity: a self-hosted box) | error (no answer)

_CALLS_FIELDS='["to","owner_name","goal","opening_line","facts","language"]'

_calls_answer() { # <status> <prose> [extra jq object, merged into data]
  local extra="${3:-}"
  [[ -n "$extra" ]] || extra='{}'
  if (( ${JSON_MODE:-0} )); then
    ok "$2" '({status:$s} + $x)' --arg s "$1" --argjson x "$extra"
  else
    printf '%s\n' "$2"
  fi
}

# _calls_call <METHOD> <path> [json body] — one box-authed call; CALLS_CODE
# (empty: no answer) and CALLS_BODY. The bearer goes in on stdin (DIVE-5168).
_calls_call() {
  local out
  local -a data=()
  [[ -n "${3:-}" ]] && data=(-H 'content-type: application/json' --data-binary "$3")
  out=$(printf 'header = "authorization: Bearer %s"\n' "$CALLS_TOKEN" \
    | curl -sS --max-time 30 -K - -X "$1" "${data[@]}" -w '\n%{http_code}' "$(_box_api_base)$2" 2>/dev/null) || out=""
  CALLS_CODE="${out##*$'\n'}"; CALLS_BODY="${out%$'\n'*}"
  [[ "$CALLS_CODE" =~ ^[0-9]{3}$ ]] || { CALLS_CODE=""; CALLS_BODY=""; }
  jq -e 'type == "object"' >/dev/null 2>&1 <<<"$CALLS_BODY" || CALLS_BODY='{}'
}

_calls_usage() {
  printf '%s\n' \
    "usage: 5dive calls allowance [--json]" \
    "       5dive calls place [--json]        < {\"to\":\"+E164\",\"owner_name\":..,\"goal\":..,\"opening_line\":..,\"facts\":..,\"language\":..}" \
    "       5dive calls status <id> [--json]" \
    "" \
    "  Phone calls a plan includes, placed on 5dive's phone account (no phone key on" \
    "  this box). allowance says whether this account has them and the minutes left" \
    "  this week; place makes one call; status reads it until it has ended."
}

cmd_calls() {
  local op="" id="" a
  local -a pass=()
  for a in "$@"; do
    case "$a" in
      --json) JSON_MODE=1 ;;
      -h|--help) _calls_usage; return 0 ;;
      -*) fail "$E_USAGE" "unknown flag: ${a:0:40}" ;;
      *)
        if [[ -z "$op" ]]; then op="$a"
        elif [[ "$op" == status && -z "$id" ]]; then id="$a"
        else fail "$E_USAGE" "$(_calls_usage | head -3 | tr '\n' ' ')"
        fi ;;
    esac
  done
  case "$op" in
    allowance|place) [[ -z "$id" ]] || fail "$E_USAGE" "5dive calls $op takes no id" ;;
    status) [[ "$id" =~ ^[0-9]{1,12}$ ]] || fail "$E_VALIDATION" "5dive calls status <id>: the id is the number 5dive calls place printed" ;;
    "") _calls_usage; return 0 ;;
    *) fail "$E_USAGE" "unknown: 5dive calls ${op:0:20} (allowance, place or status <id>)" ;;
  esac
  pass=("$op"); [[ -n "$id" ]] && pass+=("$id")

  # The call's words are read BEFORE any re-run as root, then handed over on
  # stdin again, so a seat and an admin read the same body the same way.
  local body=""
  if [[ "$op" == place ]]; then
    [[ ! -t 0 ]] || fail "$E_USAGE" "5dive calls place reads the call as one JSON object on stdin"
    body=$(head -c 16384)
    body=$(jq -c --argjson f "$_CALLS_FIELDS" '
      if type != "object" then error("not an object") else . end
      | with_entries(select(.key as $k | $f | index($k)))
      | with_entries(select(.value | type == "string"))' <<<"$body" 2>/dev/null) \
      || fail "$E_VALIDATION" "5dive calls place: stdin must be one JSON object with to, owner_name, goal, opening_line (facts and language optional)"
  fi

  local trc=0
  CALLS_TOKEN=$(_box_token) || trc=$?
  if (( trc == 1 )); then
    # A here-string, not a pipe: exec in a pipeline would replace a subshell and
    # fall through to the refusal below. Only reached when this seat holds no grant.
    box_identity_elevate calls "${pass[@]}" <<<"$body"
    fail "$E_PERMISSION" "this seat cannot read the box identity and holds no grant for 5dive calls; ask your lead to run it"
  fi
  if (( trc != 0 )); then
    _calls_answer unavailable "this box has no 5dive account, so it has no included call minutes: calls need a phone key of the owner's own (phone-assistant skill)"
    return 0
  fi

  case "$op" in
    allowance) _calls_allowance ;;
    place)     _calls_place "$body" ;;
    status)    _calls_status "$id" ;;
  esac
}

_calls_allowance() {
  _calls_call GET /server/calls/allowance
  if [[ "$CALLS_CODE" != 200 ]]; then
    _calls_answer error "5dive could not be asked about call minutes (HTTP ${CALLS_CODE:-none}); try again later" \
      "$(jq -nc --arg c "$CALLS_CODE" '{http:$c}')"
    return 0
  fi
  local inc rdy left lim rst st prose
  inc=$(jq -r '.included == true' <<<"$CALLS_BODY")
  rdy=$(jq -r '.ready == true' <<<"$CALLS_BODY")
  left=$(jq -r '.left_minutes // 0' <<<"$CALLS_BODY")
  lim=$(jq -r '.limit_minutes // 0' <<<"$CALLS_BODY")
  rst=$(jq -r '.resets_at // ""' <<<"$CALLS_BODY")
  if [[ "$inc" != true ]]; then
    st=not_included; prose="this account's plan does not include call minutes"
  elif [[ "$rdy" != true ]]; then
    st=not_ready; prose="calls are included in the plan but not available yet"
  else
    st=ready; prose="${left} of ${lim} call minutes left this week (resets ${rst})"
  fi
  _calls_answer "$st" "$prose" "$(jq -c '{included:(.included == true), ready:(.ready == true),
      limit_minutes, used_minutes, left_minutes, left_seconds, resets_at}' <<<"$CALLS_BODY")"
}

_calls_place() {
  _calls_call POST /server/calls "$1"
  local err; err=$(jq -r '.error // empty' <<<"$CALLS_BODY")
  case "$CALLS_CODE" in
    200)
      _calls_answer placed "call $(jq -r '.id' <<<"$CALLS_BODY") placed; read it with 5dive calls status $(jq -r '.id' <<<"$CALLS_BODY")" \
        "$(jq -c '{id, max_seconds, left_seconds, resets_at}' <<<"$CALLS_BODY")" ;;
    400) _calls_answer bad_call "the call was refused: $(jq -r '.why // "bad request"' <<<"$CALLS_BODY")" \
           "$(jq -c '{why}' <<<"$CALLS_BODY")" ;;
    402) _calls_answer week_used_up "this week's call minutes are used up; they reset $(jq -r '.resets_at // "on Monday"' <<<"$CALLS_BODY")" \
           "$(jq -c '{resets_at}' <<<"$CALLS_BODY")" ;;
    403) _calls_answer not_included "this account's plan does not include call minutes" ;;
    503) _calls_answer not_ready "calls are included in the plan but not available yet" ;;
    502) _calls_answer failed "the phone platform refused the call; no minutes were taken" ;;
    *)   _calls_answer error "5dive did not answer the call request (HTTP ${CALLS_CODE:-none}${err:+, $err}); it may or may not have been placed: check 5dive calls allowance before trying again" \
           "$(jq -nc --arg c "$CALLS_CODE" '{http:$c}')" ;;
  esac
}

_calls_status() {
  _calls_call GET "/server/calls/$1"
  case "$CALLS_CODE" in
    200)
      _calls_answer read "call $1: $(jq -r '.status // "unknown"' <<<"$CALLS_BODY")" \
        "$(jq -c '{id, call_status:.status, ended_reason, summary, transcript, seconds}' <<<"$CALLS_BODY")" ;;
    404) _calls_answer not_found "no call $1 from this box" ;;
    503) _calls_answer not_ready "calls are not available right now" ;;
    *)   _calls_answer error "could not read call $1 (HTTP ${CALLS_CODE:-none}); try again in a minute" \
           "$(jq -nc --arg c "$CALLS_CODE" '{http:$c}')" ;;
  esac
}
