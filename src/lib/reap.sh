# -------- DIVE-3503: a lifetime bound for agent-launched shells --------
#
# 2026-08-16: four seats (dev, dev2, dev3, quinn) could not take new work because
# a shell the AGENT had written was still running after the task that spawned it
# had closed. Two different triggers, one missing thing:
#
#   dev/dev2/dev3  `until ! pgrep -f 'timeout 300 bash tests/'; do sleep 20; done`
#                  — `pgrep -f` matches the waiter's OWN argv, so the predicate
#                  can never go false. 67 and 64 minutes at kill time.
#   quinn          `until grep -q "== done ==" <file>; do sleep 10; done`
#                  — the producer was killed mid-run, so the sentinel it would
#                  have echoed can never be written. 8.3 and 6.5 hours; one child
#                  was ALSO spinning at 97.2% of a core the whole time.
#
# Nothing in this product bounded any of them. `git grep -nE "pkill|kill -" -- src/`
# was empty; the heartbeat's `reaped` counter counts cancelled ROWS, not
# processes; `task done|cancel|deliver` is a DB transition that touches no
# process. So a child outlived the command, the turn, the task and the row, and a
# human was the only thing that could end it — three separate times in one day.
#
# WHAT THIS REAPS, and why the predicate is this narrow. Measured `ps` across all
# 18 seats before choosing it: everything a seat legitimately runs long is one of
# `5dive-agent-start`, `tmux new-session`, the run-loop `bash --login -c`, the
# `claude` runtime itself, or a `bun`/`node` plugin-MCP server. NONE of those is
# an agent-written `bash -c`, and both incident shapes were. So the target class
# is exactly: a shell invoked with -c, descended from the seat's runtime, older
# than the grace age. That covers both triggers above and every trigger we have
# not seen yet, and it cannot reach the seat's own machinery.
#
# WHAT IT DELIBERATELY CANNOT REACH:
#   * any process in the CALLER's own ancestor chain — `5dive task done` runs
#     inside one of these shells, so a reaper that did not exclude its ancestors
#     would kill the command asking for the reap, and (walking up) the runtime.
#   * pid 1, the seat unit, tmux, the run loop, the runtime, MCP servers.
#   * anything younger than the grace age (default 900s) — a shell that has been
#     alive fifteen minutes past its task boundary is not the fast case.
#   * anything carrying the opt-out FIVEDIVE_KEEP_ALIVE, read from the process's
#     ENVIRONMENT (/proc/<pid>/environ) as well as its command line. A deliberate
#     long background job is a legitimate thing to want; killing it would be a
#     new defect, not a fix, so this escape has to actually work:
#       FIVEDIVE_KEEP_ALIVE=1 nohup ./long-build.sh &
#
#     It reads environ and not just `ps` because a variable-assignment prefix is
#     NEVER part of argv — `env`/`nohup` exec away and the assignment is consumed
#     by the shell, so `ps` shows `nohup ./long-build.sh` with no token anywhere.
#     Iteration 2 checked the command line only, so the escape documented to
#     agents was inert and an opted-out job was killed anyway (measured by quinn
#     on this host, DIVE-3503 it.2). Environ is readable on both call paths: the
#     heartbeat runs as root, and the task-boundary reaper reads it in the
#     seat's own creds — on a locked board that read happens BEFORE the board
#     hop changes group, because inside the hop the kernel refuses it (DIVE-10088,
#     see _reap_keep_alive_env). Children inherit the variable, so a protected
#     job protects its tree. The argv form, `bash -c ': FIVEDIVE_KEEP_ALIVE; …'`,
#     is visible to every reader with no /proc read at all.
#
#     The name changed here too, and that is the load-bearing half of the fix:
#     `5DIVE_KEEP_ALIVE` is not a valid shell identifier (it begins with a
#     digit), so the invocation we documented did not "fail to be visible" — it
#     did not run. Measured: `5DIVE_KEEP_ALIVE=1 nohup ./x &` exits 127
#     (`command not found`) and `export 5DIVE_KEEP_ALIVE=1` is refused as `not a
#     valid identifier`. FIVEDIVE_* matches FIVEDIVE_REAP/FIVEDIVE_REAP_MIN_AGE
#     below. The old spelling is still honoured in the command line only, for
#     anyone who pasted it as a literal comment token; it is not documented.
#
#     NOT read on a host without /proc (non-Linux): there the environ arm is
#     inert and only a token literally in argv spares a shell.
#
# NEVER `pkill -f` HERE. The incident is itself the proof: an `-f` pattern in it
# matched a seat on another machine that was merely QUOTING the string, plus the
# pgrep process running the query. Everything below kills by PID, and the
# descendant set is collected BEFORE the parent dies — quinn's spinning child
# reparented to init on SIGTERM and needed a direct SIGKILL, which is only
# possible if its PID was already in hand.

# Grace age in seconds. A shell younger than this is left alone by every caller.
_REAP_MIN_AGE_DEFAULT="${FIVEDIVE_REAP_MIN_AGE:-900}"
[[ "$_REAP_MIN_AGE_DEFAULT" =~ ^[0-9]+$ ]] || _REAP_MIN_AGE_DEFAULT=900

# Set FIVEDIVE_REAP=0 to disable the automatic (task-boundary and heartbeat)
# reapers entirely without touching an explicit `5dive agent reap` invocation.
#
# DIVE-10088: on a locked board the reaper runs inside the board hop, and sudo's
# env_reset drops FIVEDIVE_REAP there. The seat's own value is read BEFORE the
# hop and arrives as FIVE_REAP_KEEP_PIDS=off (see src/lib/board_hop.sh).
_reap_enabled() { [[ "${FIVEDIVE_REAP:-1}" != "0" && "${FIVE_REAP_KEEP_PIDS:-}" != "off" ]]; }

# The last acting pass's victims, `<pid>:<cmdline>` joined by `; `, for the
# audit row. Set by `_reap_stale_shells`; read by `_reap_at_task_boundary`.
_REAP_LAST_VICTIMS=""

# ---- pure predicate: is this process inside the SEAT'S UNIT? ----
#
# DIVE-584. `_reap_seat_table` below asks `ps -u <seat>`, which answers "every
# process of this uid" — and the header's own rule is narrower than that: a
# shell descended from the seat's RUNTIME. A systemd unit written with
# `User=agent-<seat>` shares the uid and nothing else, so an ExecStart that goes
# through `sh -c` landed in the reapable class and was killed by the next
# `task done` from that seat. Measured 2026-09-21 on `mp-staging.service`
# (`php -S` under `sh -c`): `journalctl -u mp-staging.service` shows status=15
# and the restart counter moving 41 -> 43 across three closes in one day. Silent
# by construction, because systemd restarts the unit — only the journal names
# the reaper.
#
# The CGROUP is the discriminator because it is what systemd itself uses for
# unit membership, and — unlike a parent walk — it SURVIVES REPARENTING: a
# `nohup`/`setsid` shell that detaches to pid 1 stays in its unit's cgroup, so
# the DIVE-3503 runaway this whole reaper exists for is still collected.
#
# DIVE-4777. The unit NAME is not the seat's cgroup. `_reap_at_task_boundary`
# admits two seat shapes, `agent-*` and `claude`, and only the first has a
# `5dive-agent@<seat>.service` unit: on this box 16 such units exist and none is
# `claude`, whose processes sit in
# `0::/user.slice/user-1000.slice/user@1000.service/init.scope`. A predicate that
# compares against the `/5dive-agent@<seat>.service` LITERAL can never match
# that, so the DIVE-3503 collection was removed for exactly one seat — and
# failing closed is what made it invisible: no error, a permanent count of 0,
# which on a healthy box reads the same as nothing to reap. Substituting a
# different unit name for `claude` does not help; the literal is the problem.
#
# So the reference cgroup is RESOLVED, once per pass, and victims must be inside
# it. For the caller's OWN seat that resolution is `/proc/self/cgroup`, which is
# correct for `claude` and `agent-*` alike and is strictly NARROWER than a name
# match — the `claude` process in `/system.slice/zerohuman.service` shares the
# uid, is not under the caller's cgroup, and stays out of a task-boundary sweep.
# For another seat (the root heartbeat's cross-seat pass) systemd is asked for
# the unit's real control group rather than formatting its name.

# `_reap_cgroup_path <cgroup-text>` — the PATH out of the text of
# `/proc/<pid>/cgroup`. v2 is one `0::<path>` line; v1 is several
# `<n>:<controllers>:<path>` lines, whose `name=systemd` line is the unit one.
# Pure, and EMPTY when nothing parses — empty is never membership below.
_reap_cgroup_path() {  # <cgroup-text> -> <path> | ""
  local text="$1" line
  [[ -n "$text" ]] || return 0
  while IFS= read -r line; do
    [[ "$line" == 0::* ]] || continue
    printf '%s' "${line#0::}"; return 0
  done <<<"$text"
  while IFS= read -r line; do
    [[ "$line" == *:name=systemd:* ]] || continue
    printf '%s' "${line#*:*:}"; return 0
  done <<<"$text"
  while IFS= read -r line; do
    [[ "$line" == *:*:/* ]] || continue
    printf '%s' "${line#*:*:}"; return 0
  done <<<"$text"
  return 0
}

# `_reap_cgroup_in_ref <cgroup-text> <reference-path>` — is this process in the
# reference cgroup, or in one nested under it? A process keeps its parent's
# cgroup unless something moves it, so "the reference or below" is what "shares
# the caller's cgroup" means in practice, and the boundary is a PATH COMPONENT:
# `…@marc.service` must not match `…@marcus.service`, which a bare substring
# test would. Pure, so the harness grades it with no /proc and no processes.
_reap_cgroup_in_ref() {  # <cgroup-text> <reference-path>
  local text="$1" ref="$2" path
  [[ -n "$text" && -n "$ref" ]] || return 1
  path=$(_reap_cgroup_path "$text")
  [[ -n "$path" ]] || return 1
  [[ "$path" == "$ref" || "$path" == "$ref"/* ]]
}

# The cgroup text for one pid, and for OURSELVES. Overridable by the same
# contract the rest of this family uses — a FUNCTION NAME, not a command string,
# because it is expanded unquoted — so a unit harness can serve a fixture.
_reap_pid_cgroup()  { cat "/proc/$1/cgroup" 2>/dev/null || printf ''; }
_reap_self_cgroup() { cat /proc/self/cgroup 2>/dev/null || printf ''; }
_REAP_CGROUP_CMD="${_REAP_CGROUP_CMD:-_reap_pid_cgroup}"
_REAP_SELF_CGROUP_CMD="${_REAP_SELF_CGROUP_CMD:-_reap_self_cgroup}"
# `systemctl show -p ControlGroup --value <unit>` — split out so the harness can
# stub the cross-seat branch without systemd.
_reap_unit_cgroup() {  # <unit> -> <path> | ""
  systemctl show -p ControlGroup --value "$1" 2>/dev/null | head -n1 | tr -d '\n'
}
_REAP_UNIT_CGROUP_CMD="${_REAP_UNIT_CGROUP_CMD:-_reap_unit_cgroup}"

# `_reap_seat_ref_cgroup <seat-name>` — the cgroup victims of this pass must be
# inside. Resolved ONCE by `_reap_stale_shells`, never per victim.
_reap_seat_ref_cgroup() {  # <seat-name> -> <path> | ""
  local seat="$1" me
  [[ -n "$seat" ]] || return 0
  me="${USER:-}"; [[ -n "$me" ]] || me=$(id -un 2>/dev/null) || me=""
  if [[ -n "$me" && "${me#agent-}" == "$seat" ]]; then
    # Our own seat: our own cgroup. Exact for every seat shape, including the
    # `claude` seat, which has no `5dive-agent@` unit at all.
    _reap_cgroup_path "$($_REAP_SELF_CGROUP_CMD)"
    return 0
  fi
  $_REAP_UNIT_CGROUP_CMD "5dive-agent@${seat}.service"
}

# `_reap_in_cgroup <pid> <reference-path>` — the impure half, kept to one line.
#
# FAILS CLOSED, and that direction is the point of the row: a host with no
# /proc, a pid that exited between `ps` and this read, or a cgroup layout this
# does not recognise all yield EMPTY, and empty is NOT membership. The cost of
# the closed answer is a stale shell that survives to the next pass; the cost of
# the open one is a killed service. What DIVE-4777 adds is that the closed
# answer is no longer SILENT: `_reap_stale_shells` names an unresolvable
# reference on stderr whenever there were candidates it therefore left alone.
_reap_in_cgroup() {  # <pid> <reference-path>
  local pid="$1" ref="$2" text
  text=$($_REAP_CGROUP_CMD "$pid" 2>/dev/null || printf '')
  _reap_cgroup_in_ref "$text" "$ref"
}

# ---- pure predicate: is this command line an AGENT-WRITTEN shell? ----
#
# Unit-testable: takes the command line as a string, no /proc, no ps, no kill.
# Returns 0 (reapable class) / 1 (leave it alone). Ordered exclusions first so a
# command line that is BOTH a login shell and a `-c` (the run loop is exactly
# that) lands on the exclusion.
_reap_is_agent_shell() {
  local cmd="$1"
  [[ -n "$cmd" ]] || return 1
  # The named opt-out, in the command line. Checked first: it must beat every
  # other arm, including command lines that look exactly like the incident's.
  # This arm only sees a token literally in argv; the documented env-var form is
  # invisible here by construction and is handled by _reap_keep_alive_env below.
  [[ "$cmd" == *FIVEDIVE_KEEP_ALIVE* ]] && return 1
  [[ "$cmd" == *5DIVE_KEEP_ALIVE* ]] && return 1   # legacy spelling, undocumented
  # The seat's own machinery, in the order `ps` shows it. `--login` is the run
  # loop's shell and is NEVER an agent-written command; run-loop.sh and
  # 5dive-agent-start name themselves; tmux/claude/bun/node are not shells.
  case "$cmd" in
    *5dive-agent-start*|*run-loop.sh*|*' --login '*|*' --login -c'*) return 1 ;;
    /usr/bin/tmux*|tmux\ *|*/tmux\ new-session*)                     return 1 ;;
    */claude\ *|*/claude|claude\ --*)                                return 1 ;;
    */bun\ *|bun\ *|*/node\ *|node\ *|*/python3\ *|python3\ *)        return 1 ;;
  esac
  # What is left: a shell invoked with -c. That is the whole target class.
  case "$cmd" in
    bash\ -c\ *|/bin/bash\ -c\ *|/usr/bin/bash\ -c\ *) return 0 ;;
    sh\ -c\ *|/bin/sh\ -c\ *|/usr/bin/sh\ -c\ *)       return 0 ;;
    zsh\ -c\ *|/bin/zsh\ -c\ *|/usr/bin/zsh\ -c\ *)    return 0 ;;
    bash\ -lc\ *|/bin/bash\ -lc\ *)                    return 0 ;;
  esac
  return 1
}

# ---- the opt-out, read from the process ENVIRONMENT ----
#
# _reap_keep_alive_env <pid> -> 0 opted out, 1 not opted out, 2 UNVERIFIABLE.
#
# `FIVEDIVE_KEEP_ALIVE=1 nohup ./long-build.sh &` puts the variable in the
# child's environment and NOWHERE in its argv, so the string predicate above
# cannot see it and only /proc/<pid>/environ can. PRESENCE is the opt-out; the
# value is not read, so it matches the command-line arm exactly (a token is a
# token) and `=0` does not mean "off".
#
# Unreadable environ (no /proc, or the process exited between the ps and here)
# is NOT treated as an opt-out: sparing on failure-to-read would silently
# disable the whole reaper on any host where the file is missing, which is the
# "remedy that reports success while doing nothing" this row exists to punish.
#
# DIVE-10088 — a REFUSED open is a different thing, and it is not rare: it was
# every `task done` on every locked box. DIVE-9001 (v0.150.0) re-runs board
# verbs through `sudo -g 5dive-board`, which keeps the seat's uid and changes
# its primary group. `-r` is access() (owner uid + mode 0400: passes) and `kill`
# checks the uid only (allowed), but the open goes through the kernel's ptrace
# READ check, which also compares gid/egid/sgid — and the seat's jobs carry the
# seat's own group, not 5dive-board. So the environ arm read NOTHING inside the
# hop, every opted-out job looked opted in, and DIVE-9184 then silenced the one
# "Permission denied" line that showed it. Measured on poke-two (6.8): a
# FIVEDIVE_KEEP_ALIVE=1 job spared under the seat's creds (rc 0), and under
# uid=seat gid=5dive-board `-r` passed, the open was refused, rc 1, reapable,
# `kill -0` allowed. Customer box report 2419 lost a 2.5 h job this way, twice.
#
# Two answers to it:
#   * The hop reads the opt-out BEFORE it changes group, in the seat's own
#     creds, and hands the result in as FIVE_REAP_KEEP_PIDS (comma list; a
#     `?<pid>` entry is an own process the seat itself could not read). When
#     that list is present it is authoritative for a refused open: absent from
#     it means the seat read the environ and found no token.
#   * With no list (any caller that is not the hop), a refused open returns 2:
#     the file exists, so this is not the no-/proc case above, and the
#     documented opt-out could not be checked. The caller SPARES it and says so.
#     The root heartbeat pass reads environ with CAP_SYS_PTRACE, so a real
#     runaway this spares is still collected there; an opted-out job killed is
#     not recoverable.
#
# The match is pure bash on purpose: no here-string (bash writes a large one to
# a temp file under $TMPDIR, which can fail) and no fork for grep.
_reap_keep_alive_env() {
  local p="$1" env_raw
  if [[ -n "${FIVE_REAP_KEEP_PIDS+x}" ]]; then
    [[ ",${FIVE_REAP_KEEP_PIDS}," == *",${p},"* ]] && return 0
    [[ ",${FIVE_REAP_KEEP_PIDS}," == *",?${p},"* ]] && return 2
  fi
  [[ -r "/proc/$p/environ" ]] || return 1
  # DIVE-9184: stderr redirect FIRST. Bash applies redirects left to right, so with
  # `<file 2>/dev/null` a refused open() printed "Permission denied" to the
  # caller of every successful `task done`.
  if ! env_raw=$(tr '\0' '\n' 2>/dev/null <"/proc/$p/environ"); then
    [[ -n "${FIVE_REAP_KEEP_PIDS+x}" ]] && return 1
    return 2
  fi
  env_raw=$'\n'"$env_raw"
  [[ "$env_raw" == *$'\n'FIVEDIVE_KEEP_ALIVE=* || "$env_raw" == *$'\n'5DIVE_KEEP_ALIVE=* ]]
}

# The composition the class loop actually applies: the pure command-line class
# test, then the environment opt-out. It exists as a function so the unit test
# grades THIS, driven by a real staged pid and its real /proc/<pid>/cmdline,
# rather than re-typing the loop's two conditions and grading its own copy —
# which is exactly how iteration 2 stayed green while the opt-out was dead.
#
# Returns 0 reapable, 1 not, 2 reapable class whose opt-out could not be read
# (DIVE-10088). 2 is non-zero, so an `if _reap_is_reapable` caller spares it.
_reap_is_reapable() {   # <pid> <cmdline>
  _reap_is_agent_shell "$2" || return 1
  _reap_keep_alive_env "$1"
  case $? in
    0) return 1 ;;
    2) return 2 ;;
  esac
  return 0
}

# ---- pure selector ----
#
# stdin: the process table, one record per line, TAB-separated:
#     PID \t PPID \t ELAPSED_SECONDS \t COMMAND LINE
# argv: <self_pid> <min_age> [protected_pid ...]
#
# stdout: the PIDs to reap, one per line, ascending.
#
# Protection is computed HERE rather than by the caller so the test can grade it:
# the caller's ancestor chain is walked through the same table, so `5dive task
# done`'s own shell — and its parent, and the runtime above it — are excluded by
# construction and not by a hand-maintained list.
_reap_select() {
  local self="$1" min_age="$2"; shift 2
  local protected=" $* "
  awk -v self="$self" -v min_age="$min_age" -v protected="$protected" '
    BEGIN { FS="\t" }
    {
      pid[NR]=$1; ppid[$1]=$2; age[$1]=$3; cmd[$1]=$4; n=NR
    }
    END {
      # Walk the caller up to pid 1, marking every ancestor (and the caller).
      p = self
      guard = 0
      while (p != "" && p != "0" && p != "1" && guard++ < 200) {
        safe[p] = 1
        p = ppid[p]
      }
      safe["1"] = 1
      # Explicit protections (the seat unit, tmux, the runtime — whatever the
      # caller measured), plus pid 1.
      split(protected, prot, " ")
      for (i in prot) if (prot[i] != "") safe[prot[i]] = 1
      for (i = 1; i <= n; i++) {
        p = pid[i]
        if (safe[p]) continue
        if (age[p] + 0 < min_age + 0) continue
        print p "\t" cmd[p]
      }
    }
  '
}

# ---- the caller's REAL ancestor chain, through processes of any owner ----
# `_reap_select` walks the caller up through the seat's own table, and that
# table is `ps -u <seat>`: it holds no root-owned process. On a locked board
# `task done` runs INSIDE the hop, under a root-owned `sudo`, so the walk from
# $$ stopped at sudo and the shell that ran `5dive task done` was never marked
# as the caller. It was reaped like any other stale `bash -c`, and the verb
# killed its own caller (DIVE-10088 it.2, CI root arm R7b: rc 143). The same
# holds for any other root-owned link (setpriv, a sudo monitor).
# /proc/<pid>/stat is world-readable and its ppid field is never masked, so the
# hop's other primary group does not matter here (unlike environ). Prints the
# chain above <pid>, space-separated, stopping at 1 or at the first unreadable
# link; bounded so a malformed read cannot spin. _REAP_PROC is the harness seam.
_reap_proc_ancestors() {  # <pid>
  local p="$1" raw guard=0 out=""
  while [[ "$p" =~ ^[0-9]+$ ]] && (( p > 1 && guard++ < 200 )); do
    raw=$(<"${_REAP_PROC:-/proc}/$p/stat") 2>/dev/null || break
    raw="${raw##*) }"; raw="${raw#* }"; p="${raw%% *}"
    [[ "$p" =~ ^[0-9]+$ ]] && (( p > 1 )) || break
    out+="${out:+ }$p"
  done
  printf '%s' "$out"
}

# ---- descendants of a PID, from a table on stdin (pure) ----
# Emits pid then every transitive child, deepest last. Bounded so a cycle in a
# malformed table cannot spin — which would be this very bug, in the fix for it.
_reap_descendants() {
  local root="$1"
  awk -v root="$root" '
    BEGIN { FS="\t" }
    { ppid[$1]=$2; kids[$2] = kids[$2] " " $1 }
    END {
      queue[1] = root; head = 1; tail = 1; guard = 0
      while (head <= tail && guard++ < 5000) {
        cur = queue[head++]
        print cur
        split(kids[cur], c, " ")
        for (i in c) if (c[i] != "") queue[++tail] = c[i]
      }
    }
  '
}

# ---- the process table for one seat ----
# `ps -u <user>` — the seat's own processes only, never a fleet-wide scan, and
# never a pattern match. Empty (rc 1) if the user has no processes or ps fails.
_reap_seat_table() {
  local seat_user="$1"
  ps -u "$seat_user" -o pid=,ppid=,etimes=,args= 2>/dev/null \
    | awk '{ pid=$1; ppid=$2; et=$3; $1=$2=$3=""; sub(/^ +/,""); printf "%s\t%s\t%s\t%s\n", pid, ppid, et, $0 }'
}

# ---- did this pid actually end? ----
# `kill -0` alone answers NO for a zombie: the process is over, but its entry
# survives until its parent waits, and a signal-permission probe still succeeds.
# We kill trees whose parent is a runtime that may not reap for seconds, so a
# bare `kill -0` re-check would report a false failure on a successful kill.
# Reads the state field out of /proc/<pid>/stat, splitting after the LAST `)`
# because comm is unescaped and can contain both spaces and parens.
# Returns 0 = ended (gone, or a zombie awaiting its parent), 1 = still running.
#
# NARROWED (quinn, it.2): bash's `kill -0` cannot separate EPERM from ESRCH, so
# a LIVE process this uid may not signal also reads as "ended" — the refused
# signal named in the paragraph above is the one case this answers wrong. That
# is unreachable on both call paths today, because `ps -u <seat>` only yields
# pids the caller may signal (own uid, or root), so it is a latent edge and not
# a live hole; measured from this seat, _reap_pid_ended 1 returns ENDED for pid 1.
_reap_pid_ended() {
  local p="$1" raw
  kill -0 "$p" 2>/dev/null || return 0
  raw=$(cat "/proc/$p/stat" 2>/dev/null) || return 0
  raw="${raw##*) }"
  [[ "${raw%% *}" == "Z" ]]
}

# ---- the acting reaper ----
#
# _reap_stale_shells <seat> [--min-age=SEC] [--dry-run] [--reason=<text>]
#
# Prints one line per reaped tree (PID + the truncated command line) on stderr
# and the count on stdout. Returns 0 always: a reaper that fails the verb it is
# attached to would make `task done` refusable for a reason the agent cannot fix.
_reap_stale_shells() {
  local seat="$1"; shift
  local min_age="$_REAP_MIN_AGE_DEFAULT" dry=0 reason="" victims_file="" unv_file=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --min-age=*) min_age="${1#*=}" ;;
      --dry-run)   dry=1 ;;
      --reason=*)  reason="${1#*=}" ;;
      # DIVE-584: where to leave the victim list for the caller's audit row.
      # A FILE and not a variable, because every call site in this codebase
      # invokes this function inside `$( )` — a global set here dies with the
      # subshell, which is exactly the way the first attempt at this was wrong.
      --victims-file=*) victims_file="${1#*=}" ;;
      # DIVE-10088: where to leave the spared-because-unverifiable pids.
      --unverifiable-file=*) unv_file="${1#*=}" ;;
    esac
    shift
  done
  [[ "$min_age" =~ ^[0-9]+$ ]] || min_age="$_REAP_MIN_AGE_DEFAULT"

  local seat_user="$seat"
  [[ "$seat_user" == agent-* || "$seat_user" == "claude" ]] || seat_user="agent-${seat}"
  id -u "$seat_user" >/dev/null 2>&1 || { printf '0'; return 0; }

  local table; table=$(_reap_seat_table "$seat_user")
  [[ -n "$table" ]] || { printf '0'; return 0; }

  # Candidates: the reapable CLASS first (pure predicate on the command line),
  # then the age/ancestor filter. Two passes so the class test stays a pure
  # string function the unit test can drive directly.
  # Every name the read below binds is declared here. Both call sites invoke
  # this function inside $( ), so an undeclared `cmd`/`ppid` would die with the
  # subshell today — but `cmd` is a heavily reused name in this codebase and a
  # future direct call would clobber the caller's.
  local class_table="" unv_table="" pid ppid etimes cmd rr
  # DIVE-584: the seat NAME, which is what the unit is instantiated on — the
  # table above was collected by UID, and `seat` may arrive either spelling.
  local seat_name="${seat#agent-}"
  # DIVE-4777: the reference cgroup is resolved ONCE, here, and is a real path
  # rather than a formatted unit name — see `_reap_seat_ref_cgroup`. Empty means
  # unresolvable, which stays fail-closed (nothing is reaped) but is now SAID.
  local ref_cgroup; ref_cgroup=$(_reap_seat_ref_cgroup "$seat_name")
  local foreign=0
  while IFS=$'\t' read -r pid ppid etimes cmd; do
    rr=0; _reap_is_reapable "$pid" "$cmd" || rr=$?
    if (( rr == 0 || rr == 2 )); then
      # A uid is not a membership. A reapable-CLASS command line that is not in
      # this seat's cgroup belongs to some other service that merely runs as
      # this user, and is not ours to end.
      if ! _reap_in_cgroup "$pid" "$ref_cgroup"; then
        foreign=$((foreign + 1)); continue
      fi
      # DIVE-10088: the opt-out could not be read — spared, and named below if
      # it would otherwise have been selected.
      if (( rr == 2 )); then
        unv_table+="${pid}"$'\t'"${ppid}"$'\t'"${etimes}"$'\t'"${cmd}"$'\n'; continue
      fi
      class_table+="${pid}"$'\t'"${ppid}"$'\t'"${etimes}"$'\t'"${cmd}"$'\n'
    fi
  done <<<"$table"
  if (( foreign > 0 )); then
    if [[ -z "$ref_cgroup" ]]; then
      # The pre-DIVE-4777 shape of this failure was a permanent, wordless 0.
      printf '5dive: reap: %s process(es) of uid %s left alone (seat %s: no resolvable cgroup, nothing reaped)\n' \
        "$foreign" "$seat_user" "$seat_name" >&2
    else
      printf '5dive: reap: %s process(es) of uid %s left alone (outside %s)\n' \
        "$foreign" "$seat_user" "$ref_cgroup" >&2
    fi
  fi
  [[ -n "$class_table" || -n "$unv_table" ]] || { printf '0'; return 0; }

  # The ancestor walk must see the FULL table (the caller's parents are mostly
  # not themselves reapable-class), so selection reads $table and intersects.
  local selected n=0
  # DIVE-10088 it.2: plus the caller's real chain across root-owned links (the
  # board hop's sudo), which the seat's table cannot see.
  local anc; anc=$(_reap_proc_ancestors "$$")
  # shellcheck disable=SC2086  # a space-separated pid list, one argument each
  selected=$(printf '%s' "$table" | _reap_select "$$" "$min_age" $anc | cut -f1)
  [[ -n "$selected" ]] || { printf '0'; return 0; }

  # DIVE-10088: a shell this pass WOULD have reaped but could not check for the
  # opt-out is spared and NAMED. Before this, "no opt-out" and "could not read
  # the opt-out" printed the same thing: a reap line.
  if [[ -n "$unv_table" ]]; then
    local unv_line="" unv_short
    while IFS= read -r pid; do
      [[ -n "$pid" ]] || continue
      unv_short=$(grep -E "^${pid}"$'\t' <<<"$unv_table" | cut -f4 | cut -c1-80) || continue
      unv_line+="${unv_line:+; }${pid}:${unv_short}"
    done <<<"$selected"
    if [[ -n "$unv_line" ]]; then
      printf '5dive: reap: spared, keep-alive unverifiable (environ refused): %s\n' "$unv_line" >&2
      [[ -z "$unv_file" ]] || printf '%s' "$unv_line" > "$unv_file" 2>/dev/null || true
    fi
  fi
  [[ -n "$class_table" ]] || { printf '0'; return 0; }

  local victims=""
  while IFS= read -r pid; do
    [[ -n "$pid" ]] || continue
    grep -qE "^${pid}"$'\t' <<<"$class_table" || continue
    victims+="${pid} "
  done <<<"$selected"
  [[ -n "$victims" ]] || { printf '0'; return 0; }

  local tree_pids=""
  for pid in $victims; do
    tree_pids+="$(printf '%s' "$table" | _reap_descendants "$pid") "
  done
  # De-dup, preserving nothing but identity: a nested victim would otherwise be
  # signalled twice, which is harmless but makes the log lie about the count.
  tree_pids=$(tr ' ' '\n' <<<"$tree_pids" | grep -E '^[0-9]+$' | sort -un | tr '\n' ' ') || tree_pids=""

  # DIVE-584: the audit row carried a COUNT, and a count cannot be traced back
  # to what died. Every victim's pid and (truncated) command line is recorded
  # here so `_reap_at_task_boundary` can name them in the `reaped=` field.
  _REAP_LAST_VICTIMS=""
  for pid in $victims; do
    local cmd_short; cmd_short=$(grep -E "^${pid}"$'\t' <<<"$class_table" | cut -f4 | cut -c1-160) || cmd_short=""
    printf '5dive: reaping stale agent shell pid=%s (age>=%ss%s): %s\n' \
      "$pid" "$min_age" "${reason:+, $reason}" "$cmd_short" >&2
    _REAP_LAST_VICTIMS+="${_REAP_LAST_VICTIMS:+; }${pid}:${cmd_short:0:80}"
    n=$((n + 1))
  done
  # Best-effort, always: an audit field is not worth failing the verb it is
  # attached to (the whole function returns 0 for the same reason).
  [[ -z "$victims_file" ]] || printf '%s' "$_REAP_LAST_VICTIMS" > "$victims_file" 2>/dev/null || true

  if (( dry == 1 )); then printf '%s' "$n"; return 0; fi

  # TERM the whole tree, give it a second, then KILL whatever is left. The
  # incident's runaway survived TERM to its parent and reparented to init, so the
  # second pass is not belt-and-braces — it is the only thing that ended it.
  #
  # LIMIT, deliberate: the keep-alive opt-out is checked on the VICTIM only
  # (_reap_is_reapable, above); $tree_pids descendants are signalled without a
  # re-check. Not reachable that we can find — every way to put the token in a
  # child's environ also leaves it in the parent's environ or argv, so the
  # parent is spared first and the tree is never collected — and re-checking
  # here would be worse than the hole: a protected descendant would leave its
  # unprotected parent half-killed.
  local p
  for p in $tree_pids; do kill -TERM "$p" 2>/dev/null || true; done
  sleep 1
  for p in $tree_pids; do
    kill -0 "$p" 2>/dev/null && { kill -KILL "$p" 2>/dev/null || true; }
  done

  # Count what was ENDED, not what was signalled. `kill` is best-effort here —
  # the heartbeat path runs as root and a seat's own `task done` does not, so a
  # refused signal is a live possibility — and a remedy that reports success
  # without checking the act is the exact shape this row exists to fix
  # (DIVE-1486's escalation "worked" 176 times while nothing was ever unstuck).
  local survivors=""
  for p in $victims; do
    _reap_pid_ended "$p" || { survivors+="${p} "; n=$((n - 1)); }
  done
  [[ -z "$survivors" ]] || printf '5dive: reap FAILED, still running after TERM+KILL (not counted): %s\n' \
    "${survivors% }" >&2

  printf '%s' "$n"
  return 0
}

# Task-boundary entry point. Called by the terminal status verbs; silent and
# free when the seat has nothing stale, which is the overwhelmingly common case.
_reap_at_task_boundary() {
  local verb="$1" ident="$2"
  _reap_enabled || return 0
  # $USER before a fork: this sits on `task done`'s hot path, where a stray
  # command substitution has been measured at ~900ms across one harness
  # (see the audit-arg note in src/task/status.sh). id -un is the fallback.
  local seat="${USER:-}"
  [[ -n "$seat" ]] || seat=$(id -un 2>/dev/null) || return 0
  [[ "$seat" == agent-* || "$seat" == "claude" ]] || return 0
  # DIVE-584: `reaped=3` in the audit row cannot be traced back to what died —
  # which is how the mp-staging.service kills went unnoticed for a day. `$$` is
  # a builtin, so naming the drop file costs no fork on this hot path.
  # DIVE-4777: `mktemp`, not a predictable `$$` name — /tmp is shared with 15
  # other seats here, so a fixed name is a file another seat may own.
  local vf; vf=$(mktemp "${TMPDIR:-/tmp}/5dive-reap.XXXXXX" 2>/dev/null) || return 0
  # DIVE-10088: a second drop file for the shells spared because their opt-out
  # could not be read, so the audit row can tell them from "nothing stale".
  local uf; uf=$(mktemp "${TMPDIR:-/tmp}/5dive-reap.XXXXXX" 2>/dev/null) || { rm -f "$vf" 2>/dev/null || true; return 0; }
  local n; n=$(_reap_stale_shells "$seat" --reason="task ${ident} ${verb}" --victims-file="$vf" --unverifiable-file="$uf") || n=0
  local victims="" unverifiable=""
  victims=$(cat "$vf" 2>/dev/null) || victims=""
  unverifiable=$(cat "$uf" 2>/dev/null) || unverifiable=""
  rm -f "$vf" "$uf" 2>/dev/null || true
  [[ "${n:-0}" =~ ^[0-9]+$ ]] || n=0
  (( n > 0 )) || [[ -n "$unverifiable" ]] || return 0
  (( n == 0 )) || printf 'note: reaped %s stale background shell(s) left over past this task boundary (DIVE-3503). A wait loop with no deadline is a leak; bound the next one.\n' "$n" >&2
  audit_log "task ${verb}" ok 0 -- "$ident" "reaped=$n" "victims=${victims:-none}" \
    ${unverifiable:+"unverifiable=keep-alive unverifiable: environ refused: ${unverifiable}"} 2>/dev/null || true
  return 0
}
