# cmd_tool — the box's tool keys (DIVE-5366): GitHub, Vercel, Stripe, Cloudflare,
# Meta, ElevenLabs, fal and Higgsfield, saved by pasting a key in the Telegram
# Mini App (Settings -> Tools), never at a terminal.
#
# The dashboard's Connect tools are CLI logins run in a terminal (`gh auth
# login`, `vercel login`, ...), and a login writes a credentials file for the
# ONE user who ran it, so no agent seat sees it. Here every tool is the env var
# its own CLI or SDK already reads (GH_TOKEN, VERCEL_TOKEN, STRIPE_API_KEY, ...),
# kept in one file every agent's shell loads:
#
#   /etc/5dive/connectors/tools.sh   640 root:claude, lines `export KEY='value'`
#
# 5dive-agent@.service points BASH_ENV at /usr/local/lib/5dive/tool-env.sh, a
# 644 shim install.sh writes that sources this file when the seat can read it,
# so each command an agent runs (every Bash tool call is a fresh non-interactive
# bash) reads the CURRENT keys: a save or a remove reaches a running agent on
# its next command, no restart. Missing file = no keys. A sandboxed seat (not in
# group claude) reads neither the keys nor an error (DIVE-5373).
#
# The Mini App reaches the box over the exec tunnel (`sudo -n 5dive tool ...`,
# the box key stays in the app, DIVE-462), the same way it saves an AI key.
# Values cross on STDIN only, one line per field, never argv: argv is audited.

TOOLS_ENV_FILE="${CONNECTORS_DIR}/tools.sh"
TOOLS_WRITE_LOCK="/run/5dive-tool-write.lock"

# id -> the env vars it fills, in the order the values arrive on stdin. Higgsfield
# is its REST key + secret (HF_API_KEY/HF_API_SECRET, what its SDK reads): its
# CLI logs in only by OAuth to the box's own localhost (DIVE-4489), so an agent
# calls the API with these instead. Meta's ads CLI reads ACCESS_TOKEN and
# AD_ACCOUNT_ID by those exact names.
declare -gA TOOL_ENV=(
  [github]="GH_TOKEN"
  [vercel]="VERCEL_TOKEN"
  [stripe]="STRIPE_API_KEY"
  [cloudflare]="CLOUDFLARE_API_TOKEN"
  [meta]="ACCESS_TOKEN AD_ACCOUNT_ID"
  [elevenlabs]="ELEVENLABS_API_KEY"
  [fal]="FAL_KEY"
  [higgsfield]="HF_API_KEY HF_API_SECRET"
  # AWS (DIVE-5934): an IAM access key pair, the two names the aws CLI and every
  # AWS SDK read before any config file.
  [aws]="AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY"
  # Business apps (DIVE-5513): CRMs, calendars and accounting a partner cabinet
  # saves for its clients. Bitrix24 is its whole inbound-webhook URL (portal, user
  # and code in one), amoCRM is the account's domain then its token, and Pipedrive
  # is its token alone (api.pipedrive.com needs no company domain). An app outside
  # this list goes through --env below, not into this table.
  [bitrix24]="BITRIX24_WEBHOOK_URL"
  [amocrm]="AMOCRM_DOMAIN AMOCRM_TOKEN"
  [hubspot]="HUBSPOT_TOKEN"
  [pipedrive]="PIPEDRIVE_TOKEN"
  [notion]="NOTION_TOKEN"
  [asana]="ASANA_TOKEN"
  [calendly]="CALENDLY_TOKEN"
  [lexoffice]="LEXOFFICE_API_KEY"
  [sevdesk]="SEVDESK_API_TOKEN"
  [holded]="HOLDED_API_KEY"
  # Phone calls (DIVE-9570): the owner's own voice-platform account. The agent
  # calls the platform's API with this key to set up its phone assistant, and
  # calls and numbers bill on that account, never through 5dive. ElevenLabs
  # (above) doubles as one. Each is the variable the platform's docs name.
  [vapi]="VAPI_API_KEY"
  [retell]="RETELL_API_KEY"
  # DIVE-9883: Twilio, the owner's own account. Local numbers in other countries
  # (bought there, then imported into the owner's Retell or Vapi) and the text
  # codes sites send at sign-up. The two names Twilio's CLI and SDKs read.
  [twilio]="TWILIO_ACCOUNT_SID TWILIO_AUTH_TOKEN"
  # DIVE-9959: Telnyx, the owner's own account: numbers and its own voice AI
  # from one vendor, so an employee answers and places calls with no second
  # platform. The variable Telnyx's docs and SDKs read.
  [telnyx]="TELNYX_API_KEY"
)
TOOL_IDS=(github vercel stripe cloudflare meta elevenlabs fal higgsfield aws
  bitrix24 amocrm hubspot pipedrive notion asana calendly lexoffice sevdesk
  holded vapi retell twilio telnyx)

# Any other app (DIVE-5627): the CALLER names its variables, so a partner keeps
# its own app list in its own code and this catalog stays the shared one.
#   tool set <id> --env="A_TOKEN B_LOGIN"   tool rm <id> --env=A_TOKEN,B_LOGIN
#   tool ls --tool=<id>:A_TOKEN,B_LOGIN     (repeatable; listed after the catalog)
# Nothing but the keys themselves is stored. A variable must be a credential name
# or end in _LOGIN, _USER or _DOMAIN, under the same reserved prefixes as a
# secret-gate key (_tools_var_reserved), and may not be a catalog tool's own
# variable: a custom id must never overwrite GH_TOKEN. --env on a catalog id must
# name exactly its catalog variables.
TOOL_CUSTOM_ID_RE='^[a-z][a-z0-9-]{0,31}$'
TOOL_CUSTOM_MAX_VARS=4

# Printable ASCII with no space and no single quote: every real key and token
# fits, and the value can then sit inside '...' in a file bash sources with no
# way to end the quote. 4,096, not 1,024: an amoCRM long-lived token is an RS256
# JWT that runs past 1,024 (DIVE-8380, report 946).
_tool_value_ok() {
  local LC_ALL=C
  [[ "$1" =~ ^[!-~]{1,4096}$ && "$1" != *"'"* ]]
}

_tool_usage() {
  cat >&2 <<'EOF'
5dive tool — keys for the tools your agents use (GitHub, Vercel, Stripe, ...)

  5dive tool ls [--json]       which tools have a key (never the key)
  5dive tool set <tool>        save its key; values on STDIN, one line per field
  5dive tool rm <tool>         forget its key

  Tools and the variables each fills, in stdin order:
    github GH_TOKEN · vercel VERCEL_TOKEN · stripe STRIPE_API_KEY
    cloudflare CLOUDFLARE_API_TOKEN · meta ACCESS_TOKEN AD_ACCOUNT_ID
    elevenlabs ELEVENLABS_API_KEY · fal FAL_KEY
    higgsfield HF_API_KEY HF_API_SECRET
    aws AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY

  Business apps:
    bitrix24 BITRIX24_WEBHOOK_URL · amocrm AMOCRM_DOMAIN AMOCRM_TOKEN
    hubspot HUBSPOT_TOKEN · pipedrive PIPEDRIVE_TOKEN
    notion NOTION_TOKEN · asana ASANA_TOKEN · calendly CALENDLY_TOKEN
    lexoffice LEXOFFICE_API_KEY · sevdesk SEVDESK_API_TOKEN · holded HOLDED_API_KEY

  Phone calls (your own account; calls bill there):
    vapi VAPI_API_KEY · retell RETELL_API_KEY · elevenlabs ELEVENLABS_API_KEY
    twilio TWILIO_ACCOUNT_SID TWILIO_AUTH_TOKEN   (numbers abroad, text codes)
    telnyx TELNYX_API_KEY   (numbers and voice AI from one vendor)

  Any other app: name its variables (credential names, or *_LOGIN/_USER/_DOMAIN)
    5dive tool set <id> --env="APP_LOGIN APP_TOKEN"
    5dive tool rm <id> --env="APP_LOGIN APP_TOKEN"
    5dive tool ls --tool=<id>:APP_LOGIN,APP_TOKEN    (repeatable)

  Every agent's commands see them as environment variables, from their next
  command on. set and rm are root-only.

  Google signs in instead of taking a key (one sign-in serves every agent):
    5dive tool google start            -> {session, state}
    5dive tool google poll <session>   -> state, url to open, account when done
    5dive tool google submit <session> the code Google shows, on STDIN
    5dive tool google cancel <session>
    5dive tool rm google               sign out
  Every google verb, and rm google, is root-only.

  An agent's own phone number (the app's Phone row on the agent's sheet):
    5dive tool phone status <agent> [--json]  its number, the account it is on,
                                     and which phone tools have a key
    5dive tool phone set <agent> --number=+14155550134 --platform=retell|vapi|elevenlabs|twilio|telnyx [--texts]
                                     the agent records the number it was given
    5dive tool phone off <agent>     the agent stops using it (the number stays
                                     on your account: release it there)
  set and off are root-only.

  Tailscale puts this server on your own private network:
    5dive tool set tailscale     an auth key (tskey-auth-...) on STDIN; joins with
                                 shields up, so nothing on the network can reach in
    5dive tool rm tailscale      leave the network (tailscale logout)
EOF
}

cmd_tool() {
  local sub="${1:-}"; shift || true
  local a rest=()
  _TOOL_ENV_ARG="" _TOOL_ENV_GIVEN=0 _TOOL_LS_EXTRA=()
  for a in "$@"; do
    case "$a" in
      --json) JSON_MODE=1 ;;
      # Commas or spaces: a remote caller sends one argv word with no space in it.
      --env=*) _TOOL_ENV_ARG="${a#--env=}"; _TOOL_ENV_ARG="${_TOOL_ENV_ARG//,/ }"; _TOOL_ENV_GIVEN=1 ;;
      --tool=*) _TOOL_LS_EXTRA+=("${a#--tool=}") ;;
      *) rest+=("$a") ;;
    esac
  done
  case "$sub" in
    ls|list|"") _tool_ls ;;
    set) _tool_set "${rest[@]}" ;;
    rm|remove) _tool_rm "${rest[@]}" ;;
    google) _tool_google "${rest[@]}" ;;
    # DIVE-9982: the number an agent answers and calls from (its record, never a key).
    phone) _tool_phone "${rest[@]}" ;;
    # DIVE-10121: hidden, root. The owner's live-call Google key, for 5dive's API.
    live-key) _tool_live_key "${rest[@]}" ;;
    # DIVE-9740: hidden, root. Installs the skills a just-saved tool drives
    # (TOOL_AGENT_SKILLS) on every existing employee; `tool set` starts it detached.
    _install_skills) _tool_install_skills "${rest[@]}" ;;
    -h|--help|help) _tool_usage ;;
    *) fail "$E_USAGE" "unknown tool command: $sub (ls|set|rm|google|phone|live-key)" ;;
  esac
}

_tool_known() { [[ -n "${1:-}" && -n "${TOOL_ENV[$1]+x}" ]]; }

# DIVE-10121: the owner's own Google AI key for the app's live calls. The Mini
# App saves it as a custom tool (`tool set gemini-live --env=LIVE_CALL_GEMINI_KEY`,
# 5dive-api MINIAPP_TOOL_ENV); not GEMINI_API_KEY, which a Gemini agent's own
# sign-in reads (_tools_var_reserved refuses GEMINI_*). 5dive's API reads it back
# over the box's exec rail for one call's token mint (5dive-api live-call.ts) and
# never stores it. Root only, since it prints a secret; the Mini App's exec
# passthrough never forwards this verb. Answers {ok, data:{key}}, key null when
# none is saved; the key goes to jq on stdin, never in argv.
TOOL_LIVE_KEY_VAR="LIVE_CALL_GEMINI_KEY"
_tool_live_key() {
  require_root tool live-key
  (( $# == 0 )) || fail "$E_USAGE" "usage: 5dive tool live-key --json"
  local key=""
  [[ -r "$TOOLS_ENV_FILE" ]] && key=$(sed -nE "s/^export ${TOOL_LIVE_KEY_VAR}='([^']*)'\$/\1/p" "$TOOLS_ENV_FILE" | tail -n 1)
  if (( JSON_MODE )); then
    printf '%s' "$key" | jq -Rsc '{ok: true, data: {key: (if . == "" then null else . end)}}'
  elif [[ -n "$key" ]]; then
    printf '%s\n' "$key"
  else
    fail "$E_NOT_FOUND" "no live-call Google key saved (the app: Settings, Connect tools, Google AI for calls)"
  fi
}

# A custom tool's variable (see TOOL_CUSTOM_ID_RE above). Returns 0 when usable.
_tool_custom_var_ok() {
  local n="$1" v
  [[ "$n" =~ ^[A-Z][A-Z0-9_]{0,63}$ ]] || return 1
  for v in "${TOOL_ENV[@]}"; do [[ " $v " == *" $n "* ]] && return 1; done
  case "$n" in
    # The suffix stands in for a credential one; the prefix rules still apply.
    ?*_LOGIN|?*_USER|?*_DOMAIN) ! _tools_var_reserved "${n}_KEY" ;;
    *) ! _tools_var_reserved "$n" ;;
  esac
}

# The variables of <id>, space-separated, into _TOOL_VARS: the catalog's for a
# catalog id, else the caller's own list (validated). Fails with a usage error.
_tool_resolve() {
  local id="${1:-}" given="${3:-0}" v seen=" " n=0 list
  [[ "$id" == "$TOOL_TAILSCALE_ID" ]] \
    && fail "$E_USAGE" "tailscale joins the server to your network rather than saving a key: 5dive tool set tailscale (and tool rm tailscale to leave)"
  local -a words=()
  read -ra words <<<"${2:-}"
  list="${words[*]}"
  [[ "$id" == "$TOOL_GOOGLE_ID" ]] \
    && fail "$E_USAGE" "google signs in rather than taking a key: 5dive tool google start (and tool rm google to sign out)"
  if _tool_known "$id"; then
    if (( given )) && [[ "$list" != "${TOOL_ENV[$id]}" ]]; then
      fail "$E_USAGE" "$id is a catalog tool; its variables are ${TOOL_ENV[$id]}"
    fi
    _TOOL_VARS="${TOOL_ENV[$id]}"
    return 0
  fi
  (( given )) || fail "$E_USAGE" "unknown tool '${id}' (one of: ${TOOL_IDS[*]}; any other app takes --env=\"VAR ...\")"
  [[ "$id" =~ $TOOL_CUSTOM_ID_RE ]] || fail "$E_USAGE" "tool id must be lower-case letters, digits and dashes: '${id:0:40}'"
  for v in "${words[@]}"; do
    _tool_custom_var_ok "$v" \
      || fail "$E_VALIDATION" "$v cannot be a tool variable: use a credential name (*_KEY, *_TOKEN, *_SECRET, *_PASSWORD) or *_LOGIN/_USER/_DOMAIN, not one another tool or the box already uses"
    [[ "$seen" == *" $v "* ]] && fail "$E_USAGE" "$v is named twice in --env"
    seen+="$v "; n=$((n+1))
  done
  (( n >= 1 && n <= TOOL_CUSTOM_MAX_VARS )) || fail "$E_USAGE" "--env names 1 to $TOOL_CUSTOM_MAX_VARS variables, space-separated"
  _TOOL_VARS="$list"
}

# The vars that have a non-empty line in the file. Names only: the value is
# never read into a variable. A file with no key left in it (rm of the last
# one keeps the header) is a grep no-match, exit 1, which pipefail would turn
# into a reasonless `tool ls` failure — the Mini App's Tools screen then could
# not list at all (divine-owl, 2026-10-03). No match means no keys, not an error.
# DIVE-10050: the path component that keeps THIS caller from reading the tool
# keys (a dir it cannot enter, or tools.sh itself); empty when it can read them
# or there are none. Root reads everything, so it is only ever set for a seat.
_tool_keys_blocker() {
  (( EUID == 0 )) && return 0
  connectors_reach_blocker "$TOOLS_ENV_FILE"
}

_tool_set_vars() {
  [[ -r "$TOOLS_ENV_FILE" ]] || return 0
  { grep -oE "^export [A-Z_][A-Z0-9_]*='[^']" "$TOOLS_ENV_FILE" 2>/dev/null || true; } \
    | sed -E "s/^export ([A-Z0-9_]+)=.*/\1/"
}

_tool_ls() {
  local have id v connected out="[]" spec ids=() envs=() i
  for id in "${TOOL_IDS[@]}"; do ids+=("$id"); envs+=("${TOOL_ENV[$id]}"); done
  for spec in "${_TOOL_LS_EXTRA[@]}"; do
    id="${spec%%:*}"
    [[ "$spec" == *:* ]] || fail "$E_USAGE" "--tool takes <id>:VAR[,VAR...], got '${spec:0:60}'"
    _tool_known "$id" && continue
    v="${spec#*:}"
    _tool_resolve "$id" "${v//,/ }" 1
    ids+=("$id"); envs+=("$_TOOL_VARS")
  done
  have=" $(_tool_set_vars | tr '\n' ' ') "
  # DIVE-10050: a seat that cannot read the key file does not know whether a
  # key is saved. Saying "not connected" there sent agents to ask the owner for
  # a key the box already had; say "unreadable" (connected: null) instead.
  local blocker; blocker=$(_tool_keys_blocker)
  for i in "${!ids[@]}"; do
    connected=true
    for v in ${envs[$i]}; do [[ "$have" == *" $v "* ]] || connected=false; done
    [[ -z "$blocker" ]] || connected=null
    out=$(jq -c --arg id "${ids[$i]}" --arg env "${envs[$i]}" --argjson c "$connected" \
      '. + [{id: $id, kind: "key", env: ($env | split(" ")), connected: $c} + (if $c == null then {unreadable: true} else {} end)]' <<<"$out")
  done
  [[ -z "$blocker" ]] || warn "this agent cannot read the saved tool keys ($blocker is closed to $(id -un 2>/dev/null || echo it)), so it cannot tell which tools are connected. That is a server permission problem, not a missing key: 'sudo 5dive tool ls' shows the real state, and 'sudo 5dive _secrets_posture' reopens it (DIVE-10050)"
  # Tailscale (DIVE-7996): the box itself on the owner's private network, not a
  # key in the file. Always listed, so the Mini App knows this CLI can join it.
  out=$(jq -c --argjson c "$(_tool_tailscale_running && echo true || echo false)" \
    '. + [{id: "tailscale", kind: "network", env: [], connected: $c}]' <<<"$out")
  # The sign-ins after every key tool (DIVE-5934). Read from gcloud's own files,
  # never by running gcloud: ls must answer on a box that has not installed it.
  local account
  account=$(_tool_google_account)
  connected=false
  [[ -n "$account" && -s "$TOOL_GCLOUD_CONFIG/credentials.db" ]] && connected=true
  [[ "$connected" == true ]] || account=""
  out=$(jq -c --arg id "$TOOL_GOOGLE_ID" --arg a "$account" --argjson c "$connected" \
    '. + [{id: $id, kind: "signin", env: [], connected: $c, account: $a}]' <<<"$out")
  if (( JSON_MODE )); then
    jq -cn --argjson t "$out" --arg b "$blocker" '{ok:true, data:({tools:$t} + (if $b == "" then {} else {keys_unreadable: $b} end))}'
  else
    jq -r '.[] | "\(.id)\t\(if .connected == null then "unreadable" elif .connected then "connected" else "-" end)\t\(if .kind == "signin" then (.account // "") else (.env | join(" ")) end)"' <<<"$out"
  fi
}

# Rewrite the file without `drop` vars, then append `add` lines. Atomic (temp in
# the same dir + rename) and serialized, as `secret write` does.
_tool_rewrite() {
  local drop="$1" add="$2" tmp v pat=""
  for v in $drop; do pat+="${pat:+|}$v"; done
  [[ -d "$CONNECTORS_DIR" ]] || install -d -m 750 -g claude "$CONNECTORS_DIR" 2>/dev/null || mkdir -p "$CONNECTORS_DIR"
  exec 9>"$TOOLS_WRITE_LOCK" || fail "$E_GENERIC" "cannot open the tool-key lock"
  flock 9 || fail "$E_GENERIC" "cannot take the tool-key lock"
  tmp=$(umask 077; mktemp "${TOOLS_ENV_FILE}.XXXXXX") || fail "$E_GENERIC" "could not stage the tool keys"
  {
    if [[ -f "$TOOLS_ENV_FILE" ]]; then
      grep -vE "^export (${pat})=" "$TOOLS_ENV_FILE" || true
    else
      printf '# 5dive tool keys (DIVE-5366). Written by `5dive tool`; loaded by every agent through BASH_ENV.\n'
    fi
    [[ -n "$add" ]] && printf '%s' "$add"
  } > "$tmp"
  chown root:claude "$tmp" 2>/dev/null || true
  chmod 640 "$tmp"
  mv -f "$tmp" "$TOOLS_ENV_FILE" || { rm -f "$tmp"; fail "$E_GENERIC" "could not save the tool keys"; }
  exec 9>&-
  # DIVE-10050: a key saved into a dir the agents cannot enter reaches none of
  # them. The write is the moment the owner expects it to work, so heal here.
  connectors_reach_reconcile >/dev/null 2>&1 || true
}

# One var into the shared file, for `secret write --connector=tools` (DIVE-5370):
# a key the owner pastes through a secret gate's one-time link lands where every
# agent reads it, under the same quote rule. The caller is root and holds the value.
_tool_put_var() {
  local key="$1" value="$2"
  _tool_value_ok "$value" \
    || fail "$E_VALIDATION" "$key must be one line of printable characters, no spaces or quotes. Nothing was saved"
  _tool_rewrite "$key" "export ${key}='${value}'"$'\n'
}

_tool_set() {
  local id="${1:-}"
  require_root tool set
  if [[ "$id" == "$TOOL_TAILSCALE_ID" ]]; then
    (( ! _TOOL_ENV_GIVEN )) || fail "$E_USAGE" "tailscale joins the server to your network; it takes no --env"
    _tool_tailscale_up
    return 0
  fi
  _tool_resolve "$id" "$_TOOL_ENV_ARG" "$_TOOL_ENV_GIVEN"
  local env="$_TOOL_VARS"
  [[ -t 0 ]] && fail "$E_USAGE" "the key goes on stdin, one line per field: $env"
  local vars=($env) vals=() line i add=""
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    vals+=("$line")
  done
  # One field per var, no more: an extra line is a paste gone wrong, not a key.
  (( ${#vals[@]} == ${#vars[@]} )) \
    || fail "$E_VALIDATION" "$id takes ${#vars[@]} value(s) ($env), got ${#vals[@]}. Nothing was saved"
  for i in "${!vars[@]}"; do
    _tool_value_ok "${vals[$i]}" \
      || fail "$E_VALIDATION" "${vars[$i]} must be one line of printable characters, no spaces or quotes. Nothing was saved"
    add+="export ${vars[$i]}='${vals[$i]}'"$'\n'
  done
  _tool_rewrite "$env" "$add"
  _tool_skills_detach $env
  ok "$id key saved; agents see $env from their next command" \
     '{tool: $t, env: ($e | split(" ")), connected: true}' --arg t "$id" --arg e "$env"
}

# DIVE-9740: a tool some skill drives (TOOL_AGENT_SKILLS in lib/agent_setup.sh,
# today vapi/retell/twilio/telnyx -> phone-assistant) is useless to an employee without that
# skill. The provisioner and the nightly refresh read the same list, so a new
# hire and the next night are covered; this installs it on today's employees
# now. Detached in a transient unit, like `agent install --detach`: the Mini
# App's exec returns at once and a shelld restart cannot kill it halfway. Never
# fails the save: the nightly refresh is the backstop.
_tool_skills_detach() {
  declare -F tool_agent_skill_specs >/dev/null || return 0  # a harness without lib/agent_setup.sh
  [[ -n "$(tool_agent_skill_specs "$@")" ]] || return 0
  local self log="${STATE_DIR}/tool-skills.log"
  self="${FIVE_TOOL_SKILLS_SELF:-${__FIVE_BUNDLE:-$(realpath "${BASH_SOURCE[0]}")}}"
  if [[ -n "${FIVE_TOOL_SKILLS_INLINE:-}" ]]; then   # harness seam
    "$self" tool _install_skills "$@" >>"$log" 2>&1 || true
    return 0
  fi
  if command -v systemd-run >/dev/null 2>&1; then
    systemd-run --quiet --collect --unit="5dive-tool-skills-$(date +%s)-$$" \
      -p RuntimeMaxSec=900 /bin/bash -c '"$0" tool _install_skills "$@" >>"$1" 2>&1' \
      "$self" "$log" "$@" >/dev/null 2>&1 && return 0
  fi
  setsid "$self" tool _install_skills "$@" >>"$log" 2>&1 </dev/null &
  return 0
}

# _tool_install_skills <VAR>... — every registered employee not created with
# --no-skills gets each skill those VARs drive, through the same `agent skill
# add --force` the nightly refresh runs. A seat that cannot take it now (never
# booted, offline) is the nightly's to retry.
_tool_install_skills() {
  require_root tool _install_skills
  local self spec ag ok_n=0 fail_n=0
  self="${FIVE_TOOL_SKILLS_SELF:-${__FIVE_BUNDLE:-$(realpath "${BASH_SOURCE[0]}")}}"
  local specs=() agents=()
  mapfile -t specs < <(tool_agent_skill_specs "$@")
  (( ${#specs[@]} )) || return 0
  [[ -r "$REGISTRY" ]] && mapfile -t agents < <(jq -r '.agents // {} | to_entries[] | select(.value.noSkills != true) | .key' "$REGISTRY" 2>/dev/null)
  for ag in "${agents[@]}"; do
    [[ -n "$ag" ]] || continue
    for spec in "${specs[@]}"; do
      if "$self" agent skill "$ag" add --source="${spec%%:*}" --skill="${spec#*:}" --force >/dev/null 2>&1; then
        echo "$(date -Iseconds) $ag: ${spec#*:} installed"; ok_n=$((ok_n+1))
      else
        echo "$(date -Iseconds) $ag: ${spec#*:} not installed now (nightly refresh retries)"; fail_n=$((fail_n+1))
      fi
    done
  done
  echo "$(date -Iseconds) tool skills: $ok_n installed, $fail_n left for the nightly refresh"
}

_tool_rm() {
  local id="${1:-}"
  require_root tool rm
  if [[ "$id" == "$TOOL_GOOGLE_ID" ]] && (( ! _TOOL_ENV_GIVEN )); then
    _tool_google_rm
    return 0
  fi
  if [[ "$id" == "$TOOL_TAILSCALE_ID" ]] && (( ! _TOOL_ENV_GIVEN )); then
    _tool_tailscale_down
    return 0
  fi
  _tool_resolve "$id" "$_TOOL_ENV_ARG" "$_TOOL_ENV_GIVEN"
  [[ -f "$TOOLS_ENV_FILE" ]] && _tool_rewrite "$_TOOL_VARS" ""
  ok "$id key removed" '{tool: $t, connected: false}' --arg t "$id"
}

# ── Google: a sign-in, not a key (DIVE-5934) ─────────────────────────────────
# Google's tools have no one key to paste: gcloud signs in with OAuth. Every
# agent already shares ONE gcloud login, because /etc/profile.d/5dive-shared-
# configs.sh points CLOUDSDK_CONFIG at /home/claude/.config/gcloud (2770
# claude:claude) for the whole claude group. So the box runs a single
# `gcloud auth login` as user claude, and every agent's gcloud (and Drive through
# --enable-gdrive-access) sees that account from its next command.
#
# The Mini App drives it over the exec tunnel, which must answer in seconds, so it
# is the same non-TTY machine `agent auth start|poll|submit|cancel` uses
# (cmd_auth.sh): a session dir under $AUTH_SESSIONS_DIR with meta.json (type
# "google"), the login in a tmux server on the session's private socket under
# script(1), the same teardown and the same reaper (an abandoned session expires
# after AUTH_SESSION_MAX_AGE_SECS, its dir goes after AUTH_SESSION_TTL_SECS).
#
#   start  -> {session, state: installing|pending_url}
#   poll   -> {session, state, url, account, error}
#             installing -> pending_url -> awaiting_code -> submitted -> ok
#             (error and expired are terminal too)
#   submit -> the code Google shows after sign-in, on STDIN (argv is audited)
#   cancel -> tear the login down
#
# gcloud is not preinstalled: start runs /usr/local/bin/5dive-ensure-cli gcloud
# (bin/5dive-ensure-cli, a host-scripts.manifest entry, so install.sh and every
# update put it on a self-hosted box too, DIVE-8998; apt google-cloud-cli) DETACHED and returns
# `installing`; the poll that sees it finish starts the login. A cancel never
# stops an install half-way: killing apt mid-install leaves dpkg to repair.
TOOL_GOOGLE_ID="google"
TOOL_GCLOUD_CONFIG="${FIVEDIVE_GCLOUD_CONFIG:-/home/claude/.config/gcloud}"
TOOL_ENSURE_CLI="${FIVEDIVE_ENSURE_CLI:-/usr/local/bin/5dive-ensure-cli}"
TOOL_GCLOUD_INSTALL_LOCK="${FIVEDIVE_GCLOUD_INSTALL_LOCK:-/run/5dive-gcloud-install.lock}"
# Free space on /usr's filesystem below which start refuses to install gcloud:
# 1.5 GiB. google-cloud-cli unpacks to roughly 1 GB (it bundles its own Python)
# plus the .deb in apt's cache during the install, and a 4 GB box that fills its
# root filesystem takes every agent down with it.
TOOL_GCLOUD_MIN_FREE_KB="${FIVEDIVE_GCLOUD_MIN_FREE_KB:-1572864}"

# The gcloud binary, or non-zero when it is not installed. apt puts it in
# /usr/bin; the others are the SDK's own tree, the snap and a tarball install.
_tool_gcloud_bin() {
  local b
  if [[ -n "${FIVEDIVE_GCLOUD_BIN:-}" ]]; then
    [[ -x "$FIVEDIVE_GCLOUD_BIN" ]] || return 1
    printf '%s\n' "$FIVEDIVE_GCLOUD_BIN"
    return 0
  fi
  for b in /usr/bin/gcloud /usr/lib/google-cloud-sdk/bin/gcloud /snap/bin/gcloud /usr/local/bin/gcloud; do
    [[ -x "$b" ]] && { printf '%s\n' "$b"; return 0; }
  done
  return 1
}

# The active gcloud configuration's file: its name is in active_config (missing
# means "default"), its properties in configurations/config_<name>.
_tool_google_config_file() {
  local cfg="$TOOL_GCLOUD_CONFIG" active=""
  [[ -r "$cfg/active_config" ]] && { IFS= read -r active <"$cfg/active_config" || true; }
  active="${active//[[:space:]]/}"
  [[ "$active" =~ ^[A-Za-z0-9._-]{1,64}$ ]] || active="default"
  printf '%s\n' "$cfg/configurations/config_${active}"
  return 0
}

# The signed-in account (`account = ` under [core]), empty when none. Reads the
# file gcloud writes, never runs gcloud: `tool ls` must stay cheap and answer on
# a box without it.
_tool_google_account() {
  local f
  f=$(_tool_google_config_file)
  [[ -r "$f" ]] || return 0
  awk '/^[[:space:]]*\[/ { sec = $0; gsub(/[[:space:]]/, "", sec); next }
       sec == "[core]" && /^[[:space:]]*account[[:space:]]*=/ {
         sub(/^[^=]*=[[:space:]]*/, ""); sub(/[[:space:]]+$/, ""); print; exit
       }' "$f" 2>/dev/null || true
  return 0
}

# Free KiB on the filesystem holding <path>, empty when df cannot say.
_tool_free_kb() {
  df -Pk -- "$1" 2>/dev/null | awk 'NR == 2 { print $4 }' || true
  return 0
}

_tool_google() {
  local verb="${1:-}"; shift || true
  case "$verb" in
    start)  _tool_google_start "$@" ;;
    poll)   _tool_google_poll "$@" ;;
    submit) _tool_google_submit "$@" ;;
    cancel) _tool_google_cancel "$@" ;;
    *) fail "$E_USAGE" "usage: 5dive tool google start|poll <session>|submit <session> (code on stdin)|cancel <session>" ;;
  esac
  return 0
}

# Session <sid> into _TG_DIR, refusing a malformed id and any session that is not
# a Google sign-in (an `agent auth` session shares the directory). Sets a global
# instead of printing: a `fail` inside $(...) would swallow its JSON error.
_tool_google_dir() {
  local sid="${1:-}"
  [[ "$sid" =~ ^[0-9a-f]{16}$ ]] || fail "$E_VALIDATION" "invalid session id"
  _TG_DIR="${AUTH_SESSIONS_DIR}/${sid}"
  [[ -s "$_TG_DIR/meta.json" && "$(jq -r '.type // ""' "$_TG_DIR/meta.json" 2>/dev/null)" == "$TOOL_GOOGLE_ID" ]] \
    || fail "$E_NOT_FOUND" "no such Google sign-in session: $sid"
  return 0
}

# Apply a jq filter to <dir>'s meta.json and stamp updatedAt. Extra args go to jq.
_tg_meta() {
  local dir="$1" filter="$2"; shift 2
  local meta="${dir}/meta.json"
  jq "$@" --arg ts "$(date -Iseconds)" "${filter} | .updatedAt = \$ts" "$meta" > "${meta}.tmp" \
    && mv -f "${meta}.tmp" "$meta" || return 1
  return 0
}

# Start gcloud's sign-in in <dir>'s tmux, as claude, against the shared config.
# --no-launch-browser prints the accounts.google.com link and then waits for the
# code the browser shows; --enable-gdrive-access adds the Drive scope.
_tool_google_spawn_login() {
  local dir="$1" gc="$2"
  auth_spawn_pty "$dir" "$gc auth login --no-launch-browser --enable-gdrive-access" 200 \
    "CLOUDSDK_CONFIG=$TOOL_GCLOUD_CONFIG" "" || return 1
  _tg_meta "$dir" '.state = "pending_url" | .urlDeadline = $ud' \
    --argjson ud "$(( $(date +%s) + AUTH_URL_TIMEOUT_SECS ))"
  return 0
}

# Expire every Google session still in flight: two logins writing one
# credential store race, and the newest start is the one the owner is looking at.
_tool_google_cancel_live() {
  local meta dir state
  [[ -d "$AUTH_SESSIONS_DIR" ]] || return 0
  for meta in "$AUTH_SESSIONS_DIR"/*/meta.json; do
    [[ -s "$meta" ]] || continue
    dir="${meta%/meta.json}"
    [[ "$(basename "$dir")" =~ ^[0-9a-f]{16}$ ]] || continue
    [[ "$(jq -r '.type // ""' "$meta" 2>/dev/null)" == "$TOOL_GOOGLE_ID" ]] || continue
    state=$(jq -r '.state // ""' "$meta" 2>/dev/null)
    case "$state" in ok|error|expired) continue ;; esac
    auth_teardown_session "$dir"
    _tg_meta "$dir" '.state = "expired" | .error = "replaced by a newer Google sign-in"' || true
  done
  return 0
}

_tool_google_start() {
  require_root tool google start
  (( $# == 0 )) || fail "$E_USAGE" "usage: 5dive tool google start"
  local gc="" free_kb
  gc=$(_tool_gcloud_bin) || gc=""
  if [[ -z "$gc" ]]; then
    [[ -x "$TOOL_ENSURE_CLI" ]] \
      || fail "$E_NOT_INSTALLED" "Google sign-in needs the Google Cloud CLI, and this server has no installer for it ($TOOL_ENSURE_CLI is missing). Update the server, then try again"
    free_kb=$(_tool_free_kb /usr)
    if [[ "$free_kb" =~ ^[0-9]+$ ]] && (( free_kb < TOOL_GCLOUD_MIN_FREE_KB )); then
      fail "$E_VALIDATION" "Google sign-in needs the Google Cloud CLI (about 1 GB), and this server has $(( free_kb / 1024 )) MB free; it needs $(( TOOL_GCLOUD_MIN_FREE_KB / 1024 )) MB. Free some space, then try again"
    fi
  fi

  require_auth_session_root
  auth_reap_quiet
  _tool_google_cancel_live

  local sid dir baseline=0 state
  sid=$(gen_session_id)
  dir="${AUTH_SESSIONS_DIR}/${sid}"
  mkdir -p "$dir"
  chown claude:claude "$dir"
  chmod 2750 "$dir"
  : > "${dir}/login.log"
  chown claude:claude "${dir}/login.log"
  chmod 640 "${dir}/login.log"
  [[ -f "$TOOL_GCLOUD_CONFIG/credentials.db" ]] \
    && baseline=$(stat -c %Y "$TOOL_GCLOUD_CONFIG/credentials.db" 2>/dev/null || echo 0)
  state="pending_url"
  [[ -z "$gc" ]] && state="installing"
  jq -n --arg sid "$sid" --arg t "$TOOL_GOOGLE_ID" --arg s "$state" --arg ts "$(date -Iseconds)" \
        --argjson ab "$baseline" '{
    sessionId: $sid, type: $t, profile: "", state: $s,
    url: null, code: null, error: null, account: null,
    authBaselineMtime: $ab, urlDeadline: 0, panePid: null, installPid: null,
    createdAt: $ts, updatedAt: $ts
  }' > "${dir}/meta.json"
  chmod 640 "${dir}/meta.json"
  chown claude:claude "${dir}/meta.json"

  if [[ -z "$gc" ]]; then
    # Detached, so the exec tunnel returns now; the lock serialises two starts.
    # install.rc appears (atomically) only once the installer has exited.
    setsid bash -c '
      flock -w 1200 "$1" "$2" gcloud >"$3/install.log" 2>&1
      echo $? >"$3/install.rc.tmp" && mv -f "$3/install.rc.tmp" "$3/install.rc"
    ' _ "$TOOL_GCLOUD_INSTALL_LOCK" "$TOOL_ENSURE_CLI" "$dir" </dev/null >/dev/null 2>&1 &
    _tg_meta "$dir" '.installPid = $p' --argjson p "$!"
    step "Installing the Google Cloud CLI for Google sign-in (session $sid)"
  else
    _tool_google_spawn_login "$dir" "$gc" || fail "$E_GENERIC" "failed to start the Google sign-in"
    step "Started Google sign-in session $sid"
  fi

  ok "Google sign-in started: 5dive tool google poll $sid" \
     '{session: $s, state: $st}' --arg s "$sid" --arg st "$state"
}

# installing -> pending_url once 5dive-ensure-cli has exited 0 and gcloud is there.
_tool_google_poll_install() {
  local dir="$1" rc pid gc last=""
  if [[ ! -s "${dir}/install.rc" ]]; then
    pid=$(jq -r '.installPid // 0' "${dir}/meta.json" 2>/dev/null)
    [[ "$pid" =~ ^[0-9]+$ ]] && (( pid > 1 )) && kill -0 "$pid" 2>/dev/null && return 0
    # Gone without writing its exit code: killed, or the box rebooted.
    _tg_meta "$dir" '.state = "error" | .error = "the Google Cloud CLI install stopped before it finished; start again"'
    return 0
  fi
  rc=$(tr -dc '0-9' <"${dir}/install.rc")
  gc=$(_tool_gcloud_bin) || gc=""
  if [[ "$rc" == 0 && -n "$gc" ]]; then
    _tool_google_spawn_login "$dir" "$gc" && return 0
    _tg_meta "$dir" '.state = "error" | .error = "failed to start the Google sign-in"'
    return 0
  fi
  [[ -s "${dir}/install.log" ]] && last=$(grep -v '^[[:space:]]*$' "${dir}/install.log" | tail -1 | cut -c1-300) || last=""
  _tg_meta "$dir" '.state = "error" | .error = $e' \
    --arg e "the Google Cloud CLI did not install (exit ${rc:-?})${last:+: $last}"
  return 0
}

_tool_google_poll() {
  require_root tool google poll
  local sid="${1:-}"
  [[ -n "$sid" && $# -eq 1 ]] || fail "$E_USAGE" "usage: 5dive tool google poll <session>"
  _tool_google_dir "$sid"
  local dir="$_TG_DIR"
  local meta="${dir}/meta.json" sock="${dir}/tmux.sock" session="auth-${sid}"
  local state alive=1 text="" url="" account="" err="" deadline baseline current=0 cfg_account
  local re_url='(https://accounts\.google\.com/o/oauth2/[^[:space:]]+)'
  local re_ok='You are now logged in as \[([^]]+)\]'
  local re_err="(ERROR: [^"$'\n'"]*)"

  state=$(jq -r '.state' "$meta")
  if [[ "$state" == installing ]]; then
    _tool_google_poll_install "$dir"
    state=$(jq -r '.state' "$meta")
  fi
  case "$state" in
    pending_url|awaiting_code|submitted)
      sudo -u claude tmux -S "$sock" has-session -t "$session" 2>/dev/null || alive=0
      # The PTY log without colour escapes or carriage returns.
      [[ -s "${dir}/login.log" ]] \
        && text=$(LC_ALL=C sed -E 's/\x1b\[[0-9;?]*[A-Za-z]//g; s/\r//g' "${dir}/login.log" 2>/dev/null || true)
      [[ "$text" =~ $re_ok ]] && account="${BASH_REMATCH[1]}"
      [[ "$text" =~ $re_err ]] && err="${BASH_REMATCH[1]}"
      if [[ -n "$account" ]]; then
        # gcloud prints this after it stored the credential and set the account,
        # then exits on its own; tear down now only once the account is on disk.
        cfg_account=$(_tool_google_account)
        (( alive )) && [[ "$cfg_account" == "$account" ]] && auth_teardown_session "$dir"
        _tg_meta "$dir" '.state = "ok" | .account = $a | .error = null' --arg a "$account"
      elif [[ "$state" == pending_url ]]; then
        [[ "$text" =~ $re_url ]] && url="${BASH_REMATCH[1]}"
        deadline=$(jq -r '.urlDeadline // 0' "$meta")
        if [[ -n "$url" ]]; then
          _tg_meta "$dir" '.state = "awaiting_code" | .url = $u' --arg u "$url"
        elif (( ! alive )); then
          _tg_meta "$dir" '.state = "error" | .error = $e' \
            --arg e "gcloud stopped before it printed a sign-in link${err:+: $err}"
        elif [[ "$deadline" =~ ^[0-9]+$ ]] && (( deadline > 0 && $(date +%s) > deadline )); then
          auth_teardown_session "$dir"
          _tg_meta "$dir" '.state = "error" | .error = $e' \
            --arg e "gcloud printed no sign-in link within ${AUTH_URL_TIMEOUT_SECS}s"
        fi
      elif (( ! alive )); then
        # The login is gone without its success line (a log cut short): trust the
        # files only when this session's sign-in rewrote the credential store.
        cfg_account=$(_tool_google_account)
        baseline=$(jq -r '.authBaselineMtime // 0' "$meta")
        [[ -f "$TOOL_GCLOUD_CONFIG/credentials.db" ]] \
          && current=$(stat -c %Y "$TOOL_GCLOUD_CONFIG/credentials.db" 2>/dev/null || echo 0)
        if [[ -n "$cfg_account" && "$current" =~ ^[0-9]+$ && "$baseline" =~ ^[0-9]+$ ]] && (( current > baseline )); then
          _tg_meta "$dir" '.state = "ok" | .account = $a | .error = null' --arg a "$cfg_account"
        else
          _tg_meta "$dir" '.state = "error" | .error = $e' \
            --arg e "${err:-the sign-in ended without signing in (a wrong or expired code?)}; start again"
        fi
      fi
      ;;
  esac

  if (( JSON_MODE )); then
    jq -c '{ok: true, data: {session: .sessionId, state, url, account, error}}' "$meta"
  else
    jq -r '"session: \(.sessionId)\nstate:   \(.state)\nurl:     \(.url // "-")\naccount: \(.account // "-")\nerror:   \(.error // "-")"' "$meta"
  fi
}

# The code Google shows after sign-in: one line of printable ASCII, no spaces,
# no quotes or backslash (real codes are like 4/0AVG7f...-_ only).
_tool_google_code_ok() {
  local LC_ALL=C
  [[ "$1" =~ ^[!-~]{4,512}$ && "$1" != *[\'\"\`\\]* ]]
}

_tool_google_submit() {
  require_root tool google submit
  local sid="" a argv_code="the code goes on stdin, never in the command line (the command line is logged)"
  for a in "$@"; do
    case "$a" in
      --code|--code=*) fail "$E_USAGE" "$argv_code" ;;
      -*) fail "$E_USAGE" "unknown flag: $a" ;;
      *) [[ -z "$sid" ]] && sid="$a" || fail "$E_USAGE" "$argv_code" ;;
    esac
  done
  [[ -n "$sid" ]] || fail "$E_USAGE" "usage: printf '%s\\n' <code> | 5dive tool google submit <session>"
  _tool_google_dir "$sid"
  local dir="$_TG_DIR"
  local meta="${dir}/meta.json" sock="${dir}/tmux.sock" session="auth-${sid}" state code="" extra=""
  [[ -t 0 ]] && fail "$E_USAGE" "$argv_code: printf '%s\\n' <code> | 5dive tool google submit $sid"
  IFS= read -r code || true
  code="${code%$'\r'}"
  extra=$(head -c 4096 || true)
  [[ -z "${extra//[[:space:]]/}" ]] || fail "$E_VALIDATION" "the code is one line; nothing was sent"
  _tool_google_code_ok "$code" \
    || fail "$E_VALIDATION" "the code must be one line of printable characters with no spaces or quotes; nothing was sent"

  state=$(jq -r '.state' "$meta")
  case "$state" in
    awaiting_code|submitted) ;;
    installing|pending_url) fail "$E_VALIDATION" "the sign-in is not waiting for a code yet; poll until it shows a url" ;;
    *) fail "$E_VALIDATION" "the sign-in already ended ($state); start again" ;;
  esac
  sudo -u claude tmux -S "$sock" has-session -t "$session" 2>/dev/null \
    || fail "$E_NOT_RUNNING" "the sign-in is no longer running; start again"
  sudo -u claude tmux -S "$sock" send-keys -t "$session" C-u 2>/dev/null || true
  sudo -u claude tmux -S "$sock" send-keys -t "$session" -l -- "$code"
  sudo -u claude tmux -S "$sock" send-keys -t "$session" Enter
  _tg_meta "$dir" '.state = "submitted"'
  ok "code sent; poll for the result" '{session: $s, state: "submitted"}' --arg s "$sid"
}

_tool_google_cancel() {
  require_root tool google cancel
  local sid="${1:-}"
  [[ -n "$sid" && $# -eq 1 ]] || fail "$E_USAGE" "usage: 5dive tool google cancel <session>"
  _tool_google_dir "$sid"
  local dir="$_TG_DIR" state
  auth_teardown_session "$dir"
  _tg_meta "$dir" 'if .state == "ok" then . else .state = "expired" end'
  state=$(jq -r '.state' "${dir}/meta.json")
  ok "Google sign-in cancelled" '{session: $s, state: $st}' --arg s "$sid" --arg st "$state"
}

# `tool rm google`: sign the box out. Revokes every gcloud credential when gcloud
# is installed (best effort: offline, the local copies still go), then makes sure
# the account line is gone so ls reads disconnected. Never deletes the config dir:
# it holds the agents' other gcloud settings.
_tool_google_rm() {
  local gc f
  _tool_google_cancel_live
  gc=$(_tool_gcloud_bin) || gc=""
  if [[ -n "$gc" ]]; then
    sudo -u claude -H env CLOUDSDK_CONFIG="$TOOL_GCLOUD_CONFIG" timeout 60 "$gc" auth revoke --all --quiet \
      >/dev/null 2>&1 || true
  fi
  if [[ -n "$(_tool_google_account)" ]]; then
    f=$(_tool_google_config_file)
    # As claude, so the file keeps the owner every agent's gcloud writes as.
    sudo -u claude sed -i -E '/^[[:space:]]*account[[:space:]]*=/d' "$f" 2>/dev/null \
      || { sed -i -E '/^[[:space:]]*account[[:space:]]*=/d' "$f" && chown claude:claude "$f" 2>/dev/null; } || true
  fi
  [[ -z "$(_tool_google_account)" ]] || fail "$E_GENERIC" "could not sign Google out: the account is still set in $(_tool_google_config_file)"
  ok "Google signed out" '{tool: $t, connected: false}' --arg t "$TOOL_GOOGLE_ID"
}

# ── Tailscale: the server on the owner's network (DIVE-7996) ─────────────────
# Not a key agents read: `tool set tailscale` joins THIS server to the owner's
# tailnet with an auth key they made at login.tailscale.com/admin/settings/keys,
# pasted in the Mini App's Tools. The key is used once and kept nowhere: it goes
# stdin -> a 0600 file in a root-only dir -> `tailscale up --auth-key=file:...`,
# never argv (argv is audited and visible in ps), never a log, and the file is
# gone when the verb returns. Joined with:
#   --shields-up            nothing on the tailnet can open a connection in
#   --accept-dns=false      the box keeps its own DNS
#   --accept-routes=false   and its own routes
#   --reset                 a re-join with a new key never trips over old flags
# The exit-node route stays a guide step (it needs the admin console).
TOOL_TAILSCALE_ID="tailscale"
TOOL_TAILSCALE_BIN="${FIVEDIVE_TAILSCALE_BIN:-tailscale}"
TOOL_TAILSCALE_KEY_RE='^tskey-auth-[A-Za-z0-9_-]{8,}$'
TOOL_TAILSCALE_KEY_DIR="${FIVEDIVE_TAILSCALE_KEY_DIR:-/run/5dive-tailscale}"

# 0 when tailscaled says Running. Never fails, never waits long: ls must answer
# on a box with no tailscale at all.
_tool_tailscale_running() {
  command -v "$TOOL_TAILSCALE_BIN" >/dev/null 2>&1 || return 1
  [[ "$(timeout 5 "$TOOL_TAILSCALE_BIN" status --json 2>/dev/null | jq -r '.BackendState // empty' 2>/dev/null)" == Running ]]
}

# The name the box takes on the tailnet: its short hostname as a DNS label.
_tool_tailscale_hostname() {
  local h
  h=$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo 5dive)
  h=$(tr 'A-Z' 'a-z' <<<"$h" | tr -c 'a-z0-9-\n' '-' | sed -E 's/^-+//; s/-+$//')
  h="${h:0:63}"
  printf '%s' "${h:-5dive}"
}

_tool_tailscale_up() {
  [[ -t 0 ]] && fail "$E_USAGE" "the auth key goes on stdin, one line: tskey-auth-..."
  local line vals=() key
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    vals+=("$line")
  done
  (( ${#vals[@]} == 1 )) || fail "$E_VALIDATION" "tailscale takes 1 value (an auth key), got ${#vals[@]}. Nothing was changed"
  key="${vals[0]}"
  [[ "$key" =~ $TOOL_TAILSCALE_KEY_RE ]] \
    || fail "$E_VALIDATION" "that is not a Tailscale auth key (it starts with tskey-auth-). Nothing was changed"
  if ! command -v "$TOOL_TAILSCALE_BIN" >/dev/null 2>&1; then
    [[ -x "$TOOL_ENSURE_CLI" ]] \
      || fail "$E_NOT_INSTALLED" "Tailscale is not installed and this server has no installer for it ($TOOL_ENSURE_CLI is missing). Update the server, then try again"
    "$TOOL_ENSURE_CLI" tailscale </dev/null >/dev/null 2>&1 \
      || fail "$E_GENERIC" "could not install Tailscale on this server. Try again in a minute"
    command -v "$TOOL_TAILSCALE_BIN" >/dev/null 2>&1 \
      || fail "$E_GENERIC" "Tailscale installed but its command is missing. Try again in a minute"
  fi
  local kf rc err
  install -d -m 700 "$TOOL_TAILSCALE_KEY_DIR" 2>/dev/null || mkdir -p -m 700 "$TOOL_TAILSCALE_KEY_DIR"
  kf=$(umask 077; mktemp "$TOOL_TAILSCALE_KEY_DIR/key.XXXXXX") || fail "$E_GENERIC" "could not stage the auth key"
  printf '%s' "$key" > "$kf"
  key=""; vals=()
  # `|| rc=$?`, never a bare `rc=$?` after: under the CLI's `set -e` a failed
  # command substitution in an assignment ends the run on that line, so a wrong
  # key read as "bug in the CLI" and left its key file behind (DIVE-9528).
  rc=0
  err=$(timeout 120 "$TOOL_TAILSCALE_BIN" up --reset --auth-key="file:$kf" \
    --shields-up --accept-dns=false --accept-routes=false \
    --hostname="$(_tool_tailscale_hostname)" --timeout=90s </dev/null 2>&1 >/dev/null) || rc=$?
  rm -f "$kf"
  if (( rc != 0 )); then
    # Tailscale's own words, minus anything key-shaped, so a bad key reads as one.
    err=$(sed -E 's/tskey-[A-Za-z0-9_-]+/tskey-…/g' <<<"$err" | tail -n 3 | tr '\n' ' ')
    fail "$E_GENERIC" "Tailscale did not connect: ${err:-it stopped with code $rc}"
  fi
  _tool_tailscale_running || fail "$E_GENERIC" "Tailscale took the key but is not connected yet. Try again in a minute"
  ok "this server is on your Tailscale network, with shields up" \
     '{tool: $t, connected: true}' --arg t "$TOOL_TAILSCALE_ID"
}

_tool_tailscale_down() {
  if command -v "$TOOL_TAILSCALE_BIN" >/dev/null 2>&1; then
    timeout 30 "$TOOL_TAILSCALE_BIN" logout </dev/null >/dev/null 2>&1 || true
    _tool_tailscale_running && fail "$E_GENERIC" "could not take this server off Tailscale: it still reads connected"
  fi
  ok "this server left your Tailscale network" '{tool: $t, connected: false}' --arg t "$TOOL_TAILSCALE_ID"
}

# --- DIVE-9982: the agent's own phone number ---------------------------------
# lodar 12-05 («do we add a phone option in [the] agent menu?»): the app's agent
# sheet shows the number an agent answers and calls from, next to its Telegram,
# Teams and Email. Numbers live on the OWNER's own platform account (Retell,
# Vapi, ElevenLabs, Twilio: the phone-assistant skill); the box keeps only which
# number each agent was given, one small JSON file per agent, so the app reads it
# without calling any platform. Never a key: those stay in tools.sh above.
#
#   ${STATE_DIR}/phone/<agent>.json   644 root, {number, platform, texts, since}
#
# `off` forgets the record and the skill stops using the number. It never
# releases the number on the platform: that is the owner's money and their call.
TOOL_PHONE_DIR="${TOOL_PHONE_DIR:-${STATE_DIR}/phone}"
TOOL_PHONE_PLATFORMS=(retell vapi elevenlabs twilio telnyx)
TOOL_PHONE_AGENT_RE='^[a-z][a-z0-9-]{0,31}$'
# E.164: a plus, then 8 to 15 digits, never a leading zero.
TOOL_PHONE_NUMBER_RE='^\+[1-9][0-9]{7,14}$'

_tool_phone_agent() {
  local name="${1:-}"
  [[ "$name" =~ $TOOL_PHONE_AGENT_RE ]] || fail "$E_USAGE" "usage: 5dive tool phone status|set|off <agent>"
  registry_read | jq -e --arg n "$name" '.agents[$n] != null' >/dev/null 2>&1 \
    || fail "$E_NOT_FOUND" "no agent named '$name'"
}

# The phone tools with a key on this box, as a JSON array (Twilio once it is a tool).
_tool_phone_tools() {
  local have id v on out=()
  have=" $(_tool_set_vars | tr '\n' ' ') "
  for id in "${TOOL_PHONE_PLATFORMS[@]}"; do
    _tool_known "$id" || continue
    on=1
    for v in ${TOOL_ENV[$id]}; do [[ "$have" == *" $v "* ]] || on=0; done
    (( on )) && out+=("$id")
  done
  (( ${#out[@]} )) || { echo '[]'; return 0; }
  printf '%s\n' "${out[@]}" | jq -Rsc 'split("\n") | map(select(. != ""))'
}

_tool_phone() {
  local verb="${1:-}" name="${2:-}"; shift 2 2>/dev/null || shift $#
  case "$verb" in
    status) _tool_phone_agent "$name"; (( $# == 0 )) || fail "$E_USAGE" "usage: 5dive tool phone status <agent> [--json]"; _tool_phone_status "$name" ;;
    set) require_root; _tool_phone_agent "$name"; _tool_phone_set "$name" "$@" ;;
    off) require_root; _tool_phone_agent "$name"; (( $# == 0 )) || fail "$E_USAGE" "usage: 5dive tool phone off <agent>"; _tool_phone_off "$name" ;;
    *) fail "$E_USAGE" "usage: 5dive tool phone status|set|off <agent>" ;;
  esac
}

_tool_phone_status() {
  local name="$1" f="$TOOL_PHONE_DIR/$1.json" rec='null' tools
  # A record that does not read as one (hand-edited, half-written) is no number.
  [[ -r "$f" ]] && rec=$(jq -c 'select(type == "object" and (.number | type) == "string") // null' "$f" 2>/dev/null) && [[ -n "$rec" ]] || rec='null'
  tools=$(_tool_phone_tools)
  if (( JSON_MODE )); then
    jq -cn --arg a "$name" --argjson r "$rec" --argjson t "$tools" \
      '{ok:true, data:{agent:$a, number:($r.number // null), platform:($r.platform // null), texts:($r.texts // false), since:($r.since // null), tools:$t}}'
  elif [[ "$rec" == null ]]; then
    echo "$name has no phone number. Phone tools with a key: $(jq -r 'if length == 0 then "none" else join(", ") end' <<<"$tools")"
  else
    jq -r --arg a "$name" '"\($a): \(.number) on \(.platform)\(if .texts then ", calls and texts" else ", calls" end)"' <<<"$rec"
  fi
}

_tool_phone_set() {
  local name="$1" a number="" platform="" texts=false p ok_p=0 tmp; shift
  for a in "$@"; do
    case "$a" in
      --number=*) number="${a#--number=}" ;;
      --platform=*) platform="${a#--platform=}" ;;
      --texts) texts=true ;;
      *) fail "$E_USAGE" "unknown flag for tool phone set: ${a:0:40}" ;;
    esac
  done
  # Spaces, dashes and brackets as people write a number are dropped; then it must be E.164.
  number="${number//[ ().-]/}"
  [[ "$number" =~ $TOOL_PHONE_NUMBER_RE ]] || fail "$E_USAGE" "--number must be the full international number, e.g. +14155550134"
  for p in "${TOOL_PHONE_PLATFORMS[@]}"; do [[ "$platform" == "$p" ]] && ok_p=1; done
  (( ok_p )) || fail "$E_USAGE" "--platform must be one of: ${TOOL_PHONE_PLATFORMS[*]}"
  install -d -m 755 "$TOOL_PHONE_DIR"
  tmp=$(mktemp "$TOOL_PHONE_DIR/.${name}.XXXXXX")
  jq -cn --arg n "$number" --arg p "$platform" --argjson t "$texts" --arg s "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '{number:$n, platform:$p, texts:$t, since:$s}' >"$tmp"
  chmod 644 "$tmp"
  mv -f "$tmp" "$TOOL_PHONE_DIR/$name.json"
  ok "$name answers and calls from $number ($platform)" '{agent:$a, number:$n, platform:$p, texts:$t}' \
    --arg a "$name" --arg n "$number" --arg p "$platform" --argjson t "$texts"
}

_tool_phone_off() {
  local name="$1"
  rm -f "$TOOL_PHONE_DIR/$name.json"
  ok "$name no longer uses a phone number (it stays on your account)" '{agent:$a, number:null}' --arg a "$name"
}
