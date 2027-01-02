# ---------------------------------------------------------------------------
# DIVE-6878: encrypted 5dive web chat on a self-hosted (chat-only) server, the
# root side. DIVE-7502: and on a 5dive server, where the API runs `enable -`
# over the exec rail with the secret on stdin and runs `devices sync` after a
# device publishes (no link reporter there); the box token is the same
# connectord.env either way, and a standard seat sends sealed replies through
# `_dashboard_relay event-e2e/status-e2e`. Protocol v1 and the seat's contract: the dashboard plugin's
# docs/chat-e2e.md (DIVE-6876); the key directory is 5dive-api's (DIVE-6877).
#
#   5dive _chat_e2e                 the seat's rail: open / seal / seal-file, one
#                                   JSON request on stdin (exact-path NOPASSWD,
#                                   no args). The seat never reads the box key or
#                                   the device list.
#   5dive chat e2e enable <secret>  make the box key and keep the pairing secret
#                                   the browser put in the link line ("-" reads it
#                                   from stdin, which is how the link script
#                                   passes it). The secret is never printed,
#                                   logged, audited or sent: it lives only in
#                                   pair.secret (root 0600) until a device pairs.
#   5dive chat e2e status
#   5dive chat devices [ls|approve <code>|revoke <code|device>|sync]
#
# WHEN IT TURNS ON. The key material waits in <dir>.pairing/ and the box key is
# NOT published at enable: the API makes a chat encrypted-only the moment a box
# key is live, and the plugin starts sealing the moment <dir> exists, and both
# need a device to seal to. So the first device that pairs (its key carries an
# HMAC under the secret: `sync`, which the link's reporter runs every minute) or
# is approved by its code here flips all three at once: the box key and its
# proof go up, <dir>.pairing/ becomes <dir>/, the device is approved, and the
# secret is deleted.
#
# Crypto is WebCrypto on bun (openssl's CLI has no AES-GCM): the two files below
# are staged root-owned into $(_chat_e2e_lib) and run as root. The envelope is a
# byte-identical copy of the plugin's e2e.ts (sha256 pinned in
# tests/chat_e2e_unit.sh). The device list a reader trusts is roster.json here;
# the API's approved_at is a mirror, and a device the API drops (the owner
# revoked it in the app) is dropped here too, which can only remove a reader.
# ---------------------------------------------------------------------------

_chat_e2e_live()    { local d="${FIVEDIVE_CHAT_E2E_DIR:-/etc/5dive/chat-e2e}"; printf '%s' "${d%/}"; }
_chat_e2e_pairing() { printf '%s.pairing' "$(_chat_e2e_live)"; }
_chat_e2e_lib()     { local d="${FIVEDIVE_CHAT_E2E_LIB:-/usr/local/lib/5dive/chat-e2e}"; printf '%s' "${d%/}"; }

# DIVE-7440: the key dirs are 0700, their PARENT (/etc/5dive) is not. Every seat
# stats <live> to know whether to seal (the dashboard plugin's isE2E) and reads
# /etc/5dive/chat-only, so a parent at 0700 makes encryption invisible to the
# agent: it delivers envelopes raw and its plaintext replies bounce with 409.
# 0.111.0's enable did exactly that (`install -d -m 0700 parent dir` sets BOTH).
_chat_e2e_mkparent() {
  local parent; parent=$(dirname -- "$(_chat_e2e_live)")
  [[ -d "$parent" ]] || install -d -m 0755 -- "$parent"
}
# Undo that on a box it hit: only the exact signature (parent 0700 AND a key dir
# under it), so a parent someone locked down on purpose is left alone. Prints
# one line when it changed something; never fails the caller.
_chat_e2e_heal_parent() {
  local live parent mode
  live=$(_chat_e2e_live); parent=$(dirname -- "$live")
  [[ -d "$live" || -d "$live.pairing" ]] || return 0
  mode=$(stat -c '%a' -- "$parent" 2>/dev/null) || return 0
  [[ "$mode" == 700 ]] || return 0
  chmod 0755 -- "$parent" 2>/dev/null || return 0
  echo "Repaired $parent (was 0700, now 0755): agents can see that chat is encrypted again."
}

# The dir that holds the keys: the live one, else the one waiting for its first
# device, else nothing.
_chat_e2e_keydir() {
  local live; live=$(_chat_e2e_live)
  if [[ -d "$live" && ! -L "$live" ]]; then printf '%s' "$live"
  elif [[ -d "$live.pairing" && ! -L "$live.pairing" ]]; then printf '%s' "$live.pairing"
  fi
}

_chat_e2e_bun() {
  local c
  if [[ -n "${FIVEDIVE_CHAT_E2E_BUN:-}" ]]; then printf '%s' "$FIVEDIVE_CHAT_E2E_BUN"; return 0; fi
  for c in /usr/local/bin/bun /home/claude/.bun/bin/bun "$(command -v bun 2>/dev/null)"; do
    [[ -n "$c" && -x "$c" ]] && { printf '%s' "$c"; return 0; }
  done
  fail "$E_NOT_INSTALLED" "encrypted chat runs on bun, and this server has none (the 5dive install puts it at /usr/local/bin/bun)."
}

# Stage the three files root-owned (a seat must not be able to swap what root runs)
# and rewrite them only when they changed.
_chat_e2e_stage() {
  local lib f tmp
  lib=$(_chat_e2e_lib)
  [[ -L "$lib" ]] && fail "$E_PERMISSION" "chat-e2e: $lib is a symlink."
  install -d -m 0755 -- "$lib" 2>/dev/null || fail "$E_GENERIC" "chat-e2e: cannot create $lib."
  [[ -O "$lib" ]] || fail "$E_PERMISSION" "chat-e2e: $lib is not owned by $(id -un)."
  for f in chat-e2e-envelope.ts chat-e2e-mlkem.js chat-e2e.ts; do
    tmp=$(mktemp -p "$lib" ".stage.XXXXXX") || fail "$E_GENERIC" "chat-e2e: cannot write in $lib."
    case "$f" in
      chat-e2e.ts) _chat_e2e_root_ts >"$tmp" ;;
      chat-e2e-mlkem.js) _chat_e2e_mlkem_js >"$tmp" ;;
      *) _chat_e2e_envelope_ts >"$tmp" ;;
    esac
    if cmp -s -- "$tmp" "$lib/$f" && [[ -O "$lib/$f" && ! -L "$lib/$f" ]]; then rm -f -- "$tmp"
    else { chmod 0644 -- "$tmp" && mv -fT -- "$tmp" "$lib/$f"; } || fail "$E_GENERIC" "chat-e2e: cannot install $lib/$f."; fi
  done
  return 0
}

# _chat_e2e_run <call|admin> <dir> [side-file [agent]] — the request on stdin,
# the answer on stdout. DIVE-7520: every run holds one root lock, so a device-
# list change (read, check the revision, write) is atomic across seats.
_chat_e2e_run() {
  local bun lock; bun=$(_chat_e2e_bun)
  _chat_e2e_stage
  lock="$(_chat_e2e_lib)/.lock"
  ( umask 077
    exec 9>>"$lock" || exit 1
    flock -x -w 60 9 || { echo "chat-e2e: another key step is still running" >&2; exit 1; }
    "$bun" "$(_chat_e2e_lib)/chat-e2e.ts" "$@" )
}

# _chat_e2e_admin <dir> <json> — one admin request; fails with bun's reason.
_chat_e2e_admin() {
  local dir="$1" req="$2" out err rc=0
  err=$(mktemp) || fail "$E_GENERIC" "chat-e2e: cannot create a temp file."
  out=$(printf '%s' "$req" | _chat_e2e_run admin "$dir" 2>"$err") || rc=$?
  if (( rc != 0 )); then
    local why; why=$(head -c 300 -- "$err"); rm -f -- "$err"
    fail "$E_VALIDATION" "chat-e2e: ${why:-the key step failed (rc=$rc)}"
  fi
  rm -f -- "$err"
  printf '%s' "$out"
}

# _chat_e2e_api <method> <path> [json] — one call to the key directory as this
# box (the token on curl's stdin, never argv: _dash_relay_call). Prints
# "<status>\n<body>".
_chat_e2e_api() {
  local tok
  tok=$(_dash_relay_token)
  [[ -n "$tok" ]] || fail "$E_AUTH_REQUIRED" "this server is not linked to 5dive.app (no $(_sp_connectord_env)). Link it from 5dive.app first."
  _dash_relay_call "$1" "$(_dash_relay_api_base)/server/chat-e2e$2" "${3:-}" "$tok"
}
_chat_e2e_status_of() { printf '%s' "${1%%$'\n'*}"; }
_chat_e2e_body_of()   { [[ "$1" == *$'\n'* ]] && printf '%s' "${1#*$'\n'}"; return 0; }

# The device list the API holds (pending ones included), or fail.
_chat_e2e_api_devices() {
  local ans; ans=$(_chat_e2e_api GET /box/devices) || exit $?
  [[ "$(_chat_e2e_status_of "$ans")" == 200 ]] \
    || fail "$E_GENERIC" "5dive.app did not give the device list (HTTP $(_chat_e2e_status_of "$ans"))."
  _chat_e2e_body_of "$ans" | jq -ce '.devices | arrays' 2>/dev/null \
    || fail "$E_GENERIC" "5dive.app sent a device list this CLI cannot read."
}

# Post the device list, sealed, to every agent that has 5dive.app chat on, in its
# own chat ("dashboard"): that is where an app reads it. DIVE-7520: a list that
# did not get out is not forgotten. announced.json holds the last revision every
# chat took; `devices sync` (every minute) and every seat call post again while
# the list is newer than that, so a lost revoke is retried until it lands.
_chat_e2e_announce() {
  local dir="$1" off="${2:-}" agents ans env a n=0 want=0 rev
  agents=$(registry_read | jq -r '.agents // {} | to_entries[] | select((.value.channels // "") | split(",") | index("dashboard")) | .key' 2>/dev/null | head -n 50) || agents=""
  ans=$(_chat_e2e_admin "$dir" "{\"op\":\"announce\",\"convs\":[\"dashboard\"]${off:+,\"off\":true}}") || return 0
  rev=$(jq -r '.n // empty' <<<"$ans")
  env=$(jq -c '.posts[0].env // empty' <<<"$ans") || return 0
  [[ -n "$env" && "$rev" =~ ^[0-9]+$ ]] || return 0
  while IFS= read -r a; do
    [[ "$a" =~ ^[a-z0-9][a-z0-9-]{0,63}$ ]] || continue
    want=$((want + 1))
    local body res; body=$(jq -nc --arg a "$a" --arg b "$env" '{agent:$a, body:$b, metadata:{chat_id:"dashboard", e2e:{v:1}}}')
    res=$(_dash_relay_call POST "$(_dash_relay_api_base)/server/messages/event" "$body" "$(_dash_relay_token)" 2>/dev/null) || continue
    [[ "${res%%$'\n'*}" =~ ^2[0-9][0-9]$ ]] && n=$((n + 1))
  done <<<"$agents"
  if [[ -z "$off" ]] && (( n == want )); then _chat_e2e_admin "$dir" "{\"op\":\"announced\",\"n\":$rev}" >/dev/null 2>&1 || true; fi
  return 0
}

# DIVE-7520: post the list again when the last one did not reach every chat.
# Read straight from root's files (no bun run on the hot path of every call).
_chat_e2e_announce_due() {
  local dir="$1" have sent
  have=$(jq -r '.n // 0' -- "$dir/roster.json" 2>/dev/null) || have=0
  sent=$(jq -r '.n // 0' -- "$dir/announced.json" 2>/dev/null) || sent=0
  [[ "$have" =~ ^[0-9]+$ && "$sent" =~ ^[0-9]+$ ]] || return 0
  (( have > sent )) && _chat_e2e_announce "$dir"
  [[ "$(jq -r '.queue | length' -- "$dir/mirror.json" 2>/dev/null)" =~ ^[1-9] ]] && _chat_e2e_mirror_flush "$dir"
  return 0
}

# DIVE-7520: the API's copy of an approval or revoke a device made, queued by
# root (mirror.json) and sent until the API takes it.
_chat_e2e_mirror_flush() {
  local dir="$1" q item t d ans code
  q=$(_chat_e2e_admin "$dir" '{"op":"mirror"}' 2>/dev/null) || return 0
  while IFS= read -r item; do
    [[ -n "$item" ]] || continue
    t=$(jq -r '.t // empty' <<<"$item"); d=$(jq -r '.device // empty' <<<"$item")
    [[ "$t" =~ ^(approve|revoke)$ && "$d" =~ ^[A-Za-z0-9_-]{8,64}$ ]] || continue
    ans=$(_chat_e2e_api POST "/box/devices/${d}/${t}" 2>/dev/null) || continue
    code=$(_chat_e2e_status_of "$ans")
    if [[ "$code" == 200 || ( "$t" == revoke && "$code" == 404 ) ]]; then
      _chat_e2e_admin "$dir" "$(jq -nc --argjson i "$item" '{op:"mirrored", item:$i}')" >/dev/null 2>&1 || true
    fi
  done < <(jq -c '.queue[]?' <<<"$q")
  return 0
}

# Turn it on: publish the box key with its proof, make the pairing dir the live
# one, forget the secret. Only from <dir>.pairing/ with a device on the roster.
_chat_e2e_activate() {
  local dir="$1" live key ans
  live=$(_chat_e2e_live)
  key=$(_chat_e2e_admin "$dir" '{"op":"key"}')
  [[ "$(jq -r '.proof // empty' <<<"$key")" != "" ]] \
    || fail "$E_VALIDATION" "the box key has no pairing proof yet: run the link line from 5dive.app (or sudo 5dive chat e2e enable) first."
  ans=$(_chat_e2e_api PUT /box/key "$(jq -c '{pub, proof}' <<<"$key")") || exit $?
  [[ "$(_chat_e2e_status_of "$ans")" == 200 ]] \
    || fail "$E_GENERIC" "5dive.app did not take the box key (HTTP $(_chat_e2e_status_of "$ans")); nothing was turned on."
  if [[ "$dir" != "$live" ]]; then
    mv -T -- "$dir" "$live" || fail "$E_GENERIC" "could not move $dir to $live."
    chmod 0700 -- "$live"
  fi
  rm -f -- "$live/pair.secret"
  printf '%s' "$live"
}

# DIVE-12304: after `disable`, tell 5dive.app which key went off. Until it knows,
# it goes on refusing plain messages and the app goes on sealing to agents that
# can no longer read: the owner saw a silent team. 0 when nothing is owed or it
# was told; 1 to try again (`heal` at every update, `devices sync`, `disable`).
# The key is named, so a late retry never takes off a newer one.
_chat_e2e_tell_off() {
  local live d dir="" pub ans
  live=$(_chat_e2e_live)
  [[ -f "$live.off" && ! -L "$live.off" && ! -e "$live.off.told" && ! -d "$live" ]] || return 0
  # The names end in a UTC stamp, so the last one is the key that went off last.
  for d in "$live".disabled-*; do [[ -f "$d/box.jwk" && ! -L "$d" ]] && dir="$d"; done
  [[ -n "$dir" ]] || return 0   # only ever pairing: 5dive.app never had a key
  [[ -n "$(_dash_relay_token)" ]] || return 1
  # In a subshell: both calls end the script on a failure, and this one is retried.
  pub=$( (_chat_e2e_admin "$dir" '{"op":"key"}') 2>/dev/null | jq -r '.pub // empty' 2>/dev/null) || return 1
  [[ -n "$pub" ]] || return 1
  ans=$( (_chat_e2e_api POST /box/off "$(jq -nc --arg p "$pub" '{pub:$p}')") 2>/dev/null) || return 1
  [[ "$(_chat_e2e_status_of "$ans")" == 200 ]] || return 1
  ( umask 022; : >"$live.off.told" ) 2>/dev/null || true
  return 0
}

# _chat_e2e_approve <dir> <device> <pub> — add one device and say so everywhere.
# Prints the dir the keys are in afterwards.
_chat_e2e_approve() {
  local dir="$1" device="$2" pub="$3" ans
  _chat_e2e_admin "$dir" "$(jq -nc --arg d "$device" --arg p "$pub" '{op:"set", add:{device:$d, pub:$p}}')" >/dev/null
  [[ "$dir" == "$(_chat_e2e_live)" ]] || dir=$(_chat_e2e_activate "$dir")
  rm -f -- "$dir/pair.secret"
  ans=$(_chat_e2e_api POST "/box/devices/${device}/approve") || exit $?
  [[ "$(_chat_e2e_status_of "$ans")" == 200 ]] \
    || echo "warning: 5dive.app did not record the approval (HTTP $(_chat_e2e_status_of "$ans")); this server trusts the device anyway." >&2
  _chat_e2e_announce "$dir"
  printf '%s' "$dir"
}

# Normalised device code: the 20 characters of fingerprint(), no dashes.
_chat_e2e_code() { local c="${1^^}"; printf '%s' "${c//[^A-Z0-9]/}"; }

# Every device the API lists, with its code and whether this server trusts it.
_chat_e2e_table() {
  local dir="$1" api roster fps
  api=$(_chat_e2e_api_devices)
  roster=$(_chat_e2e_admin "$dir" '{"op":"roster"}')
  fps=$(_chat_e2e_admin "$dir" "$(jq -c '{op:"fp", pubs:[.[].pub]}' <<<"$api")")
  jq -c --argjson r "$roster" --argjson f "$fps" '
    ($r.devices | map({key:.id, value:.pub}) | from_entries) as $ok
    | map({device, pub, code: ($f.fps[.pub] // "?"), createdAt,
           state: (if $ok[.device] == .pub then "approved" elif $ok[.device] then "other-key" else "waiting" end)})' <<<"$api"
}

cmd_chat() {
  local sub="${1:-}"; shift || true
  case "$sub" in
    e2e) _chat_cmd_e2e "$@" ;;
    devices|device) _chat_cmd_devices "$@" ;;
    ""|-h|--help|help)
      cat <<'USAGE'
5dive chat — encrypted chat in 5dive.app on this server

  sudo 5dive chat e2e enable <secret>    pair this server (5dive.app runs it for you)
  sudo 5dive chat e2e status
  sudo 5dive chat devices                list the browsers and phones, with their codes
  sudo 5dive chat devices approve <code> let a new browser or phone read the chat
  sudo 5dive chat devices revoke <code>  stop one
  sudo 5dive chat e2e disable            turn encrypted chat off (only here, at the server)
USAGE
      ;;
    *) fail "$E_USAGE" "chat: unknown subcommand '$sub' (e2e, devices)." ;;
  esac
}

_chat_cmd_e2e() {
  local sub="${1:-status}"; shift || true
  _gate_is_root || fail "$E_PERMISSION" "chat e2e needs root: sudo 5dive chat e2e $sub"
  _chat_e2e_heal_parent >&2
  case "$sub" in
    # self-update's call: the repair above, and a switch-off 5dive.app never heard of.
    heal) _chat_e2e_tell_off || true; return 0 ;;
    enable)
      (( $# == 1 )) || fail "$E_USAGE" "usage: sudo 5dive chat e2e enable <secret>   (copy the line from 5dive.app)"
      local secret="$1" dir live key
      [[ "$secret" == - ]] && { IFS= read -r secret || true; }
      [[ "$secret" =~ ^[A-Za-z0-9_-]{43}$ ]] \
        || fail "$E_VALIDATION" "that is not the pairing code from 5dive.app. Copy the whole line again."
      [[ -n "$(_dash_relay_token)" ]] \
        || fail "$E_AUTH_REQUIRED" "this server is not connected to 5dive.app yet (no $(_sp_connectord_env)). Turn encrypted chat on from 5dive.app."
      live=$(_chat_e2e_live)
      _chat_e2e_tell_off || true   # the old key leaves first, if it is still owed
      rm -f -- "$live.off" "$live.off.told"   # DIVE-7520: turning it on again lifts the owner's off mark
      dir=$(_chat_e2e_keydir)
      if [[ -z "$dir" ]]; then
        dir="$live.pairing"
        # The parent keeps its own mode (DIVE-7440); only the key dir is 0700.
        { _chat_e2e_mkparent && install -d -m 0700 -- "$dir"; } || fail "$E_GENERIC" "cannot create $dir."
      fi
      # printf is a builtin: the secret goes into the file without being any
      # process's argument.
      ( umask 077; printf '%s\n' "$secret" >"$dir/pair.secret" ) || fail "$E_GENERIC" "cannot write $dir/pair.secret."
      secret=""
      _chat_e2e_admin "$dir" '{"op":"keygen"}' >/dev/null
      key=$(_chat_e2e_admin "$dir" '{"op":"proof"}')
      if [[ "$dir" == "$live" ]]; then
        # Already on (a new pairing after every browser lost its key): the new
        # proof goes up now, so the new browser can check this server's key.
        local ans; ans=$(_chat_e2e_api PUT /box/key "$(jq -c '{pub, proof}' <<<"$key")") || exit $?
        [[ "$(_chat_e2e_status_of "$ans")" == 200 ]] \
          || fail "$E_GENERIC" "5dive.app did not take the box key (HTTP $(_chat_e2e_status_of "$ans"))."
      fi
      _chat_cmd_devices sync >/dev/null 2>&1 || true
      if [[ -d "$live" ]]; then
        echo "Encrypted chat is on. Server key: $(_chat_e2e_admin "$live" '{"op":"key"}' | jq -r .fp)"
      else
        echo "Encrypted chat is ready: it turns on when the browser that asked for it pairs, within a minute. Keep 5dive.app open there."
      fi ;;
    status)
      local dir; dir=$(_chat_e2e_keydir)
      if [[ -z "$dir" ]]; then echo "Encrypted chat: off."
      elif [[ "$dir" == "$(_chat_e2e_live)" ]]; then
        echo "Encrypted chat: on, $(_chat_e2e_admin "$dir" '{"op":"roster"}' | jq -r '.devices | length') device(s). Server key: $(_chat_e2e_admin "$dir" '{"op":"key"}' | jq -r .fp)"
      else echo "Encrypted chat: waiting for the first browser to pair."
      fi ;;
    disable)
      # DIVE-7520: the one way encrypted chat turns off once it was on. Every
      # seat pins it on and reads a missing key dir as a fault, never as off,
      # unless <dir>.off exists: root-owned, so only the owner at this server
      # (never a seat, never the API) can say "off". The keys are kept aside.
      local live; live=$(_chat_e2e_live)
      if [[ ! -d "$live" && ! -d "$live.pairing" ]]; then
        echo "Encrypted chat is already off."
        _chat_e2e_tell_off || echo "5dive.app did not take it yet, so the app still shows the lock. Run this again in a minute."
        return 0
      fi
      rm -f -- "$live.off.told"
      # Every device hears it from the box key first: an app believes no other "off".
      [[ -f "$live/box.jwk" ]] && { _chat_e2e_announce "$live" off >/dev/null 2>&1 || true; }
      ( umask 022; printf 'turned off at %s by sudo 5dive chat e2e disable\n' "$(date -u +%FT%TZ)" >"$live.off" ) \
        || fail "$E_GENERIC" "cannot write $live.off."
      local d
      for d in "$live" "$live.pairing"; do
        [[ -d "$d" ]] && { mv -T -- "$d" "$d.disabled-$(date -u +%Y%m%d%H%M%S)" || fail "$E_GENERIC" "could not move $d aside."; }
      done
      echo "Encrypted chat is off on this server. The agents stop sealing now. To turn it on again, pair a browser from 5dive.app."
      _chat_e2e_tell_off || echo "5dive.app did not take it yet, so the app still shows the lock. Run this again in a minute." ;;
    *) fail "$E_USAGE" "chat e2e: unknown subcommand '$sub' (enable, status, disable)." ;;
  esac
}

_chat_cmd_devices() {
  local sub="${1:-ls}"; shift || true
  _gate_is_root || fail "$E_PERMISSION" "chat devices needs root: sudo 5dive chat devices $sub"
  _chat_e2e_heal_parent >&2   # `sync` runs every minute: a hit box heals within one
  local dir; dir=$(_chat_e2e_keydir)
  [[ "$sub" == sync ]] && { _chat_e2e_tell_off || true; }
  [[ -n "$dir" ]] || fail "$E_NOT_FOUND" "encrypted chat is off on this server. Turn it on from 5dive.app."
  case "$sub" in
    ls|list)
      local rows; rows=$(_chat_e2e_table "$dir")
      if (( JSON_MODE )); then jq -c '{ok:true, data:{devices:.}}' <<<"$rows"; return 0; fi
      [[ "$(jq 'length' <<<"$rows")" != 0 ]] || { echo "No browser or phone has asked yet."; return 0; }
      jq -r '.[] | "\(.code)  \(if .state == "approved" then "approved" else "waiting " end)  \(.device)  \(.createdAt[:10])"' <<<"$rows"
      # DIVE-7595: an `if`, never a trailing `cond && echo`: with every device
      # approved (the normal state) that list returned 1 and the backstop
      # reported a bug after a correct listing. `|| true` would hide a jq error.
      if jq -e 'any(.[]; .state != "approved")' <<<"$rows" >/dev/null; then
        echo "Approve one with: sudo 5dive chat devices approve <code>"
      fi ;;
    approve)
      (( $# == 1 )) || fail "$E_USAGE" "usage: sudo 5dive chat devices approve <code>   (the code the new browser or phone shows)"
      local want rows hit
      want=$(_chat_e2e_code "$1")
      [[ ${#want} == 20 ]] || fail "$E_VALIDATION" "a device code is 20 letters and digits (XXXX-XXXX-XXXX-XXXX-XXXX)."
      rows=$(_chat_e2e_table "$dir")
      hit=$(jq -c --arg w "$want" '[.[] | select((.code | gsub("-"; "")) == $w)]' <<<"$rows")
      [[ "$(jq length <<<"$hit")" == 1 ]] || fail "$E_NOT_FOUND" "no browser or phone shows that code. List them: sudo 5dive chat devices"
      [[ "$(jq -r '.[0].state' <<<"$hit")" != approved ]] || { echo "Already approved."; return 0; }
      _chat_e2e_approve "$dir" "$(jq -r '.[0].device' <<<"$hit")" "$(jq -r '.[0].pub' <<<"$hit")" >/dev/null
      echo "Approved. It reads new messages from now on." ;;
    revoke|rm)
      (( $# == 1 )) || fail "$E_USAGE" "usage: sudo 5dive chat devices revoke <code>"
      local want roster device ans
      want=$(_chat_e2e_code "$1")
      roster=$(_chat_e2e_admin "$dir" '{"op":"roster"}')
      device=$(jq -r --arg w "$want" --arg raw "$1" '[.devices[] | select((.fp | gsub("-"; "")) == $w or .id == $raw) | .id][0] // empty' <<<"$roster")
      [[ -n "$device" ]] || fail "$E_NOT_FOUND" "no approved browser or phone matches that. List them: sudo 5dive chat devices"
      _chat_e2e_admin "$dir" "$(jq -nc --arg d "$device" '{op:"set", remove:$d}')" >/dev/null
      ans=$(_chat_e2e_api POST "/box/devices/${device}/revoke") || exit $?
      [[ "$(_chat_e2e_status_of "$ans")" =~ ^(200|404)$ ]] \
        || echo "warning: 5dive.app did not record the revoke (HTTP $(_chat_e2e_status_of "$ans")); this server no longer seals to it anyway." >&2
      _chat_e2e_announce "$dir"
      echo "Revoked. It reads nothing new from now on."
      [[ "$(_chat_e2e_admin "$dir" '{"op":"roster"}' | jq '.devices | length')" != 0 ]] \
        || echo "No device is left: replies will not send until you approve one." ;;
    sync)
      # Every minute from the link's reporter. Pair the first device whose key
      # carries the secret's proof; drop a device the API dropped; mirror
      # approvals the API lost.
      local api roster paired d pub changed=0 just=""
      api=$(_chat_e2e_api_devices)
      roster=$(_chat_e2e_admin "$dir" '{"op":"roster"}')
      if [[ -f "$dir/pair.secret" ]]; then
        paired=$(_chat_e2e_admin "$dir" "$(jq -c --argjson r "$roster" \
          '{op:"paired", devices:[.[] | select(.proof != null) | select(.device as $d | $r.devices | all(.id != $d))]}' <<<"$api")")
        d=$(jq -r '.ok[0] // empty' <<<"$paired")
        if [[ -n "$d" ]]; then
          pub=$(jq -r --arg d "$d" '.[] | select(.device == $d) | .pub' <<<"$api")
          dir=$(_chat_e2e_approve "$dir" "$d" "$pub")
          just=$d
          echo "Paired $d."
          roster=$(_chat_e2e_admin "$dir" '{"op":"roster"}')
        fi
      fi
      for d in $(jq -r --argjson a "$api" '.devices[] | select(.id as $i | $a | all(.device != $i)) | .id' <<<"$roster"); do
        _chat_e2e_admin "$dir" "$(jq -nc --arg d "$d" '{op:"set", remove:$d}')" >/dev/null && changed=1
        echo "Dropped $d (revoked in 5dive.app)."
      done
      for d in $(jq -r --argjson r "$roster" '.[] | select(.approvedAt == null) | select(.device as $i | $r.devices | any(.id == $i and .pub != null)) | .device' <<<"$api"); do
        [[ "$d" == "$just" ]] && continue
        _chat_e2e_api POST "/box/devices/${d}/approve" >/dev/null || true
      done
      if (( changed )); then _chat_e2e_announce "$dir"; else _chat_e2e_announce_due "$dir"; fi
      return 0 ;;
    *) fail "$E_USAGE" "chat devices: unknown subcommand '$sub' (ls, approve, revoke, sync)." ;;
  esac
}

# The seat's rail. Reached ONLY through the exact-path NOPASSWD grant (or by root).
cmd_chat_e2e_root() {
  _gate_is_root || fail "$E_PERMISSION" "_chat_e2e is a privileged internal primitive (reachable only through the exact-path NOPASSWD grant)."
  [[ $# -eq 0 ]] || fail "$E_USAGE" "_chat_e2e takes no arguments (the request is read from stdin)."
  local ruid="${SUDO_UID:-}" agent=""
  if [[ -n "$ruid" ]]; then
    # DIVE-7520: the caller's agent is kept, and root opens and seals only for
    # it: a message for another agent does not open, a file opens only for the
    # agent that opened its message, and every sealed reply names its agent.
    [[ "$ruid" =~ ^[0-9]+$ && "$ruid" != 0 ]] && agent=$(_gate_uid_to_agent "$ruid")
    [[ "$agent" =~ ^[a-z0-9][a-z0-9-]{0,63}$ ]] \
      || fail "$E_AUTH_REQUIRED" "_chat_e2e caller uid ${ruid} is not an agent seat."
  fi
  # DIVE-7440: a seat calls this when it cannot see the key dir; put the parent
  # back on the way, so the next look needs no call.
  _chat_e2e_heal_parent >/dev/null 2>&1 || true
  local live; live=$(_chat_e2e_live)
  [[ -d "$live" && ! -L "$live" && -f "$live/box.jwk" ]] \
    || fail "$E_NOT_FOUND" "encrypted chat is not on on this server."
  local side out rc=0 applied
  side=$(mktemp) || fail "$E_GENERIC" "_chat_e2e: cannot create a temp file."
  # A file envelope is ~4/3 of the 20 MB cap; past 32 MB is not a request.
  out=$(head -c 33554432 | _chat_e2e_run call "$live" "$side" "${agent:--}") || rc=$?
  if (( rc != 0 )); then rm -f -- "$side"; exit "$E_VALIDATION"; fi
  applied=$(cat -- "$side" 2>/dev/null); rm -f -- "$side"
  printf '%s' "$out"
  # An approved device changed the list (root queued the API's copy in
  # mirror.json), or an earlier list never got out: send what is owed. The
  # seat already has its answer; this never fails its call.
  if [[ -n "$applied" ]]; then _chat_e2e_announce "$live" >/dev/null 2>&1 || true; _chat_e2e_mirror_flush "$live" >/dev/null 2>&1 || true
  else _chat_e2e_announce_due "$live" >/dev/null 2>&1 || true; fi
  return 0
}

_chat_e2e_root_ts() {
  cat <<'CHAT_E2E_TS'
// DIVE-6878: the root side of encrypted 5dive web chat (protocol v1 and v2: the
// envelope file beside this one, a byte-identical copy of the dashboard
// plugin's e2e.ts; contract: that plugin's docs/chat-e2e.md). Staged and run
// by the 5dive CLI as root, never by a seat:
//
//   bun chat-e2e.ts call  <dir> <side-file>   the `_chat_e2e` verb: open, seal, seal-file
//   bun chat-e2e.ts admin <dir>               box key, pairing, device list (the
//                                             `chat` verbs; root's own callers only)
//
// One JSON request on stdin, one JSON answer on stdout; a refusal exits 2 with
// the reason on stderr. <dir> holds box.jwk (the box key), box.proof (its
// pairing proof), roster.json (the approved devices, the one list a reader
// trusts) and, until the first device pairs, pair.secret. Every file is 0600.
// The pairing secret is only ever read from pair.secret: it is never on a
// command line, never in a request, never in an answer.
//
// DIVE-10188 (protocol v2): box.kem holds the box's ML-KEM-768 seed (made the
// first time it is needed, so a box from before v2 gets one by itself), and
// roster.json's `kem` the ML-KEM public key each device sent in a sealed `sync`.
// The sealed roster carries them all (`kem` per device, `boxKem`), so a sender
// takes ML-KEM keys only from the box, never from the API. Sealing is v2 once
// every recipient has one; opening takes v1 and v2.

import { existsSync, readFileSync, renameSync, unlinkSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'
import * as E from './chat-e2e-envelope.ts'
import { ml_kem768 } from './chat-e2e-mlkem.js'

const KEM = ml_kem768 as unknown as E.Kem

const P256 = { name: 'ECDH', namedCurve: 'P-256' } as const
// The box's id in every envelope and in the pairing proofs (`box|box|<pub>`).
export const BOX = 'box'
const DEVICE_RE = /^[A-Za-z0-9_-]{8,64}$/
const CONV_RE = /^[A-Za-z0-9][A-Za-z0-9:_.@-]{0,127}$/
const MAX_DEVICES = 20
const dec = new TextDecoder()

// DIVE-7520: `owners` are the devices that may change the list. A device paired
// with the link's secret, or approved here at the server by its code, is one; a
// device another device let in is not. A list from before owners existed makes
// every device on it one (nothing it could do before is taken away).
export type Roster = { n: number; devices: Record<string, string>; owners?: string[]; kem?: Record<string, string> }
// What root has applied (`applied.json`): every device-list command by its id
// (sender + message id) with the revision it made. Kept apart from any seat's
// replay record and never expires with it: the revision check refuses an old
// command forever, this record answers a retry of the latest one.
const APPLIED_MAX = 5000
const OPENED_MAX = 5000

class Refusal extends Error {}
const refuse = (why: string): never => { throw new Refusal(why) }

function writeSecret(path: string, data: string) {
  const tmp = `${path}.${process.pid}.tmp`
  writeFileSync(tmp, data, { mode: 0o600 })
  renameSync(tmp, path)
}

const isDevice = (s: unknown): s is string => typeof s === 'string' && DEVICE_RE.test(s) && s !== BOX
async function checkPub(raw: unknown): Promise<string> {
  if (typeof raw !== 'string' || !/^[A-Za-z0-9_-]{80,100}$/.test(raw)) refuse('not a P-256 public key')
  const b = E.unb64u(raw as string)
  if (b.length !== 65 || b[0] !== 4) refuse('not a P-256 public key')
  try { await E.importPublic(raw as string) } catch { refuse('not a P-256 public key') }
  return raw as string
}

export function makeBox(dir: string) {
  const f = (name: string) => join(dir, name)
  const roster = (): Roster => {
    const r: Roster = existsSync(f('roster.json')) ? JSON.parse(readFileSync(f('roster.json'), 'utf8')) : { n: 0, devices: {} }
    if (!Array.isArray(r.owners)) r.owners = Object.keys(r.devices)
    return r
  }
  const saveRoster = (r: Roster) => writeSecret(f('roster.json'), JSON.stringify(r))
  const readJson = <T,>(name: string, dflt: T): T => { try { return JSON.parse(readFileSync(f(name), 'utf8')) as T } catch { return dflt } }
  const keepLast = (o: Record<string, unknown>, max: number) => Object.fromEntries(Object.entries(o).slice(-max))
  const queueMirror = (t: string, device: string) => {
    const q = readJson<{ queue: { t: string; device: string }[] }>('mirror.json', { queue: [] })
    q.queue = q.queue.filter(x => x.device !== device).concat([{ t, device }]).slice(-50)
    writeSecret(f('mirror.json'), JSON.stringify(q))
  }
  const jwk = () => JSON.parse(readFileSync(f('box.jwk'), 'utf8')) as JsonWebKey
  const priv = () => crypto.subtle.importKey('jwk', jwk(), P256, false, ['deriveBits'])
  const pub = () => {
    const j = jwk()
    const raw = new Uint8Array(65)
    raw[0] = 4; raw.set(E.unb64u(j.x!), 1); raw.set(E.unb64u(j.y!), 33)
    return E.b64u(raw)
  }
  // DIVE-10188: the box's ML-KEM key, from its seed; made (0600) the first time.
  let kemCache: E.KemKey | undefined
  const boxKem = (): E.KemKey => {
    if (kemCache) return kemCache
    let seed = existsSync(f('box.kem')) ? E.unb64u(readFileSync(f('box.kem'), 'utf8').trim()) : null
    if (!seed || seed.length !== E.KEM_SEED_BYTES) {
      seed = E.newKemSeed()
      writeSecret(f('box.kem'), E.b64u(seed))
    }
    return (kemCache = E.kemKey(KEM, seed))
  }
  const secret = () => existsSync(f('pair.secret')) ? readFileSync(f('pair.secret'), 'utf8').trim() : ''
  const recipients = async () => {
    const r = roster()
    const list = Object.entries(r.devices)
    if (list.length === 0) refuse('no device is approved yet')
    return Promise.all(list.map(async ([id, raw]) => {
      const k = E.kemPublic(r.kem?.[id])
      return { id, pub: await E.importPublic(raw), ...(k ? { kem: k } : {}) }
    }))
  }
  const sealOut = async (conv: string, m: string, plaintext: Uint8Array | string) =>
    E.seal({ senderId: BOX, senderPriv: await priv(), recipients: await recipients(), conv, msgId: m, dir: 'out', plaintext, kem: KEM })
  const rosterBody = (r: Roster) => JSON.stringify({
    t: 'roster', n: r.n,
    devices: Object.entries(r.devices).map(([id, p]) => ({ id, pub: p, ...(r.owners!.includes(id) ? { owner: true } : {}), ...(r.kem?.[id] ? { kem: r.kem[id] } : {}) })),
    boxKem: E.b64u(boxKem().publicKey),
  })
  /** DIVE-10188: a device's ML-KEM key from its own sealed sync; the new list when it changed, else null. */
  const takeKem = (r: Roster, device: string, raw: unknown): Roster | null => {
    const k = E.kemPublic(raw)
    if (!k || !r.devices[device] || r.kem?.[device] === raw) return null
    try { KEM.encapsulate(k) } catch { return null } // FIPS 203's input check: not a usable key
    r.kem = { ...r.kem, [device]: raw as string }
    r.n++
    saveRoster(r)
    return r
  }

  /** Apply one device-list change; null when it changes nothing. `owner`: the added device may change the list too. */
  async function change(add: { device: unknown; pub: unknown } | null, remove: unknown, owner = true): Promise<Roster | null> {
    const r = roster()
    if (add) {
      if (!isDevice(add.device)) refuse('bad device id')
      const p = await checkPub(add.pub)
      const cur = r.devices[add.device as string]
      if (cur === p) return null
      // An approval never replaces a key: that would let one device swap another's.
      if (cur) refuse(`device ${add.device} is approved with another key: revoke it first`)
      if (Object.keys(r.devices).length >= MAX_DEVICES) refuse(`at most ${MAX_DEVICES} devices`)
      r.devices[add.device as string] = p
      if (owner && !r.owners!.includes(add.device as string)) r.owners!.push(add.device as string)
    } else {
      if (!isDevice(remove)) refuse('bad device id')
      if (!r.devices[remove as string]) return null
      delete r.devices[remove as string]
      if (r.kem) delete r.kem[remove as string]
      r.owners = r.owners!.filter(x => x !== remove)
    }
    r.n++
    saveRoster(r)
    return r
  }

  // --- the seat's verb: open, seal, seal-file ------------------------------
  /** One device-list command from a device: owner only, against the exact revision, applied at most once. */
  async function command(inner: any, env: E.Envelope, conv: string, side: string): Promise<Record<string, unknown>> {
    const id = `${env.h.s}\u0000${env.h.m}`
    const applied = readJson<Record<string, number>>('applied.json', {})
    let now = roster()
    const answer = (r: Roster) => sealOut(conv, `roster-${r.n}`, rosterBody(r)).then(roster => ({ sender: env.h.s, m: env.h.m, roster }))
    // "Send me the current list": any device on it may ask. DIVE-10188: its
    // ML-KEM key rides along; a new one is a new list, sent to every device.
    if (inner.t === 'sync') {
      const r = takeKem(now, env.h.s, inner.kem)
      if (r) writeSecret(side, JSON.stringify({ t: 'kem', device: env.h.s }))
      return answer(r ?? now)
    }
    if (id in applied) {
      // A retry of the command that made this list (its post was lost): the
      // list again. Anything older is a replay and is refused.
      if (applied[id] === now.n) return answer(now)
      refuse(`command ${env.h.m} was already applied`)
    }
    if (!now.owners!.includes(env.h.s)) refuse(`device ${env.h.s} may not change the device list (only an owner device may)`)
    if (!Number.isInteger(inner.rev) || inner.rev !== now.n) refuse(`the device list changed (it is at ${now.n}, the command was made at ${inner.rev}): open the chat again`)
    const r = inner.t === 'approve'
      ? await change({ device: inner.device, pub: inner.pub }, null, false)
      : await change(null, inner.device)
    if (r) {
      now = r
      queueMirror(inner.t, inner.device)
      // What the CLI needs to send the new list on; the seat never sees it.
      writeSecret(side, JSON.stringify({ t: inner.t, device: inner.device }))
    }
    applied[id] = now.n
    writeSecret(f('applied.json'), JSON.stringify(keepLast(applied, APPLIED_MAX)))
    return answer(now)
  }

  async function call(req: any, side: string, agent = ''): Promise<Record<string, unknown>> {
    // DIVE-7440: a seat that cannot see the key dir asks root whether it is on.
    if (req?.op === 'state') return { on: true }
    const conv = String(req?.conv ?? '')
    if (!CONV_RE.test(conv)) refuse('bad conversation id')
    if (req.op === 'open') {
      const env = req.env as E.Envelope
      if (!env?.h || typeof env.h.m !== 'string' || typeof env.h.s !== 'string') refuse('not an envelope')
      const isFile = req.kind === 'file'
      if (req.kind !== 'file' && req.kind !== 'msg') refuse('kind is msg or file')
      if (isFile !== env.h.m.includes('#')) refuse(`a ${isFile ? 'file' : 'message'} id must ${isFile ? '' : 'not '}carry #`)
      const raw = roster().devices[env.h.s]
      if (!raw || env.h.s === BOX) refuse(`sender ${env.h.s} is not an approved device`)
      let pt: Uint8Array
      try {
        pt = await E.open({ env, myId: BOX, myPriv: await priv(), senderPub: await E.importPublic(raw), expect: { conv, dir: 'in' }, myKem: env.h.v === E.VERSION_PQ ? boxKem() : undefined })
      } catch (err) { return refuse(`does not open: ${(err as Error).message}`) }
      const opened = readJson<Record<string, string>>('opened.json', {})
      if (!isFile) {
        let inner: any = null
        try { inner = JSON.parse(dec.decode(pt)) } catch {}
        if (inner?.t === 'approve' || inner?.t === 'revoke' || inner?.t === 'sync') return command(inner, env, conv, side)
        if (agent) {
          // DIVE-7520: a message names the agents it is for, inside the seal.
          if (!Array.isArray(inner?.to) || !inner.to.includes(agent)) refuse(`this message is not for ${agent}`)
          opened[`${env.h.s}\u0000${env.h.m}`] = agent
          writeSecret(f('opened.json'), JSON.stringify(keepLast(opened, OPENED_MAX)))
        }
      } else if (agent) {
        const parent = env.h.m.slice(0, env.h.m.indexOf('#'))
        if (opened[`${env.h.s}\u0000${parent}`] !== agent) refuse(`this file is not in a message ${agent} opened`)
      }
      return { sender: env.h.s, m: env.h.m, pt: E.b64u(pt) }
    }
    if (req.op === 'seal') {
      const m = String(req.m ?? '')
      if (!/^[A-Za-z0-9][A-Za-z0-9:_.@-]{0,127}$/.test(m) || m.startsWith('roster-') || m.startsWith('off-')) refuse('a seat may not use that message id')
      // Root writes the type: a seat can never make a body read as a device list.
      let inner: Record<string, unknown>
      if (req.status) inner = { t: 'status', label: String(req.status.label ?? '').slice(0, 200) }
      else {
        const msg = req.msg ?? {}
        inner = { t: 'msg', text: String(msg.text ?? '') }
        if (Array.isArray(msg.files)) inner.files = msg.files.slice(0, 10).map((x: any) => ({ path: String(x?.path ?? ''), name: String(x?.name ?? ''), size: Number(x?.size ?? 0) }))
        if (msg.question && typeof msg.question === 'object') inner.question = { id: String(msg.question.id ?? ''), options: Array.isArray(msg.question.options) ? msg.question.options.slice(0, 10) : [] }
        // DIVE-9861: the browser's Connect link, sealed with its ask, so an encrypted
        // chat draws the button and the one-time link never crosses the API in the clear.
        // An https URL and a short label, or nothing: the app re-checks both (chatLink).
        if (msg.link && typeof msg.link === 'object' && typeof msg.link.url === 'string' && typeof msg.link.label === 'string'
            && msg.link.url.length <= 2000 && /^https:\/\/[^\s/?#]+\/\S*$/.test(msg.link.url) && msg.link.label.trim() && msg.link.label.length <= 60)
          inner.link = { url: msg.link.url, label: msg.link.label.trim() }
      }
      // DIVE-7520: root names the agent that sealed it; a seat cannot pose as another.
      if (agent) inner.agent = agent
      return { env: await sealOut(conv, m, JSON.stringify(inner)) }
    }
    if (req.op === 'seal-file') {
      const m = String(req.m ?? '')
      if (!/^[A-Za-z0-9][A-Za-z0-9:_.@-]{0,127}#f\d{1,2}$/.test(m)) refuse('a file id must end in #f<n>')
      return { env: await sealOut(conv, m, E.unb64u(String(req.data ?? ''))) }
    }
    return refuse(`unknown op ${req?.op}`)
  }

  // --- root's own: box key, pairing, device list -----------------------------
  async function admin(req: any): Promise<Record<string, unknown>> {
    switch (req?.op) {
      case 'keygen': {
        let created = false
        if (!existsSync(f('box.jwk'))) {
          const kp = await E.newIdentity(true)
          writeSecret(f('box.jwk'), JSON.stringify(await crypto.subtle.exportKey('jwk', kp.privateKey)))
          created = true
        }
        if (!existsSync(f('roster.json'))) saveRoster({ n: 0, devices: {} })
        const p = pub()
        return { pub: p, fp: await E.fingerprint(p), created }
      }
      case 'proof': {
        // The box key's proof under the secret in pair.secret, kept in box.proof.
        const s = secret()
        if (!/^[A-Za-z0-9_-]{43}$/.test(s)) refuse('no pairing secret')
        const p = pub()
        const proof = await E.pairProof(s, 'box', BOX, p)
        writeSecret(f('box.proof'), proof)
        return { pub: p, proof }
      }
      case 'key': {
        const p = pub()
        return { pub: p, proof: existsSync(f('box.proof')) ? readFileSync(f('box.proof'), 'utf8').trim() : null, fp: await E.fingerprint(p) }
      }
      case 'paired': {
        // Which of these devices carry a proof made with the pairing secret.
        const s = secret()
        const ok: string[] = []
        if (/^[A-Za-z0-9_-]{43}$/.test(s)) {
          for (const d of Array.isArray(req.devices) ? req.devices : []) {
            if (!isDevice(d?.device) || typeof d?.pub !== 'string' || typeof d?.proof !== 'string') continue
            try { if (await E.pairVerify(s, 'device', BOX, d.pub, d.proof)) ok.push(d.device) } catch {}
          }
        }
        return { ok }
      }
      case 'fp': {
        const out: Record<string, string> = {}
        for (const p of Array.isArray(req.pubs) ? req.pubs : []) {
          try { out[p] = await E.fingerprint(await checkPub(p)) } catch {}
        }
        return { fps: out }
      }
      case 'roster': {
        const r = roster()
        return { n: r.n, devices: await Promise.all(Object.entries(r.devices).map(async ([id, p]) => ({ id, pub: p, fp: await E.fingerprint(p), owner: r.owners!.includes(id) }))) }
      }
      case 'set': {
        // Root's own: paired with the secret or approved here by its code, so an owner.
        const r = req.add ? await change(req.add, null, true) : await change(null, req.remove)
        return { changed: r !== null, n: (r ?? roster()).n }
      }
      case 'announced': {
        if (!Number.isInteger(req.n)) refuse('bad revision')
        const cur = readJson<{ n: number }>('announced.json', { n: 0 })
        if (req.n > cur.n) writeSecret(f('announced.json'), JSON.stringify({ n: req.n }))
        return { ok: true }
      }
      case 'mirror':
        return readJson<{ queue: unknown[] }>('mirror.json', { queue: [] })
      case 'mirrored': {
        const q = readJson<{ queue: { t: string; device: string }[] }>('mirror.json', { queue: [] })
        q.queue = q.queue.filter(x => !(x.t === req.item?.t && x.device === req.item?.device))
        writeSecret(f('mirror.json'), JSON.stringify(q))
        return { ok: true }
      }
      case 'announce': {
        // The device list, sealed to every device on it, for each conversation.
        // DIVE-7520: `off` instead tells every device, under the box key, that
        // the owner turned encryption off here (the one "off" an app believes).
        const r = roster()
        const posts: { conv: string; m: string; env: E.Envelope }[] = []
        const id = req.off ? `off-${r.n}` : `roster-${r.n}`
        const body = req.off ? JSON.stringify({ t: 'off', n: r.n }) : rosterBody(r)
        for (const conv of Array.isArray(req.convs) ? req.convs : []) {
          if (typeof conv !== 'string' || !CONV_RE.test(conv)) continue
          posts.push({ conv, m: id, env: await sealOut(conv, id, body) })
        }
        return { n: r.n, posts }
      }
      case 'forget-secret':
        if (existsSync(f('pair.secret'))) unlinkSync(f('pair.secret'))
        return { ok: true }
    }
    return refuse(`unknown op ${req?.op}`)
  }
  return { call, admin, roster }
}

if (import.meta.main) {
  const [mode, dir, side, agent] = process.argv.slice(2)
  try {
    if (!dir || (mode !== 'call' && mode !== 'admin') || (mode === 'call' && !side)) refuse('usage: chat-e2e.ts call <dir> <side-file> | admin <dir>')
    const raw = await new Response(Bun.stdin.stream()).text()
    let req: unknown
    try { req = JSON.parse(raw) } catch { refuse('the request is not JSON') }
    const box = makeBox(dir)
    const ans = mode === 'call' ? await box.call(req, side, agent && agent !== '-' ? agent : '') : await box.admin(req)
    process.stdout.write(JSON.stringify(ans))
  } catch (err) {
    process.stderr.write(`${err instanceof Error ? err.message : String(err)}\n`)
    process.exit(2)
  }
}
CHAT_E2E_TS
}

# A byte-identical copy of 5dive-plugins plugins/dashboard/e2e.ts (DIVE-6876).
_chat_e2e_envelope_ts() {
  cat <<'CHAT_E2E_ENVELOPE_TS'
// DIVE-6876 (designed on DIVE-6875): the 5dive chat end-to-end envelope, v1,
// and (DIVE-10188) v2, the same envelope with a post-quantum layer in the wrap.
//
// WebCrypto only (browser, Telegram webview, Bun), no import, so the app and
// the box can run byte-identical copies. v2's ML-KEM-768 is handed in by the
// caller (`Kem`: @noble/post-quantum's ml_kem768, pinned where it is loaded),
// because WebCrypto has no ML-KEM.
//
//   identity   ECDH P-256 per party: one for the box, one per browser/phone.
//              P-256, not X25519: older Android webviews lack X25519 in
//              WebCrypto, and the Telegram Mini App runs in one.
//   message    one random content key K, AES-256-GCM over the plaintext,
//              then K wrapped once per recipient under a key derived from
//              ECDH(sender static, recipient static) + HKDF-SHA256.
//   binding    the header (version, sender, conversation, message id,
//              direction, time, salt) is the AAD of the body; the wrap's AAD
//              is the header plus SHA-256 of the body ciphertext, so a
//              recipient who knows K cannot swap the body under the other
//              recipients' wraps.
//   pairing    the secret in the link line keys an HMAC over each side's
//              public key, so the API (which carries the keys) cannot swap one.
//
//   v2         the same, except each wrap key also takes an ML-KEM-768 shared
//              secret encapsulated to the recipient's ML-KEM public key:
//              HKDF(ECDH secret || ML-KEM secret), with the KEM ciphertext and
//              that public key hashed into the info. Someone who records
//              envelopes today and later breaks P-256 still needs ML-KEM. A
//              sender writes v2 only when every recipient has an ML-KEM key
//              (one classic wrap would leave the message as open as v1);
//              readers open v1 and v2, so v1 history stays readable.
//
// Static-static: no forward secrecy in v1 or v2. A stolen box key reads past
// ciphertext the relay kept. That is a named item for the outside review.

const enc = new TextEncoder()
const dec = new TextDecoder()

export const VERSION = 1
export const VERSION_PQ = 2
const INFO_WRAP = '5dive-chat-e2e-v1 wrap'
const INFO_WRAP_PQ = '5dive-chat-e2e-v2 wrap'
// ML-KEM-768 (FIPS 203) sizes: public key, ciphertext, 64-byte keygen seed (d || z).
export const KEM_PUB_BYTES = 1184
export const KEM_CT_BYTES = 1088
export const KEM_SEED_BYTES = 64
const INFO_PAIR = '5dive-chat-e2e-v1 pair'

export type Direction = 'in' | 'out'
export interface Header {
  v: number
  s: string // sender id: 'box' or a device id
  c: string // conversation id
  m: string // message id (client id), the receiver's replay key
  d: Direction
  t: number // sender's clock, ms
  salt: string
}
export interface Envelope {
  h: Header
  iv: string
  ct: string
  // e: v2 only, the ML-KEM ciphertext for that recipient.
  k: Record<string, { iv: string; w: string; e?: string }>
}

/** ML-KEM-768 as @noble/post-quantum's ml_kem768 shapes it; the caller hands in its own pinned copy. */
export interface Kem {
  keygen(seed: Uint8Array): { publicKey: Uint8Array; secretKey: Uint8Array }
  encapsulate(publicKey: Uint8Array): { cipherText: Uint8Array; sharedSecret: Uint8Array }
  decapsulate(cipherText: Uint8Array, secretKey: Uint8Array): Uint8Array
}
/** This party's ML-KEM key: kept as its seed, the secret key derived from it when needed. */
export interface KemKey { kem: Kem; publicKey: Uint8Array; secretKey: Uint8Array }
export function kemKey(kem: Kem, seed: Uint8Array): KemKey {
  if (seed.length !== KEM_SEED_BYTES) throw new Error('an ML-KEM seed is 64 bytes')
  const { publicKey, secretKey } = kem.keygen(seed)
  return { kem, publicKey, secretKey }
}
export const newKemSeed = () => rand(KEM_SEED_BYTES)
/** An ML-KEM-768 public key as text (base64url), or null when it is not one. */
export function kemPublic(raw: unknown): Uint8Array | null {
  if (typeof raw !== 'string' || !/^[A-Za-z0-9_-]{1579}$/.test(raw)) return null
  const b = unb64u(raw)
  return b.length === KEM_PUB_BYTES ? b : null
}

export function b64u(bytes: ArrayBuffer | Uint8Array): string {
  const u = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes)
  let s = ''
  for (const b of u) s += String.fromCharCode(b)
  return btoa(s).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '')
}
export function unb64u(s: string): Uint8Array {
  const p = s.replace(/-/g, '+').replace(/_/g, '/')
  const bin = atob(p + '='.repeat((4 - (p.length % 4)) % 4))
  const out = new Uint8Array(bin.length)
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i)
  return out
}
const rand = (n: number) => crypto.getRandomValues(new Uint8Array(n))

/** Canonical bytes of the header: fixed key order, no whitespace. */
function canon(h: Header): Uint8Array {
  return enc.encode(JSON.stringify([h.v, h.s, h.c, h.m, h.d, h.t, h.salt]))
}

export async function newIdentity(extractable = false): Promise<CryptoKeyPair> {
  return crypto.subtle.generateKey({ name: 'ECDH', namedCurve: 'P-256' }, extractable, ['deriveBits'])
}
export async function exportPublic(pub: CryptoKey): Promise<string> {
  return b64u(await crypto.subtle.exportKey('raw', pub))
}
export async function importPublic(raw: string): Promise<CryptoKey> {
  return crypto.subtle.importKey('raw', unb64u(raw), { name: 'ECDH', namedCurve: 'P-256' }, true, [])
}

/** What a person compares on two screens: 20 base32 chars of SHA-256(pub). */
export async function fingerprint(pubRaw: string): Promise<string> {
  const d = new Uint8Array(await crypto.subtle.digest('SHA-256', unb64u(pubRaw)))
  const A = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789'
  let bits = 0, acc = 0, out = ''
  for (const b of d) {
    acc = (acc << 8) | b; bits += 8
    while (bits >= 5 && out.length < 20) { out += A[(acc >> (bits - 5)) & 31]; bits -= 5 }
    if (out.length >= 20) break
  }
  return out.match(/.{4}/g)!.join('-')
}

/** v2's post-quantum half of one wrap: the ML-KEM secret, its ciphertext, and the recipient's ML-KEM public key. */
interface PqPart { ss: Uint8Array; ct: Uint8Array; pk: Uint8Array }

async function kek(priv: CryptoKey, pub: CryptoKey, salt: Uint8Array, from: string, to: string, header: Header, pq?: PqPart): Promise<CryptoKey> {
  const shared = new Uint8Array(await crypto.subtle.deriveBits({ name: 'ECDH', public: pub }, priv, 256))
  let ikmRaw = shared
  let info = enc.encode(`${INFO_WRAP}|${from}|${to}|${header.c}`)
  if (pq) {
    // Both secrets into one HKDF: the wrap holds while either P-256 or ML-KEM
    // does. The KEM ciphertext and the public key it was made for are bound
    // in the info, so neither can be swapped under a wrap that still opens.
    ikmRaw = new Uint8Array(shared.length + pq.ss.length)
    ikmRaw.set(shared); ikmRaw.set(pq.ss, shared.length)
    const bound = new Uint8Array(pq.pk.length + pq.ct.length)
    bound.set(pq.pk); bound.set(pq.ct, pq.pk.length)
    const label = enc.encode(`${INFO_WRAP_PQ}|${from}|${to}|${header.c}|`)
    const hash = new Uint8Array(await crypto.subtle.digest('SHA-256', bound))
    info = new Uint8Array(label.length + hash.length)
    info.set(label); info.set(hash, label.length)
  }
  const ikm = await crypto.subtle.importKey('raw', ikmRaw, 'HKDF', false, ['deriveKey'])
  if (pq) { ikmRaw.fill(0); shared.fill(0) }
  return crypto.subtle.deriveKey(
    { name: 'HKDF', hash: 'SHA-256', salt, info },
    ikm, { name: 'AES-GCM', length: 256 }, false, ['encrypt', 'decrypt'],
  )
}

function wrapAad(h: Header, ctHash: Uint8Array): Uint8Array {
  const a = canon(h)
  const out = new Uint8Array(a.length + ctHash.length)
  out.set(a); out.set(ctHash, a.length)
  return out
}

export interface SealArgs {
  senderId: string
  senderPriv: CryptoKey
  // kem: the recipient's ML-KEM public key, from the sender's trusted list.
  recipients: { id: string; pub: CryptoKey; kem?: Uint8Array }[]
  /** v2 when given and every recipient has an ML-KEM key; v1 otherwise. */
  kem?: Kem
  conv: string
  msgId: string
  dir: Direction
  plaintext: Uint8Array | string
  now?: number
}

export async function seal(a: SealArgs): Promise<Envelope> {
  if (a.recipients.length === 0) throw new Error('no recipients')
  const pq = !!a.kem && a.recipients.every(r => r.kem?.length === KEM_PUB_BYTES)
  const salt = rand(16)
  const h: Header = { v: pq ? VERSION_PQ : VERSION, s: a.senderId, c: a.conv, m: a.msgId, d: a.dir, t: a.now ?? Date.now(), salt: b64u(salt) }
  const kRaw = rand(32)
  const k = await crypto.subtle.importKey('raw', kRaw, 'AES-GCM', false, ['encrypt'])
  const iv = rand(12)
  const pt = typeof a.plaintext === 'string' ? enc.encode(a.plaintext) : a.plaintext
  const ct = new Uint8Array(await crypto.subtle.encrypt({ name: 'AES-GCM', iv, additionalData: canon(h) }, k, pt))
  const ctHash = new Uint8Array(await crypto.subtle.digest('SHA-256', ct))
  const wraps: Envelope['k'] = {}
  for (const r of a.recipients) {
    if (wraps[r.id]) throw new Error(`duplicate recipient ${r.id}`)
    let part: PqPart | undefined
    if (pq) {
      const { cipherText, sharedSecret } = a.kem!.encapsulate(r.kem!)
      part = { ss: sharedSecret, ct: cipherText, pk: r.kem! }
    }
    const key = await kek(a.senderPriv, r.pub, salt, a.senderId, r.id, h, part)
    const wiv = rand(12)
    const w = await crypto.subtle.encrypt({ name: 'AES-GCM', iv: wiv, additionalData: wrapAad(h, ctHash) }, key, kRaw)
    wraps[r.id] = part ? { iv: b64u(wiv), w: b64u(w), e: b64u(part.ct) } : { iv: b64u(wiv), w: b64u(w) }
    part?.ss.fill(0)
  }
  kRaw.fill(0)
  return { h, iv: b64u(iv), ct: b64u(ct), k: wraps }
}

export interface OpenArgs {
  env: Envelope
  myId: string
  myPriv: CryptoKey
  /** The sender's key from the reader's OWN trusted roster, never from the envelope or the API. */
  senderPub: CryptoKey
  expect: { conv: string; dir: Direction }
  /** This reader's ML-KEM key: needed for a v2 envelope, unused for v1. */
  myKem?: KemKey
}

/** The content key for `a.myId`. Exported for the co-recipient test only; callers use open(). */
export async function unwrap(a: OpenArgs, ct = unb64u(a.env.ct)): Promise<Uint8Array> {
  const { h } = a.env
  const mine = a.env.k[a.myId]
  if (!mine) throw new Error('not a recipient')
  const ctHash = new Uint8Array(await crypto.subtle.digest('SHA-256', ct))
  let part: PqPart | undefined
  if (h.v === VERSION_PQ) {
    // ML-KEM never fails on a bad ciphertext (it answers a different secret),
    // so a tampered or swapped one surfaces as the wrap failing to decrypt.
    if (!a.myKem) throw new Error('no ML-KEM key for a v2 envelope')
    if (typeof mine.e !== 'string') throw new Error('v2 wrap without an ML-KEM ciphertext')
    const kct = unb64u(mine.e)
    if (kct.length !== KEM_CT_BYTES) throw new Error('bad ML-KEM ciphertext')
    part = { ss: a.myKem.kem.decapsulate(kct, a.myKem.secretKey), ct: kct, pk: a.myKem.publicKey }
  }
  const key = await kek(a.myPriv, a.senderPub, unb64u(h.salt), h.s, a.myId, h, part)
  part?.ss.fill(0)
  return new Uint8Array(await crypto.subtle.decrypt({ name: 'AES-GCM', iv: unb64u(mine.iv), additionalData: wrapAad(h, ctHash) }, key, unb64u(mine.w)))
}

/** Throws on anything off: wrong version, conversation, direction, key, or a single flipped bit. */
export async function open(a: OpenArgs): Promise<Uint8Array> {
  const { h } = a.env
  if (h.v !== VERSION && h.v !== VERSION_PQ) throw new Error(`unknown version ${h.v}`)
  if (h.c !== a.expect.conv) throw new Error('conversation mismatch')
  if (h.d !== a.expect.dir) throw new Error('direction mismatch')
  const ct = unb64u(a.env.ct)
  const kRaw = await unwrap(a, ct)
  const k = await crypto.subtle.importKey('raw', kRaw, 'AES-GCM', false, ['decrypt'])
  kRaw.fill(0)
  return new Uint8Array(await crypto.subtle.decrypt({ name: 'AES-GCM', iv: unb64u(a.env.iv), additionalData: canon(h) }, k, ct))
}
export const openText = async (a: OpenArgs) => dec.decode(await open(a))

async function pairKey(secret: string): Promise<CryptoKey> {
  const ikm = await crypto.subtle.importKey('raw', unb64u(secret), 'HKDF', false, ['deriveKey'])
  return crypto.subtle.deriveKey(
    { name: 'HKDF', hash: 'SHA-256', salt: new Uint8Array(32), info: enc.encode(INFO_PAIR) },
    ikm, { name: 'HMAC', hash: 'SHA-256', length: 256 }, false, ['sign', 'verify'],
  )
}
/** 32 random bytes, made in the browser, carried only in the link line the owner pastes on the server. */
export const newPairingSecret = () => b64u(rand(32))
const pairMsg = (role: string, boxId: string, pubRaw: string) => enc.encode(`${role}|${boxId}|${pubRaw}`)
export async function pairProof(secret: string, role: 'box' | 'device', boxId: string, pubRaw: string): Promise<string> {
  return b64u(await crypto.subtle.sign('HMAC', await pairKey(secret), pairMsg(role, boxId, pubRaw)))
}
export async function pairVerify(secret: string, role: 'box' | 'device', boxId: string, pubRaw: string, proof: string): Promise<boolean> {
  return crypto.subtle.verify('HMAC', await pairKey(secret), unb64u(proof), pairMsg(role, boxId, pubRaw))
}
CHAT_E2E_ENVELOPE_TS
}

# DIVE-10188: the ML-KEM-768 the envelope's v2 takes (WebCrypto has none), staged
# beside it as chat-e2e-mlkem.js. Vendored, pinned by sha256 (tests/chat_e2e_unit.sh).
_chat_e2e_mlkem_js() {
  cat <<'CHAT_E2E_MLKEM_JS'
// DIVE-10188: ML-KEM-768 (FIPS 203) for chat e2e v2, vendored because root's
// bun run has no node_modules. This is @noble/post-quantum 0.7.1's ml_kem768
// and the @noble/hashes and @noble/curves 2.4.0 modules it imports, unminified,
// one module per `// node_modules/...` section, so each section diffs against
// the npm tarball. The 5dive app pins the same 0.7.1 (package-lock integrity).
// Rebuild: npm install --save-exact @noble/post-quantum@0.7.1, then
//   echo "export { ml_kem768 } from '@noble/post-quantum/ml-kem.js'" > entry.js
//   bun build entry.js --target=browser    (bun 1.3.11)
// sha256 pinned in tests/chat_e2e_unit.sh; NIST ACVP answers checked there too.
// MIT License (c) 2022-2024 Paul Miller (https://paulmillr.com).
// node_modules/@noble/hashes/_u64.js
var U32_MASK64 = /* @__PURE__ */ (() => BigInt(2 ** 32 - 1))();
var _32n = /* @__PURE__ */ BigInt(32);
function fromBig(n, le = false) {
  if (le)
    return { h: Number(n & U32_MASK64), l: Number(n >> _32n & U32_MASK64) };
  return { h: Number(n >> _32n & U32_MASK64) | 0, l: Number(n & U32_MASK64) | 0 };
}
function split(lst, le = false) {
  const len = lst.length;
  let Ah = new Uint32Array(len);
  let Al = new Uint32Array(len);
  for (let i = 0;i < len; i++) {
    const { h, l } = fromBig(lst[i], le);
    [Ah[i], Al[i]] = [h, l];
  }
  return [Ah, Al];
}

// node_modules/@noble/hashes/utils.js
function isBytes(a) {
  return a instanceof Uint8Array || ArrayBuffer.isView(a) && a.constructor.name === "Uint8Array" && "BYTES_PER_ELEMENT" in a && a.BYTES_PER_ELEMENT === 1;
}
var atitle = (title) => title ? `"${title}" ` : "";
function anumber(n, title = "") {
  if (typeof n !== "number")
    throw new TypeError(atitle(title) + "expected number, got " + typeof n);
  if (!Number.isSafeInteger(n) || n < 0)
    throw new RangeError(atitle(title) + "expected integer >= 0, got " + n);
  return n;
}
function abool(value, title = "") {
  if (typeof value !== "boolean")
    throw new TypeError(atitle(title) + "expected boolean, got type=" + typeof value);
  return value;
}
function abytes(value, length, title = "") {
  if (isBytes(value) && (length === undefined || value.length === length))
    return value;
  if (length !== undefined)
    anumber(length, "length");
  const bytes = isBytes(value);
  const ofLen = length !== undefined ? ` of length ${length}` : "";
  const got = bytes ? `length=${value.length}` : `type=${typeof value}`;
  const message = atitle(title) + "expected Uint8Array" + ofLen + ", got " + got;
  if (!bytes)
    throw new TypeError(message);
  throw new RangeError(message);
}
var aobject = (value, label) => {
  if (value === null || typeof value !== "object" || Array.isArray(value))
    throw new TypeError((label === "object" ? "" : `"${label}" `) + "expected object, got type=" + typeof value);
};
var aopts = (value, label) => {
  aobject(value, label);
  const proto = Object.getPrototypeOf(value);
  if (proto !== Object.prototype && proto !== null)
    throw new TypeError(`"${label}" expected plain object`);
  if (Object.hasOwn(value, "__proto__"))
    throw new TypeError(`"${label}.__proto__" is not allowed`);
};
function aexists(instance, checkFinished = true) {
  if (instance.destroyed)
    throw new Error("hash was destroyed");
  if (checkFinished && instance.finished)
    throw new Error("digest() was already called");
}
function aoutput(out, instance) {
  abytes(out, undefined, "output");
  const min = instance.outputLen;
  if (!(out.length >= min)) {
    throw new RangeError('"output" expected length >= ' + min);
  }
}
function u32(arr) {
  return new Uint32Array(arr.buffer, arr.byteOffset, Math.floor(arr.byteLength / 4));
}
function clean(...arrays) {
  for (let i = 0;i < arrays.length; i++) {
    arrays[i].fill(0);
  }
}
var isLE = /* @__PURE__ */ (() => new Uint8Array(new Uint32Array([287454020]).buffer)[0] === 68)();
function byteSwap(word) {
  return word << 24 & 4278190080 | word << 8 & 16711680 | word >>> 8 & 65280 | word >>> 24 & 255;
}
function byteSwap32(arr) {
  for (let i = 0;i < arr.length; i++) {
    arr[i] = byteSwap(arr[i]);
  }
  return arr;
}
var swap32IfBE = isLE ? (u) => u : byteSwap32;
function checkOpts(defaults, opts, title = "opts") {
  aopts(defaults, "defaults");
  if (opts !== undefined)
    aopts(opts, title);
  const merged = Object.assign(Object.create(null), defaults, opts);
  return merged;
}
function createHasher(hashCons, info = {}) {
  if (typeof hashCons !== "function")
    throw new TypeError('"hashCons" expected function, got type=' + typeof hashCons);
  info = checkOpts({}, info, "info");
  const hashC = (msg, opts) => hashCons(opts).update(msg).digest();
  const tmp = hashCons(undefined);
  hashC.outputLen = tmp.outputLen;
  hashC.blockLen = tmp.blockLen;
  hashC.canXOF = tmp.canXOF;
  hashC.create = (opts) => hashCons(opts);
  Object.assign(hashC, info);
  return Object.freeze(hashC);
}
function randomBytes(bytesLength = 32) {
  anumber(bytesLength, "bytesLength");
  const cr = typeof globalThis === "object" ? globalThis.crypto : null;
  if (typeof cr?.getRandomValues !== "function")
    throw new Error("crypto.getRandomValues must be defined");
  if (bytesLength > 65536)
    throw new RangeError(`"bytesLength" expected <= 65536, got ${bytesLength}`);
  return cr.getRandomValues(new Uint8Array(bytesLength));
}
var oidNist = (suffix) => ({
  oid: Uint8Array.from([6, 9, 96, 134, 72, 1, 101, 3, 4, 2, suffix])
});

// node_modules/@noble/hashes/sha3.js
var _0n = BigInt(0);
var _1n = BigInt(1);
var _2n = BigInt(2);
var _7n = BigInt(7);
var _256n = BigInt(256);
var _0x71n = BigInt(113);
var SHA3_PI = [];
var SHA3_ROTL = [];
var _SHA3_IOTA = [];
for (let round = 0, R = _1n, x = 1, y = 0;round < 24; round++) {
  [x, y] = [y, (2 * x + 3 * y) % 5];
  SHA3_PI.push(2 * (5 * y + x));
  SHA3_ROTL.push((round + 1) * (round + 2) / 2 % 64);
  let t = _0n;
  for (let j = 0;j < 7; j++) {
    R = (R << _1n ^ (R >> _7n) * _0x71n) % _256n;
    if (R & _2n)
      t ^= _1n << (_1n << BigInt(j)) - _1n;
  }
  _SHA3_IOTA.push(t);
}
var IOTAS = split(_SHA3_IOTA, true);
var SHA3_IOTA_H = IOTAS[0];
var SHA3_IOTA_L = IOTAS[1];
var rotlSH = (h, l, s) => h << s | l >>> 32 - s;
var rotlSL = (h, l, s) => l << s | h >>> 32 - s;
var rotlBH = (h, l, s) => l << s - 32 | h >>> 64 - s;
var rotlBL = (h, l, s) => h << s - 32 | l >>> 64 - s;
var rotlH = (h, l, s) => s > 32 ? rotlBH(h, l, s) : rotlSH(h, l, s);
var rotlL = (h, l, s) => s > 32 ? rotlBL(h, l, s) : rotlSL(h, l, s);
var B = new Uint32Array(5 * 2);
function keccakP(s, rounds = 24) {
  if (!(s instanceof Uint32Array))
    throw new TypeError('"s" expected Uint32Array(50), got type=' + typeof s);
  if (s.length !== 50)
    throw new RangeError('"s" expected Uint32Array(50), got length=' + s.length);
  anumber(rounds, "rounds");
  if (rounds < 1 || rounds > 24)
    throw new Error('"rounds" expected integer 1..24');
  for (let round = 24 - rounds;round < 24; round++) {
    for (let x = 0;x < 10; x++)
      B[x] = s[x] ^ s[x + 10] ^ s[x + 20] ^ s[x + 30] ^ s[x + 40];
    for (let x = 0;x < 10; x += 2) {
      const idx1 = (x + 8) % 10;
      const idx0 = (x + 2) % 10;
      const B0 = B[idx0];
      const B1 = B[idx0 + 1];
      const Th = rotlH(B0, B1, 1) ^ B[idx1];
      const Tl = rotlL(B0, B1, 1) ^ B[idx1 + 1];
      for (let y = 0;y < 50; y += 10) {
        s[x + y] ^= Th;
        s[x + y + 1] ^= Tl;
      }
    }
    let curH = s[2];
    let curL = s[3];
    for (let t = 0;t < 24; t++) {
      const shift = SHA3_ROTL[t];
      const Th = rotlH(curH, curL, shift);
      const Tl = rotlL(curH, curL, shift);
      const PI = SHA3_PI[t];
      curH = s[PI];
      curL = s[PI + 1];
      s[PI] = Th;
      s[PI + 1] = Tl;
    }
    for (let y = 0;y < 50; y += 10) {
      const b0 = s[y], b1 = s[y + 1], b2 = s[y + 2], b3 = s[y + 3];
      s[y] ^= ~s[y + 2] & s[y + 4];
      s[y + 1] ^= ~s[y + 3] & s[y + 5];
      s[y + 2] ^= ~s[y + 4] & s[y + 6];
      s[y + 3] ^= ~s[y + 5] & s[y + 7];
      s[y + 4] ^= ~s[y + 6] & s[y + 8];
      s[y + 5] ^= ~s[y + 7] & s[y + 9];
      s[y + 6] ^= ~s[y + 8] & b0;
      s[y + 7] ^= ~s[y + 9] & b1;
      s[y + 8] ^= ~b0 & b2;
      s[y + 9] ^= ~b1 & b3;
    }
    s[0] ^= SHA3_IOTA_H[round];
    s[1] ^= SHA3_IOTA_L[round];
  }
  clean(B);
}

class Keccak {
  state;
  pos = 0;
  posOut = 0;
  finished = false;
  state32;
  destroyed = false;
  blockLen;
  suffix;
  outputLen;
  canXOF;
  enableXOF = false;
  rounds;
  constructor(blockLen, suffix, outputLen, enableXOF = false, rounds = 24) {
    anumber(blockLen, "blockLen");
    anumber(suffix, "suffix");
    anumber(rounds, "rounds");
    abool(enableXOF, "enableXOF");
    this.blockLen = blockLen;
    this.suffix = suffix;
    this.outputLen = outputLen;
    this.enableXOF = enableXOF;
    this.canXOF = enableXOF;
    this.rounds = rounds;
    anumber(outputLen, "outputLen");
    if (!(0 < blockLen && blockLen < 200))
      throw new Error('"blockLen" must be 1..199');
    this.state = new Uint8Array(200);
    this.state32 = u32(this.state);
  }
  clone() {
    return this._cloneInto();
  }
  keccak() {
    swap32IfBE(this.state32);
    keccakP(this.state32, this.rounds);
    swap32IfBE(this.state32);
    this.posOut = 0;
    this.pos = 0;
  }
  update(data) {
    aexists(this);
    abytes(data);
    const { blockLen, state, state32 } = this;
    const len = data.length;
    const canUseU32 = blockLen % 4 === 0 && data.byteOffset % 4 === 0;
    const blockLen32 = blockLen / 4;
    const data32 = canUseU32 && len >= blockLen ? u32(data) : undefined;
    for (let pos = 0;pos < len; ) {
      if (data32 !== undefined && this.pos === 0 && pos % 4 === 0 && len - pos >= blockLen) {
        for (let i = 0, o = pos / 4;i < blockLen32; i++)
          state32[i] ^= data32[o + i];
        pos += blockLen;
        this.pos = blockLen;
        this.keccak();
        continue;
      }
      const take = Math.min(blockLen - this.pos, len - pos);
      for (let i = 0;i < take; i++)
        state[this.pos++] ^= data[pos++];
      if (this.pos === blockLen)
        this.keccak();
    }
    return this;
  }
  finish() {
    if (this.finished)
      return;
    this.finished = true;
    const { state, suffix, pos, blockLen } = this;
    state[pos] ^= suffix;
    if ((suffix & 128) !== 0 && pos === blockLen - 1)
      this.keccak();
    state[blockLen - 1] ^= 128;
    this.keccak();
  }
  writeInto(out) {
    aexists(this, false);
    abytes(out);
    this.finish();
    const bufferOut = this.state;
    const { blockLen } = this;
    for (let pos = 0, len = out.length;pos < len; ) {
      if (this.posOut >= blockLen)
        this.keccak();
      const take = Math.min(blockLen - this.posOut, len - pos);
      out.set(bufferOut.subarray(this.posOut, this.posOut + take), pos);
      this.posOut += take;
      pos += take;
    }
    return out;
  }
  xofInto(out) {
    if (!this.enableXOF)
      throw new Error("XOF is not enabled");
    return this.writeInto(out);
  }
  xof(bytes) {
    anumber(bytes);
    return this.xofInto(new Uint8Array(bytes));
  }
  digestInto(out) {
    aoutput(out, this);
    if (this.finished)
      throw new Error("digest() was already called");
    this.writeInto(out.length === this.outputLen ? out : out.subarray(0, this.outputLen));
    this.destroy();
  }
  digest() {
    const out = new Uint8Array(this.outputLen);
    this.digestInto(out);
    return out;
  }
  destroy() {
    this.destroyed = true;
    clean(this.state);
  }
  _cloneInto(to) {
    const { blockLen, suffix, outputLen, rounds, enableXOF } = this;
    to ||= new Keccak(blockLen, suffix, outputLen, enableXOF, rounds);
    to.blockLen = blockLen;
    to.state32.set(this.state32);
    to.pos = this.pos;
    to.posOut = this.posOut;
    to.finished = this.finished;
    to.rounds = rounds;
    to.suffix = suffix;
    to.outputLen = outputLen;
    to.enableXOF = enableXOF;
    to.canXOF = this.canXOF;
    to.destroyed = this.destroyed;
    return to;
  }
}
var genKeccak = (suffix, blockLen, outputLen, info = {}) => createHasher(() => new Keccak(blockLen, suffix, outputLen), info);
var sha3_256 = /* @__PURE__ */ genKeccak(6, 136, 32, /* @__PURE__ */ oidNist(8));
var sha3_512 = /* @__PURE__ */ genKeccak(6, 72, 64, /* @__PURE__ */ oidNist(10));
var genShake = (suffix, blockLen, outputLen, info = {}) => createHasher((opts = {}) => {
  opts = checkOpts({}, opts);
  return new Keccak(blockLen, suffix, opts.dkLen === undefined ? outputLen : opts.dkLen, true);
}, info);
var shake128 = /* @__PURE__ */ genShake(31, 168, 16, /* @__PURE__ */ oidNist(11));
var shake256 = /* @__PURE__ */ genShake(31, 136, 32, /* @__PURE__ */ oidNist(12));

// node_modules/@noble/curves/utils.js
/*! noble-curves - MIT License (c) 2022 Paul Miller (paulmillr.com) */
function aobject2(value, title = "object") {
  if (value === null || typeof value !== "object" || Array.isArray(value))
    throw new TypeError(title === "object" ? "expected valid options object" : `"${title}" expected object, got type=${typeof value}`);
  return value;
}
function validateObject(object, fields = {}, optFields = {}, title = "object") {
  aobject2(object, title);
  aobject2(fields, "fields");
  aobject2(optFields, "optFields");
  function checkField(fieldName, expectedType, isOpt) {
    const label = title === "object" ? `param "${String(fieldName)}"` : `"${title}.${String(fieldName)}"`;
    const val = object[fieldName];
    if (!Object.hasOwn(object, fieldName) && (isOpt ? val !== undefined : expectedType !== "function")) {
      throw new TypeError(`${label} is invalid: expected own property`);
    }
    if (isOpt && val === undefined)
      return;
    const current = typeof val;
    if (current !== expectedType || val === null)
      throw new TypeError(`${label} is invalid: expected ${expectedType}, got ${current}`);
  }
  const iter = (f, isOpt) => Object.entries(f).forEach(([k, v]) => checkField(k, v, isOpt));
  iter(fields, false);
  iter(optFields, true);
}

// node_modules/@noble/curves/abstract/fft.js
function checkU32(n, title = "n") {
  if (typeof n !== "number")
    throw new TypeError(`wrong u32 integer "${title}": expected number, got type=${typeof n}`);
  if (!Number.isSafeInteger(n) || n < 0 || n > 4294967295)
    throw new RangeError(`wrong u32 integer "${title}": expected 0..4294967295, got ${n}`);
  return n;
}
function isPowerOfTwo(x) {
  checkU32(x, "x");
  return (x & x - 1) === 0 && x !== 0;
}
function reverseBits(n, bits) {
  checkU32(n);
  if (typeof bits !== "number")
    throw new TypeError('"bits" expected number, got type=' + typeof bits);
  if (!Number.isSafeInteger(bits) || bits < 0 || bits > 32)
    throw new Error(`expected integer 0 <= bits <= 32, got ${bits}`);
  let reversed = 0;
  for (let i = 0;i < bits; i++, n >>>= 1)
    reversed = reversed << 1 | n & 1;
  return reversed >>> 0;
}
function log2(n) {
  checkU32(n);
  return 31 - Math.clz32(n);
}
function bitReversalInplace(values) {
  if (!values || typeof values !== "object" || typeof values.length !== "number")
    throw new TypeError('"values" expected array-like, got type=' + typeof values);
  const n = values.length;
  if (!isPowerOfTwo(n))
    throw new Error("expected positive power-of-two length, got " + n);
  const bits = log2(n);
  for (let i = 0;i < n; i++) {
    const j = reverseBits(i, bits);
    if (i < j) {
      const tmp = values[i];
      values[i] = values[j];
      values[j] = tmp;
    }
  }
  return values;
}
var FFTCore = (F, coreOpts) => {
  validateObject(coreOpts, { N: "number", roots: "object", dit: "boolean" }, { invertButterflies: "boolean", skipStages: "number", brp: "boolean" }, "coreOpts");
  const { N, roots, dit, invertButterflies = false, skipStages = 0, brp = true } = coreOpts;
  checkU32(N, "coreOpts.N");
  const bits = log2(N);
  if (!isPowerOfTwo(N))
    throw new Error("FFT: Polynomial size should be power of two");
  checkU32(skipStages, "coreOpts.skipStages");
  const maxSkipStages = bits === 0 ? 0 : bits - 1;
  if (skipStages > maxSkipStages)
    throw new Error(`FFT: wrong skipStages: expected 0 <= skipStages <= ${maxSkipStages}`);
  if (roots.length !== N)
    throw new Error(`FFT: wrong roots length: expected ${N}, got ${roots.length}`);
  const isDit = dit !== invertButterflies;
  return (values) => {
    if (values.length !== N)
      throw new Error("FFT: wrong Polynomial length");
    if (dit && brp)
      bitReversalInplace(values);
    for (let i = 0, g = 1;i < bits - skipStages; i++) {
      const s = dit ? i + 1 + skipStages : bits - i;
      const m = 1 << s;
      const m2 = m >> 1;
      const stride = N >> s;
      for (let k = 0;k < N; k += m) {
        for (let j = 0, grp = g++;j < m2; j++) {
          const rootPos = invertButterflies ? dit ? N - grp : grp : j * stride;
          const i0 = k + j;
          const i1 = k + j + m2;
          const omega = roots[rootPos];
          const b = values[i1];
          const a = values[i0];
          if (isDit) {
            const t = F.mul(b, omega);
            values[i0] = F.add(a, t);
            values[i1] = F.sub(a, t);
          } else if (invertButterflies) {
            values[i0] = F.add(b, a);
            values[i1] = F.mul(F.sub(b, a), omega);
          } else {
            values[i0] = F.add(a, b);
            values[i1] = F.mul(F.sub(a, b), omega);
          }
        }
      }
    }
    if (!dit && brp)
      bitReversalInplace(values);
    return values;
  };
};

// node_modules/@noble/post-quantum/utils.js
/*! noble-post-quantum - MIT License (c) 2024 Paul Miller (paulmillr.com) */
var abytesDoc = abytes;
var randomBytes2 = randomBytes;
function aarray2(item, title, inner = () => {}) {
  if (!Array.isArray(item))
    throw new TypeError(`"${title}" expected array, got type=${typeof item}`);
  for (let i = 0;i < item.length; i++)
    inner(item[i], `${title}[${i}]`);
  return item;
}
function equalBytes(a, b) {
  a = abytes(a);
  b = abytes(b);
  if (a.length !== b.length)
    return false;
  let diff = 0;
  for (let i = 0;i < a.length; i++)
    diff |= a[i] ^ b[i];
  return diff === 0;
}
function copyBytes(bytes) {
  return new Uint8Array(abytes(bytes));
}
function splitCoder(label, ...lengths) {
  const getLength = (c) => typeof c === "number" ? c : c.bytesLen;
  const bytesLen = lengths.reduce((sum, a) => sum + getLength(a), 0);
  return {
    bytesLen,
    encode: (bufs) => {
      const res = new Uint8Array(bytesLen);
      for (let i = 0, pos = 0;i < lengths.length; i++) {
        const c = lengths[i];
        const l = getLength(c);
        const b = typeof c === "number" ? bufs[i] : c.encode(bufs[i]);
        abytes(b, l, label);
        res.set(b, pos);
        if (typeof c !== "number")
          b.fill(0);
        pos += l;
      }
      return res;
    },
    decode: (buf) => {
      abytes(buf, bytesLen, label);
      const res = [];
      for (const c of lengths) {
        const l = getLength(c);
        const b = buf.subarray(0, l);
        res.push(typeof c === "number" ? b : c.decode(b));
        buf = buf.subarray(l);
      }
      return res;
    }
  };
}
function vecCoder(c, vecLen) {
  const coder = c;
  const bytesLen = vecLen * coder.bytesLen;
  return {
    bytesLen,
    encode: (u) => {
      const uArr = aarray2(u, "u");
      if (uArr.length !== vecLen)
        throw new RangeError(`vecCoder.encode: wrong length=${uArr.length}. Expected: ${vecLen}`);
      const res = new Uint8Array(bytesLen);
      for (let i = 0, pos = 0;i < uArr.length; i++) {
        const b = coder.encode(uArr[i]);
        res.set(b, pos);
        b.fill(0);
        pos += b.length;
      }
      return res;
    },
    decode: (a) => {
      abytes(a, bytesLen);
      const r = [];
      for (let i = 0;i < a.length; i += coder.bytesLen)
        r.push(coder.decode(a.subarray(i, i + coder.bytesLen)));
      return r;
    }
  };
}
function cleanBytes(...list) {
  for (const t of list) {
    if (Array.isArray(t))
      for (const b of t)
        b.fill(0);
    else
      t.fill(0);
  }
}
function getMask(bits) {
  anumber(bits, "bits");
  if (bits > 32)
    throw new RangeError('"bits" expected <= 32, got ' + bits);
  return bits === 32 ? 4294967295 : ~(-1 << bits) >>> 0;
}

// node_modules/@noble/post-quantum/_crystals.js
/*! noble-post-quantum - MIT License (c) 2024 Paul Miller (paulmillr.com) */
var genCrystals = (opts) => {
  const { newPoly, N, Q, F, ROOT_OF_UNITY, brvBits, isKyber } = opts;
  const mod = (a, modulo = Q) => {
    const result = a % modulo | 0;
    return (result >= 0 ? result | 0 : modulo + result | 0) | 0;
  };
  const smod = (a, modulo = Q) => {
    const r = mod(a, modulo) | 0;
    return (r > modulo >> 1 ? r - modulo | 0 : r) | 0;
  };
  function getZettas() {
    const out = newPoly(N);
    for (let i = 0;i < N; i++) {
      const b = reverseBits(i, brvBits);
      const p = BigInt(ROOT_OF_UNITY) ** BigInt(b) % BigInt(Q);
      out[i] = Number(p) | 0;
    }
    return out;
  }
  const nttZetas = getZettas();
  const inv = (_a) => {
    throw new Error("not implemented");
  };
  const field = isKyber ? {
    add: (a, b) => {
      const r = a + b | 0;
      return r >= Q ? r - Q | 0 : r;
    },
    sub: (a, b) => {
      const r = a - b | 0;
      return r < 0 ? r + Q | 0 : r;
    },
    mul: (a, b) => mod((a | 0) * (b | 0)) | 0,
    inv
  } : {
    add: (a, b) => mod((a | 0) + (b | 0)) | 0,
    sub: (a, b) => mod((a | 0) - (b | 0)) | 0,
    mul: (a, b) => mod((a | 0) * (b | 0)) | 0,
    inv
  };
  const nttOpts = {
    N,
    roots: nttZetas,
    invertButterflies: true,
    skipStages: isKyber ? 1 : 0,
    brp: false
  };
  const dif = FFTCore(field, { dit: false, ...nttOpts });
  const dit = FFTCore(field, { dit: true, ...nttOpts });
  const NTT = {
    encode: (r) => {
      return dif(r);
    },
    decode: (r) => {
      dit(r);
      for (let i = 0;i < r.length; i++)
        r[i] = mod(F * r[i]);
      return r;
    }
  };
  const bitsCoder = (d, c) => {
    for (let i = 0, bufLen = 0;i < N; i++) {
      bufLen += d;
      if (bufLen > 32)
        getMask(bufLen);
      bufLen %= 8;
    }
    const mask = getMask(d);
    const bytesLen = d * (N / 8);
    return {
      bytesLen,
      encode: (poly_) => {
        const poly = poly_;
        const r = new Uint8Array(bytesLen);
        for (let i = 0, buf = 0, bufLen = 0, pos = 0;i < poly.length; i++) {
          buf |= (c.encode(poly[i]) & mask) << bufLen;
          bufLen += d;
          for (;bufLen >= 8; bufLen -= 8, buf >>= 8)
            r[pos++] = buf & 255;
        }
        return r;
      },
      decode: (bytes) => {
        const r = newPoly(N);
        for (let i = 0, buf = 0, bufLen = 0, pos = 0;i < bytes.length; i++) {
          buf |= bytes[i] << bufLen;
          bufLen += 8;
          for (;bufLen >= d; bufLen -= d, buf >>= d)
            r[pos++] = c.decode(buf & mask);
        }
        return r;
      }
    };
  };
  return {
    mod,
    smod,
    nttZetas,
    NTT: {
      encode: (r) => NTT.encode(r),
      decode: (r) => NTT.decode(r)
    },
    bitsCoder
  };
};
var createXofShake = (shake) => (seed, blockLen) => {
  if (!blockLen)
    blockLen = shake.blockLen;
  const _seed = new Uint8Array(seed.length + 2);
  _seed.set(seed);
  const seedLen = seed.length;
  const buf = new Uint8Array(blockLen);
  let h = shake.create({});
  let calls = 0;
  let xofs = 0;
  return {
    stats: () => ({ calls, xofs }),
    get: (x, y) => {
      _seed[seedLen + 0] = x;
      _seed[seedLen + 1] = y;
      h.destroy();
      h = shake.create({}).update(_seed);
      calls++;
      return () => {
        xofs++;
        return h.xofInto(buf);
      };
    },
    clean: () => {
      h.destroy();
      cleanBytes(buf, _seed);
    }
  };
};
var XOF128 = /* @__PURE__ */ createXofShake(shake128);

// node_modules/@noble/post-quantum/ml-kem.js
/*! noble-post-quantum - MIT License (c) 2024 Paul Miller (paulmillr.com) */
var N = 256;
var Q = 3329;
var F = 3303;
var ROOT_OF_UNITY = 17;
var crystals = /* @__PURE__ */ genCrystals({
  N,
  Q,
  F,
  ROOT_OF_UNITY,
  newPoly: (n) => new Uint16Array(n),
  brvBits: 7,
  isKyber: true
});
var PARAMS = /* @__PURE__ */ (() => Object.freeze({
  512: Object.freeze({ N, Q, K: 2, ETA1: 3, ETA2: 2, du: 10, dv: 4, RBGstrength: 128 }),
  768: Object.freeze({ N, Q, K: 3, ETA1: 2, ETA2: 2, du: 10, dv: 4, RBGstrength: 192 }),
  1024: Object.freeze({ N, Q, K: 4, ETA1: 2, ETA2: 2, du: 11, dv: 5, RBGstrength: 256 })
}))();
var compress = (d) => {
  if (d >= 12)
    return { encode: (i) => i, decode: (i) => i >= Q ? i - Q : i };
  const a = 2 ** (d - 1);
  return {
    encode: (i) => ((i << d) + Q / 2) / Q,
    decode: (i) => i * Q + a >>> d
  };
};
var byteCoder = (d) => crystals.bitsCoder(d, d === 12 ? { encode: (i) => i, decode: (i) => i >= Q ? i - Q : i } : { encode: (i) => i, decode: (i) => i });
var polyCoder = (d) => d === 12 ? byteCoder(12) : crystals.bitsCoder(d, compress(d));
function polyAdd(a_, b_) {
  const a = a_;
  const b = b_;
  for (let i = 0;i < N; i++) {
    const r = a[i] + b[i];
    a[i] = r >= Q ? r - Q : r;
  }
}
function polySub(a_, b_) {
  const a = a_;
  const b = b_;
  for (let i = 0;i < N; i++) {
    const r = a[i] - b[i];
    a[i] = r < 0 ? r + Q : r;
  }
}
function BaseCaseMultiply(a0, a1, b0, b1, zeta) {
  const c0 = crystals.mod(crystals.mod(a1 * b1) * zeta + a0 * b0);
  const c1 = crystals.mod(a0 * b1 + a1 * b0);
  return { c0, c1 };
}
function MultiplyNTTs(f_, g_) {
  const f = f_;
  const g = g_;
  for (let i = 0;i < N / 2; i++) {
    let z = crystals.nttZetas[64 + (i >> 1)];
    if (i & 1)
      z = -z;
    const { c0, c1 } = BaseCaseMultiply(f[2 * i + 0], f[2 * i + 1], g[2 * i + 0], g[2 * i + 1], z);
    f[2 * i + 0] = c0;
    f[2 * i + 1] = c1;
  }
  return f;
}
function SampleNTT(xof_) {
  const xof = xof_;
  const r = new Uint16Array(N);
  for (let j = 0;j < N; ) {
    const b = xof();
    if (b.length % 3)
      throw new Error("SampleNTT: unaligned block");
    for (let i = 0;j < N && i + 3 <= b.length; i += 3) {
      const d1 = (b[i + 0] >> 0 | b[i + 1] << 8) & 4095;
      const d2 = (b[i + 1] >> 4 | b[i + 2] << 4) & 4095;
      if (d1 < Q)
        r[j++] = d1;
      if (j < N && d2 < Q)
        r[j++] = d2;
    }
  }
  return r;
}
var sampleCBDBytes = (buf, eta) => {
  const r = new Uint16Array(N);
  const b32 = u32(buf);
  swap32IfBE(b32);
  let len = 0;
  for (let i = 0, p = 0, bb = 0, t0 = 0;i < b32.length; i++) {
    let b = b32[i];
    for (let j = 0;j < 32; j++) {
      bb += b & 1;
      b >>= 1;
      len += 1;
      if (len === eta) {
        t0 = bb;
        bb = 0;
      } else if (len === 2 * eta) {
        r[p++] = crystals.mod(t0 - bb);
        bb = 0;
        len = 0;
      }
    }
  }
  swap32IfBE(b32);
  if (len)
    throw new Error(`sampleCBD: leftover bits: ${len}`);
  return r;
};
function sampleCBD(PRF_, seed, nonce, eta) {
  const PRF = PRF_;
  return sampleCBDBytes(PRF(eta * N / 4, seed, nonce), eta);
}
var genKPKE = (opts_) => {
  const opts = opts_;
  const { K, PRF, XOF, HASH512, ETA1, ETA2, du, dv } = opts;
  const poly1 = polyCoder(1);
  const polyV = polyCoder(dv);
  const polyU = polyCoder(du);
  const publicCoder = splitCoder("publicKey", vecCoder(polyCoder(12), K), 32);
  const secretCoder = vecCoder(polyCoder(12), K);
  const cipherCoder = splitCoder("ciphertext", vecCoder(polyU, K), polyV);
  const seedCoder = splitCoder("seed", 32, 32);
  const encryptCore = (tHat, getA, msg, seed) => {
    const rHat = [];
    for (let i = 0;i < K; i++)
      rHat.push(crystals.NTT.encode(sampleCBD(PRF, seed, i, ETA1)));
    const tmp2 = new Uint16Array(N);
    const u = [];
    for (let i = 0;i < K; i++) {
      const e1 = sampleCBD(PRF, seed, K + i, ETA2);
      const tmp = new Uint16Array(N);
      for (let j = 0;j < K; j++) {
        const aij = getA(i, j);
        polyAdd(tmp, MultiplyNTTs(aij, rHat[j]));
      }
      polyAdd(e1, crystals.NTT.decode(tmp));
      u.push(e1);
      polyAdd(tmp2, MultiplyNTTs(tHat[i], rHat[i]));
      cleanBytes(tmp);
    }
    const e2 = sampleCBD(PRF, seed, 2 * K, ETA2);
    polyAdd(e2, crystals.NTT.decode(tmp2));
    const v = poly1.decode(msg);
    polyAdd(v, e2);
    cleanBytes(tHat, rHat, tmp2, e2);
    return cipherCoder.encode([u, v]);
  };
  return {
    secretCoder,
    lengths: {
      secretKey: secretCoder.bytesLen,
      publicKey: publicCoder.bytesLen,
      cipherText: cipherCoder.bytesLen
    },
    keygen: (seed) => {
      abytesDoc(seed, 32, "seed");
      const seedDst = new Uint8Array(33);
      seedDst.set(seed);
      seedDst[32] = K;
      const seedHash = HASH512(seedDst);
      const [rho, sigma] = seedCoder.decode(seedHash);
      const sHat = [];
      const tHat = [];
      for (let i = 0;i < K; i++)
        sHat.push(crystals.NTT.encode(sampleCBD(PRF, sigma, i, ETA1)));
      const x = XOF(rho);
      for (let i = 0;i < K; i++) {
        const e = crystals.NTT.encode(sampleCBD(PRF, sigma, K + i, ETA1));
        for (let j = 0;j < K; j++) {
          const aji = SampleNTT(x.get(j, i));
          polyAdd(e, MultiplyNTTs(aji, sHat[j]));
        }
        tHat.push(e);
      }
      x.clean();
      const res = {
        publicKey: publicCoder.encode([tHat, rho]),
        secretKey: secretCoder.encode(sHat)
      };
      cleanBytes(rho, sigma, sHat, tHat, seedDst, seedHash);
      return res;
    },
    encrypt: (publicKey, msg, seed) => {
      const [tHat, rho] = publicCoder.decode(publicKey);
      const x = XOF(rho);
      const res = encryptCore(tHat, (i, j) => SampleNTT(x.get(i, j)), msg, seed);
      x.clean();
      return res;
    },
    prepare: (publicKey) => {
      const [tHat, rho] = publicCoder.decode(publicKey);
      const x = XOF(rho);
      const A = [];
      for (let i = 0;i < K; i++)
        for (let j = 0;j < K; j++)
          A.push(SampleNTT(x.get(i, j)));
      x.clean();
      return {
        encrypt: (msg, seed) => encryptCore(tHat.map((p) => p.slice()), (i, j) => A[i * K + j].slice(), msg, seed),
        clean: () => cleanBytes(tHat, A)
      };
    },
    decrypt: (cipherText, privateKey) => {
      const [u, v] = cipherCoder.decode(cipherText);
      const sk = secretCoder.decode(privateKey);
      const tmp = new Uint16Array(N);
      for (let i = 0;i < K; i++)
        polyAdd(tmp, MultiplyNTTs(sk[i], crystals.NTT.encode(u[i])));
      polySub(v, crystals.NTT.decode(tmp));
      const res = poly1.encode(v);
      cleanBytes(tmp, sk, u, v);
      return res;
    }
  };
};
function createKyber(opts) {
  const rawOpts = opts;
  const KPKE = genKPKE(rawOpts);
  const { HASH256, HASH512, KDF } = rawOpts;
  const { secretCoder: KPKESecretCoder, lengths } = KPKE;
  const secretCoder = splitCoder("secretKey", lengths.secretKey, lengths.publicKey, 32, 32);
  const msgLen = 32;
  const seedLen = 64;
  const validateModulus = (publicKey, fn) => {
    const eke = publicKey.subarray(0, 384 * rawOpts.K);
    const ek = KPKESecretCoder.encode(KPKESecretCoder.decode(copyBytes(eke)));
    const ok = equalBytes(ek, eke);
    cleanBytes(ek);
    if (!ok)
      throw new Error(`ML-KEM.${fn}: wrong publicKey modulus`);
  };
  const kemLengths = Object.freeze({
    ...lengths,
    seed: 64,
    msg: msgLen,
    msgRand: msgLen,
    secretKey: secretCoder.bytesLen
  });
  return Object.freeze({
    info: Object.freeze({ type: "ml-kem" }),
    lengths: kemLengths,
    keygen: (seed) => {
      const ownSeed = seed === undefined;
      const s = ownSeed ? randomBytes2(seedLen) : seed;
      let sk;
      let publicKeyHash;
      try {
        abytesDoc(s, seedLen, "seed");
        const keys = KPKE.keygen(s.subarray(0, 32));
        const publicKey = keys.publicKey;
        sk = keys.secretKey;
        publicKeyHash = HASH256(publicKey);
        const secretKey = secretCoder.encode([sk, publicKey, publicKeyHash, s.subarray(32)]);
        return {
          publicKey,
          secretKey
        };
      } finally {
        if (sk !== undefined)
          cleanBytes(sk);
        if (publicKeyHash !== undefined)
          cleanBytes(publicKeyHash);
        if (ownSeed)
          cleanBytes(s);
      }
    },
    getPublicKey: (secretKey) => {
      const [_sk, publicKey, _publicKeyHash, _z] = secretCoder.decode(secretKey);
      return Uint8Array.from(publicKey);
    },
    encapsulate: (publicKey, msg) => {
      const ownMsg = msg === undefined;
      const m = ownMsg ? randomBytes2(msgLen) : msg;
      let kr;
      try {
        abytesDoc(publicKey, lengths.publicKey, "publicKey");
        abytesDoc(m, msgLen, "message");
        validateModulus(publicKey, "encapsulate");
        kr = HASH512.create().update(m).update(HASH256(publicKey)).digest();
        const cipherText = KPKE.encrypt(publicKey, m, kr.subarray(32, 64));
        return {
          cipherText,
          sharedSecret: kr.subarray(0, 32)
        };
      } finally {
        if (kr !== undefined)
          cleanBytes(kr.subarray(32));
        if (ownMsg)
          cleanBytes(m);
      }
    },
    decapsulate: (cipherText, secretKey) => {
      abytesDoc(secretKey, secretCoder.bytesLen, "secretKey");
      abytesDoc(cipherText, lengths.cipherText, "cipherText");
      const k768 = secretCoder.bytesLen - 96;
      const start = k768 + 32;
      const test = HASH256(secretKey.subarray(k768 / 2, start));
      if (!equalBytes(test, secretKey.subarray(start, start + 32)))
        throw new Error("invalid secretKey: hash check failed");
      const [sk, publicKey, publicKeyHash, z] = secretCoder.decode(secretKey);
      const msg = KPKE.decrypt(cipherText, sk);
      const kr = HASH512.create().update(msg).update(publicKeyHash).digest();
      const Khat = kr.subarray(0, 32);
      const cipherText2 = KPKE.encrypt(publicKey, msg, kr.subarray(32, 64));
      const isValid = equalBytes(cipherText, cipherText2);
      const Kbar = KDF.create({ dkLen: 32 }).update(z).update(cipherText).digest();
      cleanBytes(msg, cipherText2, kr.subarray(32), !isValid ? Khat : Kbar);
      return isValid ? Khat : Kbar;
    },
    prepare: (publicKey) => {
      abytesDoc(publicKey, lengths.publicKey, "publicKey");
      validateModulus(publicKey, "prepare");
      const ek = copyBytes(publicKey);
      const publicKeyHash = HASH256(ek);
      const cached = KPKE.prepare(ek);
      return Object.freeze({
        publicKey: ek,
        encapsulate: (msg) => {
          const ownMsg = msg === undefined;
          const m = ownMsg ? randomBytes2(msgLen) : msg;
          let kr;
          try {
            abytesDoc(m, msgLen, "message");
            kr = HASH512.create().update(m).update(publicKeyHash).digest();
            const cipherText = cached.encrypt(m, kr.subarray(32, 64));
            return {
              cipherText,
              sharedSecret: kr.subarray(0, 32)
            };
          } finally {
            if (kr !== undefined)
              cleanBytes(kr.subarray(32));
            if (ownMsg)
              cleanBytes(m);
          }
        },
        decapsulate: (cipherText, secretKey) => {
          abytesDoc(secretKey, secretCoder.bytesLen, "secretKey");
          abytesDoc(cipherText, lengths.cipherText, "cipherText");
          const [sk, ekEmbedded, storedHash, z] = secretCoder.decode(secretKey);
          if (!equalBytes(ekEmbedded, ek) || !equalBytes(storedHash, publicKeyHash))
            throw new Error("ML-KEM.decapsulate: secretKey does not match prepared publicKey");
          const msg = KPKE.decrypt(cipherText, sk);
          const kr = HASH512.create().update(msg).update(publicKeyHash).digest();
          const Khat = kr.subarray(0, 32);
          const cipherText2 = cached.encrypt(msg, kr.subarray(32, 64));
          const isValid = equalBytes(cipherText, cipherText2);
          const Kbar = KDF.create({ dkLen: 32 }).update(z).update(cipherText).digest();
          cleanBytes(msg, cipherText2, kr.subarray(32), !isValid ? Khat : Kbar);
          return isValid ? Khat : Kbar;
        },
        clean: cached.clean
      });
    }
  });
}
function shakePRF(dkLen, key, nonce) {
  return shake256.create({ dkLen }).update(key).update(new Uint8Array([nonce])).digest();
}
var opts = /* @__PURE__ */ (() => ({
  HASH256: sha3_256,
  HASH512: sha3_512,
  KDF: shake256,
  XOF: XOF128,
  PRF: shakePRF
}))();
var mk = (params) => createKyber({
  ...opts,
  ...params
});
var ml_kem768 = /* @__PURE__ */ (() => mk(PARAMS[768]))();
export {
  ml_kem768
};
CHAT_E2E_MLKEM_JS
}
