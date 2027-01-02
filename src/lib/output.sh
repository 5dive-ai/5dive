# A harness that sources one command file still needs the caller-access helpers it
# writes and runs through (DIVE-12083). In the bundle they are already there.
# Read through a pipe there is no folder beside this file, so look before loading.
if ! declare -F _own_rights_write >/dev/null 2>&1 && [[ -r "${BASH_SOURCE[0]%/*}/board_hop.sh" ]]; then
  . "${BASH_SOURCE[0]%/*}/board_hop.sh"
fi


err_class_for() {
  case "$1" in
    0)  echo ok ;;
    2)  echo usage ;;
    3)  echo validation ;;
    4)  echo not_found ;;
    5)  echo conflict ;;
    6)  echo auth_required ;;
    7)  echo not_installed ;;
    8)  echo not_running ;;
    9)  echo pairing ;;
    10) echo permission ;;
    11) echo timeout ;;
    12) echo unconfirmed ;;
    *)  echo generic ;;
  esac
}

# Set to 1 by the global --json preparse in main(). When 1:
#   - fail() emits {ok:false,error:{...}} on stdout instead of prose on stderr-only
#   - ok()   emits {ok:true,data:{...}} on stdout instead of "OK — ..." prose
#   - step() still emits progress to stderr (stdout stays clean)
JSON_MODE=0

# The top-level verb main() is currently dispatching, set once near the top of
# main() (DIVE-2323). Read by fail()'s E_GENERIC hint so it can point at
# `5dive bug` with the actual failing verb filled in, without fail() itself
# needing to know how it was reached.
CURRENT_VERB=""

# ---------------------------------------------------------------------------
# DIVE-2598 — THE SILENT NON-ZERO, AND WHY IT NEEDS A BACKSTOP AND NOT A FIX.
#
# `set -euo pipefail` (src/header.sh) is the right default for this script and it
# is not going away. Its cost is that ANY unguarded command failure terminates the
# process AT THAT LINE — before the handler reaches its own error path, so nothing
# is printed on stdout OR stderr and the caller gets a bare exit code with no
# reason attached to it. Twice in one release that was a `var=$(<probe>)` around a
# pipeline ending in `grep`, which exits 1 on no-match: DIVE-2566 killed `5dive
# push`, DIVE-2603 killed `5dive task done` for every caller whose result text
# named no branch. Both were found by `bash -x` on the installed binary, because
# the product itself said nothing at all.
#
# Each of those got its own `|| var=""`. That is the correct fix for the line, and
# it is not a fix for the CLASS: the next unguarded substitution is a normal thing
# to write and will present identically. What is missing is not another guard, it
# is a REPORTER — the property that this CLI never exits non-zero silently,
# whatever killed it.
#
# WHY A FILE AND NOT A VARIABLE. `fail()` runs inside command substitutions and
# `flock` subshells, whose variable writes are invisible to the parent that will
# actually exit and fire the EXIT trap. A marker file is written by the subshell
# and read by the trap. `$$` (deliberately, not `$BASHPID`) is the same value in
# every subshell of one invocation and different in a nested `5dive` child, so the
# path is exactly per-invocation. Cleared at load, so a stale file from a
# same-pid predecessor can only make us MISS a report — never invent one.
FIVE_REPORTED_FLAG="${TMPDIR:-/tmp}/.5dive-reported.$(id -u 2>/dev/null || echo x).$$"
rm -f "$FIVE_REPORTED_FLAG" 2>/dev/null || true

# mark_reported — "this exit already told the caller why". Called by fail(), which
# every reported error in this CLI funnels through (including policy_refuse). Any
# other deliberate non-zero exit that prints its own reason first — the
# `<verb>_usage; exit "$E_USAGE"` sites — calls it too.
# The variable is for a full disk, where the file cannot be made (DIVE-11954): it
# covers every fail() that does not run in a subshell.
_FIVE_REPORTED=0
mark_reported() { _FIVE_REPORTED=1; { : > "$FIVE_REPORTED_FLAG"; } 2>/dev/null || true; }

# push_exit_handler <function-or-snippet> — register verb-local cleanup on the
# process EXIT chain.
#
# DIVE-2598 iteration 2. The backstop below is hung off the process EXIT trap,
# and bash traps REPLACE rather than stack: a verb that wrote the obvious thing —
# `trap '_watch_teardown' EXIT`, as `watch` and `supervisor --watch` both did —
# silently discarded `trap on_exit_audit EXIT` for the rest of the process,
# taking the never-exit-silently report AND the audit record with it. Measured on
# a built bundle: an induced death before that line printed a 461-byte diagnostic,
# the same death after it printed nothing.
#
# No census of exit SITES can catch this, because the line that disables the
# backstop contains no `exit`. So the fix is not another audit — it is removing
# the ability to write it: cmd_* register here, `on_exit_audit` stays the one and
# only EXIT trap in the bundle, and tests/silent_nonzero_exit_backstop_unit.sh
# pins that population.
#
# Handlers run LIFO and BEFORE the report, so an alt-screen teardown restores the
# terminal first and the diagnostic lands somewhere the caller can actually read.
# A handler that fails cannot change the exit code — it is already captured — and
# cannot stop the ones behind it.
declare -a _FIVE_EXIT_STACK=()
push_exit_handler() { _FIVE_EXIT_STACK+=("$1"); }

# DIVE-5644: the merge-gate's per-process crumb files (src/task/gate_evidence.sh)
# are keyed by `$$` and were never removed — 46k piled up in /tmp on one host, and
# a later process that drew a recycled pid read another seat's leftover trace.
# Registered HERE, once, rather than where the files are written: every writer
# runs inside `$( )`, so a registration there would die with the subshell. The
# paths depend only on `$$`, which is the top-level pid inside `$( )` too.
push_exit_handler 'rm -f "${TMPDIR:-/tmp}/.5dive-gate-tok-trace.$$" "${TMPDIR:-/tmp}/.5dive-anon-outcome.$$" 2>/dev/null'
# DIVE-12087: the private copies of files the caller named (lib/board_hop.sh).
push_exit_handler '_own_stage_drop 2>/dev/null'

# Drained into a local copy and cleared BEFORE anything runs, so a handler that
# exits (or a second trip through the trap) cannot re-run the chain. The local
# declaration is also what keeps `${#…[@]}` resolvable inside this function —
# tests/local_array_unbound_default_unit.sh arm G resolves a read only against
# what its own function creates, and the array above is file-scope.
_five_run_exit_handlers() {
  local -a stack=("${_FIVE_EXIT_STACK[@]+"${_FIVE_EXIT_STACK[@]}"}")
  _FIVE_EXIT_STACK=()
  local i
  for (( i=${#stack[@]} - 1; i >= 0; i-- )); do
    eval "${stack[$i]}" || true
  done
}

# DIVE-12364: where the run stopped, so nobody needs a `bash -x` trace to find out.
# The ERR trap in main.sh fills this with "<status>:<line>:<function>:<shell flags>" of
# the last command that failed in this shell. Names and numbers only, never the command: its
# words can hold a key.
_FIVE_ERR_AT=""

# _five_stopped_at <code> — one sentence naming the function and the line in it, or
# nothing when that is not known. The line is counted from the top of the function,
# because a lazily loaded module has no line number of its own in the bundle.
_five_stopped_at() {
  local status line fn flags at
  IFS=: read -r status line fn flags <<<"$_FIVE_ERR_AT"
  # No `e` in the flags: it failed under `set +e`, so it is not what ended the run.
  if [[ -n "$fn" && "$status" == "$1" && "$flags" == *e* ]]; then
    at=$(shopt -s extdebug; declare -F "$fn" 2>/dev/null) || at=""
    read -r _ at _ <<<"$at"
    if [[ "$at" =~ ^[0-9]+$ ]] && (( line >= at )); then
      printf ' It stopped in `%s`, line %d of that function.' "$fn" "$(( line - at + 1 ))"
    else
      printf ' It stopped in `%s`.' "$fn"
    fi
    return 0
  fi
  # A bare `exit N` fires no ERR trap. The call stack still names the function.
  for fn in "${FUNCNAME[@]:1}"; do
    case "$fn" in
      _report_silent_exit|on_exit_audit) ;;
      main|source) return 0 ;;
      *) printf ' It stopped in `%s`.' "$fn"; return 0 ;;
    esac
  done
}

# _report_silent_exit <code> — the backstop itself, fired from the EXIT trap.
_report_silent_exit() {
  local code="${1:-0}"
  if (( code == 0 || _FIVE_REPORTED )) || [[ -e "$FIVE_REPORTED_FLAG" ]]; then
    rm -f "$FIVE_REPORTED_FLAG" 2>/dev/null || true
    return 0
  fi
  # 130/143 are Ctrl-C and SIGTERM. A signal is not an unreported failure — the
  # person who sent it knows why it died, and `watch`/`supervisor` exit this way
  # by design.
  (( code == 130 || code == 143 )) && return 0
  local verb="${CURRENT_VERB:-}"
  # DIVE-11954: whoever read our output closed the pipe (`| head`). Quiet for a
  # command that only prints; a command that may have changed something says what
  # happened, without calling it a bug. declare -F: a harness may source this alone.
  if declare -F _stdout_reader_gone >/dev/null && _stdout_reader_gone; then
    _five_only_reads "${FIVE_ARGV[@]+"${FIVE_ARGV[@]}"}" && return 0
    echo "error: 5dive${verb:+ $verb} stopped early (exit $code): the program reading its output closed the pipe (\`| head\` does this). Part of the work may be done, so check it before you run the command again, and run it without the pipe." >&2
    return 0
  fi
  local at; at=$(_five_stopped_at "$code") || at=""
  local msg="5dive${verb:+ $verb} exited $code without reporting a reason. This is a bug in the CLI, not a refusal: a command failed under \`set -euo pipefail\` and ended the run before any error path could print. The command did NOT run to completion and its effect is UNKNOWN — re-read the object (\`5dive task show\`, \`5dive agent list\`) before retrying.$at Preview a report with \`5dive bug\` (it sends nothing); send it only after your owner agrees."
  if (( JSON_MODE )); then
    jq -cn --argjson c "$code" --arg m "$msg" \
      '{ok:false, error:{code:$c, class:"generic", message:$m}}' 2>/dev/null || true
  fi
  echo "error: $msg" >&2
}

# fail <code> <message>
# Always exits. In JSON mode, prints envelope on stdout AND a plain line on
# stderr (for logs). In text mode, prints prose on stderr only. Exit status
# always equals <code> so callers can branch on that alone.
fail() {
  local code="$1"; shift
  local msg="$*"
  # DIVE-2121: an invalid flag is often one shell token containing a pasted
  # paragraph (for example --json="<text>"). Echoing that token verbatim can
  # make the paragraph's closing sentence look like an acknowledgement. Keep
  # enough of the token to identify the typo, but never replay the whole input.
  local unknown_flag_marker='unknown flag: '
  if [[ "$msg" == *"$unknown_flag_marker"* ]]; then
    local unknown_flag_lead="${msg%%"$unknown_flag_marker"*}"
    local unknown_flag_token="${msg#*"$unknown_flag_marker"}"
    if (( ${#unknown_flag_token} > 40 )); then
      msg="${unknown_flag_lead}${unknown_flag_marker}${unknown_flag_token:0:40}..."
    fi
  elif [[ "$msg" == *"unknown flag"* ]]; then
    # A few older parsers say "unknown flag '<token>'" or "unknown flag for
    # <verb>: <token>". They share the same payload risk even though they do
    # not use the prevailing colon form above.
    local unknown_flag_phrase='unknown flag'
    local unknown_flag_lead="${msg%%"$unknown_flag_phrase"*}"
    local unknown_flag_tail="${msg#*"$unknown_flag_phrase"}"
    if (( ${#unknown_flag_tail} > 40 )); then
      msg="${unknown_flag_lead}${unknown_flag_phrase}${unknown_flag_tail:0:40}..."
    fi
  fi
  if (( JSON_MODE )); then
    local class
    class=$(err_class_for "$code")
    jq -cn --argjson c "$code" --arg cl "$class" --arg m "$msg" \
      '{ok:false, error:{code:$c, class:$cl, message:$m}}'
  fi
  echo "error: $msg" >&2
  # DIVE-2323: E_GENERIC is the catch-all/internal bucket (never a usage or
  # validation mistake — see src/lib/error_codes.sh), so this is the one place
  # in the CLI that reliably sees "something we didn't expect broke". Point at
  # the bug-report verb there, with the actual verb/code filled in, rather than
  # leaving discovery to whoever happens to read .github/ISSUE_TEMPLATE.
  if [[ "$code" == "${E_GENERIC:-1}" ]]; then
    # DIVE-3136: the hint PREFILLS --what with the error text this function is
    # already printing one line above. The two empty issues on the public repo
    # (#526, #553) were filed by an agent following this very hint on a path
    # with nobody at a prompt — so the fix is not "remind the caller to
    # describe it", it is to hand them a command that already carries the one
    # fact only this moment knows. #553 would then have read "accepts at most 1
    # arg(s), received 2" instead of an unfilled template comment.
    #
    # THE SHELL-METACHARACTER STRIP, and why it is wider than it first looks.
    # Quotes and newlines are stripped, not escaped: the hint is wrapped in
    # single quotes for copy-paste, so a quote inside it would end the string
    # early and hand the reader a command that runs as something else.
    #
    # $ ` and \ are stripped for a STRONGER reason, and stripping only the
    # quotes (as this line first did — caught by quinn on DIVE-3136 review) was
    # a live command injection, not a cosmetic gap. The --what payload sits
    # inside DOUBLE quotes in the printed command, and double quotes do not
    # suppress substitution: a message carrying $(...) or `...` executes the
    # moment the reader pastes the line. And $msg is caller-influenced —
    # `fail "unknown flag: $1"` puts an attacker-chosen token straight into it,
    # so any verb reaching the E_GENERIC arm was a delivery vector.
    #
    # The whole job of this line is to hand a human a command to run. That is
    # exactly why it must never hand them someone else's: a reader who trusts
    # the tool enough to paste its suggestion is the one person with no defence
    # left. The full error text is already printed verbatim one line above, so
    # nothing is lost by making the COPYABLE copy inert.
    local hint_what="${msg//$'\n'/ }"
    hint_what="${hint_what//\'/}"     # would close the single-quoted wrapper
    hint_what="${hint_what//\"/}"     # would close the --what= double quotes
    hint_what="${hint_what//\$/}"     # $(...) and $VAR expand inside "..."
    hint_what="${hint_what//\`/}"     # `...` expands inside "..." too
    hint_what="${hint_what//\\/}"     # a trailing \ escapes the closing quote
    hint_what="${hint_what:0:160}"
    echo "hint: run '5dive bug --verb=\"${CURRENT_VERB:-unknown}\" --exit=$code --what=\"${hint_what}\"' to preview a diagnostic bug report (allowlisted fields plus the text you pass; nothing is sent). Send it with --file --owner-approved only after your owner says yes" >&2
  fi
  # DIVE-2598: this exit carries a reason, so the EXIT-trap backstop stays quiet
  # for it. Set AFTER the message is emitted, never before — the flag asserts "the
  # caller WAS told", and claiming it earlier would silence the backstop for a
  # death between the claim and the print.
  mark_reported
  exit "$code"
}

die()  { fail "$E_GENERIC" "$@"; }
# DIVE-7747: `|| true` on warn and step. Both are chatter to stderr, and under
# `set -e` a write to a closed stderr (EPIPE once SIGPIPE is ignored) returned 1
# and killed the caller between two writes that belong together: an account
# move left the registry on the new account and the env file on the old one.
# A progress line that could not be shown is never a reason to stop.
warn() { echo "warn: $*" >&2 || true; }

# defer_write_note <message> / _five_flush_write_notes — a warn that is composed at
# the point where its evidence exists and printed at the point where its claim is
# true. Deferred notes that are never flushed are simply never said.
#
# THE DEFECT THIS EXISTS FOR. `_task_guard_result_over_closed` composes the merged
# result and says "this row already carried a result and it was PRESERVED, not
# replaced — N bytes kept above your text" AT THE MOMENT IT COMPOSES IT, which is
# before every close guard that can still refuse: the merge-pending guard
# (DIVE-4520) and the done-before-pr-merged refusal (DIVE-1830) both fire after
# it. So on a refused close the operator read a sentence asserting a write, then a
# refusal, and the row's result was byte-identical to before. Measured twice on
# 2026-09-18 at 7597 and 9237 bytes, both unchanged; two makers believed their
# post-delivery notes were on the row.
#
# WHY DEFER RATHER THAN MOVE THE LINE. The byte count is only in hand where the
# guard composes the text — once any caller has written the row, the previous
# bytes are gone. So the sentence stays where its evidence is and only the CLAIM
# is postponed, to the write sites, which are the callers that know it came true.
#
# WHY NOT FLUSH FROM `ok()`, which was iteration 1 here and reads like the obvious
# single point: `ok` is a two-letter name that the test suite itself redefines as
# a PASS counter — `tests/task_result_loss_open_row_unit.sh` shadows it and then
# calls `cmd_task_done` in-process, so the product's `ok` never runs and the
# announcement vanished from the very harness that exists to pin it. A flush point
# a caller can shadow is not a flush point. The EXIT trap has the same shape of
# problem from the other side: it never fires for an in-process `cmd_*` call at
# all. The write sites fire in both worlds.
_FIVE_WRITE_NOTES=()

defer_write_note() { _FIVE_WRITE_NOTES+=("$1"); }
_five_flush_write_notes() {
  (( ${#_FIVE_WRITE_NOTES[@]} )) || return 0
  local _n
  for _n in "${_FIVE_WRITE_NOTES[@]}"; do warn "$_n"; done
  _FIVE_WRITE_NOTES=()
}

# step <message>
# Progress chatter (what the old script printed as `echo "==> ..."`). Always
# goes to stderr so JSON stdout stays parseable. In text mode the user still
# sees it interleaved at the terminal.
step() { echo "==> $*" >&2 || true; }

# ok <prose-line> [jq-expr] [jq-args...]
# Prose mode: `echo "OK — <prose-line>"` to stdout. Skipped if <prose-line> is
# empty.
# JSON mode:  emits `{ok:true, data: <jq-expr>}` on stdout. If <jq-expr> is
# omitted or empty, data defaults to `{}`. Any trailing args are forwarded to
# jq (typically --arg NAME VALUE) and can be referenced from the expr.
#
# Example:
#   ok "agent '$name' started" '{name:$n, action:"start"}' --arg n "$name"
ok() {
  local prose="${1:-}"; shift || true
  if (( JSON_MODE )); then
    local expr="${1:-}"
    [[ $# -gt 0 ]] && shift
    [[ -z "$expr" ]] && expr='{}'
    jq -cn "$@" "{ok:true, data: ($expr)}"
  else
    [[ -n "$prose" ]] && echo "OK — $prose"
  fi
  return 0
}

# receipt_not_done <warn|error> <prose-line> [jq-expr] [jq-args...]
# The receipt of a call that did NOT do what was asked (DIVE-11121): an
# unconfirmed `agent send` or `ask`. JSON mode is byte-identical to `ok` — the
# envelope and its data (sent:false, landed, reason …) are the machine contract
# and stay as they were. Prose mode prints "<level>: <prose>" to stdout, the same
# stream and line `ok` would have used, so `2>&1 | tail -1` and `$(…)` callers
# still get the summary — but it no longer starts with "OK —", which a reader who
# skims (or a pipe that drops the exit code) took for "delivered". Never exits:
# the caller decides the exit code.
receipt_not_done() {
  local level="${1:-warn}"; shift || true
  local prose="${1:-}"; shift || true
  if (( JSON_MODE )); then
    local expr="${1:-}"
    [[ $# -gt 0 ]] && shift
    [[ -z "$expr" ]] && expr='{}'
    jq -cn "$@" "{ok:true, data: ($expr)}"
  else
    [[ -n "$prose" ]] && echo "${level}: $prose"
  fi
  return 0
}

# -------- subverb `--help`, shared across surfaces (DIVE-569) --------
#
# `5dive <surface> <verb> --help` must answer with THAT verb's usage. It shipped
# for `task` alone in PR-1000 (src/task/dispatch.sh); `agent` and `account` still
# ran straight into their per-verb flag loops, every one of which ends in
# `-*) fail "$E_USAGE" "unknown flag: $1"`, so the question read as a typo.
#
# The generalisation, rather than a third copy: the intercept is parameterised on
# (a) the function that prints the surface's usage and (b) the dispatch function
# whose `case` labels ENUMERATE the surface's verbs. Both are read back at run
# time, so an alias answers with the usage of the verb it actually runs and a new
# verb costs nothing. The answer text still comes from one of exactly two places
# that already exist:
#
#   1. the surface usage block the verb is documented in, and
#   2. the `usage: 5dive <surface> <verb> …` literal the verb (or its dispatch
#      arm) prints when you get its arguments wrong.
#
# A verb documented in NEITHER is refused BY NAME rather than answered with an
# invented line — the failure mode this whole shape exists to remove.

# _verb_help_wanted <args…> — do these args ASK for help? `--` ends the flags
# (several subverbs honour it), and only the two exact spellings count: the
# `--help` inside `--ask="… --help …"` is a VALUE, not a question.
_verb_help_wanted() {
  local a
  for a in "$@"; do
    case "$a" in
      --)        return 1 ;;
      -h|--help) return 0 ;;
    esac
  done
  return 1
}

# _verb_arm <dispatch_fn> <verb> — "<canonical spelling> <function>", read out of
# <dispatch_fn>'s OWN case statement at run time. Reading it back rather than
# restating it here is what makes an alias (`list`, `view`, `fire`, `rm`) answer
# with the usage of the verb it actually runs, with no second alias list to rot —
# the same reason the pre-push rail extracts the title regex from the workflow
# instead of carrying a copy (DIVE-4208). The second field is empty when the
# arm's first statement is not a plain function call (a nested `case` guard, an
# `AUDIT_CMD=` assignment); callers must treat it as a hint, not a promise.
_verb_arm() {
  declare -f "$1" 2>/dev/null | awk -v v="$2" '
    function tok(line,   f) { split(line, f, "[[:space:]]+"); return (f[1] == "" ? f[2] : f[1]) }
    /^[[:space:]]+[^ (].*\)$/ {
      lab = $0; sub(/\)[[:space:]]*$/, "", lab); gsub(/[[:space:]]/, "", lab)
      n = split(lab, alt, "|")
      for (i = 1; i <= n; i++) if (alt[i] == v) {
        # The handler is the first `cmd_*` token anywhere in the arm, not the
        # first token of its first line: main.sh audits before it dispatches, so
        # half these arms open with `AUDIT_CMD="agent export"` and the one that
        # dispatches is `with_registry_lock cmd_agent_add "$@"` two lines down.
        # Falling back to the first token keeps the surfaces whose arms are
        # one-liners (`task`) resolving exactly as they did.
        first = ""; fn = ""
        while ((getline body) > 0) {
          if (first == "") first = tok(body)
          for (j = 1; j <= NF; j++) {}
          if (match(body, /(^|[[:space:]])cmd_[A-Za-z0-9_]+([[:space:]]|$)/)) {
            fn = substr(body, RSTART, RLENGTH); gsub(/[[:space:]]/, "", fn); break
          }
          if (body ~ /^[[:space:]]*;;[[:space:]]*$/) break
        }
        print alt[1] " " (fn == "" ? first : fn); exit
      }
    }'
}

# _verb_surface_help <usage_fn> <path> <lead> <verb> — the block <usage_fn>
# documents <verb> in, reprinted with a `usage:` header.
#
# <lead> is what sits between the two-space indent and the verb on an entry line,
# because the two surfaces spell their entries differently and neither is going
# to be rewritten for this: `_task_usage` lists bare verbs (`  ls|list …`, so
# lead=""), while the top-level `usage()` lists whole command lines
# (`  5dive agent info <name>`, so lead="5dive agent "). <path> is what the
# header prints — "5dive task", "5dive agent", "5dive account".
_verb_surface_help() {
  local usage_fn="$1" path="$2" lead="$3" verb="$4"
  "$usage_fn" 2>/dev/null | awk -v v="$verb" -v lead="$lead" -v path="$path" '
    BEGIN { n = length(lead) }
    substr($0, 1, 2) == "  " && substr($0, 3, 1) != " " {
      blk = 0
      rest = substr($0, 3)
      if (n == 0 || substr(rest, 1, n) == lead) {
        tok = substr(rest, n + 1); sub(/[[:space:]].*$/, "", tok)
        m = split(tok, alt, "|")
        for (i = 1; i <= m; i++) if (alt[i] == v) blk = 1
      }
      if (!blk) next
      if (seen++) { print; next }
      printf "usage: %s %s\n", path, substr($0, 3 + n)
      next
    }
    /^   / { if (blk) print; next }
    { blk = 0 }'
}

# lazy_need <fn>... — parse the module that defines each <fn> into THIS shell
# now. In the built bundle a lazy module loads on its first call (DIVE-4087),
# and a first call inside `$( )` loads it into the subshell, which drops it on
# return — so a loop of `x=$(fn …)` re-reads the module on every pass. Call this
# before such a loop. The split tree has no stubs, so it is a no-op there.
lazy_need() {
  declare -F _load_module >/dev/null 2>&1 || return 0
  local fn body
  for fn in "$@"; do
    body=$(declare -f "$fn" 2>/dev/null) || continue
    [[ "$body" == *_lazy_autoload* ]] || continue
    body="${body#*_lazy_autoload }"
    _load_module "${body%% *}"
  done
}

# _verb_own_usage <fn> <path> — the `usage: <path> …` literal <fn> prints itself
# when its arguments are wrong. The token after <path> must be whitespace or the
# end of the literal, so asking about `account list` cannot be answered with the
# surface-wide `usage: 5dive account list|show|usage|add|…` guard.
_verb_own_usage() {
  local fn="$1" path="$2" body line
  body=$(declare -f "$fn" 2>/dev/null) || return 1
  # In the BUILT BUNDLE a lazy module is unparsed text until something calls into
  # it (DIVE-4087), so `declare -f` here yields the one-line autoload STUB, which
  # carries no usage text at all. Load the module the stub names, then read it
  # again. The split tree has no stubs and never takes this branch — which is why
  # the harnesses grade this path through a BUILT BUNDLE and not through src/.
  if [[ "$body" == *_lazy_autoload* ]] && declare -F _load_module >/dev/null 2>&1; then
    local mod="${body#*_lazy_autoload }"; mod="${mod%% *}"
    _load_module "$mod" >/dev/null 2>&1 || return 1
    body=$(declare -f "$fn" 2>/dev/null) || return 1
  fi
  line=$(printf '%s\n' "$body" | awk -v p="usage: $path" '
    {
      s = $0
      while ((i = index(s, p)) > 0) {
        t = substr(s, i + length(p)); c = substr(t, 1, 1)
        if (c == "" || c == " " || c == "\t") { sub(/["\047].*$/, "", t); print p t; exit }
        s = substr(s, i + length(p))
      }
    }') || true
  [[ -n "$line" ]] || return 1
  # A few of these literals are printf formats carrying a `\n` and a paragraph of
  # prose after it; take the usage line and leave the escape unrendered.
  printf '%s\n' "${line%%\\n*}"
}

# _verb_subverb_help <path> <usage_fn> <dispatch_fn> <lead> <verb> — print that
# verb's usage.
#   0  printed it
#   1  not a verb at all (the dispatch case below has better words for that)
#   2  a verb this tree documents NOWHERE — say so rather than invent a line
_verb_subverb_help() {
  local path="$1" usage_fn="$2" dispatch_fn="$3" lead="$4" verb="$5"
  local arm primary fn out=""
  arm=$(_verb_arm "$dispatch_fn" "$verb") || true
  [[ -n "$arm" ]] || return 1
  primary="${arm%% *}"; fn="${arm#* }"
  out=$(_verb_surface_help "$usage_fn" "$path" "$lead" "$primary") || true
  # Then the handler's own literal, then the dispatch arm's — `agent rotation`
  # and friends guard their nested case in main.sh, not in a cmd_ function.
  [[ -n "$out" || -z "$fn" ]] || out=$(_verb_own_usage "$fn" "$path $primary") || true
  [[ -n "$out" ]] || out=$(_verb_own_usage "$dispatch_fn" "$path $primary") || true
  [[ -n "$out" ]] || return 2
  printf '%s\n' "$out"
}

# _verb_path_help <surface> <args…> — 0 when the args asked for help and the
# top-level usage block answered it (DIVE-9374). For surfaces whose leaves parse
# their own flags (host, usage), so `--help` would otherwise be an unknown flag
# or hit require_root before any argument is read. The leading non-flag words
# are the verb path (`host unit repoint`); the LONGEST prefix the top-level
# `usage()` documents answers, so a positional (`usage <agent> --help`) falls
# back to its parent verb and `5dive host --help` prints every `5dive host`
# entry. Returns 1 — dispatch as normal — when nothing in usage() matches.
_verb_path_help() {
  local surface="$1"; shift
  _verb_help_wanted "$@" || return 1
  local -a words=("$surface"); local a
  for a in "$@"; do
    case "$a" in -*) break ;; esac
    words+=("$a")
  done
  local k path out
  for (( k = ${#words[@]}; k >= 1; k-- )); do
    path="5dive"; (( k > 1 )) && path="5dive ${words[*]:0:k-1}"
    out=$(_verb_surface_help usage "$path" "$path " "${words[k-1]}") || true
    [[ -n "$out" ]] && { printf '%s\n' "$out"; return 0; }
  done
  return 1
}

# DIVE-9485: the verbs that answer `--help` on their own leaves, so main()'s
# generic arm (_verb_leaf_help) leaves them alone: agent, account and task through
# _verb_help_intercept (DIVE-569), hire and team in their own leaf parsers (each
# team leaf prints its own line), doctor and self-update before their root
# check, host/usage/route/pkg in main()'s DIVE-9374 branch, and push (the devteam
# plugin's cmd_push answers -h/--help in any position, before its task store).
# push is listed so its own intercept stays the ONLY answer: covered twice, the
# devteam harness's mutant (tests/devteam/verb_help_remainder_unit.sh M1, push's
# intercept cut out) could no longer go red. Every other verb gets the generic
# arm. tests/verb_help_every_verb_unit.sh walks the whole verb table, so a verb on
# this list that stops answering, or a new verb, is red there.
_VERB_HELP_SELF=' agent account task hire team doctor self-update self_update update host usage route pkg push '
# Verbs that ACT whatever argv says (scripts/install-contract.sh DENY says why):
# the generic arm answers them from the top-level usage() text only and never
# runs `5dive <verb> --help` to find their block.
_VERB_HELP_NO_RUN=' uninstall paperclip-seed fire '

# _verb_leaf_help <verb> <args…> — 0 when the args asked for help and it has been
# answered. The answer, first that has text:
#   1. the verb's own usage block: `5dive <verb> --help`, run in a subshell and
#      kept only when it exits 0 — the block the verb's author keeps, naming
#      every leaf and its flags (never run for a _VERB_HELP_NO_RUN verb);
#   2. the top-level usage() entry for this leaf (`5dive <verb> <sub>`), longest
#      documented prefix first;
#   3. the top-level usage() lines for the bare verb.
# Returns 1 when none has text, and the verb then runs as before. The leaf
# itself never runs: before this, `secret link --help` was an unknown flag,
# `tool ls --help` listed the tools and `wall <seat> --help` opened a terminal.
_verb_leaf_help() {
  local top="$1"; shift
  [[ $top != _* && $_VERB_HELP_SELF != *" $top "* && -z ${_VERB_LEAF_HELP_INNER:-} ]] || return 1
  _verb_help_wanted "$@" || return 1
  local -a words=("$top"); local a k path out
  # Some blocks go to stderr (secret's); a question asked for an answer gets it
  # on stdout. The guard stops the inner run from re-entering this arm.
  if [[ $_VERB_HELP_NO_RUN != *" $top "* ]] \
     && out=$(_VERB_LEAF_HELP_INNER=1 main "$top" --help 2>&1 </dev/null) && [[ -n "$out" ]]; then
    printf '%s\n' "$out"; return 0
  fi
  # usage() documents a verb under its first spelling: `objectives` is listed as
  # `5dive objective`. Read the spelling out of main()'s own arm (_verb_arm).
  local arm; arm=$(_verb_arm main "$top") || true
  [[ -n "${arm%% *}" ]] && words=("${arm%% *}")
  for a in "$@"; do
    case "$a" in -*) break ;; esac
    words+=("$a")
  done
  for (( k = ${#words[@]}; k >= 1; k-- )); do
    path="5dive"; (( k > 1 )) && path="5dive ${words[*]:0:k-1}"
    out=$(_verb_surface_help usage "$path" "$path " "${words[k-1]}") || true
    [[ -n "$out" ]] && { printf '%s\n' "$out"; return 0; }
  done
  return 1
}

# _verb_help_intercept <path> <usage_fn> <dispatch_fn> <lead> <verb> <args…> — 0
# when the args asked for help and it has been answered. Kept OUT of the
# dispatch function's body on purpose: _verb_arm reads that body back as text,
# and a second `case` inside it would look like arms.
_verb_help_intercept() {
  local path="$1" usage_fn="$2" dispatch_fn="$3" lead="$4" verb="$5"; shift 5
  _verb_help_wanted "$@" || return 1
  # `5dive <surface> --help --help` asks about the SURFACE, and every dispatch
  # case already carries an arm for that. Refusing it here as "a verb documented
  # nowhere" would be the invented answer this whole path exists to avoid.
  _verb_help_wanted "$verb" && return 1
  local rc=0
  _verb_subverb_help "$path" "$usage_fn" "$dispatch_fn" "$lead" "$verb" || rc=$?
  case $rc in
    0) return 0 ;;
    2) fail "$E_USAGE" "$path $verb: no usage text — the verb is documented neither in '$path --help' nor in its own arguments check" ;;
  esac
  return 1
}
