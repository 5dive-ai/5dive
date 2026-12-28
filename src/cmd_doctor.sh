
# -------- doctor (health check + optional auto-repair) --------
#
# Mental model: the dashboard invokes `5dive doctor --json` periodically, and
# users hit `5dive doctor --repair` from a "fix problems" button. Each check
# reports:
#   - severity: ok | warn | error
#   - fixable:  does this check know how to repair itself?
#   - repaired: did --repair actually fix it this run?
# The envelope is always {ok:true, data:{summary,checks}} (exit 0) so the
# dashboard can render partial results even when individual checks fail.
# Use data.summary.errors to branch in CI.

# Accumulator rebuilt on every cmd_doctor invocation. Script-scope so the
# check helpers below don't need to pass it around.
DOCTOR_CHECKS='[]'
DOCTOR_REPAIR=0
# Capability report (DIVE-3076). Empty means "not built this run" — the JSON
# key is then `null`, which a reader must not confuse with a measured NO.
DOCTOR_CAPS=''

# doctor_add <category> <name> <severity> <message> [fixable:true|false] [repaired:true|false]
doctor_add() {
  local category="$1" name="$2" severity="$3" message="$4"
  local fixable="${5:-false}" repaired="${6:-false}"
  DOCTOR_CHECKS=$(jq -c \
    --arg c "$category" --arg n "$name" --arg s "$severity" --arg m "$message" \
    --argjson f "$fixable" --argjson r "$repaired" \
    '. + [{category:$c, name:$n, severity:$s, message:$m, fixable:$f, repaired:$r}]' \
    <<<"$DOCTOR_CHECKS")
  [[ "$severity" != "ok" ]] && step "[$severity] $category/$name: $message"
  return 0
}

# doctor_check_mail_receiving — DIVE-10643. On teal-fox the box's own mail
# server (the email plugin's `email server setup`) could not take port 25 for
# 5.5 days: 43 agent addresses got no mail and no doctor run said so. Its MX
# writes its own word to mx.state ("up <addr>", or "down <addr> <why>"), and it
# goes down only when it starts and cannot listen, so "down" while the unit
# has been running past the grace means mail has been refused that long.
# No mail server set up on this box (no email plugin, or only firm mailboxes
# connected): no row at all.
doctor_check_mail_receiving() {
  local etc="${DOCTOR_MAIL_ETC:-/etc/5dive/mail}" spool="${DOCTOR_MAIL_SPOOL:-/var/lib/5dive/mail}"
  local grace="${DOCTOR_MAIL_GRACE_SEC:-300}" unit=5dive-mail
  [[ -f "$etc/server.json" ]] || return 0
  local fix="sudo 5dive email server setup"
  jq -e '.signer' "$etc/server.json" >/dev/null 2>&1 && fix+=" --5dive-app"
  local st="" where="" why="" since="" now age
  [[ -r "$spool/mx.state" ]] && IFS=$'\t' read -r st where why _ <"$spool/mx.state"
  case "$(systemctl is-active "$unit" 2>/dev/null)" in
    active|reloading) ;;
    activating) doctor_add channels email-receiving ok "the mail server is starting"; return 0 ;;
    *) doctor_add channels email-receiving error \
         "agent mail cannot come in: the box's mail server is not running. Fix: $fix" false false
       return 0 ;;
  esac
  if [[ "$st" == up ]]; then
    doctor_add channels email-receiving ok "agent mail comes in (mail server on ${where:-port 25})"
    return 0
  fi
  since=$(systemctl show "$unit" -p ActiveEnterTimestamp --value 2>/dev/null || true)
  now=$(date +%s); age=0
  [[ -n "$since" ]] && age=$(( now - $(date -d "$since" +%s 2>/dev/null || echo "$now") ))
  if [[ "$st" == down ]] && (( age >= grace )); then
    doctor_add channels email-receiving error \
      "agent mail cannot come in for $(( age / 60 )) min: ${why:-the mail server cannot listen} (${where:-port 25}). Fix: $fix" false false
  else
    doctor_add channels email-receiving ok "the mail server is starting (${st:-no state yet})"
  fi
}

# doctor_check_needs_banner — DIVE-2041 + DIVE-5447.
# DIVE-2041 (follow-up to the DIVE-2031 outage): the pinned "needs-you"
# banner is single-pinner by design — only the resolved org coordinator
# posts it (DIVE-1568), and every other agent unpins any banner it left
# behind. When `task coordinator` resolves to NOBODY, "every other agent"
# is ALL of them: the banner is unpinned in every paired DM and re-unpinned
# on a 60s timer forever, while every component reports success. That is
# how 12 pending human gates sat invisible for days.
#
# This check is the surface that names it. It computes the resolution HERE
# rather than asking the plugin, deliberately: the plugin can only report
# what it saw on its last tick, and a bot that is down reports nothing at
# all — the state we most need to see. Severity is keyed to CONSEQUENCE,
# not to the config: no coordinator with an empty gate queue is a latent
# warn; no coordinator while human gates are pending is a live outage of a
# human-safety surface, so it is an error and `summary.errors` carries it.
doctor_check_needs_banner() {
  [[ -f "${TASKS_DB:-}" ]] || return 0
  # DIVE-5447: the banner is OFF unless a seat opts in (TELEGRAM_NEEDS_BANNER=1,
  # lodar 2026-10-03: "too noisy"). With it off nobody pins, by design, so "no
  # coordinator" is not an outage and must not read as an error on every box.
  # Only grade the owner when some seat on this box has switched the banner on.
  if ! _doctor_needs_banner_opted_in; then
    doctor_add channels needs-banner-coordinator ok \
      "the pinned needs-you banner is off on this box (DIVE-5447), so it needs no coordinator; a seat turns it back on with TELEGRAM_NEEDS_BANNER=1 in its telegram connector env"
    return 0
  fi
  local coord roots pending fixhint
  coord=$(_task_resolve_coordinator 2>/dev/null || true)
  if [[ -n "$coord" ]]; then
    doctor_add channels needs-banner-coordinator ok \
      "task coordinator resolves to '$coord' — the pinned needs-you banner has an owner"
  else
    roots=$(db "SELECT COUNT(*) FROM agents_org WHERE reports_to IS NULL OR reports_to NOT IN (SELECT name FROM agents_org);" 2>/dev/null || echo 0)
    pending=$(db "SELECT COUNT(*) FROM tasks WHERE need_type IS NOT NULL AND need_answered_at IS NULL AND status NOT IN ('done','cancelled');" 2>/dev/null || echo 0)
    fixhint="fix: give the chart ONE root (5dive org set <agent> --manager=<mgr>), or put 'coordinator' in one agent's role (5dive org set <agent> --role='<their prose> coordinator')"
    if [[ "${roots:-0}" == "0" ]]; then
      doctor_add channels needs-banner-coordinator warn \
        "no org chart — no coordinator, so the pinned needs-you banner is suppressed in every paired DM (5dive org set …)" false false
    elif [[ "${pending:-0}" -gt 0 ]]; then
      doctor_add channels needs-banner-coordinator error \
        "NO coordinator resolves (${roots} org roots, none tagged) and ${pending} human gate(s) are pending — the pinned needs-you banner is suppressed in EVERY paired DM and nothing else reports it (DIVE-2031/2041); ${fixhint}" false false
    else
      doctor_add channels needs-banner-coordinator warn \
        "no coordinator resolves (${roots} org roots, none tagged) — the pinned needs-you banner is suppressed in every paired DM; harmless while 0 gates are pending, invisible the moment one opens (DIVE-2031/2041); ${fixhint}" false false
    fi
  fi
}

# _doctor_needs_banner_opted_in — does any seat on this box run the telegram
# plugin with TELEGRAM_NEEDS_BANNER=1? The plugin reads it from its process env,
# which systemd fills from the seat's telegram connector env and its agents.d
# env, so those two places are the switch. (A seat's own channel .env can also
# set it; root reads homes it may not own, so that one is not graded here.)
_doctor_needs_banner_opted_in() {
  local f
  for f in "${CONNECTORS_DIR}"/telegram-*.env "${ENV_DIR}"/*.env; do
    [[ -f "$f" ]] || continue
    if grep -qE "^TELEGRAM_NEEDS_BANNER=[\"']?1[\"']?[[:space:]]*$" "$f" 2>/dev/null; then
      return 0
    fi
  done
  return 1
}

# doctor_check_gate_owner_delivery — DIVE-4911: human gates that never REACHED
# their owner.
#
# Every other check read green while two tier-2 gates sat undelivered for a
# day on a 10-human box: `human recipient` named the right person, the person
# was in the sending bot's allowFrom, and the only delivery lane above counts
# supervisor alerts. What was wrong was that the person had never started that
# bot. The evidence for "reached" is the row's own receipt, gate_pinged_at, set
# only on a confirmed Bot API send; a gate asked over an hour ago (past the
# routed grace if it is routed) with no receipt since it was asked has reached
# nobody. The re-nag's negative receipt names the bots that were tried, which
# is what an operator needs to act: have the person /start one of them, or
# link a seat whose bot they did start (5dive human link).
doctor_check_gate_owner_delivery() {
  local _ug_rows _ug_n _ug_failed _ug_list="" _ug_line _ug_ident _ug_owner _ug_via _ug_i=0
  _ug_rows=$(db "SELECT ident||x'1f'||COALESCE(NULLIF(human_owner,''),'-')||x'1f'||COALESCE(gate_renag_failed_via,'')
                 FROM tasks
                WHERE need_type IS NOT NULL AND need_answered_at IS NULL
                  AND status NOT IN ('done','cancelled')
                  AND ${_GATE_HUMAN_TIER_SQL:-COALESCE(tier,2)=2}
                  AND NOT ${_GATE_OFFBOX_HELD_SQL:-0}
                  AND COALESCE(need_asked_at,updated_at,created_at) <= datetime('now','-1 hour')
                  AND ( COALESCE(routed_reviewer,'')='' OR COALESCE(gate_urgent,0)=1
                        OR COALESCE(need_asked_at,updated_at,created_at)
                             <= datetime('now','-${FIVEDIVE_GATE_RENAG_ROUTED_GRACE_HOURS:-2} hours') )
                  AND (gate_pinged_at IS NULL
                       OR gate_pinged_at < COALESCE(need_asked_at,updated_at,created_at))
                ORDER BY COALESCE(need_asked_at,updated_at,created_at), id;" 2>/dev/null || true)
  _ug_n=0; _ug_failed=0
  while IFS=$'\x1f' read -r _ug_ident _ug_owner _ug_via; do
    [[ -n "$_ug_ident" ]] || continue
    _ug_n=$(( _ug_n + 1 ))
    [[ -n "$_ug_via" ]] && _ug_failed=$(( _ug_failed + 1 ))
    (( _ug_i < 8 )) || continue
    _ug_i=$(( _ug_i + 1 ))
    _ug_line="${_ug_ident} (owner ${_ug_owner}"
    [[ -n "$_ug_via" ]] && _ug_line+="; failed via ${_ug_via}" || _ug_line+="; no reminder attempt recorded yet"
    _ug_list+="${_ug_list:+, }${_ug_line})"
  done <<<"$_ug_rows"
  (( _ug_n > _ug_i )) && _ug_list+=", +$(( _ug_n - _ug_i )) more"
  if (( _ug_failed > 0 )); then
    doctor_add channels gate-owner-delivery error \
      "${_ug_n} human gate(s) NOT delivered to their owner an hour after they were asked: ${_ug_list}. Every bot tried failed (a bot the person never started answers 'chat not found'); fix: have them /start one of their seats' bots, or link a seat they did start (sudo 5dive human link <human> --agent=<seat>) (DIVE-4911)" false false
  elif (( _ug_n > 0 )); then
    doctor_add channels gate-owner-delivery warn \
      "${_ug_n} human gate(s) have no confirmed delivery an hour after they were asked: ${_ug_list}; check who each one pages with 5dive human recipient <ident> (DIVE-4911)" false false
  else
    doctor_add channels gate-owner-delivery ok \
      "every open human gate older than an hour has a confirmed delivery since it was asked"
  fi
}

# _doctor_registry_auth_pairs — one line per distinct (type, authProfile) pair
# that at least one REGISTERED seat is bound to: `<type>|<profile>|<seats>`,
# profile empty for a seat on the type's default credential, seats a comma list.
# `|`, not a tab: tab is IFS whitespace, so `read` collapses the empty profile
# field and the default seats' names land in it.
# Prints UNREADABLE when the registry cannot be read: an unreadable registry
# must not silence a real credential error, so the caller keeps the hard error
# on the default path (DIVE-4342) and never reads absence as health.
_doctor_registry_auth_pairs() {
  local reg out
  reg=$(registry_read 2>/dev/null) || { printf 'UNREADABLE\n'; return 0; }
  [[ -n "$reg" ]] || { printf 'UNREADABLE\n'; return 0; }
  out=$(jq -r '[.agents // {} | to_entries[]
                 | select((.value.type // "") != "")
                 | {t: .value.type, p: (.value.authProfile // ""), n: .key}]
               | group_by([.t, .p])[]
               | [.[0].t, .[0].p, (map(.n) | join(","))] | join("|")' <<<"$reg" 2>/dev/null) \
    || { printf 'UNREADABLE\n'; return 0; }
  printf '%s\n' "$out"
}

# doctor_check_auth — live credential probe for every installed harness.
#
# DIVE-4342: SCOPED TO THE HARNESSES THIS BOX ACTUALLY EMPLOYS. Every type
# whose binary happens to be installed used to raise a hard ERROR for having
# no credentials, whether or not a single registered seat ran on it — 5 of the
# 5 errors in a 69-check run on a customer box were that, and an error list
# that is entirely noise is an error list nobody reads. An unused harness with
# no credential is not a defect, it is an unused harness; it stays in the
# report (silence would be its own absence-reads-as-health bug) as `ok` with
# the reason named. A harness a seat is BOUND to keeps the full error.
#
# DIVE-5957: scoped to the CREDENTIALS seats run on, not just the type. The
# loop used to probe only the type's default connector credential, so a box
# whose seats all sit on named auth profiles got a red re-auth for a token no
# seat reads, and a seat whose PROFILE token was dead read green whenever the
# default worked. Now each distinct (type, profile) pair a seat is bound to is
# probed once — every probe is a real provider call with a 5s cap, so N seats
# on 2 profiles cost 2 probes — and reported as auth/<type>:<profile>. The
# default path (auth/<type>) is probed only when some seat of that type has no
# authProfile; when none does it is reported ok, unprobed, with the reason.
doctor_check_auth() {
  local pairs type status in_use line t p seats
  pairs=$(_doctor_registry_auth_pairs)
  for type in "${!TYPE_BIN[@]}"; do
    [[ -x "${TYPE_BIN[$type]}" ]] || continue
    if [[ "$pairs" == "UNREADABLE" ]]; then
      # A registry we could not READ is not evidence that nothing uses this
      # harness, or that nothing uses its default credential. Keep the hard
      # error on the default path, exactly as before DIVE-5957.
      _doctor_auth_report "$type" "" true ""
      continue
    fi
    local -a profiles=() profile_seats=()
    local default_seats="" type_used=false
    while IFS='|' read -r t p seats; do
      [[ "$t" == "$type" ]] || continue
      type_used=true
      if [[ -z "$p" ]]; then
        default_seats="$seats"
      else
        profiles+=("$p"); profile_seats+=("$seats")
      fi
    done <<<"$pairs"
    if [[ "$type_used" != "true" ]]; then
      _doctor_auth_report "$type" "" false ""
      continue
    fi
    local i
    for i in "${!profiles[@]}"; do
      _doctor_auth_report "$type" "${profiles[$i]}" true "${profile_seats[$i]}"
    done
    if [[ -n "$default_seats" ]]; then
      _doctor_auth_report "$type" "" true "$default_seats"
    else
      doctor_add auth "$type" ok "not probed: no registered seat runs on the default $type credential (every $type seat is on an auth profile: ${profiles[*]})" false false
    fi
  done
}

# _doctor_auth_report <type> <profile|""> <in_use> <seats|""> — probe ONE
# credential and file its verdict. An empty profile is the type's default
# connector credential, reported as auth/<type> (the name it has always had);
# a profile is reported as auth/<type>:<profile>.
_doctor_auth_report() {
  local type="$1" profile="$2" in_use="$3" seats="$4" name status login on=""
  name="$type"; login="sudo 5dive agent auth login $type"
  if [[ -n "$profile" ]]; then
    name="$type:$profile"; login+=" --auth-profile=$profile"
  fi
  [[ -n "$seats" ]] && on=" (seats: $seats)"
  status=$(auth_status_one "$type" "" "$profile")
  # DIVE-11951: a Codex seat runs on its own copy of the login, which can be dead
  # while the account's is fine.
  local _s _dead="" _d
  if [[ "$type" == codex && -n "$seats" ]] && declare -F codex_signin_dead >/dev/null 2>&1; then
    for _s in ${seats//,/ }; do
      _d=$(codex_signin_dead "$_s") || continue
      _dead+="${_dead:+, }$_s"
    done
  fi
  case "$status" in
    ok)
      if [[ -n "$_dead" ]]; then
        doctor_add auth "$name" error "the sign-in is refused on: $_dead — re-auth required: $login" false false
      elif [[ -z "${TYPE_PROBE[$type]:-}" ]]; then
        doctor_add auth "$name" ok "credentials on file, not probed$on"
      else
        doctor_add auth "$name" ok "live probe succeeded$on"
      fi ;;
    needs_login)
      if [[ "$in_use" == "true" ]]; then
        doctor_add auth "$name" error "no credentials on file$on — run: $login" false false
      else
        doctor_add auth "$name" ok "no credentials on file, and no registered seat runs on $type — not a defect on this box" false false
      fi ;;
    stale)
      if [[ "$in_use" == "true" ]]; then
        doctor_add auth "$name" error "credentials rejected by provider$on — re-auth required: $login" false false
      else
        doctor_add auth "$name" warn "credentials rejected by provider, but no registered seat runs on $type" false false
      fi ;;
    not_installed)
      : ;;  # already flagged by types/
    *)
      doctor_add auth "$name" warn "status=$status" false false ;;
  esac
}

# doctor_check_cmd <name> <executable> [apt-repair-package]
# Uses the host's PATH (root). Not suitable for "is bun on user claude's
# PATH" — that needs a sudo hop; handled inline in cmd_doctor.
doctor_check_cmd() {
  local name="$1" exe="$2" pkg="${3:-}"
  if command -v "$exe" >/dev/null 2>&1; then
    doctor_add deps "$name" ok "$exe found at $(command -v "$exe")"
    return 0
  fi
  local fixable=false
  [[ -n "$pkg" ]] && fixable=true
  if (( DOCTOR_REPAIR )) && [[ -n "$pkg" ]]; then
    step "Installing $pkg (apt-get)"
    if DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "$pkg" >&2 \
       && command -v "$exe" >/dev/null 2>&1; then
      doctor_add deps "$name" ok "$exe installed via apt ($pkg)" true true
      return 0
    fi
    doctor_add deps "$name" error "$exe missing; apt install $pkg failed" "$fixable" false
    return 1
  fi
  doctor_add deps "$name" error "$exe not found on PATH" "$fixable" false
  return 1
}

# doctor_check_audit_drop_dir [path] [expected-group]
#
# The audit drop marker is the evidence rail for an audit append that failed.
# It can only do that job when its parent already exists with the shape
# audit_init promises: a real, setgid, group-writable directory owned by group
# claude. Checking the marker file itself is insufficient: before the first
# drop there is no file, and a missing/regular-file parent is a structural
# failure rather than a disk-write failure.
doctor_check_audit_drop_dir() {
  local dir="${1:-${AUDIT_LOG%/*}/notify}"
  local expected_group="${2:-claude}"
  local mode group

  if [[ ! -e "$dir" && ! -L "$dir" ]]; then
    doctor_add host audit-drop-dir error \
      "$dir is missing — lost audit rows cannot leave a drop marker (expected directory mode 2770, group $expected_group)"
    return 0
  fi
  if [[ ! -d "$dir" || -L "$dir" ]]; then
    doctor_add host audit-drop-dir error \
      "$dir is not a real directory — lost audit rows cannot leave a drop marker (expected mode 2770, group $expected_group)"
    return 0
  fi

  mode=$(stat -c '%a' "$dir" 2>/dev/null) || mode="unknown"
  group=$(stat -c '%G' "$dir" 2>/dev/null) || group="unknown"
  if [[ "$mode" != "2770" || "$group" != "$expected_group" ]]; then
    doctor_add host audit-drop-dir error \
      "$dir has mode $mode and group $group — lost audit rows need a setgid, group-writable directory (expected 2770, group $expected_group)"
    return 0
  fi

  doctor_add host audit-drop-dir ok \
    "$dir is a directory with mode 2770 and group $expected_group; lost audit rows can leave a drop marker"
}

# doctor_check_gate_repo_visibility
#
# DIVE-4619 — THE STANDING FINDING THE CLOSE PATH USED TO RE-PRINT 45 TIMES.
#
# "this seat's GitHub credential can see 6 of 11 repos" is a property of the BOX
# and its credentials. It does not change between two closes, so the close path
# is the wrong surface for it: luca's box carried an identical warning on 45 of
# 57 closes over three days, which is how the one close that needed a second look
# became indistinguishable from the 44 that did not. The close still writes its
# audit row and its UNVERIFIED stamp every time; the sentence a PERSON reads
# belongs here, once.
#
# WHY THIS READS A RECORDED MEASUREMENT AND DOES NOT PROBE. The dashboard polls
# `doctor --json`, and a live probe is one network call PER CONFIGURED REPO per
# poll — the same cost that made DIVE-3457 take `models` out of the default run.
# The merge-gate scan already measures this on every no-binding close and now
# persists what it saw, so this check is free and says nothing the gate did not
# actually observe. It reports the reading's AGE rather than presenting it as
# live, and `5dive task merge-gate-selftest` is the live re-measure.
#
# A box with NO reading is reported `ok` with "not measured" — never a clean
# bill. An absent measurement and a measured pass must not read the same.
# doctor_check_forge_merge_poll
#
# DIVE-4701 — THE POLLER'S STANDING CONDITION, SAID ONCE.
#
# `_hb_forge_merge_sweep` reads the bound pull request of every row in
# graded->merge on every tick. When the credential-free rail cannot be asked, the
# correct behaviour at the tick is to change NOTHING and retry — so the tick has
# nothing to say, every minute, forever. That is the DIVE-4619 shape exactly: a
# standing property of the box's credentials does not belong on the surface that
# repeats, it belongs on the one a person reads. The sweep records what it
# measured; this reads the recording and never probes (a live probe here is one
# network call per dashboard poll).
#
# A box with NO reading is `ok` with "not measured" — never a clean bill. An
# absent measurement and a measured pass must not read the same.
doctor_check_forge_merge_poll() {
  local f reading class rows landed unreadable reason asof asof_epoch age now
  f="${STATE_DIR:-/var/lib/5dive}/forge-merge-poll.reading"
  if [[ ! -r "$f" ]]; then
    # DIVE-7244: with no devteam plugin the poll is off, not merely unmeasured.
    # Same test as _hb_forge_merge_sweep's quiet skip: none of its helpers may be
    # defined either, or the sweep runs (a tree that carries them, e.g. the plugin
    # harnesses) or says it did not (a partial tree).
    if ! declare -F _merge_landed_probe >/dev/null 2>&1 \
       && ! declare -F _task_merge_landed_record >/dev/null 2>&1 \
       && ! declare -F _gate_slug_from_url >/dev/null 2>&1 \
       && declare -F _devteam_init >/dev/null 2>&1; then
      (( ${_DEVTEAM_INIT_DONE:-0} )) || _devteam_init
      if [[ "$_DEVTEAM_WHY" == "not installed" ]]; then
        doctor_add creds forge-merge-poll ok \
          "the forge merge poll is off on this box: it is part of the devteam plugin, which is not installed"
        return 0
      fi
    fi
    doctor_add creds forge-merge-poll ok \
      "the forge merge poll has taken no reading on this box yet — it records one on each heartbeat tick that has at least one row waiting on a merge, so an idle board reads this way too"
    return 0
  fi
  reading="$(cat "$f" 2>/dev/null || printf '')"
  _dfmp() { sed -n "s/^$1=//p" <<<"$reading" | head -1; }
  class="$(_dfmp class)"; rows="$(_dfmp rows)"; landed="$(_dfmp landed)"
  unreadable="$(_dfmp unreadable)"; reason="$(_dfmp reason)"
  asof="$(_dfmp asof)"; asof_epoch="$(_dfmp asof_epoch)"
  age="as of ${asof:-unknown}"
  now=$(date +%s 2>/dev/null || printf '')
  if [[ "$now" =~ ^[0-9]+$ && "$asof_epoch" =~ ^[0-9]+$ && $asof_epoch -gt 0 ]]; then
    age="$age ($(( (now - asof_epoch) / 60 ))m ago)"
  fi
  case "$class" in
    unreadable)
      doctor_add creds forge-merge-poll warn \
        "the forge merge poll could NOT ask GitHub about ${unreadable:-?} of the ${rows:-?} row(s) waiting on a merge, so a pull request the maintainer has already merged will keep reading as un-landed and its row will keep waiting for a seat to look. ${reason:-} Nothing was written — an unreadable rail changes no row. $age" \
        true false ;;
    ok)
      doctor_add creds forge-merge-poll ok \
        "the forge merge poll read all ${rows:-0} row(s) waiting on a merge over the credential-free rail; ${landed:-0} landing(s) recorded on that pass — $age" ;;
    *)
      doctor_add creds forge-merge-poll ok \
        "the forge merge poll left a reading this check does not recognise (class='${class:-empty}') — treating it as not measured rather than as a pass. $age" ;;
  esac
  unset -f _dfmp 2>/dev/null || true
  return 0
}

doctor_check_gate_repo_visibility() {
  local dir f n=0
  # The gate helpers live in src/task/gate_evidence.sh, later in the bundle. A
  # partial source (a harness that loads doctor alone) must degrade to "not
  # measured", never to a crash inside a health check.
  if ! declare -F _gate_vis_dir >/dev/null 2>&1; then
    doctor_add creds merge-gate-repos ok \
      "merge-gate repo visibility not measured (gate helpers not loaded in this context)"
    return 0
  fi
  dir="$(_gate_vis_dir 2>/dev/null || printf '')"
  if [[ -z "$dir" || ! -d "$dir" ]]; then
    doctor_add creds merge-gate-repos ok \
      "merge-gate repo visibility not measured on this box yet — the reading is taken by a close whose row names no PR and no branch, which sweeps the whole repo set. (\`5dive task merge-gate-selftest\` grades the RAIL against one control PR; it does not measure per-repo coverage.)"
    return 0
  fi
  for f in "$dir"/*.reading; do
    [[ -r "$f" ]] || continue
    n=$((n+1))
    local seat ok total bad class reason inst asof asof_epoch age_txt now
    seat=$(_gate_vis_field "$f" seat);   ok=$(_gate_vis_field "$f" ok)
    total=$(_gate_vis_field "$f" total); bad=$(_gate_vis_field "$f" invisible)
    class=$(_gate_vis_field "$f" class); reason=$(_gate_vis_field "$f" reason)
    inst=$(_gate_vis_field "$f" instrument)
    asof=$(_gate_vis_field "$f" asof); asof_epoch=$(_gate_vis_field "$f" asof_epoch)
    age_txt="as of ${asof:-unknown}"
    now=$(date +%s 2>/dev/null || printf '')
    if [[ "$now" =~ ^[0-9]+$ && "$asof_epoch" =~ ^[0-9]+$ && $asof_epoch -gt 0 ]]; then
      age_txt="$age_txt ($(( (now - asof_epoch) / 3600 ))h ago)"
    fi
    local who; who=$(_gate_scan_class_says "$class" 2>/dev/null || printf '')
    case "$class" in
      ok)
        doctor_add creds "merge-gate-repos:${seat:-?}" ok \
          "the merge-gate credential saw all ${total:-?} configured repos — $age_txt" ;;
      scan-silent)
        # NOT the operator's. A rail was held and nothing said why; rendering that
        # as a credential fault sends the reader to audit an account that is fine.
        doctor_add creds "merge-gate-repos:${seat:-?}" error \
          "the merge-gate repo scan reported ${reason:-?} with a rail in hand and no reason from any repo — $who Instrument: ${inst:-unknown}. $age_txt" ;;
      *)
        doctor_add creds "merge-gate-repos:${seat:-?}" warn \
          "the merge-gate credential saw ${ok:-0} of ${total:-?} configured repos (${reason:-?}); invisible: ${bad:-unknown}. $who Instrument: ${inst:-unknown}. $age_txt — every close from this seat is stamped UNVERIFIED until it is fixed" ;;
    esac
  done
  (( n > 0 )) || doctor_add creds merge-gate-repos ok \
    "merge-gate repo visibility not measured on this box yet — the reading is taken by a close whose row names no PR and no branch, which sweeps the whole repo set. (\`5dive task merge-gate-selftest\` grades the RAIL against one control PR; it does not measure per-repo coverage.)"
  return 0
}

# doctor_check_cli_freshness [installed-bin] [probe-output]
#
# DIVE-2640 (split of DIVE-2621 item a) — NOTHING ON THIS BOARD DISTINGUISHED
# MERGED FROM INSTALLED. On 2026-08-03 four agents who did not know about each
# other closed rows against `origin/main` while the artifact their readers
# actually execute — `/usr/local/bin/5dive`, driven by cron every five minutes —
# was a different, older bundle. See
# community/wiki/merged-to-main-is-a-claim-about-the-authors-artifact-not-the-readers.md.
# This is the per-host surface that answers, in one command, the question that
# board had no way to ask: IS WHAT IS RUNNING WHAT WE MERGED?
#
# Three rows, because they are three different facts and collapsing them is how
# the strong one gets read off the weak one:
#
#   cli-installed    what the binary IS   — path, the version it declares, mtime
#   cli-freshness    is it BEHIND         — declared version vs the install target (DIVE-6049)
#                                           the installer would actually resolve
#   cli-provenance   is that version TRUE — sha256 of the installed bytes vs the
#                                           bundle published at that tag
#
# WHY PROVENANCE IS ITS OWN ROW AND NOT A DETAIL ON THE FRESHNESS ONE. A version
# string is a claim a bundle makes about itself. `0.18.0+dive2563` satisfied a
# "runtime reads 0.18.x" criterion while being hand-built, carrying unmerged
# code, and missing two published releases — and `sort -V` ranks that suffix
# ABOVE the plain tag, so it also disabled the self-update that would have
# corrected it (see
# community/wiki/a-hand-stamped-build-suffix-satisfies-a-version-criterion.md).
# Byte identity against the bundle committed at the tag is what makes the version
# a CONSEQUENCE of provenance instead of an assertion about it.
#
# TWO CONSTRAINTS FROM THE INCIDENT, both load-bearing:
#
#  1. NO SYMBOL GREPPING. It is tempting to answer "is the fix deployed" with
#     `grep -c <function> /usr/local/bin/5dive`. A function present in a bundle
#     is not a function that executed, and the identity check below is strictly
#     stronger anyway: it grades ALL the bytes against a known published object
#     rather than one string against an expectation. Where the evidence really is
#     only presence, it gets labelled presence.
#
#  2. NO GREEN THE CHECK DID NOT EARN. Every way this can fail to run — no
#     binary, an unreadable one, a bundle with no version line, no network, a
#     tag that will not resolve — defaults to the empty, reassuring answer. Each
#     one is filed as UNKNOWN at `warn`, never `ok`. A freshness check inherits
#     its denominator from its own visibility
#     (community/wiki/a-freshness-check-inherits-its-denominator-from-its-own-visibility.md),
#     so the accepting evidence for this function is the STALE arm going red and
#     each cannot-run arm reading UNKNOWN — a pass on a host that happens to be
#     current is a non-vacuity control and never the result.
#
# Both parameters exist so the arms above can be MUTATED offline: $1 points the
# check at a deliberately stale or unreadable bundle, $2 substitutes the probe's
# four-line answer so no arm needs the network to be graded.
doctor_check_cli_freshness() {
  local bin="${1:-/usr/local/bin/5dive}"
  local probe="${2-}"
  local installed_ver="" mtime="" sha=""

  # --- row 1: what IS installed -------------------------------------------
  # `-e` then `-r`: absent and denied are different answers and only one of them
  # is about this box being unprovisioned. Neither is "fine".
  if [[ ! -e "$bin" ]]; then
    doctor_add host cli-installed warn \
      "UNKNOWN — no installed CLI at $bin; this host runs 5dive from somewhere else (or not at all), so nothing here can say what is running"
    doctor_add host cli-freshness warn "UNKNOWN — no installed CLI at $bin to compare against the published release"
    doctor_add host cli-provenance warn "UNKNOWN — no installed CLI at $bin to identify"
    return 0
  fi
  if [[ ! -r "$bin" ]]; then
    doctor_add host cli-installed warn \
      "UNKNOWN — $bin exists but is not readable by $(id -un); an unreadable binary is a permission answer, not a freshness one"
    doctor_add host cli-freshness warn "UNKNOWN — $bin is unreadable, so its version cannot be compared to the published release"
    doctor_add host cli-provenance warn "UNKNOWN — $bin is unreadable, so its bytes cannot be identified"
    return 0
  fi

  mtime=$(stat -c '%y' "$bin" 2>/dev/null | cut -d. -f1) || mtime=""
  [[ -n "$mtime" ]] || mtime="unknown"
  # The bundle's own declaration, read the same way _published_cli_probe reads
  # the published one. This is a CLAIM until cli-provenance confirms it.
  installed_ver=$(grep -m1 -oP '(?<=^readonly FIVE_VERSION=")[^"]+' "$bin" 2>/dev/null) || installed_ver=""
  sha=$(sha256sum "$bin" 2>/dev/null | awk '{print $1}') || sha=""

  if [[ -z "$installed_ver" ]]; then
    doctor_add host cli-installed warn \
      "UNKNOWN — $bin declares no FIVE_VERSION (mtime $mtime); a bundle that will not say what it is cannot be graded fresh"
    doctor_add host cli-freshness warn "UNKNOWN — $bin declares no version to compare against the published release"
    doctor_add host cli-provenance warn "UNKNOWN — $bin declares no version, so there is no claim to check its bytes against"
    return 0
  fi

  doctor_add host cli-installed ok \
    "$bin declares $installed_ver, mtime $mtime${sha:+, sha256 ${sha:0:12}} — this is the artifact cron and every agent on this host actually execute"

  # --- the reference, resolved from the REMOTE ----------------------------
  # Never from a local checkout: a reference that shares a failure mode with the
  # population makes staleness self-cancelling, and the check is then most
  # confidently green exactly when the box is most stale. _published_cli_probe
  # mirrors install.sh's own target ladder and fails CLOSED, which is why it is
  # reused here instead of a second resolver that would drift from it.
  # DIVE-6049: the reference is what `5dive update` would INSTALL — on a
  # customer box the fleet stable route, not the newest tag. Grading against
  # the newest tag called every box on the route target STALE between a tag cut
  # and its promotion, with a fix that reinstalls the same version.
  [[ -n "$probe" ]] || probe=$(_published_cli_probe)
  local -a p=()
  mapfile -t p <<<"$probe"
  local state="${p[0]:-unavailable}" latest="${p[1]:-}" detail="${p[2]:-no detail}" pubsha="${p[3]:-}"
  local rung="${p[4]:-}"

  if [[ "$state" != "consistent" || -z "$latest" ]]; then
    doctor_add host cli-freshness warn \
      "UNKNOWN — installed $installed_ver, but the release this box's installer targets could not be resolved ($state: $detail); this is not a statement that $installed_ver is current"
    doctor_add host cli-provenance warn \
      "UNKNOWN — no published bundle to identify $bin against ($state: $detail)"
    return 0
  fi

  # --- row 2: is it BEHIND ------------------------------------------------
  local age="" via=""
  [[ "$mtime" != "unknown" ]] && age=", installed bundle dated $mtime"
  [[ -n "$rung" ]] && via=" via $rung"
  if version_lt "$installed_ver" "$latest"; then
    doctor_add host cli-freshness error \
      "STALE — this host runs $installed_ver but $latest is the release \`5dive update\` installs ($detail$via)$age; anything merged after $installed_ver is NOT running here, whatever the board says. Fix: sudo 5dive update"
  elif version_lt "$latest" "$installed_ver"; then
    # DIVE-2287: above the newest release is its own state, and it is the state
    # DIVE-2243's monotonicity guard REFUSES every subsequent upgrade from — so
    # this box will never self-correct back onto the release line.
    doctor_add host cli-freshness warn \
      "AHEAD — this host runs $installed_ver, above its install target $latest ($detail$via)$age; self-update refuses to move a box that is ahead, so it will not return to the release line on its own"
  elif [[ "$rung" == "last known stable"* ]]; then
    # DIVE-6049: equal to the installer's FALLBACK is not "current". The route
    # did not answer, so this is the tag it last gave this box — a green here
    # would be minted from the one read we could not make.
    doctor_add host cli-freshness warn \
      "UNCONFIRMED — installed $installed_ver matches the installer's last-known target $latest ($detail$via)$age; the fleet route did not answer, so this is not a statement that $installed_ver is current"
  else
    doctor_add host cli-freshness ok \
      "installed $installed_ver matches the release target $latest (from $detail$via)$age"
  fi

  # --- row 3: is that version TRUE ----------------------------------------
  #
  # ANCESTRY IS A POSITIVE-ONLY ORACLE AND THIS ROW IS BUILT TO INHERIT THAT
  # RATHER THAN FIGHT IT. Under squash merges a `git merge-base --is-ancestor`
  # answers FALSE for reasons that have nothing to do with whether the work
  # landed, because the squash rewrote the sha
  # (community/wiki/ancestry-is-a-positive-only-oracle-under-squash-merges.md).
  # Byte identity has the same asymmetry by construction: a MATCH proves the
  # installed bundle is the published release, and a NON-MATCH proves nothing
  # whatsoever. So the negative side is never rendered as "not merged" — it is
  # rendered as UNPROVEN, with the reason. A doctor row that printed the strong
  # negative would manufacture alarms about healthy boxes, which is the same
  # class of false report this row exists to end, pointed the other way.
  if [[ -z "$sha" || -z "$pubsha" ]]; then
    doctor_add host cli-provenance warn \
      "UNKNOWN — could not checksum both sides (installed ${sha:-unreadable}, published ${pubsha:-unavailable}), so $installed_ver stays an unverified claim"
  elif [[ "$sha" == "$pubsha" ]]; then
    # Two of the three legs of the identity, and the third is named rather than
    # assumed. A release tag is cut from main, so byte-equality with the bundle
    # committed at that tag is a positive answer to "does this correspond to a
    # commit that is an ancestor of main" — for THIS tag only.
    doctor_add host cli-provenance ok \
      "$bin is byte-identical to the bundle published at $detail (sha256 ${sha:0:12}) — the release tag is cut from main, so what is running here IS what we merged as of $latest"
  elif [[ "$installed_ver" == "$latest" ]]; then
    # The hand-stamp shape, and the only case where differing bytes are a defect
    # rather than an ordinary lag: the bundle CLAIMS the published version and is
    # not the published object.
    doctor_add host cli-provenance error \
      "$bin declares $installed_ver — the version its installer targets — but its bytes differ from the bundle published at $detail (installed ${sha:0:12}, published ${pubsha:0:12}). This is a hand-built or locally-staged bundle wearing a release number; its version string corresponds to no published commit and reading it as 'we are on $latest' is exactly the substitution DIVE-2621 is about"
  else
    # Stale or ahead: differing bytes are EXPECTED, and the only published object
    # we hold is the install target's. Say plainly that we cannot tell, rather than
    # inferring ancestry from a version string.
    doctor_add host cli-provenance warn \
      "CANNOT TELL — $bin declares $installed_ver, which is not the install target $latest, so its bytes have nothing to be compared against here. This identity is a POSITIVE-ONLY oracle: a match proves the installed build is what we merged, a non-match proves NOTHING, because a squash merge rewrites the sha and this check holds only the install target's bundle anyway. Read this as UNPROVEN, never as 'not merged' — a row that printed 'not merged' here would manufacture alarms about healthy boxes"
  fi
}

# doctor_marketplace_reference_sha [remote-url] [branch]
#
# The PUBLISHED head of the plugin marketplace, read from the remote rather than
# from any local checkout: a shared clone on this box can sit arbitrarily far
# behind and would make every reader look current against it. Prints a 40-hex
# sha, or nothing with rc 1 when it could not be resolved (no network, renamed
# branch, unauthenticated remote). The caller must treat rc 1 as UNKNOWN.
doctor_marketplace_reference_sha() {
  local url="${1:-https://github.com/5dive-ai/5dive-plugins.git}"
  local branch="${2:-main}" out
  # DIVE-7598: a local-only box must not dial github.com (the DNS lookup alone
  # leaves the office network). UNKNOWN is this function's honest answer there.
  if [[ "$url" != file://* ]] && declare -F local_only_on >/dev/null 2>&1 && local_only_on; then
    return 1
  fi
  out=$(git ls-remote --heads "$url" "$branch" 2>/dev/null) || return 1
  out="${out%%[!0-9a-f]*}"
  [[ "$out" =~ ^[0-9a-f]{40}$ ]] || return 1
  printf '%s\n' "$out"
}

# doctor_check_marketplace_clones [homes-root] [reference-sha] [clone-relpath]
#
# DIVE-2642 / DIVE-2621 item (d). The reader of a merged marketplace change is a
# CLONED AGENT, not a git tree — and the clone lives under each agent's own
# $HOME, so "is this deployed?" has a DIFFERENT ANSWER PER AGENT. On 2026-08-03
# one merged commit had five distinct shas live on this box at once and nothing
# reported it. A boolean would have been a lie: four agents on four shas have no
# single refresh.
#
# So this check reports a POPULATION — N of M, every sha named — and never a
# yes/no. Three rules it must not break:
#
#   1. Never green when it could not run. A missing reference, an unreadable
#      clone, or a home root with no agents in it reads UNKNOWN. An absence of
#      complaint is not evidence.
#   2. Never infer freshness from presence. The sha a clone's HEAD resolves to is
#      what that agent EXECUTES; a file existing under the clone is not.
#   3. A path we could not LOOK at is not a path we know is absent. Denial and
#      absence are indistinguishable from outside the permission boundary, so a
#      home whose plugins dir we cannot read counts as UNKNOWN, not as "no clone".
doctor_check_marketplace_clones() {
  local homes_root="${1:-/home}"
  local ref_sha="${2:-}"
  local rel="${3:-.claude/plugins/marketplaces/5dive-plugins}"
  # DIVE-4340: the set of agents is the REGISTRY, not the set of directories
  # under /home. On exact-swallow this check enumerated 21 homes and reported 21
  # unreadable clones, ~17 of which belonged to seats that no longer existed —
  # a real staleness warning buried in corpses. Callers pass the registry names
  # (newline- or space-separated); an EMPTY list means "do not filter", which is
  # what keeps this callable against a synthetic homes root.
  local known="${4:-}"
  local home name clone gdir sha behind total msg sev
  local -a current=() stale=() unknown=() absent=() skipped=()

  for home in "$homes_root"/*/; do
    home="${home%/}"
    name="${home##*/}"
    [[ -d "$home/.claude" ]] || continue   # not an agent home; not part of M
    if [[ -n "$known" && "$name" == agent-* ]]; then
      # Only agent-* homes are registry-backed; /home/claude and friends are not
      # seats and are graded as before.
      if ! grep -qxF -- "${name#agent-}" <<<"$(tr ' ' '\n' <<<"$known")"; then
        skipped+=("$name")
        continue
      fi
    fi
    clone="$home/$rel"
    if [[ ! -d "$clone" ]]; then
      if [[ -e "$home/.claude/plugins" && ! -r "$home/.claude/plugins" ]]; then
        unknown+=("$name:unreadable-home")
      else
        absent+=("$name")
      fi
      continue
    fi
    # doctor runs as root, and each clone is owned and written by ITS OWN seat.
    # git refuses such a repo (which once read a whole fleet as unreadable-clone),
    # and lifting the refusal with safe.directory lets that seat's config run
    # programs as root. So the clone is read as data instead (DIVE-11632).
    sha="" gdir=""
    if gdir=$(git_ro_common_dir "$clone"); then sha=$(git_ro_head "$gdir") || sha=""; fi
    if [[ -z "$sha" ]]; then
      unknown+=("$name:unreadable-clone")
    elif [[ -z "$ref_sha" ]]; then
      unknown+=("$name:${sha:0:7}")
    elif [[ "$sha" == "$ref_sha" ]]; then
      current+=("$name:${sha:0:7}")
    else
      # Distance is only computable when the published commit is in THIS clone's
      # object store; a clone that never fetched it can still be graded stale.
      behind=""
      if git_ro_log "$gdir" cat-file -e "${ref_sha}^{commit}" 2>/dev/null; then
        behind=$(git_ro_log "$gdir" rev-list --count "$sha..$ref_sha" 2>/dev/null)
      fi
      if [[ -n "$behind" ]]; then
        stale+=("$name:${sha:0:7} (behind by $behind)")
      else
        stale+=("$name:${sha:0:7} (distance unknown)")
      fi
    fi
  done

  total=$(( ${#current[@]} + ${#stale[@]} + ${#unknown[@]} + ${#absent[@]} ))

  if (( total == 0 )); then
    doctor_add plugins marketplace-freshness warn \
      "UNKNOWN: no agent home found under $homes_root — nothing was measured, which is not the same as fresh"
    return 0
  fi

  if [[ -z "$ref_sha" ]]; then
    doctor_add plugins marketplace-freshness warn \
      "UNKNOWN: the published marketplace head could not be resolved (git ls-remote), so none of the $total agent clone(s) can be graded — UNKNOWN, not fresh$(doctor_mp_list ' | running:' "${unknown[@]}")"
    return 0
  fi

  msg="${#current[@]} of $total agent clones run published main ${ref_sha:0:7}"
  sev=ok
  if (( ${#stale[@]} || ${#unknown[@]} )); then
    sev=warn
    msg="STALE: $msg"
  fi
  msg+="$(doctor_mp_list ' | behind:' "${stale[@]}")"
  msg+="$(doctor_mp_list ' | UNKNOWN:' "${unknown[@]}")"
  msg+="$(doctor_mp_list ' | no clone:' "${absent[@]}")"
  # Named, not hidden: a home whose seat is gone is an orphan for
  # registry/orphan-seats to reap, and saying so here is what stops this row
  # from quietly shrinking for the wrong reason.
  msg+="$(doctor_mp_list ' | not a live seat (orphan home, see registry/orphan-seats):' "${skipped[@]}")"
  if [[ "$sev" == warn ]]; then
    msg+=" — a clone's version is per-AGENT, so one refresh does not fix the fleet; each listed clone is its own git checkout under that agent's \$HOME/$rel"
  fi
  doctor_add plugins marketplace-freshness "$sev" "$msg"
}

# DIVE-9546 — a box 5dive built runs first jobs, `partner hire` and the helper
# tick from hosted@5dive-plugins. install.sh adds it on every upgrade
# (_hosted_plugin_ensure), and a failed add is only a warn in an unattended log:
# exact-swallow went two days with no plugin while the API's first job failed
# exit 7 every 30 minutes and this report said nothing. Same marker install.sh
# uses: provisioning.env plus a box token. A self-hosted box is never graded.
# doctor_check_hosted_plugin [provisioning-env] [connectord-env] [plugins-root]
doctor_check_hosted_plugin() {
  local prov="${1:-${FIVEDIVE_PROVISIONING_ENV:-/etc/5dive/provisioning.env}}"
  local tok="${2:-${FIVEDIVE_CONNECTORD_ENV:-/etc/5dive/connectord.env}}"
  local root="${3:-$STATE_DIR/plugins}" key=hosted@5dive-plugins
  [[ -f "$prov" ]] && grep -q '^CONNECTORD_TOKEN=.' "$tok" 2>/dev/null || return 0
  if [[ -e "$root/enabled/$key" ]]; then
    doctor_add plugins hosted ok "$key enabled (first jobs, partner hire, helper tick)"
  elif jq -e --arg k "$key" '.[$k]' "$root/installed.json" >/dev/null 2>&1; then
    doctor_add plugins hosted warn "$key is installed but disabled on this 5dive-built box, so first jobs and 'partner hire' fail here; fix: sudo 5dive plugin enable $key"
  else
    doctor_add plugins hosted error "$key is not installed on this 5dive-built box, so first jobs and 'partner hire' fail here; fix: sudo 5dive plugin marketplace upgrade 5dive-plugins && sudo 5dive plugin add $key --yes"
  fi
}

# DIVE-4522 — the seat-registration gap, made visible.
#
# `plugin add` enables a plugin for the BOX. A `skill` or `mcp` plugin is only
# real once the SEAT's harness loads it, and until DIVE-4522 nothing registered
# it with a seat that already existed. On lodar's canary that state persisted for
# three days across four agents with no surface anywhere that could report it —
# `plugin ls` showed the plugin enabled and "registers: skill", and it was true
# about the box and false about every agent on it.
#
# So this check asks the question the old report could not: for each ENABLED
# seat-facing plugin, which claude seats do NOT carry it? Fixable — `plugin add
# <key> --yes` re-runs the walk (DIVE-4530; before it, both `add` and `upgrade`
# returned at their same-version branch BEFORE the walk, so the remedy this line
# printed was a no-op on every box that already carried the plugin) — but
# deliberately NOT auto-repaired: a seat registration drops privilege and clones
# a marketplace, which is not something `doctor` should do without being asked.
doctor_check_plugin_seat_registration() {
  local rows name type key
  rows=$(plugin_seat_unregistered_rows 2>/dev/null || true)
  # GRADED seats, not registry rows. plugin_seat_graded_rows applies the same
  # filter the walker does (a row whose home is gone is skipped there), so the
  # count in the green line below is the number of seats this check actually
  # measured. Counting every registry row instead made the ok-line claim
  # coverage of seats nothing had looked at — the same sentence this row was
  # filed to delete, one layer out.
  local seats_seen=0
  seats_seen=$(plugin_seat_graded_rows 2>/dev/null | grep -c . || true)
  if [[ -z "$rows" ]]; then
    # Silence here has two very different causes and they must not both read
    # green: no seats at all measures nothing.
    if (( seats_seen == 0 )); then
      doctor_add plugins seat-registration warn \
        "UNKNOWN: no agent seat could be graded (none registered, or none with a home on this box) — nothing was measured"
    else
      doctor_add plugins seat-registration ok \
        "every enabled skill/mcp plugin is carried by all $seats_seen graded seat(s)"
    fi
    return 0
  fi
  local -a missing=()
  while IFS=$'\t' read -r name type key; do
    [[ -n "$name" ]] || continue
    missing+=("$name:$key")
  done <<<"$rows"
  doctor_add plugins seat-registration warn \
    "${#missing[@]} seat/plugin pair(s) NOT registered: ${missing[*]} — those agents cannot load the plugin's skills (a non-claude seat is missing the plugin's instructions section). Fix: sudo 5dive plugin add <plugin>@<marketplace> --yes — at the version the box already has, that fetches nothing, leaves the enabled/ directory untouched, and re-runs the per-seat registration only (so does 'plugin upgrade' at the same version). Do NOT use 'plugin remove' + 'plugin add' to repair this: 'remove' deletes the plugin's enabled directory and any hand-written files in it. By hand it must be a NON-LOGIN shell — /etc/profile.d/5dive-shared-configs.sh exports CLAUDE_CONFIG_DIR for every login shell, so a -lc form reads another user's config and fails with a misleading 'not found in marketplace'" \
    false false
}

# DIVE-4709 — a box-level plugin enable is not a seat-level READ.
#
# doctor already asks "is this plugin registered with every seat?"
# (doctor_check_plugin_seat_registration, DIVE-4522). It does not ask the
# question that killed two customer seats: can that seat READ the box's plugin
# record at all? A seat that cannot has no working plugin VERB — not one — and
# the CLI used to tell it so with "unknown command", which names the wrong
# cause. Measured: `5dive-browser-probe@agent-mp` (box 10) failed 5/5 fires in
# 24h and `@agent-claude-lab` (box 11) 2/2, while the plugin was enabled
# box-wide and every other seat on those boxes probed fine. Nothing anywhere
# surfaced it; the customer-visible connected-sites tile simply never updated,
# and an empty tile reads as "nothing is connected".
#
# The check asserts the OUTCOME (this seat can read the record), not the
# liveness of any unit — a probe unit that exits 0 having probed nothing is the
# same lie one layer up.
#
# doctor_record_probe_as <user> <path> -> READ | BLOCKED | UNMEASURED
#
# Its own seam, so the unit suite grades the verdict logic without two real
# accounts. UNMEASURED exists because of the projects-level rule this check
# would otherwise walk straight into: a privilege drop that the sudoers policy
# DENIES exits non-zero exactly like a real negative, so "BLOCKED" inferred
# from a drop that never ran would report every seat on a hardened box as dead.
# The positive control runs first and its failure is terminal for the arm.
#
# `runuser` before `sudo -u` for the reason _plugin_setup_runner gives: this
# fleet narrows runas on purpose (DIVE-3263), and runuser consults no policy.
doctor_record_probe_as() {
  local user="$1" path="$2"; local -a drop
  if command -v runuser >/dev/null 2>&1; then drop=(runuser -u "$user" --)
  else drop=(sudo -n -u "$user" --); fi
  "${drop[@]}" test -r /etc/passwd >/dev/null 2>&1 || { printf 'UNMEASURED\n'; return 0; }
  if "${drop[@]}" test -r "$path" >/dev/null 2>&1; then printf 'READ\n'; else printf 'BLOCKED\n'; fi
}

# doctor_verb_claiming_plugins <record> — keys of enabled plugins that declare a
# verb. The check is only interesting when something is actually reachable by
# verb; with none, a blinded seat loses nothing yet and the row would be noise.
doctor_verb_claiming_plugins() {
  local rec="$1"
  [[ -r "$rec" ]] || return 0
  jq -r 'to_entries[]
         | select(.value.enabled == true)
         | select((.value.capabilities // []) | index("verb"))
         | .key' "$rec" 2>/dev/null | tr '\n' ' ' | sed 's/ $//'
}

# DIVE-4730 — WHICH repair a blind seat needs is a question about the seat, not
# about the record. DIVE-4709 printed one prescription for every blind seat:
# `gpasswd -a agent-<seat> claude`. That is the repair for DRIFT — a seat that
# belongs in the shared group and fell out of it. Reading the two boxes where
# this check fires (DIVE-4727) found no drift at all. Both blind seats were
# outside the group on purpose or by abandonment:
#
#   sandboxed     DIVE-1033 removes it from the group deliberately, because the
#                 group is what the box's shared credentials are scoped to.
#                 Adding it back does not repair the sandbox, it dissolves it.
#                 Repair: the traverse-only ACL the create path already writes
#                 for /home/claude, on the components of the plugin root that
#                 refuse (DIVE-4730).
#   unregistered  a de-registered seat whose unix account survived — one of the
#                 orphans `doctor --category=registry` already names. Handing a
#                 de-registered account the credentials group is worse than the
#                 blindness. Repair: reap it.
#   otherwise     drift, and DIVE-4709's prescription is right.
#
# Returns "<class>\t<sentence>".
doctor_record_repair_for() {
  local name="$1" rec="$2" grp="${AGENT_SHARED_GROUP:-claude}" tier blockers
  tier="$(agent_tier "$name" 2>/dev/null || printf 'unknown:lookup-failed')"
  blockers="$(plugin_root_traverse_components "$(dirname "$rec")" 2>/dev/null | tr '\n' ' ' | sed 's/ $//')"
  [[ -n "$blockers" ]] || blockers="$(dirname "$rec")"
  case "$tier" in
    sandboxed)
      printf 'sandboxed\tagent-%s is SANDBOXED: it is outside group %s on purpose (DIVE-1033 — that group is what this box'"'"'s shared credentials are scoped to), so do NOT add it back. Grant traverse-only, as root: setfacl -m u:agent-%s:--x %s (reverse: setfacl -x u:agent-%s %s). That is the same grant the create path already writes for /home/claude, and `sudo 5dive doctor --category=plugins --fix` applies it here\n' \
        "$name" "$grp" "$name" "$blockers" "$name" "$blockers" ;;
    unknown:unregistered)
      printf 'orphan\tagent-%s has NO registry entry — it is an orphan account, not a seat, and `agent rm` cannot reach it. Do NOT add it to group %s; reap it instead: sudo 5dive doctor --category=registry --fix (DIVE-4340, destructive — it deletes the account and quarantines the home)\n' \
        "$name" "$grp" ;;
    unknown:*)
      printf 'unmeasured\tagent-%s'"'"'s isolation could not be read from the registry (%s), so which repair it needs is UNKNOWN — a sandboxed seat and a drifted one look identical from here and their repairs are opposites. Read the registry first, then apply one\n' \
        "$name" "${tier#unknown:}" ;;
    *)
      printf 'drift\tagent-%s is a registered %s seat that belongs in group %s and is not in it. Fix, as root: gpasswd -a agent-%s %s; chmod 644 %s; and make every directory above it traversable by that group\n' \
        "$name" "$tier" "$grp" "$name" "$grp" "$rec" ;;
  esac
}

# DIVE-4730 — `agent-*` accounts the registry does not know. The DIVE-4709 check
# graded `plugin_seat_graded_rows`, which is the REGISTRY, so on box 10 it was
# green while that box's one blind seat sat right there: `agent-mp`, blind since
# 2026-09-16, absent from the registry, with a probe timer firing into a journal
# nobody reads. A check whose population cannot contain the case it was written
# for is not evidence about that case. These are graded and reported separately
# — they are a different defect with a different repair.
doctor_record_orphan_candidates() {
  local known line user name
  known=" $(doctor_registry_seat_names) "
  [[ "$known" != "  " ]] || return 0
  while IFS= read -r line; do
    user="${line%%:*}"; name="${user#agent-}"
    [[ -n "$name" ]] || continue
    [[ "$known" == *" $name "* ]] && continue
    printf '%s\n' "$name"
  done < <(doctor_orphan_passwd_users)
}

doctor_check_plugin_record_visibility() {
  local rec; rec="$(_plugin_installed_json)"
  if [[ ! -e "$rec" ]]; then
    doctor_add plugins record-visibility ok \
      "no box plugin record on this host — no seat can be blinded by one"
    return 0
  fi
  local verbs; verbs=$(doctor_verb_claiming_plugins "$rec")
  if [[ -z "$verbs" ]]; then
    doctor_add plugins record-visibility ok \
      "no enabled plugin declares a verb, so no seat depends on reading $rec yet"
    return 0
  fi

  local name type seats=0
  local -a blind=() unmeasured=()
  while IFS=$'\t' read -r name type; do
    [[ -n "$name" ]] || continue
    seats=$((seats+1))
    case "$(doctor_record_probe_as "agent-$name" "$rec")" in
      READ)     ;;
      BLOCKED)  blind+=("$name") ;;
      *)        unmeasured+=("$name") ;;
    esac
  done < <(plugin_seat_graded_rows 2>/dev/null)

  # The other population, graded the same way and reported on its own line.
  local -a orphan_blind=()
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    [[ "$(doctor_record_probe_as "agent-$name" "$rec")" == BLOCKED ]] && orphan_blind+=("$name")
  done < <(doctor_record_orphan_candidates 2>/dev/null)
  if (( ${#orphan_blind[@]} )); then
    doctor_add plugins record-visibility-orphans warn \
      "${#orphan_blind[@]} agent-* account(s) with NO registry entry also cannot read $rec: ${orphan_blind[*]} — their plugin-verb units (a probe timer, a status unit) fail on every fire into a journal nobody reads. This is NOT the seat repair: do not add a de-registered account to ${AGENT_SHARED_GROUP:-claude}. Reap them: sudo 5dive doctor --category=registry --fix (DIVE-4340, destructive)" \
      false false
  fi

  if (( seats == 0 )); then
    doctor_add plugins record-visibility warn \
      "UNKNOWN: no agent seat could be graded (none registered, or none with a home on this box) — nothing was measured, which is not the same as clean"
    return 0
  fi
  if (( ${#blind[@]} )); then
    # DIVE-4730 — the repair is per seat, because the seats are not one
    # population. Apply the sandboxed one under --fix: it is additive,
    # reversible by one `setfacl -x`, idempotent on a seat that already has it,
    # and it is exactly what the create path writes for a seat minted today.
    # The other two classes are NOT auto-healed: `gpasswd -a` changes what a
    # credentials group contains and reaping deletes an account.
    local -a repairs=() healed=()
    local cls sentence
    for name in "${blind[@]}"; do
      IFS=$'\t' read -r cls sentence < <(doctor_record_repair_for "$name" "$rec")
      if (( DOCTOR_REPAIR )) && [[ "$cls" == sandboxed ]] \
         && plugin_root_traverse_grant "agent-$name" "$(dirname "$rec")" >/dev/null 2>&1 \
         && [[ "$(doctor_record_probe_as "agent-$name" "$rec")" == READ ]]; then
        healed+=("$name")
      else
        repairs+=("$sentence")
      fi
    done
    if (( ${#healed[@]} )) && (( ${#repairs[@]} == 0 )); then
      doctor_add plugins record-visibility warn \
        "${#healed[@]} sandboxed seat(s) could not read $rec and were granted traverse-only access in place (${healed[*]}) — every enabled plugin verb ($verbs) is reachable from them now, and they are still outside group ${AGENT_SHARED_GROUP:-claude}. Reverse one with: setfacl -x u:agent-<seat> $(dirname "$rec") (DIVE-4730)" \
        true true
      return 0
    fi
    local healed_clause=""
    (( ${#healed[@]} )) && healed_clause=" (${#healed[@]} sandboxed seat(s) were repaired in place: ${healed[*]})"
    doctor_add plugins record-visibility error \
      "${#blind[@]} of $seats seat(s) cannot read $rec: ${blind[*]} — for those seats EVERY enabled plugin verb ($verbs) is unreachable, so any unit running one fails on every fire and whatever it feeds (a connected-sites tile, a status probe) silently never updates. Reinstalling the plugin does NOT fix this — the plugin is already enabled box-wide. The repair differs per seat and two of the three are NOT group membership: $(printf '%s ' "${repairs[@]}" | sed 's/ $//')${healed_clause}" \
      false false
    return 0
  fi
  if (( ${#unmeasured[@]} )); then
    doctor_add plugins record-visibility warn \
      "UNKNOWN for ${#unmeasured[@]} of $seats seat(s) (${unmeasured[*]}): the privilege drop used to read $rec as that seat did not pass its own positive control, so those seats were not measured — a denied drop and a blinded seat look identical from here. Re-run as root on the box" \
      false false
    return 0
  fi
  doctor_add plugins record-visibility ok \
    "all $seats graded seat(s) can read $rec, so every enabled plugin verb ($verbs) is reachable from each of them"
}

# doctor_mp_list <label> [item...]  — " label a, b", or "" when there are none.
doctor_mp_list() {
  local label="$1"; shift
  (( $# )) || return 0
  local IFS=', '
  printf '%s %s' "$label" "$*"
}

# DIVE-4340 — the registry is the list of agents. Every doctor section that
# wants "each agent" asks HERE, not the /home glob: a directory under /home is
# a leftover as often as it is a seat. Returns space-separated names, or empty
# when the registry cannot be read — and empty means "do not filter", so a
# caller degrades to its old behaviour instead of silently reporting nothing.
doctor_registry_seat_names() {
  local reg
  reg=$(registry_read 2>/dev/null) || return 0
  jq -r '.agents | keys[]' <<<"$reg" 2>/dev/null | tr '\n' ' '
}

# DIVE-7724 — a seat whose ~/.claude is not its own. Every harness keeps the
# app chat's inbox there (~/.claude/channels/dashboard), so a root-owned one
# makes the chat adapter crash on its first mkdir and respawn forever; on
# chill-gorge a Codex seat answered nothing for 14 h and no surface said why.
# --fix hands the dir itself back to the seat (seat_claude_dir_ensure).
doctor_check_seat_claude_dir() {   # doctor_check_seat_claude_dir <registry json>
  local reg="$1" name user d owner bad=() fixed=() left=()
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    user="agent-${name}"; d="${AGENT_HOME_ROOT:-/home}/${user}/.claude"
    [[ -d "$d" && ! -L "$d" ]] || continue
    # DIVE-10445: ~/.claude AND the app chat's dirs under it (channels/...).
    owner=$(seat_chat_path_blocker "$user" "$d") || continue
    [[ -n "$owner" ]] || continue
    [[ "$owner" == .claude:* ]] && bad+=("${name}(${owner#.claude:})") || bad+=("${name}(~/${owner%:*} is ${owner##*:}'s)")
    if (( DOCTOR_REPAIR )) && seat_claude_dir_ensure "$user"; then fixed+=("$name"); else left+=("$name"); fi
  done < <(jq -r '.agents // {} | keys[]' <<<"$reg" 2>/dev/null)
  if (( ${#bad[@]} == 0 )); then
    doctor_add registry seat-claude-dir ok "every seat owns its ~/.claude and its app chat dirs"
  elif (( DOCTOR_REPAIR )) && (( ${#left[@]} == 0 )); then
    doctor_add registry seat-claude-dir ok "gave ${#fixed[@]} seat(s) back their ~/.claude: ${fixed[*]}; restart them so the app chat starts" true true
  else
    doctor_add registry seat-claude-dir error "${#bad[@]} seat(s) do not own their ~/.claude or its app chat dirs, so their app chat cannot start: ${bad[*]}. Fix: sudo 5dive doctor --fix" true false
  fi
}

# DIVE-6382 — a seat the registry says is parked (desiredState=stopped) while
# its unit is active. The pending-restart sweep HOLDS every owed restart for
# such a seat (DIVE-4033) and says so only in the heartbeat log, and with the
# supervisor off nothing else reconciles it: on a customer box one seat ran a
# deleted Claude Code build through every release for 19 days while `agent
# list` said ready and doctor said nothing. Only a person knows which side is
# stale, so this WARNs and names both exits; it never picks one.
# A seat at `stopped` whose unit is down is a real park and is not reported.
doctor_check_parked_running() {
  local reg="$1" n unit marked age owed found=0
  command -v systemctl >/dev/null 2>&1 || return 0
  while IFS= read -r n; do
    [[ -n "$n" ]] || continue
    unit="5dive-agent@${n}.service"
    systemctl is-active --quiet "$unit" 2>/dev/null || continue
    found=$((found + 1))
    owed="no restart owed"
    if declare -F _pending_restart_marked_at >/dev/null 2>&1 \
       && marked=$(_pending_restart_marked_at "$n" 2>/dev/null); then
      age=$(( $(date +%s) - marked )); (( age < 0 )) && age=0
      owed="an update restart has been owed for $(( age / 86400 ))d $(( age % 86400 / 3600 ))h and is HELD"
    fi
    doctor_add registry parked-running warn \
      "agent '$n' is RUNNING but the registry says desiredState=stopped — ${owed}, so it misses every release until reconciled. Reconcile: '5dive agent stop $n' if the park is real, '5dive agent start $n' if the park is stale (the next sweep then bounces it onto the new payload)" false false
  done < <(jq -r '.agents | to_entries[] | select(.value.desiredState == "stopped") | .key' <<<"$reg" 2>/dev/null)
  (( found == 0 )) && doctor_add registry parked-running ok \
    "no seat is parked in the registry while its unit is running"
  return 0
}

# DIVE-4340 — the converse check: an `agent-*` account with no registry entry.
#
# `doctor`'s registry section asserted one direction only — every registry entry
# has a user. On exact-swallow that was 4 for 4 green while 8 orphan accounts sat
# on the same box, each keeping its home and its membership in the shared
# credential group, plus a unit that had been `failed` for three days. Nothing
# looked at the other direction, and once a seat's row is gone `agent rm` refuses
# the name (E_NOT_FOUND) — so the orphans were not merely unreported, they were
# unreachable by any supported command. This check is that command.
#
# Three independent sources, because an orphan does not always leave all three:
#   passwd  — the account itself (and the home it still owns)
#   group   — membership in AGENT_SHARED_GROUP, the credential-scoping group;
#             this is the security-relevant one, so its presence sets `error`
#   units   — a lingering (often `failed`) 5dive-agent@<name>.service
#   routes  — a `5dive route` block the seat published (DIVE-5807)
#
# Each is a function so the unit harness can replace it; none of them may be
# allowed to turn a read failure into a green row (rule 1 of the marketplace
# check applies here too: a source we could not read is UNKNOWN, never "clean").
doctor_orphan_passwd_users() {
  getent passwd 2>/dev/null | awk -F: '$1 ~ /^agent-/ {print $1":"$6}'
}
doctor_orphan_group_members() {
  getent group "${AGENT_SHARED_GROUP:-claude}" 2>/dev/null \
    | awk -F: '{print $4}' | tr ',' '\n' | grep '^agent-' || true
}
doctor_orphan_units() {
  systemctl list-units --all --no-legend --plain '5dive-agent@*.service' 2>/dev/null \
    | awk '{print $1" "$4}'
}
# DIVE-5807: a fourth source. A `5dive route` block names the seat that added it
# (by=<name>), and a removal that never reached it left the seat's app public
# after the seat was gone (divine-owl, hello.<box>). root and claude are the
# privileged publishers, not seats.
doctor_orphan_routes() {
  declare -F _route_list_lines >/dev/null 2>&1 || return 0
  _route_list_lines 2>/dev/null | awk '$3 != "" && $3 != "root" && $3 != "claude" {print $3}' | sort -u
}

# doctor_collect_orphan_seats <known-names>
#
# DIVE-4340 (iteration 2). The three sources are read HERE and only here, so
# that a caller can ask the same question twice — before a --fix and after it.
# The first delivery asked it once and then verified the repair with `id -u`,
# which can only see the passwd class: a group-only or unit-only orphan was
# reported correctly and then pronounced reaped while it was still there. That
# is the row's own bug (a green verdict taken from the command's exit path
# rather than from the state of the box) reproduced one layer up, so the
# re-read is not an optimisation — it is the check.
#
# Prints one TAB-separated `name<TAB>markers<TAB>home` line per orphan, sorted.
# Empty output means no orphan in ANY of the three sources.
doctor_collect_orphan_seats() {
  local known="$1"
  local -A orphan=() orphan_home=()
  local line user home nm state unit
  _is_known() { local n="$1" k; while IFS= read -r k; do [[ "$k" == "$n" ]] && return 0; done <<<"$known"; return 1; }

  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -n "$line" ]] || continue
    user="${line%%:*}"; home="${line#*:}"; nm="${user#agent-}"
    _is_known "$nm" && continue
    orphan["$nm"]="${orphan[$nm]:+${orphan[$nm]},}user"
    [[ -n "$home" && "$home" != "$user" && -d "$home" ]] && orphan_home["$nm"]="$home"
  done < <(doctor_orphan_passwd_users)

  while IFS= read -r user || [[ -n "$user" ]]; do
    [[ -n "$user" ]] || continue
    nm="${user#agent-}"
    _is_known "$nm" && continue
    orphan["$nm"]="${orphan[$nm]:+${orphan[$nm]},}group"
  done < <(doctor_orphan_group_members)

  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -n "$line" ]] || continue
    unit="${line%% *}"; state="${line##* }"
    nm="${unit#5dive-agent@}"; nm="${nm%.service}"
    [[ -n "$nm" && "$nm" != "$unit" ]] || continue
    _is_known "$nm" && continue
    orphan["$nm"]="${orphan[$nm]:+${orphan[$nm]},}unit:${state}"
  done < <(doctor_orphan_units)

  while IFS= read -r nm || [[ -n "$nm" ]]; do
    [[ -n "$nm" ]] || continue
    _is_known "$nm" && continue
    orphan["$nm"]="${orphan[$nm]:+${orphan[$nm]},}route"
  done < <(doctor_orphan_routes)

  unset -f _is_known
  (( ${#orphan[@]} == 0 )) && return 0
  for nm in $(printf '%s\n' "${!orphan[@]}" | sort); do
    printf '%s\t%s\t%s\n' "$nm" "${orphan[$nm]}" "${orphan_home[$nm]:-}"
  done
}

# doctor_orphan_render <rows...>  ->  "name(markers, home <path>), name(...)"
#
# The home is IN the message because it is the half of the finding an operator
# can act on: "cris(user,group)" tells them a name, "home /home/agent-cris"
# tells them what is still sitting on the disk. (It was collected and dropped
# on the floor in iteration 1 — shellcheck SC2034 caught it as dead, and it was
# also the missing sentence.)
doctor_orphan_render() {
  local row nm markers home out=""
  for row in "$@"; do
    nm="${row%%$'\t'*}"; markers="${row#*$'\t'}"; home="${markers#*$'\t'}"; markers="${markers%%$'\t'*}"
    out+="${out:+, }${nm}(${markers}"
    [[ -n "$home" ]] && out+=", home ${home}"
    out+=")"
  done
  printf '%s' "$out"
}

# doctor_check_orphan_seats [want_fix]
doctor_check_orphan_seats() {
  local want_fix="${1:-0}"
  local reg
  reg=$(registry_read 2>/dev/null) || reg=""
  if [[ -z "$reg" ]] || ! jq -e '.agents' >/dev/null 2>&1 <<<"$reg"; then
    doctor_add registry orphan-seats warn \
      "UNKNOWN: the registry is unreadable, so agent-* accounts cannot be graded against it — nothing was measured, which is not the same as clean"
    return 0
  fi

  local known
  known=$(jq -r '.agents | keys[]' <<<"$reg" 2>/dev/null)

  local -a rows=()
  mapfile -t rows < <(doctor_collect_orphan_seats "$known")

  if (( ${#rows[@]} == 0 )); then
    doctor_add registry orphan-seats ok \
      "no orphan agent-* account, group member or unit — every OS seat on this box has a registry entry"
    return 0
  fi

  # Severity is keyed to CONSEQUENCE. An account still inside the credential
  # group is a security-hygiene defect (that group is what the shared
  # credentials are scoped to); a lone stale unit is untidy.
  local row nm markers n grp_count=0 names
  for row in "${rows[@]}"; do
    markers="${row#*$'\t'}"; markers="${markers%%$'\t'*}"
    [[ "$markers" == *group* ]] && grp_count=$((grp_count+1))
  done
  names=$(doctor_orphan_render "${rows[@]}")
  n=${#rows[@]}

  if (( want_fix )); then
    for row in "${rows[@]}"; do
      nm="${row%%$'\t'*}"
      # Same teardown the supported removal path runs, in the same order:
      # stop + disable the unit, clear its residual failed state, drop the
      # systemd env + channel secrets, then delete the user and QUARANTINE the
      # home (never delete it — DIVE-2138's decision, unchanged here).
      systemctl disable --now "5dive-agent@${nm}.service" >/dev/null 2>&1 || true
      systemctl reset-failed "5dive-agent@${nm}.service" >/dev/null 2>&1 || true
      rm -f "${ENV_DIR}/${nm}.env" "${ENV_DIR}/${nm}-auth.env" 2>/dev/null || true
      if declare -F delete_agent_user >/dev/null 2>&1; then
        _RM_HOME_DISPOSITION="absent"; _RM_USER_DISPOSITION="absent"
        delete_agent_user "$nm" 0 >/dev/null 2>&1 || true
      fi
    done

    # THE VERDICT IS THE RE-READ, not any exit code above. Whatever the teardown
    # returned, the only question is whether the same three sources still name
    # the seat — a survivor in ANY of them (passwd, credential group, unit) is a
    # survivor, and `id -u` can see exactly one of those three.
    local -a left=()
    mapfile -t left < <(doctor_collect_orphan_seats "$known")
    if (( ${#left[@]} == 0 )); then
      doctor_add registry orphan-seats ok \
        "reaped $n orphan seat(s): $names — re-read of passwd, group ${AGENT_SHARED_GROUP:-claude}, the 5dive-agent@ units and the routes finds none of them left; homes quarantined under ${REAPED_DIR:-/home/.5dive-reaped}" true true
      return 0
    fi
    local left_names left_grp=0
    for row in "${left[@]}"; do
      markers="${row#*$'\t'}"; markers="${markers%%$'\t'*}"
      [[ "$markers" == *group* ]] && left_grp=$((left_grp+1))
    done
    left_names=$(doctor_orphan_render "${left[@]}")
    local left_clause=""
    (( left_grp > 0 )) && left_clause=" — ${left_grp} of them STILL in group ${AGENT_SHARED_GROUP:-claude}, the group this box shares its credentials through"
    doctor_add registry orphan-seats error \
      "could not reap ${#left[@]} of $n orphan seat(s); still present after the teardown: ${left_names}${left_clause}. Rerun as root (sudo 5dive doctor --category=registry --fix); the audit log carries the reason per account" true false
    return 0
  fi

  local sev=warn grp_clause=""
  if (( grp_count > 0 )); then
    sev=error
    grp_clause=" — ${grp_count} still in group ${AGENT_SHARED_GROUP:-claude}, the group this box shares its credentials through"
  fi
  doctor_add registry orphan-seats "$sev" \
    "$n agent-* seat(s) exist on the box with NO registry entry: ${names}${grp_clause}. 'agent rm' cannot reach them (the registry row is already gone); run with --fix to delete the accounts, clear the units and quarantine their homes (DIVE-4340)" true false
}

# doctor_check_journal_seats — DIVE-5805. Group systemd-journal reads the whole
# system journal, which holds every argv and preserved variable sudo has ever
# logged, values included. No agent-* seat may be a member. --fix takes them
# out (the same helper the heartbeat's posture pass runs every tick); a seat
# that is running keeps the read until its unit restarts, so the message says
# so rather than reporting the box clean.
doctor_check_journal_seats() {
  local members
  members=$(journal_seat_members | tr '\n' ' ' | sed 's/ $//')
  if [[ -z "$members" ]]; then
    doctor_add host journal-seats ok "no agent seat is in group ${JOURNAL_GROUP} — seats read only their own logs"
    return 0
  fi
  if (( DOCTOR_REPAIR )); then
    if journal_seats_drop; then
      doctor_add host journal-seats ok "removed ${members} from group ${JOURNAL_GROUP}; a seat that is running keeps the read until its next restart" true true
    else
      doctor_add host journal-seats error "could not remove every seat from group ${JOURNAL_GROUP} (still: $(journal_seat_members | tr '\n' ' ')) — each can read every secret sudo has logged" true false
    fi
    return 0
  fi
  doctor_add host journal-seats error "${members} in group ${JOURNAL_GROUP}: each can read the whole system journal, including every key sudo has logged; fix: sudo 5dive doctor --fix" true false
}

# doctor_check_tool_keys_reach — DIVE-10050. tools.sh is how every agent gets
# the keys the owner saves in Settings > Tools (BASH_ENV). Root reads it no
# matter what, so `sudo 5dive tool ls` says connected while the agents, who
# cannot enter a 700 connectors dir, get nothing and say "not connected". This
# check asks AS EACH non-sandboxed seat (sandboxed ones are outside group
# claude on purpose) and names the first path part that stops it. --fix runs
# the same reopen the root heartbeat runs, then asks again.
_doctor_test_as() { runuser -u "$1" -- test "$2" "$3" 2>/dev/null; }
_doctor_path_desc() { stat -c '%a %U:%G' "$1" 2>/dev/null; }
_doctor_seat_reach_blocker() {   # <user> <file>: first unreadable part, or empty
  local u="$1" f="$2" p="" part rest
  rest="${f#/}"
  while [[ -n "$rest" ]]; do
    part="${rest%%/*}"; [[ "$rest" == */* ]] && rest="${rest#*/}" || rest=""
    p+="/$part"
    if [[ -n "$rest" ]]; then
      _doctor_test_as "$u" -x "$p" || { printf '%s' "$p"; return 0; }
    else
      _doctor_test_as "$u" -r "$p" || printf '%s' "$p"
    fi
  done
}
_doctor_tool_keys_blocked() {    # <file> [<registry json>] — "agent-x: /path (mode o:g)" per blocked seat
  local f="$1" reg="${2:-}" name iso u b
  [[ -n "$reg" ]] || reg=$(registry_read 2>/dev/null) || return 0
  while IFS=$'\t' read -r name iso; do
    [[ -n "$name" && "$iso" != sandboxed ]] || continue
    u="agent-${name}"
    _sp_user_exists "$u" || continue
    b=$(_doctor_seat_reach_blocker "$u" "$f")
    [[ -z "$b" ]] || printf '%s: %s (%s)\n' "$u" "$b" "$(_doctor_path_desc "$b")"
  done < <(jq -r '.agents // {} | to_entries[] | [.key, (.value.isolation // "standard")] | @tsv' <<<"$reg" 2>/dev/null)
}
doctor_check_tool_keys_reach() {
  local f b list
  f="$(_sp_connectors_dir)/tools.sh"
  if (( EUID != 0 )); then
    b=$(connectors_reach_blocker "$f")
    if [[ -n "$b" ]]; then
      doctor_add host tool-keys-reach error "this agent cannot read the tool keys saved in Settings > Tools: $b is closed to it ($(_doctor_path_desc "$b")), so it will say a connected tool is not connected; fix: sudo 5dive doctor --fix" true false
    else
      doctor_add host tool-keys-reach ok "this agent can read the saved tool keys (or none are saved)"
    fi
    return 0
  fi
  [[ -f "$f" ]] || { doctor_add host tool-keys-reach ok "no tool keys saved on this box"; return 0; }
  list=$(_doctor_tool_keys_blocked "$f" "${1:-}")
  if [[ -z "$list" ]]; then
    doctor_add host tool-keys-reach ok "every non-sandboxed agent can read the saved tool keys"
    return 0
  fi
  if (( DOCTOR_REPAIR )); then
    connectors_reach_reconcile >/dev/null 2>&1
    local after; after=$(_doctor_tool_keys_blocked "$f" "${1:-}")
    if [[ -z "$after" ]]; then
      doctor_add host tool-keys-reach ok "reopened the tool keys to every agent (was blocked: $(tr '\n' ';' <<<"$list" | sed 's/;$//')); an agent's next command picks the keys up" true true
    else
      doctor_add host tool-keys-reach error "still blocked after the fix: $(tr '\n' ';' <<<"$after" | sed 's/;$//')" true false
    fi
    return 0
  fi
  doctor_add host tool-keys-reach error "$(grep -c . <<<"$list") agent(s) cannot read the tool keys saved in Settings > Tools, so they say a connected tool is not connected: $(tr '\n' ';' <<<"$list" | sed 's/;$//'); fix: sudo 5dive doctor --fix" true false
}

# doctor_check_reaped_homes [dir]
#
# DIVE-2138 quarantines a removed agent's home under REAPED_DIR instead of
# deleting it: the home can hold credentials (auth.json, credentials.toml,
# channel .env) an operator still wants, and delete is not the moment to make
# that call irreversibly. DIVE-2165 is lodar's decision on what happens next —
# option B: no TTL, stay operator-managed forever, but STOP being invisible
# (root:root 0700 means it never shows up in a normal `ls`). This check is
# that visibility, and nothing else: count + oldest age, never a size (`du`
# here would slow the periodic `doctor --json` poll the same way the
# worktree-residue check below avoids it), and it never deletes anything.
doctor_check_reaped_homes() {
  local dir="${1:-$REAPED_DIR}"
  if [[ ! -e "$dir" ]]; then
    doctor_add host reaped-homes ok "$dir does not exist — no quarantined agent homes"
    return 0
  fi
  if [[ ! -d "$dir" || -L "$dir" ]]; then
    doctor_add host reaped-homes error \
      "$dir exists but is not a real directory — quarantine (DIVE-2138) cannot land there; a later \`agent rm\` will warn and leave the home in place"
    return 0
  fi

  local mode
  mode=$(stat -c '%a' "$dir" 2>/dev/null) || mode="unknown"
  if [[ "$mode" != "700" ]]; then
    doctor_add host reaped-homes warn \
      "$dir is mode $mode, not 700 — quarantined homes here can hold credentials (auth.json, credentials.toml, channel .env) and must not be group/world-readable"
  fi

  local n=0 oldest_ts=0 oldest_name="" entry ts
  while IFS= read -r entry; do
    [[ -n "$entry" ]] || continue
    n=$((n + 1))
    ts=$(stat -c '%Y' "$entry" 2>/dev/null || echo 0)
    if (( oldest_ts == 0 || ts < oldest_ts )); then
      oldest_ts=$ts
      oldest_name=$(basename "$entry")
    fi
  done < <(find "$dir" -mindepth 1 -maxdepth 1 2>/dev/null)

  if (( n == 0 )); then
    doctor_add host reaped-homes ok "$dir exists, 0 quarantined agent homes"
    return 0
  fi

  local days=$(( ($(date +%s) - oldest_ts) / 86400 ))
  doctor_add host reaped-homes ok \
    "$n quarantined agent home(s) under $dir, oldest is ${oldest_name} (~${days}d old) — operator-managed by design (DIVE-2165, no TTL); delete by hand once you're sure: sudo rm -rf $dir/<name>"
}

# --- caps: the per-seat capability probe (DIVE-3076) ------------------------
#
# WHAT THIS ANSWERS, AND WHY IT IS NOT A DOC. DIVE-3017: a seat declined to
# grade two items on the stated ground that it had no authenticated remote path,
# citing three true observations — https `git ls-remote` prompts, `gh auth
# status` is logged out, `/home/claude/.ssh/id_ed25519` is Permission denied.
# The conclusion was still false for four of nine seats: `sudo -u claude gh auth
# status` is logged in. Two seats spent a round trip each on a capability
# question, and a verifier nearly handed a grade back to the maker — the exact
# outcome the independence rule exists to prevent.
#
# The failure class is AN AGENT FORMING A FALSE BELIEF ABOUT ITS OWN
# CAPABILITY. A wiki page cannot close that: a page only reaches the agent who
# thinks to look it up, and the whole defect is believing there is nothing to
# look up. So the answer has to be DERIVED, per seat, by a command the seat
# already runs.
#
# AND IT IS NOT UNIFORM — this is the part that makes a documented answer worse
# than none. Measured across the live fleet 2026-08-09 (olivia,
# community/wiki/sudo-u-claude-is-per-seat-and-the-registry-already-measured-it.md):
#
#   olivia, main, dev, community      -> `sudo -u claude id -un` prints claude
#   dev2, dev3, main2, quinn, codex   -> sudo: a password is required
#
# Publishing "just use sudo -u claude" fixes a false negative for four seats and
# MINTS A FALSE POSITIVE FOR FIVE. A confident YES on a seat with no path is the
# one output this probe must never produce, which is what the negative arm of
# caps_probe_unit.sh grades (with a reason string, not an absence).
#
# WE DO NOT MEASURE THIS AFRESH. `agent_sudo_grant`'s `runas` field already
# predicted all nine results above with zero misses, because it is the same
# fact: `runas: any` means the sudoers entry permits an arbitrary runas target,
# `runas: root` means root ONLY. Note that isolation is the WRONG field to key
# on — two seats can both be `isolation: admin` and differ here, since `root-all`
# implies beyond-admin and `cli-root` does not.
#
# BOTH ARMS ARE REQUIRED. `runas: any` says the uid switch is PERMITTED. It says
# nothing about whether the claude uid's `gh` token is still valid or still
# scoped, so the account and scopes are read off a LIVE call and never off a
# cached string. A permitted switch onto a dead token is the one genuinely
# check-shaped state here, and it is the only one that files a row.
#
# WHY THIS IS A REPORT AND NOT A PILE OF CHECKS (the DIVE-2328 lesson, applied
# rather than re-learned): the dashboard renders `severity == "ok"` rows as
# PASSED CHECKS in green. `github:write NO` is a correct, permanent, by-design
# state on every seat — as a passing check it asserts a health nobody claimed,
# and as a `warn` it would light up half the fleet forever for being configured
# the way it is meant to be. Capability facts ride ALONGSIDE the checks in
# `capabilities`, exactly as env_overrides does, and touch no count.

# Seam 1 — WHICH SEAT IS ASKING. `doctor` is require_root, so `id -un` is always
# `root` and answers the wrong question; the seat is the REAL sudo caller. Empty
# means the caller is not an agent seat (a human, or cron, invoking as root
# directly), which is a different answer and not a failure. $SUDO_USER is
# forgeable by anyone who can set an env var, so this must never feed
# AUTHORIZATION — a seat that lies here gets a capability report for another
# seat, which grants it nothing it did not already have.
doctor_caps_seat() {
  local s="${SUDO_USER:-}"
  [[ "$s" == agent-* ]] && printf '%s' "$s"
  return 0
}

# Seam 2 — THE MEASURED GRANT for a seat, as `class|runas`. Wraps
# agent_sudo_grant (which fails closed to `unknown|-`) so the harness can drive
# the derivation without a sudoers fixture for every case.
doctor_caps_runas() {
  local g rest
  g=$(agent_sudo_grant "$1" 2>/dev/null) || g="unknown|-|0"
  [[ -n "$g" ]] || g="unknown|-|0"
  rest="${g#*|}"
  printf '%s|%s' "${g%%|*}" "${rest%%|*}"
}

# Seam 3 — THE LIVE TOKEN PROBE. Echoes `account<TAB>scopes` and returns 0 only
# when the claude uid answers as an authenticated gh. `sudo -n` so a seat
# without the grant is refused immediately instead of blocking doctor on a
# password prompt. Failure text is returned on stdout too (rc says which it is),
# because "permitted but the token is dead" has to name what went wrong.
doctor_caps_gh_probe() {
  local out acct scopes
  if ! out=$(sudo -n -u claude gh auth status 2>&1); then
    printf '%s' "$(printf '%s\n' "$out" | grep -v '^[[:space:]]*$' | head -1)"
    return 1
  fi
  acct=$(printf '%s\n' "$out" | sed -n 's/.*account \([^ ]*\).*/\1/p' | head -1)
  scopes=$(printf '%s\n' "$out" | sed -n "s/.*[Tt]oken scopes: *//p" | head -1)
  scopes="${scopes//\'/}"
  printf '%s\t%s' "${acct:-unknown}" "${scopes:-none reported}"
  return 0
}

# doctor_build_caps — SETS $DOCTOR_CAPS; writes NOTHING to stdout. Files at
# most ONE check (the dead-token case); everything else is a fact about how this
# box is configured.
#
# THE RETURN CHANNEL IS A GLOBAL ON PURPOSE, and the first cut got this wrong in
# a way that only the harness saw. Written as `DOCTOR_CAPS=$(doctor_build_caps)`
# it reads fine and the report is correct — but a command substitution is a
# SUBSHELL, so the one thing here that is not a report, the `doctor_add` warn for
# a permitted-but-dead token, was appended to a copy of DOCTOR_CHECKS that died
# with the subshell. The report a reader sees would have been right while the
# check row that makes the dead path VISIBLE in --json silently never existed.
# A function that both emits a value and mutates accumulator state cannot be
# called by substitution; this one therefore emits no value at all.
doctor_build_caps() {
  local seat class runas probe read_state read_detail write_detail seat_label

  seat=$(doctor_caps_seat)
  if [[ -n "$seat" ]]; then
    local cr; cr=$(doctor_caps_runas "$seat")
    class="${cr%%|*}"; runas="${cr#*|}"
    seat_label="${seat#agent-} (sudo grant ${class}, runas ${runas})"
  else
    # Not an agent seat: the caller reached root directly, so the uid switch is
    # not in question. Reported as its own state rather than folded into `any`,
    # so nobody reads a human's YES as a statement about their seat.
    class="not-an-agent-seat"; runas="any"
    seat_label="${SUDO_USER:-root} — not an agent seat; this is the ROOT caller's answer, not a seat's"
  fi

  write_detail='push identity is per-seat and the claude-uid borrow is RETIRED for the push class (DIVE-3017) — this report is NOT permission to reopen it. Delegated route: `5dive push` (brokered, gated).'

  if [[ "$runas" != "any" ]]; then
    # THE NEGATIVE ARM. The reason is load-bearing: without it a reader on a
    # cli-root seat goes hunting for a password that does not exist.
    read_state="NO"
    read_detail="this seat's sudo grant is ${class}: root only, not arbitrary uids — there is no \`sudo -u claude\` path from here, and no password will make one. Route the read to a seat with runas=any (\`5dive agent list --json | jq -r '.data[]|select(.sudo.runas==\"any\")|.name'\`)."
  elif probe=$(doctor_caps_gh_probe); then
    read_state="YES"
    read_detail="via \`sudo -u claude gh\` (account ${probe%%$'\t'*}, scopes ${probe#*$'\t'}). A READ of a build product under a shared token mints nothing and authors nothing — verifier independence attaches to accepting a maker's CLAIM, not to whose credential opened the file."
  else
    read_state="NO"
    read_detail="\`sudo -u claude\` is permitted here (runas any) but gh is not usable as that uid: ${probe:-no output}"
    # The one genuinely check-shaped state: the fleet-wide read path is
    # advertised and dead. Every seat that trusts the advertisement is about to
    # burn a round trip discovering this.
    doctor_add caps github-read-token warn \
      "the claude-uid read path is permitted from this seat but its gh token is not usable: ${probe:-no output} — re-auth as claude (sudo -u claude gh auth login) or the fleet's documented CI-read route is dead"
  fi

  DOCTOR_CAPS=$(jq -cn \
    --arg seat "$seat_label" --arg class "$class" --arg runas "$runas" \
    --arg rstate "$read_state" --arg rdetail "$read_detail" --arg wdetail "$write_detail" \
    '{seat: $seat, sudoGrant: $class, runas: $runas,
      "github:read":  {state: $rstate, detail: $rdetail},
      "github:write": {state: "NO",    detail: $wdetail}}')
  return 0
}

# ── openclaw model-pin re-grade (DIVE-3457) ────────────────────────────────
#
# WHY THIS EXISTS. An OPENCLAW_PROVIDER_MODEL row is graded against
# `openclaw models list --provider <native> --plain` AT THE MOMENT THE ROW IS
# WRITTEN (that is the rule in the header; DIVE-3184 is a worked example of
# following it). Nothing re-checks it afterwards. The installed openclaw then
# upgrades underneath the row, and the already-written pin in a seat's
# openclaw.json is never rewritten. So a pin that has stopped resolving is a
# DATED OBSERVATION GONE STALE, not a bad write — and it is BYTE-IDENTICAL at
# the file level to one that still resolves, dying at the same place with the
# same 401 (community/wiki/an-unconfigured-model-authenticates-against-the-
# wrong-provider.md: the error names auth and hides provider selection).
#
# WHY IT IS NOT IN THE DEFAULT SWEEP, and why it is not a create-time probe.
# Each provider costs a full openclaw process: measured 5.8s for one
# `--provider minimax --plain` on this host, so the seven catalog rows are ~40s.
# The dashboard polls `doctor --json`, and `selfcheck_cred_reached_agent` re-runs
# continuously on the agent-list health rail — paying 40s there buys nothing,
# because the answer cannot change between runs on a fixed openclaw build
# (dev2 + quinn, DIVE-3442). So this is its OWN opt-in category: it runs from
# `doctor --category=models`, on a schedule or right after an openclaw upgrade,
# and never from a bare `doctor`.
#
# WHY THE CONTROLS ARE PART OF THE CHECK AND NOT PART OF THE TEST. On the
# version the rows were graded against, every row resolves — so an all-green run
# proves only that the probe RETURNED. Two controls run first, every time, and
# their failure SUPPRESSES the verdict rather than colouring it:
#
#   non-vacuity  the control provider's list must be non-empty. `models list`
#                prints "No models found." at EXIT 0 for a provider it does not
#                enumerate AND for a provider spelled wrong (DIVE-3184 measured
#                those two byte-identical), so an openclaw that answers nothing
#                for everything would otherwise report all seven pins STALE —
#                the false ALARM, the mirror of the false green.
#   discrimination  a sentinel id known ABSENT must MISS. openai carries no
#                gpt-4 family at all on 2026.7.1-2 (20 ids, starting at gpt-5.3
#                — DIVE-2631), while models.dev still lists gpt-4o as present,
#                which is exactly why it is the sentinel: it is a live id
#                somewhere else and absent HERE. If it hits, the matcher is
#                looser than an exact id comparison and every green below is
#                worthless.
#
# The oracle is one-sided in the other direction too, and this check inherits
# that: a HIT is authoritative, a MISS on a provider whose whole list is empty
# says nothing (DIVE-3130/3184 — zai, qwen and huggingface enumerate nothing and
# are deliberately unpinned). A pin under an EMPTY list is therefore reported
# `warn` NO-ORACLE, never `error` stale.

OPENCLAW_PIN_CONTROL_PROVIDER="openai"
OPENCLAW_PIN_CONTROL_ABSENT="openai/gpt-4o"

# openclaw_catalog_ids and OPENCLAW_PIN_NODE_BIN are in lib/models.sh: the model
# mover in cmd_agent.sh reads the same list (DIVE-11709).

# openclaw_written_pins — every ALREADY-WRITTEN model pin on this box, one
# `<path>\t<pin>` row per line. These are the rows the catalog table cannot
# speak for: `_apply_byo_openclaw` validates at WRITE time and the write already
# happened, DIVE-3442's push is a faithful copy of an already-graded value, and
# the boot seed re-syncs whatever is there. Three shapes hold one:
#   shared   /home/claude/.openclaw/openclaw.json
#   profile  <auth-profiles>/<name>/openclaw/.openclaw/openclaw.json  (HOME redirect)
#   seat     /home/agent-*/.openclaw/openclaw.json  (start-time sync target)
openclaw_written_pins() {
  local f pin
  for f in /home/claude/.openclaw/openclaw.json \
           "${AUTH_PROFILES_DIR}"/*/openclaw/.openclaw/openclaw.json \
           /home/agent-*/.openclaw/openclaw.json; do
    [[ -f "$f" ]] || continue
    pin=$(jq -r '.agents.defaults.model.primary // empty' "$f" 2>/dev/null) || continue
    [[ -n "$pin" ]] || continue
    printf '%s\t%s\n' "$f" "$pin"
  done
}

# doctor_check_openclaw_model_pins — re-grade catalog rows AND written pins
# against the INSTALLED catalog. Adds its own checks via doctor_add.
doctor_check_openclaw_model_pins() {
  local bin="${TYPE_BIN[openclaw]:-}"
  local node="$OPENCLAW_PIN_NODE_BIN"
  if [[ -z "$bin" || ! -x "$node" || ! -x "$bin" ]]; then
    doctor_add models openclaw-runtime warn \
      "openclaw is not installed here, so no pin was graded — this is a NOT-MEASURED, not a clean bill of health (install: 5dive agent install openclaw --upgrade)"
    return 0
  fi

  local version
  version=$(sudo -u claude -H env HOME=/home/claude PATH=/home/claude/.local/bin:/usr/bin:/bin \
    "$node" "$bin" --version 2>/dev/null | head -1)
  [[ -n "$version" ]] || version="unknown"

  # ── controls, before any verdict ────────────────────────────────────────
  local ctl_ids ctl_n
  ctl_ids=$(openclaw_catalog_ids "$OPENCLAW_PIN_CONTROL_PROVIDER")
  ctl_n=$(grep -c . <<<"${ctl_ids}" 2>/dev/null || printf 0)
  [[ -n "$ctl_ids" ]] || ctl_n=0
  if (( ctl_n == 0 )); then
    doctor_add models openclaw-pin-control error \
      "non-vacuity control FAILED: '$OPENCLAW_PIN_CONTROL_PROVIDER' enumerates 0 ids on $version, so the probe cannot tell a stale pin from a silent catalog — NO pin was graded this run (a verdict here would have called every pin stale)"
    return 0
  fi
  if grep -qxF "$OPENCLAW_PIN_CONTROL_ABSENT" <<<"$ctl_ids"; then
    doctor_add models openclaw-pin-control error \
      "discrimination control FAILED: sentinel '$OPENCLAW_PIN_CONTROL_ABSENT' is supposed to be ABSENT from '$OPENCLAW_PIN_CONTROL_PROVIDER' on this build and it MATCHED — the matcher is looser than an exact id comparison, so NO pin was graded this run"
    return 0
  fi
  doctor_add models openclaw-pin-control ok \
    "controls passed on $version: '$OPENCLAW_PIN_CONTROL_PROVIDER' enumerates $ctl_n ids (non-vacuity) and absent sentinel '$OPENCLAW_PIN_CONTROL_ABSENT' did not match (discrimination)"

  # ── catalog rows ────────────────────────────────────────────────────────
  # `rows` is counted in the loop rather than read as ${#OPENCLAW_PROVIDER_MODEL[@]}
  # in the summary line. That was forced (DIVE-3457, quinn iteration 1): arm G of
  # tests/local_array_unbound_default_unit.sh resolved every such read against a
  # creation earlier in the SAME function, so a file-scope `declare -A` in
  # src/header.sh could never satisfy it and the read red a guard with no defect
  # behind it. DIVE-3471 taught the resolver to accept a file-scope creation in
  # any sourced src file, so the read is no longer barred here — the loop count
  # simply stays, because rewriting a shipped, working summary line to exercise
  # the new capability buys nothing.
  local canonical native pin ids n stale=0 noracle=0 graded=0 rows=0
  for canonical in $(printf '%s\n' "${!OPENCLAW_PROVIDER_MODEL[@]}" | sort); do
    rows=$((rows + 1))
    pin="${OPENCLAW_PROVIDER_MODEL[$canonical]}"
    native="${OPENCLAW_PROVIDER_ID[$canonical]:-$canonical}"
    ids=$(openclaw_catalog_ids "$native")
    n=$(grep -c . <<<"${ids}" 2>/dev/null || printf 0)
    [[ -n "$ids" ]] || n=0
    if (( n == 0 )); then
      noracle=$((noracle + 1))
      doctor_add models "openclaw-row-${canonical}" warn \
        "NO ORACLE: '$native' enumerates nothing on $version, so pin '$pin' is neither confirmed nor refuted — an unenumerated namespace is not a proof of unroutability (DIVE-3130/3184). Do not delete the row on this."
    elif grep -qxF "$pin" <<<"$ids"; then
      graded=$((graded + 1))
      doctor_add models "openclaw-row-${canonical}" ok \
        "pin '$pin' still resolves on $version ($n ids in '$native')"
    else
      stale=$((stale + 1))
      doctor_add models "openclaw-row-${canonical}" error \
        "STALE PIN: '$pin' is ABSENT from '$native' on $version ($n ids). Every new openclaw seat on provider '$canonical' will be created with an id this build cannot resolve, report AUTH ok, and 401. Re-grade and edit OPENCLAW_PROVIDER_MODEL[$canonical] in src/header.sh: openclaw models list --provider $native --plain"
    fi
  done

  # ── already-written pins ────────────────────────────────────────────────
  local line path wpin wnative wids wn wrote=0
  while IFS=$'\t' read -r path wpin; do
    [[ -n "$path" ]] || continue
    wrote=$((wrote + 1))
    wnative="${wpin%%/*}"
    wids=$(openclaw_catalog_ids "$wnative")
    wn=$(grep -c . <<<"${wids}" 2>/dev/null || printf 0)
    [[ -n "$wids" ]] || wn=0
    if (( wn == 0 )); then
      doctor_add models "openclaw-written-${wrote}" warn \
        "NO ORACLE for written pin '$wpin' in $path: provider '$wnative' enumerates nothing on $version"
    elif grep -qxF "$wpin" <<<"$wids"; then
      doctor_add models "openclaw-written-${wrote}" ok \
        "written pin '$wpin' still resolves on $version ($path)"
    else
      doctor_add models "openclaw-written-${wrote}" error \
        "STALE WRITTEN PIN: '$wpin' in $path is ABSENT from '$wnative' on $version ($wn ids). This seat is already on disk — nothing rewrites it, so it will 401 on every message while reporting AUTH ok. Repair: sudo -u claude -H env HOME=$(dirname "$(dirname "$path")") PATH=/home/claude/.local/bin:/usr/bin:/bin $node $bin config set agents.defaults.model.primary <graded-id>"
    fi
  done < <(openclaw_written_pins)

  doctor_add models openclaw-pin-summary \
    "$( (( stale > 0 )) && printf error || printf ok )" \
    "graded ${graded}/${rows} catalog rows + ${wrote} written pin(s) against installed openclaw $version — ${stale} stale, ${noracle} no-oracle"
  return 0
}

# doctor_seat_claude_pid <agent-name> <user> — echo the PID of the seat's
# persistent claude session, or nothing. Prints ONE pid on stdout; never fails
# the caller (all pipelines end `|| true` for `set -euo pipefail`).
#
# DIVE-3958. The two callers below used to pick it as the longest-`etimes`
# `pgrep -u "$user" -f 'claude'` match. Two independent defects made that select
# a process the --repair restart can never reach:
#   1. `-f` matches the full ARGV, and this box's install root is /home/claude/,
#      so ANY long-lived process a seat owns whose path passes through that dir
#      (a discord bot, a stray helper) matches "claude" without being a claude
#      runtime. On agent-marketing it deterministically picked a 46-day-old
#      welcome_bot.py — older than the real session, so it won the etimes tiebreak.
#   2. pgrep is per-UID but `--repair` restarts a per-UNIT service. The evidence
#      set (UID) is strictly larger than what the remedy can change (unit), so
#      every process in the difference is a PERMANENT false positive: the plugin-
#      version check reads the decoy's ancient start, warns "stale", restarts a
#      unit that cannot contain the decoy, and loops forever.
# Fix both at once: scope to the seat's systemd unit (cgroup membership, which
# `systemctl restart` also keys on) AND match the EXECUTABLE (`comm=claude`), not
# a string a `.claude/` path component can satisfy. Within the unit's cgroup the
# telegram poller's cwd still contains `.claude`, so an argv match would re-pick
# it — comm does not.
doctor_seat_claude_pid() {
  local name="$1" user="$2" cg procs base="${DOCTOR_CGROUP_BASE:-/sys/fs/cgroup}"
  cg=$(systemctl show -p ControlGroup --value "5dive-agent@${name}.service" 2>/dev/null || true)
  [[ -n "$cg" && -r "${base}${cg}/cgroup.procs" ]] || return 0
  # Longest-running claude EXECUTABLE among the unit's own processes = the
  # persistent session, not a transient hook subprocess.
  procs=$(while read -r p; do
            [[ "$(ps -o comm= -p "$p" 2>/dev/null)" == "claude" ]] || continue
            printf '%s %s\n' "$(ps -o etimes= -p "$p" 2>/dev/null | tr -d ' ')" "$p"
          done < "${base}${cg}/cgroup.procs" | sort -rn | awk 'NR==1{print $2}' || true)
  printf '%s' "$procs"
}

# DIVE-4562 iteration 2 — the seats the registry knows, one per line.
#
# Its own function so the check below is gradeable without a registry, and so
# that "the registry says this seat is gone" stays distinguishable from "the
# registry could not be read". A non-zero return means UNKNOWN, and unknown must
# never filter: suppressing a real standing alarm because a registry read
# hiccuped is much worse than naming one stale seat for five more minutes.
doctor_consolidate_known_seats() {
  declare -F registry_read >/dev/null 2>&1 || return 1
  local _reg
  _reg=$(registry_read 2>/dev/null) || return 1
  [[ -n "$_reg" ]] || return 1
  jq -r '.agents | keys[]' <<<"$_reg" 2>/dev/null || return 1
}

# DIVE-4562 — IS EACH SEAT'S CONSOLIDATION ACTUALLY TRANSACTING?
#
# Every other check in the `memory` category grades the CONTENT of a memory
# store. None of them could see the failure that mattered: a seat whose
# six-hourly consolidation pass has been refused by the API ("Not logged in",
# "you've hit your org's monthly spend limit") on every run for weeks. Its store
# stays perfectly clean — it is simply frozen, and a clean frozen store is
# indistinguishable from a healthy one by hygiene alone. luca measured five
# teal-fox seats losing 63 passes each over 16 days with no signal anywhere; the
# same shape ran on this box across 12 seats between 2026-08-20 and 2026-09-13.
#
# The scheduler writes one counter file per seat that is refusing and DELETES it
# the moment a pass gets through, so the presence of the file IS the condition —
# nothing here re-derives it, re-runs a distiller, or spends a token.
#
# Args: <stamp dir> <consecutive-pass threshold>. Both injected rather than read
# from the environment so this is gradeable without a box.
doctor_check_consolidate_transacting() {
  local _cons_stampdir="${1:-${STATE_DIR:-/var/lib/5dive}/memory-consolidate}"
  local _notx_after="${2:-4}"
  [[ "$_notx_after" =~ ^[0-9]+$ ]] || _notx_after=4
  if [[ "${MEMORY_CONSOLIDATE:-on}" == "off" ]]; then
    doctor_add memory consolidate ok "memory consolidation is switched off (MEMORY_CONSOLIDATE=off) — no seat is expected to transact"
  elif [[ ! -d "$_cons_stampdir" ]]; then
    # No stamp dir at all means the sweep has never run here. That is a real
    # state and a WARN, not an ok: "no seat is failing" and "nothing has ever
    # tried" are the two readings this row exists to stop conflating.
    doctor_add memory consolidate warn "the memory-consolidation scheduler has never run on this box (no $_cons_stampdir) — no seat's memory is being distilled"
  else
    local _notxf _notx_name _notx_n _notx_bad="" _notx_watch=0 _notx_ghost=0 _notx_seats=()
    # Iteration 2 (quinn): intersect with the registry. A counter is cleared only
    # by a pass that gets through, so a seat removed while it was refusing left
    # one behind that NOTHING could ever clear — this check would have named a
    # seat nobody can restore, forever, with no --fix and no verb to clear it.
    # An alarm that cannot be turned off is the alarm that gets ignored, which is
    # the exact failure alternative (c) was rejected for. The scheduler reaps
    # these on its next sweep (and `agent rm` deletes them outright); here they
    # are simply not this check's business.
    local _known="" _known_ok=1
    _known=$(doctor_consolidate_known_seats) || _known_ok=0
    for _notxf in "$_cons_stampdir"/*.notx; do
      [[ -e "$_notxf" ]] || continue
      _notx_name=$(basename "$_notxf" .notx)
      if (( _known_ok )) && ! grep -qxF -- "$_notx_name" <<<"$_known"; then
        _notx_ghost=$((_notx_ghost + 1)); continue
      fi
      _notx_n=$(cat "$_notxf" 2>/dev/null) || _notx_n=0
      [[ "$_notx_n" =~ ^[0-9]+$ ]] || _notx_n=0
      if (( _notx_n >= _notx_after )); then
        _notx_bad+="${_notx_bad:+, }${_notx_name} (${_notx_n} passes)"
        _notx_seats+=("$_notx_name")
      else
        _notx_watch=$((_notx_watch + 1))
      fi
    done
    # DIVE-6287 — a pass that dies BEFORE the API (sudo grant gone, timeout, the
    # verb crashed) never writes a .notx, so this check used to read ok while
    # the heartbeat logged "could not run" every six hours. The sweep now
    # leaves a .norun marker (line 1: consecutive passes, line 2: the reason)
    # and a .nostore marker for a seat with no memory store to distil. The
    # first is a WARN naming the seat; the second is not a failure and is only
    # named so the ok claims no more than was measured.
    local _nr_f _nr_name _nr_n _nr_why _norun_bad="" _nostore=""
    for _nr_f in "$_cons_stampdir"/*.norun; do
      [[ -e "$_nr_f" ]] || continue
      _nr_name=$(basename "$_nr_f" .norun)
      if (( _known_ok )) && ! grep -qxF -- "$_nr_name" <<<"$_known"; then
        _notx_ghost=$((_notx_ghost + 1)); continue
      fi
      _nr_n=$(sed -n 1p "$_nr_f" 2>/dev/null); [[ "$_nr_n" =~ ^[0-9]+$ ]] || _nr_n=1
      _nr_why=$(sed -n 2p "$_nr_f" 2>/dev/null)
      _norun_bad+="${_norun_bad:+; }${_nr_name} (${_nr_n} pass(es)${_nr_why:+: ${_nr_why}})"
    done
    for _nr_f in "$_cons_stampdir"/*.nostore; do
      [[ -e "$_nr_f" ]] || continue
      _nr_name=$(basename "$_nr_f" .nostore)
      if (( _known_ok )) && ! grep -qxF -- "$_nr_name" <<<"$_known"; then continue; fi
      _nostore+="${_nostore:+, }${_nr_name}"
    done
    local _norun_msg=""
    [[ -n "$_norun_bad" ]] && _norun_msg="COULD NOT RUN — the last consolidation pass never reached the model for: ${_norun_bad}. Their memory is not consolidating. Check the seat's sudo grant for \`5dive memory consolidate\` and the heartbeat log ('could not run: <seat>')."
    local _nostore_note=""
    [[ -n "$_nostore" ]] && _nostore_note=" (skipped, no memory store to distil: ${_nostore})"
    local _notx_gh=""
    (( _notx_ghost > 0 )) && _notx_gh=" (${_notx_ghost} stale counter(s) for seat(s) the registry no longer knows were ignored; the scheduler reaps them on its next sweep)"
    if [[ -n "$_notx_bad" ]]; then
      # DIVE-5837: there is no top-level `5dive auth`; the probe is `agent auth
      # status`, and it needs the seat. Named outright when exactly one is listed.
      local _notx_probe="5dive agent auth status --agent=<seat> --probe"
      (( ${#_notx_seats[@]} == 1 )) && _notx_probe="5dive agent auth status --agent=${_notx_seats[0]} --probe"
      doctor_add memory consolidate error "NOT TRANSACTING — the distiller has been refused by the API on every consecutive pass for: ${_notx_bad}. Their memory has not consolidated since. Retrying will not clear it. Check the credential first (\`${_notx_probe}\`): if it reports HEALTHY the refusal is the ACCOUNT's limit, not the credential — raise the limit or move the seat to another auth profile. Only a probe that reports unhealthy means the seat's auth needs restoring.${_norun_msg:+ Also: ${_norun_msg}}${_notx_gh}"
    elif [[ -n "$_norun_msg" ]]; then
      local _nr_watch=""
      (( _notx_watch > 0 )) && _nr_watch=" Also ${_notx_watch} seat(s) had a distiller refused by the API on their last pass, under the ${_notx_after}-pass threshold."
      doctor_add memory consolidate warn "${_norun_msg}${_nr_watch}${_notx_gh}"
    elif (( _notx_watch > 0 )); then
      doctor_add memory consolidate warn "${_notx_watch} seat(s) had a distiller refused by the API on their last pass but are under the ${_notx_after}-pass threshold — transient limit or a rotating token; re-check if it persists${_notx_gh}"
    elif [[ -n "$_nostore" ]]; then
      doctor_add memory consolidate ok "every enrolled seat with a memory store reached the model on its last consolidation pass${_nostore_note}${_notx_gh}"
    else
      doctor_add memory consolidate ok "every enrolled seat's last consolidation pass reached the model${_notx_gh}"
    fi
  fi
}

cmd_doctor() {
  # Asking what doctor does needs no root, so answer before require_root — with
  # the block `5dive --help` prints, not a second copy of it. It used to fail
  # the root check, and then, under sudo, `unknown flag: --help`.
  if _verb_help_wanted "$@"; then
    AUDIT_CMD=""   # a help request mutates nothing, even alongside --fix
    local _help
    _help=$(_verb_surface_help usage "5dive" "5dive " doctor) || _help=""
    [[ -n "$_help" ]] || fail "$E_USAGE" "5dive doctor: no usage text — the verb is not documented in '5dive --help'"
    printf '%s\n' "$_help"
    return 0
  fi
  require_root
  local filter="" want_fix=0 dry=0
  DOCTOR_REPAIR=0
  DOCTOR_CHECKS='[]'
  DOCTOR_CAPS=''
  while [[ $# -gt 0 ]]; do
    case "$1" in
      # --fix is the discoverable alias for the older --repair (both apply the
      # reversible auto-heals). --dry-run forces a preview: report what --fix
      # WOULD do without touching anything. (A bare `doctor` with no --fix is
      # already a preview — every fixable check says "run with --fix".)
      --fix|--repair) want_fix=1 ;;
      --dry-run)      dry=1 ;;
      # --caps is the name DIVE-3076 asked for and the name an agent will
      # type; it is exactly --category=caps, never a second code path.
      --caps)         filter="caps" ;;
      --category=*)   filter="${1#--category=}" ;;
      -*)             fail "$E_USAGE" "unknown flag: $1" ;;
      *)              fail "$E_USAGE" "extra arg: $1" ;;
    esac
    shift
  done
  (( want_fix && ! dry )) && DOCTOR_REPAIR=1
  case "$filter" in
    # DIVE-2327: `policy` was MISSING from this allow-list while run_policy below
    # dispatches it and the usage text right underneath advertises it — so
    # `--category=policy` failed usage for every caller who read the error message
    # and did what it said. Pre-existing; fixed here because this change lands its
    # surface under that category and would otherwise be unreachable by filter.
    ""|deps|types|auth|creds|registry|shelld|channels|host|memory|mod|policy|plugins|caps|models) ;;
    *) fail "$E_USAGE" "unknown --category (deps|types|auth|creds|registry|shelld|channels|host|memory|mod|policy|plugins|caps|models)" ;;
  esac

  local run_deps=0 run_types=0 run_auth=0 run_creds=0 run_registry=0 run_shelld=0 run_channels=0 run_host=0 run_memory=0 run_policy=0
  local run_plugins=0 run_caps=0
  # DIVE-3457: `models` is the ONE category a bare `doctor` does NOT run. It
  # shells to openclaw once per provider (5.8s measured), and the dashboard
  # polls `doctor --json`. Opt-in keeps the poll cheap; the schedule and the
  # post-upgrade run ask for it by name.
  local run_models=0
  [[ -z "$filter" || "$filter" == "deps"     ]] && run_deps=1
  [[ -z "$filter" || "$filter" == "types"    ]] && run_types=1
  [[ -z "$filter" || "$filter" == "auth"     ]] && run_auth=1
  [[ -z "$filter" || "$filter" == "creds"    ]] && run_creds=1
  [[ -z "$filter" || "$filter" == "registry" ]] && run_registry=1
  [[ -z "$filter" || "$filter" == "shelld"   ]] && run_shelld=1
  [[ -z "$filter" || "$filter" == "channels" ]] && run_channels=1
  [[ -z "$filter" || "$filter" == "host"     ]] && run_host=1
  [[ -z "$filter" || "$filter" == "memory"   ]] && run_memory=1
  [[ -z "$filter" || "$filter" == "policy"   ]] && run_policy=1
  [[ -z "$filter" || "$filter" == "plugins"  ]] && run_plugins=1
  [[ -z "$filter" || "$filter" == "caps"     ]] && run_caps=1
  [[ "$filter" == "models" ]] && run_models=1
  # DIVE-4936: `mod` is opt-in for the same reason as `models` — it starts
  # claude once per claude seat (~3s each, measured on 2.1.281), and the
  # dashboard polls `doctor --json`. The nightly Claude Code upgrade asks for
  # it by name, which is the moment a module can stop loading. With the
  # box switch off (every box but ours) it probes nothing. The probe is the
  # devteam plugin's (core/lib/mod_seat.sh, DIVE-9307); without it, one line.
  local run_mod=0
  [[ "$filter" == "mod" ]] && run_mod=1

  # --- deps ---
  if (( run_deps )); then
    # /dev/null must be the character device. An agent with sudo (admin
    # isolation) can clobber it — e.g. `tmux -S /dev/null` unlinks it — which
    # crash-loops EVERY agent on the box (teal-fox 2026-06-03). Checked first
    # so --repair fixes it before other checks that redirect to /dev/null run.
    # 5dive-agent-start also self-heals this on each start.
    if [[ -c /dev/null ]]; then
      doctor_add deps devnull ok "/dev/null is a character device"
    elif (( DOCTOR_REPAIR )); then
      step "Recreating /dev/null device node"
      if sudo sh -c 'rm -f /dev/null && mknod /dev/null c 1 3 && chmod 666 /dev/null && chown root:root /dev/null' \
         && [[ -c /dev/null ]]; then
        doctor_add deps devnull ok "/dev/null recreated as character device" true true
      else
        doctor_add deps devnull error "/dev/null not a char device and repair failed (run: sudo mknod /dev/null c 1 3 && sudo chmod 666 /dev/null)" true false
      fi
    else
      doctor_add deps devnull error "/dev/null is not a character device — every agent crash-loops (fix: sudo 5dive doctor --repair)" true false
    fi

    doctor_check_cmd tmux      tmux      tmux
    doctor_check_cmd jq        jq        jq
    doctor_check_cmd python3   python3   python3
    doctor_check_cmd curl      curl      curl
    doctor_check_cmd sqlite3   sqlite3   sqlite3
    doctor_check_cmd sudo      sudo
    doctor_check_cmd systemctl systemctl
    doctor_check_cmd journalctl journalctl

    # bun is needed by the telegram plugin runtime. Checked via the agent
    # user's login shell (which sources /etc/profile.d/5dive-shared-configs.sh
    # + nvm), i.e. the same environment systemd ends up with. Falls back to
    # checking user `claude` if no agents exist yet.
    local bun_user="claude"
    if [[ -f "$REGISTRY" ]]; then
      local first_agent
      first_agent=$(jq -r '.agents | keys[0] // empty' "$REGISTRY" 2>/dev/null)
      [[ -n "$first_agent" ]] && id -u "agent-${first_agent}" &>/dev/null \
        && bun_user="agent-${first_agent}"
    fi
    local bun_path
    bun_path=$(sudo -u "$bun_user" -i bash -lc 'command -v bun' 2>/dev/null || true)
    if [[ -n "$bun_path" ]]; then
      doctor_add deps bun ok "bun at $bun_path (checked as $bun_user)"
    elif (( DOCTOR_REPAIR )); then
      step "Installing bun for user claude"
      if sudo -u claude -i bash -lc 'curl -fsSL https://bun.sh/install | bash' >&2 \
         && sudo -u "$bun_user" -i bash -lc 'command -v bun' >/dev/null 2>&1; then
        doctor_add deps bun ok "bun installed for user claude" true true
      else
        doctor_add deps bun error "bun install failed (telegram plugin won't start)" true false
      fi
    else
      doctor_add deps bun error "bun not on PATH for $bun_user (telegram plugin requires it)" true false
    fi

    # nvm + node + npm (node-based CLIs like codex depend on these)
    if [[ -s /home/claude/.nvm/nvm.sh ]]; then
      doctor_add deps nvm ok "/home/claude/.nvm/nvm.sh present"
    else
      doctor_add deps nvm error "/home/claude/.nvm/nvm.sh missing (codex won't run)" false false
    fi
    local node_ver npm_ver
    node_ver=$(sudo -u claude -i bash -lc 'node --version' 2>/dev/null || true)
    npm_ver=$(sudo -u claude -i bash -lc 'npm --version' 2>/dev/null || true)
    [[ -n "$node_ver" ]] \
      && doctor_add deps node ok "node $node_ver (via nvm)" \
      || doctor_add deps node error "node not available for user claude" false false
    [[ -n "$npm_ver" ]] \
      && doctor_add deps npm  ok "npm $npm_ver (via nvm)" \
      || doctor_add deps npm  error "npm not available for user claude" false false

    # 5dive shared helpers that every agent create/start depends on.
    for f in /usr/local/bin/5dive-agent-start; do
      if [[ -x "$f" ]]; then
        doctor_add deps "$(basename "$f")" ok "$f present"
      else
        doctor_add deps "$(basename "$f")" error "$f missing or not executable (rerun install.sh)" false false
      fi
    done
    # The StopFailure (rate-limit DM) and PreToolUse (AskUserQuestion/ExitPlanMode)
    # hooks used to be standalone scripts under /usr/local/lib/5dive checked here
    # via $STOP_FAILURE_HOOK / $PRETOOL_TELEGRAM_HOOK. They now ship bundled inside
    # the telegram plugin (per-agent, no fixed path), so those vars were removed —
    # the stale checks were left referencing them and crashed `doctor --json` with
    # an unbound-variable error under `set -u`. Dropped; nothing standalone to probe.
    local resume_helper="/usr/local/lib/5dive/resume-after-reset.sh"
    if [[ -x "$resume_helper" ]]; then
      doctor_add deps resume-after-reset ok "$resume_helper present"
    else
      doctor_add deps resume-after-reset warn "$resume_helper missing — agents won't auto-resume when usage limit resets" false false
    fi
  fi

  # --- type binaries ---
  if (( run_types )); then
    local type
    for type in "${!TYPE_BIN[@]}"; do
      local bin="${TYPE_BIN[$type]}"
      local recipe="${TYPE_INSTALL[$type]:-}"
      if [[ -x "$bin" ]]; then
        doctor_add types "$type" ok "$bin installed"
        continue
      fi
      if (( DOCTOR_REPAIR )) && [[ -n "$recipe" ]] && declare -F local_only_on >/dev/null 2>&1 && local_only_on; then
        # DIVE-7579 (D7): every recipe downloads; local-only promises nothing does.
        doctor_add types "$type" warn "$bin missing (local-only mode is on: an update file brings it, not an internet install)" false false
      elif (( DOCTOR_REPAIR )) && [[ -n "$recipe" ]]; then
        step "Installing $type CLI"
        if sudo -u claude -i bash -lc "umask 022; $recipe" >&2 && [[ -x "$bin" ]]; then
          doctor_add types "$type" ok "$type installed at $bin" true true
        else
          doctor_add types "$type" error "$type install recipe failed" true false
        fi
      elif [[ -n "$recipe" ]]; then
        doctor_add types "$type" warn "$bin missing (run with --repair to auto-install)" true false
      else
        doctor_add types "$type" warn "$bin missing (no automated installer for $type)" false false
      fi
    done
  fi

  # --- auth (live probe for installed types) ---
  if (( run_auth )); then
    doctor_check_auth
  fi

  # --- claude shadow-credential heal (DIVE-329) ---
  #
  # A leftover ~/.claude/.credentials.json in an agent's config dir takes
  # precedence over the CLAUDE_CODE_OAUTH_TOKEN that systemd injects. Once that
  # file's OAuth token expires and can't refresh, Claude Code 401s on the dead
  # file even though the env-token is valid (teal-fox class). heal_claude_shadow_creds
  # (cmd_auth.sh) renames a stale shadow file to .stale-<ts> so CC falls back to
  # the env-token — but ONLY for agents that carry a verified env-token, so it
  # can never strand an agent. --repair renames; otherwise we just warn. This is
  # file-only (no network), so it's safe to run on every soft-update tick.
  if (( run_creds )); then
    local heal_out
    heal_out=$(heal_claude_shadow_creds "$DOCTOR_REPAIR")
    if [[ -z "$heal_out" ]]; then
      doctor_add creds shadow-credentials ok "no stale ~/.claude/.credentials.json shadowing an env-token"
    else
      local hline verb nm bak
      while IFS= read -r hline; do
        [[ -n "$hline" ]] || continue
        verb=$(awk '{print $1}' <<<"$hline")
        nm=$(awk '{print $2}'   <<<"$hline")
        case "$verb" in
          healed)
            bak=$(awk '{print $4}' <<<"$hline")
            doctor_add creds "agent:$nm" ok \
              "renamed stale shadow creds -> $(basename "$bak"); CC now falls back to the env-token" true true ;;
          stale)
            doctor_add creds "agent:$nm" warn \
              "stale ~/.claude/.credentials.json shadows the env-token (expired/unrenewable) — will 401 as it ages; run with --repair to neutralize it" true false ;;
          error)
            doctor_add creds "agent:$nm" error \
              "stale shadow creds present but rename failed (check perms on /home/agent-$nm/.claude)" true false ;;
        esac
      done <<<"$heal_out"
    fi
    # DIVE-4619: the merge-gate's repo visibility is a credential fact about this
    # box, so it is reported here once rather than on every close.
    doctor_check_gate_repo_visibility
    # DIVE-4701: whether the credential-free rail could be asked about the bound
    # pull requests of the rows waiting on a merge is the same class of fact —
    # a standing property of this box's credentials — so it is reported here
    # once rather than by the poller on every tick.
    doctor_check_forge_merge_poll
  fi

  # --- registry + per-agent state ---
  if (( run_registry )); then
    if [[ ! -f "$REGISTRY" ]]; then
      if (( DOCTOR_REPAIR )); then
        ensure_state
        doctor_add registry file ok "initialized empty $REGISTRY" true true
      else
        doctor_add registry file error "$REGISTRY missing (run with --repair to init)" true false
      fi
    elif ! jq -e '.agents | type == "object"' "$REGISTRY" >/dev/null 2>&1; then
      doctor_add registry file error "$REGISTRY unparseable or missing .agents object (manual fix required)" false false
    else
      doctor_add registry file ok "$REGISTRY intact"
      local schema_v
      schema_v=$(jq -r '.schemaVersion // 0' "$REGISTRY" 2>/dev/null || echo 0)
      if (( schema_v == REGISTRY_SCHEMA_VERSION )); then
        doctor_add registry schema ok "schemaVersion=$schema_v (current)"
      elif (( schema_v < REGISTRY_SCHEMA_VERSION )); then
        if (( DOCTOR_REPAIR )); then
          ensure_state   # stamps the current version in place
          doctor_add registry schema ok "migrated schemaVersion $schema_v -> $REGISTRY_SCHEMA_VERSION" true true
        else
          doctor_add registry schema warn "schemaVersion=$schema_v (expected $REGISTRY_SCHEMA_VERSION) — run with --repair" true false
        fi
      else
        doctor_add registry schema error "schemaVersion=$schema_v is newer than this CLI ($REGISTRY_SCHEMA_VERSION) — upgrade 5dive" false false
      fi
      local reg
      reg=$(registry_read)
      local name
      for name in $(jq -r '.agents | keys[]' <<<"$reg" 2>/dev/null); do
        local type env_file user
        type=$(jq -r --arg n "$name" '.agents[$n].type // empty' <<<"$reg")
        env_file="${ENV_DIR}/${name}.env"
        user="agent-${name}"
        if ! is_known_type "$type"; then
          doctor_add registry "agent:$name" error "unknown type '$type' in registry" false false
          continue
        fi
        if ! id -u "$user" &>/dev/null; then
          doctor_add registry "agent:$name" error "user $user missing (orphan registry entry — rm manually)" false false
          continue
        fi
        if [[ ! -f "$env_file" ]]; then
          if (( DOCTOR_REPAIR )); then
            local channels workdir profile
            channels=$(jq -r --arg n "$name" '.agents[$n].channels // "none"'    <<<"$reg")
            workdir=$(jq  -r --arg n "$name" '.agents[$n].workdir // empty'      <<<"$reg")
            profile=$(jq  -r --arg n "$name" '.agents[$n].authProfile // empty'  <<<"$reg")
            write_agent_env "$name" "$type" "$channels" "$workdir" "$profile"
            link_agent_profile "$name" "$profile"
            doctor_add registry "agent:$name" ok "recreated $env_file" true true
          else
            doctor_add registry "agent:$name" error "$env_file missing (run with --repair)" true false
          fi
        else
          # DIVE-11951: the account the seat starts on is the start file's, not
          # the registry's; name the seat when they differ and nothing repaired it.
          local _drift="" _want
          _want=$(jq -r --arg n "$name" '.agents[$n].authProfile // empty' <<<"$reg")
          (( ! DOCTOR_REPAIR )) || agent_profile_env_repair "$(jq -c --arg n "$name" '{agents:{($n):.agents[$n]}}' <<<"$reg")" >/dev/null
          lazy_need agent_profile_drift
          if ! _drift=$(agent_profile_drift "$name" "$_want") && [[ -n "$_drift" ]]; then
            doctor_add registry "agent-account:$name" warn "its account records disagree ($_drift): new sign-ins may not reach it. Set the account again: 5dive agent config $name set auth-profile=${_want:-<account>}" false false
          fi
          # Entry, user and env file are three PRESENCE facts about the box, and
          # a seat can hold all three and still have been launched without a
          # usable credential — the launcher says so in the journal and persists
          # its verdict in the seat's own breadcrumb, which `agent info` already
          # reads as `startup: degraded`. doctor read none of it and printed
          # [ok], so the one surface an operator runs to ask "is this box well?"
          # was the one surface that could not see a seat that cannot transact.
          # No provider re-probe here: the breadcrumb IS the launcher's verdict,
          # and the next boot that sees a usable credential clears it.
          local seat_health seat_reason
          seat_health=$(_agent_startup_credential_health "$name" 2>/dev/null) || seat_health=""
          seat_reason="${seat_health#*|}"
          if [[ "$seat_health" == "degraded|"* ]]; then
            doctor_add registry "agent:$name" error \
              "launched DEGRADED — ${seat_reason}; run: sudo 5dive agent auth status --agent=$name, then the 'agent auth start ...' it names, then restart the seat" false false
          else
            # `unknown|...` keeps the ok line on purpose. A home we cannot read
            # is not a seat we know is broken, and doctor must not manufacture
            # an error out of its own permission boundary.
            doctor_add registry "agent:$name" ok "entry + user + env file all present"
          fi
        fi
      done
      # DIVE-4340: and now the CONVERSE. Everything above asks "does this
      # registry entry still have a user?"; nothing asked "does this user still
      # have a registry entry?", which is the direction the orphans were in.
      doctor_check_orphan_seats "$want_fix"
      doctor_check_parked_running "$reg"
      doctor_check_seat_claude_dir "$reg"
    fi
  fi

  # --- channels: managed-settings allowlist + per-agent registration health ---
  #
  # Two failure modes we surface here:
  #   1. /etc/claude-code/managed-settings.json missing or missing the
  #      telegram@5dive-plugins entry — the local self-hosted case. Install.sh
  #      writes this on first install; flag if it's been hand-edited away.
  #   2. Claude logs "Channel notifications skipped: plugin telegram@5dive-plugins
  #      is not on the approved channels allowlist" — strong signal the agent
  #      is on a Teams org whose admin hasn't allowlisted us via remote
  #      managed-settings (remote overrides local). Linked from README.
  if (( run_channels )); then
    doctor_check_needs_banner
    doctor_check_mail_receiving

    # --- DIVE-4551: can a fleet-health ALERT reach anybody? ---
    #
    # The check above grades whether the needs-you banner has an owner. This one
    # grades the other consumer of the same resolution, and it is the one that
    # went silent on a customer box: every supervisor alert named `main` on both
    # legs, a seat that exists on exactly one box in the world. On teal-fox
    # (0.40.0, three org roots, none tagged) a seat with an open row and nothing
    # closed in 32 days alerted correctly, audited correctly and reached nobody.
    #
    # Severity is keyed to CONSEQUENCE like its neighbour, and the evidence is
    # the audit trail rather than the config: an 'alert-undeliverable' row means
    # a leg was ACTUALLY lost in the last 7 days, not that one could be. So this
    # cannot read [ok] while the watcher is dark, which is the exact failure the
    # row was filed on.
    if [[ -f "${TASKS_DB:-}" ]]; then
      local undeliv undeliv_seats alert_to
      undeliv=$(db "SELECT COUNT(*) FROM supervisor_events
                    WHERE event='alert-undeliverable'
                      AND ts >= datetime('now', '-7 days');" 2>/dev/null || echo 0)
      [[ "$undeliv" =~ ^[0-9]+$ ]] || undeliv=0
      if (( undeliv > 0 )); then
        undeliv_seats=$(db "SELECT COUNT(DISTINCT agent) FROM supervisor_events
                            WHERE event='alert-undeliverable'
                              AND ts >= datetime('now', '-7 days');" 2>/dev/null || echo 0)
        doctor_add channels supervisor-alert-delivery error \
          "${undeliv} fleet-health alert leg(s) for ${undeliv_seats:-?} seat(s) were UNDELIVERABLE in the last 7d — a supervisor alert or a heartbeat escalation fired and reached nobody (DIVE-4551/4554); fix: give the chart ONE root (5dive org set <agent> --manager=<mgr>), or tag the seat that should be paged (5dive org set <agent> --role='<their prose> gate notifier')" false false
      else
        alert_to=$(_sup_alert_recipient 2>/dev/null || true)
        if [[ -n "$alert_to" ]]; then
          doctor_add channels supervisor-alert-delivery ok \
            "fleet-health alerts (supervisor + heartbeat escalations) resolve to '$alert_to' — 0 undeliverable in the last 7d"
        else
          doctor_add channels supervisor-alert-delivery warn \
            "NO recipient resolves for fleet-health alerts — every supervisor alert AND every heartbeat escalation (spend-cap wall, usage-limit freeze, stranded seat) will be audited and delivered to nobody (DIVE-4551/4554); harmless only while the fleet is clean; fix: 5dive org set <agent> --role='<their prose> gate notifier'" false false
        fi
      fi
    fi

    # --- DIVE-4911: human gates that never REACHED their owner ---
    [[ -f "${TASKS_DB:-}" ]] && doctor_check_gate_owner_delivery

    # --- DIVE-3964: per-seat channel BINDING, from the bridge handshake ---
    #
    # The two checks around this one grade CONFIGURATION — is the allowlist
    # right, does the banner have an owner. Neither can tell you whether a
    # particular seat is actually carrying messages right now, and until the
    # bridge wrote a handshake nothing could: the only runtime signal was a
    # refusal banner that prints once and rolls off the scrollback. So a seat
    # could be perfectly configured, perfectly alive and completely deaf, and
    # every line of this report would read [ok] (DIVE-4036, 2.2 days).
    #
    # One row per seat that declares channels, so the fix is addressed to a
    # name. `absent` on a seat whose runtime has no bridge is not reported at
    # all — agent_channel_handshake returns nothing there, because absence is
    # only evidence when the thing was expected.
    local _dc_reg _dc_name _dc_type _dc_chan _dc_desired _dc_active _dc_hs _dc_state _dc_detail _dc_ev
    _dc_reg=$(registry_read 2>/dev/null || echo '{}')
    while IFS=$'\t' read -r _dc_name _dc_type _dc_chan _dc_desired; do
      [[ -n "$_dc_name" ]] || continue
      case "$_dc_chan" in ""|none|null) continue ;; esac
      _dc_active=no
      systemctl is-active --quiet "5dive-agent@${_dc_name}" 2>/dev/null && _dc_active=yes
      _dc_active=$(_channel_seat_service "$_dc_name" "$_dc_active" "$_dc_desired")
      _dc_hs=$(agent_channel_handshake "$_dc_name" "$_dc_chan" "$_dc_type" "$_dc_active" 2>/dev/null || true)
      [[ -n "$_dc_hs" ]] || continue
      _dc_state="${_dc_hs%%|*}"
      _dc_detail="${_dc_hs#*|}"; _dc_detail="${_dc_detail%%|*}"
      _dc_ev="${_dc_hs##*|}"
      case "$_dc_state" in
        bound)
          doctor_add channels "binding-${_dc_name}" ok \
            "${_dc_name}: channels BOUND — ${_dc_detail}${_dc_ev:+ (${_dc_ev})}" ;;
        n/a) : ;;
        stopped)
          # DIVE-11952: off on purpose. Reported so the seat is not missing from
          # the list, and never with a restart as the fix.
          doctor_add channels "binding-${_dc_name}" ok "${_dc_name}: ${_dc_detail}" ;;
        unknown)
          # DIVE-7749: this caller cannot read the record. Not a fault of the
          # seat, and a restart would not change it.
          doctor_add channels "binding-${_dc_name}" warn \
            "${_dc_name}: channel binding unknown — ${_dc_detail}" false false ;;
        absent)
          # The bridge was expected and wrote nothing. Not an error on its own —
          # a seat that has never been started since the bridge shipped reads
          # this way too — but it is the state that used to print as [ok].
          doctor_add channels "binding-${_dc_name}" warn \
            "${_dc_name}: no channel handshake — ${_dc_detail}" false false ;;
        *)
          # stale / unbound / failed / mismatched: the seat declares channels it
          # is not carrying. That is an outage of a reachability surface, so it
          # is an error and rides summary.errors, exactly like a suppressed
          # needs-you banner above.
          doctor_add channels "binding-${_dc_name}" error \
            "${_dc_name}: channels DECLARED (${_dc_chan}) but ${_dc_state} — ${_dc_detail}${_dc_ev:+ · last seen ${_dc_ev}} · fix: 5dive agent restart ${_dc_name}, and if it survives that, the cause named here is not one a restart can fix" false false ;;
      esac
    done < <(jq -r '.agents // {} | to_entries[] | [.key, (.value.type // ""), (.value.channels // "none"), (.value.desiredState // "-")] | @tsv' <<<"$_dc_reg" 2>/dev/null || true)

    local ms=/etc/claude-code/managed-settings.json
    # DIVE-3537: human-readable rendering of the ONE canonical set, so the [ok]
    # line names what it actually asserted instead of a hand-typed pair that can
    # go stale the next time a channel ships.
    local ms_want
    ms_want=$(jq -r '[.[] | "\(.plugin)@\(.marketplace)"] | join(", ")' <<<"$(channel_plugins_wanted_json 2>/dev/null || printf '%s' "$FIVEDIVE_CHANNEL_PLUGINS_JSON")" 2>/dev/null) \
      || ms_want="the 5dive fork channels"
    # DIVE-1843: the DIVE-1816 fix reconciles this allowlist on install.sh rerun
    # only, so boxes provisioned before the dashboard channel shipped stayed
    # broken (dashboard-chat pings silently dropped) until a human reran
    # install.sh per box. These checks are now SELF-HEALING under --fix (and the
    # nightly selfupdate calls the same reconcile), so an existing box repairs
    # itself with no human action. reconcile_managed_settings ensures
    # channelsEnabled:true + EVERY 5dive fork channel, never clobbering operator
    # or upstream entries; exit 0=changed, 3=already-current, 1=can't reconcile.
    #
    # DIVE-3537: the gate below is managed_settings_channels_ok, which sits next
    # to that fixer and reads the same FIVEDIVE_CHANNEL_PLUGINS_JSON. It used to
    # be an inline jq naming telegram+dashboard by hand, and it went stale the
    # day buzz was added to the fixer — so this check printed [ok] on every box
    # missing buzz and the self-heal never ran. Do not re-inline the list here.
    if [[ ! -f "$ms" ]]; then
      doctor_add channels managed-settings warn \
        "$ms missing — rerun install.sh, or expect channel-skipped errors" false false
    elif managed_settings_channels_ok "$ms"; then
      doctor_add channels managed-settings ok \
        "$ms has channelsEnabled + every 5dive fork channel allowlisted ($ms_want)"
    else
      # Stale/incomplete allowlist: channelsEnabled off, or a 5dive fork channel
      # unlisted → Claude drops those inbound pings. Name the specific gap so the
      # report is precise, then auto-heal under --fix.
      local gap="" missing=""
      jq -e '.channelsEnabled == true' "$ms" >/dev/null 2>&1 \
        || gap="missing channelsEnabled:true (Claude Code 2.1.150+ requires it; allowlist otherwise inert)"
      # DIVE-3537: the gap names whichever of FIVEDIVE_CHANNEL_PLUGINS_JSON is
      # absent, derived — the old version asked about dashboard and telegram by
      # hand and could not see a missing buzz at all, which is what let this
      # check pass [ok] on boxes where the buzz channel was installed and deaf.
      missing=$(managed_settings_channels_missing "$ms") || missing=""
      if [[ -z "$gap" && -n "$missing" ]]; then
        gap="doesn't list $missing — inbound pings on those channels are silently dropped"
      fi
      if [[ -z "$gap" ]]; then
        gap="allowlist could not be read as expected — rerun install.sh"
      fi
      if (( DOCTOR_REPAIR )); then
        reconcile_managed_settings "$ms"
        case $? in
          0) doctor_add channels managed-settings warn \
               "$ms was stale ($gap) — reconciled in place (+channelsEnabled / +5dive fork channels)" true true ;;
          3) doctor_add channels managed-settings ok \
               "$ms already current after reconcile" ;;
          *) doctor_add channels managed-settings error \
               "$ms $gap; auto-reconcile failed (jq unavailable or invalid JSON) — rerun install.sh" true false ;;
        esac
      else
        doctor_add channels managed-settings warn \
          "$ms $gap; self-heal: 5dive doctor --fix (or rerun install.sh)" true false
      fi
    fi

    # Per-agent: read the MOST RECENT MCP log for the telegram plugin and
    # check whether the last channel-registration event was "registered" or
    # "skipped". The log path is per-user, per-cwd (slashes → dashes):
    #   ~/.cache/claude-cli-nodejs/<cwd-dashed>/mcp-logs-plugin-telegram-*/*.jsonl
    # We glob the plugin dir to stay tolerant of marketplace name changes.
    # "Skipped" almost always means a Teams-org remote managed-settings is
    # overriding the local allowlist — admin action required; we link docs.
    if [[ -f "$REGISTRY" ]]; then
      local reg name channels
      reg=$(registry_read 2>/dev/null || echo '{"agents":{}}')
      for name in $(jq -r '.agents | keys[]' <<<"$reg" 2>/dev/null); do
        channels=$(jq -r --arg n "$name" '.agents[$n].channels // ""' <<<"$reg")
        [[ "$channels" == *telegram* ]] || continue
        local user="agent-${name}"
        id -u "$user" &>/dev/null || continue
        # Latest jsonl across any telegram-plugin mcp-logs dir for this user.
        local latest
        latest=$(sudo -u "$user" bash -lc \
          'ls -1t "$HOME"/.cache/claude-cli-nodejs/*/mcp-logs-plugin-telegram-*/*.jsonl 2>/dev/null | head -1' \
          2>/dev/null)
        if [[ -z "$latest" ]]; then
          doctor_add channels "agent:$name" warn \
            "no telegram MCP logs found for $user (agent never started? channel not actually attached?)" false false
          continue
        fi
        # Look at the LAST occurrence of either event — agents may have
        # registered earlier then been told to skip, or vice versa.
        local last_event
        last_event=$(sudo -u "$user" grep -E 'Channel notifications (registered|skipped|.*not on the approved channels allowlist)' "$latest" 2>/dev/null | tail -1) || last_event=""
        if [[ "$last_event" == *"not on the approved channels allowlist"* ]]; then
          doctor_add channels "agent:$name" error \
            "claude logged 'Channel notifications skipped' — likely on an Anthropic Teams org. Org admin must allowlist telegram@5dive-plugins via console. See: https://github.com/$(gh_org)/5dive-plugins#anthropic-teams-accounts" \
            false false
        elif [[ "$last_event" == *"registered"* ]]; then
          doctor_add channels "agent:$name" ok "channel registered (latest MCP log: $(basename "$latest"))"
        else
          doctor_add channels "agent:$name" warn \
            "no channel-registration event found in latest MCP log $(basename "$latest") — restart the agent to refresh" false false
        fi

        # Dead inbound poller (reference_telegram_plugin_poller_dead_after_restart):
        # the plugin's `bun ... start` child is BOTH the getUpdates poller AND the
        # MCP send/edit host. A service restart can leave it un-respawned — outbound
        # replies (direct curl) still work, so inbound breaks SILENTLY (the user's
        # DMs queue at Telegram). Only meaningful when the service is active and the
        # session has been up long enough to have spawned it (don't flag an agent
        # mid-restart). If the poller process is gone we confirm with a getWebhookInfo
        # probe before any disruptive restart: queued updates => auto-heal; none =>
        # warn only (could just be idle), never a false-positive bounce.
        local svc="5dive-agent@${name}.service"
        if [[ "$(systemctl is-active "$svc" 2>/dev/null)" == "active" ]]; then
          local cpid2 etimes2
          # DIVE-3958: unit-scoped, executable-matched pick of the seat's claude
          # session (see doctor_seat_claude_pid). Previously a per-UID `pgrep -f
          # claude`, which selected any /home/claude/-path process the seat owned.
          cpid2=$(doctor_seat_claude_pid "$name" "$user")
          etimes2=$(ps -o etimes= -p "${cpid2:-0}" 2>/dev/null | tr -d ' ' || true)
          if [[ "$etimes2" =~ ^[0-9]+$ ]] && (( etimes2 > 90 )); then
            # The poller is `bun run --cwd .../plugins/cache/5dive-plugins/telegram/<ver>
            # --shell=bun --silent start` — other args sit between the version and
            # `start`, so match on the cache path + start with `.*` (spans spaces).
            # The claude parent carries `telegram@5dive-plugins` (reversed), never
            # `5dive-plugins/telegram/`, so this can't false-match it.
            if declare -F proc_blind_to >/dev/null && proc_blind_to "$user"; then
              # DIVE-11063: /proc hidepid hides another seat's processes from us.
              doctor_add channels "agent:$name poller" ok "telegram inbound poller not checked (run as root to see other agents' processes)"
            elif pgrep -u "$user" -f 'plugins/cache/5dive-plugins/telegram/.*start' >/dev/null 2>&1; then
              doctor_add channels "agent:$name poller" ok "telegram inbound poller alive"
            else
              local tok="" pend=0 wh=""
              tok=$(grep -oE '^TELEGRAM_BOT_TOKEN=.*' "${ENV_DIR}/${name}.env" 2>/dev/null \
                    | head -1 | cut -d= -f2- | tr -d '"'"'"'"' | tr -d ' ' || true)
              if [[ -n "$tok" ]]; then
                wh=$(curl -fsS --max-time 4 "https://api.telegram.org/bot${tok}/getWebhookInfo" 2>/dev/null || echo '')
                pend=$(jq -r '.result.pending_update_count // 0' <<<"$wh" 2>/dev/null || echo 0)
                [[ "$pend" =~ ^[0-9]+$ ]] || pend=0
              fi
              if (( pend > 0 )) && (( DOCTOR_REPAIR )); then
                if systemd-run --on-active=1 --collect /bin/systemctl restart "$svc" >/dev/null 2>&1; then
                  doctor_add channels "agent:$name poller" warn \
                    "inbound telegram poller was dead ($pend update(s) queued, nobody polling) — restart scheduled to respawn the plugin server + drain the backlog" true true
                else
                  doctor_add channels "agent:$name poller" error \
                    "inbound telegram poller dead ($pend queued); auto-restart failed — run: systemctl restart $svc" true false
                fi
              elif (( pend > 0 )); then
                doctor_add channels "agent:$name poller" error \
                  "inbound telegram poller dead — $pend update(s) queued at Telegram, nobody polling; DMs silently lost. Fix: 5dive doctor --fix (or systemctl restart $svc)" true false
              else
                doctor_add channels "agent:$name poller" warn \
                  "telegram plugin poller process not found (no queued updates — may be idle); if inbound is dead, restart to respawn it: systemctl restart $svc" true false
              fi
            fi
          fi
        fi

        # Plugin-version drift: Claude loads plugins once at launch, so an
        # agent that's been running since before the last `plugin update` is
        # still executing the OLD telegram plugin in memory (and its old hooks)
        # even though the on-disk cache is newer. This is the recurring
        # "/account mis-gated, /status missing the 5dive line, stale stop-hook"
        # class of bug. We detect it WITHOUT introspecting process memory: if
        # the telegram entry's own lastUpdated is AFTER the agent's claude process
        # started, the running code predates the update. --repair restarts the
        # agent (deferred) to load the fresh version. DIVE-11952: never the
        # file's mtime, which any other plugin's update moves too. No readable
        # lastUpdated: nothing to compare, so no verdict.
        local manifest_f="/home/${user}/.claude/plugins/installed_plugins.json"
        if [[ -f "$manifest_f" ]]; then
          local ondisk_ver plug_updated cpid
          ondisk_ver=$(jq -r '.plugins["telegram@5dive-plugins"][0].version // empty' "$manifest_f" 2>/dev/null)
          plug_updated=$(jq -r '.plugins["telegram@5dive-plugins"][0].lastUpdated // empty' "$manifest_f" 2>/dev/null) || plug_updated=""
          [[ -z "$plug_updated" ]] || plug_updated=$(date -d "$plug_updated" +%s 2>/dev/null) || plug_updated=""
          # DIVE-3958: the persistent claude session, scoped to the seat's unit
          # and matched by executable (see doctor_seat_claude_pid). The prior
          # per-UID `pgrep -f claude` picked any /home/claude/-path process the
          # seat owned; on agent-marketing that was a 46-day-old discord bot, so
          # this check warned "stale plugin" on a healthy seat and --repair
          # restarted it forever (the decoy lived in a different unit the restart
          # could not touch). Empty when the session can't be located -> the
          # guard below skips the check rather than false-warning.
          cpid=$(doctor_seat_claude_pid "$name" "$user")
          if [[ -n "$cpid" && -n "$ondisk_ver" && "$plug_updated" =~ ^[0-9]+$ ]]; then
            local etimes start_epoch now_epoch
            etimes=$(ps -o etimes= -p "$cpid" 2>/dev/null | tr -d ' ')
            now_epoch=$(date +%s)
            if [[ "$etimes" =~ ^[0-9]+$ ]]; then
              start_epoch=$((now_epoch - etimes))
              if [[ "$plug_updated" -gt "$start_epoch" ]]; then
                if (( DOCTOR_REPAIR )); then
                  if systemd-run --on-active=1 --collect \
                       /bin/systemctl restart "5dive-agent@${name}.service" >/dev/null 2>&1; then
                    doctor_add channels "agent:$name plugin-version" warn \
                      "was running a stale telegram plugin (on-disk $ondisk_ver, loaded before last update) — restart scheduled to load it" true true
                  else
                    doctor_add channels "agent:$name plugin-version" warn \
                      "running a stale telegram plugin (on-disk $ondisk_ver) — auto-restart failed; run: systemctl restart 5dive-agent@${name}.service" true false
                  fi
                else
                  doctor_add channels "agent:$name plugin-version" warn \
                    "running a stale telegram plugin — on-disk is $ondisk_ver but the agent loaded an older build at launch. Restart to apply: systemctl restart 5dive-agent@${name}.service (or 5dive doctor --repair)" true false
                fi
              else
                doctor_add channels "agent:$name plugin-version" ok "telegram plugin $ondisk_ver loaded (running matches on-disk)"
              fi
            fi
          fi
        fi
      done
    fi
  fi

  # --- host: needrestart auto-restart cascade (reference_needrestart_autorestart_cascade) ---
  #
  # unattended-upgrades patching a shared lib triggers needrestart, which under
  # no-tty falls back to auto mode 'a' and bounces EVERY service linking the lib
  # in one cascade — once SIGTERM'd every agent mid-turn plus a ~3s postgres
  # outage. Fix: force list-only ($nrconf{restart}='l') so security patches still
  # apply but services are only LISTED; controlled restarts run on the host/nightly
  # cron. Idempotent conf.d drop-in, same shape harden.sh ships to customer VMs.
  if (( run_host )); then
    # DIVE-2009: `_audit_note_drop` deliberately never fails its caller, so its
    # parent directory is the only observable precondition preventing an audit
    # append failure from becoming a second silent loss. Assert the directory
    # shape itself; testing a marker path for writability cannot distinguish a
    # missing parent (partial/hand-built provision) from an actual disk fault.
    doctor_check_audit_drop_dir

    # DIVE-2640: is what is RUNNING on this host what we merged? Nothing else on
    # the board distinguishes merged from installed, and a category that is
    # dispatched nowhere is a check that never runs.
    doctor_check_cli_freshness

    # --- disk headroom (DIVE-1966/1967) ---
    #
    # A full disk never announces itself: it surfaces as a failure in whatever
    # touched it NEXT — an agent's memory write dying with ENOSPC mid-edit, a
    # shell losing stdout because the harness could not write its temp dir. Both
    # read as "that tool is broken", so the wrong thing gets debugged for an
    # hour. This check is how the host reports exhaustion AS ITSELF.
    local _seen=" " _p _mnt _free _pct _gb
    for _p in / "$DEFAULT_WORKDIR" "$STATE_DIR" /var; do
      [[ -d "$_p" ]] || continue
      _mnt=$(disk_mount "$_p"); [[ -n "$_mnt" ]] || continue
      [[ "$_seen" == *" ${_mnt} "* ]] && continue
      _seen+="${_mnt} "
      _free=$(disk_free_kb "$_p"); _pct=$(disk_used_pct "$_p")
      _gb=$(disk_gb "${_free:-0}")
      if [[ -z "$_free" ]]; then
        doctor_add host "disk ${_mnt}" warn "could not read free space for ${_mnt} (df failed) — UNKNOWN, not fine"
      elif (( _free < DISK_ERROR_KB )); then
        doctor_add host "disk ${_mnt}" error "only ${_gb}G free on ${_mnt} (${_pct}% used) — reclaim: 5dive task reclaim --all --dry-run"
      elif (( _free < DISK_WARN_KB )); then
        doctor_add host "disk ${_mnt}" warn "${_gb}G free on ${_mnt} (${_pct}% used) — one npm install is ~1G; reclaim: 5dive task reclaim --all --dry-run"
      else
        doctor_add host "disk ${_mnt}" ok "${_gb}G free on ${_mnt} (${_pct}% used)"
      fi
    done

    # --- worktree residue (report only, DIVE-1967) ---
    #
    # Counts, never sizes: `du` across a few hundred worktrees would make the
    # dashboard's periodic `doctor --json` take minutes. Sizes come from
    # `5dive task reclaim --all --dry-run`, which is a deliberate ask.
    local _wt _nm _wtn=0 _nmn=0
    while IFS= read -r _wt; do
      [[ -n "$_wt" ]] || continue
      _wtn=$((_wtn + 1))
      while IFS= read -r _nm; do [[ -n "$_nm" ]] && _nmn=$((_nmn + 1)); done < <(wt_node_modules "$_wt")
    done < <(wt_all)
    if (( _nmn > 20 )); then
      doctor_add host worktrees warn "${_wtn} worktrees under $WORKTREE_ROOT carry ${_nmn} node_modules trees (~1G each) — the DIVE-1966 shape; size them with: 5dive task reclaim --all --dry-run"
    else
      doctor_add host worktrees ok "${_wtn} worktrees under $WORKTREE_ROOT, ${_nmn} node_modules trees"
    fi

    # --- quarantined agent homes (report only, DIVE-2165) ---
    doctor_check_reaped_homes

    # --- seats out of the system journal (DIVE-5805) ---
    doctor_check_journal_seats

    # --- every agent can read the tool keys (DIVE-10050) ---
    doctor_check_tool_keys_reach

    if ! command -v needrestart >/dev/null 2>&1 && [[ ! -d /etc/needrestart ]]; then
      doctor_add host needrestart ok "needrestart not installed — no auto-restart cascade risk"
    else
      local nr_listonly=0 nrf
      for nrf in /etc/needrestart/needrestart.conf /etc/needrestart/conf.d/*.conf; do
        [[ -f "$nrf" ]] || continue
        if grep -qE "^[[:space:]]*\\\$nrconf\{restart\}[[:space:]]*=[[:space:]]*'l'" "$nrf" 2>/dev/null; then
          nr_listonly=1; break
        fi
      done
      if (( nr_listonly )); then
        doctor_add host needrestart ok "needrestart is list-only (\$nrconf{restart}='l') — no auto-bounce cascade"
      elif (( DOCTOR_REPAIR )); then
        local nrdrop=/etc/needrestart/conf.d/99-5dive-overrides.conf
        if mkdir -p /etc/needrestart/conf.d 2>/dev/null && printf '%s\n' \
             "# 5dive: LIST services needing restart, never auto-bounce them on a" \
             "# library upgrade. An unattended-upgrades + needrestart cascade once" \
             "# SIGTERM'd every agent mid-turn (ref: needrestart-autorestart-cascade)." \
             "# Controlled restarts run on the host/nightly cron instead." \
             "\$nrconf{restart} = 'l';" > "$nrdrop" 2>/dev/null; then
          doctor_add host needrestart ok "wrote $nrdrop (list-only) — auto-restart cascade neutralized" true true
        else
          doctor_add host needrestart error "failed to write needrestart list-only drop-in (check perms on /etc/needrestart)" true false
        fi
      else
        doctor_add host needrestart warn "needrestart may auto-restart services on library upgrades — a mass agent-bounce cascade risk; fix: 5dive doctor --fix" true false
      fi
    fi
  fi

  # --- shelld reachability (managed platform only) ---
  if (( run_shelld )); then
    if [[ ! -f /etc/5dive/provisioning.env ]]; then
      doctor_add shelld service ok "self-hosted install — shelld only runs on the managed platform"
    else
      local shelld_active
      shelld_active=$(systemctl is-active shelld 2>/dev/null || true)
      if [[ "$shelld_active" == "active" ]]; then
        doctor_add shelld service ok "shelld.service active"
      elif (( DOCTOR_REPAIR )); then
        step "Restarting shelld"
        if systemctl restart shelld >&2 \
           && [[ "$(systemctl is-active shelld 2>/dev/null)" == "active" ]]; then
          doctor_add shelld service ok "shelld restarted" true true
        else
          doctor_add shelld service error "shelld restart failed (check: journalctl -u shelld)" true false
        fi
      else
        doctor_add shelld service error "shelld.service not active (state=$shelld_active)" true false
      fi

      local health_code
      health_code=$(curl -fsS -o /dev/null -w '%{http_code}' --max-time 3 \
        http://127.0.0.1:3101/shell/health 2>/dev/null || echo "000")
      if [[ "$health_code" == "200" ]]; then
        doctor_add shelld health ok "http://127.0.0.1:3101/shell/health -> 200"
      else
        doctor_add shelld health error "shelld health endpoint returned $health_code (expected 200)" false false
      fi
    fi
  fi

  # --- memory hygiene (DIVE-991) ---
  # Scans every agent's per-user memory store (0600, readable here since doctor
  # is root) plus the shared wiki for index drift, dangling [[links]], stale
  # source refs, and near-duplicates. Findings roll up as one doctor check per
  # store (kept coarse so a rotting store doesn't flood the dashboard with rows);
  # `5dive memory doctor --json` gives the itemized list. Non-fatal: a scan
  # failure (e.g. no python) degrades to a single warn, never aborts doctor.
  # --- plugins (marketplace clone freshness, DIVE-2642) ---
  #
  # Per AGENT, never per host: the clone lives under each agent's own $HOME, so a
  # single verdict for "this box" cannot exist. The reference is read from the
  # REMOTE; if that fails the whole check reads UNKNOWN rather than green.
  if (( run_plugins )); then
    local _mp_ref=""
    _mp_ref=$(doctor_marketplace_reference_sha) || _mp_ref=""
    # DIVE-4340: pass the registry seat list so orphan homes are not graded as
    # stale agent clones (they are reported by registry/orphan-seats instead).
    doctor_check_marketplace_clones /home "$_mp_ref" "" "$(doctor_registry_seat_names)"
    # DIVE-4522: and the other plugin question a box can get wrong — a plugin
    # enabled here that no seat can see.
    doctor_check_plugin_seat_registration
    # DIVE-4709: and the layer under it — a seat that cannot READ the record at
    # all, whose every plugin verb therefore dies as "unknown command".
    doctor_check_plugin_record_visibility
    # DIVE-6935: where the dev-team tools come from. Not installed is the
    # normal customer box, so ok; installed but refused is a warn, because
    # then this box runs the core's copy while its owner thinks it runs the
    # plugin's.
    local _dt_line _dt_sev=ok
    _dt_line=$(devteam_status_line 2>/dev/null) || _dt_line="status unreadable"
    [[ "$_dt_line" == *"loaded from"* || "$_dt_line" == *"not installed"* ]] || _dt_sev=warn
    doctor_add plugins devteam "$_dt_sev" "$_dt_line"
    # DIVE-9546: a 5dive-built box without its hosted plugin.
    doctor_check_hosted_plugin

    # DIVE-4697: the plugin path that arrives from OUTSIDE the box. Claude Code
    # 2.1.275 syncs the skills and plugins enabled on the claude.ai ACCOUNT into
    # every session signed in with it, and our auth profiles are shared across
    # seats and boxes — so a toggle in one web UI lands code in every seat on
    # the profile. This check asks the only question that has a proven answer:
    # is the opt-out written where Claude reads it?
    #
    # It sits in `plugins` and NOT in `channels` on purpose. The file is the
    # same, but allowedChannelPlugins gates a synced plugin's CHANNEL only
    # (measured in the 2.1.278 binary) — its skills, commands, hooks, agents and
    # MCP servers load regardless. So the channels category cannot answer this,
    # and an operator asking "what plugin code can reach this box?" runs
    # --category=plugins. WARN, not error: a box missing the keys is exposed to
    # a toggle nobody has flipped, which is a gap to close, not an outage.
    local _sync_ms=/etc/claude-code/managed-settings.json
    if [[ ! -f "$_sync_ms" ]]; then
      doctor_add plugins claudeai-sync warn \
        "$_sync_ms missing — claude.ai account sync of skills/plugins is NOT opted out (DIVE-4697); rerun install.sh" false false
    elif managed_settings_sync_off_ok "$_sync_ms"; then
      doctor_add plugins claudeai-sync ok \
        "claude.ai account sync opted out in $_sync_ms (syncClaudeAiSkills + syncClaudeAiPlugins = false)"
    else
      local _sync_gap=""
      _sync_gap=$(managed_settings_sync_missing "$_sync_ms") || _sync_gap=""
      [[ -n "$_sync_gap" ]] || _sync_gap="syncClaudeAiSkills, syncClaudeAiPlugins"
      if (( DOCTOR_REPAIR )); then
        # Same fixer as the channels check — reconcile_managed_settings sets
        # both keys from FIVEDIVE_MANAGED_SYNC_OFF_JSON. 0=changed, 3=already
        # current (unreachable from this branch, but it is the helper's
        # contract), 1=cannot reconcile.
        reconcile_managed_settings "$_sync_ms"
        case $? in
          0|3) doctor_add plugins claudeai-sync warn \
                 "claude.ai account sync was not opted out ($_sync_gap) — written to $_sync_ms in place (DIVE-4697)" true true ;;
          *)   doctor_add plugins claudeai-sync error \
                 "claude.ai account sync not opted out ($_sync_gap) and $_sync_ms could not be reconciled (no jq, or the file is not valid JSON) — fix it by hand: skills and plugins enabled on the shared claude.ai account load in every seat here (DIVE-4697)" false false ;;
        esac
      else
        doctor_add plugins claudeai-sync warn \
          "claude.ai account sync NOT opted out in $_sync_ms ($_sync_gap) — skills/plugins enabled on the shared claude.ai account load in every seat on this box; fix: sudo 5dive doctor --category=plugins --fix (DIVE-4697)" false false
      fi
    fi
  fi

  if (( run_memory )); then
    # DIVE-4562 — is each seat's consolidation actually transacting? Factored
    # out so it is gradeable without a root shell and a whole box (see
    # tests/doctor_consolidate_transacting_unit.sh).
    doctor_check_consolidate_transacting \
      "${STATE_DIR:-/var/lib/5dive}/memory-consolidate" "${MEMORY_CONSOLIDATE_NOTX_AFTER:-4}"

    local mem_roots=() code_root=""
    d=$(box_projects_root); [[ -d "$d" ]] && code_root="$d"
    # Wiki (shared) + every agent home's memory stores.
    local wd="$d/community/wiki"
    [[ -d "$wd" ]] && mem_roots+=("$wd")
    # DIVE-4340: registry-driven, not /home-driven — a reaped seat's leftover
    # home must not contribute a memory store to the hygiene scan.
    local home _seat _seats
    _seats=$(doctor_registry_seat_names)
    local -a _home_list=(/home/claude)
    if [[ -n "$_seats" ]]; then
      for _seat in $_seats; do _home_list+=("/home/agent-${_seat}"); done
    else
      for home in /home/agent-*; do [[ -d "$home" ]] && _home_list+=("$home"); done
    fi
    for home in "${_home_list[@]}"; do
      [[ -d "$home/.claude/projects" ]] || continue
      local md
      for md in "$home"/.claude/projects/*/memory; do
        [[ -d "$md" ]] && mem_roots+=("$md")
      done
    done
    if (( ${#mem_roots[@]} == 0 )); then
      doctor_add memory stores warn "no memory stores found under /home/*/.claude/projects/*/memory"
    elif ! command -v python3 >/dev/null 2>&1; then
      doctor_add memory scan warn "python3 unavailable — memory hygiene scan skipped"
    else
      local mem_json=""
      mem_json=$(_memory_scan_json "$code_root" "${mem_roots[@]}" 2>/dev/null) || mem_json=""
      if [[ -z "$mem_json" ]] || ! jq -e '.stores' >/dev/null 2>&1 <<<"$mem_json"; then
        doctor_add memory scan warn "hygiene scan produced no parseable output"
      else
        # One row per store: ok when clean, else severity = worst finding with a
        # by-kind tally. The scanner's own roster is authoritative for store
        # names (single-sourced with the finding labels), so stores with zero
        # findings still report ok and the dashboard shows full coverage.
        local store_lines
        store_lines=$(jq -r '
          (.stores | unique) as $all |
          (.findings | group_by(.store) | map({key:.[0].store, value:.}) | from_entries) as $bys |
          $all[] |
          . as $s | ($bys[$s] // []) as $fs |
          {
            store: $s,
            errors: ([$fs[]|select(.severity=="error")]|length),
            warns:  ([$fs[]|select(.severity=="warn")]|length),
            tally:  ($fs | group_by(.kind) | map("\(length) \(.[0].kind)") | join(", "))
          } | @base64
        ' <<<"$mem_json")
        local line
        while IFS= read -r line; do
          [[ -n "$line" ]] || continue
          local rec store errors warns tally sev msg
          rec=$(base64 -d <<<"$line")
          store=$(jq -r '.store' <<<"$rec")
          errors=$(jq -r '.errors' <<<"$rec")
          warns=$(jq -r '.warns' <<<"$rec")
          tally=$(jq -r '.tally' <<<"$rec")
          if (( errors > 0 )); then sev=error
          elif (( warns > 0 )); then sev=warn
          else sev=ok; fi
          if [[ "$sev" == ok ]]; then
            msg="clean"
          else
            msg="$tally (see: 5dive memory doctor --json)"
          fi
          doctor_add memory "$store" "$sev" "$msg"
        done <<<"$store_lines"
      fi
    fi
  fi

  # --- policy: gate auto-clear switches (OSS-21) ---
  # Surface the fleet-wide precedent_autoclear pref so an operator can see, from
  # the one health command, whether tier-1 gates are silently clearing themselves
  # from human precedent. Reads the tasks store directly; a missing store just
  # degrades to a warn (never aborts doctor). ON is reported as a warn severity so
  # it stands out in the summary — it's a deliberately-flipped policy, not a fault.
  if (( run_policy )); then
    if [[ -z "${TASKS_DB:-}" || ! -f "${TASKS_DB:-}" ]]; then
      doctor_add policy precedent-autoclear ok "tasks store absent — precedent auto-clear defaults OFF"
    else
      local _pac
      _pac=$(_task_pref_get precedent_autoclear 2>/dev/null); _pac="${_pac:-off}"
      if [[ "$_pac" == "on" ]]; then
        doctor_add policy precedent-autoclear warn "precedent auto-clear is ON — resolved tier-1 gates with proven human precedent clear without a ping (5dive task precedent off to disable)"
      else
        doctor_add policy precedent-autoclear ok "precedent auto-clear is OFF — every tier-1 gate surfaces to a human"
      fi
    fi

    # DIVE-2328: the FIVE_* override report is assembled here but is NOT a check and
    # never enters DOCTOR_CHECKS. See below the summary for why that matters.
    # DIVE-2336: BOTH arms used to coerce to '{}', which reads as "no overrides set".
    # The empty-string arm is the one the real failure mode reaches (measured: every jq
    # failure position cascades to rc!=0 with EMPTY stdout), so fixing only the visible
    # `|| printf` would have left the live path untouched.
    DOCTOR_ENV_OVERRIDES=$(_env_overrides_json 2>/dev/null)
    # One condition covers BOTH old coercions: a non-zero exit and an empty result both
    # arrive here as empty. The fallback is a CONSTANT, never `_env_ov_unavailable` — that
    # function ships in the same file as the reporter, so it is missing in exactly the
    # cases the fallback exists for.
    [[ -n "$DOCTOR_ENV_OVERRIDES" ]] || DOCTOR_ENV_OVERRIDES="$_5D_ENV_OV_UNAVAILABLE"
  fi

  # --- caps (report; see doctor_build_caps) ---
  # Constant fallback, never a function call: doctor_build_caps ships in this
  # same file, so it is missing in exactly the cases a fallback exists for.
  if (( run_caps )); then
    doctor_build_caps
    [[ -n "$DOCTOR_CAPS" ]] || DOCTOR_CAPS='{"seat":"unknown","sudoGrant":"unknown","runas":"unknown","github:read":{"state":"UNKNOWN","detail":"the capability probe itself failed to run — this is NOT a NO; nothing was measured"},"github:write":{"state":"NO","detail":"push identity is per-seat; the claude-uid borrow is RETIRED for the push class (DIVE-3017)."}}'
  fi

  if (( run_models )); then
    doctor_check_openclaw_model_pins
  fi

  if (( run_mod )); then
    if declare -F doctor_check_mod_seats >/dev/null 2>&1; then
      doctor_check_mod_seats
    else
      doctor_add mod seating ok "mod seating is in the devteam plugin, which this box does not have — nothing probed"
    fi
  fi

  # --- summary + output ---
  local summary
  summary=$(jq -c '{
    total:    length,
    passed:   [.[] | select(.severity == "ok")]    | length,
    warnings: [.[] | select(.severity == "warn")]  | length,
    errors:   [.[] | select(.severity == "error")] | length,
    repaired: [.[] | select(.repaired == true)]    | length
  }' <<<"$DOCTOR_CHECKS")

  # DIVE-2328: env_overrides is a REPORT and rides ALONGSIDE the checks, never inside
  # them. The first cut used doctor_add with severity=ok, reasoning that `ok` is the
  # schema's neutral member because it feeds no warning/error count. True of the PAYLOAD
  # and false at the READER, which is where it matters: the dashboard computes
  # `passing = checks.filter(c => c.severity === "ok").length` and renders that in green,
  # so sixteen configured-knob lines became sixteen PASSED CHECKS — an assertion of health
  # nobody made. Worse, its default view is `checks.filter(c => c.severity !== "ok")`, so
  # the surface built to make an unintended knob FINDABLE was hidden unless you clicked
  # "show all". A neutral value in the payload is not neutral once a consumer sums it.
  # selfcheck already had this right (env_overrides is a sibling of probes/summary and
  # touches no count); this makes doctor agree with it.
  local payload
  payload=$(jq -cn --argjson checks "$DOCTOR_CHECKS" --argjson summary "$summary" \
    --argjson eov "${DOCTOR_ENV_OVERRIDES:-{\}}" \
    --argjson caps "${DOCTOR_CAPS:-null}" \
    '{summary: $summary, checks: $checks, env_overrides: $eov, capabilities: $caps}')

  if (( JSON_MODE )); then
    jq -c '{ok:true, data: .}' <<<"$payload"
  else
    jq -r '
      .checks | group_by(.category) | .[] as $g |
      "── \($g[0].category) ──",
      ($g[] | "  [\(.severity)] \(.name): \(.message)\(if .repaired then " (repaired)" else "" end)"),
      ""
    ' <<<"$payload"
    jq -r '.summary |
      "summary: \(.total) checks, \(.passed) ok, \(.warnings) warn, \(.errors) error" +
      (if .repaired > 0 then ", \(.repaired) repaired" else "" end)
    ' <<<"$payload"
    # Capabilities, above env overrides and below the summary, and likewise a
    # REPORT not results. Two lines, both derived per-seat at run time. The
    # detail is printed in full rather than truncated: on the NO arm the reason
    # IS the payload — a bare NO sends the reader hunting for a password that
    # does not exist.
    jq -r '
      .capabilities // empty |
      "", "── capabilities (per-seat report, not checks) ──",
      "  seat          \(.seat)",
      "  github:read   \(.["github:read"].state)  \(.["github:read"].detail)",
      "  github:write  \(.["github:write"].state)  \(.["github:write"].detail)"
    ' <<<"$payload"
    # Its own section, below the summary, so it reads as a report rather than as results.
    # Prints NOTHING when there is nothing to say — which is why the negative is graded by
    # mutation and not by looking at empty output.
    jq -r '
      .env_overrides // {} |
      ( (.process // [])    | map("  in effect (process env): \(.name)=\(.value)") ) +
      ( (.configured // []) | map("  configured (\(.file)): \(.name)=\(.value)") ) +
      ( (.configured_unreadable // []) | map("  could not read \(.) — configured overrides NOT determined there") )
      | if length > 0 then ["", "── env overrides (report, not checks) ──"] + . else [] end
      | .[]
    ' <<<"$payload"
  fi
  # Always exit 0 — the envelope carries the real state via summary.errors.
  # Matches `auth status` (also informational). CI branches on the payload.
  return 0
}
