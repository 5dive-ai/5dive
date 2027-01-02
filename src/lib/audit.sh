audit_init() {
  local dir
  dir=$(dirname "$AUDIT_LOG")
  [[ -d "$dir" ]] || mkdir -p "$dir"
  chown root:claude "$dir"
  chmod 2750 "$dir"
  [[ -f "$AUDIT_LOG" ]] || : > "$AUDIT_LOG"
  chown root:claude "$AUDIT_LOG"
  chmod 640 "$AUDIT_LOG"
  # DIVE-1345: a group-writable subdir for agent-filed diagnostic logs
  # (gate-notify.log). The parent stays 2750 so the tamper-evident audit log is
  # never exposed to group writes; only this purpose-built subdir is 2770 (setgid
  # + group-write, same shape as TASKS_DIR) so gate notifies running AS the agent
  # (group claude, NOT root) can create/append the log instead of silently
  # falling back to stderr — the DIVE-1344 observability gap.
  local notify_dir="$dir/notify"
  [[ -d "$notify_dir" ]] || mkdir -p "$notify_dir"
  chown root:claude "$notify_dir"
  chmod 2770 "$notify_dir"
}

# _audit_sink_is_live — does AUDIT_LOG resolve to the fleet's real audit log?
#
# DIVE-2249, one surface over. The tasks-store fence (src/lib/tasks_db.sh) keys
# on the ENTRYPOINT: every legitimate production write comes from the built
# bundle, whose `main` sets _TASKS_STORE_ENTRY as its first statement, so a
# process that sourced src/lib/*.sh directly and then aimed a write at the
# production path is a mistake BY CONSTRUCTION. The audit log had no such fence:
# src/header.sh sets AUDIT_LOG=/var/log/5dive/agent-audit.log unconditionally,
# tests/lib/env_isolation.sh clears only FIVE_*, and a harness that does not stub
# audit_log itself therefore writes REAL rows. Measured on a box that runs 5dive:
# `task cancel`, `deploy gate` and `agent ask` fixture rows landed in the live log
# during one run of the corpus — and, from a non-root caller, they got there
# through the privileged _audit_append fallback below, i.e. through sudo, which is
# the last place a test should be.
#
# INVISIBLE ON A ROOT-OWNED BOX, which is why it lived. Where the log is 640
# root:claude and the caller cannot append, `-w` fails, `sudo -n` fails, and the
# drop note goes to notify/ — or nowhere, when /var/log/5dive is absent, as in
# CI. A clean grep of the log on such a box does not disprove the leak; it shows
# only that THIS box could not write.
#
# Same shape as the store fence, on purpose: the live path is HARDCODED so no
# environment can move it, FIVEDIVE_FENCE_EXTRA_AUDIT_LOG only ADDS a path to the
# fenced set (the harness designates its decoy that way, so the worst a caller
# can do with it is fence themselves), and readlink's empty result — a parent
# that does not exist, the CI case — falls back to the literal path rather than
# comparing "" == "" and fencing every caller.
_audit_sink_is_live() {
  local active ra p rp
  active="${AUDIT_LOG:-/var/log/5dive/agent-audit.log}"
  ra="$(readlink -f "$active" 2>/dev/null)"; [[ -n "$ra" ]] || ra="$active"
  for p in /var/log/5dive/agent-audit.log "${FIVEDIVE_FENCE_EXTRA_AUDIT_LOG:-}"; do
    [[ -n "$p" ]] || continue
    rp="$(readlink -f "$p" 2>/dev/null)"; [[ -n "$rp" ]] || rp="$p"
    [[ "$ra" == "$rp" ]] && return 0
  done
  return 1
}

# _audit_sourced_caller_fence — returns 0 when the row must be WITHHELD.
#
# WITHHELD, not refused. The store fence exits, because a fixture row on the
# board is a mutation somebody has to undo. An audit row is best-effort by
# contract (a full disk must not block a rescue `agent rm`), and audit_log runs
# from the EXIT trap of every mutating verb, so a fence that exited here would
# kill a harness in its teardown. DIVE-2010 already withholds task audit
# telemetry from a non-production store and says so once; this is the same
# sentence for the same reason, one layer down, covering every caller of
# audit_log and _audit_note_drop rather than the task verbs alone.
#
# The line is the payload (DIVE-2325): withheld in silence, "the harness never
# audited" and "the fence ate it" become the same empty log. Once per process,
# so a harness that audits two hundred times reads one line, not two hundred.
_AUDIT_SOURCED_FENCE_SAID=""
_audit_sourced_caller_fence() {
  [[ -n "${_TASKS_STORE_ENTRY:-}" ]] && return 1
  _audit_sink_is_live || return 1
  if [[ -z "${_AUDIT_SOURCED_FENCE_SAID:-}" ]]; then
    _AUDIT_SOURCED_FENCE_SAID=1
    local msg="audit row withheld: this process sourced src/lib/audit.sh without entering through the 5dive CLI, and AUDIT_LOG is the live fleet log (${AUDIT_LOG:-<unset>}) — a sourced-library caller never writes there (DIVE-2249 class). If this is a test: point AUDIT_LOG under your throwaway STATE_DIR after sourcing src/header.sh, or stub audit_log. If you are genuinely driving prod, invoke the 5dive binary rather than sourcing its libraries."
    if declare -F warn >/dev/null 2>&1; then warn "$msg"; else printf 'warn: %s\n' "$msg" >&2; fi
  fi
  return 0
}

# _audit_append_stdin — the ROOT body of `5dive _audit_append` (DIVE-1268).
#
# Reads ONE NDJSON line from stdin, re-stamps `user` from SUDO_USER so the payload
# cannot spoof the actor, and appends it to the audit log. Nothing else.
#
# DIVE-7765: ONE other sink, the gate tap ledger (root-owned 0600), so a seat
# relaying a button tap can land its record without the ledger being loosened to
# group-writable. THE SINK IS NAMED ON STDIN, NEVER IN ARGV: a standard seat's
# grant is exactly `NOPASSWD: /usr/local/bin/5dive _audit_append`, and sudoers
# matches a command's arguments exactly, so `_audit_append gate-tap` is refused
# on every standard seat (measured by quinn, iteration 1). A first line equal to
# $AUDIT_SINK_GATE_TAP selects the ledger, and the SECOND line is the record,
# accepted only by _gate_tap_append_root (an answer that really landed). The
# header cannot collide with an audit row: it is not JSON, so the audit path
# below would have dropped it anyway. Returns non-zero only for a refused tap.
AUDIT_SINK_GATE_TAP='#5dive-sink gate-tap'
_audit_append_stdin() {
  local _al
  IFS= read -r _al || true
  [[ -n "$_al" ]] || return 0
  if [[ "$_al" == "$AUDIT_SINK_GATE_TAP" ]]; then
    _al=""
    IFS= read -r _al || true
    [[ -n "$_al" ]] || return 1
    _gate_tap_append_root "$_al"
    return
  fi
  audit_init 2>/dev/null || true
  local _row
  _row=$(printf '%s\n' "$_al" \
    | jq -c --arg u "${SUDO_USER:-unknown}" \
        'if type=="object" then .user=$u else empty end' 2>/dev/null) || _row=""
  [[ -n "$_row" ]] && { _audit_append_line "$AUDIT_LOG" "$_row" || true; }
  return 0
}

# _audit_append_line <file> <line> — append one row, under an exclusive flock on
# the file itself. DIVE-10644: the one-time scrub (audit_scrub_file) replaces
# the live log by rename, and a row appended to the old file across that rename
# would land out of order or be lost. The scrub takes the same lock for the
# swap, so a writer that opened the old file waits, then sees its descriptor no
# longer names the path (-ef) and opens the new one. With no flock binary, or a
# lock not had in 5s, it appends as before: an audit row is never held back.
_audit_append_line() {
  local f="$1" line="$2" fd i
  for i in 1 2 3; do
    { exec {fd}>>"$f"; } 2>/dev/null || return 1
    { flock -x -w 5 "$fd"; } 2>/dev/null || true
    if [[ /dev/fd/$fd -ef "$f" ]]; then
      printf '%s\n' "$line" >&"$fd"; i=$?
      exec {fd}>&-
      return "$i"
    fi
    exec {fd}>&-
  done
  { printf '%s\n' "$line" >> "$f"; } 2>/dev/null
}

# _emit_audit_line <ndjson-line> — append one line to the tamper-evident log
# WITHOUT ever failing the caller or leaking to stderr.
#
# The log is 640 root:claude: root writes it directly, but a non-root agent-*
# caller cannot (group `claude` is read-only — deliberately, so no group member
# can rewrite/truncate past entries). DIVE-1268: rather than loosen perms to a
# group-writable 660 (which would make the log tamperable by ANY group-claude
# agent), non-root callers route the append through the privileged, append-only
# `_audit_append` primitive over NOPASSWD sudo. That primitive re-stamps the
# real caller server-side, so agent-initiated mutating actions (task done,
# agent send, ...) still land in the log and can't be dropped or spoofed.
#
# NOTE: a bare `... >> "$AUDIT_LOG" 2>/dev/null` does NOT suppress a failed-open
# diagnostic — bash applies redirections left-to-right, so if opening the log
# for append fails (EACCES) the "Permission denied" message hits the still-live
# stderr BEFORE `2>/dev/null` takes effect. We gate on writability first so the
# failing redirect is never attempted by a caller who can't write.
_emit_audit_line() {
  local line="$1"
  [[ -n "$line" ]] || return 0
  # Fenced BEFORE the writability test: on the non-root path that test is what
  # hands the row to sudo, and a sourced caller must never get that far.
  _audit_sourced_caller_fence && return 0
  if [[ $EUID -eq 0 || -w "$AUDIT_LOG" ]]; then
    _audit_append_line "$AUDIT_LOG" "$line" \
      || _audit_note_drop "$line" "direct-append-failed"
  else
    printf '%s\n' "$line" | sudo -n /usr/local/bin/5dive _audit_append >/dev/null 2>&1 \
      || _audit_note_drop "$line" "privileged-fallback-failed"
  fi
  return 0
}

# _audit_note_drop <ndjson-line> <reason> — leave a trace when an audit row is LOST.
#
# DIVE-1989. Both append paths above used to end in a bare `|| true`, so a failed
# write left no evidence ANYWHERE: the row was simply absent, and "absent from the
# audit log" became indistinguishable from "the action never happened". That is the
# absent-vs-forbidden conflation aimed at our own evidence base — DIVE-1988 spent a
# day unable to decide whether three DIVE-1801 rows were dropped by the privileged
# fallback or were fixture reuse, and no amount of re-reading the audit log could
# settle it, because a drop is exactly what the log cannot record.
#
# The drop marker goes to the 2770 `notify/` sibling, NOT to $AUDIT_LOG: the whole
# reason we are here is that the caller could not write the audit log, so recording
# the failure there would fail the same way. notify/ is group-writable by
# construction (audit_init) precisely so agent-context diagnostics survive.
#
# Still never fails and never speaks to the caller — audit is best-effort by design
# (a full disk must not block a rescue `agent rm`). The marker is for the reader of
# the log, not for the actor.
_audit_note_drop() {
  local line="$1" reason="$2"
  # Same fence as the log itself: notify/ is 2770 by construction, so it is the
  # one live surface a sourced NON-root caller can reach without sudo.
  _audit_sourced_caller_fence && return 0
  local drops_dir="${AUDIT_LOG%/*}/notify"
  [[ -d "$drops_dir" ]] || return 0
  local drops="$drops_dir/audit-drops.log"
  local note
  # --argjson (not --arg): the row is already valid NDJSON, so it nests as an
  # object and a reader can re-derive the lost row verbatim. A caller that hands
  # us non-JSON gets no marker rather than a corrupt one.
  note=$(jq -cn --arg ts "$(date -Iseconds)" --arg reason "$reason" \
    --arg by "${SUDO_USER:-${USER:-unknown}}" --argjson row "$line" \
    '{ts:$ts, dropped_by:$by, reason:$reason, row:$row}' 2>/dev/null) || return 0
  # DIVE-1888: the setgid dir hands the FILE group `claude` but not group WRITE,
  # so whichever agent creates it would own the only writable handle and every
  # other agent's drop would itself be dropped. chmod the file, not the dir.
  # DIVE-10950: written with O_NOFOLLOW (dd oflag=nofollow), and created under
  # umask 002 instead of a chmod after the fact. Any seat can swap this file in
  # the 2770 dir for a link, and root's plain `>>`/`chmod` would follow it: a
  # JSON line whose strings the seat controls, appended to /etc/ld.so.preload.
  [[ -L "$drops" ]] && return 0
  printf '%s\n' "$note" | ( umask 002; dd of="$drops" oflag=append,nofollow conv=notrunc status=none ) 2>/dev/null || true
  return 0
}

# audit_log <cmd> <result:ok|error> <code> -- <args...>
#
# CALL THIS UNCONDITIONALLY. Do NOT wrap it in `[[ $EUID -eq 0 ]] && ...` — that
# pattern predates _emit_audit_line's privileged fallback and was the DIVE-1989
# defect: nine `task`/`task need` sub-events were gated that way, so an agent
# running the verb as itself emitted NO row while the identical command as root
# emitted one. The gate looked honest (it skipped a write that would EACCES) but
# it turned the audit log into a record of privileged operations only, silently,
# and nothing said so. _emit_audit_line handles the non-root case; let it.
#
# DIVE-2073 seam: $EUID is READONLY in bash, so a unit harness cannot exercise
# the root branch of the actor fallback by assigning it. Same reason cmd_task.sh
# grew _gate_is_root (DIVE-1968) — the hardcoded audit code behind an
# unreachable root check survived a year precisely because no test could reach
# it. A check nobody can exercise is a check nobody can trust.
_audit_is_root() { [[ $EUID -eq 0 ]]; }

# _actor_identity — the ONE resolver for "who is acting", shared by the audit log
# and the INST-4 lifecycle ledger.
#
# It is deliberately a single function rather than the same four-fallback
# expression copy-pasted per trail. Two evidence trails that disagree about the
# actor are worse than one trail: a reader cannot tell a real identity conflict
# from two resolvers drifting apart, and there is nothing in either row that says
# which resolver produced it. Same reason the ledger below reuses this instead of
# re-deriving the caller.
#
# DIVE-2073 semantics are preserved verbatim: root with no invoking user is an
# identity BY DESIGN (`root`), and `unknown` means only the genuine failure — a
# NON-root process whose USER we could not read.
_actor_identity() {
  local user="${FIVEDIVE_AUDIT_USER:-${SUDO_USER:-${USER:-}}}"
  [[ -n "$user" ]] || { if _audit_is_root; then user="root"; else user="unknown"; fi; }
  printf '%s' "$user"
}

# _actor_identity_derived — the same question, answered from the UID (DIVE-2518).
#
# `_actor_identity` above is DELIBERATELY NOT REPLACED, and that is a decision, not
# an omission. It is the audit log's PROVENANCE field: "who does this invocation say
# it is". `FIVEDIVE_AUDIT_USER` is the dashboard's Clerk relay (see header.sh) — a
# real human acting through the API has no uid on this box, and collapsing that onto
# the process's uid would replace the only record of which human it was with the
# service account that carried the request. The wiki inventory names the split
# exactly: provenance is the right answer for an audit record and the wrong one for
# an authorization check.
#
# What was missing is the OTHER half. A row carrying only the asserted identity
# cannot be falsified afterwards — nothing in it says whether the value was measured
# or announced. This returns the derived unix name so `audit_log` can carry both and
# a reader can see when they disagree.
#
# Pure bash by construction: it goes through `actor_derive`, which reads `$EUID` and
# walks /etc/passwd without `id`, `getent` or jq. audit_log is a best-effort writer on
# every command path, so it must not gain a jq dependency or a registry read here.
# DIVE-2130: every `return` below is `return 0`, spelled out. A BARE `return`
# yields `$?`, and both of these run inside `audit_log`, which the EXIT trap calls
# with the process's own exit status still pending. Measured on bash 5.2.21: in a
# command substitution taken from an EXIT trap, a function that ends in a bare
# `return` hands back the TRAP'S inherited status, not the 0 that `printf ''` just
# set — so `claimed=$(_actor_identity_claim)` returned 3 for a refused `5dive push`,
# tripped `set -e` INSIDE the trap, and killed the process before the row was ever
# rendered. Every dispatcher-audited verb that exited non-zero silently wrote
# nothing from 2026-08-02 (when DIVE-2518 added the claim) onward. A helper that
# answers a question must never leak the caller's status.
_actor_identity_derived() {
  actor_derive >/dev/null 2>&1 || { printf ''; return 0; }
  printf '%s' "$ACTOR_UNIX"
}

# _actor_identity_claim — the provenance string, but ONLY when it disagrees with the
# derivation. Empty when they agree, when nothing was derived, or when the provenance
# is just the derived name with the `agent-` prefix intact — that last case is the
# same principal spelled two ways, not a conflict, and stamping it would bury the
# real disagreements in noise.
_actor_identity_claim() {
  local claimed derived
  claimed=$(_actor_identity); derived=$(_actor_identity_derived)
  [[ -n "$derived" ]] || { printf ''; return 0; }
  [[ "$claimed" == "$derived" ]] && { printf ''; return 0; }
  [[ "$claimed" == "${derived#agent-}" ]] && { printf ''; return 0; }
  printf '%s' "$claimed"
}

# _actor_authority — under WHOSE authority the current process is acting.
#
# Distinct from _actor_identity on purpose. Identity answers "who"; authority
# answers "with what powers, granted by whom". `sudo:claude` and `self` can carry
# the same identity and are not the same act, and the audit log has never been
# able to say which — it records the invoking user and drops the elevation. For a
# ledger whose whole job is "who was AUTHORIZED to act", that distinction is the
# payload, not a detail.
#   root        EUID 0 with no invoking user (cron, systemd, the privileged rails)
#   sudo:<who>  EUID 0 reached by elevation from <who>
#   self        unelevated — the agent acting as itself
#
# Goes through _audit_is_root, NOT a bare `[[ $EUID -eq 0 ]]`.
#
# $EUID is READONLY in bash, so a direct read makes the root and sudo: branches
# unreachable from a unit harness — and the first cut of this function did read it
# directly, which meant the only branch any test could ever observe was `self`.
# Two of the three values this function exists to produce would have shipped
# unexercised, on the column that carries the whole authority claim. Same defect
# main hit in _gate_withdraw_actor on DIVE-2330 the same evening: a seam added so
# a harness can model the caller, then bypassed by the guard that actually
# decides. The comment eight lines above this one already says it — a check
# nobody can exercise is a check nobody can trust — and the fix is to route
# through the seam that exists rather than add a second one.
_actor_authority() {
  if _audit_is_root; then
    if [[ -n "${SUDO_USER:-}" ]]; then printf 'sudo:%s' "$SUDO_USER"; else printf 'root'; fi
  else
    printf 'self'
  fi
}

# Emits one NDJSON line. Sensitive =<value> args are redacted ("--api-key=..."
# becomes "--api-key=<redacted>"). Never fails the caller — writes are
# best-effort so a full disk can't block a rescue rm.
audit_log() {
  # Best-effort: skip silently if the audit dir isn't initialized yet.
  # Some code paths (cmd_auth_start, the read-only commands) don't go
  # through ensure_state and thus don't trigger audit_init, leaving
  # /var/log/5dive/ missing. Without this guard the `>> "$AUDIT_LOG"`
  # redirect bash-errors with "No such file or directory" BEFORE jq's
  # `2>/dev/null` can suppress anything, leaking a noisy line to stderr
  # on every invocation.
  [[ -d "${AUDIT_LOG%/*}" ]] || return 0
  local cmd="$1" result="$2" code="$3"; shift 3
  [[ "${1:-}" == "--" ]] && shift
  local -a sanitized=()
  local a
  for a in "$@"; do
    # DIVE-4297: two rules, and the SECOND is the one that was missing.
    #
    # The first (the exact --flag= list) is kept verbatim so nothing that was
    # redacted before stops being redacted. The second matches on the KEY NAME
    # of any `key=value` argument — flagged or positional, any case — because
    # the leak this row was filed for was neither a flag nor in that list:
    #
    #   5dive agent config <seat> set telegram.token=<real bot token>
    #
    # `telegram.token=` is a POSITIONAL key=value pair, so it fell straight
    # through to the `*)` arm and was written to /var/log/5dive/agent-audit.log
    # in cleartext, on a 640 root:claude file every agent seat on the box can
    # read, indefinitely (2 such values measured in the live log on 2026-09-11).
    #
    # Matching the key name rather than enumerating verbs is deliberate: the
    # defect is the verbatim `args` capture, so a fix that only knew about
    # `telegram.token` would be re-earned by the next verb that takes a secret
    # as an argument. The KEY is kept and only the VALUE replaced, so the row
    # still answers "what was set" — an audit line that lost the key name would
    # trade one blind spot for another.
    #
    # Deliberately a denylist, and deliberately a wide one: over-redacting an
    # argument named `--sort-key=name` costs a reader one field, under-redacting
    # a credential costs a rotation. It is not a completeness claim — a secret
    # passed under a key name carrying none of these words is still recorded,
    # which is why the real rule remains "do not pass secrets as arguments".
    case "$a" in
      --api-key=*|--telegram-token=*|--discord-token=*|--code=*|--token=*)
        sanitized+=("${a%%=*}=<redacted>"); continue ;;
    esac
    if [[ "$a" == *=* ]]; then
      local _k="${a%%=*}"
      case "${_k,,}" in
        *token*|*secret*|*key*|*password*|*passwd*|*credential*)
          sanitized+=("$_k=<redacted>"); continue ;;
      esac
    fi
    sanitized+=("$a")
  done
  # DIVE-2073: `unknown` used to mean TWO different things and the reader could
  # not tell them apart — "this process genuinely has no invoking user" (root
  # cron: every gate-delivery row at :NN:02 is the heartbeat re-nag, which has
  # neither SUDO_USER nor USER) and "actor resolution FAILED". Same absent-vs-
  # forbidden conflation this codebase keeps paying for (DIVE-1927's paired
  # probe, DIVE-1989's dropped rows): a row that says `unknown` cannot be used
  # to answer "who delivered this", which is the whole load-bearing question on
  # the privileged re-send path. Root with no invoking user is an identity BY
  # DESIGN, so record it as `root`; `unknown` now means only the genuine
  # failure — a NON-root process whose USER we could not read — and a reader
  # seeing it should treat it as a defect, not as routine.
  local user; user=$(_actor_identity)
  # DIVE-2518: `user` above is what this invocation SAYS it is. `derived` is what
  # the uid measures. Carrying both is the point — one field cannot record a
  # disagreement, and a row that cannot record one is a row where a forged
  # $SUDO_USER leaves no trace at all. `claimed` is populated ONLY when they
  # disagree, so the common case adds one key and no noise, and a reader grepping
  # for `.claimed` gets exactly the rows worth looking at.
  local derived; derived=$(_actor_identity_derived)
  local claimed; claimed=$(_actor_identity_claim)
  local ts
  ts=$(date -Iseconds)
  local line
  # DIVE-2130: `--` before the positionals. `--args` does NOT stop jq's option
  # parsing — jq 1.7 still reads a later `--branch=probe` as an option and dies
  # with "Unknown option", stderr swallowed by the 2>/dev/null below. AUDIT_ARGS
  # is `("$@")` for most verbs, so ANY invocation carrying a flag rendered no row
  # at all, pass or fail. That is the half of this defect that predates DIVE-2518
  # and it is why the DIVE-2129 probe (`push … --branch=probe-nonexistent`) saw
  # nothing on 2026-07-26 while plain `push DIVE-N` refusals were still logging.
  # And a render failure now leaves a drop marker instead of evaporating: a row
  # the log cannot record is exactly what DIVE-1989 bought _audit_note_drop for.
  line=$(jq -cn \
    --arg ts "$ts" --arg u "$user" --arg c "$cmd" \
    --arg dv "$derived" --arg cl "$claimed" \
    --arg r "$result" --argjson code "$code" --arg er "${AUDIT_ERROR:-}" \
    --args '{ts:$ts, user:$u, cmd:$c, result:$r, code:($code|tonumber? // 0), args:$ARGS.positional}
            + (if $er == "" then {} else {error:$er} end)
            + (if $dv == "" then {} else {derived:$dv} end)
            + (if $cl == "" then {} else {claimed:$cl} end)' \
    -- "${sanitized[@]+"${sanitized[@]}"}" 2>/dev/null) \
    || { _audit_note_drop "$(jq -Rn --arg s "cmd=${cmd} result=${result} code=${code} args=${sanitized[*]:-}" '$s' 2>/dev/null)" \
           "render-failed"; return 0; }
  _emit_audit_line "$line"
}

# Dispatcher-level audit state. main() populates these before calling the
# mutating handler; the EXIT trap below fires audit_log with the real exit
# code on the way out. Unset for read-only commands (list/logs/stats) so
# they don't clutter the log.
AUDIT_CMD=""
declare -a AUDIT_ARGS=()
# DIVE-7860: a handler that knows WHY it failed sets this one line before `fail`, and
# the row then carries it as `error`. Opt-in per handler, never the raw `fail` text:
# fail messages can echo caller tokens, and this file is readable by every seat.
AUDIT_ERROR=""

on_exit_audit() {
  local code=$?
  # DIVE-2598 it2: verb-local cleanup first (LIFO), because a `watch` teardown has
  # to leave the alt-screen before anything below prints — a diagnostic written
  # into a screen that is about to be torn down is a diagnostic the caller never
  # sees. These used to be their own `trap ... EXIT`, which replaced this one.
  declare -F _five_run_exit_handlers >/dev/null && _five_run_exit_handlers
  # DIVE-2598: the silent-non-zero backstop runs FIRST and unconditionally —
  # deliberately ahead of the AUDIT_CMD early-return below. AUDIT_CMD is only set
  # for mutating verbs, so hanging the report off it would have left every
  # read-only command able to die with a bare exit code and nothing said. The
  # reporting property belongs to the process, not to the audit subsystem.
  _report_silent_exit "$code"
  [[ -n "$AUDIT_CMD" ]] || return 0
  local result="ok"
  (( code != 0 )) && result="error"
  # DIVE-2130: `|| true` is load-bearing, not decoration. `set -e` is suspended for
  # the whole of a `||` list — INCLUDING inside the called function — so this is what
  # makes "audit is best-effort" true of the writer rather than only of its comments.
  # Without it, one non-zero status anywhere in audit_log truncates the EXIT trap and
  # the process dies mid-teardown, which is how the entire error class of rows went
  # missing here. Belt and braces: the bare-`return` root cause is fixed above.
  audit_log "$AUDIT_CMD" "$result" "$code" -- "${AUDIT_ARGS[@]+"${AUDIT_ARGS[@]}"}" || true
}

# Serialize mutating calls against a single flock. Lock is released when the
# subshell exits, so even a crash inside the handler frees it. Re-entrancy:
# IN_REGISTRY_LOCK=1 lets cmd_clone -> cmd_create run the inner command
# without trying to re-acquire the same lock (which flock would block on).

# -------- DIVE-10644: scrub the rows written before DIVE-4297 --------
#
# audit_log redacts a secret-named key=value argument as it writes the row
# (DIVE-4297). Nothing rewrote the rows already in the file, so a box report
# (teal-fox, sig dc8a878f471c) found 7 Telegram bot tokens from June still in
# cleartext in this 640 root:claude log, which every seat reads; 2 were live.
#
# audit_scrub_file <file> applies the SAME two rules to every string of a row's
# `args` array, in the live log or a rotation (.gz included), and prints how
# many rows it rewrote:
#   * the exact flags --api-key= --telegram-token= --discord-token= --code= --token=
#   * any key=value whose KEY (before the first `=`), lower-cased, contains
#     token, secret, key, password, passwd or credential
# The key is kept and only the value becomes <redacted>, as audit_log writes it.
# Only a string that changes is re-written; every other byte of every row is
# copied as read, so line order and untouched rows are byte-identical, and a
# row already reading <redacted> does not change (a second run rewrites 0).
# A file with nothing to scrub is never rewritten (a read-only first pass). One
# that has is streamed to a same-directory temp, given the original owner and
# mode, and renamed over it. The live log takes appends while this reads it:
# every byte on the old file, up to and just after the rename, is carried over.
#
# Not a completeness claim, the same as audit_log's: a credential under a key
# carrying none of those words, or in a free-text field, is not touched.
audit_scrub_file() {
  local f="$1"
  [[ -f "$f" && ! -L "$f" ]] || { printf '0'; return 0; }
  python3 -I - "$f" <<'PY'
import fcntl, gzip, os, re, sys, time

path = sys.argv[1]
ARGS = re.compile(rb'"args":\[')
STR = re.compile(rb'"((?:[^"\\]|\\.)*)"')
WORDS = (b'token', b'secret', b'key', b'password', b'passwd', b'credential')
EXACT = (b'--api-key', b'--telegram-token', b'--discord-token', b'--code', b'--token')
RED = b'<redacted>'

def redact(raw):
    if b'=' not in raw:
        return raw
    k, v = raw.split(b'=', 1)
    if v == RED:
        return raw
    if k in EXACT or any(w in k.lower() for w in WORDS):
        return k + b'=' + RED
    return raw

def scrub(line):
    m = ARGS.search(line)
    if not m or b'=' not in line:
        return line
    i = m.end(); out = [line[:i]]; changed = False
    while True:
        sm = STR.match(line, i)
        if not sm:
            break
        raw = sm.group(1); new = redact(raw)
        if new != raw:
            changed = True
        out.append(b'"' + new + b'"'); i = sm.end()
        if line[i:i + 1] != b',':
            break
        out.append(b','); i += 1
    if not changed:
        return line
    out.append(line[i:])
    return b''.join(out)

st = os.stat(path)
d, base = os.path.split(path)
gz = path.endswith('.gz')
opener = gzip.open if gz else open
# Pass 1 reads only: a file with nothing to scrub is never rewritten.
with opener(path, 'rb') as src:
    if not any(scrub(line) is not line for line in src):
        print(0); sys.exit(0)
n = 0
tmp = os.path.join(d, '.%s.scrub.%d' % (base, os.getpid()))
with opener(path, 'rb') as src:
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    try:
        with os.fdopen(fd, 'wb') as raw_out:
            out = gzip.GzipFile(fileobj=raw_out, mode='wb', filename='', mtime=int(st.st_mtime)) if gz else raw_out
            for line in src:
                new = scrub(line)
                if new is not line:
                    n += 1
                out.write(new)
            if not gz:
                # The swap: writers (_audit_append_line) take this lock, so no
                # row lands on the old file between the last read and the rename.
                fcntl.flock(src.fileno(), fcntl.LOCK_EX)
                for line in src:
                    new = scrub(line)
                    if new is not line:
                        n += 1
                    out.write(new)
            if gz:
                out.close()
            raw_out.flush(); os.fsync(raw_out.fileno())
        os.chown(tmp, st.st_uid, st.st_gid)
        os.chmod(tmp, st.st_mode & 0o7777)
        os.rename(tmp, path)
    except BaseException:
        try: os.unlink(tmp)
        except OSError: pass
        raise
    if not gz:
        # Releasing the lock (closing src) lets a waiting writer see the rename.
        # A writer that takes no lock (a CLI older than this one, mid-run during
        # the upgrade) may still have appended to the old inode: carry those
        # bytes over rather than lose an audit row.
        time.sleep(0.5)
        late = src.read()
        if late:
            with open(path, 'ab') as o:
                o.write(late)
print(n)
PY
}

# audit_scrub_legacy [--force] — DIVE-10644, run once by `install.sh --upgrade`
# (5dive _audit_scrub). Scrubs the live log and every rotation beside it, then
# drops a marker so the next upgrade does not re-read the file; --force runs
# it again (idempotent either way). Prints one line per file it rewrote.
AUDIT_SCRUB_MARK="${AUDIT_SCRUB_MARK:-${STATE_DIR:-/var/lib/5dive}/.audit-scrub-dive10644}"
audit_scrub_legacy() {
  local force=0 f n total=0 failed=0
  [[ "${1:-}" == --force ]] && force=1
  (( force )) || [[ ! -e "$AUDIT_SCRUB_MARK" ]] || return 0
  for f in "$AUDIT_LOG" "$AUDIT_LOG".*; do
    [[ -f "$f" && ! -L "$f" ]] || continue
    if n=$(audit_scrub_file "$f"); then
      [[ "$n" =~ ^[0-9]+$ ]] || { failed=1; continue; }
      (( n > 0 )) && printf 'audit scrub: %s: %s row(s) redacted\n' "$f" "$n"
      total=$(( total + n ))
    else
      failed=1
      printf 'audit scrub: %s: could not be rewritten; left as it was\n' "$f" >&2
    fi
  done
  (( failed )) && return 1
  : > "$AUDIT_SCRUB_MARK" 2>/dev/null || true
  return 0
}
