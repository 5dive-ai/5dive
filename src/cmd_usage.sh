# cmd_usage — per-agent / per-task token visibility for subscription agents.
#
# WHY this exists: our agents (and our customers') run on the Claude
# *subscription*, not the metered API. The only ceiling that matters is the
# 5h / 7d rate limit (the thing that hit "30% in a day"), and the only
# ground-truth signal for who burned it is each agent's local session transcript.
# Claude Code logs per-turn usage; Codex logs cumulative usage snapshots. We
# normalize both into input / output / cache-write / cache-read classes and
# surface top agents + top tasks at a glance.
#
# DELIBERATELY NO DOLLARS. Subscription inference has no per-token price for the
# user, so a "$" column would be fiction. We speak in tokens + share-of-limit.
#
# Read-only: scans sibling agent homes (root) + the shared task DB. No registry
# mutation, no lock, no audit — same posture as `account usage`.

# usage_window_secs <flagword> — map a window flag to seconds (default 24h).
usage_window_secs() {
  case "${1:-}" in
    7d|--7d|week)  echo 604800 ;;
    24h|--24h|day) echo 86400 ;;
    *)            echo 86400 ;;
  esac
}

# usage_collect <since_epoch> — emit one JSON object aggregating every supported
# agent's token usage in the window, joined to the task queue. Shape:
#   {window:{since,now}, agents:[{name,account,models:{<model>:{in,out,cc,cr,turns}},
#            total,output,sevenDayPct,fiveHourPct}],
#    tasks:[{ident,title,assignee,total,output,turns}],
#    untracked:{<assignee>:{total,quota,output,turns}}}
# untracked = turns in no /goal dispatch span (DIVE-5090), rendered as
# "unattributed". For a claude agent, its tasks[] rows plus its untracked entry
# sum exactly to its agents[] row: every turn lands in one place.
# All token fields are raw integers; the presentation layer formats + sorts.
usage_collect() {
  local since="$1" db
  db="${TASKS_DB:-${STATE_DIR}/tasks/tasks.db}"
  # The Codex rate table prices codex_model_default (models.sh), read here so
  # the id has one spelling (DIVE-5503's harness); empty = nothing priced.
  CODEX_RATES_MODEL="$(codex_model_default 2>/dev/null)" \
  REGISTRY="$REGISTRY" TASK_DB="$db" USAGE_SINCE="$since" python3 -I - <<'PY'
import os, sys, json, time, re, sqlite3, errno, bisect, datetime as dt   # no glob: DIVE-3419

since = int(os.environ["USAGE_SINCE"])
now   = int(time.time())
registry = os.environ["REGISTRY"]
task_db  = os.environ["TASK_DB"]

# DIVE-5504: OpenAI's published per-million rates, by model (codex audit,
# 2026-10-04: learn.chatgpt.com/docs/pricing and the GPT-6.1 Sol API page;
# re-checked 2026-11-18 for GPT-6.2 Sol, DIVE-8741: same credits and USD).
# Codex credits charge cached input at 1/20 of uncached and have no separate
# cache-write charge; the API bills a cache write at its own rate. These price
# TOKENS; OpenAI says they do not determine how much of an included plan's
# 5h/7d window a call uses, so nothing here is turned into a percentage.
# The rates are the default Sol's (codex_model_default, passed in as
# CODEX_RATES_MODEL): a bump in models.sh re-prices, and
# tests/usage_codex_cache_estimate_unit.sh pins which id these numbers were
# published for, so the bump goes red there until the rates are re-checked.
CODEX_RATES_AS_OF = "2026-11-18"
CODEX_RATES = {}
if os.environ.get("CODEX_RATES_MODEL"):
    CODEX_RATES[os.environ["CODEX_RATES_MODEL"].lower()] = {
        "credits": {"in": 50.0, "cached": 2.5, "out": 250.0},
        "apiUsd": {"in": 2.0, "cached": 0.10, "cacheWrite": 2.50, "out": 10.0}}

def codex_rates_for(model):
    # The id itself or a dated snapshot of it; a variant (-pro, -mini) is a
    # different price, so it stays unpriced rather than guessed.
    if not isinstance(model, str):
        return None
    mdl = model.lower()
    for key in CODEX_RATES:
        if mdl == key or re.fullmatch(re.escape(key) + r"-\d{4}-\d{2}-\d{2}", mdl):
            return key, CODEX_RATES[key]
    return None

def codex_estimate(m):
    uncached = m.get("in", 0) + m.get("cc", 0)
    out = {
        "model": m.get("model"),
        "rawInput": m.get("rawIn", uncached + m.get("cr", 0)),
        "uncachedInput": uncached, "cachedInput": m.get("cr", 0),
        "cacheWrite": m.get("cc", 0), "output": m.get("out", 0),
        "credits": None, "apiUsd": None, "ratesFor": None, "ratesAsOf": CODEX_RATES_AS_OF,
    }
    hit = codex_rates_for(m.get("model"))
    if hit:
        key, r = hit
        c, a = r["credits"], r["apiUsd"]
        out["ratesFor"] = key
        out["credits"] = round((uncached * c["in"] + m.get("cr", 0) * c["cached"] + m.get("out", 0) * c["out"]) / 1e6, 2)
        out["apiUsd"] = round((m.get("in", 0) * a["in"] + m.get("cc", 0) * a["cacheWrite"]
                               + m.get("cr", 0) * a["cached"] + m.get("out", 0) * a["out"]) / 1e6, 4)
    return out

def to_epoch(s):
    if not s:
        return None
    s = s.strip()
    try:
        if s.endswith("Z"):
            s = s[:-1] + "+00:00"
        d = dt.datetime.fromisoformat(s.replace(" ", "T", 1) if " " in s and "T" not in s else s)
        if d.tzinfo is None:
            d = d.replace(tzinfo=dt.timezone.utc)
        return int(d.timestamp())
    except Exception:
        return None

# Transcript layout is selected from the registered agent type. Never infer a
# provider from which directories happen to exist: stale state from a previous
# install must not change which collector owns a seat (DIVE-4034).
try:
    reg = json.load(open(registry))
except Exception:
    reg = {"agents": {}}
# THE type -> collector table. A type is collected iff it has a transcript root
# here; every other registered type lands in coverage.unsupported (DIVE-9127).
# Before that, an `opencode`/`pi`/`hermes` seat was dropped at this line, before
# coverage was formed: the report said complete:true over a population that
# never included it, and the budget check passed it as a confident zero.
TRANSCRIPT_ROOT = {
    "claude":   (".claude", "projects"),
    "codex":    (".codex", "sessions"),
    "opencode": (".local", "share", "opencode"),   # opencode.db (SQLite, 1.x)
}
agents = {}
unsupported = []
for n, a in reg.get("agents", {}).items():
    t = a.get("type", "claude")
    if t in TRANSCRIPT_ROOT:
        agents[n] = a
    else:
        unsupported.append({"name": n, "type": t})

# DIVE-2069: is this the PRODUCTION store? Computed once, from the registry we were
# handed — no env var a harness has to remember to set. See the fence below.
_prod_registry = os.environ.get("USAGE_PROD_REGISTRY") or "/var/lib/5dive/agents.json"
try:
    _is_prod_store = os.path.realpath(registry) == os.path.realpath(_prod_registry)
except Exception:
    _is_prod_store = False

def home_of(name):
    # USAGE_HOME_ROOT relocates the whole agent-home tree. Test seam only —
    # a coverage test has to be able to build agent homes it can make
    # unreadable, and it must not depend on the uid the suite runs as.
    root = os.environ.get("USAGE_HOME_ROOT") or ""
    if root:
        return os.path.join(root, "agent-" + name)

    # DIVE-2069 — FAIL CLOSED. This fallback used to resolve the REAL agent homes
    # unconditionally, so a harness whose fixtures landed anywhere else did not fail:
    # it silently read the fleet's live transcripts and scored partial marks off them
    # (721 files under /home/agent-dev alone). Read-only, so nothing was corrupted —
    # but "this harness passes" became partly a statement about production data, and
    # that is unfalsifiable from inside the harness, because a real transcript tree
    # looks exactly like a well-seeded one.
    #
    # Fenced on STORE IDENTITY, not on a test marker, and the distinction is the whole
    # point (DIVE-1968's lesson, same shape): NONE of the three harnesses that call
    # usage_collect sets FIVEDIVE_TEST, so a marker-keyed guard would never have fired
    # — including on the harness that had the bug. An opt-in fence is a fence you have
    # to REMEMBER. Store identity needs no env at all, so a harness that sets nothing
    # is fenced BY CONSTRUCTION, including ones nobody has written yet.
    #
    # A fixture registry naming agents whose PRODUCTION homes we would then read is a
    # category error, not a fallback: fixture roster, real transcripts. Refuse loudly
    # and name the remedy. Production is unaffected — it reads the prod registry, so
    # _is_prod_store is true and the fallback behaves exactly as before.
    if not _is_prod_store:
        sys.exit(
            "usage_collect: refusing to read real agent homes (/home/agent-*) while "
            "running against a NON-PRODUCTION registry (%s). That would attribute the "
            "fleet's live transcripts to a fixture roster. Set USAGE_HOME_ROOT to a "
            "throwaway tree and seed <root>/agent-<name>/.claude/projects/... "
            "(DIVE-2069)." % registry
        )

    import pwd
    try:
        return pwd.getpwnam("agent-" + name).pw_dir
    except KeyError:
        return "/home/agent-" + name

# DIVE-1929: an agent whose transcripts this caller cannot READ is not an agent
# that did no work — and until now the two were indistinguishable. Every failure
# to read (EACCES on a 700 home, a denied file) hit a bare `continue`, the agent
# fell out of `agents`, and the sum came out confident and 21x low. Worse,
# os.path.exists() answers False for a path under an unreadable parent, so
# "missing" could not be trusted to mean missing either.
#
# So readability is now PROBED and reported. The rule: only ENOENT is treated as
# "nothing recorded here" (a real absence). Every other OSError means we are
# blind to this agent and must say so.
unreadable = []

def probe_readable(home, projects):
    """-> (readable, reason). readable=True means we saw everything there was.

    Probes the TRANSCRIPT DIR first, not the home. A home is commonly mode 700
    while the transcript dir underneath it is reachable by path, and probing the
    home first would file a readable agent as a blind spot — under-reporting
    coverage AND dropping that agent's real tokens out of `5dive usage`.
    """
    try:
        os.listdir(projects)
        return True, None
    except OSError as e:
        if e.errno in (errno.EACCES, errno.EPERM):
            return False, "transcript dir not readable by this user (needs root)"
        if e.errno != errno.ENOENT:
            return False, "transcript dir unreadable: %s" % (e.strerror or e.errno)
    # ENOENT is ambiguous: a path under an unreadable parent reports "missing"
    # too (os.path.exists lies here). Only an ENOENT we can CONFIRM from a
    # readable home means the agent genuinely recorded nothing.
    try:
        os.listdir(home)
    except OSError as e:
        if e.errno == errno.ENOENT:
            return True, None      # no such agent home at all: nothing to read
        if e.errno in (errno.EACCES, errno.EPERM):
            return False, "home not readable by this user (needs root)"
        return False, "home unreadable: %s" % (e.strerror or e.errno)
    return True, None              # home readable, no transcript dir: idle

# DIVE-3419 — probe_readable() above covers `projects/`, and the per-file
# `except OSError` below covers each `*.jsonl`. Those are the TOP and the BOTTOM
# of a THREE-level path. The middle `*` of `projects/*/*.jsonl` is a directory
# listing too, and `glob.glob()` performs it by SWALLOWING every OSError and
# yielding nothing for that entry — so a project subdir this uid cannot read
# dropped out of the agent's total with no exception, no reason, and the agent
# still counted as READ with `coverage.complete` true. Milder than DIVE-3417's
# clobber (nothing here persists over durable state) but the same defect: every
# surface built on that flag — `usage.sh`'s "cannot read" and "⚠ N NOT checked —
# burn is unknown (not 0)" banners — stays quiet on a number short of the truth,
# and `5dive usage` is what a human reads when deciding whether a seat is
# burning.
#
# The generalisable rule, and why one more probe could not fix it: a guard at the
# top and the bottom of a path does not cover a glob's MIDDLE wildcards. Every
# wildcard is a directory read that can fail, glob cannot report what it skipped,
# so the level is enumerated explicitly here with os.listdir, which may raise.
# Same shape as `list_sessions()` in cmd_loop.sh (DIVE-3417); the VERDICT differs
# and that divergence is the point — there an unread level is NOT-REACHED (rc 2,
# no number at all, because _loop_refresh_spend would persist a short one); here
# it moves the agent into `coverage.unreadable`, which is exactly where an
# unreadable FILE already puts it.
def list_sessions(projects):
    """-> (paths, reason). reason is not None => this agent was not fully read.

    Enumerates `projects/*/*.jsonl` one level at a time. Two skips are kept
    deliberately, because both mean "there is nothing unread here" rather than
    "we failed to read it", and both match what the glob did:
      * ENOENT  — the entry vanished between the listing and the read (sessions
                  and their dirs roll over under a live agent).
      * ENOTDIR — a regular FILE sitting directly in projects/. It cannot
                  contain <it>/*.jsonl, so no transcript is being missed.
    Anything else (EACCES on a 700 subdir, ELOOP on a self-referential symlink,
    EIO) is a read we could not perform, and is reported.

    One deliberate WIDENING over glob.glob: glob hides dot-prefixed names at
    both levels. A dot-prefixed session file is still burn, and silently not
    counting it is the very shape this function exists to refuse.
    """
    out = []
    try:
        entries = sorted(os.listdir(projects))
    except OSError as e:
        # ENOENT here is the state probe_readable JUST classified as genuinely
        # idle: a readable home with no transcript dir yet. Flagging it would
        # over-fire on every agent that has never run, which corrupts coverage
        # as thoroughly as the fail-open did, in the other direction.
        if e.errno == errno.ENOENT:
            return [], None
        return [], "transcript dir %s became unreadable mid-scan: %s" % (projects, e.strerror or e.errno)
    for d in entries:
        sub = os.path.join(projects, d)
        try:
            names = sorted(os.listdir(sub))
        except OSError as e:
            if e.errno in (errno.ENOENT, errno.ENOTDIR):
                continue
            return [], "project dir %s unreadable: %s" % (sub, e.strerror or e.errno)
        out.extend(os.path.join(sub, n) for n in names if n.endswith(".jsonl"))
        # DIVE-3468: a subagent's turns are NOT in the session file. Claude Code
        # writes sidechain turns to a sibling DIRECTORY,
        # projects/<proj>/<sid>/subagents/*.jsonl, so a two-level enumeration
        # stops one level short of them — while every turn in there carries the
        # PARENT's sessionId, so the attribution was always right and only the
        # path was out of range. Measured excluded: ~9% of one agent-quinn
        # session (62 turns / 294,684 tokens).
        #
        # This is the SAME failure this function exists to refuse, one level
        # deeper: no error, no reason, just a smaller correct-looking integer
        # inside coverage.complete=true — under-counting exactly the agents that
        # fan work out to subagents, i.e. the expensive ones.
        #
        # ENOENT (a session with no subagents) and ENOTDIR (`n` is the .jsonl
        # file itself, not a dir) are real absences and stay silent, exactly as
        # above. Anything else is a read we could not perform and is reported —
        # a swallowed EACCES here would rebuild the DIVE-3419 blind spot.
        #
        # Only `<sid>/subagents/` is descended into. The `tool-results/` sibling
        # in the same tree is not transcript turns; a `*/*` sweep would take it.
        for n in names:
            subag = os.path.join(sub, n, "subagents")
            try:
                sa_names = sorted(os.listdir(subag))
            except OSError as e:
                if e.errno in (errno.ENOENT, errno.ENOTDIR):
                    continue
                return [], "subagent dir %s unreadable: %s" % (subag, e.strerror or e.errno)
            out.extend(os.path.join(subag, m) for m in sa_names if m.endswith(".jsonl"))
    return out, None

def codex_seat_provider(home):
    """DIVE-10584: the seat's top-level model_provider in ~/.codex/config.toml
    (lines before the first [table]), or None when unset or unreadable."""
    try:
        with open(os.path.join(home, ".codex", "config.toml"), "r", errors="ignore") as f:
            for ln in f:
                t = ln.strip()
                if t.startswith("["):
                    break
                m = re.match(r'model_provider\s*=\s*"?([^"#]*[^"# ])"?', t)
                if m:
                    return m.group(1)
    except OSError:
        pass
    return None

def list_codex_sessions(sessions_root):
    """Enumerate `.codex/sessions/YYYY/MM/DD/rollout-*.jsonl` without glob.

    Every wildcard level is listed explicitly so an unreadable year/month/day
    cannot silently become zero usage. ENOENT means the live tree changed during
    the scan; ENOTDIR means a non-directory occupied a date level and is skipped
    only below the root, where it cannot contain a rollout.
    """
    out = []
    try:
        years = sorted(os.listdir(sessions_root))
    except OSError as e:
        if e.errno == errno.ENOENT:
            return [], None
        return [], "transcript dir %s became unreadable mid-scan: %s" % (sessions_root, e.strerror or e.errno)
    level = [(sessions_root, y) for y in years]
    for depth, label in ((1, "year"), (2, "month"), (3, "day")):
        next_level = []
        for parent, name in level:
            path = os.path.join(parent, name)
            try:
                names = sorted(os.listdir(path))
            except OSError as e:
                if e.errno in (errno.ENOENT, errno.ENOTDIR):
                    continue
                return [], "codex %s dir %s unreadable: %s" % (label, path, e.strerror or e.errno)
            if depth == 3:
                out.extend(os.path.join(path, n) for n in names
                           if n.startswith("rollout-") and n.endswith(".jsonl"))
            else:
                next_level.extend((path, n) for n in names)
        level = next_level
    return out, None

def list_opencode_db(data_dir):
    """-> ([db path] or [], reason). OpenCode 1.x keeps every message in one
    SQLite file, <data>/opencode.db (measured on 1.15.13: the old
    storage/message/*.json tree is migrated into it and not written again).

    A data dir with a pre-SQLite storage/message tree and no database is NOT
    idle: those JSON files are usage this reader does not parse, so it is
    reported as unread rather than counted as zero.
    """
    db = os.path.join(data_dir, "opencode.db")
    try:
        os.stat(db)
        return [db], None
    except OSError as e:
        if e.errno != errno.ENOENT:
            return [], "opencode.db unreadable: %s" % (e.strerror or e.errno)
    try:
        os.listdir(os.path.join(data_dir, "storage", "message"))
        return [], "OpenCode storage predates its SQLite database (update OpenCode); not read"
    except OSError as e:
        if e.errno in (errno.ENOENT, errno.ENOTDIR):
            return [], None
        return [], "opencode storage unreadable: %s" % (e.strerror or e.errno)

def read_opencode_db(db, since, models, turns):
    """Add one OpenCode seat's in-window tokens to `models` and `turns`.
    -> None, or the reason the read was incomplete.

    An assistant message carries tokens{input,output,reasoning,cache{read,
    write}} and modelID; input EXCLUDES cache reads (disjoint, like Claude's
    usage, not Codex's subset). Each `step-finish` part is one model call with
    its own tokens, so when a message has them they are summed — the message's
    own `tokens` is then only its last step. Reasoning bills as output.
    The window is the message's time_created (epoch ms).
    """
    try:
        con = sqlite3.connect("file:%s?mode=ro" % db, uri=True, timeout=5)
        try:
            msgs = con.execute("SELECT id, session_id, time_created, data FROM message "
                               "WHERE time_created >= ?", (since * 1000,)).fetchall()
            steps = {}
            for mid, pdata in con.execute(
                    "SELECT p.message_id, p.data FROM part p JOIN message m ON m.id = p.message_id "
                    "WHERE m.time_created >= ? AND p.data LIKE '%step-finish%'", (since * 1000,)):
                try:
                    po = json.loads(pdata)
                except Exception:
                    continue
                if po.get("type") == "step-finish" and isinstance(po.get("tokens"), dict):
                    steps.setdefault(mid, []).append(po["tokens"])
        finally:
            con.close()
    except sqlite3.Error as e:
        return "opencode.db unreadable: %s" % e
    for mid, sid, created, data in msgs:
        try:
            o = json.loads(data)
        except Exception:
            continue
        if o.get("role") != "assistant":
            continue
        model = o.get("modelID") or "unknown"
        ts = int(created) // 1000
        for t in steps.get(mid) or [o.get("tokens") or {}]:
            cache = t.get("cache") or {}
            i  = nonnegative_int(t.get("input"))
            ot = nonnegative_int(t.get("output")) + nonnegative_int(t.get("reasoning"))
            cc = nonnegative_int(cache.get("write"))
            cr = nonnegative_int(cache.get("read"))
            if not (i or ot or cc or cr):
                continue
            m = models.setdefault(model, {"in":0,"out":0,"cc":0,"cr":0,"turns":0})
            m["in"] += i; m["out"] += ot; m["cc"] += cc; m["cr"] += cr; m["turns"] += 1
            turns.append((ts, ot, i+ot+cc, i+ot+cc+cr, cr, sid))
    return None

def nonnegative_int(value):
    try:
        return max(0, int(value or 0))
    except (TypeError, ValueError):
        return 0

def codex_window_deltas(last_usage, pre_usage, fields):
    """Window a CUMULATIVE per-rollout counter to what it spent inside [since, now).

    DIVE-4815: `total_token_usage` counts from the moment the rollout was opened,
    so a rollout that STARTS before the window and is still being written inside
    it contributes its whole lifetime when only its final snapshot is read. codex's
    dispatcher rollout is exactly that file — one pane, opened 2026-09-08, never
    rotated — and it reported an identical 662M in the 24h and the 7d window (the
    tell), against ~29M actually spent in the last 24h. The budget evaluator reads
    this number, so the seat sat `OVER CEILING` on a reading of work it did a
    fortnight ago.

    The window's spend is the last snapshot INSIDE it minus the last snapshot
    BEFORE it (no earlier snapshot -> the rollout opened inside the window and the
    whole of it counts). If the totals went DOWN the counter restarted mid-window,
    which no subtraction can span: the post-restart run is entirely inside the
    window, so `last` itself is the answer and `pre` is dropped. Per-field
    clamping alone would split one rollout across two counter epochs and mix
    classes that must stay consistent, so the restart is decided ONCE per file
    from the totals, never per field.
    """
    if pre_usage is not None:
        cur_total = sum(nonnegative_int(last_usage.get(k)) for k in fields)
        pre_total = sum(nonnegative_int(pre_usage.get(k)) for k in fields)
        if cur_total < pre_total:
            pre_usage = None
    out = []
    for k in fields:
        cur = nonnegative_int(last_usage.get(k))
        prev = nonnegative_int(pre_usage.get(k)) if pre_usage is not None else 0
        out.append(max(0, cur - prev))
    return out

# --- scan transcripts: per agent per model token sums + per-turn timeline ---
# turns[name] = list of (epoch, out, total, quota, cacheRead, sessionId) for
# task attribution.
agent_rows = []
turns_by_agent = {}
# goal_pins[name][sessionId] = [(epoch, "DIVE-N"), ...] — every heartbeat /goal
# nudge (cmd_heartbeat.sh's templates: the legacy "/goal Task DIVE-N shows
# status …" and, since DIVE-4406, "/goal DIVE-N — your only row this turn …";
# both are matched) found in a transcript this read opens, keyed by the SESSION
# it arrived in. DIVE-5090: these pins are the attribution itself, not a
# cross-check on it — see "task attribution" below. Pins from BEFORE the
# reporting window are kept, because a session dispatched at 23:50 and still
# working at 00:10 owes its in-window turns to that 23:50 dispatch.
goal_pins = {}
for name, meta in agents.items():
    home = home_of(name)
    agent_type = meta.get("type", "claude")
    transcript_root = os.path.join(home, *TRANSCRIPT_ROOT[agent_type])
    readable, why = probe_readable(home, transcript_root)
    if not readable:
        unreadable.append({"name": name, "reason": why})
        continue
    models = {}
    turns = []
    # DIVE-9652: a Codex seat's spend by calendar day, for `agent activity`.
    # Kept apart from `turns`: those feed task attribution, which a Codex
    # rollout's snapshots do not claim (see the end of the codex branch).
    cx_days = {}
    pins = {}
    # DIVE-677: one entry per API RESPONSE, not per transcript line. Claude Code
    # writes one line per content block (thinking / text / tool_use) of a single
    # response, and every one of those lines repeats the same message.id and
    # requestId with the same usage — except output_tokens, which an early block
    # can carry as a partial streaming count (8, then 205 on the next block).
    # Summing per line billed each response once per block: marcus's session
    # 5ff518ff read 195.0M against 84.8M per response (2.30x), and DIVE-675 was
    # charged 174.9M against 77.3M. So each field keeps its largest value across
    # the response's lines, and the response is charged once, after the scan.
    # Keyed agent-wide, not per file: a message.id names one API call, and a
    # forked subagent's file repeats its parent's calls (14 on ivan, 2026-09-29).
    resp = {}      # message.id or requestId -> [ts, model, in, out, cc, cr, sid],
                   # or None when its first block predates the window
    unkeyed = []   # lines carrying neither id: nothing to match, so each counts
    denied = None
    # DIVE-3419: a middle level we could not read makes this agent a blind spot,
    # not a low scorer. Same destination as an unreadable home or file — never a
    # silent short total sitting inside coverage.complete=true.
    sessions, why = (list_codex_sessions(transcript_root) if agent_type == "codex"
                     else list_opencode_db(transcript_root) if agent_type == "opencode"
                     else list_sessions(transcript_root))
    if why is not None:
        unreadable.append({"name": name, "reason": why})
        continue
    five = seven = None
    # DIVE-4430: initialised alongside the percentages so an agent whose
    # branch sets neither still emits the field as null rather than NameError.
    five_r = seven_r = None
    newest_codex_rate_limit_ts = -1
    # DIVE-10584: a Codex rollout's rate_limits are OpenAI's plan window. A seat
    # whose config.toml names another model_provider has none, so it takes NO
    # reading (an older rollout from its ChatGPT-login days paused a seat at 45%
    # of its real week on OpenAI's old 95%, report 3429), and its row says
    # planWindow: false so the pacing floor forgets what it remembered for it.
    plan_window = True
    if agent_type == "codex":
        plan_window = codex_seat_provider(home) in (None, "openai")
    for path in sessions:
        if agent_type == "opencode":
            # A WAL database: the main file's mtime lags its -wal, so the
            # mtime shortcut below would skip a seat that is working right now.
            # The window is applied in SQL instead.
            why = read_opencode_db(path, since, models, turns)
            if why:
                denied = denied or why
            continue
        try:
            if os.path.getmtime(path) < since:   # whole file predates window
                continue
        except OSError as e:
            if e.errno != errno.ENOENT:          # vanished mid-scan is fine; denied is not
                denied = denied or "some transcript files unreadable: %s" % (e.strerror or e.errno)
            continue
        try:
            f = open(path, "r", errors="ignore")
        except OSError as e:
            if e.errno != errno.ENOENT:
                denied = denied or "some transcript files unreadable: %s" % (e.strerror or e.errno)
            continue
        if agent_type == "codex":
            # Codex's total_token_usage is cumulative within ONE rollout, so a
            # snapshot is a running total, never a turn's cost: summing snapshots
            # multiplies the same tokens on every turn. The last snapshot alone is
            # only the window's spend when the rollout also STARTED inside it —
            # DIVE-4815. So the last snapshot from BEFORE the window is kept too,
            # and the two are differenced below. A rollout whose every snapshot
            # predates the requested window contributes nothing.
            pre_usage = None
            last_usage = None
            last_ts = None
            last_rate_limits = None
            last_rl_ts = None
            token_events = 0
            last_model = None
            # DIVE-9652: the previous snapshot, so each in-window one can be
            # charged to its own day as the step from the one before it.
            prev_usage = None
            # DIVE-10584: this rollout's own provider (session_meta), None when
            # older Codex wrote none (those sessions were OpenAI's).
            roll_provider = None
            with f:
                for line in f:
                    if '"session_meta"' in line:
                        try:
                            sm = json.loads(line)
                            if sm.get("type") == "session_meta":
                                rp = (sm.get("payload") or {}).get("model_provider")
                                roll_provider = rp if isinstance(rp, str) and rp else None
                        except Exception:
                            pass
                        continue
                    # DIVE-5504: the model the turns ran on, for the credit
                    # estimate (rates are per model). The newest one wins.
                    if '"turn_context"' in line:
                        try:
                            tc = json.loads(line)
                            if tc.get("type") == "turn_context":
                                mdl = (tc.get("payload") or {}).get("model")
                                if isinstance(mdl, str) and mdl:
                                    last_model = mdl
                        except Exception:
                            pass
                        continue
                    if '"token_count"' not in line:
                        continue
                    try:
                        o = json.loads(line)
                    except Exception:
                        continue
                    payload = o.get("payload") or {}
                    info = payload.get("info") or {}
                    usage = info.get("total_token_usage")
                    ts = to_epoch(o.get("timestamp"))
                    if (o.get("type") != "event_msg" or
                            payload.get("type") != "token_count" or
                            not isinstance(usage, dict) or ts is None):
                        continue
                    if ts < since:
                        # The baseline to subtract, not a contribution. Its
                        # rate_limits are stale too, and its turn was not spent
                        # in this window — neither is taken.
                        pre_usage = usage
                        prev_usage = usage
                        continue
                    # DIVE-9652: this snapshot's step, on its own day. The steps
                    # of one rollout telescope to last - pre, so the days sum
                    # to the window figure below (a counter restart is decided
                    # per step here, the same rule codex_window_deltas applies).
                    s_in, s_cr, s_cc, s_out = codex_window_deltas(
                        usage, prev_usage,
                        ("input_tokens", "cached_input_tokens",
                         "cache_write_input_tokens", "output_tokens"))
                    s_i = max(0, s_in - s_cr - s_cc)
                    _cd = cx_days.setdefault(time.strftime("%Y-%m-%d", time.localtime(ts)),
                                             {"total": 0, "quota": 0, "turns": 0})
                    _cd["total"] += s_i + s_out + s_cc
                    _cd["quota"] += s_i + s_out + s_cc + s_cr
                    _cd["turns"] += 1
                    prev_usage = usage
                    last_usage = usage
                    last_ts = ts
                    # DIVE-3968: a REFUSED turn writes a `premium` record with
                    # both windows null. Taking it as the reading blanked the
                    # gauge exactly while the seat was walled — keep the last
                    # record that actually carries a window, and its own time.
                    rl = payload.get("rate_limits") or {}
                    if (rl.get("primary") or rl.get("secondary")) and plan_window \
                            and roll_provider in (None, "openai"):
                        last_rate_limits = rl
                        last_rl_ts = ts
                    token_events += 1
            if last_usage is None:
                continue

            raw_input, cr, cc, ot = codex_window_deltas(
                last_usage, pre_usage,
                ("input_tokens", "cached_input_tokens",
                 "cache_write_input_tokens", "output_tokens"))
            # Codex reports cached/cache-write tokens as subsets of input_tokens,
            # unlike Claude's disjoint usage fields. Split them before feeding
            # the shared classes so the headline still excludes cache reads.
            i = max(0, raw_input - cr - cc)
            # DIVE-4037 x DIVE-4034 — THE WEIGHT, STATED: these four classes are
            # the same dict `quota = in+out+cc+cr` sums, so the line above is
            # also the decision to count a CODEX cache read at 1.0x. That is
            # DELIBERATE, not an accident of two branches meeting: Codex is the
            # ONE provider where the weight is measured rather than assumed
            # (DIVE-4028, n=1 — an 18-minute task moved 14,016,606 tokens,
            # 98.2% of them cache reads, and the vendor's own gauge took 9% of
            # the weekly pool for it; at a 0.1x weight that pool would have to
            # be ~14M tokens, which it is not). So on Codex 1.0x is the
            # best-supported weight we have; on Claude it is an unmeasured
            # upper bound. Both are named by provider in the payload's
            # `basis.quota.providerWeights` — never inferred from the sum.
            m = models.setdefault("codex", {"in":0,"out":0,"cc":0,"cr":0,"turns":0})
            m["in"] += i; m["out"] += ot; m["cc"] += cc; m["cr"] += cr
            m["turns"] += token_events
            # DIVE-5504: input as Codex reports it (cached is a SUBSET of it),
            # and the newest model, so the estimate below prices each class.
            m["rawIn"] = m.get("rawIn", 0) + raw_input
            if last_model and last_ts is not None and last_ts >= m.get("_modelTs", -1):
                m["model"] = last_model; m["_modelTs"] = last_ts

            if last_rate_limits is not None and last_rl_ts > newest_codex_rate_limit_ts:
                newest_codex_rate_limit_ts = last_rl_ts
                primary = (last_rate_limits.get("primary") or {}).get("used_percent")
                secondary = (last_rate_limits.get("secondary") or {}).get("used_percent")
                five, seven = primary, secondary
                # DIVE-4430: Codex 0.4x rollouts carry resets_in_seconds, not
                # an epoch. Converted here, against the snapshot's own
                # timestamp, so both providers hand the pacing floor the same
                # field. DIVE-3968: current Codex writes the epoch itself as
                # `resets_at` and no resets_in_seconds at all — this returned
                # None for every reading since that change. Epoch first.
                def _cx_reset(d):
                    d = d or {}
                    if isinstance(d.get("resets_at"), (int, float)):
                        return int(d["resets_at"])
                    r = d.get("resets_in_seconds")
                    try:
                        return int(last_rl_ts) + int(r)
                    except Exception:
                        return None
                five_r  = _cx_reset(last_rate_limits.get("primary"))
                seven_r = _cx_reset(last_rate_limits.get("secondary"))
            # Session-cumulative totals cannot be truthfully assigned to one
            # task window. Keep them in the agent row rather than manufacturing
            # a task attribution at the rollout's final timestamp.
            continue

        # DIVE-5090: the session this file belongs to — its basename, or for a
        # subagent's file (<sid>/subagents/*.jsonl, DIVE-3468) the parent's, so
        # a sidechain turn finds the dispatch that opened its parent. The line's
        # own `sessionId` says the same thing: 520 of 520 transcripts on this
        # host, 2026-09-28, never carried one that differed from the filename.
        _parent = os.path.dirname(path)
        sid = (os.path.basename(os.path.dirname(_parent))
               if os.path.basename(_parent) == "subagents"
               else os.path.basename(path)[:-len(".jsonl")])
        with f:
            for line in f:
                # Match ONLY the heartbeat's fixed nudge phrasing (cmd_heartbeat.sh:
                # "/goal Task DIVE-N shows status done or cancelled..."), on a plain
                # STRING user message — never a bare "DIVE-N" substring, and never a
                # list-shaped `content` (a tool_result echoed back as a "user" turn,
                # e.g. a `5dive task show` paste, can contain arbitrary DIVE-N
                # mentions with zero relation to a dispatch; a genuine nudge is
                # always a plain string content).
                # DIVE-4406 compacted the dispatch, so there are TWO phrasings
                # in the wild and a usage window routinely spans both: the legacy
                # "/goal Task DIVE-N shows status done or cancelled…" and the
                # current "/goal DIVE-N — your only row this turn…". Matching only
                # one silently zeroes per-task attribution for every transcript on
                # the other side of the change — a detector keyed on prose must be
                # widened WITH the prose, never swapped.
                if '"user"' in line and ("shows status done or cancelled" in line
                                         or "your only row this turn" in line):
                    try:
                        po = json.loads(line)
                    except Exception:
                        po = None
                    if po is not None and po.get("type") == "user":
                        pts = to_epoch(po.get("timestamp"))
                        # DIVE-5090: no `>= since` here. A dispatch before the
                        # window still owns the in-window turns that follow it.
                        if pts is not None:
                            pmsg = po.get("message") or {}
                            pcontent = pmsg.get("content")
                            if isinstance(pcontent, str):
                                named = (re.findall(r"Task ([A-Z][A-Z0-9]*-\d+) shows status done or cancelled", pcontent)
                                         + re.findall(r"/goal ([A-Z][A-Z0-9]*-\d+)\s*\S?\s*your only row this turn", pcontent))
                                # Any board prefix, not just DIVE: a customer
                                # board's rows are ACME-N, and once the pin IS
                                # the attribution a DIVE-only match sends a whole
                                # seat's work to "unattributed" (DIVE-5090).
                                if named:
                                    # One nudge names one row; if a pasted
                                    # message somehow names two, the first is
                                    # the dispatch and the rest are quotes.
                                    pins.setdefault(sid, []).append((pts, named[0]))
                if '"usage"' not in line or '"assistant"' not in line:
                    continue
                try:
                    o = json.loads(line)
                except Exception:
                    continue
                if o.get("type") != "assistant":
                    continue
                msg = o.get("message") or {}
                u = msg.get("usage") or {}
                row = [to_epoch(o.get("timestamp")), msg.get("model") or "unknown",
                       int(u.get("input_tokens") or 0), int(u.get("output_tokens") or 0),
                       int(u.get("cache_creation_input_tokens") or 0),
                       int(u.get("cache_read_input_tokens") or 0), sid]
                inside = row[0] is not None and row[0] >= since
                rkey = msg.get("id") or o.get("requestId")
                if not rkey:
                    if inside:
                        unkeyed.append(row)
                    continue
                if rkey not in resp:
                    # The FIRST block decides the window, so a response that
                    # straddles `since` is counted in one window, never two.
                    # Outside it, only the key is held, to swallow later blocks.
                    resp[rkey] = row if inside else None
                    continue
                seen = resp[rkey]
                if seen is not None:
                    for k in (2, 3, 4, 5):
                        if row[k] > seen[k]:
                            seen[k] = row[k]
    for ts, model, i, ot, cc, cr, sid in [r for r in resp.values() if r] + unkeyed:
        m = models.setdefault(model, {"in":0,"out":0,"cc":0,"cr":0,"turns":0})
        m["in"]+=i; m["out"]+=ot; m["cc"]+=cc; m["cr"]+=cr; m["turns"]+=1
        # Two bases per turn (DIVE-4037): `tot` = API-equivalent cost
        # (excludes cache-read), `qta` = plan/quota consumption (all four
        # classes). They are carried side by side rather than one being
        # derived later, because the task-attribution below sums turns and
        # a ratio computed after the fact cannot be re-split per task.
        # DIVE-4589 adds cache-read as a fifth member: the per-ACCOUNT
        # board reports it (it is ~97% of a plan's meter), and like the
        # two bases above it cannot be re-split out of a sum computed
        # after the fact.
        turns.append((ts, ot, i+ot+cc, i+ot+cc+cr, cr, sid))
    if pins:
        goal_pins[name] = pins
    # A partial read of ONE agent still makes the company total partial: the row
    # is flagged even though its (understated) tokens are still reported.
    if denied:
        unreadable.append({"name": name, "reason": denied})
    if not models:
        continue
    # TWO BASES, both first-class (DIVE-4037). `total` is unchanged and keeps
    # its meaning — input + output + cache-write — which is the API-EQUIVALENT
    # COST basis: a cache read bills at ~0.1x fresh input, so this figure
    # approximates money and is the right denominator for value ranking.
    #
    # `quota` adds cache-read: all four classes, which is what a flat-rate
    # PLAN's own meter charges for. That is the number that runs out. Measured
    # 2026-09-07 on this fleet: `main` moved 9.8M on the cost basis against
    # ~400M on the quota basis, so a capacity reader looking at `total` was
    # seeing ~2% of what consumes the subscription (DIVE-4028's first-party
    # datum: an 18-minute task, 98.2% cache reads, took 9% of a weekly pool).
    #
    # Neither replaces the other and neither is silently redefined: they answer
    # different questions and every presenter below names which one it is
    # showing. What cache-read WEIGHS on each vendor's meter is provider-
    # specific and only measured (n=1) on OpenAI/Codex, so `quota` is
    # deliberately an UNWEIGHTED sum of tokens moved — an upper bound on plan
    # consumption, not a claim that every vendor charges cache reads at 1.0x.
    total  = sum(m["in"]+m["out"]+m["cc"] for m in models.values())
    quota  = sum(m["in"]+m["out"]+m["cc"]+m["cr"] for m in models.values())
    output = sum(m["out"] for m in models.values())
    cread  = sum(m["cr"] for m in models.values())
    # Claude's freshest percentages live in its statusline cache. Codex's were
    # taken from the newest included token_count snapshot above.
    if agent_type == "claude":
        cache = os.path.join(home, ".claude", "statusline-last.json")
        try:
            sc = json.load(open(cache))
            rl = sc.get("rate_limits") or {}
            five  = (rl.get("five_hour") or {}).get("used_percentage")
            seven = (rl.get("seven_day") or {}).get("used_percentage")
            # DIVE-4430: the RESET epoch travels with the percentage, from the
            # same cache read, because the pacing floor needs "how much of the
            # week is left" and a second reader for it would be a second thing
            # to drift. Absent/unparseable stays None — the floor treats an
            # unreadable reset as "stay armed", never as headroom.
            five_r  = (rl.get("five_hour") or {}).get("resets_at")
            seven_r = (rl.get("seven_day") or {}).get("resets_at")
        except Exception:
            pass
    for _m in models.values():
        _m.pop("_modelTs", None)
    # DIVE-9563: the same turns, by the box's own calendar day (the process TZ;
    # `agent activity` sets it to the box zone), for the app's "What {name} did".
    # A Codex seat's days come from its snapshot steps (cx_days, DIVE-9652),
    # one turn per token_count record, the same count models.codex.turns keeps.
    days = {}
    for _t in turns:
        _d = days.setdefault(time.strftime("%Y-%m-%d", time.localtime(_t[0])),
                             {"total": 0, "quota": 0, "turns": 0})
        _d["total"] += _t[2]; _d["quota"] += _t[3]; _d["turns"] += 1
    for _k, _c in cx_days.items():
        _d = days.setdefault(_k, {"total": 0, "quota": 0, "turns": 0})
        for _f in ("total", "quota", "turns"):
            _d[_f] += _c[_f]
    agent_rows.append({
        "days": days,
        "name": name, "account": meta.get("authProfile"),
        "models": models, "total": total, "quota": quota,
        # DIVE-5504: Codex's input split three ways, priced at OpenAI's own
        # published rates. An ESTIMATE of what the tokens would cost in credits
        # or on the API, never a plan percentage (those are fiveHourPct /
        # sevenDayPct, the provider's own figures, passed through untouched).
        **({"codexEstimate": codex_estimate(models["codex"])} if "codex" in models else {}),
        "output": output, "cacheRead": cread,
        "fiveHourPct": five, "sevenDayPct": seven,
        # DIVE-4430: epoch seconds, or null when the source had none.
        "fiveHourResetsAt": five_r, "sevenDayResetsAt": seven_r,
        **({"planWindow": False} if not plan_window else {}),
    })
    turns_by_agent[name] = sorted(turns)

# --- task attribution: each turn goes to the /goal dispatch that opened its span ---
# DIVE-5090. The old join gave every turn to the newest-started row whose
# [started_at, done_at-or-now] window contained it. Both ends of that window were
# wrong in the same direction: `started_at` is re-stamped on every re-start, so a
# row worked across five wakes kept only its LAST span (DIVE-5082: 84 s), and a
# `blocked` row never gets `done_at`, so its window ran to `now` forever and
# caught every turn the short windows missed. DIVE-4930, parked on a gate since
# 2026-09-24, was charged 10.3M of dev's 10.5M on 2026-09-27. DIVE-2058 only
# FLAGGED that number; it still printed first.
#
# A span now opens at a /goal nudge and covers only turns of the SAME SESSION
# after it, until the first of:
#   - the next /goal nudge in that session (another row, or the same row again),
#   - the row's done_at / delivered_at / parked_at, or its gate's need_asked_at
#     while that gate is still unanswered — each only when it is AFTER the nudge,
#     since those columns hold the LATEST event and an older span is closed by
#     its own next nudge instead.
# A turn in no span — a session nobody dispatched, the wrap-up after `task need`,
# a human talking to the seat — goes to `untracked[agent]` (rendered as
# "unattributed"). It is never handed to a row, so a parked row accrues nothing
# once its session ends, and tasks[] + untracked sum to the agent's own total.
#
# Why sessions and not the agent's whole timeline: a seat can run two sessions
# at once (a consolidate pass, a second pane), and a nudge in one says nothing
# about the other. Measured on dev 2026-09-28: 40 sessions in 36 h, every one
# opened with its nudge, 0 tokens before the first nudge in any of them.
tasks = []
untracked = {}
try:
    con = sqlite3.connect(task_db)
    con.row_factory = sqlite3.Row
    # A column this board lacks reads as NULL rather than failing the whole
    # select: a pre-migration board must still get its titles, and losing one
    # close event only lets a span run to its session's end.
    have = {c[1] for c in con.execute("PRAGMA table_info(tasks)")}
    want = ("ident", "title", "iteration", "status", "done_at", "delivered_at",
            "parked_at", "need_asked_at", "need_answered_at")
    rows = con.execute("SELECT " + ",".join(c if c in have else "NULL AS " + c for c in want)
                       + " FROM tasks").fetchall()
    con.close()
except Exception:
    rows = []
task_meta = {}
for r in rows:
    closes = [to_epoch(r["done_at"]), to_epoch(r["delivered_at"]), to_epoch(r["parked_at"])]
    if r["need_asked_at"] and not r["need_answered_at"]:
        closes.append(to_epoch(r["need_asked_at"]))
    task_meta[r["ident"]] = {
        "title": r["title"] or "",
        "iteration": r["iteration"],   # DIVE-478: maker→verifier loop round (NULL if not a loop)
        "status": r["status"],
        "closes": sorted(c for c in closes if c is not None),
    }

def _spans(pins):
    """[(start, end, ident)] for one session's nudges, oldest first. `end` is the
    row's first close at or after the nudge, or None. The NEXT nudge needs no
    end of its own: span_at takes the latest nudge at or before a turn."""
    out = []
    for start, ident in sorted(pins):
        end = next((c for c in (task_meta.get(ident) or {}).get("closes", [])
                    if c >= start), None)
        out.append((start, end, ident))
    return out

span_index = {}   # name -> sessionId -> ([starts], [spans])
for name, by_sid in goal_pins.items():
    for sid, pins in by_sid.items():
        sp = _spans(pins)
        span_index.setdefault(name, {})[sid] = ([x[0] for x in sp], sp)

def span_at(name, sid, ts):
    idx = (span_index.get(name) or {}).get(sid)
    if not idx:
        return None
    k = bisect.bisect_right(idx[0], ts)
    if not k:
        return None                     # before this session's first nudge
    start, end, ident = idx[1][k-1]
    if end is not None and ts >= end:
        return None                     # the span closed before this turn
    return ident

task_rows = {}    # (agent, ident) -> row

# --- historical auth-profile attribution (DIVE-4589) -----------------------
# The binding trail, oldest first per agent. A turn is attributed to the binding
# that was LIVE AT ITS OWN TIMESTAMP — never to the agent's current config,
# never to the binding at task start or task end. The whole point of the store
# is that those three answers diverge the moment a seat is rotated, and before
# this row all of them were the same wrong answer.
#
# ATTRIBUTION SOURCES, and they are reported, not blended:
#   binding-event             — an event at or before this turn. Proven.
#   current-binding-fallback  — no event that old; the agent's CURRENT registry
#                               binding is shown, explicitly as a fallback. This
#                               is what every turn before this row's deploy gets,
#                               because nothing was backfilled (a backfill would
#                               be a fabricated proof).
#   unknown                   — no event and no current binding either.
binds = {}
try:
    _bcon = sqlite3.connect(task_db)
    for _agent, _ts, _acct in _bcon.execute(
            "SELECT agent, ts, account FROM account_binding_events ORDER BY ts, id"):
        try:
            binds.setdefault(_agent, []).append((int(_ts), _acct))
        except (TypeError, ValueError):
            continue
    _bcon.close()
except Exception:
    # No table (a board that predates the migration) or no store at all. Not an
    # error: it is the honest "no history here", and every turn falls to the
    # fallback below wearing that label.
    binds = {}

_bind_keys = {a: [e[0] for e in ev] for a, ev in binds.items()}

def account_at(agent, ts):
    ev = binds.get(agent)
    if ev:
        i = bisect.bisect_right(_bind_keys[agent], ts)
        if i:
            acct = ev[i-1][1]
            # An explicit UNBOUND event (account NULL) is a proven absence of a
            # binding, not a missing answer — it must not fall through to the
            # current config, or removing a seat would re-attribute its past.
            return (acct if acct else None), "binding-event"
    cur = (agents.get(agent) or {}).get("authProfile")
    if cur:
        return cur, "current-binding-fallback"
    return None, "unknown"

accounts = {}

def _acct_bucket(key):
    return accounts.setdefault(key, {
        "account": key if key else None,
        "total": 0, "quota": 0, "output": 0, "cacheRead": 0, "turns": 0,
        "attribution": {"binding-event": 0, "current-binding-fallback": 0, "unknown": 0},
        "agents": {}, "tasks": {},
        # Per-turn (ts, quota, cacheRead), kept only so the anomaly diagnostics
        # below can sum the tokens moved BETWEEN two provider snapshots rather
        # than over the whole reporting window. Dropped before the payload is
        # emitted — it is working state, not an interface.
        "_turns": [],
    })

def _sub(d, key, ts_hint=None):
    return d.setdefault(key, {"name": key, "total": 0, "quota": 0,
                              "output": 0, "cacheRead": 0, "turns": 0})

for name, turns in turns_by_agent.items():
    for ts, out, tot, qta, cr, sid in turns:
        hit = None
        ident = span_at(name, sid, ts)
        if ident:
            hit = task_rows.get((name, ident))
            if hit is None:
                tm = task_meta.get(ident) or {}
                hit = task_rows[(name, ident)] = {
                    "ident": ident, "title": tm.get("title", ""),
                    "total": 0, "quota": 0, "output": 0, "turns": 0,
                    "iteration": tm.get("iteration"), "status": tm.get("status")}
            hit["total"]+=tot; hit["quota"]+=qta; hit["output"]+=out; hit["turns"]+=1
        else:
            u = untracked.setdefault(name, {"total":0,"quota":0,"output":0,"turns":0})
            u["total"]+=tot; u["quota"]+=qta; u["output"]+=out; u["turns"]+=1
        # Per-turn account attribution. Same single walk as the task attribution
        # above, deliberately: a turn is read once, and the account and the task
        # it lands on are decided from the SAME timestamp. A task that spans a
        # rebind therefore appears under both accounts, split at the event — that
        # is acceptance criteria 2 and 3, and it is a feature, not a double count.
        acct, conf = account_at(name, ts)
        b = _acct_bucket(acct or "")
        b["total"]+=tot; b["quota"]+=qta; b["output"]+=out; b["cacheRead"]+=cr
        b["turns"]+=1; b["attribution"][conf]+=1
        b["_turns"].append((ts, qta, cr))
        ab = _sub(b["agents"], name)
        ab["total"]+=tot; ab["quota"]+=qta; ab["output"]+=out; ab["cacheRead"]+=cr; ab["turns"]+=1
        if hit:
            tb = b["tasks"].setdefault(hit["ident"], {"ident": hit["ident"],
                                                      "title": hit["title"],
                                                      "total":0,"quota":0,"output":0,
                                                      "cacheRead":0,"turns":0})
            tb["total"]+=tot; tb["quota"]+=qta; tb["output"]+=out
            tb["cacheRead"]+=cr; tb["turns"]+=1

# --- task rows ---------------------------------------------------------------
# `dispatched` stays in the payload because two readers key on it: the
# `~N(unverified)` render (DIVE-2058/2312) and the per-row budget guard, which
# charges ONLY `dispatched == true` (cmd_heartbeat.sh _hb_task_verified_quota).
# Since DIVE-5090 a row exists only because a /goal dispatch opened the span its
# turns sit in, so the cross-check DIVE-2058 ran after the fact is now true by
# construction — a turn with no dispatch never reaches a row at all.
for name, row in ((r["name"], r) for r in agent_rows):
    # A Codex seat has no per-turn timeline (cumulative rollout snapshots, see
    # above), so none of it can reach a row. Its whole total is unattributed,
    # which keeps "tasks + unattributed = the agent's row" true for every seat.
    if (agents.get(name) or {}).get("type", "claude") == "codex":
        untracked[name] = {"total": row["total"], "quota": row["quota"],
                           "output": row["output"],
                           "turns": sum(m["turns"] for m in row["models"].values())}
for (name, ident), w in task_rows.items():
    tasks.append({"ident": ident, "title": w["title"], "assignee": name,
                  "total": w["total"], "quota": w["quota"],
                  "output": w["output"], "turns": w["turns"],
                  "iteration": w["iteration"], "dispatched": True})

# --- provider quota snapshots + anomaly diagnostics (DIVE-4589 sections 2/4) ---
# The samples are the history that <profile>/usage.json and account-usage.json
# used to overwrite. Read here so ONE payload carries both halves of the join the
# row was filed for: tokens moved, and the provider percentage that moved with
# them.
samples_by_account = {}
try:
    _scon = sqlite3.connect(task_db)
    for _a, _as_of, _fp, _fr, _sp, _sr, _src in _scon.execute(
            "SELECT account, as_of, five_pct, five_reset, seven_pct, seven_reset, source_agent "
            "FROM account_usage_samples WHERE as_of >= ? AND as_of <= ? ORDER BY account, as_of",
            (since, now)):
        samples_by_account.setdefault(_a, []).append({
            "asOf": int(_as_of), "fivePct": _fp, "fiveResetsAt": _fr,
            "sevenPct": _sp, "sevenResetsAt": _sr, "sourceAgent": _src})
    _scon.close()
except Exception:
    samples_by_account = {}

def _reset_between(a, b, pct_key, reset_key):
    """True when the window these two samples sit in is not the same window.

    Two independent tells, and either is enough: the vendor's own reset stamp
    changed, or the percentage went DOWN (a plan meter only rises inside a
    window). Both are needed — a vendor that stops reporting resets_at still
    resets, and a reset immediately followed by fresh burn can land back above
    where it started."""
    ra, rb = a.get(reset_key), b.get(reset_key)
    if ra and rb and ra != rb:
        return True
    pa, pb = a.get(pct_key), b.get(pct_key)
    if pa is not None and pb is not None and pb < pa:
        return True
    return False

def _per_m(delta, tokens):
    if delta is None or not tokens:
        return None
    return round(delta / (tokens / 1000000.0), 4)

for key, b in accounts.items():
    rows = samples_by_account.get(key, []) if key else []
    first = rows[0] if rows else None
    last  = rows[-1] if len(rows) > 1 else None
    b["quotaSnapshots"] = {
        "samples": len(rows),
        "firstAsOf": (first or {}).get("asOf"),
        "lastAsOf": (rows[-1]["asOf"] if rows else None),
        "sourceAgents": sorted({r["sourceAgent"] for r in rows if r.get("sourceAgent")}),
        "latest": (rows[-1] if rows else None),
    }
    # Section 4, and ONLY as an observational diagnostic: percentage points of
    # the provider's meter per 1M tokens we moved in the same interval. It is a
    # ratio between two things we observed, never an inference of the vendor's
    # accounting from API pricing (which section 4 forbids). Any missing leg
    # returns `unknown` with the reason named, because a ratio quietly computed
    # across a reset is worse than no ratio.
    # `unknown` is about the RATIO, not about the raw percentage-point delta: a
    # delta the provider itself moved is still a measurement even when we cannot
    # divide it by tokens we can vouch for. Keeping the two separate is what lets
    # the board show a real +11 while refusing to say what it was per 1M tokens.
    diag = {"unknown": None, "fromAsOf": None, "toAsOf": None,
            "quotaTokens": None, "cacheReadTokens": None,
            "sevenDayPpDelta": None, "fiveHourPpDelta": None,
            "sevenDayPpPerMQuota": None, "sevenDayPpPerMCacheRead": None,
            "fiveHourPpPerMQuota": None,
            "basis": "observational only — a ratio of two measurements, not a "
                     "claim about how the provider meters"}
    if last is None:
        diag["unknown"] = ("fewer than two provider snapshots inside the window"
                           if len(rows) < 2 else "no provider snapshots inside the window")
    elif _reset_between(first, last, "sevenPct", "sevenResetsAt"):
        diag["unknown"] = "the 7-day window reset between the two snapshots"
    else:
        lo, hi = first["asOf"], last["asOf"]
        qsum = sum(t[1] for t in b["_turns"] if lo <= t[0] <= hi)
        csum = sum(t[2] for t in b["_turns"] if lo <= t[0] <= hi)
        diag["fromAsOf"], diag["toAsOf"] = lo, hi
        diag["quotaTokens"], diag["cacheReadTokens"] = qsum, csum
        if first.get("sevenPct") is not None and last.get("sevenPct") is not None:
            diag["sevenDayPpDelta"] = round(last["sevenPct"] - first["sevenPct"], 4)
        if (first.get("fivePct") is not None and last.get("fivePct") is not None
                and not _reset_between(first, last, "fivePct", "fiveResetsAt")):
            diag["fiveHourPpDelta"] = round(last["fivePct"] - first["fivePct"], 4)
        diag["sevenDayPpPerMQuota"]     = _per_m(diag["sevenDayPpDelta"], qsum)
        diag["sevenDayPpPerMCacheRead"] = _per_m(diag["sevenDayPpDelta"], csum)
        diag["fiveHourPpPerMQuota"]     = _per_m(diag["fiveHourPpDelta"], qsum)
        if not qsum:
            diag["unknown"] = ("no tokens attributed to this account between the "
                               "two snapshots")
        # An attribution that is mostly fallback makes the ratio's denominator
        # uncertain, and section 4 says an uncertain attribution returns unknown.
        elif b["attribution"]["binding-event"] == 0:
            diag["unknown"] = ("no proven binding for any turn in the interval "
                               "(current-binding fallback only)")
    b["diagnostics"] = diag

account_rows = []
for key, b in sorted(accounts.items(), key=lambda kv: -kv[1]["quota"]):
    b.pop("_turns", None)
    b["agents"] = sorted(b["agents"].values(), key=lambda a: -a["quota"])
    b["tasks"]  = sorted(b["tasks"].values(),  key=lambda t: -t["quota"])
    # The row SAYS how it was attributed rather than leaving a reader to assume.
    att = b["attribution"]
    if att["binding-event"] and not (att["current-binding-fallback"] or att["unknown"]):
        b["attributionSource"] = "binding-event"
    elif att["binding-event"]:
        b["attributionSource"] = "mixed"
    elif att["unknown"] and not att["current-binding-fallback"]:
        b["attributionSource"] = "unknown"
    else:
        b["attributionSource"] = "current-binding-fallback"
    account_rows.append(b)

print(json.dumps({
    "window": {"since": since, "now": now},
    # DIVE-4037: the payload SAYS what each figure is made of. A consumer that
    # reads `total` and calls it burn is the defect this row was filed for, and
    # a number whose composition is only in a comment cannot be checked by the
    # thing reading it.
    "basis": {
        "total": {"name": "API-equivalent cost",
                  "formula": "input + output + cache_creation",
                  "use": "value ranking / what this would have cost on the API"},
        "quota": {"name": "plan consumption",
                  "formula": "input + output + cache_creation + cache_read",
                  "use": "capacity and alerting / what runs out",
                  "caveat": "unweighted token sum; per-provider cache-read "
                            "weighting is measured only on OpenAI/Codex (n=1, "
                            "DIVE-4028), so treat as an upper bound",
                  # DIVE-4037: the weight is DECLARED per provider rather than
                  # left implicit in an unweighted sum. Both providers are
                  # summed at 1.0x, but for different reasons and with
                  # different standing, and a consumer must be able to tell
                  # which figure rests on a measurement.
                  "providerWeights": {
                      # DIVE-5504: one observation, not a tariff. OpenAI's
                      # own credit rate prices a cached token at 1/20 of an
                      # uncached one; see basis.codexEstimate.
                      "codex": {"cacheRead": 1.0, "basis": "single observation",
                                "evidence": "DIVE-4028, n=1: 14,016,606 tokens "
                                            "(98.2% cache reads) = 9% of a "
                                            "weekly pool",
                                "notATariff": "OpenAI's Codex credit rate charges "
                                              "cached input at 1/20 of uncached; "
                                              "this weight is a capacity proxy, "
                                              "not a price"},
                      "claude": {"cacheRead": 1.0, "basis": "assumed",
                                 "evidence": "no first-party gauge-vs-token "
                                             "measurement; 1.0x is an upper "
                                             "bound, not a vendor statement"},
                  },
                  # Codex rollouts log CUMULATIVE per-session snapshots, not
                  # per-turn events, so a Codex seat's tokens are truthfully
                  # assignable to an agent but NOT to a task window. They are
                  # in `agents[].quota` and in NO `tasks[]` row — so summing
                  # tasks[].quota is not fleet plan burn on a mixed fleet.
                  "taskAttribution": {
                      "claude": "per-turn, attributed",
                      "codex": "agent-row only — cumulative rollout snapshots "
                               "cannot be assigned to a task window",
                  }},
        # DIVE-5504: the percentages are the PROVIDER's, read from its own
        # report, and nothing here ever stands in for one.
        "providerPct": {"name": "provider-reported window use",
                        "fields": "agents[].fiveHourPct / sevenDayPct",
                        "source": "Codex rollout rate_limits / Claude statusline",
                        "use": "how much of the plan's 5h / 7d window is used — "
                               "the only percentage; never derived from tokens"},
        "codexEstimate": {"name": "Codex token prices",
                          "fields": "agents[].codexEstimate",
                          "formula": "uncached input, cached input and output at "
                                     "OpenAI's published per-million rates for "
                                     "the turn's model",
                          "ratesAsOf": CODEX_RATES_AS_OF,
                          "use": "what the tokens cost in Codex credits / on the "
                                 "API; null when the model has no rate here",
                          "caveat": "OpenAI: credit rates do not determine "
                                    "included-plan usage; not a plan percentage"},
    },
    "agents": agent_rows, "tasks": tasks, "untracked": untracked,
    # DIVE-4589: usage by AUTH PROFILE, attributed per turn to the binding that
    # was live at that turn's timestamp. `agents[].account` above is unchanged
    # and still the seat's CURRENT binding — it is a config reading and is left
    # alone; this is the historical one, and the two are deliberately not merged
    # into a single field that would mean different things over time.
    "accounts": account_rows,
    # DIVE-1929: what this read COVERED, so a consumer can tell a company-wide
    # total from one agent's slice. Sets READ vs sets that EXIST — the count
    # never travels without it.
    "coverage": {
        # DIVE-9127: EVERY registered agent is expected, including types no
        # collector reads. Those are named in `unsupported` and keep the read
        # from claiming complete: their burn is unknown, never zero.
        "agentsExpected": len(agents) + len(unsupported),
        "agentsRead": len(agents) - len(unreadable),
        "unreadable": unreadable,
        "unsupported": unsupported,
        "complete": not unreadable and not unsupported,
    },
}))
PY
}

# usage_fmt_tokens — jq filter snippet: humanize an integer token count.
# (defined as a jq function string reused by the presenters)
USAGE_JQ_HELPERS='
  def htok: if . == null then "-"
            elif . >= 1000000 then ((. / 1000000 * 10 | floor) / 10 | tostring) + "M"
            elif . >= 1000 then ((. / 1000 * 10 | floor) / 10 | tostring) + "k"
            else (. | tostring) end;
  def pct(x): if x == null then "-" else ((x | floor | tostring) + "%") end;
  # DIVE-2312: a figure the collector has ALREADY flagged unverified must not
  # render as a bare number a reader can lift. DIVE-2058 put a ⚠ beside the
  # ident and a caveat under the table; both render correctly and three readers
  # in a row still quoted the number as fact — one of them the author of the
  # note warning about it. A marker cannot make a reader read it, so the
  # uncertainty has to travel INSIDE the value. The qualifier is ATTACHED with
  # no whitespace, which is the load-bearing part: the number then never
  # appears as a standalone whitespace-delimited field anywhere in the output,
  # so lifting the cell carries the word "unverified" with it.
  # Pass the flag as a bound $variable, not a bare filter — inside a jq
  # function body `.` is the value being formatted (a number), so `.dispatched`
  # would be evaluated against it and error.
  def qtok($unv): if $unv then "~" + htok + "(unverified)" else htok end;
  def shortmodel: if . == null then "-"
                  else (sub("^claude-";"") | sub("-20[0-9]+$";"")) end;
  # DIVE-4037: a payload with NO `quota` field predates the quota basis. Its
  # cost figure is the WRONG number to print under a QUOTA header — ~40x low on
  # agentic traffic — and printing it there is worse than the original defect,
  # because the reader now believes they are looking at plan consumption. So
  # ORDERING falls back to the cost basis (a board must still sort) while the
  # CELL renders "?", and usage_quota_note names the cause under the table.
  # (This is the DIVE-1929/2312 rule applied to a second absent field: a number
  # never renders confident when what produced it is unknown.)
  def qta:   if (.quota == null) then null else .quota end;
  def qtaN:  if (.quota == null) then (.total // 0) else .quota end;
  def qcell: if . == null then "?" else htok end;
  # DIVE-4037 (verifier residual, quinn): the same absence rule has to hold on
  # BOTH surfaces that render a quota cell, and it did not — TOP AGENTS went
  # through `qcell` while TOP TASKS open-coded the null test, so restoring
  # `.quota // .total` at the TOP TASKS site left the suite green. A rule
  # written twice is a rule held once. `qcellu` is `qcell` for a cell that also
  # carries the DIVE-2312 unverified qualifier; both surfaces now reach the
  # guard through `qta`, so there is one place to mutate and one place to test.
  def qcellu($unv): if . == null then "?" else qtok($unv) end;
'

# cmd_usage — entry point. Dispatches budget subcommand, else renders the board
# (no agent arg) or a single-agent detail view.
cmd_usage() {
  # loops subcommand: token spend aggregated over the
  # loop_runs table — the cost side of the loop control window. Read-only over
  # the shared (group-readable) tasks.db like `task loops`, so NO root needed —
  # handled before ensure_state's require_root.
  if [[ "${1:-}" == "loops" ]]; then
    shift
    cmd_usage_loops "$@"
    return
  fi

  ensure_state

  # budget subcommand is handled separately (its own store + writes).
  if [[ "${1:-}" == "budget" ]]; then
    shift
    cmd_usage_budget "$@"
    return
  fi

  # DIVE-9778: limit alerts — one quiet heads-up per AI subscription.
  if [[ "${1:-}" == "alerts" ]]; then
    shift
    cmd_usage_alerts "$@"
    return
  fi

  require_root

  local agent="" win_flag="24h" by="" acct=""
  local args=()
  for a in "$@"; do
    case "$a" in
      --7d|7d|--week)  win_flag="7d" ;;
      --24h|24h|--day) win_flag="24h" ;;
      # DIVE-4589: the historical-by-auth-profile views. NEW FLAGS ONLY — the
      # bare `usage`, `usage <agent>` and `--7d` forms are byte-for-byte what
      # they were, which is acceptance criterion 10.
      --by=*)          by="${a#--by=}" ;;
      --account=*)     acct="${a#--account=}" ;;
      --*)             fail "$E_USAGE" "unknown flag: $a" ;;
      *)               args+=("$a") ;;
    esac
  done
  [[ ${#args[@]} -le 1 ]] || fail "$E_USAGE" "usage: 5dive usage [<agent>] [--7d] [--json]"
  [[ ${#args[@]} -eq 1 ]] && agent="${args[0]}"
  case "$by" in
    ""|account|agent|task) ;;
    *) fail "$E_USAGE" "unknown --by=$by (account|agent|task)" ;;
  esac
  if [[ -n "$by" && "$by" != "account" && -z "$acct" ]]; then
    fail "$E_USAGE" "--by=$by needs --account=<profile> (fleet-wide --by=agent is the default board: 5dive usage)"
  fi
  [[ -n "$agent" && ( -n "$by" || -n "$acct" ) ]] \
    && fail "$E_USAGE" "name an agent OR an account view, not both"

  local since now data budgets
  since=$(( $(date +%s) - $(usage_window_secs "$win_flag") ))
  data=$(usage_collect "$since") || fail "$E_GENERIC" "failed to collect usage"
  budgets=$(usage_budget_load)

  if [[ -n "$acct" ]]; then
    usage_render_account "$data" "$acct" "${by:-summary}" "$win_flag"
  elif [[ "$by" == "account" ]]; then
    usage_render_accounts "$data" "$win_flag"
  elif [[ -n "$agent" ]]; then
    usage_render_agent "$data" "$agent" "$win_flag"
  else
    usage_render_board "$data" "$win_flag" "$budgets"
  fi
}

# usage_accounts_legend — the one line that stops the table below being read as
# a proof. Attribution and snapshot coverage are both reported per row; this
# says what the two words mean, once, instead of a footnote per row.
usage_accounts_legend() {
  printf '  ATTRIB: binding-event = the account was PROVEN live at each turn'\''s own timestamp;\n'
  printf '          current-binding-fallback = no binding event that old, so the seat'\''s CURRENT\n'
  printf '          account is shown and is NOT proof; mixed = both; unknown = neither.\n'
  printf '          Nothing was backfilled: turns older than the first recorded rebind can only\n'
  printf '          ever read as fallback. SNAP = provider quota snapshots inside the window.\n'
}

# usage_render_accounts <data> <win> — the per-AUTH-PROFILE board. Two seats on
# one profile aggregate into one row (criterion 1); one seat that moved mid-window
# contributes to two rows, split at the event (criterion 2).
usage_render_accounts() {
  local data="$1" win="$2"
  if (( JSON_MODE )); then
    jq -c '{ok:true, data:{window:.window, basis:.basis, accounts:.accounts,
            coverage:.coverage}}' <<<"$data"
    return
  fi
  local label; [[ "$win" == "7d" ]] && label="last 7d" || label="last 24h"
  echo "usage by auth profile — $label"
  usage_coverage_note "$data"
  jq -r "$USAGE_JQ_HELPERS"'
    def ppd: if . == null then "?" else ((if . > 0 then "+" else "" end) + (.*10|round|./10|tostring)) end;
    def pctof($n; $d): if $d == null or $d == 0 then "-" else (($n / $d * 1000 | floor) / 10 | tostring) + "%" end;
    (["ACCOUNT","QUOTA","CACHE-READ","CACHE%","5H Δ","7D Δ","SNAP","ATTRIB","SEATS"] | @tsv),
    (.accounts[] |
      [ (.account // "(unattributed)"),
        (.quota|htok), (.cacheRead|htok), pctof(.cacheRead; .quota),
        (.diagnostics.fiveHourPpDelta|ppd), (.diagnostics.sevenDayPpDelta|ppd),
        (.quotaSnapshots.samples|tostring), .attributionSource,
        ((.agents|map(.name))|join(",")) ] | @tsv)
    ' <<<"$data" | column -t -s $'\t' | sed 's/^/  /'
  # A delta that could not be computed says WHY, per account, instead of leaving
  # a bare "?" the reader has to guess at. Section 4: a reset, a missing
  # snapshot or an uncertain attribution all return unknown, named.
  jq -r '.accounts[] | select(.diagnostics.unknown != null)
          | "  ? \(.account // "(unattributed)"): no pp-per-1M-tokens ratio — \(.diagnostics.unknown)"' <<<"$data"
  usage_accounts_legend
}

# usage_render_account <data> <account> <by> <win> — one profile, optionally
# broken down. `--by=task` is the view that makes criterion 3 visible: one task
# legitimately appears under two profiles when it was worked across a rebind.
usage_render_account() {
  local data="$1" acct="$2" by="$3" win="$4" row
  row=$(jq -c --arg a "$acct" '.accounts[] | select(.account == $a)' <<<"$data")
  if [[ -z "$row" ]]; then
    if (( JSON_MODE )); then
      jq -cn --arg a "$acct" '{ok:true, data:{account:$a, quota:0, total:0, output:0,
        cacheRead:0, turns:0, agents:[], tasks:[], note:"no usage attributed in window"}}'
      return
    fi
    # NOT an error: an account with no attributed turns in the window is a real
    # answer, and failing here would make "idle" indistinguishable from "typo".
    echo "no usage attributed to account '$acct' in this window"
    return
  fi
  if (( JSON_MODE )); then
    jq -c --argjson r "$row" --arg by "$by" \
      '{ok:true, data:($r + {window:.window, by:$by})}' <<<"$data"
    return
  fi
  local label; [[ "$win" == "7d" ]] && label="last 7d" || label="last 24h"
  echo "$acct — $label"
  usage_coverage_note "$data"
  case "$by" in
    agent)
      jq -r "$USAGE_JQ_HELPERS"'
        (["AGENT","QUOTA","CACHE-READ","COST-BASIS","TURNS"] | @tsv),
        (.agents[] | [ .name, (.quota|htok), (.cacheRead|htok), (.total|htok),
                       (.turns|tostring) ] | @tsv)' <<<"$row" \
        | column -t -s $'\t' | sed 's/^/  /'
      ;;
    task)
      jq -r "$USAGE_JQ_HELPERS"'
        (["TASK","QUOTA","CACHE-READ","COST-BASIS","TURNS","TITLE"] | @tsv),
        (.tasks[] | [ .ident, (.quota|htok), (.cacheRead|htok), (.total|htok),
                      (.turns|tostring), (.title // "" | .[0:44]) ] | @tsv)' <<<"$row" \
        | column -t -s $'\t' | sed 's/^/  /'
      ;;
    *)
      jq -r "$USAGE_JQ_HELPERS"'
        "  quota basis:  \(.quota|htok)   (cache-read \(.cacheRead|htok))",
        "  cost basis:   \(.total|htok)",
        "  turns:        \(.turns)   seats: \((.agents|map(.name))|join(", "))",
        "  attribution:  \(.attributionSource)   (proven \(.attribution["binding-event"]), fallback \(.attribution["current-binding-fallback"]), unknown \(.attribution.unknown))",
        "  snapshots:    \(.quotaSnapshots.samples)\(if .quotaSnapshots.samples > 0 then "  from \(.quotaSnapshots.sourceAgents|join(","))" else "" end)",
        (if .diagnostics.unknown != null
         then "  7d Δ:         \(if .diagnostics.sevenDayPpDelta == null then "unknown" else "\(.diagnostics.sevenDayPpDelta) pp" end) — no pp-per-1M ratio: \(.diagnostics.unknown)"
         else "  7d Δ:         \(.diagnostics.sevenDayPpDelta) pp over \(.diagnostics.quotaTokens) quota tokens  (\(.diagnostics.sevenDayPpPerMQuota) pp/1M quota, \(.diagnostics.sevenDayPpPerMCacheRead) pp/1M cache-read — observational only)" end)
        ' <<<"$row"
      ;;
  esac
  usage_accounts_legend
}

# usage_coverage_note <collect_json> — the banner that turns a partial read into
# a visible one. Emits nothing when the read was whole.
#
# DIVE-1937: DIVE-1929 taught usage_collect to REPORT coverage and taught one
# consumer (proof scorecard's tokens row) to respect it. Every other presenter
# kept rendering the same numbers with no marker, which is not a fix that has
# shipped — it is a field that is collected and dropped, the shape that left
# DIVE-1908's TODAY_LABEL sitting unused. `5dive usage` / `5dive cost` are the
# verbs people actually run to check burn, so a partial read here is the same
# 21x understatement wearing a table.
#
# Three states, matching the scorecard: complete (silent), partial (named), and
# UNKNOWN — an older collector that reports no coverage at all is treated as
# partial, because an unlabelled total is exactly the thing that cannot be told
# apart from a short one.
usage_coverage_note() {
  jq -r '
    (.coverage // null) as $c
    | if $c == null then
        "  ⚠ COVERAGE UNKNOWN — this collector did not report which transcript sets it could read;",
        "    the figures below cannot be told apart from a partial read."
      elif ($c.unavailable == true) then
        "  ⚠ TOKEN BURN UNKNOWN — " + ($c.reason // "the usage source could not be read at all") + ".",
        "    Nothing below is a burn figure; unknown is not zero."
      elif ($c.complete == true) then empty
      else
        ($c.unreadable // []) as $u
        | ($c.unsupported // []) as $x
        # DIVE-9127: an older collector says complete:false only for unreadable
        # seats, so an empty $x with no $u still renders the PARTIAL banner.
        | (if ($u|length) > 0 or ($x|length) == 0 then
            "  ⚠ PARTIAL READ — " + (($c.agentsRead // 0)|tostring) + " of "
            + (if $c.agentsExpected == null then "?" else ($c.agentsExpected|tostring) end)
            + " agent transcript sets readable from here. This is NOT the fleet:"
          , ("    every figure below omits or understates " +
             (($u[:3] | map(.name + " (" + (.reason // "unreadable") + ")") | join("; ")))
             + (if ($u|length) > 3 then " … +" + ((($u|length)-3)|tostring) + " more" else "" end) + ".")
          , "    Re-run as root for a company-wide view."
          else empty end)
        , (if ($x|length) > 0 then
            "  ⚠ NO VISIBILITY — 5dive cannot read usage for "
            + ($x | map(.name + " (" + (.type // "?") + ")") | join(", "))
            + " yet. Their burn is unknown, not zero."
          else empty end)
      end' <<<"$1"
}

# usage_basis_legend — the one-line key for the two token columns (DIVE-4037).
#
# It is not decoration. Before this row, the single `TOTAL` column WAS the
# subscription figure as far as every reader was concerned, and it excluded
# ~98% of the tokens a flat-rate plan meters. Two columns with no key would
# replace one confident wrong number with two unlabelled ones, so the key ships
# on the same screen as the table — not in `--help`, which nobody reads while
# looking at a burn figure.
# It takes the payload so the per-provider weight line can name only the
# providers actually in this window (DIVE-4037 verifier round: the merge with
# DIVE-4034 started counting Codex cache reads at 1.0x, and a weight nobody
# stated is a weight nobody can check).
usage_basis_legend() {
  local data="${1:-}"
  printf '  %s\n' "API-EQ = input+output+cache-write (what this would have cost on the API — use for value ranking)"
  printf '  %s\n' "QUOTA  = API-EQ + cache-read (what a flat-rate plan meters — use for capacity; this is the number that runs out)"
  [[ -n "$data" ]] || return 0
  if [[ "$(jq -r '[.agents[]?.models? // {} | keys[]] | any(. == "codex")' <<<"$data" 2>/dev/null)" == "true" ]]; then
    printf '  %s\n' "QUOTA counts a cache read at 1.0x on BOTH providers: one observation on Codex (DIVE-4028, n=1; not a price — OpenAI's credit rate charges a cached token 1/20 of an uncached one), ASSUMED on Claude — so both are upper bounds. Codex tokens are agent-row only, never per-task."
    printf '  %s\n' "7D% is the provider's own figure; SHARE splits it by QUOTA, so SHARE is an estimate. \`5dive usage <agent>\` shows a Codex seat's cached/uncached split and credit estimate."
  fi
}

# DIVE-5504: the per-agent view's two further bases, each labelled. The
# provider's own 5h/7d percentages (passed through, never computed), and for a
# Codex seat its input split three ways and priced at OpenAI's published rates.
# Token counts never become a percentage here.
usage_render_provider_and_codex() {
  local row="$1"
  jq -r "$USAGE_JQ_HELPERS"'
    def p($v): if $v == null then "unknown" else "\($v|floor)%" end;
    "  Plan window used (provider-reported): 5h " + p(.fiveHourPct) + " · 7d " + p(.sevenDayPct)
    , (.codexEstimate // empty |
        "  Codex input: " + (.rawInput|htok) + " = " + (.uncachedInput|htok) + " uncached + "
          + (.cachedInput|htok) + " cached"
          + (if .rawInput > 0 then " (" + (((.cachedInput / .rawInput) * 100) | floor | tostring) + "% cached)" else "" end)
          + " · output " + (.output|htok)
      , (if .credits == null then
           "  Codex credits / API cost (estimate): no published rate for " + ((.model // "an unknown model")|tostring) + " in this CLI"
         else
           "  Codex credits (estimate, OpenAI Standard rates for " + .ratesFor + ", " + .ratesAsOf + "): "
             + (.credits|tostring) + " · API-equivalent: $" + (.apiUsd|tostring)
         end)
      , "  (Prices for these tokens, not plan use: OpenAI says credit rates do not set how much of a plan window a call takes.)")
  ' <<<"$row"
}

# usage_render_board — top agents + top tasks, sorted by tokens descending.
usage_render_board() {
  local data="$1" win="$2" budgets="$3"
  if (( JSON_MODE )); then
    jq -c --argjson b "$budgets" --arg win "$win" \
      '{ok:true, data: (. + {budgets:$b, windowLabel:$win})}' <<<"$data"
    return
  fi
  local label; [[ "$win" == "7d" ]] && label="last 7d" || label="last 24h"
  # Coverage FIRST: the tables below (agents AND tasks) come from one read, and
  # a header read after the numbers is a footnote. See usage_coverage_note.
  local cov_note; cov_note=$(usage_coverage_note "$data")
  [[ -n "$cov_note" ]] && { printf '%s\n' "$cov_note"; echo; }
  echo "TOP AGENTS — $label  (subscription tokens; no \$ — these run on the plan)"
  # DIVE-4037: TWO token columns, both named for what they are, and the old
  # `TOTAL` header is GONE rather than reused. The number under API-EQ is
  # bit-for-bit the number that used to sit under TOTAL — but a header that
  # keeps its name while a sibling column appears beside it is read as "the
  # total, and some detail", which is the misreading this row exists to end.
  #
  # ORDER is on QUOTA and that is deliberate: this board is the capacity view
  # (its own header says "these run on the plan"), so "TOP" must mean "closest
  # to running out". Ranking by API-EQ pointed at the seat writing the most
  # fresh tokens, not the seat about to wall.
  #
  # SHARE follows QUOTA for the same reason, and this is the load-bearing one:
  # SHARE apportions the account's vendor-reported 7D% across the agents on
  # that account, and the vendor's gauge is metering the PLAN. Apportioning a
  # plan-basis percentage by cost-basis weights hands the percentage to the
  # wrong seat — a cache-heavy agent (the shape that actually consumes a plan)
  # under-reports and a fresh-token-heavy one over-reports. 7D% itself is the
  # vendor's own figure and is basis-independent: it is passed through.
  jq -r "$USAGE_JQ_HELPERS"'
    # per-account QUOTA totals → each agent gets a share of its account 7d limit.
    (reduce .agents[] as $a ({}; .[$a.account // "-"] += ($a | qtaN))) as $acct
    | if (.agents | length) == 0 then "  (no supported-agent transcripts in window)"
      else
      (["AGENT","MODEL","OUTPUT","API-EQ","QUOTA","7D%","SHARE"] | @tsv),
      (.agents | sort_by(-(. | qtaN))[] |
        (.models | to_entries | max_by(.value.out).key | shortmodel) as $m |
        (. | qtaN) as $q | (. | qta) as $qshown |
        (if (.sevenDayPct != null and ($acct[.account // "-"] // 0) > 0)
         then (($q / $acct[.account // "-"]) * .sevenDayPct) else null end) as $share |
        [ .name, $m, (.output|htok), (.total|htok), ($qshown|qcell),
          pct(.sevenDayPct), (if $share==null then "-" else (($share|floor|tostring)+"%") end)
        ] | @tsv)
      end' <<<"$data" | column -t -s $'\t' | sed 's/^/  /'
  usage_basis_legend "$data"

  echo
  # DIVE-4037: TOP TASKS stays ordered by API-EQ, the opposite call from TOP
  # AGENTS, and the difference is the point. "Which task was expensive" is a
  # VALUE question — what did this outcome cost — and the cost basis is the
  # right denominator for it (it is also the basis the tokenmaxxing board and
  # `proof`'s tokens-per-outcome metric rank on, and those must not silently
  # re-rank). QUOTA is shown on every row so a capacity reader is never left
  # without it.
  echo "TOP TASKS — $label  (ranked by API-EQ cost)"
  jq -r "$USAGE_JQ_HELPERS"'
    if (.tasks | length) == 0 then "  (no task-attributed turns in window)"
    else
      (["TASK","AGENT","ITER","OUTPUT","API-EQ","QUOTA","TITLE"] | @tsv),
      (.tasks | sort_by(-.total)[:12][] |
        (.dispatched == false) as $unv |
        [ (.ident + (if $unv then " ⚠" else "" end)), .assignee,
          (if (.iteration // 0) > 0 then (.iteration|tostring) else "-" end),
          (.output|qtok($unv)), (.total|qtok($unv)),
          ((. | qta) | qcellu($unv)),
          (.title | if length > 38 then .[:37] + "…" else . end) ] | @tsv)
    end' <<<"$data" | column -t -s $'\t' | sed 's/^/  /'

  # DIVE-2058: rows with dispatched==false attribute tokens to a task with no
  # /goal dispatch found in its window — flag rather than let a misattributed
  # number stand unqualified (the DIVE-1817 13.8M incident).
  # DIVE-2312: this footnote is no longer what carries the caveat — the figures
  # themselves do. It stays as the explanation of the `~…(unverified)` form and
  # the pointer to why, not as the only place the reader can learn it.
  local flagged
  flagged=$(jq -r '[.tasks[] | select(.dispatched == false)] | length' <<<"$data" 2>/dev/null)
  if [[ "${flagged:-0}" -gt 0 ]]; then
    echo "  ⚠ ${flagged} row(s) above are marked ~N(unverified): tokens attributed to a task with no /goal dispatch found in its window — likely misattributed. Do not quote those figures as fact (see DIVE-2058, DIVE-2312)."
  fi

  # DIVE-5090: the turns no dispatch owns are printed, not dropped. Before this
  # line they had nowhere to be seen, which is how they ended up on a row.
  local unattr
  unattr=$(jq -r "$USAGE_JQ_HELPERS"'
    [(.untracked // {}) | to_entries[] | select((.value.total // 0) > 0)]
    | sort_by(-.value.total)
    | if length == 0 then empty
      else "  unattributed (turns in no /goal dispatch span, API-EQ): "
           + (map(.key + " " + (.value.total|htok)) | join(" · ")) end' <<<"$data" 2>/dev/null)
  [[ -n "$unattr" ]] && echo "$unattr"

  # over-budget callout: ⚠ at the soft cap, ⛔ at the ceiling (see `5dive cost`).
  local over
  over=$(jq -r "$USAGE_BNORM"'
    (reduce .agents[] as $a ({}; .[$a.name] = $a.total)) as $tot
    | [ $b | to_entries[] | .key as $k | (.value|bnorm) as $v | ($tot[$k] // 0) as $t
        | if   ($v.hard!=null and $t>=$v.hard)
            then "  ⛔ " + $k + " at ceiling: " + ($t|tostring) + " >= " + ($v.hard|tostring) + " tok"
          elif ($v.soft!=null and $t>=$v.soft)
            then "  ⚠ " + $k + " over soft cap: " + ($t|tostring) + " >= " + ($v.soft|tostring) + " tok"
          else empty end ]
    | .[]' --argjson b "$budgets" <<<"$data" 2>/dev/null)
  [[ -n "$over" ]] && { echo; echo "$over"; }
  # DIVE-2751: second instance of the same shape as cmd_task_show — this trailing
  # conditional render is the last command in the last function `cmd_usage` calls,
  # so `5dive usage` (the default board render; `usage board` parses "board" as an
  # AGENT name) exited 1 whenever NO agent was over its budget, i.e. on
  # the healthy path. Measured rc=1 on the installed CLI before this fix.
  return 0
}

# usage_render_agent — one agent: per-model breakdown + its tasks in window.
usage_render_agent() {
  local data="$1" agent="$2" win="$3"
  local row blind
  row=$(jq -c --arg n "$agent" '.agents[] | select(.name == $n)' <<<"$data")
  # DIVE-1937: this agent's own blind-spot entry, if the collector filed one.
  # A NAMED agent is the sharpest case of the DIVE-1929 lie: "no usage for
  # agent X" reads as "X was idle" when what actually happened is that this
  # caller was not allowed to look at X's transcripts.
  blind=$(jq -c --arg n "$agent" '(.coverage.unreadable // [])[] | select(.name == $n)' <<<"$data")
  # DIVE-9127: a type no collector reads is no visibility, not "idle or typo".
  local unsup
  unsup=$(jq -r --arg n "$agent" '(.coverage.unsupported // [])[] | select(.name == $n) | .type' <<<"$data")
  [[ -n "$unsup" ]] && fail "$E_GENERIC" \
    "5dive cannot read $unsup usage yet — no visibility, not zero ('$agent')"
  if [[ -z "$row" ]]; then
    [[ -n "$blind" ]] && fail "$E_PERMISSION" \
      "cannot read '$agent' transcripts: $(jq -r '.reason // "unreadable"' <<<"$blind") — this is NOT 'no usage', it is no visibility (try: sudo 5dive usage $agent)"
    fail "$E_GENERIC" "no usage for agent '$agent' in window (or unsupported agent type)"
  fi
  if (( JSON_MODE )); then
    # `partial` rides WITH the numbers: a consumer that reads .data.usage.total
    # must be able to see, in the same object, that the total is a floor.
    jq -c --arg n "$agent" \
      '{ok:true, data: {agent:$n, usage:(.agents[]|select(.name==$n)),
        tasks:[.tasks[]|select(.assignee==$n)],
        untracked:(.untracked[$n] // null),
        partial:(((.coverage.unreadable // [])|map(select(.name==$n))|first) // null)}}' <<<"$data"
    return
  fi
  if [[ -n "$blind" ]]; then
    # Row exists AND the agent is flagged: some of its transcript FILES were
    # denied mid-scan. The tokens shown are real but short of the truth.
    printf '  ⚠ PARTIAL — %s. The figures below are a FLOOR for %s, not its burn.\n\n' \
      "$(jq -r '.reason // "some transcripts unreadable"' <<<"$blind")" "$agent"
  fi
  local label; [[ "$win" == "7d" ]] && label="last 7d" || label="last 24h"
  echo "$agent — $label"
  jq -r "$USAGE_JQ_HELPERS"'
    (["MODEL","IN","OUT","CACHE-W","CACHE-R","TURNS"] | @tsv),
    (.models | to_entries
       | map(select((.value.in + .value.out + .value.cc + .value.cr) > 0))
       | sort_by(-.value.out)[] |
      [ (.key|shortmodel), (.value.in|htok), (.value.out|htok),
        (.value.cc|htok), (.value.cr|htok), (.value.turns|tostring) ] | @tsv)
    ' <<<"$row" | column -t -s $'\t' | sed 's/^/  /'
  # DIVE-4037: the per-agent view already printed all four classes and then a
  # single "total" that summed three of them — the reader had the cache-read
  # number in front of them and no total that included it. Both bases now get
  # a named line, and the quota line carries the ratio because that ratio is
  # the finding: on real agentic traffic it lands near 40x, and a reader who
  # sees "9.8M" against "393M" stops treating the first one as burn.
  jq -r "$USAGE_JQ_HELPERS"'
    (. | qta) as $q
    | "  API-EQ cost (input+output+cache-write): " + (.total|htok)
      + "   |   cache-read: " + (.cacheRead|htok)
    , (if $q == null then
         "  QUOTA / plan consumption: UNKNOWN — this collector predates the quota basis (DIVE-4037); the figure above is NOT plan burn"
       else
         "  QUOTA / plan consumption (all four classes): " + ($q|htok)
         + (if .total > 0 then "   (" + (((($q / .total) * 10 | floor) / 10)|tostring) + "x the API-EQ figure)" else "" end)
       end)' <<<"$row"
  usage_render_provider_and_codex "$row"
  echo
  echo "  tasks ($label):"
  jq -r "$USAGE_JQ_HELPERS"'
    if (.tasks | map(select(.assignee==$n)) | length) == 0 then "    (none attributed)"
    else (.tasks | map(select(.assignee==$n)) | sort_by(-.total)[] |
      (.dispatched == false) as $unv |
      "    " + .ident + (if $unv then " ⚠" else "" end) + "  " + (.total|qtok($unv)) + "  " + .title) end,
    (.untracked[$n] // null | if . == null or (.total // 0) == 0 then empty
     else "    (unattributed)  " + (.total|htok) + "  turns in no /goal dispatch span" end)
    ' --arg n "$agent" <<<"$data"
}

# --- loop token aggregation (DIVE-597) ---------------------------------------
# Read-only roll-up of loop_runs.tokens_spent — the cost side of the LOOP-7
# control window (pairs with `task loops`, which shows iteration/status/kill).
# Default: per-topology summary (loops, total tokens, ceiling sum) + a grand
# total. --by-loop: one row per loop run. --all includes finished loops
# (default: running only). JSON: {ok, data:{scope, total, byTopology|loops}}.
cmd_usage_loops() {
  tasks_db_init
  local by_loop=0 show_all=0
  local a
  for a in "$@"; do
    case "$a" in
      --by-loop) by_loop=1 ;;
      --all)     show_all=1 ;;
      *)         fail "$E_USAGE" "unknown flag: $a (usage loops [--by-loop] [--all])" ;;
    esac
  done
  local w="status='running'"; (( show_all )) && w="1=1"
  local total; total=$(db "SELECT COALESCE(SUM(tokens_spent),0) FROM loop_runs WHERE ${w};")

  if (( by_loop )); then
    if (( JSON_MODE )); then
      local rows; rows=$(dbfmt -json "SELECT loop_id, topology, status,
               COALESCE(tokens_spent,0) AS tokens, ceiling
             FROM loop_runs WHERE ${w} ORDER BY tokens_spent DESC, started_at DESC;")
      [[ -n "$rows" ]] || rows="[]"
      jq -cn --argjson r "$rows" --argjson t "${total:-0}" '{ok:true, data:{scope:"by-loop", total:$t, loops:$r}}'
    else
      dbfmt -box "SELECT loop_id, topology, status,
               COALESCE(tokens_spent,0)||'/'||COALESCE(CAST(ceiling AS TEXT),'∞') AS tokens
             FROM loop_runs WHERE ${w} ORDER BY tokens_spent DESC, started_at DESC;"
      printf 'total: %s tokens\n' "${total:-0}"
    fi
    return
  fi

  if (( JSON_MODE )); then
    local rows; rows=$(dbfmt -json "SELECT topology, COUNT(*) AS loops,
               COALESCE(SUM(tokens_spent),0) AS tokens, COALESCE(SUM(ceiling),0) AS ceiling
             FROM loop_runs WHERE ${w} GROUP BY topology ORDER BY tokens DESC;")
    [[ -n "$rows" ]] || rows="[]"
    jq -cn --argjson r "$rows" --argjson t "${total:-0}" '{ok:true, data:{scope:"by-topology", total:$t, byTopology:$r}}'
  else
    dbfmt -box "SELECT topology, COUNT(*) AS loops,
               COALESCE(SUM(tokens_spent),0) AS tokens, COALESCE(SUM(ceiling),0) AS ceiling
             FROM loop_runs WHERE ${w} GROUP BY topology ORDER BY tokens DESC;"
    printf 'total: %s tokens\n' "${total:-0}"
  fi
}

# --- per-agent token budget guardrails (DIVE-1019) ----------------------------
# Store: ${STATE_DIR}/usage-budgets.json — one entry per agent:
#   {"<agent>": {"soft":<tok>|null, "hard":<tok>|null, "hardStop":<bool>,
#                "notified":{"soft":<epoch>,"hard":<epoch>}, "stopped":<bool>}}
# Back-compat: a bare integer is read as a soft-only budget (the pre-DIVE-1019
# shape written by `budget set --daily`). `bnorm` normalizes on read.
#
# A budget is a rolling-24h token ceiling. Two levels:
#   soft (--daily)  → warn: alert the owner once per window, ⚠ on the board.
#   hard (--ceiling)→ stop: alert the owner AND — ONLY if hard-stop is opted in
#                     (--hard-stop, OFF by default) — turn the agent off
#                     (heartbeat off + stop). Default stays warn-only, because a
#                     silent kill on a working agent is the wrong insurance
#                     (per lodar); the hard-stop is an explicit, reversible choice.
# `budget check` is the enforcement engine (idempotent; run by the heartbeat).
USAGE_BUDGETS_FILE="${STATE_DIR}/usage-budgets.json"
USAGE_BUDGET_STATE_FILE="${STATE_DIR}/usage-budget-state.json"

# jq snippet: normalize a stored budget value (int | object) → canonical object.
#
# DIVE-4037: `basis` says which token figure this agent's thresholds are
# measured against — "cost" (input+output+cache-write) or "quota" (all four
# classes). An ABSENT basis normalizes to "cost", and that is the whole
# back-compat story: every budget already on disk was chosen by a human
# looking at the old cost-basis burn, so reading those numbers on the quota
# basis would multiply the measured burn by ~40x against an unchanged
# threshold and trip every ceiling at once — on the agents that have
# `hardStop` on, that is a fleet-wide stop, fired by a presentation fix. A
# budget only moves basis when someone says so (`budget set --basis=`), and
# NEW budgets default to quota (see cmd_usage_budget set).
USAGE_BNORM='
  def bnorm: if type=="number" then {soft:., hard:null, hardStop:false, notified:{}, stopped:false, basis:"cost"}
             elif type=="object" then {soft:(.soft//null), hard:(.hard//null),
                    hardStop:(.hardStop//false), notified:(.notified//{}), stopped:(.stopped//false),
                    basis:(if (.basis=="quota") then "quota" else "cost" end)}
             else {soft:null, hard:null, hardStop:false, notified:{}, stopped:false, basis:"cost"} end;
'

usage_budget_load() {
  [[ -s "$USAGE_BUDGETS_FILE" ]] && cat "$USAGE_BUDGETS_FILE" 2>/dev/null || echo '{}'
}

# DIVE-11187: a cap is changed only through the root verbs, so the file is
# root's to write and the group's to read. The mode is set BEFORE the content
# lands, so an older, looser file is tightened by its next write.
usage_private_write() {  # <file> <text>
  [[ -e "$1" ]] || ( umask 027; : >"$1" )
  chmod 0640 "$1" 2>/dev/null || true
  printf '%s\n' "$2" >"$1"
}

usage_budget_save() { usage_private_write "$USAGE_BUDGETS_FILE" "$1"; }

# Resolve SOME agent's Telegram channel so budget alerts can reach the paired
# human via _task_send_owner. Mirrors the heartbeat gate-TTL sweep: try the
# invoking owner first, else the first claude agent that yields a channel, else
# (DIVE-9623) the first codex one: a box whose seats are all Codex got no alert.
usage_resolve_owner_channel() {
  _task_owner_channel 2>/dev/null && [[ -n "$TASK_CH_TOKEN" ]] && return 0
  local reg n; reg=$(registry_read 2>/dev/null || echo '{"agents":{}}')
  for n in $(jq -r '.agents | to_entries | (map(select((.value.type//"claude")=="claude")) + map(select(.value.type=="codex")))[] | .key' <<<"$reg" 2>/dev/null); do
    _task_agent_channel "$n" 2>/dev/null && [[ -n "$TASK_CH_TOKEN" ]] && return 0
  done
  return 1
}

cmd_usage_budget() {
  local sub="${1:-ls}"; shift || true
  case "$sub" in
    ls|list)
      local b; b=$(usage_budget_load)
      if (( JSON_MODE )); then jq -c "$USAGE_BNORM"'{ok:true,data:(with_entries(.value|=bnorm))}' <<<"$b"; return; fi
      jq -r "$USAGE_BNORM"'
        if length==0 then "no budgets set (5dive usage budget set <agent> --daily=<tok> [--ceiling=<tok>] [--hard-stop])"
        else (["AGENT","SOFT(warn)","CEILING(hard)","HARD-STOP","BASIS"]|@tsv),
             (to_entries[] | .value as $v | (.value|bnorm) as $n |
               [.key, ($n.soft|if .==null then "-" else tostring end),
                      ($n.hard|if .==null then "-" else tostring end),
                      (if $n.hardStop then "on" else "off" end),
                      $n.basis]|@tsv) end' <<<"$b" \
        | column -t -s $'\t'
      # DIVE-4037: a threshold is meaningless without the figure it is compared
      # against, and the two figures differ by ~40x on agentic traffic. A
      # cost-basis budget is named as the legacy one it is, in the same table.
      if [[ "$(jq -r "$USAGE_BNORM"'[to_entries[]|select((.value|bnorm).basis=="cost")]|length' <<<"$b")" != "0" ]]; then
        echo
        echo "  basis: quota = input+output+cache-write+cache-read (what the plan meters — predicts a wall)"
        echo "         cost  = input+output+cache-write only (API-equivalent; ~40x LOWER than plan burn on agentic traffic,"
        echo "                 so a cost-basis ceiling will not fire before the plan runs out)"
        echo "  move one:  5dive usage budget set <agent> --basis=quota   (re-pick the numbers: quota burn is far higher)"
      fi
      ;;
    set)
      require_root
      local agent="" daily="" ceiling="" hardstop="" basis=""
      for a in "$@"; do
        case "$a" in
          --daily=*)     daily="${a#--daily=}" ;;
          --ceiling=*)   ceiling="${a#--ceiling=}" ;;
          --hard-stop)   hardstop="true" ;;
          --no-hard-stop) hardstop="false" ;;
          --basis=*)     basis="${a#--basis=}" ;;
          --*) fail "$E_USAGE" "unknown flag: $a" ;;
          *) agent="$a" ;;
        esac
      done
      [[ -n "$agent" ]] || fail "$E_USAGE" "usage: 5dive usage budget set <agent> [--daily=<tok>] [--ceiling=<tok>] [--hard-stop] [--basis=quota|cost]"
      [[ -z "$daily"   || "$daily"   =~ ^[0-9]+$ ]] || fail "$E_USAGE" "--daily must be an integer token count"
      [[ -z "$ceiling" || "$ceiling" =~ ^[0-9]+$ ]] || fail "$E_USAGE" "--ceiling must be an integer token count"
      [[ -z "$basis" || "$basis" == "quota" || "$basis" == "cost" ]] \
        || fail "$E_USAGE" "--basis must be 'quota' (input+output+cache-write+cache-read, what the plan meters) or 'cost' (API-equivalent, excludes cache-read)"
      [[ -n "$daily" || -n "$ceiling" || -n "$hardstop" || -n "$basis" ]] \
        || fail "$E_USAGE" "nothing to set — pass --daily, --ceiling, --hard-stop, and/or --basis"
      if [[ -n "$daily" && -n "$ceiling" ]] && (( ceiling < daily )); then
        fail "$E_VALIDATION" "--ceiling ($ceiling) must be >= --daily ($daily)"
      fi
      local b cur had; b=$(usage_budget_load)
      # DIVE-4037: whether this agent ALREADY had a budget decides the default
      # basis, so it is read before the merge. A pre-existing entry keeps its
      # stored basis (legacy entries normalize to "cost") — silently re-basing
      # someone else's threshold is the 40x trip described on USAGE_BNORM. A
      # BRAND-NEW budget defaults to quota, because a new threshold has no
      # human expectation attached to it yet and cost basis cannot predict a
      # wall, which is the whole reason this row was filed.
      had=$(jq -r --arg n "$agent" 'has($n)' <<<"$b")
      cur=$(jq -c "$USAGE_BNORM"'(.[$n] // 0)|bnorm' --arg n "$agent" <<<"$b")
      [[ -z "$basis" && "$had" != "true" ]] && basis="quota"
      [[ -n "$daily"    ]] && cur=$(jq -c --argjson v "$daily"   '.soft=$v'     <<<"$cur")
      [[ -n "$ceiling"  ]] && cur=$(jq -c --argjson v "$ceiling" '.hard=$v'     <<<"$cur")
      [[ -n "$hardstop" ]] && cur=$(jq -c --argjson v "$hardstop" '.hardStop=$v' <<<"$cur")
      [[ -n "$basis"    ]] && cur=$(jq -c --arg v "$basis"       '.basis=$v'    <<<"$cur")
      # a change of limits re-arms alerting for the new thresholds
      cur=$(jq -c '.notified={}' <<<"$cur")
      b=$(jq -c --arg n "$agent" --argjson v "$cur" '.[$n]=$v' <<<"$b") \
        || fail "$E_GENERIC" "failed to update budget"
      usage_budget_save "$b"
      ok "budget set: $agent soft=$(jq -r '.soft//"-"' <<<"$cur") ceiling=$(jq -r '.hard//"-"' <<<"$cur") hard-stop=$(jq -r '.hardStop' <<<"$cur") basis=$(jq -r '.basis' <<<"$cur")" \
        "$(jq -c --arg n "$agent" '{agent:$n}+.' <<<"$cur")"
      ;;
    clear|rm|unset)
      require_root
      local agent="${1:-}"
      [[ -n "$agent" ]] || fail "$E_USAGE" "usage: 5dive usage budget clear <agent>"
      local b; b=$(usage_budget_load)
      b=$(jq -c --arg n "$agent" 'del(.[$n])' <<<"$b")
      usage_budget_save "$b"
      ok "budget cleared: $agent" "$(jq -c --arg n "$agent" '{agent:$n,cleared:true}' <<<'{}')"
      ;;
    check)
      cmd_usage_budget_check "$@"
      ;;
    *) fail "$E_USAGE" "unknown budget command: $sub (set|ls|clear|check)" ;;
  esac
}

# cmd_usage_alerts — DIVE-9778. The one setting behind /alerts in Telegram and
# the AI tab in the app: per subscription, which of «work starts waiting»,
# «it runs out» and «it's back» the owner hears about. Engine: src/lib/limit_alerts.sh.
#   5dive usage alerts [ls] [--json]
#   5dive usage alerts set <account> [--waiting=on|off] [--out=on|off] [--back=on|off]
#   5dive usage alerts check [--dry-run]
cmd_usage_alerts() {
  local sub="${1:-ls}"; [[ $# -gt 0 ]] && shift
  case "$sub" in
    ls|list)
      local rows; rows=$(limit_alerts_list)
      if (( JSON_MODE )); then jq -c '{ok:true,data:.}' <<<"$rows"; return 0; fi
      if [[ "$(jq -r 'length' <<<"$rows")" == "0" ]]; then echo "no AI subscriptions with a seat on this box"; return 0; fi
      jq -r '(["SUBSCRIPTION","SEATS","WORK WAITS","RUNS OUT","BACK","NOW"]|@tsv),
             (.[] | [.label, (.seats|tostring),
                     (if .alerts.waiting then "on" else "off" end),
                     (if .alerts.out then "on" else "off" end),
                     (if .alerts.back then "on" else "off" end),
                     .now.level] | @tsv)' <<<"$rows" | column -t -s $'\t'
      echo
      echo "  An agent that answers your clients goes silent when a subscription runs out."
      ;;
    set)
      require_root
      local acct="" a k v kv=()
      for a in "$@"; do
        case "$a" in
          --waiting=*|--out=*|--back=*)
            k="${a%%=*}"; k="${k#--}"; v="${a#*=}"
            case "$v" in on|true|1) v=true ;; off|false|0) v=false ;;
              *) fail "$E_USAGE" "--${k} takes on or off" ;; esac
            kv+=("${k}=${v}") ;;
          --*) fail "$E_USAGE" "unknown flag: $a (--waiting|--out|--back=on|off)" ;;
          *) [[ -z "$acct" ]] || fail "$E_USAGE" "one subscription at a time"; acct="$a" ;;
        esac
      done
      [[ -n "$acct" && ${#kv[@]} -gt 0 ]] \
        || fail "$E_USAGE" "usage: 5dive usage alerts set <account> [--waiting=on|off] [--out=on|off] [--back=on|off]"
      jq -e --arg a "$acct" 'any(.[]; .account == $a)' <<<"$("$_LA_ACCOUNTS_CMD")" >/dev/null 2>&1 \
        || fail "$E_VALIDATION" "no seat on this box uses the subscription '$acct' (see: 5dive usage alerts)"
      local res; res=$(limit_alerts_set "$acct" "${kv[@]}") || fail "$E_GENERIC" "could not save the alert setting"
      ok "limit alerts for ${acct}: $(jq -r '.alerts|to_entries|map("\(.key)=\(if .value then "on" else "off" end)")|join(" ")' <<<"$res")" "$res"
      ;;
    check)
      require_root
      local dry=0
      for a in "$@"; do case "$a" in --dry-run|--dry) dry=1 ;; *) fail "$E_USAGE" "unknown arg: $a" ;; esac; done
      local res; res=$(limit_alerts_check "$dry")
      if (( JSON_MODE )); then jq -c '{ok:true,data:.}' <<<"$res"
      elif jq -e '.skipped == true' <<<"$res" >/dev/null 2>&1; then echo "limit alerts: another check is running, so this one did nothing"
      else jq -r '"limit alerts: \(.checked) subscription(s), \(.fired|length) alert(s)" + (if (.fired|length)>0 then " — " + (.fired|map("\(.account) \(.event)")|join(", ")) else "" end)' <<<"$res"; fi
      ;;
    *) fail "$E_USAGE" "unknown alerts command: $sub (ls|set|check)" ;;
  esac
}

# cmd_usage_budget_check — the enforcement engine. Idempotent; safe to call
# every heartbeat tick. Computes each budgeted agent's rolling-24h burn, decides
# state (ok|soft|hard), alerts the owner ONCE per window per level (deduped via
# stored `notified` epochs), optionally hard-stops at the ceiling, and writes a
# cheap state cache (${USAGE_BUDGET_STATE_FILE}) that `watch` reads without
# rescanning transcripts. --dry-run computes + caches but neither alerts nor
# stops (used by tests and a safe first wiring).
cmd_usage_budget_check() {
  require_root
  local dry=0 a
  for a in "$@"; do
    case "$a" in
      --dry-run|--dry) dry=1 ;;
      --*) fail "$E_USAGE" "unknown flag: $a (usage budget check [--dry-run])" ;;
      *) fail "$E_USAGE" "unknown arg: $a" ;;
    esac
  done

  local b; b=$(usage_budget_load)
  local since now; now=$(date +%s); since=$(( now - 86400 ))
  # empty store → clear the cache and return quietly.
  if [[ "$(jq -r 'length' <<<"$b")" == "0" ]]; then
    usage_private_write "$USAGE_BUDGET_STATE_FILE" "$(jq -cn --argjson t "$now" '{updatedAt:$t,agents:{}}')"
    if (( JSON_MODE )); then jq -cn '{ok:true,data:{checked:0,soft:0,hard:0,stopped:0}}'; else echo "no budgets set — nothing to check"; fi
    return 0
  fi

  local data; data=$(usage_collect "$since") || fail "$E_GENERIC" "failed to collect usage"
  # DIVE-4037: TWO per-agent 24h burn maps. `burns` stays the cost basis so a
  # legacy (basis-absent) budget is enforced against exactly the figure its
  # threshold was chosen from; `burnsq` is the plan basis a quota budget is
  # enforced against. Both are carried into the plan and both land in the
  # state cache — the alert has to be able to say what the OTHER figure was,
  # because "you are at 82% of your ceiling" on a basis that cannot predict a
  # wall is the alert this row was filed about.
  local burns burnsq
  burns=$(jq -c  '[.agents[]|{key:.name,value:.total}]|from_entries' <<<"$data")
  burnsq=$(jq -c '[.agents[]|{key:.name,value:.quota}|select(.value!=null)]|from_entries' <<<"$data")
  # DIVE-1937: agents this read could not fully see. `// 0` below turns a blind
  # spot into a confident zero, and a confident zero is a PASSING budget check —
  # the check would report "ok" for an agent it never read. A partial burn is
  # still a FLOOR, so a crossing stays a real crossing and still fires; it is
  # only the "ok" verdict that is unearned, and that becomes "unknown".
  # DIVE-9127: a seat whose type no collector reads is blind by construction —
  # it has no burn entry at all, so without this it was the same confident 0.
  local blind; blind=$(jq -c '[((.coverage.unreadable // []) + (.coverage.unsupported // []))[]|{key:.name,value:true}]|from_entries' <<<"$data")

  # Evaluate each budgeted agent → decisions[] with what alerts/stops to fire,
  # plus the updated store and the state cache. jq does the classification; bash
  # executes the side effects (send/stop) it can't.
  local plan
  plan=$(jq -cn "$USAGE_BNORM"'
    ($budgets) as $B | ($burns) as $U | ($since) as $since | ($now) as $now
    | ($blind) as $BL | ($burnsq) as $Q
    | reduce ($B|keys[]) as $name (
        {store:{}, state:{}, acts:[]};
        ($B[$name]|bnorm) as $v
        | (($U[$name]) // 0) as $burnCost
        # DIVE-4037: an ABSENT quota is not 0 — a confident 0 is a PASSING
        # check, which is exactly the "ok verdict it never earned" that
        # DIVE-1937 removed for unreadable agents. A quota-basis budget whose
        # quota figure is missing falls back to the cost burn (a FLOOR: a
        # crossing is still a real crossing) and the state cache records the
        # quota figure as null so no reader can mistake it for a measurement.
        | (($Q[$name])) as $burnQuotaRaw
        | ($burnQuotaRaw // (($U[$name]) // 0)) as $burnQuota
        # the ENFORCED figure is whichever basis this budget declares.
        | (if $v.basis == "quota" then $burnQuota else $burnCost end) as $burn
        | (if   ($v.hard != null and $burn >= $v.hard) then "hard"
           elif ($v.soft != null and $burn >= $v.soft) then "soft"
           elif ($BL[$name] // false) then "unknown"
           else "ok" end) as $st
        # re-alert only if we have not already alerted for this level within the
        # current 24h window (notified epoch older than `since`, or absent).
        | (($v.notified.soft // 0) < $since) as $softDue
        | (($v.notified.hard // 0) < $since) as $hardDue
        | ($v.notified) as $noti
        | (if $st=="hard" and $hardDue then ($noti + {hard:$now, soft:$now})
           elif $st=="soft" and $softDue then ($noti + {soft:$now})
           elif $st=="ok" then {}
           else $noti end) as $noti2
        | (if $st=="hard" and $hardDue then [{name:$name,level:"hard",burn:$burn,
                 limit:$v.hard,hardStop:$v.hardStop,basis:$v.basis,
                 burnCost:$burnCost,burnQuota:$burnQuotaRaw}]
           elif $st=="soft" and $softDue then [{name:$name,level:"soft",burn:$burn,
                 limit:$v.soft,basis:$v.basis,
                 burnCost:$burnCost,burnQuota:$burnQuotaRaw}]
           else [] end) as $act
        | .store[$name]  = ($v + {notified:$noti2})
        # burn is NULL, not 0, when this caller could not read the agent — a 0 in
        # the state cache is what every downstream reader would treat as "quiet".
        | .state[$name]  = {burn:(if $st=="unknown" then null else $burn end),
                            basis:$v.basis,
                            burnCost:(if $st=="unknown" then null else $burnCost end),
                            burnQuota:(if $st=="unknown" then null else $burnQuotaRaw end),
                            soft:$v.soft, hard:$v.hard, hardStop:$v.hardStop,
                            state:$st, stopped:$v.stopped,
                            readable:(($BL[$name] // false) | not)}
        | .acts         += $act
      )' \
    --argjson budgets "$b" --argjson burns "$burns" --argjson burnsq "$burnsq" \
    --argjson blind "$blind" --argjson since "$since" --argjson now "$now")

  local new_store; new_store=$(jq -c '.store' <<<"$plan")
  local acts;      acts=$(jq -c '.acts' <<<"$plan")
  # Counts reflect what fires THIS run (deduped inside the plan) — reported for
  # both live and --dry-run (dry-run previews without executing).
  local n_soft n_hard n_stop
  n_soft=$(jq -r '[.[]|select(.level=="soft")]|length' <<<"$acts")
  n_hard=$(jq -r '[.[]|select(.level=="hard")]|length' <<<"$acts")
  n_stop=$(jq -r '[.[]|select(.level=="hard" and (.hardStop==true))]|length' <<<"$acts")

  # Fire side effects (unless dry-run).
  local chan_ok=0
  if (( ! dry )) && [[ "$(jq -r 'length' <<<"$acts")" != "0" ]]; then
    usage_resolve_owner_channel && chan_ok=1 || true
    local i cnt; cnt=$(jq -r 'length' <<<"$acts")
    for (( i=0; i<cnt; i++ )); do
      local an al ab alim ahs abasis aq
      an=$(jq -r ".[$i].name"     <<<"$acts")
      al=$(jq -r ".[$i].level"    <<<"$acts")
      ab=$(jq -r ".[$i].burn"     <<<"$acts")
      alim=$(jq -r ".[$i].limit"  <<<"$acts")
      ahs=$(jq -r ".[$i].hardStop // false" <<<"$acts")
      abasis=$(jq -r ".[$i].basis // \"cost\"" <<<"$acts")
      aq=$(jq -r ".[$i].burnQuota" <<<"$acts")   # may be null: unknown, not 0
      local btxt ltxt qtxt msg bnote
      btxt=$(jq -rn --argjson v "$ab"   "$USAGE_JQ_HELPERS"'$v|htok')
      ltxt=$(jq -rn --argjson v "$alim" "$USAGE_JQ_HELPERS"'$v|htok')
      if [[ "$aq" == "null" ]]; then qtxt="UNKNOWN (this collector predates the quota basis)"
      else qtxt=$(jq -rn --argjson v "$aq" "$USAGE_JQ_HELPERS"'$v|htok'); fi
      # DIVE-4037: the alert NAMES its basis. An alert that quotes a bare token
      # figure is why a seat could wall while `usage` looked comfortable — the
      # reader had no way to know the number could not predict a wall. A
      # cost-basis alert additionally carries the plan figure it is NOT
      # watching, so the gap is visible in the message that woke someone up.
      if [[ "$abasis" == "quota" ]]; then
        bnote=" [basis: quota — input+output+cache-write+cache-read, what the plan meters]"
      else
        bnote=" [basis: API-equivalent cost, EXCLUDES cache-read — plan consumption in the same window was ${qtxt}; a cost-basis ceiling does not predict a plan wall. Move it: 5dive usage budget set ${an} --basis=quota]"
      fi
      if [[ "$al" == "hard" ]]; then
        if [[ "$ahs" == "true" ]]; then
          # turn the agent OFF (heartbeat off THEN stop — stop alone revives).
          ( with_registry_lock cmd_heartbeat_off "$an" ) >/dev/null 2>&1 || true
          systemctl stop "5dive-agent@${an}.service" >/dev/null 2>&1 || true
          new_store=$(jq -c --arg n "$an" '.[$n].stopped=true' <<<"$new_store")
          msg="⛔ 5dive budget: ${an} hit its token CEILING (${btxt} / ${ltxt} in 24h) — agent turned OFF (heartbeat off + stopped). Re-enable with: 5dive heartbeat on ${an} && 5dive agent start ${an}${bnote}"
        else
          msg="⛔ 5dive budget: ${an} hit its token CEILING (${btxt} / ${ltxt} in 24h). Hard-stop is OFF, so it keeps running — review with: 5dive cost${bnote}"
        fi
      else
        msg="⚠ 5dive budget: ${an} crossed its soft cap (${btxt} / ${ltxt} in 24h). Review with: 5dive cost${bnote}"
      fi
      if (( chan_ok )); then _task_send_owner "$msg" "" >/dev/null 2>&1 || true; fi
    done
  fi

  # Persist store (dry-run leaves notified/stopped untouched) + state cache.
  (( ! dry )) && usage_budget_save "$new_store"
  usage_private_write "$USAGE_BUDGET_STATE_FILE" "$(jq -c --argjson t "$now" '{updatedAt:$t, agents:.state}' <<<"$plan")"

  local checked; checked=$(jq -r 'length' <<<"$b")
  # DIVE-1937: budgeted agents this read could not see. Counted and NAMED — a
  # check that silently skipped them would report the same "N agent(s), 0 soft,
  # 0 at ceiling" line as a check that actually cleared them.
  local n_unknown unknown_names
  n_unknown=$(jq -r '[.state[]|select(.state=="unknown")]|length' <<<"$plan")
  unknown_names=$(jq -r '[.state|to_entries[]|select(.value.state=="unknown")|.key]|join(", ")' <<<"$plan")
  if (( JSON_MODE )); then
    jq -cn --argjson c "$checked" --argjson s "$n_soft" --argjson h "$n_hard" --argjson st "$n_stop" \
      --argjson dry "$dry" --argjson u "$n_unknown" --argjson cov "$(jq -c '.coverage // null' <<<"$data")" \
      '{ok:true,data:{checked:$c,soft:$s,hard:$h,stopped:$st,unknown:$u,dryRun:($dry==1),coverage:$cov}}'
  else
    echo "budget check: ${checked} agent(s) — ${n_soft} soft, ${n_hard} at ceiling, ${n_stop} stopped$( ((dry)) && echo ' (dry-run)')"
    (( n_unknown > 0 )) && echo "  ⚠ ${n_unknown} NOT checked — transcripts unreadable from here or a type 5dive cannot read yet, burn is unknown (not 0): ${unknown_names}"
  fi
  # DIVE-2751 (found by main2 on iteration 1): third instance, and the one with a
  # live caller. The test above is INVERTED relative to health — n_unknown == 0 is
  # the GOOD state — so as the last statement of this branch it returned 1 on every
  # healthy run. cmd_heartbeat.sh's `_hb_budget_sweep` does
  #   out=$(cmd_usage_budget_check 2>/dev/null) || return 1
  # so the budget sweep reported failure on every healthy tick and only "succeeded"
  # when some agent's transcripts were unreadable. My first sweep missed this
  # because its pattern required `[[ ]]` AND a braced block; this is `(( ))` and
  # unbraced — see the widened guard in tests/task_show_exit_code_unit.sh.
  return 0
}

# cmd_cost — DIVE-1019 budget-focused burn view. Reuses the usage plumbing: one
# row per claude agent showing rolling-24h burn against its soft/ceiling budget
# with a state glyph. `5dive cost budget ...` proxies to the budget subcommand.
cmd_cost() {
  if [[ "${1:-}" == "budget" ]]; then shift; ensure_state; cmd_usage_budget "$@"; return; fi
  ensure_state
  require_root
  local win_flag="24h" a
  for a in "$@"; do
    case "$a" in
      --7d|7d|--week)  win_flag="7d" ;;
      --24h|24h|--day) win_flag="24h" ;;
      --*)             fail "$E_USAGE" "unknown flag: $a (usage: 5dive cost [--7d] [--json])" ;;
      *)               fail "$E_USAGE" "unknown arg: $a" ;;
    esac
  done
  local since data budgets
  since=$(( $(date +%s) - $(usage_window_secs "$win_flag") ))
  data=$(usage_collect "$since") || fail "$E_GENERIC" "failed to collect usage"
  budgets=$(usage_budget_load)

  # join burn ⋈ budget → rows with a computed state.
  # DIVE-1937: an agent this caller cannot read is its own row STATE, not a 0.
  # Before, a blind spot either vanished from the board (no budget set) or sat
  # there as "● 0 tok — ok", which is the exact sentence a reader checking burn
  # is looking for and the one thing this read cannot support. `readable:false`
  # rows keep their identity and lose their number.
  # DIVE-4037: both bases are joined in, and the ENFORCED one ($t) is selected
  # by the budget's own declared basis — the same selection cmd_usage_budget_check
  # makes. If this board ranked or state-graded on a different figure than the
  # engine enforces, the row would read "ok" for an agent the engine is about to
  # stop (or the reverse), which is a worse failure than the one being fixed.
  # An agent with NO budget has no declared basis, so its state is "-" either
  # way and it is graded on quota — the capacity-relevant figure.
  local rows
  rows=$(jq -c "$USAGE_BNORM"'
    (reduce .agents[] as $a ({}; .[$a.name]=$a.total)) as $burn
    | (reduce .agents[] as $a ({}; .[$a.name]=$a.quota)) as $burnq
    | ([(.coverage.unreadable // [])[]|{key:.name,value:(.reason // "unreadable")}]
       + [(.coverage.unsupported // [])[]|{key:.name,value:("5dive cannot read " + (.type // "this type") + " usage yet")}]
       |from_entries) as $blind
    | [ ( ($budgets|keys) + ($burn|keys) + ($blind|keys) ) | unique[] as $n
        | ($budgets[$n] // null) as $raw
        | (if $raw==null then null else ($raw|bnorm) end) as $b
        | (if $b==null then "quota" else $b.basis end) as $basis
        | ($burn[$n] // 0)  as $tc
        | ($burnq[$n]) as $tqRaw
        | ($tqRaw // $tc) as $tq
        | (if $basis=="quota" then $tq else $tc end) as $t
        | ($blind[$n] // null) as $why
        | (if $why!=null and ($burn[$n]//null)==null then true else false end) as $noread
        | { name:$n, burn:(if $noread then null else $t end),
            basis:$basis,
            burnCost:(if $noread then null else $tc end),
            burnQuota:(if $noread then null else $tqRaw end),
            readable:($why==null), blindReason:$why,
            soft:(if $b==null then null else $b.soft end),
            hard:(if $b==null then null else $b.hard end),
            hardStop:(if $b==null then false else $b.hardStop end),
            state:(if $b==null and $why!=null then "unknown"
                   elif $b==null then "-"
                   elif ($b.hard!=null and $t>=$b.hard) then "hard"
                   elif ($b.soft!=null and $t>=$b.soft) then "soft"
                   elif $why!=null then "unknown"
                   else "ok" end) } ]
    | sort_by(-(.burnQuota // .burnCost // -1))' --argjson budgets "$budgets" <<<"$data")

  if (( JSON_MODE )); then
    jq -cn --argjson r "$rows" --arg win "$win_flag" --argjson cov "$(jq -c '.coverage // null' <<<"$data")" \
      '{ok:true,data:{windowLabel:$win,agents:$r,coverage:$cov}}'
    return
  fi
  local label; [[ "$win_flag" == "7d" ]] && label="last 7d" || label="last 24h"
  local cov_note; cov_note=$(usage_coverage_note "$data")
  [[ -n "$cov_note" ]] && { printf '%s\n' "$cov_note"; echo; }
  echo "COST — $label  (subscription tokens; no \$ — agents run on the plan)"
  jq -r "$USAGE_JQ_HELPERS"'
    if (.|length)==0 then "  (no supported-agent transcripts in window)"
    else
      (["","AGENT","API-EQ","QUOTA","BASIS","SOFT","CEILING","HARD-STOP","STATE"]|@tsv),
      (.[] |
        (if   .state=="hard" then "⛔"
         elif .state=="soft" then "⚠"
         elif .state=="unknown" then "?"
         elif .state=="ok"   then "●"
         else " " end) as $g |
        [ $g, .name,
          (if .burnCost==null  then "?" else (.burnCost|htok)  end),
          (if .burnQuota==null then "?" else (.burnQuota|htok) end),
          # the basis cell marks WHICH of the two columns the thresholds are
          # compared against — with no budget there is nothing being compared.
          (if .soft==null and .hard==null then "-" else .basis end),
          (.soft|htok), (.hard|htok),
          (if .soft==null and .hard==null then "-" elif .hardStop then "on" else "off" end),
          (if   .state=="hard" then "OVER CEILING"
           elif .state=="soft" then "over soft cap"
           elif .state=="unknown" then "UNREADABLE — burn unknown"
           elif .state=="ok"   then "ok"
           else "no budget" end) ]|@tsv)
    end' <<<"$rows" | column -t -s $'\t' | sed 's/^/  /'
  usage_basis_legend "$data"
  # DIVE-4037: the specific unsafe combination, called out by name rather than
  # left for the reader to spot in the BASIS column — a threshold being
  # enforced against API-EQ while the plan is being consumed at QUOTA rate. The
  # ratio is printed because the ratio is the argument: a 40x gap means the
  # ceiling is effectively unreachable.
  local stale
  stale=$(jq -r "$USAGE_JQ_HELPERS"'
    [ .[] | select(.basis=="cost" and (.soft!=null or .hard!=null)
                   and .burnCost!=null and .burnQuota!=null and .burnCost>0
                   and .burnQuota > .burnCost)
      | "  ⚠ " + .name + " is graded on API-EQ (" + (.burnCost|htok)
        + ") while its plan burn is " + (.burnQuota|htok)
        + " (" + (((.burnQuota / .burnCost) * 10 | floor) / 10 | tostring)
        + "x) — this budget cannot fire before the plan runs out."
    ] | .[]' <<<"$rows" 2>/dev/null)
  [[ -n "$stale" ]] && { echo; printf '%s\n' "$stale"; \
    echo "    fix:  5dive usage budget set <agent> --basis=quota --daily=<tok> [--ceiling=<tok>]"; }
  echo
  echo "  set a budget:  5dive usage budget set <agent> --daily=<tok> [--ceiling=<tok>] [--hard-stop] [--basis=quota|cost]"
  # DIVE-2751 shape: the conditional render above is not the last statement —
  # keep an explicit success so a healthy board never exits non-zero.
  return 0
}

# --- activity log (DIVE-1022): "what your agent actually did" -----------------
# The trust surface the persistent-VM model can show and a resetting cloud agent
# can't: a structured per-run trail of FILES TOUCHED (Edit/Write/MultiEdit/
# NotebookEdit), COMMANDS RUN (Bash), and COST (tokens) — reconstructed from the
# same Claude Code session transcripts `usage` reads (each assistant turn logs
# message.content[] tool_use blocks + message.usage + a timestamp). Read-only;
# scoped to one agent, optionally to one task's start/done window.

# activity_collect <agent> <since_epoch> <task_start|-> <task_end|-> — emit one
# JSON object: {agent,window,files[],commands[],reads[],counts,tokens}. Bounded
# to the window by file mtime + per-turn timestamp; task window (if given as
# epochs) further clips which turns count.
activity_collect() {
  local agent="$1" since="$2" tstart="$3" tend="$4"
  A_AGENT="$agent" A_SINCE="$since" A_TSTART="$tstart" A_TEND="$tend" python3 -I - <<'PY'
import os, json, time, pwd, errno, sys, datetime as dt   # no glob: DIVE-3419

agent = os.environ["A_AGENT"]
since = int(os.environ["A_SINCE"])
now   = int(time.time())
def _opt(k):
    v = os.environ.get(k, "-")
    return int(v) if v not in ("-", "") else None
tstart = _opt("A_TSTART"); tend = _opt("A_TEND")

def to_epoch(s):
    if not s: return None
    s = s.strip()
    try:
        if s.endswith("Z"): s = s[:-1] + "+00:00"
        d = dt.datetime.fromisoformat(s.replace(" ", "T", 1) if " " in s and "T" not in s else s)
        if d.tzinfo is None: d = d.replace(tzinfo=dt.timezone.utc)
        return int(d.timestamp())
    except Exception:
        return None

# DIVE-3419 acceptance 4 — the guessed `/home/agent-<name>` fallback is gone,
# for the reason DIVE-3345 deleted it from the sibling spend scanner: a name with
# no account on this host has no transcript root, and inventing a path that then
# reads empty does not produce an empty activity trail, it produces an UNREAD one
# and renders it as "this agent did nothing".
_root = os.environ.get("A_HOME_ROOT") or ""      # test seam; unset in production
if _root:
    home = os.path.join(_root, "agent-" + agent)
else:
    try:
        home = pwd.getpwnam("agent-" + agent).pw_dir
    except KeyError:
        sys.exit("activity: no agent-%s account on this host — transcript root unresolvable" % agent)

files = {}      # mutated path -> {"edits":n, "last":ts}
reads = {}      # read path -> count
commands = []   # {"ts","cmd","desc"}
skills = {}     # DIVE-1026: skill name -> {"fires":n, "cold":n} (cold = fired, no follow-on tool)
counts = {"edit":0,"write":0,"multiedit":0,"notebook":0,"bash":0,"read":0,"turns":0}
tot = out = 0
seen_resp = {}   # DIVE-677: response -> [in, out, cc] already in tot/out
def unbilled(seen, rkey, vals):
    """DIVE-677: the part of `vals` not yet charged for API response `rkey`.
    Claude Code writes one line per content block of a response, each repeating
    its message.id and usage (output_tokens can be a partial streaming count on
    an early block), so each field is charged up to its largest value, once."""
    if not rkey:
        return vals                     # nothing to match it to: it counts
    prev = seen.get(rkey)
    if prev is None:
        seen[rkey] = list(vals)
        return vals
    seen[rkey] = [max(v, p) for v, p in zip(vals, prev)]
    return [max(0, v - p) for v, p in zip(vals, prev)]
lo = since if tstart is None else max(since, tstart)
hi = now   if tend   is None else tend

# DIVE-3419 acceptance 4, the DECISION and its reason, recorded here because the
# next reader will otherwise re-derive it: an activity log DOES owe a readability
# contract, but a REPORTING one, not the fail-closed NOT-REACHED contract its
# spend-scanning sibling owes. `_spend_scan_task_ids` must emit NO number when it
# is blind, because its caller PERSISTS what it returns over durable state and a
# short total silently becomes the record. Nothing consumes this trail that way —
# it is read by one human, about one agent, next to the trail itself. Refusing to
# render 40 commands because one project dir is mode 000 would destroy the whole
# surface to protect a token count that `5dive usage` reports properly anyway.
# So: emit the trail, and NAME what is missing from it. `partial` is non-empty
# exactly when this trail is short of the truth, and cmd_activity prints it above
# the numbers. What is refused is the old behaviour — a bare `continue` at every
# level, which made "unreadable" and "did nothing" the same rendering.
partial = []

def list_sessions(projects):
    """-> paths, appending a named reason to `partial` for each unread level.

    Same enumeration as usage_collect's (DIVE-3417/3419): os.listdir per level,
    because glob.glob() swallows the middle wildcard's OSError and cannot report
    what it skipped. ENOENT (rolled over mid-scan) and ENOTDIR (a regular file in
    projects/, which cannot hold <it>/*.jsonl) are real absences and stay silent.
    Dot-prefixed names are included, which glob hid at both levels.
    """
    out = []
    try:
        entries = sorted(os.listdir(projects))
    except OSError as e:
        # ENOENT = this agent has never run. Genuinely empty, not unread.
        if e.errno != errno.ENOENT:
            partial.append("transcript dir %s unreadable: %s" % (projects, e.strerror or e.errno))
        return out
    for d in entries:
        sub = os.path.join(projects, d)
        try:
            names = sorted(os.listdir(sub))
        except OSError as e:
            if e.errno not in (errno.ENOENT, errno.ENOTDIR):
                partial.append("project dir %s unreadable: %s" % (sub, e.strerror or e.errno))
            continue
        out.extend(os.path.join(sub, n) for n in names if n.endswith(".jsonl"))
        # DIVE-3468: subagent turns live one level deeper, in
        # <sid>/subagents/*.jsonl, and carry the PARENT's sessionId — so this
        # trail was silently short of the truth for exactly the sessions that
        # fanned work out. Same enumeration discipline as the level above:
        # ENOENT/ENOTDIR are real absences, anything else is NAMED in `partial`
        # rather than swallowed, which is the whole contract of this function.
        # Only <sid>/subagents/ is descended into — tool-results/ beside it is
        # not transcript turns.
        for n in names:
            subag = os.path.join(sub, n, "subagents")
            try:
                sa_names = sorted(os.listdir(subag))
            except OSError as e:
                if e.errno not in (errno.ENOENT, errno.ENOTDIR):
                    partial.append("subagent dir %s unreadable: %s" % (subag, e.strerror or e.errno))
                continue
            out.extend(os.path.join(subag, m) for m in sa_names if m.endswith(".jsonl"))
    return out

for path in list_sessions(os.path.join(home, ".claude", "projects")):
    try:
        if os.path.getmtime(path) < lo:  # whole file predates window
            continue
    except OSError as e:
        if e.errno != errno.ENOENT:      # vanished mid-scan is fine; denied is not
            partial.append("transcript %s unreadable: %s" % (path, e.strerror or e.errno))
        continue
    try:
        f = open(path, "r", errors="ignore")
    except OSError as e:
        if e.errno != errno.ENOENT:
            partial.append("transcript %s unreadable: %s" % (path, e.strerror or e.errno))
        continue
    pending_cold = []   # DIVE-1026: skill fires in THIS session awaiting a follow-on tool
    with f:
        for line in f:
            if '"tool_use"' not in line and '"usage"' not in line:
                continue
            try:
                o = json.loads(line)
            except Exception:
                continue
            if o.get("type") != "assistant":
                continue
            ts = to_epoch(o.get("timestamp"))
            if ts is None or ts < lo or ts > hi:
                continue
            msg = o.get("message") or {}
            u = msg.get("usage") or {}
            # DIVE-677: usage once per response; its tool_use blocks are still
            # read per line below, since each line carries a different block.
            i, o_, cc = unbilled(seen_resp, msg.get("id") or o.get("requestId"),
                                 [int(u.get("input_tokens") or 0), int(u.get("output_tokens") or 0),
                                  int(u.get("cache_creation_input_tokens") or 0)])
            tot += i + o_ + cc
            out += o_
            content = msg.get("content") or []
            if not isinstance(content, list):
                continue
            saw_tool = False
            for b in content:
                if not isinstance(b, dict) or b.get("type") != "tool_use":
                    continue
                saw_tool = True
                nm = b.get("name") or ""
                inp = b.get("input") or {}
                if nm == "Skill":
                    sn = ((inp.get("skill") or inp.get("command") or "?").strip()) or "?"
                    skills.setdefault(sn, {"fires": 0, "cold": 0})["fires"] += 1
                    pending_cold.append(sn)      # cold until a later tool acts on it
                    continue
                # any NON-Skill tool = follow-on work → pending skill fires were used
                pending_cold = []
                if nm == "Bash":
                    cmd = (inp.get("command") or "").strip()
                    commands.append({"ts": ts, "cmd": cmd, "desc": (inp.get("description") or "").strip()})
                    counts["bash"] += 1
                elif nm in ("Edit", "Write", "MultiEdit", "NotebookEdit"):
                    p = inp.get("file_path") or inp.get("notebook_path") or "?"
                    e = files.setdefault(p, {"edits": 0, "last": ts})
                    e["edits"] += 1; e["last"] = max(e["last"], ts)
                    counts[{"Edit":"edit","Write":"write","MultiEdit":"multiedit","NotebookEdit":"notebook"}[nm]] += 1
                elif nm == "Read":
                    p = inp.get("file_path") or "?"
                    reads[p] = reads.get(p, 0) + 1
                    counts["read"] += 1
            if saw_tool:
                counts["turns"] += 1
        # DIVE-1026: end of session — any skill fire with no follow-on tool is "cold"
        for sn in pending_cold:
            skills[sn]["cold"] += 1

file_rows = sorted(({"path": p, "edits": v["edits"], "last": v["last"]} for p, v in files.items()),
                   key=lambda r: (-r["edits"], -r["last"]))
read_rows = sorted(({"path": p, "count": c} for p, c in reads.items()), key=lambda r: -r["count"])
skill_rows = sorted(({"name": n, "fires": v["fires"], "cold": v["cold"]} for n, v in skills.items()),
                    key=lambda r: (-r["fires"], r["name"]))
commands.sort(key=lambda c: c["ts"])

print(json.dumps({
    "agent": agent,
    "window": {"since": lo, "now": hi},
    "files": file_rows, "reads": read_rows, "commands": commands, "skills": skill_rows,
    "counts": counts, "tokens": {"total": tot, "output": out},
    "partial": partial,          # DIVE-3419: non-empty => this trail is SHORT
}))
PY
}

# cmd_activity — `5dive activity <agent> [--7d] [--task=DIVE-N] [--limit=N] [--json]`
cmd_activity() {
  ensure_state
  local agent="" win_flag="24h" task="" limit=25 a
  local args=()
  for a in "$@"; do
    case "$a" in
      --7d|7d|--week)  win_flag="7d" ;;
      --24h|24h|--day) win_flag="24h" ;;
      --task=*)        task="${a#--task=}" ;;
      --limit=*)       limit="${a#--limit=}" ;;
      --*)             fail "$E_USAGE" "unknown flag: $a (usage: 5dive activity <agent> [--7d] [--task=DIVE-N] [--limit=N])" ;;
      *)               args+=("$a") ;;
    esac
  done
  [[ ${#args[@]} -eq 1 ]] || fail "$E_USAGE" "usage: 5dive activity <agent> [--7d] [--task=TASK-N] [--limit=N] [--json]"
  agent="${args[0]}"
  [[ "$limit" =~ ^[0-9]+$ ]] || fail "$E_VALIDATION" "--limit must be an integer"
  require_root

  # resolve the window: a --task clips to that task's started/done span (and
  # widens the mtime floor to the task start), else the rolling 24h/7d window.
  local since tstart="-" tend="-" twin_label=""
  since=$(( $(date +%s) - $(usage_window_secs "$win_flag") ))
  if [[ -n "$task" ]]; then
    tasks_db_init
    local trow; trow=$(db "SELECT COALESCE(strftime('%s',started_at),'')||'|'||COALESCE(strftime('%s',done_at),'')||'|'||COALESCE(assignee,'')||'|'||COALESCE(title,'')
                          FROM tasks WHERE ident=$(sqlq "$task");" 2>/dev/null || echo "")
    [[ -n "$trow" ]] || fail "$E_NOT_FOUND" "no task $task"
    local ts_start ts_done t_assignee t_title
    IFS='|' read -r ts_start ts_done t_assignee t_title <<<"$trow"
    [[ -n "$ts_start" ]] || fail "$E_GENERIC" "$task hasn't started (no started_at) — nothing to attribute"
    tstart="$ts_start"; tend="${ts_done:-$(date +%s)}"
    since="$ts_start"
    twin_label="$task — ${t_title}"
    # default the agent arg to the task's assignee if the two disagree, but honor
    # an explicit agent (a task may have been worked by its assignee only).
  fi

  local data; data=$(activity_collect "$agent" "$since" "$tstart" "$tend") \
    || fail "$E_GENERIC" "failed to read activity for '$agent'"

  if (( JSON_MODE )); then
    jq -c --arg win "$win_flag" --arg task "$task" \
      '{ok:true, data: (. + {windowLabel:$win} + (if ($task|length)>0 then {task:$task} else {} end))}' <<<"$data"
    return
  fi

  local label; [[ "$win_flag" == "7d" ]] && label="last 7d" || label="last 24h"
  [[ -n "$task" ]] && label="$twin_label"
  echo "ACTIVITY — ${agent}  (${label})"
  # DIVE-3419: an unread level rides WITH the numbers it shortened, above them,
  # so the trail can never be mistaken for a complete one.
  local _pn; _pn=$(jq -r '(.partial // [])|length' <<<"$data")
  if [[ "$_pn" =~ ^[0-9]+$ && "$_pn" -gt 0 ]]; then
    printf '  ⚠ PARTIAL — %s level(s) could not be read; the counts below are SHORT of the truth, not low:\n' "$_pn"
    jq -r '(.partial // [])[] | "      " + .' <<<"$data"
  fi
  jq -r "$USAGE_JQ_HELPERS"'
    ((.counts.edit + .counts.write + .counts.multiedit + .counts.notebook)) as $ops |
    "  files touched: " + ((.files|length)|tostring) + " (" + ($ops|tostring) + " edits)"
    + "   commands: " + (.counts.bash|tostring)
    + "   reads: "    + (.counts.read|tostring)
    + "   skills: "   + ((.skills|length)|tostring)
    + "   turns: "    + (.counts.turns|tostring)
    + "   cost: "     + (.tokens.total|htok)' <<<"$data"
  echo
  echo "  FILES TOUCHED"
  jq -r --argjson lim "$limit" '
    if (.files|length)==0 then "    (none)"
    else ((.files[:$lim][] | "    \(.edits)×  \(.path)"),
          (if (.files|length) > $lim then "    (+\((.files|length)-$lim) more — raise --limit)" else empty end)) end' <<<"$data"
  echo
  echo "  SKILLS FIRED  (cold = fired, no follow-on tool action → a used-vs-fired signal)"
  jq -r '
    if (.skills|length)==0 then "    (none)"
    else (.skills[] | "    \(.fires)×  \(.name)" + (if .cold > 0 then "   — \(.cold) cold" else "" end)) end' <<<"$data"
  echo
  echo "  COMMANDS RUN (most recent ${limit})"
  jq -r --argjson lim "$limit" '
    if (.commands|length)==0 then "    (none)"
    else (.commands | reverse | .[:$lim] | .[] |
      "    " + (.ts|gmtime|strftime("%m-%d %H:%M")) + "  " +
      (if (.desc|length)>0 then .desc else (.cmd|gsub("\n";" ")|.[:80]) end)) end' <<<"$data"
}
