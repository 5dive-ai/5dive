# -------- the box's identity to the 5dive API (DIVE-5168, DIVE-9324) --------
#
# Every box->API caller that authenticates as the BOX (bug reports, the a2a
# vouch) reads the same key the same way (_box_token). These three lived in cmd_partner.sh
# until `5dive partner hire` moved to the hosted plugin (DIVE-9324); the
# callers stayed in core, so the reads did too.

# Where the box identity lives. FIVE_CONNECTORD_ENV is the harness seam; nothing
# on a box sets it.
_box_connectord_env() { printf '%s' "${FIVE_CONNECTORD_ENV:-/etc/5dive/connectord.env}"; }

# The API this box talks to: /etc/5dive/api-base wins (DIVE-7558, header.sh),
# then FIVE_API_BASE, then production.
_box_api_base() { five_api_base; }

# _box_env_get <file> <NAME> — NAME's value from an env file, quotes stripped.
#   rc 0  value printed
#   rc 1  the file exists and this seat cannot read it (sandboxed seat)
#   rc 2  no file / no such line / empty value
_box_env_get() {
  local f="$1" k="$2" t=""
  if [[ -e "$f" && ! -r "$f" ]]; then return 1; fi
  [[ -r "$f" ]] || return 2
  t=$(sed -n "s/^${k}=//p" "$f" 2>/dev/null | head -n 1) || t=""
  t="${t%$'\r'}"; t="${t#\"}"; t="${t%\"}"; t="${t#\'}"; t="${t%\'}"
  [[ -n "$t" ]] || return 2
  printf '%s' "$t"
}

# DIVE-11001: the box's key for calling the API is its own file, box-api.env
# (BOX_API_TOKEN, a hash of the dashboard key, written by the 5dive-api
# installer, update and shelld since DIVE-10972). It sits next to
# connectord.env, so a harness that moves one moves both. FIVE_BOX_API_ENV
# overrides it; nothing on a box sets that.
_box_api_env_for() {
  local c="$1" d="."
  [[ "$c" == */* ]] && d="${c%/*}"
  printf '%s' "${FIVE_BOX_API_ENV:-${d:-/}/box-api.env}"
}

# _box_api_key_for <connectord env file> — the key a box->API call presents.
# box-api.env's BOX_API_TOKEN when that file is there; the CONNECTORD_TOKEN line
# of <connectord env file> only while it is not (a box that has not run an
# update since DIVE-10972). An unreadable box-api.env is rc 1, never a reason to
# reach for the dashboard key instead. Same rc as _box_env_get.
_box_api_key_for() {
  local rc=0
  _box_env_get "$(_box_api_env_for "$1")" BOX_API_TOKEN && return 0 || rc=$?
  [[ $rc -eq 1 ]] && return 1
  _box_env_get "$1" CONNECTORD_TOKEN
}

# _box_key_readable <connectord env file> — can this seat read the key it would
# present to the API (_box_api_key_for)? DIVE-11015: connectord.env is closed to
# admin seats once box-api.env holds a key, so "can I read connectord.env" no
# longer answers "do I need root for this call". Use this instead of [[ -r ]].
_box_key_readable() {
  local rc=0
  _box_api_key_for "$1" >/dev/null 2>&1 || rc=$?
  (( rc != 1 ))
}

# _box_token — the box's key for the API on stdout (DIVE-11001: box-api.env's
# BOX_API_TOKEN, else the CONNECTORD_TOKEN line, see _box_api_key_for). An
# inherited BOX_API_TOKEN or CONNECTORD_TOKEN (the harness seam) wins.
#   rc 0  token printed
#   rc 1  the file exists and this seat cannot read it (sandboxed seat)
#   rc 2  no file / no token line (not a managed 5dive box)
_box_token() {
  if [[ -n "${BOX_API_TOKEN:-}" ]]; then printf '%s' "$BOX_API_TOKEN"; return 0; fi
  if [[ -n "${CONNECTORD_TOKEN:-}" ]]; then printf '%s' "$CONNECTORD_TOKEN"; return 0; fi
  _box_api_key_for "$(_box_connectord_env)"
}
