# -------- agent activity (DIVE-9563) --------
#
# "What {name} did": one agent's last days, day by day, newest first — what it
# did and what each day cost. The app's agent page opens it with one tap
# (my.5dive.ai); a prospect asked for it and lodar filed it 2026-11-29.
#
# NOTHING NEW IS RECORDED. Every line is read back from a record the box
# already keeps, so a line can be checked against its source:
#   tasks         lifecycle_events (the board's append-only ledger): started,
#                 handed in for checking, finished, accepted, sent back,
#                 dropped, asked for a decision. The board actor is the
#                 registry name, so `actor = <name>`; a send-back is the
#                 verifier's row and names the maker in its detail.
#   messages      to the owner: the telegram plugin's msglog (dir=out, a rolling
#                 window of the newest lines, so an old day can read short);
#                 to teammates: `agent send` rows in the audit log.
#   browser       `plugin-verb` browser starts in the audit log (one per use),
#                 the steps the approval policy let through (allowed.jsonl) and
#                 the asks the owner was sent (pay/publish/send/delete).
#   cost          usage_collect's per-day turns for this seat (`days`), and an
#                 estimate of the share of the weekly limit: the account's own
#                 7-day figure split by plan tokens across every seat on that
#                 account, the same split `usage`'s SHARE column makes. Seats
#                 with no provider figure get tokens only, never a guessed %.
#
# Read-only, no lock, no audit (like `usage`). Root reads every source; a seat
# reading itself sees what its own uid can open, and `unread` names the rest
# rather than letting a missing source read as a quiet day.

AGENT_ACTIVITY_MAX_DAYS=7

cmd_agent_activity() {
  local name="" days="$AGENT_ACTIVITY_MAX_DAYS"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --json) JSON_MODE=1 ;;
      --days=*) days="${1#--days=}" ;;
      -h|--help)
        cat <<'HELP'
5dive agent activity <name> [--days=1..7] [--json]
    What the agent did, day by day, newest first: tasks it started, handed in,
    finished or had sent back; messages it sent; browser use and the steps that
    spend, post, send or delete; and about how much of the weekly limit each day
    used. Read-only; every line comes from a record the box already keeps.
HELP
        return 0 ;;
      -*) fail "$E_USAGE" "unknown flag: $1" ;;
      *) [[ -z "$name" ]] || fail "$E_USAGE" "one agent at a time: 5dive agent activity <name>"
         name="$1" ;;
    esac
    shift
  done
  [[ -n "$name" ]] || fail "$E_USAGE" "name the agent: 5dive agent activity <name> [--days=1..7]"
  name="${name#agent-}"
  [[ "$name" =~ ^[a-z0-9][a-z0-9_-]{0,63}$ ]] || fail "$E_VALIDATION" "not an agent name: $name"
  [[ "$days" =~ ^[1-7]$ ]] || fail "$E_VALIDATION" "--days takes 1 to ${AGENT_ACTIVITY_MAX_DAYS}"
  if [[ -z "${FIVEDIVE_ACTIVITY_NO_ROSTER:-}" ]]; then
    jq -e --arg n "$name" '.agents[$n] != null' "$REGISTRY" >/dev/null 2>&1 \
      || fail "$E_NOT_FOUND" "no agent named ${name} on this box"
  fi
  local tz db usage_file out
  tz="$(_task_box_tz)"
  db="${TASKS_DB:-${STATE_DIR}/tasks/tasks.db}"
  usage_file="$(mktemp)"
  # The weekly-limit split needs every seat on the account over the full 7 days,
  # whatever --days asks for: the account's figure IS a 7-day figure.
  if declare -F usage_collect >/dev/null 2>&1; then
    TZ="$tz" usage_collect "$(( $(date +%s) - 604800 ))" >"$usage_file" 2>/dev/null || : >"$usage_file"
  fi
  out=$(ACT_NAME="$name" ACT_DAYS="$days" ACT_TZ="$tz" ACT_DB="$db" ACT_USAGE="$usage_file" \
        ACT_AUDIT="${AUDIT_LOG:-/var/log/5dive/agent-audit.log}" \
        ACT_HOME="${AGENT_HOME_ROOT:-/home}/agent-${name}" TZ="$tz" python3 -I - <<'PY'
import os, json, time, re, sqlite3, datetime as dt, glob

name = os.environ["ACT_NAME"]; ndays = int(os.environ["ACT_DAYS"])
home = os.environ["ACT_HOME"]; user = "agent-" + name
now = time.time()
# Day keys in the box zone (TZ is set to it), newest first, today included.
today = dt.date.fromtimestamp(now)
keys = [(today - dt.timedelta(days=i)).isoformat() for i in range(ndays)]
since_day = keys[-1]
since_epoch = time.mktime(dt.datetime.strptime(since_day, "%Y-%m-%d").timetuple())
days = {k: {"date": k, "items": [], "cost": None} for k in keys}
unread = []

def local(epoch):
    return time.localtime(epoch)

def put(epoch, item):
    if epoch is None or epoch < since_epoch or epoch > now + 60:
        return
    k = time.strftime("%Y-%m-%d", local(epoch))
    if k in days:
        item["at"] = time.strftime("%H:%M", local(epoch))
        item["_ts"] = epoch
        days[k]["items"].append(item)

def utc_epoch(s):
    # sqlite datetime('now') text, or ISO 8601 with a zone.
    if not s:
        return None
    s = s.strip().replace("Z", "+00:00")
    try:
        d = dt.datetime.fromisoformat(s.replace(" ", "T", 1) if "T" not in s else s)
    except ValueError:
        return None
    if d.tzinfo is None:
        d = d.replace(tzinfo=dt.timezone.utc)
    return d.timestamp()

# ---- tasks: the lifecycle ledger ----
since_utc = dt.datetime.fromtimestamp(since_epoch, dt.timezone.utc).strftime("%Y-%m-%d %H:%M:%S")
try:
    con = sqlite3.connect("file:%s?mode=ro" % os.environ["ACT_DB"], uri=True)
    titles = dict(con.execute("SELECT ident, title FROM tasks"))
    mine = {r[0] for r in con.execute(
        "SELECT DISTINCT ident FROM lifecycle_events WHERE kind='task.delivered' AND actor=?", (name,))}
    rows = con.execute(
        "SELECT ts, kind, ident, actor, COALESCE(detail,'') FROM lifecycle_events "
        "WHERE ts >= ? AND kind IN ('task.started','task.delivered','task.done','task.rejected',"
        "'task.cancelled','gate.filed') ORDER BY id", (since_utc,)).fetchall()
    con.close()
except Exception:
    titles, mine, rows = {}, set(), []
    unread.append("tasks")
once = set()
maker_re = re.compile(r"\bmaker (\S+?)[;,.]?(\s|$)")
for ts, kind, ident, actor, detail in rows:
    e = utc_epoch(ts)
    kind_out = None
    if actor == name:
        kind_out = {"task.started": "started", "task.delivered": "handed_in", "task.done": "finished",
                    "task.cancelled": "dropped", "gate.filed": "asked"}.get(kind)
    elif kind == "task.rejected":
        m = maker_re.search(detail)
        if m and m.group(1) == name:
            kind_out = "sent_back"
    elif kind == "task.done" and ident in mine:
        kind_out = "accepted"
    if not kind_out:
        continue
    # A row re-dispatched all day is one "started" a day; a re-delivery, a re-filed
    # gate or a second close is likewise one line per task per day. The newest
    # wins its place in the day (rows come oldest first, so replace).
    key = (kind_out, ident, time.strftime("%Y-%m-%d", local(e or 0)))
    if key in once:
        k = key[2]
        if k in days:
            days[k]["items"] = [i for i in days[k]["items"]
                                if not (i["kind"] == kind_out and i.get("task") == ident)]
    once.add(key)
    put(e, {"kind": kind_out, "task": ident, "title": titles.get(ident) or ident})

# ---- messages to the owner: the telegram plugin's own log of what it sent ----
owner = {}
logs = glob.glob(os.path.join(home, ".claude", "channels", "telegram", "msglog", "*.jsonl"))
if not logs and not os.access(os.path.join(home, ".claude", "channels", "telegram"), os.R_OK) \
        and os.path.isdir(home):
    unread.append("messages")
for f in logs:
    try:
        for line in open(f, encoding="utf-8", errors="replace"):
            try:
                d = json.loads(line)
            except ValueError:
                continue
            if d.get("dir") == "out":
                e = utc_epoch(d.get("ts"))
                if e and e >= since_epoch:
                    k = time.strftime("%Y-%m-%d", local(e))
                    owner.setdefault(k, []).append(e)
    except OSError:
        unread.append("messages")

# ---- audit log: messages to teammates, browser uses, model moves ----
# DIVE-10882: `agent model-move` is the update moving this seat's defaulted
# model to a newer pin of its family (a failed probe is not a move); root writes it, so it is matched on the seat
# it names (args[0]), not on the caller.
team, browser, moves = {}, {}, []
since_iso = dt.datetime.fromtimestamp(since_epoch, dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S")
try:
    with open(os.environ["ACT_AUDIT"], "rb") as fh:
        # The log only grows; skip to roughly the window instead of reading months.
        size = fh.seek(0, 2)
        lo, hi = 0, size
        while hi - lo > 1 << 20:
            mid = (lo + hi) // 2
            fh.seek(mid); fh.readline()
            line = fh.readline()
            m = re.search(rb'"ts":"([^"]+)"', line)
            if m and m.group(1).decode()[:19] < since_iso:
                lo = mid
            else:
                hi = mid
        fh.seek(lo)
        if lo:
            fh.readline()
        for raw in fh:
            if b'"agent send"' not in raw and b'"plugin-verb"' not in raw and b'"agent model-move"' not in raw:
                continue
            try:
                d = json.loads(raw)
            except ValueError:
                continue
            args = d.get("args") or []
            if d.get("cmd") == "agent model-move":
                if d.get("result") not in (None, "ok"):
                    continue
                e = utc_epoch(d.get("ts"))
                if args[:1] == [name] and e and e >= since_epoch:
                    kv = dict(a.split("=", 1) for a in args[1:] if "=" in a)
                    moves.append((e, kv.get("from", ""), kv.get("to", "")))
                continue
            if user not in (d.get("derived"), d.get("user")):
                continue
            e = utc_epoch(d.get("ts"))
            if not e or e < since_epoch:
                continue
            k = time.strftime("%Y-%m-%d", local(e))
            args = d.get("args") or []
            if d.get("cmd") == "agent send" and d.get("result") == "ok":
                to = next((a[3:] for a in args if a.startswith("to=")), "")
                team.setdefault(k, []).append((e, to))
            elif d.get("cmd") == "plugin-verb" and "verb=browser" in args \
                    and "sub=probe-all" not in args:   # the login-check timer, not the seat (DIVE-11952)
                browser.setdefault(k, []).append(e)
except OSError:
    unread.append("audit")

for k, es in owner.items():
    put(max(es), {"kind": "messaged_owner", "count": len(es)})
for k, sends in team.items():
    tos = sorted({t for _, t in sends if t})
    put(max(e for e, _ in sends), {"kind": "messaged_team", "count": len(sends), "to": tos})
for k, es in browser.items():
    put(max(es), {"kind": "browser", "count": len(es)})
for e, frm, to in moves:
    put(e, {"kind": "model_moved", "from": frm, "to": to})

# ---- browser steps that spend, post, send or delete ----
ad = os.path.join(home, ".5dive", "browser-approvals")
try:   # listdir, not isdir: under another seat's 0700 ~/.5dive isdir says "absent" (DIVE-11766)
    os.listdir(ad)
except PermissionError:
    unread.append("browser")
except OSError:
    pass
try:
    for line in open(os.path.join(ad, "allowed.jsonl"), encoding="utf-8", errors="replace"):
        try:
            d = json.loads(line)
        except ValueError:
            continue
        put(d.get("at"), {"kind": "browser_step", "class": d.get("class"), "label": d.get("label"),
                          "site": d.get("site")})
except OSError:
    pass
for f in glob.glob(os.path.join(ad, "*.json")):
    try:
        d = json.load(open(f))
    except (OSError, ValueError):
        continue
    if not isinstance(d, dict) or "asked_at" not in d:
        continue
    put(d.get("asked_at"), {"kind": "browser_ask", "class": d.get("class"), "label": d.get("label"),
                            "site": d.get("site"),
                            "approved": os.path.exists(f[:-5] + ".granted")})

# ---- cost ----
try:
    u = json.load(open(os.environ["ACT_USAGE"]))
except (OSError, ValueError):
    u = None
    unread.append("usage")
limit_seen = None
if u:
    rows = u.get("agents") or []
    me = next((a for a in rows if a.get("name") == name), None)
    if me:
        acct = me.get("account") or "-"
        acct_quota = sum(a.get("quota") or 0 for a in rows if (a.get("account") or "-") == acct)
        seven = me.get("sevenDayPct")
        limit_seen = seven is not None
        for k, c in (me.get("days") or {}).items():
            if k not in days:
                continue
            share = None
            if seven is not None and acct_quota:
                share = round(c["quota"] / acct_quota * seven, 1)
            days[k]["cost"] = {"tokens": c["quota"], "turns": c["turns"], "weekPct": share}

out = []
for k in keys:
    d = days[k]
    d["items"].sort(key=lambda i: -i.pop("_ts") if "_ts" in i else 0)
    out.append(d)
print(json.dumps({"agent": name, "tz": os.environ["ACT_TZ"], "days": out,
                  "limitKnown": limit_seen, "unread": sorted(set(unread))}))
PY
) || { rm -f "$usage_file"; fail "$E_GENERIC" "could not read ${name}'s records"; }
  rm -f "$usage_file"
  if (( JSON_MODE )); then
    jq -c '{ok:true, data:.}' <<<"$out"
    return 0
  fi
  jq -r '
    def line: if .kind=="started" then "started: \(.title)"
      elif .kind=="handed_in" then "handed in for checking: \(.title)"
      elif .kind=="finished" then "finished: \(.title)"
      elif .kind=="accepted" then "checked and accepted: \(.title)"
      elif .kind=="sent_back" then "sent back to fix: \(.title)"
      elif .kind=="dropped" then "dropped: \(.title)"
      elif .kind=="asked" then "asked for a decision: \(.title)"
      elif .kind=="messaged_owner" then "sent you \(.count) message(s)"
      elif .kind=="messaged_team" then "sent \(.count) message(s) to \(.to|join(", "))"
      elif .kind=="browser" then "used the browser \(.count) time(s)"
      elif .kind=="browser_step" then "browser: \(.label // .class) on \(.site)"
      elif .kind=="model_moved" then "moved to a newer model, \(.to) (was \(.from))"
      elif .kind=="browser_ask" then "asked you first: \(.label // .class) on \(.site)\(if .approved then " (you said yes)" else "" end)"
      else .kind end;
    .days[] | "\(.date)" + (if .cost then "  — " + (if .cost.weekPct != null then "about \(.cost.weekPct)% of the weekly limit" else "\(.cost.tokens) tokens" end) else "" end),
      (if (.items|length)==0 then "  nothing" else (.items[] | "  \(.at)  " + line) end)
  ' <<<"$out"
}
