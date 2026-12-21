# ── DIVE-4251: `5dive config` — the per-box settings surface ────────────────
#
# Box settings, shared by every seat:
# the company wizard needs somewhere to write a per-box choice that every seat
# reads and no seat can change for itself. `5dive agent config <name> set …` is
# the PER-AGENT surface and could not host this — a box default that each seat
# stores separately is not a box default.
#
# ROOT WRITES, EVERYONE READS. The file lives in STATE_DIR (2750 root:claude),
# so any agent reads it without sudo and only root sets it. A customer who does
# not want graders sets it once, on the box, and every seat honours it.
_box_config_read() {
  local f; f=$(_box_config_path)
  [[ -r "$f" ]] && cat "$f" 2>/dev/null || printf '{}'
}

# DIVE-6410 + DIVE-7143: the box's stored rule for a new seat that names no
# tier — "by-role", "admin", "standard", or empty (unset). Anything else in the
# file reads as empty, so a hand-edited value never reaches a seat.
box_seat_isolation() {
  local v; v=$(jq -r '.seat_isolation // empty' <<<"$(_box_config_read)" 2>/dev/null || true)
  case "$v" in by-role|admin|standard) printf '%s' "$v" ;; esac
}

# DIVE-7143 (lodar 2026-10-28): the rule in force, unset reading by-role, on
# every box. by-role = a seat that leads a team or has no team lead is admin, a
# team member standard (team import pins each seat by where it sits, and
# 5dive-api adds Leadership/Engineering/Ops members); admin = every new seat
# admin (DIVE-6410); standard = the DIVE-1002 rule, the first seat on an empty
# box admin and every later one standard. Read at create time only: no
# existing seat changes with it.
box_seat_rule() {
  local v; v=$(box_seat_isolation)
  printf '%s' "${v:-by-role}"
}

# DIVE-11084 (lodar 2026-12-21): no memory cap by default; an owner opts in.
# on  = a template drop-in capping every seat at 90% of the box's RAM (a share,
#       never a fixed size) with a small swap allowance; daemon-reload applies it
#       to running seats with no restart (measured, systemd 255).
# off = the drop-in is removed, seats go back to no cap.
# A sandboxed seat's own instance drop-in (MemoryMax=512M) still wins.
MEMORY_CAP_DROPIN="${MEMORY_CAP_DROPIN:-/etc/systemd/system/5dive-agent@.service.d/50-memory-cap.conf}"
_memory_cap_apply() {
  if [[ "$1" == on ]]; then
    mkdir -p "$(dirname "$MEMORY_CAP_DROPIN")"
    printf '[Service]\n# DIVE-11084: opted in with 5dive config memory-cap=on\nMemoryMax=90%%\nMemorySwapMax=512M\n' > "$MEMORY_CAP_DROPIN"
  else
    rm -f "$MEMORY_CAP_DROPIN"
  fi
  [[ -n "${FIVE_NO_DAEMON_RELOAD:-}" ]] || systemctl daemon-reload 2>/dev/null || true
}

cmd_box_config() {
  local -a sets=()
  while (( $# )); do
    case "$1" in
      --json) JSON_MODE=1 ;;
      # DIVE-8398: SIGPIPE-proof. 5dive-api's partner build runs
      # `5dive config --help | grep -q 'seat-isolation=…'` under pipefail; the help
      # is several pipe writes long, so a grep that exits on its match could kill
      # this with SIGPIPE and the build would read "old CLI" and skip the step.
      -h|--help) ( trap '' PIPE; printf '%s\n' \
        "usage: 5dive config                 # show this box's settings" \
        "       5dive config verify=<always|delivered-only|never>" \
        "       5dive config verify-small=<lines>|off" \
        "       5dive config coauthor=<on|off>" \
        "       5dive config memory-cap=<on|off>   # opt in: cap each agent at 90% of RAM (default off)" \
        "       5dive config pace-week=<soft>/<hard>|off|default" \
        "       5dive config pace-5h=<pct>|off|default" \
        "       5dive config reflex-receipts=on|off|default" \
        "       5dive config reflex-model=<model id>|default" \
        "       5dive config reflex-key=- < keyfile     # the key is read from stdin, never argv" \
        "       5dive config reflex-key=clear" \
        "       5dive config reflex-endpoint=<url>|default" \
        "       5dive config reflex-api=decisions|systemone|chat|default" \
        "       5dive config reflex-endpoint-key=- < keyfile | clear" \
        "       5dive config openrouter-key=- < keyfile | clear" \
        "       5dive config mod-seat=on|off|default" \
        "       5dive config telegram-app=on|off|default" \
        "       5dive config seat-isolation=by-role|admin|standard|default" \
        "       5dive config unbranded-links=on|off|default" \
        "       5dive config unbranded-app-name=<name>|default unbranded-app-url=<https origin>|default" \
        "       5dive config gate-reminders=daily[@HH]|per-gate|default" \
        "       5dive config agent-task-cap=<rows>|off|default" \
        "       5dive config wake-protected=<names>|none|default" \
        "       5dive config own-orgs=<github orgs>|none|default" \
        "       5dive config principals=<names>|none|default" \
        "       5dive config projects-root=<dir>|none|default" \
        "       5dive config local-only on|off|status|check   # nothing leaves your network (see: 5dive config local-only --help)" \
        "" \
        "  verify   whether a task on this box gets a grader session." \
        "             always          every standard row is graded" \
        "             delivered-only  only rows bound to a delivery (default when unset)" \
        "             never           no row is graded by default" \
        "           A row always wins over the box: 'task add --verify' demands a" \
        "           grade on a 'never' box, 'task add --no-verify' skips one on 'always'." \
        "" \
        "  verify-small  how SMALL a delivery has to be to close without a grader." \
        "             <lines>  a delivery under this many changed lines (additions +" \
        "                      deletions, across the whole PR) books no grader:" \
        "                      CI grades it and the merge seat merges it on green" \
        "             off      every delivery is graded on its own merits (default)" \
        "           Paths override the number: anything touching the scheduler, the task" \
        "           store, credentials, deploy, a shared lib, sudo policy, systemd, the" \
        "           schema or the provisioning scripts is never small, at any size." \
        "           'task add --verify' still demands a grade whatever the size." \
        "" \
        "  pace-week  how much of an account's WEEK the heartbeat spends before it" \
        "             paces the account's seats (DIVE-4430)." \
        "             <soft>/<hard>  past <soft>% of the week only high/urgent rows run;" \
        "                            past <hard>% only urgent ones (default 95/95:" \
        "                            below 95% everything runs, at 95% only urgent)." \
        "                            Integers, soft <= hard <= 100." \
        "             off            no weekly floor at all" \
        "             default        clear back to 95/95" \
        "  pace-5h    the same for the 5-hour session window: past <pct>% only urgent" \
        "             rows run (default 95); off, or default." \
        "           An explicit FIVE_PACE_7D_SOFT / FIVE_PACE_7D_HARD / FIVE_PACE_5H in the" \
        "           heartbeat's environment still wins over this setting. The source shown" \
        "           names the environment of THIS shell, not of the heartbeat's cron line." \
        "" \
        "  reflex-receipts  whether scheduler decisions are recorded for 'reflex replay'" \
        "             (default on). FIVEDIVE_REFLEX_RECEIPTS=0 in the environment still wins." \
        "  reflex-model     the model the reference replay backend asks (default" \
        "             ${REFLEX_MODEL_DEFAULT:-typesafe/jev-1.13}); a replay's own --model wins." \
        "             On OpenRouter it is provider/model; on a custom endpoint, any id" \
        "             that server knows (a local Laya: typed-decisions)." \
        "  reflex-key       optional: a separate OpenRouter key for reflex only, written" \
        "             root-only 600 to $(declare -F _reflex_key_file >/dev/null && _reflex_key_file || printf /etc/5dive/reflex-openrouter.key)." \
        "             When present it wins over openrouter-key for reflex; without it" \
        "             reflex uses openrouter-key. Write-only; 'config' shows set or unset" \
        "             and which of the two reflex is using (reflex-key-source)." \
        "  reflex-endpoint  where decisions are sent: a full http(s) URL, e.g." \
        "             http://127.0.0.1:8000/v1/systemone for a local Laya. default is" \
        "             OpenRouter. No credentials or query string in the URL. The" \
        "             OpenRouter key is never sent to a custom endpoint." \
        "  reflex-api       the wire format: decisions (OpenRouter's Decisions API)," \
        "             systemone (Jev/Laya, the same body), chat (chat completions)." \
        "             default reads it off the endpoint's path, else decisions." \
        "  reflex-endpoint-key  an optional bearer for the custom endpoint, from stdin," \
        "             root-only 600 at $(declare -F _reflex_endpoint_key_file >/dev/null && _reflex_endpoint_key_file || printf /etc/5dive/reflex-endpoint.key)." \
        "  openrouter-key  the box's OpenRouter key, used by reflex and voice," \
        "             written 640 root:claude-keys to" \
        "             ${CONNECTORS_DIR:-/etc/5dive/connectors}/openrouter.env as OPENROUTER_API_KEY." \
        "             Admin seats read it. A standard seat never does: it reaches reflex" \
        "             through its sudo grant (reflex status, pick-ref, login-marker)," \
        "             which reads the key as root, so setting it before or after a hire" \
        "             ends the same." \
        "             Read from a pipe only: a terminal on stdin is refused." \
        "             Write-only: 'config' shows set or unset, never the key." \
        "  openrouter-key.<plugin>  that plugin's OWN OpenRouter key (e.g." \
        "             openrouter-key.voice=-), written to openrouter-<plugin>.env. The" \
        "             plugin reads it first, else the shared openrouter-key, so its" \
        "             spend shows under its own key in OpenRouter's per-key usage." \
        "             'config' reports which key each consumer uses (openrouter-keys)." \
        "  mod-seat     whether a NEW claude seat gets the mod tool-call guard at create" \
        "             time, and whether 'doctor --category=mod' probes seats (DIVE-4936)." \
        "             Default off. Needs the devteam plugin; without it this does nothing." \
        "  telegram-app whether this box's agent bots answer /app with a button that opens" \
        "             5dive inside Telegram, signed into the box owner's account (DIVE-5185)." \
        "             Default on; off hides nothing else and changes no other command." \
        "  seat-isolation  the tier a NEW agent gets when its create or import names no" \
        "             --isolation (DIVE-6410, DIVE-7143). by-role (the default) = a seat" \
        "             that leads a team, or has no team lead, is admin; a team member is" \
        "             standard (team import sets each seat by where it sits). A pack's" \
        "             manifest can narrow a lone import, never widen it. admin = every new" \
        "             seat admin. standard = the first seat on an empty box admin, later" \
        "             seats standard. An explicit --isolation always wins." \
        "             Existing seats are not changed: 'agent grant <name> admin' does that." \
        "  unbranded-links  on = a private app's link and its locked page carry no brand" \
        "             (DIVE-9823): the link uses app_key and the page names no one. Links" \
        "             already handed out keep working. Off by default." \
        "  unbranded-app-name / unbranded-app-url  with unbranded-links on, the locked page" \
        "             says «Its owner opens it in the <name> app» and links to the url (DIVE-10723)." \
        "             Letters, digits, spaces, . and - for the name; an https origin for the url." \
        "             Existing private apps take it on their next 'route set <name> --private'." \
        "  account-poll  on = the heartbeat reads every Claude account's 5h/7d usage from" \
        "             the provider every 10 min, busy or not (DIVE-6713). Off by default." \
        "  gate-reminders  how often the owner is reminded about open questions (DIVE-8398)." \
        "             per-gate (the default) = each question +1h after it is asked, then" \
        "             every 24h on its own clock. daily[@HH] = all of them in ONE message" \
        "             a day at HH:00 UTC (default 09); urgent questions keep their own" \
        "             clock. There is no off: FIVEDIVE_GATE_RENAG=0 in root's cron is the" \
        "             only full silence (a question's first message still goes out)." \
        "             Changing it tells the owner, naming who changed it." \
        "  agent-task-cap  how many low/medium tasks ONE AGENT may add in a rolling 24h" \
        "             (DIVE-9262). Off by default. A task a person adds is never capped," \
        "             and neither is a high or urgent one. Turn it on: agent-task-cap=15." \
        "  wake-protected  agents that never go cold, comma-separated (DIVE-9315). Unset by default." \
        "  own-orgs   GitHub orgs that are this box's own (DIVE-9315). An agent may not ask a" \
        "             person to merge or push on one of them when a seat could. Unset by default." \
        "  principals  names that may file tasks without being an agent, e.g. the owner (DIVE-9315)." \
        "  projects-root  where this box keeps its checkouts and community/wiki (DIVE-9315)." \
        "             Default: ${DEFAULT_WORKDIR:-/home/claude/projects}. \$FIVE_PROJECTS_ROOT wins over it." \
        "             For these four, none = empty, and an unset one takes the devteam plugin's value." ) 2>/dev/null || true
        return 0 ;;
      -*) fail "$E_USAGE" "unknown flag: $1" ;;
      *=*) sets+=("$1") ;;
      *)  fail "$E_USAGE" "usage: 5dive config [<key>=<value>]  (keys: verify, verify-small, coauthor, pace-week, pace-5h, reflex-receipts, reflex-model, reflex-key, reflex-endpoint, reflex-api, reflex-endpoint-key, openrouter-key, openrouter-key.<plugin>, mod-seat, telegram-app, seat-isolation, unbranded-links, unbranded-app-name, unbranded-app-url, account-poll, gate-reminders, agent-task-cap, wake-protected, own-orgs, principals, projects-root, memory-cap)" ;;
    esac
    shift
  done

  if (( ${#sets[@]} == 0 )); then
    local policy; policy=$(box_verify_policy)
    local src="box default" configured="" cfg
    cfg=$(_box_config_path)
    [[ -r "$cfg" ]] && configured=$(jq -r '.verify // empty' "$cfg" 2>/dev/null || printf '')
    [[ -n "$configured" ]] || src="unset — defaulting to 'delivered-only'"
    [[ "${FIVE_VERIFY_DEFAULT:-1}" == "0" ]] && src="FIVE_VERIFY_DEFAULT=0 in this environment"
    local small; small=$(box_verify_small)
    local ssrc="off — every delivery is graded on its own merits"
    [[ "$small" != "off" ]] && ssrc="a delivery under ${small} changed lines closes without a grader (DIVE-4559)"
    local coauthor; coauthor=$(jq -r '.coauthor // "on"' <<<"$(_box_config_read)" 2>/dev/null || printf on)
    [[ "$coauthor" == on || "$coauthor" == off ]] || coauthor=on
    # DIVE-4890: the effective floors and where each came from, off the SAME
    # loader the heartbeat and the digest use.
    local pw="unknown" p5="unknown" pws="the pacing floor is not in this process" p5s
    p5s="$pws"
    if declare -F _pace_floors_load >/dev/null 2>&1; then
      pw=$(_pace_week_effective); p5=$(_pace_5h_effective)
      _pace_floors_load; pws="$_PACE_WEEK_SRC"; p5s="$_PACE_5H_SRC"
    fi
    # DIVE-4915: reflex's settings, each with its source. The key is reported as
    # set/unset only — this path never opens the key file.
    local rr="on" rrs="reflex is not in this build" rm="" rms="" rk="unknown"
    local re="default" res="" ra="decisions" ras="" rek="unknown" rc="unknown" rks="unknown"
    if declare -F reflex_receipts_resolve >/dev/null 2>&1; then
      reflex_receipts_resolve; reflex_model_resolve
      rr="$_REFLEX_RECEIPTS"; rrs="$_REFLEX_RECEIPTS_SRC"; rm="$_REFLEX_MODEL"; rms="$_REFLEX_MODEL_SRC"
      # DIVE-5043: reflex-key is "does reflex have a key"; the source says whether
      # it is the root-only override (file) or the box's openrouter-key (connector).
      rk=$(reflex_key_status); rks=$(reflex_key_source)
      # DIVE-4932: the endpoint, its wire format, its own key, and whether the
      # box can make a call at all.
      rc=$(reflex_configured); reflex_endpoint_resolve
      re="$_REFLEX_ENDPOINT"; res="$_REFLEX_ENDPOINT_SRC"; ra="$_REFLEX_API"; ras="$_REFLEX_API_SRC"
      rek=$(reflex_endpoint_key_status)
    fi
    # DIVE-4936: whether new claude seats get the mod guard. The seating code is
    # the devteam plugin's (core/lib/mod_seat.sh, DIVE-9307): without it, off.
    # DIVE-5026: the connector-store OpenRouter key, set/unset only. The
    # dashboard reads this field's PRESENCE to know the box can take the key
    # from a form instead of a terminal.
    local ok_k; ok_k=$(openrouter_key_status)
    local okeys; okeys=$(openrouter_keys_json)
    local ms=off
    if declare -F mod_seat_enabled >/dev/null 2>&1 && mod_seat_enabled; then ms=on; fi
    # DIVE-5185: the /app button; anything but "off" is on.
    local ta; ta=$(jq -r '.telegram_app // "on"' <<<"$(_box_config_read)" 2>/dev/null || printf on)
    [[ "$ta" == off ]] || ta=on
    # DIVE-6410/7143: the rule a new seat gets when nothing names a tier.
    local si; si=$(box_seat_rule)
    # DIVE-9823: private-app links and locked pages with no brand; anything but "on" is off.
    local ul=off; if box_unbranded_links; then ul=on; fi
    local uan uau; uan=$(box_unbranded_app_name); uau=$(box_unbranded_app_url)
    # DIVE-6713: the account-usage poll; anything but "on" is off. The
    # dashboard reads this field's PRESENCE to know the box can take the toggle.
    local ap; ap=$(jq -r '.account_poll // "off"' <<<"$(_box_config_read)" 2>/dev/null || printf off)
    [[ "$ap" == on ]] || ap=off
    # DIVE-8398: the reminder cadence, the hour in UTC and where it came from.
    local _GATE_REM_MODE="per-gate" _GATE_REM_HOUR="" _GATE_REM_SRC="default" gr grs="per question"
    if declare -F gate_reminders_resolve >/dev/null 2>&1; then
      gate_reminders_resolve; grs="$(gate_reminders_text); ${_GATE_REM_SRC}"
    fi
    gr="$_GATE_REM_MODE"; [[ "$gr" == daily ]] && gr="daily@$(printf '%02d' "$_GATE_REM_HOUR")"
    # DIVE-9262: the per-agent filing cap and whether it came from this box's
    # setting or the devteam plugin's default.
    local atc atcs="default off"
    atc=$(box_agent_task_cap)
    if [[ -n "$(jq -r '.agent_task_cap // empty' <<<"$(_box_config_read)" 2>/dev/null)" ]]; then atcs="set on this box"
    elif [[ "$atc" != off ]]; then atcs="the devteam plugin's default"; fi
    # DIVE-9315: the names and the path that used to be written into the core.
    local wp oo pr prt
    wp=$(box_named_setting wake_protected); oo=$(box_named_setting own_orgs)
    pr=$(box_named_setting principals); prt=$(box_projects_root)
    ok "verify = ${policy} (${src})
verify-small = ${small} (${ssrc})
coauthor = ${coauthor} (box-wide, default on)
pace-week = ${pw} (${pws})
pace-5h = ${p5} (${p5s})
reflex-receipts = ${rr} (${rrs})
reflex-model = ${rm} (${rms})
reflex-key = ${rk}
reflex-key-source = ${rks} ($(_reflex_key_source_text "$rks"))
reflex-endpoint = ${re} (${res})
reflex-api = ${ra} (${ras})
reflex-endpoint-key = ${rek}
reflex-configured = ${rc}
openrouter-key = ${ok_k}
openrouter-keys = $(jq -r '"reflex: \(.reflex) · " + (if (.plugins | length) == 0 then "every plugin: shared" else ((.plugins | keys | map(. + ": own") | join(" · ")) + " · any other plugin: shared") end)' <<<"$okeys")
mod-seat = ${ms} (box-wide, default off)
telegram-app = ${ta} (box-wide, default on)
seat-isolation = ${si} (box-wide; default by-role = leads and solo agents admin, team members standard)
unbranded-links = ${ul} (box-wide, default off)
unbranded-app-name = ${uan:-none}
unbranded-app-url = ${uau:-none}
account-poll = ${ap} (box-wide, default off)
gate-reminders = ${gr} (${grs})
agent-task-cap = ${atc} (${atcs}; a person's tasks and high/urgent are never capped)
wake-protected = ${wp:-none}
own-orgs = ${oo:-none}
principals = ${pr:-none}
projects-root = ${prt}" \
       '{verify:$v, source:$s, verify_small:$sm, coauthor:$c, pace_week:$pw, pace_week_source:$pws, pace_5h:$p5, pace_5h_source:$p5s,
         reflex_receipts:$rr, reflex_receipts_source:$rrs, reflex_model:$rm, reflex_model_source:$rms, reflex_key:$rk, reflex_key_source:$rks,
         reflex_endpoint:$re, reflex_endpoint_source:$res, reflex_api:$ra, reflex_api_source:$ras, reflex_endpoint_key:$rek,
         reflex_configured:(if $rc == "true" then true elif $rc == "false" then false else null end), openrouter_key:$ok, openrouter_keys:$oks, mod_seat:$ms, telegram_app:$ta, seat_isolation:$si, unbranded_links:$ul, unbranded_app_name:(if $uan == "" then null else $uan end), unbranded_app_url:(if $uau == "" then null else $uau end), account_poll:$ap,
         gate_reminders:$gr, gate_reminders_hour_utc:(if $grh == "" then null else ($grh|tonumber) end), gate_reminders_source:$grsrc, agent_task_cap:$atc, agent_task_cap_source:$atcs,
         wake_protected:($wp|split(" ")|map(select(. != ""))), own_orgs:($oo|split(" ")|map(select(. != ""))),
         principals:($pr|split(" ")|map(select(. != ""))), projects_root:$prt, path:$p}' \
       --arg wp "$wp" --arg oo "$oo" --arg pr "$pr" --arg prt "$prt" \
       --arg atc "$atc" --arg atcs "$atcs" \
       --arg gr "$_GATE_REM_MODE" --arg grh "$_GATE_REM_HOUR" --arg grsrc "$_GATE_REM_SRC" \
       --arg ms "$ms" --arg ok "$ok_k" --arg ta "$ta" --arg si "$si" --arg ul "$ul" --arg uan "$uan" --arg uau "$uau" --arg ap "$ap" --argjson oks "$okeys" \
       --arg v "$policy" --arg s "$src" --arg sm "$small" --arg c "$coauthor" \
       --arg pw "$pw" --arg pws "$pws" --arg p5 "$p5" --arg p5s "$p5s" \
       --arg rr "$rr" --arg rrs "$rrs" --arg rm "$rm" --arg rms "$rms" --arg re "$re" --arg res "$res" \
       --arg ra "$ra" --arg ras "$ras" --arg rek "$rek" --arg rks "$rks" --arg rc "$rc" --arg rk "$rk" --arg p "$(_box_config_path)"
    return 0
  fi

  # VALIDATE BEFORE require_root. A typo'd value is a typo whether or not the
  # caller is root, and refusing it with "must run as root" sends the reader
  # after the wrong problem — they sudo, and only then learn the value was wrong.
  local kv k v json key_op="" key_val="" ekey_op="" ekey_val="" okey_op="" okey_val="" okey_for=""
  # DIVE-4932: reflex-model and reflex-api are judged against the endpoint this
  # command LEAVES the box with, so `reflex-endpoint=<laya> reflex-model=english`
  # works in either order and in one call.
  local next_ep; next_ep=$(jq -r '.reflex_endpoint // empty | strings' <<<"$(_box_config_read)" 2>/dev/null || true)
  for kv in "${sets[@]}"; do
    case "${kv%%=*}" in reflex-endpoint|reflex_endpoint) next_ep="${kv#*=}"; [[ "$next_ep" == default ]] && next_ep="" ;; esac
  done
  for kv in "${sets[@]}"; do
    k="${kv%%=*}"; v="${kv#*=}"
    case "$k" in
      # DIVE-4915. Error messages here NEVER quote the value: a key pasted inline
      # by mistake must not be echoed back into a terminal, a log or an API body.
      reflex-key|reflex_key)
        case "$v" in
          -)     [[ "$ekey_op" == set ]] && fail "$E_VALIDATION" "reflex-key=- and reflex-endpoint-key=- both read stdin: set them in two calls. Nothing was written"
                 [[ "$okey_op" == set ]] && fail "$E_VALIDATION" "reflex-key=- and openrouter-key=- both read stdin: set them in two calls. Nothing was written"
                 key_op="set"
                 IFS= read -r key_val || true
                 key_val="${key_val%$'\r'}"
                 [[ "$key_val" =~ ^[A-Za-z0-9_.:-]{16,256}$ ]] \
                   || fail "$E_VALIDATION" "reflex-key: stdin did not hold one key (16-256 characters of A-Z a-z 0-9 _ . : -); nothing was written" ;;
          clear) key_op=clear ;;
          *)     fail "$E_VALIDATION" "reflex-key is read from stdin only: use reflex-key=- (or reflex-key=clear). The value you passed was not used or stored" ;;
        esac ;;
      # DIVE-4932. Same rules as reflex-key; one stdin, so one key per call.
      reflex-endpoint-key|reflex_endpoint_key)
        case "$v" in
          -)     [[ "$key_op" == set ]] && fail "$E_VALIDATION" "reflex-key=- and reflex-endpoint-key=- both read stdin: set them in two calls. Nothing was written"
                 [[ "$okey_op" == set ]] && fail "$E_VALIDATION" "reflex-endpoint-key=- and openrouter-key=- both read stdin: set them in two calls. Nothing was written"
                 ekey_op="set"
                 IFS= read -r ekey_val || true
                 ekey_val="${ekey_val%$'\r'}"
                 [[ "$ekey_val" =~ ^[A-Za-z0-9_.:~+/=-]{8,512}$ ]] \
                   || fail "$E_VALIDATION" "reflex-endpoint-key: stdin did not hold one token (8-512 characters of A-Z a-z 0-9 _ . : ~ + / = -); nothing was written" ;;
          clear) ekey_op=clear ;;
          *)     fail "$E_VALIDATION" "reflex-endpoint-key is read from stdin only: use reflex-endpoint-key=- (or reflex-endpoint-key=clear). The value you passed was not used or stored" ;;
        esac ;;
      # DIVE-5026. The connector-store key (voice's). Same rules as reflex-key,
      # plus: a TERMINAL on stdin is refused rather than read. An echoing
      # `read` would put the key on screen, and a hidden prompt here would be a
      # second secret UI; the pipe is the one way in (the dashboard sends it on
      # the exec tunnel's stdin).
      openrouter-key|openrouter_key|openrouter-key.*|openrouter_key.*)
        # DIVE-5043: openrouter-key.<plugin> is that plugin's OWN key, so its
        # spend shows under a key of its own in OpenRouter's per-key usage; the
        # plugin reads it first and falls back to the shared key. One OpenRouter
        # key per call, shared or per-plugin: two ops would need two stdins.
        [[ -n "$okey_op" ]] && fail "$E_VALIDATION" "set one OpenRouter key per call (openrouter-key or openrouter-key.<plugin>). Nothing was written"
        okey_for=""
        if [[ "$k" == *.* ]]; then
          okey_for="${k#*.}"
          [[ "$okey_for" == reflex ]] && fail "$E_VALIDATION" "reflex's own key is reflex-key=- (root-only). Nothing was written"
          [[ "$okey_for" =~ ^[a-z0-9][a-z0-9-]{0,39}$ ]] \
            || fail "$E_VALIDATION" "openrouter-key.<plugin>: the plugin name must be 1-40 characters of a-z 0-9 - (e.g. openrouter-key.voice). Nothing was written"
        fi
        case "$v" in
          -)     [[ "$key_op" == set || "$ekey_op" == set ]] \
                   && fail "$E_VALIDATION" "openrouter-key=- and another key=- both read stdin: set them in two calls. Nothing was written"
                 [[ -t 0 ]] && fail "$E_VALIDATION" "openrouter-key=- reads the key from a pipe, not a terminal (e.g. printf '%s\n' \"\$KEY\" | sudo 5dive config openrouter-key=-). Nothing was read or written"
                 okey_op="set"
                 IFS= read -r okey_val || true
                 okey_val="${okey_val%$'\r'}"
                 [[ "$okey_val" =~ ^[A-Za-z0-9_.:-]{16,256}$ ]] \
                   || fail "$E_VALIDATION" "openrouter-key: stdin did not hold one key (16-256 characters of A-Z a-z 0-9 _ . : -); nothing was written" ;;
          clear) okey_op=clear ;;
          *)     fail "$E_VALIDATION" "openrouter-key is read from stdin only: use openrouter-key=- (or openrouter-key=clear). The value you passed was not used or stored" ;;
        esac ;;
      reflex-endpoint|reflex_endpoint) [[ "$v" == default ]] || reflex_endpoint_valid "$v" \
                || fail "$E_VALIDATION" "reflex-endpoint takes a full http(s) URL with no credentials, query string or fragment (at most 200 characters, e.g. http://127.0.0.1:8000/v1/systemone), or default — got '${v:0:200}'" ;;
      reflex-api|reflex_api)
        case "$v" in
          decisions|chat|default) ;;
          systemone) [[ -n "$next_ep" ]] \
                || fail "$E_VALIDATION" "reflex-api=systemone needs a custom reflex-endpoint: OpenRouter does not serve it. Set reflex-endpoint=<url> in the same call" ;;
          *) fail "$E_VALIDATION" "reflex-api takes one of: decisions, systemone, chat, default — got '$v'" ;;
        esac ;;
      reflex-receipts|reflex_receipts) [[ "$v" == on || "$v" == off || "$v" == default ]] \
                || fail "$E_VALIDATION" "reflex-receipts takes one of: on, off, default — got '$v'" ;;
      reflex-model|reflex_model)
        if [[ -n "$next_ep" ]]; then
          [[ "$v" == default || ( ${#v} -le 100 && "$v" =~ $REFLEX_MODEL_ANY_RE ) ]] \
            || fail "$E_VALIDATION" "reflex-model takes the custom endpoint's model id (at most 100 characters of A-Z a-z 0-9 . _ ~ : / -), or default — got '${v:0:100}'"
        else
          [[ "$v" == default || ( ${#v} -le 100 && "$v" =~ $REFLEX_MODEL_RE ) ]] \
            || fail "$E_VALIDATION" "reflex-model takes an OpenRouter model id like ${REFLEX_MODEL_DEFAULT} (provider/model, at most 100 characters), or default — got '${v:0:100}'. On a custom reflex-endpoint any id is accepted"
        fi ;;
      verify) _verify_policy_valid "$v" \
                || fail "$E_VALIDATION" "verify takes one of: ${_VERIFY_POLICIES// /, } — got '$v'" ;;
      # DIVE-4559. `verify-small` on the command line, `.verify_small` in the
      # file: the hyphen is the CLI convention every other 5dive flag uses and
      # the underscore is jq-addressable without quoting. Both spellings are
      # accepted here so a caller who read the JSON cannot be told their own
      # key is unknown.
      verify-small|verify_small) _verify_small_valid "$v" \
                || fail "$E_VALIDATION" "verify-small takes a positive number of changed lines, or 'off' — got '$v'" ;;
      coauthor) [[ "$v" == on || "$v" == off ]] \
                || fail "$E_VALIDATION" "coauthor takes one of: on, off — got '$v'" ;;
      # DIVE-11084: the agent memory cap is OPT-IN (lodar 2026-12-21).
      memory-cap|memory_cap) [[ "$v" == on || "$v" == off ]] \
                || fail "$E_VALIDATION" "memory-cap takes one of: on, off — got '$v'" ;;
      # DIVE-4936. Stored as .mod_seat; `default` clears it (= off).
      mod-seat|mod_seat) [[ "$v" == on || "$v" == off || "$v" == default ]] \
                || fail "$E_VALIDATION" "mod-seat takes one of: on, off, default — got '$v'" ;;
      # DIVE-5185. Stored as .telegram_app; `default` clears it (= on).
      telegram-app|telegram_app) [[ "$v" == on || "$v" == off || "$v" == default ]] \
                || fail "$E_VALIDATION" "telegram-app takes one of: on, off, default — got '$v'" ;;
      # DIVE-6410/7143. Stored as .seat_isolation; `default` clears it (= by-role).
      seat-isolation|seat_isolation) [[ "$v" == by-role || "$v" == admin || "$v" == standard || "$v" == default ]] \
                || fail "$E_VALIDATION" "seat-isolation takes one of: by-role, admin, standard, default — got '$v'" ;;
      # DIVE-9823. Stored as .unbranded_links; `default` clears it (= off).
      unbranded-links|unbranded_links) [[ "$v" == on || "$v" == off || "$v" == default ]] \
                || fail "$E_VALIDATION" "unbranded-links takes one of: on, off, default — got '$v'" ;;
      # DIVE-10723. Stored as .unbranded_app_name / .unbranded_app_url; `default` clears.
      unbranded-app-name|unbranded_app_name) [[ "$v" == default ]] || box_app_name_valid "$v" \
                || fail "$E_VALIDATION" "unbranded-app-name takes a name of letters, digits, spaces, . and - (at most 60), or default — got '${v:0:60}'" ;;
      unbranded-app-url|unbranded_app_url) [[ "$v" == default ]] || box_app_url_valid "$v" \
                || fail "$E_VALIDATION" "unbranded-app-url takes an https origin like https://app.example.com (no path), or default — got '${v:0:80}'" ;;
      # DIVE-6713. Stored as .account_poll; `default` clears it (= off). Our
      # own boxes only for now: it polls every Claude account every 10 min.
      account-poll|account_poll) [[ "$v" == on || "$v" == off || "$v" == default ]] \
                || fail "$E_VALIDATION" "account-poll takes one of: on, off, default — got '$v'" ;;
      # DIVE-8398. Stored as .gate_reminders; `default` clears it (= per-gate).
      # No `off`: a value any sudo-5dive seat can write must never mute the owner.
      gate-reminders|gate_reminders) gate_reminders_valid "$v" \
                || fail "$E_VALIDATION" "gate-reminders takes daily, daily@<hour 0-23 UTC>, per-gate, or default — got '${v:0:40}'. There is no off: reminders can be bundled, not silenced" ;;
      # DIVE-9262. Stored as .agent_task_cap; `default` clears it (= off, or the
      # devteam plugin's default on a box that has it).
      agent-task-cap|agent_task_cap) [[ "$v" == default ]] || _agent_task_cap_valid "$v" \
                || fail "$E_VALIDATION" "agent-task-cap takes a number of tasks per agent per 24h (1-9999), off, or default — got '${v:0:40}'" ;;
      # DIVE-9315. Stored space-separated under the underscore name; `default`
      # clears it (= the devteam plugin's value, or empty), `none` = empty.
      wake-protected|wake_protected|own-orgs|own_orgs|principals) _box_name_list_valid "$v" || [[ "$v" == default ]] \
                || fail "$E_VALIDATION" "$k takes names separated by commas (letters, digits, . _ -), none, or default — got '${v:0:40}'" ;;
      projects-root|projects_root) _box_projects_root_valid "$v" || [[ "$v" == default || "$v" == none ]] \
                || fail "$E_VALIDATION" "projects-root takes an absolute directory (letters, digits, . _ - /), none, or default — got '${v:0:40}'" ;;
      # DIVE-4890. Validated in full before anything is written, like every key
      # above: one bad value in a multi-key call writes none of them.
      pace-week|pace_week) _pace_week_valid "$v" \
                || fail "$E_VALIDATION" "pace-week takes <soft>/<hard> (integers, soft <= hard <= 100, e.g. 85/95), off, or default — got '$v'" ;;
      pace-5h|pace_5h) _pace_5h_valid "$v" \
                || fail "$E_VALIDATION" "pace-5h takes a percentage (an integer 0-100, e.g. 85), off, or default — got '$v'" ;;
      *) fail "$E_VALIDATION" "unknown box setting: $k (keys: verify, verify-small, coauthor, pace-week, pace-5h, reflex-receipts, reflex-model, reflex-key, reflex-endpoint, reflex-api, reflex-endpoint-key, openrouter-key, openrouter-key.<plugin>, mod-seat, telegram-app, seat-isolation, unbranded-links, unbranded-app-name, unbranded-app-url, account-poll, gate-reminders, agent-task-cap, wake-protected, own-orgs, principals, projects-root, memory-cap)" ;;
    esac
  done
  require_root
  json=$(_box_config_read)
  # DIVE-8398: the reminder cadence BEFORE this write, so the owner is told only
  # when it really changes (a repeated identical set sends nothing).
  local _GATE_REM_MODE _GATE_REM_HOUR _GATE_REM_SRC gr_before="" _gr_have=0
  if declare -F gate_reminders_resolve >/dev/null 2>&1; then
    _gr_have=1; gate_reminders_resolve; gr_before="$(gate_reminders_text)"
  fi
  local -a applied=()
  # DIVE-4559: WRITE THE KEY THAT WAS SET. This loop hardcoded `.verify = $v`
  # while iterating over every key — harmless with one key, and a silent
  # mis-write the moment there were two (`verify-small=30` would have stored
  # "30" as the verification POLICY, which `box_verify_policy` then discards as
  # invalid: the setting vanishes and the command reports success).
  for kv in "${sets[@]}"; do
    k="${kv%%=*}"; v="${kv#*=}"
    # DIVE-4890: `default` on a pace key CLEARS it rather than storing the word,
    # so the loader falls through to the built-in floor and the file stops
    # carrying a setting nobody chose.
    case "$k" in
      reflex-key|reflex_key) applied+=("reflex-key"); continue ;;
      reflex-endpoint-key|reflex_endpoint_key) applied+=("reflex-endpoint-key"); continue ;;
      openrouter-key|openrouter_key) applied+=("openrouter-key"); continue ;;
      openrouter-key.*|openrouter_key.*) applied+=("openrouter-key.${k#*.}"); continue ;;
    esac
    if [[ "$v" == default && ( "$k" == pace-week || "$k" == pace_week || "$k" == pace-5h || "$k" == pace_5h \
          || "$k" == reflex-receipts || "$k" == reflex_receipts || "$k" == reflex-model || "$k" == reflex_model \
          || "$k" == reflex-endpoint || "$k" == reflex_endpoint || "$k" == reflex-api || "$k" == reflex_api \
          || "$k" == mod-seat || "$k" == mod_seat || "$k" == telegram-app || "$k" == telegram_app \
          || "$k" == seat-isolation || "$k" == seat_isolation \
          || "$k" == unbranded-links || "$k" == unbranded_links \
          || "$k" == unbranded-app-name || "$k" == unbranded_app_name || "$k" == unbranded-app-url || "$k" == unbranded_app_url \
          || "$k" == account-poll || "$k" == account_poll \
          || "$k" == gate-reminders || "$k" == gate_reminders \
          || "$k" == agent-task-cap || "$k" == agent_task_cap \
          || "$k" == wake-protected || "$k" == wake_protected || "$k" == own-orgs || "$k" == own_orgs \
          || "$k" == principals || "$k" == projects-root || "$k" == projects_root ) ]]; then
      json=$(jq --arg k "${k//-/_}" 'del(.[$k])' <<<"$json")
    else
      if [[ "$k" == gate-reminders || "$k" == gate_reminders ]]; then
        case "$v" in daily) v="daily@09" ;; daily@*) v="daily@$(printf '%02d' "$((10#${v#daily@}))")" ;; esac
      fi
      case "$k" in wake-protected|wake_protected|own-orgs|own_orgs|principals) v="${v//,/ }"; v=$(xargs <<<"$v") ;; esac
      json=$(jq --arg k "${k//-/_}" --arg v "$v" '.[$k] = $v' <<<"$json")
    fi
    applied+=("$k")
  done
  local cfg; cfg=$(_box_config_path)
  mkdir -p "$(dirname "$cfg")"
  local tmp; tmp=$(mktemp "${cfg}.XXXXXX")
  printf '%s\n' "$json" > "$tmp"
  # 640 root:claude, the same posture as agents.json: every seat reads it,
  # only root writes it.
  chown root:claude "$tmp" 2>/dev/null || true
  chmod 640 "$tmp"
  mv "$tmp" "$cfg"
  if (( _gr_have )); then
    gate_reminders_resolve
    local gr_after; gr_after="$(gate_reminders_text)"
    [[ "$gr_after" != "$gr_before" ]] && _gate_reminders_tell_owner "$gr_before" "$gr_after"
  fi
  local _mc; for _mc in "${applied[@]}"; do
    [[ "$_mc" == memory-cap || "$_mc" == memory_cap ]] && _memory_cap_apply "$(jq -r '.memory_cap // "off"' <<<"$json")"
  done
  if [[ -n "$key_op" ]]; then _reflex_key_write "$key_op" "$key_val"; key_val=""; fi
  if [[ -n "$ekey_op" ]]; then _reflex_key_write "$ekey_op" "$ekey_val" "$(_reflex_endpoint_key_file)"; ekey_val=""; fi
  if [[ -n "$okey_op" ]]; then _openrouter_key_write "$okey_op" "$okey_val" "$okey_for"; okey_val=""; fi
  local okst; okst=$(openrouter_key_status)
  local okeys; okeys=$(openrouter_keys_json)
  local policy; policy=$(box_verify_policy)
  local small; small=$(box_verify_small)
  local pw="" p5=""
  if declare -F _pace_floors_load >/dev/null 2>&1; then pw=$(_pace_week_effective); p5=$(_pace_5h_effective); fi
  local rr="" rm="" rk="" rks="" re="" ra="" rc=""
  if declare -F reflex_receipts_resolve >/dev/null 2>&1; then
    reflex_receipts_resolve; reflex_model_resolve; rr="$_REFLEX_RECEIPTS"; rm="$_REFLEX_MODEL"; rk=$(reflex_key_status); rks=$(reflex_key_source)
    rc=$(reflex_configured); reflex_endpoint_resolve; re="$_REFLEX_ENDPOINT"; ra="$_REFLEX_API"
  fi
  ok "box config updated (${applied[*]}) — verify = ${policy}, verify-small = ${small}${pw:+, pace-week = ${pw}, pace-5h = ${p5}}${rr:+, reflex-receipts = ${rr}, reflex-model = ${rm}, reflex-key = ${rk}, reflex-endpoint = ${re}, reflex-api = ${ra}, reflex-configured = ${rc}}, openrouter-key = ${okst}" \
     '{verify:$v, verify_small:$sm, pace_week:$pw, pace_5h:$p5, reflex_receipts:$rr, reflex_model:$rm, reflex_key:$rk, reflex_key_source:$rks,
       reflex_endpoint:$re, reflex_api:$ra, reflex_configured:(if $rc == "true" then true elif $rc == "false" then false else null end),
       openrouter_key:$ok, openrouter_keys:$oks, account_poll:$ap, applied:($a|split(",")), path:$p}' \
     --arg ap "$(jq -r 'if .account_poll == "on" then "on" else "off" end' <<<"$json" 2>/dev/null || printf off)" \
     --arg ok "$okst" --argjson oks "$okeys" --arg v "$policy" --arg sm "$small" --arg pw "$pw" --arg p5 "$p5" --arg rr "$rr" --arg rm "$rm" --arg rk "$rk" --arg rks "$rks" \
     --arg re "$re" --arg ra "$ra" --arg rc "$rc" \
     --arg a "$(IFS=,; printf '%s' "${applied[*]}")" --arg p "$cfg"
}

# DIVE-8398: an agent cannot change how often the owner is reminded SILENTLY.
# One message to the owner through the same bot the reminders ride (the gate
# notifier, _hb_gate_renag_sweep's T2 lane). The setting is written either way;
# a notice no bot confirmed is said loudly on stderr and in the audit log, so the
# seat that ran the command cannot read it as told.
_gate_reminders_by() {
  local u="${SUDO_USER:-${USER:-root}}"
  u="${u#agent-}"
  printf '%s' "${u:-root}"
}
_gate_reminders_tell_owner() { # <before text> <after text>
  local before="$1" after="$2" by text n=""
  by=$(_gate_reminders_by)
  if [[ "$_GATE_REM_MODE" == daily ]]; then
    text="Question reminders now come once a day at $(printf '%02d' "$_GATE_REM_HOUR"):00 UTC (changed by ${by}). Say if you want them back as they were."
  else
    text="Question reminders are back to one per question: an hour after it is asked, then every day (changed by ${by}; it was ${before})."
  fi
  TASK_SEND_DELIVERED=0
  n=$(_task_resolve_gate_notifier 2>/dev/null || true)
  if [[ -n "$n" ]] && _task_agent_channel "$n"; then
    _task_send_owner "$text" "" "" || true
  fi
  if [[ "${TASK_SEND_DELIVERED:-0}" == 1 ]]; then
    audit_log "config gate-reminders" "owner-told" 0 -- "now=${after}" "via=${n}" "by=${by}" 2>/dev/null || true
    return 0
  fi
  audit_log "config gate-reminders" "owner-not-told" 1 -- "now=${after}" "by=${by}" 2>/dev/null || true
  warn "gate-reminders changed to: ${after} — but the owner could NOT be told (no paired bot confirmed the notice). Tell them yourself."
  return 0
}

# DIVE-5043: the reflex-key-source line in plain words.
_reflex_key_source_text() {
  case "$1" in
    file)      printf 'the root-only reflex key; it wins over openrouter-key' ;;
    connector) printf "the box's openrouter-key, shared with voice" ;;
    none)      printf 'no key: set one with openrouter-key=-' ;;
    *)         printf 'cannot see the key files; try sudo' ;;
  esac
}

# DIVE-4915: write or remove the reflex OpenRouter key. Root-only 600 in a file
# of its own (not box.json, which every seat reads). The value arrives from
# stdin via the validator above and leaves only into the file. DIVE-4932: a
# third argument names another file (the custom endpoint's bearer).
_reflex_key_write() {
  local op="$1" val="${2:-}" f="${3:-}" d tmp
  [[ -n "$f" ]] || f=$(_reflex_key_file)
  d=$(dirname "$f")
  if [[ "$op" == clear ]]; then
    rm -f "$f" || fail "$E_GENERIC" "could not remove the reflex key file"
    return 0
  fi
  # DIVE-5059: never re-mode a directory that exists. The default parent is
  # /etc/5dive, which the provisioner leaves 755 so shelld (claude) can reach
  # connectord.env; GNU `install -d -m` re-modes an existing directory, and a 750
  # here broke every dashboard token rotation. The key file's 600 is the guard.
  [[ -d "$d" ]] || install -d -m 755 "$d" 2>/dev/null || mkdir -p "$d"
  tmp=$(umask 077; mktemp "${f}.XXXXXX") || fail "$E_GENERIC" "could not stage the reflex key file"
  printf '%s\n' "$val" > "$tmp"
  chmod 600 "$tmp"
  chown root:root "$tmp" 2>/dev/null || true
  mv "$tmp" "$f" || { rm -f "$tmp"; fail "$E_GENERIC" "could not write the reflex key file"; }
}

# DIVE-5026: the OpenRouter key in the connector store — the file voice reads
# (`voice_openrouter_key`: OPENROUTER_API_KEY or OPENROUTER_KEY, first match),
# which the dashboard used to fill by opening a server terminal. Reflex keeps its
# own root-only file above; this one is 640 root:claude-keys since DIVE-5690
# (admin seats read it; a standard seat reaches reflex through its sudo grant,
# DIVE-6115).
# DIVE-5043: with a plugin name, that plugin's OWN key file (openrouter-<plugin>.env).
_openrouter_connector_file() { printf '%s/openrouter%s.env' "${CONNECTORS_DIR:-/etc/5dive/connectors}" "${1:+-$1}"; }

# set | unset | unknown (the caller cannot see the store). Never reads the key
# into a variable: grep answers whether a non-empty key line exists.
openrouter_key_status() {
  local f; f=$(_openrouter_connector_file "${1:-}")
  if [[ -r "$f" ]]; then
    grep -qE '^(OPENROUTER_API_KEY|OPENROUTER_KEY)=.' "$f" 2>/dev/null && printf 'set' || printf 'unset'
  elif [[ -e "$f" ]]; then printf 'unknown'
  elif [[ -x "$(dirname "$f")" ]]; then printf 'unset'
  else printf 'unknown'
  fi
}

# DIVE-5043: which OpenRouter key each consumer resolves to, as one JSON object:
#   {shared: set|unset|unknown, reflex: own|shared|none|unknown,
#    plugins: {<plugin>: own, ...}}
# A plugin listed has its own key (openrouter-<plugin>.env) and reads it first;
# any other plugin reads the shared key. Presence only, never a key.
openrouter_keys_json() {
  local shared rx="unknown" f p plugins="{}" d
  shared=$(openrouter_key_status)
  if declare -F reflex_key_source >/dev/null 2>&1; then
    case "$(reflex_key_source)" in
      file) rx=own ;; connector) rx=shared ;; none) rx=none ;; *) rx=unknown ;;
    esac
  fi
  d="${CONNECTORS_DIR:-/etc/5dive/connectors}"
  for f in "$d"/openrouter-*.env; do
    [[ -e "$f" ]] || continue
    p=$(basename "$f" .env); p="${p#openrouter-}"
    [[ "$p" =~ ^[a-z0-9][a-z0-9-]{0,39}$ ]] || continue
    [[ "$(openrouter_key_status "$p")" == set ]] || continue
    plugins=$(jq -c --arg p "$p" '. + {($p): "own"}' <<<"$plugins")
  done
  jq -cn --arg s "$shared" --arg r "$rx" --argjson pl "$plugins" '{shared:$s, reflex:$r, plugins:$pl}'
}

# Write or clear the key. Any OTHER line already in openrouter.env is kept: the
# file is the connector for OpenRouter, not only for this key.
_openrouter_key_write() {
  local op="$1" val="${2:-}" for="${3:-}" f rest=""
  f=$(_openrouter_connector_file "$for")
  [[ -r "$f" ]] && rest=$(grep -vE '^(OPENROUTER_API_KEY|OPENROUTER_KEY)=' "$f" 2>/dev/null || true)
  if [[ "$op" == clear ]]; then
    if [[ -z "${rest//[[:space:]]/}" ]]; then
      rm -f "$f" || fail "$E_GENERIC" "could not remove the OpenRouter key from the connector store"
    else
      ( umask 027; printf '%s\n' "$rest" | _write_connector "$(basename "$f")" ) \
        || fail "$E_GENERIC" "could not remove the OpenRouter key from the connector store"
    fi
    return 0
  fi
  [[ -d "$(dirname "$f")" ]] || install -d -m 750 -g claude "$(dirname "$f")" 2>/dev/null || mkdir -p "$(dirname "$f")"
  # umask first: _write_connector creates the file before it chmods it, and the
  # key must not sit world-readable for that moment.
  ( umask 027
    { printf 'OPENROUTER_API_KEY=%s\n' "$val"; if [[ -n "$rest" ]]; then printf '%s\n' "$rest"; fi; } \
      | _write_connector "$(basename "$f")" ) \
    || fail "$E_GENERIC" "could not write the OpenRouter key to the connector store"
}
