# -------- 5dive owner-ask — the owner answers a browser ask from Telegram (DIVE-4982) --------
#
# THE GAP. A browser act that would send, pay, publish or delete stops with exit 73
# and writes an ask to the seat's ~/.5dive/browser-approvals/<id>.json
# (5dive-browser 1.15.0). The only yes was `sudo 5dive browser approve <id>`, a
# shell command, and an owner on Telegram has no shell. Measured 2026-09-25: an
# owner-ordered send stopped at 73, the owner had no way to answer it, and the
# seat ran the approve itself and was granted.
#
# Part B of three. Part A (5dive-browser) writes the payload into the request and
# refuses a seat's approve without the owner's proof; part C (5dive-plugins) relays
# the tap from per-agent bridges. This part:
#
#   owner-ask browser <request-file>   run by the browser plugin after the stop.
#       Mints a nonce, writes its sha256 into the request AS ROOT, and sends the
#       owner the payload with Approve `bap:<12hex>:<nonce>` and Decline
#       `bdn:<12hex>:<nonce>` (49 bytes; a full id would overflow Telegram's 64).
#   owner-ask tap <data> --tap-uid=<id>   run by the team-bot listener on a tap.
#       Resolves the LIVE request, refuses any tapper who is not the owner, checks
#       the proof, runs `browser approve` (or --deny), spends the nonce and wakes
#       the seat. Nothing is taken from the tapped payload but the proof itself.
#
# ONE ROUTING TABLE. Who the owner is comes from _owner_ask_route: the seat's bot
# and access.json, narrowed by the human registry when it is in use — the lookup
# gate alerts use, and the send goes through _task_send_gate_owner. The tap is
# checked against the SAME function, so the person the ask reached and the person
# whose tap counts cannot drift apart. A seat with no bot of its own is asked for on
# its manager's or lead's bot, by that same function (_owner_ask_route_up, DIVE-11554).
#
# WHY ROOT, AND WHY TEMP + RENAME. 5dive-browser trusts nonce_hash only in a
# request the granting uid (root) owns: the request sits in the seat's own
# directory, and a seat-owned file could carry a hash the seat planted. A write in
# place keeps the seat's ownership, so every tap would be refused. The request is
# rewritten as a new root-owned file and renamed over the old one, from INSIDE the
# directory after checking where `cd` landed (the seat owns it and could swap a
# path component for a link). The old request is READ AS THE SEAT: the seat can
# swap it for a link to any file, and root following that link would copy what
# it names into a 0644 file in the seat's directory. The temp file's name carries
# a fresh nonce, so the seat cannot plant it first (noclobber opens an existing
# non-regular file, e.g. a link to a device, without O_EXCL); it is created
# O_EXCL with its final mode (no chmod to follow a link), and `mv -T` renames a
# link rather than writing through it or into it.

# 5dive-browser's APPROVAL_TTL: an ask the owner has not answered in this long is dead.
OWNER_ASK_TTL=1800
OA_ID="" OA_SEAT="" OA_DIR="" OA_HEX=""
OA_ROUTE_WHY="" OA_OWNER_HID="" OA_OWNER_TG=""

_owner_ask_usage() {
  cat <<'EOF'
5dive owner-ask — the owner answers a browser ask from Telegram (DIVE-4982)

  5dive owner-ask browser <request-file>
      Send the ask the browser plugin wrote (<seat home>/.5dive/browser-approvals/
      <seat>-<12 hex>.json) to the box owner, with the payload, the screenshot and
      Approve / Decline. Writes the proof's sha256 into the request as root. With no
      route to the owner it sends nothing and says why (exit 0).
  5dive owner-ask tap <bap|bdn>:<12 hex>:<32 hex> --tap-uid=<telegram user id>
      Root. Apply the owner's tap: approve (bap) or decline (bdn) that ask through
      `5dive browser approve`, and wake the seat. Any other tapper is refused.
EOF
}

# Seams: harnesses drive these instead of the box.
_owner_ask_is_root() { [[ $EUID -eq 0 ]]; }
_owner_ask_passwd() { getent passwd "$@"; }
# The uid a trusted request is owned by — the uid that grants (5dive-browser _grant_uid).
_owner_ask_granter_uid() { printf '0'; }

_owner_ask_user_field() { # <user> <passwd field number>
  _owner_ask_passwd "$1" 2>/dev/null | awk -F: -v u="$1" -v f="$2" '$1 == u { print $f; exit }'
}

# The approvals directory of <user>, exactly as 5dive-browser's _approval_dir builds it.
_owner_ask_dir_of() {
  local home; home=$(_owner_ask_user_field "$1" 6)
  [[ -n "$home" ]] || return 1
  printf '%s/.5dive/browser-approvals' "$home"
}

# DIVE-10009: a seat is an agent-* user, or any other user but root that owns its
# browser-approvals directory — the box's lead seat `claude` asks from
# /home/claude/.5dive/browser-approvals/claude-<12 hex>.json, and only agent-* names
# were read, so its asks failed with exit 3 before they could reach anyone.
_owner_ask_seat_ok() { # <user>
  local u="$1" uid d
  [[ "$u" =~ ^[a-z_][a-z0-9._-]{0,31}$ ]] || return 1
  [[ "$u" == agent-* ]] && return 0
  uid=$(_owner_ask_user_field "$u" 3)
  [[ "$uid" =~ ^[0-9]+$ && "$uid" != 0 ]] || return 1
  d=$(_owner_ask_dir_of "$u") && [[ -d "$d" && ! -L "$d" && "$(stat -c %u -- "$d")" == "$uid" ]]
}
# A seat acts on its own asks only: sudo stamps SUDO_USER truthfully at EUID 0, and
# the lead seat is held to it like an agent-* seat (DIVE-10009). 0 = another seat ran it.
_owner_ask_other_seat() { # <seat the ask belongs to>
  [[ -n "${SUDO_USER:-}" && "$SUDO_USER" != "$1" ]] || return 1
  _owner_ask_seat_ok "$SUDO_USER"
}

# _owner_ask_load <request-file> — sets OA_ID / OA_SEAT / OA_HEX / OA_DIR, or fails.
_owner_ask_load() {
  local f="$1" abs dir base want
  abs=$(realpath -e -- "$f" 2>/dev/null) || fail "$E_NOT_FOUND" "no such request file: $f"
  dir="${abs%/*}" base="${abs##*/}"
  [[ "$base" =~ ^([a-z_][a-z0-9._-]*)-([0-9a-f]{12})\.json$ ]] \
    || fail "$E_VALIDATION" "not a browser ask: $base (want <seat>-<12 hex>.json)"
  OA_SEAT="${BASH_REMATCH[1]}" OA_HEX="${BASH_REMATCH[2]}" OA_ID="${base%.json}"
  _owner_ask_seat_ok "$OA_SEAT" \
    || fail "$E_VALIDATION" "not a browser ask: $OA_SEAT is not a seat on this box"
  want=$(_owner_ask_dir_of "$OA_SEAT") && want=$(realpath -e -- "$want" 2>/dev/null) \
    || fail "$E_NOT_FOUND" "seat $OA_SEAT has no browser-approvals directory on this box"
  [[ "$dir" == "$want" ]] || fail "$E_VALIDATION" "$abs is not in ${OA_SEAT}'s approvals directory ($want)"
  [[ "$(stat -c %u -- "$want")" == "$(_owner_ask_user_field "$OA_SEAT" 3)" ]] \
    || fail "$E_VALIDATION" "$want is not owned by $OA_SEAT"
  [[ -f "$abs" && ! -L "$abs" ]] || fail "$E_VALIDATION" "$abs is not a regular file"
  OA_DIR="$want"
  jq -e --arg id "$OA_ID" --arg s "$OA_SEAT" '.id == $id and .seat == $s' "$abs" >/dev/null 2>&1 \
    || fail "$E_VALIDATION" "$abs does not describe ask $OA_ID of $OA_SEAT"
}

# _owner_ask_find <12 hex> — the one pending ask with that tail, on any seat. Sets
# OA_*; 1 when there is none or more than one.
_owner_ask_find() {
  local hex="$1" u uid home f n=0 hit=""
  while IFS=: read -r u _ uid _ _ home _; do
    # DIVE-10009: any seat's, the lead seat `claude` included; _owner_ask_load checks it is one.
    [[ -n "$home" && "$uid" != 0 ]] || continue
    f="$home/.5dive/browser-approvals/${u}-${hex}.json"
    [[ -f "$f" && ! -L "$f" ]] || continue
    n=$((n + 1)); hit="$f"
  done < <(_owner_ask_passwd 2>/dev/null)
  (( n == 1 )) || return 1
  ( _owner_ask_load "$hit" ) >/dev/null 2>&1 || return 1
  _owner_ask_load "$hit"
}

# _owner_ask_rewrite <jq filter> [jq args…] — replace the request with a root-owned
# copy passed through <filter>. See the header for why each step has this shape.
_owner_ask_rewrite() {
  local filter="$1"; shift
  local uid salt
  uid=$(_owner_ask_user_field "$OA_SEAT" 3)
  salt=$(_human_nonce_mint) || return 1
  (
    cd -- "$OA_DIR" 2>/dev/null || exit 1
    [[ "$(pwd -P)" == "$OA_DIR" && -n "$uid" && "$(stat -c %u .)" == "$uid" ]] || exit 1
    cur="${OA_ID}.json" tmp=".${OA_ID}.owner-ask.${salt}"
    [[ -f "$cur" && ! -L "$cur" ]] || exit 1
    body=$(_owner_ask_cat_as "$OA_SEAT" "$cur" 2>/dev/null) || exit 1
    umask 022; set -C
    jq "$@" "$filter" <<<"$body" > "$tmp" 2>/dev/null || { rm -f -- "$tmp"; exit 1; }
    mv -fT -- "$tmp" "$cur"
  )
}

# _owner_ask_route <agent name> [<bot seat>] — who owns this seat's asks, and on which
# bot: its own, or <bot seat>'s (_owner_ask_route_up). The owner is always <agent name>'s.
# Sets TASK_CH_* (that bot's channel), OA_OWNER_HID (registry only) and OA_OWNER_TG
# (the owner's Telegram ids, one per line). 1 with OA_ROUTE_WHY when there is nobody.
# With the registry in use it is the one person the seat's gates belong to (linked
# up the org chart, or the sole human on record), and only if that person is paired
# to the seat's bot; without it, the users paired to that bot (access.json allowFrom),
# the people _task_send_owner DMs.
_owner_ask_route() {
  local name="$1" bot="${2:-$1}" chat
  OA_ROUTE_WHY="" OA_OWNER_HID="" OA_OWNER_TG=""
  if ! _task_agent_channel "$bot"; then
    OA_ROUTE_WHY="seat ${bot} has no paired Telegram channel (no bot token or access.json)"
    return 1
  fi
  if _human_registry_active; then
    OA_OWNER_HID=$(_human_owner_of_agent "$name")
    if [[ -z "$OA_OWNER_HID" && "$(db "SELECT COUNT(*) FROM humans;" 2>/dev/null)" == "1" ]]; then
      OA_OWNER_HID=$(db "SELECT id FROM humans LIMIT 1;" 2>/dev/null)
    fi
    if [[ -z "$OA_OWNER_HID" ]]; then
      OA_ROUTE_WHY="no human owns seat ${name} (sudo 5dive human link <human> --agent=${name})"
      return 1
    fi
    chat=$(_human_transport_id "$OA_OWNER_HID" telegram)
    if [[ -z "$chat" ]]; then
      OA_ROUTE_WHY="owner ${OA_OWNER_HID} has no telegram id on record (sudo 5dive human add ${OA_OWNER_HID} --telegram=<chat id>)"
      return 1
    fi
    if ! jq -e --arg c "$chat" '(.allowFrom // []) | index($c) != null' "$TASK_CH_ACCESS" >/dev/null 2>&1; then
      OA_ROUTE_WHY="owner ${OA_OWNER_HID} is not paired to ${bot}'s bot"
      return 1
    fi
    OA_OWNER_TG="$chat"
  else
    OA_OWNER_TG=$(jq -r '(.allowFrom // [])[] | tostring' "$TASK_CH_ACCESS" 2>/dev/null)
    if [[ -z "$OA_OWNER_TG" ]]; then
      OA_ROUTE_WHY="nobody is paired to ${bot}'s bot (access.json allowFrom is empty)"
      return 1
    fi
  fi
}

# DIVE-11554 — A SEAT WITH NO BOT ASKS ON ITS LEAD'S. The route above looked at the
# asking seat's own bot only, so a seat without one fell to a plain app note with
# nothing to press, while its owner sat in Telegram talking to the lead (box report
# 4673). So: the seat's own bot, then up reports_to, then the lead, to the first bot
# that reaches THIS seat's owner. With the registry in use that is the seat's own
# human and nobody else; a bot paired only with other people is passed over. The ask
# and the tap both resolve here. Nothing found: 1, with the reason for the seat's own
# bot, and the caller keeps its app note.
# A bot whose seat is stopped is passed over too: nobody is polling it, so the
# buttons would sit there dead.
_owner_ask_bot_up() { systemctl is-active --quiet "5dive-agent@$1.service" 2>/dev/null; }
# DIVE-11691: and so is a bot whose seat cannot carry the tap. A seat's own bot hands
# the owner's tap to `sudo 5dive owner-ask tap`, which a standard seat does not hold
# (it must not: it reads its own bot, so it could tap for the owner). Buttons there
# answer nothing. A send-only seat is polled by the root team-bot listener, which can.
_owner_ask_bot_relays() { # <bot seat>
  local u="agent-$1"; [[ "$1" == claude ]] && u=claude
  grep -q '^TELEGRAM_SEND_ONLY=1' "${CONNECTORS_DIR}/telegram-$1.env" 2>/dev/null && return 0
  sudo -n -l -U "$u" /usr/local/bin/5dive owner-ask tap x >/dev/null 2>&1
}
# DIVE-11963: <for> says what the message needs from the bot. `ask` (the default) is a
# browser ask, as above. `note` is plain text: any bot that reaches the owner will do.
# `card` is a guard button: any seat's plugin carries that tap (every seat holds
# `5dive _guard`), except behind a send-only bot, whose listener does not know those
# buttons. Both take a running seat's bot first, and a stopped seat's if there is no
# other: the owner still reads it, and what they answer waits for the seat.
_owner_ask_bot_fits() { # <bot seat> <ask|note|card>
  case "$2" in
    note) return 0 ;;
    card) ! grep -q '^TELEGRAM_SEND_ONLY=1' "${CONNECTORS_DIR}/telegram-$1.env" 2>/dev/null ;;
    *) _owner_ask_bot_relays "$1" ;;
  esac
}
# DIVE-11979: a fresh server has NO CHART. Connecting a lead and hiring Root in the app
# writes no agents_org row, so nobody is "up the chain" while the lead's bot sits there
# paired to the owner. Only when the chart names nobody but this seat: the one other
# seat whose bot reaches this seat's owner. Two such bots, a bot paired with several
# people and none of them on record as the owner, or a chart that names other seats and
# still leads nowhere, stay a miss: who it should go to would be a guess. Notes and guard
# cards only; a browser ask keeps its own rule.
_owner_ask_only_bot() { # <agent name> — prints that seat
  local name="$1" f c hit="" others
  others=$(db "SELECT COUNT(*) FROM agents_org WHERE name != $(sqlq "$name");" 2>/dev/null) || return 1
  [[ "$others" == 0 ]] || return 1
  for f in "${CONNECTORS_DIR}"/telegram-*.env; do
    [[ -e "$f" ]] || continue
    c="${f##*/telegram-}"; c="${c%.env}"
    [[ "$c" != "$name" ]] || continue
    _owner_ask_route "$name" "$c" || continue
    [[ -z "$hit" && "$OA_OWNER_TG" != *$'\n'* ]] || return 1
    hit="$c"
  done
  [[ -n "$hit" ]] || return 1
  printf '%s' "$hit"
}
_owner_ask_route_up() { # <agent name> [ask|note|card]
  local name="$1" for="${2:-ask}" why c pass
  if _owner_ask_route "$name"; then
    if [[ "$for" != ask ]] || _owner_ask_bot_relays "$name"; then return 0; fi
    OA_ROUTE_WHY="seat ${name}'s own bot cannot carry the owner's tap on a browser ask (standard access), and no manager's bot reaches them"
  fi
  why="$OA_ROUTE_WHY"
  local -a chain=()
  mapfile -t chain < <(_task_escalation_chain "$name")
  # _task_agent_channel falls back to the caller's own env token; for another seat's
  # bot that would pair our token with its chat.
  local TELEGRAM_BOT_TOKEN=""
  if [[ "$for" != ask ]] && (( ${#chain[@]} == 0 )); then
    c=$(_owner_ask_only_bot "$name") && chain=("$c")
  fi
  for pass in up any; do
    [[ "$pass" == up || "$for" != ask ]] || break
    for c in "${chain[@]}"; do
      [[ -n "$c" ]] || continue
      _owner_ask_route "$name" "$c" && { [[ "$pass" == any ]] || _owner_ask_bot_up "$c"; } \
        && _owner_ask_bot_fits "$c" "$for" && return 0
    done
  done
  OA_ROUTE_WHY="$why" OA_OWNER_HID="" OA_OWNER_TG=""
  TASK_CH_TOKEN="" TASK_CH_ACCESS="" TASK_CH_TYPE="" TASK_CH_AGENT=""
  return 1
}

# DIVE-11554 — WHY IT ASKS. When the owner lets a kind go ahead and only a recent page
# read stopped it (DIVE-7972), the browser (1.120.0) puts `because` in the request, and
# the owner reads one line: the reason, and the switch that ends it, by the name it has
# on the Browser screen. The words are fixed here: the request is the seat's to write,
# so only a reason this knows and a number are taken from it. Expects $n, the agent.
OWNER_ASK_WHY_JQ='
    def why_line: (.because | if type == "object" then . else {} end) as $b
      | {publish: "Posting", send: "Sending messages"}[.class // "" | tostring] as $switch
      | if $b.reason == "page_read" and $switch != null
        then ($b.minutes | if type == "number" and . >= 1 and . <= 1440 then floor else 30 end) as $m
             | "Why: \($n | tostring | gsub("[\\p{Cc}\\p{Cf}]"; " ")) read a web page in the last \($m) minutes. To stop these asks, set \($switch) to Always in Browser settings."
        else empty end;'

# The ask as the owner reads it: who, what, on which site, and the payload the
# page showed. Every value is the seat's, so control and format characters go and
# each line is capped; the message is sent as plain text (no parse_mode).
# DIVE-9347: a phone routine's save ask (source "phone-routine") is not a one-off
# step. Its yes is KEPT: the phone replays the routine on every call, a recurring
# task included, until its steps change, and any send/post/pay step in it runs
# under that yes. So it gets its own verb and footer; "once, within 30 minutes"
# would have the owner approve one thing and grant another.
_owner_ask_text() { # <request json> <agent name>
  jq -r --arg n "$2" --argjson ttl "$OWNER_ASK_TTL" "$OWNER_ASK_WHY_JQ"'
    def c: tostring | gsub("[\\p{Cc}\\p{Cf}]"; " ") | if length > 200 then .[0:200] + "…" else . end;
    (.payload // {}) as $p
    | ((.source // "") == "phone-routine") as $routine
    | (if $routine then "save a phone routine"
       else ({send: "send a message", pay: "pay or place an order", publish: "post or publish", delete: "delete something", sign: "sign a document with your signature", document: "use one of your saved documents"}[.class // ""]
             // "do something only you can allow") end) as $verb
    | [ "\(if $routine then "📱" else "🌐" end) \($n | c) asks: \($verb) on \(.site // "?" | c)" ]
      + [ ($p | to_entries[] | select(.value != null and .value != "")
             | "\({first_line: "first line"}[.key] // .key | c): \(.value | if type == "array" then map(tostring) | join(", ") else . end | c)") ]
      + (if ($p | length) == 0 then ["(the page did not show what it will do — see the screenshot)"] else [] end)
      + (if ($p | length) == 0 and (.typed.fields | type) == "array" and (.typed.fields | length) > 0
         then [ "what the agent typed (not read off the page): " + (.typed.fields | map("\(.field // "" | c) \"\(.text // "" | c)\"") | join(" · ")) ]
         else [] end)
      + (if $routine then [] else [ "step \(.step // "?" | c): button \"\(.label // "" | c)\"" ] + [ why_line ] end)
      + [ "id: \(.id)" ]
      + (if $routine
         then [ "Approve keeps this routine: it runs these steps, any send, post or payment among them, whenever it is replayed, until the steps change. Decline drops it." ]
         else [ "Approve runs exactly these steps, once, within \($ttl / 60 | floor) minutes. Decline drops the ask." ] end)
    | join("\n")' <<<"$1" 2>/dev/null
}

# The screenshot follows the ask, best-effort. Read AS THE SEAT (the path is the
# seat's to name, so root must not open it on the seat's behalf) and sent only if
# it is a PNG.
_owner_ask_cat_as() { # <user> <path>
  if [[ $EUID -eq 0 ]]; then runuser -u "$1" -- cat -- "$2"; else cat -- "$2"; fi
}
_owner_ask_post_photo() { # <token> <chat> <thread> <reply-to> <file> <caption>
  local -a a=(-F "chat_id=$2" -F "caption=$6" -F "photo=@$5;type=image/png")
  [[ -n "$3" ]] && a+=(-F "message_thread_id=$3")
  [[ -n "$4" ]] && a+=(-F "reply_to_message_id=$4")
  curl -fsS --max-time 20 "${a[@]}" "https://api.telegram.org/bot$1/sendPhoto" >/dev/null 2>&1
}
_owner_ask_screenshot() { # <request json>
  local shot tmp t i=0 chat thread mid
  [[ -z "${FIVEDIVE_NOTIFY_DRYRUN:-}" || "${FIVEDIVE_NOTIFY_DRYRUN}" == "0" ]] || return 0
  shot=$(jq -r '.screenshot // ""' <<<"$1" 2>/dev/null)
  [[ "$shot" == /* ]] || return 0
  tmp=$(mktemp) || return 0
  if _owner_ask_cat_as "$OA_SEAT" "$shot" 2>/dev/null | head -c 10485760 > "$tmp" \
     && [[ "$(head -c 8 "$tmp" | od -An -tx1 | tr -d ' \n')" == 89504e470d0a1a0a ]]; then
    local -a mids=()
    IFS=',' read -r -a mids <<<"${TASK_SEND_MESSAGE_IDS:-}"
    local IFS=','
    for t in ${TASK_SEND_TARGETS:-}; do
      chat="${t%%:*}" thread=""; [[ "$t" == *:* ]] && thread="${t#*:}"
      mid="${mids[$i]:-}"; i=$((i + 1))
      _owner_ask_post_photo "$TASK_CH_TOKEN" "$chat" "$thread" "$mid" "$tmp" "the page before the step — $OA_ID" || true
    done
  fi
  rm -f -- "$tmp"
}

# A seat's own run of `owner-ask browser` re-runs itself as root: through its full
# sudo grant, else (a standard seat, DIVE-11691) through the one `_owner_ask` line.
# 1 when the seat has neither: the ask then stays on the shell.
_owner_ask_escalate() { # <abs request file>
  local -a j=()
  (( JSON_MODE )) && j=(--json)
  if sudo -n -l 5dive owner-ask browser "$1" >/dev/null 2>&1; then
    exec sudo -n 5dive "${j[@]}" owner-ask browser "$1"
  fi
  _owner_ask_seat_grant || return 1
  local id="${1##*/}" out=text rc=0
  (( JSON_MODE )) && out=json
  _owner_ask_cross send "${id%.json}" "$out" || rc=$?
  (( rc == 0 )) || mark_reported
  exit "$rc"
}

# DIVE-11691 — A STANDARD SEAT SENDS ITS OWN ASK. Its sudoers held neither
# `owner-ask browser` nor `task need`, so its ask never reached the owner by either
# route (box report 4803). It now holds one exact line, `5dive _owner_ask`: no
# arguments, the request on stdin, the seat from SUDO_UID. Two operations:
#   send  <ask id> <text|json>    owner-ask browser, for this seat's own ask
#   bind  <ident> <ask id>        put that ask on an open approval gate it filed
# Neither approves anything, and neither prints the proof: `owner-ask tap` and
# `browser approve` are not reachable from here.
_owner_ask_seat_grant() {
  _owner_ask_is_root && return 1
  sudo -n -l /usr/local/bin/5dive _owner_ask >/dev/null 2>&1
}
_owner_ask_cross() { # <operation> <argument>… — one per line
  printf '%s\n' "$@" | sudo -n /usr/local/bin/5dive _owner_ask
}
cmd_owner_ask_delegated() {
  _gate_is_root || fail "$E_PERMISSION" "_owner_ask is a privileged internal primitive (reachable only through the exact-path NOPASSWD grant)."
  [[ $# -eq 0 ]] || fail "$E_USAGE" "_owner_ask takes no arguments (the request is read from stdin, the seat from the sudo caller)."
  local ruid="${SUDO_UID:-}" seat op="" a="" b="" ask d
  [[ "$ruid" =~ ^[0-9]+$ && "$ruid" != 0 ]] || fail "$E_AUTH_REQUIRED" "_owner_ask requires sudo from an agent seat."
  seat=$(_gate_uid_to_agent "$ruid")
  [[ -n "$seat" ]] || fail "$E_AUTH_REQUIRED" "_owner_ask caller uid ${ruid} is not an agent seat."
  IFS= read -r op || true
  IFS= read -r a || true
  IFS= read -r b || true
  case "$op" in
    send) ask="$a"; [[ "$b" == json ]] && JSON_MODE=1 ;;
    bind) ask="$b"; [[ "$a" =~ ^[A-Za-z]+-[0-9]+$ ]] || fail "$E_VALIDATION" "_owner_ask: expected a task ident on stdin." ;;
    *) fail "$E_VALIDATION" "_owner_ask allows only send or bind." ;;
  esac
  [[ "$ask" =~ ^[a-z_][a-z0-9._-]*-[0-9a-f]{12}$ ]] || fail "$E_VALIDATION" "_owner_ask: expected a browser ask id on stdin."
  if [[ "${ask%-*}" != "agent-${seat}" ]]; then
    _task_store_audit_log "owner ask $op" refused 1 -- "ask=$ask" "seat=$seat" "detail=another seat's ask" || true
    fail "$E_PERMISSION" "${seat} cannot use ${ask%-*}'s browser ask: $(_owner_ask_own_hint "$ask")"
  fi
  if [[ "$op" == send ]]; then
    d=$(_owner_ask_dir_of "agent-${seat}") || fail "$E_NOT_FOUND" "no seat agent-${seat} on this box"
    _task_store_audit_log "owner ask send" ok 0 -- "ask=$ask" "seat=$seat" || true
    _owner_ask_browser "$d/$ask.json"
    return 0
  fi
  tasks_db_init
  local ident="${a^^}" row id open type filer
  row=$(db "SELECT id||x'1f'||
                   CASE WHEN need_type IS NOT NULL AND need_answered_at IS NULL
                          AND status NOT IN ('done','cancelled') THEN 1 ELSE 0 END||x'1f'||
                   COALESCE(need_type,'')||x'1f'||COALESCE(gate_filed_by,'')
            FROM tasks WHERE ident=$(sqlq "$ident") LIMIT 1;" 2>/dev/null) || row=""
  [[ -n "$row" ]] || fail "$E_NOT_FOUND" "no task $ident."
  IFS=$'\x1f' read -r id open type filer <<<"$row"
  [[ "$open" == 1 ]] || fail "$E_CONFLICT" "$ident has no open gate to put a browser ask on."
  [[ "$type" == approval ]] || fail "$E_VALIDATION" "$ident's gate is a ${type} gate: a browser ask goes on an approval gate."
  if [[ "$filer" != "$seat" ]]; then
    _task_store_audit_log "owner ask bind" refused 1 -- "task=$ident" "ask=$ask" "seat=$seat" "detail=gate filed by ${filer:-nobody on record}" || true
    fail "$E_PERMISSION" "$ident's gate was filed by ${filer:-nobody on record}, not ${seat}."
  fi
  _owner_ask_gate_bind "$id" "$ident" "$ask"
  _task_store_audit_log "owner ask bind" ok 0 -- "task=$ident" "ask=$ask" "seat=$seat" || true
}

# An ask belongs to the seat whose browser stopped, on purpose. What does work:
_owner_ask_own_hint() { # <ask id>
  printf 'only %s can. It files it itself: 5dive task need <its row> --type=approval --browser-ask=%s --ask="<what it will send or pay, and to whom>?"' "${1%-*}" "$1"
}

_owner_ask_not_sent() { # <reason>
  if (( JSON_MODE )); then
    jq -cn --arg id "$OA_ID" --arg r "$1" '{ok:true, data:{sent:false, id:$id, reason:$r}}'
  else
    printf 'not sent to the owner: %s\n' "$1"
  fi
  return 0
}

# DIVE-10009 — NO TELEGRAM IS NOT NO OWNER. A seat with no paired bot, and the
# lead seat `claude` (which never has one), stopped here with "not sent" while the
# owner sat in the 5dive app (box report 2201). So the ask goes out as a plain
# note by the route `agent send owner` takes (_owner_note_send: the app chat on a
# linked box), but never into the box inbox: the note points at an app screen, so
# with no app it says not sent, as before. No Approve / Decline on it: the owner
# decided a payment is answered on the Browser card itself, so the note names that
# screen. It is sent once per ask (owner_asked_via), and only a note that went out
# is recorded.
_owner_ask_note() { # <agent name> <why there is no Telegram route>
  local name="$1" why="$2" body prior text out via
  body=$(_owner_ask_cat_as "$OA_SEAT" "$OA_DIR/$OA_ID.json" 2>/dev/null)
  prior=$(jq -r '.owner_asked_via // ""' <<<"$body" 2>/dev/null)
  if [[ "$prior" == app ]]; then
    _owner_ask_note_said app "$why" "already sent to the owner in the 5dive app chat; not sent again"; return 0
  fi
  _owner_app_linked || { _owner_ask_not_sent "$why"; return 0; }
  text=$(jq -r --arg n "$name" "$OWNER_ASK_WHY_JQ"'
    def c: tostring | gsub("[\\p{Cc}\\p{Cf}]"; " ") | if length > 200 then .[0:200] + "…" else . end;
    (.payload // {}) as $p
    | (.typed.fields | if type == "array" then . else [] end) as $tf
    | (if (.source // "") == "phone-routine" then "save a phone routine"
       else ({send: "send a message", pay: "pay or place an order", publish: "post or publish", delete: "delete something", sign: "sign a document with your signature", document: "use one of your saved documents"}[.class // ""]
             // "do something only you can allow") end) as $verb
    | ([ $p | to_entries[] | select(.value != null and .value != "")
         | "\({first_line: "first line"}[.key] // .key | c): \(.value | if type == "array" then map(tostring) | join(", ") else . end | c)" ]
       | if length > 0 then join("; ")
         elif ($tf | length) > 0
         then "the page did not show it; what the agent typed: " + ($tf | map("\(.field // "" | c) \"\(.text // "" | c)\"") | join(" · "))
         else "the page did not show what it will do" end) as $what
    | "\($n | c) is waiting for your OK: \($verb) on \(.site // "?" | c): \($what). \([ why_line + " " ] | join(""))Approve or decline it in Browser › Waiting for you."' \
    <<<"$body" 2>/dev/null)
  [[ -n "$text" ]] || text="${name} is waiting for your OK on a browser step. Approve or decline it in Browser › Waiting for you."
  # A subshell: _owner_note_send `fail`s (exits) on what it cannot send.
  out=$( JSON_MODE=1; _owner_note_send "$name" "$text" chat-only 2>/dev/null ) || out=""
  via=$(jq -r '.data.via // ""' <<<"$out" 2>/dev/null)
  [[ "$via" == app ]] || { _owner_ask_not_sent "${why}; the 5dive app did not take the note either"; return 0; }
  _owner_ask_rewrite '. + {owner_asked_at: $at, owner_asked_via: $v}' --arg v "$via" --argjson at "$(date +%s)" \
    || warn "ask ${OA_ID}: the note went out by ${via}, but could not be recorded on the ask (a re-run sends it again)"
  _owner_ask_note_said app "$why" "sent to the owner in the 5dive app chat"
}
_owner_ask_note_said() { # <via> <why no Telegram> <what happened>
  if (( JSON_MODE )); then
    jq -cn --arg id "$OA_ID" --arg v "$1" --arg w "$2" '{ok:true, data:{sent:true, id:$id, via:$v, buttons:false, no_telegram:$w}}'
  else
    printf '%s (no Telegram: %s). No buttons on it: they approve or decline it in Browser › Waiting for you.\n' "$3" "$2"
  fi
}

_owner_ask_browser() {
  local f="" a
  for a in "$@"; do
    case "$a" in
      -*) fail "$E_USAGE" "unknown flag: $a" ;;
      *) [[ -z "$f" ]] || fail "$E_USAGE" "usage: 5dive owner-ask browser <request-file>"; f="$a" ;;
    esac
  done
  [[ -n "$f" ]] || fail "$E_USAGE" "usage: 5dive owner-ask browser <request-file>"
  if ! _owner_ask_is_root; then
    local abs; abs=$(realpath -e -- "$f" 2>/dev/null) || fail "$E_NOT_FOUND" "no such request file: $f"
    _owner_ask_escalate "$abs" \
      || _owner_ask_not_sent "the owner's proof is written as root and this seat has no sudo grant for owner-ask (an update of the 5dive CLI adds it); the ask stays on the shell (sudo 5dive browser approve <id>)"
    return 0
  fi
  _owner_ask_load "$f"
  # A seat asks for itself. sudo stamps SUDO_USER truthfully at EUID 0.
  if _owner_ask_other_seat "$OA_SEAT"; then
    fail "$E_PERMISSION" "$SUDO_USER cannot send ${OA_SEAT}'s ask: $(_owner_ask_own_hint "$OA_ID")"
  fi
  local name="${OA_SEAT#agent-}"
  # DIVE-7558: on a local-only box the ask is shown in that agent's office-chat
  # thread, never sent to Telegram. The Approve tap is a Telegram button bound to
  # a root nonce, which the office chat does not carry yet, so the approval
  # itself stays on the server and the ask reports not-sent.
  if local_only_on; then
    local lo_body lo_text
    lo_body=$(_owner_ask_cat_as "$OA_SEAT" "$OA_DIR/$OA_ID.json" 2>/dev/null)
    lo_text=$(_owner_ask_text "$lo_body" "$name")
    local_chat_notice "$name" "${lo_text:-${name} asks for your approval} (approve on the server: sudo 5dive browser approve ${OA_ID})" \
      && { _owner_ask_not_sent "local-only: shown in the office chat; approve with sudo 5dive browser approve ${OA_ID}"; return 0; }
    _owner_ask_not_sent "local-only: the office chat did not take the ask (sudo 5dive local status)"; return 0
  fi
  _owner_ask_route_up "$name" || { _owner_ask_note "$name" "$OA_ROUTE_WHY"; return 0; }

  local nonce hash body text markup on=""
  [[ "${TASK_CH_AGENT:-$name}" == "$name" ]] || on=", on ${TASK_CH_AGENT}'s bot,"
  nonce=$(_human_nonce_mint) || { _owner_ask_not_sent "could not mint the owner's proof"; return 0; }
  hash=$(_human_nonce_sha "$nonce")
  [[ "$hash" =~ ^[0-9a-f]{64}$ ]] || { _owner_ask_not_sent "could not hash the owner's proof"; return 0; }
  # The hash lands BEFORE the send, so a tap can never arrive ahead of it. A send
  # that then fails leaves a hash whose nonce nobody holds, which refuses nothing
  # the owner can do from the shell.
  _owner_ask_rewrite '. + {nonce_hash: $h, owner_asked_at: $at}' --arg h "$hash" --argjson at "$(date +%s)" \
    || { _owner_ask_not_sent "could not write the owner's proof into $OA_DIR/$OA_ID.json"; return 0; }
  # Read back as the seat, like the rewrite: the seat can swap the file again.
  body=$(_owner_ask_cat_as "$OA_SEAT" "$OA_DIR/$OA_ID.json" 2>/dev/null)
  text=$(_owner_ask_text "$body" "$name")
  [[ -n "$text" ]] || text="🌐 ${name} asks for your approval — id: ${OA_ID}"
  markup=$(jq -cn --arg a "bap:${OA_HEX}:${nonce}" --arg d "bdn:${OA_HEX}:${nonce}" \
    '{inline_keyboard: [[{text: "✅ Approve", callback_data: $a}, {text: "❌ Decline", callback_data: $d}]]}')
  _task_send_gate_owner "$text" "$markup" "" "$OA_OWNER_HID"
  if [[ "${TASK_SEND_DELIVERED:-0}" != "1" ]]; then
    _owner_ask_not_sent "the Telegram send to the owner was not confirmed"
    return 0
  fi
  _owner_ask_screenshot "$body"
  if (( JSON_MODE )); then
    jq -cn --arg id "$OA_ID" --arg t "${TASK_SEND_TARGETS:-}" '{ok:true, data:{sent:true, id:$id, targets:$t}}'
  else
    printf 'sent to the owner on Telegram%s with Approve / Decline (%s) — their tap answers it; nothing runs before then.\n' "$on" "${TASK_SEND_TARGETS:-}"
  fi
}

# A refused tap is logged (the audit row carries the reason, never the nonce) and
# answered with the reason, which the listener shows the tapper.
_owner_ask_refuse() { # <reason>
  AUDIT_ARGS+=("refused=$1")
  fail "$E_PERMISSION" "$1"
}

_owner_ask_run() { # <seconds> <5dive args…> — the CLI, from root, as the row it answers says
  local t="$1"; shift
  timeout "$t" sudo -n 5dive "$@"
}
_owner_ask_browser_approve() { # <id> <nonce> [--deny]
  _owner_ask_run 20 browser approve "$1" "--human-proof=$2" ${3:+"$3"}
}
_owner_ask_wake() { # <agent name> <message>
  _owner_ask_run 15 agent send "$1" "--message=$2" >/dev/null 2>&1
}

_owner_ask_tap() {
  local data="" uid="" a
  for a in "$@"; do
    case "$a" in
      --tap-uid=*) uid="${a#*=}" ;;
      -*) fail "$E_USAGE" "unknown flag: $a" ;;
      *) [[ -z "$data" ]] || fail "$E_USAGE" "usage: 5dive owner-ask tap <bap|bdn>:<12 hex>:<32 hex> --tap-uid=<id>"; data="$a" ;;
    esac
  done
  [[ "$data" =~ ^(bap|bdn):([0-9a-f]{12}):([0-9a-f]{32})$ ]] \
    || fail "$E_VALIDATION" "not an owner-ask button (want bap|bdn:<12 hex>:<32 hex>)"
  local kind="${BASH_REMATCH[1]}" hex="${BASH_REMATCH[2]}" nonce="${BASH_REMATCH[3]}"
  AUDIT_ARGS=("button=${kind}:${hex}" "tap_uid=${uid}")
  [[ "$uid" =~ ^-?[0-9]{1,20}$ ]] || fail "$E_USAGE" "--tap-uid=<telegram user id> is required"
  _owner_ask_is_root || fail "$E_PERMISSION" "owner-ask tap runs as root (sudo 5dive owner-ask tap …)"

  # One tap at a time: the check and the spend below must not interleave.
  local lock="${STATE_DIR:-/var/lib/5dive}/owner-ask.lock" fd
  exec {fd}>>"$lock" && flock -w 10 "$fd" || fail "$E_GENERIC" "cannot take $lock"

  _owner_ask_find "$hex" \
    || _owner_ask_refuse "no pending ask ${hex}: it was already answered, spent or expired — nothing was authorised"
  AUDIT_ARGS+=("id=${OA_ID}")
  local name="${OA_SEAT#agent-}" req="$OA_DIR/$OA_ID.json"
  _owner_ask_route_up "$name" || _owner_ask_refuse "no owner route for ${name}: ${OA_ROUTE_WHY}"
  grep -qxF -- "$uid" <<<"$OA_OWNER_TG" || _owner_ask_refuse "only the box owner can answer ask ${OA_ID}"

  local want asked
  [[ "$(stat -c %u -- "$req" 2>/dev/null)" == "$(_owner_ask_granter_uid)" ]] \
    || _owner_ask_refuse "ask ${OA_ID} carries no owner proof (it was never sent to the owner)"
  want=$(jq -r '.nonce_hash // ""' "$req" 2>/dev/null)
  [[ "$want" =~ ^[0-9a-f]{64}$ ]] || _owner_ask_refuse "ask ${OA_ID} was already answered — this button is spent"
  _gate_proof_ct_equal "$(_human_nonce_sha "$nonce")" "$want" \
    || _owner_ask_refuse "this button is stale: a newer ask for ${OA_ID} replaced it"
  asked=$(jq -r '.asked_at // 0 | floor' "$req" 2>/dev/null)
  [[ "$asked" =~ ^[0-9]+$ ]] && (( asked + OWNER_ASK_TTL > $(date +%s) )) \
    || _owner_ask_refuse "ask ${OA_ID} expired — nothing was authorised; ask again"

  local answer="approved" out
  [[ "$kind" == bdn ]] && answer="declined"
  if [[ "$answer" == approved ]]; then
    out=$(_owner_ask_browser_approve "$OA_ID" "$nonce" 2>&1) || fail "$E_GENERIC" "browser approve failed for ${OA_ID}: ${out##*$'\n'}"
    # Spent: the grant is written, so this proof must not grant twice.
    _owner_ask_rewrite 'del(.nonce_hash) + {owner_answer: $a, owner_answered_at: $at}' \
      --arg a "$answer" --argjson at "$(date +%s)" || warn "ask ${OA_ID}: could not mark the proof spent"
    local woke="The owner APPROVED browser ask ${OA_ID} on Telegram. Re-run the waiting act with --approved=${OA_ID}."
    [[ "$(jq -r '.source // ""' "$req" 2>/dev/null)" == phone-routine ]] \
      && woke="The owner APPROVED phone routine ask ${OA_ID} on Telegram. The routine is kept: 5dive phone replay <name> runs it now."
    _owner_ask_wake "$name" "$woke" \
      || warn "could not wake ${name}"
  else
    # --deny removes the request, and the proof with it.
    out=$(_owner_ask_browser_approve "$OA_ID" "$nonce" --deny 2>&1) || fail "$E_GENERIC" "browser approve --deny failed for ${OA_ID}: ${out##*$'\n'}"
    if [[ -f "$req" ]]; then
      _owner_ask_rewrite 'del(.nonce_hash) + {owner_answer: $a, owner_answered_at: $at}' \
        --arg a "$answer" --argjson at "$(date +%s)" || warn "ask ${OA_ID}: could not mark the proof spent"
    fi
    _owner_ask_wake "$name" "The owner DECLINED browser ask ${OA_ID} on Telegram. Do not re-run it." \
      || warn "could not wake ${name}"
  fi
  AUDIT_ARGS+=("answer=${answer}")
  ok "${answer}: ${OA_ID}" '{result: $r, id: $id, seat: $s}' --arg r "$answer" --arg id "$OA_ID" --arg s "$OA_SEAT"
}

# ── DIVE-7164 — ONE OWNER YES, AND A REPLY THAT REACHES THE OWNER ──────────────
#
# Two gaps from the Dropshipping trial's clean rerun (DIVE-6902), both on a
# self-hosted box with no chat channel.
#
# ONE YES. The owner said yes on the row's gate, and the browser then stopped
# again for its own approval, which only a shell user could give: two yeses for
# one step. A gate filed with `task need <row> --type=approval --browser-ask=<id>`
# is now that approval. Filing writes a fresh proof's sha256 into the browser's
# request as root (the same rewrite `owner-ask browser` does) and keeps the proof
# in a root-only file beside the row. When the gate is answered "yes" by a
# PERSON — need_answered_by human:* with a tap's nonce, an on-box human login or
# a drop link as its evidence, never a lead's or a cited chat's — the CLI runs
# `browser approve <id> --human-proof=<proof>` and wakes the seat. A "no" runs
# --deny. Anything else leaves the ask as it was and says so.
#
# THE REPLY. An agent answering the owner had nowhere to write: `agent send` takes
# an agent name, and the owner is not one, so its answer to an `agent send
# --from=owner` landed only in its own transcript. `5dive agent send owner <text>`
# now reaches the owner where they read: the 5dive app chat on a box linked to the
# app, else the seat's Telegram, else the owner's inbox on this box, printed at
# their next login (task inbox --login) and by `5dive task inbox --messages`.

_owner_gate_dir() { printf '%s/owner-ask-gates' "${STATE_DIR:-/var/lib/5dive}"; }

# _owner_ask_gate_needs <browser ask id> — checked before the gate is written:
# the ask is live and the caller's own. Prints the capability the gate declares.
_owner_ask_gate_needs() {
  local ask="$1" d cls me=""
  # DIVE-11691: a seat without root checks its own ask as itself and binds it through
  # the `_owner_ask` line. No line: refused here, before any gate is written.
  if ! _owner_ask_is_root; then
    me=$(_gate_uid_to_agent "$(_gate_caller_uid)")
    [[ -n "$me" ]] || fail "$E_PERMISSION" "--browser-ask needs root (sudo 5dive task need …)"
    _owner_ask_seat_grant || fail "$E_PERMISSION" "--browser-ask: this seat has no sudo grant to put a browser ask on a gate (an update of the 5dive CLI adds it). No gate was filed. The owner can approve it on the server: sudo 5dive browser approve ${ask}"
  fi
  # DIVE-10009: the lead seat `claude` (claude-<12 hex>) too; _owner_ask_load checks it is a seat.
  [[ "$ask" =~ ^([a-z_][a-z0-9._-]*)-([0-9a-f]{12})$ ]] \
    || fail "$E_VALIDATION" "--browser-ask takes the id a browser stop printed (<seat>-<12 hex>), not '$ask'"
  local seat="${BASH_REMATCH[1]}"
  if [[ -n "$me" && "$seat" != "agent-$me" ]]; then
    fail "$E_PERMISSION" "agent-$me cannot put ${seat}'s browser ask on a gate: $(_owner_ask_own_hint "$ask")"
  fi
  if _owner_ask_other_seat "$seat"; then
    fail "$E_PERMISSION" "$SUDO_USER cannot put ${seat}'s browser ask on a gate: $(_owner_ask_own_hint "$ask")"
  fi
  d=$(_owner_ask_dir_of "$seat") || fail "$E_NOT_FOUND" "no seat ${seat} on this box"
  ( _owner_ask_load "$d/$ask.json" ) >/dev/null || fail "$E_NOT_FOUND" "no pending browser ask $ask (it was already answered, or never asked)"
  cls=$(_owner_ask_cat_as "$seat" "$d/$ask.json" 2>/dev/null | jq -r '.class // ""' 2>/dev/null)
  if [[ "$cls" == pay ]]; then printf 'spend_authority'; else printf 'human_tap'; fi
}

# _owner_ask_gate_bind <task id> <ident> <browser ask id> — run by `task need` as
# root, after the gate is written, or by a seat through its `_owner_ask` line.
# Prints one line for the filer.
_owner_ask_gate_bind() {
  local id="$1" ident="$2" ask="$3" dir nonce hash
  _owner_ask_is_root || { _owner_ask_cross bind "$ident" "$ask"; return; }
  [[ "$ask" =~ ^([a-z_][a-z0-9._-]*)-([0-9a-f]{12})$ ]] \
    || fail "$E_VALIDATION" "--browser-ask takes the id a browser stop printed (<seat>-<12 hex>), not '$ask'"
  local seat="${BASH_REMATCH[1]}"
  # A seat binds only its own ask: sudo stamps SUDO_USER truthfully at EUID 0.
  if _owner_ask_other_seat "$seat"; then
    fail "$E_PERMISSION" "$SUDO_USER cannot put ${seat}'s browser ask on a gate: $(_owner_ask_own_hint "$ask")"
  fi
  local d; d=$(_owner_ask_dir_of "$seat") || fail "$E_NOT_FOUND" "no seat $seat on this box"
  _owner_ask_load "$d/$ask.json"
  nonce=$(_human_nonce_mint) || fail "$E_GENERIC" "could not mint the owner's proof"
  hash=$(_human_nonce_sha "$nonce")
  [[ "$hash" =~ ^[0-9a-f]{64}$ ]] || fail "$E_GENERIC" "could not hash the owner's proof"
  _owner_ask_rewrite '. + {nonce_hash: $h, gate: $g}' --arg h "$hash" --arg g "$ident" \
    || fail "$E_GENERIC" "could not write the owner's proof into $OA_DIR/$OA_ID.json"
  dir=$(_owner_gate_dir)
  # 711: a non-root `task answer` can see THAT a gate carries an ask (to warn), never read it.
  ( umask 077; mkdir -p -- "$dir" && chmod 711 -- "$dir" \
      && jq -nc --arg a "$OA_ID" --arg s "$OA_SEAT" --arg n "$nonce" --arg i "$ident" \
           '{ask:$a, seat:$s, nonce:$n, ident:$i}' > "$dir/$id.json" ) \
    || fail "$E_GENERIC" "could not record the browser ask on $ident"
  # A TYPED YES APPROVES NOTHING (DIVE-9502, Y9): "the owner's yes approves it" was
  # read as a yes in chat, so the owner typed one, the gate stayed pending and nobody
  # told them to tap. Say which yes counts, and what to do with a typed one (DIVE-8643).
  printf 'browser ask %s is on this gate: the owner approves by pressing Approve (or Yes) on the card, once, and you are told to re-run with --approved=%s\n' "$OA_ID" "$OA_ID"
  printf 'A typed yes in chat does not approve. If they answer in chat, cite that message on the gate (5dive task answer %s yes --channel-msg=<message_id> --channel-proof=<chat_id>) and they are sent the buttons again.\n' "$ident"
}

# DIVE-8643 — AN ANSWER THAT CANNOT APPROVE THE ASK STILL REACHES THE OWNER.
# The owner typed «да» to the seat's Telegram; the seat cited it (channel-session),
# the gate read answered, and the ask stayed open by design (Y9: a cited chat must
# never approve a payment). The seat's re-run then hit "approval has not been
# given", the owner had nothing left to tap, and the row sat until the 30-minute
# page-read window let the send through on its own (box report 1096). Now the
# refusal hands the owner the ask's own Approve / Decline buttons (`owner-ask
# browser`: a fresh nonce, the same card a stop sends), so one tap settles it and
# wakes the seat, and the seat is told which of the two happened. Nothing is
# approved here: only the owner's tap, carrying that nonce, does. The gate's proof
# is dropped either way: a re-sent card replaced its hash, and a re-filed gate
# binds a fresh one.
_owner_ask_gate_card() { # <gate file> <ident> <ask id> <seat> <why the answer did not count>
  local f="$1" ident="$2" ask="$3" seat="$4" why="$5" d out msg name="${4#agent-}"
  rm -f -- "$f"
  [[ "$ask" == "$seat"-* && "$ask" =~ -[0-9a-f]{12}$ ]] && _owner_ask_seat_ok "$seat" || return 0   # DIVE-10009: `claude` too
  d=$(_owner_ask_dir_of "$seat") || return 0
  # A subshell: owner-ask browser `fail`s (exits) on an ask that is gone.
  out=$( JSON_MODE=0; _owner_ask_browser "$d/$ask.json" 2>&1 ) || out="not sent to the owner: ${out##*$'\n'}"
  if [[ "$out" == "sent to the owner in the 5dive app chat"* || "$out" == "already sent to the owner in the 5dive app chat"* ]]; then
    # DIVE-10009: no Telegram, so no buttons: the app note names the Browser screen.
    step "$ident: the answer did not approve browser ask $ask ($why); the owner was told in the 5dive app chat to answer it in Browser › Waiting for you"
    msg="The owner's answer on ${ident} did not approve browser ask ${ask} (${why}). They were told in the 5dive app chat to approve or decline it in Browser › Waiting for you. Do not re-run the act or file another gate for it before then."
  elif [[ "$out" == "sent to the owner"* ]]; then
    step "$ident: the answer did not approve browser ask $ask ($why), so the owner was sent its Approve / Decline buttons"
    msg="The owner's answer on ${ident} did not approve browser ask ${ask} (${why}). They were just sent its Approve / Decline buttons: their tap wakes you. Do not re-run the act or file another gate for it before then."
  else
    out="${out#not sent to the owner: }"
    warn "$ident: browser ask $ask is still open and nothing reached the owner to tap (${out##*$'\n'})"
    msg="The owner's answer on ${ident} did not approve browser ask ${ask} (${why}), and nothing reached them to tap (${out##*$'\n'}). Put it back on the row: 5dive task need ${ident} --type=approval --browser-ask=${ask} --ask=\"<what it will send or pay, and to whom>?\" and ask them to press Approve on that card: a typed reply does not approve a browser step."
  fi
  _owner_ask_wake "$name" "$msg" || warn "could not wake ${name}"
  return 0
}

# _owner_ask_gate_settle <task id> <ident> <answer> — run by `task answer` after
# the answer is stored. Silent when the gate carries no browser ask.
_owner_ask_gate_settle() {
  local id="$1" ident="$2" value="$3" f row by ev verdict out w
  f="$(_owner_gate_dir)/$id.json"
  [[ -f "$f" && ! -L "$f" ]] || return 0
  if ! _owner_ask_is_root; then
    warn "$ident: the gate is answered, but its browser ask is still open: only root settles it. The owner approves it with: sudo 5dive browser approve <the ask id the stop printed>"
    return 0
  fi
  row=$(db "SELECT COALESCE(need_answered_by,'')||x'1f'||COALESCE(human_evidence,'') FROM tasks WHERE id=${id};" 2>/dev/null) || row=""
  IFS=$'\x1f' read -r by ev <<<"$row"
  w=$(printf '%s' "$value" | tr '[:upper:]' '[:lower:]' | sed -E 's/^[^a-z]*//; s/[^a-z].*$//')
  case "$w" in
    yes|y|ok|okay|approve|approved|allow|allowed|go) verdict=approve ;;
    no|n|deny|denied|decline|declined|reject|rejected|stop) verdict=deny ;;
    *) verdict="" ;;
  esac
  local ask seat nonce
  ask=$(jq -r '.ask // ""' "$f" 2>/dev/null); seat=$(jq -r '.seat // ""' "$f" 2>/dev/null); nonce=$(jq -r '.nonce // ""' "$f" 2>/dev/null)
  # DIVE-10780: `owner-app` is the owner's own Approve on the 5dive app's Tasks
  # card (DIVE-10673: admitted only from the box's reporter unit, on an open
  # non-secret gate). It was missing here, so on a box whose owner answers in the
  # app the Approve read "You approved" and the browser ask stayed blocked.
  if [[ "$by" != human:* || ! "+${ev}+" =~ \+(nonce|sudo-uid|drop-link|owner-app)\+ ]]; then
    warn "$ident: browser ask $ask was NOT approved — only the owner's own answer approves a browser step (this one: ${by:-unrecorded}, evidence ${ev:-none}). The ask stays open: sudo 5dive browser approve $ask"
    [[ "$verdict" == deny ]] || _owner_ask_gate_card "$f" "$ident" "$ask" "$seat" "it came as ${ev:-an answer with no proof}, which approves no browser step"
    return 0
  fi
  if [[ -z "$verdict" ]]; then
    warn "$ident: the answer is neither a yes nor a no, so browser ask $ask was left as it was. The owner approves it with: sudo 5dive browser approve $ask"
    _owner_ask_gate_card "$f" "$ident" "$ask" "$seat" "it was neither a yes nor a no"
    return 0
  fi
  local -a deny=()
  [[ "$verdict" == deny ]] && deny=(--deny)
  if out=$(_owner_ask_browser_approve "$ask" "$nonce" "${deny[@]}" 2>&1); then
    rm -f -- "$f"
    if [[ "$verdict" == approve ]]; then
      step "$ident: the owner's yes approved browser ask $ask — once, for exactly those steps"
      _owner_ask_wake "${seat#agent-}" "The owner said yes on ${ident}, which approves browser ask ${ask}. Re-run the waiting act with --approved=${ask}." \
        || warn "could not wake ${seat#agent-}"
    else
      step "$ident: the owner's no declined browser ask $ask"
      _owner_ask_wake "${seat#agent-}" "The owner said no on ${ident}, which declines browser ask ${ask}. Do not re-run it." \
        || warn "could not wake ${seat#agent-}"
    fi
  else
    warn "$ident: browser approve failed for ${ask}: ${out##*$'\n'}"
  fi
  return 0
}

# ---- the reply ------------------------------------------------------------------

# Is this box linked to the 5dive app? Sets OWNER_APP_API and OWNER_APP_TOKEN.
_owner_app_linked() {
  local env api tok mark="${FIVEDIVE_CHAT_ONLY_MARK:-/etc/5dive/chat-only}"
  OWNER_APP_API="" OWNER_APP_TOKEN=""
  env=$(_sp_connectord_env)
  _box_key_readable "$env" || return 1
  tok=$(_box_api_key_for "$env") || tok=""
  [[ -n "$tok" ]] || return 1
  api=$(sed -n 's/^API=//p' "$mark" 2>/dev/null | head -n 1)
  [[ "$api" =~ ^https?://[A-Za-z0-9.:-]+(/[A-Za-z0-9._/-]*)?$ ]] || api=$(_dash_relay_api_base)
  OWNER_APP_API="${api%/}" OWNER_APP_TOKEN="$tok"
}

# DIVE-11666: an encrypted app chat refuses a message the box did not seal, and
# only the seat's own chat plugin seals: hand it the text through its outbox,
# written AS the seat (never root into a seat's folder). rc 1: no chat plugin.
_owner_note_as() { runuser -u "agent-$1" -- "${@:2}"; }  # <agent name> <cmd…>
_owner_note_seal() { # <agent name> <text>
  local home; home=$(getent passwd "agent-$1" | cut -d: -f6)
  [[ -n "$home" ]] || return 1
  # shellcheck disable=SC2016
  jq -nc --arg t "$2" '{source:"dashboard", chat_id:"dashboard", text:$t}' \
    | _owner_note_as "$1" /bin/bash -c 'umask 077
        d="$1/.codex/channels/dispatcher/outbox/dashboard"
        if [[ ! -d "$d" ]]; then [[ -d "$1/.claude/channels/dashboard" ]] || exit 1; d="$1/.claude/channels/dashboard/notice-outbox"; fi
        mkdir -p -- "$d" || exit 1
        cat >"$d/.$2.tmp" || exit 1
        mv -f -- "$d/.$2.tmp" "$d/$2"' _ "$home" "owner-note-$(date +%s%N)-$$.json"
}

# DIVE-11963 — AN OWNER WHO LIVES IN TELEGRAM. Every server is linked to the app, so
# the app chat took every message and counted as sent, and an owner who never opens
# the app never read a word from an agent with no bot (Root). So such an agent's message
# also goes out on its manager's or lead's bot (_owner_ask_route_up), when the owner has
# not used the app for OWNER_AWAY_SECS. The app says when that was, in its answer to the
# same send (owner_active_at); no date is "cannot tell", and then Telegram gets it too.
# With several people on record that date is the account holder's, so it speaks for
# this agent's owner only where they are the one named `owner` (5dive people).
OWNER_AWAY_SECS=259200   # 3 days
_owner_note_in_app() { # <owner_active_at, ISO or empty> — did this agent's owner use the app lately? 0 yes, 1 no, 2 cannot tell
  local at now role
  [[ "$1" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z$ ]] || return 2
  at=$(date -d "$1" +%s 2>/dev/null) && now=$(date +%s) || return 2
  if [[ -n "$OA_OWNER_HID" && "$(db "SELECT COUNT(*) FROM humans;" 2>/dev/null)" != 1 ]]; then
    role=$(db "SELECT COALESCE(role,'') FROM humans WHERE id=$(sqlq "$OA_OWNER_HID");" 2>/dev/null) || role=""
    [[ "$role" == owner ]] || return 2
  fi
  (( now - at < OWNER_AWAY_SECS )) || return 1
  return 0
}

# The finding fits the message, the whole report is a file under it: the owner reads
# this on a phone and has no other copy. The short part is the first paragraph.
OWNER_NOTE_SHORT=900
_owner_note_short() { # <text>
  local t="$1" p
  p="${t#"${t%%[![:space:]]*}"}"; p="${p%%$'\n\n'*}"
  (( ${#p} <= OWNER_NOTE_SHORT )) || p="${p:0:OWNER_NOTE_SHORT}…"
  printf '%s' "$p"
}
_owner_note_post_file() { # <token> <chat> <thread> <reply-to> <file> <name>
  local -a a=(--form-string "chat_id=$2" -F "document=@$5;type=text/plain;filename=$6")
  [[ -n "$3" ]] && a+=(--form-string "message_thread_id=$3")
  [[ -n "$4" ]] && a+=(--form-string "reply_to_message_id=$4")
  # The token stays off argv, where every account on the box could read it.
  curl -fsS --max-time 30 "${a[@]}" -K - >/dev/null 2>&1 <<<"url = \"https://api.telegram.org/bot$1/sendDocument\""
}
# Under the message that just went out, wherever it went. 1 = a chat did not get it.
_owner_note_file() { # <agent name> <text>
  local tmp t i=0 chat thread rc=0
  [[ -z "${FIVEDIVE_NOTIFY_DRYRUN:-}" || "${FIVEDIVE_NOTIFY_DRYRUN}" == "0" ]] || return 0
  [[ -n "${TASK_SEND_TARGETS:-}" ]] || return 1
  tmp=$(mktemp) || return 1
  printf '%s\n' "$2" > "$tmp"
  local -a mids=() to=()
  IFS=',' read -r -a mids <<<"${TASK_SEND_MESSAGE_IDS:-}"
  IFS=',' read -r -a to <<<"$TASK_SEND_TARGETS"
  for t in "${to[@]}"; do
    chat="${t%%:*}" thread=""; [[ "$t" == *:* ]] && thread="${t#*:}"
    _owner_note_post_file "$TASK_CH_TOKEN" "$chat" "$thread" "${mids[$i]:-}" "$tmp" "$1-$(date -u +%Y-%m-%d).txt" || rc=1
    i=$((i + 1))
  done
  rm -f -- "$tmp"
  return "$rc"
}

# The bot's own seat did not write this, and the owner may answer it there. It comes
# from the agent, not from the box: the quoted words are the agent's own. In the
# background: a busy lead must not hold up the send.
_owner_note_tell_lead() { # <bot seat> <agent name> <what was sent>
  local said; said=$(_gate_plain "${3//$'\n'/ }")
  (( ${#said} <= 300 )) || said="${said:0:300}…"
  ( _owner_ask_run 15 agent send "$1" "--from=$2" "--message=I have no Telegram, so my message to the owner went out through your bot: «${said}» Nothing to do now, and do not repeat it to them. If the owner answers it in your chat, pass their words on: 5dive agent send $2 \"<what they said>\"." ) </dev/null >/dev/null 2>&1 &
  disown 2>/dev/null || true
}

# The message on the first bot up the chain that reaches this agent's owner. Expects
# TASK_CH_* and OA_* from _owner_ask_route_up. Sets NOTE_FROM (the bot's seat) and
# NOTE_FILE_WHY (what to tell the agent when the report file did not go).
NOTE_FROM="" NOTE_FILE_WHY=""
_owner_note_via_lead() { # <agent name> <text>
  local name="$1" text="$2" short lead="$TASK_CH_AGENT"
  NOTE_FROM="" NOTE_FILE_WHY=""
  short="$text"
  (( ${#text} <= OWNER_NOTE_SHORT )) || short="$(_owner_note_short "$text")"
  local out="💬 ${name^}: ${short}"
  [[ "$short" == "$text" ]] || out+=$'\n\n'"The full report is in the file below."
  _task_send_gate_owner "$out" "" "" "$OA_OWNER_HID"
  [[ "${TASK_SEND_DELIVERED:-0}" == "1" ]] || return 1
  NOTE_FROM="$lead"
  if [[ "$short" != "$text" ]] && ! _owner_note_file "$name" "$text"; then
    NOTE_FILE_WHY=" The full report did NOT attach: send the rest in messages under ${OWNER_NOTE_SHORT} characters."
  fi
  _owner_note_tell_lead "$lead" "$name" "$short"
}

# _owner_note_send <agent name> <text> [chat-only] — root. One message from <agent>
# to the owner, by the first route that takes it; an agent with no bot of its own also
# reaches an owner who is on Telegram and not in the app (above). Prints where it went.
# chat-only (DIVE-10009, a browser ask's note) stays in the agent's own chats, and
# fails rather than fall back to the box inbox.
_owner_note_send() {
  local name="$1" text="$2" chat_only="${3:-}" body out code app=0 seen="" up=0 lately=1 away
  [[ "$name" =~ ^[a-z][a-z0-9-]{0,31}$ ]] || fail "$E_VALIDATION" "only an agent sends to the owner (send it from the agent's seat)"
  [[ -n "${text//[[:space:]]/}" ]] || fail "$E_USAGE" "message is empty"
  (( ${#text} <= 65536 )) || fail "$E_VALIDATION" "the message is over 64 KiB"
  # 1. The app chat, on a box linked to the app: the owner reads every agent there.
  if _owner_app_linked; then
    body=$(jq -nc --arg a "$name" --arg b "$text" '{agent:$a, body:$b, metadata:{}, owner_active:true}')
    out=$( (_dash_relay_call POST "${OWNER_APP_API}/server/messages/event" "$body" "$OWNER_APP_TOKEN" 20) 2>/dev/null ) || out=""
    code="${out%%$'\n'*}"
    if [[ "$code" =~ ^2[0-9][0-9]$ ]] \
       || { [[ "$code" == 409 && "$out" == *'"e2e_required"'* ]] && _owner_note_seal "$name" "$text" 2>/dev/null; }; then
      app=1
      seen=$(jq -r '.owner_active_at // "" | strings' <<<"${out#*$'\n'}" 2>/dev/null) || seen=""
    else
      warn "the 5dive app did not take the message (${code:-no answer}); trying the next way to the owner"
    fi
  fi
  # 2. The seat's Telegram, to the person its asks go to; for a seat with none, its
  # manager's or lead's. On a local-only box nothing goes to Telegram.
  if _owner_ask_route "$name"; then
    if (( ! app )); then
      _task_send_gate_owner "💬 ${name}: ${text}" "" "" "$OA_OWNER_HID"
      if [[ "${TASK_SEND_DELIVERED:-0}" == "1" ]]; then
        ok "sent to the owner on Telegram" '{sent:true, via:"telegram"}'
        return 0
      fi
    fi
  elif [[ "$chat_only" != chat-only ]] && ! local_only_on && _owner_ask_route_up "$name" note; then
    up=1
    if (( app )); then
      _owner_note_in_app "$seen" && lately=0 || lately=$?
      (( lately )) || up=0
    fi
    if (( up )) && _owner_note_via_lead "$name" "$text"; then
      if (( app )); then
        away="they have not been in the 5dive app lately"
        (( lately == 1 )) || away="this server cannot tell when they last used the 5dive app"
        ok "sent to the owner in their Telegram, from ${NOTE_FROM}'s bot (${away}; a copy is there too).${NOTE_FILE_WHY} Do not send them to the app for it." \
          '{sent:true, via:"telegram+app", from:$f}' --arg f "$NOTE_FROM"
      else
        ok "sent to the owner in their Telegram, from ${NOTE_FROM}'s bot.${NOTE_FILE_WHY}" '{sent:true, via:"telegram", from:$f}' --arg f "$NOTE_FROM"
      fi
      return 0
    fi
  fi
  if (( app )); then
    ok "sent to the owner in your 5dive app chat" '{sent:true, via:"app"}'
    return 0
  fi
  [[ "$chat_only" == chat-only ]] && fail "$E_GENERIC" "no chat to the owner took the message"
  # 3. The owner's inbox on this box: printed at their next login.
  local f; f=$(_owner_inbox_file)
  ( umask 077; mkdir -p -- "${f%/*}" \
      && jq -nc --arg f "$name" --arg t "$text" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{at:$at, from:$f, text:$t}' >> "$f" ) \
    || fail "$E_GENERIC" "could not write to the owner's inbox ($f)"
  # Kept to the last 200; what was already seen stays seen.
  local keep=200 total seen tmp
  total=$(wc -l < "$f")
  if (( total > keep * 2 )); then
    seen=$(cat "$(_owner_inbox_seen)" 2>/dev/null) || seen=0; [[ "$seen" =~ ^[0-9]+$ ]] || seen=0
    seen=$(( seen > total - keep ? seen - (total - keep) : 0 ))
    tmp=$(mktemp "${f}.XXXXXX") && tail -n "$keep" -- "$f" > "$tmp" && mv -f -- "$tmp" "$f" \
      && printf '%s\n' "$seen" > "$(_owner_inbox_seen)"
  fi
  ok "this box has no chat for the owner, so it waits in their inbox here: they see it when they next log in (or with: 5dive task inbox --messages)" '{sent:true, via:"inbox"}'
}

cmd_owner_ask() {
  [[ $# -gt 0 ]] || { _owner_ask_usage; mark_reported; exit "$E_USAGE"; }
  local sub="$1"; shift
  case "$sub" in
    browser) _owner_ask_browser "$@" ;;
    tap) _owner_ask_tap "$@" ;;
    -h|--help|help) _owner_ask_usage ;;
    *) fail "$E_USAGE" "usage: 5dive owner-ask browser|tap (try: 5dive owner-ask --help)" ;;
  esac
}
