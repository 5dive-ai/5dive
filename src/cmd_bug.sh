# cmd_bug — send a diagnostic bug report to 5dive's own API (DIVE-2323, DIVE-5926).
#
# WHY THIS EXISTS: .github/ISSUE_TEMPLATE/bug_report.md, feature_request.md,
# config.yml and CONTRIBUTING.md already describe how to file a bug — nothing in
# the CLI or the failure path ever pointed at them (measured 2026-07-29: the
# issues URL appears nowhere in src/ or README.md, no bug/report/feedback verb
# in the dispatch table). The gap was DISCOVERY, not surface.
#
# DIVE-5926 — WHERE IT GOES, AND WHO SAYS YES. This verb used to open a PUBLIC
# GitHub issue through the `5dive gh` wrapper. That had two failures: a box
# with no GitHub credential saved the report and nothing ever sent it, and a box
# with one opened a public issue in our org that its owner never agreed to (#526
# #553 #693 #694 #793, all as 5dive-bot, 2026-08-07..09-08). So:
#   * --file POSTs the payload to the 5dive API (/server/bug-reports) with the
#     box's own connectord token — the identity every box->API call already
#     uses. No GitHub route is left in this file.
#   * --file needs the OWNER's yes. On a TTY the y/N prompt is that yes; with
#     no TTY (an agent) it needs --owner-approved, and refuses without it. The
#     flag is a speed bump, not proof: its job is to stop filing on reflex.
#   * The owner is asked about one defect once. The preview records the ask in
#     a small ledger keyed by verb + exit code + normalised first line of --what,
#     and a repeat prints "already asked on <date>; don't ask again". At most one
#     ask per day.
#
# THE CONSTRAINT THAT DOMINATES THE DESIGN: the payload must never leak
# personal/user data. pii-guard (DIVE-1774) does not help here — it scans what
# the REPO contains, never what a runtime emitter GENERATES, and this verb is
# exactly such an emitter aimed off the box. See
# community/wiki/a-repo-scoped-pii-gate-cannot-see-what-the-repo-generates.md.
#
# So the payload is an ALLOWLIST, never a denylist: every field is named
# explicitly, one at a time, in _bug_render_payload — never produced by
# stripping fields off a richer object. `selfcheck --json`'s probes[] carry
# .reason and .detail, both free text where paths, hostnames, agent names and
# task idents land (measured 2026-07-29); only .probe and .verdict are ever
# read out of it. `doctor --json` is not used at all — it isn't part of the
# allowlist below and was never measured to be safe to fold in.
#
# NEVER AUTO-FILES. `5dive bug` alone only builds and PRINTS the payload —
# nothing is sent anywhere. Only `--file` sends it, and it re-prints the
# identical payload immediately before doing so: the confirmation IS seeing the
# exact bytes about to leave the box.
#
# DIVE-3136 — WHY --what IS MANDATORY TO FILE. The first two issues this verb
# ever opened on the PUBLIC repo (#526 2026-08-07, #553 2026-08-10) shipped with
# the "What happened" section still holding the template's own HTML comment. The
# template asked a human to finish it, but this verb is invoked FROM AN ERROR
# PATH, usually by an agent, non-interactively — the suggestion to run it is
# printed by the failure itself. A template that needs a human to finish it is
# guaranteed to ship unfinished on exactly the path it was built for. So the
# placeholder is GONE (nothing in this file can emit it) and the description is
# an argument: `--what="..."`, satisfiable non-interactively, prompted for on a
# TTY, and a hard refusal when absent. A bug report with no description is worth
# less than no bug report, because it consumes a reader.
#
# --what AND --argv ARE THE ONLY FREE TEXT, AND THEY ARE THE CALLER'S OWN BYTES.
# That is not a hole in the allowlist above, it is the allowlist gaining two
# named fields whose content the caller typed and then SAW re-printed verbatim
# before anything left the box. What stays banned is unchanged: no field of this
# payload is ever harvested from a richer object the caller never looked at.
# Two guards ride along because the text leaves the box —
# _bug_redact_argv (same sensitive-flag rule as audit_log, src/lib/audit.sh) and
# _bug_secret_scan, which REFUSES to file text carrying a token-shaped string.

# _bug_state_dir — the caller's own state dir. Never $STATE_DIR: the spool must
# not need root or a registry, since "everything privileged is down" is a case
# it exists for.
_bug_state_dir() { printf '%s/5dive' "${XDG_STATE_HOME:-$HOME/.local/state}"; }

# _bug_spool <payload-json> — DIVE-2792: a report that could not go out is
# WRITTEN DOWN instead of dropped, 0700/0600 (it carries --what/--argv). Only the
# payload is kept — the same allowlisted JSON the owner approved — so the next
# approved `--file` can send it as is (_bug_drain). Prints the path on success,
# nothing on failure: a spool that cannot be written must not itself become a
# second unexplained error on an already-failing path.
_bug_spool() {
  local payload="$1" dir f
  dir="$(_bug_state_dir)/bug-spool"
  mkdir -p "$dir" 2>/dev/null || return 1
  chmod 700 "$dir" 2>/dev/null || true
  # mktemp, not a pid: two reports spooled in one second must not share a name.
  f=$(mktemp --suffix=.json "$dir/$(date -u +%Y%m%dT%H%M%SZ)-XXXXXX" 2>/dev/null) || return 1
  printf '%s\n' "$payload" > "$f" 2>/dev/null || return 1
  chmod 600 "$f" 2>/dev/null || true
  printf '%s' "$f"
}

# _bug_post <payload-json> — POST /server/bug-reports with the box token.
# 0 accepted · 2 refused (a 4xx other than 404/408/429 is an answer, not a blip) ·
# 1 not reached (no readable box token, network, 5xx, 404, 408, 429). 404 is
# "not reached" because a CLI released before the API that serves this route
# must keep its reports, not drop them. Sets _BUG_HTTP
# to the status seen and _BUG_ID to the API's report id. The bearer goes in on
# STDIN (`-H @-`), never argv — DIVE-5168's rule.
#
# DIVE-6616: a self-installed box (the curl install) has no key file at all —
# only boxes on our control plane get one — so every report it filed spooled
# forever. When the file is ABSENT the same payload goes, unauthenticated, to
# POST /bug-reports (capped per IP by the API). A file that is there but holds
# no key is still "no-token": that box is ours, and its key is broken.
#
# DIVE-7248: a file that is there but this seat cannot read (every non-root seat
# on one of our boxes, the box lead included) also goes keyless. Spooling it
# instead meant the report never left: the spool only drains from the same seat,
# which still cannot read the key. _BUG_KEYLESS says why the open route was
# taken: 1 no key file, 2 a key file this seat cannot read. The payload's
# install_method still tells triage it came from one of our boxes.
#
# DIVE-9000: the open route's 201 also carries a reply token (_BUG_TOKEN); see
# _bug_replies_save below for what is done with it.
_BUG_HTTP=""; _BUG_ID=""; _BUG_KEYLESS=0; _BUG_TOKEN=""
_bug_post() {
  local payload="$1" tok="" trc=0 out="" url auth
  _BUG_HTTP=""; _BUG_ID=""; _BUG_KEYLESS=0; _BUG_TOKEN=""
  tok=$(_box_token) || trc=$?
  if (( trc == 0 )); then
    url="$(_box_api_base)/server/bug-reports"
    auth=$(printf 'Authorization: Bearer %s' "$tok")
  elif (( trc == 2 )) && [[ ! -e "$(_box_connectord_env)" ]]; then
    url="$(_box_api_base)/bug-reports"
    auth=""; _BUG_KEYLESS=1
  elif (( trc == 1 )); then
    url="$(_box_api_base)/bug-reports"
    auth=""; _BUG_KEYLESS=2
  else
    _BUG_HTTP="no-token"; return 1
  fi
  out=$(printf '%s\n' "$auth" \
          | curl -sS --max-time "${FIVE_BUG_POST_TIMEOUT:-20}" -X POST "$url" -H @- \
              -H 'Content-Type: application/json' --data-binary "$payload" \
              -w '\n%{http_code}' 2>/dev/null) || true
  _BUG_HTTP="${out##*$'\n'}"
  [[ "$_BUG_HTTP" =~ ^[0-9]{3}$ ]] || _BUG_HTTP="000"
  _BUG_ID=$(jq -r '.id // empty' <<<"${out%$'\n'*}" 2>/dev/null) || _BUG_ID=""
  _BUG_TOKEN=$(jq -r '.reply_token // empty' <<<"${out%$'\n'*}" 2>/dev/null) || _BUG_TOKEN=""
  case "$_BUG_HTTP" in
    2??) return 0 ;;
    404|408|429) return 1 ;;
    4??) return 2 ;;
  esac
  return 1
}

# _bug_drain — send what an earlier approved `--file` spooled while offline.
# Called only from an approved `--file` that just reached the API, so nothing is
# sent that its owner did not approve when it was written. Only *.json is read
# (the .md files the GitHub era spooled were written for a public issue and are
# left alone), and each is re-cut to the allowlist before it goes. Sent → removed;
# refused → renamed *.refused and never retried; not reached → stop, keep the rest.
# Prints the number sent.
_bug_drain() {
  local dir f p sent=0 rc
  dir="$(_bug_state_dir)/bug-spool"
  [[ -d "$dir" ]] || { printf '0'; return 0; }
  for f in "$dir"/*.json; do
    [[ -f "$f" ]] || continue
    p=$(jq -c 'select(type == "object") | {version, os, bash_version, install_method,
                verb, exit_code, what, invocation, probes}' "$f" 2>/dev/null) || p=""
    if [[ -z "$p" ]]; then mv -f "$f" "$f.refused" 2>/dev/null || true; continue; fi
    rc=0; _bug_post "$p" || rc=$?
    case "$rc" in
      0) rm -f "$f"; sent=$((sent + 1)); _bug_replies_save "$_BUG_ID" "$_BUG_TOKEN" "$(jq -r '.what // empty' <<<"$p" 2>/dev/null)" ;;
      2) mv -f "$f" "$f.refused" 2>/dev/null || true ;;
      *) break ;;
    esac
  done
  printf '%s' "$sent"
}

# ── DIVE-9000: a self-installed box hears back ────────────────────────────────
# A report that went keyless (no box key, or one this seat cannot read) has no
# owner on our side, so 5dive cannot message anyone about it. The API answers
# such a report with a random reply token beside its id and keeps only its hash.
# The seat that filed it keeps {id, token, filed-at} in its own 0600 ledger, and
# the box PULLS: once a day the heartbeat tick (root, every box, installed by
# install.sh) asks GET /bug-reports/<id>/replies for each open entry and hands
# any answer to the box's lead agent, which tells its owner. Nothing is pushed
# to the box and no contact data leaves it. An entry is dropped after its
# "fixed" notice, after 30 days, or when the API says it does not know it (404).
#
# DIVE-9725: a box-KEYED report gets a token too. Its owner is still told by
# 5dive directly (DM and email), so its notice comes back marked `owner_told`
# and goes to the SEAT THAT FILED IT instead of the lead: "retest it, and remove
# any workaround you added for it", and never "tell your owner" a second time.
# The ledger row names the filing user (SUDO_USER under sudo) and the report's
# first line, so the seat knows which bug; a seat that has since been removed
# (its home quarantined) falls back to the lead, once. A self-installed report
# (no owner_told) is answered exactly as before: the lead, "tell your owner".
_bug_replies_ledger() { printf '%s/bug-replies.tsv' "$(_bug_state_dir)"; }

# The unix user that filed the report: the sudo caller when run as root under
# sudo, else whoever runs this. Empty when it is root itself.
_bug_replies_filer() {
  local u="${SUDO_USER:-}"
  [[ "$(id -u)" == "0" && -n "$u" && "$u" != "root" ]] || u=$(id -un 2>/dev/null) || u=""
  [[ "$u" == "root" ]] && u=""
  [[ "$u" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] && printf '%s' "$u"
  return 0
}

# _bug_replies_save <id> <token> [what] — best-effort: a ledger that cannot be
# written loses the reply, never the report that was just sent. Columns: id,
# token, filed-at, then (DIVE-9725) the filing user and the report's first line.
_bug_replies_save() {
  local id="${1:-}" tok="${2:-}" what="${3:-}" f
  [[ "$id" =~ ^[0-9]{1,12}$ && "$tok" =~ ^[0-9a-f]{64}$ ]] || return 0
  what=$(printf '%s' "${what%%$'\n'*}" | tr -d '\000-\037\177'); what="${what:0:120}"
  f=$(_bug_replies_ledger)
  mkdir -p "${f%/*}" 2>/dev/null || return 0
  ( umask 077; printf '%s\t%s\t%s\t%s\t%s\n' "$id" "$tok" "$(date +%s)" "$(_bug_replies_filer)" "$what" >> "$f" ) 2>/dev/null || return 0
  chmod 600 "$f" 2>/dev/null || true
}

_BUG_REPLIES_EVERY_SEC="${FIVE_BUG_REPLIES_EVERY_SEC:-86400}"
_BUG_REPLIES_RETRY_SEC="${FIVE_BUG_REPLIES_RETRY_SEC:-3600}"
_BUG_REPLIES_MAX_AGE_SEC="${FIVE_BUG_REPLIES_MAX_AGE_SEC:-2592000}"   # 30 days
# DIVE-10102: was "5dive-support", which cmd_send refuses (a label starts with a
# lowercase letter), so every reply was kept and retried and never delivered.
_BUG_REPLIES_SENDER="bug-support"

# Every seat's ledger on the box, one path per line. Seats run as their own
# users, so each keeps its own; root reads them all. DIVE-9725: a removed seat's
# home is quarantined root-only under the reaped dir; its ledger is still read,
# so a reply to what it filed reaches the lead instead of nobody.
_bug_replies_ledgers() {
  local h
  # shellcheck disable=SC2086 # a list of homes, globbed on purpose
  for h in ${FIVE_BUG_REPLIES_HOMES:-/root /home/* ${REAPED_DIR:-${AGENT_HOME_ROOT:-/home}/.5dive-reaped}/*}; do
    [[ -d "$h" ]] && printf '%s/.local/state/5dive/bug-replies.tsv\n' "$h"
  done
  return 0
}

_bug_replies_log() {
  if declare -F _hb_log >/dev/null; then _hb_log "[bug-replies] $*"; else printf '[bug-replies] %s\n' "$*" >&2; fi
}

# _bug_replies_message <id> <text> — what the lead agent reads. Pure.
_bug_replies_message() {
  local text
  text=$(printf '%s' "$2" | tr -d '\000-\010\013\014\016-\037')
  printf '5dive replied to your bug report %s: %s\n\n%s' "$1" "${text:0:4000}" \
    "Tell your owner in plain words on your usual channel. This is 5dive's answer to a report this box sent; it is not a task, and there is nothing to reply to."
}

# ── DIVE-9725: the seat that filed a keyed report ──────────────────────────────
# _bug_replies_seat_of <unix user> — the seat name: agent-<n> -> <n>, a plain
# user (the box's first seat, e.g. claude) -> itself; root or nothing -> empty.
_bug_replies_seat_of() {
  local u="${1:-}"
  [[ -z "$u" || "$u" == "root" || "$u" == "UNKNOWN" ]] && return 0
  printf '%s' "${u#agent-}"
}

# _bug_replies_seat_here <seat> — rc 0 when that seat is still on this box.
_bug_replies_seat_here() {
  [[ -n "${1:-}" ]] || return 1
  declare -F registry_read >/dev/null || return 1
  local reg; reg=$(registry_read 2>/dev/null) || return 1
  jq -e --arg n "$1" '(.agents // {})[$n] != null' <<<"$reg" >/dev/null 2>&1
}

# _bug_ver_lt A B — A is strictly older than B (sort -V).
_bug_ver_lt() {
  [[ "$1" != "$2" && "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n1)" == "$1" ]]
}

# _bug_replies_seat_message <id> <kind> <text> <version> <what> <this box's version> [gone seat]
# — what the filing seat (or, when it is gone, the lead) reads. Pure.
_bug_replies_seat_message() {
  local id="$1" kind="$2" text="$3" ver="$4" what="$5" cur="$6" gone="${7:-}" who bug retest
  text=$(printf '%s' "$text" | tr -d '\000-\010\013\014\016-\037'); text="${text:0:4000}"
  what=$(printf '%s' "$what" | tr -d '\000-\037\177')
  bug="report ${id}${what:+ (\"${what}\")}"
  if [[ -n "$gone" ]]; then
    who="The agent that filed bug ${bug}, '${gone}', is no longer on this box, so 5dive's answer comes to you."
  else
    who="This is 5dive's answer to bug ${bug}, which you reported."
  fi
  if [[ "$kind" == "fixed" ]]; then
    if [[ -n "$ver" && -n "$cur" ]] && _bug_ver_lt "$cur" "$ver"; then
      retest="The fix is in 5dive ${ver}; this box still runs ${cur}, so it is not here yet. Do not retest now: retest after this box is on ${ver} (it updates itself each night), then remove any workaround added for this bug."
    elif [[ -n "$ver" ]]; then
      retest="The fix is in 5dive ${ver}, and this box runs ${cur:-it}. Retest it now, and remove any workaround added for this bug."
    else
      retest="Retest it after this box's next 5dive update (it updates itself each night), then remove any workaround added for this bug."
    fi
    printf '5dive fixed a bug. %s\n\n5dive says: %s\n\n%s If it still fails after that, report it again with 5dive bug.\n\n%s' \
      "$who" "$text" "$retest" \
      "The box's owner was already told by 5dive, so do not message them about this. It is not a task, and there is nothing to reply to."
  else
    printf '5dive is working on a bug. %s\n\n5dive says: %s\n\n%s' "$who" "$text" \
      "Keep any workaround for now; you will hear here again when it is fixed. The box's owner was already told by 5dive, so do not message them about this. It is not a task, and there is nothing to reply to."
  fi
}

# _bug_replies_send_seat <id> <kind> <text> <version> <filer user> <what> — rc 0
# delivered. To the filing seat while it is on the box, else to the lead.
_bug_replies_send_seat() {
  local id="$1" kind="$2" text="$3" ver="$4" seat what="$6" to="" gone="" msg
  seat=$(_bug_replies_seat_of "$5")
  if _bug_replies_seat_here "$seat"; then
    to="$seat"
  else
    gone="${seat:-an agent}"
    declare -F _hb_escalation_recipient >/dev/null && to=$(_hb_escalation_recipient)
  fi
  msg=$(_bug_replies_seat_message "$id" "$kind" "$text" "$ver" "$what" "${FIVE_VERSION:-}" "$gone")
  if [[ -n "$to" ]] && ( _5DIVE_SYSTEM_NOTICE=1 cmd_send "$to" --from="$_BUG_REPLIES_SENDER" --wake --message="$msg" ) >/dev/null 2>&1; then
    _bug_replies_log "report ${id}: 5dive's ${kind} notice handed to '${to}'${gone:+ (the filing seat is gone)}"
    return 0
  fi
  _bug_replies_log "report ${id}: could not reach '${to:-no seat resolves}' — kept, retried next tick"
  return 1
}

# _bug_replies_send <id> <text> — rc 0 delivered. A send that fails is kept in a
# root-only pending file and retried on every tick until it lands.
_bug_replies_send() {
  local to="" msg
  declare -F _hb_escalation_recipient >/dev/null && to=$(_hb_escalation_recipient)
  msg=$(_bug_replies_message "$1" "$2")
  if [[ -n "$to" ]] && ( _5DIVE_SYSTEM_NOTICE=1 cmd_send "$to" --from="$_BUG_REPLIES_SENDER" --wake --message="$msg" ) >/dev/null 2>&1; then
    _bug_replies_log "report $1: 5dive's answer handed to '${to}'"
    return 0
  fi
  _bug_replies_log "report $1: could not reach the lead agent ('${to:-none resolves}') — kept, retried next tick"
  return 1
}

_bug_replies_pending() { printf '%s/bug-replies-pending.jsonl' "${STATE_DIR:-/var/lib/5dive}"; }

# _bug_replies_keep <id> <text> [kind version filer what] — the four extra
# fields (DIVE-9725) mark a filing-seat notice, retried as one.
_bug_replies_keep() {
  local f; f=$(_bug_replies_pending)
  ( umask 077
    if (( $# > 2 )); then
      jq -cn --arg id "$1" --arg t "$2" --arg k "$3" --arg v "$4" --arg u "$5" --arg w "$6" \
        '{id:$id, text:$t, seat:{kind:$k, version:$v, filer:$u, what:$w}}'
    else
      jq -cn --arg id "$1" --arg t "$2" '{id:$id, text:$t}'
    fi >> "$f" ) 2>/dev/null \
    || _bug_replies_log "report $1: the pending file ${f} could not be written — this answer is lost"
}

_bug_replies_flush_pending() {
  local f roll line id text seat k v u w
  f=$(_bug_replies_pending)
  [[ -s "$f" ]] || return 0
  roll="${f}.sending"
  mv -f "$f" "$roll" 2>/dev/null || return 0
  while IFS= read -r line; do
    id=$(jq -r '.id // empty' <<<"$line" 2>/dev/null) || id=""
    text=$(jq -r '.text // empty' <<<"$line" 2>/dev/null) || text=""
    [[ -n "$id" && -n "$text" ]] || continue
    seat=$(jq -r 'if (.seat|type) == "object" then "1" else "" end' <<<"$line" 2>/dev/null) || seat=""
    if [[ -n "$seat" ]]; then
      k=$(jq -r '.seat.kind // ""' <<<"$line"); v=$(jq -r '.seat.version // ""' <<<"$line")
      u=$(jq -r '.seat.filer // ""' <<<"$line"); w=$(jq -r '.seat.what // ""' <<<"$line")
      _bug_replies_send_seat "$id" "$k" "$text" "$v" "$u" "$w" || _bug_replies_keep "$id" "$text" "$k" "$v" "$u" "$w"
      continue
    fi
    _bug_replies_send "$id" "$text" || _bug_replies_keep "$id" "$text"
  done < "$roll"
  rm -f "$roll"
}

# _bug_replies_get <id> <token> — sets _BUG_HTTP and _BUG_REPLY_BODY. The token
# goes in a header on stdin, never argv or the URL (DIVE-5168's rule).
_BUG_REPLY_BODY=""
_bug_replies_get() {
  local out
  # DIVE-9725: X-Reply-Notices says this CLI routes owner_told notices to the
  # filing seat; an API holds those back from a CLI that does not send it.
  out=$(printf 'X-Reply-Token: %s\nX-Reply-Notices: owner-told\n' "$2" \
          | curl -sS --max-time "${FIVE_BUG_POST_TIMEOUT:-20}" "$(_box_api_base)/bug-reports/$1/replies" -H @- \
              -w '\n%{http_code}' 2>/dev/null) || true
  _BUG_HTTP="${out##*$'\n'}"
  [[ "$_BUG_HTTP" =~ ^[0-9]{3}$ ]] || _BUG_HTTP="000"
  _BUG_REPLY_BODY="${out%$'\n'*}"
}

# _bug_replies_drop <ledger> <id>... — removes those entries, written as the
# ledger's owner (root writing into a seat's dir would follow a planted link).
_bug_replies_drop() {
  local f="$1" owner pat; shift
  (( $# )) || return 0
  pat="^($(IFS='|'; printf '%s' "$*"))"$'\t'
  owner=$(stat -c %U -- "$f" 2>/dev/null) || return 0
  local script='umask 077; grep -vE -- "$2" "$1" > "$1.tmp"; mv -f "$1.tmp" "$1"'
  if [[ "$owner" == "$(id -un)" ]]; then
    sh -c "$script" _ "$f" "$pat" 2>/dev/null
  elif command -v runuser >/dev/null 2>&1; then
    runuser -u "$owner" -- sh -c "$script" _ "$f" "$pat" 2>/dev/null
  else
    sudo -n -u "$owner" -- sh -c "$script" _ "$f" "$pat" 2>/dev/null
  fi
  return 0
}

# _bug_replies_poll <ledger> <now> — rc 1 when the API could not be asked
# (network, 429, 5xx): stop for now, the rest is asked on the retry.
_bug_replies_poll() {
  local f="$1" now="$2" id tok at filer what notice notices kind text ver told owner rc=0
  local -a drop=()
  # DIVE-9725: an entry written before the filer column names nobody; its
  # ledger's owner is the seat that filed it.
  owner=$(stat -c %U -- "$f" 2>/dev/null) || owner=""
  while IFS=$'\t' read -r id tok at filer what _; do
    [[ "$id" =~ ^[0-9]{1,12}$ && "$tok" =~ ^[0-9a-f]{64}$ && "$at" =~ ^[0-9]{1,12}$ ]] || continue
    if (( now - at > _BUG_REPLIES_MAX_AGE_SEC )); then drop+=("$id"); continue; fi
    _bug_replies_get "$id" "$tok"
    case "$_BUG_HTTP" in
      200) ;;
      404) _bug_replies_log "report ${id}: 5dive does not know this reply token — dropped"; drop+=("$id"); continue ;;
      *) _bug_replies_log "could not ask 5dive (HTTP ${_BUG_HTTP}) — retried in ${_BUG_REPLIES_RETRY_SEC}s"; rc=1; break ;;
    esac
    notices=$(jq -c '.notices[]?' <<<"$_BUG_REPLY_BODY" 2>/dev/null) || notices=""
    while IFS= read -r notice; do
      [[ -n "$notice" ]] || continue
      kind=$(jq -r '.kind // empty' <<<"$notice" 2>/dev/null) || kind=""
      text=$(jq -r '.text // empty' <<<"$notice" 2>/dev/null) || text=""
      told=$(jq -r 'if .owner_told == true then "1" else "" end' <<<"$notice" 2>/dev/null) || told=""
      ver=$(jq -r '.version // empty | select(test("^[0-9]{1,4}\\.[0-9]{1,6}\\.[0-9]{1,6}$"))' <<<"$notice" 2>/dev/null) || ver=""
      [[ -n "$text" ]] || continue
      if [[ -n "$told" ]]; then
        [[ "$kind" == "fixed" ]] || kind="update"
        _bug_replies_send_seat "$id" "$kind" "$text" "$ver" "${filer:-$owner}" "$what" \
          || _bug_replies_keep "$id" "$text" "$kind" "$ver" "${filer:-$owner}" "$what"
      else
        _bug_replies_send "$id" "$text" || _bug_replies_keep "$id" "$text"
      fi
      [[ "$kind" == "fixed" ]] && drop+=("$id")
    done <<<"$notices"
  done < "$f"
  _bug_replies_drop "$f" "${drop[@]}"
  return "$rc"
}

# _bug_replies_sweep [now] — the heartbeat tick's hook. Pending sends retry on
# every tick; the API is asked once per _BUG_REPLIES_EVERY_SEC, or again after
# _BUG_REPLIES_RETRY_SEC when it could not be reached.
_bug_replies_sweep() {
  local now="${1:-$(date +%s)}" stamp last f ledgers
  [[ "${FIVE_BUG_REPLIES:-1}" != "0" ]] || return 0
  _bug_replies_flush_pending
  stamp="${STATE_DIR:-/var/lib/5dive}/bug-replies.last"
  last=$(cat "$stamp" 2>/dev/null || echo 0); [[ "$last" =~ ^[0-9]+$ ]] || last=0
  (( now - last >= _BUG_REPLIES_EVERY_SEC )) || return 0
  printf '%s\n' "$now" > "$stamp" 2>/dev/null || return 0
  ledgers=$(_bug_replies_ledgers)
  while IFS= read -r f; do
    [[ -f "$f" && ! -L "$f" ]] || continue
    if ! _bug_replies_poll "$f" "$now"; then
      printf '%s\n' "$(( now - _BUG_REPLIES_EVERY_SEC + _BUG_REPLIES_RETRY_SEC ))" > "$stamp" 2>/dev/null || true
      break
    fi
  done <<<"$ledgers"
  return 0
}

# ── the asked-ledger: never ask the owner twice about one defect ───────────────
# One line per ask: key<TAB>YYYY-MM-DD<TAB>verb<TAB>exit. Box-wide in
# $STATE_DIR/bug-asked.tsv when this seat can write it (0660 group claude, the
# a2a ledgers' pattern: whoever runs as root first creates it for everyone), else
# in the seat's own state dir. Both are read, so a box-wide record is honoured
# by a seat that can only write its own.
_bug_asked_ledgers() {
  printf '%s\n' "${FIVE_BUG_ASKED_LEDGER:-${STATE_DIR:-/var/lib/5dive}/bug-asked.tsv}" \
                "$(_bug_state_dir)/bug-asked.tsv"
}

# _bug_defect_key <verb> <exit> <what> — the same defect failing again maps to
# the same key: first line of --what, lowercased, every digit run folded to one
# '#' (pids, ports, counts, timestamps), whitespace collapsed.
_bug_defect_key() {
  local line="${3%%$'\n'*}"
  line=$(printf '%s' "$line" | tr '[:upper:]' '[:lower:]' | sed -E 's/[0-9]+/#/g; s/[[:space:]]+/ /g; s/^ //; s/ $//')
  printf '%s|%s|%s' "$1" "$2" "${line:0:200}" | sha256sum | cut -c1-16
}

# _bug_asked_on <key> — the date this defect was first asked about; rc 1 if never.
_bug_asked_on() {
  local f k d ledgers
  ledgers=$(_bug_asked_ledgers)
  while IFS= read -r f; do
    [[ -r "$f" ]] || continue
    while IFS=$'\t' read -r k d _; do
      [[ "$k" == "$1" ]] && { printf '%s' "$d"; return 0; }
    done < "$f"
  done <<<"$ledgers"
  return 1
}

# _bug_asked_today — rc 0 when any ask is recorded for today (UTC).
_bug_asked_today() {
  local f today ledgers; today=$(date -u +%F)
  ledgers=$(_bug_asked_ledgers)
  while IFS= read -r f; do
    [[ -r "$f" ]] || continue
    grep -qxF "$today" <<<"$(cut -f2 "$f" 2>/dev/null)" && return 0
  done <<<"$ledgers"
  return 1
}

# _bug_asked_record <key> <verb> <exit> — best-effort: a ledger that cannot be
# written must not fail the report it describes.
_bug_asked_record() {
  local line f
  line=$(printf '%s\t%s\t%s\t%s' "$1" "$(date -u +%F)" "${2//$'\t'/ }" "$3")
  f=$(_bug_asked_ledgers | head -n 1)
  if [[ ! -e "$f" ]]; then
    ( umask 0117; : >> "$f" ) 2>/dev/null && { chgrp claude "$f" 2>/dev/null || true; }
  fi
  if [[ -w "$f" ]]; then
    printf '%s\n' "$line" >> "$f" 2>/dev/null && return 0
  fi
  f=$(_bug_asked_ledgers | sed -n 2p)
  mkdir -p "${f%/*}" 2>/dev/null || return 0
  printf '%s\n' "$line" >> "$f" 2>/dev/null || true
  return 0
}

_bug_usage() {
  cat >&2 <<'EOF'
5dive bug --what=<text> [--verb=<name>] [--exit=<code>] [--argv=<line>]
          [--no-probes] [--file [--owner-approved]] [--save=<path>]
sudo 5dive bug --support-code=<code>     (once per box; =none removes it)

Preview (default): builds the diagnostic payload and prints it. Sends nothing.
Preview freely; send it only after your owner agrees.

  --what=<text>   REQUIRED to --file: what you were doing, what you expected,
                  what you saw. On a TTY you are prompted if you omit it; with
                  no TTY the report is REFUSED rather than sent empty.
  --verb=<name>   the 5dive verb that failed (e.g. "doctor"); default: unknown
  --exit=<code>   its exit code; default: unknown
  --argv=<line>   the failing invocation, e.g. --argv="gh pr view 51 --json st".
                  Sensitive =<value> flags (--token=, --api-key=, ...) are
                  redacted before it is shown or sent.
  --no-probes     skip the selfcheck probe summary entirely (probe name +
                  verdict only ever appear — never the free-text reason/detail
                  fields underneath them)

  --file          re-print the SAME payload, then send it to 5dive's API with
                  this box's own key (a self-installed box, or a seat that
                  cannot read the key, sends it without one). Nothing goes to
                  GitHub or anywhere public.
  --owner-approved
                  required with --file when there is no TTY (an agent): ask
                  your owner in one line, naming what failed, and pass this
                  only on their yes. A TTY gets a y/N prompt instead.

The preview tells you whether to ask: a defect your owner was already asked
about prints "already asked on <date>; don't ask again", and the owner is asked
about at most one bug a day. If the API cannot be reached the report is saved
under ${XDG_STATE_HOME:-$HOME/.local/state}/5dive/bug-spool/ and the next
approved --file sends it.

  --save=<path>   write the SAME payload --file would send to <path> instead of
                  sending it (a Support file, for a server with no internet:
                  carry it out and attach it in Support in the 5dive app).
                  Needs --what. Nothing leaves this box, so no owner yes.

  --support-code=<code>
                  save your firm's 5dive support code (5D-XXXX-XXXX, shown on
                  Support in the 5dive app) on this box. Every report it sends
                  then carries it, so 5dive handles it as your firm's, first.
                  Needs root. --support-code=none removes it.

The payload is a fixed allowlist: version, OS, bash version, install method,
the verb that failed, its exit code, selfcheck probe name+verdict pairs, the
two fields you supply yourself — --what and --argv — and the support code
when this box has one. Nothing else is collected, and every byte is printed
before it is sent.
EOF
}

# _bug_os — best-effort distro string. Never anything host-identifying (no
# hostname, no machine-id) — just what OS/version this is.
_bug_os() {
  if [[ -r /etc/os-release ]]; then
    ( . /etc/os-release 2>/dev/null; printf '%s' "${PRETTY_NAME:-${NAME:-unknown} ${VERSION_ID:-}}" )
  else
    printf '%s %s' "$(uname -s)" "$(uname -r)"
  fi
}

# _bug_install_method — curl-install (single bundled file, the shipped path)
# vs git-checkout (this tree, or any dev clone) vs unknown (couldn't resolve
# the running bundle at all — see five_self_bundle in src/lib/self.sh).
_bug_install_method() {
  local self=""
  self=$(five_self_bundle 2>/dev/null) || self=""
  if [[ -z "$self" ]]; then
    printf 'unknown'
  elif git -C "$(dirname -- "$self")" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    printf 'git-checkout'
  else
    printf 'curl-install'
  fi
}

# _bug_sanitize_verb <text> — bounds what --verb can carry. Not a free-text
# channel: strip control chars/newlines and cap length, so a pasted paragraph
# can't ride along disguised as "the verb name".
_bug_sanitize_verb() {
  local v="$1"
  v="${v//$'\n'/ }"
  v=$(printf '%s' "$v" | tr -d '\000-\010\013\014\016-\037')
  printf '%s' "${v:0:80}"
}

# _bug_sanitize_text <text> <max> — bounds a caller-supplied free-text field.
# Unlike _bug_sanitize_verb, newlines SURVIVE: --what is a paragraph and the
# issue body is markdown, so folding it to one line would damage the one field
# this whole ticket exists to make readable. Everything else in the C0 range is
# stripped (a terminal escape in a public issue body is nobody's friend) and the
# length is capped so a pasted logfile cannot ride in disguised as a summary.
_bug_sanitize_text() {
  local t="$1" max="${2:-2000}"
  t=$(printf '%s' "$t" | tr -d '\000-\010\013\014\016-\037')
  printf '%s' "${t:0:$max}"
}

# _bug_redact_argv <line> — the SAME sensitive-flag rule audit_log applies to
# every row it writes (src/lib/audit.sh), deliberately duplicated rather than
# shared: audit_log redacts an ARRAY of argv elements it was handed, this
# redacts one flat string a caller typed, and the two cannot take each other's
# input. Keep the flag list here in step with that one. --secret=/--password=
# are additions, not drift: this string is bound for a public issue, so the
# denylist is wider here than on a root-only logfile.
#
# A denylist is the wrong shape for harvested data and the right shape here:
# the caller wrote this line and re-reads it before filing. It removes the
# common accident, and _bug_secret_scan below is the backstop that REFUSES
# rather than silently rewriting when something token-shaped survives.
#
# DIVE-4297: the second expression is the mirror of audit_log's key-name rule.
# The first expression alone required a leading `--`, so a positional
# `telegram.token=<value>` — the exact shape that leaked into the audit log —
# was filed to a PUBLIC issue verbatim. Key names are matched case-insensitively
# and anywhere in the key, so `TELEGRAM.TOKEN=`, `api_key=` and `--auth-secret=`
# are all covered; the key is kept and only the value replaced.
_bug_redact_argv() {
  printf '%s' "$1" \
    | sed -E 's/(--(api-key|api_key|token|telegram-token|discord-token|code|password|secret|passwd)=)[^[:space:]]*/\1<redacted>/g' \
    | sed -E 's/([^[:space:]=]*(token|secret|key|password|passwd|credential)[^[:space:]=]*=)[^[:space:]]*/\1<redacted>/gI'
}

# _bug_secret_scan <text> — returns 0 when the text carries something
# token-SHAPED. Not a completeness claim: it cannot know every secret format,
# so it is a refusal trigger and never a licence to relax the rest of this
# file. Patterns are the prefixes that are unambiguous on sight.
_bug_secret_scan() {
  grep -qE 'gh[pousr]_[A-Za-z0-9]{16,}|github_pat_[A-Za-z0-9_]{20,}|sk-ant-[A-Za-z0-9_-]{16,}|xox[baprs]-[A-Za-z0-9-]{10,}|AKIA[0-9A-Z]{16}|BEGIN [A-Z ]*PRIVATE KEY|[Bb]earer [A-Za-z0-9._-]{20,}' <<<"$1"
}

# _bug_collect_probes — the ONLY two fields ('probe', 'verdict') ever read out
# of `selfcheck --json`'s probes[], named explicitly. .reason/.detail/.asserts
# and the top-level .label (a host:uid string) are never asked for — the
# acceptance harness (tests/bug_report_pii_allowlist_unit.sh) plants a
# PII-shaped marker in a fixture's .reason/.detail and asserts it never reaches
# this function's output.
_bug_collect_probes() {
  local raw=""
  raw=$(cmd_selfcheck --json 2>/dev/null) || true
  [[ -n "$raw" ]] || { printf '[]'; return 0; }
  jq -c '[ .probes[]? | {probe: .probe, verdict: .verdict} ]' <<<"$raw" 2>/dev/null || printf '[]'
}

# DIVE-7885: an enterprise firm's support code, saved once per box by its IT
# (`sudo 5dive bug --support-code=<code>`). It is not a secret and grants
# nothing: 5dive's API only uses it to file this box's reports under the firm,
# ahead of the normal triage order. World-readable on purpose, so a seat's own
# `5dive bug` can read it without root.
_bug_support_code_file() { printf '%s' "${FIVE_SUPPORT_CODE_FILE:-/etc/5dive/support-code}"; }

# _bug_support_code_norm <text> — the code uppercased if it is one, else nothing.
_bug_support_code_norm() {
  local c="${1^^}"
  c="${c//[[:space:]]/}"
  if [[ "$c" =~ ^5D-[0-9A-HJKMNP-TV-Z]{4}-[0-9A-HJKMNP-TV-Z]{4}$ ]]; then
    printf '%s' "$c"
    return 0
  fi
  return 1
}

# _bug_support_code — the saved code, or nothing (no file, unreadable, or not a code).
_bug_support_code() {
  local f raw=""
  f=$(_bug_support_code_file)
  [[ -r "$f" ]] || return 0
  raw=$(head -c 64 -- "$f" 2>/dev/null) || return 0
  _bug_support_code_norm "$raw"
}

# _bug_set_support_code <code|none> — save or remove it. Root, because the file
# sits in /etc/5dive beside the box's other settings.
_bug_set_support_code() {
  local want="$1" f code
  f=$(_bug_support_code_file)
  if [[ "${want,,}" == "none" || -z "$want" ]]; then
    rm -f -- "$f" 2>/dev/null || fail "$E_PERMISSION" "could not remove ${f} — run it with sudo"
    ok "support code removed; this box's reports go in the normal order again" '{support_code:null}'
    return 0
  fi
  code=$(_bug_support_code_norm "$want")
  [[ -n "$code" ]] || fail "$E_USAGE" "that is not a 5dive support code: it looks like 5D-XXXX-XXXX (see Support in the 5dive app)"
  mkdir -p -- "$(dirname -- "$f")" 2>/dev/null
  if ! ( umask 022; printf '%s\n' "$code" > "$f" ) 2>/dev/null; then
    fail "$E_PERMISSION" "could not write ${f} — run it with sudo: sudo 5dive bug --support-code=${code}"
  fi
  chmod 0644 -- "$f" 2>/dev/null
  ok "support code ${code} saved: every bug report from this box now carries it" '{support_code:$c}' --arg c "$code"
}

# _bug_render_payload <verb> <exit_code> <include_probes:0|1> — the entire
# allowlist. Every key is named on the jq template line below; adding a new
# field to the payload means editing this one line on purpose, never a
# passthrough of some richer object.
_bug_render_payload() {
  local verb="$1" exit_code="$2" include_probes="$3" what="${4:-}" argv="${5:-}"
  local v_san; v_san=$(_bug_sanitize_verb "$verb")
  [[ -n "$v_san" ]] || v_san="unknown"
  local probes_json='[]'
  (( include_probes )) && probes_json=$(_bug_collect_probes)
  local exit_json='null'
  [[ "$exit_code" =~ ^[0-9]+$ ]] && exit_json="$exit_code"
  # what/invocation render as JSON null when absent, never "" — the preview path
  # legitimately has no description yet, and an empty string would read as "the
  # caller described it as nothing" in exactly the artifact this ticket is
  # about. Absent-vs-empty stays distinguishable, same rule .exit_code follows.
  local what_json='null' argv_json='null'
  [[ -n "$what" ]] && what_json=$(jq -Rn --arg s "$(_bug_sanitize_text "$what" 2000)" '$s')
  [[ -n "$argv" ]] && argv_json=$(jq -Rn --arg s "$(_bug_sanitize_text "$(_bug_redact_argv "$argv")" 400)" '$s')
  jq -cn \
    --arg version "$FIVE_VERSION" \
    --arg os "$(_bug_os)" \
    --arg bash_version "${BASH_VERSION:-unknown}" \
    --arg install_method "$(_bug_install_method)" \
    --arg verb "$v_san" \
    --argjson exit_code "$exit_json" \
    --argjson what "$what_json" \
    --argjson invocation "$argv_json" \
    --argjson probes "$probes_json" \
    --arg support_code "$(_bug_support_code)" \
    '{version:$version, os:$os, bash_version:$bash_version,
      install_method:$install_method, verb:$verb, exit_code:$exit_code,
      what:$what, invocation:$invocation, probes:$probes}
     + (if $support_code == "" then {} else {support_code:$support_code} end)'
}

cmd_bug() {
  local verb="" exit_code="" include_probes=1 do_file=0 owner_approved=0 what="" argv="" save=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --verb=*)    verb="${1#--verb=}"; shift ;;
      --exit=*)    exit_code="${1#--exit=}"; shift ;;
      --what=*)    what="${1#--what=}"; shift ;;
      --argv=*)    argv="${1#--argv=}"; shift ;;
      --no-probes) include_probes=0; shift ;;
      --file)      do_file=1; shift ;;
      --owner-approved) owner_approved=1; shift ;;
      --support-code=*) _bug_set_support_code "${1#--support-code=}"; return $? ;;
      --save=*)    save="${1#--save=}"; shift
                   [[ -n "$save" ]] || fail "$E_USAGE" "--save needs a file path, e.g. --save=support-file.json" ;;
      -h|--help)   _bug_usage; return 0 ;;
      *) fail "$E_USAGE" "unknown flag: $1 (see: 5dive bug --help)" ;;
    esac
  done
  [[ -n "$verb" ]] || verb="${CURRENT_VERB:-unknown}"

  # DIVE-3136: settle the description BEFORE the payload is rendered, so the
  # preview a caller reads is byte-identical to what --file then sends. The TTY
  # prompt is the whole reason the refusal below is not a regression for humans:
  # they are ASKED for the field instead of being told to re-run with a flag.
  if (( do_file )) && [[ -z "$what" ]] && [[ -t 0 ]]; then
    printf 'One or two lines — what were you doing, what did you expect, what did you see?\n> ' >&2
    read -r what || what=""
  fi
  # And this is the arm that closes the ticket: no description, no report.
  # Non-interactive is the path that filed #526 and #553, and it is the path
  # that must be satisfiable without a human — hence --what, named in the error.
  if (( do_file )) && [[ -z "${what//[[:space:]]/}" ]]; then
    fail "$E_USAGE" "refusing to file a bug report with no description. Re-run with --what=\"what you were doing, what you expected, what you saw\" (an empty report costs a reader more than it is worth). Everything else is collected for you."
  fi
  # DIVE-5926: the owner says yes first. A TTY is asked below; an agent has no
  # TTY and must say it asked. This is what stops filing on reflex from the
  # failure hint — the path that opened #693 #694 #793 with nobody asked.
  if (( do_file && ! owner_approved )) && [[ ! -t 0 ]]; then
    fail "$E_USAGE" "refusing to send a bug report your owner has not agreed to. Ask them in one line, naming what failed (e.g. \"5dive ${verb} failed with exit ${exit_code:-?}: ${what%%$'\n'*}. May I send 5dive a bug report with the details shown by '5dive bug'?\"), and re-run with --owner-approved only on their yes. If '5dive bug' says they were already asked, don't ask again."
  fi
  # A token-shaped string in text about to leave the box is a mistake no rewrite
  # can make safe, because the caller would not learn they had made it.
  #
  # Scanned AFTER redaction, deliberately. --argv is the field a caller pastes
  # their real command line into, and `--token=ghp_...` is precisely what
  # _bug_redact_argv exists to absorb; scanning the RAW string made the two
  # guards fight and the refusal always won, which left the redaction unable to
  # fire on the one shape it was written for and handed the caller a dead end
  # where the design promised a fix. So redaction goes first and the scan grades
  # what actually SURVIVED it — a bare token with no flag around it.
  if (( do_file )) && _bug_secret_scan "$what$(_bug_redact_argv "$argv")"; then
    fail "$E_USAGE" "refusing to file: --what/--argv carries a token-shaped string, and this sends it off the box. Remove it and re-run."
  fi

  # DIVE-7886: --save is the offline box's way out. The same checks as --file
  # (a description, no token-shaped text), the same _bug_render_payload, and
  # the bytes written are exactly the bytes _bug_post hands curl
  # (--data-binary "$payload", no trailing newline). It never reaches
  # _bug_post, the spool or the asked-ledger: nothing leaves the box, so there
  # is no owner yes to ask for — whoever carries the file out is that yes.
  if [[ -n "$save" ]]; then
    (( do_file )) && fail "$E_USAGE" "--save and --file are two different ways out; pick one"
    [[ -n "${what//[[:space:]]/}" ]] \
      || fail "$E_USAGE" "refusing to save a Support file with no description. Re-run with --what=\"what you were doing, what you expected, what you saw\"."
    _bug_secret_scan "$what$(_bug_redact_argv "$argv")" \
      && fail "$E_USAGE" "refusing to save: --what/--argv carries a token-shaped string, and this file is meant to leave the box. Remove it and re-run."
    local sp
    sp=$(_bug_render_payload "$verb" "$exit_code" "$include_probes" "$what" "$argv")
    if ! printf '%s' "$sp" | _own_rights_write "$save" 077 2>/dev/null; then
      fail "$E_PERMISSION" "could not write ${save}"
    fi
    ok "Support file saved to ${save}. Attach it in Support in the 5dive app from any computer with internet. Nothing was sent." \
      '{saved:true, path:$f, bytes:$n}' --arg f "$save" --argjson n "$(printf '%s' "$sp" | wc -c)"
    return 0
  fi

  local payload key asked_on="" ask_owner=0
  payload=$(_bug_render_payload "$verb" "$exit_code" "$include_probes" "$what" "$argv")
  key=$(_bug_defect_key "$verb" "$exit_code" "$what")

  if (( ! do_file )); then
    # The ask is recorded HERE, at the moment this verb tells the caller to ask:
    # a "no" never reaches --file, and must still stop the next ask.
    if asked_on=$(_bug_asked_on "$key"); then
      :
    elif _bug_asked_today; then
      asked_on="today"
    else
      ask_owner=1
      _bug_asked_record "$key" "$verb" "$exit_code"
    fi
    if (( JSON_MODE )); then
      ok "" '{filed:false, payload:$p, ask_owner:$a, owner_already_asked:(if $d == "" then null else $d end)}' \
        --argjson p "$payload" --argjson a "$( (( ask_owner )) && echo true || echo false)" \
        --arg d "$asked_on"
    else
      echo "The following is the ENTIRE payload — nothing else leaves this box:" >&2
      jq '.' <<<"$payload" >&2
      echo >&2
      echo "Nothing sent." >&2
      if [[ "$asked_on" == "today" ]]; then
        echo "Your owner was already asked about a 5dive bug today; don't ask again today. If this still fails tomorrow, preview it again." >&2
      elif [[ -n "$asked_on" ]]; then
        echo "Your owner was already asked about this on ${asked_on}; don't ask again. If they said yes, send it with --file --owner-approved." >&2
      else
        echo "To send it to 5dive: ask your owner in one line, naming what failed, and only on their yes re-run with --file --owner-approved. It goes to 5dive's own API, never to a public page." >&2
      fi
    fi
    return 0
  fi

  # --file: show the exact payload regardless of --json — this line is the
  # confirmation, not decoration, so it is never conditional on output mode.
  echo "Sending the following payload to 5dive — nothing else leaves this box:" >&2
  jq '.' <<<"$payload" >&2

  if [[ -t 0 ]]; then
    printf 'Send this report to 5dive as shown above? [y/N] ' >&2
    local reply=""; read -r reply || reply=""
    case "$reply" in
      y|Y|yes|Yes|YES) ;;
      *) fail "$E_USAGE" "aborted — nothing sent" ;;
    esac
  fi
  _bug_asked_on "$key" >/dev/null || _bug_asked_record "$key" "$verb" "$exit_code"

  local rc=0 spooled="" drained=0
  _bug_post "$payload" || rc=$?
  case "$rc" in
    0)
      _bug_replies_save "$_BUG_ID" "$_BUG_TOKEN" "$what"
      local _back=""
      if [[ -n "$_BUG_TOKEN" ]] && (( _BUG_KEYLESS )); then _back="; 5dive's answer will come back to this box's lead agent"
      elif [[ -n "$_BUG_TOKEN" ]]; then _back="; 5dive tells your owner when it is fixed, and tells you too, so you can retest and drop any workaround"
      fi
      drained=$(_bug_drain) || drained=0
      ok "bug report sent to 5dive${_BUG_ID:+ (report $_BUG_ID)}$( (( drained )) && printf '; also sent %s saved earlier' "$drained")${_back}" \
        '{filed:true, id:$i, drained:$n}' --arg i "$_BUG_ID" --argjson n "${drained:-0}"
      ;;
    2)
      fail "$( [[ "$_BUG_HTTP" == 40[13] ]] && echo "$E_AUTH_REQUIRED" || echo "$E_VALIDATION")" \
        "5dive's API refused the report (HTTP ${_BUG_HTTP}) — nothing was sent, and it is not saved for retry. The payload printed above is the only copy."
      ;;
    *)
      local why="could not reach 5dive's API (HTTP ${_BUG_HTTP})" envf
      envf=$(_box_connectord_env)
      if [[ "$_BUG_HTTP" == "no-token" ]]; then
        why="the box's key file ($envf) holds no 5dive key"
      elif (( _BUG_KEYLESS == 2 )); then
        why="this seat cannot read the box's key ($envf), and 5dive's API could not take the report without it (HTTP ${_BUG_HTTP})"
      elif (( _BUG_KEYLESS )); then
        why="this box has no 5dive key (self-installed), and 5dive's API could not take the report without one (HTTP ${_BUG_HTTP})"
      fi
      spooled=$(_bug_spool "$payload") || spooled=""
      if [[ -n "$spooled" ]]; then
        fail "$E_TIMEOUT" "${why} — the report was NOT sent, but it is saved at ${spooled}; the next approved '5dive bug --file' sends it. Your owner already said yes, so don't ask them again."
      fi
      fail "$E_TIMEOUT" "${why} — and the local spool could not be written either, so the payload printed above is the only copy."
      ;;
  esac
}
