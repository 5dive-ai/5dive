
# -------- agent CRUD --------

# Persisted boot verdict written by 5dive-agent-start. This is intentionally a
# read of the agent-owned breadcrumb rather than journald: the journal can be
# shorter than the lifetime of the fault, while this file survives until a boot
# actually observes a usable credential and clears it.
# Emits: clear|, degraded|<reason>, or unknown|<reason>.
_agent_startup_credential_health() { # <name>
  local name="$1" root="${AGENT_HOME_ROOT:-/home}/agent-${1}"
  local path="${root}/.5dive-cred-seed-failed" reason=""
  if [[ -r "$path" ]]; then
    reason=$(head -n1 "$path" 2>/dev/null || true)
    reason="${reason//|//}"
    [[ -n "$reason" ]] && { printf 'degraded|%s\n' "$reason"; return 0; }
    printf 'unknown|credential-start breadcrumb is empty\n'; return 0
  fi
  if [[ -r "$root" && ! -e "$path" ]]; then
    printf 'clear|\n'; return 0
  fi
  printf 'unknown|credential-start breadcrumb is not readable from here\n'
}

# One primary verdict for an agent row. Raw process/service state remains in
# `active`/`enabled`; this verdict answers the different question operators
# actually ask: can this seat transact? A liveness word never outranks a known
# credential or output failure.
_agent_operational_state() { # <active> <auth-state> <startup-state> [supervisor-json] [quota-state]
  local active="${1:-unknown}" auth="${2:-unknown}" startup="${3:-unknown}" sup="${4:-}"
  local quota="${5:-unmeasured}"
  [[ "$active" == "active" ]] || { printf '%s\n' "$active"; return 0; }
  # DIVE-4342: the account's own measured usage outranks every green word below
  # it. Only `exhausted` gates — `unmeasured` is not evidence about the seat.
  [[ "$quota" == "exhausted" ]] && { printf 'quota-exhausted\n'; return 0; }
  case "$auth:$startup" in
    needs_login:*|expired:*|refused:*|failing:*|content-refused:*|cannot-send:*|*:degraded) printf 'degraded\n'; return 0 ;;
    unknown:*|*:unknown)               printf 'unknown\n'; return 0 ;;
  esac
  # The survey deliberately does not run the per-seat output queries. Say what
  # was actually established (process + auth are ready), not "active" as if
  # current transaction output had been observed.
  [[ -n "$sup" ]] || { printf 'ready\n'; return 0; }
  local verdict output days
  verdict=$(jq -r '.verdict // empty' <<<"$sup" 2>/dev/null || true)
  [[ -z "$verdict" ]] || { printf 'degraded\n'; return 0; }
  output=$(jq -r '.output // "unknown"' <<<"$sup" 2>/dev/null || printf 'unknown')
  case "$output" in
    idle) printf 'idle\n' ;;
    ok)
      # A close on a prior day is evidence of recent output, not proof the seat
      # is transacting now. Preserve that useful distinction in the verdict.
      days=$(jq -r '.daysSinceClose // -1' <<<"$sup" 2>/dev/null || printf '%s' -1)
      if [[ "$days" =~ ^[0-9]+$ ]] && (( days == 0 )); then printf 'active\n'
      else printf 'unverified\n'; fi ;;
    *) printf 'unknown\n' ;;
  esac
}

# Human rendering for the auth measurement. A refreshable OAuth credential can
# legitimately carry an access-token expiry in the past: the runtime exchanges
# its refresh token on demand. Printing that date beside a bare `ok` recreates
# the false-signal shape this command is meant to remove, so explain the
# otherwise-disconfirming date on the same line.
_agent_auth_display() { # <state> <expiry-epoch|-> <refreshable>
  local state="${1:-unknown}" exp="${2:--}" refreshable="${3:-false}" iso=""
  if [[ "$exp" =~ ^[0-9]+$ ]]; then
    iso=$(date -u -d "@$exp" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || printf '%s' "$exp")
    if [[ "$refreshable" == "true" ]] && (( exp < $(date +%s) )); then
      printf '%s · access token expired %s · refreshable credential (not a login failure)\n' "$state" "$iso"
    else
      printf '%s · expires %s\n' "$state" "$iso"
    fi
  else
    printf '%s\n' "$state"
  fi
}

# DIVE-4158: the NAME column's heartbeat badge shows the LAST-RUN AGE, not the
# configured cadence.
#
# It used to print `∿5m` = heartbeat.everyMin. That reads exactly like "last
# seen 5 minutes ago" and is not: on 2026-09-09 (DIVE-4157) main2 was 68m past
# a 5m cadence — 13.5 intervals overdue — and rendered a `∿5m` identical to a
# seat that had just ticked. The human table disagreed with reality in the
# reassuring direction, so the only way to read true freshness was to compute
# `now - heartbeat.lastRunAt` out of `--json` by hand. Same family as
# DIVE-4001/4008 (`agent list` omitting desiredState).
#
# The badge is now `∿<age>/<cadence>m`, and a seat whose age exceeds 2x its own
# cadence is suffixed `!` and named in a legend line. Both numbers are kept
# because "overdue" is a RATIO: 20m means nothing until you know whether the
# seat wakes every 5m or every 30m.
#
# A seat enrolled in the heartbeat that has NEVER ticked (lastRunAt absent or 0)
# renders `∿never/<cadence>m!` and counts as overdue. Zero runs is the alarm
# state, not a clean one — a seat that never woke is the failure this column
# exists to show, and reporting it as fresh is how the class stays invisible.
#
# Clock skew (lastRunAt in the future) clamps to 0m and never flags: a negative
# age is a broken clock, not an overdue seat, and flagging it would train the
# reader to ignore the `!`.
#
# Defined ONCE and used by BOTH renderers (`cmd_list` and the fixture-only
# `_cmd_list_legacy`). The two call sites previously carried byte-identical
# copies of the row expression, which is exactly how a column gets fixed on one
# path and left stale on the other.
#
# DIVE-4278: AND `lastRunAt` ALONE IS NOT THE SEAT'S LIVENESS.
#
# `lastRunAt` is stamped only when the heartbeat DELIVERS a wake (_hb_mark_run).
# Every tick that decided *not* to wake the seat because the seat was already
# working — `[x] busy — N in_progress, skip`, `[x] active (mid-turn/conversation)
# — defer nudge this tick` — leaves it frozen. So the age this column renders is
# how long the seat has been continuously BUSY, and the `!` inverts onto exactly
# the seats doing the most work.
#
# Measured twice. main, 2026-09-10 22:37Z on the control plane: quinn `∿84m/5m!`
# with a heartbeat log printing `[quinn] busy — 1 in_progress, skip` every tick
# and `5dive liveness` reading alive (it had written a task body 38s earlier).
# Then the v0.31.0 shakedown on lodar's box, 2026-09-11 04:49Z: 4 of 4 seats
# flagged, 0 stalled — including a seat mid-task and a seat the SAME tick logged
# `[ceo] active (mid-turn/conversation) — defer nudge this tick`. The tick knew
# the seat was alive at flag time and the flag ignored it. An operator who reads
# 4/4 stalled either kicks healthy seats or stops reading the flag, and then the
# one real stall (that box had an 11-week silent timer death) is missed.
#
# THE FIX IS TO SEPARATE TWO CLOCKS, not to widen the threshold:
#   lastRunAt   — last heartbeat-INITIATED wake. Still what the age renders:
#                 "how long since this seat was last driven" is a real question.
#   lastSeenAt  — last tick that OBSERVED the seat alive without waking it
#                 (busy-skip, active-defer). Written by the heartbeat, which is
#                 the only party that runs as root and can write the registry;
#                 `lastSeenWhy` carries the observation in the tick's own words.
# A seat observed alive inside the same 2x window is NOT overdue, and its row
# says WHY in place of the bare `!` — so the operator's next verb is obvious
# (split the queue / look at the pane) instead of "kick it".
#
# A TRUE STALL STAYS LOUD, and that is the arm that matters: no wake AND no
# observation for > 2x the cadence still flags, and a seat that never ran and
# was never seen still reads `never`+`!`. Suppression requires positive,
# dated, tick-written evidence — absence of evidence never clears the alarm.
_AGENT_LIST_HB_DEFS='
  def hb_every: (.heartbeat.everyMin // 30);
  def hb_last: (.heartbeat.lastRunAt // 0) | if type == "number" then . else 0 end;
  def hb_on: (.heartbeat.enabled // false) == true;
  def hb_ran: hb_on and (hb_last > 0);
  def hb_age: (if hb_ran then ($now - hb_last) else 0 end) | if . < 0 then 0 else . end;
  def hb_seen: (.heartbeat.lastSeenAt // 0) | if type == "number" then . else 0 end;
  def hb_seen_age: (if hb_seen > 0 then ($now - hb_seen) else 0 end) | if . < 0 then 0 else . end;
  def hb_why: (.heartbeat.lastSeenWhy // "") | if type == "string" then . else "" end
              | if length > 24 then .[0:24] else . end;
  # Positive evidence only: a stamp exists AND it is inside the same window the
  # age arm is judged against. An absent stamp (every seat before this ships)
  # changes nothing — the flag falls back to lastRunAt alone.
  # DIVE-4310 — 2x cadence alone is not a stall threshold at a FAST cadence.
  # Measured on the control plane 2026-09-11 11:44Z: quinn and main2 both read
  # OVERDUE while mid-grade at a 1-minute cadence, because 2x = 120 SECONDS and
  # any single turn longer than two minutes outruns it. The window is therefore
  # the LONGER of 2x the cadence and 15 minutes — a floor, never a cap, so only
  # the sub-8-minute cadences move: 1m and 5m both land on the 900s floor, so a
  # 5m cadence DOES move (its own 2x is 600s), while 8m is 960s and every slower
  # cadence (30m -> 3600s) is judged exactly as before.
  def hb_window: (hb_every * 120) | if . < 900 then 900 else . end;
  def hb_seen_fresh: hb_on and (hb_seen > 0) and (hb_seen_age <= hb_window);
  # DIVE-7333: a seat made a minute ago has not had its first tick yet, and
  # `agent list` straight after `5dive init` called it OVERDUE. Never-run is the
  # alarm only once the seat is older than the same window. createdAt is
  # `date -Iseconds` (with its UTC offset); no or unparseable stamp keeps the alarm.
  def hb_born: (.createdAt // "") as $c
    | try (if ($c | type) == "string" and ($c | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}")) then
             (($c[0:19] + "Z") | fromdateiso8601)
             - ((($c | capture("(?<s>[+-])(?<h>[0-9]{2}):?(?<m>[0-9]{2})$"))
                 | (.h | tonumber) * 3600 + (.m | tonumber) * 60 | if $c[-6:-5] == "-" then -. else . end) // 0)
           else 0 end) catch 0;
  def hb_newborn: (hb_born > 0) and (($now - hb_born) <= hb_window);
  def hb_stale: hb_on and (((hb_last <= 0) and (hb_newborn | not)) or (hb_age > hb_window));
  def hb_overdue: hb_stale and (hb_seen_fresh | not);
  # Stale by wake-age, but the tick saw it working: the row shows the reason.
  def hb_working: hb_stale and hb_seen_fresh;
  def hb_reason: if hb_working then (if (hb_why | length) > 0 then hb_why else "seen working" end)
                 else "" end;
  def hb_agefmt:
    if . < 5400 then ((. / 60) | floor | tostring) + "m"
    elif . < 172800 then ((. / 3600) | floor | tostring) + "h"
    else ((. / 86400) | floor | tostring) + "d" end;
  def hb_badge:
    if hb_on | not then ""
    else " ∿" + (if hb_ran then (hb_age | hb_agefmt) else "never" end)
         + "/" + (hb_every | tostring) + "m"
         + (if hb_overdue then "!" else "" end)
         + (if hb_working then " " + hb_reason else "" end)
    end;
  # DIVE-7307: a2a messages waiting in the spool of the seat. Empty renders nothing,
  # so a seat with no spool keeps its row byte for byte.
  def sp_n: (.a2aSpooled // 0) | if type == "number" then . else 0 end;
  def sp_tag:
    if sp_n > 0 then (if hb_working then ", " else " " end) + (sp_n | tostring) + " spooled"
    else "" end;
'

# DIVE-9757 — a Codex seat enrolled before 0.148.0 stored the reason
# "codex seat: a fresh wake does not work on a codex pane yet" in
# heartbeat.freshWhy. DIVE-9648 (0.148.0) made that false: a Codex seat now
# follows the org chart like any seat. The existing enrolment keeps its MODE on
# purpose (DIVE-8189: an enrolment is never flipped behind the owner's back),
# but the stored text kept stating a limitation that is gone, and a box's own
# agents read `agent list --json` to decide what they can do (report 1915: they
# escalated it as a blocker). So the reason is rewritten ON READ, never stored:
# only for a default-sourced enrolment carrying exactly the retired text, and
# never the mode. Applied to the heartbeat object in `agent list --json` and
# `agent show --json`. Input: a heartbeat object or null; $n is the seat name.
_AGENT_HB_FRESH_WHY_DEF='
  def hb_fresh_why_fix($n):
    if type == "object"
       and (.freshSource // "") == "default"
       and .freshWhy == "codex seat: a fresh wake does not work on a codex pane yet"
    then .freshWhy = ("kept from an enrolment before 0.148.0; a Codex seat can start each task fresh now (sudo 5dive heartbeat on " + $n + " --fresh)")
    else . end;
'

# The derived heartbeat verdict, for `--json`. The reason string must be
# machine-readable too: a dashboard that re-derives "overdue" from lastRunAt by
# hand re-creates the exact defect this fixes (DIVE-4278). Null for a seat that
# is not enrolled, so a consumer can tell "not overdue" from "not asked".
_agent_list_hb_json() { # <merged-json> [now]
  local merged="$1" now="${2:-$(date +%s)}"
  /usr/bin/jq -c --argjson now "$now" "$_AGENT_LIST_HB_DEFS$_AGENT_HB_FRESH_WHY_DEF"'
    map((if has("heartbeat") then (.name as $nm | .heartbeat |= hb_fresh_why_fix($nm)) else . end)
        | . + {heartbeatStatus:
      (if hb_on | not then null
       else {overdue: hb_overdue,
             working: hb_working,
             ageSec: (if hb_ran then hb_age else null end),
             lastSeenAt: (if hb_seen > 0 then hb_seen else null end),
             seenAgeSec: (if hb_seen > 0 then hb_seen_age else null end),
             reason: (if hb_overdue then (if hb_ran then "no wake and no observed activity for longer than the stall window (2x cadence, min 15m)" else "enrolled but never run" end)
                      elif hb_working then hb_reason
                      else null end)}
       end)})' <<<"$merged"
}

# Renders the human `agent list` table plus its heartbeat legend. $2 is the
# clock, defaulted here and pinned by the unit tests so the ageing arms are
# deterministic rather than racing `date`.
_agent_list_table() {
  local merged="$1" now="${2:-$(date +%s)}"
  /usr/bin/jq -r --argjson now "$now" "$_AGENT_LIST_HB_DEFS"'
    if length == 0 then "no agents" else
      (["NAME","TYPE","CHANNELS","PROFILE","AUTH","SUDO","STATE","ENABLED"] | @tsv),
      (.[] | [(.name + hb_badge + sp_tag), .type, .channels, (.authProfile // "-"),
              (.health.auth.state // "unknown"),
              (if (.sudo.measured | not) then "unknown"
               else .sudo.grant + (if .sudo.diverges then "!" else "" end) + (if .sudo.extraEntries then "+" else "" end) end),
              .operationalState, .enabled] | @tsv)
    end' <<<"$merged" | /usr/bin/column -t -s $'\t'
  local _hb_overdue
  _hb_overdue=$(/usr/bin/jq -r --argjson now "$now" "$_AGENT_LIST_HB_DEFS"'
    [.[] | select(hb_overdue) | .name] | join(", ")' <<<"$merged")
  local _hb_working
  _hb_working=$(/usr/bin/jq -r --argjson now "$now" "$_AGENT_LIST_HB_DEFS"'
    [.[] | select(hb_working) | .name + " (" + hb_reason + ", last wake " + (hb_age | hb_agefmt) + " ago)"] | join(", ")' <<<"$merged")
  if [[ -n "$_hb_overdue" ]]; then
    echo
    echo "∿age/cadence — OVERDUE (no wake AND no observed activity for > 2x its own cadence or 15m, whichever is longer, or never run): ${_hb_overdue}"
    echo "      a stall can also be a boot window: re-read after one full cadence before calling a seat dead (5dive agent list --json | jq '.data[].heartbeatStatus')"
  fi
  if [[ -n "$_hb_working" ]]; then
    echo
    echo "∿age/cadence — past its cadence, but the last tick's own decision for this seat was not a stall: ${_hb_working}"
    echo "      busy/mid-turn: the age is how long it has been WORKING, not silent — the verb is split the queue or look at the pane, not kick the seat."
    echo "      idle (no work): the tick had no board task to dispatch. Messages sent to the seat can still be waiting — those show as \`N spooled\` on its row. Not proof of life either — for that ask the seat's own artifacts: 5dive liveness --agent=<name> (DIVE-4278)"
    echo "      held (pace|tier): every todo was held by a guard on purpose. The exit is the guard's own, named in the heartbeat log: 5dive task escalate or 5dive config pace-week for the pacing floor, 5dive task assign for the tier guard. Not a restart (DIVE-8324)"
  fi
  local _sp_named
  _sp_named=$(/usr/bin/jq -r --argjson now "$now" "$_AGENT_LIST_HB_DEFS"'
    [.[] | select(sp_n > 0) | .name + " (" + (sp_n | tostring) + ")"] | join(", ")' <<<"$merged")
  if [[ -n "$_sp_named" ]]; then
    echo
    echo "N spooled — sent while the seat was busy, waiting in its spool: ${_sp_named}"
    echo "      the message landed: it is typed in when the seat's turn ends (claude seats), or at its next idle tick. Do not re-send it (DIVE-7307). The seat reads its own with: 5dive agent spool"
  fi
}

_cmd_list_legacy() {
  # DIVE-1074: rootless read (mirrors account list / DIVE-1035). `agent list` is
  # pure-read, and a standard-isolation agent (group claude, so it can read the
  # registry) needs it to DISCOVER peers before it can send/ask them. ensure_state_ro
  # skips require_root when the registry already exists.
  ensure_state_ro
  local reg
  reg=$(registry_read)
  # Enrich with live systemd state.
  local out
  out=$(echo "$reg" | jq -c '.agents')
  local enriched="{}"
  # DIVE-352: collapse the per-agent systemd probe — was 2 systemctl spawns per
  # agent (is-active + is-enabled), i.e. 2N process spawns per `agent list`, which
  # the dashboard polls every 30s — into ONE `systemctl show` over every unit.
  # Keeps `agent list` a single cheap shell-out at any fleet size. Missing units
  # fall through to the "// unknown" default in the merge below.
  local -A _active_map=() _enabled_map=()
  local _svc_args=() _an
  for _an in $(echo "$out" | jq -r 'keys[]' 2>/dev/null); do
    _svc_args+=("5dive-agent@${_an}.service")
  done
  if (( ${#_svc_args[@]} )); then
    local _show _line _id="" _as="" _ufs="" _n
    _show=$(systemctl show --property=Id,ActiveState,UnitFileState --no-page "${_svc_args[@]}" 2>/dev/null || true)
    while IFS= read -r _line; do
      case "$_line" in
        Id=*)            _id="${_line#Id=}" ;;
        ActiveState=*)   _as="${_line#ActiveState=}" ;;
        UnitFileState=*) _ufs="${_line#UnitFileState=}" ;;
        "")              if [[ "$_id" == 5dive-agent@*.service ]]; then
                           _n="${_id#5dive-agent@}"; _n="${_n%.service}"
                           _active_map["$_n"]="$_as"; _enabled_map["$_n"]="$_ufs"
                         fi
                         _id=""; _as=""; _ufs="" ;;
      esac
    done <<< "$_show"
    # systemctl show emits no trailing blank line, so flush the final block.
    if [[ "$_id" == 5dive-agent@*.service ]]; then
      _n="${_id#5dive-agent@}"; _n="${_n%.service}"
      _active_map["$_n"]="$_as"; _enabled_map["$_n"]="$_ufs"
    fi
  fi
  # DIVE-2135: ONE privileged read of the sudoers dir for the whole survey,
  # before the per-agent loop. No-op (and no exec) for a root caller or a
  # readable dir, where the per-row read already answers; on failure every row
  # falls back to `unknown` rather than to the stored label. See
  # sudo_grant_batch_load for why `list` batches where `info` does not.
  sudo_grant_batch_load
  for name in $(echo "$out" | jq -r 'keys[]' 2>/dev/null); do
    local svc="5dive-agent@${name}"
    local active sub
    active="${_active_map[$name]:-unknown}"
    sub="${_enabled_map[$name]:-unknown}"
    if [[ "$active" == "deactivating" || "$active" == "inactive" ]]; then
      local _ds; _ds=$(jq -r --arg n "$name" '.agents[$n].desiredState // ""' <<<"$reg")
      if [[ "$_ds" != "stopped" ]] && _agent_is_restarting "$name"; then
        active="activating"
      fi
    fi
    # Surface bot-to-bot status (DIVE-161) so the dashboard can flag which agents
    # can message bots outside the team — without N per-agent access fetches.
    # It lives in the agent's access.json, not the registry; read it here (root).
    local b2b="false" ltype lchan lsd lprof
    ltype=$(jq -r --arg n "$name" '.agents[$n].type' <<<"$reg")
    lchan=$(jq -r --arg n "$name" '.agents[$n].channels' <<<"$reg")
    lprof=$(jq -r --arg n "$name" '.agents[$n].authProfile // ""' <<<"$reg")
    if [[ "$lchan" == "telegram" ]]; then
      lsd=$(_tg_access_state_dir "agent-${name}" "$ltype" 2>/dev/null || echo "")
      if [[ -n "$lsd" && -f "$lsd/access.json" ]]; then
        b2b=$(jq -r '.botToBot.enabled // false' "$lsd/access.json" 2>/dev/null || echo "false")
      fi
    fi
    # Surface the configured model + reasoning effort (DIVE-211) so the dashboard
    # can render a per-row model badge + picker without an N×`agent info` fan-out.
    # Same best-effort reads `info` uses; empty -> null (model unset / non-claude
    # effort). Two extra per-agent file reads, in line with the systemctl + b2b
    # reads this loop already does.
    local amodel aeffort aapproval="" asandbox="" aconfig_source="" alive=""
    # `|| true`: belt-and-suspenders with the resolvers' own exit-0 contract so a
    # best-effort per-agent config read can never abort the whole list under
    # `set -e` (DIVE-230).
    amodel=$(resolve_agent_model "$ltype" "$name" || true)
    aeffort=$(resolve_agent_effort "$ltype" "$name" || true)
    if [[ "$ltype" == "codex" ]]; then
      aapproval=$(resolve_codex_setting "$name" approval_policy || true)
      asandbox=$(resolve_codex_setting "$name" sandbox_mode || true)
      aconfig_source="/home/agent-${name}/.codex/config.toml"
      # DIVE-6888: only an unset model needs the live one (one read per such agent).
      # DIVE-9921: an unset effort too (codex then runs its own default effort).
      [[ -n "$amodel" && -n "$aeffort" ]] || alive=$(resolve_codex_live_model "$name" || true)
    elif [[ "$ltype" == "antigravity" && -z "$amodel" ]]; then
      # DIVE-10854: a fresh antigravity seat with no settings.json `.model`
      # still logs its live selected model in cli.log.
      alive=$(resolve_antigravity_live_model "$name" || true)
    fi
    # DIVE-1219: surface reachability/autonomy health so the dashboard can badge
    # agents that look up-and-running but are silently broken. Mirrors the
    # DIVE-1197 create-time self-check, computed here for the live fleet:
    #   deaf   — a telegram/discord channel with an empty allowlist (nobody paired,
    #            so every inbound DM is refused). Absent when the agent has no
    #            personal-bot channel.
    #   asleep — heartbeat not enabled (won't self-act on board work).
    # PRIVILEGED READ (DIVE-1219 iter-2): access.json is 0600 owned by
    # agent-<name>, but the dashboard runs this CLI through the API exec tunnel
    # as `claude` (User=claude in 5dive-api.service). A plain read EACCESes, and
    # treating that as an empty allowlist would false-flag EVERY paired agent as
    # deaf (verifier olivia, iter-1). Read via `sudo -n cat` (no-op cost when
    # already root); fall back to a plain read for group-readable files. Only a
    # POSITIVE read of an empty allowFrom marks deaf — a missing/unreadable/
    # garbled file stays "unknown" (hdeaf untouched) and can never false-flag a
    # paired agent nor abort the list under `set -e`.
    local hdeaf="false" hasleep="false" _hc_ch _hc_access _hc_json _hc_nallow _hc_hb
    for _hc_ch in telegram discord; do
      case ",${lchan}," in *",${_hc_ch},"*) ;; *) continue ;; esac
      _hc_access="/home/agent-${name}/.${ltype}/channels/${_hc_ch}/access.json"
      _hc_json=$(sudo -n cat "$_hc_access" 2>/dev/null || cat "$_hc_access" 2>/dev/null || true)
      [[ -z "$_hc_json" ]] && continue          # unreadable/missing -> unknown, don't flag
      _hc_nallow=$(jq -r '(.allowFrom // []) | length' <<<"$_hc_json" 2>/dev/null || echo -1)
      (( _hc_nallow == 0 )) && hdeaf="true"      # -1 (parse fail) -> unknown, don't flag
    done
    _hc_hb=$(jq -r --arg n "$name" '.agents[$n].heartbeat.enabled // false' <<<"$reg" 2>/dev/null || echo false)
    [[ "$_hc_hb" == "true" ]] || hasleep="true"
    # DIVE-1953: the third badge in this set. deaf/asleep answer "can anything
    # reach it" and "will it act on its own"; neither asks whether the runtime
    # can still reach its PROVIDER. A lapsed credential leaves the unit active
    # and the seat useless, which is how a council convene dispatched a ballot
    # to a dead grok seat and recorded a normal-looking abstain (DIVE-1869 item
    # 3). File-state only — see agent_auth_health for why it never flags a
    # refreshable token, and why an unreadable credential is `unknown` rather
    # than an alarm. `|| true` keeps a best-effort read from aborting the list.
    local _ha _ha_state _ha_exp _ha_refresh _hs _hs_state _hs_reason _op_state
    _ha=$(agent_auth_health "$ltype" "$lprof" "$name" || true)
    [[ -n "$_ha" ]] || _ha="unknown|-|false"
    _ha_state="${_ha%%|*}"
    _ha_exp="${_ha#*|}"; _ha_exp="${_ha_exp%%|*}"
    _ha_refresh="${_ha##*|}"
    _hs=$(_agent_startup_credential_health "$name" || true)
    [[ -n "$_hs" ]] || _hs='unknown|credential-start health probe did not run'
    _hs_state="${_hs%%|*}"
    _hs_reason="${_hs#*|}"
    local _q_state="unmeasured"
    if declare -f quota_wall_account >/dev/null 2>&1; then
      _q_state="$(quota_wall_account "$lprof")"; _q_state="${_q_state%%$'\037'*}"
    fi
    _op_state=$(_agent_operational_state "$active" "$_ha_state" "$_hs_state" "" "$_q_state")
    # DIVE-2088: measure the ENFORCED sudo grant here too. DIVE-2079 fixed the
    # per-agent DRILL-DOWN (`agent info`), but `list` is the SURVEY surface — the
    # command you run to notice something is off, not the one you run once you
    # already suspect it. It shipped `isolation` (the stored label) in --json with
    # no measurement beside it, so three genuinely different privilege levels
    # rendered identically to the reader most likely to be scanning for the
    # difference. Same instrument as `info` on purpose: a second, cheaper-but-
    # weaker measurement under a friendlier name would recreate the exact defect
    # DIVE-2079 was worth shipping to remove.
    #
    # Cost: a root caller pays one authoritative `sudo -l -U` per agent. A
    # non-root caller pays a file-read per agent plus, at most, the ONE batched
    # privileged read sudo_grant_batch_load did before this loop (DIVE-2135) —
    # never one sudo exec per row, because the survey is the command people
    # re-run and 16 auth-log rows per run is how an honest column gets silenced.
    # `|| true`: an unmeasurable grant is a reported `unknown`, never a failed list.
    local _sg _sg_class _sg_runas _sg_extra _sg_implied
    _sg=$(agent_sudo_grant "agent-${name}" || true)
    [[ -n "$_sg" ]] || _sg="unknown|-|0"
    _sg_class="${_sg%%|*}"
    _sg_runas="${_sg#*|}"; _sg_runas="${_sg_runas%%|*}"
    _sg_extra="${_sg##*|}"
    _sg_implied=$(isolation_implied_by_grant "$_sg_class")
    # DIVE-7307: messages waiting in the seat's a2a spool, from the marker the
    # root writers keep (the spool itself needs sudo -u; this read does not).
    local _spooled=0
    declare -F _a2a_spool_marked >/dev/null 2>&1 && _spooled=$(_a2a_spool_marked "$name" || true)
    [[ "$_spooled" =~ ^[0-9]+$ ]] || _spooled=0
    enriched=$(jq -c --arg n "$name" --arg a "$active" --arg e "$sub" --argjson b2b "$b2b" \
      --arg model "$amodel" --arg effort "$aeffort" \
      --arg approval "$aapproval" --arg sandbox "$asandbox" --arg configSource "$aconfig_source" \
      --arg live "$alive" \
      --argjson hdeaf "$hdeaf" --argjson hasleep "$hasleep" \
      --arg haState "$_ha_state" --arg haExp "$_ha_exp" --arg haRefresh "$_ha_refresh" \
      --arg hsState "$_hs_state" --arg hsReason "$_hs_reason" --arg opState "$_op_state" \
      --arg qState "$_q_state" \
      --arg sgClass "$_sg_class" --arg sgRunas "$_sg_runas" \
      --arg sgExtra "$_sg_extra" --arg sgImplied "$_sg_implied" \
      --argjson spooled "$_spooled" \
      '.[$n] = {active: $a, enabled: $e, botToBotEnabled: $b2b, a2aSpooled: $spooled,
                model: (if $model == "" then null else $model end),
                effort: (if $effort == "" then null else $effort end),
                approvalPolicy: (if $approval == "" then null else $approval end),
                sandboxMode: (if $sandbox == "" then null else $sandbox end),
                configSource: (if $configSource == "" then null else $configSource end),
                liveModel: (if $live == "" then null else ($live | split("|")[0]) end),
                liveEffort: (if $live == "" then null else ($live | split("|")[1] | if . == "" then null else . end) end),
                sudo: {grant: $sgClass, runas: $sgRunas, impliedIsolation: $sgImplied,
                       measured: ($sgClass != "unknown"),
                       extraEntries: ($sgExtra == "1")},
                operationalState: $opState,
                health: {deaf: $hdeaf, asleep: $hasleep,
                         auth: {state: $haState,
                                expiresAt: (if $haExp == "-" then null
                                            else ($haExp | tonumber | todate) end),
                                refreshable: ($haRefresh == "true")},
                         startup: {state: $hsState,
                                   reason: (if $hsReason == "" then null else $hsReason end)},
                         quota: {state: $qState}}}' <<<"$enriched")
  done
  local merged
  merged=$(jq -c --arg default_wd "$DEFAULT_WORKDIR" --argjson live "$enriched" "$_AGENT_HB_FRESH_WHY_DEF"'.agents | to_entries | map({
    name: .key,
    type: .value.type,
    channels: .value.channels,
    workdir: (.value.workdir // $default_wd),
    authProfile: (.value.authProfile // null),
    botUsername: (.value.botUsername // null),
    # DIVE-5498: the marketplace persona this seat was imported from, so a hire
    # surface can tell "Theo is already here" (even as diveteam-theo) by WHO the
    # agent is, not by its name.
    pack: (.value.pack.slug // null),
    # DIVE-8819: "helper" = the 5dive helper seat. Not a hire: My team and the
    # plan agent count skip any row with a system value.
    system: (.value.system // null),
    isolation: (.value.isolation // "admin"),
    heartbeat: (.key as $k | .value.heartbeat // null | hb_fresh_why_fix($k)),
    createdAt: .value.createdAt,
    active: ($live[.key].active // "unknown"),
    enabled: ($live[.key].enabled // "unknown"),
    operationalState: ($live[.key].operationalState // "unknown"),
    botToBotEnabled: ($live[.key].botToBotEnabled // false),
    a2aSpooled: ($live[.key].a2aSpooled // 0),
    model: ($live[.key].model // null),
    effort: ($live[.key].effort // null),
    # DIVE-9565: Auto model per agent. "auto" | "manual"; an old CLI emits no
    # key, which is how the app knows to hide the Auto row.
    modelMode: (.value.modelMode // "manual"),
    # DIVE-9659: the Telegram bridge of this agent has the lite (partner-client) bot
    # profile. An old CLI emits no key, which is how 5dive-api knows a Codex
    # agent there would refuse telegram.profile.
    liteProfile: ((.value.type // "") == "claude" or (.value.type // "") == "codex"),
    approvalPolicy: ($live[.key].approvalPolicy // null),
    sandboxMode: ($live[.key].sandboxMode // null),
    configSource: ($live[.key].configSource // null),
    liveModel: ($live[.key].liveModel // null),
    liveEffort: ($live[.key].liveEffort // null),
    # DIVE-2088: same shape `agent info` reports, so one schema serves both
    # readers. `isolation` above is the stored LABEL; `sudo` here is the MEASURED
    # grant; `diverges` is true only when a REAL measurement contradicts the
    # label — `unknown` is never divergence, it is absence of evidence.
    sudo: (($live[.key].sudo // {grant: "unknown", runas: "-", impliedIsolation: "custom",
                                 measured: false, extraEntries: false}) as $s
           | $s + {diverges: ($s.measured and $s.impliedIsolation != (.value.isolation // "admin"))}),
    health: ($live[.key].health // null),
    avatar: ($live[.key].avatar // null),
    orgBlocksChannels: ($live[.key].orgBlocksChannels // null),
    orgChannelsOff: ($live[.key].orgChannelsOff // null)
  })' <<<"$reg")
  if (( JSON_MODE )); then
    _agent_list_hb_json "$merged" | jq -c '{ok:true, data: .}'
  else
    _agent_list_table "$merged"
    # DIVE-2088: the SUDO column is a MEASUREMENT, not the stored label, so the
    # legend only prints for the states that need reading — and `unknown` says
    # outright that nothing was measured rather than quietly falling back to the
    # label (falling back is what made the label authoritative-looking in the
    # first place). Detail deliberately stays in `agent info`; this is a survey.
    # DIVE-1953: the AUTH column is file state, so the legend says what was
    # observed and what the observation cannot cover. A `needs_login` row whose
    # unit is ACTIVE is the exact defect this shipped for — call it out by name
    # rather than leaving the reader to join two columns themselves.
    local _lg_login _lg_exp _lg_aunk
    _lg_login=$(jq -r '[.[] | select(.health.auth.state == "needs_login")] | length' <<<"$merged")
    _lg_exp=$(jq -r '[.[] | select(.health.auth.state == "expired")] | length' <<<"$merged")
    _lg_aunk=$(jq -r '[.[] | select((.health.auth.state // "unknown") == "unknown")] | length' <<<"$merged")
    if (( _lg_login || _lg_exp )); then
      echo
      local _lg_live
      _lg_live=$(jq -r '[.[] | select(.active == "active"
                        and ((.health.auth.state == "needs_login") or (.health.auth.state == "expired")))
                        | .name] | join(", ")' <<<"$merged")
      echo "AUTH: $(( _lg_login + _lg_exp )) agent(s) have no usable credential (5dive agent auth start <type> --auth-profile=<p>)"
      [[ -n "$_lg_live" ]] && echo "      RUNNING but unauthed — the unit is up and the runtime cannot reach its provider: ${_lg_live}"
    fi
    if (( _lg_aunk )); then
      (( _lg_login || _lg_exp )) || echo
      echo "AUTH unknown = credential not readable as $(id -un); re-run as root. ok = the credential FILE is present/unexpired, not probed (5dive agent auth status)"
    fi
    local _lg_unk _lg_div _lg_ext
    _lg_unk=$(jq -r '[.[] | select(.sudo.measured | not)] | length' <<<"$merged")
    _lg_div=$(jq -r '[.[] | select(.sudo.diverges)] | length' <<<"$merged")
    _lg_ext=$(jq -r '[.[] | select(.sudo.extraEntries)] | length' <<<"$merged")
    if (( _lg_div )); then
      echo
      echo "! enforced grant DISAGREES with the stored isolation label — trust the grant (5dive agent info <name>)"
    fi
    (( _lg_ext )) && echo "+ extra sudoers entries this CLI did not write"
    if (( _lg_unk )); then
      (( _lg_div )) || echo
      echo "unknown = grant not measurable as $(id -un); re-run as root for the measured column"
    fi
  fi
}

# DIVE-4100: collect the whole fleet in one shaper.  The old survey above is
# retained as a fixture-only reference path (agent_list_sudo_unit overrides
# shell functions and SUDOERS_D); production must not pay one jq/sudo/cat per
# seat.  This process emits only the already-public `agent list` fields.  It
# never emits credential blobs, allowlist members, or sudoers text.
_agent_list_snapshot_python() {
  # DIVE-4342: the survey also reads the account-usage snapshot (world-readable,
  # published by the root `account usage` read) so a seat whose auth account is
  # at its rate-limit wall cannot be reported `ready`.
  QUOTA_SNAPSHOT_FILE="$QUOTA_SNAPSHOT_FILE" \
  QUOTA_WALL_PCT="$QUOTA_WALL_PCT" \
  QUOTA_SNAPSHOT_MAX_AGE="$QUOTA_SNAPSHOT_MAX_AGE" \
  AGENT_ENV_DIR="${ENV_DIR:-/var/lib/5dive/agents.d}" \
  CODEX_REFUSED_DIR="${CODEX_REFUSED_DIR:-${STATE_DIR:-/var/lib/5dive}/codex-refused}" \
  FIVEDIVE_PLUGIN_CHANNELS="$(plugin_channels_json 2>/dev/null || echo '[]')" \
  /usr/bin/python3 -I - "$REGISTRY" "$AUTH_PROFILES_DIR" "$CONNECTORS_DIR" \
    "${AGENT_HOME_ROOT:-/home}" "${SUDOERS_D:-/etc/sudoers.d}" "$DEFAULT_WORKDIR" <<'PY'
# __5DIVE_AGENT_LIST_PY_BEGIN__
import base64
import datetime as dt
import json
import os
import re
import subprocess
import sys
import pwd

registry_path, profiles_dir, connectors_dir, home_root, sudoers_dir, default_workdir = sys.argv[1:]

# --- DIVE-4342: the account-usage join -------------------------------------
# Measurements in, verdict out, decided HERE against this process's clock — the
# snapshot deliberately stores no classification of its own.
QUOTA_SNAPSHOT = os.environ.get("QUOTA_SNAPSHOT_FILE") or "/var/lib/5dive/account-usage.json"
try:
    QUOTA_WALL = float(os.environ.get("QUOTA_WALL_PCT") or 100)
except ValueError:
    QUOTA_WALL = 100.0
try:
    QUOTA_MAX_AGE = int(os.environ.get("QUOTA_SNAPSHOT_MAX_AGE") or 600)
except ValueError:
    QUOTA_MAX_AGE = 600


def quota_parse_ts(v):
    """Epoch seconds from the vendor's reset timestamp, or None.

    Shapes seen: "2026-09-19T00:00:00Z", "2026-09-15T00:00Z", a bare date, and
    an epoch number. A naive timestamp is read as LOCAL time, which is what
    `date -d` does in the bash twin (src/lib/quota_wall.sh) — the two must not
    disagree about the same string.
    """
    if isinstance(v, bool):
        return None
    if isinstance(v, (int, float)):
        return float(v)
    if not isinstance(v, str) or not v.strip():
        return None
    t = v.strip()
    if t.endswith("Z") or t.endswith("z"):
        t = t[:-1] + "+00:00"
    try:
        parsed = dt.datetime.fromisoformat(t)
    except ValueError:
        return None
    try:
        return parsed.timestamp()
    except (OverflowError, OSError, ValueError):
        return None


def quota_by_account():
    """{account: {"state","window","pct","resetsAt","note"}} from the snapshot.

    Absent / stale / unparseable all yield {} — which reads as `unmeasured` per
    account below, never as `clear`. A missing file must not certify the fleet.

    Two ages are checked, not one (DIVE-4342 iteration 3): the FILE's, and the
    READING's own `asOf`. `account usage` republishes a remembered reading with
    `writtenAt = now`, so ageing the file alone would launder a days-old number
    into a current measurement. A reading whose window has already reset is
    unmeasured for the same reason — the percentage belongs to a window that has
    since turned over. Both point at `unmeasured`; neither may print `clear`.
    """
    try:
        with open(QUOTA_SNAPSHOT, "r") as fh:
            snap = json.load(fh)
    except (OSError, ValueError):
        return {}, "no account-usage snapshot at %s" % QUOTA_SNAPSHOT
    if not isinstance(snap, dict):
        return {}, "account-usage snapshot is not an object"
    now = int(dt.datetime.now().timestamp())
    age = now - int(snap.get("writtenAt") or 0)
    if age > QUOTA_MAX_AGE:
        return {}, "account-usage snapshot is %ds old (>%ds)" % (age, QUOTA_MAX_AGE)
    out = {}
    for row in snap.get("accounts") or []:
        if not isinstance(row, dict):
            continue
        name = row.get("name")
        usage = row.get("usage")
        if not isinstance(usage, dict):
            continue
        as_of = usage.get("asOf")
        if isinstance(as_of, bool) or not isinstance(as_of, (int, float)):
            out[name] = {"state": "unmeasured", "window": None, "pct": None,
                         "resetsAt": None,
                         "note": "reading carries no measurement time"}
            continue
        read_age = int(now - as_of)
        if read_age > QUOTA_MAX_AGE:
            out[name] = {"state": "unmeasured", "window": None, "pct": None,
                         "resetsAt": None,
                         "note": "reading was MEASURED %ds ago (>%ds)%s" % (
                             read_age, QUOTA_MAX_AGE,
                             ", recalled from the account record"
                             if usage.get("remembered") else "")}
            continue
        hit = None
        seen = False
        # The longer window wins: it is the one the operator cannot wait out.
        for key, label in (("sevenDay", "7d"), ("fiveHour", "5h")):
            win = usage.get(key)
            if not isinstance(win, dict):
                continue
            pct = win.get("pct")
            if isinstance(pct, bool) or not isinstance(pct, (int, float)):
                continue
            seen = True
            if pct >= QUOTA_WALL:
                hit = {"state": "exhausted", "window": label, "pct": int(pct),
                       "resetsAt": win.get("resetsAt"), "note": None}
                break
        if hit is not None:
            reset_ts = quota_parse_ts(hit["resetsAt"])
            if reset_ts is not None and reset_ts < now:
                hit = {"state": "unmeasured", "window": None, "pct": None,
                       "resetsAt": None,
                       "note": "reading predates its own reset (that window "
                               "reset at %s)" % hit["resetsAt"]}
            out[name] = hit
        elif not seen:
            # No window reported a number at all. We did not measure anything;
            # saying `clear` here is the fail-open this whole row is against.
            out[name] = {"state": "unmeasured", "window": None, "pct": None,
                         "resetsAt": None, "note": "reported neither window"}
        else:
            out[name] = {"state": "clear", "window": None,
                         "pct": None, "resetsAt": None, "note": None}
    return out, None


QUOTA_MAP, QUOTA_NOTE = quota_by_account()


def quota_for_profile(profile):
    if not profile:
        return {"state": "unmeasured", "window": None, "pct": None,
                "resetsAt": None, "note": "seat is not bound to an auth account"}
    hit = QUOTA_MAP.get(profile)
    if hit is None:
        return {"state": "unmeasured", "window": None, "pct": None, "resetsAt": None,
                "note": QUOTA_NOTE or "no usage row for account %s" % profile}
    out = dict(hit)
    out.setdefault("note", None)
    return out

def read_bytes(path):
    try:
        with open(path, "rb") as fh:
            return fh.read()
    except (OSError, ValueError):
        return None

def read_text(path):
    raw = read_bytes(path)
    if raw is None:
        return None
    return raw.decode("utf-8", "replace")

def read_json(path):
    text = read_text(path)
    if text is None:
        return None
    try:
        return json.loads(text)
    except (TypeError, ValueError):
        return None

try:
    registry = read_json(registry_path) or {"agents": {}}
    agents = registry.get("agents")
    if not isinstance(agents, dict):
        agents = {}
except Exception:
    agents = {}

units = [f"5dive-agent@{name}.service" for name in agents]
active = {}
enabled = {}
started = {}
if units:
    try:
        # DIVE-7331: --timestamp=unix needs systemd 251. Ubuntu 22.04's 249
        # refuses the whole call ("Invalid value: unix.") and every agent read
        # STATE unknown, so fall back to --timestamp=utc (247+).
        for ts_flag in ("--timestamp=unix", "--timestamp=utc"):
            cp = subprocess.run(
                ["/usr/bin/systemctl", "show", "--property=Id,ActiveState,UnitFileState,ActiveEnterTimestamp", ts_flag, "--no-page", *units],
                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, check=False,
            )
            if cp.returncode == 0 or cp.stdout.strip():
                break
        block = {}
        for line in cp.stdout.splitlines() + [""]:
            if not line:
                unit = block.get("Id", "")
                if unit.startswith("5dive-agent@") and unit.endswith(".service"):
                    name = unit[len("5dive-agent@"):-len(".service")]
                    active[name] = block.get("ActiveState", "")
                    enabled[name] = block.get("UnitFileState", "")
                    started[name] = block.get("ActiveEnterTimestamp", "")
                block = {}
            elif "=" in line:
                key, value = line.split("=", 1)
                block[key] = value
    except OSError:
        pass

_active_jobs = None
def unit_job_types():
    global _active_jobs
    if _active_jobs is not None:
        return _active_jobs
    _active_jobs = {}
    try:
        cp = subprocess.run(
            ["/usr/bin/systemctl", "list-jobs", "--no-legend", "--plain", "--no-pager", "5dive-agent@*.service"],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, check=False,
        )
        if cp.returncode == 0:
            for line in cp.stdout.splitlines():
                parts = line.split()
                if len(parts) < 4:
                    continue
                unit, job_type = parts[1], parts[2]
                if unit.startswith("5dive-agent@") and unit.endswith(".service"):
                    uname = unit[len("5dive-agent@"):-len(".service")]
                    _active_jobs.setdefault(uname, set()).add(job_type)
    except OSError:
        pass
    return _active_jobs

type_auth = {
    "claude": "/etc/5dive/connectors/anthropic.env:CLAUDE_CODE_OAUTH_TOKEN",
    "codex": "/home/claude/.codex/auth.json",
    "hermes": "/home/claude/.hermes/auth.json",
    "openclaw": "/home/claude/.openclaw/agents/main/agent/openclaw-agent.sqlite",
    "antigravity": "/home/claude/.gemini/antigravity-cli/antigravity-oauth-token",
    "grok": "/home/claude/.grok/auth.json",
    "pi": "/home/claude/.pi/agent/auth.json",
    "devin": "/home/claude/.local/share/devin/credentials.toml",
}
api_files = {"claude": "anthropic.env", "codex": "openai.env", "opencode": "openai.env", "grok": "xai.env", "pi": "pi.env"}

def env_has_credential(path, agent_type):
    text = read_text(path)
    if text is None:
        return False
    if agent_type == "claude":
        names = {"CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN"}
        return any(line.split("=", 1)[0] in names and line.split("=", 1)[1] != ""
                   for line in text.splitlines()
                   if line and not re.match(r"^\s*#", line) and "=" in line)
    return any(re.match(r"^[A-Z_]+=.+", line) for line in text.splitlines()
               if not re.match(r"^\s*#", line))

def openclaw_path(root, old_path):
    if read_bytes(old_path):
        return old_path
    new_path = os.path.join(root, ".openclaw/openclaw.json")
    obj = read_json(new_path)
    profiles = obj.get("auth", {}).get("profiles", {}) if isinstance(obj, dict) else {}
    if isinstance(profiles, dict) and profiles:
        return new_path
    return None

def agy_cred(root):
    # DIVE-11420: same pick as _agy_cred_path (lib/validation.sh).
    old = os.path.join(root, ".gemini/antigravity-cli/antigravity-oauth-token")
    uni = old + "-unified"
    def age(path):
        try:
            st = os.stat(path)
            return st.st_mtime_ns if st.st_size else -1
        except OSError:
            return -1
    old_age, uni_age = age(old), age(uni)
    if uni_age > old_age or (uni_age == old_age != -1 and os.path.exists(uni + "-session")):
        return uni
    return old

def auth_path(agent_type, profile):
    sentinel = type_auth.get(agent_type, "")
    path = sentinel.split(":", 1)[0]
    if profile:
        root = os.path.join(profiles_dir, profile, agent_type)
        paths = {
            "codex": os.path.join(root, "auth.json"),
            "hermes": os.path.join(root, "auth.json"),
            "antigravity": agy_cred(root),
            "grok": os.path.join(root, ".grok/auth.json"),
            "claude": os.path.join(root, ".credentials.json"),
        }
        if agent_type == "openclaw":
            old = os.path.join(root, ".openclaw/agents/main/agent/openclaw-agent.sqlite")
            return openclaw_path(root, old) or old
        return paths.get(agent_type, path)
    if agent_type == "openclaw":
        return openclaw_path("/home/claude", path) or path
    if agent_type == "antigravity":
        return agy_cred("/home/claude")
    return path

def present(agent_type, profile, path):
    sentinel = type_auth.get(agent_type, "")
    keyed = ":" in sentinel
    ok = False
    raw = read_bytes(path)
    if not keyed:
        ok = bool(raw)
    elif raw is not None:
        if path.endswith(".env"):
            ok = env_has_credential(path, agent_type)
        else:
            obj = read_json(path)
            key = sentinel.rsplit(":", 1)[1]
            val = obj.get("env", {}).get(key) if isinstance(obj, dict) else None
            ok = val not in (None, "")
    fallback = os.path.join(profiles_dir, profile, "combined.env") if profile else (
        os.path.join(connectors_dir, api_files[agent_type]) if agent_type in api_files else ""
    )
    if not ok and fallback:
        ok = env_has_credential(fallback, agent_type)
    return ok, fallback

def first_value(obj, paths):
    for path in paths:
        cur = obj
        for key in path:
            if not isinstance(cur, dict) or key not in cur:
                cur = None
                break
            cur = cur[key]
        if isinstance(cur, (str, int, float)) and not isinstance(cur, bool):
            return cur
    return None

def expiry_epoch(obj):
    if not isinstance(obj, dict):
        return None
    value = first_value(obj, [("claudeAiOauth", "expiresAt"), ("expiresAt",), ("expires_at",), ("expiry",), ("token", "expiry")])
    if value is not None:
        text = str(value)
        if re.fullmatch(r"[0-9]+", text):
            number = int(text)
            return number // 1000 if number > 100_000_000_000 else number
        try:
            iso = re.sub(r"\.[0-9]+(?=(?:Z|[+-][0-9:]+)$)", "", text).replace("Z", "+00:00")
            return int(dt.datetime.fromisoformat(iso).timestamp())
        except (ValueError, OverflowError):
            pass
    jwt = first_value(obj, [("tokens", "id_token"), ("tokens", "access_token"), ("token", "id_token"), ("token", "access_token"), ("id_token",), ("access_token",)])
    if not isinstance(jwt, str) or not re.match(r"^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.", jwt):
        return None
    try:
        payload = jwt.split(".", 2)[1]
        payload += "=" * (-len(payload) % 4)
        decoded = json.loads(base64.urlsafe_b64decode(payload).decode("utf-8"))
        exp = decoded.get("exp")
        return int(exp) if isinstance(exp, int) and not isinstance(exp, bool) else None
    except Exception:
        return None

def refreshable(obj):
    if not isinstance(obj, dict):
        return False
    val = first_value(obj, [("claudeAiOauth", "refreshToken"), ("refreshToken",), ("refresh_token",), ("tokens", "refresh_token"), ("token", "refresh_token")])
    return isinstance(val, str) and bool(val)

def codex_seat_route(name):
    # DIVE-10659: the top-level model_provider of the seat's config.toml.
    text = read_text(os.path.join(home_root, f"agent-{name}", ".codex/config.toml")) or ""
    for line in text.splitlines():
        if re.match(r"^\s*\[", line):
            break
        match = re.match(r'^\s*model_provider\s*=\s*"?([^"#\s]*)', line)
        if match:
            return match.group(1)
    return ""

def auth_health(agent_type, profile, name=""):
    sentinel = type_auth.get(agent_type)
    if not sentinel:
        return "ok", None, False
    # DIVE-10659: same as agent_auth_health — a codex seat on your own AI or the
    # included AI signs in with that route's key, not a ChatGPT auth.json.
    if agent_type == "codex" and name and codex_seat_route(name) in ("fivedive-custom", "fivedive-included"):
        return "ok", None, False
    # DIVE-10825: same as agent_auth_health — an antigravity seat refreshes its
    # own $HOME/.gemini/antigravity-cli/antigravity-oauth-token hourly while the
    # profile seed stays at initial login time. Read the seat file when readable.
    if agent_type == "antigravity" and name:
        seat_raw = read_text(agy_cred(os.path.join(home_root, f"agent-{name}")))
        if seat_raw:
            try:
                seat_obj = json.loads(seat_raw)
            except ValueError:
                seat_obj = None
            renew = refreshable(seat_obj)
            exp = expiry_epoch(seat_obj)
            if exp is not None and exp < int(dt.datetime.now(dt.timezone.utc).timestamp()) and not renew:
                return "expired", exp, False
            return "ok", exp, renew
    path = auth_path(agent_type, profile)
    ok, fallback = present(agent_type, profile, path)
    if not ok:
        candidates = [path] + ([fallback] if fallback else [])
        observable = True
        for candidate in candidates:
            if os.access(candidate, os.R_OK):
                continue
            parent = os.path.dirname(candidate)
            if os.access(parent, os.R_OK) and not os.path.exists(candidate):
                continue
            observable = False
            break
        return ("needs_login" if observable else "unknown"), None, False
    raw = read_text(path)
    if not raw:
        return "ok", None, False
    try:
        obj = json.loads(raw)
    except ValueError:
        obj = None
    renew = refreshable(obj)
    exp = expiry_epoch(obj)
    if exp is not None and exp < int(dt.datetime.now(dt.timezone.utc).timestamp()) and not renew:
        return "expired", exp, False
    return "ok", exp, renew

def _model_version_key(model_id):
    return [int(p) if p.isdigit() else -1 for p in model_id.split("-")]

def claude_effective_effort(obj):
    # DIVE-4863: Claude Code >= 2.1.280 runs modelSettings.<canonical model>
    # .effortLevel and ignores the top-level key for newer models. This shaper
    # also runs as the sealed, env-less agent-list helper, so it cannot be handed
    # the CLI's alias table (src/lib/models.sh): a bare family alias ("opus")
    # resolves to the highest-versioned claude-<family>-* key present, which is
    # the id the table maps it to whenever the CLI wrote the keys.
    model = obj.get("model") if isinstance(obj.get("model"), str) else ""
    model = re.sub(r"\[[^\]]*\]$", "", model)
    ms = obj.get("modelSettings") if isinstance(obj.get("modelSettings"), dict) else {}
    def level(key):
        v = ms.get(key)
        return v.get("effortLevel") if isinstance(v, dict) and isinstance(v.get("effortLevel"), str) else None
    per_model = None
    if model and re.fullmatch(r"[a-z]+", model):
        # Claude Code's own order (DIVE-6788): the resolved id's key, then the
        # key written under the alias itself.
        keys = [k for k in ms if k.startswith(f"claude-{model}-") and level(k)]
        per_model = level(max(keys, key=_model_version_key)) if keys else level(model)
    elif model:
        per_model = level(model)
    return per_model or obj.get("effortLevel") or None

def model_and_effort(name, agent_type):
    home = os.path.join(home_root, f"agent-{name}")
    if agent_type == "claude":
        obj = read_json(os.path.join(home, ".claude/settings.json"))
        if not isinstance(obj, dict):
            return None, None
        return obj.get("model") or None, claude_effective_effort(obj)
    if agent_type in ("codex", "grok"):
        text = read_text(os.path.join(home, f".{agent_type}/config.toml")) or ""
        model = effort = None
        for line in text.splitlines():
            match = re.match(r'^\s*model\s*=\s*"?([^"#]*[^"# ])"?', line)
            if match and model is None:
                model = match.group(1)
            # DIVE-6888: codex's effort, as the shell resolver reads it (the app names "gpt-5.5 · high").
            match = re.match(r'^\s*model_reasoning_effort\s*=\s*"?([^"#]*[^"# ])"?', line)
            if match and effort is None and agent_type == "codex":
                effort = match.group(1)
        return model, effort
    if agent_type == "antigravity":
        obj = read_json(os.path.join(home, ".gemini/antigravity-cli/settings.json"))
        if isinstance(obj, dict):
            return obj.get("model") or obj.get("selectedModel") or None, None
    return None, None

def codex_live_model(name):
    # DIVE-6888: with no model in config.toml, codex runs its own pick; the
    # dispatcher's health names the live thread's model, as `/status` does.
    # DIVE-9921: read with no effort in config.toml as well.
    obj = read_json(os.path.join(home_root, f"agent-{name}", ".codex/channels/dispatcher/health.json"))
    if not isinstance(obj, dict) or not isinstance(obj.get("threadModel"), str) or not obj["threadModel"]:
        return None, None
    effort = obj.get("threadEffort")
    return obj["threadModel"], effort if isinstance(effort, str) and effort else None

AGY_OVERRIDE_RE = re.compile(r'Propagating selected model override to backend:\s*label="([^"]+)"')
AGY_GEMINI_LABEL_RE = re.compile(r'^Gemini\s+(\d+(?:\.\d+)*)\s+([A-Za-z]+)(?:\s*\(([A-Za-z]+)\))?$', re.IGNORECASE)

def antigravity_label_to_id(label):
    s = (label or "").strip()
    if not s:
        return None
    m = AGY_GEMINI_LABEL_RE.match(s)
    if not m:
        return s
    ver, tier, eff = m.group(1), m.group(2).lower(), (m.group(3) or "").lower()
    if eff == "extra":
        eff = "xhigh"
    return f"gemini-{ver}-{tier}" + (f"-{eff}" if eff else "")

def antigravity_live_model(name):
    # DIVE-10854: when settings.json names no model, agy still logs the active
    # selected model to ~/.gemini/antigravity-cli/cli.log on every boot. Read
    # the tail (and head fallback for long logs) so I/O stays O(1).
    path = os.path.join(home_root, f"agent-{name}", ".gemini/antigravity-cli/cli.log")
    chunk_size = 65536
    try:
        size = os.path.getsize(path)
        with open(path, "rb") as fh:
            if size > chunk_size:
                fh.seek(-chunk_size, os.SEEK_END)
            tail = fh.read().decode("utf-8", "replace")
            matches = AGY_OVERRIDE_RE.findall(tail)
            if not matches and size > chunk_size:
                fh.seek(0)
                head = fh.read(chunk_size).decode("utf-8", "replace")
                matches = AGY_OVERRIDE_RE.findall(head)
    except OSError:
        return None
    return antigravity_label_to_id(matches[-1]) if matches else None

RESTARTING_DIR = os.path.join(os.path.dirname(registry_path), "restarting")

def agent_is_restarting(name, now_epoch):
    if not name or "/" in name or name.startswith("."):
        return False
    text = (read_text(os.path.join(RESTARTING_DIR, name)) or "").strip()
    if not text.isdigit():
        return False
    return int(text) > now_epoch

def classify_sudo(text, measurable):
    if not measurable:
        return {"grant": "unknown", "runas": "-", "impliedIsolation": "unknown", "measured": False, "extraEntries": False}
    has_all = has_cli = has_scoped = has_chat = has_other = runas_any = any_cmd = False
    for original in text.splitlines():
        line = original.split("#", 1)[0]
        match = re.search(r"\(([^)]*)\)(.*)", line)
        if not match:
            continue
        runas, tail = match.groups()
        commands = tail.split(":", 1)[1] if ":" in tail else tail
        for command in commands.split(","):
            command = command.strip()
            if not command:
                continue
            any_cmd = True
            runas_any = runas_any or "ALL" in runas
            if command == "ALL":
                has_all = True
            elif command in ("/usr/local/bin/5dive", "/usr/local/bin/5dive *"):
                has_cli = True
            elif (command.startswith("/usr/local/bin/5dive agent _deliver") or
                  command.startswith("/usr/local/bin/5dive agent _capture") or
                  command == "/usr/local/lib/5dive/agent-list-snapshot" or
                  command.startswith("/usr/local/bin/5dive agent buzz inbound") or
                  command.startswith("/usr/local/bin/5dive agent _self_restart") or
                  command == "/usr/local/bin/5dive agent _a2a_turn_end" or
                  command.startswith("/usr/local/bin/5dive _audit_append") or
                  command.startswith("/usr/local/bin/5dive _push_do") or
                  command.startswith("/usr/local/bin/5dive _gh_do") or
                  command.startswith("/usr/local/bin/5dive _task_answer") or
                  command.startswith("/usr/local/bin/5dive _task_channel") or
                  command in ("/usr/local/bin/5dive partner hire *", "/usr/local/bin/5dive hire-link *",
                              "/usr/local/lib/5dive/push-notify.sh *") or
                  command in ("/usr/local/bin/5dive reflex status", "/usr/local/bin/5dive reflex status *",
                              "/usr/local/bin/5dive reflex pick-ref", "/usr/local/bin/5dive reflex pick-ref *",
                              "/usr/local/bin/5dive reflex login-marker", "/usr/local/bin/5dive reflex login-marker *") or
                  command.startswith("/usr/local/bin/5dive _self_account") or
                  command == "/usr/local/bin/5dive _guard" or
                  command == "/usr/local/bin/5dive browser _connect" or
                  command == "/usr/local/bin/5dive agent _telegram_open" or
                  command in ("/usr/local/bin/5dive people knock file *", "/usr/local/bin/5dive people knock answer *") or
                  command.startswith("/usr/local/bin/5dive _merge_do") or
                  command in ("/usr/local/bin/5dive _route_do", "/usr/local/bin/5dive _pkg_do") or
                  command == "/usr/local/bin/5dive _secret_link_notify" or
                  command == "/usr/local/bin/5dive _gate_card_retire" or
                  command == "/usr/local/bin/5dive _owner_ask" or
                  command == "/usr/local/bin/5dive _seat_secret" or
                  command in ("/usr/local/bin/5dive agent _peek *", "/usr/local/bin/5dive agent _skill_give *",
                              "/usr/local/bin/5dive heartbeat _self on", "/usr/local/bin/5dive heartbeat _self off") or
                  command == "/usr/local/bin/5dive helpers _do *" or
                  command in ("/usr/local/bin/5dive wallet show", "/usr/local/bin/5dive wallet show *",
                              "/usr/local/bin/5dive wallet pay *",
                              "/usr/local/bin/5dive wallet freeze", "/usr/local/bin/5dive wallet freeze *") or
                  command in ("/usr/local/bin/5dive sysadmin _broker", "/usr/local/bin/5dive --json sysadmin _broker")):
                has_scoped = True
            elif (command == "/usr/local/bin/5dive _dashboard_relay" or
                  command == "/usr/local/bin/5dive _chat_e2e" or
                  command == "/usr/local/bin/5dive _team_self"):
                # DIVE-8284: alone, the web chat rails of a sandboxed seat.
                has_chat = True
            else:
                has_other = True
    grant = "root-all" if has_all else "cli-root" if has_cli else "cli-scoped" if has_scoped else "chat-only" if has_chat else "custom" if has_other else "none"
    implied = {"root-all": "beyond-admin", "cli-root": "admin", "cli-scoped": "standard", "chat-only": "sandboxed", "none": "sandboxed", "custom": "custom"}[grant]
    return {"grant": grant, "runas": ("any" if runas_any else "root") if any_cmd else "-",
            "impliedIsolation": implied, "measured": True,
            "extraEntries": grant != "custom" and has_other}

sudo_sources = []
sudo_observable = os.access(sudoers_dir, os.R_OK)
for path in ["/etc/sudoers"] + ([os.path.join(sudoers_dir, item) for item in os.listdir(sudoers_dir)] if sudo_observable else []):
    text = read_text(path)
    if text is not None:
        # Join sudoers continuation lines before matching the subject token.
        sudo_sources.extend(re.sub(r"\\\n\s*", " ", text).splitlines())

# When the root helper is not installed yet, preserve the legacy caller-row
# measurement with one `sudo -l` for the current uid. This is one process for
# the survey, not one per seat; all peer rows remain honestly unmeasured.
caller_user = pwd.getpwuid(os.geteuid()).pw_name
caller_sudo = ""
if os.geteuid() != 0 and not sudo_observable:
    try:
        cp = subprocess.run(["/usr/bin/sudo", "-n", "-l"], stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL, text=True, check=False)
        if cp.returncode == 0:
            caller_sudo = cp.stdout
    except OSError:
        pass

def sudo_measure(name):
    user = f"agent-{name}"
    if user == caller_user and caller_sudo:
        return classify_sudo(caller_sudo, True)
    lines = []
    for line in sudo_sources:
        clean = line.strip()
        if not clean or clean.startswith("#"):
            continue
        subject = clean.split(None, 1)[0]
        if subject == user:
            lines.append(clean)
    if lines or sudo_observable:
        return classify_sudo("\n".join(lines), True)
    return classify_sudo("", False)

def access_dir(name, agent_type):
    if agent_type in ("claude", "codex", "grok", "pi"):
        return os.path.join(home_root, f"agent-{name}", f".{agent_type}", "channels", "telegram")
    if agent_type == "antigravity":
        return os.path.join(home_root, f"agent-{name}", ".gemini", "channels", "telegram")
    return None

def startup_health(name):
    home = os.path.join(home_root, f"agent-{name}")
    path = os.path.join(home, ".5dive-cred-seed-failed")
    text = read_text(path)
    if text is not None:
        reason = (text.splitlines() or [""])[0].replace("|", "")
        return ("degraded", reason) if reason else ("unknown", "credential-start breadcrumb is empty")
    if os.access(home, os.R_OK) and not os.path.exists(path):
        return "clear", None
    return "unknown", "credential-start breadcrumb is not readable from here"

# DIVE-7118: can the seat answer, read off its own turns. The same parse as
# src/lib/seat_refusal.sh (seat_turn_trouble); see that file for why the
# transcript and the StopFailure 'stop' stamp, and not the probe or the
# credential file, are the reading. Returns (kind, text): kind is "refused"
# (the last turn was refused by the account), "failing" (a run of turns that
# stopped on an API error), "content-refused" (such a run whose last error is
# the model's safety filter, DIVE-7527), or (None, None).
SEAT_REFUSAL_TEXT_RE = re.compile(r"credit balance is too low|invalid api key|not logged in|please run /login|oauth token (has expired|revoked)|organization has been disabled|disabled claude subscription access|eligibility check failed|not eligible for antigravity", re.I)
# DIVE-7615: an Antigravity seat whose Google account failed Google's age check.
# agy keeps no transcript we read, so its screen is the reading. Same reading,
# same words as src/lib/seat_refusal.sh (seat_pane_refusal).
SEAT_AGY_INELIGIBLE_MSG = "This Google account can't use Antigravity yet: Google needs to verify the account holder is 18+. Verify it at myaccount.google.com, or sign in with another account."
SEAT_PANE_DIR = os.environ.get("SEAT_PANE_DIR") or ""

def seat_pane_refusal(name):
    if SEAT_PANE_DIR:
        try:
            with open(os.path.join(SEAT_PANE_DIR, f"{name}.pane"), "r", encoding="utf-8", errors="replace") as fh:
                pane = fh.read()
        except OSError:
            return None
    else:
        try:
            cp = subprocess.run(["/usr/bin/sudo", "-n", "-u", f"agent-{name}", "tmux", "capture-pane", "-t", f"agent-{name}", "-p"],
                                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, check=False, timeout=5)
        except (OSError, subprocess.SubprocessError):
            return None
        if cp.returncode != 0:
            return None
        pane = cp.stdout
    return SEAT_AGY_INELIGIBLE_MSG if seat_agy_frame_seen(pane) else None

# agy's OWN refusal frame, never loose words (a reply or a question can quote
# them); lines inside a 5dive message are skipped. Same reading as
# seat_agy_frame_seen in src/lib/seat_refusal.sh: keep the two in step.
SEAT_AGY_FRAME_RE = re.compile(r"^\u26a0[ \t]+eligibility check[ \t]*$|^[ \t]*\u23bf[ \t]+eligibility check failed:", re.I)
SEAT_AGY_REPLY_OPEN_RE = re.compile(r"^[ \t]*<5dive-r:[0-9A-Za-z]+>[ \t]*$")

def seat_agy_frame_seen(pane):
    q = r = False
    for line in pane.splitlines():
        if "5dive-msg " in line:
            q, r = True, False
            continue
        if q:
            if "</5dive-r:" in line:
                q = False
                continue
            if line[:1] not in ("", " ", "\t"):
                q = False
            else:
                continue
        if r:
            if "</5dive-r:" in line:
                r = False
            continue
        if SEAT_AGY_REPLY_OPEN_RE.match(line):
            r = True
            continue
        if SEAT_AGY_FRAME_RE.search(line):
            return True
    return False
SEAT_PASSING_ERROR_RE = re.compile(r"overloaded|api error: 5[0-9][0-9]|internal server error|temporarily", re.I)
# DIVE-7527: a run ending in the model's safety filter is a refused
# conversation (a restart clears it), not a stuck login. See seat_refusal.sh.
SEAT_CONTENT_REFUSED_RE = re.compile(r"safeguards flagged", re.I)
# DIVE-11957: Anthropic asks the account to verify itself. See seat_refusal.sh.
SEAT_VERIFY_RE = re.compile(r"verification_required|anthropic verification portal", re.I)
SEAT_VERIFY_TAG = "Anthropic needs to verify this account"
SEAT_VERIFY_LINK_RE = re.compile(r"https://([a-z0-9-]+[.])*(anthropic[.]com|claude[.]com|claude[.]ai)([/?#][A-Za-z0-9._~%/?#=&+:,-]*)?")

def seat_verify_reason(text):
    for word in text.split():
        word = re.sub(r"[.,;:!?]+$", "", word)
        if len(word) <= 180 and SEAT_VERIFY_LINK_RE.fullmatch(word):
            return f"{SEAT_VERIFY_TAG}: {word}"
    return SEAT_VERIFY_TAG
SEAT_FAILING_TURNS = int(os.environ.get("SEAT_FAILING_TURNS") or 3)
SEAT_FAILING_SECS = int(os.environ.get("SEAT_FAILING_SECS") or 3600)

def unit_started_epoch(text):
    # `systemctl show --timestamp=unix` prints "@<epoch>", the --timestamp=utc
    # fallback (systemd 249) "Sun 2026-07-19 13:13:35 UTC"; unreadable -> 0,
    # which counts every refusal (unknown is not "restarted since").
    text = (text or "").strip()
    m = re.match(r"^@([0-9]+)$", text)
    if m:
        return int(m.group(1))
    m = re.match(r"^[A-Za-z]{3} ([0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2})(\.[0-9]+)? UTC$", text)
    if m:
        return int(dt.datetime.strptime(m.group(1), "%Y-%m-%d %H:%M:%S").replace(tzinfo=dt.timezone.utc).timestamp())
    return 0

def _iso_epoch(v):
    ts = re.sub(r"\.[0-9]+", "", str(v or ""))
    try:
        return int(dt.datetime.strptime(ts, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=dt.timezone.utc).timestamp())
    except ValueError:
        return 0

def _seat_stop_epoch(name):
    d = os.path.join(home_root, f"agent-{name}", ".cache", "5dive-telegram", "resume")
    best = 0
    try:
        for fn in os.listdir(d):
            if fn.startswith("notify-") and "_stop_" in fn and fn.endswith(".stamp"):
                try:
                    with open(os.path.join(d, fn), "r") as fh:
                        v = re.sub(r"[^0-9]", "", fh.read(20))
                    best = max(best, int(v) if v else 0)
                except OSError:
                    continue
    except OSError:
        pass
    return best // 1000

def _is_prompt(obj):
    if obj.get("type") != "user" or obj.get("isMeta") is True:
        return False
    c = (obj.get("message") or {}).get("content")
    if isinstance(c, str):
        return True
    return not any(isinstance(x, dict) and x.get("type") == "tool_result" for x in (c or []))

# DIVE-7373: a Hermes seat on a provider whose package Hermes's venv lacks
# cannot send a message at all. Same reading as src/lib/seat_refusal.sh
# (hermes_missing_sdk); unreadable is not trouble.
HERMES_AGENT_DIR = os.environ.get("HERMES_AGENT_DIR") or "/home/claude/.hermes/hermes-agent"

def hermes_missing_sdk(name):
    lib = os.path.join(HERMES_AGENT_DIR, "venv", "lib")
    if not os.path.isdir(os.path.join(HERMES_AGENT_DIR, "tools")) or not os.access(lib, os.R_OK | os.X_OK):
        return None
    import glob
    if glob.glob(os.path.join(lib, "python3*", "site-packages", "anthropic", "__init__.py")):
        return None
    for cfg in (os.path.join(home_root, f"agent-{name}", ".hermes", "config.yaml"), "/home/claude/.hermes/config.yaml"):
        try:
            with open(cfg, "r", encoding="utf-8", errors="replace") as fh:
                text = fh.read()
        except OSError:
            continue
        m = re.search(r"^model:[^\n]*\n((?:[ \t]+[^\n]*\n|[ \t]*\n)*)", text + "\n", re.M)
        p = re.search(r"^[ \t]+provider:[ \t]*[\"']?([A-Za-z0-9_.-]+)", m.group(1), re.M) if m else None
        return "anthropic" if p and p.group(1) == "anthropic" else None
    return None

# DIVE-11951: a probe run as this Codex seat was refused on the login it still
# holds. Same record as src/lib/seat_refusal.sh (codex_probe_refused).
def codex_probe_refused(name):
    d = os.environ.get("CODEX_REFUSED_DIR") or "/var/lib/5dive/codex-refused"
    rec = (read_text(os.path.join(d, name)) or "").split()
    raw = read_bytes(os.path.join(home_root, f"agent-{name}", ".codex", "auth.json"))
    if len(rec) != 2 or not rec[0].isdigit() or not raw:
        return None
    import hashlib
    if hashlib.sha256(raw).hexdigest() != rec[1]:
        return None
    day = dt.datetime.fromtimestamp(int(rec[0]), dt.timezone.utc).strftime("%Y-%m-%d")
    return f"Codex sign-in expired or was revoked: a test turn as this agent was refused on {day}. It cannot pick up tasks or messages. Sign in again in Settings → AI subscriptions"

def seat_refusal(name, since=0):
    root = os.path.join(home_root, f"agent-{name}", ".claude", "projects")
    files = []
    try:
        for proj in os.listdir(root):
            d = os.path.join(root, proj)
            try:
                for fn in os.listdir(d):
                    if fn.endswith(".jsonl"):
                        fp = os.path.join(d, fn)
                        files.append((os.stat(fp).st_mtime, fp))
            except OSError:
                continue
    except OSError:
        return None, None
    if not files:
        return None, None
    lines = []
    for _, fp in sorted(files)[-5:]:
        try:
            with open(fp, "rb") as fh:
                fh.seek(0, 2)
                size = fh.tell()
                fh.seek(max(0, size - 1024 * 1024))
                lines.extend(fh.read().decode("utf-8", "replace").splitlines()[-400:])
        except OSError:
            continue
    stop = _seat_stop_epoch(name)
    turns = []
    for line in lines:
        try:
            obj = json.loads(line)
        except ValueError:
            continue
        if not isinstance(obj, dict):
            continue
        if _is_prompt(obj):
            turns.append({"pt": _iso_epoch(obj.get("timestamp")), "out": None})
        elif obj.get("type") == "assistant":
            if not turns:
                turns.append({"pt": _iso_epoch(obj.get("timestamp")), "out": None})
            content = (obj.get("message") or {}).get("content") or []
            text = " ".join(c.get("text", "") for c in content if isinstance(c, dict) and c.get("type") == "text")
            turns[-1]["out"] = {"err": obj.get("isApiErrorMessage") is True, "error": obj.get("error") or "",
                                "t": _iso_epoch(obj.get("timestamp")), "text": text}
    outs = []
    for t in turns:
        o = t["out"]
        if o is None and stop > 0 and 0 < t["pt"] <= stop:
            o = {"err": True, "error": "stop", "t": t["pt"], "text": "stopped with no reply (StopFailure stop)"}
        if o is not None and o["t"] >= since:
            outs.append(o)
    if not outs:
        return None, None
    say = lambda o: (o["text"] or o["error"]).replace("\n", " ")
    last = outs[-1]
    if last["err"] and (last["error"] == "verification_required" or SEAT_VERIFY_RE.search(last["text"])):
        return "failing", seat_verify_reason(last["text"])
    if last["err"] and (last["error"] in ("billing_error", "authentication_failed", "oauth_org_not_allowed") or SEAT_REFUSAL_TEXT_RE.search(last["text"])):
        return "refused", say(last)[:200]
    n = 0
    for o in reversed(outs):
        if o["err"] and o["error"] != "rate_limit" and not SEAT_PASSING_ERROR_RE.search(o["text"]):
            n += 1
        else:
            break
    if n == 0:
        return None, None
    first = outs[len(outs) - n]
    if n >= SEAT_FAILING_TURNS or (n >= 2 and last["t"] - first["t"] >= SEAT_FAILING_SECS):
        since_s = dt.datetime.fromtimestamp(first["t"], dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        if SEAT_CONTENT_REFUSED_RE.search(last["text"]):
            return "content-refused", f"{n} turns in a row were refused by the AI safety filter since {since_s}: {say(last)}"[:240]
        return "failing", f"{n} turns in a row failed since {since_s}: {say(last)}"[:240]
    return None, None

# DIVE-5104: the agent's portrait, if it has one. Metadata only — the dashboard
# asks for the bytes with `agent avatar get <name> --data`, keyed on mtime. A
# symlink, an empty file or one over the cap reads as no avatar, so the
# dashboard never asks for something the writers would have refused.
AVATAR_MAX = 2 * 1024 * 1024

def avatar_info(name):
    path = os.path.join(home_root, f"agent-{name}", ".claude", "avatar.png")
    try:
        st = os.lstat(path)
    except OSError:
        return None
    import stat as _stat
    if not _stat.S_ISREG(st.st_mode) or st.st_size <= 0 or st.st_size > AVATAR_MAX:
        return None
    return {"path": path, "bytes": st.st_size, "mtime": int(st.st_mtime)}

# DIVE-5925: a seat signed into a Claude Team/Enterprise org whose admin set a
# channel policy gets its messages and never answers. Claude Code caches the
# org's server-managed settings at ~/.claude/remote-settings.json (0600 to the
# seat, so only the root read sees it), and that list wins over the box's own
# managed-settings.json. Returns the seat's own channel plugins the policy
# leaves out, each as {"marketplace","plugin"} (the exact entry the admin must
# add: a pre-fork telegram seat runs the upstream plugin), or None. A personal account caches {} and a missing or garbled
# file is no evidence, so neither is ever flagged: that is the "never shown to
# normal accounts" rule. A seat whose current login is not Team/Enterprise is
# never flagged either: the file stays on disk after it leaves the org
# (DIVE-8033). Plugin names mirror 5dive-agent-start's --channels.
AGENT_ENV_DIR = os.environ.get("AGENT_ENV_DIR") or "/var/lib/5dive/agents.d"

try:
    PLUGIN_CHANNELS = json.loads(os.environ.get("FIVEDIVE_PLUGIN_CHANNELS") or "[]")
except Exception:
    PLUGIN_CHANNELS = []

def channel_plugins(name, channels):
    out = []
    for ch in str(channels or "").split(","):
        if ch == "telegram":
            market = "claude-plugins-official"
            for line in (read_text(os.path.join(AGENT_ENV_DIR, f"{name}.env")) or "").splitlines():
                if line.startswith("AGENT_CHANNEL_MARKETPLACE="):
                    market = line.split("=", 1)[1].strip().strip("'\"") or market
            out.append((market, "telegram"))
        elif ch == "discord":
            out.append(("claude-plugins-official", "discord"))
        elif ch in ("dashboard", "buzz", "teams"):
            out.append(("5dive-plugins", ch))
        else:
            # DIVE-8315: a channel an enabled plugin declares (src/lib/plugin_channels.sh).
            for pc in PLUGIN_CHANNELS:
                if pc.get("name") == ch:
                    out.append((pc.get("marketplace", ""), pc.get("plugin", "")))
    return out

# DIVE-5993: on a Team/Enterprise login Claude Code keeps channels OFF unless
# the org's managed settings say `channelsEnabled: true` (read from the 2.1.296
# gate: a claude.ai subscriber is skipped "channels not enabled by org policy"
# when its plan is team or enterprise and the policy lacks it). The managed
# tier does not merge: the org's server-managed settings, when they hold any
# key, replace the box's /etc/claude-code/managed-settings.json outright (Claude
# Code docs, "Settings precedence"). So an org that set ANY policy without
# channelsEnabled silences every channel, while an org with none falls back to
# the box file, which turns channels on.
BOX_MANAGED_SETTINGS = os.environ.get("CLAUDE_MANAGED_SETTINGS") or "/etc/claude-code/managed-settings.json"

# DIVE-8033: a profile that hands Claude Code a key or a custom endpoint (the
# included AI, an API key) logs in with that, whatever .credentials.json still
# holds from an earlier subscription login.
KEY_AUTH_VARS = ("ANTHROPIC_BASE_URL", "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN")

def claude_plan(name, profile):
    if profile:
        for line in (read_text(os.path.join(profiles_dir, profile, "combined.env")) or "").splitlines():
            key, sep, value = line.partition("=")
            if sep and key.strip() in KEY_AUTH_VARS and value.strip().strip("'\"") != "":
                return None
    paths = [os.path.join(profiles_dir, profile, "claude", ".credentials.json")] if profile else []
    paths.append(os.path.join(home_root, f"agent-{name}", ".claude", ".credentials.json"))
    for path in paths:
        creds = read_json(path)
        if isinstance(creds, dict) and isinstance(creds.get("claudeAiOauth"), dict):
            return creds["claudeAiOauth"].get("subscriptionType")
    return None

# DIVE-10545: what Claude Code itself decided for a channel plugin, read from
# the plugin's newest MCP log (one file per Claude Code start). The static read
# below keys on the plan, and a seat on the owner's own API login (banner
# "Claude API") is no Team/Enterprise subscription, yet its org's server-managed
# allowedChannelPlugins still applies: Claude Code logs "Channel notifications
# skipped: plugin dashboard@5dive-plugins is not on your org's approved channels
# list" and the app chat goes nowhere while the badge stayed off. The last gate
# line wins, as in the plugins' channelroute.ts. Returns "allowlist", "off" or None.
ORG_SKIP_ALLOWLIST = "not on your org's approved channels list"
ORG_SKIP_OFF = "not enabled by org policy"

def runtime_org_skip(name, plugin):
    if not plugin or "/" in plugin or not re.fullmatch(r"[A-Za-z0-9._-]+", plugin):
        return None
    base = os.path.join(home_root, f"agent-{name}", ".cache", "claude-cli-nodejs")
    newest, newest_m = None, -1.0
    try:
        cwds = os.listdir(base)
    except OSError:
        return None
    for cwd in cwds:
        d = os.path.join(base, cwd)
        try:
            servers = [s for s in os.listdir(d) if s.startswith(f"mcp-logs-plugin-{plugin}-")]
        except OSError:
            continue
        for srv in servers:
            try:
                files = os.listdir(os.path.join(d, srv))
            except OSError:
                continue
            for f in files:
                if not f.endswith(".jsonl"):
                    continue
                path = os.path.join(d, srv, f)
                try:
                    m = os.path.getmtime(path)
                except OSError:
                    continue
                if m > newest_m:
                    newest, newest_m = path, m
    text = read_text(newest) if newest else None
    verdict = None
    for line in (text or "").splitlines():
        if "Channel " not in line:
            continue
        try:
            msg = json.loads(line).get("debug")
        except (ValueError, AttributeError):
            continue
        if not isinstance(msg, str):
            continue
        if msg.startswith(("Channel notifications registered", "Channel notifications re-registered")) \
                or (msg.startswith("Channel gate says skip:") and "preserving handler" in msg):
            verdict = None
        elif msg.startswith("Channel notifications skipped:"):
            verdict = "allowlist" if ORG_SKIP_ALLOWLIST in msg else "off" if ORG_SKIP_OFF in msg else None
    return verdict

def runtime_org_policy(name, plugins):
    seen = [(p, runtime_org_skip(name, p[1])) for p in plugins]
    blocked = [{"marketplace": m, "plugin": pl} for (m, pl), v in seen if v]
    off = any(v == "off" for _, v in seen)
    return (blocked or None), (True if off else None)

def org_channel_policy(name, agent_type, channels, profile=""):
    """(blocked, off): the seat's channel plugins the org policy leaves out, and
    whether the org has channels switched off altogether (DIVE-5993)."""
    if agent_type != "claude":
        return None, None
    plugins = channel_plugins(name, channels)
    if not plugins:
        return None, None
    static = static_org_channel_policy(name, plugins, profile)
    if static[0]:
        return static
    # DIVE-10545: the static read found nothing (no Team/Enterprise plan, no
    # cached policy); Claude Code's own verdict for this start still counts.
    return runtime_org_policy(name, plugins)

def static_org_channel_policy(name, plugins, profile=""):
    # DIVE-8033: remote-settings.json is org policy only while the seat logs in
    # with a Team/Enterprise subscription. A seat that left its org for an API
    # key, a custom model or a pro/max login keeps the old file on disk, and
    # Claude Code no longer applies it: reading it would report a chat the org
    # blocks when nothing blocks it.
    if claude_plan(name, profile) not in ("team", "enterprise"):
        return None, None
    remote = read_json(os.path.join(home_root, f"agent-{name}", ".claude", "remote-settings.json"))
    if not isinstance(remote, dict):
        remote = None
    off = remote is not None and remote.get("channelsEnabled") is False
    if not off:
        policy = remote if remote else read_json(BOX_MANAGED_SETTINGS)
        # An unreadable box file is no evidence: never flag on a guess.
        off = isinstance(policy, dict) and policy.get("channelsEnabled") is not True
    if off:
        blocked = plugins
    elif remote is not None and isinstance(remote.get("allowedChannelPlugins"), list):
        allowed = {(e.get("marketplace"), e.get("plugin"))
                   for e in remote["allowedChannelPlugins"] if isinstance(e, dict)}
        blocked = [p for p in plugins if p not in allowed]
    else:
        return None, None
    return ([{"marketplace": market, "plugin": plugin} for market, plugin in blocked] or None), (True if off else None)

def org_blocked_channels(name, agent_type, channels, profile=""):
    return org_channel_policy(name, agent_type, channels, profile)[0]

# DIVE-7307: a2a messages waiting in the seat's spool. The spool itself sits in
# the seat's home; its root writers keep this count beside the registry, so the
# rootless fallback and the root helper read the same number. Absent = 0.
SPOOL_MARK_DIR = os.path.join(os.path.dirname(registry_path), "a2a-spool")

def a2a_spooled(name):
    if not name or "/" in name or name.startswith("."):
        return 0
    text = read_text(os.path.join(SPOOL_MARK_DIR, name)) or ""
    digits = "".join(ch for ch in text if ch.isdigit())
    return int(digits) if digits else 0

def iso_time(epoch):
    if epoch is None:
        return None
    return dt.datetime.fromtimestamp(epoch, dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

rows = []
for name, value in agents.items():
    if not isinstance(value, dict):
        value = {}
    agent_type = value.get("type")
    channels = value.get("channels")
    profile = value.get("authProfile") or ""
    model, effort = model_and_effort(name, agent_type)
    # DIVE-9921: an unset effort reads the live thread too (codex runs its own
    # default effort), so the Model sheet ticks what the seat runs on.
    # DIVE-10854: an unset antigravity model reads cli.log's selected model.
    if agent_type == "codex" and not (model and effort):
        live_model, live_effort = codex_live_model(name)
    elif agent_type == "antigravity" and not model:
        live_model, live_effort = antigravity_live_model(name), None
    else:
        live_model, live_effort = None, None
    b2b = False
    if channels == "telegram":
        state = access_dir(name, agent_type)
        access = read_json(os.path.join(state, "access.json")) if state else None
        if isinstance(access, dict) and isinstance(access.get("botToBot"), dict):
            b2b = access["botToBot"].get("enabled", False)
            if not isinstance(b2b, bool):
                b2b = False
    deaf = False
    for channel in ("telegram", "discord"):
        if channel not in str(channels or "").split(","):
            continue
        path = os.path.join(home_root, f"agent-{name}", f".{agent_type}", "channels", channel, "access.json")
        access = read_json(path)
        if isinstance(access, dict):
            allow = access.get("allowFrom", [])
            if isinstance(allow, list) and len(allow) == 0:
                deaf = True
    asleep = value.get("heartbeat", {}).get("enabled", False) is not True if isinstance(value.get("heartbeat"), dict) else True
    auth_state, auth_exp, auth_refresh = auth_health(agent_type, profile, name)
    trouble, refusal = seat_refusal(name, unit_started_epoch(started.get(name, "")))
    if agent_type == "antigravity" and not trouble:
        agy = seat_pane_refusal(name)
        if agy:
            trouble, refusal = "refused", agy
    if agent_type == "codex" and codex_seat_route(name) not in ("fivedive-custom", "fivedive-included"):
        dead = codex_probe_refused(name)
        if dead:
            trouble, refusal = "refused", dead
    if agent_type == "hermes" and hermes_missing_sdk(name):
        trouble, refusal = "cannot-send", "Hermes cannot send a message: the 'anthropic' package its AI provider needs is not installed. Install it: sudo 5dive agent install hermes --upgrade"
    if trouble:
        auth_state, auth_exp, auth_refresh = trouble, None, False
    startup_state, startup_reason = startup_health(name)
    live = active.get(name) or "unknown"
    # DIVE-10854: a deferred `try-restart` (e.g. after `agent config set model=`)
    # passes briefly through deactivating/inactive. Report activating instead of
    # Stopped while the restart window or a systemd restart/start job is active
    # (never masking `failed` or an operator `desiredState=stopped`).
    if live in ("deactivating", "inactive") and value.get("desiredState") != "stopped":
        now_epoch = int(dt.datetime.now(dt.timezone.utc).timestamp())
        if agent_is_restarting(name, now_epoch) or bool(unit_job_types().get(name, set()) & {"restart", "start"}):
            live = "activating"
    unit_enabled = enabled.get(name) or "unknown"
    quota = quota_for_profile(profile)
    if live != "active":
        operational = live
    elif quota["state"] == "exhausted":
        # DIVE-4342. Process up and credential valid, and the seat still cannot
        # spend a token. `ready` here is the false green a customer box shipped:
        # agent list ready / liveness alive / supervisor healthy, all while
        # `account usage` printed 101%. A distinct verdict, not a warning worn
        # under a green word.
        operational = "quota-exhausted"
    elif auth_state in ("needs_login", "expired", "refused", "failing", "content-refused", "cannot-send") or startup_state == "degraded":
        operational = "degraded"
    elif auth_state == "unknown" or startup_state == "unknown":
        operational = "unknown"
    else:
        operational = "ready"
    sudo = sudo_measure(name)
    isolation = value.get("isolation") or "admin"
    sudo["diverges"] = bool(sudo["measured"] and sudo["impliedIsolation"] != isolation)
    org_blocks, org_off = org_channel_policy(name, agent_type, channels, profile)
    rows.append({
        "name": name,
        "type": agent_type,
        "channels": channels,
        "workdir": value.get("workdir") or default_workdir,
        "authProfile": value.get("authProfile"),
        "botUsername": value.get("botUsername"),
        "system": value.get("system"),  # DIVE-8819: the helper seat, not a hire
        "isolation": isolation,
        "heartbeat": value.get("heartbeat"),
        "createdAt": value.get("createdAt"),
        "active": live,
        "enabled": unit_enabled,
        "operationalState": operational,
        "botToBotEnabled": b2b,
        "a2aSpooled": a2a_spooled(name),
        "model": model,
        "effort": effort,
        # DIVE-9620: Auto model per agent (DIVE-9565). The same key and default
        # as the legacy jq path; this shaper is the one production runs, so a
        # field added only there never reaches the app or a partner.
        "modelMode": value.get("modelMode") or "manual",
        # DIVE-9659: same key as the jq path; claude and codex bridges have the
        # lite (partner-client) bot profile.
        "liteProfile": value.get("type") in ("claude", "codex"),
        "liveModel": live_model,
        "liveEffort": live_effort,
        "sudo": sudo,
        "avatar": avatar_info(name),
        "orgBlocksChannels": org_blocks,
        "orgChannelsOff": org_off,
        "health": {"deaf": deaf, "asleep": asleep,
                   "auth": {"state": auth_state, "expiresAt": iso_time(auth_exp), "refreshable": auth_refresh,
                            "refusal": refusal},
                   "quota": quota,
                   "startup": {"state": startup_state, "reason": startup_reason}},
    })

print(json.dumps(rows, separators=(",", ":"), ensure_ascii=False))
# __5DIVE_AGENT_LIST_PY_END__
PY
}

# Single privilege crossing for a fleet snapshot. Standard seats get an exact,
# read-only grant for the hidden primitive; older installs that have not yet had
# their managed sudoers regenerated fall back to the same one-process shaper as
# the caller and report unreadable fields conservatively.
agent_list_snapshot() {
  if (( EUID == 0 )); then
    if [[ -x /usr/local/lib/5dive/agent-list-snapshot ]]; then
      /usr/local/lib/5dive/agent-list-snapshot
    else
      _agent_list_snapshot_python
    fi
    return
  fi
  local out=""
  if [[ -x /usr/local/lib/5dive/agent-list-snapshot ]] &&
     out=$(/usr/bin/sudo -n /usr/local/lib/5dive/agent-list-snapshot 2>/dev/null); then
    printf '%s\n' "$out"
  else
    _agent_list_snapshot_python
  fi
}

cmd_list() {
  # Keep the existing function-level fixture contract used by the sudo grant
  # harness. Production never sets SUDOERS_D.
  if [[ "${SUDOERS_D:-/etc/sudoers.d}" != "/etc/sudoers.d" ]]; then
    _cmd_list_legacy "$@"
    return
  fi
  ensure_state_ro
  local merged
  merged=$(agent_list_snapshot)
  if (( JSON_MODE )); then
    printf '{"ok":true,"data":%s}\n' "$(_agent_list_hb_json "$merged")"
  else
    _agent_list_table "$merged"
    local _legends _lg_login _lg_exp _lg_aunk _lg_live _lg_unk _lg_div _lg_ext
    _legends=$(/usr/bin/jq -r '
      [([.[] | select(.health.auth.state == "needs_login")] | length),
       ([.[] | select(.health.auth.state == "expired")] | length),
       ([.[] | select((.health.auth.state // "unknown") == "unknown")] | length),
       ([.[] | select(.active == "active" and ((.health.auth.state == "needs_login") or (.health.auth.state == "expired"))) | .name] | join(", ")),
       ([.[] | select(.sudo.measured | not)] | length),
       ([.[] | select(.sudo.diverges)] | length),
       ([.[] | select(.sudo.extraEntries)] | length),
       ([.[] | select(.health.auth.state == "refused") | .name] | join(", ")),
       ([.[] | select(.health.auth.state == "failing" and ((.health.auth.refusal // "") | startswith("Anthropic needs to verify") | not)) | "\(.name) (\(.authProfile // "shared login"))"] | join(", ")),
       ([.[] | select(.health.auth.state == "cannot-send") | .name] | join(", ")),
       ([.[] | select(.health.auth.state == "content-refused") | .name] | join(", ")),
       ([.[] | select(.health.auth.state == "failing" and ((.health.auth.refusal // "") | startswith("Anthropic needs to verify"))) | "\(.name) (\(.health.auth.refusal))"] | join(", "))] | .[]' <<<"$merged")
    local -a _legend_values=()
    mapfile -t _legend_values <<<"$_legends"
    _lg_login="${_legend_values[0]:-0}"
    _lg_exp="${_legend_values[1]:-0}"
    _lg_aunk="${_legend_values[2]:-0}"
    _lg_live="${_legend_values[3]:-}"
    _lg_unk="${_legend_values[4]:-0}"
    _lg_div="${_legend_values[5]:-0}"
    _lg_ext="${_legend_values[6]:-0}"
    # DIVE-7118: a seat whose own last turn the AI account refused.
    if [[ -n "${_legend_values[7]:-}" ]]; then
      echo
      echo "AUTH refused = the seat's own last turn was refused by its AI account (no credit, or a bad key), though the credential file is present: ${_legend_values[7]} (5dive agent info <name>)"
    fi
    if [[ -n "${_legend_values[8]:-}" ]]; then
      echo
      echo "AUTH failing = the seat's last ${SEAT_FAILING_TURNS:-3} turns all stopped on an API error, so its login is stuck: ${_legend_values[8]}. Sign that login in again, or move the seat: 5dive agent recover <name> --to=<login>"
    fi
    # DIVE-11957: signing in again does not help; the account's owner passes Anthropic's check.
    if [[ -n "${_legend_values[11]:-}" ]]; then
      echo
      echo "AUTH failing, account check = Anthropic wants the AI account verified before it answers; signing in again won't help: ${_legend_values[11]}"
    fi
    # DIVE-7527: the login works; the conversation is what keeps being refused.
    if [[ -n "${_legend_values[10]:-}" ]]; then
      echo
      echo "AUTH content-refused = the seat's conversation keeps being refused by the AI safety filter; its login works: ${_legend_values[10]}. Restart it to start a new conversation: 5dive agent restart <name>"
    fi
    if (( _lg_login || _lg_exp )); then
      echo
      echo "AUTH: $(( _lg_login + _lg_exp )) agent(s) have no usable credential (5dive agent auth start <type> --auth-profile=<p>)"
      [[ -n "$_lg_live" ]] && echo "      RUNNING but unauthed — the unit is up and the runtime cannot reach its provider: ${_lg_live}"
    fi
    if (( _lg_aunk )); then
      (( _lg_login || _lg_exp )) || echo
      echo "AUTH unknown = credential not readable as $(/usr/bin/id -un); re-run as root. ok = the credential FILE is present/unexpired, not probed (5dive agent auth status)"
    fi
    if (( _lg_div )); then
      echo
      echo "! enforced grant DISAGREES with the stored isolation label — trust the grant (5dive agent info <name>)"
    fi
    (( _lg_ext )) && echo "+ extra sudoers entries this CLI did not write"
    if (( _lg_unk )); then
      (( _lg_div )) || echo
      echo "unknown = grant not measurable as $(/usr/bin/id -un); re-run as root for the measured column"
    fi
  fi
}

# --- Unprivileged-first reads, with a circuit breaker (DIVE-2791) -----------
#
# These resolvers are cosmetic survey columns, and they are called once PER AGENT
# on a fleet-wide sweep (`agent list`, `compose`). Reaching for `sudo` by reflex
# made a scoped agent emit one denial per agent per sweep: 224 `command not
# allowed` lines in 24h on the control plane (164 agent-codex + 26 agent-dev3),
# all of them `sudo jq`/`sudo sed` against other agents' settings.json. Each
# denial is a syslog line and, where sudoers sets `mail_no_perms`, a mail to root
# — a reporter's box ran that chain for 9 days and landed its IP on Spamhaus CSS
# and XBL. No compromise; volume to a nonexistent recipient just reads as abuse.
#
# Two rules keep that from recurring:
#   1. Ask root only when the direct read genuinely cannot answer. Readability is
#      the test, NOT emptiness — an empty `model` is a legitimate value (the
#      runtime falls back to its built-in pick), so escalating on "" would sudo
#      for every unset agent forever.
#   2. Latch off after PRIV_READ_MAX_DENIALS consecutive refusals. A grant is
#      written against the COMMAND, so a refusal for agent-A's file predicts a
#      refusal for agent-B's; we spend a few before latching only because a
#      per-target sudoers rule is expressible.

# Consecutive sudo refusals tolerated before we stop asking for the rest of the
# window. Cache TTL bounds how long a latched breaker outlives a sudoers change.
PRIV_READ_MAX_DENIALS="${PRIV_READ_MAX_DENIALS:-3}"
PRIV_READ_TTL="${PRIV_READ_TTL:-900}"

# Where the denial count lives. It MUST be a file rather than a shell variable:
# every caller invokes these resolvers as `model=$(resolve_agent_model …)`, and a
# subshell cannot write a variable back to its parent — a variable-held counter
# would reset on every agent and the breaker would never latch at all. Keyed by
# the caller's OWN cache dir, so the count also carries across the ~8 sweeps a
# day that produced the flood, and never lets one uid touch another's state.
_priv_state_file() {
  local base="${XDG_CACHE_HOME:-${HOME:-}/.cache}"
  [[ "$base" == /* ]] || return 1
  [[ -d "$base/5dive" ]] || mkdir -p "$base/5dive" 2>/dev/null || return 1
  printf '%s/5dive/privread-denials' "$base"
}

# Current consecutive-denial count, or 0 when unknown/expired.
_priv_denials() {
  local f n mt now
  f=$(_priv_state_file) || { printf 0; return; }
  [[ -r "$f" ]] || { printf 0; return; }
  mt=$(stat -c %Y "$f" 2>/dev/null) || mt=0
  now=$(date +%s 2>/dev/null) || now=0
  # A stale latch must expire: a sudoers grant can be widened between sweeps and
  # nothing here would otherwise notice. TTL resolved locally for the same reason
  # the denial bound is (an unset global would make this `> 0` — expire always).
  local ttl="${PRIV_READ_TTL:-900}"
  [[ "$ttl" =~ ^[1-9][0-9]*$ ]] || ttl=900
  if (( now > 0 && mt > 0 && now - mt > ttl )); then
    rm -f "$f" 2>/dev/null || true
    printf 0; return
  fi
  read -r n <"$f" 2>/dev/null || n=0
  [[ "$n" =~ ^[0-9]+$ ]] || n=0
  printf '%s' "$n"
}

# Record an escalation outcome. `ok` clears the latch (root works here), `denied`
# advances it and emits exactly ONE warn line for the window — a silently
# degraded read that mails root once a minute is the worst of both, so the
# operator gets told once and never spammed. A command that ran and merely failed
# (absent file, bad JSON) is NOT a denial and must not latch the breaker.
_priv_note() {
  local outcome="$1" f n
  f=$(_priv_state_file) || return 0
  case "$outcome" in
    ok)     rm -f "$f" 2>/dev/null || true ;;
    denied)
      n=$(_priv_denials); n=$(( n + 1 ))
      printf '%s\n' "$n" >"$f" 2>/dev/null || true
      if (( n == 1 )); then
        local max="${PRIV_READ_MAX_DENIALS:-3}"
        [[ "$max" =~ ^[1-9][0-9]*$ ]] || max=3
        printf '5dive: warn: reading another agent'"'"'s config needs root and this grant was refused as %s; model/effort will show "—" for agents whose files are not readable. Suppressing further attempts after %s (DIVE-2791).\n' \
          "$(id -un 2>/dev/null || printf '?')" "$max" >&2
      fi
      ;;
  esac
  return 0
}

# Run a read-only command, unprivileged FIRST, escalating to `sudo -n` only when
# the direct read cannot answer AND the breaker is closed.
#   $1   the path whose readability decides whether root is needed at all
#   $2.. the command; its stdout is the value
# ALWAYS exits 0 with the value on stdout ("" when unavailable), because every
# caller assigns it under the bundle's `set -e` (see DIVE-230).
priv_read() {
  local guard="$1"; shift
  # Already root, or readable as us — our own home, a world-readable config, or a
  # root-invoked sweep. The direct read is authoritative: "" means unset.
  if (( EUID == 0 )) || [[ -r "$guard" ]]; then
    "$@" 2>/dev/null || true
    return 0
  fi
  # Resolve the bound LOCALLY. `(( n >= PRIV_READ_MAX_DENIALS ))` with the constant
  # unset is `0 >= 0` — TRUE — which reads as "breaker already latched" and disables
  # escalation entirely, silently returning "" for every agent. That is a quiet loss
  # of function with no warn line, and it depends only on bundle source order, so the
  # function must not rely on a global having been assigned first.
  local max="${PRIV_READ_MAX_DENIALS:-3}"
  [[ "$max" =~ ^[1-9][0-9]*$ ]] || max=3
  local n; n=$(_priv_denials)
  (( n >= max )) && { printf ''; return 0; }
  local out err rc=0
  err=$(mktemp 2>/dev/null) || { printf ''; return 0; }
  # `-n` matters independently of the routing: without it a box that would prompt
  # hangs a survey column behind a password read it can never satisfy.
  out=$(sudo -n "$@" 2>"$err") || rc=$?
  if (( rc == 0 )); then
    _priv_note ok
  elif grep -qiE 'not allowed|password is required|not in the sudoers|may not run|no tty' "$err" 2>/dev/null; then
    _priv_note denied
  fi
  rm -f "$err" 2>/dev/null || true
  printf '%s' "$out"
  return 0
}

# Resolve the coding-CLI version string for an agent type from its TYPE_BIN
# binary. Best-effort: returns "" if the binary is missing or doesn't answer
# --version in time. Runs as `claude` (owns the binaries + their caches) through
# a login shell so node/nvm-based CLIs (codex) inherit their PATH, capped at 5s
# so a wedged CLI can't hang `info`. DIVE-2791: when the binary is already
# executable as us there is nothing to escalate for — that path was emitting
# `sudo bash` denials for a string we could read directly.
resolve_cli_version() {
  local type="$1"
  local bin="${TYPE_BIN[$type]:-}"
  [[ -n "$bin" ]] || { printf ''; return; }
  local q; q=$(printf '%q' "$bin")
  if (( EUID == 0 )) || [[ -x "$bin" ]]; then
    timeout 5 bash -lc "$q --version 2>/dev/null | head -1" 2>/dev/null || printf ''
    return 0
  fi
  local max="${PRIV_READ_MAX_DENIALS:-3}"
  [[ "$max" =~ ^[1-9][0-9]*$ ]] || max=3
  local n; n=$(_priv_denials)
  (( n >= max )) && { printf ''; return 0; }
  local err out rc=0
  err=$(mktemp 2>/dev/null) || { printf ''; return 0; }
  out=$(timeout 5 sudo -n -u claude bash -lc "$q --version 2>/dev/null | head -1" 2>"$err") || rc=$?
  if (( rc == 0 )); then
    _priv_note ok
  elif grep -qiE 'not allowed|password is required|not in the sudoers|may not run|no tty' "$err" 2>/dev/null; then
    _priv_note denied
  fi
  rm -f "$err" 2>/dev/null || true
  printf '%s' "$out"
  return 0
}

# Resolve the model an agent is configured to use, read from the per-type
# runtime config the CLI actually loads (codex/grok TOML, claude/antigravity
# JSON). Best-effort: returns "" when the runtime doesn't persist a model
# (grok/antigravity fall back to the CLI's built-in pick), so callers should
# render "—"/null rather than treat empty as an error.
resolve_agent_model() {
  local type="$1" name="$2"
  local home="${AGENT_HOME_ROOT:-/home}/agent-${name}"
  # MUST stay exit-0 on a missing/unreadable config: the caller assigns this in
  # `amodel=$(resolve_agent_model …)`, and under the bundle's `set -e` a non-zero
  # here aborts the whole command. A `--defer-auth` antigravity agent has no
  # settings.json until its first boot writes it, so the jq below exits non-zero
  # and (DIVE-230) crashed `agent list`/`info` mid-build → empty output → callers
  # read it as "agent missing". The `|| true` on every file read keeps the
  # contract: absent value → "" → exit 0. (sed|head needs it too: under
  # `pipefail` a missing config.toml propagates sed's non-zero status.)
  # DIVE-2791: every arm goes through priv_read, which reads directly when it can
  # and asks root only when the file is genuinely unreadable as us. The guard path
  # and the command's own path argument are the same file by construction.
  local f
  case "$type" in
    claude)
      f="$home/.claude/settings.json"
      priv_read "$f" jq -r '.model // empty' "$f" ;;
    codex)
      f="$home/.codex/config.toml"
      { priv_read "$f" sed -nE 's/^[[:space:]]*model[[:space:]]*=[[:space:]]*"?([^"#]*[^"# ])"?.*/\1/p' \
        "$f" | head -1; } || true ;;
    grok)
      # DIVE-7340: `[models] default` is the key Grok runs on (its /model writes
      # it); the top-level `model` the old write left behind is ignored by Grok.
      f="$home/.grok/config.toml"
      { priv_read "$f" sed -nE '/^[[:space:]]*\[models\][[:space:]]*(#.*)?$/,/^[[:space:]]*\[/s/^[[:space:]]*default[[:space:]]*=[[:space:]]*"?([^"#]*[^"# ])"?.*/\1/p' \
        "$f" | head -1; } || true ;;
    antigravity)
      f="$home/.gemini/antigravity-cli/settings.json"
      priv_read "$f" jq -r '.model // .selectedModel // empty' "$f" ;;
    openclaw)
      # model is `{primary: …}` or a bare string (see selfcheck_cred_reached_agent).
      f="$home/.openclaw/openclaw.json"
      { priv_read "$f" jq -r '(.agents.defaults.model) as $m
        | if ($m|type) == "object" then ($m.primary // empty)
          elif ($m|type) == "string" then $m else empty end' "$f"; } || true ;;
    hermes)
      # `model:` block's `default:` key, or a bare `model: <id>`.
      f="$home/.hermes/config.yaml"
      { priv_read "$f" sed -nE -e 's/^model:[[:space:]]*["'"'"']?([^"'"'"'#[:space:]]+).*/\1/p' \
          -e '/^model:/,/^[^[:space:]]/s/^[[:space:]]+default:[[:space:]]*["'"'"']?([^"'"'"'#[:space:]]+).*/\1/p' "$f" \
          | head -1; } || true ;;
    *) printf '' ;;
  esac
}

# Resolve the reasoning effort an agent is configured with. Best-effort: returns "" for other types
# or when unset (Claude Code then uses its built-in default), so callers render
# "—"/null rather than treat empty as an error.
resolve_agent_effort() {
  local type="$1" name="$2"
  local f
  case "$type" in
    claude)
      # DIVE-4863: the per-model key for the seat's model is what Claude Code
      # runs (>= 2.1.280); the top-level key is only the fallback.
      f="${AGENT_HOME_ROOT:-/home}/agent-${name}/.claude/settings.json"
      priv_read "$f" jq -r --argjson a "$(models_json)" "$MODEL_EFFORT_JQ"'effective_effort($a)' "$f" ;;
    codex)
      f="${AGENT_HOME_ROOT:-/home}/agent-${name}/.codex/config.toml"
      { priv_read "$f" sed -nE 's/^[[:space:]]*model_reasoning_effort[[:space:]]*=[[:space:]]*"?([^"#]*[^"# ])"?.*/\1/p' "$f" | head -1; } || true ;;
    *) printf '' ;;
  esac
}

# DIVE-6888: what a codex agent is actually running when its config.toml names
# no model: its dispatcher's live thread, as telegram-codex's `/status` reads it
# ("model: <live> (default)"). The app's chat menu shows it, so "what model is
# it on" is never a blank. Prints "model|effort", or "" with no dispatcher, no
# thread yet, or an unreadable file. Exit-0 for the same `set -e` reason as above.
resolve_codex_live_model() {
  local name="$1" f
  f="${AGENT_HOME_ROOT:-/home}/agent-${name}/.codex/channels/dispatcher/health.json"
  { priv_read "$f" jq -r 'select(type == "object" and (.threadModel | type) == "string" and .threadModel != "")
    | "\(.threadModel)|\(.threadEffort // "")"' "$f"; } || true
}

# DIVE-10854: what an antigravity agent is actually running when settings.json
# names no model: the last selected model logged in ~/.gemini/antigravity-cli/cli.log,
# normalized to its slug id ("Gemini 4 Neon (High)" -> "gemini-4-neon-high").
resolve_antigravity_live_model() {
  local name="$1" f
  f="${AGENT_HOME_ROOT:-/home}/agent-${name}/.gemini/antigravity-cli/cli.log"
  { priv_read "$f" python3 -I -c '
import os, re, sys
p = sys.argv[1]
r = re.compile(r"Propagating selected model override to backend:\s*label=\"([^\"]+)\"")
g = re.compile(r"^Gemini\s+(\d+(?:\.\d+)*)\s+([A-Za-z]+)(?:\s*\(([A-Za-z]+)\))?$", re.I)
sz = os.path.getsize(p)
with open(p, "rb") as fh:
    if sz > 65536: fh.seek(-65536, os.SEEK_END)
    m = r.findall(fh.read().decode("utf-8", "replace"))
    if not m and sz > 65536:
        fh.seek(0)
        m = r.findall(fh.read(65536).decode("utf-8", "replace"))
if not m: sys.exit(0)
s = m[-1].strip()
mm = g.match(s)
if mm:
    eff = (mm.group(3) or "").lower()
    if eff == "extra": eff = "xhigh"
    print(f"gemini-{mm.group(1)}-{mm.group(2).lower()}" + (f"-{eff}" if eff else ""))
elif s:
    print(s)
' "$f"; } || true
}

# DIVE-10854: true while the short deferred-restart window written by
# `agent config set` is still live for <name>.
_agent_is_restarting() {
  local name="$1" f="${STATE_DIR:-/var/lib/5dive}/restarting/${1}" until=""
  [[ -n "$name" && "$name" != */* && "$name" != .* && -r "$f" ]] || return 1
  until=$(cat "$f" 2>/dev/null || true)
  [[ "$until" =~ ^[0-9]+$ ]] && (( until > $(date +%s) ))
}

resolve_codex_setting() {
  local name="$1" key="$2" f
  f="${AGENT_HOME_ROOT:-/home}/agent-${name}/.codex/config.toml"
  [[ "$key" == "approval_policy" || "$key" == "sandbox_mode" ]] || { printf ''; return; }
  { priv_read "$f" sed -nE "s/^[[:space:]]*${key}[[:space:]]*=[[:space:]]*\"?([^\"#]*[^\"# ])\"?.*/\\1/p" "$f" | head -1; } || true
}

# Write the selected model into the per-type runtime config the CLI loads, so
# `config set model=` is the single uniform path the forks' /model shells out to
# (replacing each plugin's own per-runtime config write). TOML (codex/grok) and
# JSON (claude/antigravity) are handled distinctly:
#   - TOML: split at the first table header; replace an existing top-level
#     `model = ...` in the preamble, else prepend one above the first [table] —
#     so the key stays document-root-level, never binds to a [section] and never
#     duplicates (matches telegram-{codex,grok} writeConfigModel()).
#   - JSON: merge-write the top-level `.model` key, preserving every other key.
#   - grok TOML (DIVE-7340): Grok reads `[models] default`, not a top-level
#     `model` — the old top-level write said OK and changed nothing, and xAI's
#     remote settings went on picking the model. `[models] default` is what
#     Grok's own /model writes and outranks the remote pick. A stale top-level
#     `model =` line from the old write is dropped. The value is read back
#     before we return, so a write Grok would not see fails instead of OK.
# The runtime config must already exist (every provisioned+started agent has
# one) — we refuse to create it, both because a bare new file would drop the
# other required settings and because pre-seeding codex's config.toml would make
# 5dive-agent-start skip its approval_policy/sandbox baseline. Atomic (tmp +
# rename) with the existing owner:group + 600 mode preserved.
write_runtime_model() {
  local type="$1" name="$2" model="$3"
  local home="${AGENT_HOME_ROOT:-/home}/agent-${name}" file fmt
  case "$type" in
    claude)      file="$home/.claude/settings.json"; fmt=json ;;
    codex)       file="$home/.codex/config.toml";     fmt=toml ;;
    grok)        file="$home/.grok/config.toml";       fmt=grok ;;
    antigravity) file="$home/.gemini/antigravity-cli/settings.json"; fmt=json ;;
    *) fail "$E_VALIDATION" "type '$type' has no model config (can't set model=)" ;;
  esac
  [[ -f "$file" ]] \
    || fail "$E_NOT_FOUND" "no $type runtime config at $file yet — start agent '$name' once before setting model"
  local dir own
  dir=$(dirname "$file")
  own=$(stat -c '%U:%G' "$file")
  local tmp
  tmp=$(mktemp -p "$dir" .model.XXXXXX) || fail "$E_GENERIC" "mktemp failed in $dir"
  if ! MODEL_FMT="$fmt" MODEL_VAL="$model" MODEL_SRC="$file" python3 -I - "$tmp" <<'PY'
import os, sys, json, re
fmt, val, src, tmp = os.environ["MODEL_FMT"], os.environ["MODEL_VAL"], os.environ["MODEL_SRC"], sys.argv[1]
with open(src) as f: orig = f.read()
if fmt == "json":
    try:
        data = json.loads(orig) if orig.strip() else {}
    except ValueError:
        sys.stderr.write("existing %s is not valid JSON\n" % src); sys.exit(3)
    if not isinstance(data, dict):
        sys.stderr.write("existing %s is not a JSON object\n" % src); sys.exit(3)
    data["model"] = val
    out = json.dumps(data, indent=2) + "\n"
elif fmt == "grok":  # [models] default; drop a stale top-level model line
    line = 'default = "%s"' % val
    m = re.search(r'^\s*\[', orig, re.M)
    head = orig if m is None else orig[:m.start()]
    tail = "" if m is None else orig[m.start():]
    head = re.sub(r'^[ \t]*model[ \t]*=.*\n?', '', head, flags=re.M)
    sec = re.search(r'^[ \t]*\[models\][ \t]*(#.*)?$', tail, re.M)
    if sec is None:
        body = (head + tail).rstrip("\n")
        out = (body + "\n\n" if body else "") + "[models]\n" + line + "\n"
    else:
        start = sec.end()
        nxt = re.search(r'^\s*\[', tail[start:], re.M)
        end = len(tail) if nxt is None else start + nxt.start()
        block = tail[start:end]
        if re.search(r'^[ \t]*default[ \t]*=.*$', block, re.M):
            block = re.sub(r'^[ \t]*default[ \t]*=.*$', line, block, count=1, flags=re.M)
        else:
            block = "\n" + line + block
        out = head + tail[:start] + block + tail[end:]
else:  # toml — only ever touch the preamble before the first [table] header
    m = re.search(r'^\s*\[', orig, re.M)
    head = orig if m is None else orig[:m.start()]
    tail = "" if m is None else orig[m.start():]
    line = 'model = "%s"' % val
    if re.search(r'^[ \t]*model[ \t]*=.*$', head, re.M):
        head = re.sub(r'^[ \t]*model[ \t]*=.*$', line, head, count=1, flags=re.M)
    else:
        head = line + "\n" + head
    out = head + tail
with open(tmp, "w") as f: f.write(out)
PY
  then
    rm -f "$tmp"; fail "$E_GENERIC" "failed to write model into $file"
  fi
  chown "$own" "$tmp" 2>/dev/null || true
  chmod 600 "$tmp"
  mv -f "$tmp" "$file"
  if [[ "$type" == grok ]]; then
    local got
    got=$(resolve_agent_model grok "$name")
    [[ "$got" == "$model" ]] \
      || fail "$E_GENERIC" "wrote model=$model into $file but Grok would read '${got:-nothing}' there — the model did NOT change"
  fi
}

# Write the reasoning effort into claude's settings.json — the top-level
# `effortLevel` AND `modelSettings.<model>.effortLevel` for every current model
# (DIVE-4863: Claude Code >= 2.1.280 ignores the top-level key for
# claude-opus-5-5 and newer, so writing it alone left the seat at medium; the
# per-model key is what `/effort` writes and what Claude Code reads). Claude-only
# (other types have no effort knob). Same atomic merge-write contract as
# write_runtime_model: refuse to create a missing file, preserve owner:group + 600.
write_runtime_effort() {
  local type="$1" name="$2" effort="$3"
  if [[ "$type" == "codex" ]]; then
    write_runtime_codex_setting "$name" model_reasoning_effort "$effort"
    return
  fi
  local file="${AGENT_HOME_ROOT:-/home}/agent-${name}/.claude/settings.json"
  [[ -f "$file" ]] \
    || fail "$E_NOT_FOUND" "no claude runtime config at $file yet — start agent '$name' once before setting effort"
  local dir own tmp cur ids
  cur=$(cat "$file") || fail "$E_GENERIC" "failed to read $file"
  [[ -n "${cur//[[:space:]]/}" ]] || cur='{}'
  jq -e 'type == "object"' >/dev/null 2>&1 <<<"$cur" \
    || fail "$E_GENERIC" "failed to write effortLevel into $file (existing file is not a JSON object)"
  ids=$(model_effort_ids_json "$(jq -r 'if (.model | type) == "string" then .model else "" end' <<<"$cur")")
  dir=$(dirname "$file")
  own=$(stat -c '%U:%G' "$file")
  tmp=$(mktemp -p "$dir" .effort.XXXXXX) || fail "$E_GENERIC" "mktemp failed in $dir"
  if ! jq --arg e "$effort" --argjson ids "$ids" "$MODEL_EFFORT_JQ"'apply_effort($e; $ids)' \
         <<<"$cur" >"$tmp" 2>/dev/null || [[ ! -s "$tmp" ]]; then
    rm -f "$tmp"; fail "$E_GENERIC" "failed to write effortLevel into $file"
  fi
  chown "$own" "$tmp" 2>/dev/null || true
  chmod 600 "$tmp"
  mv -f "$tmp" "$file"
}

# Resolve a claude seat's EFFECTIVE effort from its settings.json text on stdin:
# the per-model key for the seat's model, else the top-level one (DIVE-4863).
# Prints "" when neither is set or the input is not JSON.
settings_effective_effort() {
  jq -r --argjson a "$(models_json)" "$MODEL_EFFORT_JQ"'effective_effort($a)' 2>/dev/null || true
}

# DIVE-4863: hidden installer migration. For every registered claude seat, add
# the missing `modelSettings.<model>.effortLevel` for every current model, and
# bring a stale alias key up to the level the seat really runs at (DIVE-11177,
# heal_effort in models.sh) — never overwriting an exact id key (that is what
# `/effort` chose last). Claude Code
# reads effort at session start, so the change lands on the seat's next
# restart; self-update's payload fingerprint covers settings.json, so the pass
# that runs this bounces idle seats and defers busy ones. Idempotent.
cmd_agent_heal_effort() {
  [[ $# -eq 0 ]] || fail "$E_USAGE" "agent _heal_effort takes no arguments"
  require_root
  local name file cur ids healed own tmp healed_n=0 failed=0
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    file="${AGENT_HOME_ROOT:-/home}/agent-${name}/.claude/settings.json"
    [[ -f "$file" ]] || continue
    cur=$(cat "$file" 2>/dev/null) || { failed=$((failed + 1)); continue; }
    jq -e 'type == "object"' >/dev/null 2>&1 <<<"$cur" || continue
    ids=$(model_effort_ids_json "$(jq -r 'if (.model | type) == "string" then .model else "" end' <<<"$cur")")
    healed=$(jq --argjson ids "$ids" "$MODEL_EFFORT_JQ"'heal_effort($ids)' <<<"$cur" 2>/dev/null) \
      || { failed=$((failed + 1)); continue; }
    # Compare parsed, not text: a no-op must not rewrite (and so re-fingerprint)
    # a file that differs from jq's output only in whitespace.
    jq -n -e --argjson x "$cur" --argjson y "$healed" '$x == $y' >/dev/null 2>&1 && continue
    own=$(stat -c '%U:%G' "$file")
    tmp=$(mktemp -p "$(dirname "$file")" .effort.XXXXXX) || { failed=$((failed + 1)); continue; }
    printf '%s\n' "$healed" >"$tmp"
    chown "$own" "$tmp" 2>/dev/null || true
    chmod 600 "$tmp"
    mv -f "$tmp" "$file"
    healed_n=$((healed_n + 1))
  done < <(registry_read | jq -r '.agents // {} | to_entries[] | select((.value.type // "claude") == "claude") | .key')
  (( failed == 0 )) || { warn "per-model effort heal failed for $failed agent(s)"; return 1; }
  ok "per-model effort healed on $healed_n agent(s)"
}

# DIVE-10752: hidden installer migration. Wire the turn-end a2a drain
# (hooks/stop-a2a-drain.sh) into every existing claude seat's settings.json —
# new seats get it from preseed_claude_agent, with the same jq filter. A file
# that already names the hook is not rewritten (parsed compare, like
# _heal_effort), so the self-update fingerprint only moves on a seat that
# changed. A no-op when the hook is not installed on this box.
cmd_agent_wire_a2a_drain() {
  local usage="usage: 5dive agent _wire_a2a_drain   # no arguments; installer migration, root only"
  [[ $# -eq 0 ]] || fail "$E_USAGE" "$usage (takes no arguments)"
  require_root
  [[ -x "$A2A_DRAIN_HOOK" ]] || { ok "turn-end a2a drain hook not installed here; nothing to wire"; return 0; }
  local name file cur out own tmp wired=0 failed=0
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    file="${AGENT_HOME_ROOT:-/home}/agent-${name}/.claude/settings.json"
    [[ -f "$file" ]] || continue
    cur=$(cat "$file" 2>/dev/null) || { failed=$((failed + 1)); continue; }
    jq -e 'type == "object"' >/dev/null 2>&1 <<<"$cur" || continue
    out=$(jq --arg c "$A2A_DRAIN_HOOK" "$A2A_DRAIN_HOOK_JQ" <<<"$cur" 2>/dev/null) \
      || { failed=$((failed + 1)); continue; }
    jq -n -e --argjson x "$cur" --argjson y "$out" '$x == $y' >/dev/null 2>&1 && continue
    own=$(stat -c '%U:%G' "$file")
    tmp=$(mktemp -p "$(dirname "$file")" .a2adrain.XXXXXX) || { failed=$((failed + 1)); continue; }
    printf '%s\n' "$out" >"$tmp"
    chown "$own" "$tmp" 2>/dev/null || true
    chmod 600 "$tmp"
    mv -f "$tmp" "$file"
    wired=$((wired + 1))
  done < <(registry_read | jq -r '.agents // {} | to_entries[] | select((.value.type // "claude") == "claude") | .key')
  (( failed == 0 )) || { warn "turn-end a2a drain not wired on $failed agent(s)"; return 1; }
  ok "turn-end a2a drain wired on $wired agent(s)" '{wired:($w|tonumber)}' --arg w "$wired"
}

# DIVE-12045: hidden installer migration. The saved-key guard on every existing
# claude and codex seat (new claude seats: preseed_claude_agent, same filter).
#
# Claude: settings.json, and back out on a box that seats the whole guard.
# Codex: 5dive-agent-start writes and trusts the hook at every boot, so a seat only
# needs a restart. The self-update that first brings this runs the OLD binary's
# fingerprint, which does not know the staged folder but does hash config.toml:
# the block goes in there now, byte for byte what the boot writes, and that is
# what restarts the seat tonight instead of some later night. Seats with no
# channel are left out, as in agent-start (nobody to answer Codex's hook review).
cmd_agent_wire_key_guard() {
  local usage="usage: 5dive agent _wire_key_guard   # no arguments; installer migration, root only"
  [[ $# -eq 0 ]] || fail "$E_USAGE" "$usage (takes no arguments)"
  require_root
  local name type chans home file cur out own tmp cmd="" wired=0 failed=0
  local mark="# 5dive-codex-plugin-hook"
  if key_guard_on; then cmd=$(key_guard_command); fi
  while IFS='|' read -r name type chans; do
    [[ -n "$name" ]] || continue
    home="${AGENT_HOME_ROOT:-/home}/agent-${name}"
    case "$type" in
      claude) file="$home/.claude/settings.json" ;;
      codex)  file="$home/.codex/config.toml"
              [[ -n "$cmd" && "$chans" == bridge ]] || continue ;;
      *) continue ;;
    esac
    [[ -f "$file" && ! -L "$file" ]] || continue
    cur=$(cat "$file" 2>/dev/null) || { failed=$((failed + 1)); continue; }
    if [[ "$type" == claude ]]; then
      jq -e 'type == "object"' >/dev/null 2>&1 <<<"$cur" || continue
      out=$(jq --arg c "$cmd" "$KEY_GUARD_HOOK_JQ" <<<"$cur" 2>/dev/null) || { failed=$((failed + 1)); continue; }
      jq -n -e --argjson x "$cur" --argjson y "$out" '$x == $y' >/dev/null 2>&1 && continue
    else
      grep -qF "$mark: key-guard " <<<"$cur" && continue
      out=$(printf '%s\n%s: key-guard PreToolUse hooks/key-guard.sh\n[[hooks.PreToolUse]]\n\n[[hooks.PreToolUse.hooks]]\ntype = "command"\ncommand = "%s"\ntimeout = 10\nasync = false\n%s-end' \
        "$cur" "$mark" "$KEY_GUARD_DIR/hooks/key-guard.sh" "$mark")
    fi
    own=$(stat -c '%U:%G' "$file")
    tmp=$(mktemp -p "$(dirname "$file")" .keyguard.XXXXXX) || { failed=$((failed + 1)); continue; }
    if printf '%s\n' "$out" >"$tmp" && { chown "$own" "$tmp" 2>/dev/null || true; } && chmod 600 "$tmp" && mv -f "$tmp" "$file"; then
      wired=$((wired + 1))
    else
      rm -f "$tmp"; failed=$((failed + 1))
    fi
  done < <(registry_read | jq -r '.agents // {} | to_entries[]
      | [.key, (.value.type // "claude"),
         (if ((.value.channels // "none") | tostring | split(",") | any(. != "" and . != "none" and . != "buzz")) then "bridge" else "none" end)]
      | join("|")')
  (( failed == 0 )) || { warn "saved-key guard not wired on $failed agent(s)"; return 1; }
  ok "saved-key guard: $wired agent(s) changed" '{changed:($w|tonumber)}' --arg w "$wired"
}

# DIVE-6788: hidden installer migration. A claude seat whose model is one WE
# pinned (a family's current or previous default, model_default_family) moves to
# the bare family alias, so it follows every Claude release with no catalogue
# bump and no per-release heal. Claude Code needs the full id only on a FRESH
# config dir (DIVE-506, models.sh header), so a seat that has never booted, which
# Claude Code marks by writing migrationVersion into ~/.claude.json, is skipped
# until the next pass. Left alone: a full id that is not a known default (its
# owner chose it), a seat on an alias-mapping account (the account's map decides,
# DIVE-5163), and a seat whose recorded modelFamily names another family. The
# level the seat ran at is written under the new keys, or a seat moving off a
# legacy model would drop to the default effort (DIVE-4863). Idempotent; the
# self-update fingerprint restarts idle seats onto it.
# DIVE-7786: the same pass first REPAIRS a seat on a Claude login whose model
# that login cannot run (a vendor slug), and names each one it touched.
cmd_agent_float_models() {
  [[ $# -eq 0 ]] || fail "$E_USAGE" "agent _float_models takes no arguments"
  require_root
  local reg rows name rec profile home file cur model fam ids out own tmp a moved=0 failed=0
  local want repaired=()
  reg=$(registry_read)
  a=$(models_json)
  rows=$(jq -r '.agents // {} | to_entries[] | select((.value.type // "claude") == "claude")
                | [.key, (.value.modelFamily // ""), (.value.authProfile // "")] | join("|")' <<<"$reg")
  while IFS='|' read -r name rec profile; do
    [[ -n "$name" ]] || continue
    home="${AGENT_HOME_ROOT:-/home}/agent-${name}"
    file="$home/.claude/settings.json"
    [[ -f "$file" ]] || continue
    # DIVE-7786: REPAIR a seat already stuck on a model its Claude login cannot
    # run (a vendor slug kept by a set-account before this fix): Anthropic
    # refuses every message, so the seat answers nothing. It moves to Sonnet, and
    # each one is named on stderr ("repaired: …") so the update log says whom it
    # touched. Booted or not: a dead id is never a choice worth keeping.
    model=$(jq -r 'if type == "object" and (.model | type) == "string" then .model else "" end' "$file" 2>/dev/null) || model=""
    # DIVE-11297: an unbound seat on the box's own Claude login counts too, and a
    # seat a harness switch left stuck gets what the switch now writes: opus.
    if [[ -n "$model" ]] && ! claude_model_ok_on_anthropic "$model" && claude_seat_on_anthropic_login "$profile" "$file"; then
      fam=sonnet
      if jq -e --arg n "$name" '.agents[$n].harnessSwitch.to == "claude"' <<<"$reg" >/dev/null 2>&1; then fam=opus; fi
      want=$(resolve_model_for_profile "$fam" "$profile")
      if ( write_runtime_model claude "$name" "$want" ) >/dev/null 2>&1; then
        registry_read | jq --arg n "$name" --arg m "$want" --arg f "$fam" '.agents[$n].modelFamily = $f
          | if (.agents[$n] | has("model")) then .agents[$n].model = $m else . end' | registry_write
        repaired+=("$name")
        printf 'repaired: %s %s -> %s (account %s cannot run it)\n' "$name" "$model" "$want" "${profile:-default}" >&2
        rec=$fam
      else
        failed=$((failed + 1)); continue
      fi
    fi
    jq -e '(.migrationVersion // null) != null' "$home/.claude.json" >/dev/null 2>&1 || continue
    [[ -z "$profile" || -z "$(profile_env_value "$profile" ANTHROPIC_BASE_URL)" ]] || continue
    cur=$(cat "$file" 2>/dev/null) || { failed=$((failed + 1)); continue; }
    model=$(jq -r 'if type == "object" and (.model | type) == "string" then .model else "" end' <<<"$cur" 2>/dev/null) || continue
    fam=$(model_default_family "$model")
    [[ -n "$fam" ]] || continue
    [[ -z "$rec" || "$rec" == "$fam" ]] || continue
    ids=$(jq -cn --arg id "$(model_latest "$fam")" --arg f "$fam" '[$id, $f]')
    out=$(jq --arg f "$fam" --argjson ids "$ids" --argjson a "$a" "$MODEL_EFFORT_JQ"'float_model($f; $ids; $a)' <<<"$cur" 2>/dev/null) \
      || { failed=$((failed + 1)); continue; }
    own=$(stat -c '%U:%G' "$file")
    tmp=$(mktemp -p "$(dirname "$file")" .model.XXXXXX) || { failed=$((failed + 1)); continue; }
    printf '%s\n' "$out" >"$tmp"
    chown "$own" "$tmp" 2>/dev/null || true
    chmod 600 "$tmp"
    mv -f "$tmp" "$file"
    moved=$((moved + 1))
  done <<<"$rows"
  (( failed == 0 )) || { warn "model float failed for $failed agent(s)"; return 1; }
  local rep_list="${repaired[*]-}"
  ok "moved $moved agent(s) onto their model family alias${rep_list:+; repaired ${#repaired[@]} on a model their Claude login cannot run: $rep_list}" \
    '{moved:($m|tonumber), repaired:($r | if . == "" then [] else split(" ") end)}' --arg m "$moved" --arg r "$rep_list"
}

# DIVE-10882: hidden installer migration, run by every self-update. When a
# reviewed bump of codex_model_default (src/lib/models.sh, opened and merged by
# .github/workflows/model-latest.yml) reaches this box, a codex seat on an OLDER
# version of THE SAME FAMILY moves to it: gpt-6.1-sol -> gpt-6.2-sol, never
# sol -> astra (a different price) and never backwards. The box makes no catalog
# call: the pin it was shipped is the only target. Three guards, in order:
#   1. The rollout flag (/etc/5dive/model-float, `on`): absent reads as off
#      here, but every self-update writes `on` where the file is absent
#      (install.sh, DIVE-10884). An explicit `off` (`--disable`) is kept.
#   2. A CHOSEN model is never touched. Defaulted = the registry's modelSource
#      says so (every create and `agent config set model=` records it), or no
#      record at all (a seat made before it was recorded) on a same-family id.
#      Only a seat that talks to OpenAI itself: one on another provider (the
#      included OpenRouter AI, DIVE-9656) runs that provider's id and its bill.
#   3. A live probe: one `codex exec -m <new id>` turn as the seat, on its own
#      login, must answer. A probe that fails keeps the seat on its model.
# Each move is one audit row (`agent model-move`, shown in the seat's activity)
# and one "moved:" line on stderr for the update log; config.toml is in the
# self-update fingerprint, so idle seats restart onto it.
cmd_agent_float_provider_models() {
  local usage="usage: 5dive agent _float_provider_models [--enable|--disable]   # installer migration, root only"
  local flag_file="${FIVEDIVE_MODEL_FLOAT_FLAG:-/etc/5dive/model-float}"
  case "${1:-}" in
    --enable|--disable)
      require_root
      mkdir -p "$(dirname "$flag_file")" \
        && printf '%s\n' "$([[ "$1" == --enable ]] && echo on || echo off)" >"$flag_file" \
        || fail "$E_GENERIC" "cannot write $flag_file"
      ok "model float ${1#--}d on this box" '{flag:$f}' --arg f "${1#--}d"
      return 0 ;;
    "") ;;
    *) fail "$E_USAGE" "$usage" ;;
  esac
  require_root
  if [[ "$(head -1 "$flag_file" 2>/dev/null)" != on ]]; then
    ok "model float is off on this box (rollout flag $flag_file); no seat moved" '{moved:0, flag:"off"}'
    return 0
  fi
  local pin pin_fam pin_ver rows name src prof file cur p cur_fam cur_ver moved=0 kept=0 failed=0
  local -a moved_names=()
  pin=$(codex_model_default)
  read -r pin_fam pin_ver < <(codex_model_family_version "$pin") \
    || { warn "codex_model_default '$pin' is not a gpt-<version>-<family> id; no seat moved"; return 0; }
  rows=$(registry_read | jq -r '.agents // {} | to_entries[] | select(.value.type == "codex")
                               | [.key, (.value.modelSource // ""), (.value.authProfile // "")] | join("|")')
  while IFS='|' read -r name src prof; do
    [[ -n "$name" && "$src" != chosen ]] || continue
    file="${AGENT_HOME_ROOT:-/home}/agent-${name}/.codex/config.toml"
    [[ -f "$file" ]] || continue
    cur=$(_codex_toml_top_key "$file" model)
    p=$(_codex_toml_top_key "$file" model_provider)
    [[ -z "$p" || "$p" == openai ]] || continue
    read -r cur_fam cur_ver < <(codex_model_family_version "$cur") || continue
    [[ "$cur_fam" == "$pin_fam" && "$cur" != "$pin" ]] || continue
    # Never backwards: sort -V puts the higher version last.
    [[ "$(printf '%s\n%s\n' "$cur_ver" "$pin_ver" | sort -V | tail -1)" == "$pin_ver" ]] || continue
    if ! _codex_model_probe "$name" "$pin" "$prof"; then
      printf 'kept: %s on %s (a live probe of %s did not answer%s)\n' "$name" "$cur" "$pin" "${_CODEX_PROBE_WHY:+: $_CODEX_PROBE_WHY}" >&2
      audit_log "agent model-move" fail 1 -- "$name" "from=$cur" "to=$pin" "probe=failed" ${_CODEX_PROBE_WHY:+"why=$_CODEX_PROBE_WHY"}
      kept=$((kept + 1)); continue
    fi
    if ( write_runtime_model codex "$name" "$pin" ) >/dev/null 2>&1; then
      registry_read | jq --arg n "$name" '.agents[$n].modelSource = "default"' | registry_write
      audit_log "agent model-move" ok 0 -- "$name" "from=$cur" "to=$pin"
      printf 'moved: %s %s -> %s (same family, probe answered)\n' "$name" "$cur" "$pin" >&2
      moved_names+=("$name"); moved=$((moved + 1))
    else
      failed=$((failed + 1))
    fi
  done <<<"$rows"
  (( failed == 0 )) || { warn "model move failed for $failed codex seat(s)"; return 1; }
  ok "moved $moved codex seat(s) onto $pin; $kept kept after a failed probe" \
    '{moved:($m|tonumber), kept:($k|tonumber), pin:$n, agents:($a | if . == "" then [] else split(" ") end)}' \
    --arg m "$moved" --arg k "$kept" --arg n "$pin" --arg a "${moved_names[*]-}"
}

# DIVE-10899: hidden installer migration, run by every self-update. OpenAI
# retires a Codex model on a date its catalog states (gpt-5.6-terra and
# gpt-5.6-sol leave Codex 2026-12-23T20:00Z), and a seat still on one stops
# answering that day. So a codex seat on a retiring id moves to the model that
# catalog names for it (codex_model_successor, src/lib/models.sh), whether its
# model was chosen or defaulted: the family is kept, so the owner's pick is kept
# one version on, and the record (modelSource) is left as it was. Unlike the
# float above there is no rollout flag: the date is OpenAI's, not ours. The same
# guards otherwise: only a seat that talks to OpenAI itself, and only after one
# live `codex exec -m <new id>` turn on its own login answers. Each move is one
# audit row and one "moved:" line for the update log.
cmd_agent_retire_codex_models() {
  [[ $# -eq 0 ]] || fail "$E_USAGE" "usage: 5dive agent _retire_codex_models   # installer migration, root only"
  require_root
  local rows name prof file cur p to moved=0 kept=0 failed=0
  local -a moved_names=()
  rows=$(registry_read | jq -r '.agents // {} | to_entries[] | select(.value.type == "codex")
                               | [.key, (.value.authProfile // "")] | join("|")')
  while IFS='|' read -r name prof; do
    [[ -n "$name" ]] || continue
    file="${AGENT_HOME_ROOT:-/home}/agent-${name}/.codex/config.toml"
    [[ -f "$file" ]] || continue
    cur=$(_codex_toml_top_key "$file" model)
    p=$(_codex_toml_top_key "$file" model_provider)
    [[ -z "$p" || "$p" == openai ]] || continue
    to=$(codex_model_successor "$cur") || continue
    if ! _codex_model_probe "$name" "$to" "$prof"; then
      printf 'kept: %s on %s (a live probe of %s did not answer%s)\n' "$name" "$cur" "$to" "${_CODEX_PROBE_WHY:+: $_CODEX_PROBE_WHY}" >&2
      audit_log "agent model-move" fail 1 -- "$name" "from=$cur" "to=$to" "probe=failed" ${_CODEX_PROBE_WHY:+"why=$_CODEX_PROBE_WHY"}
      kept=$((kept + 1)); continue
    fi
    if ( write_runtime_model codex "$name" "$to" ) >/dev/null 2>&1; then
      audit_log "agent model-move" ok 0 -- "$name" "from=$cur" "to=$to"
      printf 'moved: %s %s -> %s (OpenAI retires %s, probe answered)\n' "$name" "$cur" "$to" "$cur" >&2
      moved_names+=("$name"); moved=$((moved + 1))
    else
      failed=$((failed + 1))
    fi
  done <<<"$rows"
  (( failed == 0 )) || { warn "model move failed for $failed codex seat(s) on a retiring model"; return 1; }
  ok "moved $moved codex seat(s) off a retiring model; $kept kept after a failed probe" \
    '{moved:($m|tonumber), kept:($k|tonumber), agents:($a | if . == "" then [] else split(" ") end)}' \
    --arg m "$moved" --arg k "$kept" --arg a "${moved_names[*]-}"
}

# DIVE-11709: hidden installer migration, run by every self-update. The
# openclaw table is read only at create and `auth set`, so a seat written with
# moonshot/kimi-k2.6 stays there and stops answering the day Moonshot switches it
# off. Exactly the ids openclaw_model_successor names move, chosen or defaulted;
# any other model is left alone. The model has several homes and the seat's boot
# re-copies one over another (bin/5dive-agent-start), so every copy moves:
#   - the box's and each account's openclaw.json (what the next boot copies in);
#   - the seat's own openclaw.json;
#   - the seat's stamp of its account's last model: left on the old id, a moved
#     seat would read as pinned by hand and stop following its account;
#   - AGENT_MODEL in the seat's env file (`agent config set model=`).
# An update never replaces an installed openclaw, so most seats still on the old id
# run a version whose own list has no K3. That is not a no: with the Moonshot models
# written in, it runs K3 (_openclaw_takes_kimi asks). Only a box whose openclaw
# refuses them keeps the old id and says so.
# A moved openclaw.json also gets the Moonshot models (openclaw_kimi_provider):
# without them openclaw 2026.11.x runs no moonshot/ id at all, the old one included.
# No restart here: every update restarts openclaw seats (_agent_config_hashable).
cmd_agent_retire_openclaw_models() {
  [[ $# -eq 0 ]] || fail "$E_USAGE" "usage: 5dive agent _retire_openclaw_models   # installer migration, root only"
  require_root
  local root="${AGENT_HOME_ROOT:-/home}" f cur to name takes="" moved=0 kept=0 failed=0
  local -a files=()
  for f in "$root/claude/.openclaw/openclaw.json" \
           "${AUTH_PROFILES_DIR}"/*/openclaw/.openclaw/openclaw.json \
           "$root"/agent-*/.openclaw/openclaw.json \
           "$root"/agent-*/.openclaw/.5dive-account-model; do
    [[ -f "$f" && ! -L "$f" ]] && files+=("$f")
  done
  while IFS= read -r name; do
    [[ -n "$name" && -f "${ENV_DIR}/${name}.env" ]] && files+=("${ENV_DIR}/${name}.env")
  done < <(registry_read | jq -r '.agents // {} | to_entries[] | select(.value.type == "openclaw") | .key')
  for f in "${files[@]+"${files[@]}"}"; do
    cur=$(_openclaw_model_in "$f")
    to=$(openclaw_model_successor "$cur") || continue
    # Asked once per run, and only on a box that has something to move.
    if [[ -z "$takes" ]]; then _openclaw_takes_kimi "$to" && takes=yes || takes=no; fi
    if [[ "$takes" == no ]]; then
      printf 'kept: %s on %s (the installed openclaw does not accept %s)\n' "$f" "$cur" "$to" >&2
      kept=$((kept + 1)); continue
    fi
    # An env-file pin is applied to the seat's openclaw.json at boot, so the models
    # have to be in that file, whatever model it names now.
    if [[ "$f" == *.env ]]; then
      name=$(basename "$f" .env)
      _openclaw_kimi_declare "$root/agent-${name}/.openclaw/openclaw.json" || { failed=$((failed + 1)); continue; }
    fi
    if _openclaw_model_write "$f" "$cur" "$to"; then
      audit_log "agent model-move" ok 0 -- "$f" "from=$cur" "to=$to"
      printf 'moved: %s %s -> %s (the vendor retires %s)\n' "$f" "$cur" "$to" "$cur" >&2
      moved=$((moved + 1))
    else
      failed=$((failed + 1))
    fi
  done
  (( failed == 0 )) || { warn "model move failed for $failed openclaw file(s) on a retiring model"; return 1; }
  ok "moved $moved openclaw model setting(s) off a retiring model; $kept kept" \
    '{moved:($m|tonumber), kept:($k|tonumber)}' --arg m "$moved" --arg k "$kept"
}

# _openclaw_takes_kimi <id> — rc 0 unless the installed openclaw refuses that id with
# the Moonshot models written into its config. Read against a throwaway home, so no
# seat's file is touched. No list at all, there or with the box's own config, means
# openclaw could not be asked: that is not a no, and the old id is going anyway.
_openclaw_takes_kimi() {
  local home ids="" own=""
  home=$(sudo -u claude mktemp -d) && [[ -n "$home" ]] || return 0
  if sudo -u claude mkdir "$home/.openclaw" \
     && openclaw_kimi_provider /dev/null | jq -c '{models: {providers: {moonshot: .}}}' \
        | sudo -u claude tee "$home/.openclaw/openclaw.json" >/dev/null; then
    ids=$(openclaw_catalog_ids "${1%%/*}" "$home") || ids=""
  fi
  sudo -u claude rm -rf -- "$home" || true
  if grep -qxF -- "$1" <<<"$ids"; then return 0; fi
  [[ -n "$ids" ]] || own=$(openclaw_catalog_ids "${1%%/*}") || own=""
  [[ -z "$ids$own" ]]
}

# _openclaw_model_in <file> -> the model an openclaw.json, account stamp or seat
# env file names, or "" (absent, unreadable, not JSON).
_openclaw_model_in() {
  case "$1" in
    *.json) jq -r '(.agents.defaults.model?) as $m
              | if ($m|type) == "object" then ($m.primary // "")
                elif ($m|type) == "string" then $m else "" end' "$1" 2>/dev/null || true ;;
    *.env)  sed -n 's/^AGENT_MODEL=//p' "$1" 2>/dev/null | head -1 || true ;;
    *)      head -n1 "$1" 2>/dev/null || true ;;
  esac
}

# _openclaw_model_write <file> <old> <new> — replace that one value, keeping
# everything else, the owner and the mode.
_openclaw_model_write() {
  local f="$1" old="$2" new="$3" tmp rc=0 kimi=""
  [[ "$f" != *.json ]] || kimi=$(openclaw_kimi_provider "$f") || return 1
  tmp=$(mktemp -p "$(dirname "$f")" .model.XXXXXX) || return 1
  case "$f" in
    *.json) jq --arg n "$new" --argjson p "$kimi" '.models.providers.moonshot = $p |
              if (.agents.defaults.model | type) == "object" then .agents.defaults.model.primary = $n
              else .agents.defaults.model = $n end' "$f" >"$tmp" 2>/dev/null || rc=1 ;;
    *.env)  awk -v o="AGENT_MODEL=$old" -v n="AGENT_MODEL=$new" '$0 == o { print n; next } { print }' "$f" >"$tmp" || rc=1 ;;
    *)      printf '%s\n' "$new" >"$tmp" || rc=1 ;;
  esac
  if [[ "$rc" != 0 || ! -s "$tmp" ]]; then rm -f "$tmp"; return 1; fi
  _openclaw_file_swap "$tmp" "$f"
}

# _openclaw_kimi_declare <openclaw.json> — add the Moonshot models, nothing else.
# A seat with no config file yet gets them from its account on its first start.
_openclaw_kimi_declare() {
  local f="$1" tmp kimi
  [[ -f "$f" && ! -L "$f" ]] || return 0
  kimi=$(openclaw_kimi_provider "$f") || return 1
  tmp=$(mktemp -p "$(dirname "$f")" .model.XXXXXX) || return 1
  if ! jq --argjson p "$kimi" '.models.providers.moonshot = $p' "$f" >"$tmp" 2>/dev/null || [[ ! -s "$tmp" ]]; then
    rm -f "$tmp"; return 1
  fi
  _openclaw_file_swap "$tmp" "$f"
}

# _openclaw_file_swap <tmp> <file> — put tmp in place, keeping the owner and mode.
_openclaw_file_swap() {
  chown --reference="$2" "$1" 2>/dev/null || true
  if chmod --reference="$2" "$1" && mv -f "$1" "$2"; then return 0; fi
  rm -f "$1"; return 1
}

# _codex_model_probe <seat> <model> [auth-profile] -> rc 0 when ONE `codex exec
# -m <model>` turn, run as the seat on its own login, answers with the probe
# word. FIVEDIVE_MODEL_PROBE_CMD is the harness seam (called with seat, model).
_codex_model_probe() {
  local seat="$1" model="$2" prof="${3:-}" secs="${4:-120}" user bin cmd out sum="" word=MODELPROBEOK
  _CODEX_PROBE_WHY=""
  if [[ -n "${FIVEDIVE_MODEL_PROBE_CMD:-}" ]]; then
    "$FIVEDIVE_MODEL_PROBE_CMD" "$seat" "$model" >/dev/null 2>&1; return $?
  fi
  valid_model "$model" || return 1
  if getent passwd "agent-${seat}" >/dev/null 2>&1; then user="agent-${seat}"; else return 1; fi
  bin="${TYPE_BIN[codex]:-/home/claude/.local/bin/codex}"
  cmd="f=\$(mktemp) || exit 1; $(printf '%q' "$bin") exec --ephemeral --skip-git-repo-check --ignore-user-config"
  cmd+=" --color never -s read-only -C /tmp -m $(printf '%q' "$model") -o \"\$f\""
  cmd+=" $(printf '%q' "Reply with exactly this word and nothing else: $word") 2>&1;"
  cmd+=" printf '\\n@@REPLY@@\\n'; cat \"\$f\" 2>/dev/null; rm -f \"\$f\""
  sum=$(codex_login_sum "$seat") || sum=""
  out=$(auth_probe_output codex "$prof" "$secs" "$cmd" "$user")
  # No marker = the turn was cut off (timeout): never read the echoed prompt as a reply.
  if [[ "$out" == *@@REPLY@@* ]] && grep -q "$word" <<<"${out##*@@REPLY@@}"; then
    codex_probe_note "$seat" "$sum" answered
    return 0
  fi
  # DIVE-11951: say why, and remember a refused sign-in so the seat stops reading ok.
  codex_probe_note "$seat" "$sum" "$out"
  _CODEX_PROBE_WHY=$(grep -iE '^[[:space:]]*error' <<<"${out%%@@REPLY@@*}" | tail -n 1 | tr -d '|\t\r' | cut -c1-160) || true
  return 1
}

# _codex_seat_login_probe <seat> [auth-profile] -> rc 0 when one turn as the seat,
# on its own login and current model, answers (DIVE-11951). A seat on another
# provider signs in with that route's key, not a ChatGPT login: rc 0, no turn.
_codex_seat_login_probe() {
  local file="${AGENT_HOME_ROOT:-/home}/agent-${1}/.codex/config.toml" p m
  _CODEX_PROBE_WHY=""
  p=$(_codex_toml_top_key "$file" model_provider)
  [[ -z "$p" || "$p" == openai ]] || return 0
  m=$(_codex_toml_top_key "$file" model)
  _codex_model_probe "$1" "${m:-$(codex_model_default)}" "${2:-}" 60
}

# _codex_toml_top_key <config.toml> <key> -> the document-root string value of
# <key> (before the first [table]), or "".
_codex_toml_top_key() {
  awk -v k="$2" '/^[[:space:]]*\[/ { exit }
    $0 ~ "^[[:space:]]*" k "[[:space:]]*=" { sub(/^[^=]*=[[:space:]]*"?/, ""); sub(/"?[[:space:]]*(#.*)?$/, ""); print; exit }' "$1" 2>/dev/null
}

# Atomically replace one document-root Codex TOML string key while preserving
# every table and unrelated setting. The provisioned config must already exist.
write_runtime_codex_setting() {
  local name="$1" key="$2" value="$3"
  local file="${AGENT_HOME_ROOT:-/home}/agent-${name}/.codex/config.toml" dir own tmp
  [[ "$key" == "model_reasoning_effort" || "$key" == "approval_policy" || "$key" == "sandbox_mode" ]] \
    || fail "$E_VALIDATION" "unsupported codex setting '$key'"
  [[ -f "$file" ]] || fail "$E_NOT_FOUND" "no codex runtime config at $file yet — start agent '$name' once before setting $key"
  dir=$(dirname "$file"); own=$(stat -c '%U:%G' "$file")
  tmp=$(mktemp -p "$dir" .config.XXXXXX) || fail "$E_GENERIC" "mktemp failed in $dir"
  if ! TOML_KEY="$key" TOML_VAL="$value" TOML_SRC="$file" python3 -I - "$tmp" <<'PY'
import os, re, sys
key, val, src, dst = os.environ['TOML_KEY'], os.environ['TOML_VAL'], os.environ['TOML_SRC'], sys.argv[1]
orig = open(src).read()
m = re.search(r'^\s*\[', orig, re.M)
head, tail = (orig, '') if m is None else (orig[:m.start()], orig[m.start():])
line = f'{key} = "{val}"'
pat = rf'^[ \t]*{re.escape(key)}[ \t]*=.*$'
head = re.sub(pat, line, head, count=1, flags=re.M) if re.search(pat, head, re.M) else line + '\n' + head
open(dst, 'w').write(head + tail)
PY
  then rm -f "$tmp"; fail "$E_GENERIC" "failed to write $key into $file"; fi
  chown "$own" "$tmp" 2>/dev/null || true
  chmod 600 "$tmp"
  mv -f "$tmp" "$file"
}

# DIVE-2766: DECLARED channels are not BOUND channels.
#
# `channels:` on `info` is read straight out of the registry, so a box where
# every channel was REFUSED at runtime still prints
# `channels: telegram,dashboard (@bot)` beside `state: active`. That is accurate
# about what was declared and it is rendered in the grammar of an observation,
# which is how four consecutive red `telegram-roundtrip-openrouter` runs were
# triaged as credential routing while the agent had simply never bound a channel
# (DIVE-2765 / DIVE-2754). Same class as the DIVE-2362 send receipt: the field
# describes the CALL, not the delivery.
#
# What is measurable from here is the refusal, not the success. The gate is
# inside the Claude Code binary and it announces itself in the session's own
# output — `--channels ignored (…)` followed by one of the `Channels are not …`
# branches (`community/wiki/the-channels-gate-is-inside-claude-code-not-our-plugin-staging.md`).
# There is NO corresponding success banner in the binary (checked against
# 2.1.233), so this probe can prove REFUSED and can never prove BOUND.
#
# Hence three states and deliberately not two:
#   n/a       — nothing declared, so there is nothing to bind.
#   refused   — POSITIVE evidence: the refusal banner is in the pane.
#   unknown   — everything else, INCLUDING a clean capture. The banner prints at
#               session start and rolls off the scrollback, so "not found" is
#               not "bound". Reporting a clean capture as bound would rebuild
#               this ticket's defect one layer down.
# Never `bound`. An unprobeable state renders UNKNOWN, never silently as the
# declared value — the v0.16 "fails loud" direction, where NOT-REACHED is not a
# synonym for green.
#
# Emits `<state>|<detail>|<evidence>` on stdout and always exits 0: like every
# other probe on this command it degrades to a reported unknown, never a failed
# `info`.
# DIVE-3964 — the BRIDGE HANDSHAKE, and why it sits above the banner probe.
#
# `agent_channels_binding` below can prove `refused` and can never prove `bound`
# (its own header says why). That leaves `unknown` covering both "bound and
# working" and "silently deaf for two days" — DIVE-4036 was found by a human,
# not by this surface. A banner is a side effect of a session; a handshake is a
# fact the bridge asserts about ITSELF, on an interval, into a file. The
# load-bearing difference is AGE: an assertion that stopped being refreshed is
# positive evidence of a dead bridge, where a missing banner is evidence of
# nothing.
#
# The record is written by 5dive-plugins:plugins/telegram-codex/health.ts and
# `_channel_health_classify` is the shell PARITY of its `classifyHealth`. Two
# implementations of one decision is a cost paid deliberately: the CLI cannot
# import TypeScript, and the alternative — shelling out to bun on every `agent
# info` — makes a read-only survey depend on the runtime it is surveying. The
# format is versioned for exactly this reason: a schema this build does not know
# is REPORTED, never guessed at, so the two can ship on their own rails.
CODEX_HEALTH_SCHEMA=1
CODEX_HEALTH_REL=".codex/channels/dispatcher/health.json"

# _channel_health_readable <path> -> exit 0 when this caller can PROVE whether
# the record exists: the deepest ancestor it can see is one it may search, so a
# missing child really is missing. Exit 1 when the walk stops at a directory it
# cannot enter (a non-root seat reading another seat's 0700 `.codex`), or when
# the file is plainly there and still came back empty: then "absent" would be a
# guess (DIVE-7749).
_channel_health_readable() { # <path>
  local path="$1" d=""
  if [[ -e "$path" ]]; then [[ -r "$path" ]]; return; fi
  d="${path%/*}"
  while [[ -n "$d" && ! -e "$d" ]]; do d="${d%/*}"; done
  [[ -n "$d" ]] || d="/"
  [[ -d "$d" && -x "$d" ]]
}

# _channel_health_read <name> -> the raw record on stdout, empty when there is
# none. Three reads because the caller may be the agent itself, root, or a seat
# that can only reach the file through the agent's own uid. An empty answer is
# ABSENT only when the caller could have seen the file (exit 0); when it could
# not, the exit is 2 — "cannot read" and "absent" have different remedies, and
# only one of them is a restart (DIVE-7749).
_channel_health_read() { # <name>
  local name="$1"
  # Two `local`s on purpose (SC2318): the words of a single `local` are expanded
  # BEFORE any of its assignments take effect, so `${name}` in the same
  # statement reads the CALLER's `name` under bash's dynamic scoping — right by
  # accident today, silently wrong the moment a caller renames its variable.
  local path="/home/agent-${name}/${CODEX_HEALTH_REL}" raw=""
  raw=$(cat "$path" 2>/dev/null) || raw=""
  [[ -n "$raw" ]] || raw=$(sudo -n -u "agent-${name}" cat "$path" 2>/dev/null) || raw=""
  [[ -n "$raw" ]] || raw=$(sudo -n cat "$path" 2>/dev/null) || raw=""
  printf '%s' "$raw"
  [[ -n "$raw" ]] || _channel_health_readable "$path" || return 2
  return 0
}

# _channel_seat_service <name> <yes|no unit-active> <desiredState|""> -> yes|no|stopped
#
# DIVE-11952: a seat its owner turned off and a seat that crashed are both "not
# active", and only the crash is a fault. The registry's desiredState decides;
# where it was never recorded, a unit that will not start at boot is off on purpose.
_channel_seat_service() {
  local name="$1" active="${2:-no}" desired="${3:-}"
  [[ "$active" != yes ]] || { printf 'yes'; return 0; }
  case "$desired" in
    stopped) printf 'stopped'; return 0 ;;
    ""|-|null)
      if [[ "$(systemctl is-enabled "5dive-agent@${name}" 2>/dev/null)" == disabled ]]; then
        printf 'stopped'; return 0
      fi ;;
  esac
  printf 'no'
}

# _channel_health_classify <raw-json|""> <declared-csv> <yes|no|stopped service>
#                          [repair-attempts] [max-repairs] [now-epoch]
#
# Emits `<state>|<detail>|<repair>|<evidence>` and always exits 0 — a probe that
# fails an `info` is worse than one that reports what it could not read.
#
# States: bound (the TS `healthy`; named for the line it prints), absent, stale,
# mismatched, unbound, failed, stopped, n/a. Repairs: none | restart | report.
#
# ORDER IS THE SAFETY PROPERTY. Absent / wrong-schema / stale are settled BEFORE
# any field inside the record is believed, because a stale record's
# `"bound": true` is exactly the lie this ticket exists to stop reporting. And a
# restart is only ever offered for a cause a restart can plausibly fix: a named
# failure cause survives every restart, so it is reported instead.
_channel_health_classify() {
  local raw="${1:-}" declared="${2:-}" active="${3:-yes}"
  local attempts="${4:-0}" max="${5:-2}" now="${6:-}"
  [[ -n "$now" ]] || now=$(date +%s)
  case "$declared" in
    ""|none|null) printf 'n/a|||\n'; return 0 ;;
  esac
  local json="null"
  if [[ -n "$raw" ]]; then json=$(jq -c '.' <<<"$raw" 2>/dev/null) || json="null"; fi
  jq -rn \
    --argjson h "$json" --arg declared "$declared" --arg active "$active" \
    --argjson attempts "$attempts" --argjson max "$max" --argjson now "$now" \
    --argjson schema "$CODEX_HEALTH_SCHEMA" '
    def clean: gsub("[|\r\n\t]+"; " ");
    ($declared | split(",") | map(select(length > 0)) | unique) as $dec |
    ($attempts >= $max) as $spent |
    (if $spent then "report" else "restart" end) as $retry |
    def exhausted($d):
      if $spent then "\($d); \($attempts) restart(s) did not heal it — this needs a person, not another restart"
      else $d end;
    # The one line an operator acts on, carried beside every state so a `↳`
    # render never has to go back to the file.
    (if $h == null then "" else
      "bridge \($h.bridgeVersion // "?") · pid \($h.pid // "?") · queue \($h.queueDepth // 0) · in \($h.lastInboundAt // "never") · out \($h.lastOutboundAt // "never") · thread \($h.threadId // "none")\(if $h.active then " · turn \($h.active.turnId) from \($h.active.source)" else "" end)"
     end) as $ev |
    (if $h == null then null else
      (($h.updatedAt // "") | sub("\\.[0-9]+Z$"; "Z") | try fromdateiso8601 catch null)
     end) as $upd |
    (if $h == null then 0 else
      ([60, (((($h.heartbeatMs // 15000) | tonumber) / 1000) * 3)] | max | floor)
     end) as $win |
    (if $active == "stopped" then
       ["stopped", "the agent is stopped, so no channel bridge is expected until it is started", "none"]
     elif $h == null then
       (if $active != "yes" then
          ["absent", "no handshake and the agent service is not running — start the agent first", "none"]
        else
          ["absent", exhausted("the agent is running but its Codex channel bridge has never written a handshake — the bridge did not start"), $retry]
        end)
     elif (($h.schema // 0) != $schema) then
       ["absent", "handshake schema \($h.schema // "missing") is not readable by this build (expected \($schema)) — upgrade the CLI or the plugin", "report"]
     elif ($upd == null) then
       ["stale", "handshake has an unreadable updatedAt (\($h.updatedAt // "missing"))", "report"]
     elif (($now - $upd) > $win) then
       ["stale", exhausted("handshake last refreshed \($now - $upd)s ago, past its \($win)s window — the bridge is wedged or gone (pid \($h.pid // "?"))"), $retry]
     elif (($h.failure != null) and ($h.bound != true)) then
       ["failed", "\($h.failure.channel // "bridge"): \($h.failure.cause // "unnamed failure") (at \($h.failure.at // "unknown time"))", "report"]
     elif ($h.bound != true) then
       ["unbound", exhausted("the bridge is running but has no live Codex thread — the app-server handshake has not completed"), $retry]
     elif ((($h.listening // []) | unique) != $dec) then
       (($dec - (($h.listening // []) | unique)) as $missing |
        ((($h.listening // []) | unique) - $dec) as $extra |
        ([ (if ($missing | length) > 0 then "declared but not listening: \($missing | join(","))" else empty end),
           (if ($extra   | length) > 0 then "listening but not declared: \($extra   | join(","))" else empty end) ] | join("; ")) as $parts |
        (if $h.failure then " (last failure — \($h.failure.channel // "bridge"): \($h.failure.cause // "unnamed"))" else "" end) as $cause |
        ["mismatched", exhausted("\($parts)\($cause)"),
         (if $h.failure then "report" else $retry end)])
     else
       ["bound", "listening on \((($h.listening // []) | join(",")))\(if $h.active then ", turn \($h.active.turnId) from \($h.active.source)" else "" end)\(if (($h.queueDepth // 0) > 0) then ", \($h.queueDepth) queued" else "" end)", "none"]
     end) as $v |
    [($v[0] | clean), ($v[1] | clean), ($v[2] | clean), ($ev | clean)] | join("|")
  ' 2>/dev/null || printf 'unknown|the channel handshake could not be classified (jq failed)|report|'
}

# agent_channel_handshake <name> <declared-csv> <type> [active] [attempts] [max]
#
# The reader the other surfaces call. ABSENCE IS ONLY EVIDENCE WHEN THE THING
# WAS EXPECTED: a claude seat runs no Codex bridge, so a missing record there is
# not a defect and this returns empty, leaving the banner probe to answer. A
# record that EXISTS is believed whatever the registry calls the seat — positive
# evidence outranks a label.
agent_channel_handshake() {
  local name="$1" declared="${2:-}" type="${3:-}" active="${4:-yes}"
  local attempts="${5:-0}" max="${6:-2}" raw="" rc=0
  case "$declared" in
    ""|none|null) return 0 ;;
  esac
  raw=$(_channel_health_read "$name") || rc=$?
  if [[ -z "$raw" && "$type" != "codex" ]]; then return 0; fi
  # DIVE-7749: the record may exist where this caller cannot look. Say so, the
  # same way the tmux probe below does, and offer no repair: restarting a seat
  # because its file is private fixes nothing.
  if [[ -z "$raw" && "$rc" == 2 && "$active" != stopped ]]; then
    printf 'unknown|the Codex bridge handshake is not readable from this seat; run this as root on the box|none|\n'
    return 0
  fi
  local verdict
  verdict=$(_channel_health_classify "$raw" "$declared" "$active" "$attempts" "$max")
  # DIVE-11297: on a seat that is not Codex, only a LIVE record is evidence. A
  # seat moved off Codex keeps the last one its old bridge wrote; read as "wedged
  # or gone", it marked a healthy Claude seat deaf and offered it a restart.
  if [[ -n "$type" && "$type" != codex ]]; then
    case "${verdict%%|*}" in stale|absent|unknown|stopped) return 0 ;; esac
  fi
  printf '%s' "$verdict"
}

agent_channels_binding() { # agent_channels_binding <name> <declared> [type] [active]
  local name="$1" declared="$2" type="${3:-}" active="${4:-yes}" pane="" line="" hs=""
  case "$declared" in
    ""|none|null) printf 'n/a||\n'; return 0 ;;
  esac
  # DIVE-3964: the handshake first, because it is the only reading that can say
  # BOUND. It answers only when there is a record (or when one was expected and
  # is missing); everything else still falls through to the banner below, which
  # remains the only probe that works for a runtime with no bridge.
  hs=$(agent_channel_handshake "$name" "$declared" "$type" "$active" || true)
  if [[ -n "$hs" ]]; then
    # <state>|<detail>|<repair>|<evidence> -> <state>|<detail>|<evidence>:
    # `repair` is for the supervisor, not for a printed line.
    local _s _d _e
    _s="${hs%%|*}"; _d="${hs#*|}"; _d="${_d%%|*}"; _e="${hs##*|}"
    printf '%s|%s|%s\n' "$_s" "$_d" "$_e"
    return 0
  fi
  # Same instrument the runtime commands use (cmd_agent_runtime.sh). A missing
  # session, a denied sudo and an absent tmux are one answer here — unknown —
  # and the detail says which, because "cannot probe" and "probed clean" have
  # completely different remedies and render identically otherwise.
  if ! sudo -n -u "agent-${name}" tmux has-session -t "agent-${name}" 2>/dev/null; then
    printf 'unknown|no readable tmux session for agent-%s (not running, or this caller cannot read it) — run this as root on the box|\n' "$name"
    return 0
  fi
  pane=$(sudo -n -u "agent-${name}" tmux capture-pane -t "agent-${name}" -p -J -S -2000 2>/dev/null) || pane=""
  if [[ -z "$pane" ]]; then
    printf 'unknown|tmux capture-pane returned nothing for agent-%s|\n' "$name"
    return 0
  fi
  # Match the FAMILY, not one branch: the binary picks between several
  # `Channels are not …` endings (capability / third-party / org policy) and it
  # gained a new one between 2.1.222 and 2.1.233, so pinning the exact sentence
  # would have gone quietly blind on an upgrade.
  # `Channels are not …` is preferred over `--channels ignored` when both are in
  # the pane (they print as a pair): the second line names WHICH branch of the
  # gate fired, and the branch is the whole diagnosis. Taking whichever came
  # first would have surfaced the line that says only "something was ignored".
  line=$(grep -m1 -E 'Channels are not ' <<<"$pane" 2>/dev/null) || line=""
  [[ -n "$line" ]] || line=$(grep -m1 -E 'channels ignored' <<<"$pane" 2>/dev/null) || line=""
  if [[ -n "$line" ]]; then
    # Trim to keep one banner line on one output line.
    line="${line//|/ }"
    printf 'refused|the session announced the channel gate|%s\n' "$(printf '%s' "$line" | tr -d '\r' | cut -c1-160)"
    return 0
  fi
  printf 'unknown|no refusal banner in the last 2000 lines of the pane — the banner prints at session start and rolls off, so this is NOT evidence the channels bound|\n'
  return 0
}

# Single-agent detail: registry identity/config + live systemd state, plus the
# resolved coding-CLI version and selected model. Added so each fork's /status
# reads one uniform source (cliName/cliVersion/model) instead of shelling each
# runtime's config itself — the version/model live in different files per type
# and the binaries aren't on the agent user's PATH.
cmd_info() {
  ensure_state_ro   # read-only: agent info must work for non-root / standard-isolation agents
  local name=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -*) fail "$E_USAGE" "unknown flag: $1" ;;
      *)  [[ -z "$name" ]] && name="$1" || fail "$E_USAGE" "extra arg: $1" ;;
    esac
    shift
  done
  [[ -n "$name" ]] || fail "$E_USAGE" "usage: 5dive agent info <name> [--json]"
  require_agent "$name"

  local reg
  reg=$(registry_read)

  local svc="5dive-agent@${name}"
  local active enabled
  active=$(systemctl is-active "$svc" 2>/dev/null || true)
  enabled=$(systemctl is-enabled "$svc" 2>/dev/null || true)

  local type
  type=$(jq -r --arg n "$name" '.agents[$n].type' <<<"$reg")

  local cli_version model effort live_model="" approval_policy="" sandbox_mode="" config_source=""
  cli_version=$(resolve_cli_version "$type")
  # `|| true`: a best-effort per-agent config read must never abort `info` under
  # `set -e` when the file is absent (e.g. --defer-auth agy pre-boot — DIVE-230).
  model=$(resolve_agent_model "$type" "$name" || true)
  effort=$(resolve_agent_effort "$type" "$name" || true)
  if [[ "$type" == "codex" ]]; then
    approval_policy=$(resolve_codex_setting "$name" approval_policy || true)
    sandbox_mode=$(resolve_codex_setting "$name" sandbox_mode || true)
    config_source="/home/agent-${name}/.codex/config.toml"
  elif [[ "$type" == "antigravity" && -z "$model" ]]; then
    live_model=$(resolve_antigravity_live_model "$name" || true)
  fi

  # DIVE-3113: for openclaw, an absent model is not a neutral "unset" — it is a
  # SILENT SWITCH TO A DIFFERENT PROVIDER. openclaw model ids are
  # `<provider>/<model>`, so with no pin it uses its built-in default, whose
  # prefix names a vendor we hold no credential for, and the BYO key sitting
  # right there on disk is never offered. The whole of DIVE-3112 was two hours
  # spent on a valid key because every check that asked "is the key there?"
  # passed. `model: —` was printed and read as cosmetic. Name it instead.
  local oc_unpinned=0
  if [[ "$type" == "openclaw" && -z "$model" ]]; then
    local _oc_prof _oc_auth=""
    _oc_prof=$(jq -r --arg n "$name" '.agents[$n].authProfile // ""' <<<"$reg")
    if [[ -n "$_oc_prof" ]]; then
      _oc_auth=$(profile_type_auth_path "$_oc_prof" openclaw 2>/dev/null) || _oc_auth=""
    fi
    # DIVE-3834: the default-home seat needs the same layout ladder the
    # profile-scoped one gets. TYPE_AUTH names the pre-2026.8.1 sqlite, which
    # 2026.8.1 creates and leaves empty, so `-s` read false and this warning —
    # the whole of DIVE-3112 — was silently suppressed on exactly the seats that
    # need it. profile_type_auth_path '' openclaw returns the proven rung, or
    # the constant unchanged when no rung proves a credential.
    if [[ -z "$_oc_auth" ]]; then
      _oc_auth=$(profile_type_auth_path "" openclaw 2>/dev/null) || _oc_auth=""
    fi
    [[ -n "$_oc_auth" ]] || _oc_auth="${TYPE_AUTH[openclaw]}"
    [[ -s "$_oc_auth" ]] && oc_unpinned=1
  fi

  # DIVE-2079: measure the ENFORCED sudo grant so `info` reports what this agent
  # can actually do, not only the label the registry stores. See
  # agent_sudo_grant/classify_sudo_grant in cmd_agent_create.sh for the classes
  # and for why the two can disagree. `|| true`: an unmeasurable grant is a
  # reported `unknown`, never a failed `info`.
  local grant grant_class grant_runas grant_extra grant_implied grant_english
  grant=$(agent_sudo_grant "agent-${name}" || true)
  [[ -n "$grant" ]] || grant="unknown|-|0"
  grant_class="${grant%%|*}"
  grant_runas="${grant#*|}"; grant_runas="${grant_runas%%|*}"
  grant_extra="${grant##*|}"
  grant_implied=$(isolation_implied_by_grant "$grant_class")
  grant_english=$(sudo_grant_english "$grant_class")

  # DIVE-3274: the OUTPUT overlay. `state:` below reports systemd + the registry
  # — both LIVENESS labels — and a seat that is up, reachable and closing
  # nothing prints identically to a working one. That is exactly what happened
  # to dev3 for four days (DIVE-3272), and this is the surface people type. See
  # sup_info_for_agent in cmd_supervisor.sh for why one half of the overlay is
  # measured here and the other is inherited with its age attached. `|| true`:
  # the overlay is best-effort like every other probe on this command — an
  # unreadable store degrades to `unobserved`, never to a failed `info`.
  # DIVE-2766: measure the channel BINDING beside the declared value. See
  # agent_channels_binding for why this can report REFUSED and can never report
  # BOUND, and why a clean capture is `unknown` rather than a green.
  local _chan_declared _cb _cb_state _cb_detail _cb_evidence
  _chan_declared=$(jq -r --arg n "$name" '.agents[$n].channels // "none"' <<<"$reg")
  _cb=$(agent_channels_binding "$name" "$_chan_declared" \
        "$(jq -r --arg n "$name" '.agents[$n].type // ""' <<<"$reg")" \
        "$(_channel_seat_service "$name" "$([[ "$active" == "active" ]] && echo yes || echo no)" \
             "$(jq -r --arg n "$name" '.agents[$n].desiredState // ""' <<<"$reg")")" || true)
  [[ -n "$_cb" ]] || _cb='unknown|channel binding probe did not run|'
  _cb_state="${_cb%%|*}"
  _cb_detail="${_cb#*|}"; _cb_detail="${_cb_detail%%|*}"
  _cb_evidence="${_cb##*|}"

  local sup
  sup=$(sup_info_for_agent "$name" 2>/dev/null || true)
  [[ -n "$sup" ]] || sup='{"output":"unknown","transacting":null,"classification":"unobserved","verdict":null,"stateNote":"output unknown — the task store was not readable from here","line":"unobserved — the task store was not readable from here","note":"store unreadable"}'

  # DIVE-4032: info used to omit auth entirely, then lead with raw systemd
  # `active / enabled`. That made the drill-down less truthful than the survey
  # and hid the exact condition an operator was drilling into. Use the same
  # credential instrument as `agent list`, plus the persisted boot verdict, and
  # let either one veto liveness in the primary operational state.
  local _info_prof _ha _ha_state _ha_exp _ha_refresh _hs _hs_state _hs_reason _op_state _auth_line
  _info_prof=$(jq -r --arg n "$name" '.agents[$n].authProfile // ""' <<<"$reg")
  _ha=$(agent_auth_health "$type" "$_info_prof" "$name" || true)
  # DIVE-7118: what the account said, for the warning below.
  local _ha_refusal=""
  [[ "${_ha%%|*}" == refused || "${_ha%%|*}" == failing || "${_ha%%|*}" == content-refused || "${_ha%%|*}" == cannot-send ]] \
    && { _ha_refusal=$(seat_account_refusal "$name" "$(seat_started_epoch "$name")" 2>/dev/null) || _ha_refusal=""; }
  [[ -n "$_ha" ]] || _ha='unknown|-|false'
  _ha_state="${_ha%%|*}"
  _ha_exp="${_ha#*|}"; _ha_exp="${_ha_exp%%|*}"
  _ha_refresh="${_ha##*|}"
  _hs=$(_agent_startup_credential_health "$name" || true)
  [[ -n "$_hs" ]] || _hs='unknown|credential-start health probe did not run'
  _hs_state="${_hs%%|*}"
  _hs_reason="${_hs#*|}"
  # DIVE-4342: the auth account's measured usage, joined in the drill-down too.
  local _iq="" _iq_state="unmeasured" _iq_win="" _iq_pct="" _iq_reset="" _iq_age="" _iq_note=""
  if declare -f quota_wall_account >/dev/null 2>&1; then
    _iq=$(quota_wall_account "$_info_prof")
    IFS=$'\037' read -r _iq_state _iq_win _iq_pct _iq_reset _iq_age _iq_note <<<"$_iq"
    [[ -n "$_iq_state" ]] || _iq_state="unmeasured"
  fi
  _op_state=$(_agent_operational_state "${active:-unknown}" "$_ha_state" "$_hs_state" "$sup" "$_iq_state")
  _auth_line=$(_agent_auth_display "$_ha_state" "$_ha_exp" "$_ha_refresh")

  # DIVE-7747: the account the registry names vs the one the seat's files boot
  # on. A rotation that moved the registry alone left three seats walled until
  # their weekly reset while every surface printed the registry's account.
  # DIVE-7861: rc 1 (drift) and rc 2 (unreadable) are ANSWERS, not failures.
  # A bare `_pd=$(…); case $?` let `set -e` end the run on rc 1 before `case`
  # read it, so the one surface meant to show drift died on every drifted seat.
  local _pd="" _pd_state="unmeasured" _pdrc=0
  if declare -F agent_profile_drift >/dev/null 2>&1; then
    _pd=$(agent_profile_drift "$name" "$_info_prof") || _pdrc=$?
    case $_pdrc in
      0) _pd_state="agrees" ;; 1) _pd_state="drift" ;; *) _pd_state="unmeasured"; _pd="" ;;
    esac
  fi
  local obj
  obj=$(jq -c \
    --arg pdState "$_pd_state" --arg pdDetail "$_pd" \
    --argjson sup "$sup" \
    --arg qState "$_iq_state" --arg qWin "$_iq_win" --arg qPct "$_iq_pct" \
    --arg qReset "$_iq_reset" --arg qNote "$_iq_note" \
    --arg n "$name" \
    --arg grantClass "$grant_class" \
    --arg grantRunas "$grant_runas" \
    --arg grantExtra "$grant_extra" \
    --arg grantImplied "$grant_implied" \
    --arg grantEnglish "$grant_english" \
    --arg default_wd "$DEFAULT_WORKDIR" \
    --arg active "${active:-unknown}" \
    --arg enabled "${enabled:-unknown}" \
    --arg cliName "$type" \
    --arg cliVersion "$cli_version" \
    --arg model "$model" \
    --arg liveModel "$live_model" \
    --arg effort "$effort" \
    --arg approval "$approval_policy" --arg sandbox "$sandbox_mode" --arg configSource "$config_source" \
    --arg ocUnpinned "$oc_unpinned" \
    --arg cbState "$_cb_state" \
    --arg cbDetail "$_cb_detail" \
    --arg cbEvidence "$_cb_evidence" \
    --arg haState "$_ha_state" --arg haExp "$_ha_exp" --arg haRefresh "$_ha_refresh" \
    --arg haRefusal "$_ha_refusal" \
    --arg hsState "$_hs_state" --arg hsReason "$_hs_reason" --arg opState "$_op_state" \
    --arg authLine "$_auth_line" \
    "$_AGENT_HB_FRESH_WHY_DEF"'.agents[$n] as $a | {
      name: $n,
      type: $a.type,
      # DIVE-2766: `channels` is the DECLARED value and always was. It keeps its
      # name and its shape so no consumer breaks, but it is no longer the only
      # channel field on this record, and `channelsBinding` below is the one that
      # answers the question a reader of `channels` thought they were asking.
      channels: ($a.channels // "none"),
      channelsDeclared: ($a.channels // "none"),
      channelsBinding: {
        state: $cbState,
        # `measured` is true ONLY for a positive refusal. `n/a` measured nothing
        # (there was nothing to measure) and `unknown` measured nothing either;
        # collapsing those into a true would hand a consumer the same false
        # confidence in JSON that the printed line used to hand a human.
        # DIVE-3964: `measured` is true for any POSITIVE reading — the refusal
        # banner, or a handshake the bridge actually wrote. It stays false for
        # `n/a`, `unknown` and `absent`, which measured nothing; collapsing
        # those into a true would hand a consumer the same false confidence in
        # JSON that the printed line used to hand a human.
        measured: ($cbState == "refused" or ($cbState | IN("bound","stale","mismatched","unbound","failed"))),
        detail: (if $cbDetail == "" then null else $cbDetail end),
        evidence: (if $cbEvidence == "" then null else $cbEvidence end)
      },
      workdir: ($a.workdir // $default_wd),
      authProfile: ($a.authProfile // null),
      # DIVE-7747: agrees | drift | unmeasured (files unreadable to this caller).
      authProfileOnDisk: {state: $pdState, detail: (if $pdDetail == "" then null else $pdDetail end)},
      botUsername: ($a.botUsername // null),
      isolation: ($a.isolation // "admin"),
      # DIVE-2079: `isolation` above is the stored LABEL (and `// "admin"` means
      # a legacy agent with no field at all still reads `admin`); `sudo` below is
      # the MEASURED grant. `diverges` is true when they disagree, which is the
      # whole point of reporting both.
      isolationLabelled: ($a.isolation != null),
      sudo: {
        grant: $grantClass,
        runas: $grantRunas,
        scope: $grantEnglish,
        # DIVE-2098: null, never a class, when the grant was not measured.
        # `grant`/`scope` above already say "unknown"/"not measurable from
        # here"; the whole vocabulary of THIS field is definite privilege classes,
        # so there is no honest string for it and null is the only value a
        # consumer cannot mistake for a measurement. Guarded HERE as well as in
        # isolation_implied_by_grant so a future caller that re-derives the
        # value cannot reintroduce the confident wrong answer.
        impliedIsolation: (if $grantClass == "unknown" then null else $grantImplied end),
        measured: ($grantClass != "unknown"),
        extraEntries: ($grantExtra == "1"),
        diverges: (
          $grantClass != "unknown"
          and $grantImplied != ($a.isolation // "admin")
        )
      },
      heartbeat: ($a.heartbeat // null | hb_fresh_why_fix($n)),
      createdAt: $a.createdAt,
      active: $active,
      enabled: $enabled,
      operationalState: $opState,
      health: {
        auth: {state: $haState,
               expiresAt: (if $haExp == "-" then null else ($haExp | tonumber | todate) end),
               refreshable: ($haRefresh == "true"),
               refusal: (if $haRefusal == "" then null else $haRefusal end)},
        startup: {state: $hsState,
                  reason: (if $hsReason == "" then null else $hsReason end)},
        quota: {state: $qState,
                window: (if $qWin == "" then null else $qWin end),
                pct: (if $qPct == "" then null else ($qPct | tonumber? // null) end),
                resetsAt: (if $qReset == "" then null else $qReset end),
                note: (if $qNote == "" then null else $qNote end)}
      },
      cliName: $cliName,
      cliVersion: (if $cliVersion == "" then null else $cliVersion end),
      model: (if $model == "" then null else $model end),
      liveModel: (if $liveModel == "" then null else $liveModel end),
      effort: (if $effort == "" then null else $effort end),
      modelMode: ($a.modelMode // "manual"),
      approvalPolicy: (if $approval == "" then null else $approval end),
      sandboxMode: (if $sandbox == "" then null else $sandbox end),
      configSource: (if $configSource == "" then null else $configSource end),
      # DIVE-3113: true == an openclaw agent holding a BYO credential with no
      # model pin, i.e. running on the built-in openclaw default and therefore
      # on a provider whose key it does not have. (No apostrophes in this jq
      # program: it is a single-quoted bash string, so one would end it.)
      modelUnpinnedWithCreds: ($ocUnpinned == "1"),
      # DIVE-3274: whether this seat is PRODUCING, alongside the liveness fields
      # above. `active`/`enabled` answer "is it up", `supervisor.output` answers
      # "does anything come out" — the question no signal on this command asked
      # before, and the one a dark seat passes every other check on.
      supervisor: $sup
    }' <<<"$reg")

  if (( JSON_MODE )); then
    jq -cn --argjson d "$obj" '{ok:true, data:$d}'
  else
    jq -r --arg authLine "$_auth_line" '
      "name:        \(.name)",
      "type:        \(.type)",
      "cli:         \(.cliName) \(.cliVersion // "unknown")",
      "model:       \(.model // (if .modelUnpinnedWithCreds then "— UNPINNED (see warning below)" else "—" end))\(if .effort then " · effort \(.effort)" else "" end)",
      (if .type == "codex" then "policy:      \(.approvalPolicy // "—") · sandbox \(.sandboxMode // "—")\nsource:      \(.configSource // "—")" else empty end),
      # DIVE-2766: the word DECLARED is the fix. It is what this line always
      # reported and never said, and the `bound:` line under it is what the
      # reader was actually after.
      "channels:    \(.channels)\(if .botUsername then " (@\(.botUsername))" else "" end)\(if .channelsBinding.state == "n/a" then "" else " — DECLARED (registry)" end)",
      (if .channelsBinding.state == "n/a" then empty else
        "bound:       \(if .channelsBinding.state == "refused" then "NO — REFUSED at runtime"
                          elif .channelsBinding.state == "bound" then "YES — \(.channelsBinding.detail) (bridge handshake, fresh)"
                          elif .channelsBinding.state == "stale" then "NO — \(.channelsBinding.detail)"
                          elif .channelsBinding.state == "mismatched" then "PARTIAL — \(.channelsBinding.detail)"
                          elif .channelsBinding.state == "unbound" then "NO — \(.channelsBinding.detail)"
                          elif .channelsBinding.state == "failed" then "NO — \(.channelsBinding.detail)"
                          elif .channelsBinding.state == "stopped" then "no — \(.channelsBinding.detail)"
                          elif .channelsBinding.state == "absent" then "unknown — \(.channelsBinding.detail)"
                          else "unknown — \(.channelsBinding.detail // "not probeable from here")" end)\(if .channelsBinding.evidence then "\n             ↳ \(.channelsBinding.evidence)" else "" end)"
       end),
      "profile:     \(.authProfile // "-")\(if .authProfileOnDisk.state == "drift" then " — DRIFT: \(.authProfileOnDisk.detail)" else "" end)",
      "auth:        \($authLine)",
      "startup:     \(.health.startup.state)\(if .health.startup.reason then " — \(.health.startup.reason)" else "" end)",
      "workdir:     \(.workdir)",
      "isolation:   \(.isolation) (label\(if .isolationLabelled then "" else ", defaulted — unset in registry" end))",
      "sudo:        \(if .sudo.measured then "\(.sudo.grant) — \(.sudo.scope); runas \(.sudo.runas)" else "unknown — not measurable from here; run `sudo -n -l` as agent-\(.name), or re-run this as root" end)\(if .sudo.extraEntries then " (+ entries this CLI did not write)" else "" end)",
      "state:       \(.operationalState) · process \(.active) / \(.enabled) · \(.supervisor.stateNote)",
      "quota:       \(if .health.quota.state == "exhausted" then "EXHAUSTED — account at \(.health.quota.pct)% of its \(.health.quota.window) limit\(if .health.quota.resetsAt then ", resets \(.health.quota.resetsAt)" else "" end)" elif .health.quota.state == "clear" then "clear (account at \(.health.quota.pct // "?")% of its \(.health.quota.window // "?") limit)" else "unmeasured\(if .health.quota.note then " — \(.health.quota.note)" else "" end)" end)",
      "output:      \(.supervisor.note)",
      "supervisor:  \(.supervisor.line)",
      "created:     \(.createdAt // "unknown")",
      # DIVE-3274: leads with the QUEUE, not the seat symptom — the entire cost
      # of the DIVE-3272 incident was the 20 rows stacked behind a seat nobody
      # knew was dark, and the seat itself, by construction, cannot read this.
      (if .supervisor.verdict then
         "\nWARNING: this seat is UP and REACHABLE but NOT TRANSACTING (\(.supervisor.verdict)): \(.supervisor.note). Whatever is queued behind it is not moving. The `state:` line above and every other liveness signal (unit / tmux / poller / registry label) read healthy — that agreement is the DIVE-3272 defect, not evidence against this line. Check model capacity (auth-profile, quota reset) and reassign or park the queue: 5dive task ls --assignee=\(.name)"
       else empty end),
      (if .health.quota.state == "exhausted" then
         "\nWARNING: this seat CANNOT EXECUTE A SINGLE TOKEN. Its auth account \(.authProfile // "?") is at \(.health.quota.pct)% of its \(.health.quota.window) rate limit\(if .health.quota.resetsAt then " and does not reset until \(.health.quota.resetsAt)" else "" end). The process is \(.active), the credential parses, and neither fact matters until the window turns over — this is the one measurement that decides whether the seat can work, and before DIVE-4342 none of `agent list`, `liveness` or `supervisor` consulted it. Move the seat to an account with headroom (`sudo 5dive account usage` to find one, then `5dive agent config set auth-profile=<name> --agent=\(.name)`) or reassign what is queued behind it: 5dive task ls --assignee=\(.name)"
       else empty end),
      (if .authProfileOnDisk.state == "drift" then
         "\nWARNING: this seat is NOT on the account the registry names (\(.authProfileOnDisk.detail)). Its next start boots on the env file and link, and usage, cooldowns and rotation reason about the registry one. Re-set the account to make all three agree and restart it: 5dive agent set-account \(.name) \(.authProfile // "default") (DIVE-7747)."
       else empty end),
      (if .health.auth.state == "refused" then
         "\nWARNING: this seat CANNOT ANSWER: its own last turn was refused by its AI account (\(.health.auth.refusal // "refused")). The credential file is present, so every file check reads ok, and a headless probe can still pass on an account that refuses the interactive client the seat runs. Fix the account (add credit, or set a new key with `5dive agent auth set`), which restarts the seat and clears this line (DIVE-7118)."
       else empty end),
      (if .health.auth.state == "cannot-send" then
         "\nWARNING: this seat CANNOT SEND A MESSAGE: \(.health.auth.refusal // "its AI package is missing"). It starts, its credential is present, and it drops every message with \"Your message was not sent\" (DIVE-7373)."
       else empty end),
      (if .health.auth.state == "content-refused" then
         "\nWARNING: the CONVERSATION on this seat KEEPS BEING REFUSED by the AI safety filter: \(.health.auth.refusal // "its recent turns were refused"). Its login works, so signing in again changes nothing. Restart it to start a new conversation: 5dive agent restart \(.name) (DIVE-7527)."
       else empty end),
      (if .health.auth.state == "failing" and ((.health.auth.refusal // "") | startswith("Anthropic needs to verify")) then
         "\nWARNING: this seat CANNOT ANSWER. \(.health.auth.refusal) (signing in again does not help): the owner of the account completes the check with Anthropic, and the seat answers on its next turn. Until then, move the seat to another login: 5dive agent recover \(.name) --to=<login> (DIVE-11957)."
       elif .health.auth.state == "failing" then
         "\nWARNING: the login this seat runs on is STUCK: \(.health.auth.refusal // "its recent turns failed"). Every wake stops with no reply, though the process runs and the credential file is present. Sign the login \(.authProfile // "(the shared box login)") in again, or move the seat to another login and restart it: 5dive agent recover \(.name) --to=<login> (DIVE-7118)."
       else empty end),
      (if (.health.auth.state == "needs_login" or .health.auth.state == "expired" or .health.startup.state == "degraded") then
         "\nWARNING: this seat is DEGRADED: the process is \(.active), but its provider credential is not usable. Repair with `5dive agent auth status --agent=\(.name)` followed by the appropriate `5dive agent auth start ...`, then restart the seat."
       else empty end),
      (if (.channelsBinding.state | IN("stale","unbound","failed","mismatched")) then
         "\nWARNING: this agent DECLARES channels (\(.channelsDeclared)) and its own channel bridge says they are NOT all carrying messages: \(.channelsBinding.detail). Unlike every liveness line above, this is an assertion the bridge makes about itself, so a healthy unit and a live tmux session are not evidence against it (DIVE-3964). \(if .channelsBinding.evidence then "Last seen: \(.channelsBinding.evidence). " else "" end)Repair: 5dive agent restart \(.name) — and if this line survives a restart, the cause named above is not one a restart can fix."
       else empty end),
      (if .channelsBinding.state == "refused" then
         "\nWARNING: this agent DECLARES channels (\(.channelsDeclared)) and its session REFUSED them. It cannot receive or reply on any of them, however healthy every other line above looks — the registry, the unit and the bot username are all still correct, which is exactly why this reads as paired. The gate is inside the coding-CLI binary, not our plugin staging, so re-running `agent create` or re-installing the plugins will not move it (DIVE-2765). Do not attribute an unanswered message or a red round-trip on this agent to credential routing until this line is clear."
       else empty end),
      (if .modelUnpinnedWithCreds then
         "\nWARNING: this openclaw agent has a credential on disk and NO model pin. That is not a neutral default — openclaw model ids are `<provider>/<model>`, so with nothing pinned it uses its built-in default, whose provider prefix is not the one you configured. It will consult a credential that does not exist and return HTTP 401 while your key sits unused (DIVE-3112). Repair: sudo 5dive agent auth set openclaw --provider=<provider> --api-key=<key> --auth-profile=\(.authProfile // "<profile>") --model=<provider>/<model>"
       else empty end),
      (if .sudo.diverges then
         "\nWARNING: the label and the enforced grant DISAGREE. Label \"\(.isolation)\" describes \(if .isolation == "beyond-admin" then "any command as any user" elif .isolation == "admin" then "the 5dive CLI as root" elif .isolation == "standard" then "a few named 5dive subcommands only" else "no sudo" end); the enforced grant is \(.sudo.grant) (\(.sudo.scope), runas \(.sudo.runas)). Trust the grant, not the label. Install/upgrade reconciles only clean 5dive-managed standard grants; custom, missing, admin and root-all policies stay untouched and need an operator decision."
       else empty end)
    ' <<<"$obj"
  fi
}
