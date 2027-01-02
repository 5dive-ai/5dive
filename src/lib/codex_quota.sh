# -------- codex quota — the Codex rollout's own rate-limit record ------------
#
# DIVE-3968. Every quota surface on the box was built for Claude: the account
# snapshot (src/lib/quota_wall.sh) is fed from `~/.claude/statusline-last.json`,
# which a Codex seat never writes, so the `codex` account row has carried
# `usage: null` since the day it was bound — and the supervisor's only Codex
# signal was the PANE. Measured twice (2026-09-11 08:14Z, 2026-09-14 06:53Z):
# codex hit its 5h wall, the window reset minutes later, and the seat stayed
# classified `quota-exhausted` for ~2h because the pane said "try again at 7:00
# AM", which names no date, so the park fell to its 6h cap.
#
# THE DEADLINE WAS ON DISK THE WHOLE TIME. Codex appends to its session rollout
# (`~/.codex/sessions/<y>/<m>/<d>/rollout-*.jsonl`):
#
#   * `event_msg/token_count` — carries `rate_limits.primary` (usually 5h) and
#     `.secondary` (usually 7d), each {used_percent, window_minutes, resets_at}
#     — a weekly-only plan sends its one 7d window as `primary`, so the slot is
#     read from window_minutes, never the key (DIVE-9567) — plus
#     `credits` and `plan_type`. Codex 0.4x wrote `resets_in_seconds` instead of
#     an epoch; both are read.
#   * `event_msg/task_complete` — carries `error.codex_error_info`, and a refused
#     turn says exactly `usage_limit_exceeded`. That string is the classifier
#     key; the prose beside it ("try again at 7:00 AM") is only a rendering.
#
# ONE TRAP, and it is the one that makes the naive read wrong at the worst
# moment: the token_count written ON a refused turn is a `limit_id: "premium"`
# record with `primary: null, secondary: null`. The newest token_count is
# therefore EMPTY exactly when the seat is walled. The reading this file uses is
# the newest token_count that carries a window, and the refusal is read from
# the newest task_complete — two different records, joined here.
#
# WHICH WINDOW THE WALL IS. The refusal does not name it. It is the window with
# the highest used_percent in the last reading before the refusal (ties → the
# later reset). Measured against every refusal in the seat's rollout on
# 2026-09-24: 98 of 98 walls, 5h and 7d alike, printed exactly that window's
# resets_at as their "try again at" time — including the ones whose last reading
# said 99%, not 100%.
#
# WHAT IS STORED IS THE MEASUREMENT, NOT THE VERDICT (same rule as quota_wall.sh):
# `codex_quota_read` returns what the rollout said; `codex_quota_state` decides,
# at read time, against the caller's clock — so a wall whose reset has passed
# reads `recovered` on the next call without anyone re-reading the file.

# At/above this a window is `near-limit`. Same threshold rotation already uses
# for "this profile is near its wall" (HEADROOM_MAX_PCT, cmd_account.sh).
CODEX_QUOTA_NEAR_PCT="${CODEX_QUOTA_NEAR_PCT:-90}"

# codex_quota_rollout <home> [n] — the seat's newest rollout file (or its n
# newest, newest first), or nothing.
codex_quota_rollout() {
  local home="${1:-}" n="${2:-1}" root
  [[ "$n" =~ ^[1-9][0-9]?$ ]] || n=1
  root="${home}/.codex/sessions"
  [[ -n "$home" && -d "$root" ]] || return 0
  { find "$root" -type f -name 'rollout-*.jsonl' -printf '%T@ %p\n' 2>/dev/null || true; } \
    | sort -rn | head -n "$n" | cut -d' ' -f2-
}

# -------- DIVE-10584: the readings are OpenAI's, so only an OpenAI seat has them --
#
# Every rate-limit reading in a rollout is OpenAI's plan window (the x-codex-*
# headers). A seat whose config.toml names another `model_provider` (a
# customer's own OpenCode Go / DeepSeek endpoint, written `fivedive-custom`) has
# no such window: its rollouts carry none, so every reader here fell back to an
# OLDER rollout from when the seat ran on a ChatGPT login and served that old
# weekly 95% as today's. Report 3429 (2026-12-13): a seat at 45% of its real
# week was paused by OpenAI's number for a login it no longer used.
#
# codex_seat_provider <home> — the seat's TOP-LEVEL model_provider (the lines
# before the first [table]; `[model_providers.x]` tables only define one), or
# nothing when unset. Unreadable config reads as unset: today's behaviour.
codex_seat_provider() {
  local c="${1:-}/.codex/config.toml"
  [[ -n "${1:-}" && -r "$c" ]] || return 0
  sed -nE '/^[[:space:]]*\[/q; s/^[[:space:]]*model_provider[[:space:]]*=[[:space:]]*"?([^"#]*[^"# ])"?.*/\1/p' \
    "$c" 2>/dev/null | head -1
}

# codex_seat_has_openai_window <home> — rc 0 when the seat talks to OpenAI (no
# provider named, or `openai`), so its rollout readings are its own plan's.
codex_seat_has_openai_window() {
  local p
  p=$(codex_seat_provider "${1:-}")
  [[ -z "$p" || "$p" == openai ]]
}

# DIVE-7626 — how many OLDER rollouts the reader may search for the last
# rate-limit reading when the newest one has none. Measured on leo 2026-11-03:
# the heartbeat woke the seat with fresh=true, the dispatcher opened a NEW
# rollout, and its first and only turn was refused. That file holds the refusal
# and the empty `premium` record, nothing else, so the reset time was "unknown",
# the park fell to the rolling 6h cap, and the seat sat dead 2h24m past a reset
# the PREVIOUS rollout had recorded to the second (13:25:13Z).
CODEX_QUOTA_OLDER_ROLLOUTS="${CODEX_QUOTA_OLDER_ROLLOUTS:-3}"

# codex_quota_read <home> — one compact JSON measurement, or nothing when the
# seat has no rollout. Shape:
#   {source:"codex-rollout", file,
#    snapshot: null | {at, limitId, planType, reachedType,
#                      primary:   null | {usedPct, windowMin, resetsAt},
#                      secondary: null | {usedPct, windowMin, resetsAt},
#                      credits:   null | {hasCredits, unlimited, balance}},
#    lastTurn: null | {at, error, retryAt}}  # error: codex_error_info or null
# The file is read BACKWARDS and the scan stops once both records are found, so
# a 40MB rollout costs one tail read, not a full parse, on every supervisor tick.
#
# DIVE-7626, two fallbacks for a refused turn whose rollout carries no reading:
#   * snapshot.olderFile — the reading came from an OLDER rollout (at most
#     CODEX_QUOTA_OLDER_ROLLOUTS of them). Only searched when the newest turn
#     was refused, so a healthy seat reads exactly as before.
#   * lastTurn.retryAt — the epoch the refusal's own prose names ("try again at
#     1:25 PM", or the dated "try again at Nov 4th, 2026 1:25 PM"), resolved in
#     the host's zone FORWARD from the refused turn, as codex renders it.
codex_quota_read() {
  local home="${1:-}" file
  local -a files=()
  mapfile -t files < <(codex_quota_rollout "$home" "$(( 1 + ${CODEX_QUOTA_OLDER_ROLLOUTS:-3} ))")
  file="${files[0]:-}"
  [[ -n "$file" && -r "$file" ]] || return 0
  CQ_FILE="$file" CQ_OLDER="$(printf '%s\n' "${files[@]:1}")" python3 -I - <<'PY' 2>/dev/null || true
import os, re, json, datetime as dt

path = os.environ["CQ_FILE"]
older = [p for p in os.environ.get("CQ_OLDER", "").split("\n") if p]

def to_epoch(s):
    try:
        s = (s or "").strip()
        if s.endswith("Z"):
            s = s[:-1] + "+00:00"
        d = dt.datetime.fromisoformat(s)
        if d.tzinfo is None:
            d = d.replace(tzinfo=dt.timezone.utc)
        return int(d.timestamp())
    except Exception:
        return None

def lines_backwards(f, block=1 << 16):
    f.seek(0, os.SEEK_END)
    pos, rest = f.tell(), b""
    while pos > 0:
        step = min(block, pos)
        pos -= step
        f.seek(pos)
        buf = f.read(step) + rest
        parts = buf.split(b"\n")
        rest = parts[0]
        for ln in reversed(parts[1:]):
            if ln:
                yield ln
    if rest:
        yield rest

def window(w, at):
    if not isinstance(w, dict):
        return None
    reset = w.get("resets_at")
    if not isinstance(reset, (int, float)):
        # Codex 0.4x: seconds from the reading, not an epoch (DIVE-4430).
        r = w.get("resets_in_seconds")
        reset = at + int(r) if isinstance(r, (int, float)) and at is not None else None
    return {"usedPct": w.get("used_percent"),
            "windowMin": w.get("window_minutes"),
            "resetsAt": int(reset) if reset is not None else None}

MONTHS = {m: i + 1 for i, m in enumerate(
    ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"])}
RETRY_RE = re.compile(
    r"try again at\s+(?:([A-Za-z]{3})[a-z]*\.?\s+(\d{1,2})(?:st|nd|rd|th)?,?\s+(?:(\d{4}),?\s+)?)?"
    r"(\d{1,2}):(\d{2})\s*([AaPp])\.?[Mm]")

def retry_at(msg, at):
    """The reset the refusal prints, as an epoch after `at`, or None."""
    m = RETRY_RE.search(msg or "") if isinstance(msg, str) else None
    if not m or at is None:
        return None
    mon, day, year, hh, mm, ap = m.groups()
    hh, mm = int(hh), int(mm)
    if not (1 <= hh <= 12 and mm <= 59):
        return None
    if ap.lower() == "a":
        hh = 0 if hh == 12 else hh
    else:
        hh = hh if hh == 12 else hh + 12
    base = dt.datetime.fromtimestamp(at)          # naive, host zone (codex's Local)
    try:
        if mon:
            mi = MONTHS.get(mon.lower())
            if not mi:
                return None
            y = int(year) if year else base.year
            e = int(dt.datetime(y, mi, int(day), hh, mm).timestamp())
            if not year and e < at - 86400:
                e = int(dt.datetime(y + 1, mi, int(day), hh, mm).timestamp())
        else:
            e = int(base.replace(hour=hh, minute=mm, second=0, microsecond=0).timestamp())
            # The printed minute can be the refusal's own minute (reset 13:25:13,
            # refused 13:25:05, printed "1:25 PM"): that is today, not tomorrow.
            if e + 60 <= at:
                e += 86400
    except Exception:
        return None
    # Codex prints the reset to the minute and drops the seconds, so the real
    # reset lies inside that minute: answer its END, never a moment before it.
    e += 60
    # No codex window is longer than 7 days: a later date is not this wall's.
    if e <= at or e - at > 8 * 86400:
        return None
    return e

def reading(p, at):
    rl = p.get("rate_limits") or {}
    # The refused turn's own record is `premium` with both windows null
    # — see the header. It is not a reading; keep looking.
    if not (rl.get("primary") or rl.get("secondary")):
        return None
    c = rl.get("credits")
    return {"at": at, "limitId": rl.get("limit_id"), "planType": rl.get("plan_type"),
            "reachedType": rl.get("rate_limit_reached_type"),
            "primary": window(rl.get("primary"), at),
            "secondary": window(rl.get("secondary"), at),
            "credits": ({"hasCredits": c.get("has_credits"), "unlimited": c.get("unlimited"),
                         "balance": c.get("balance")} if isinstance(c, dict) else None)}

def provider_of(fpath):
    """DIVE-10584: the rollout's session_meta model_provider, or None (older
    Codex wrote none: those sessions were OpenAI's)."""
    try:
        with open(fpath, "rb") as f:
            for _ in range(5):
                raw = f.readline()
                if not raw:
                    break
                if b'"session_meta"' not in raw:
                    continue
                o = json.loads(raw)
                if o.get("type") == "session_meta":
                    p = (o.get("payload") or {}).get("model_provider")
                    return p if isinstance(p, str) and p else None
    except Exception:
        pass
    return None

def openai_rollout(fpath):
    return provider_of(fpath) in (None, "openai")

def scan(fpath, want_turn):
    snap = turn = None
    # DIVE-10584: another provider's rollout holds no OpenAI window; a reading
    # in it is not this plan's, so only its refusal (if any) is read.
    readings = openai_rollout(fpath)
    with open(fpath, "rb") as f:
        for raw in lines_backwards(f):
            if (snap is not None or not readings) and (turn is not None or not want_turn):
                break
            if b'"token_count"' not in raw and b'"task_complete"' not in raw:
                continue
            try:
                o = json.loads(raw)
            except Exception:
                continue
            p = o.get("payload") or {}
            at = to_epoch(o.get("timestamp"))
            if o.get("type") != "event_msg" or at is None:
                continue
            if p.get("type") == "task_complete" and turn is None and want_turn:
                err = p.get("error") or {}
                code = err.get("codex_error_info") if isinstance(err, dict) else None
                turn = {"at": at, "error": code}
                if code:
                    r = retry_at(err.get("message"), at)
                    if r is not None:
                        turn["retryAt"] = r
            elif p.get("type") == "token_count" and snap is None and readings:
                snap = reading(p, at)
    return snap, turn

snap, turn = scan(path, True)
if snap is None and turn is not None and turn.get("error") == "usage_limit_exceeded":
    for op in older:
        # DIVE-10584: never another provider's past, and never OpenAI's past for
        # a seat whose newest session runs elsewhere (it switched provider).
        if not openai_rollout(path) or not openai_rollout(op):
            continue
        try:
            s2, _ = scan(op, False)
        except Exception:
            continue
        if s2 is not None:
            s2["olderFile"] = op
            snap = s2
            break

print(json.dumps({"source": "codex-rollout", "file": path, "snapshot": snap, "lastTurn": turn},
                 separators=(",", ":")))
PY
}

# -------- DIVE-9650: an EARLY reset, measured by the heartbeat's probe --------
#
# The rollout cannot show an early reset. A walled seat runs no turns, so its
# newest record stays the refusal and keeps naming the PRINTED reset; nothing
# changes on disk until the seat takes a turn. The heartbeat's hourly probe
# (`_hb_quota_probe_sweep`, cmd_heartbeat.sh) answers it with one served
# `codex exec --ephemeral` turn on the seat's own login. That turn writes no
# rollout (it must not: it would become the seat's newest session), so the
# answer is recorded HERE, one file per seat, and folded into the measurement
# every reader already takes. Without it the next supervisor tick re-reads the
# refusal, re-parks the seat on the printed time, and the probe bought nothing.
#
# The record only ever counts against the refusal it answered: it is folded in
# when the newest turn is still that `usage_limit_exceeded` refusal and the
# probe came AFTER it. A later refusal (a new wall) or a served turn makes it
# inert, so a stale file can never hide a wall. Written by root, under the
# state dir, never in the seat's own home (a seat could plant a symlink there).
codex_quota_early_reset_dir() {
  printf '%s' "${CODEX_EARLY_RESET_DIR:-${STATE_DIR:-/var/lib/5dive}/codex-early-reset}"
}

# codex_quota_early_reset_mark <seat> <epoch> — record that the provider served
# a turn on this seat's login at <epoch>. rc 1 when nothing was written.
codex_quota_early_reset_mark() {
  local seat="${1:-}" ep="${2:-}" dir tmp
  [[ "$seat" =~ ^[A-Za-z0-9._-]+$ && "$ep" =~ ^[0-9]+$ ]] || return 1
  dir=$(codex_quota_early_reset_dir)
  mkdir -p "$dir" 2>/dev/null || return 1
  tmp="${dir}/.${seat}.$$"
  printf '%s\n' "$ep" >"$tmp" 2>/dev/null && mv -f "$tmp" "${dir}/${seat}" 2>/dev/null \
    || { rm -f "$tmp" 2>/dev/null; return 1; }
}

# codex_quota_early_reset_get <seat> — the recorded epoch, or nothing.
codex_quota_early_reset_get() {
  local seat="${1:-}" ep
  [[ "$seat" =~ ^[A-Za-z0-9._-]+$ ]] || return 0
  ep=$(head -c 32 "$(codex_quota_early_reset_dir)/${seat}" 2>/dev/null) || return 0
  ep="${ep//[[:space:]]/}"
  [[ "$ep" =~ ^[0-9]+$ ]] && printf '%s' "$ep"
  return 0
}

# codex_quota_with_early <measurement-json> <epoch> — the measurement, plus
# `earlyResetAt` when <epoch> answers its newest turn's refusal (see above).
# Anything else passes through byte-for-byte.
codex_quota_with_early() {
  local m="${1:-}" ep="${2:-}" out
  if [[ -n "$m" && "$ep" =~ ^[0-9]+$ ]]; then
    out=$(jq -c --argjson e "$ep" '
      if (.lastTurn.error // "") == "usage_limit_exceeded"
         and ((.lastTurn.at // null) | type) == "number" and $e > .lastTurn.at
      then . + {earlyResetAt: $e} else . end' <<<"$m" 2>/dev/null) && [[ -n "$out" ]] \
      && { printf '%s\n' "$out"; return 0; }
  fi
  [[ -n "$m" ]] && printf '%s\n' "$m"
  return 0
}

# codex_quota_read_seat <seat> <home> — codex_quota_read with the seat's early
# reset folded in. Every reader that knows the seat name uses this one.
codex_quota_read_seat() {
  codex_quota_with_early "$(codex_quota_read "${2:-}")" "$(codex_quota_early_reset_get "${1:-}")"
}

# _cq_line <field>... — one unit-separated record (quota_wall_line's shape).
_cq_line() { local IFS=$'\037'; printf '%s\n' "$*"; }

# codex_quota_state <measurement-json> [now_epoch] -> ONE line, six
# unit-separated fields (quota_wall_line's separator):
#   <state> <window> <pct> <resetsAt-epoch> <asOf-epoch> <note>
# state: missing | healthy | near-limit | exhausted | recovered
#   missing    — no rollout, or one with no rate-limit reading in it.
#   exhausted  — the newest turn was refused `usage_limit_exceeded` and the
#                walled window's reset is still ahead (resetsAt empty when no
#                reading predates the refusal's window — the wall is real, its
#                end is unknown); OR a reading at 100% whose window is still open.
#   recovered  — the newest turn was refused and that window has SINCE reset:
#                capacity is back and the seat has not run a turn to show it.
#                Also when the measurement carries `earlyResetAt` (DIVE-9650):
#                a probe turn was served after the refusal, before the printed
#                reset, and resetsAt is then that measured instant.
#   near-limit — no wall; the fuller open window is at/above CODEX_QUOTA_NEAR_PCT.
#   healthy    — no wall; below that.
# A window whose resetsAt has passed counts as 0% — that is the vendor's own
# semantics for a rolled window, not an inference.
codex_quota_state() {
  local m="${1:-}" now="${2:-}"
  [[ "$now" =~ ^[0-9]+$ ]] || now=$(date +%s)
  local us=$'\037'
  if [[ -z "$m" ]]; then
    _cq_line missing "" "" "" "" "no codex rollout on this seat"
    return 0
  fi
  jq -r --argjson now "$now" --argjson near "$CODEX_QUOTA_NEAR_PCT" --arg us "$us" '
    def wname: if . == 300 then "5h" elif . == 10080 then "7d"
               elif . == null then "quota" else "\(.)m" end;
    def out(s; w; p; r; a; n):
      [s, w, p, r, a, n] | map(if . == null then "" else tostring end) | join($us);
    . as $m0 | .snapshot as $s | .lastTurn as $t
    | [($s.primary // empty), ($s.secondary // empty)]
      | map(select(.usedPct != null)
            | . + {name: (.windowMin | wname),
                   eff: (if .resetsAt != null and .resetsAt <= $now then 0 else .usedPct end)}) as $ws
    | ([$s.at, $t.at] | map(select(. != null)) | max) as $asof
    | if ($t.error // "") == "usage_limit_exceeded" then
        ($ws | sort_by(.usedPct, (.resetsAt // 0)) | last) as $hit
        | (if $hit != null and $hit.resetsAt != null and $hit.resetsAt > $t.at
           then $hit.resetsAt else null end) as $hd
        # DIVE-7626: the time the refusal itself printed. A reading from the SAME
        # rollout still wins (98 of 98 walls printed exactly its resets_at); one
        # borrowed from an OLDER rollout wins only when the print agrees with it.
        | ($t.retryAt // null) as $ra
        | (if $hd != null and ($s.olderFile == null or $ra == null
                               or ((($hd - $ra) | fabs) <= 120))
           then $hd else $ra end) as $d
        | ($hit.name // "usage") as $hn
        # DIVE-9650: a probe turn served after this refusal is the reset,
        # measured. It wins over a later printed time, never an earlier one.
        | ($m0.earlyResetAt // null) as $er
        | if $er != null and $er <= $now and ($d == null or $er < $d) then
            out("recovered"; ($hit.name // null); (($hit.usedPct // 100) | floor); $er; ([$asof, $er] | max);
                "the \($hn) wall that refused the last turn lifted EARLY: a probe turn was served at \($er), before its printed reset")
          elif $d != null and $d <= $now then
            out("recovered"; ($hit.name // null); (($hit.usedPct // 100) | floor); $d; $asof;
                "the \($hn) window that refused the last turn reset at \($d) — capacity is back, no turn run since")
          elif $d != null then
            out("exhausted"; ($hit.name // null); 100; $d; $asof;
                "last turn refused usage_limit_exceeded; the \($hn) window resets at \($d)")
          else
            out("exhausted"; ($hit.name // null); 100; null; $asof;
                "last turn refused usage_limit_exceeded; no reading predates the refusal, so its reset time is unknown")
          end
      elif ($ws | length) == 0 then
        out("missing"; null; null; null; $asof; "codex rollout carries no rate-limit reading")
      else
        ($ws | sort_by(.eff, (.resetsAt // 0)) | last) as $top
        | if $top.eff >= 100 then
            out("exhausted"; $top.name; ($top.eff | floor); $top.resetsAt; $asof;
                "\($top.name) window at \($top.eff | floor)% and still open")
          elif $top.eff >= $near then
            out("near-limit"; $top.name; ($top.eff | floor); $top.resetsAt; $asof;
                "\($top.name) window at \($top.eff | floor)%")
          else
            out("healthy"; $top.name; ($top.eff | floor); $top.resetsAt; $asof;
                "\($top.name) window at \($top.eff | floor)%")
          end
      end' <<<"$m" 2>/dev/null \
    || _cq_line missing "" "" "" "" "codex rollout reading is not parseable"
}

# codex_quota_ratelimits <measurement-json> [now_epoch] — the SAME measurement,
# in the shape `usage_read_ratelimits` hands the account snapshot
# ({asOf, fiveHourPct, fiveResetsAt, sevenDayPct, sevenResetsAt}), so the codex
# account row stops being `usage: null` and every surface that already joins
# seat -> account -> usage (agent list/info, liveness, supervisor, rotation's
# headroom fence) reads Codex through the path it already trusts.
#
# asOf is the newest rollout event (a refusal re-attests the wall as much as a
# reading does). A refused turn raises the walled window to 100: the vendor
# refusing is the measurement, even when the last reading before it said 99.
codex_quota_ratelimits() {
  local m="${1:-}" now="${2:-}" st
  [[ -n "$m" ]] || return 0
  [[ "$now" =~ ^[0-9]+$ ]] || now=$(date +%s)
  local state win
  IFS=$'\037' read -r state win _ _ _ _ <<<"$(codex_quota_state "$m" "$now")"
  [[ "$state" == "missing" ]] && return 0
  st="$state"
  jq -c --arg st "$st" --arg win "$win" '
    (.earlyResetAt // null) as $early
    | .snapshot as $s
    | ([$s.at, .lastTurn.at] | map(select(. != null)) | max) as $asof
    | def wname: if . == 300 then "5h" elif . == 10080 then "7d"
                 elif . == null then "quota" else "\(.)m" end;
      # DIVE-9567: a window goes in the slot its OWN LENGTH names, never the one
      # its position does. A weekly-only ChatGPT plan writes its one window as
      # `primary` with window_minutes 10080; read positionally it became
      # fiveHourPct, and the app and the partner API showed weekly use as "5h".
      # Under a day is the short slot; a day or more is the week. A window with
      # no length (old Codex) is placed by how far its reset is from the reading
      # (more than 5h10m out cannot be a 5h window), else by its position.
      def slot(pos): if .windowMin != null then (if .windowMin < 1440 then "5h" else "7d" end)
                     elif .resetsAt != null and $s.at != null and (.resetsAt - $s.at) > 18600 then "7d"
                     else pos end;
      ([($s.primary // empty | . + {slot: slot("5h")}),
        ($s.secondary // empty | . + {slot: slot("7d")})]) as $ws
    | (first($ws[] | select(.slot == "5h")) // null) as $five
    | (first($ws[] | select(.slot == "7d")) // null) as $seven
    | def pct(w): if w == null or w.usedPct == null then null
                  elif $st == "exhausted" and $win == (w.windowMin | wname) then ([w.usedPct, 100] | max)
                  # DIVE-9650: the walled window reset EARLY (a probe was served
                  # after the refusal). Its last reading predates the reset, so
                  # report it rolled, as a window past its resetsAt reads (0).
                  elif $st == "recovered" and $early != null and $win == (w.windowMin | wname) then 0
                  else w.usedPct end;
      {asOf: $asof, source: "codex-rollout",
       fiveHourPct:   pct($five),  fiveResetsAt:  ($five.resetsAt // null),
       sevenDayPct:   pct($seven), sevenResetsAt: ($seven.resetsAt // null)}
  ' <<<"$m" 2>/dev/null || true
}
