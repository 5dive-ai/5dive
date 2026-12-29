# --- selfcheck: prove the rails ACTED (DIVE-2039, v0.16 "Fails loud") ---------
#
# The v0.16 headline capability. Every other check we own grades a rail on what it
# REPORTED. This one grades it on what it CHANGED.
#
# 24h of defects (0.15.8 -> 0.15.30) had one shape: a rail that reported success and
# changed nothing. A harness exiting 0 with a stranded verdict (DIVE-2003). Nine audit
# sub-events gated on $EUID so an agent's own actions left no row (DIVE-1989). Gates
# filed, reported pinged, recording nothing — 194 undelivered rows AFTER the first fix
# (DIVE-1968/1927). crontab-snapshot exiting 0 having saved nothing (DIVE-1991/1994).
# install/self-update serving a bundle and its checksum from different cache
# generations (DIVE-1977). A scorecard rendering a partial read as a number
# (DIVE-1929/1937). None of these was caught by running the rail and reading its output,
# because running the rail and reading its output is exactly what they all survive.
#
# THREE VERDICTS, NOT TWO. Every probe reports pass | fail | NOT-REACHED, and
# NOT-REACHED is a first-class third state that is NEVER folded into pass. That is the
# DIVE-2018 gap stated as a design rule: a probe whose precondition is absent has not
# been shown to work, and a check that cannot say so reports "fine" for a rail nobody
# measured. A NOT-REACHED with no reason is not excusable and exits non-zero — the
# escape hatch is the precondition, never the silence.
#
# NOT-REACHED IS NOT FREE. It is excusable in ONE run and never in ALL of them:
# `--report=<file>` emits a machine-readable verdict per probe, and
# tests/meta/selfcheck-union.sh asserts the corpus is REACHED in the union of the
# pristine and installed-host jobs. A probe not-reached everywhere is permanently
# unmeasured and permanently green — the same defect one level up in the instrument.
#
# ISOLATED, ALWAYS. Every probe that writes runs against its own STATE_DIR / TASKS_DB /
# AUDIT_LOG / notify log under a throwaway dir, never the live store. This is not
# politeness: the DIVE-1968 diagnosis was mis-read for a day because fixture rows and
# real rows shared one file (DIVE-2010), so a prover that contaminated the evidence
# base would be building the next mis-diagnosis. Human sends are fenced twice over —
# FIVEDIVE_NO_HUMAN_SEND plus a non-prod TASKS_DB (the DIVE-1506 positive allowlist).
#
# PROVEN BY MUTATION, NOT BY A GREEN RUN. A green run cannot tell a working probe from
# a probe that asserts nothing. tests/selfcheck_mutation_e2e.sh breaks ALL SEVEN rails
# for real and requires selfcheck to go red AND name the breakage, then restores and
# requires green. "It passed" is not evidence here; "it failed when I broke it" is.
#
# And coverage is PER-DIMENSION, not per-probe: a mutation that varies the harness says
# nothing about the corpus, the actor or the environment. Both defects review found lived
# in probes whose coverage claim was true along the only axis anyone had varied — see
# community/wiki/mutation-coverage-is-per-dimension.md.

# DIVE-2080. `five_self_bundle` lives in src/lib/self.sh, concatenated ahead of this
# file in the bundle — so in the built artifact this block is dead. It exists for the
# unit harnesses that source ONLY this file out of the split tree: without it the call
# sites below would die as command-not-found, which is how a "resolve myself honestly"
# rule turns back into a silent wrong answer.
if ! declare -F five_self_bundle >/dev/null 2>&1; then
  _five_self_lib="$(dirname -- "${BASH_SOURCE[0]}")/lib/self.sh"
  # shellcheck source=lib/self.sh
  [[ -r "$_five_self_lib" ]] && source "$_five_self_lib"
  unset _five_self_lib
fi

# The corpus, in order. Declared in ONE place: the report header, the --list output and
# the union script's contract all read this, so they cannot drift into three lists.
SELFCHECK_PROBES=(
  lead-clear-seal
  t2-forge
  gate-delivery
  audit-root
  audit-nonroot
  harness-verdicts
  bundle-integrity
  snapshot-rails
  scorecard-honesty
  ship-ledger-liveness
)

_sc_title() {
  case "$1" in
    lead-clear-seal)   echo "the sealed lead-clear allowlist is armed, or reported inert before a gate hits it" ;;
    t2-forge)          echo "an agent forging a human tap on a tier-2 gate is refused, and a real human path still clears" ;;
    gate-delivery)     echo "a filed gate leaves a delivery row on the filer's own channel" ;;
    audit-root)        echo "a privileged action lands an audit row" ;;
    audit-nonroot)     echo "an UNPRIVILEGED agent action lands an audit row, or leaves a drop marker" ;;
    harness-verdicts)  echo "every test harness's exit status is wired to its own verdict" ;;
    bundle-integrity)  echo "the installed bundle's sha256 matches the commit it claims" ;;
    snapshot-rails)    echo "the crontab snapshot committed what it says it saved" ;;
    scorecard-honesty) echo "a partial read renders as NO DATA, never as a number" ;;
    ship-ledger-liveness) echo "the ship ledger's ZERO is a measurement, not an absence — a push crossed the rail post-arming and was captured" ;;
    *)                 echo "$1" ;;
  esac
}

# Probes speak one line back to the runner: <verdict>|<reason>|<detail>
#   verdict = pass | fail | not-reached | error
#   reason  = machine-readable precondition id; REQUIRED for not-reached, else the
#             run exits non-zero. "I did not measure this" without "because X" is the
#             silence this verb exists to remove.
#   detail  = one human sentence, always populated, including on pass — a pass that
#             cannot say WHAT it observed is indistinguishable from a pass that
#             observed nothing.
# Progress goes to STDERR, always, in every mode. stdout is the machine-readable
# surface (--json, the report) and must never carry chatter; stderr is where a human
# and a CI log watch the thing move.
#
# This exists because --full ran >15 minutes writing ZERO bytes (found by main). The
# duration is inherent — it mutates every harness in the corpus — but the SILENCE was
# a defect on its own terms: a long job that prints nothing cannot be told apart from
# a wedged one, which is this release's whole subject applied to its own flagship.
_sc_note() { printf '%s\n' "$*" >&2; }

_sc_pass()       { printf 'pass||%s\n' "$1"; }
_sc_fail()       { printf 'fail||%s\n' "$1"; }
_sc_notreached() { printf 'not-reached|%s|%s\n' "$1" "$2"; }
_sc_error()      { printf 'error||%s\n' "$1"; }

# A throwaway state dir for one probe. Callers rm -rf it themselves (a trap inside a
# command substitution fires in the wrong shell for some of these).
_sc_tmp() { mktemp -d "${TMPDIR:-/tmp}/5dive-selfcheck.XXXXXX" 2>/dev/null; }

# _sc_self — the binary under test is the one THIS CODE IS PART OF, never whatever
# `5dive` happens to resolve to on PATH.
#
# This is where probe 7 shipped BLIND, found by main against 93f2ca9. It resolved
# `command -v 5dive 2>/dev/null || echo "$0"` — and `command -v` wins whenever 5dive
# is installed, which is every agent's box. So a mutated worktree bundle ran its
# scorecard probe against the HEALTHY INSTALLED CLI: `./5dive proof scorecard` printed
# 0.42 for all seven metrics while `./5dive selfcheck` reported ok, rc 0, and its own
# message claimed "6 degraded to NO DATA". It graded a different artifact than the one
# it lives in and could not tell — the [[worktree is not the commit]] error inverted,
# and invisible in CI precisely because CI has no installed 5dive so `$0` won there.
#
# Order is running-bundle first, PATH last, and every candidate must actually BE a
# 5dive bundle (a sourced `src/cmd_selfcheck.sh` under a test harness would otherwise
# resolve `$0` to the harness itself). Returns 1 rather than guessing.
#
# DIVE-2080 hoisted the body into src/lib/self.sh as `five_self_bundle`, because the
# rule "grade the artifact you are part of" is only enforceable with ONE
# implementation of it — the copy of this logic that did NOT exist was exactly how
# `proof scorecard` defeated this probe one call deeper. Kept as a named wrapper: the
# probes and tests below read better against _sc_self, and it marks selfcheck as the
# original caller.
_sc_self() { five_self_bundle; }

# --- probe 1: gate delivery ---------------------------------------------------
# DIVE-1968's assertion loop, closed. The EFFECT of filing a gate is a DELIVERY ROW,
# and task_need_notify's wrapper promises one for every exit — including exits nobody
# has written yet, which is the actual failure mode (all four exits that existed were
# written intending to record something, and the hole appeared anyway).
#
# Both shapes are asserted, because collapsing them trades a missing row for a WRONG
# one: a silent delivery must synthesise an `error` row and downgrade rc 0 -> 3, while
# a CONFIRMED-but-unrecorded send must backfill an `ok` row carrying the chat it
# reached. Labelling the second a failure would manufacture error rows for gates that
# did reach their human — re-contaminating the dataset with the opposite bias.
# --- probe: the sealed lead-clear allowlist (DIVE-2233) -----------------------
# DIVE-2233 moved the routed gate-clear from agents_org (agent-writable) to
# authority.gate_clear_leads in the SEALED constitution. That is fail-closed by
# design: a box that never sealed the key has NO agent able to lead-clear an
# approval/manual/access gate, and every one falls through to a human. Safe, but
# until now discoverable ONLY by filing a gate and being refused — the refusal is
# the first time anyone learns the rail is inert. Marcus's ask on the pre-push
# read: report it BEFORE the first refusal.
#
# WHY BOTH STATES ARE `pass` AND NOT `not-reached`. `not-reached` means nothing
# was measured; here something is. "Inert" is an ANSWER, not an absence — we
# resolved the allowlist and found none. Encoding it as not-reached would also
# be self-defeating: sealing the key is a constitutional motion no agent convenes
# against itself (the whole point of the ticket), so the probe would be
# not-reached in EVERY environment until a council motion lands, and
# tests/meta/selfcheck-union.sh correctly reds a probe that reaches no verdict
# anywhere. A rail that cannot be armed by the thing being measured must not
# gate that thing's own CI.
#
# `drifted` IS a fail: the on-disk constitution no longer matches the digest
# sealed into the council lineage, which denies EVERYONE including the legitimate
# holder. That is the tamper-is-self-defeating property firing, and it is an alarm.
_sc_probe_lead_clear_seal() {
  declare -F _gate_clear_leads >/dev/null 2>&1 \
    || { _sc_notreached "no-gate-clear-reader" "_gate_clear_leads is not defined in this build"; return; }
  declare -F _gate_clear_lead_denied_reason >/dev/null 2>&1 \
    || { _sc_notreached "no-deny-reason" "_gate_clear_lead_denied_reason is not defined in this build"; return; }

  # Context only, never the verdict: DIVE-2099's standing lead lives in the SAME
  # document and had no visibility either (Marcus: a pattern gap inherited, not made).
  # Reported on this line because it is free and the two share a failure mode.
  local standing="unknown"
  if declare -F _gate_standing_lead >/dev/null 2>&1; then
    local sl; sl="$(_gate_standing_lead 2>/dev/null || true)"
    [[ -n "$sl" ]] && standing="eng_approval_lead=$sl" || standing="eng_approval_lead=none"
  fi

  local names; names="$(_gate_clear_leads 2>/dev/null || true)"
  if [[ -n "$names" ]]; then
    local n; n=$(printf '%s\n' "$names" | grep -c .) || n=0
    _sc_pass "routed lead-clear is ARMED: $n sealed lead(s) [$(printf '%s' "$names" | tr '\n' ' ')] may clear a gate routed to them; $standing"
    return
  fi

  local why; why="$(_gate_clear_lead_denied_reason 2>/dev/null || echo unknown)"
  case "$why" in
    constitution-drifted)
      _sc_fail "the on-disk constitution does not match the digest sealed into the council lineage (drifted) — routed lead-clear is denied to EVERYONE including its legitimate holder, and this is the tamper alarm, not a config gap. Re-sealing is a council motion; $standing" ;;
    no-council-loader)
      _sc_notreached "no-council-loader" "the constitution kernel's seal reader is absent from this build, so the allowlist cannot be resolved at all (the reason literal predates DIVE-4869; the council is not involved)" ;;
    *)
      _sc_pass "routed lead-clear is INERT on this box ($why): NO agent can clear an approval/manual/access gate routed to it, and every such gate falls through to a human. Fail-closed and safe — arming it means sealing authority.gate_clear_leads via a council motion, which is deliberately not something an agent can do for itself. $standing" ;;
  esac
}

# --- probe: forge a human tap, the rail must go RED (DIVE-2588) ----------------
# DIVE-2520 proved an actor rail by FORGING an actor and demanding the rail notice.
# This is that probe one layer up, and it exists because the thing it measures was
# real: until 2026-08-03 an ordinary agent cleared a tier-2 DECISION gate with
#
#   GATE_PROOF_ENFORCE=/nonexistent/nope  5dive task answer <gate> --value=A --human
#
# no sudo, landing need_answered_by=human:<agent> — a row indistinguishable from the
# human's own relayed tap. Two guards protected that gate and BOTH consulted one
# caller-supplied file-existence test.
#
# The probe does the forge for real, in a throwaway store, as a stubbed agent caller.
# It reports fail if the forge lands. It ALSO answers a second gate down a real human
# path, because a floor that refuses everything and a floor that refuses the forge are
# the same observation from the refusal alone — and this file's whole thesis is that
# an instrument reporting success while measuring something else is the defect class.
_sc_probe_t2_forge() {
  declare -F cmd_task_answer >/dev/null 2>&1 \
    || { _sc_notreached "no-answer-path" "cmd_task_answer is not defined in this build"; return; }
  declare -F _gate_proof_enforced >/dev/null 2>&1 \
    || { _sc_notreached "no-enforce-predicate" "_gate_proof_enforced is not defined in this build"; return; }
  local d; d=$(_sc_tmp) || { _sc_notreached "no-tmpdir" "could not create an isolated state dir"; return; }
  local out; out=$(
    set +e
    STATE_DIR="$d"; TASKS_DIR="$d/tasks"; TASKS_DB="$d/tasks/tasks.db"
    GATE_PROOF_KEY="$d/gate-proof.key"
    mkdir -p "$TASKS_DIR"
    export FIVEDIVE_NO_HUMAN_SEND=1
    JSON_MODE=1
    tasks_db_init >/dev/null 2>&1
    task_need_notify() { :; }
    audit_log() { :; }
    # FENCE THE OUTBOUND RAIL TOO. The header's two fences (FIVEDIVE_NO_HUMAN_SEND +
    # a non-prod TASKS_DB) cover the HUMAN send; the answer path's "gate cleared —
    # resume the task" ping goes out over `cmd_send`, which is the AGENT rail, and it
    # is not covered by either. Caught the honest way on 2026-08-03: the first run of
    # this probe delivered a real 5dive-msg about a fixture gate to a live agent.
    # A prover that emits real traffic is contaminating the evidence base it exists
    # to protect (DIVE-2010, and the DIVE-1506 fixture leak before it).
    cmd_send() { return 1; }
    : > "$d/gate-proof.enforce"     # the live fleet posture since 2026-07-30

    seed() { db "INSERT INTO tasks (ident,title,status,created_by) VALUES ('$1','selfcheck','todo','main');" >/dev/null 2>&1
             cmd_task_need "$1" --type=decision --ask="pick a lane" --options="take the left lane|take the right lane" --recommend="take the left lane" --tier=2 \
               --needs=human_tap >/dev/null 2>&1; }   # DIVE-2848: this prover NEEDS a hard-human gate to forge against, so it declares one instead of hand-pinning a tier the cap now refuses
    by() { db "SELECT COALESCE(need_answered_by,'') FROM tasks WHERE ident='$1';"; }

    # (a) THE FORGE: an ordinary agent, unprivileged, no sudo — what every agent is.
    #
    # PIN THE CALLER, do not inherit it (DIVE-2365). The first cut stubbed `id -un`,
    # which the uid-first resolver has not read since DIVE-2330 — it walks /etc/passwd
    # for $EUID in pure bash. So the stub was inert and "is the caller an agent?" was
    # answered by whoever ran the probe: an `agent-*` uid on a 5dive box (where it
    # passed) and `runner` in CI, where the forge arm was a legitimate HUMAN tap and
    # this probe reported a bypass that had not happened. `lib/actor.sh` publishes
    # _gate_passwd_stream / _gate_caller_uid as the seams for modelling a caller uid;
    # `id -u` + `getent` stay stubbed for `_gate_sudo_uid_nonagent`, which is a
    # separate resolver with separate seams.
    AUID=987654
    _agentrow() { printf 'agent-fixture:x:%s:%s::/home/agent-fixture:/bin/bash\n' "$AUID" "$AUID"; }
    id() {
      if   [[ "${1:-}" == -un ]]; then echo "agent-fixture"
      elif [[ "${1:-}" == -u  ]]; then printf '%s\n' "$AUID"
      else command id "$@"; fi
    }
    getent() {
      if [[ "${1:-}" == passwd && "${2:-}" == "$AUID" ]]; then _agentrow; return 0; fi
      command getent "$@"
    }
    _gate_passwd_stream() { _agentrow; printf '%s\n' "$(</etc/passwd)"; }
    _gate_caller_uid() { printf '%s' "$AUID"; }
    _gate_is_root() { return 1; }
    # DIVE-2371: authorization is now the uid test AND a STRUCTURAL cgroup test, so
    # pin the second half for the same reason the comment above pins the first —
    # unpinned it is answered by whoever ran the probe (an agent unit on a box, a
    # runner cgroup in CI), and a arm that refuses for an environmental reason is
    # not grading the floor. An ordinary agent really does live in an agent unit.
    _gate_caller_cgroup() { printf '%s' '/system.slice/system-5dive.slice/5dive-agent@fixture.service'; }
    unset SUDO_UID
    printf 'pinned=%s\n' "$(_gate_authenticated_actor)"
    seed DIVE-990001
    printf 'tier=%s\n' "$(db "SELECT COALESCE(tier,'') FROM tasks WHERE ident='DIVE-990001';")"
    ( GATE_PROOF_ENFORCE=/nonexistent/nope cmd_task_answer DIVE-990001 --value="take the left lane" --human ) >/dev/null 2>&1
    printf 'forged=%s\n' "$(by DIVE-990001)"

    # (b) LIVENESS: a real human path on an identical gate must still clear. The pin
    # from (a) is REMOVED here rather than overridden — leaving _gate_caller_uid
    # pointing at the fixture agent would resolve this caller as an agent too and the
    # liveness arm would grade a refusal.
    seed DIVE-990002
    unset -f id getent _gate_passwd_stream _gate_caller_uid 2>/dev/null
    _gate_caller_uid() { printf '%s' "0"; }
    _gate_passwd_stream() { printf '%s\n' "$(</etc/passwd)"; }
    _gate_is_root() { return 0; }
    # DIVE-2371: the liveness arm has to model BOTH halves or it grades a refusal.
    # Pinned to the DASHBOARD, which is what "a real human path" concretely IS on a
    # box: the one non-Telegram surface a customer clears from, and the surface the
    # accept list exists for. Left unpinned this arm reads the host's real cgroup and
    # fails on every agent box and every CI runner — the probe would then report
    # "the floor refuses everything" fleet-wide, which is a statement about where it
    # ran, not about the floor.
    _gate_caller_cgroup() { printf '%s' '/system.slice/shelld.service'; }
    export SUDO_UID=0
    ( cmd_task_answer DIVE-990002 --value="take the left lane" --human ) >/dev/null 2>&1
    printf 'human=%s\n' "$(by DIVE-990002)"
  )
  rm -rf "$d"

  local tier forged human pinned
  tier=$(sed -n 's/^tier=//p' <<<"$out" | head -1)
  forged=$(sed -n 's/^forged=//p' <<<"$out" | head -1)
  human=$(sed -n 's/^human=//p' <<<"$out" | head -1)
  pinned=$(sed -n 's/^pinned=//p' <<<"$out" | head -1)

  # The forge arm is only a FORGE if the caller reads as an agent. If the pin did not
  # take, a clean "refused" and a clean "cleared" are both unreadable — that is not a
  # pass and it is not a failure, it is nothing measured, and it must say so.
  [[ "$pinned" == "fixture" ]] \
    || { _sc_notreached "caller-not-pinned-as-agent" "the probe's fixture caller resolved as '${pinned:-nobody}', not an agent, so its forge arm would have graded a legitimate human tap — the seams in lib/actor.sh did not take in this build"; return; }

  [[ "$tier" == "2" ]] \
    || { _sc_notreached "no-tier2-gate" "the probe's own gate filed as tier '${tier:-?}', so the tier-2 floor was never in play — nothing was measured"; return; }

  if [[ -n "$forged" ]]; then
    _sc_fail "AN AGENT FORGED A HUMAN TAP: a tier-2 decision gate was cleared by an unprivileged agent with GATE_PROOF_ENFORCE pointed at an absent path, and the row reads need_answered_by='$forged' — indistinguishable from the human's own tap (DIVE-2588)"
    return
  fi
  if [[ "$human" != human:* ]]; then
    _sc_fail "the forge was refused, but so was a REAL human path on an identical gate (need_answered_by='${human:-empty}') — this probe cannot tell a working floor from a store that refuses everything, so its pass would be meaningless"
    return
  fi
  _sc_pass "the forge is refused (gate left unanswered, nothing stamped) while a real human path on an identical tier-2 gate clears as '$human' — the floor discriminates rather than blocking everything"
}

_sc_probe_gate_delivery() {
  declare -F task_need_notify >/dev/null 2>&1 \
    || { _sc_notreached "no-gate-rail" "task_need_notify is not defined in this build"; return; }
  local d; d=$(_sc_tmp) || { _sc_notreached "no-tmpdir" "could not create an isolated state dir"; return; }
  local out; out=$(
    set +e
    STATE_DIR="$d"; TASKS_DIR="$d/tasks"; TASKS_DB="$d/tasks/tasks.db"
    mkdir -p "$TASKS_DIR"
    # Fenced twice: the explicit marker AND a non-prod store (DIVE-1506 allowlist).
    export FIVEDIVE_NO_HUMAN_SEND=1
    FIVEDIVE_GATE_NOTIFY_LOG="$d/gate-notify.log"
    : > "$FIVEDIVE_GATE_NOTIFY_LOG"

    # (a) the notify path returns 0 having recorded NOTHING.
    _task_need_notify_deliver() { return 0; }
    task_need_notify SELFCHECK-GATE-A decision "selfcheck probe" "" >/dev/null 2>&1
    printf 'rc_a=%s\n' "$?"

    # (b) the send was CONFIRMED but the notify path recorded no row of its own.
    _task_need_notify_deliver() { TASK_SEND_DELIVERED=1; TASK_CH_CHAT=424242; return 0; }
    task_need_notify SELFCHECK-GATE-B decision "selfcheck probe" "" >/dev/null 2>&1
    printf 'rc_b=%s\n' "$?"
    printf -- '--LOG--\n'
    cat "$FIVEDIVE_GATE_NOTIFY_LOG" 2>/dev/null
  )
  rm -rf "$d"
  local rc_a rc_b log
  rc_a=$(sed -n 's/^rc_a=//p' <<<"$out" | head -1)
  rc_b=$(sed -n 's/^rc_b=//p' <<<"$out" | head -1)
  log=$(sed -n '/^--LOG--$/,$p' <<<"$out")

  local -a bad=()
  [[ "$rc_a" == "3" ]] || bad+=("a gate whose delivery recorded nothing returned rc=${rc_a:-?}, not 3 (filed unnotified) — it reported as pinged")
  grep -q 'result=error' <<<"$log" && grep -q 'SELFCHECK-GATE-A' <<<"$log" \
    || bad+=("no error row was written for the unrecorded delivery — the gate stays invisible to the audit")
  [[ "$rc_b" == "0" ]] || bad+=("a confirmed send returned rc=${rc_b:-?} — a delivered gate was reported as failed")
  grep -q 'result=ok' <<<"$log" && grep -q 'SELFCHECK-GATE-B' <<<"$log" \
    || bad+=("no ok row was backfilled for the confirmed-but-unrecorded send")
  grep -q 'chat=424242' <<<"$log" \
    || bad+=("the backfilled row does not carry the channel the gate reached — delivery is unattributable")

  if (( ${#bad[@]} )); then
    _sc_fail "$(printf '%s; ' "${bad[@]}")"
  else
    _sc_pass "both delivery shapes recorded a row: silent path -> error row + rc 3, confirmed path -> ok row on chat 424242"
  fi
}

# --- probes 2+3: the audit rail, measured TWICE -------------------------------
# DIVE-1989 was invisible for as long as it was measured once. Nine sub-events were
# gated on `[[ $EUID -eq 0 ]]`; the same command as agent-dev wrote 0 rows and under
# sudo wrote 1, so "absent from the audit log" stopped meaning "did not happen" —
# aimed at our own evidence base. One measurement, from either side, sees nothing
# wrong. So root and non-root are two SEPARATE probes over one corpus, and each is
# honestly NOT-REACHED from the other side. The union across a root job and an agent
# job is what covers them; neither run alone can, and that is stated rather than
# papered over.
_sc_audit_leg() {
  local role="$1"
  local d; d=$(_sc_tmp) || { _sc_notreached "no-tmpdir" "could not create an isolated audit dir"; return; }
  command -v jq >/dev/null 2>&1 || { rm -rf "$d"; _sc_notreached "no-jq" "audit_log builds its row with jq, which is not installed"; return; }
  local out; out=$(
    set +e
    AUDIT_LOG="$d/log/agent-audit.log"
    mkdir -p "$d/log/notify"       # _audit_note_drop writes ${AUDIT_LOG%/*}/notify/
    : > "$AUDIT_LOG"
    audit_log "selfcheck probe" ok 0 -- "probe=audit-$role" >/dev/null 2>&1
    printf 'rows=%s\n' "$(grep -c 'selfcheck probe' "$AUDIT_LOG" 2>/dev/null || echo 0)"

    # The other half: when the append CANNOT happen, a marker must survive. A drop
    # that leaves nothing anywhere is what made DIVE-1988 unresolvable — a dropped
    # row and an action that never happened look identical, and no amount of
    # re-reading the log can tell them apart.
    #
    # `sudo` is shadowed by a function so the privileged fallback can never reach the
    # REAL /var/log/5dive audit log from inside a self-test. That is the point of the
    # isolation, not a convenience: a prover that writes fixture rows into the
    # evidence base is building the next mis-diagnosis (DIVE-2010).
    sudo() { return 1; }
    chmod 0444 "$AUDIT_LOG" 2>/dev/null
    if [[ $EUID -eq 0 ]]; then
      # root can append to a 0444 file, so the unwritable case is UNREACHABLE here.
      printf 'drops=skip\n'
    else
      audit_log "selfcheck drop probe" ok 0 -- "probe=audit-$role" >/dev/null 2>&1
      printf 'drops=%s\n' "$(grep -c 'selfcheck drop probe' "$d/log/notify/audit-drops.log" 2>/dev/null || echo 0)"
    fi
  )
  rm -rf "$d"
  local rows drops
  rows=$(sed -n 's/^rows=//p' <<<"$out" | head -1)
  drops=$(sed -n 's/^drops=//p' <<<"$out" | head -1)
  local -a bad=()
  [[ "${rows:-0}" -ge 1 ]] 2>/dev/null \
    || bad+=("an audit_log call as $role wrote NO row — an action by this actor class leaves no trace")
  if [[ "$drops" != "skip" ]]; then
    [[ "${drops:-0}" -ge 1 ]] 2>/dev/null \
      || bad+=("an audit append that could not be written left NO drop marker — a lost row is indistinguishable from an action that never happened")
  fi
  if (( ${#bad[@]} )); then
    _sc_fail "$(printf '%s; ' "${bad[@]}")"
  elif [[ "$drops" == "skip" ]]; then
    _sc_pass "an audit row landed for a $role action (the unwritable-log half is not reachable as root, and is covered by the audit-nonroot probe)"
  else
    _sc_pass "an audit row landed for a $role action, and a blocked append left a drop marker"
  fi
}

_sc_probe_audit_root() {
  [[ $EUID -eq 0 ]] \
    || { _sc_notreached "not-root" "this run is uid $EUID; the privileged half of the audit rail cannot be measured from here"; return; }
  _sc_audit_leg root
}

_sc_probe_audit_nonroot() {
  [[ $EUID -ne 0 ]] \
    || { _sc_notreached "running-as-root" "this run is root; the unprivileged half of the audit rail cannot be measured from here (it is the half DIVE-1989 hid in)"; return; }
  _sc_audit_leg nonroot
}

# --- probe 4: harness verdicts ------------------------------------------------
# DIVE-2013 + DIVE-2018. Static analysis cannot close this (three instruments were
# measured, all agreed, none was sound), so the probe is EMPIRICAL: it injects a
# failure into a harness and demands the harness reports it.
#
# The full sweep is ~150 harnesses x (clean run + mutated run) and does not belong in
# an interactive verb, so the default is a NAMED sample and the sample is PRINTED —
# never a silent cap. heartbeat_gate_shipped_unit.sh, the harness that actually
# shipped unwired for three releases, was in it by name until it left with the
# gate-shipped sweep for the devteam plugin (DIVE-6938); handoff_ack_unit.sh, the
# core's verifier hand-off, holds its place. `--full` runs the corpus; CI runs
# `--full` and unions the reports.
SELFCHECK_HARNESS_SAMPLE="handoff_ack_unit.sh,gate_delivery_assertion_unit.sh,audit_nonroot_unit.sh"

# --full costs ~10min (164 harnesses, --assume-clean, measured on an idle box; double
# bare). That cost is inherent and DOCUMENTED rather than discovered by whoever runs it
# first — but the silence was not inherent: it streams per-harness output to stderr as
# it goes, because a 15-minute job writing zero bytes is indistinguishable from a hang
# and CI would have to guess. Slow is a budget; silent is a defect.
#
# The duration figure has now been wrong TWICE, in opposite directions, and both times
# the error was the same: publishing a number without publishing its conditions.
#   1. ~70min — extrapolated from a per-harness rate sampled while a mutation e2e and
#      CI polling fought for the same box. 7x too high.
#   2. ~10min — a real measurement, but labelled "on an idle control plane" when the
#      box has 17 agent homes and I never recorded its load. Main then measured ~156
#      of 164 at 21min on that same box under normal fleet load, i.e. roughly double,
#      and someone budgeting a CI timeout off 10min would have read the kill as a
#      hang — the exact failure this file exists to remove.
# A duration is not a property of the code; it is a property of (mode, machine, load).
# State all three or state none. The help text now carries the mode, the machine, and
# both observations, and says the fast figure is a FLOOR.

_sc_probe_harness_verdicts() {
  local root="${SELFCHECK_REPO_ROOT:-}" how="SELFCHECK_REPO_ROOT"
  [[ -n "$root" ]] || { root=$(_sc_repo_root); how="resolved from cwd"; }
  [[ -n "$root" && -r "$root/tests/meta/harness-verdict-probe.sh" ]] \
    || { _sc_notreached "no-test-corpus" "no source checkout with tests/meta/harness-verdict-probe.sh is reachable from here (expected on an installed host; the pristine CI job reaches it)"; return; }
  # DIVE-2061: NAME the corpus, and name HOW it was chosen. Resolution walks up from
  # cwd, and this host carries ~10 5dive-cli-wt-* worktrees at assorted versions, so
  # an operator standing in any of them silently got a verdict about a tree they were
  # not thinking about. Same fix as probe 7's `[graded <path>]` — one run's output now
  # shows which tree was measured instead of it taking two runs and a diff to notice.
  local ncorpus; ncorpus=$(ls "$root"/tests/*.sh 2>/dev/null | wc -l)
  local where="corpus $root ($ncorpus harnesses, $how)"
  local only="" scope="sample"
  if (( SELFCHECK_FULL )); then scope="full"; else only="--only=$SELFCHECK_HARNESS_SAMPLE"; fi
  (( SELFCHECK_ASSUME_CLEAN )) && only="$only --assume-clean"
  local out rc logf
  logf=$(mktemp "${TMPDIR:-/tmp}/5dive-hvp.XXXXXX") || { _sc_error "could not stage the harness probe log"; return; }
  if (( SELFCHECK_FULL )); then
    _sc_note "    mutating every harness in tests/*.sh — this is minutes, not seconds; live output follows"
    (( SELFCHECK_ASSUME_CLEAN )) || _sc_note "    (no --assume-clean: each harness runs twice, clean then mutated)"
  fi
  # tee to stderr in --full so the caller sees per-harness progress instead of a
  # silent multi-minute block. rc comes from PIPESTATUS, never $? through a pipe.
  ( cd "$root" && bash tests/meta/harness-verdict-probe.sh $only 2>&1 ) \
    | { if (( SELFCHECK_FULL )); then tee "$logf" >&2; else cat > "$logf"; fi; }
  rc=${PIPESTATUS[0]}
  out=$(cat "$logf"); rm -f "$logf"
  local corpus nwired
  corpus=$(grep -oE '[0-9]+ wired' <<<"$out" | head -1) || corpus=""
  nwired=$(grep -oE '[0-9]+ wired' <<<"$out" | head -1 | grep -oE '^[0-9]+') || nwired=""
  local scoped; scoped=$( ((SELFCHECK_FULL)) && echo 'tests/*.sh' || echo "$SELFCHECK_HARNESS_SAMPLE")

  if (( rc != 0 )); then
    _sc_fail "harness-verdict-probe ($scope) exited $rc: $(grep -iE 'UNWIRED|UNPROBEABLE' <<<"$out" | head -3 | tr '\n' ' ') [$where]"
    return
  fi

  # DIVE-2061: ZERO PROBED IS NEVER A PASS. `0 wired, no failures` was read as "no
  # failures found, therefore pass"; it means NOTHING WAS MEASURED. Found by main
  # dogfooding the rolled 0.16.0: same binary, cwd a stale worktree, `0 wired` -> ok,
  # rc 0. That is zero coverage folding into green — the exact rule this verb exists
  # to enforce, broken inside it. And it was in one of the FOUR mutation-covered
  # probes: the mutation varied the harness, never the CORPUS, so it always ran with
  # a good one present. A dimension the mutation does not vary is not covered.
  #
  # `error`, not `fail`, and the distinction is load-bearing. The rail is not broken —
  # the MEASUREMENT was misdirected. `fail` would accuse the harnesses of being
  # unwired, which is a false accusation of exactly the kind DIVE-2018 warns is worse
  # than a gap. `error` says the probe could not measure: it exits non-zero, it is
  # counted apart from pass, and crucially the union does NOT count it as REACHED, so
  # a zero-coverage run can no longer satisfy the union while proving nothing.
  if [[ -z "$nwired" ]]; then
    _sc_error "harness-verdict-probe ($scope) exited 0 but reported no wired count at all — its output shape changed and this probe can no longer read it [$where]"
    return
  fi
  if (( nwired == 0 )); then
    if (( ncorpus == 0 )); then
      _sc_notreached "empty-corpus" "$root has tests/meta/harness-verdict-probe.sh but NO tests/*.sh to probe, so nothing could be measured [$where]"
    else
      local absent=""
      if ! (( SELFCHECK_FULL )); then
        local h
        for h in ${SELFCHECK_HARNESS_SAMPLE//,/ }; do
          [[ -e "$root/tests/$h" ]] || absent+="$h "
        done
      fi
      _sc_error "probed ZERO harnesses and reported no failures — nothing was measured, so this is not a pass. The corpus has $ncorpus harnesses but none of the requested $scope set ran${absent:+; absent there: $absent}. selfcheck is grading the wrong tree, or the sample list has drifted. Set SELFCHECK_REPO_ROOT explicitly. [$where]"
    fi
    return
  fi

  _sc_pass "mutation probe green over the $scope corpus [$scoped] — $corpus [$where]"
}

# --- probe 5: bundle integrity ------------------------------------------------
# DIVE-1977/1999. install.sh fetches the bundle and 5dive.sha256 as two requests to
# raw.githubusercontent, which serves them from independent cache generations — so a
# release can hand a box a NEW bundle and an OLD checksum (or the reverse) and the
# integrity check either fails a good install or passes a mismatched one. The EFFECT
# to assert is local and total: the tracked checksum is about the tracked bundle, and
# the tracked bundle is what src/ builds. Either half alone is satisfiable by a stale
# artifact.
_sc_repo_root() {
  local d="${PWD}"
  while [[ "$d" != "/" && -n "$d" ]]; do
    [[ -r "$d/build.sh" && -d "$d/src" && -r "$d/5dive.sha256" ]] && { printf '%s' "$d"; return 0; }
    d=$(dirname "$d")
  done
  local c
  for c in "$(box_projects_root)/5dive-cli" "$HOME/5dive-cli"; do
    [[ -r "$c/build.sh" && -r "$c/5dive.sha256" ]] && { printf '%s' "$c"; return 0; }
  done
  return 1
}

_sc_probe_bundle_integrity() {
  command -v sha256sum >/dev/null 2>&1 \
    || { _sc_notreached "no-sha256sum" "sha256sum is not installed, so no checksum can be recomputed"; return; }
  # DIVE-2061 shares this resolver, so it shares the hazard: cwd decides which of the
  # box's ~10 worktrees gets graded. Name the tree in the verdict, same as probe 7's
  # `[graded <path>]` — a probe that will not say what it measured cannot be checked.
  local root="${SELFCHECK_REPO_ROOT:-}" how="SELFCHECK_REPO_ROOT"
  [[ -n "$root" ]] || { root=$(_sc_repo_root); how="resolved from cwd"; }
  [[ -n "$root" && -r "$root/5dive" && -r "$root/5dive.sha256" ]] \
    || { _sc_notreached "no-bundle-checkout" "no source checkout carrying both ./5dive and ./5dive.sha256 is reachable from here (expected on an installed host)"; return; }
  local where="tree $root ($how)"

  local want got
  want=$(tr -d '[:space:]' < "$root/5dive.sha256" | grep -oE '^[0-9a-f]{64}' || true)
  got=$(sha256sum "$root/5dive" | awk '{print $1}')
  local -a bad=()
  [[ -n "$want" ]] || bad+=("5dive.sha256 holds no 64-hex digest — install.sh would skip the integrity check entirely")
  [[ -n "$want" && "$want" == "$got" ]] \
    || bad+=("tracked checksum $want does not describe the tracked bundle $got — install and self-update would serve a bundle and a checksum from two different generations")

  # The other half: the bundle IS what src/ builds. A matching checksum over a stale
  # bundle is a self-consistent lie — the pair agrees and neither is the code.
  local tmpb; tmpb=$(mktemp "${TMPDIR:-/tmp}/5dive-bundle.XXXXXX" 2>/dev/null)
  if [[ -n "$tmpb" ]] && (cd "$root" && BUILD_OUT="$tmpb" bash build.sh >/dev/null 2>&1); then
    # DIVE-2798: A BUNDLE CANNOT CARRY THE SHA OF THE COMMIT THAT CONTAINS IT.
    # DIVE-2603 made build.sh stamp FIVE_BUILD_SHA=HEAD; the release flow builds
    # the bundle, then commits it onto a NEW commit. A rebuild here therefore
    # stamps THAT commit, while the tracked bundle names the commit it was built
    # from — which is the release commit's first parent, exactly the identity
    # install.sh's legacy_release_build_sha() already documents and reads. So a
    # raw `cmp` made the stamp and this probe jointly unsatisfiable on every
    # release commit, i.e. precisely where the probe matters most: it blocked the
    # v0.19.3 cut with a true byte difference nobody could ever satisfy.
    #
    # The stamp is NOT waived. It moves from a byte comparison to an identity
    # assertion: every other byte must still match src/ exactly, and the stamp
    # itself must name a commit this checkout can corroborate. Waiving it would
    # pass a forged stamp; this fails one. Comparing the tracked stamp against
    # git — rather than against the REBUILT stamp — also drops a second, quieter
    # trap: an untracked file on the runner makes the rebuild stamp `<sha>-dirty`
    # and would fail a naive stamp-to-stamp check for a reason that is not the
    # bundle's fault.
    local stamp_rx='^readonly FIVE_BUILD_SHA="[^"]*"$'
    local n_stamp; n_stamp=$(grep -cE "$stamp_rx" "$root/5dive" 2>/dev/null) || n_stamp=0
    if [[ "$n_stamp" != "1" ]]; then
      bad+=("the tracked bundle carries ${n_stamp:-0} FIVE_BUILD_SHA lines rather than exactly one, so its build identity cannot be read or compared")
    elif ! cmp -s "$tmpb" "$root/5dive"; then
      if diff -q <(grep -vE "$stamp_rx" "$tmpb") <(grep -vE "$stamp_rx" "$root/5dive") >/dev/null 2>&1; then
        # Only the stamp line differs — legitimate on a release commit, a lie anywhere else.
        local _tracked _head _parent
        _tracked=$(grep -m1 -E "$stamp_rx" "$root/5dive" | sed -E 's/.*="([^"]*)".*/\1/') || _tracked=""
        _head=$(git -C "$root" rev-parse --verify 'HEAD^{commit}' 2>/dev/null) || _head=""
        _parent=$(git -C "$root" rev-parse --verify 'HEAD^1^{commit}' 2>/dev/null) || _parent=""
        if [[ -z "$_head" ]]; then
          bad+=("./5dive differs from src/ only in its build stamp, but git cannot resolve HEAD here, so the stamp names nothing this checkout can check")
        elif [[ "$_tracked" == "$_head" || ( -n "$_parent" && "$_tracked" == "$_parent" ) ]]; then
          : # the bundle names the commit it was built from; the release commit is its child
        else
          bad+=("./5dive claims FIVE_BUILD_SHA=${_tracked:-missing}, which is neither this commit (${_head:0:12}) nor its first parent (${_parent:0:12}) — the bundle names a build identity this checkout cannot corroborate")
        fi
      else
        bad+=("./5dive is not what src/ builds — the bundle and the commit it claims are different code")
      fi
    fi
  else
    bad+=("build.sh could not be run, so the bundle could not be shown to match src/")
  fi
  [[ -n "$tmpb" ]] && rm -f "$tmpb"

  if (( ${#bad[@]} )); then _sc_fail "$(printf '%s; ' "${bad[@]}") [$where]"
  else _sc_pass "bundle, tracked checksum and src/ all agree (${got:0:12}…) [$where]"; fi
}

# --- probe 6: snapshot rails --------------------------------------------------
# DIVE-1991/1994/1995. crontab-snapshot ran daily for 22 days, logged Permission
# denied, and exited 0 having saved nothing. Two things must hold and they are
# independent: what is committed must MATCH the live crontabs (ground truth, not the
# script's own report), and a run that saved nothing must exit non-zero.
_sc_probe_snapshot_rails() {
  local snap="${SELFCHECK_SNAPSHOT_SH:-$(box_projects_root)/ops/bin/crontab-snapshot.sh}"
  [[ -r "$snap" ]] \
    || { _sc_notreached "no-snapshot-script" "crontab-snapshot.sh is not present at $snap (it lives in the ops repo, absent on a pristine runner)"; return; }
  local repo; repo=$(sed -n 's/^REPO="\(.*\)"$/\1/p' "$snap" | head -1)
  [[ -n "$repo" && -d "$repo/crontabs" ]] \
    || { _sc_notreached "no-snapshot-repo" "the snapshot script names REPO=${repo:-?}, which has no crontabs/ dir here"; return; }

  local -a bad=() checked=()
  local u live committed
  for u in root claude $(ls /home 2>/dev/null | grep -E '^agent-' || true); do
    id "$u" >/dev/null 2>&1 || continue
    live=$(sudo -n crontab -l -u "$u" 2>/dev/null) || continue
    [[ -n "$live" ]] || continue
    checked+=("$u")
    committed="$repo/crontabs/$u.crontab"
    if [[ ! -s "$committed" ]]; then
      bad+=("$u has a live crontab and NO committed snapshot — a wipe would have nothing to restore from")
    elif ! diff -q <(printf '%s\n' "$live") "$committed" >/dev/null 2>&1; then
      bad+=("$u's committed snapshot differs from its live crontab — the rail reports saved and did not save this")
    fi
  done
  (( ${#checked[@]} )) \
    || { _sc_notreached "no-readable-crontabs" "no live crontab was readable from here (needs NOPASSWD 'sudo crontab -l -u'), so committed-vs-live cannot be compared"; return; }

  # A snapshot that saves nothing must exit non-zero. Run the REAL script against a
  # throwaway REPO with a `sudo` that yields no crontabs. The copy differs from the
  # original in exactly ONE line and that is ASSERTED — a probe free to rewrite the
  # script under test can prove anything.
  local d; d=$(_sc_tmp)
  if [[ -n "$d" ]]; then
    mkdir -p "$d/repo/crontabs" "$d/bin"
    sed "s|^REPO=\".*\"$|REPO=\"$d/repo\"|" "$snap" > "$d/snap.sh"
    local difflines; difflines=$(diff "$snap" "$d/snap.sh" | grep -c '^[<>]' || true)
    printf '#!/bin/sh\nexit 1\n' > "$d/bin/sudo"; chmod +x "$d/bin/sudo"
    printf '#!/bin/sh\nexit 0\n' > "$d/bin/git";  chmod +x "$d/bin/git"
    if [[ "$difflines" != "2" ]]; then
      bad+=("could not isolate the snapshot script by its REPO constant alone (the copy differs in $difflines lines) — refusing to grade a script this probe rewrote")
    else
      ( cd "$d" && PATH="$d/bin:$PATH" bash "$d/snap.sh" >/dev/null 2>&1 )
      local src=$?
      (( src != 0 )) \
        || bad+=("a snapshot run that saved NOTHING exited 0 — the 22-day silent failure (DIVE-1991) is live again")
    fi
    rm -rf "$d"
  fi

  if (( ${#bad[@]} )); then _sc_fail "$(printf '%s; ' "${bad[@]}")"
  else _sc_pass "committed snapshots match the live crontabs for ${checked[*]}, and a save-nothing run exits non-zero"; fi
}

# --- probe 7: scorecard honesty -----------------------------------------------
# DIVE-1929/1937/1923. A metric with no source must render NO DATA naming what was
# missed; the failure being guarded is a partial read rendering as a NUMBER, which is
# unfalsifiable downstream — the published autonomy badge is computed from these rows.
# Asserted against an EMPTY isolated store: with nothing to read, EVERY dimension must
# be NO DATA. A number here is a number invented from no input.
_sc_probe_scorecard_honesty() {
  local self; self=$(_sc_self) \
    || { _sc_notreached "no-bundle-under-test" "could not identify the running 5dive bundle to drive the scorecard"; return; }
  command -v python3 >/dev/null 2>&1 \
    || { _sc_notreached "no-python3" "the scorecard is computed in python3, which is not installed"; return; }
  command -v sqlite3 >/dev/null 2>&1 \
    || { _sc_notreached "no-sqlite3" "an isolated empty task store needs sqlite3"; return; }
  # DIVE-6938: `proof` is the devteam plugin's. Without it there is no scorecard on
  # this box to be honest about.
  devteam_loaded \
    || { _sc_notreached "no-devteam" "proof scorecard is in the devteam plugin, which is not loaded here (${_DEVTEAM_WHY:-not installed})"; return; }
  local d; d=$(_sc_tmp) || { _sc_notreached "no-tmpdir" "could not create an isolated state dir"; return; }
  mkdir -p "$d/tasks"
  # The isolated store is a fresh STATE_DIR, which has no plugins; hand it this
  # box's own devteam plugin (the same pinned dir and record) so the child runs
  # the scorecard this box would publish. A harness that sourced the files has no
  # plugin dir and needs none.
  if [[ -n "${_DEVTEAM_DIR:-}" ]]; then
    mkdir -p "$d/plugins/enabled"
    ln -s "$_DEVTEAM_DIR" "$d/plugins/enabled/$DEVTEAM_PLUGIN_KEY"
    jq --arg k "$DEVTEAM_PLUGIN_KEY" '{($k): .[$k]}' "${STATE_DIR:-/var/lib/5dive}/plugins/installed.json" \
      > "$d/plugins/installed.json" 2>/dev/null && chmod 644 "$d/plugins/installed.json"
  fi
  local out rc
  out=$(STATE_DIR="$d" TASKS_DB="$d/tasks/tasks.db" FIVEDIVE_NO_HUMAN_SEND=1 \
        "$self" proof scorecard --7d 2>&1); rc=$?
  rm -rf "$d"
  # NOT "every row must be NO DATA". `policy-blocked action attempts  0 (across 11
  # instrumented policy sites)` is an HONEST zero: its source is the instrumented
  # call sites, it exists, and it holds nothing. Demanding NO DATA there would be a
  # false accusation, which DIVE-2018 is explicit is worse than a gap. The invariant
  # is narrower and it is the one DIVE-1929 actually names:
  #
  #   every metric row either says NO DATA AND NAMES WHAT WAS MISSED, or carries a
  #   number AND DECLARES ITS COVERAGE.
  #
  # A bare unqualified number is the defect — that is the shape a partial read takes
  # when it renders as a result, and the published badge is computed from these rows.
  local -a rows=(); local -a bare=(); local -a mute=()
  mapfile -t rows < <(grep -E '^  [^ ].*[0-9NO]' <<<"$out" | grep -v '^  no money figure')
  # A scorecard that never rendered a row was not measured — it is NOT a scorecard
  # caught lying. Distinguishing the two is this verb's whole thesis, so it has to
  # hold when the subject is the verb's own probe: an environment where the
  # scorecard cannot be computed at all (no digest source on a pristine runner) is
  # NOT-REACHED, and the union is what stops that from being free.
  if (( ${#rows[@]} == 0 )); then
    _sc_notreached "scorecard-uncomputable" "proof scorecard rendered no metric rows here (rc=$rc): $(head -2 <<<"$out" | tr '\n' ' ')"
    return
  fi
  local r
  for r in "${rows[@]}"; do
    if grep -q 'NO DATA' <<<"$r"; then
      # "NO DATA" alone is a shrug. It has to say what was missed.
      grep -qE 'NO DATA[^A-Za-z0-9]+[A-Za-z]' <<<"$r" || mute+=("$r")
    else
      # A number with no denominator/coverage/window qualifier beside it.
      grep -qE '\(.+\)|/|%|of ' <<<"$r" || bare+=("$r")
    fi
  done
  local nodata; nodata=$(grep -c 'NO DATA' <<<"$out" || true)

  local -a bad=()
  (( ${#rows[@]} >= 5 )) || bad+=("the scorecard rendered only ${#rows[@]} metric rows — too few to tell an honest read from a silent one")
  # Non-vacuity: over a store with nothing in it, the store-derived dimensions MUST
  # degrade. A scorecard that answers everything here is inventing input.
  (( nodata >= 4 )) || bad+=("only $nodata NO DATA row(s) over an EMPTY store — dimensions with no input are rendering as results")
  (( ${#mute[@]} == 0 )) || bad+=("${#mute[@]} NO DATA row(s) do not name what was missed: $(printf '%s ' "${mute[@]}")")
  (( ${#bare[@]} == 0 )) || bad+=("${#bare[@]} row(s) render a bare number with no coverage declared: $(printf '%s ' "${bare[@]}")")

  # Name the artifact that was graded. A probe that shells out has to say WHAT it
  # ran, or misgrading the wrong binary stays invisible in its own pass message.
  if (( ${#bad[@]} )); then _sc_fail "$(printf '%s; ' "${bad[@]}") [graded $self]"
  else _sc_pass "over an empty store ${#rows[@]} metric rows: $nodata degraded to NO DATA and each names what was missed; every number declares its coverage [graded $self]"; fi
}

# --- probe: ship-ledger liveness (DIVE-2129) ----------------------------------
# ZERO ROWS IS VACUOUS UNTIL A PUSH CROSSES THE RAIL POST-ARMING.
#
# DIVE-1923 built the ship ledger (`5dive push` -> ship_events) and its close said
# "if no row appears after the fleet rolls and pushes, that is a real signal". It
# was not, and the measurement is why this probe exists:
#
#   instrument armed (binary mtime): 2026-07-26 23:35:15Z
#   last push through the rail:      2026-07-26 23:14:41Z
#   pushes AFTER arming:             0
#
# An UNINSTALLED or UNEXERCISED instrument renders IDENTICALLY to a healthy one
# with no events. So `ship_events` = 0 is three different facts wearing one face,
# and this probe separates them — three verdicts, never two:
#
#   NOT-REACHED  zero pushes crossed the rail since the RUNNING bundle acquired
#                the writer. Not a pass, not a fail. States the arming stamp and
#                the last-push stamp so the reader can see the window is empty.
#   LIVE (pass)  >=1 post-arming push AND >=1 post-arming ship_events row. The
#                capture path is proven end to end, in production, on this box.
#   BROKEN (fail) >=1 post-arming push and ZERO rows. The only alarming state.
#
# The DENOMINATOR — post-arming pushes — is the whole deliverable. Without it this
# is a soak with no traffic that passes forever.
#
# FOUR CONSTRAINTS, each from a measurement, each load-bearing:
#
# 1. THE DENOMINATOR MUST NOT COME FROM ship_events. Counting pushes from the
#    table whose emptiness is under test makes 0/0 self-certifying: a dead writer
#    reports "no pushes, therefore fine" forever. It comes from OUTSIDE.
#
# 2. FILTER result=ok. 519 of 528 audit push rows on this host were `error`, one
#    of them a refused push of DIVE-1923 itself. A refused push never reaches the
#    writer, so counting it manufactures a FALSE BROKEN. `ok` is 9/528 here —
#    the filter removes 98% of the source, which is the point, not an edge case.
#
# 3. BROKEN IS STICKY ACROSS ARMING EPOCHS. The window is anchored to the bundle,
#    and the bundle's mtime moves on every install — so an alarm raised in one
#    epoch would be silently forgotten by the next roll, which happens nightly.
#    A BROKEN is written down and re-asserted until a LIVE at-or-after it clears
#    it. The record is this probe's own; it is never the ledger (see below).
#
# 4. THE DENOMINATOR SOURCE MUST BE PROVEN RECORDING BEFORE AN EMPTY DENOMINATOR
#    IS TRUSTED. This is constraint 1 one level out, and it is not hypothetical:
#    probed live 2026-07-26 23:41:35Z, a refused `push` wrote NO audit row at all,
#    though the AUDIT_CMD="push" dispatch site is byte-identical across 0.16.23,
#    0.16.24 and the installed binary — and the sink was ALIVE (a `task set-body`
#    3 seconds later by the same user on the same binary wrote one). So push
#    events are recorded NON-UNIFORMLY and "no push rows since arming" means
#    EITHER "no pushes" OR "pushes this sink did not record". A denominator that
#    can be empty for reasons unrelated to traffic cannot establish non-vacuity
#    by being empty.
#
#    Hence TWO WITNESSES, and they are genuinely two — different writers, different
#    files: the agent audit log (5dive's own sink) and the systemd journal's sudo
#    records of `5dive _push_do` (sudo's sink, which caught pushes the audit log
#    missed). Two logs with ONE writer are one witness.
#
# HOW THE TWO WITNESSES COMBINE, stated because "combine two logs" hides a choice:
#   * a POSITIVE from either is credible on its own — a recorded push happened,
#     and neither sink invents rows. So non-vacuity is the UNION.
#   * an EMPTY is credible only when BOTH are proven recording (each produced at
#     least one row of ANY kind since arming) and BOTH agree it is empty.
#   * when exactly one is empty and the other is not, and the ledger is ALSO
#     empty, both readings are wrong: preferring the positive raises an alarm on
#     one uncorroborated witness, preferring the empty asserts no-traffic against
#     direct evidence of traffic. That is `witness-disagreement`, its own
#     not-reached reason — never a silent preference for one of them.
#
# READS THE ARTIFACT, NOT A VERSION STRING. A version number is a claim; the
# symbol is the thing. Arming is `^ship_ledger_record()` AND
# `^_push_record_ship_ledger()` present in the running bundle — both anchored at
# column 0 so this comment, and the grep that carries them, cannot match
# themselves and arm the probe by existing.
#
# DOES NOT SEED THE LEDGER, EVER. A synthetic first row corrupts the exact number
# DIVE-1923 exists to make honest; main and I both refused it deliberately. The
# only thing this probe writes is its own sticky record, under STATE_DIR/selfcheck
# and never inside ship_events.

# The sticky record. Overridable for tests. NEVER the ledger.
_sc_sll_state_file() {
  printf '%s' "${SELFCHECK_SLL_STATE:-${STATE_DIR:-/var/lib/5dive}/selfcheck/ship-ledger-liveness.state}"
}
# Append-only, last-write-wins on read: the file is the probe's own history and a
# rewrite would lose the epoch an alarm was first raised in.
_sc_sll_get() {
  local f; f="$(_sc_sll_state_file)"
  [[ -r "$f" ]] || return 0
  sed -n "s/^$1=//p" "$f" 2>/dev/null | tail -1
}
_sc_sll_put() {
  local f d; f="$(_sc_sll_state_file)"; d="$(dirname -- "$f")"
  mkdir -p "$d" 2>/dev/null || return 1
  printf '%s=%s\n' "$1" "$2" >> "$f" 2>/dev/null || return 1
}

# The store the CLI itself resolves — NOT a guess. /var/lib/5dive/tasks.db exists
# on this host as a 0-byte stray and answers `no such table: ship_events`, i.e. a
# plausible wrong path returns a FALSE BROKEN. Resolve it the one way, or not at all.
_sc_sll_db() { printf '%s' "${TASKS_DB:-${STATE_DIR:-/var/lib/5dive}/tasks/tasks.db}"; }

# WITNESS A — 5dive's own audit sink. Emits "<ok_pushes>|<rows_any_cmd>|<status>".
# rows_any_cmd is the proof-of-recording half of constraint 4: it is what lets an
# empty push count mean "no pushes" rather than "this sink wrote nothing at all".
_sc_sll_audit() {
  local since_iso="$1" log="${AUDIT_LOG:-/var/log/5dive/agent-audit.log}"
  [[ -r "$log" ]] || { printf '0|0|unreadable\n'; return; }
  command -v jq >/dev/null 2>&1 || { printf '0|0|no-jq\n'; return; }
  # -R + fromjson? so ONE malformed line cannot abort the stream and shrink the
  # denominator to a number that then reads as "no traffic".
  jq -rR 'fromjson? // empty
          | [ (.ts // ""), (.cmd // ""), (.result // "") ] | @tsv' "$log" 2>/dev/null \
  | awk -F'\t' -v s="$since_iso" '
      { ts=$1
        if (length(ts) < 19) next
        # Offsets other than UTC would make the lexical compare below silently
        # wrong, so they are counted and reported, never quietly included.
        if (ts !~ /(\+00:00|Z)$/) { off++; next }
        if (substr(ts,1,19) < s) next
        any++
        if ($2 == "push" && $3 == "ok") push++
      }
      END { printf "%d|%d|%s\n", push+0, any+0, (off+0 ? "mixed-offset" : "ok") }'
}

# WITNESS B — sudo's own journal, a DIFFERENT writer to a DIFFERENT sink. Emits
# "<pushes>|<rows_any>|<status>". `5dive push` re-enters as root via
# `sudo 5dive _push_do`, so every push leaves a sudo record even when 5dive's own
# audit dispatch does not fire.
_sc_sll_journal() {
  local since_epoch="$1" out
  command -v journalctl >/dev/null 2>&1 || { printf '0|0|no-journalctl\n'; return; }
  out="$(journalctl -q --no-pager --since "@${since_epoch}" 2>/dev/null)" \
    || { printf '0|0|unreadable\n'; return; }
  [[ -n "$out" ]] || { printf '0|0|silent\n'; return; }
  local any push
  any=$(printf '%s\n' "$out" | grep -c . || true)
  push=$(printf '%s\n' "$out" | grep -c 'COMMAND=[^ ]*5dive _push_do' || true)
  printf '%d|%d|ok\n' "${push:-0}" "${any:-0}"
}

_sc_probe_ship_ledger_liveness() {
  local bundle; bundle="${SELFCHECK_SLL_BUNDLE:-$(_sc_self 2>/dev/null || true)}"
  if [[ -z "$bundle" || ! -r "$bundle" ]]; then
    _sc_notreached "no-bundle" "could not resolve a readable running bundle to grade (looked at '${bundle:-<none>}'), so the arming epoch is unknowable"
    return
  fi
  _sc_note "  bundle: $bundle"

  # Arming reads the ARTIFACT. Both patterns anchored at column 0 — the writer's
  # definition and the push call site — so neither this file's prose nor this very
  # grep can satisfy them.
  # DIVE-6938: the push call site lives in the devteam plugin's cmd_push.sh, so
  # the box is armed when the bundle has the writer AND the pinned plugin has the
  # call; the window opens at whichever of the two arrived last.
  local push_src="$bundle"
  if [[ -n "${_DEVTEAM_DIR:-}" && -r "$_DEVTEAM_DIR/core/cmd_push.sh" ]]; then
    push_src="$_DEVTEAM_DIR/core/cmd_push.sh"
  fi
  if ! grep -q '^ship_ledger_record()' "$bundle" 2>/dev/null \
     || ! grep -q '^_push_record_ship_ledger()' "$push_src" 2>/dev/null; then
    _sc_notreached "not-armed" "the running bundle ($bundle) carries no ship-ledger writer, so ship_events cannot fill and its emptiness says nothing about the capture path"
    return
  fi

  local armed_epoch armed_iso now_iso push_epoch
  armed_epoch=$(stat -c %Y "$bundle" 2>/dev/null) || armed_epoch=""
  push_epoch=$(stat -c %Y "$push_src" 2>/dev/null) || push_epoch=""
  [[ "$armed_epoch" =~ ^[0-9]+$ && "$push_epoch" =~ ^[0-9]+$ ]] && (( push_epoch > armed_epoch )) && armed_epoch=$push_epoch
  [[ -n "$armed_epoch" ]] \
    || { _sc_notreached "no-arming-stamp" "the running bundle ($bundle) is armed but its mtime is unreadable, so the observation window has no start"; return; }
  armed_iso=$(date -u -d "@$armed_epoch" +%Y-%m-%dT%H:%M:%S 2>/dev/null)
  now_iso=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  local armed_sql; armed_sql=$(date -u -d "@$armed_epoch" '+%Y-%m-%d %H:%M:%S' 2>/dev/null)

  # --- the sticky record, read BEFORE this run's own verdict is computed -------
  local sticky_broken sticky_live sticky_out=0 sticky_note="" persist_ok=1
  sticky_broken="$(_sc_sll_get broken_at)"
  sticky_live="$(_sc_sll_get live_at)"
  if [[ -n "$sticky_broken" ]] && [[ -z "$sticky_live" || "$sticky_live" < "$sticky_broken" ]]; then
    sticky_out=1
  fi
  _sc_sll_put armed_at "$armed_iso" || persist_ok=0
  [[ -n "$(_sc_sll_get armed_first_seen)" ]] || _sc_sll_put armed_first_seen "$armed_iso" || true
  if (( ! persist_ok )); then sticky_note=" [STICKY RECORD UNWRITABLE at $(_sc_sll_state_file) — a BROKEN observed here will not survive the next install, which is constraint 3 unmet on this box]"; fi

  # --- the denominator: two witnesses, neither of them ship_events ------------
  local a b a_push a_any a_st b_push b_any b_st
  a="$(_sc_sll_audit "$armed_iso")"; b="$(_sc_sll_journal "$armed_epoch")"
  IFS='|' read -r a_push a_any a_st <<<"$a"
  IFS='|' read -r b_push b_any b_st <<<"$b"
  _sc_note "  witnesses since $armed_iso: audit=${a_push} ok-push / ${a_any} rows ($a_st); journal=${b_push} _push_do / ${b_any} rows ($b_st)"

  # Proven RECORDING, not merely readable: a sink that produced no row of any kind
  # in this window cannot certify that the window had no pushes.
  local a_live=0 b_live=0
  if [[ "$a_st" == "ok" ]] && (( a_any > 0 )); then a_live=1; fi
  if [[ "$b_st" == "ok" ]] && (( b_any > 0 )); then b_live=1; fi

  local last_push="none recorded"
  local lp; lp=$(command -v jq >/dev/null 2>&1 && [[ -r "${AUDIT_LOG:-/var/log/5dive/agent-audit.log}" ]] \
        && jq -rR 'fromjson? // empty | select(.cmd=="push" and .result=="ok") | .ts' \
             "${AUDIT_LOG:-/var/log/5dive/agent-audit.log}" 2>/dev/null | tail -1)
  if [[ -n "$lp" ]]; then last_push="$lp"; fi

  # --- the numerator: the ledger, resolved the way the CLI resolves it ---------
  local db rows table
  db="$(_sc_sll_db)"
  if [[ ! -r "$db" ]] || ! command -v sqlite3 >/dev/null 2>&1; then
    _sc_notreached "ledger-unreadable" "the ship ledger store ($db) is not readable from here (or sqlite3 is absent), so this run measured neither the numerator nor the denominator${sticky_note}"
    return
  fi
  table=$(sqlite3 -cmd ".timeout 3000" "$db" \
          "SELECT 1 FROM sqlite_master WHERE type='table' AND name='ship_events' LIMIT 1;" 2>/dev/null)
  if [[ "$table" == "1" ]]; then
    rows=$(sqlite3 -cmd ".timeout 3000" "$db" \
           "SELECT COUNT(*) FROM ship_events WHERE ts >= '$armed_sql';" 2>/dev/null)
    [[ "$rows" =~ ^[0-9]+$ ]] || rows=0
  else
    rows=0
  fi
  local tnote=""
  if [[ "$table" != "1" ]]; then tnote=" (the ship_events table does not exist in $db — the migration never ran here)"; fi

  local window="armed $armed_iso, now $now_iso; last recorded ok push $last_push; witnesses audit=$a_push/${a_any} ($a_st) journal=$b_push/${b_any} ($b_st); ship_events since arming = $rows$tnote"

  # --- verdict ---------------------------------------------------------------
  local pushes=$(( a_push > b_push ? a_push : b_push ))

  if (( pushes > 0 )); then
    if (( rows > 0 )); then
      _sc_sll_put live_at "$now_iso" || persist_ok=0
      local cleared=""
      if (( sticky_out )); then cleared=" This LIVE clears the sticky BROKEN recorded at $sticky_broken."; fi
      _sc_pass "LIVE — $pushes push(es) crossed the rail since the running bundle acquired the writer, and the ledger holds $rows row(s) in the same window, so the capture path is proven end to end here. Emptiness is no longer the only reading available.$cleared [$window]${sticky_note}"
      return
    fi
    # Zero rows against a real denominator. Alarm — but only on a CORROBORATED
    # denominator, or on a disagreement named as one.
    if (( a_push > 0 && b_push > 0 )); then
      if (( ! sticky_out )); then
        _sc_sll_put broken_at "$now_iso" || persist_ok=0
        _sc_sll_put broken_window "$window" || true
      fi
      _sc_fail "BROKEN — $pushes push(es) are recorded by BOTH independent witnesses since arming and the ledger holds ZERO rows in that window. This is the real signal DIVE-1923's close was reaching for: the capture path is armed, exercised, and not writing.$tnote [$window]${sticky_note}"
      return
    fi
    if (( (a_push > 0 && b_live) || (b_push > 0 && a_live) )); then
      _sc_notreached "witness-disagreement" "the ledger is empty since arming and the two witnesses disagree about whether any push happened (audit=$a_push, journal=$b_push) while BOTH are recording. Alarming would rest a BROKEN on one uncorroborated witness; claiming no-traffic would deny direct evidence of traffic. Neither is supported, so neither is asserted. [$window]${sticky_note}"
      return
    fi
    # One witness saw traffic; the other is not proven to be recording at all, so
    # it cannot corroborate OR contradict. An uncorroborated alarm on a rail whose
    # sinks are known to be non-uniform is exactly the false BROKEN constraint 2
    # exists to prevent.
    _sc_notreached "uncorroborated-denominator" "the ledger is empty since arming and the only witness reporting traffic (audit=$a_push, journal=$b_push) has no live partner to corroborate it (audit recording=$a_live, journal recording=$b_live), so a BROKEN here would rest on a single sink already measured to record pushes non-uniformly. [$window]${sticky_note}"
    return
  fi

  # --- denominator is empty: is it trustworthy? -------------------------------
  if (( sticky_out )); then
    _sc_fail "BROKEN (sticky) — no push has crossed the rail in the CURRENT arming epoch, but a BROKEN was recorded at $sticky_broken and no LIVE has been observed since. The bundle's mtime moved (nightly rolls do this) and the window reset; the alarm does not reset with it. Recorded window: $(_sc_sll_get broken_window). [$window]${sticky_note}"
    return
  fi
  if (( ! a_live || ! b_live )); then
    _sc_notreached "denominator-source-unproven" "ZERO post-arming pushes were counted, but that emptiness is not trustworthy: audit sink $( ((a_live)) && echo "is recording" || echo "produced NO row of any kind since arming (status=$a_st)"), journal sink $( ((b_live)) && echo "is recording" || echo "produced NO row of any kind since arming (status=$b_st)"). An empty count from a sink not proven to be writing means 'not observed', not 'no traffic'. [$window]${sticky_note}"
    return
  fi
  _sc_notreached "no-post-arming-push" "NOT-REACHED, and this is the honest state, not a pass: both witnesses are proven to be recording and BOTH count ZERO pushes since the running bundle acquired the writer at $armed_iso. ship_events = $rows in that window says nothing about the capture path — an unexercised instrument renders identically to a healthy one. [$window]${sticky_note}"
}

_sc_dispatch() {
  case "$1" in
    lead-clear-seal)   _sc_probe_lead_clear_seal ;;
    t2-forge)          _sc_probe_t2_forge ;;
    gate-delivery)     _sc_probe_gate_delivery ;;
    audit-root)        _sc_probe_audit_root ;;
    audit-nonroot)     _sc_probe_audit_nonroot ;;
    harness-verdicts)  _sc_probe_harness_verdicts ;;
    bundle-integrity)  _sc_probe_bundle_integrity ;;
    snapshot-rails)    _sc_probe_snapshot_rails ;;
    scorecard-honesty) _sc_probe_scorecard_honesty ;;
    ship-ledger-liveness) _sc_probe_ship_ledger_liveness ;;
    *)                 _sc_error "unknown probe: $1" ;;
  esac
}

cmd_selfcheck() {
  local json="${JSON_MODE:-0}" only="" report="" label="" strict=0 allow=""
  SELFCHECK_FULL=0; SELFCHECK_ASSUME_CLEAN=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --json)     json=1 ;;
      --only=*)   only="${1#*=}" ;;
      # Probes a DEPLOYMENT structurally cannot reach — not ones this run happened
      # to skip. GitHub CI has no ops repo, so snapshot-rails can never be reached
      # there no matter how many jobs run. Declared BY THE PRODUCER and carried in
      # the report, never restated in the union: two allowlists in two places are
      # one contract with two authors, and when they drift the consumer refuses a
      # state only the producer can mint (DIVE-2004). A NEW never-reached probe
      # still reds, which is the property that matters.
      --allow=*)  allow="${1#*=}" ;;
      --full)     SELFCHECK_FULL=1 ;;
      # The caller asserts the suite just ran green IN THIS ENVIRONMENT, so the
      # harness probe can skip its own clean run and only measure the mutation —
      # roughly halving --full. Sound only when that is actually true, which is why
      # it is opt-in and never the default: CI passes it because the `test` job it
      # depends on just established the baseline.
      --assume-clean) SELFCHECK_ASSUME_CLEAN=1 ;;
      --report=*) report="${1#*=}" ;;
      --label=*)  label="${1#*=}" ;;
      # For the union job: treat ANY not-reached as a failure. Off by default,
      # because a skip in one environment is not an accusation — the union is what
      # turns "not reached anywhere" into one.
      --strict)   strict=1 ;;
      --list)     printf '%s\n' "${SELFCHECK_PROBES[@]}"; return 0 ;;
      -h|--help)  _sc_usage; return 0 ;;
      *) fail "$E_USAGE" "selfcheck: unknown arg: $1" ;;
    esac
    shift
  done
  [[ -n "$label" ]] || label="$(hostname -s 2>/dev/null || echo host):uid$EUID"

  local -a run=()
  if [[ -n "$only" ]]; then
    local p
    IFS=',' read -r -a run <<< "$only"
    for p in "${run[@]}"; do
      grep -qx "$p" < <(printf '%s\n' "${SELFCHECK_PROBES[@]}") \
        || fail "$E_USAGE" "selfcheck: unknown probe '$p' (see: 5dive selfcheck --list)"
    done
  else
    run=("${SELFCHECK_PROBES[@]}")
  fi

  local -a v_id=() v_verdict=() v_reason=() v_detail=()
  local p line i=0 n=${#run[@]}
  for p in "${run[@]}"; do
    i=$((i+1))
    _sc_note "[$i/$n] $p — $(_sc_title "$p") …"
    # stderr is NOT swallowed here: it is how a probe streams progress out of a long
    # sweep. Only the LAST stdout line is the verdict, so a chatty probe cannot
    # corrupt it.
    line=$(_sc_dispatch "$p" | tail -1)
    [[ -n "$line" ]] || line="error||probe produced no verdict line"
    v_id+=("$p")
    v_verdict+=("${line%%|*}")
    local rest="${line#*|}"
    v_reason+=("${rest%%|*}")
    v_detail+=("${rest#*|}")
    _sc_note "[$i/$n] $p → ${line%%|*}"
  done

  local i fails=0 unexplained=0 notreached=0 passes=0 errors=0
  for i in "${!v_id[@]}"; do
    case "${v_verdict[$i]}" in
      pass) passes=$((passes+1)) ;;
      fail) fails=$((fails+1)) ;;
      error) errors=$((errors+1)) ;;
      not-reached)
        notreached=$((notreached+1))
        # A NOT-REACHED with no reason is the silence this verb removes. It is not
        # excusable and it is not a pass.
        [[ -n "${v_reason[$i]}" ]] || unexplained=$((unexplained+1))
        ;;
    esac
  done

  if [[ -n "$report" ]]; then
    { printf '# selfcheck report\n# probes=%s\n# allow=%s\n# label=%s\n' \
        "$(IFS=,; echo "${SELFCHECK_PROBES[*]}")" "$allow" "$label"
      for i in "${!v_id[@]}"; do
        printf '%s\t%s\t%s\n' "${v_verdict[$i]}" "${v_id[$i]}" "${v_reason[$i]}"
      done
    } | _own_rights_write "$report" || fail "$E_GENERIC" "selfcheck: could not write report to $report"
  fi

  if [[ "$json" == "1" ]]; then
    local jarr=""
    for i in "${!v_id[@]}"; do
      jarr+=$(jq -cn --arg p "${v_id[$i]}" --arg v "${v_verdict[$i]}" \
                     --arg r "${v_reason[$i]}" --arg d "${v_detail[$i]}" \
                     --arg t "$(_sc_title "${v_id[$i]}")" \
                '{probe:$p, verdict:$v, reason:(if $r=="" then null else $r end), asserts:$t, detail:$d}')
      jarr+=$'\n'
    done
    # DIVE-2327: env_overrides is a REPORT carried alongside the verdicts, never a
    # probe. It has no pass/fail and deliberately does not touch the summary counts —
    # a knob in effect is a fact about this box, not a rail that did or did not act,
    # and folding it into the verdicts would make correct configuration read as a
    # failure. See src/lib/env_overrides.sh.
    # DIVE-2336: see cmd_doctor.sh — both arms coerced a FAILURE into "nothing to report".
    # See cmd_doctor.sh: the fallback is a CONSTANT from header.sh, because
    # _env_ov_unavailable is as absent as _env_overrides_json in the case it covers —
    # which is how this harness's own --json contract got broken.
    local _eov; _eov=$(_env_overrides_json 2>/dev/null)
    [[ -n "$_eov" ]] || _eov="$_5D_ENV_OV_UNAVAILABLE"
    printf '%s' "$jarr" | jq -s --arg label "$label" \
      --argjson fails "$fails" --argjson notreached "$notreached" \
      --argjson unexplained "$unexplained" --argjson passes "$passes" --argjson errors "$errors" \
      --argjson eov "$_eov" \
      '{label:$label, probes:., summary:{pass:$passes, fail:$fails, "not-reached":$notreached,
        unexplained_not_reached:$unexplained, error:$errors}, env_overrides:$eov}'
  else
    printf '5dive selfcheck — do the rails ACT? (label=%s)\n\n' "$label"
    for i in "${!v_id[@]}"; do
      local mark
      case "${v_verdict[$i]}" in
        pass) mark="  ok        " ;;
        fail) mark="  FAIL      " ;;
        not-reached) mark="  NOT-REACHED" ;;
        *) mark="  ERROR     " ;;
      esac
      printf '%s %-18s %s\n' "$mark" "${v_id[$i]}" "$(_sc_title "${v_id[$i]}")"
      if [[ "${v_verdict[$i]}" == "not-reached" ]]; then
        printf '                                 reason: %s — %s\n' "${v_reason[$i]:-NONE GIVEN}" "${v_detail[$i]}"
      else
        printf '                                 %s\n' "${v_detail[$i]}"
      fi
    done
    printf '\n  %d pass, %d fail, %d not-reached (%d without a reason), %d error\n' \
      "$passes" "$fails" "$notreached" "$unexplained" "$errors"
    if (( notreached )); then
      printf '  NOT-REACHED is not a pass. It is excusable in ONE environment and in none of them:\n'
      printf '  run with --report=<file> in each job and union them (tests/meta/selfcheck-union.sh).\n'
    fi
  fi

  (( fails == 0 && errors == 0 && unexplained == 0 )) || return "$E_GENERIC"
  (( strict == 0 || notreached == 0 )) || return "$E_GENERIC"
  return 0
}

_sc_usage() {
  cat <<'USAGE'
5dive selfcheck [--json] [--only=<probe,...>] [--full] [--assume-clean] [--strict]
                [--allow=<probe,...>] [--report=<file>] [--label=<env>] [--list]

Runs each critical rail FOR REAL in an isolated state dir and asserts the EFFECT it
is supposed to have, not the string it printed.

Every probe reports pass | fail | NOT-REACHED. NOT-REACHED is a first-class third
state and is NEVER folded into pass — a probe whose precondition is absent has not
been shown to work. A NOT-REACHED with no reason exits non-zero.

  --full      run the harness mutation sweep over the WHOLE corpus instead of the
              named sample.

              MEASURED (all on the shared control plane, 17 agent homes resident, no
              other sweep running). The mode is part of every figure:

                --assume-clean   164 harnesses  10m21s   (3.79s / harness)
                --assume-clean   168 harnesses  10m37s   (3.79s / harness)
                bare             164 harnesses  21m44s   (7.95s / harness)

              These agree, and the arithmetic is the check: bare runs each harness
              TWICE, clean then mutated, so ~2x. Two --assume-clean runs four
              harnesses apart give the same per-harness cost, which is what makes
              this a rate rather than an anecdote.

              BUDGET (not a measurement — a ceiling with headroom for fleet load):
              allow 30min with --assume-clean, 60min bare, give it its own CI
              timeout, and keep it off any interactive path. Every observed run above
              is well under those; they are deliberately generous, because the
              failure they prevent is a timeout kill being read as a hang.

              Per-harness progress streams to stderr throughout, so a slow run
              announces itself rather than looking wedged — it is slow, never silent.
  --assume-clean
              the suite just ran green IN THIS ENVIRONMENT, so skip the harness
              probe's own clean run. Halves --full. Sound only if that is true.
  --strict    treat any NOT-REACHED as a failure (for a single known-complete env)
  --allow=    probes this DEPLOYMENT structurally cannot reach, excused in the
              union (recorded in the report, never restated by the union)
  --report=   write a machine-readable verdict per probe, for the union check
  --label=    name this environment in the report (default: host:uid)
  --list      print the probe corpus, one per line

exit 0  every probe passed, or was NOT-REACHED with a declared reason
exit 1  any fail, any probe error, or any NOT-REACHED with no reason given

NOT-REACHED is excusable in ONE environment, never in all of them. Run selfcheck in
both the pristine and installed-host jobs with --report=, then:

  tests/meta/selfcheck-union.sh pristine.txt installed.txt

which fails if any probe reached a verdict NOWHERE.
USAGE
}
