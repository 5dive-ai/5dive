# shellcheck shell=bash
# ── DIVE-9778: limit alerts — one quiet, self-updating heads-up per subscription ──
#
# An owner's team can sit paused on its AI limit for hours and nobody tells them
# (a 28-seat customer team sat held at 86% on 2026-12-02). This is the box half:
# per AI ACCOUNT (subscription), never per seat and never per task, it watches the
# same meter the dispatch pace reads and tells the owner, once, when work starts
# waiting, when the account runs out, and when it is back.
#
# OPT-IN by design. Limit notices were muted on purpose (DIVE-6734: a limit lifts
# by itself), so the default is ONE event, «when it runs out». The owner turns the
# others on from /alerts in Telegram or the AI tab in the app; both write here.
#
# SMOOTH, NOT SPAMMY — the whole contract of this file:
#   * one alert per account, per event, per window. The window key is the window
#     (5h|7d) plus its reset time, so a second crossing in the same window is a
#     no-op and the next window is a fresh key.
#   * one Telegram MESSAGE per pause ("episode"). waiting → ran out → back EDIT
#     that message; a new message is sent only when no earlier one can be edited.
#   * one push TAG per account (limit-<account>), so a new state replaces the old.
#   * one PASS at a time (DIVE-11285): two heartbeat ticks in step both read the
#     store before either saved, and the owner got every alert twice.
#   * it names who is paused. "Your team" only when every agent is on the account.
#   * plain words, no percentages.
#   * order: app push, then Telegram, and email only when neither reached anyone
#     (the API decides email: it alone knows whether a device took the push).
#
# STORE: ${STATE_DIR}/limit-alerts.json
#   { "settings": { "<account>": {"waiting":bool,"out":bool,"back":bool} },
#     "state":    { "<account>": {"sent":{"waiting":key,"out":key},
#                                 "episode":{"level","window","resetAt","chat","mid","at"}|null} } }
#
# Every outside dependency is a function NAME the unit harness overrides
# (tests/limit_alerts_unit.sh), same posture as _GRADER_ACCOUNT_READING_CMD.

LIMIT_ALERTS_FILE="${LIMIT_ALERTS_FILE:-${STATE_DIR:-/var/lib/5dive}/limit-alerts.json}"
_LA_READING_CMD="${_LA_READING_CMD:-_grader_account_reading_json}"
_LA_ACCOUNTS_CMD="${_LA_ACCOUNTS_CMD:-_la_accounts}"
_LA_WAITING_CMD="${_LA_WAITING_CMD:-_la_waiting_count}"
_LA_CHANNEL_CMD="${_LA_CHANNEL_CMD:-usage_resolve_owner_channel}"
_LA_SEND_CMD="${_LA_SEND_CMD:-_la_send_new}"
_LA_EDIT_CMD="${_LA_EDIT_CMD:-_la_edit}"
_LA_PUSH_CMD="${_LA_PUSH_CMD:-_la_push}"
_LA_LOCK_CMD="${_LA_LOCK_CMD:-_hb_gate_renag_lock_take}"
_LA_TOKEN_FILE="${_LA_TOKEN_FILE:-/etc/5dive/connectord.env}"
_LA_DEFAULTS='{"waiting":false,"out":true,"back":false}'

_la_load() {
  local s=""
  [[ -s "$LIMIT_ALERTS_FILE" ]] && s=$(jq -c '.' "$LIMIT_ALERTS_FILE" 2>/dev/null)
  [[ -n "$s" ]] || s='{}'
  jq -c '{settings:(.settings // {}), state:(.state // {})}' <<<"$s"
}

_la_save() {
  local tmp="${LIMIT_ALERTS_FILE}.$$"
  # Root writes it, the group reads it (DIVE-11187).
  if ( umask 027; printf '%s\n' "$1" >"$tmp" ); then
    chmod 0640 "$tmp" 2>/dev/null || true
    mv -f "$tmp" "$LIMIT_ALERTS_FILE"
  fi
}

# `_la_unlock <lockdir>` — release only a lock that is still ours: a takeover of a
# stale one may have handed it on.
_la_unlock() { [[ "$(cat "$1/pid" 2>/dev/null)" == "$BASHPID" ]] && rm -rf "$1" 2>/dev/null; return 0; }

# `_la_update <jq args…>` — read, change and write the store as ONE step, under a
# short lock of its own. A check pass runs for seconds and `usage alerts set`
# writes the same file, so each changes only its own half of what is on disk NOW,
# never a copy it read earlier. Prints the new store.
_la_update() {
  local lk="${LIMIT_ALERTS_FILE}.write.lock" lr=1 i new
  for (( i=0; i<100; i++ )); do
    lr=0; "$_LA_LOCK_CMD" "$lk" limit-alerts >/dev/null 2>&1 || lr=$?
    (( lr == 1 )) || break
    sleep 0.1
  done
  if new=$(_la_load | jq -c "$@") && [[ -n "$new" ]]; then _la_save "$new"; else new=""; fi
  (( lr == 0 )) && _la_unlock "$lk"
  [[ -n "$new" ]] || return 1
  printf '%s' "$new"
}

# `_la_accounts` — [{account, type, agents:[...], total}] for every account at least
# one seat is bound to; `total` is every agent on the box, on any account or none. One row per SUBSCRIPTION: 28 seats on one account are one row.
_la_accounts() {
  registry_read 2>/dev/null | jq -c '
    ((.agents // {}) | length) as $total
    | [ (.agents // {}) | to_entries[]
      | select((.value.authProfile // "") != "")
      | {account:.value.authProfile, type:(.value.type // "claude"), agent:.key} ]
    | group_by(.account)
    | map({account:.[0].account, type:.[0].type, agents:map(.agent), total:$total})' 2>/dev/null || echo '[]'
}

# `_la_waiting_count <agents-json>` — open rows assigned to those seats: the
# "N tasks are waiting" the owner reads. Blank when the board cannot be read.
_la_waiting_count() {
  local list
  declare -F db >/dev/null 2>&1 || return 0
  list=$(jq -r 'map("'"'"'" + gsub("'"'"'";"") + "'"'"'") | join(",")' <<<"$1" 2>/dev/null)
  [[ -n "$list" ]] || return 0
  db "SELECT COUNT(*) FROM tasks WHERE status IN ('todo','in_progress') AND assignee IN (${list});" 2>/dev/null | head -1
}

_la_brand() {
  case "$1" in
    codex) printf 'ChatGPT' ;;
    grok) printf 'Grok' ;;
    antigravity) printf 'Gemini' ;;
    *) printf 'Claude' ;;
  esac
}

# `_la_label <type> <account>` — the name an owner knows the subscription by.
_la_label() { printf '%s (%s)' "$(_la_brand "$1")" "$2"; }

# `_la_who <agents-json> <total>` — who the alert is about, ready to open a
# sentence, verb included: "Leo is", "Leo and Mia are", "9 of your 16 agents are",
# and "Your team is" only when every agent on the box is on the account. An
# unknown total never claims the team. One agent is always named.
_la_who() {
  jq -rn --argjson a "${1:-[]}" --arg t "${2:-}" '
    def cap: (.[0:1] | ascii_upcase) + .[1:];
    ($a | sort | map(cap)) as $n | ($n | length) as $c | ($t | tonumber? // 0) as $t
    | if   $c == 1 then "\($n[0]) is"
      elif $c > 1 and $c == $t then "Your team is"
      elif $c == 2 or $c == 3 then "\($n[:-1] | join(", ")) and \($n[-1]) are"
      elif $c > 3 and $t > $c then "\($c) of your \($t) agents are"
      elif $c > 3 then "\($c) of your agents are"
      else "Some of your agents are" end'
}

# `_la_when <epoch> <window>` — the reset time in plain words. Absolute, never
# "in 2h": the message is edited later and a relative time would go stale on it.
_la_when() {
  local e="${1:-}" w="${2:-5h}"
  [[ "$e" =~ ^[0-9]+$ ]] || { printf 'it resets'; return 0; }
  if [[ "$w" == "7d" ]]; then TZ=UTC date -d "@$e" '+%a %H:%M UTC'
  else TZ=UTC date -d "@$e" '+%H:%M UTC'; fi
}

# `_la_text <event> <who> <brand> <resetAt> <window> <waiting>` — the owner's words.
_la_text() {
  local ev="$1" who="$2" brand="$3" when tasks=""
  when=$(_la_when "$4" "$5")
  [[ "${6:-}" =~ ^[0-9]+$ ]] && (( $6 > 0 )) && {
    if (( $6 == 1 )); then tasks=" 1 task is waiting."; else tasks=" $6 tasks are waiting."; fi; }
  case "$ev" in
    waiting) printf '%s close to the %s limit, so new work waits until %s.%s' "$who" "$brand" "$when" "$tasks" ;;
    out)     printf '%s paused until %s (%s limit).%s' "$who" "$when" "$brand" "$tasks" ;;
    back)    printf '%s back at work.' "$who" ;;
  esac
}

# `_la_decide <reading-json> <now> <floor5h> <floor7d>` — PURE. Prints
# {level: ok|waiting|out|unknown, window, resetAt}. A window whose reset has
# passed reads as 0 (the meter only rises inside a window, so a passed reset is a
# fresh one). The week wins over the 5 hours: it is the longer pause. A floor of
# "" means that window is not paced on this box, and only "out" can fire there.
_la_decide() {
  local r="${1:-}" now="$2" f5="${3:-}" f7="${4:-}"
  [[ -n "$r" && "$r" != "null" ]] || { printf '{"level":"unknown"}'; return 0; }
  jq -c --argjson now "$now" --arg f5 "$f5" --arg f7 "$f7" '
    def ep: if . == null then null
            elif type == "number" then floor
            else (try (sub("\\.[0-9]+";"") | sub("Z$";"") | strptime("%Y-%m-%dT%H:%M:%S") | mktime) catch null) end;
    def live($p; $r): if $p == null then null
                      elif ($r != null and $r < $now) then 0 else $p end;
    (.fiveResetsAt|ep) as $r5 | (.sevenResetsAt|ep) as $r7
    | live(.fiveHourPct; $r5) as $p5 | live(.sevenDayPct; $r7) as $p7
    | ($f5|tonumber? // null) as $F5 | ($f7|tonumber? // null) as $F7
    | if   $p5 == null and $p7 == null then {level:"unknown"}
      elif ($p7 // 0) >= 100 then {level:"out", window:"7d", resetAt:$r7}
      elif ($p5 // 0) >= 100 then {level:"out", window:"5h", resetAt:$r5}
      elif $F7 != null and ($p7 // 0) >= $F7 then {level:"waiting", window:"7d", resetAt:$r7}
      elif $F5 != null and ($p5 // 0) >= $F5 then {level:"waiting", window:"5h", resetAt:$r5}
      else {level:"ok"} end' <<<"$r" 2>/dev/null || printf '{"level":"unknown"}'
}

# `_la_step <state-json> <decision-json> <settings-json>` — PURE. The transition:
# prints {state:<new state>, event:waiting|out|back|null}. `event` is non-null
# only when the owner opted into it AND it has not fired in this window.
_la_step() {
  jq -cn --argjson s "${1:-null}" --argjson d "$2" --argjson o "$3" '
    ($s // {}) as $s | ($s.sent // {}) as $sent | ($s.episode // null) as $ep
    | if $d.level == "waiting" or $d.level == "out" then
        ("\($d.window):\((($d.resetAt // 0) / 600 | floor))") as $key
        # never step BACKWARDS inside one window: out, then a waiting reading
        # for the same window, is the same pause.
        | if $sent[$d.level] == $key or ($d.level == "waiting" and $sent.out == $key) then
            {state:$s, event:null}
          else
            ($ep // {at:null, chat:null, mid:null}) as $e
            | {state:($s + {sent:($sent + {($d.level):$key}),
                            episode:($e + {level:$d.level, window:$d.window, resetAt:$d.resetAt})}),
               event:(if ($o[$d.level] // false) then $d.level else null end)}
          end
      elif $d.level == "ok" and $ep != null then
        {state:($s + {episode:null}),
         event:(if ($o.back // false) then "back" else null end),
         closed:$ep}
      else {state:$s, event:null} end'
}

# ── side effects (each overridable) ───────────────────────────────────────────

# `_la_send_new <text>` → prints "<chat> <mid>" of the message it sent, or nothing.
_la_send_new() {
  _task_send_owner "$1" "" >/dev/null 2>&1 || true
  [[ "${TASK_SEND_DELIVERED:-0}" == "1" ]] || return 1
  local chat="${TASK_SEND_TARGETS%%,*}" mid="${TASK_SEND_MESSAGE_IDS%%,*}"
  printf '%s %s' "${chat%%:*}" "$mid"
}

# `_la_edit <chat> <mid> <text>` → 0 when the message now reads <text>.
_la_edit() {
  local out
  out=$(_mirror_edit_text "${TASK_CH_TOKEN:-}" "$1" "$2" "$3" 2>/dev/null) || return 1
  jq -e '.ok == true' <<<"$out" >/dev/null 2>&1 && return 0
  [[ "$out" == *"message is not modified"* ]]
}

# `_la_push <account> <event> <title> <body> <has-chat> [<reset-at>] [<agents-json>] [<total>]` — POST to the
# control plane, which pushes to the owner's devices under ONE tag per account and
# emails only when no device took it AND the box had no Telegram chat (has-chat=0).
# Prints the control plane's answer (or nothing). A box with no connectord token
# (OSS / unprovisioned) is a silent no-op.
# DIVE-9894: <reset-at> (epoch seconds) rides as resetAt, and canSkipChat says this
# box obeys {skipChat:true}: on a partner's box the partner's cabinet tells the
# client in their own language, so the box's English line must stay home.
# DIVE-11285: agents (at most 3 names), agentCount and agentTotal let the control
# plane's own email say who is paused; it writes its words itself.
_la_push() {
  local tf="$_LA_TOKEN_FILE" token body reset="${6:-}"
  [[ -r "$tf" ]] || return 0
  token=$(_box_api_key_for "$tf") || token=""   # DIVE-11001: box-api.env when it is there
  [[ -n "$token" ]] || return 0
  [[ "$reset" =~ ^[0-9]+$ ]] || reset=""
  body=$(jq -nc --arg a "$1" --arg e "$2" --arg t "$3" --arg b "$4" --argjson c "${5:-0}" --arg r "$reset" \
    --argjson ag "${7:-[]}" --arg tot "${8:-}" \
    '{account:$a, event:$e, title:$t, body:$b, tag:("limit-" + $a), hasChat:($c == 1), canSkipChat:true}
     + (if $r == "" then {} else {resetAt:($r|tonumber)} end)
     + (if ($ag|length) == 0 then {} else {agents:($ag|sort|.[:3]), agentCount:($ag|length)} end)
     + (($tot|tonumber? // null) as $t | if $t == null then {} else {agentTotal:$t} end)') || return 0
  # DIVE-10951: the bearer rides curl's stdin (-H @-), never argv.
  printf 'Authorization: Bearer %s\n' "$token" \
    | curl -fsS --max-time 5 -X POST "${FIVE_API_BASE:-https://api.5dive.com}/server/push/limit" \
        -H @- -H "Content-Type: application/json" \
        --data "$body" 2>/dev/null || true
}

# `_la_deliver <account> <event> <text> <episode-json> <label> <agents-json> <total>` → prints the episode with
# the Telegram message it now lives in. Push first, then Telegram (edit the
# episode's message, else send a new one) — unless the control plane's answer says
# skipChat (a partner's box, DIVE-9894): then no Telegram at all, and the episode
# keeps no message to edit later. No answer, or any other answer, is the old path.
_la_deliver() {
  local acct="$1" ev="$2" text="$3" ep="$4" has_chat=0 chat mid sent ans reset
  chat=$(jq -r '.chat // empty' <<<"$ep"); mid=$(jq -r '.mid // empty' <<<"$ep")
  reset=$(jq -r '.resetAt // empty' <<<"$ep" 2>/dev/null)
  "$_LA_CHANNEL_CMD" >/dev/null 2>&1 && has_chat=1
  ans=$("$_LA_PUSH_CMD" "$acct" "$ev" "${5:-}" "$text" "$has_chat" "$reset" "${6:-[]}" "${7:-}" 2>/dev/null) || true
  if jq -e '.skipChat == true' <<<"$ans" >/dev/null 2>&1; then
    jq -c '. + {chat:null, mid:null}' <<<"$ep"; return 0
  fi
  (( has_chat )) || { printf '%s' "$ep"; return 0; }
  if [[ -n "$chat" && -n "$mid" ]] && "$_LA_EDIT_CMD" "$chat" "$mid" "$text"; then
    printf '%s' "$ep"; return 0
  fi
  sent=$("$_LA_SEND_CMD" "$text") || { printf '%s' "$ep"; return 0; }
  jq -c --arg c "${sent%% *}" --arg m "${sent##* }" '. + {chat:$c, mid:$m}' <<<"$ep"
}

# `limit_alerts_check [--dry-run]` — the engine. Idempotent; the heartbeat runs it
# every tick. Prints a JSON summary {checked, fired:[{account,event}]}, plus
# skipped:true when another pass is running: that one tells the owner, this one
# must not. --dry-run sends and saves nothing, so it takes no lock.
limit_alerts_check() {
  (( ${1:-0} )) && { _la_check_pass 1; return; }
  local lk="${LIMIT_ALERTS_FILE}.lock" lr=0 rc=0
  "$_LA_LOCK_CMD" "$lk" limit-alerts >&2 || lr=$?
  (( lr == 1 )) && { printf '{"checked":0,"fired":[],"skipped":true}\n'; return 0; }
  _la_check_pass 0 || rc=$?
  (( lr == 0 )) && _la_unlock "$lk"
  return "$rc"
}

_la_check_pass() {
  local dry="${1:-0}" store accts now f5="" f7="" n i
  store=$(_la_load); accts=$("$_LA_ACCOUNTS_CMD"); now=$(date +%s)
  if declare -F _pace_floors_load >/dev/null 2>&1; then
    _pace_floors_load 2>/dev/null || true
    (( ${_PACE_5H_OFF:-0} ))   || f5="${_PACE_FLOOR_5H:-}"
    (( ${_PACE_WEEK_OFF:-0} )) || f7="${_PACE_FLOOR_7D_HARD:-}"
  fi
  local fired='[]'
  n=$(jq -r 'length' <<<"$accts" 2>/dev/null || echo 0)
  for (( i=0; i<n; i++ )); do
    local row acct type agents reading dec opts st step ev ep text label waiting total
    row=$(jq -c ".[$i]" <<<"$accts")
    acct=$(jq -r '.account' <<<"$row"); type=$(jq -r '.type' <<<"$row"); agents=$(jq -c '.agents' <<<"$row")
    total=$(jq -r '.total // empty' <<<"$row")
    reading=$("$_LA_READING_CMD" "$acct" 2>/dev/null || true)
    dec=$(_la_decide "$reading" "$now" "$f5" "$f7")
    [[ "$(jq -r '.level' <<<"$dec")" == "unknown" ]] && continue
    opts=$(jq -c --arg a "$acct" --argjson d "$_LA_DEFAULTS" '$d + (.settings[$a] // {})' <<<"$store")
    st=$(jq -c --arg a "$acct" '.state[$a] // null' <<<"$store")
    step=$(_la_step "$st" "$dec" "$opts") || continue
    ev=$(jq -r '.event // empty' <<<"$step")
    st=$(jq -c '.state' <<<"$step")
    if [[ -n "$ev" ]]; then
      label=$(_la_label "$type" "$acct")
      waiting=""; [[ "$ev" != back ]] && waiting=$("$_LA_WAITING_CMD" "$agents" 2>/dev/null || true)
      if [[ "$ev" == back ]]; then ep=$(jq -c '.closed' <<<"$step")
      else ep=$(jq -c '.episode' <<<"$st"); fi
      text=$(_la_text "$ev" "$(_la_who "$agents" "$total")" "$(_la_brand "$type")" "$(jq -r '.resetAt // empty' <<<"$ep")" "$(jq -r '.window // "5h"' <<<"$ep")" "$waiting")
      fired=$(jq -c --arg a "$acct" --arg e "$ev" --arg t "$text" '. + [{account:$a, event:$e, text:$t}]' <<<"$fired")
      if (( ! dry )); then
        ep=$(_la_deliver "$acct" "$ev" "$text" "$ep" "$label" "$agents" "$total")
        [[ "$ev" != back ]] && st=$(jq -c --argjson e "$ep" '.episode = $e' <<<"$st")
      fi
    fi
    store=$(jq -c --arg a "$acct" --argjson s "$st" '.state[$a] = $s' <<<"$store")
  done
  (( dry )) || _la_update --argjson s "$(jq -c '.state' <<<"$store")" '.state = $s' >/dev/null
  jq -cn --argjson c "$n" --argjson f "$fired" '{checked:$c, fired:$f}'
}

# `limit_alerts_list` — one row per subscription: its alert choices and where it
# stands now. What /alerts and the app's AI tab render.
limit_alerts_list() {
  local store accts now f5="" f7="" n i out='[]'
  store=$(_la_load); accts=$("$_LA_ACCOUNTS_CMD"); now=$(date +%s)
  if declare -F _pace_floors_load >/dev/null 2>&1; then
    _pace_floors_load 2>/dev/null || true
    (( ${_PACE_5H_OFF:-0} ))   || f5="${_PACE_FLOOR_5H:-}"
    (( ${_PACE_WEEK_OFF:-0} )) || f7="${_PACE_FLOOR_7D_HARD:-}"
  fi
  n=$(jq -r 'length' <<<"$accts" 2>/dev/null || echo 0)
  for (( i=0; i<n; i++ )); do
    local row acct dec
    row=$(jq -c ".[$i]" <<<"$accts"); acct=$(jq -r '.account' <<<"$row")
    dec=$(_la_decide "$("$_LA_READING_CMD" "$acct" 2>/dev/null || true)" "$now" "$f5" "$f7")
    out=$(jq -c --argjson r "$row" --argjson d "$dec" --argjson st "$store" \
      --arg label "$(_la_label "$(jq -r '.type' <<<"$row")" "$acct")" --argjson def "$_LA_DEFAULTS" \
      '. + [{account:$r.account, label:$label, type:$r.type, seats:($r.agents|length),
             alerts:($def + ($st.settings[$r.account] // {})), now:$d}]' <<<"$out")
  done
  printf '%s' "$out"
}

# `limit_alerts_set <account> <event> <on|off>`... — writes the owner's choice.
limit_alerts_set() {
  local acct="$1"; shift
  local store patch='{}' a k v
  for a in "$@"; do
    k="${a%%=*}"; v="${a#*=}"
    patch=$(jq -c --arg k "$k" --argjson v "$v" '. + {($k): $v}' <<<"$patch")
  done
  store=$(_la_update --arg ac "$acct" --argjson p "$patch" --argjson d "$_LA_DEFAULTS" \
    '.settings[$ac] = ($d + (.settings[$ac] // {}) + $p)') || return 1
  jq -c --arg ac "$acct" --argjson d "$_LA_DEFAULTS" '{account:$ac, alerts:($d + (.settings[$ac] // {}))}' <<<"$store"
}
