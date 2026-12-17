# shellcheck shell=bash
# -------- antigravity quota — Google Antigravity plan limits (5h / weekly) ----
#
# DIVE-10825. Every quota surface on the box reads `usage_read_ratelimits`
# ({asOf, fiveHourPct, fiveResetsAt, sevenDayPct, sevenResetsAt}): Claude from
# `~/.claude/statusline-last.json`, Codex from its session rollout
# (src/lib/codex_quota.sh). Antigravity seats never write either, so an
# Antigravity account showed `- - -` in `5dive account usage`, blank limits on
# the app's AI tab, and `unknown` in limit alerts (`src/lib/limit_alerts.sh`,
# which already brands `antigravity` as Gemini).
#
# Antigravity's native CLI exposes the account's live buckets directly via
# `agy --log-file /dev/null usage --json`:
#   .command.data.groups[] -> {name, buckets: [{id, window, remaining_fraction, reset_time}]}
#   - "Gemini Models"         (gemini-5h, gemini-weekly)
#   - "Claude and GPT models" (3p-5h, 3p-weekly)
#
# `remaining_fraction` (0..1 remaining) converts to the USED percentage (0..100)
# that `account usage`, `quota_wall.sh`, `pace.sh`, `limit_alerts.sh`, Telegram
# `/usage`, and the app AI tab (`100 - Math.round(pct)`) all share.
#
# PRIVILEGE & CACHING:
#   * `agy` refreshes its own OAuth token in `$HOME/.gemini/antigravity-cli/`.
#     Never invoke it as root with a seat's HOME — drop to `agent-<seat>` via
#     `sudo -n -u agent-<seat> -H`, so token ownership stays with the seat.
#   * One `agy usage --json` round-trip takes ~1.5-2s. Cache each seat's parsed
#     reading for ANTIGRAVITY_QUOTA_CACHE_TTL (default 180s, well inside the
#     600s HEADROOM_FRESH_SECS / QUOTA_SNAPSHOT_MAX_AGE fence) so repeated reads
#     within one heartbeat tick or UI load don't stall or hammer Google.
#   * Cache invalidates early when a cached window's reset time has passed OR
#     when the seat was re-bound to another account since the cached `asOf`.
#   * A failed fetch emits nothing (never fabricates 0% and never stamps an old
#     reading with `now`), so `account_usage_rows` falls back to its remembered
#     reading honestly.

ANTIGRAVITY_QUOTA_CACHE_DIR="${ANTIGRAVITY_QUOTA_CACHE_DIR:-${STATE_DIR:-/var/lib/5dive}/antigravity-quota}"
ANTIGRAVITY_QUOTA_CACHE_TTL="${ANTIGRAVITY_QUOTA_CACHE_TTL:-180}"
ANTIGRAVITY_QUOTA_TIMEOUT="${ANTIGRAVITY_QUOTA_TIMEOUT:-10}"
# Test seam: function/command invoked as `"$ANTIGRAVITY_QUOTA_CMD" "$agent" "$home"`,
# printing `agy usage --json` output on stdout. Unset in production.
ANTIGRAVITY_QUOTA_CMD="${ANTIGRAVITY_QUOTA_CMD:-}"

# antigravity_seat_model <home> — configured model id from the seat's
# settings.json, or nothing when absent/unreadable.
antigravity_seat_model() {
  local f="${1:-}/.gemini/antigravity-cli/settings.json"
  [[ -n "${1:-}" && -r "$f" ]] || return 0
  jq -r '.model // empty' "$f" 2>/dev/null || true
}

# antigravity_quota_parse <now_epoch> [model] — PURE (JSON on stdin).
# Converts `agy usage --json` stdout into the `usage_read_ratelimits` shape:
#   {"asOf":N,"source":"antigravity-usage","fiveHourPct":N,"fiveResetsAt":N|null,"sevenDayPct":N,"sevenResetsAt":N|null}
# Emits nothing when the payload is malformed, unsuccessful, or carries neither
# a 5h nor a weekly remaining_fraction.
antigravity_quota_parse() {
  local now="${1:-}" model="${2:-}" group_hint="gemini"
  [[ "$now" =~ ^[0-9]+$ ]] || now=$(date +%s)
  case "${model,,}" in
    claude*|gpt*|o1*|o3*|o4*) group_hint="3p" ;;
  esac
  jq -c --argjson now "$now" --arg hint "$group_hint" '
    def to_epoch:
      if . == null then null
      elif type == "number" then floor
      elif type == "string" and length > 0 then
        (try (sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) catch null)
      else null end;
    def used_pct:
      if type != "number" then null
      else (((1 - .) * 100) | round | if . < 0 then 0 elif . > 100 then 100 else . end) end;
    def pick_group($gs; $h):
      if $h == "3p" then
        (first($gs[] | select(((.buckets // []) | any((.id // "") | startswith("3p-")))
                              or ((.name // "") | test("claude|gpt"; "i")))) // $gs[0])
      else
        (first($gs[] | select(((.buckets // []) | any((.id // "") | startswith("gemini-")))
                              or ((.name // "") | test("gemini"; "i")))) // $gs[0])
      end;
    select(type == "object")
    | select((.status // "SUCCESS") == "SUCCESS")
    | (.command.data.groups // []) as $gs
    | select(($gs | type) == "array" and ($gs | length) > 0)
    | pick_group($gs; $hint) as $g
    | ($g.buckets // []) as $bs
    | (first($bs[] | select(.window == "5h" or ((.id // "") | endswith("-5h")))) // null) as $five
    | (first($bs[] | select(.window == "weekly" or .window == "7d" or ((.id // "") | endswith("-weekly")))) // null) as $seven
    | ($five.remaining_fraction // null | used_pct) as $fp
    | ($seven.remaining_fraction // null | used_pct) as $sp
    | select($fp != null or $sp != null)
    | {
        asOf:          $now,
        source:        "antigravity-usage",
        fiveHourPct:   $fp,
        fiveResetsAt:  (if $five == null then null else ($five.reset_time // null | to_epoch) end),
        sevenDayPct:   $sp,
        sevenResetsAt: (if $seven == null then null else ($seven.reset_time // null | to_epoch) end)
      }
  ' 2>/dev/null || true
}

_agq_cache_path() {
  local agent="$1"
  [[ -n "$agent" && "$agent" != */* && "$agent" != .* ]] || return 1
  printf '%s/%s.json\n' "$ANTIGRAVITY_QUOTA_CACHE_DIR" "$agent"
}

_agq_cache_read() {
  local agent="$1" now="$2" path ttl="${ANTIGRAVITY_QUOTA_CACHE_TTL:-180}" since=""
  [[ "$ttl" =~ ^[0-9]+$ ]] || ttl=180
  (( ttl > 0 )) || return 1
  path=$(_agq_cache_path "$agent") || return 1
  [[ -s "$path" && -r "$path" ]] || return 1
  if declare -F account_binding_since >/dev/null 2>&1; then
    since=$(account_binding_since "$agent" 2>/dev/null || true)
  fi
  [[ "$since" =~ ^[0-9]+$ ]] || since=0
  jq -ce --argjson now "$now" --argjson ttl "$ttl" --argjson since "$since" '
    select(type == "object")
    | select((.asOf | type) == "number")
    | select(.asOf <= $now and ($now - .asOf) <= $ttl)
    | select($since == 0 or .asOf >= $since)
    # Bypass cache if a window reset has elapsed since it was cached.
    | select((.fiveResetsAt == null) or ((.fiveResetsAt | type) != "number") or (.fiveResetsAt > $now) or (.fiveResetsAt <= .asOf))
    | select((.sevenResetsAt == null) or ((.sevenResetsAt | type) != "number") or (.sevenResetsAt > $now) or (.sevenResetsAt <= .asOf))
    | select(.fiveHourPct != null or .sevenDayPct != null)
  ' "$path" 2>/dev/null
}

_agq_cache_write() {
  local agent="$1" json="$2" path dir tmp
  [[ -n "$json" ]] || return 0
  path=$(_agq_cache_path "$agent") || return 0
  dir=$(dirname "$path")
  mkdir -p "$dir" 2>/dev/null || return 0
  chmod 0755 "$dir" 2>/dev/null || true
  tmp="${path}.tmp.$$"
  printf '%s\n' "$json" >"$tmp" 2>/dev/null || { rm -f "$tmp"; return 0; }
  chmod 0644 "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$path" 2>/dev/null || rm -f "$tmp"
  return 0
}

_agq_fetch_json() {
  local agent="$1" home="$2" tout="${ANTIGRAVITY_QUOTA_TIMEOUT:-10}"
  [[ "$tout" =~ ^[0-9]+$ ]] || tout=10
  if [[ -n "${ANTIGRAVITY_QUOTA_CMD:-}" ]]; then
    "${ANTIGRAVITY_QUOTA_CMD}" "$agent" "$home" 2>/dev/null || true
    return 0
  fi
  local bin="${TYPE_BIN[antigravity]:-/home/claude/.local/bin/agy}"
  [[ -x "$bin" ]] || return 0
  # Skip spawning agy when the seat has no credential file at all.
  [[ -s "${home}/.gemini/antigravity-cli/antigravity-oauth-token" ]] || return 0
  local me
  me=$(id -un 2>/dev/null || true)
  if [[ "$me" == "agent-${agent}" ]]; then
    timeout "$tout" "$bin" --log-file /dev/null usage --json 2>/dev/null || true
  elif (( EUID == 0 )); then
    timeout "$tout" sudo -n -u "agent-${agent}" -H "$bin" --log-file /dev/null usage --json 2>/dev/null || true
  fi
}

# antigravity_quota_read_seat <agent> <home> [now_epoch] — emit the seat's
# Antigravity plan limits in `usage_read_ratelimits` shape, using the per-seat
# cache when fresh and querying `agy usage --json` as the seat user otherwise.
antigravity_quota_read_seat() {
  local agent="${1:-}" home="${2:-}" now="${3:-}" cached raw model rl
  [[ -n "$agent" && -n "$home" ]] || return 0
  [[ "$now" =~ ^[0-9]+$ ]] || now=$(date +%s)
  if cached=$(_agq_cache_read "$agent" "$now"); then
    printf '%s\n' "$cached"
    return 0
  fi
  raw=$(_agq_fetch_json "$agent" "$home")
  [[ -n "$raw" ]] || return 0
  model=$(antigravity_seat_model "$home")
  rl=$(antigravity_quota_parse "$now" "$model" <<<"$raw")
  [[ -n "$rl" ]] || return 0
  _agq_cache_write "$agent" "$rl"
  printf '%s\n' "$rl"
}
