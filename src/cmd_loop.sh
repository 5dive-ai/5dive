
# -------- loops (LOOP-7) — agent-native multi-agent orchestration --------
#
# Verbs: spawn · verify · panel · map · until-dry · collect, all honoring
# --ceiling (per-loop token budget) and feeding the `task loops` control window
# (loop_runs board + --kill) and `usage loops` (token roll-up). The loops
# SKILL.md contract lives in the 5dive-ai/skills repo (loops/SKILL.md).
# Unit harnesses: tests/loop_*_unit.sh.
#
# Verbs wrap the EXISTING fleet primitives (no new in-process engine):
#   maker->verifier  = task add --verifier / task verify / task reject (DIVE-474)
#   control + kill    = task loops (DIVE-478) over the new loop_runs table
#   token accounting  = 5dive usage plumbing -> loop_runs.tokens_spent
# All verbs emit ONE json line (machine-facing, JSON-in/JSON-out) and honor
# --ceiling (per-loop token budget; low default; escalate-with-proof at limit).

cmd_loop() {
  local sub="${1:-help}"; shift || true
  case "$sub" in
    spawn)     cmd_loop_spawn "$@" ;;
    verify)    cmd_loop_verify "$@" ;;
    grade)     cmd_loop_grade "$@" ;;
    panel)     cmd_loop_panel "$@" ;;
    map)       cmd_loop_map "$@" ;;
    until-dry) cmd_loop_until_dry "$@" ;;
    collect)   cmd_loop_collect "$@" ;;
    status)    cmd_loop_status "$@" ;;
    # DIVE-761: marketplace loop packs — install/uninstall a recurring agentic
    # workflow (persona + skills + cadence) onto an agent. Distinct from the
    # orchestration verbs above; shares the `loop` namespace because both are "loops".
    install)   cmd_loop_pack install "$@" ;;
    uninstall) cmd_loop_pack uninstall "$@" ;;
    show)      cmd_loop_pack show "$@" ;;
    help|-h|--help) _loop_help ;;
    *)         fail "$E_USAGE" "unknown loop command: $sub (spawn|verify|grade|panel|map|until-dry|collect|status|install|uninstall|show)" ;;
  esac
}

# loop_id: a loop-run handle, distinct from a task ident. (Date.now is fine in
# bash; the no-Date constraint is workflow-script-only.)
#
# DIVE-2083: this handle lands under a PRIMARY KEY (loop_runs.loop_id), so a
# repeat is not a cosmetic clash — it is a hard INSERT failure on a live loop
# spawn, reaching the user as a raw `UNIQUE constraint failed` from sqlite
# rather than a handled condition. The pre-2083 form was one-second epoch plus
# 4 hex of $RANDOM, i.e. 15 bits of entropy inside a 1-second bucket; measured,
# 1000 draws in one second collide with near-certainty. Widened to three
# independent axes, so a repeat now needs all three to coincide at once:
#   1. nanosecond clock — separates draws inside the same second;
#   2. the drawing process's own pid ($BASHPID, which unlike $$ differs in every
#      subshell — loop spawns fan out through `( … ) &`);
#   3. 8 hex (32 bits) from /dev/urandom — a kernel CSPRNG, not bash's
#      per-subshell reseed, so it holds up even with the clock axis pinned.
# Deliberately NOT a retry-on-conflict loop: that treats the symptom and leaves
# the handle itself ambiguous for every other reader.
# Graded by tests/loop_id_collision_unit.sh (which INSERTs the draws under the
# real PRIMARY KEY rather than checking bash-side string uniqueness).
_loop_new_id() {
  local ns pid rnd
  ns=$(date +%s%N)
  # non-GNU date has no %N and echoes it literally — fall back to seconds.
  [[ "$ns" == *N* ]] && ns="$(date +%s)000000000"
  pid=$(printf '%x' "${BASHPID:-$$}")
  rnd=$(od -An -N4 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')
  [[ ${#rnd} -eq 8 ]] || rnd="$(printf '%04x%04x' $((RANDOM)) $((RANDOM)))"
  printf 'L-%s%s%s' "$ns" "$pid" "$rnd"
}

_loop_help() {
  cat <<'EOF'
5dive loop — agent-native multi-agent orchestration

  loop spawn  --role=maker|verifier|worker --agent=<type|name> --prompt="…"
              [--schema=<json>] [--ceiling=<tokens>] [--wait[=<sec>]]
  loop verify --target=<id> --verifier=<agent> [--accept="…"]
  loop grade  --target=<id> --verifier=<agent> [--accept="…"] [--threshold=<0-100>] [--wait]
  loop panel  --n=<k> --lens="correctness,security,repro" --claim="…" --quorum=<m>
  loop map    --over=<json-array> --do=<spawn-spec> [--max-concurrency=<n>]
  loop until-dry --round=<spawn-spec> --stop-after=<K> --dedup-key="…"
  loop collect --handles=<id,id,…>
  loop status  --handle=<loopId>

  loop install <slug> --onto=<agent> [--cron="…"] [--ceiling=<tokens>] [--dry-run]
              install a marketplace loop pack (recurring agentic workflow:
              persona + skills + cadence) onto an agent. loop show <slug> to peek.

  An installed loop is a scheduled task. Score it by a number instead of an
  opinion, and let it pause itself after 3 days without a rise (DIVE-5777):
    5dive task loop outcome <loop> --cmd="<command that prints one number>"
    5dive task loop resume <loop>      (more: 5dive task loop --help)

  Orchestration verbs: JSON in / JSON out, honor --ceiling (per-loop token budget;
  self-halt + escalate-with-proof at the limit). Humans watch + kill via
  `5dive task loops [--kill <loopId>]`; they never author a loop.
EOF
}

# Built-in LOW ceiling default (tokens) — safe direction per design §4: a loop
# never runs unbounded. Override order: --ceiling > $LOOP_CEILING_DEFAULT env
# (config surface, non-blocking open §7) > this built-in.
_LOOP_CEILING_BUILTIN=200000
_loop_eff_ceiling() {
  local c="$1"
  if [[ -n "$c" ]]; then printf '%s' "$c"; return; fi
  if [[ -n "${LOOP_CEILING_DEFAULT:-}" && "${LOOP_CEILING_DEFAULT}" =~ ^[1-9][0-9]*$ ]]; then
    printf '%s' "$LOOP_CEILING_DEFAULT"; return
  fi
  printf '%s' "$_LOOP_CEILING_BUILTIN"
}

# _spend_scan_task_ids <task_ids_json> <since_epoch> — the transcript scan that
# turns a set of task ids into a token total (input+output+cache-write,
# cache-read excluded — the same limit-moving metric as `5dive usage`).
#
# DIVE-2794 extracted this from _loop_refresh_spend UNCHANGED so the per-TASK
# budget sweep and the per-LOOP ceiling read spend through ONE implementation.
# The alternative was a second copy, and a second copy of a spend reader is how
# you get two guards that disagree about what a token is — the DIVE-2304
# fail-open would have had to be found and fixed twice.
#
# Contract: echoes an integer on success. Says NOTHING on failure and returns
# non-zero (rc 2); stderr is deliberately NOT swallowed here (see
# _loop_refresh_spend: a 2>/dev/null on this call is what hid the broken ceiling
# for its whole life). The NOT-REACHED bookkeeping stays with each CALLER,
# because "unreadable" means something different to a loop ceiling than to a
# task budget.
#
# DIVE-3345 — that contract was only half-built. Every caller was written around
# it (_loop_refresh_spend's rc-2 branch, the task-budget sweep's two "NOT
# verified this tick" branches), but NOTHING in here could produce a non-zero
# exit for an unreadable INPUT. An agent home that was missing, GUESSED, or
# merely unreadable by the calling uid made glob() return [], contributed
# nothing to `total`, and this function printed 0 and exited 0 — so the
# carefully-built fail-closed path above was bypassed by a fail-open one
# underneath it, and the failure looked exactly like an idle agent. Reported by
# `claude-luca` from a customer box whose first scan read 0 for EVERY row purely
# because it could not read peer agents' homes; it took a human's suspicion to
# catch, because nobody investigates a guard that never fires.
#
# The three states are separated below and ONLY the third is a legitimate 0:
#   * transcript root missing / unresolvable   -> NOT-REACHED, rc 2
#   * transcript root present but unreadable   -> NOT-REACHED, rc 2
#   * transcript root readable, nothing in it  -> 0, rc 0
_spend_scan_task_ids() {
  REGISTRY="$REGISTRY" TASK_DB="${TASKS_DB:-${STATE_DIR}/tasks/tasks.db}" \
    CODEX_ROLLOUT_PY="${CODEX_ROLLOUT_PY:-}" \
    LOOP_KIDS="$1" LOOP_SINCE="${2:-0}" python3 -I - <<'PY'
import os, json, glob, time, sqlite3, datetime as dt, pwd, errno, sys
exec(os.environ.get("CODEX_ROLLOUT_PY") or "")   # DIVE-9630: src/lib/codex_rollout.sh
# DIVE-3345: reasons collect here and are reported ONCE, at the end, by finish().
# Accumulating rather than exiting on the first one is deliberate: with several
# agents in the window the operator wants every blind spot named, not the first.
_nr = []
def not_reached(msg): _nr.append(msg)
def finish(total):
    if _nr:
        sys.stderr.write("spend-scan: NOT-REACHED — " + "; ".join(_nr) + "\n")
        raise SystemExit(2)      # say NOTHING on stdout: a 0 here IS the defect
    print(int(total)); raise SystemExit(0)
since = int(os.environ.get("LOOP_SINCE") or 0)
now = int(time.time())
try:    kids = [int(x) for x in json.loads(os.environ.get("LOOP_KIDS") or "[]")]
except Exception: kids = []
if not kids:
    print(0); raise SystemExit
def to_epoch(s):
    if not s: return None
    s = s.strip()
    try:
        if s.endswith("Z"): s = s[:-1] + "+00:00"
        d = dt.datetime.fromisoformat(s.replace(" ", "T", 1) if " " in s and "T" not in s else s)
        if d.tzinfo is None: d = d.replace(tzinfo=dt.timezone.utc)
        return int(d.timestamp())
    except Exception: return None
# child tasks -> assignee + window
wins = {}
try:
    con = sqlite3.connect(os.environ["TASK_DB"]); con.row_factory = sqlite3.Row
    q = "SELECT id,assignee,started_at,done_at FROM tasks WHERE id IN (%s)" % ",".join("?"*len(kids))
    for r in con.execute(q, kids).fetchall():
        a = r["assignee"];  s = to_epoch(r["started_at"])
        if not a or s is None: continue
        e = to_epoch(r["done_at"]) or now
        wins.setdefault(a, []).append({"start": max(s, since), "end": e, "tok": 0})
    con.close()
except Exception as e:
    # Same class as the home cases below: a task db we could not READ produced an
    # empty `wins`, therefore a total of 0, therefore a clean exit. (A task id
    # that is simply ABSENT from a readable db still yields 0 — deliberately left
    # alone: the loop caller derives kids from loop_runs.child_task_ids, which can
    # legitimately name a deleted row, and NOT-REACHING there would wedge live
    # loops over a row nobody will restore. Named here rather than fixed silently.)
    not_reached("task db %s unreadable: %s" % (os.environ.get("TASK_DB"), e))
for a in wins: wins[a].sort(key=lambda w: w["start"], reverse=True)
try:    reg = json.load(open(os.environ["REGISTRY"]))
except Exception: reg = {"agents": {}}
try:    _HOME_OVR = json.loads(os.environ.get("LOOP_HOME_OVERRIDE_JSON") or "{}")
except Exception: _HOME_OVR = {}
def home_of(name):
    if name in _HOME_OVR: return _HOME_OVR[name]  # test hook; unset in production
    try: return pwd.getpwnam("agent-"+name).pw_dir
    except KeyError: return None
    # DIVE-3345 acceptance 4: the old `return "/home/agent-"+name` was the same
    # fail-open wearing a different coat, and it is how DIVE-3344's `cli` rows
    # scored a number at all. A name with no account on this host has no
    # transcript root to read; inventing a path that then globs empty does not
    # produce 0 spend, it produces an unread one and calls it 0.
def probe_readable(home, projects):
    """-> (readable, reason). readable=True means we saw everything there was.

    The probe order is usage_collect's (DIVE-1929): the TRANSCRIPT DIR first,
    because a home is commonly mode 700 while the dir underneath it is still
    reachable by path, and probing the home first files a readable agent as a
    blind spot. ONE deliberate divergence from that function, named here because
    copying it silently would have re-imported a fail-open: usage treats a
    MISSING home as "this agent recorded nothing", since it is reporting fleet
    coverage over a roster. Here the home is derived from an agent the registry
    lists and a task the db says is started, so a missing home means our
    resolution is wrong — not that the agent is idle.
    """
    try:
        os.listdir(projects); return True, None
    except OSError as e:
        if e.errno in (errno.EACCES, errno.EPERM):
            return False, "transcript dir %s not readable by this uid (needs root)" % projects
        if e.errno != errno.ENOENT:
            return False, "transcript dir %s unreadable: %s" % (projects, e.strerror or e.errno)
    # ENOENT on the dir is ambiguous — a path under an UNREADABLE parent reports
    # "missing" too (os.path.exists lies here). Confirm it from the home.
    try:
        os.listdir(home)
    except OSError as e:
        if e.errno == errno.ENOENT:
            return False, "transcript root %s does not exist" % home
        if e.errno in (errno.EACCES, errno.EPERM):
            return False, "home %s not readable by this uid (needs root)" % home
        return False, "home %s unreadable: %s" % (home, e.strerror or e.errno)
    return True, None          # home readable, no transcript dir yet: genuinely idle

# DIVE-3468: enumerate the transcript set one level at a time, so an unread level
# is a REASON rather than a silently shorter list. Two levels are collected:
#
#     projects/<proj>/<sid>.jsonl                     the parent transcript
#     projects/<proj>/<sid>/subagents/*.jsonl         the sidechain turns
#
# ENOENT (a session rolling over mid-scan, or a session with no subagents) and
# ENOTDIR (a regular file where a dir would be — including `<sid>.jsonl` itself
# when probed for a subagents/ child) are real absences and stay silent, because
# both mean "nothing unread here". Anything else — EACCES on a 700 dir, ELOOP,
# EIO — is a read we could not perform and is returned as the reason.
def list_sessions(projects):
    """-> (paths, reason). reason is not None => this agent was not fully read."""
    out = []
    try:
        entries = sorted(os.listdir(projects))
    except OSError as e:
        if e.errno == errno.ENOENT:
            return [], None    # never run: genuinely empty, not unread
        return [], "transcript dir %s unreadable: %s" % (projects, e.strerror or e.errno)
    for d in entries:
        sub = os.path.join(projects, d)
        try:
            names = sorted(os.listdir(sub))
        except OSError as e:
            if e.errno in (errno.ENOENT, errno.ENOTDIR): continue
            return [], "project dir %s unreadable: %s" % (sub, e.strerror or e.errno)
        out.extend(os.path.join(sub, n) for n in names if n.endswith(".jsonl"))
        for n in names:
            subag = os.path.join(sub, n, "subagents")
            try:
                sa_names = sorted(os.listdir(subag))
            except OSError as e:
                if e.errno in (errno.ENOENT, errno.ENOTDIR): continue
                return [], "subagent dir %s unreadable: %s" % (subag, e.strerror or e.errno)
            out.extend(os.path.join(subag, m) for m in sa_names if m.endswith(".jsonl"))
    return out, None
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
total = 0
for name, ws in wins.items():
    meta = reg.get("agents", {}).get(name)
    if meta is None:
        # Unknown to the registry. The old `.get(name, {}).get("type","claude")`
        # DEFAULTED an unregistered assignee to a claude agent and then guessed
        # its home — two fail-opens in series, both landing on 0. We can neither
        # classify it nor locate it, and that is a failed read, not an idle one.
        not_reached("%s: not in the agent registry — cannot classify or locate" % name)
        continue
    atype = meta.get("type", "claude")
    # A seat with no transcript this reader knows (opencode, openclaw, hermes)
    # is a real skip, not a failed one, and the only `continue` here that still
    # means 0. DIVE-9630: codex is no longer one of them.
    if atype not in ("claude", "codex"): continue
    home = home_of(name)
    if home is None:
        not_reached("%s: no agent-%s account on this host — transcript root unresolvable" % (name, name))
        continue
    if atype == "codex":
        # DIVE-9630: a Codex seat's transcript is its rollout tree. Same window
        # rule as the claude branch below (newest-started window wins); the
        # per-turn charge and the cumulative-counter trap are the shared reader's.
        if "codex_list_rollouts" not in globals():
            not_reached("%s: codex rollout reader not loaded (CODEX_ROLLOUT_PY unset)" % name); continue
        lo = min(w["start"] for w in ws)
        rollouts, why = codex_list_rollouts(home)
        if why is not None:
            not_reached("%s: %s" % (name, why)); continue
        blind = False
        for path in rollouts:
            try:
                if os.path.getmtime(path) < lo: continue
                f = open(path, "r", errors="ignore")
            except OSError as e:
                if e.errno == errno.ENOENT: continue
                not_reached("%s: rollout %s unreadable: %s" % (name, path, e.strerror or e.errno))
                blind = True; break
            with f:
                for ts, tot in codex_turn_charges(f):
                    for w in ws:
                        if w["start"] <= ts <= w["end"]:
                            w["tok"] += tot; break
        if blind: continue
        total += sum(w["tok"] for w in ws)
        continue
    projects = os.path.join(home, ".claude", "projects")
    readable, why = probe_readable(home, projects)
    if not readable:
        not_reached("%s: %s" % (name, why)); continue
    lo = min(w["start"] for w in ws)
    blind = False
    # DIVE-3468: TWO globs, because a subagent's turns are not in the session
    # file. Claude Code writes sidechain turns to a sibling DIRECTORY,
    # projects/<proj>/<sid>/subagents/*.jsonl, which the one-level glob cannot
    # reach — while every turn in it carries the PARENT's sessionId, so the
    # attribution was always correct and only the path was out of range. The
    # design note this reader was built on asserted the opposite ("sidechain
    # turns land in the parent .jsonl, so a session-scoped sum picks them up for
    # free"); it is false, measured on two seats.
    #
    # It fails in the worst available direction: no error, no NOT-REACHED, just a
    # smaller correct-looking integer, under-charging exactly the rows that fan
    # work out to subagents — i.e. the expensive ones. Nothing inside the numbers
    # falsifies it.
    #
    # Measured: agent-quinn, 62 sidechain turns / 294,684 tokens (~9% of that
    # session) excluded; agent-dev3, 4 files / 434 turns / 1,059,608 tokens.
    # No double-count: the uuid sets of the parent and the subagent files are
    # DISJOINT on all four dev3 pairs, so adding the second glob adds turns
    # rather than re-counting them.
    #
    # The tool-results/ sibling in the same tree is NOT transcript turns and is
    # deliberately not enumerated — it is on all 9 readable seats, so a `*/*`
    # sweep here would have swept it in everywhere.
    #
    # AND NOT WITH glob.glob(). Reaching the files with a second glob is only
    # half the fix: glob SWALLOWS every OSError in a wildcard level and yields
    # nothing for that entry, so an unreadable subagents/ dir would go back to
    # being a silently smaller correct-looking integer — this row's own defect,
    # rebuilt one level deeper, by the change meant to remove it. (Caught by
    # `spend_scan_not_reached_unit.sh`'s unreadable-subagents arm, which reds on
    # the two-glob version.)
    #
    # So enumerate explicitly, same discipline as usage_collect's list_sessions
    # (DIVE-3417/3419). This also closes the PRE-EXISTING hole at the middle
    # level: `projects/*/*.jsonl`'s own middle wildcard was glob-swallowed here
    # too, so an unreadable PROJECT dir was already dropping out of this total
    # silently. probe_readable() covers the top and the per-file `except OSError`
    # below covers the bottom; nothing covered the middle.
    #
    # Verdict is NOT-REACHED, not a warning, because this reader's caller
    # (_loop_refresh_spend) PERSISTS what it returns over durable state — a short
    # total silently becomes the record. That is the DIVE-3419 split: the same
    # unread level is a reporting `partial` in cmd_activity and a hard rc 2 here.
    sessions, why = list_sessions(projects)
    if why is not None:
        not_reached("%s: %s" % (name, why)); continue
    seen_resp = {}   # DIVE-677: response -> [in, out, cc] already charged for this agent
    for path in sessions:
        try:
            if os.path.getmtime(path) < lo: continue
            f = open(path, "r", errors="ignore")
        except OSError as e:
            # ENOENT = the file vanished mid-scan (a session rolling over): a
            # real absence, tolerated. Anything else means we are blind to part
            # of this agent's spend, and a PARTIAL sum reported as a total is the
            # same fail-open at file granularity — a smaller lie, still a lie.
            if e.errno == errno.ENOENT: continue
            not_reached("%s: transcript %s unreadable: %s" % (name, path, e.strerror or e.errno))
            blind = True; break
        with f:
            for line in f:
                if '"usage"' not in line or '"assistant"' not in line: continue
                try: o = json.loads(line)
                except Exception: continue
                if o.get("type") != "assistant": continue
                ts = to_epoch(o.get("timestamp"))
                if ts is None: continue
                u = (o.get("message") or {}).get("usage") or {}
                tot = sum(unbilled(seen_resp, (o.get("message") or {}).get("id") or o.get("requestId"),
                                   [int(u.get("input_tokens") or 0), int(u.get("output_tokens") or 0),
                                    int(u.get("cache_creation_input_tokens") or 0)]))
                for w in ws:  # newest-started window wins (matches usage_collect)
                    if w["start"] <= ts <= w["end"]:
                        w["tok"] += tot; break
    if blind: continue          # do not fold a knowingly-partial agent into the total
    total += sum(w["tok"] for w in ws)
finish(total)
PY
}

# _spend_scan_task_sessions <task_ids_json> — DIVE-3349. The per-task reader that
# sits ALONGSIDE _spend_scan_task_ids above and answers a DIFFERENT question.
#
# That one keys on ASSIGNEE and globs every transcript under the seat's home
# inside the row's [started_at, done_at or now] window. A transcript line carries
# a timestamp and a usage block and NOTHING that names a task, so what it produces
# is the seat's whole spend for the WIDTH of the window — and the width is the
# row's wall-clock age. An OPEN, IDLE row therefore outscores an actively worked
# one, and two rows open on one seat are EACH billed the seat's full spend (they
# do not sum to the day; they each approach it). That is what DIVE-3343 removed
# the per-task budget over. Both halves compiled:
#   community/wiki/per-task-token-attribution-the-session-id-is-the-signal.md
#   community/wiki/a-task-attributed-token-figure-measures-the-rows-age-not-its-work.md
#
# This reader sums ONLY the transcripts NAMED by that row's session segments,
# clipped to each segment's own window. Contract — and every arm gets its OWN
# exit code, because a caller that maps any of them onto 0 rebuilds the DIVE-2304
# fail-open where "unreadable" and "idle" became the same observation:
#
#   rc 0 -> a real integer on stdout
#   rc 3 -> the word AMBIGUOUS. Two segments on ONE session overlap in time
#           across DIFFERENT rows. A refusal is the honest output and a SPLIT is
#           not: apportioning a seat's spend across its open rows is the invention
#           DIVE-3343 died of, wearing a better disguise (DIVE-3348 §1).
#   rc 4 -> the word NOT-REACHED. No segments at all; a segment whose session_id
#           is NULL (an invocation with no session — cron, a human shell, a
#           non-claude seat); or a named transcript that could not be found/read.
#
# NOT-REACHED on a PARTIALLY-named row is deliberate and it is the conservative
# call. Summing the named segments and quietly dropping the NULL ones returns a
# number that is real, smaller than the truth, and indistinguishable from a
# complete answer — and a figure that understates while LOOKING measured is worse
# than no figure, because only the second one can ever be caught.
#
# Says nothing on stdout but the one token; the CAUSE goes to stderr, unswallowed,
# for the reason written above _spend_scan_task_ids: a `2>/dev/null` on that call
# is what hid the broken ceiling for its whole life. Do not add one here.
_spend_scan_task_sessions() {
  TASK_DB="${TASKS_DB:-${STATE_DIR}/tasks/tasks.db}" REGISTRY="${REGISTRY:-}" \
    CODEX_ROLLOUT_PY="${CODEX_ROLLOUT_PY:-}" \
    SESS_KIDS="$1" python3 -I - <<'PY'
import os, json, errno, time, sqlite3, datetime as dt, pwd, sys
exec(os.environ.get("CODEX_ROLLOUT_PY") or "")   # DIVE-9630: src/lib/codex_rollout.sh
now = int(time.time())
def bail(word, rc, why):
    print(word); sys.stderr.write("task-sessions: %s (%s)\n" % (word, why)); raise SystemExit(rc)
try:    kids = [int(x) for x in json.loads(os.environ.get("SESS_KIDS") or "[]")]
except Exception: kids = []
if not kids: bail("NOT-REACHED", 4, "no task ids given")
def to_epoch(s):
    if not s: return None
    s = s.strip()
    try:
        if s.endswith("Z"): s = s[:-1] + "+00:00"
        d = dt.datetime.fromisoformat(s.replace(" ", "T", 1) if " " in s and "T" not in s else s)
        if d.tzinfo is None: d = d.replace(tzinfo=dt.timezone.utc)
        return int(d.timestamp())
    except Exception: return None
try:
    con = sqlite3.connect(os.environ["TASK_DB"]); con.row_factory = sqlite3.Row
    q = ("SELECT task_id,session_id,agent,started_at,ended_at FROM task_sessions "
         "WHERE task_id IN (%s)" % ",".join("?"*len(kids)))
    mine = con.execute(q, kids).fetchall()
except Exception as e:
    bail("NOT-REACHED", 4, "segment store unreadable: %s" % e)
if not mine: bail("NOT-REACHED", 4, "no session segments recorded for %s" % kids)
segs = []
for r in mine:
    st = to_epoch(r["started_at"])
    if st is None: bail("NOT-REACHED", 4, "segment on task %s has an unparseable started_at" % r["task_id"])
    if not (r["session_id"] or "").strip():
        bail("NOT-REACHED", 4, "task %s has a segment with NO session id (claimed outside a "
                               "session); refusing the assignee-window fallback" % r["task_id"])
    if not (r["agent"] or "").strip():
        bail("NOT-REACHED", 4, "segment on task %s names no seat, so its transcript has no home to open" % r["task_id"])
    segs.append({"tid": r["task_id"], "sid": r["session_id"].strip(),
                 "agent": r["agent"].strip(), "s": st, "e": to_epoch(r["ended_at"]) or now})
# --- overlap => AMBIGUOUS. Read the WHOLE table for these session ids, not just
# the requested rows: the row that overlaps mine is usually NOT the one asked about.
sids = sorted({g["sid"] for g in segs})
try:
    q = ("SELECT task_id,session_id,started_at,ended_at FROM task_sessions "
         "WHERE session_id IN (%s)" % ",".join("?"*len(sids)))
    allsegs = con.execute(q, sids).fetchall()
except Exception:
    allsegs = mine
by = {}
for r in allsegs:
    st = to_epoch(r["started_at"])
    if st is None: continue
    by.setdefault(r["session_id"], []).append((st, to_epoch(r["ended_at"]) or now, r["task_id"]))
for sid, lst in by.items():
    lst.sort()
    for i in range(len(lst)):
        for j in range(i+1, len(lst)):
            if lst[j][2] == lst[i][2]: continue          # same row, sequential re-claims
            # strict: a segment that ends exactly as the next begins does NOT overlap,
            # which is the ordinary two-rows-in-sequence case and must stay measurable.
            if lst[i][0] < lst[j][1] and lst[j][0] < lst[i][1]:
                bail("AMBIGUOUS", 3, "session %s has interleaved segments for tasks %s and %s — "
                                     "a split would be an invention" % (sid, lst[i][2], lst[j][2]))
try: con.close()
except Exception: pass
try:    _HOME_OVR = json.loads(os.environ.get("LOOP_HOME_OVERRIDE_JSON") or "{}")
except Exception: _HOME_OVR = {}
def home_of(name):
    if name in _HOME_OVR: return _HOME_OVR[name]   # test hook; unset in production
    try: return pwd.getpwnam("agent-"+name).pw_dir
    except KeyError: return "/home/agent-"+name
# DIVE-3692: the transcripts of ONE session, by explicit enumeration. Two levels:
#
#     projects/<proj>/<sid>.jsonl                     the parent transcript
#     projects/<proj>/<sid>/subagents/*.jsonl         the sidechain turns
#
# This reader used `glob.glob(projects/*/<sid>.jsonl)` — one level — and so it
# never saw a subagent's turns. Claude Code does NOT write sidechain turns into
# the parent session's `.jsonl`; the design note this reader was built on
# asserted it does, and that is measured FALSE on two seats. They go to a sibling
# DIRECTORY named by the session id, while every turn inside still carries the
# PARENT's sessionId — so the attribution was always right here and only the
# PATH was out of range. Measured on the fixture: corpus 10500, figure 1000.
#
# DIVE-3468 fixed exactly this for `_spend_scan_task_ids` above and this reader
# was left behind — same tree, same metric, the other reader. A defect measured
# on a tree LAYOUT applies to every reader of that layout.
# (community/wiki/subagent-turns-live-in-a-sibling-directory-the-transcript-glob-never-reaches.md)
#
# AND NOT WITH A SECOND GLOB, which is only half the fix: glob SWALLOWS every
# OSError in a wildcard level and yields nothing for that entry, so a chmod 000
# `subagents/` would go back to being a smaller correct-looking integer — this
# row's own defect, rebuilt one level deeper by the change meant to remove it.
# So: one level at a time, where an unread level is a REASON and not a shorter
# list. That also closes the MIDDLE level, which the old glob's own `*` wildcard
# was swallowing: an unreadable PROJECT dir was already dropping out silently.
#
# ENOENT (a session rolling over mid-scan; a session that simply never fanned
# out) and ENOTDIR (a regular file where a dir would be) stay SILENT, because
# both mean "nothing unread here" — over-firing on them would make every row
# that never used a subagent read NOT-REACHED, disabling the guard just as
# thoroughly as understating does. Anything else — EACCES, ELOOP, EIO — is a
# read we could not perform and comes back as the reason.
#
# `subagents` is named LITERALLY rather than swept with `<sid>/*/`: `tool-results/`
# is its sibling in the same session dir, is present on every readable seat, and
# is not transcript turns. A `*/*` sweep would swallow it everywhere.
def session_paths(home, sid):
    """-> (paths, reason). reason is not None => this session was not fully read."""
    projects = os.path.join(home, ".claude", "projects")
    out = []
    try:
        entries = sorted(os.listdir(projects))
    except OSError as e:
        if e.errno == errno.ENOENT: return [], None   # never ran: absence, not blindness
        return [], "transcript dir %s unreadable: %s" % (projects, e.strerror or e.errno)
    for d in entries:
        sub = os.path.join(projects, d)
        try:
            names = sorted(os.listdir(sub))
        except OSError as e:
            if e.errno in (errno.ENOENT, errno.ENOTDIR): continue
            return [], "project dir %s unreadable: %s" % (sub, e.strerror or e.errno)
        if (sid + ".jsonl") in names:
            out.append(os.path.join(sub, sid + ".jsonl"))
        if sid in names:
            subag = os.path.join(sub, sid, "subagents")
            try:
                sa = sorted(os.listdir(subag))
            except OSError as e:
                if e.errno in (errno.ENOENT, errno.ENOTDIR): continue
                return [], "subagent dir %s unreadable: %s" % (subag, e.strerror or e.errno)
            out.extend(os.path.join(subag, n) for n in sa if n.endswith(".jsonl"))
    return out, None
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
buckets = {}
for g in segs: buckets.setdefault((g["sid"], g["agent"]), []).append(g)
# DIVE-9630: which transcript a segment's session id names depends on the seat's
# runtime. A Claude seat's id is CLAUDE_CODE_SESSION_ID (a .claude/projects
# transcript); a Codex seat's is CODEX_THREAD_ID (a .codex/sessions rollout).
# A seat the registry does not list keeps the pre-9630 reading (claude).
try:    _reg = (json.load(open(os.environ["REGISTRY"])) or {}).get("agents", {})
except Exception: _reg = {}
def agent_type(name): return ((_reg.get(name) or {}).get("type") or "claude")
total = 0
for (sid, agent), ws in buckets.items():
    if agent_type(agent) == "codex":
        if "codex_thread_rollouts" not in globals():
            bail("NOT-REACHED", 4, "%s: codex rollout reader not loaded (CODEX_ROLLOUT_PY unset)" % agent)
        paths, why = codex_thread_rollouts(home_of(agent), sid)
        if why is not None:
            bail("NOT-REACHED", 4, "%s: %s" % (agent, why))
        if not paths:
            bail("NOT-REACHED", 4, "no codex rollout for thread %s under %s's home" % (sid, agent))
        for path in paths:
            try: f = open(path, "r", errors="ignore")
            except OSError as e:
                bail("NOT-REACHED", 4, "rollout %s unreadable: %s" % (path, e.strerror or e.errno))
            with f:
                for ts, tot in codex_turn_charges(f):
                    for w in ws:
                        if w["s"] <= ts < w["e"]:      # DIVE-3374 half-open, as below
                            total += tot; break
        continue
    paths, why = session_paths(home_of(agent), sid)
    if why is not None:
        bail("NOT-REACHED", 4, "%s: %s" % (agent, why))
    if not paths:
        bail("NOT-REACHED", 4, "no transcript named %s.jsonl under %s's home" % (sid, agent))
    read_any = False
    seen_resp = {}   # DIVE-677: response -> [in, out, cc] already charged for this session
    for path in paths:
        try: f = open(path, "r", errors="ignore")
        except OSError as e:
            # ENOENT = the file vanished between the enumeration and the open (a
            # session rolling over): a real absence. Anything else is a file we
            # LOCATED and could not read, and the old `continue` swallowed it as
            # long as some OTHER file in the set opened — the same fail-open at
            # file granularity, and now reachable, because the set has more than
            # one file in it whenever a row fanned out.
            if e.errno == errno.ENOENT: continue
            bail("NOT-REACHED", 4, "transcript %s unreadable: %s" % (path, e.strerror or e.errno))
        read_any = True
        with f:
            for line in f:
                if '"usage"' not in line or '"assistant"' not in line: continue
                try: o = json.loads(line)
                except Exception: continue
                if o.get("type") != "assistant": continue
                ts = to_epoch(o.get("timestamp"))
                if ts is None: continue
                u = (o.get("message") or {}).get("usage") or {}
                # Same limit-moving metric as `5dive usage` and as the scan above:
                # input + output + cache-WRITE, cache-read excluded. DIVE-677:
                # charged once per API response, not once per content-block line.
                tot = sum(unbilled(seen_resp, (o.get("message") or {}).get("id") or o.get("requestId"),
                                   [int(u.get("input_tokens") or 0), int(u.get("output_tokens") or 0),
                                    int(u.get("cache_creation_input_tokens") or 0)]))
                for w in ws:
                    # DIVE-3374: HALF-OPEN — inclusive start, EXCLUSIVE end. The
                    # clip and the overlap detector above are one decision about
                    # strictness made in two places, and they disagreed: the
                    # detector is strict (`<`), so `[t0,t5]` and `[t5,t10]` are
                    # legally SEQUENTIAL and both measure — while an inclusive
                    # `<=` here put the instant t5 inside BOTH, so a turn landing
                    # on it was charged to BOTH rows. Measured on a fixture:
                    # corpus 1800, rows charged 1100 + 1700 = 2800.
                    #
                    # Not exotic: the boundary is written by `task done` on one
                    # row followed by `task start` on the next — two consecutive
                    # commands in one session, against second-granularity
                    # `datetime('now')`. That is the ordinary handoff.
                    #
                    # Exactly ONE end moves, so touching segments PARTITION the
                    # line instead of sharing a point, and the boundary instant
                    # belongs to the LATER segment and to nothing else. The
                    # detector must stay strict — making IT inclusive would turn
                    # the ordinary sequential pair AMBIGUOUS instead.
                    #
                    # Two edges this deliberately accepts: an OPEN segment's end
                    # is `now` (scan time), so a turn written in the very second
                    # of the scan falls to the next scan rather than being lost;
                    # and a zero-width segment (start == done inside one second)
                    # now charges 0, which is the honest reading of a row that
                    # existed for less than a second.
                    if w["s"] <= ts < w["e"]:
                        total += tot; break
    if not read_any:
        bail("NOT-REACHED", 4, "transcript %s.jsonl exists but could not be opened (it is chmod 600 "
                               "under %s's home; the scan must run as that seat)" % (sid, agent))
print(int(total))
PY
}


# --- live token accounting (DIVE-972: advisory ceiling -> enforceable) --------
# The ceiling was a no-op because nothing ever wrote loop_runs.tokens_spent — it
# defaulted to 0 forever, so every `spent >= ceiling` test read 0 and never
# fired. These helpers implement design §4's "re-read tokens_spent (summed via
# the existing usage plumbing for the child tasks' agents)": we recompute the
# real spend from the child tasks' assignees' transcripts (same limit-moving
# metric as `5dive usage` — input+output+cache-write, cache-read excluded) and
# persist it, turning the token ceiling from advisory into a hard stop.

# _loop_refresh_spend <loop_id> — recompute + persist tokens_spent from the real
# transcript usage of this loop's child tasks; echoes the fresh integer. Heavy
# (scans transcripts), so callers in the hot --wait poll go through _loop_spent,
# which throttles; the heartbeat sweep calls this directly (once per tick).
#
# DIVE-2304: a spend read that FAILED is a THIRD STATE — NOT-REACHED — and must
# never be reported as 0. Three fail-open sites in this one producer all coerced
# a failed read to 0, and 0 is also what a genuinely-idle loop reports, so the
# two were indistinguishable to `spent >= ceiling`: an unreadable spend silently
# DISABLED the token ceiling. Worse, the persist below was unconditional and ran
# on the fail-open path too, so one transient failure CLOBBERED the accumulated
# running total to 0 in durable state and the throttled fast path then read that
# 0 back — not a momentary blind spot that self-heals, a destroyed figure.
# The contract now:
#   rc 0 -> echoes a real integer, and only then persists it
#   rc 2 -> echoes NOTHING, persists NOTHING, and names the cause on stderr
# The stderr is load-bearing: the `2>/dev/null` on the python call is why this
# was invisible for the whole life of the ceiling. Do not put it back.
_loop_spend_unreadable() {   # <loop_id> <reason...> — emit + signal NOT-REACHED
  local lid="$1"; shift
  _LOOP_SPEND_UNREADABLE="$*"
  printf 'loop-spend: %s: NOT-REACHED (%s) — ceiling not verified, tokens_spent left intact\n' "$lid" "$*" >&2
  return 2
}
_LOOP_SPEND_UNREADABLE=""
_loop_refresh_spend() {
  local loop_id="$1"
  _LOOP_SPEND_UNREADABLE=""
  local row; row=$(db "SELECT COALESCE(child_task_ids,'[]')||'|'||COALESCE(started_at,0) FROM loop_runs WHERE loop_id=$(sqlq "$loop_id");")
  [[ -n "$row" ]] || { _loop_spend_unreadable "$loop_id" "no loop_runs row (absent or unreadable db)"; return 2; }
  local kids="${row%|*}" since="${row##*|}"
  if [[ "$kids" == "[]" || -z "$kids" ]]; then
    # No children yet: the persisted total IS the real answer — but only if we
    # can read it. An empty read here is the same NOT-REACHED, not a zero.
    local held; held=$(db "SELECT COALESCE(tokens_spent,0) FROM loop_runs WHERE loop_id=$(sqlq "$loop_id");")
    [[ "$held" =~ ^[0-9]+$ ]] || { _loop_spend_unreadable "$loop_id" "persisted tokens_spent unreadable ('${held:-}')"; return 2; }
    printf '%s' "$held"; return 0
  fi
  local dbp="${TASKS_DB:-${STATE_DIR}/tasks/tasks.db}" spent prc=0
  local errf="${TMPDIR:-/tmp}/loop-spend-$$-${RANDOM}.err"
  spent=$(_spend_scan_task_ids "$kids" "${since:-0}" 2>"$errf") || prc=$?
  if (( prc != 0 )) || [[ ! "$spent" =~ ^[0-9]+$ ]]; then
    local detail=""; [[ -s "$errf" ]] && detail=" — $(tr '\n' ' ' <"$errf" | tail -c 300)"
    rm -f "$errf"
    _loop_spend_unreadable "$loop_id" "spend recompute failed (rc=${prc}, out='${spent:-}')${detail}"
    return 2
  fi
  rm -f "$errf"
  # Persist ONLY a read that succeeded — see the header: this UPDATE used to run
  # on the fail-open path and overwrite the last good total with a coerced 0.
  db "UPDATE loop_runs SET tokens_spent=${spent}, updated_at=$(date +%s) WHERE loop_id=$(sqlq "$loop_id");" >/dev/null 2>&1 || true
  printf '%s' "$spent"
}

# _loop_spent <loop_id> — throttled live spend for the --wait poll: recompute at
# most once per LOOP_SPEND_THROTTLE (default 20s) per loop, else return the last
# persisted value. Drop-in replacement for the old bare SELECT so every ceiling
# check reads a real number without re-scanning transcripts every poll.
declare -gA _LOOP_SPEND_LAST 2>/dev/null || true
_loop_spent() {
  local loop_id="$1" throttle="${LOOP_SPEND_THROTTLE:-20}" now last rc=0
  now=$(date +%s); last="${_LOOP_SPEND_LAST[$loop_id]:-0}"
  if (( now - last >= throttle )); then
    _loop_refresh_spend "$loop_id" >/dev/null || rc=$?
    _LOOP_SPEND_LAST[$loop_id]=$now
  fi
  # DIVE-2304: propagate NOT-REACHED. Falling through to the SELECT here would
  # re-launder a failed refresh as the (now un-clobbered, but stale) persisted
  # number, which reads exactly like a fresh one to every caller.
  (( rc == 0 )) || return 2
  local v; v=$(db "SELECT COALESCE(tokens_spent,0) FROM loop_runs WHERE loop_id=$(sqlq "$loop_id");")
  [[ "$v" =~ ^[0-9]+$ ]] || { _loop_spend_unreadable "$loop_id" "persisted tokens_spent unreadable ('${v:-}')"; return 2; }
  printf '%s' "$v"
}

# _loop_ceiling_check <loop_id> <ceiling> — DIVE-2304: the three-state budget
# test every --wait poll goes through.
#   rc 0 -> under the ceiling; echoes the spend (safe to keep spending)
#   rc 1 -> at/over the ceiling; echoes the spend (halt reason "ceiling")
#   rc 2 -> spend NOT-REACHED; echoes nothing  (halt reason "spend-unreadable")
# The old `[[ "${spent:-0}" -ge "$ceiling" ]]` at each call site could not be
# fixed in place: an integer cannot carry a third state, so the consumer had no
# way to tell "0 spent" from "no idea". A budget control that cannot read the
# budget has not verified anything, so rc 2 halts rather than continues.
_loop_ceiling_check() {
  local loop_id="$1" ceiling="$2" spent rc=0
  spent=$(_loop_spent "$loop_id") || rc=$?
  (( rc == 0 )) || return 2
  [[ "$spent" =~ ^[0-9]+$ ]] || return 2
  printf '%s' "$spent"
  [[ -n "$ceiling" && "$ceiling" =~ ^[0-9]+$ ]] || return 0
  (( spent >= ceiling )) && return 1
  return 0
}

# DIVE-1349 wake-on-spawn: nudge a freshly loop-spawned task's assignee to START
# it NOW rather than waiting for its next heartbeat tick. Without this a
# `loop spawn --wait` caller — notably the dashboard goal planner, which runs
# `goal add` behind a single HTTP request — holds its socket idle until the tick
# fires, which is what 502s the goals page (see goal-planner-sync-wait-502).
#
# STRICTLY best-effort and side-effect-free on failure: it only ever wakes a real
# ENROLLED agent (a bare loop role/type token like "worker" has no box session),
# skips an agent that is actively working a turn (don't interleave — its own
# heartbeat will queue this task), and swallows every error so a wake that can't
# happen degrades to exactly the old behaviour (heartbeat pickup). Runs the
# privileged wake directly when already root, else re-execs it through `sudo -n`
# from the claude-owned shelld exec context (claude has NOPASSWD). Backgrounded so
# it never delays the spawn's return or the --wait poll.
_loop_wake_agent() {
  local name="$1" task_id="$2" task_ident="$3"
  [[ -n "$name" && -n "$task_id" ]] || return 0
  id -u "agent-${name}" >/dev/null 2>&1 || return 0     # a real box agent, not a type token
  command -v systemctl >/dev/null 2>&1 || return 0
  # Don't interleave a busy agent's live turn — only SKIP on an explicit busy read
  # (rc 1); idle/unknown/blocked all fall through to a wake (best-effort).
  if systemctl is-active --quiet "5dive-agent@${name}.service" 2>/dev/null; then
    _hb_agent_idle "$name" >/dev/null 2>&1; [[ $? -eq 1 ]] && return 0
  fi
  if [[ $EUID -eq 0 ]]; then
    # The sudo arm's wake-task claims a row it landed on; so does this one.
    if _hb_wake "$name" "false" "$task_id" "$task_ident" >/dev/null 2>&1; then
      _hb_record_forced_wake "$name" "$task_id" "$task_ident" >/dev/null 2>&1 || true
    fi
  else
    sudo -n 5dive heartbeat wake-task "$name" "$task_id" "$task_ident" >/dev/null 2>&1 || true
  fi
  return 0
}

# --- loop finalize (DIVE-9510: fire-and-forget loops reach a terminal status) ---
# spawn/grade/panel INSERT their loop_runs row as 'running' and, without --wait,
# return the handle at once. The terminal write used to live ONLY in each
# driver's --wait tail, so a no-wait loop stayed 'running' forever after its
# children finished: `loop status` said running beside childCounts.done=1,
# went stuck=stale after 900s, and grew the heartbeat's running_loops count.
# The mappings below are the ONE copy of each driver's terminal mapping: the
# --wait tail and _loop_finalize (called by `loop status`, `loop collect` and
# the heartbeat sweep) both use them, so the two paths cannot drift.

# spawn: why-it-stopped → loop status. A clean done is done, a kill is killed,
# every other halt (ceiling, spend-unreadable, timeout, and a backing task that
# ended rejected/escalated/cancelled) is escalated; haltReason keeps the detail.
_loop_spawn_status_for() {
  case "$1" in
    done)   printf 'done' ;;
    killed) printf 'killed' ;;
    *)      printf 'escalated' ;;
  esac
}

# grade: parse the grader's scorecard (strict JSON contract; unparseable or a
# missing overall escalates, never a silent pass). Sets _LG_STATUS _LG_VERDICT
# _LG_OVERALL _LG_CRITERIA _LG_CARD.
# Args: <grader task id> <final_status> <threshold> <target ident> <grader> <now>
_loop_grade_scorecard() {
  local gtid="$1" final_status="$2" threshold="$3" tident="$4" grader="$5" at="$6"
  local gres
  gres=$(db "SELECT COALESCE(result,'') FROM tasks WHERE id=${gtid};")
  # `|| …=""`: a grader that answered non-JSON makes jq exit non-zero, and under
  # the bundle's `set -e` a bare assignment would kill the caller — now including
  # `loop status` — instead of escalating as the contract says.
  _LG_OVERALL=$(printf '%s' "$gres"  | jq -r 'if (.overall|type)=="number" then .overall else empty end' 2>/dev/null) || _LG_OVERALL=""
  _LG_CRITERIA=$(printf '%s' "$gres" | jq -c '.criteria // []' 2>/dev/null) || _LG_CRITERIA=""
  [[ "$_LG_CRITERIA" == \[* ]] || _LG_CRITERIA="[]"
  if [[ "$final_status" == "complete" && -n "$_LG_OVERALL" ]]; then
    if (( _LG_OVERALL >= threshold )); then _LG_VERDICT="pass"; else _LG_VERDICT="fail"; fi
    _LG_STATUS="done"
  else
    _LG_VERDICT="escalated"; _LG_OVERALL="${_LG_OVERALL:-0}"
    _LG_STATUS="escalated"; [[ "$final_status" == "killed" ]] && _LG_STATUS="killed"
  fi
  _LG_CARD=$(jq -cn --argjson o "${_LG_OVERALL:-0}" --argjson cr "$_LG_CRITERIA" --arg vd "$_LG_VERDICT" \
     --argjson th "$threshold" --arg ti "$tident" --arg v "$grader" --argjson at "$at" \
     '{overall:$o, criteria:$cr, verdict:$vd, threshold:$th, target:$ti, grader:$v, gradedAt:$at}')
}

# panel: tally each grader's verdict (strict JSON contract; unparseable or
# missing → abstain, which never counts toward quorum). Sets _LP_PASS _LP_FAIL
# _LP_ABSTAIN _LP_VOTES _LP_VERDICT _LP_STATUS _LP_RESULT.
# Args: <final_status> <quorum> <child task id>...
_loop_panel_tally() {
  local final_status="$1" quorum="$2"; shift 2
  _LP_PASS=0; _LP_FAIL=0; _LP_ABSTAIN=0; _LP_VOTES="[]"
  local cid cres cverd ctident
  for cid in "$@"; do
    cres=$(db "SELECT COALESCE(result,'') FROM tasks WHERE id=${cid};")
    ctident=$(db "SELECT ident FROM tasks WHERE id=${cid};")
    cverd=$(printf '%s' "$cres" | jq -r '.verdict // empty' 2>/dev/null) || cverd=""   # non-JSON → abstain, not a crash
    case "$cverd" in
      pass) _LP_PASS=$((_LP_PASS+1)) ;;
      fail) _LP_FAIL=$((_LP_FAIL+1)) ;;
      *)    _LP_ABSTAIN=$((_LP_ABSTAIN+1)); cverd="abstain" ;;
    esac
    _LP_VOTES=$(printf '%s' "$_LP_VOTES" | jq -c --arg ti "$ctident" --arg v "$cverd" '. + [{taskIdent:$ti, verdict:$v}]')
  done
  if [[ "$final_status" == "complete" ]]; then
    if (( _LP_PASS >= quorum )); then _LP_VERDICT="pass"; else _LP_VERDICT="fail"; fi
    _LP_STATUS="done"
  else
    _LP_VERDICT="escalated"
    _LP_STATUS="escalated"; [[ "$final_status" == "killed" ]] && _LP_STATUS="killed"
  fi
  _LP_RESULT=$(jq -cn --arg vd "$_LP_VERDICT" --argjson p "$_LP_PASS" --argjson f "$_LP_FAIL" \
     --argjson a "$_LP_ABSTAIN" --argjson q "$quorum" --argjson vs "$_LP_VOTES" \
     '{verdict:$vd, pass:$p, fail:$f, abstain:$a, quorum:$q, votes:$vs}')
}

# Record the inputs a later finalize needs (grade: threshold/target/grader;
# panel: quorum). Best-effort ON PURPOSE: if a box's migration has not added
# params_json yet, the loop must still spawn — finalize then falls back to the
# built-in threshold/quorum defaults instead of the driver refusing to run.
_loop_store_params() {
  db "UPDATE loop_runs SET params_json=$(sqlq "$2") WHERE loop_id=$(sqlq "$1");" >/dev/null 2>&1 || true
}

# _loop_finalize <loop_id>: write the terminal status of a spawn/grade/panel run
# whose children are ALL terminal. Idempotent: it acts only on status='running'
# (and the UPDATE re-checks that, so two concurrent readers cannot both write).
# A live child, a missing child, a row with no children, or any other topology
# (verify/map/until-dry/goal always block in their own driver) is left alone.
# It never raises the escalate-with-proof gate: that belongs to the driver that
# watched the halt, and a fire-and-forget caller's halted child is already on
# the board in its own terminal state.
_loop_finalize() {
  local lid="$1" row topo lstatus kids killreq
  row=$(db "SELECT topology||x'1f'||status||x'1f'||COALESCE(child_task_ids,'[]')||x'1f'||kill_requested
            FROM loop_runs WHERE loop_id=$(sqlq "$lid");" 2>/dev/null) || return 0
  [[ -n "$row" ]] || return 0
  IFS=$'\x1f' read -r topo lstatus kids killreq <<<"$row"
  [[ "$lstatus" == "running" ]] || return 0
  case "$topo" in spawn|grade|panel) ;; *) return 0 ;; esac
  local -a ids=()
  local id
  for id in $(printf '%s' "$kids" | jq -r '.[]? // empty' 2>/dev/null); do
    [[ "$id" =~ ^[0-9]+$ ]] || return 0
    ids+=("$id")
  done
  (( ${#ids[@]} > 0 )) || return 0
  local csv; csv=$(IFS=,; printf '%s' "${ids[*]}")
  local nterm
  nterm=$(db "SELECT COUNT(*) FROM tasks WHERE id IN (${csv}) AND status IN ('done','rejected','escalated','cancelled');") || return 0
  [[ "$nterm" == "${#ids[@]}" ]] || return 0

  local params
  params=$(db "SELECT COALESCE(params_json,'') FROM loop_runs WHERE loop_id=$(sqlq "$lid");" 2>/dev/null) || params=""
  printf '%s' "$params" | jq -e 'type=="object"' >/dev/null 2>&1 || params='{}'
  local now; now=$(date +%s)
  local where="loop_id=$(sqlq "$lid") AND status='running'"
  case "$topo" in
    spawn)
      local tstatus tresult final_status
      tstatus=$(db "SELECT status FROM tasks WHERE id=${ids[0]};") || return 0
      final_status="$tstatus"; [[ "$killreq" == "1" ]] && final_status="killed"
      tresult=$(db "SELECT COALESCE(result,'') FROM tasks WHERE id=${ids[0]};") || return 0
      db "UPDATE loop_runs SET status=$(sqlq "$(_loop_spawn_status_for "$final_status")"), updated_at=${now},
            result_json=$(sqlq_or_null "$tresult") WHERE ${where};" || return 0
      ;;
    grade)
      local th ti gv final_status="complete"
      th=$(printf '%s' "$params" | jq -r '.threshold // empty' 2>/dev/null); [[ "$th" =~ ^[0-9]+$ ]] || th=70
      ti=$(printf '%s' "$params" | jq -r '.target // empty' 2>/dev/null)
      gv=$(printf '%s' "$params" | jq -r '.grader // empty' 2>/dev/null)
      [[ -n "$gv" ]] || gv=$(db "SELECT COALESCE(assignee,'') FROM tasks WHERE id=${ids[0]};") || return 0
      [[ "$killreq" == "1" ]] && final_status="killed"
      _loop_grade_scorecard "${ids[0]}" "$final_status" "$th" "$ti" "$gv" "$now"
      db "UPDATE loop_runs SET status=$(sqlq "$_LG_STATUS"), updated_at=${now}, scorecard_json=$(sqlq "$_LG_CARD") WHERE ${where};" || return 0
      ;;
    panel)
      local q final_status="complete"
      q=$(printf '%s' "$params" | jq -r '.quorum // empty' 2>/dev/null)
      if ! [[ "$q" =~ ^[1-9][0-9]*$ ]]; then
        q=$(_loop_panel_quorum_default); (( q > ${#ids[@]} )) && q=${#ids[@]}
      fi
      [[ "$killreq" == "1" ]] && final_status="killed"
      _loop_panel_tally "$final_status" "$q" "${ids[@]}"
      db "UPDATE loop_runs SET status=$(sqlq "$_LP_STATUS"), updated_at=${now}, result_json=$(sqlq "$_LP_RESULT") WHERE ${where};" || return 0
      ;;
  esac
  return 0
}

# --- loop spawn (the atom — design §3) ---
# Create a loop_runs row + a backing task (`task add --assignee=<agent>`
# carrying --prompt as body); the heartbeat wakes the agent to work it. Returns
# ONE json line {loopId, handle, status, taskId, taskIdent}. With --wait,
# block-poll the backing task to a terminal state (bounded by the token ceiling
# and by --wait=<sec>), checking kill_requested + tokens_spent between polls;
# on kill or ceiling-breach STOP and escalate-with-proof (never ship best-so-far
# silently). loop_runs.child_task_ids is the authoritative loop→task link that
# `task loops` reads; a trailing body marker tags the task for the woken agent.
cmd_loop_spawn() {
  tasks_db_init
  local role="worker" agent="" prompt="" schema="" ceiling="" project="dive" from=""
  local stage="" wait_flag="" wait_secs=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --role=*)    role="${1#*=}" ;;
      --agent=*)   agent="${1#*=}" ;;
      --prompt=*)  prompt="${1#*=}" ;;
      --schema=*)  schema="${1#*=}" ;;
      --ceiling=*) ceiling="${1#*=}" ;;
      --project=*) project="${1#*=}" ;;
      --from=*)    from="${1#*=}" ;;
      --stage=*)   stage="${1#*=}" ;;
      --wait)      wait_flag=1 ;;
      --wait=*)    wait_flag=1; wait_secs="${1#*=}" ;;
      --)          shift; break ;;
      -*)          fail "$E_USAGE" "unknown flag: $1" ;;
      *)           fail "$E_USAGE" "loop spawn takes only flags (unexpected: $1)" ;;
    esac
    shift
  done
  [[ -n "$agent" ]]  || fail "$E_USAGE" "loop spawn: --agent=<type|name> required"
  [[ -n "$prompt" ]] || fail "$E_USAGE" "loop spawn: --prompt=… required"
  case "$role" in maker|verifier|worker) ;; *) fail "$E_VALIDATION" "--role must be maker|verifier|worker (got '$role')" ;; esac
  [[ -z "$ceiling"   || "$ceiling"   =~ ^[1-9][0-9]*$ ]] || fail "$E_VALIDATION" "--ceiling must be a positive integer (tokens)"
  [[ -z "$wait_secs" || "$wait_secs" =~ ^[1-9][0-9]*$ ]] || fail "$E_VALIDATION" "--wait=<seconds> must be a positive integer"
  if [[ -n "$schema" ]]; then
    printf '%s' "$schema" | jq -e . >/dev/null 2>&1 || fail "$E_VALIDATION" "--schema must be valid JSON"
  fi

  local eff_ceiling; eff_ceiling=$(_loop_eff_ceiling "$ceiling")
  local loop_id; loop_id=$(_loop_new_id)

  # Backing task: title = role + first prompt line (trimmed); body = full prompt
  # + a machine marker the woken agent reads to know it's a loop task. Reuse
  # `task add` (in JSON mode) so we inherit validation, project resolution,
  # coordinator defaults and trigger-stamped ident — single source of truth.
  local first_line; first_line=$(printf '%s' "$prompt" | head -1 | cut -c1-60)
  local title="loop:${role} — ${first_line}"
  local marker; marker=$(printf '\n\n[loop spawn] loop_id=%s role=%s ceiling=%s' "$loop_id" "$role" "$eff_ceiling")
  [[ -n "$schema" ]] && marker="${marker} schema=present"
  local task_body="${prompt}${marker}"

  local add_json
  add_json=$(JSON_MODE=1 cmd_task_add --materialized --assignee="$agent" --project="$project" ${from:+--from="$from"} \
               --body="$task_body" -- "$title") || return $?
  local task_id task_ident
  task_id=$(printf '%s' "$add_json"   | jq -r '.data.id')
  task_ident=$(printf '%s' "$add_json" | jq -r '.data.ident')
  [[ "$task_id" =~ ^[0-9]+$ ]] || fail "$E_GENERIC" "loop spawn: backing task create failed ($add_json)"

  # spawned_by_task: the originating task id if we're driving from inside one.
  local by_task_sql="NULL"
  [[ -n "${FIVE_TASK_ID:-}" && "${FIVE_TASK_ID}" =~ ^[0-9]+$ ]] && by_task_sql="${FIVE_TASK_ID}"
  local by_agent; by_agent=$(task_actor "$from")
  local now; now=$(date +%s)

  db "INSERT INTO loop_runs (loop_id, topology, spawned_by_agent, spawned_by_task, stage,
                             ceiling, status, child_task_ids, started_at, updated_at)
      VALUES ($(sqlq "$loop_id"), 'spawn', $(sqlq "$by_agent"), ${by_task_sql}, $(sqlq_or_null "$stage"),
              ${eff_ceiling}, 'running', $(sqlq "[${task_id}]"), ${now}, ${now});"

  # DIVE-1349: wake the assignee to start this task now (best-effort, backgrounded
  # so it never delays the return below or the --wait poll). Fixes the goal-planner
  # -behind-HTTP hang: the planner agent begins its turn in seconds instead of on
  # the next heartbeat tick.
  _loop_wake_agent "$agent" "$task_id" "$task_ident" >/dev/null 2>&1 &

  # No --wait: return the handle immediately (true async fleet semantics).
  if [[ -z "$wait_flag" ]]; then
    ok "loop ${loop_id} spawned → task ${task_ident} (assignee ${agent})" \
       '{loopId:$l, handle:$l, status:"running", role:$r, taskId:($t|tonumber), taskIdent:$ti, assignee:$a, ceiling:($c|tonumber)}' \
       --arg l "$loop_id" --arg r "$role" --arg t "$task_id" --arg ti "$task_ident" --arg a "$agent" --arg c "$eff_ceiling"
    return 0
  fi

  # --wait: block-poll the backing task to terminal, bounded by --wait=<sec>
  # and policed by kill + ceiling. DIVE-1349: the bare-`--wait` default was 1800s
  # (30 min) — far past any gateway/exec timeout, so a `goal add` behind an HTTP
  # request (the dashboard goals page) held the socket until the gateway 502'd.
  # Bounded to LOOP_SPAWN_WAIT_DEFAULT (120s) so a slow plan returns a clean
  # timeout the caller can render, never a 502. Callers needing longer pass an
  # explicit --wait=<sec> (e.g. the goal planner asks for 150s, still in-window).
  local deadline poll="${LOOP_POLL_SECS:-4}"
  if [[ -n "$wait_secs" ]]; then deadline=$(( now + wait_secs )); else deadline=$(( now + ${LOOP_SPAWN_WAIT_DEFAULT:-120} )); fi
  local final_status="running" tstatus="" tresult="" killed="" spent="0" crc=0
  while :; do
    local t; t=$(date +%s)
    # kill check (deferred-safe flag flipped by `task loops --kill`)
    killed=$(db "SELECT kill_requested FROM loop_runs WHERE loop_id=$(sqlq "$loop_id");")
    if [[ "$killed" == "1" ]]; then final_status="killed"; break; fi
    # ceiling check
    spent=$(_loop_ceiling_check "$loop_id" "$eff_ceiling") && crc=0 || crc=$?
    # DIVE-2105 (same shape as DIVE-2083 in cmd_loop_panel): name the ceiling
    # breach as ITSELF. Labelling it "escalated" collapsed it onto the backing
    # task's own 'escalated' terminal state below, and `loop_status` then maps
    # timeout onto "escalated" too — so a caller reading `status` cannot tell a
    # ceiling halt from a timeout or from a task that escalated on its own.
    # A test asserting status=='escalated' therefore asserts the failure mode's
    # value as well as the success one, which is not an assertion.
    # DIVE-2304: three states, not two. rc 2 = the spend could not be read at
    # all, which used to arrive here as a 0 and read as "plenty of budget left".
    if (( crc == 2 )); then final_status="spend-unreadable"; break; fi
    if (( crc == 1 )); then final_status="ceiling"; break; fi
    # terminal-state check on the backing task
    tstatus=$(db "SELECT status FROM tasks WHERE id=${task_id};")
    case "$tstatus" in
      done|rejected|escalated|cancelled) final_status="$tstatus"; break ;;
    esac
    (( t >= deadline )) && { final_status="timeout"; break; }
    sleep "$poll"
  done

  tresult=$(db "SELECT COALESCE(result,'') FROM tasks WHERE id=${task_id};")
  # Map backing-task terminal state → loop status (DIVE-9510: the one copy,
  # shared with _loop_finalize). DIVE-2105: 'ceiling' maps to escalated so the
  # WIRE status is unchanged for every existing reader — the detail rides on
  # haltReason, which `status` provably cannot carry. DIVE-9510: a 'cancelled'
  # backing task now maps to escalated too; it used to fall through as the
  # stray status "cancelled", which no loop reader counts as terminal.
  local loop_status; loop_status=$(_loop_spawn_status_for "$final_status")
  local now2; now2=$(date +%s)
  db "UPDATE loop_runs SET status=$(sqlq "$loop_status"), updated_at=${now2},
        result_json=$(sqlq_or_null "$tresult") WHERE loop_id=$(sqlq "$loop_id");"

  # Escalate-with-proof: on kill/ceiling/timeout (NOT a clean done) raise an
  # approval gate on the originating task so a human sees what was tried — never
  # silently return best-so-far (design §4).
  if [[ "$loop_status" == "escalated" || "$loop_status" == "killed" ]] && [[ "$by_task_sql" != "NULL" ]]; then
    cmd_task_need "$by_task_sql" --type=approval \
      --ask="loop ${loop_id} halted (${final_status}, spent ~${spent}tok/${eff_ceiling}) on task ${task_ident}. Continue, adjust ceiling, or stop?" \
      >/dev/null 2>&1 || true
  fi

  # haltReason (DIVE-2105, mirroring DIVE-2083's panel field) is WHY the poll
  # stopped — done|ceiling|killed|timeout|rejected|escalated|cancelled — which
  # `status` cannot carry: it folds ceiling, timeout, rejected and a
  # task-escalated onto the single value "escalated". The message text has
  # printed final_status since DIVE-593; this only RETURNS what was already
  # computed, so it is plumbing, not new logic.
  ok "loop ${loop_id} ${loop_status} (${final_status}) ← task ${task_ident}" \
     '{loopId:$l, handle:$l, status:$s, haltReason:$hr, role:$r, taskId:($t|tonumber), taskIdent:$ti, ceiling:($c|tonumber), tokensSpent:($sp|tonumber), result:$res}' \
     --arg l "$loop_id" --arg s "$loop_status" --arg hr "$final_status" --arg r "$role" --arg t "$task_id" --arg ti "$task_ident" \
     --arg c "$eff_ceiling" --arg sp "${spent:-0}" --arg res "$tresult"
  return 0
}

# --- loop verify (maker→verifier wrapper — design §3) ---
# Pure wrapper over the DIVE-474/477 primitive: attach a --verifier (≠ the
# target's assignee — writer≠grader) + acceptance criteria to an EXISTING target
# task, so the maker's `task done` hands off to the grader instead of closing
# (PASS→close, FAIL→`task reject` bounces back to the maker, escalate at
# --max-iters). Registers a loop_runs row (topology=verify) and returns a
# handle; with --wait, block-polls the target to its terminal verdict.
cmd_loop_verify() {
  tasks_db_init
  local target="" verifier="" accept="" max_iters="" ceiling="" from="" stage="" wait_flag="" wait_secs=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --target=*)    target="${1#*=}" ;;
      --verifier=*)  verifier="${1#*=}" ;;
      --accept=*)    accept="${1#*=}" ;;
      --max-iters=*) max_iters="${1#*=}" ;;
      --ceiling=*)   ceiling="${1#*=}" ;;
      --from=*)      from="${1#*=}" ;;
      --stage=*)     stage="${1#*=}" ;;
      --wait)        wait_flag=1 ;;
      --wait=*)      wait_flag=1; wait_secs="${1#*=}" ;;
      --)            shift; break ;;
      -*)            fail "$E_USAGE" "unknown flag: $1" ;;
      *)             fail "$E_USAGE" "loop verify takes only flags (unexpected: $1)" ;;
    esac
    shift
  done
  [[ -n "$target" ]]   || fail "$E_USAGE" "loop verify: --target=<id|TASK-N> required"
  [[ -n "$verifier" ]] || fail "$E_USAGE" "loop verify: --verifier=<agent> required"
  [[ -z "$max_iters" || "$max_iters" =~ ^[1-9][0-9]*$ ]] || fail "$E_VALIDATION" "--max-iters must be a positive integer"
  [[ -z "$ceiling"   || "$ceiling"   =~ ^[1-9][0-9]*$ ]] || fail "$E_VALIDATION" "--ceiling must be a positive integer (tokens)"
  [[ -z "$wait_secs" || "$wait_secs" =~ ^[1-9][0-9]*$ ]] || fail "$E_VALIDATION" "--wait=<seconds> must be a positive integer"

  resolve_task_id "$target"   # sets RESOLVED_TASK_ID or fails
  local tid="$RESOLVED_TASK_ID"
  local tassignee tstatus tident
  tassignee=$(db "SELECT COALESCE(assignee,'') FROM tasks WHERE id=${tid};")
  tstatus=$(db "SELECT status FROM tasks WHERE id=${tid};")
  tident=$(db "SELECT ident FROM tasks WHERE id=${tid};")
  # writer≠grader: the verifier must differ from the maker (target's assignee).
  [[ "$verifier" != "$tassignee" ]] || fail "$E_VALIDATION" "verifier must differ from the target's assignee ('$tassignee') — writer≠grader"
  # the verifier must be attached BEFORE the maker closes; a terminal target
  # can't be retro-graded via the handoff.
  case "$tstatus" in
    done|cancelled) fail "$E_VALIDATION" "target ${tident} is already ${tstatus} — attach a verifier before the maker closes it" ;;
  esac

  # Attach verifier (+ optional acceptance/max-iters) to the target. Direct
  # UPDATE, same pattern as `task assign`; the DIVE-477 routing reads these.
  db "UPDATE tasks SET verifier=$(sqlq "$verifier")$(
        [[ -n "$accept" ]] && printf ', acceptance_criteria=%s' "$(sqlq "$accept")"
      )$(
        [[ -n "$max_iters" ]] && printf ', max_iterations=%s' "$max_iters"
      ) WHERE id=${tid};"

  local eff_ceiling; eff_ceiling=$(_loop_eff_ceiling "$ceiling")
  local loop_id; loop_id=$(_loop_new_id)
  local by_task_sql="NULL"
  [[ -n "${FIVE_TASK_ID:-}" && "${FIVE_TASK_ID}" =~ ^[0-9]+$ ]] && by_task_sql="${FIVE_TASK_ID}"
  local by_agent; by_agent=$(task_actor "$from")
  local now; now=$(date +%s)
  db "INSERT INTO loop_runs (loop_id, topology, spawned_by_agent, spawned_by_task, stage,
                             ceiling, status, child_task_ids, started_at, updated_at)
      VALUES ($(sqlq "$loop_id"), 'verify', $(sqlq "$by_agent"), ${by_task_sql}, $(sqlq_or_null "$stage"),
              ${eff_ceiling}, 'running', $(sqlq "[${tid}]"), ${now}, ${now});"

  if [[ -z "$wait_flag" ]]; then
    ok "loop ${loop_id} verifying ${tident} (verifier ${verifier})" \
       '{loopId:$l, handle:$l, status:"verifying", target:($t|tonumber), targetIdent:$ti, verifier:$v, ceiling:($c|tonumber)}' \
       --arg l "$loop_id" --arg t "$tid" --arg ti "$tident" --arg v "$verifier" --arg c "$eff_ceiling"
    return 0
  fi

  # --wait: block-poll the target to a terminal VERDICT. A 'rejected' bounce is
  # NOT terminal (it loops back to the maker); only done (PASS) or escalated
  # (max-iters exhausted) end the verify loop. Policed by kill + ceiling.
  local deadline poll="${LOOP_POLL_SECS:-4}"
  if [[ -n "$wait_secs" ]]; then deadline=$(( now + wait_secs )); else deadline=$(( now + 1800 )); fi
  local final_status="running" killed="" spent="0" crc=0
  while :; do
    local t; t=$(date +%s)
    killed=$(db "SELECT kill_requested FROM loop_runs WHERE loop_id=$(sqlq "$loop_id");")
    if [[ "$killed" == "1" ]]; then final_status="killed"; break; fi
    spent=$(_loop_ceiling_check "$loop_id" "$eff_ceiling") && crc=0 || crc=$?
    # DIVE-2105: ceiling named as itself — see cmd_loop_spawn. Here the collapse
    # is total: EVERY non-done, non-killed halt falls through the `*)` arm below
    # onto status=escalated/verdict=escalated, so ceiling and timeout were the
    # same two strings on the wire.
    # DIVE-2304: three states, not two. rc 2 = the spend could not be read at
    # all, which used to arrive here as a 0 and read as "plenty of budget left".
    if (( crc == 2 )); then final_status="spend-unreadable"; break; fi
    if (( crc == 1 )); then final_status="ceiling"; break; fi
    tstatus=$(db "SELECT status FROM tasks WHERE id=${tid};")
    case "$tstatus" in
      done)                final_status="done";     break ;;
      escalated|cancelled) final_status="$tstatus"; break ;;
    esac
    (( t >= deadline )) && { final_status="timeout"; break; }
    sleep "$poll"
  done

  local tresult; tresult=$(db "SELECT COALESCE(result,'') FROM tasks WHERE id=${tid};")
  local loop_status verdict
  case "$final_status" in
    done)      loop_status="done";      verdict="pass" ;;
    killed)    loop_status="killed";    verdict="halted" ;;
    *)         loop_status="escalated"; verdict="escalated" ;;
  esac
  local now2; now2=$(date +%s)
  db "UPDATE loop_runs SET status=$(sqlq "$loop_status"), updated_at=${now2},
        result_json=$(sqlq_or_null "$tresult") WHERE loop_id=$(sqlq "$loop_id");"
  if [[ "$loop_status" == "escalated" || "$loop_status" == "killed" ]] && [[ "$by_task_sql" != "NULL" ]]; then
    cmd_task_need "$by_task_sql" --type=approval \
      --ask="loop ${loop_id} verify halted (${final_status}, ~${spent}tok/${eff_ceiling}) on ${tident}. Continue, adjust, or stop?" \
      >/dev/null 2>&1 || true
  fi
  # haltReason (DIVE-2105): done|ceiling|killed|timeout|escalated|cancelled.
  # Neither `status` nor `verdict` can carry it — both are three-valued.
  ok "loop ${loop_id} ${loop_status} (verdict ${verdict}, ${final_status}) ← ${tident}" \
     '{loopId:$l, handle:$l, status:$s, haltReason:$hr, verdict:$vd, target:($t|tonumber), targetIdent:$ti, verifier:$v, ceiling:($c|tonumber), tokensSpent:($sp|tonumber), result:$res}' \
     --arg l "$loop_id" --arg s "$loop_status" --arg hr "$final_status" --arg vd "$verdict" --arg t "$tid" --arg ti "$tident" \
     --arg v "$verifier" --arg c "$eff_ceiling" --arg sp "${spent:-0}" --arg res "$tresult"
  return 0
}

# --- loop grade (DIVE-748: numeric scorecard against acceptance-criteria) ---
# The quantitative analogue of `loop verify`: instead of a pass/fail prose
# verdict, an LLM grader scores the target's WORK against each of its acceptance
# criteria and emits a numeric scorecard {overall, criteria:[{name,score,reason}]}.
# This is the measurable artifact DIVE-747's per-loop-run scorecard reads.
# Reuses the `loop spawn --role=verifier --schema` grader machinery; stores the
# parsed card in loop_runs.scorecard_json (topology='grade'). verdict = pass iff
# overall >= threshold (default 70). writer≠grader enforced (grader ≠ assignee).
cmd_loop_grade() {
  tasks_db_init
  local target="" verifier="" accept="" threshold="" ceiling="" from="" stage="" wait_flag="" wait_secs="" project="dive"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --target=*)    target="${1#*=}" ;;
      --verifier=*)  verifier="${1#*=}" ;;
      --accept=*)    accept="${1#*=}" ;;
      --threshold=*) threshold="${1#*=}" ;;
      --ceiling=*)   ceiling="${1#*=}" ;;
      --from=*)      from="${1#*=}" ;;
      --stage=*)     stage="${1#*=}" ;;
      --project=*)   project="${1#*=}" ;;
      --wait)        wait_flag=1 ;;
      --wait=*)      wait_flag=1; wait_secs="${1#*=}" ;;
      --)            shift; break ;;
      -*)            fail "$E_USAGE" "unknown flag: $1" ;;
      *)             fail "$E_USAGE" "loop grade takes only flags (unexpected: $1)" ;;
    esac
    shift
  done
  [[ -n "$target" ]]   || fail "$E_USAGE" "loop grade: --target=<id|TASK-N> required"
  [[ -n "$verifier" ]] || fail "$E_USAGE" "loop grade: --verifier=<agent> required"
  [[ -z "$threshold" || "$threshold" =~ ^[0-9]+$ ]] && [[ -z "$threshold" || "$threshold" -le 100 ]] \
    || fail "$E_VALIDATION" "--threshold must be an integer 0-100"
  [[ -z "$ceiling"   || "$ceiling"   =~ ^[1-9][0-9]*$ ]] || fail "$E_VALIDATION" "--ceiling must be a positive integer (tokens)"
  [[ -z "$wait_secs" || "$wait_secs" =~ ^[1-9][0-9]*$ ]] || fail "$E_VALIDATION" "--wait=<seconds> must be a positive integer"
  local eff_threshold="${threshold:-70}"

  resolve_task_id "$target"   # sets RESOLVED_TASK_ID or fails
  local tid="$RESOLVED_TASK_ID"
  local tassignee tident
  tassignee=$(db "SELECT COALESCE(assignee,'') FROM tasks WHERE id=${tid};")
  tident=$(db "SELECT ident FROM tasks WHERE id=${tid};")
  # writer≠grader: the grader must differ from the maker (target's assignee).
  [[ "$verifier" != "$tassignee" ]] || fail "$E_VALIDATION" "grader must differ from the target's assignee ('$tassignee') — writer≠grader"
  # Criteria to grade against: explicit --accept, else the task's stored
  # acceptance_criteria (DIVE-476). No criteria → nothing to score against.
  [[ -n "$accept" ]] || accept=$(db "SELECT COALESCE(acceptance_criteria,'') FROM tasks WHERE id=${tid};")
  [[ -n "$accept" ]] || fail "$E_VALIDATION" "no --accept and ${tident} has no acceptance_criteria — set criteria first (task add … --accept=\"…\")"
  # The work to grade: the maker's captured result, falling back to the body.
  local twork; twork=$(db "SELECT COALESCE(NULLIF(result,''), body, '') FROM tasks WHERE id=${tid};")

  local eff_ceiling; eff_ceiling=$(_loop_eff_ceiling "$ceiling")
  local loop_id; loop_id=$(_loop_new_id)

  # Strict scoring contract → deterministic parse. Each criterion scored 0-100
  # with a one-line reason; overall is the grader's holistic 0-100.
  local schema='{"type":"object","required":["overall","criteria"],"properties":{"overall":{"type":"integer","minimum":0,"maximum":100},"criteria":{"type":"array","items":{"type":"object","required":["name","score"],"properties":{"name":{"type":"string"},"score":{"type":"integer","minimum":0,"maximum":100},"reason":{"type":"string"}}}}}}'
  local gp; gp=$(printf 'Grade the WORK below against each ACCEPTANCE CRITERION. Reply with ONLY strict JSON {"overall":0-100,"criteria":[{"name":"…","score":0-100,"reason":"…"}]}. Score each criterion 0-100 (0=unmet, 100=fully met) with a one-line reason; "overall" is your holistic 0-100. Be strict: score low when evidence is missing.\n\nTASK: %s\n\nACCEPTANCE CRITERIA:\n%s\n\nWORK TO GRADE:\n%s' "$tident" "$accept" "$twork")

  # Spawn ONE grader (reuses spawn accounting/heartbeat/schema plumbing).
  local gout gtid gtident
  gout=$(JSON_MODE=1 cmd_loop_spawn --role=verifier --agent="$verifier" --project="$project" ${from:+--from="$from"} \
           --ceiling="$eff_ceiling" --stage="grade${stage:+:$stage}" --schema="$schema" --prompt="$gp") || return $?
  gtid=$(printf '%s' "$gout"   | jq -r '.data.taskId')
  gtident=$(printf '%s' "$gout" | jq -r '.data.taskIdent')
  [[ "$gtid" =~ ^[0-9]+$ ]] || fail "$E_GENERIC" "loop grade: grader spawn failed ($gout)"

  local by_task_sql="NULL"
  [[ -n "${FIVE_TASK_ID:-}" && "${FIVE_TASK_ID}" =~ ^[0-9]+$ ]] && by_task_sql="${FIVE_TASK_ID}"
  local by_agent; by_agent=$(task_actor "$from")
  local now; now=$(date +%s)
  db "INSERT INTO loop_runs (loop_id, topology, spawned_by_agent, spawned_by_task, stage,
                             ceiling, status, child_task_ids, started_at, updated_at)
      VALUES ($(sqlq "$loop_id"), 'grade', $(sqlq "$by_agent"), ${by_task_sql}, $(sqlq_or_null "$stage"),
              ${eff_ceiling}, 'running', $(sqlq "[${gtid}]"), ${now}, ${now});"
  _loop_store_params "$loop_id" "$(jq -cn --argjson th "$eff_threshold" --arg ti "$tident" --arg v "$verifier" \
                                    '{threshold:$th, target:$ti, grader:$v}')"

  # No --wait: return the handle + grader composition immediately.
  if [[ -z "$wait_flag" ]]; then
    ok "loop ${loop_id} grading ${tident} (grader ${verifier}, threshold ${eff_threshold})" \
       '{loopId:$l, handle:$l, status:"grading", topology:"grade", target:($t|tonumber), targetIdent:$ti, grader:$v, graderTask:($g|tonumber), threshold:($th|tonumber), ceiling:($c|tonumber)}' \
       --arg l "$loop_id" --arg t "$tid" --arg ti "$tident" --arg v "$verifier" --arg g "$gtid" \
       --arg th "$eff_threshold" --arg c "$eff_ceiling"
    return 0
  fi

  # --wait: block-poll the grader to terminal, policed by kill + ceiling.
  local deadline poll="${LOOP_POLL_SECS:-4}"
  if [[ -n "$wait_secs" ]]; then deadline=$(( now + wait_secs )); else deadline=$(( now + 1800 )); fi
  local final_status="running" killed="" spent="0" crc=0
  while :; do
    local t; t=$(date +%s)
    killed=$(db "SELECT kill_requested FROM loop_runs WHERE loop_id=$(sqlq "$loop_id");")
    if [[ "$killed" == "1" ]]; then final_status="killed"; break; fi
    spent=$(_loop_ceiling_check "$loop_id" "$eff_ceiling") && crc=0 || crc=$?
    # DIVE-2105: ceiling named as itself — see cmd_loop_spawn. grade had the same
    # collapse and, unlike spawn/verify, NO ceiling case in its harness at all,
    # so the branch was not merely vacuously tested but untested.
    # DIVE-2304: three states, not two. rc 2 = the spend could not be read at
    # all, which used to arrive here as a 0 and read as "plenty of budget left".
    if (( crc == 2 )); then final_status="spend-unreadable"; break; fi
    if (( crc == 1 )); then final_status="ceiling"; break; fi
    local gstatus; gstatus=$(db "SELECT status FROM tasks WHERE id=${gtid};")
    case "$gstatus" in
      done|rejected|escalated|cancelled) final_status="complete"; break ;;
    esac
    (( t >= deadline )) && { final_status="timeout"; break; }
    sleep "$poll"
  done

  # Parse the grader's scorecard from its task result (strict JSON contract;
  # unparseable/missing overall → escalate, never a silent pass).
  # DIVE-9510: the mapping lives in _loop_grade_scorecard, shared with _loop_finalize.
  local now2; now2=$(date +%s)
  _loop_grade_scorecard "$gtid" "$final_status" "$eff_threshold" "$tident" "$verifier" "$now2"
  local overall="$_LG_OVERALL" criteria_json="$_LG_CRITERIA" loop_status="$_LG_STATUS" verdict="$_LG_VERDICT"
  local scorecard_json="$_LG_CARD"
  db "UPDATE loop_runs SET status=$(sqlq "$loop_status"), updated_at=${now2}, scorecard_json=$(sqlq "$scorecard_json") WHERE loop_id=$(sqlq "$loop_id");"
  # haltReason (DIVE-2105): complete|ceiling|killed|timeout. `status` folds
  # ceiling and timeout onto "escalated", and so does `verdict`.
  ok "loop ${loop_id} ${loop_status} — ${tident} scored ${overall}/100 (verdict ${verdict}, threshold ${eff_threshold}, ${final_status})" \
     '{loopId:$l, handle:$l, status:$s, haltReason:$hr, verdict:$vd, overall:($o|tonumber), threshold:($th|tonumber), criteria:$cr, target:($t|tonumber), targetIdent:$ti, grader:$v, ceiling:($c|tonumber), tokensSpent:($sp|tonumber)}' \
     --arg l "$loop_id" --arg s "$loop_status" --arg hr "$final_status" --arg vd "$verdict" --arg o "${overall:-0}" --arg th "$eff_threshold" \
     --argjson cr "$criteria_json" --arg t "$tid" --arg ti "$tident" --arg v "$verifier" --arg c "$eff_ceiling" --arg sp "${spent:-0}"
  return 0
}

# --- loop panel (N diverse-lens graders + quorum vote — design §3 / spec) ---
# Judge ONE claim with N verifier graders, one per lens (perspective-diverse >
# N identical refuters), then quorum-vote their pass/fail verdicts. Each grader
# is a `loop spawn --role=verifier` (reuses all the spawn accounting/heartbeat
# plumbing); the grader returns a strict {"verdict":"pass"|"fail"} contract so
# the tally is deterministic. Default N=3 quorum=2; both per-call overridable +
# a config default (Mark's cost-dial — panel size is user-owned, not a fixed
# tax). Registers a topology=panel loop_runs row whose child_task_ids are the
# grader tasks. With --wait, block-polls all graders to terminal then votes;
# kill/ceiling between polls → STOP + escalate-with-proof (never silently ship).
_LOOP_PANEL_N_BUILTIN=3
_LOOP_PANEL_QUORUM_BUILTIN=2
_loop_panel_n_default() {
  if [[ -n "${LOOP_PANEL_N_DEFAULT:-}" && "${LOOP_PANEL_N_DEFAULT}" =~ ^[1-9][0-9]*$ ]]; then
    printf '%s' "$LOOP_PANEL_N_DEFAULT"; else printf '%s' "$_LOOP_PANEL_N_BUILTIN"; fi
}
_loop_panel_quorum_default() {
  if [[ -n "${LOOP_PANEL_QUORUM_DEFAULT:-}" && "${LOOP_PANEL_QUORUM_DEFAULT}" =~ ^[1-9][0-9]*$ ]]; then
    printf '%s' "$LOOP_PANEL_QUORUM_DEFAULT"; else printf '%s' "$_LOOP_PANEL_QUORUM_BUILTIN"; fi
}

cmd_loop_panel() {
  tasks_db_init
  local agent="" claim="" lens_csv="" n="" quorum="" ceiling="" project="dive" from="" stage="" wait_flag="" wait_secs=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --agent=*)   agent="${1#*=}" ;;
      --claim=*)   claim="${1#*=}" ;;
      --lens=*)    lens_csv="${1#*=}" ;;
      --n=*)       n="${1#*=}" ;;
      --quorum=*)  quorum="${1#*=}" ;;
      --ceiling=*) ceiling="${1#*=}" ;;
      --project=*) project="${1#*=}" ;;
      --from=*)    from="${1#*=}" ;;
      --stage=*)   stage="${1#*=}" ;;
      --wait)      wait_flag=1 ;;
      --wait=*)    wait_flag=1; wait_secs="${1#*=}" ;;
      --)          shift; break ;;
      -*)          fail "$E_USAGE" "unknown flag: $1" ;;
      *)           fail "$E_USAGE" "loop panel takes only flags (unexpected: $1)" ;;
    esac
    shift
  done
  [[ -n "$agent" ]] || fail "$E_USAGE" "loop panel: --agent=<type|name> (who runs the graders) required"
  [[ -n "$claim" ]] || fail "$E_USAGE" "loop panel: --claim=… (the thing to judge) required"
  [[ -z "$n"         || "$n"         =~ ^[1-9][0-9]*$ ]] || fail "$E_VALIDATION" "--n must be a positive integer"
  [[ -z "$quorum"    || "$quorum"    =~ ^[1-9][0-9]*$ ]] || fail "$E_VALIDATION" "--quorum must be a positive integer"
  [[ -z "$ceiling"   || "$ceiling"   =~ ^[1-9][0-9]*$ ]] || fail "$E_VALIDATION" "--ceiling must be a positive integer (tokens)"
  [[ -z "$wait_secs" || "$wait_secs" =~ ^[1-9][0-9]*$ ]] || fail "$E_VALIDATION" "--wait=<seconds> must be a positive integer"

  # Lenses: explicit CSV (trimmed), else a standard diverse triad. N defaults to
  # the lens count (one grader per lens) unless --n is set; config default
  # backstops when neither is given. Lenses round-robin if --n exceeds the list.
  local lenses=()
  if [[ -n "$lens_csv" ]]; then
    IFS=',' read -r -a lenses <<< "$lens_csv"
    local i; for i in "${!lenses[@]}"; do lenses[$i]="$(printf '%s' "${lenses[$i]}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"; done
  fi
  [[ ${#lenses[@]} -gt 0 ]] || lenses=(correctness completeness risk)
  if [[ -z "$n" ]]; then
    if [[ -n "$lens_csv" ]]; then n=${#lenses[@]}; else n=$(_loop_panel_n_default); fi
  fi
  local eff_quorum="${quorum:-$(_loop_panel_quorum_default)}"
  (( eff_quorum < 1 )) && eff_quorum=1
  (( eff_quorum > n )) && eff_quorum=$n

  local eff_ceiling; eff_ceiling=$(_loop_eff_ceiling "$ceiling")
  local loop_id; loop_id=$(_loop_new_id)
  local by_task_sql="NULL"
  [[ -n "${FIVE_TASK_ID:-}" && "${FIVE_TASK_ID}" =~ ^[0-9]+$ ]] && by_task_sql="${FIVE_TASK_ID}"
  local by_agent; by_agent=$(task_actor "$from")
  local now; now=$(date +%s)
  # Split the panel ceiling across graders so the panel total stays ~eff_ceiling.
  local per_ceiling=$(( eff_ceiling / n )); (( per_ceiling < 1 )) && per_ceiling=1
  # Strict verdict contract → deterministic tally.
  local schema='{"type":"object","required":["verdict"],"properties":{"verdict":{"enum":["pass","fail"]},"reason":{"type":"string"}}}'

  local child_ids=() used_lenses=() members_json="[]"
  local k lens gp gout gtid gtident
  for (( k=0; k<n; k++ )); do
    lens="${lenses[$(( k % ${#lenses[@]} ))]}"
    used_lenses+=("$lens")
    gp=$(printf 'Judge the following claim through the "%s" lens. Reply with ONLY strict JSON {"verdict":"pass"|"fail","reason":"…"}. Default to "fail" if uncertain or under-evidenced.\n\nCLAIM:\n%s' "$lens" "$claim")
    # Force JSON so we can parse the handle; each grader gets its slice of budget.
    gout=$(JSON_MODE=1 cmd_loop_spawn --role=verifier --agent="$agent" --project="$project" ${from:+--from="$from"} \
             --ceiling="$per_ceiling" --stage="panel:${lens}" --schema="$schema" --prompt="$gp") || return $?
    gtid=$(printf '%s' "$gout"   | jq -r '.data.taskId')
    gtident=$(printf '%s' "$gout" | jq -r '.data.taskIdent')
    [[ "$gtid" =~ ^[0-9]+$ ]] || fail "$E_GENERIC" "loop panel: grader spawn failed ($gout)"
    child_ids+=("$gtid")
    members_json=$(printf '%s' "$members_json" | jq -c --argjson t "$gtid" --arg ti "$gtident" --arg ln "$lens" '. + [{taskId:$t, taskIdent:$ti, lens:$ln}]')
  done
  local child_json; child_json=$(printf '%s\n' "${child_ids[@]}" | jq -R . | jq -cs 'map(tonumber)')
  local lenses_json; lenses_json=$(printf '%s\n' "${used_lenses[@]}" | jq -R . | jq -cs .)

  db "INSERT INTO loop_runs (loop_id, topology, spawned_by_agent, spawned_by_task, stage,
                             ceiling, status, child_task_ids, started_at, updated_at)
      VALUES ($(sqlq "$loop_id"), 'panel', $(sqlq "$by_agent"), ${by_task_sql}, $(sqlq_or_null "$stage"),
              ${eff_ceiling}, 'running', $(sqlq "$child_json"), ${now}, ${now});"
  _loop_store_params "$loop_id" "$(jq -cn --argjson q "$eff_quorum" '{quorum:$q}')"

  # No --wait: return the handle + the panel composition immediately.
  if [[ -z "$wait_flag" ]]; then
    ok "loop ${loop_id} panel: ${n} graders (quorum ${eff_quorum}) judging claim" \
       '{loopId:$l, handle:$l, status:"running", topology:"panel", n:($n|tonumber), quorum:($q|tonumber), lenses:$ln, members:$m, ceiling:($c|tonumber)}' \
       --arg l "$loop_id" --arg n "$n" --arg q "$eff_quorum" --argjson ln "$lenses_json" \
       --argjson m "$members_json" --arg c "$eff_ceiling"
    return 0
  fi

  # --wait: block-poll all graders to terminal, policed by kill + ceiling.
  local deadline poll="${LOOP_POLL_SECS:-4}"
  if [[ -n "$wait_secs" ]]; then deadline=$(( now + wait_secs )); else deadline=$(( now + 1800 )); fi
  local final_status="running" killed="" spent="0" crc=0
  local ids_csv; ids_csv=$(IFS=,; printf '%s' "${child_ids[*]}")
  while :; do
    local t; t=$(date +%s)
    killed=$(db "SELECT kill_requested FROM loop_runs WHERE loop_id=$(sqlq "$loop_id");")
    if [[ "$killed" == "1" ]]; then final_status="killed"; break; fi
    spent=$(_loop_ceiling_check "$loop_id" "$eff_ceiling") && crc=0 || crc=$?
    # DIVE-2083: name the ceiling breach as itself. It used to be labelled
    # "escalated", which is also what a --wait TIMEOUT produces, so the two
    # halts were indistinguishable to every caller — including the harness that
    # is supposed to grade them (a timed-out panel passed the ceiling test for
    # the wrong reason, and no assertion could tell).
    # DIVE-2304: three states, not two. rc 2 = the spend could not be read at
    # all, which used to arrive here as a 0 and read as "plenty of budget left".
    if (( crc == 2 )); then final_status="spend-unreadable"; break; fi
    if (( crc == 1 )); then final_status="ceiling"; break; fi
    local pending; pending=$(db "SELECT COUNT(*) FROM tasks WHERE id IN (${ids_csv}) AND status NOT IN ('done','rejected','escalated','cancelled');")
    if [[ "${pending:-1}" == "0" ]]; then final_status="complete"; break; fi
    (( t >= deadline )) && { final_status="timeout"; break; }
    sleep "$poll"
  done

  # Tally each grader's verdict (DIVE-9510: the mapping lives in
  # _loop_panel_tally, shared with _loop_finalize).
  _loop_panel_tally "$final_status" "$eff_quorum" "${child_ids[@]}"
  local pass_votes="$_LP_PASS" fail_votes="$_LP_FAIL" abstain="$_LP_ABSTAIN" votes_json="$_LP_VOTES"
  local verdict="$_LP_VERDICT" loop_status="$_LP_STATUS" result_json="$_LP_RESULT"
  local now2; now2=$(date +%s)
  db "UPDATE loop_runs SET status=$(sqlq "$loop_status"), updated_at=${now2}, result_json=$(sqlq "$result_json") WHERE loop_id=$(sqlq "$loop_id");"

  # Escalate-with-proof on any non-clean halt (design §4).
  if [[ "$loop_status" == "escalated" || "$loop_status" == "killed" ]] && [[ "$by_task_sql" != "NULL" ]]; then
    cmd_task_need "$by_task_sql" --type=approval \
      --ask="loop ${loop_id} halted (${final_status}, ~${spent}tok/${eff_ceiling}); ${pass_votes} pass / ${fail_votes} fail" \
      >/dev/null 2>&1 || true
  fi

  # haltReason (DIVE-2083) is WHY the poll stopped — complete|killed|ceiling|timeout —
  # which `status` cannot carry: it maps both ceiling and timeout onto "escalated".
  ok "loop ${loop_id} panel ${verdict} (${pass_votes} pass / ${fail_votes} fail / quorum ${eff_quorum}, ${final_status})" \
     '{loopId:$l, handle:$l, status:$s, haltReason:$hr, topology:"panel", verdict:$vd, pass:($p|tonumber), fail:($f|tonumber), abstain:($a|tonumber), quorum:($q|tonumber), votes:$vs, ceiling:($c|tonumber), tokensSpent:($sp|tonumber)}' \
     --arg l "$loop_id" --arg s "$loop_status" --arg hr "$final_status" --arg vd "$verdict" --arg p "$pass_votes" --arg f "$fail_votes" \
     --arg a "$abstain" --arg q "$eff_quorum" --argjson vs "$votes_json" --arg c "$eff_ceiling" --arg sp "${spent:-0}"
  return 0
}

# Host concurrency hard cap — mirrors the internal engine's min(16, cores-2) so a
# user can't oversubscribe the box (design §3 / spec map section).
_loop_host_conc_cap() {
  local cores; cores=$(nproc 2>/dev/null || echo 4)
  local cap=$(( cores - 2 )); (( cap < 1 )) && cap=1; (( cap > 16 )) && cap=16
  printf '%s' "$cap"
}
_LOOP_MAP_CONC_BUILTIN=5
_loop_map_conc_default() {
  if [[ -n "${LOOP_MAP_CONCURRENCY_DEFAULT:-}" && "${LOOP_MAP_CONCURRENCY_DEFAULT}" =~ ^[1-9][0-9]*$ ]]; then
    printf '%s' "$LOOP_MAP_CONCURRENCY_DEFAULT"; else printf '%s' "$_LOOP_MAP_CONC_BUILTIN"; fi
}

# --- loop map (fan-out over a json array — design §3 / LOOP-3) ---
# Apply one spawn-spec to every element of --over, injecting the element at the
# `{}` placeholder in --do. Order-preserving + index-aligned (output[i] ↔
# input[i]); a failed/timed-out/killed item resolves to null and NEVER aborts the
# batch (the single most important map property). Bounded concurrency is a
# user-owned dial: --max-concurrency > config default (5) > host hard cap
# min(16,cores-2); items past the cap queue and drain as slots free. The whole
# map is one loop run sharing the token ceiling — at the ceiling/kill it halts,
# returns partial results (rest null) + escalates-with-proof, never crashes. No
# silent truncation: result reports {total, ok, failed}.
cmd_loop_map() {
  tasks_db_init
  local over="" do_tmpl="" agent="" role="worker" maxconc="" ceiling="" project="dive" from="" stage="" timeout=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --over=*)            over="${1#*=}" ;;
      --do=*)              do_tmpl="${1#*=}" ;;
      --agent=*)           agent="${1#*=}" ;;
      --role=*)            role="${1#*=}" ;;
      --max-concurrency=*) maxconc="${1#*=}" ;;
      --ceiling=*)         ceiling="${1#*=}" ;;
      --project=*)         project="${1#*=}" ;;
      --from=*)            from="${1#*=}" ;;
      --stage=*)           stage="${1#*=}" ;;
      --timeout=*)         timeout="${1#*=}" ;;
      --)                  shift; break ;;
      -*)                  fail "$E_USAGE" "unknown flag: $1" ;;
      *)                   fail "$E_USAGE" "loop map takes only flags (unexpected: $1)" ;;
    esac
    shift
  done
  [[ -n "$agent" ]]   || fail "$E_USAGE" "loop map: --agent=<type|name> required"
  [[ -n "$do_tmpl" ]] || fail "$E_USAGE" "loop map: --do=<prompt-template> (use {} for the element) required"
  [[ -n "$over" ]]    || fail "$E_USAGE" "loop map: --over=<json-array> required"
  printf '%s' "$over" | jq -e 'type=="array"' >/dev/null 2>&1 || fail "$E_VALIDATION" "--over must be a JSON array"
  case "$role" in maker|verifier|worker) ;; *) fail "$E_VALIDATION" "--role must be maker|verifier|worker" ;; esac
  [[ -z "$maxconc" || "$maxconc" =~ ^[1-9][0-9]*$ ]] || fail "$E_VALIDATION" "--max-concurrency must be a positive integer"
  [[ -z "$ceiling" || "$ceiling" =~ ^[1-9][0-9]*$ ]] || fail "$E_VALIDATION" "--ceiling must be a positive integer (tokens)"
  [[ -z "$timeout" || "$timeout" =~ ^[1-9][0-9]*$ ]] || fail "$E_VALIDATION" "--timeout must be a positive integer (seconds)"

  local n; n=$(printf '%s' "$over" | jq 'length')
  local eff_conc="${maxconc:-$(_loop_map_conc_default)}"
  local hard; hard=$(_loop_host_conc_cap); (( eff_conc > hard )) && eff_conc=$hard
  local eff_ceiling; eff_ceiling=$(_loop_eff_ceiling "$ceiling")
  local loop_id; loop_id=$(_loop_new_id)
  local by_task_sql="NULL"
  [[ -n "${FIVE_TASK_ID:-}" && "${FIVE_TASK_ID}" =~ ^[0-9]+$ ]] && by_task_sql="${FIVE_TASK_ID}"
  local by_agent; by_agent=$(task_actor "$from")
  local now; now=$(date +%s)
  db "INSERT INTO loop_runs (loop_id, topology, spawned_by_agent, spawned_by_task, stage, iteration,
                             ceiling, status, child_task_ids, started_at, updated_at)
      VALUES ($(sqlq "$loop_id"), 'map', $(sqlq "$by_agent"), ${by_task_sql}, $(sqlq_or_null "$stage"), 0,
              ${eff_ceiling}, 'running', '[]', ${now}, ${now});"

  # index-aligned result slots; scheduler caps live (non-terminal) child tasks.
  # A plain `live` counter (not ${#assoc[@]}) keeps every expansion set-u-safe
  # even when the in-flight map is momentarily empty (header runs set -euo).
  local -a results=(); local i; for (( i=0; i<n; i++ )); do results[$i]="null"; done
  local -A inflight          # index->tid for currently-live children
  local -a child_ids=()
  local next=0 completed=0 ok_n=0 failed_n=0 live=0 halt="" spent="0" crc=0
  local poll="${LOOP_POLL_SECS:-4}"; local deadline=$(( now + ${timeout:-3600} ))
  while (( completed < n )); do
    local nowt; nowt=$(date +%s)
    [[ "$(db "SELECT kill_requested FROM loop_runs WHERE loop_id=$(sqlq "$loop_id");")" == "1" ]] && { halt="killed"; break; }
    spent=$(_loop_ceiling_check "$loop_id" "$eff_ceiling") && crc=0 || crc=$?
    (( crc == 2 )) && { halt="spend-unreadable"; break; }   # DIVE-2304: unreadable spend halts, never continues
    # DIVE-2126: keep the wire status folded to "escalated", but name the
    # actual stop cause. A timeout lands on the same status, so "escalated"
    # here erased the one fact a caller needs to decide whether to raise the
    # ceiling or investigate a stalled map.
    (( crc == 1 )) && { halt="ceiling"; break; }
    # dispatch up to the concurrency cap
    while (( live < eff_conc && next < n )); do
      local elem; elem=$(printf '%s' "$over" | jq -r ".[$next] | if type==\"string\" then . else (.|tojson) end")
      local prompt="${do_tmpl//\{\}/$elem}"
      local gout gtid
      gout=$(JSON_MODE=1 cmd_loop_spawn --role="$role" --agent="$agent" --project="$project" ${from:+--from="$from"} \
               --ceiling="$eff_ceiling" --stage="map[$next]" --prompt="$prompt") || { halt="error"; break; }
      gtid=$(printf '%s' "$gout" | jq -r '.data.taskId')
      [[ "$gtid" =~ ^[0-9]+$ ]] || { halt="error"; break; }
      inflight[$next]=$gtid; child_ids+=("$gtid"); next=$((next+1)); live=$((live+1))
    done
    [[ -n "$halt" ]] && break
    # reap terminals (guarded so an empty map is never expanded under set -u)
    local progressed=0 k
    if (( live > 0 )); then
      for k in "${!inflight[@]}"; do
        local tid="${inflight[$k]}" ts
        ts=$(db "SELECT status FROM tasks WHERE id=${tid};")
        case "$ts" in
          done)                          results[$k]=$(db "SELECT COALESCE(result,'') FROM tasks WHERE id=${tid};"); ok_n=$((ok_n+1)); completed=$((completed+1)); unset 'inflight[$k]'; live=$((live-1)); progressed=1 ;;
          rejected|escalated|cancelled)  results[$k]="null"; failed_n=$((failed_n+1)); completed=$((completed+1)); unset 'inflight[$k]'; live=$((live-1)); progressed=1 ;;
        esac
      done
    fi
    db "UPDATE loop_runs SET iteration=${completed}, child_task_ids=$(sqlq "$(printf '%s\n' "${child_ids[@]}" | jq -R . | jq -cs 'map(tonumber)')"), updated_at=$(date +%s) WHERE loop_id=$(sqlq "$loop_id");"
    if (( ! progressed )); then (( nowt >= deadline )) && { halt="timeout"; break; }; sleep "$poll"; fi
  done

  # Build the index-aligned output: each ok slot's result parsed as JSON if it
  # is JSON, else kept as a string; failed/unfinished slots are null.
  local out_arr="[]" j
  for (( j=0; j<n; j++ )); do
    local r="${results[$j]}"
    if [[ "$r" == "null" ]]; then
      out_arr=$(printf '%s' "$out_arr" | jq -c '. + [null]')
    else
      out_arr=$(printf '%s' "$out_arr" | jq -c --arg s "$r" '. + [ ($s | try fromjson catch $s) ]')
    fi
  done
  local status_final="done"
  [[ -n "$halt" && "$halt" != "" ]] && case "$halt" in killed) status_final="killed";; *) status_final="escalated";; esac
  local now2; now2=$(date +%s)
  local result_json; result_json=$(jq -cn --argjson t "$n" --argjson ok "$ok_n" --argjson f "$failed_n" --argjson res "$out_arr" \
     '{total:$t, ok:$ok, failed:$f, results:$res}')
  db "UPDATE loop_runs SET status=$(sqlq "$status_final"), iteration=${completed}, updated_at=${now2}, result_json=$(sqlq "$result_json") WHERE loop_id=$(sqlq "$loop_id");"
  if [[ "$status_final" != "done" && "$by_task_sql" != "NULL" ]]; then
    cmd_task_need "$by_task_sql" --type=approval \
      --ask="loop ${loop_id} map halted (${halt}, ~${spent}tok/${eff_ceiling}); ${ok_n}/${n} done, rest null. Continue, adjust, or stop?" \
      >/dev/null 2>&1 || true
  fi
  ok "loop ${loop_id} map ${status_final}: ${ok_n} ok / ${failed_n} failed / ${n} total" \
     '{loopId:$l, handle:$l, status:$s, haltReason:$hr, topology:"map", total:($t|tonumber), ok:($ok|tonumber), failed:($f|tonumber), concurrency:($cc|tonumber), results:$res, ceiling:($c|tonumber), tokensSpent:($sp|tonumber)}' \
     --arg l "$loop_id" --arg s "$status_final" --arg hr "$halt" --arg t "$n" --arg ok "$ok_n" --arg f "$failed_n" --arg cc "$eff_conc" \
     --argjson res "$out_arr" --arg c "$eff_ceiling" --arg sp "${spent:-0}"
  return 0
}

# --- loop until-dry (unknown-size discovery — design §3 / LOOP-4) ---
# Repeat a finder round (--round prompt; a loop spawn) until K consecutive rounds
# return zero FRESH results. "Fresh" = --dedup-key value not in the seen-set;
# dedup is against everything ever SEEN (never the kept set — else a rejected
# item reappears every round and the loop never converges). First termination to
# fire wins: K empty rounds (default 2), --max-iters, --max-runtime, or the token
# ceiling; a cap hit before going dry returns partial + escalates (no silent
# caps). Each round's finder must return a JSON array of objects. Returns the
# accumulated deduped set.
cmd_loop_until_dry() {
  tasks_db_init
  local round="" dedup_key="" stop_after="2" agent="" role="worker" max_iters="" max_runtime="" ceiling="" project="dive" from="" stage="" round_timeout=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --round=*)       round="${1#*=}" ;;
      --dedup-key=*)   dedup_key="${1#*=}" ;;
      --stop-after=*)  stop_after="${1#*=}" ;;
      --agent=*)       agent="${1#*=}" ;;
      --role=*)        role="${1#*=}" ;;
      --max-iters=*)   max_iters="${1#*=}" ;;
      --max-runtime=*) max_runtime="${1#*=}" ;;
      --ceiling=*)     ceiling="${1#*=}" ;;
      --project=*)     project="${1#*=}" ;;
      --from=*)        from="${1#*=}" ;;
      --stage=*)       stage="${1#*=}" ;;
      --round-timeout=*) round_timeout="${1#*=}" ;;
      --)              shift; break ;;
      -*)              fail "$E_USAGE" "unknown flag: $1" ;;
      *)               fail "$E_USAGE" "loop until-dry takes only flags (unexpected: $1)" ;;
    esac
    shift
  done
  [[ -n "$agent" ]]     || fail "$E_USAGE" "loop until-dry: --agent=<type|name> required"
  [[ -n "$round" ]]     || fail "$E_USAGE" "loop until-dry: --round=<finder-prompt> required"
  [[ -n "$dedup_key" ]] || fail "$E_USAGE" "loop until-dry: --dedup-key=<field> required"
  [[ "$stop_after" =~ ^[1-9][0-9]*$ ]] || fail "$E_VALIDATION" "--stop-after must be a positive integer"
  [[ -z "$max_iters"   || "$max_iters"   =~ ^[1-9][0-9]*$ ]] || fail "$E_VALIDATION" "--max-iters must be a positive integer"
  [[ -z "$max_runtime" || "$max_runtime" =~ ^[1-9][0-9]*$ ]] || fail "$E_VALIDATION" "--max-runtime must be a positive integer (seconds)"
  [[ -z "$ceiling"     || "$ceiling"     =~ ^[1-9][0-9]*$ ]] || fail "$E_VALIDATION" "--ceiling must be a positive integer (tokens)"

  local eff_ceiling; eff_ceiling=$(_loop_eff_ceiling "$ceiling")
  local loop_id; loop_id=$(_loop_new_id)
  local by_task_sql="NULL"
  [[ -n "${FIVE_TASK_ID:-}" && "${FIVE_TASK_ID}" =~ ^[0-9]+$ ]] && by_task_sql="${FIVE_TASK_ID}"
  local by_agent; by_agent=$(task_actor "$from")
  local now; now=$(date +%s)
  db "INSERT INTO loop_runs (loop_id, topology, spawned_by_agent, spawned_by_task, stage, iteration,
                             ceiling, status, child_task_ids, started_at, updated_at)
      VALUES ($(sqlq "$loop_id"), 'until-dry', $(sqlq "$by_agent"), ${by_task_sql}, $(sqlq_or_null "$stage"), 0,
              ${eff_ceiling}, 'running', '[]', ${now}, ${now});"

  local seen_keys="[]" accum="[]"      # seen-set (all keys ever) + kept items
  local -a child_ids=()
  local round_no=0 empty_streak=0 exit_reason="" spent="0" crc=0
  local poll="${LOOP_POLL_SECS:-4}"
  while :; do
    # termination caps (checked before each round)
    (( empty_streak >= stop_after )) && { exit_reason="dry"; break; }
    [[ -n "$max_iters" ]] && (( round_no >= max_iters )) && { exit_reason="max-iters"; break; }
    local elapsed=$(( $(date +%s) - now ))
    [[ -n "$max_runtime" ]] && (( elapsed >= max_runtime )) && { exit_reason="max-runtime"; break; }
    [[ "$(db "SELECT kill_requested FROM loop_runs WHERE loop_id=$(sqlq "$loop_id");")" == "1" ]] && { exit_reason="killed"; break; }
    spent=$(_loop_ceiling_check "$loop_id" "$eff_ceiling") && crc=0 || crc=$?
    (( crc == 2 )) && { exit_reason="spend-unreadable"; break; }   # DIVE-2304
    (( crc == 1 )) && { exit_reason="ceiling"; break; }

    round_no=$((round_no+1))
    # Spawn one finder for this round; block-poll it to terminal.
    local gout gtid
    gout=$(JSON_MODE=1 cmd_loop_spawn --role="$role" --agent="$agent" --project="$project" ${from:+--from="$from"} \
             --ceiling="$eff_ceiling" --stage="round[$round_no]" --prompt="$round") || { exit_reason="error"; break; }
    gtid=$(printf '%s' "$gout" | jq -r '.data.taskId'); child_ids+=("$gtid")
    db "UPDATE loop_runs SET child_task_ids=$(sqlq "$(printf '%s\n' "${child_ids[@]}" | jq -R . | jq -cs 'map(tonumber)')") WHERE loop_id=$(sqlq "$loop_id");"
    local rdeadline=$(( $(date +%s) + ${round_timeout:-1800} )) rstatus=""
    while :; do
      [[ "$(db "SELECT kill_requested FROM loop_runs WHERE loop_id=$(sqlq "$loop_id");")" == "1" ]] && { rstatus="killed"; break; }
      rstatus=$(db "SELECT status FROM tasks WHERE id=${gtid};")
      case "$rstatus" in done|rejected|escalated|cancelled) break ;; esac
      (( $(date +%s) >= rdeadline )) && { rstatus="timeout"; break; }
      sleep "$poll"
    done
    if [[ "$rstatus" != "done" ]]; then exit_reason="$rstatus"; break; fi

    # Parse the finder's result as a JSON array; count FRESH (key not seen).
    local rres items fresh=0
    rres=$(db "SELECT COALESCE(result,'') FROM tasks WHERE id=${gtid};")
    items=$(printf '%s' "$rres" | jq -c 'if type=="array" then . else [] end' 2>/dev/null || echo '[]')
    local m; m=$(printf '%s' "$items" | jq 'length')
    local x
    for (( x=0; x<m; x++ )); do
      local item key; item=$(printf '%s' "$items" | jq -c ".[$x]")
      key=$(printf '%s' "$item" | jq -r "(.[\"$dedup_key\"]) // empty")
      [[ -z "$key" ]] && continue
      if printf '%s' "$seen_keys" | jq -e --arg k "$key" 'index($k) != null' >/dev/null 2>&1; then continue; fi
      seen_keys=$(printf '%s' "$seen_keys" | jq -c --arg k "$key" '. + [$k]')
      accum=$(printf '%s' "$accum" | jq -c --argjson it "$item" '. + [$it]')
      fresh=$((fresh+1))
    done
    if (( fresh == 0 )); then empty_streak=$((empty_streak+1)); else empty_streak=0; fi
    db "UPDATE loop_runs SET iteration=${round_no}, updated_at=$(date +%s) WHERE loop_id=$(sqlq "$loop_id");"
  done

  local status_final="done"
  case "$exit_reason" in dry) status_final="done";; killed) status_final="killed";; max-iters|max-runtime|ceiling|timeout|rejected|escalated|cancelled|error) status_final="escalated";; esac
  local kept; kept=$(printf '%s' "$accum" | jq 'length')
  local now2; now2=$(date +%s)
  local result_json; result_json=$(jq -cn --arg er "$exit_reason" --argjson r "$round_no" --argjson k "$kept" --argjson items "$accum" \
     '{exitReason:$er, rounds:$r, found:$k, items:$items}')
  db "UPDATE loop_runs SET status=$(sqlq "$status_final"), iteration=${round_no}, updated_at=${now2}, result_json=$(sqlq "$result_json") WHERE loop_id=$(sqlq "$loop_id");"
  if [[ "$status_final" != "done" && "$by_task_sql" != "NULL" ]]; then
    cmd_task_need "$by_task_sql" --type=approval \
      --ask="loop ${loop_id} until-dry stopped early (${exit_reason}, ~${spent}tok/${eff_ceiling}) after ${round_no} rounds, ${kept} found — coverage NOT exhaustive. Continue, adjust, or stop?" \
      >/dev/null 2>&1 || true
  fi
  ok "loop ${loop_id} until-dry ${status_final} (${exit_reason}): ${kept} found over ${round_no} rounds" \
     '{loopId:$l, handle:$l, status:$s, topology:"until-dry", exitReason:$er, rounds:($r|tonumber), found:($k|tonumber), items:$items, ceiling:($c|tonumber), tokensSpent:($sp|tonumber)}' \
     --arg l "$loop_id" --arg s "$status_final" --arg er "$exit_reason" --arg r "$round_no" --arg k "$kept" \
     --argjson items "$accum" --arg c "$eff_ceiling" --arg sp "${spent:-0}"
  return 0
}

# --- loop collect (the intentional barrier — design §3) ---
# Block-poll every handle's backing task(s) to terminal and gather their results
# into one index-aligned array — for the downstream step that genuinely needs the
# whole set at once (dedup/merge/early-exit-on-zero). Handles are loopIds; each
# resolves to its loop_runs.child_task_ids. done→result (JSON-parsed if JSON),
# any other terminal→null. Bounded by --timeout + kill.
cmd_loop_collect() {
  tasks_db_init
  local handles="" timeout="" from=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --handles=*) handles="${1#*=}" ;;
      --timeout=*) timeout="${1#*=}" ;;
      --from=*)    from="${1#*=}" ;;
      --)          shift; break ;;
      -*)          fail "$E_USAGE" "unknown flag: $1" ;;
      *)           fail "$E_USAGE" "loop collect takes only flags (unexpected: $1)" ;;
    esac
    shift
  done
  [[ -n "$handles" ]] || fail "$E_USAGE" "loop collect: --handles=<loopId,loopId,…> required"
  [[ -z "$timeout" || "$timeout" =~ ^[1-9][0-9]*$ ]] || fail "$E_VALIDATION" "--timeout must be a positive integer (seconds)"

  local -a hids=(); IFS=',' read -r -a hids <<< "$handles"
  # Resolve each handle → its backing task ids (index-aligned to the handle list).
  local -a tids=()
  local h
  for h in "${hids[@]}"; do
    h="$(printf '%s' "$h" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    local cj; cj=$(db "SELECT COALESCE(child_task_ids,'[]') FROM loop_runs WHERE loop_id=$(sqlq "$h");")
    [[ -z "$cj" || "$cj" == "[]" ]] && { tids+=("");  continue; }
    # one handle may back multiple tasks (panel/map); collect uses the FIRST as
    # the handle's representative result (spawn/verify handles are single-task).
    local t0; t0=$(printf '%s' "$cj" | jq -r '.[0] // empty')
    tids+=("$t0")
  done

  local n=${#hids[@]} poll="${LOOP_POLL_SECS:-4}" now; now=$(date +%s)
  local deadline=$(( now + ${timeout:-1800} )) halt=""
  # barrier: wait until every resolved task is terminal (or timeout/kill).
  while :; do
    local pending=0 i
    for i in "${!tids[@]}"; do
      local t="${tids[$i]}"; [[ -z "$t" ]] && continue
      local ts; ts=$(db "SELECT status FROM tasks WHERE id=${t};")
      case "$ts" in done|rejected|escalated|cancelled) ;; *) pending=$((pending+1)) ;; esac
    done
    (( pending == 0 )) && break
    (( $(date +%s) >= deadline )) && { halt="timeout"; break; }
    sleep "$poll"
  done

  # DIVE-9510: the barrier just watched these children finish — write the
  # terminal status of every fire-and-forget loop behind them, so a `loop
  # status` read after collect agrees with what collect returned.
  for h in "${hids[@]}"; do
    h="$(printf '%s' "$h" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    _loop_finalize "$h"
  done

  local out_arr="[]" ok_n=0 fail_n=0 i
  for (( i=0; i<n; i++ )); do
    local t="${tids[$i]}"
    if [[ -z "$t" ]]; then out_arr=$(printf '%s' "$out_arr" | jq -c '. + [null]'); fail_n=$((fail_n+1)); continue; fi
    local ts r; ts=$(db "SELECT status FROM tasks WHERE id=${t};")
    if [[ "$ts" == "done" ]]; then
      r=$(db "SELECT COALESCE(result,'') FROM tasks WHERE id=${t};")
      out_arr=$(printf '%s' "$out_arr" | jq -c --arg s "$r" '. + [ ($s | try fromjson catch $s) ]'); ok_n=$((ok_n+1))
    else
      out_arr=$(printf '%s' "$out_arr" | jq -c '. + [null]'); fail_n=$((fail_n+1))
    fi
  done
  local status_final="done"; [[ "$halt" == "timeout" ]] && status_final="timeout"
  ok "loop collect ${status_final}: ${ok_n} ok / ${fail_n} null / ${n} handles" \
     '{status:$s, total:($t|tonumber), ok:($ok|tonumber), failed:($f|tonumber), results:$res}' \
     --arg s "$status_final" --arg t "$n" --arg ok "$ok_n" --arg f "$fail_n" --argjson res "$out_arr"
  return 0
}

# --- loop status (LOOP-7: single-loop drilldown; settles a finished fire-and-forget loop first, DIVE-9510) ---
# The read-side complement to `task loops` (the fleet-wide board): inspect ONE
# loop run by handle. Never spawns, block-waits, or authors work (unlike `loop
# collect`, which barriers on terminal state). Its one write (DIVE-9510) is
# _loop_finalize: settling a finished fire-and-forget loop's status. Emits
# topology/stage/iteration/tokens-vs-ceiling/status/stuck plus each backing
# task's LIVE state, so an orchestrator can poll a handle between other work.
# JSON in / JSON out. `stuck` = the stored supervisor flag OR a derived signal
# (a running loop at/over its ceiling, or with no heartbeat for the stall
# window) so a wedged loop is visible even before the next supervisor tick.
# Terminal loops (done/killed/escalated) are never reported stuck.
_LOOP_STALE_SECS=900
cmd_loop_status() {
  tasks_db_init
  local handle=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --handle=*) handle="${1#*=}" ;;
      --)         shift; break ;;
      -*)         fail "$E_USAGE" "unknown flag: $1" ;;
      *)          [[ -z "$handle" ]] && handle="$1" || fail "$E_USAGE" "loop status takes one handle (unexpected: $1)" ;;
    esac
    shift
  done
  [[ -n "$handle" ]] || fail "$E_USAGE" "loop status: --handle=<loopId> required"

  local exists; exists=$(db "SELECT 1 FROM loop_runs WHERE loop_id=$(sqlq "$handle") LIMIT 1;")
  [[ -n "$exists" ]] || fail "$E_NOT_FOUND" "no loop run with handle '$handle' (see: 5dive task loops --all)"
  # DIVE-9510: a fire-and-forget spawn/grade/panel has no driver left to write
  # its terminal status, so settle it here before reading the row. Idempotent
  # and a no-op while any child is still open.
  _loop_finalize "$handle"

  # The run row as one JSON object (typed columns; the *_json blobs stay raw so
  # we can re-parse them for the caller).
  local row
  row=$(dbfmt -json "SELECT loop_id, topology, COALESCE(stage,'') AS stage,
           COALESCE(iteration,0) AS iteration, COALESCE(tokens_spent,0) AS tokens_spent,
           ceiling, status, stuck AS stuck_flag, kill_requested,
           COALESCE(spawned_by_agent,'') AS spawned_by_agent, spawned_by_task,
           COALESCE(child_task_ids,'[]') AS child_task_ids,
           result_json, scorecard_json, started_at, updated_at
         FROM loop_runs WHERE loop_id=$(sqlq "$handle") LIMIT 1;" | jq -c '.[0]')

  local now; now=$(date +%s)
  local updated_at; updated_at=$(printf '%s' "$row" | jq -r '.updated_at')
  local age=$(( now - updated_at ))
  local rstatus;  rstatus=$(printf '%s' "$row" | jq -r '.status')
  local ceiling;  ceiling=$(printf '%s' "$row" | jq -r '.ceiling // empty')
  local spent;    spent=$(printf '%s' "$row" | jq -r '.tokens_spent')

  # Derived stuck (only meaningful while running).
  local stuck=0 stuck_reason=""
  [[ "$(printf '%s' "$row" | jq -r '.stuck_flag')" == "1" ]] && { stuck=1; stuck_reason="flagged"; }
  if [[ "$rstatus" == "running" ]]; then
    if [[ -n "$ceiling" && "${spent:-0}" -ge "$ceiling" ]]; then stuck=1; stuck_reason="ceiling"; fi
    if (( age >= _LOOP_STALE_SECS )); then stuck=1; [[ -z "$stuck_reason" || "$stuck_reason" == "flagged" ]] && stuck_reason="stale"; fi
  fi

  # Resolve backing task ids → live state (index-aligned to child_task_ids).
  local child_ids; child_ids=$(printf '%s' "$row" | jq -r '.child_task_ids')
  local children="[]" cdone=0 copen=0 cfail=0
  local ids; ids=$(printf '%s' "$child_ids" | jq -r '.[]? // empty')
  local cid
  for cid in $ids; do
    [[ "$cid" =~ ^[0-9]+$ ]] || continue
    local crow
    crow=$(dbfmt -json "SELECT id, ident, status, COALESCE(assignee,'') AS assignee
             FROM tasks WHERE id=${cid} LIMIT 1;" | jq -c '.[0] // empty')
    [[ -n "$crow" ]] || crow=$(jq -cn --argjson id "$cid" '{id:$id, ident:null, status:"missing", assignee:""}')
    children=$(printf '%s' "$children" | jq -c --argjson c "$crow" '. + [$c]')
    case "$(printf '%s' "$crow" | jq -r '.status')" in
      done)                          cdone=$((cdone+1)) ;;
      rejected|escalated|cancelled)  cfail=$((cfail+1)) ;;
      *)                             copen=$((copen+1)) ;;
    esac
  done

  # Assemble the drilldown object.
  local out
  out=$(printf '%s' "$row" | jq -c \
        --argjson stuck "$stuck" --arg sr "$stuck_reason" --argjson age "$age" \
        --argjson children "$children" --argjson cd "$cdone" --argjson co "$copen" --argjson cf "$cfail" \
        '{loopId:.loop_id, handle:.loop_id, topology:.topology, stage:.stage,
          iteration:.iteration, tokensSpent:.tokens_spent, ceiling:.ceiling,
          status:.status, killRequested:(.kill_requested==1),
          stuck:($stuck==1), stuckReason:(if $sr=="" then null else $sr end),
          spawnedBy:.spawned_by_agent, spawnedByTask:.spawned_by_task,
          startedAt:.started_at, updatedAt:.updated_at, ageSecs:$age,
          childCounts:{total:($children|length), done:$cd, open:$co, failed:$cf},
          children:$children,
          result:(.result_json | if .==null then null else (. as $raw | try fromjson catch $raw) end),
          scorecard:(.scorecard_json | if .==null then null else (. as $raw | try fromjson catch $raw) end)}')

  if (( JSON_MODE )); then
    ok "" '$d' --argjson d "$out"
    return 0
  fi

  # Text mode: a compact header + the backing-task board.
  local topology stage iteration by sbtask
  topology=$(printf '%s' "$row" | jq -r '.topology')
  stage=$(printf '%s' "$row"    | jq -r 'if (.stage//"")=="" then "-" else .stage end')
  iteration=$(printf '%s' "$row"| jq -r '.iteration')
  by=$(printf '%s' "$row"       | jq -r 'if (.spawned_by_agent//"")=="" then "-" else .spawned_by_agent end')
  sbtask=$(printf '%s' "$row"   | jq -r '.spawned_by_task // "-"')
  printf 'loop %s  [%s]  topology=%s  stage=%s  iter=%s\n' "$handle" "$rstatus" "$topology" "$stage" "$iteration"
  printf '  tokens %s/%s   age %ss   stuck=%s%s   kill=%s\n' \
    "$spent" "${ceiling:-∞}" "$age" "$([[ "$stuck" == 1 ]] && echo yes || echo no)" \
    "$([[ -n "$stuck_reason" ]] && echo " ($stuck_reason)" || true)" \
    "$(printf '%s' "$row" | jq -r 'if .kill_requested==1 then "requested" else "no" end')"
  printf '  by %s (task %s)   children: %s done / %s open / %s failed\n' "$by" "$sbtask" "$cdone" "$copen" "$cfail"
  if [[ -n "$ids" ]]; then
    local csv; csv=$(printf '%s' "$child_ids" | jq -r 'map(tostring)|join(",")')
    printf '\nbacking tasks:\n'
    dbfmt -box "SELECT id, ident, status, COALESCE(assignee,'-') AS assignee
                FROM tasks WHERE id IN (${csv}) ORDER BY id;"
  fi
  return 0
}
