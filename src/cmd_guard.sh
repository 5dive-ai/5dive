# shellcheck shell=bash disable=SC2016  # jq programs in single quotes, as everywhere ok() is used
# -------- 5dive guard — fixed guardrails a security seat may use (DIVE-10767) --------
#
# lodar's scope: Root builds his OWN per-box watch after he is hired (a skill in
# his pack). What ships in code is only this: a FIXED list of steps Root may take
# on his own once the owner turns a step on, each one lifting by itself after 24
# hours unless the owner taps Keep, every one undoable from one Telegram tap.
#
# THE FIXED LIST is the `case` in _guard_step below. It is the only list: no
# flag, file or environment variable adds to it.
#
#   ip    drop all inbound from one address (nftables table inet fivedive_guard,
#         iptables/ip6tables when nft is missing)
#   key   switch off one login key in a person's authorized_keys
#         (the line gets the prefix "#5dive-guard:<id> ")
#   user  lock one user (usermod -L and -e 1; the old expiry is kept for undo)
#   port  drop inbound to one tcp/udp port
#   file  close one secret file to other accounts (mode only)   | fix only:
#   ssh   turn SSH password logins off                          | one owner tap
#   url   listed, refused in v1: blocking one web address needs a change to the
#         site's own web server config, per server (iteration 2)
#
# ONE FIX, ONE YES (DIVE-11019). `guard fix <step> <target> --why=` is how Root
# offers the fix for something he found that was already there: the owner gets a
# card saying what was found and what the fix does, with one Apply button. The
# tap applies exactly that block (same list, same never-touch rules, same rate
# caps), and it stays until the owner taps Undo. Only the FRESH rule is waived,
# because the owner said yes to this one target; a step turned on stays bound by
# it. The seat proposes, never applies: the Apply proof is the owner's tap.
#
# WHO MAY DO WHAT. Every verb runs as root. A non-root caller is re-run through
# ONE exact-path sudoers line (`5dive _guard`, render_standard_sudoers): the
# operation travels NUL-separated on stdin and the seat is derived root-side
# from SUDO_UID (_people_caller_seat), never from argv. The owner is the caller
# _people_caller_seat names as nobody: root's own shell, a login session, the
# app's exec. A step turns on only by the owner: from the owner's surfaces, or
# from a seat carrying the nonce that rode the owner's Turn on button (only its
# SHA-256 is stored). Undo and Keep work the same way, one nonce per button.
#
# NEVER-TOUCH rules are computed here, root-side, at block time: the box's own
# and private addresses, every live SSH source and every address that logged in
# successfully in 30 days, 5dive's own service hosts, sshd's ports, the keys and
# users 5dive runs on, anyone logged in now and the caller. FRESH: key, user and
# port blocks act only on something that was not there when the step was turned
# on (the baseline), so a step can never take away what the owner already had.
#
# THE RESIDUAL, stated plainly: on an ADMIN seat (sudo ALL) this binds the
# seat's tools and instructions, not the kernel, because that seat could run
# iptables itself. On a STANDARD seat the sudoers line is the boundary.
#
# THE APP (DIVE-11518). An owner with no Telegram gets the same buttons in the
# agent's chat in the 5dive app. The app draws them from `guard cards` (this
# box's own record, never the agent's words about it) and a tap runs `guard
# fix|on --request=` or `guard undo|keep` over the app's exec, which
# _people_caller_seat names as the owner by its cgroup. So there is no nonce to
# hand out, and a seat running the same line is still refused.
#
# STATE lives in the tasks DB (guard_steps, guard_requests, guard_blocks,
# guard_log, guard_seen; src/lib/tasks_db.sh) and in audit_log. Since DIVE-9001
# no seat can open that DB except through the CLI, and only root writes these
# tables.

GUARD_HOLD_SECS=86400       # a block lifts by itself after 24 hours
GUARD_RATE_HOUR=10          # at most 10 blocks in any hour
GUARD_RATE_ACTIVE=30        # at most 30 blocks in force at once
GUARD_NFT_TABLE="fivedive_guard"

_guard_usage() {
  cat <<'USAGE'
5dive guard — steps an agent may take on its own to stop an attack (DIVE-10767)

  5dive guard steps [--json]                 each step: on or off, for which agent, since when
  5dive guard ask <step> [--why="<one line>"]  an agent asks the owner to turn a step on
  5dive guard on <step> --seat=<agent>       the owner turns a step on for one agent
  5dive guard off <step>                     the owner, or that agent, turns it off
  5dive guard block <step> <target> --why="<one line>" [--sign=<name>]
  5dive guard fix <step> <target> --why="<what was found, the risk, how>"
                                             an agent offers one fix; the owner's Apply tap runs it
  5dive guard undo <id>                      the block is lifted now
  5dive guard keep <id>                      the block stays until someone undoes it
  5dive guard ls [--all] [--json]            every block, undo, keep, on and off: who, when, why
  5dive guard cards [--seat=<agent>] [--json]
                                             what waits for the owner's tap, and the fixes and
                                             blocks in force (the app's buttons read this)
  5dive guard look auth-fails|logins|ports|users|keys|cron [--since=<unix time>] [--json]
                                             auth-fails and logins read the rotated logs too, and
                                             say so when the log starts later than --since;
                                             cron lists at jobs and systemd timers too, and users
                                             the system accounts; both keep the ones there on the
                                             first look apart, as `before`
  5dive guard look posture [--json]          what only root sees: who can read each secret file,
                                             sshd's real settings, ports against the firewall,
                                             sudoers, root's PATH, what root runs (DIVE-11132)
  5dive guard look web [--since=<unix time>] [--json]
                                             the web access log: sources refused 15+ times and
                                             leak-shaped paths that answered 2xx
  5dive guard look skills [--json]           every agent's installed skills: where each came from,
                                             new or changed since the last look, and what a bad one
                                             does (installs a name nobody owns, pipes a download
                                             into a shell, hides text, asks for keys)

  The steps (a fixed list, nothing adds to it):
    ip    <address>       drop everything coming in from one address
    key   SHA256:<fp>     switch off one login key a person added
    user  <name>          lock one user
    port  <n>[/tcp|udp]   drop everything coming in to one port
    file  <full path>     close one secret file to the server's other accounts (its mode, nothing else)
    ssh   passwords       turn off SSH logins with a password; login keys keep working
                          file and ssh only ever run as a fix, one owner tap each
    url                   not available on this box yet

  Every block lifts by itself after 24 hours, and the owner gets a card with
  Undo and Keep. Never blocked: the box's own and private addresses, anyone
  logged in now or in the last 30 days, 5dive's own servers, the SSH port,
  the keys and users 5dive runs on. Key, user and port blocks reach only what
  appeared after the step was turned on; that includes something the owner
  added later, and the owner gets the Undo card for it.

  A fix the owner applied stays until the owner taps Undo, and may reach
  something that was already there (the owner said yes to that one thing).

  look is read-only: what the watcher needs, without key bodies, passwords or
  secrets. An agent runs every verb without sudo; the box checks who it is.
USAGE
}

# THE FIXED LIST. <step> -> "<available 1|0>|<what it does>"; rc 1 = not a step.
_guard_step() {
  case "$1" in
    ip)   printf '1|drop all inbound from one address' ;;
    key)  printf '1|switch off one login key' ;;
    user) printf '1|lock one user' ;;
    port) printf '1|drop all inbound to one port' ;;
    file) printf '1|close one secret file to other accounts, on the owner'"'"'s tap' ;;
    ssh)  printf '1|turn SSH password logins off, on the owner'"'"'s tap' ;;
    url)  printf '0|block one web address (not available on this box yet)' ;;
    *)    return 1 ;;
  esac
}
_GUARD_STEP_ORDER="ip key user port file ssh url"   # display order only; _guard_step decides

# The words on the owner's ask card, per step.
_guard_ask_words() {
  case "$1" in
    ip)   printf 'block attacking addresses' ;;
    key)  printf 'switch off a login key that appears from nowhere' ;;
    user) printf 'lock a user account that appears from nowhere' ;;
    port) printf 'close a port that opens from nowhere' ;;
  esac
}

_guard_now() { date +%s; }
_guard_when() { date -u -d "@${1:-0}" +%Y-%m-%dT%H:%MZ 2>/dev/null || printf '%s' "${1:-}"; }
_guard_clean() {  # <text> <max> — one line, no control characters, capped
  local t; t=$(printf '%s' "$1" | tr -d '\000-\037\177')
  printf '%s' "${t:0:$2}"
}
_guard_html() { printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }

# ---------------------------------------------------------------------------
# entry points
# ---------------------------------------------------------------------------

cmd_guard() {
  case "${1:-}" in
    ""|-h|--help|help) _guard_usage; return 0 ;;
  esac
  # A non-root caller crosses the one sudoers line; root runs here.
  if ! _gate_is_root; then
    sudo -n -l /usr/local/bin/5dive _guard >/dev/null 2>&1 \
      || fail "$E_PERMISSION" "This agent cannot use the guard; the owner can run it with sudo."
    local mode=text rc=0
    (( ${JSON_MODE:-0} )) && mode=json
    printf '%s\0' "$mode" "$@" | sudo -n /usr/local/bin/5dive _guard || rc=$?
    (( rc == 0 )) || mark_reported
    exit "$rc"
  fi
  local seat; seat=$(_people_caller_seat)
  _guard_run "$seat" "$@"
}

# Root half of the sudoers line. No argv: mode + operation come on stdin.
cmd_guard_delegated() {
  _gate_is_root || fail "$E_PERMISSION" "_guard is reached only through its sudoers line."
  [[ $# -eq 0 ]] || fail "$E_USAGE" "_guard takes no arguments; the operation comes on stdin."
  local -a wire=(); local a
  while IFS= read -r -d '' a; do wire+=("$a"); (( ${#wire[@]} <= 16 )) || break; done
  (( ${#wire[@]} >= 2 && ${#wire[@]} <= 16 )) || fail "$E_VALIDATION" "_guard needs an output mode and an operation on stdin."
  case "${wire[0]}" in
    json) JSON_MODE=1 ;;
    text) JSON_MODE=0 ;;
    *) fail "$E_VALIDATION" "_guard output mode must be json or text." ;;
  esac
  local seat; seat=$(_people_caller_seat)
  _guard_run "$seat" "${wire[@]:1}"
}

# _guard_run <caller> <verb> [args…]. <caller>: "" = the owner, "-" = a sudo
# caller that is not a seat, else the seat's name.
_guard_run() {
  local caller="$1"; shift
  local sub="${1:-}"; shift || true
  case "$sub" in
    -h|--help|help) _guard_usage; return 0 ;;
  esac
  tasks_db_init
  case "$sub" in
    steps)  _guard_steps "$@" ;;
    ls)     _guard_ls "$@" ;;
    cards)  _guard_cards "$@" ;;
    look)   _guard_look "$@" ;;
    ask)    _guard_write_ok "$caller"; _guard_ask "$caller" "$@" ;;
    on)     _guard_write_ok "$caller"; _guard_on "$caller" "$@" ;;
    off)    _guard_write_ok "$caller"; _guard_off "$caller" "$@" ;;
    block)  _guard_write_ok "$caller"; _guard_block "$caller" "$@" ;;
    fix)    _guard_write_ok "$caller"; _guard_fix "$caller" "$@" ;;
    undo)   _guard_write_ok "$caller"; _guard_undo "$caller" "$@" ;;
    keep)   _guard_write_ok "$caller"; _guard_keep "$caller" "$@" ;;
    _sweep)
      [[ -z "$caller" ]] || fail "$E_PERMISSION" "Only the box's own timer runs the sweep."
      _guard_sweep "$@" ;;
    _timer_heal) _guard_timer_heal "$@" ;;
    *) fail "$E_USAGE" "Unknown guard command: $sub (try: 5dive guard --help)." ;;
  esac
}

_guard_write_ok() {
  [[ "$1" != "-" ]] || fail "$E_PERMISSION" "Only the owner or an agent can change the guard."
}

# ---------------------------------------------------------------------------
# reads
# ---------------------------------------------------------------------------

_guard_steps() {
  [[ $# -eq 0 ]] || fail "$E_USAGE" "usage: 5dive guard steps [--json]"
  local s info avail what row seat since fx json="[]" text=""
  for s in $_GUARD_STEP_ORDER; do
    info=$(_guard_step "$s") || continue
    avail="${info%%|*}"; what="${info#*|}"
    row=$(db "SELECT seat||x'1f'||on_at FROM guard_steps WHERE step=$(sqlq "$s");")
    seat=""; since=""
    [[ -n "$row" ]] && { seat="${row%%$'\x1f'*}"; since="${row#*$'\x1f'}"; }
    fx=0; _guard_fix_only "$s" && fx=1
    json=$(jq -c --arg fx "$fx" --arg s "$s" --arg a "$avail" --arg w "$what" --arg seat "$seat" --arg since "$since" \
      '. + [{step:$s, available:($a=="1"), on:($seat!=""), seat:(if $seat=="" then null else $seat end),
             since:(if $since=="" then null else ($since|tonumber) end), what:$w, fix_only:($fx=="1")}]' <<<"$json")
    if [[ "$avail" != 1 ]]; then text+=$(printf '%-5s %s' "$s" "not available on this box yet")$'\n'
    elif (( fx )); then text+=$(printf '%-5s one fix at a time — %s' "$s" "$what")$'\n'
    elif [[ -n "$seat" ]]; then text+=$(printf '%-5s on for %s since %s — %s' "$s" "$seat" "$(_guard_when "$since")" "$what")$'\n'
    else text+=$(printf '%-5s off — %s' "$s" "$what")$'\n'; fi
  done
  if (( JSON_MODE )); then jq -cn --argjson s "$json" '{ok:true, data:{steps:$s}}'
  else printf '%s' "$text"; fi
}

_guard_ls() {
  local all=0 a
  for a in "$@"; do
    case "$a" in
      --all) all=1 ;;
      *) fail "$E_USAGE" "usage: 5dive guard ls [--all] [--json]" ;;
    esac
  done
  local lim="LIMIT 50"; (( all )) && lim=""
  local log blocks
  log=$(db "SELECT COALESCE(json_group_array(json_object('id',id,'at',at,'act',act,'step',step,'target',target,
              'block',block,'seat',seat,'by',by,'why',why)),'[]')
            FROM (SELECT * FROM guard_log ORDER BY id DESC $lim);")
  blocks=$(db "SELECT COALESCE(json_group_array(json_object('id',id,'step',step,'target',target,'seat',seat,
                 'why',why,'created_at',created_at,'undo_at',undo_at,'kept',CASE WHEN undo_at IS NULL THEN 1 ELSE 0 END)),'[]')
               FROM guard_blocks WHERE status='active';")
  [[ -n "$log" ]] || log="[]"; [[ -n "$blocks" ]] || blocks="[]"
  if (( JSON_MODE )); then
    jq -cn --argjson l "$log" --argjson b "$blocks" '{ok:true, data:{active:$b, log:$l}}'
    return 0
  fi
  if [[ "$blocks" == "[]" ]]; then echo "No blocks in force."
  else
    echo "In force:"
    jq -r '.[] | "  #\(.id) \(.step) \(.target) by \(.seat)" + (if .undo_at == null then ", kept" else ", lifts at \(.undo_at|todate)" end)' <<<"$blocks"
  fi
  [[ "$log" == "[]" ]] && return 0
  echo "Log (newest first):"
  jq -r '.[] | "  \(.at|todate) \(.act)" + (if .step then " \(.step)" else "" end) + (if .target then " \(.target)" else "" end)
             + (if .block then " #\(.block)" else "" end) + " by \(.by // .seat // "?")" + (if .why then ": \(.why)" else "" end)' <<<"$log"
}

# What the owner can tap, as the app draws it. Read-only and no proof in it: the
# app's tap is the owner by where it runs, so there is nothing here to steal.
_guard_cards() {
  local a seat=""
  for a in "$@"; do
    case "$a" in
      --seat=*) seat="${a#*=}"; valid_sender_label "$seat" || fail "$E_VALIDATION" "'$seat' is not an agent name." ;;
      *) fail "$E_USAGE" "usage: 5dive guard cards [--seat=<agent>] [--json]" ;;
    esac
  done
  local only="" rows id s step target why at undo words kind reqs="[]" blocks="[]"
  [[ -z "$seat" ]] || only="AND seat=$(sqlq "$seat")"
  rows=$(db "SELECT id||x'1f'||seat||x'1f'||step||x'1f'||COALESCE(target,'')||x'1f'||COALESCE(why,'')||x'1f'||created_at
             FROM guard_requests WHERE status='pending' $only ORDER BY id DESC LIMIT 20;") || rows=""
  while IFS=$'\x1f' read -r id s step target why at; do
    [[ "$id" =~ ^[0-9]+$ ]] || continue
    if [[ -n "$target" ]]; then
      # A port offered before it was known to be 5dive's own is not offered here.
      [[ "$step" != port ]] || ( _guard_check_port "$target" '[]' ) >/dev/null 2>&1 || continue
      kind=fix; words=$(_guard_offer_words "$step" "$target")
    else kind=on; words="$(_guard_ask_words "$step") without asking each time. Each block lifts by itself after 24 hours"; fi
    reqs=$(jq -c --arg i "$id" --arg k "$kind" --arg s "$s" --arg p "$step" --arg w "$why" --arg d "$words" --arg a "$at" \
      '[{id:($i|tonumber), kind:$k, seat:$s, step:$p, why:$w, words:$d, at:($a|tonumber)}] + .' <<<"$reqs")
  done <<<"$rows"
  rows=$(db "SELECT id||x'1f'||seat||x'1f'||step||x'1f'||target||x'1f'||COALESCE(why,'')||x'1f'||created_at||x'1f'||COALESCE(undo_at,'')
             FROM guard_blocks WHERE status='active' $only ORDER BY id DESC LIMIT 50;") || rows=""
  while IFS=$'\x1f' read -r id s step target why at undo; do
    [[ "$id" =~ ^[0-9]+$ ]] || continue
    words=$(_guard_done_words "$step" "$target")
    blocks=$(jq -c --arg i "$id" --arg s "$s" --arg p "$step" --arg w "$why" --arg d "$words" --arg a "$at" --arg u "$undo" \
      '[{id:($i|tonumber), seat:$s, step:$p, why:$w, words:$d, at:($a|tonumber), undo_at:(if $u == "" then null else ($u|tonumber) end)}] + .' <<<"$blocks")
  done <<<"$rows"
  if (( JSON_MODE )); then
    jq -cn --argjson r "$reqs" --argjson b "$blocks" '{ok:true, data:{requests:$r, blocks:$b}}'
    return 0
  fi
  [[ "$reqs$blocks" != "[][]" ]] || { echo "Nothing waits for the owner, and nothing is in force."; return 0; }
  jq -r '.[] | "waiting #\(.id) \(.seat): \(.words)"' <<<"$reqs"
  jq -r '.[] | "in force #\(.id) \(.seat): \(.words)"' <<<"$blocks"
}

# ---------------------------------------------------------------------------
# ask / on / off
# ---------------------------------------------------------------------------

_guard_step_usable() {  # <step> — refuse a step not in the list, and url
  local info; info=$(_guard_step "$1") || fail "$E_VALIDATION" "'$1' is not a guard step (ip, key, user, port, file, ssh)."
  [[ "${info%%|*}" == 1 ]] || fail "$E_VALIDATION" "The $1 step is not available on this box yet."
}
_guard_step_standing() {  # <step> — a step that can be turned on; file and ssh never can
  _guard_step_usable "$1"
  ! _guard_fix_only "$1" || fail "$E_PERMISSION" "The $1 step runs only as one fix on the owner's tap: 5dive guard fix $1 <target> --why=\"…\"."
}

_guard_log() {  # <act> <step> <target> <block> <seat> <by> <why>
  db "INSERT INTO guard_log (at, act, step, target, block, seat, by, why)
      VALUES ($(_guard_now), $(sqlq "$1"), $(sqlq_or_null "$2"), $(sqlq_or_null "$3"), ${4:-NULL},
              $(sqlq_or_null "$5"), $(sqlq_or_null "$6"), $(sqlq_or_null "$7"));" >/dev/null
  audit_log "guard $1" ok 0 -- "step=${2:-}" "target=${3:-}" "block=${4:-}" "seat=${5:-}" "by_claimed=${6:-}" || true
}

# The bot a seat's card goes out on: its own, else (DIVE-11963) the first one up its
# chain that reaches THIS seat's owner, and nobody else's. The box itself and a card
# about the owner's own block have no seat to climb from: the box's gate notifier.
# Sets TASK_CH_* and OA_OWNER_HID, and G_FROM: the other seat whose bot it is.
G_FROM=""
_guard_card_route() {  # <seat>
  G_FROM=""
  if [[ -n "$1" && "$1" != owner ]]; then
    _owner_ask_route_up "$1" card 2>/dev/null || return 1
    [[ "$TASK_CH_AGENT" == "$1" ]] || G_FROM="$TASK_CH_AGENT"
    return 0
  fi
  local nt; OA_OWNER_HID=""
  nt=$(_task_resolve_gate_notifier 2>/dev/null) || return 1
  [[ -n "$nt" ]] || return 1
  _task_agent_channel "$nt" 2>/dev/null || return 1
  return 0
}
# A card to the owner of <seat>.
_guard_card() {  # <seat> <html text> <plain text> <markup json>
  _guard_card_route "$1" || return 1
  if [[ -n "$1" && "$1" != owner ]]; then
    FIVEDIVE_NOTIFY_HTML=1 _task_send_gate_owner "$2" "$4" "" "$OA_OWNER_HID" "$3" >/dev/null 2>&1 || true
  else
    FIVEDIVE_NOTIFY_HTML=1 _task_send_owner "$2" "$4" "" "$3" >/dev/null 2>&1 || true
  fi
  [[ "${TASK_SEND_DELIVERED:-0}" == 1 ]]
}
# An offer or a question went out on another seat's bot: that seat is told, as with a
# note, because the owner may answer there in words instead of tapping.
_guard_card_told() {  # <seat> <plain text>
  [[ -z "$G_FROM" ]] || _owner_note_tell_lead "$G_FROM" "$1" "$2"
}

# Can the owner see this seat's buttons in the 5dive app? The box is linked, the
# app can call it (a chat-only server only reports to it), and the seat has app
# chat, where the buttons are drawn.
_guard_app_reaches() {  # <seat>
  [[ -n "$1" && "$1" != owner ]] || return 1
  ! box_is_chat_only || return 1
  _owner_app_linked || return 1
  local ch; ch=$(registry_read 2>/dev/null | jq -r --arg n "$1" '.agents[$n].channels // ""' 2>/dev/null) || ch=""
  [[ ",$ch," == *,dashboard,* ]]
}

# Where the owner finds the button; sets G_VIA: telegram, app, telegram+app or "".
_guard_via() {  # <telegram took it 1|0> <seat>
  G_VIA=""; (( $1 )) && G_VIA=telegram
  if _guard_app_reaches "$2"; then G_VIA+="${G_VIA:++}app"; fi
}
# What the agent is told about it. It repeats this to the owner, so a button
# nobody was sent must never be implied (DIVE-11518).
_guard_via_words() {  # <request id> <button> <what the owner runs instead> <seat>
  local tg="in their Telegram"; [[ -z "$G_FROM" ]] || tg+=", from ${G_FROM}'s bot"
  case "$G_VIA" in
    telegram)       printf 'The "%s" button is %s.' "$2" "$tg" ;;
    app)            printf 'The "%s" button is in your chat in the 5dive app.' "$2" ;;
    "telegram+app") printf 'The "%s" button is %s, and in your chat in the 5dive app.' "$2" "$tg" ;;
    *) printf 'NO BUTTON reached the owner: this server has no Telegram or 5dive app chat to them. Do not tell them to tap one. Say what you found, and that they can do it on the server with: sudo 5dive guard %s' "$3" ;;
  esac
  # DIVE-11979: the button went to the lead's bot and the agent's own words about it
  # went to its app chat, where this owner never looks.
  ! _guard_no_bot_but_reaches "$4" || printf ' Send the owner your finding or report with: 5dive agent send owner "<your message>". It goes to them where they read; the reply tool of your app chat reaches the app only.'
}
# No Telegram of its own, and still a way to the owner: `agent send owner` finds it.
_guard_no_bot_but_reaches() {  # <seat>
  [[ -n "$1" && "$1" != owner ]] || return 1
  ! _task_agent_channel "$1" 2>/dev/null || return 1
  _guard_app_reaches "$1" || _owner_ask_route_up "$1" note 2>/dev/null || return 1
  return 0
}

# The card with the button for one request, first time or again, and a record of whose
# bot took it (guard_requests.tg_from). rc 1: no Telegram got it.
_guard_request_card() {  # <request id> <nonce>
  local row seat step target why name words w plain html data label
  row=$(db "SELECT seat||x'1f'||step||x'1f'||COALESCE(target,'')||x'1f'||COALESCE(why,'') FROM guard_requests WHERE id=$1;")
  IFS=$'\x1f' read -r seat step target why <<<"$row"
  [[ -n "$seat" ]] || return 1
  name="${seat^}"
  if [[ -n "$target" ]]; then
    label="Apply the fix" data="gfx:$1:$2" w="${why%.}"; words=$(_guard_offer_words "$step" "$target")
    plain="${name} found: ${w}."$'\n'"The fix: ${words}. It stays until you tap Undo."
    html="<b>$(_guard_html "$name")</b> found: $(_guard_html "$w")."$'\n'"The fix: $(_guard_html "$words"). It stays until you tap Undo."
    [[ "$step" != file ]] || { plain+=" If an app stops working, tap it."; html+=" If an app stops working, tap it."; }
  else
    label="Turn on" data="gon:$1:$2"; words=$(_guard_ask_words "$step")
    plain="${name} asks: may he ${words} on his own?"$'\n'"Each block lifts by itself after 24 hours, and you get an Undo button."
    html="<b>$(_guard_html "$name")</b> asks: may he ${words} on his own?"$'\n'"Each block lifts by itself after 24 hours, and you get an Undo button."
    [[ -z "$why" ]] || { plain+=$'\n'"Why: $why"; html+=$'\n'"Why: $(_guard_html "$why")"; }
  fi
  _guard_card "$seat" "$html" "$plain" "$(jq -cn --arg l "$label" --arg c "$data" '{inline_keyboard:[[{text:$l, callback_data:$c}]]}')" || return 1
  db "UPDATE guard_requests SET tg_from=$(sqlq "${G_FROM:-$seat}") WHERE id=$1;" >/dev/null
  _guard_card_told "$seat" "$plain"
  return 0
}
# DIVE-11979: a request made earlier. Where its card WENT, not where one would go now;
# and if no Telegram ever got it, it goes out now. The first button's proof is not kept,
# so the card carries a new one; a send that fails puts the old one back. Sets G_RESENT.
G_RESENT=0
_guard_via_waiting() {  # <request id>
  local row seat from hash nonce tg=0
  G_RESENT=0 G_FROM=""
  row=$(db "SELECT seat||x'1f'||COALESCE(tg_from,'')||x'1f'||nonce_hash FROM guard_requests WHERE id=$1;")
  IFS=$'\x1f' read -r seat from hash <<<"$row"
  if [[ -n "$from" ]]; then
    tg=1; [[ "$from" == "$seat" ]] || G_FROM="$from"
  elif _guard_card_route "$seat" && nonce=$(_human_nonce_mint); then
    db "UPDATE guard_requests SET nonce_hash=$(sqlq "$(_human_nonce_sha "$nonce")") WHERE id=$1 AND status='pending';" >/dev/null
    if _guard_request_card "$1" "$nonce"; then tg=1 G_RESENT=1
    else G_FROM=""; db "UPDATE guard_requests SET nonce_hash=$(sqlq "$hash") WHERE id=$1 AND status='pending';" >/dev/null; fi
  fi
  _guard_via "$tg" "$seat"
}
_guard_waiting_words() {  # <"Fix #4"|"Request #4">
  if (( G_RESENT )); then printf '%s was waiting, and its button had not reached their Telegram, so it was sent there just now.' "$1"
  else printf '%s is already waiting for the owner.' "$1"; fi
}

_guard_ask() {
  local caller="$1"; shift
  local step="" why="" seat="$caller" a
  for a in "$@"; do
    case "$a" in
      --why=*)  why=$(_guard_clean "${a#*=}" 200) ;;
      --seat=*) [[ -z "$caller" ]] || fail "$E_PERMISSION" "An agent asks for itself only."; seat="${a#*=}" ;;
      -*) fail "$E_USAGE" "unknown flag: $a" ;;
      *) [[ -z "$step" ]] || fail "$E_USAGE" "usage: 5dive guard ask <step> [--why=\"<one line>\"]"; step="$a" ;;
    esac
  done
  [[ -n "$step" ]] || fail "$E_USAGE" "usage: 5dive guard ask <step> [--why=\"<one line>\"]"
  _guard_step_standing "$step"
  [[ -n "$seat" ]] || fail "$E_USAGE" "Name the agent that asks with --seat=<agent>."
  valid_sender_label "$seat" || fail "$E_VALIDATION" "'$seat' is not an agent name."
  local cur; cur=$(db "SELECT seat FROM guard_steps WHERE step=$(sqlq "$step");")
  if [[ "$cur" == "$seat" ]]; then
    ok "The $step step is already on for $seat." '{request:null, step:$s, status:"on", carded:false}' --arg s "$step"
    return 0
  fi
  local prev; prev=$(db "SELECT id FROM guard_requests WHERE seat=$(sqlq "$seat") AND step=$(sqlq "$step") AND target IS NULL AND status='pending' ORDER BY id DESC LIMIT 1;")
  if [[ -n "$prev" ]]; then
    _guard_via_waiting "$prev"
    ok "$(_guard_waiting_words "Request #$prev") $(_guard_via_words "$prev" "Turn on" "on --request=$prev" "$seat")" \
      '{request:($r|tonumber), step:$s, status:"pending", carded:($c == "1"), via:(if $v == "" then null else $v end)}' --arg r "$prev" --arg s "$step" --arg c "$G_RESENT" --arg v "$G_VIA"
    return 0
  fi
  local nonce rid
  nonce=$(_human_nonce_mint) || fail "$E_GENERIC" "Could not make the owner's button."
  rid=$(db "INSERT INTO guard_requests (seat, step, why, nonce_hash, created_at)
            VALUES ($(sqlq "$seat"), $(sqlq "$step"), $(sqlq_or_null "$why"), $(sqlq "$(_human_nonce_sha "$nonce")"), $(_guard_now));
            SELECT last_insert_rowid();")
  [[ "$rid" =~ ^[0-9]+$ ]] || fail "$E_GENERIC" "The request was not recorded."
  _guard_log ask "$step" "" "" "$seat" "$seat" "$why"
  local carded=0; _guard_request_card "$rid" "$nonce" && carded=1
  _guard_via "$carded" "$seat"
  local said="Asked the owner (request #$rid)."; [[ -n "$G_VIA" ]] || said="Recorded as request #$rid."
  ok "$said $(_guard_via_words "$rid" "Turn on" "on --request=$rid" "$seat")" \
    '{request:($r|tonumber), step:$s, status:"pending", carded:($v != ""), via:(if $v == "" then null else $v end)}' \
    --arg r "$rid" --arg s "$step" --arg v "$G_VIA"
}

_guard_on() {
  local caller="$1"; shift
  local step="" seat="" rid="" proof="" by="" a
  for a in "$@"; do
    case "$a" in
      --seat=*)    seat="${a#*=}" ;;
      --request=*) rid="${a#*=}" ;;
      --proof=*)   proof="${a#*=}" ;;
      --by=*)      by=$(_guard_clean "${a#*=}" 64) ;;
      -*) fail "$E_USAGE" "unknown flag: $a" ;;
      *) [[ -z "$step" ]] || fail "$E_USAGE" "usage: 5dive guard on <step> --seat=<agent>"; step="$a" ;;
    esac
  done
  if [[ -n "$rid" ]]; then
    [[ "$rid" =~ ^[0-9]{1,12}$ ]] || fail "$E_VALIDATION" "The request id must be a number."
    local row; row=$(db "SELECT seat||x'1f'||step||x'1f'||status||x'1f'||nonce_hash FROM guard_requests WHERE id=$rid;")
    [[ -n "$row" ]] || fail "$E_NOT_FOUND" "There is no request #$rid."
    local rseat rstep rstatus rhash
    IFS=$'\x1f' read -r rseat rstep rstatus rhash <<<"$row"
    # A seat turns a step on only with the owner's tap proof for THIS request.
    if [[ -n "$caller" ]]; then
      [[ "$proof" =~ ^[0-9a-f]{32}$ && "$(_human_nonce_sha "$proof")" == "$rhash" ]] \
        || fail "$E_PERMISSION" "Only the owner's tap can turn a step on."
    fi
    [[ -z "$step" || "$step" == "$rstep" ]] || fail "$E_VALIDATION" "Request #$rid is for the $rstep step."
    [[ -z "$seat" || "$seat" == "$rseat" ]] || fail "$E_VALIDATION" "Request #$rid is from $rseat."
    step="$rstep"; seat="$rseat"
    if [[ "$rstatus" != pending ]]; then
      local now_on; now_on=$(db "SELECT seat FROM guard_steps WHERE step=$(sqlq "$step");")
      if [[ "$now_on" == "$seat" ]]; then
        ok "The $step step is already on for $seat." '{step:$s, seat:$a, changed:false}' --arg s "$step" --arg a "$seat"
        return 0
      fi
      fail "$E_CONFLICT" "Request #$rid was already answered."
    fi
  else
    [[ -z "$caller" ]] || fail "$E_PERMISSION" "Only the owner can turn a step on; ask with: 5dive guard ask <step>."
  fi
  [[ -n "$step" ]] || fail "$E_USAGE" "usage: 5dive guard on <step> --seat=<agent>"
  _guard_step_standing "$step"
  if [[ -z "$seat" ]]; then
    seat=$(db "SELECT seat FROM guard_requests WHERE step=$(sqlq "$step") AND status='pending' ORDER BY id DESC LIMIT 1;")
    [[ -n "$seat" ]] || fail "$E_USAGE" "Name the agent with --seat=<agent>."
  fi
  valid_sender_label "$seat" || fail "$E_VALIDATION" "'$seat' is not an agent name."
  [[ -z "$by" ]] && by="${SUDO_USER:-root}"
  local cur; cur=$(db "SELECT seat FROM guard_steps WHERE step=$(sqlq "$step");")
  if [[ "$cur" == "$seat" ]]; then
    [[ -n "$rid" ]] && db "UPDATE guard_requests SET status='on', answered_at=$(_guard_now), answered_by=$(sqlq "$by") WHERE id=$rid AND status='pending';" >/dev/null
    ok "The $step step is already on for $seat." '{step:$s, seat:$a, changed:false}' --arg s "$step" --arg a "$seat"
    return 0
  fi
  [[ -z "$cur" ]] || fail "$E_CONFLICT" "The $step step is on for $cur; turn it off first."
  local baseline; baseline=$(_guard_baseline "$step")
  local won
  won=$(db "INSERT OR IGNORE INTO guard_steps (step, seat, on_at, on_by, baseline)
            VALUES ($(sqlq "$step"), $(sqlq "$seat"), $(_guard_now), $(sqlq "$by"), $(sqlq "$baseline"));
            SELECT changes();")
  [[ "$won" == 1 ]] || fail "$E_CONFLICT" "The $step step was turned on meanwhile."
  [[ -n "$rid" ]] && db "UPDATE guard_requests SET status='on', answered_at=$(_guard_now), answered_by=$(sqlq "$by") WHERE id=$rid AND status='pending';" >/dev/null
  _guard_log on "$step" "" "" "$seat" "$by" ""
  _guard_timer_ensure || warn "the guard's timer could not be set up; blocks will not lift by themselves until it is (systemctl status 5dive-guard.timer)"
  ok "The $step step is on for $seat." '{step:$s, seat:$a, changed:true}' --arg s "$step" --arg a "$seat"
}

_guard_off() {
  local caller="$1"; shift
  [[ $# -eq 1 && "$1" != -* ]] || fail "$E_USAGE" "usage: 5dive guard off <step>"
  local step="$1"
  _guard_step "$step" >/dev/null || fail "$E_VALIDATION" "'$step' is not a guard step (ip, key, user, port, file, ssh)."
  local cur; cur=$(db "SELECT seat FROM guard_steps WHERE step=$(sqlq "$step");")
  if [[ -z "$cur" ]]; then
    ok "The $step step is already off." '{step:$s, changed:false}' --arg s "$step"; return 0
  fi
  [[ -z "$caller" || "$caller" == "$cur" ]] || fail "$E_PERMISSION" "Only the owner or $cur can turn the $step step off."
  db "DELETE FROM guard_steps WHERE step=$(sqlq "$step");" >/dev/null
  _guard_log off "$step" "" "" "$cur" "${caller:-${SUDO_USER:-root}}" ""
  ok "The $step step is off. Blocks already in force still lift by themselves." '{step:$s, changed:true}' --arg s "$step"
}

# ---------------------------------------------------------------------------
# block
# ---------------------------------------------------------------------------

_guard_block() {
  local caller="$1"; shift
  local step="" target="" why="" sign="" a
  for a in "$@"; do
    case "$a" in
      --why=*)  why=$(_guard_clean "${a#*=}" 200) ;;
      --sign=*) sign="${a#*=}" ;;
      -*) fail "$E_USAGE" "unknown flag: $a" ;;
      *) if [[ -z "$step" ]]; then step="$a"; elif [[ -z "$target" ]]; then target="$a"
         else fail "$E_USAGE" "usage: 5dive guard block <step> <target> --why=\"<one line>\""; fi ;;
    esac
  done
  [[ -n "$step" && -n "$target" ]] || fail "$E_USAGE" "usage: 5dive guard block <step> <target> --why=\"<one line>\""
  # 1. the step is in the list (and available)
  _guard_step_standing "$step"
  # 2. the step is on for this caller (the owner may always block)
  local srow sseat="" baseline="[]"
  srow=$(db "SELECT seat||x'1f'||baseline FROM guard_steps WHERE step=$(sqlq "$step");")
  [[ -n "$srow" ]] && { sseat="${srow%%$'\x1f'*}"; baseline="${srow#*$'\x1f'}"; }
  if [[ -n "$caller" ]]; then
    [[ -n "$sseat" ]] || fail "$E_PERMISSION" "The $step step is off; ask the owner first with: 5dive guard ask $step."
    [[ "$sseat" == "$caller" ]] || fail "$E_PERMISSION" "The $step step is on for $sseat, not for you."
  fi
  [[ -n "$why" ]] || fail "$E_USAGE" "Say why in one line with --why=\"…\"."
  if [[ -n "$sign" ]]; then
    [[ "$sign" =~ ^[A-Za-z][A-Za-z0-9\ ._-]{0,31}$ ]] || fail "$E_VALIDATION" "The --sign name must be a short plain name."
  fi
  _guard_block_do "$caller" "$step" "$target" "$why" "$sign" "$baseline" "$GUARD_HOLD_SECS" ""
}

# 3. well-formed, 4. never-touch, 5. fresh — per step; sets G_CANON to the
# canonical target (not in a $(…): a refusal must reach the caller in its own
# output mode). <baseline> '[]' waives the fresh rule: only an owner-approved fix.
_guard_check_target() {  # <step> <target> <baseline json> <caller>
  G_CANON=""; G_OPEN=1; G_IDENT=""
  case "$1" in
    ip)   _guard_check_ip "$2" ;;
    key)  _guard_check_key "$2" "$3" ;;
    user) _guard_check_user "$2" "$3" "$4" ;;
    port) _guard_check_port "$2" "$3" ;;
    file) _guard_check_file "$2" ;;
    ssh)  _guard_check_ssh "$2" ;;
  esac
  [[ -n "$G_CANON" ]] || fail "$E_VALIDATION" "'$2' is not something the $1 step can block."
}

# The block itself, after the caller's right to it is settled (a step on for
# it, the owner, or the owner's Apply tap on one fix).
# _guard_block_do <caller> <step> <target> <why> <sign> <baseline> <hold secs; 0 = until Undo> <fixed by>
_guard_block_do() {
  local caller="$1" step="$2" target="$3" why="$4" sign="$5" baseline="$6" hold="$7" fixed_by="$8"
  _guard_check_target "$step" "$target" "$baseline" "$caller"
  local canon="$G_CANON" shown="$G_CANON"
  if _guard_fix_only "$step"; then
    shown=""   # the owner's tap reads a target as "blocked"; these two are not
    if (( ! G_OPEN )); then
      ok "That is already closed." '{step:$s, target:null, existing:true, carded:false}' --arg s "$step"
      return 0
    fi
    _guard_retire_undone "$step" "$canon"
  fi
  # already blocked: the same block, no second card
  local prev; prev=$(db "SELECT id FROM guard_blocks WHERE step=$(sqlq "$step") AND target=$(sqlq "$canon") AND status='active' LIMIT 1;")
  if [[ -n "$prev" ]]; then
    ok "$canon is already blocked (#$prev)." '{id:($i|tonumber), step:$s, target:$t, existing:true, carded:false}' \
      --arg i "$prev" --arg s "$step" --arg t "$canon"
    return 0
  fi
  # 6. rate cap
  local now; now=$(_guard_now)
  local n_hour n_active
  n_hour=$(db "SELECT COUNT(*) FROM guard_blocks WHERE created_at > $((now - 3600)) AND status != 'failed';")
  n_active=$(db "SELECT COUNT(*) FROM guard_blocks WHERE status='active' AND step NOT IN ('file','ssh');")
  (( n_hour < GUARD_RATE_HOUR )) || fail "$E_CONFLICT" "That is $GUARD_RATE_HOUR blocks in the last hour, the most allowed; ask the owner."
  (( n_active < GUARD_RATE_ACTIVE )) || fail "$E_CONFLICT" "$GUARD_RATE_ACTIVE blocks are in force, the most allowed; ask the owner."

  local who="${caller:-owner}"
  local n_undo n_keep id
  if ! n_undo=$(_human_nonce_mint) || ! n_keep=$(_human_nonce_mint); then
    fail "$E_GENERIC" "Could not make the owner's buttons."
  fi
  local undo_at=NULL; (( hold > 0 )) && undo_at=$((now + hold))
  id=$(db "INSERT INTO guard_blocks (step, target, seat, why, sign, created_at, undo_at, undo_hash, keep_hash)
           VALUES ($(sqlq "$step"), $(sqlq "$canon"), $(sqlq "$who"), $(sqlq "$why"), $(sqlq_or_null "$sign"),
                   $now, $undo_at, $(sqlq "$(_human_nonce_sha "$n_undo")"), $(sqlq "$(_human_nonce_sha "$n_keep")"));
           SELECT last_insert_rowid();")
  [[ "$id" =~ ^[0-9]+$ ]] || fail "$E_GENERIC" "The block was not recorded."
  local data
  if ! data=$(_guard_apply "$step" "$canon" "$id"); then
    db "UPDATE guard_blocks SET status='failed', ended_at=$now WHERE id=$id;" >/dev/null
    fail "$E_GENERIC" "The fix could not be applied, so nothing changed."
  fi
  db "UPDATE guard_blocks SET undo_data=$(sqlq "$data") WHERE id=$id;" >/dev/null
  if [[ -n "$fixed_by" ]]; then
    _guard_log fix "$step" "$canon" "$id" "$who" "$fixed_by" "$why"
  else
    _guard_log block "$step" "$canon" "$id" "$who" "$who" "$why"
  fi

  local name="${who^}" what; [[ "$who" == owner ]] && name="You"; what=$(_guard_target_words "$step" "$canon")
  local w="${why%.}" plain html markup
  local timer_warn="" lifts=" It lifts by itself in 24 hours."
  _guard_needs_timer "$step" "$hold" && ! _guard_timer_ensure && timer_warn=$(_guard_timer_words "$step" "$hold")
  if [[ -n "$timer_warn" ]] && (( hold > 0 )); then lifts=""; fi
  if (( hold > 0 )); then
    plain="${name} blocked ${what}: ${w}.${lifts}"
    html="<b>$(_guard_html "$name")</b> blocked $(_guard_html "$what"): $(_guard_html "$w").${lifts}"
    markup=$(jq -cn --arg u "gu:${id}:${n_undo}" --arg k "gk:${id}:${n_keep}" \
      '{inline_keyboard:[[{text:"Undo", callback_data:$u}, {text:"Keep", callback_data:$k}]]}')
  else
    what=$(_guard_done_words "$step" "$canon")
    plain="Fixed with your yes: ${name} ${what}. It stays until you tap Undo."
    html="Fixed with your yes: <b>$(_guard_html "$name")</b> $(_guard_html "$what"). It stays until you tap Undo."
    markup=$(jq -cn --arg u "gu:${id}:${n_undo}" '{inline_keyboard:[[{text:"Undo", callback_data:$u}]]}')
  fi
  if [[ -n "$timer_warn" ]]; then plain+=$'\n'"$timer_warn"; html+=$'\n'"$(_guard_html "$timer_warn")"; fi
  local carded=0; _guard_card "$who" "$html" "$plain" "$markup" && carded=1
  _guard_via "$carded" "$who"; [[ -z "$G_VIA" ]] || carded=1
  # stdout stays the bare number: the watcher and scripts read it.
  if (( ! carded )) && [[ "$who" != owner && -z "$fixed_by" ]]; then
    warn "NO BUTTON reached the owner, so tell them what you blocked and why; they can lift it on the server with: sudo 5dive guard undo $id"
  fi
  if (( JSON_MODE )); then
    jq -cn --arg w "$timer_warn" --arg i "$id" --arg s "$step" --arg t "$shown" --arg u "${undo_at/NULL/}" --arg c "$carded" \
      '{ok:true, data:({id:($i|tonumber), step:$s, target:(if $t == "" then null else $t end), undo_at:(if $u == "" then null else ($u|tonumber) end), existing:false, carded:($c=="1")}
        + (if $w == "" then {} else {warning:$w} end))}'
  else
    printf '%s\n' "$id"
    [[ -z "$timer_warn" ]] || warn "$timer_warn"
  fi
}

# guard fix: an agent offers ONE fix for something it found; the owner's Apply
# tap (`gfx:<rid>:<nonce>`) runs `guard fix --request=<rid> --proof=<nonce>`.
_guard_fix() {
  local caller="$1"; shift
  local step="" target="" why="" rid="" proof="" by="" a
  for a in "$@"; do
    case "$a" in
      --why=*)     why=$(_guard_clean "${a#*=}" 300) ;;
      --request=*) rid="${a#*=}" ;;
      --proof=*)   proof="${a#*=}" ;;
      --by=*)      by=$(_guard_clean "${a#*=}" 64) ;;
      -*) fail "$E_USAGE" "unknown flag: $a" ;;
      *) if [[ -z "$step" ]]; then step="$a"; elif [[ -z "$target" ]]; then target="$a"
         else fail "$E_USAGE" "usage: 5dive guard fix <step> <target> --why=\"<what was found>\""; fi ;;
    esac
  done
  if [[ -n "$rid" ]]; then
    [[ -z "$step$target" ]] || fail "$E_USAGE" "usage: 5dive guard fix --request=<id> --proof=<button proof>"
    _guard_fix_apply "$caller" "$rid" "$proof" "$by"
    return
  fi
  [[ -n "$step" && -n "$target" ]] || fail "$E_USAGE" "usage: 5dive guard fix <step> <target> --why=\"<what was found>\""
  _guard_step_usable "$step"
  [[ -n "$why" ]] || fail "$E_USAGE" "Say what you found, the risk and how you found it, in one line, with --why=\"…\"."
  local seat="${caller:-owner}"
  # Every rule but the fresh one is checked now, so the owner never gets a
  # button that would only be refused; the tap checks them all again.
  _guard_check_target "$step" "$target" '[]' "$caller"
  local canon="$G_CANON" ident="$G_IDENT"
  local prev
  if _guard_fix_only "$step"; then
    if (( ! G_OPEN )); then
      ok "That is already closed, so there is nothing to fix." '{request:null, step:$s, target:$t, status:"closed", carded:false}' \
        --arg s "$step" --arg t "$canon"
      return 0
    fi
    _guard_retire_undone "$step" "$canon"
    # an offer about a file that has been replaced since is not this offer
    db "UPDATE guard_requests SET status='stale' WHERE step=$(sqlq "$step") AND target=$(sqlq "$canon") AND status='pending' AND COALESCE(ident,'') != $(sqlq "$ident");" >/dev/null
  fi
  prev=$(db "SELECT id FROM guard_blocks WHERE step=$(sqlq "$step") AND target=$(sqlq "$canon") AND status='active' LIMIT 1;")
  if [[ -n "$prev" ]]; then
    ok "$canon is already blocked (#$prev)." '{request:null, block:($b|tonumber), step:$s, target:$t, status:"blocked", carded:false}' \
      --arg b "$prev" --arg s "$step" --arg t "$canon"
    return 0
  fi
  prev=$(db "SELECT id FROM guard_requests WHERE step=$(sqlq "$step") AND target=$(sqlq "$canon") AND status='pending' ORDER BY id DESC LIMIT 1;")
  if [[ -n "$prev" ]]; then
    _guard_via_waiting "$prev"
    ok "$(_guard_waiting_words "Fix #$prev") $(_guard_via_words "$prev" "Apply the fix" "fix --request=$prev" "$seat")" \
      '{request:($r|tonumber), step:$s, target:$t, status:"pending", carded:($c == "1"), via:(if $v == "" then null else $v end)}' \
      --arg r "$prev" --arg s "$step" --arg t "$canon" --arg c "$G_RESENT" --arg v "$G_VIA"
    return 0
  fi
  local nonce
  nonce=$(_human_nonce_mint) || fail "$E_GENERIC" "Could not make the owner's button."
  rid=$(db "INSERT INTO guard_requests (seat, step, why, target, ident, nonce_hash, created_at)
            VALUES ($(sqlq "$seat"), $(sqlq "$step"), $(sqlq "$why"), $(sqlq "$canon"), $(sqlq_or_null "$ident"), $(sqlq "$(_human_nonce_sha "$nonce")"), $(_guard_now));
            SELECT last_insert_rowid();")
  [[ "$rid" =~ ^[0-9]+$ ]] || fail "$E_GENERIC" "The fix was not recorded."
  _guard_log fix-ask "$step" "$canon" "" "$seat" "$seat" "$why"
  local carded=0; _guard_request_card "$rid" "$nonce" && carded=1
  _guard_via "$carded" "$seat"
  local said="Asked the owner to apply the fix (request #$rid)."; [[ -n "$G_VIA" ]] || said="Recorded the fix as request #$rid."
  ok "$said $(_guard_via_words "$rid" "Apply the fix" "fix --request=$rid" "$seat")" \
    '{request:($r|tonumber), step:$s, target:$t, status:"pending", carded:($v != ""), via:(if $v == "" then null else $v end)}' \
    --arg r "$rid" --arg s "$step" --arg t "$canon" --arg v "$G_VIA"
}

_guard_fix_apply() {  # <caller> <rid> <proof> <by>
  local caller="$1" rid="$2" proof="$3" by="$4"
  [[ "$rid" =~ ^[0-9]{1,12}$ ]] || fail "$E_VALIDATION" "The request id must be a number."
  _guard_fix_lock
  local row; row=$(db "SELECT seat||x'1f'||step||x'1f'||COALESCE(target,'')||x'1f'||status||x'1f'||nonce_hash||x'1f'||COALESCE(ident,'')||x'1f'||COALESCE(why,'')
                       FROM guard_requests WHERE id=$rid;")
  [[ -n "$row" ]] || fail "$E_NOT_FOUND" "There is no request #$rid."
  local rseat rstep rtarget rstatus rhash rident rwhy
  IFS=$'\x1f' read -r rseat rstep rtarget rstatus rhash rident rwhy <<<"$row"
  [[ -n "$rtarget" ]] || fail "$E_VALIDATION" "Request #$rid asks to turn a step on, not for a fix."
  # The seat that offered the fix never applies it: only the owner's tap proof.
  if [[ -n "$caller" ]]; then
    [[ "$proof" =~ ^[0-9a-f]{32}$ && "$(_human_nonce_sha "$proof")" == "$rhash" ]] \
      || fail "$E_PERMISSION" "Only the owner's tap can apply a fix."
  fi
  if [[ "$rstatus" != pending ]]; then
    [[ "$rstatus" == applied ]] && {
      _guard_fix_only "$rstep" && rtarget=""
      ok "The fix is already applied." '{request:($r|tonumber), target:(if $t == "" then null else $t end), changed:false}' --arg r "$rid" --arg t "$rtarget"; return 0; }
    fail "$E_CONFLICT" "Request #$rid was already answered."
  fi
  _guard_step_usable "$rstep"
  [[ -z "$by" ]] && by="${SUDO_USER:-root}"
  # The owner said yes to the file that was there then, not to one put in its
  # place since. _guard_apply holds the handle it opens to the same identity.
  GUARD_WANT_IDENT="$rident"
  if [[ "$rstep" == file ]]; then
    _guard_check_target "$rstep" "$rtarget" '[]' "$caller"
    if [[ "$G_IDENT" != "$rident" ]]; then
      db "UPDATE guard_requests SET status='stale' WHERE id=$rid AND status='pending';" >/dev/null
      fail "$E_CONFLICT" "The file was replaced after this was offered, so nothing was changed. Ask for a new offer."
    fi
  fi
  _guard_block_do "$rseat" "$rstep" "$rtarget" "$rwhy" "" '[]' 0 "$by"
  db "UPDATE guard_requests SET status='applied', answered_at=$(_guard_now), answered_by=$(sqlq "$by") WHERE id=$rid AND status='pending';" >/dev/null
  _guard_tell_seat "$rseat" "The owner tapped Apply on fix #$rid ($rstep $rtarget). Check that the hole is closed, then record the fix so you notice if it comes undone.$(_guard_answer_words "$rseat")"
}

# DIVE-11666: a seat with no Telegram of its own wrote «it holds» into its own
# session, where the owner never reads. Say how its answer reaches the owner.
_guard_answer_words() {  # <seat>
  _guard_no_bot_but_reaches "$1" || return 0
  printf ' Then tell the owner in one or two short sentences whether it holds, with: 5dive agent send owner "<your message>". It goes to them where they read (Telegram or the 5dive app) and tells you where; what you only write here never reaches them.'
}

# The seat learns that its fix ran; nothing else told it. In the background: a busy
# seat must not hold up the owner's tap.
_guard_tell_seat() {  # <seat> <message>
  [[ "$1" != owner ]] || return 0
  ( _owner_ask_wake "$1" "$2" ) </dev/null >/dev/null 2>&1 &
  disown 2>/dev/null || true
}

_guard_target_words() {  # <step> <canon>
  case "$1" in
    ip)   printf '%s' "$2" ;;
    key)  printf 'the login key %s' "$2" ;;
    user) printf 'the user %s' "$2" ;;
    port) printf 'port %s' "$2" ;;
    file) printf 'the file %s' "$2" ;;
    ssh)  printf 'SSH password logins' ;;
  esac
}
_guard_offer_words() {  # <step> <canon> — "The fix: …"
  case "$1" in
    file) printf 'close the file %s to the other accounts on this server' "$2" ;;
    ssh)  printf 'turn off logins with a password. Login keys keep working' ;;
    *)    printf 'block %s' "$(_guard_target_words "$1" "$2")" ;;
  esac
}
_guard_done_words() {  # <step> <canon> — "Root …"
  case "$1" in
    file) printf 'closed the file %s to the other accounts on this server' "$2" ;;
    ssh)  printf 'turned off logins with a password. Login keys keep working' ;;
    *)    printf 'blocked %s' "$(_guard_target_words "$1" "$2")" ;;
  esac
}

# ---------------------------------------------------------------------------
# never-touch + fresh, per step. Each sets G_CANON to the canonical target, or fails.
# ---------------------------------------------------------------------------

# Every address that must never be blocked, one "<reason> <address>" per line.
_guard_protected_addrs() {
  local a own live recent service
  own=$(_guard_own_addrs) || own=""; live=$(_guard_live_ssh_sources) || live=""
  recent=$(_guard_recent_login_sources) || recent=""; service=$(_guard_service_addrs) || service=""
  while IFS= read -r a; do [[ -z "$a" ]] || printf 'own %s\n' "$a"; done <<<"$own"
  while IFS= read -r a; do [[ -z "$a" ]] || printf 'live %s\n' "$a"; done <<<"$live"
  while IFS= read -r a; do [[ -z "$a" ]] || printf 'recent %s\n' "$a"; done <<<"$recent"
  while IFS= read -r a; do [[ -z "$a" ]] || printf 'service %s\n' "$a"; done <<<"$service"
  return 0
}

# The address classifier. Prints one word: bad | private | own | live | recent |
# service | ok:<canonical address>.
_GUARD_IP_PY='
import ipaddress, sys
def canon(s):
    s = s.strip().strip("[]")
    if "%" in s: s = s.split("%", 1)[0]
    a = ipaddress.ip_address(s)
    if a.version == 6 and a.ipv4_mapped: a = a.ipv4_mapped
    return a
try:
    t = canon(sys.argv[1])
except ValueError:
    print("bad"); sys.exit(0)
nets = ["0.0.0.0/8","10.0.0.0/8","100.64.0.0/10","127.0.0.0/8","169.254.0.0/16","172.16.0.0/12",
        "192.168.0.0/16","224.0.0.0/4","240.0.0.0/4","::/128","::1/128","fe80::/10","fc00::/7","ff00::/8"]
for n in nets:
    n = ipaddress.ip_network(n)
    if t.version == n.version and t in n:
        print("private"); sys.exit(0)
for line in sys.stdin:
    p = line.split()
    if len(p) != 2: continue
    try:
        if canon(p[1]) == t:
            print(p[0]); sys.exit(0)
    except ValueError:
        pass
print("ok:" + str(t))
'
_guard_check_ip() {
  local t="$1"
  [[ "$t" =~ ^[0-9A-Fa-f:.]{2,45}$ ]] || fail "$E_VALIDATION" "'$t' is not an IP address."
  command -v python3 >/dev/null 2>&1 || fail "$E_NOT_INSTALLED" "Blocking an address needs python3 on this box."
  # Collected first: the classifier stops reading at its first match, and a
  # writer still feeding a pipe would die of SIGPIPE and read as "bad".
  local verdict prot; prot=$(_guard_protected_addrs)
  verdict=$(python3 -I -c "$_GUARD_IP_PY" "$t" <<<"$prot" 2>/dev/null) || verdict="bad"
  case "$verdict" in
    ok:*)    G_CANON="${verdict#ok:}" ;;
    private) fail "$E_PERMISSION" "$t is a private or local address, and those are never blocked." ;;
    own)     fail "$E_PERMISSION" "$t is this server's own address." ;;
    live)    fail "$E_PERMISSION" "$t is where someone is logged in from right now." ;;
    recent)  fail "$E_PERMISSION" "$t logged in successfully in the last 30 days, so it is never blocked." ;;
    service) fail "$E_PERMISSION" "$t is one of 5dive's own servers." ;;
    *)       fail "$E_VALIDATION" "'$t' is not an IP address." ;;
  esac
}

_guard_check_key() {  # <fp> <baseline json>
  local fp="$1" baseline="$2"
  [[ "$fp" =~ ^SHA256:[A-Za-z0-9+/]{43}$ ]] || fail "$E_VALIDATION" "A key is named by its fingerprint, SHA256: and 43 characters."
  local acct file kfp comment found=0 keys
  keys=$(_guard_key_lines) || keys=""
  while IFS=$'\t' read -r acct file kfp comment; do
    [[ "$kfp" == "$fp" ]] || continue
    _guard_protected_account "$acct" && fail "$E_PERMISSION" "That key opens an account 5dive runs on ($acct), so it is never switched off."
    [[ "${comment,,}" == *5dive* ]] && fail "$E_PERMISSION" "That key belongs to 5dive, so it is never switched off."
    found=1
  done <<<"$keys"
  (( found )) || fail "$E_NOT_FOUND" "No person on this server has that key."
  _guard_in_baseline "$baseline" "$fp" && fail "$E_PERMISSION" "That key was already here when the step was turned on, so it is not touched."
  G_CANON="$fp"
}

_guard_check_user() {  # <name> <baseline json> <caller seat>
  local u="$1" baseline="$2" caller="$3"
  [[ "$u" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || fail "$E_VALIDATION" "'$u' is not a user name."
  local uid
  uid=$(_guard_passwd_lines | awk -F: -v u="$u" '$1==u {print $3; exit}')
  [[ "$uid" =~ ^[0-9]+$ ]] || fail "$E_NOT_FOUND" "There is no user $u on this server."
  (( uid >= 1000 && uid != 65534 )) || fail "$E_PERMISSION" "$u is a system user, and those are never locked."
  _guard_protected_account "$u" && fail "$E_PERMISSION" "5dive runs on $u, so it is never locked."
  [[ "$u" == "${SUDO_USER:-}" || ( -n "$caller" && ( "$u" == "agent-$caller" || "$u" == "$caller" ) ) ]] \
    && fail "$E_PERMISSION" "You cannot lock yourself."
  grep -qxF "$u" <<<"$(_guard_live_users)" && fail "$E_PERMISSION" "$u is logged in right now, so it is not locked."
  _guard_in_baseline "$baseline" "$u" && fail "$E_PERMISSION" "$u was already here when the step was turned on, so it is not touched."
  G_CANON="$u"
}

_guard_check_port() {  # <n[/tcp|udp]> <baseline json>
  local t="$1" baseline="$2" port proto=tcp
  if [[ "$t" =~ ^([0-9]{1,5})(/(tcp|udp))?$ ]]; then
    port="${BASH_REMATCH[1]}"; [[ -n "${BASH_REMATCH[3]}" ]] && proto="${BASH_REMATCH[3]}"
  else
    fail "$E_VALIDATION" "A port is a number, optionally with /tcp or /udp."
  fi
  port=$((10#$port))
  (( port >= 1 && port <= 65535 )) || fail "$E_VALIDATION" "A port is a number from 1 to 65535."
  local canon="$port/$proto"
  grep -qx "$port" <<<"$(_guard_sshd_ports)" && fail "$E_PERMISSION" "Port $port is how people log in to this server, so it is never closed."
  local lp names pids pid owner listen
  listen=$(_guard_listen) || listen=""
  while IFS=$'\t' read -r lp names pids; do
    [[ "$lp" == "$canon" ]] || continue
    [[ "${names,,}" =~ (5dive|shelld|connectord|sshd) ]] && fail "$E_PERMISSION" "Port $canon is used by 5dive itself, so it is never closed."
    for pid in ${pids//,/ }; do
      [[ -z "$(_guard_own_unit "$pid")" ]] || fail "$E_PERMISSION" "Port $canon is used by 5dive itself, so it is never closed."
      owner=$(_guard_pid_owner "$pid")
      [[ "$owner" == claude || "$owner" == agent-* ]] && fail "$E_PERMISSION" "Port $canon belongs to an agent, so it is never closed."
    done
  done <<<"$listen"
  _guard_in_baseline "$baseline" "$canon" && fail "$E_PERMISSION" "Port $canon was already open when the step was turned on, so it is not touched."
  G_CANON="$canon"
}

# The 5dive service a process runs in, "" when it is not one of ours. The unit is
# what systemd (root) started it in; a process picks its own name (5dive-mail's is
# "MainThread", DIVE-11518). Templates are left out on purpose: 5dive-agent@ and
# 5dive-app@ run what the owner and the agents put there.
_guard_pid_cgroup() { cat "/proc/$1/cgroup" 2>/dev/null || true; }
_guard_own_unit() {  # <pid>
  [[ "$1" =~ ^[0-9]+$ ]] || return 0
  local l re='^[0-9]+:[^:]*:/system\.slice/((5dive-[a-z0-9-]+|shelld|connectord)\.service)(/|$)'
  while IFS= read -r l; do
    [[ "$l" =~ $re ]] && { printf '%s' "${BASH_REMATCH[1]%.service}"; return 0; }
  done <<<"$(_guard_pid_cgroup "$1")"
  return 0
}

# The accounts 5dive and its agents run as. root is NOT here: a key planted on
# root after the step was turned on is the most likely way a break-in stays, and
# the owner's own root keys are in the baseline (fresh rule), so they are never
# touched. The user step already refuses uid 0.
_guard_protected_account() {  # <account name>
  [[ "$1" == claude || "$1" == agent-* ]]
}

_guard_in_baseline() {  # <baseline json array> <item>
  jq -e --arg i "$2" 'index($i) != null' <<<"${1:-[]}" >/dev/null 2>&1
}

# The baseline a step takes when it is turned on: what is already there.
_guard_baseline() {
  case "$1" in
    key)  _guard_key_lines | cut -f3 | sort -u | jq -Rcs 'split("\n") | map(select(length>0))' ;;
    user) _guard_passwd_lines | cut -d: -f1 | sort -u | jq -Rcs 'split("\n") | map(select(length>0))' ;;
    port) _guard_listen | cut -f1 | sort -u | jq -Rcs 'split("\n") | map(select(length>0))' ;;
    *)    printf '[]' ;;
  esac
}

# ---------------------------------------------------------------------------
# the two fix-only steps (DIVE-11423): file, ssh
#
# Neither can be turned on, neither can block on its own: each runs once, for
# one target, on the owner's Apply tap. Both are decided here, root-side, and
# checked again at the tap. Each check sets G_CANON, G_OPEN (1 = the hole is
# there now, 0 = it is already closed) and G_IDENT (which file it was).
# ---------------------------------------------------------------------------

_guard_fix_only() { [[ "$1" == file || "$1" == ssh ]]; }

# Where a secret file may be closed. Everything else is refused: under /etc,
# /usr, /var/lib or /run a service reads files through the open mode, and a
# tighter one stops it (the web server's own config, a unit's settings).
_guard_file_roots() { printf '%s' /srv:/opt:/home:/root:/var/www:/var/backups:/tmp; }

# The mode change. The path is walked from / one folder at a time and no
# symlink is followed anywhere; the mode is changed on the file handle that was
# checked, so nothing swapped into the path afterwards is reached. Content is
# never opened. It only takes rights away: the bits for other accounts.
#   check <path> <roots>          {v:open|closed|no, ident, why}
#   close <path> <roots> <ident>  {ident, old, new}, rc 1 = nothing changed
#   undo  <path> <roots> <that>   rc 2 = the file is not as the fix left it
_GUARD_FILE_PY='
import grp, json, os, pwd, stat, subprocess, sys
op, raw, roots = sys.argv[1], os.fsencode(sys.argv[2]), sys.argv[3].split(":")
def no(why):
    print(json.dumps({"v": "no", "why": why})); sys.exit(0 if op == "check" else 1)
try: path = raw.decode("utf-8")
except UnicodeDecodeError: no("the path is not plain text")
if not path.isprintable() or len(path) > 400: no("the path is too long or has characters that cannot be shown")
parts = path.split("/")
if parts[0] != "" or len(parts) < 3 or any(p in ("", ".", "..") for p in parts[1:]):
    no("give the full path, with no .. or // in it")
if not any(path.startswith(r + "/") for r in roots):
    no("only files under " + ", ".join(roots) + " are closed this way; anywhere else the system itself may need to read them")
fd = os.open("/", os.O_PATH | os.O_DIRECTORY)
try:
    for p in parts[1:-1]:
        nfd = os.open(p, os.O_PATH | os.O_NOFOLLOW | os.O_DIRECTORY, dir_fd=fd); os.close(fd); fd = nfd
    f = os.open(parts[-1], os.O_PATH | os.O_NOFOLLOW, dir_fd=fd)
except FileNotFoundError: no("there is no such file")
except OSError: no("part of the path is a link or not a folder")
st = os.fstat(f)
if stat.S_ISLNK(st.st_mode): no("it is a link, not a file")
if not stat.S_ISREG(st.st_mode): no("it is not a regular file")
born = subprocess.run(["stat", "-L", "-c", "%w", "/proc/self/fd/%d" % f], pass_fds=[f], capture_output=True, text=True,
                      env={"PATH": "/usr/bin:/bin", "TZ": "UTC", "LC_ALL": "C"}).stdout.strip()
ident = "%d:%d:%d:%s" % (st.st_ino, st.st_uid, st.st_gid, born)
mode = stat.S_IMODE(st.st_mode)
def put(m):
    os.chmod("/proc/self/fd/%d" % f, m)
    if stat.S_IMODE(os.fstat(f).st_mode) != m: sys.exit(1)
if op == "undo":
    was = json.loads(sys.argv[4])
    if ident != was["ident"] or mode != was["new"]: sys.exit(2)
    put(was["old"]); sys.exit(0)
if not mode & 0o007:
    if op == "check": print(json.dumps({"v": "closed", "ident": ident})); sys.exit(0)
    sys.exit(1)
if st.st_nlink != 1: no("the same file also has another name on this server, so closing it could reach further")
if mode & 0o001: no("it is a program other accounts run")
# A file the web server opens itself must stay readable to it after the change.
name = parts[-1]
if name.endswith(".php") or name.startswith(".ht"):
    web = []
    for a in ("www-data", "caddy", "nginx", "apache", "http"):
        try: web.append(pwd.getpwnam(a))
        except KeyError: pass
    def reads(a):
        if a.pw_uid == st.st_uid: return True
        try: member = a.pw_gid == st.st_gid or a.pw_name in grp.getgrgid(st.st_gid).gr_mem
        except KeyError: member = False
        return member and bool(mode & 0o040)
    own_site = name.endswith(".php") and st.st_uid != 0
    if web and not own_site and not any(reads(a) for a in web):
        no("the web server reads this file as another account, so closing it would stop the site; its group has to change first")
if op == "check": print(json.dumps({"v": "open", "ident": ident})); sys.exit(0)
if ident != sys.argv[4]: sys.exit(1)
new = mode & ~0o007
put(new)
print(json.dumps({"ident": ident, "old": mode, "new": new}))
'
_guard_file_py() { python3 -I -c "$_GUARD_FILE_PY" "$1" "$2" "$(_guard_file_roots)" "${@:3}"; }

_guard_check_file() {  # <path>
  local t="$1" r v
  [[ "$t" != *[[:cntrl:]]* ]] || fail "$E_VALIDATION" "A path is one line with no control characters."
  command -v python3 >/dev/null 2>&1 || fail "$E_NOT_INSTALLED" "Closing a file needs python3 on this box."
  r=$(_guard_file_py check "$t" 2>/dev/null) || r=""
  v=$(jq -r '.v // empty' <<<"$r" 2>/dev/null) || v=""
  case "$v" in
    open)   G_OPEN=1 ;;
    closed) G_OPEN=0 ;;
    no)     fail "$E_PERMISSION" "That file is not closed: $(jq -r .why <<<"$r")." ;;
    *)      fail "$E_GENERIC" "The file could not be checked, so nothing is offered." ;;
  esac
  G_IDENT=$(jq -r .ident <<<"$r")
  G_CANON="$t"
}

# sshd keeps the FIRST value it reads and reads the folder in name order, so
# this name sorts before 5dive's own 00-5dive-hardening.conf.
GUARD_SSH_DROPIN="00-00-5dive-no-passwords.conf"
_guard_sshd_T()          { sshd -T 2>/dev/null; }
_guard_sshd_test()       { sshd -t >/dev/null 2>&1; }
_guard_sshd_dropin_dir() { printf '%s' /etc/ssh/sshd_config.d; }
_guard_sshd_files()      { printf '%s\n' /etc/ssh/sshd_config; ls -1 /etc/ssh/sshd_config.d/*.conf 2>/dev/null; return 0; }
_guard_sshd_reload()     { systemctl try-reload-or-restart ssh >/dev/null 2>&1 || systemctl try-reload-or-restart sshd >/dev/null 2>&1; }

_guard_ssh_val() { awk -v k="$1" '$1 == k { $1 = ""; sub(/^ /, ""); print }' <<<"$2"; }   # <key> <sshd -T text>
_guard_ssh_pw_open() {  # <sshd -T text> — rc 0 when a password still opens a login
  [[ "$(_guard_ssh_val passwordauthentication "$1")" == yes ]] && return 0
  [[ "$(_guard_ssh_val kbdinteractiveauthentication "$1")" == yes && "$(_guard_ssh_val usepam "$1")" == yes ]]
}

# The accounts a login key really opens under these settings, one per line: a
# login shell, sshd lets the account in, and sshd accepts the key file (it
# ignores one that other accounts could change).
_guard_ssh_key_accounts() {  # <sshd -T text>
  local eff="$1" acct file fp rest shell groups g ok p m keys pw prl au ag du dg
  keys=$(_guard_key_lines) || keys=""; pw=$(_guard_passwd_lines) || pw=""
  prl=$(_guard_ssh_val permitrootlogin "$eff")
  au=" $(_guard_ssh_val allowusers "$eff" | tr '\n' ' ') "; du=" $(_guard_ssh_val denyusers "$eff" | tr '\n' ' ') "
  ag=" $(_guard_ssh_val allowgroups "$eff" | tr '\n' ' ') "; dg=" $(_guard_ssh_val denygroups "$eff" | tr '\n' ' ') "
  while IFS=$'\t' read -r acct file fp rest; do
    [[ -n "$fp" ]] || continue
    shell=$(awk -F: -v u="$acct" '$1 == u { print $7; exit }' <<<"$pw")
    [[ "$shell" != */nologin && "$shell" != */false ]] || continue
    [[ "$acct" != root || "$prl" == yes || "$prl" == prohibit-password || "$prl" == without-password ]] || continue
    [[ -z "${au// /}" || "$au" == *" $acct "* ]] || continue
    [[ "$du" != *" $acct "* ]] || continue
    groups=$(_guard_groups_of "$acct"); ok=1; [[ -z "${ag// /}" ]] || ok=0
    for g in ${groups//,/ }; do
      [[ "$ag" != *" $g "* ]] || ok=1
      if [[ "$dg" == *" $g "* ]]; then ok=0; break; fi
    done
    for p in "$file" "${file%/*}" "${file%/*/*}"; do
      m=$(stat -c %a -- "$p" 2>/dev/null) || m=777
      (( (8#$m & 8#022) == 0 )) || ok=0
    done
    if (( ok )); then printf '%s\n' "$acct"; fi
  done <<<"$keys" | sort -u
  return 0
}

_guard_check_ssh() {  # passwords
  [[ "$1" == passwords ]] || fail "$E_VALIDATION" "The ssh step does one thing: 5dive guard fix ssh passwords."
  local eff f have who u files
  eff=$(_guard_sshd_T) || eff=""
  [[ -n "$eff" ]] || fail "$E_GENERIC" "The SSH settings could not be read, so nothing is offered."
  G_CANON=passwords; G_IDENT=""; G_OPEN=0
  _guard_ssh_pw_open "$eff" || return 0
  G_OPEN=1
  # Nobody may be locked out: keys work here, and everyone who comes in with a
  # password today has one.
  [[ "$(_guard_ssh_val pubkeyauthentication "$eff")" != no ]] || fail "$E_PERMISSION" "Login keys are switched off on this server, so passwords stay: turning them off would lock everyone out."
  f=$(_guard_ssh_val authorizedkeysfile "$eff")
  [[ -z "$f" || "$f" == *.ssh/authorized_keys* ]] || fail "$E_PERMISSION" "This server keeps its login keys somewhere else, so it cannot be checked that one works."
  [[ "$(_guard_ssh_val authenticationmethods "$eff")" != *@(password|keyboard-interactive)* ]] \
    || fail "$E_PERMISSION" "This server asks for a password as a second step on purpose, so it is not turned off."
  have=$(_guard_ssh_key_accounts "$eff")
  [[ -n "$have" ]] || fail "$E_PERMISSION" "No login key works on this server yet: turning passwords off would lock everyone out. Add a key first."
  who=$(_guard_auth_lines $(( $(_guard_now) - 30 * 86400 )) \
    | awk '/ Accepted (password|keyboard-interactive[^ ]*) for / { for (i = 1; i < NF; i++) if ($i == "for") { print $(i+1); break } }' | sort -u) || who=""
  while IFS= read -r u; do
    [[ -n "$u" ]] || continue
    grep -qxF -- "$u" <<<"$have" || fail "$E_PERMISSION" "$(_guard_clean "$u" 32) logs in with a password and has no login key, so turning passwords off would lock them out. Add a key first."
  done <<<"$who"
  # A Match block overrides the general setting, so the fix would not reach it.
  files=$(_guard_sshd_files) || files=""
  while IFS= read -r f; do
    [[ -r "$f" ]] || continue
    if awk 'tolower($1) == "match" { m = (tolower($2) != "all") } m && tolower($1) ~ /^(passwordauthentication|kbdinteractiveauthentication)$/ && tolower($2) == "yes" { hit = 1 } END { exit !hit }' "$f"; then
      fail "$E_PERMISSION" "A Match rule in $f allows passwords for some logins; that line has to be changed by hand."
    fi
  done <<<"$files"
}

_guard_ssh_apply() {  # <id>
  local d f tmp eff
  d=$(_guard_sshd_dropin_dir); f="$d/$GUARD_SSH_DROPIN"
  [[ -d "$d" && ! -L "$d" ]] || return 1
  if [[ -e "$f" || -L "$f" ]]; then   # only a file an earlier fix wrote is replaced
    [[ -f "$f" && ! -L "$f" ]] && grep -q '^# 5dive-guard:' -- "$f" || return 1
  fi
  tmp=$(mktemp "$d/.5dive-guard.XXXXXX") || return 1
  { printf '# 5dive-guard:%s\n# Password logins are off, on the owner'"'"'s yes. Undo: 5dive guard undo %s\nPasswordAuthentication no\nKbdInteractiveAuthentication no\n' "$1" "$1" >"$tmp" \
      && chmod 644 "$tmp" && mv -f "$tmp" "$f"; } || { rm -f "$tmp"; return 1; }
  # Valid, and really winning, before the running sshd is told.
  if _guard_sshd_test && eff=$(_guard_sshd_T) && [[ -n "$eff" ]] && ! _guard_ssh_pw_open "$eff" && _guard_sshd_reload; then
    jq -cn --arg f "$f" '{file:$f}'; return 0
  fi
  rm -f "$f"; _guard_sshd_reload || true
  return 1
}

_guard_ssh_lift() {  # <id> — rc 2: the file is gone or no longer ours
  local f keep; f="$(_guard_sshd_dropin_dir)/$GUARD_SSH_DROPIN"
  [[ -f "$f" && ! -L "$f" ]] && grep -qx "# 5dive-guard:$1" -- "$f" || return 2
  keep=$(cat -- "$f") || return 1
  rm -f "$f" || return 1
  if _guard_sshd_test && _guard_sshd_reload; then return 0; fi
  printf '%s\n' "$keep" >"$f"; _guard_sshd_reload || true
  return 1
}

# A fix something else undid is over: its row must not stand in the way of
# offering it again.
_guard_retire_undone() {  # <step> <canon>
  local id
  for id in $(db "SELECT id FROM guard_blocks WHERE step=$(sqlq "$1") AND target=$(sqlq "$2") AND status='active';"); do
    db "UPDATE guard_blocks SET status='undone', ended_at=$(_guard_now), ended_by='something else' WHERE id=$id AND status='active';" >/dev/null
    _guard_log undo "$1" "$2" "$id" "" "something else" "found open again"
  done
  return 0
}

# One tap at a time: a double tap must not apply twice.
_guard_fix_lock_file() { printf '%s' /run/5dive-guard-fix.lock; }
_guard_fix_lock() {
  local fd
  { exec {fd}>"$(_guard_fix_lock_file)"; } 2>/dev/null && flock -w 30 "$fd" \
    || fail "$E_CONFLICT" "Another fix is being applied right now; tap again in a minute."
}

# ---------------------------------------------------------------------------
# apply / undo
# ---------------------------------------------------------------------------

_guard_fw_backend() {
  if command -v nft >/dev/null 2>&1; then printf 'nft'
  elif command -v iptables >/dev/null 2>&1; then printf 'iptables'
  else return 1; fi
}

# The nft match for a block: "ip saddr X" / "ip6 saddr X" / "tcp dport N".
_guard_nft_match() {  # <step> <canon>
  case "$1" in
    ip)   if [[ "$2" == *:* ]]; then printf 'ip6 saddr %s' "$2"; else printf 'ip saddr %s' "$2"; fi ;;
    port) printf '%s dport %s' "${2#*/}" "${2%/*}" ;;
  esac
}
# The iptables arguments for a block, before the -j.
_guard_ipt_spec() {  # <step> <canon>
  case "$1" in
    ip)   printf -- '-s %s' "$2" ;;
    port) printf -- '-p %s --dport %s' "${2#*/}" "${2%/*}" ;;
  esac
}
_guard_ipt_tools() {  # <step> <canon> — which of iptables/ip6tables the rule goes into
  if [[ "$1" == ip ]]; then
    if [[ "$2" == *:* ]]; then printf 'ip6tables'; else printf 'iptables'; fi
  else
    printf 'iptables'; command -v ip6tables >/dev/null 2>&1 && printf ' ip6tables'
  fi
  return 0
}

_guard_fw_has() {  # <backend> <step> <canon> <id>
  local tag="5dive-guard:$4"
  if [[ "$1" == nft ]]; then
    local rules; rules=$(nft -a list chain inet "$GUARD_NFT_TABLE" input 2>/dev/null) || return 1
    grep -qF "comment \"$tag\"" <<<"$rules"
  else
    local t spec; spec=$(_guard_ipt_spec "$2" "$3")
    for t in $(_guard_ipt_tools "$2" "$3"); do
      # shellcheck disable=SC2086  # spec is our own fixed words
      "$t" -w -C INPUT $spec -m comment --comment "$tag" -j DROP >/dev/null 2>&1 || return 1
    done
  fi
}

_guard_fw_add() {  # <backend> <step> <canon> <id>
  local tag="5dive-guard:$4"
  if [[ "$1" == nft ]]; then
    local match; match=$(_guard_nft_match "$2" "$3") || return 1
    nft -f - <<NFT || return 1
table inet ${GUARD_NFT_TABLE} {
  chain input { type filter hook input priority -5; policy accept; }
}
add rule inet ${GUARD_NFT_TABLE} input ${match} counter drop comment "${tag}"
NFT
  else
    local t spec; spec=$(_guard_ipt_spec "$2" "$3")
    for t in $(_guard_ipt_tools "$2" "$3"); do
      # shellcheck disable=SC2086
      "$t" -w -I INPUT $spec -m comment --comment "$tag" -j DROP || return 1
    done
  fi
}

_guard_fw_del() {  # <backend> <step> <canon> <id>
  local tag="5dive-guard:$4" h n
  if [[ "$1" == nft ]]; then
    for h in $(nft -a list chain inet "$GUARD_NFT_TABLE" input 2>/dev/null \
                 | grep -F "comment \"$tag\"" | sed -n 's/.*# handle \([0-9]\{1,\}\).*/\1/p'); do
      nft delete rule inet "$GUARD_NFT_TABLE" input handle "$h" || return 1
    done
  else
    local t spec; spec=$(_guard_ipt_spec "$2" "$3")
    for t in $(_guard_ipt_tools "$2" "$3"); do
      for n in 1 2 3 4 5; do
        # shellcheck disable=SC2086
        "$t" -w -C INPUT $spec -m comment --comment "$tag" -j DROP >/dev/null 2>&1 || break
        # shellcheck disable=SC2086
        "$t" -w -D INPUT $spec -m comment --comment "$tag" -j DROP || return 1
      done
    done
  fi
  return 0
}

# Apply a block. Prints the JSON its undo needs; rc != 0 = nothing changed.
_guard_apply() {  # <step> <canon> <id>
  local step="$1" t="$2" id="$3"
  case "$step" in
    ip|port)
      local be; be=$(_guard_fw_backend) || { warn "no nft or iptables on this server"; return 1; }
      _guard_fw_add "$be" "$step" "$t" "$id" >/dev/null 2>&1 || { _guard_fw_del "$be" "$step" "$t" "$id" >/dev/null 2>&1; return 1; }
      jq -cn --arg b "$be" '{backend:$b}' ;;
    key)
      local acct file kfp comment files=() f keys
      keys=$(_guard_key_lines) || keys=""
      while IFS=$'\t' read -r acct file kfp comment; do
        [[ "$kfp" == "$t" ]] || continue
        _guard_protected_account "$acct" && return 1
        [[ " ${files[*]-} " == *" $file "* ]] || files+=("$file")
      done <<<"$keys"
      (( ${#files[@]} )) || return 1
      for f in "${files[@]}"; do _guard_key_rewrite "$f" "$t" "$id" off || return 1; done
      printf '%s\n' "${files[@]}" | jq -Rcs '{files: (split("\n") | map(select(length>0)))}' ;;
    user)
      local sh pass exp locked=0
      sh=$(_guard_shadow_line "$t") || return 1
      [[ -n "$sh" ]] || return 1
      pass=$(cut -d: -f2 <<<"$sh"); exp=$(cut -d: -f8 <<<"$sh")
      [[ "$pass" == '!'* ]] && locked=1
      usermod -L "$t" >/dev/null 2>&1 || return 1
      usermod -e 1 "$t" >/dev/null 2>&1 || { (( locked )) || usermod -U "$t" >/dev/null 2>&1; return 1; }
      jq -cn --arg l "$locked" --arg e "$exp" '{was_locked:($l=="1"), expire:$e}' ;;
    file) _guard_file_py close "$t" "${GUARD_WANT_IDENT:-}" ;;
    ssh)  _guard_ssh_apply "$id" ;;
    *) return 1 ;;
  esac
}

# Lift a block. rc 1 = it could not be lifted (the row stays active); rc 2 (file,
# ssh) = something else changed it since, so there is nothing left to undo.
_guard_lift() {  # <step> <canon> <id> <undo data json>
  local step="$1" t="$2" id="$3" data="${4:-}"
  [[ -n "$data" ]] || data='{}'
  case "$step" in
    ip|port)
      local be; be=$(jq -r '.backend // empty' <<<"$data" 2>/dev/null)
      [[ -n "$be" ]] || be=$(_guard_fw_backend) || return 1
      _guard_fw_del "$be" "$step" "$t" "$id" >/dev/null 2>&1 ;;
    key)
      local f files
      files=$(jq -r '.files[]? // empty' <<<"$data" 2>/dev/null) || files=""
      while IFS= read -r f; do
        [[ -n "$f" ]] || continue
        _guard_key_rewrite "$f" "$t" "$id" on || return 1
      done <<<"$files"
      return 0 ;;
    user)
      local locked exp
      locked=$(jq -r '.was_locked // false' <<<"$data" 2>/dev/null)
      exp=$(jq -r '.expire // ""' <<<"$data" 2>/dev/null)
      if [[ "$locked" != true ]]; then usermod -U "$t" >/dev/null 2>&1 || return 1; fi
      if [[ "$exp" =~ ^[0-9]+$ ]]; then
        usermod -e "$(date -u -d "@$((exp * 86400))" +%F)" "$t" >/dev/null 2>&1 || return 1
      else
        usermod -e "" "$t" >/dev/null 2>&1 || return 1
      fi ;;
    file) _guard_file_py undo "$t" "$data" >/dev/null 2>&1 ;;
    ssh)  _guard_ssh_lift "$id" ;;
    *) return 1 ;;
  esac
}

# Switch one key's lines off (prefix) or back on (strip the prefix). Only a
# regular file in a real .ssh directory; rewritten in place so its owner and
# mode stay as they were.
#
# Never read or written as root (DIVE-10817): the file sits in a home its
# account controls, and that account is the one being blocked. A root write
# after the `-L` check follows a symlink planted in the gap and lands anywhere
# (/root/.ssh/authorized_keys, /etc/sudoers.d/…). So the read and the rewrite
# run AS THE ACCOUNT whose home holds the file (uid/gid from passwd, never from
# the file), and a planted link can only reach what that account could already
# write. The lines are numbered from the one read the rewrite uses, so a swap
# between the fingerprint pass and the rewrite cannot shift the marks.
_guard_key_rewrite() {  # <file> <fp> <id> on|off
  local f="$1" fp="$2" id="$3" how="$4" tag="#5dive-guard:$3 "
  [[ -f "$f" && ! -L "$f" && ! -L "${f%/*}" ]] || return 1
  local who raw; who=$(_guard_key_owner "$f") || return 1
  _guard_key_read "${who%%:*}" "${who#*:}" "$f" || return 1
  raw=$GUARD_KEY_RAW
  local out="" line n=0 hit=0
  if [[ "$how" == off ]]; then
    local -A mark=()
    local marks; marks=$(_guard_key_fp_lines /dev/stdin < <(printf '%s' "$raw") | awk -F'\t' -v fp="$fp" '$2==fp {print $1"\t"}') || marks=""
    while IFS=$'\t' read -r n _; do [[ -z "$n" ]] || mark[$n]=1; done <<<"$marks"
    n=0
    while IFS= read -r line || [[ -n "$line" ]]; do
      n=$((n + 1))
      if [[ -n "${mark[$n]:-}" ]]; then out+="${tag}${line}"$'\n'; hit=1; else out+="${line}"$'\n'; fi
    done < <(printf '%s' "$raw")
  else
    while IFS= read -r line || [[ -n "$line" ]]; do
      if [[ "$line" == "$tag"* ]]; then out+="${line#"$tag"}"$'\n'; hit=1; else out+="${line}"$'\n'; fi
    done < <(printf '%s' "$raw")
  fi
  (( hit )) || { [[ "$how" == on ]] && return 0; return 1; }
  printf '%s' "$out" | _guard_as "${who%%:*}" "${who#*:}" tee -- "$f" >/dev/null
}

# "<uid>:<gid>" of the account whose ~/.ssh holds <file>, from passwd: the
# same pairing _guard_key_lines found the file by. No account, no rewrite.
_guard_key_owner() {  # <file>
  local name uid gid home pw
  pw=$(_guard_passwd_lines) || return 1
  while IFS=: read -r name _ uid gid _ home _; do
    [[ -n "$home" && "$uid" =~ ^[0-9]+$ && "$gid" =~ ^[0-9]+$ ]] || continue
    if [[ "$1" == "$home/.ssh/authorized_keys" || "$1" == "$home/.ssh/authorized_keys2" ]]; then
      printf '%s:%s' "$uid" "$gid"; return 0
    fi
  done <<<"$pw"
  return 1
}

# Read a key file AS its account, bounded: a link swapped in for a FIFO or
# /dev/zero cannot hang or flood root. Over the cap is refused, never cut
# (a cut file written back would lose keys). Sets GUARD_KEY_RAW to the bytes
# exactly, trailing newlines kept (a $(…) would drop them and undo would not
# restore the file byte for byte).
GUARD_KEY_MAX_BYTES=1048576
_guard_key_read() {  # <uid> <gid> <file>
  local raw LC_ALL=C
  GUARD_KEY_RAW=""
  raw=$(_guard_as "$1" "$2" timeout 10 head -c "$((GUARD_KEY_MAX_BYTES + 1))" -- "$3" && printf x) || return 1
  raw=${raw%x}
  (( ${#raw} <= GUARD_KEY_MAX_BYTES )) || return 1
  GUARD_KEY_RAW=$raw
}

# Run a command as <uid>:<gid> with that account's groups and no way back up.
_guard_as() {  # <uid> <gid> <cmd...>
  local u="$1" g="$2"; shift 2
  setpriv --reuid="$u" --regid="$g" --init-groups --no-new-privs -- "$@"
}

# ---------------------------------------------------------------------------
# undo / keep
# ---------------------------------------------------------------------------

_guard_proof_args() {  # parse <id> [--proof=] [--by=] into G_ID G_PROOF G_BY
  G_ID="" G_PROOF="" G_BY=""
  local a
  for a in "$@"; do
    case "$a" in
      --proof=*) G_PROOF="${a#*=}" ;;
      --by=*)    G_BY=$(_guard_clean "${a#*=}" 64) ;;
      -*) fail "$E_USAGE" "unknown flag: $a" ;;
      *) [[ -z "$G_ID" ]] || fail "$E_USAGE" "Give one block number."; G_ID="$a" ;;
    esac
  done
  [[ "$G_ID" =~ ^[0-9]{1,12}$ ]] || fail "$E_USAGE" "Give the block's number."
}

_guard_undo() {
  local caller="$1"; shift
  _guard_proof_args "$@"
  local id="$G_ID"
  local row; row=$(db "SELECT step||x'1f'||target||x'1f'||seat||x'1f'||status||x'1f'||undo_hash||x'1f'||COALESCE(undo_data,'')
                       FROM guard_blocks WHERE id=$id;")
  [[ -n "$row" ]] || fail "$E_NOT_FOUND" "There is no block #$id."
  local step target bseat status uhash data
  IFS=$'\x1f' read -r step target bseat status uhash data <<<"$row"
  # The owner, the seat that made it, or anyone carrying the Undo button's proof.
  # Undoing a file or ssh fix opens the hole again, so there the seat needs the tap too.
  if [[ -n "$caller" ]] && { [[ "$caller" != "$bseat" ]] || _guard_fix_only "$step"; }; then
    [[ "$G_PROOF" =~ ^[0-9a-f]{32}$ && "$(_human_nonce_sha "$G_PROOF")" == "$uhash" ]] \
      || fail "$E_PERMISSION" "Only the owner's Undo tap or the agent that made it can undo block #$id."
  fi
  local by="${G_BY:-${caller:-${SUDO_USER:-root}}}" shown="$target" lrc=0
  if _guard_fix_only "$step"; then shown=""; fi
  if [[ "$status" != active ]]; then
    ok "Block #$id is already undone." '{id:($i|tonumber), status:$s, target:(if $t == "" then null else $t end), changed:false}' --arg i "$id" --arg s "$status" --arg t "$shown"
    return 0
  fi
  _guard_lift "$step" "$target" "$id" "$data" || lrc=$?
  if (( lrc == 2 )) && _guard_fix_only "$step"; then
    _guard_retire_undone "$step" "$target"
    fail "$E_CONFLICT" "Something else changed this after the fix, so there was nothing left to undo."
  fi
  (( lrc == 0 )) || fail "$E_GENERIC" "Block #$id could not be lifted; it is still in force."
  local won; won=$(db "UPDATE guard_blocks SET status='undone', undo_at=NULL, ended_at=$(_guard_now), ended_by=$(sqlq "$by")
                       WHERE id=$id AND status='active'; SELECT changes();")
  if [[ "$won" == 1 ]]; then _guard_log undo "$step" "$target" "$id" "$bseat" "$by" ""; fi
  local words; words=$(_guard_undo_words "$step" "$target")
  ok "$words" '{id:($i|tonumber), status:"undone", target:(if $t == "" then null else $t end), changed:true, words:$w}' --arg i "$id" --arg t "$shown" --arg w "$words"
}

_guard_undo_words() {
  case "$1" in
    ip)   printf 'Undone: %s can reach the server again.' "$2" ;;
    key)  printf 'Undone: the login key %s works again.' "$2" ;;
    user) printf 'Undone: %s can log in again.' "$2" ;;
    port) printf 'Undone: port %s is open again.' "$2" ;;
    file) printf 'Undone: other accounts can read %s again.' "$2" ;;
    ssh)  printf 'Undone: SSH accepts passwords again.' ;;
  esac
}

_guard_keep() {
  local caller="$1"; shift
  _guard_proof_args "$@"
  local id="$G_ID"
  local row; row=$(db "SELECT step||x'1f'||target||x'1f'||seat||x'1f'||status||x'1f'||keep_hash||x'1f'||COALESCE(undo_at,'')
                       FROM guard_blocks WHERE id=$id;")
  [[ -n "$row" ]] || fail "$E_NOT_FOUND" "There is no block #$id."
  local step target bseat status khash undo_at
  IFS=$'\x1f' read -r step target bseat status khash undo_at <<<"$row"
  # Keep makes a block permanent: the owner only, or the Keep button's proof.
  if [[ -n "$caller" ]]; then
    [[ "$G_PROOF" =~ ^[0-9a-f]{32}$ && "$(_human_nonce_sha "$G_PROOF")" == "$khash" ]] \
      || fail "$E_PERMISSION" "Only the owner's Keep tap can keep block #$id."
  fi
  [[ "$status" == active ]] || fail "$E_CONFLICT" "Block #$id is already undone, so there is nothing to keep."
  local timer_warn="" said="Kept."
  _guard_needs_timer "$step" 0 && ! _guard_timer_ensure && timer_warn=$(_guard_timer_words "$step" 0)
  [[ -z "$timer_warn" ]] || said="Kept. $timer_warn"
  if [[ -z "$undo_at" ]]; then
    ok "$said" '{id:($i|tonumber), status:"kept", changed:false} + (if $w == "" then {} else {warning:$w} end)' --arg i "$id" --arg w "$timer_warn"
    return 0
  fi
  local by="${G_BY:-${caller:-${SUDO_USER:-root}}}"
  db "UPDATE guard_blocks SET undo_at=NULL WHERE id=$id AND status='active';" >/dev/null
  _guard_log keep "$step" "$target" "$id" "$bseat" "$by" ""
  if [[ -n "$timer_warn" ]]; then   # the tap's own answer is only "Kept."
    local note; note="You kept the block on $(_guard_target_words "$step" "$target"). $timer_warn"
    _guard_card "$bseat" "$(_guard_html "$note")" "$note" "" || true
  fi
  ok "$said" '{id:($i|tonumber), status:"kept", changed:true} + (if $w == "" then {} else {warning:$w} end)' --arg i "$id" --arg w "$timer_warn"
}

# ---------------------------------------------------------------------------
# the timer's sweep
# ---------------------------------------------------------------------------

_guard_sweep() {
  [[ $# -eq 0 ]] || fail "$E_USAGE" "usage: 5dive guard _sweep"
  local now; now=$(_guard_now)
  local undone=() reapplied=() failed=() id step target data be
  local due live
  due=$(db "SELECT id||x'1f'||step||x'1f'||target||x'1f'||COALESCE(undo_data,'') FROM guard_blocks
            WHERE status='active' AND undo_at IS NOT NULL AND undo_at <= $now ORDER BY id;") || due=""
  # 1. lift every block past its time
  while IFS=$'\x1f' read -r id step target data; do
    [[ "$id" =~ ^[0-9]+$ ]] || continue
    if _guard_lift "$step" "$target" "$id" "$data"; then
      db "UPDATE guard_blocks SET status='undone', undo_at=NULL, ended_at=$now, ended_by='timer' WHERE id=$id AND status='active';" >/dev/null
      _guard_log undo "$step" "$target" "$id" "" "timer" "24 hours passed"
      undone+=("$id")
    else
      failed+=("$id")
    fi
  done <<<"$due"
  # 2. put back firewall rules a reboot dropped
  live=$(db "SELECT id||x'1f'||step||x'1f'||target||x'1f'||COALESCE(undo_data,'') FROM guard_blocks
             WHERE status='active' AND step IN ('ip','port') ORDER BY id;") || live=""
  while IFS=$'\x1f' read -r id step target data; do
    [[ "$id" =~ ^[0-9]+$ ]] || continue
    [[ -n "$data" ]] || data='{}'
    be=$(jq -r '.backend // empty' <<<"$data" 2>/dev/null) || be=""
    [[ -n "$be" ]] || be=$(_guard_fw_backend) || continue
    _guard_fw_has "$be" "$step" "$target" "$id" && continue
    if _guard_fw_add "$be" "$step" "$target" "$id" >/dev/null 2>&1; then reapplied+=("$id"); else failed+=("$id"); fi
  done <<<"$live"
  local n=$(( ${#undone[@]} + ${#reapplied[@]} + ${#failed[@]} ))
  if (( JSON_MODE )); then
    jq -cn --arg u "${undone[*]-}" --arg r "${reapplied[*]-}" --arg f "${failed[*]-}" \
      'def ids: split(" ") | map(select(length>0) | tonumber);
       {ok:true, data:{undone:($u|ids), reapplied:($r|ids), failed:($f|ids)}}'
  elif (( n > 0 )); then
    (( ${#undone[@]} )) && echo "Lifted: ${undone[*]}"
    (( ${#reapplied[@]} )) && echo "Put back after a restart: ${reapplied[*]}"
    (( ${#failed[@]} )) && echo "Could not change: ${failed[*]}"
  fi
  (( ${#failed[@]} == 0 )) || return 1
  return 0
}

_guard_unit_dir() { printf '%s' /etc/systemd/system; }

# DIVE-11530: does this block depend on the sweep? A firewall rule is gone
# after a restart until the sweep puts it back; a 24-hour block of any step is
# lifted only by the sweep.
_guard_needs_timer() {  # <step> <hold secs; 0 = until Undo>
  [[ "$1" == ip || "$1" == port ]] || (( $2 > 0 ))
}

# What the owner is told when the timer could not be set up.
_guard_timer_words() {  # <step> <hold secs>
  local w=""
  [[ "$1" == ip || "$1" == port ]] && w="will not survive a restart of the server"
  if (( $2 > 0 )); then w+="${w:+ and }will not lift by itself"; fi
  printf 'Careful: this block %s, because the guard'"'"'s timer could not be set up.' "$w"
}

# Written, enabled and running: files left by a failed enable do not count.
_guard_timer_live() {
  local d; d=$(_guard_unit_dir)
  [[ -f "$d/5dive-guard.timer" && -f "$d/5dive-guard.service" ]] || return 1
  systemctl is-enabled --quiet 5dive-guard.timer >/dev/null 2>&1 || return 1
  systemctl is-active --quiet 5dive-guard.timer >/dev/null 2>&1
}

# DIVE-11530: run by every `install.sh --upgrade`. A box whose blocks were made
# before `fix`, `block` and `keep` set the timer up gets it here. Silent when
# there is nothing to do. Any caller: it only ever writes our own fixed units.
_guard_timer_heal() {
  [[ $# -eq 0 ]] || fail "$E_USAGE" "usage: 5dive guard _timer_heal"
  local n; n=$(db "SELECT COUNT(*) FROM guard_blocks WHERE status='active' AND (step IN ('ip','port') OR undo_at IS NOT NULL);")
  [[ "$n" =~ ^[0-9]+$ ]] || fail "$E_GENERIC" "The guard's blocks could not be read."
  (( n > 0 )) || return 0
  _guard_timer_live && return 0
  _guard_timer_ensure || fail "$E_GENERIC" "The guard's timer could not be set up; $n block(s) in force will not survive a restart or lift by themselves."
  ok "The guard's timer is set up; blocks now survive a restart and lift on time." '{blocks:($n|tonumber), changed:true}' --arg n "$n"
}

# The every-minute timer, written and enabled on the first `guard on` or block.
_guard_timer_ensure() {
  local d; d=$(_guard_unit_dir)
  _guard_timer_live && return 0
  command -v systemctl >/dev/null 2>&1 || return 1
  cat >"$d/5dive-guard.service" <<'UNIT' || return 1
[Unit]
Description=5dive guard: lift blocks after 24 hours, put them back after a restart (DIVE-10767)

[Service]
Type=oneshot
ExecStart=/usr/local/bin/5dive guard _sweep
UNIT
  cat >"$d/5dive-guard.timer" <<'UNIT' || return 1
[Unit]
Description=5dive guard: lift blocks after 24 hours, put them back after a restart (DIVE-10767)

[Timer]
OnBootSec=20s
OnCalendar=*-*-* *:*:00
AccuracySec=5s
Persistent=true

[Install]
WantedBy=timers.target
UNIT
  systemctl daemon-reload >/dev/null 2>&1 || true
  systemctl enable --now 5dive-guard.timer >/dev/null 2>&1
}

# ---------------------------------------------------------------------------
# look — read-only views
# ---------------------------------------------------------------------------

_guard_look() {
  local view="${1:-}"; shift || true
  local since="" a
  for a in "$@"; do
    case "$a" in
      --since=*) since="${a#*=}"; [[ "$since" =~ ^[0-9]{1,12}$ ]] || fail "$E_VALIDATION" "--since is a unix time in seconds." ;;
      *) fail "$E_USAGE" "usage: 5dive guard look auth-fails|logins|ports|users|keys|cron|posture|web|skills [--since=<unix time>] [--json]" ;;
    esac
  done
  local now; now=$(_guard_now)
  case "$view" in
    posture) _guard_look_posture; return ;;   # src/guard_posture.sh (DIVE-11132)
    web)     _guard_look_web "$since"; return ;;
    skills)  _guard_look_skills; return ;;    # src/guard_skills.sh (DIVE-11330)
  esac
  local items auth="" from="" notc='[]' total=0 before='[]'
  case "$view" in
    auth-fails)
      [[ -n "$since" ]] || since=$((now - 3600))
      auth=$(_guard_auth_read "$since") || auth=""
      items=$(awk -v s="$since" '
        $1 == "#start" || $1 < s { next }
        / Failed [a-z-]+ for / && !/ for invalid user / { ip=""; if (match($0, / from [0-9A-Fa-f:.]+ port /)) ip=substr($0, RSTART+6, RLENGTH-12) }
        / Invalid user .* from / { ip=""; if (match($0, / from [0-9A-Fa-f:.]+ port /)) ip=substr($0, RSTART+6, RLENGTH-12) }
        (/ Failed [a-z-]+ for / && !/ for invalid user /) || / Invalid user .* from / {
          if (ip != "") { n[ip]++; if ($1 > last[ip]) last[ip]=$1 }
        }
        END { for (i in n) printf "%s\t%d\t%d\n", i, n[i], last[i] }' <<<"$auth" \
        | sort -t$'\t' -k2,2nr \
        | jq -Rcs 'split("\n") | map(select(length>0) | split("\t") | {ip:.[0], fails:(.[1]|tonumber), last:(.[2]|tonumber)})') || items="[]" ;;
    logins)
      [[ -n "$since" ]] || since=$((now - 86400))
      auth=$(_guard_auth_read "$since") || auth=""
      items=$(awk -v s="$since" '
        $1 == "#start" || $1 < s { next }
        / Accepted [a-z-]+ for [^ ]+ from [0-9A-Fa-f:.]+ port / {
          for (i=1; i<=NF; i++) if ($i=="Accepted") { printf "%s\t%s\t%s\t%s\n", $(i+3), $(i+5), $1, $(i+1); break }
        }' <<<"$auth" \
        | jq -Rcs 'split("\n") | map(select(length>0) | split("\t") | {user:.[0], ip:.[1], at:(.[2]|tonumber), method:.[3]})') || items="[]" ;;
    ports)
      items=$(_guard_listen | sort -u | jq -Rcs 'split("\n") | map(select(length>0) | split("\t")
               | {port:(.[0]|split("/")[0]|tonumber), proto:(.[0]|split("/")[1]), process:(.[1]|split(",")|map(select(length>0))|unique)})') || items="[]" ;;
    users)
      local u
      u=$(_guard_passwd_lines | awk -F: '$3==0 || ($3>=1000 && $3!=65534) {print $1"\t"$3"\t"$7}') || u=""
      items=$(while IFS=$'\t' read -r name uid shell; do
                [[ -n "$name" ]] || continue
                printf '%s\t%s\t%s\t%s\t%s\n' "$name" "$uid" "$(_guard_groups_of "$name")" "$shell" "$(_guard_seen user "$name" "$now")"
              done <<<"$u" | jq -Rcs 'split("\n") | map(select(length>0) | split("\t")
                | {name:.[0], uid:(.[1]|tonumber), groups:(.[2]|split(",")|map(select(length>0))), shell:.[3], first_seen:(.[4]|tonumber)})') || items="[]"
      # a failure is said, never an empty list: the watcher reads that as clean
      local sys; sys=$(_guard_system_users "$now") || fail "$E_GENERIC" "The system accounts could not be listed."
      before=$(jq -c --arg s "$since" '.before | map(select($s == "" or .first_seen >= ($s|tonumber)))' <<<"$sys") || before='[]'
      items=$(jq -c --argjson j "$sys" '. + $j.items' <<<"$items") || items="[]" ;;
    keys)
      items=$(_guard_key_lines | while IFS=$'\t' read -r acct file fp comment; do
                [[ -n "$fp" ]] || continue
                printf '%s\t%s\t%s\t%s\t%s\n' "$acct" "$fp" "$(_guard_mask "$comment")" "$file" "$(_guard_seen key "$acct:$fp" "$now")"
              done | jq -Rcs 'split("\n") | map(select(length>0) | split("\t")
                | {account:.[0], sha256:.[1], comment:.[2], file:.[3], first_seen:(.[4]|tonumber)})') || items="[]" ;;
    cron)
      items=$(_guard_cron_lines | while IFS=$'\t' read -r where h; do
                [[ -n "$h" ]] || continue
                printf '%s\t%s\t%s\n' "$where" "$h" "$(_guard_seen cron "$where:$h" "$now")"
              done | jq -Rcs 'split("\n") | map(select(length>0) | split("\t") | {where:.[0], line_hash:.[1], first_seen:(.[2]|tonumber)})') || items="[]"
      # The cron rows above keep exactly these three keys: the watcher compares
      # whole rows, so one more key would make every old line look new.
      local jobs; jobs=$(_guard_jobs "$now")
      before=$(jq -c --arg s "$since" '.before | map(select($s == "" or .first_seen >= ($s|tonumber)))' <<<"$jobs") || before='[]'
      notc=$(jq -c '.not_checked' <<<"$jobs") || notc='["at jobs and timers: the list could not be built"]'
      items=$(jq -c --argjson j "$jobs" '. + $j.items' <<<"$items") || items="[]" ;;
    *) fail "$E_USAGE" "usage: 5dive guard look auth-fails|logins|ports|users|keys|cron|posture|web|skills [--since=<unix time>] [--json]" ;;
  esac
  [[ -n "$items" ]] || items="[]"
  # for the inventories, --since keeps only what was first seen at or after it
  if [[ -n "$since" && "$view" =~ ^(users|keys|cron)$ ]]; then
    items=$(jq -c --argjson s "$since" 'map(select(.first_seen >= $s))' <<<"$items")
  fi
  # an empty list from a log that is too short is not a clean one: say so
  if [[ "$view" == auth-fails || "$view" == logins ]]; then
    from=$(awk '$1 == "#start" { print $2 }' <<<"$auth")
    total=$(jq length <<<"$items")
    if [[ "$view" == logins ]]; then items=$(jq -c '.[-500:]' <<<"$items"); else items=$(jq -c '.[:500]' <<<"$items"); fi
    notc=$({
      if [[ -z "$from" ]]; then printf 'logins: no login log could be read on this server\n'
      elif (( from > since )); then printf 'logins before %s: the login log starts there, later than the time asked for (%s)\n' "$(_guard_when "$from")" "$(_guard_when "$since")"; fi
      (( total <= 500 )) || printf 'the full list: only 500 of %s are shown (%s)\n' "$total" "$([[ "$view" == logins ]] && printf 'the newest' || printf 'the most failures')"
    } | jq -Rcs 'split("\n") | map(select(length>0))') || notc='[]'
  fi
  if (( JSON_MODE )); then
    printf '%s' "$items" | jq -c --arg v "$view" --arg s "$since" --arg f "$from" --argjson nc "$notc" --argjson b "${before:-[]}" \
      '{ok:true, data:({view:$v, since:(if $s=="" then null else ($s|tonumber) end), items:.}
        + (if $v == "logins" or $v == "auth-fails" then {log_from:(if $f=="" then null else ($f|tonumber) end), not_checked:$nc} else {} end)
        + (if $v == "users" then {before:$b} else {} end)
        + (if $v == "cron" then {before:$b, not_checked:$nc} else {} end))}'
  else
    jq -r '.[] | [.[] | if type=="array" then join(",") else tostring end] | join("\t")' <<<"$items"
    jq -r '.[] | "THERE BEFORE THE FIRST LOOK: " + ([.[] | tostring] | join("\t"))' <<<"${before:-[]}"
    jq -r '.[] | "NOT CHECKED: \(.)"' <<<"$notc"
  fi
}

# first-seen bookkeeping for the inventories (root-only writes).
_guard_seen() {  # <kind> <item> <now> — prints the first time this item was seen
  db "INSERT OR IGNORE INTO guard_seen (kind, item, first_seen) VALUES ($(sqlq "$1"), $(sqlq "$2"), $3);
      SELECT first_seen FROM guard_seen WHERE kind=$(sqlq "$1") AND item=$(sqlq "$2");"
}

# A key's comment, never in full: the first two characters, then a mark.
_guard_mask() {
  local c="${1:-}"
  [[ -z "$c" || "$c" == "no comment" ]] && { printf ''; return 0; }
  printf '%s…' "${c:0:2}"
}

# ---------------------------------------------------------------------------
# what the box looks like — each of these is a seam the unit test replaces
# ---------------------------------------------------------------------------

_guard_passwd_lines() { cat /etc/passwd; }
_guard_group_lines()  { cat /etc/group; }
_guard_shadow_line()  { getent shadow "$1"; }
_guard_pid_owner()    { stat -c %U "/proc/$1" 2>/dev/null || true; }

_guard_groups_of() {  # <user> — supplementary groups, from /etc/group (never `id`)
  _guard_group_lines | awk -F: -v u="$1" '{ n=split($4, m, ","); for (i=1;i<=n;i++) if (m[i]==u) { printf "%s%s", sep, $1; sep="," } }'
}

# Every authorized_keys line on the box: "<account>\t<file>\t<SHA256:fp>\t<comment>".
_guard_key_lines() {
  local name uid gid home f pw
  pw=$(_guard_passwd_lines) || pw=""
  while IFS=: read -r name _ uid gid _ home _; do
    [[ -n "$home" && -d "$home/.ssh" && ! -L "$home/.ssh" ]] || continue
    [[ "$uid" =~ ^[0-9]+$ && "$gid" =~ ^[0-9]+$ ]] || continue
    for f in "$home/.ssh/authorized_keys" "$home/.ssh/authorized_keys2"; do
      [[ -f "$f" && ! -L "$f" ]] || continue
      _guard_key_read "$uid" "$gid" "$f" || continue  # as the account, never root (DIVE-10817)
      _guard_key_fp_lines /dev/stdin < <(printf '%s' "$GUARD_KEY_RAW") | while IFS=$'\t' read -r _ fp comment; do
        printf '%s\t%s\t%s\t%s\n' "$name" "$f" "$fp" "$comment"
      done
    done
  done <<<"$pw"
  return 0
}

# One file's keys: "<line number>\t<SHA256:fp>\t<comment>". Lines already
# switched off (#…) and blank lines are skipped.
_guard_key_fp_lines() {  # <file>
  local f="$1" line n=0 tmp out
  tmp=$(mktemp) || return 0
  while IFS= read -r line || [[ -n "$line" ]]; do
    n=$((n + 1))
    [[ -n "${line// /}" && "$line" != \#* ]] || continue
    printf '%s\n' "$line" >"$tmp"
    out=$(ssh-keygen -l -E sha256 -f "$tmp" 2>/dev/null | awk 'NR == 1') || out=""
    [[ "$out" =~ ^[0-9]+\ (SHA256:[A-Za-z0-9+/]{43})\ (.*)\ \([A-Z0-9-]+\)$ ]] || continue
    printf '%s\t%s\t%s\n' "$n" "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
  done <"$f"
  rm -f "$tmp"
  return 0
}

# Listening sockets: "<port>/<proto>\t<process names, comma>\t<pids, comma>".
_guard_listen() {
  ss -Hlntup 2>/dev/null | awk '
    {
      proto=$1; local=$5; n=split(local, p, ":"); port=p[n]
      if (port !~ /^[0-9]+$/) next
      names=""; pids=""; rest=$0
      while (match(rest, /\("[^"]+",pid=[0-9]+/)) {
        seg=substr(rest, RSTART+2, RLENGTH-2); rest=substr(rest, RSTART+RLENGTH)
        split(seg, q, "\",pid=")
        names=names (names==""?"":",") q[1]; pids=pids (pids==""?"":",") q[2]
      }
      printf "%s/%s\t%s\t%s\n", port, proto, names, pids
    }'
  return 0
}

_guard_sshd_ports() {
  local p
  p=$(sshd -T 2>/dev/null | awk '$1=="port" {print $2}')
  [[ -n "$p" ]] || p=22
  printf '%s\n' "$p"
  _guard_listen | awk -F'\t' '$2 ~ /sshd/ { split($1, a, "/"); print a[1] }'
  return 0
}

_guard_own_addrs() {
  ip -o addr show 2>/dev/null | awk '{ split($4, a, "/"); print a[1] }'
  return 0
}

_guard_live_ssh_sources() {
  # the peers of every established sshd connection, and every `who` host
  ss -Htnp state established 2>/dev/null | awk '/sshd/ {
      for (i=NF; i>0; i--) if ($i ~ /:[0-9]+$/ && $i !~ /^users:/) { print $i; break } }' \
    | sed -E 's/:[0-9]+$//; s/^\[//; s/\]$//'
  who --ips 2>/dev/null | sed -n 's/.*(\([^)]*\)).*/\1/p'
  return 0
}

_guard_live_users() {
  who 2>/dev/null | awk '{print $1}' | sort -u
  return 0
}

_guard_recent_login_sources() {
  local since; since=$(( $(_guard_now) - 30 * 86400 ))
  _guard_auth_lines "$since" | awk '/ Accepted [a-z-]+ for / { for (i=1;i<NF;i++) if ($i=="from") { print $(i+1); break } }'
  last -i -s -30days 2>/dev/null | awk 'NF>=3 && $3 ~ /^[0-9A-Fa-f:.]+$/ && $3 != "0.0.0.0" {print $3}'
  return 0
}

# 5dive's own servers: the API base, the app, a2a, the installer, and every
# https/wss host in the box's connector env.
_guard_service_addrs() {
  local h hosts
  # A box with no connector env is normal: the grep's no-match must not
  # empty the fixed list above (pipefail), so it is tolerated in place.
  hosts=$( { five_api_base 2>/dev/null; printf '\nhttps://my.5dive.ai\nhttps://a2a.5dive.ai\nhttps://install.5dive.ai\n'
             grep -hoE '(https?|wss?)://[A-Za-z0-9.-]+' /etc/5dive/connectord.env 2>/dev/null || :; } \
           | sed -nE 's#^[a-z]+://([A-Za-z0-9.-]+).*#\1#p' | sort -u) || hosts=""
  for h in $hosts; do
    getent ahosts "$h" 2>/dev/null | awk '{print $1}' | sort -u
  done
  return 0
}

# The login log files, live and rotated, compressed or not: auth.log on
# Debian/Ubuntu, secure elsewhere. The first of the two that exists.
_guard_auth_log_bases() { printf '%s\n' /var/log/auth.log /var/log/secure; }
_guard_auth_log_files() {
  local base f
  for base in $(_guard_auth_log_bases); do
    [[ -e "$base" || -e "$base.1" ]] || continue
    for f in "$base" "$base"[.-]*; do
      [[ -f "$f" && "${f#"$base"}" =~ ^([.-][0-9]+)?(\.(gz|xz|bz2|zst))?$ ]] && printf '%s\n' "$f"
    done
    return 0
  done
  return 0
}

# The time of the oldest entry the journal still holds; nothing without one.
_guard_journal_start() {
  journalctl -q --no-pager -o short-unix --system 2>/dev/null | awk '$1 ~ /^[0-9]/ { print int($1); exit }' || true
}

# <since> <before, 0 = no end> <file>… — sshd's lines in that window, oldest
# first, then "#start <unix time>": how far back the files go without a hole. A
# file that cannot be read is a hole: older files still count, #start stops at it. Files are read newest first and only
# until one begins at or before <since>; grep does the bulk, because an auth.log
# can be hundreds of megabytes.
_GUARD_AUTH_FILES_PY='
import sys, os, re, gzip, datetime, subprocess
since, before = int(sys.argv[1]), int(sys.argv[2])
def when(line, mtime):
    try:
        return int(datetime.datetime.fromisoformat(line.split(None, 1)[0]).timestamp())
    except Exception:
        pass
    # the old syslog stamp has no year: the latest one that is not after the file was last written
    y = datetime.datetime.fromtimestamp(mtime).year
    for year in (y, y - 1):
        try:
            t = int(datetime.datetime.strptime("%d %s" % (year, line[:15]), "%Y %b %d %H:%M:%S").timestamp())
        except Exception:
            continue
        if t <= mtime + 86400: return t
    return None
def first(path, mtime):
    with (gzip.open if path.endswith(".gz") else open)(path, "rb") as f:
        empty = True
        for _ in range(200):
            line = f.readline(65536)
            if not line: break
            empty = False
            t = when(line.decode("utf-8", "replace"), mtime)
            if t is not None: return t
    if empty: return None
    raise ValueError("no time in it")
files = []
for path in sys.argv[3:]:
    mtime = 0
    try:
        mtime = os.stat(path).st_mtime
        t = first(path, mtime)
        if t is not None: files.append((t, True, path, mtime))
    except Exception:
        files.append((int(mtime), False, path, mtime))
files.sort(key=lambda x: x[0], reverse=True)
rx = re.compile(r"sshd(?:-session)?\[\d+\]: (.*)")
start, hole, chunks = None, False, []
for t0, ok, path, mtime in files:
    if not ok: hole = True
    if not ok or (before and t0 >= before):
        if not hole: start = t0
        continue
    gz = None
    if path.endswith(".gz"):
        gz = subprocess.Popen(["gzip", "-dc", "--", path], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        g = subprocess.Popen(["grep", "-aF", "sshd"], stdin=gz.stdout, stdout=subprocess.PIPE)
        gz.stdout.close()
    else:
        g = subprocess.Popen(["grep", "-aF", "--", "sshd", path], stdout=subprocess.PIPE)
    out = []
    for raw in g.stdout:
        line = raw.decode("utf-8", "replace")
        m = rx.search(line)
        if not m: continue
        t = when(line, mtime)
        if t is None or t < since or (before and t >= before): continue
        out.append("%d %s" % (t, m.group(1)))
    bad = g.wait() > 1
    if gz is not None and gz.wait() != 0: bad = True
    chunks.append(out)
    hole = hole or bad
    if not hole: start = t0
    if t0 <= since: break
for out in reversed(chunks):
    for line in out: print(line)
if start is not None: print("#start %d" % start)
'

# sshd's log lines since <unix time>, oldest first, as "<unix time> <message>",
# and one "#start <unix time>" line: how far back the log really goes. No #start
# line: no login log could be read. The journal answers alone when it reaches back
# to <since>; when it does not, or holds no sshd line, the log files fill in what
# is older (DIVE-11488: they rotate, and only the live one was read).
_guard_auth_read() {  # <since>
  local since="$1" out="" older="" jstart="" fstart="" before=0
  local -a files=()
  if command -v journalctl >/dev/null 2>&1; then
    out=$(journalctl -q --no-pager -o short-unix --since "@$since" -t sshd -t sshd-session 2>/dev/null \
            | awk '$1 ~ /^[0-9]/ { t=int($1); $1=""; $2=""; $3=""; sub(/^ +/, ""); print t" "$0 }') || out=""
    jstart=$(_guard_journal_start) || jstart=""
  fi
  if [[ -z "$out" || -z "$jstart" ]] || (( jstart > since )); then
    [[ -z "$out" ]] || before=$(awk 'NR == 1 { print $1; exit }' <<<"$out")
    mapfile -t files < <(_guard_auth_log_files)
    if (( ${#files[@]} )); then
      older=$(python3 -I -c "$_GUARD_AUTH_FILES_PY" "$since" "$before" "${files[@]}" 2>/dev/null) || older=""
      fstart=$(awk '$1 == "#start" { print $2 }' <<<"$older")
      older=$(awk '$1 != "#start"' <<<"$older")
    fi
  fi
  [[ -z "$older" ]] || printf '%s\n' "$older"
  [[ -z "$out" ]] || printf '%s\n' "$out"
  # A journal with no sshd line proves nothing where the files are the login log.
  if [[ -n "$jstart" ]] && [[ -n "$out" || ${#files[@]} -eq 0 ]] && { [[ -z "$fstart" ]] || (( jstart < fstart )); }; then
    fstart="$jstart"
  fi
  [[ -z "$fstart" ]] || printf '#start %s\n' "$fstart"
  return 0
}

# The same lines alone.
_guard_auth_lines() {  # <since>
  _guard_auth_read "$1" | awk '$1 != "#start"' || true
}

# Cron entries: "<where>\t<sha256 of the line, 16 hex>". Never the line itself.
_guard_cron_lines() {
  local f line
  for f in /etc/crontab /etc/cron.d/* /var/spool/cron/crontabs/* /var/spool/cron/*; do
    [[ -f "$f" && -r "$f" ]] || continue
    while IFS= read -r line || [[ -n "$line" ]]; do
      [[ -n "${line// /}" && "$line" != \#* ]] || continue
      printf '%s\t%s\n' "$f" "$(printf '%s' "$line" | sha256sum | cut -c1-16)"
    done <"$f"
  done
  return 0
}

# ---------------------------------------------------------------------------
# at jobs and systemd timers, for `look cron` (DIVE-11574)
# ---------------------------------------------------------------------------

_guard_at_dirs()      { printf '%s\n' /var/spool/cron/atjobs /var/spool/at; }
_guard_run_user_dir() { printf '/run/user'; }

# An at job without its header: `at` writes the caller's whole environment there,
# keys included, and it differs per caller. The job starts after the lone "}" that
# closes the header's cd (a value in the header cannot make such a line: `at`
# quotes its newlines). An unknown layout is hashed whole. rc 1 = the job is gone.
_guard_at_hash() {  # <file>
  local raw body
  { raw=$(cat -- "$1"); } 2>/dev/null || return 1
  body=$(awk 'on { gsub(/marcinDELIMITER[0-9a-f]+/, "marcinDELIMITER"); print } $0 == "}" { on=1 }' <<<"$raw")
  printf '%s' "${body:-$raw}" | sha256sum | cut -c1-16
}

# Waiting at jobs: "at job <n>\t<owner>\t<hash>\t\t<runs at, unix time>".
_guard_at_lines() {
  local d f b o h
  while IFS= read -r d; do
    for f in "$d"/*; do
      b=${f##*/}   # <queue><job number, 5 hex><minutes since 1970, 8 hex>
      [[ "$b" =~ ^.([0-9a-f]{5})([0-9a-f]{8})$ && -f "$f" && ! -L "$f" ]] || continue
      o=$(stat -c %U -- "$f" 2>/dev/null) && h=$(_guard_at_hash "$f") || continue
      printf 'at job %d\t%s\t%s\t\t%d\n' "$((16#${b:1:5}))" "$o" "$h" "$((16#${b:6:8} * 60))"
    done
  done < <(_guard_at_dirs)
  return 0
}

# One systemd manager's timers that run or will run after a restart:
# "<unit>\t<hash of the timer>\t<hash of the service it starts>". `systemctl cat`
# is the unit file with its drop-ins. A timer started under 5 seconds ago is left
# for the next look: 5dive's own one-second restarts are gone by then.
# A read can fail while systemd reloads (a package upgrade), so what failed is
# read once more after a second. "no file" is hashed only when systemd says so;
# a unit it still cannot read is "#not\t<unit>", never a hash (DIVE-11645).
# Self-contained: for an account's own manager it is sent to a shell run as them.
_guard_timer_read() {  # --system | --user
  local names u f t c svc on up try again hashes load path state
  names=$(systemctl "$1" list-units --type=timer --state=active --plain --no-legend --no-pager 2>/dev/null) || return 1
  names+=$'\n'$(systemctl "$1" list-unit-files --type=timer --state=enabled,enabled-runtime --plain --no-legend --no-pager 2>/dev/null) || :   # rc 1 = none
  names=$(awk 'NF { print $1 }' <<<"$names" | sort -u)
  read -r up _ </proc/uptime; up=${up%.*}
  for try in 1 2; do
    again=""
    while IFS= read -r u; do
      [[ "$u" == *.timer && "$u" != *@.timer ]] || continue
      if ! t=$(systemctl "$1" show -p Unit -p ActiveEnterTimestampMonotonic -- "$u" 2>/dev/null); then
        if (( try == 1 )); then again+="$u"$'\n'; else printf '#not\t%s\n' "$u"; fi
        continue
      fi
      svc="" on=0
      while IFS='=' read -r f c; do
        case "$f" in Unit) svc="$c" ;; ActiveEnterTimestampMonotonic) on="${c:-0}" ;; esac
      done <<<"$t"
      (( on == 0 || up - on / 1000000 >= 5 )) || continue
      hashes=""
      for f in "$u" "${svc:-${u%.timer}.service}"; do
        if ! t=$(systemctl "$1" cat -- "$f" 2>/dev/null); then
          if (( try == 1 )); then again+="$u"$'\n'; continue 2; fi
          load="" path="" state=""
          while IFS='=' read -r t c; do
            case "$t" in LoadState) load="$c" ;; FragmentPath) path="$c" ;; ActiveState) state="$c" ;; esac
          done < <(systemctl "$1" show -p LoadState -p FragmentPath -p ActiveState -- "$f" 2>/dev/null)
          [[ "$f" != "$u" || "$load" != not-found || "$state" != inactive ]] || continue 2   # the timer ended during the look
          if [[ -z "$load" || ( -n "$path" && -e "$path" ) ]]; then printf '#not\t%s\n' "$u"; continue 2; fi
          t="no file"
        fi
        hashes+=$'\t'$(sha256sum <<<"$t" | cut -c1-16)
      done
      printf '%s%s\n' "$u" "$hashes"
    done <<<"$names"
    [[ -n "$again" ]] || break
    (( try == 2 )) || sleep 1
    names="$again"
  done
  return 0
}

# Every manager's timers: "timer <unit>\t<owner>\t<hash>\t<hash>\t", and
# "#not <what>" for a manager or a timer that gave no answer. An account's own
# manager is asked as that account, never as root, and its answer is only that
# account's word. No manager running = none of its timers can fire; they show up
# when it starts.
_guard_timer_lines() {
  local out d uid gid name home n
  if command -v systemctl >/dev/null 2>&1; then
    if out=$(_guard_timer_read --system); then
      awk -F'\t' '$1 == "#not" { printf "#not timer %s of root: systemd could not read it\n", $2 }
                  NF == 3 { printf "timer %s\troot\t%s\t%s\t\n", $1, $2, $3 }' <<<"$out"
    else printf '#not systemd timers: systemd gave no answer\n'; fi
  fi
  for d in "$(_guard_run_user_dir)"/*; do
    uid=${d##*/}; [[ "$uid" =~ ^[0-9]+$ && -S "$d/systemd/private" ]] || continue
    IFS=: read -r name _ _ gid _ home _ < <(_guard_passwd_lines | awk -F: -v u="$uid" '$3 == u { print; exit }') || continue
    out=$(_guard_as "$uid" "$gid" timeout -k 1 8 env -i PATH=/usr/bin:/bin HOME="$home" XDG_RUNTIME_DIR="$d" \
            bash -c "$(declare -f _guard_timer_read); _guard_timer_read --user" 2>/dev/null </dev/null | head -c 200000; exit "${PIPESTATUS[0]}") \
      || { printf '#not timers of %s: their systemd gave no answer\n' "$name"; continue; }
    out=$(grep -aE $'^(#not\t[A-Za-z0-9:_.@\\\\-]+\\.timer|[A-Za-z0-9:_.@\\\\-]+\\.timer\t[0-9a-f]{16}\t[0-9a-f]{16})$' <<<"$out") || continue
    n=$(wc -l <<<"$out")
    (( n <= 200 )) || printf '#not timers of %s: only 200 of %s are listed\n' "$name" "$n"
    awk -F'\t' -v o="$name" 'NR > 200 { exit }
      $1 == "#not" { printf "#not timer %s of %s: their systemd could not read it\n", $2, o; next }
      { printf "timer %s\t%s\t%s\t%s\t\n", $1, o, $2, $3 }' <<<"$out"
  done
  return 0
}

# The system accounts (uid 1-999 and 65534), as {items, before} (DIVE-11776).
# The ones there on the first look go to `before` for good, so an update raises
# no sign for each. A row is the account with its uid, shell and groups: an old
# account that gets a shell or a group is a new item. 5dive's own accounts are
# not left out: anyone with root can pick such a name.
_guard_system_users() {  # <now>
  local now="$1" rows all="" sql="" n=0 name uid shell key
  rows=$(_guard_passwd_lines | tr '\001-\011\013-\037\177' '?' \
    | awk -F: '$3 ~ /^[0-9]+$/ && $3 != 0 && ($3 < 1000 || $3 == 65534) { print $1 "\037" $3 "\037" $7 }') || return 1
  while IFS=$'\x1f' read -r name uid shell; do
    [[ -n "$name" ]] || continue
    key=$(sqlq "$name"$'\x1f'"$uid"$'\x1f'"$shell"$'\x1f'"$(_guard_groups_of "$name")")
    sql+="INSERT OR IGNORE INTO guard_seen (kind, item, first_seen)
      SELECT CASE WHEN EXISTS (SELECT 1 FROM guard_seen WHERE kind='sysuser-first-look') THEN 'sysuser' ELSE 'sysuser-before' END, $key, $now
      WHERE NOT EXISTS (SELECT 1 FROM guard_seen WHERE kind IN ('sysuser','sysuser-before') AND item=$key);
      SELECT kind || x'1f' || first_seen || x'1f' || item FROM guard_seen WHERE kind IN ('sysuser','sysuser-before') AND item=$key;"
    n=$((n + 1)); (( n % 100 )) || { all+=$(db "$sql")$'\n' || return 1; sql=""; }
  done <<<"$rows"
  # no account at all = the file was not read: that is not a first look
  (( n > 0 )) || return 1
  all+=$(db "${sql}INSERT OR IGNORE INTO guard_seen (kind, item, first_seen) VALUES ('sysuser-first-look', 'passwd', $now);") || return 1
  jq -Rcs '[ split("\n")[] | select(length > 0) | split("\u001f")
      | {k:.[0], row:{name:.[2], uid:(.[3]|tonumber), groups:(.[5]|split(",")|map(select(length>0))), shell:.[4], first_seen:(.[1]|tonumber)}} ]
    | {items:[.[] | select(.k == "sysuser") | .row], before:[.[] | select(.k == "sysuser-before") | .row]}' <<<"$all"
}

# {items, before, not_checked}. What a source holds on its first look goes to
# `before` for good, so a box that updates raises no burst of signs; what comes
# later is an item. A source that gave no answer has not had its first look.
_guard_jobs() {  # <now>
  local now="$1" src all="" notc="" lines rows sql n where owner h c at key
  for src in at timer; do
    lines=$("_guard_${src}_lines")
    notc+=$(grep '^#not ' <<<"$lines" || :)$'\n'
    rows=$(grep -v -e '^#not ' -e '^$' <<<"$lines" | sort -u) || rows=""
    sql="" n=0
    while IFS=$'\x1f' read -r where owner h c at; do
      [[ -n "$where" ]] || continue
      key=$(sqlq "$where|$owner|$h|$c|$at")
      sql+="INSERT OR IGNORE INTO guard_seen (kind, item, first_seen)
        SELECT CASE WHEN EXISTS (SELECT 1 FROM guard_seen WHERE kind='job-first-look' AND item='$src') THEN 'job' ELSE 'job-before' END, $key, $now
        WHERE NOT EXISTS (SELECT 1 FROM guard_seen WHERE kind IN ('job','job-before') AND item=$key);
        SELECT kind, item, first_seen FROM guard_seen WHERE kind IN ('job','job-before') AND item=$key;"
      n=$((n + 1)); (( n % 100 )) || { all+=$(db "$sql")$'\n'; sql=""; }
    done < <(tr '\t' '\037' <<<"$rows")   # a tab IFS would swallow the empty fields
    [[ -z "$sql" ]] || all+=$(db "$sql")$'\n'
    [[ "$lines" == *"#not systemd timers:"* ]] \
      || db "INSERT OR IGNORE INTO guard_seen (kind, item, first_seen) VALUES ('job-first-look', '$src', $now);"
  done
  jq -Rcs --arg nc "$notc" '
    [ split("\n")[] | select(length > 0) | split("|") | {k:.[0], row:({where:.[1], owner:.[2], line_hash:.[3], first_seen:(.[6]|tonumber)}
        + (if .[4] != "" then {starts_hash:.[4]} else {} end) + (if .[5] != "" then {runs_at:(.[5]|tonumber)} else {} end))} ]
    | {items:[.[] | select(.k == "job") | .row], before:[.[] | select(.k == "job-before") | .row],
       not_checked:[$nc | split("\n")[] | select(length > 0) | ltrimstr("#not ")]}' <<<"$all"
}
