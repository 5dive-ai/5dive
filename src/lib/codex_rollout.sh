# -------- codex rollout — the one reader of a Codex seat's transcript -----------
#
# DIVE-9630. A Codex seat's transcript is its rollout files,
# `~/.codex/sessions/<y>/<m>/<d>/rollout-<stamp>-<thread id>.jsonl`. `5dive usage`
# (cmd_usage.sh) and the quota reader (codex_quota.sh) each parse them, and every
# OTHER transcript reader on the box (per-task tokens, loop spend) read
# `~/.claude/projects` only, so a Codex seat's rows were NOT-REACHED or skipped.
#
# CODEX_ROLLOUT_PY is a Python prelude: function definitions only, no top-level
# work. A reader prepends it to its own program:
#
#   python3 - <<PY
#   ${CODEX_ROLLOUT_PY}
#   ...reader...
#   PY
#
# or, where the reader is a quoted heredoc, `exec(os.environ["CODEX_ROLLOUT_PY"])`
# with the variable exported for that one call.
#
# THE SHAPE IT READS (measured on leo, codex-cli 0.172.0, 2026-11-30):
#   * the file name ends `-<thread id>.jsonl`, and the thread id is the same
#     string as `session_meta.payload.id` and the `CODEX_THREAD_ID` a tool call's
#     shell sees. That is the per-task signal, exactly as CLAUDE_CODE_SESSION_ID
#     names a Claude transcript (DIVE-3349).
#   * `event_msg/token_count` carries `info.total_token_usage`, CUMULATIVE within
#     the file. A snapshot is a running total: one turn's charge is the DIFFERENCE
#     from the previous snapshot, never the snapshot (DIVE-4815). A counter that
#     goes DOWN started a new epoch (a fresh process on the same file), and its
#     whole value is new spend.
#   * cached_input_tokens and cache_write_input_tokens are SUBSETS of
#     input_tokens. The limit-moving metric every other per-task reader uses is
#     input + output + cache-WRITE with cache-READ excluded, so a Codex turn
#     charges (input - cached) + output: the cache write is already inside input.
#
# Every reader here returns (value, reason): reason not None means a level could
# not be read, and the CALLER turns that into NOT-REACHED. A short list is never
# returned in its place: that is the DIVE-3419 fail-open, one level deeper.
# shellcheck disable=SC2034  # read by cmd_loop.sh
CODEX_ROLLOUT_PY='
import os as _cr_os, errno as _cr_errno, json as _cr_json, datetime as _cr_dt

def codex_ts(s):
    if not s: return None
    s = str(s).strip()
    try:
        if s.endswith("Z"): s = s[:-1] + "+00:00"
        d = _cr_dt.datetime.fromisoformat(s)
        if d.tzinfo is None: d = d.replace(tzinfo=_cr_dt.timezone.utc)
        return int(d.timestamp())
    except Exception:
        return None

def codex_list_rollouts(home):
    """-> (paths, reason). Every rollout under <home>/.codex/sessions, one level
    at a time (year/month/day), so an unreadable level is a REASON. A seat that
    never ran Codex has no sessions dir: empty, not unread."""
    root = _cr_os.path.join(home, ".codex", "sessions")
    try:
        years = sorted(_cr_os.listdir(root))
    except OSError as e:
        if e.errno == _cr_errno.ENOENT: return [], None
        return [], "codex sessions dir %s unreadable: %s" % (root, e.strerror or e.errno)
    level = [_cr_os.path.join(root, y) for y in years]
    for depth, label in ((1, "year"), (2, "month"), (3, "day")):
        nxt = []
        for path in level:
            try:
                names = sorted(_cr_os.listdir(path))
            except OSError as e:
                if e.errno in (_cr_errno.ENOENT, _cr_errno.ENOTDIR): continue
                return [], "codex %s dir %s unreadable: %s" % (label, path, e.strerror or e.errno)
            if depth == 3:
                nxt.extend(_cr_os.path.join(path, n) for n in names
                           if n.startswith("rollout-") and n.endswith(".jsonl"))
            else:
                nxt.extend(_cr_os.path.join(path, n) for n in names)
        level = nxt
    return level, None

def codex_thread_rollouts(home, tid):
    """-> (paths, reason). The rollout(s) of ONE thread: the file whose name ends
    `-<tid>.jsonl`. A resumed thread keeps writing its first file, so this is
    usually one path; more than one is summed by the caller, never picked from."""
    paths, why = codex_list_rollouts(home)
    if why is not None: return [], why
    suf = "-" + tid + ".jsonl"
    return [p for p in paths if _cr_os.path.basename(p).endswith(suf)], None

def codex_turn_charges(f):
    """Yield (epoch, tokens) per token_count snapshot in an open rollout file:
    the limit-moving charge of the turn(s) since the previous snapshot."""
    prev = None
    keys = ("input_tokens", "cached_input_tokens", "output_tokens")
    for line in f:
        if "\"token_count\"" not in line: continue
        try: o = _cr_json.loads(line)
        except Exception: continue
        p = o.get("payload") or {}
        if o.get("type") != "event_msg" or p.get("type") != "token_count": continue
        u = (p.get("info") or {}).get("total_token_usage")
        ts = codex_ts(o.get("timestamp"))
        if not isinstance(u, dict) or ts is None: continue
        cur = [int(u.get(k) or 0) for k in keys]
        if prev is None or any(c < q for c, q in zip(cur, prev)):
            d = cur                       # first snapshot, or a new counter epoch
        else:
            d = [c - q for c, q in zip(cur, prev)]
        prev = cur
        inp, cached, out = d
        tok = max(0, inp - cached) + out
        if tok: yield ts, tok

def _codex_file_turn(path, since):
    """-> (state, reason) for ONE rollout: the last of task_started /
    task_complete / turn_aborted in its tail. state is "idle", "busy", "none"
    (no marker in the tail) or None (no reading: reason says why)."""
    try:
        with open(path, "rb") as f:
            f.seek(0, 2); size = f.tell()
            f.seek(max(0, size - 4194304))
            tail = f.read()
    except OSError as e:
        return None, "rollout %s unreadable: %s" % (path, e.strerror or e.errno)
    for raw in reversed(tail.split(b"\n")):
        if b"\"task_" not in raw and b"\"turn_aborted\"" not in raw: continue
        try: o = _cr_json.loads(raw)
        except Exception: continue
        if o.get("type") != "event_msg": continue
        p = o.get("payload") or {}
        t = p.get("type")
        if t == "task_complete":
            if p.get("error"):
                return None, "last turn in %s ended on an error" % _cr_os.path.basename(path)
            return "idle", None
        if t == "turn_aborted":
            return "idle", None
        if t == "task_started":
            ts = codex_ts(o.get("timestamp"))
            if ts is None:
                return None, "open turn in %s has no readable start" % _cr_os.path.basename(path)
            if since is not None and ts < since:
                return None, "open turn in %s predates the running codex process" % _cr_os.path.basename(path)
            return "busy", None
    return "none", None

def codex_turn_state(home, since, now, stale):
    """-> (state, reason). DIVE-9643. The run-state of a Codex seat, from its rollouts:
    "busy" (a turn is open), "idle" (every turn closed), or None + reason.
    Reads the newest rollout AND every rollout written since <since> (the
    start of the running codex process), because a sub-agent writes its own file and
    the newest one closing says nothing about the parent turn. Any one open
    turn is busy; any one unreadable or errored file is no reading; idle needs
    every file closed. An open turn whose file has been silent for more than
    <stale> seconds is no reading, not busy: the caller judges a wedge."""
    paths, why = codex_list_rollouts(home)
    if why is not None: return None, why
    if not paths: return None, "no codex rollout"
    stamped = []
    for p in paths:
        try: stamped.append((_cr_os.path.getmtime(p), p))
        except OSError as e: return None, "rollout %s unstattable: %s" % (p, e.strerror or e.errno)
    stamped.sort(reverse=True)
    pick = [stamped[0]] + [x for x in stamped[1:20] if since is not None and x[0] >= since]
    seen = False
    for mtime, p in pick:
        st, why = _codex_file_turn(p, since)
        if st is None: return None, why
        if st == "busy":
            if now - mtime > stale:
                return None, "open turn in %s silent for %ds" % (_cr_os.path.basename(p), now - mtime)
            return "busy", None
        if st == "idle": seen = True
    if not seen: return None, "no turn marker in the newest rollout(s)"
    return "idle", None
'
