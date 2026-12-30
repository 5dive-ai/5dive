# -------- helpers --------

# require_root [hint...] — a root-only verb run by a seat that is not root.
#
# DIVE-7183 (DIVE-7172's voice fix, here for every caller): the reader of this
# refusal is an AGENT whose owner has no terminal. "try: sudo 5dive …" made a
# weak model stop and ask its owner to find root. So:
#  1. a seat whose sudo allows the exact command (probed with `sudo -n -l`,
#     which runs nothing, never prompts and mails no refusal) gets the same
#     argv re-run through `sudo -n`. Already root never reaches the probe, so the
#     re-run cannot loop.
#  2. a seat without the grant is told which running admin colleague can do it,
#     with the `5dive agent send` line, and never to hand its owner a command.
#
# Re-run only from the top-level shell of the installed CLI (`$0` is the binary
# the grant names): inside a pipeline or $(…) the exec would replace a subshell
# and run the whole command a second time nested in the first; a sourced
# harness (no FIVE_ARGV) or a worktree bundle never sudo-runs anything.
# Never re-run what would put a secret into sudo's log line (DIVE-5805), or a
# command that may already have read its stdin (DIVE-880: a value given as `-`
# was read before this check on some verbs, so the re-run would get nothing).
FIVE_ROOT_SUDO="${FIVEDIVE_SUDO:-sudo}"
FIVE_ROOT_BIN="${FIVEDIVE_BIN:-/usr/local/bin/5dive}"

# A flag whose VALUE is a credential (--api-key=, --token=, telegram.token=,
# openrouter-key=, …). Names that only NAME a secret (--secret-key=, --key=)
# and --max-tokens= are not values.
_root_arg_is_secret() {
  [[ "$1" == *=* ]] || return 1
  local n="${1%%=*}" v="${1#*=}"
  n="${n#--}"
  [[ -n "$v" && "$v" != "-" ]] || return 1
  [[ "$n" =~ (^|[-._])(token|api-key|password|secret)$ || "$n" == *openrouter-key ]]
}

# The argv with each credential value replaced by `-` (read it from stdin), and
# the same argv as a colleague may be shown it (the value becomes <value>).
_root_argv_keyless() {
  local a
  for a in "$@"; do
    if _root_arg_is_secret "$a"; then printf '%s\0' "${a%%=*}=-"; else printf '%s\0' "$a"; fi
  done
}
_root_argv_shown() {
  local a out=()
  for a in "$@"; do
    if _root_arg_is_secret "$a"; then out+=("${a%%=*}=<value>"); else out+=("$a"); fi
  done
  printf '%s' "${out[*]}"
}

require_root() {
  [[ $EUID -eq 0 ]] && return 0
  [[ -n "${FIVE_ARGV+x}" ]] || fail "$E_PERMISSION" "must run as root (5dive ${*:-})"

  local a secret=0 stdin_arg=0
  for a in "${FIVE_ARGV[@]}"; do
    _root_arg_is_secret "$a" && secret=1
    [[ "$a" == - || "$a" == *=- ]] && stdin_arg=1
  done
  # The probe line is logged by sudo too, so a credential never rides it: ask
  # about the keyless form, which is the one the agent is told to run.
  local -a argv=()
  mapfile -d '' -t argv < <(_root_argv_keyless "${FIVE_ARGV[@]}")
  local shown; shown=$(_root_argv_shown "${FIVE_ARGV[@]}")
  if (( BASH_SUBSHELL == 0 )) && [[ "$0" -ef "$FIVE_ROOT_BIN" ]] \
     && "$FIVE_ROOT_SUDO" -n -l "$FIVE_ROOT_BIN" "${argv[@]}" >/dev/null 2>&1; then
    (( secret )) && fail "$E_PERMISSION" "must run as root. This agent may, but not with a key typed on the command line: it would land in the system log. Pipe the key in instead, with sudo -n in front: sudo -n 5dive ${argv[*]}"
    (( stdin_arg )) && [[ ! -t 0 ]] && fail "$E_PERMISSION" "must run as root. This agent may, but this command reads its input from stdin, so it was not re-run for you. Run it again with sudo -n in front and pipe the input again: sudo -n 5dive ${argv[*]}"
    exec "$FIVE_ROOT_SUDO" -n "$FIVE_ROOT_BIN" "${FIVE_ARGV[@]}"
  fi
  fail "$E_PERMISSION" "$(_root_refusal "$shown")"
}

# _root_refusal <shown argv> — for a seat that cannot get root: who on this box
# can, and the message to send them. Colleagues come from `agent list --json`
# (any seat may run it), by their MEASURED grant; `.active` is the unit's
# systemd state as a string, so only "active" counts; a beyond-admin seat (the
# lead) is named first. FIVE_ROOT_ASKING keeps a
# root-gated `agent list` from asking itself again.
_root_admin_colleagues() {
  local me="${USER:-$(id -un 2>/dev/null)}"
  me="${me#agent-}"
  [[ -z "${FIVE_ROOT_ASKING:-}" ]] || return 0
  local list; list=$(FIVE_ROOT_ASKING=1 "$0" agent list --json </dev/null 2>/dev/null) || true
  jq -r --arg me "$me" '[(.data // [])[] | select(.name != $me and .active == "active")
    | select(.sudo.impliedIsolation == "admin" or .sudo.impliedIsolation == "beyond-admin")]
    | sort_by(.sudo.impliedIsolation != "beyond-admin") | map(.name) | .[:3] | join(" ")' <<<"$list" 2>/dev/null || true
}
_root_refusal() {
  local shown="$1" admins; admins=$(_root_admin_colleagues)
  printf 'must run as root, and this agent does not have it. Do not ask your owner to run anything: they have no terminal.'
  if [[ -n "$admins" ]]; then
    printf ' Ask a colleague on this box who has it (%s), for example:\n  5dive agent send %s "My owner asked for this and it needs root. Please run: sudo 5dive %s"' \
      "${admins// /, }" "${admins%% *}" "${shown//\"/\\\"}"
  else
    printf ' No other agent on this box has it either: tell your owner this cannot be done from this agent (5dive %s).' "$shown"
  fi
}

# -------- DIVE-2627: file input for the prose flags --------
#
# Every prose flag in this CLI is argv-only, so the CALLER'S SHELL assembles the
# value BEFORE the CLI is invoked. A backtick inside a double-quoted value is
# executed as command substitution and the text is silently replaced; the command
# still exits 0 and prints OK. The corruption PRECEDES argv, so nothing downstream
# — CLI, receipt, recipient — can detect it. Measured and written up in
# community/wiki/the-payload-is-corrupted-before-the-cli-is-invoked.md (DIVE-2620).
#
# The audit inverted the original priority. `--message=` is the LEAST costly
# member of the class: a mangled message is read once, by one agent. A mangled
# `--result` / `--ask` / `--body` / `--accept` is the PERMANENT record — what a
# verifier grades against, and for `--ask` what a human is paged to read — with
# no reader present at the write to notice the missing words.
#
# The fix is to keep prose OUT of argv: pass a PATH, read the bytes here. This
# COPIES council's `--context-file` precedent (council/cli.mjs, now in the
# 5dive-ai/5dive-council plugin, whose own wrapper writes prose to a temp file
# specifically to keep it out of argv). It is not a new design.
#
# NOT stdin. stdin already carries the auth token (DIVE-880); a second reader on
# that stream is a design problem, not a flag.
#
# The argv forms are NOT removed or deprecated. These are additive siblings.

# Read <path> VERBATIM into the global _PROSE_FILE_VALUE.
#
# A global rather than a printed value ON PURPOSE: `$(cat f)` strips trailing
# newlines, which is precisely the silent mutation this flag exists to stop.
# `read -r -d ''` reads to the first NUL — i.e. to EOF for text — and returns
# NON-ZERO at EOF with the full contents already assigned, so `|| true` here is
# the SUCCESS path, not a swallowed error. -r keeps backslashes literal.
#
# Refuses empty rather than recording it: every caller of this treats empty as
# "flag not given", so a silently-empty file would land the exact same
# indistinguishable-from-correct write the argv form does.
#
# DIVE-4421: `-` means STDIN, so a caller with a heredoc needs no temp file:
#   5dive agent send dev --message-file=- <<'EOF'
# The read is the SAME `read -r -d ''` as the file path below, so the two forms
# cannot drift into eating different bytes. There is no ambiguity to protect
# against: a file literally named `-` is addressable as `./-`, and every other
# flag in this CLI that takes `-` (--telegram-token) already spells it this way.
_read_prose_file() {
  local flag="$1" path="$2"
  _PROSE_FILE_VALUE=""
  [[ -n "$path" ]] || fail "$E_USAGE" "$flag needs a path: ${flag}=<file>"
  if [[ "$path" == "-" ]]; then
    IFS= read -r -d '' _PROSE_FILE_VALUE || true
    [[ -n "$_PROSE_FILE_VALUE" ]] \
      || fail "$E_VALIDATION" "$flag: stdin was empty — refusing to record an empty value (an empty stdin is indistinguishable from the flag never being passed, which is the failure mode this flag exists to remove)"
    return 0
  fi
  # DIVE-12087: read with the access of the account that named it.
  local src="" rc=0
  _own_rights_take src "$path" || rc=$?
  (( rc != 1 )) || fail "$E_PERMISSION" "$flag: cannot read '$path'"
  [[ "$rc" == 0 && -e "$src" ]] || fail "$E_USAGE" "$flag: no such file '$path'"
  [[ -f "$src" || -p "$src" || -c "$src" ]] \
    || fail "$E_USAGE" "$flag: '$path' is not a readable file (regular file, fifo or character device)"
  [[ -r "$src" ]] || fail "$E_PERMISSION" "$flag: cannot read '$path'"
  IFS= read -r -d '' _PROSE_FILE_VALUE < "$src" || true
  [[ -n "$_PROSE_FILE_VALUE" ]] \
    || fail "$E_VALIDATION" "$flag: '$path' is empty — refusing to record an empty value (an empty file is indistinguishable from the flag never being passed, which is the failure mode this flag exists to remove)"
}

# Refuse `--x` and `--x-file` together. They are two answers to the same
# question; picking one silently is how a caller records the one they did not
# mean — the same class of defect as the corruption above, one layer up.
# $1 = the flag being applied now, $2 = the source that already set it (empty if none).
#
# The SAME flag repeated keeps its old last-wins behaviour and is deliberately NOT
# refused. The ticket's rule is "add alongside, do not change the argv forms", and
# `--result=a --result=b` has always taken b; turning that into a hard error would
# be a silent behaviour change shipped inside an additive one, reaching callers
# across the whole fleet that this ticket never looked at. Only the NEW ambiguity —
# inline against file — is refused, and it has no callers yet.
_prose_flag_dupe() {
  [[ "$1" != "$2" ]] || return 0
  [[ -z "$2" ]] \
    || fail "$E_USAGE" "$1 conflicts with $2 — pass the prose exactly once, either inline or from a file."
}

is_known_type() {
  [[ -n "${TYPE_BIN[$1]+x}" ]]
}

# DIVE-5370: names a key pasted through a secret gate may take in tools.sh.
# That file is every agent's BASH_ENV, so `export PATH='<key>'` there breaks the
# next command of every seat on the box (`git: command not found`), and
# `export HTTPS_PROXY='<key>'` or NODE_TLS_REJECT_UNAUTHORIZED takes out (or
# silently weakens) curl, git, gh and npm the same way. Nothing undoes it short
# of a hand edit as root. A denylist kept missing members of that class, so this
# is an ALLOWLIST: a name is accepted only when it is
#   * a credential name: it ends in _KEY, _TOKEN, _SECRET or _PASSWORD (which
#     covers _API_KEY and _ACCESS_TOKEN), or
#   * a tools-catalog variable that does not (cmd_tool.sh's TOOL_ENV; the
#     catalog arm of tests/secret_tools_connector_unit.sh keeps the two in sync)
# and it is refused even then under a prefix some program reads as its own
# (GIT_*, SSH_*, NODE_*, NPM_CONFIG_*, ...) or one each seat gets from its own
# EnvironmentFiles (ANTHROPIC_*/OPENAI_*/TELEGRAM_*/AGENT_*, the pi provider
# keys): those also end in _KEY/_TOKEN, and a shared export would quietly
# override every seat's own value.
# Returns 0 when NAME is refused. A plain connector file is not sourced by bash,
# so the check applies to --connector=tools only.
TOOLS_VAR_CATALOG_EXTRA=(AD_ACCOUNT_ID BITRIX24_WEBHOOK_URL AMOCRM_DOMAIN AWS_ACCESS_KEY_ID TWILIO_ACCOUNT_SID ICLOUD_LOGIN)
_tools_var_reserved() {
  local n="${1:-}" v
  case "$n" in
    BASH_*|LD_*|LC_*|GIT_*|SSH_*|SUDO_*|XDG_*|DBUS_*|SYSTEMD_*|GCONV_*) return 0 ;;
    NODE_*|NPM_CONFIG_*|PIP_*|SSL_*|CURL_*|REQUESTS_*|JAVA_*|PYTHON*|PERL*|RUBY*) return 0 ;;
    ANTHROPIC_*|CLAUDE_*|OPENAI_*|GEMINI_*|GOOGLE_*|CODEX_*|HERMES_*|OPENCODE_*) return 0 ;;
    AGENT_*|TELEGRAM_*|DISCORD_*|FIVEDIVE_*|BUZZ_*) return 0 ;;
  esac
  # pi's provider keys sit in the shared pi.env and in a seat's auth profile.
  for v in "${PI_PROVIDER_VAR[@]}"; do [[ "$n" == "$v" ]] && return 0; done
  case "$n" in
    ?*_KEY|?*_TOKEN|?*_SECRET|?*_PASSWORD) return 1 ;;
  esac
  for v in "${TOOLS_VAR_CATALOG_EXTRA[@]}"; do [[ "$n" == "$v" ]] && return 1; done
  return 0 # not a credential name: refused
}

valid_name() {
  # Linux user constraints: start with letter, <=16 chars total incl. agent- prefix (32 max)
  [[ "$1" =~ ^[a-z][a-z0-9-]{0,15}$ ]]
}

valid_channel() {
  # Comma-separated list (DIVE-841): "telegram,dashboard" runs both channels
  # on one session. Every entry must be a known channel; empty is invalid.
  # "none" only makes sense alone — "none,telegram" is a contradiction, so
  # any multi-entry list containing none is rejected (DIVE-856).
  [[ -n "$1" ]] || return 1
  local IFS=',' c
  for c in $1; do
    # DIVE-8315: or a channel an enabled plugin declares (src/lib/plugin_channels.sh).
    [[ "$c" =~ ^(none|telegram|discord|dashboard|buzz|teams)$ ]] \
      || { declare -F plugin_channel >/dev/null && plugin_channel "$c" >/dev/null; } || return 1
    if [[ "$c" == "none" && "$1" != "none" ]]; then return 1; fi
  done
  return 0
}

# DIVE-7347: the runtimes the web chat (channels=dashboard) can reach — Claude
# by native push, Codex through its dispatcher, Grok and Antigravity (DIVE-7351)
# through the dashboard server's pane bridge, Hermes and OpenClaw through its
# spool (DIVE-7349), Pi and OpenCode through one headless turn of their own CLI
# per message (DIVE-7348). The one list every channels=dashboard check reads.
WEB_CHAT_TYPES=(claude codex grok antigravity hermes openclaw pi opencode)
type_has_web_chat() {
  local t
  for t in "${WEB_CHAT_TYPES[@]}"; do [[ "${1:-}" == "$t" ]] && return 0; done
  return 1
}
# "claude, codex, grok, antigravity, hermes, openclaw, pi or opencode" — for the refusals that name the list.
web_chat_types_text() {
  local n=${#WEB_CHAT_TYPES[@]}
  local IFS=,
  local head="${WEB_CHAT_TYPES[*]:0:n-1}"
  printf '%s or %s' "${head//,/, }" "${WEB_CHAT_TYPES[n-1]}"
}

# DIVE-9658: the types `agent create --channels=discord` refuses (they ship a
# telegram bridge only). One list, read by the refusal and by `agent types`
# (its `discord` field is how the app knows this box can wire Discord on a type).
NO_DISCORD_TYPES=(grok antigravity opencode)
type_has_discord() {
  local t
  [[ "${TYPE_CHANNELS[${1:-}]:-0}" == "1" ]] || return 1
  for t in "${NO_DISCORD_TYPES[@]}"; do [[ "${1:-}" == "$t" ]] && return 1; done
  return 0
}

# True when <channel> appears in the comma-separated channels <list>.
# Every consumer of AGENT_CHANNELS / registry .channels must use this instead
# of an exact string compare — "telegram,dashboard" != "telegram" silently
# broke exact-match sites when lists landed (DIVE-856).
channel_in_list() {
  local needle="$1" IFS=',' c
  for c in $2; do
    [[ "$c" == "$needle" ]] && return 0
  done
  return 1
}

valid_isolation() {
  [[ "$1" =~ ^(admin|standard|sandboxed)$ ]]
}

# Absolute path with no shell-metacharacters or control chars. The value ends
# up in a bash-sourced env file (agents.d/<name>.env), so anything exotic
# could break the parse. Existence is not checked here — the start script
# falls back to DEFAULT_WORKDIR with a warn if the path is missing at launch.
valid_workdir() {
  [[ "$1" =~ ^/[A-Za-z0-9._/-]+$ ]]
}

# Sender label embedded in inter-agent message envelopes. Same shape as agent
# names, plus a few literals for non-agent senders (human typing in a TTY,
# scheduled cron, dashboard).
valid_sender_label() {
  [[ "$1" =~ ^[a-z][a-z0-9-]{0,31}$ ]]
}

# 8-hex-char correlation id for inter-agent messages. Stable enough to grep
# scrollback for the receiver's reply window; short enough to type into a
# follow-up `agent send`. /dev/urandom keeps it process-id agnostic so two
# concurrent `agent send` calls can't collide.
gen_msg_id() {
  od -An -N4 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n' | head -c 8
}

# When --from is omitted, infer it from $SUDO_USER. Agent users follow the
# `agent-<label>` convention, so we strip the prefix. Anything else (a real
# human ssh-ing in as `claude`, a build bot, etc.) returns empty — the caller
# then sends raw text with no envelope, preserving the pre-attribution shape.
auto_sender_from_sudo() {
  local u="${SUDO_USER:-}"
  [[ -n "$u" && "$u" == agent-* ]] || { echo ""; return; }
  echo "${u#agent-}"
}

# Same regex the marketplace plugin validates against. Telegram bot tokens
# are <bot-id>:<40-ish char secret>.
valid_telegram_token() {
  [[ "$1" =~ ^[0-9]{5,}:[A-Za-z0-9_-]{20,}$ ]]
}

# Telegram bot username (for the CoS one-tap deep link / `cos claim --suggested`).
# Telegram requires 5-32 chars, letters/digits/underscores, and a "bot" suffix
# (case-insensitive). We match that so a typo'd username fails before we poll the
# CoS queue for a child that can never appear.
valid_telegram_bot_username() {
  [[ "$1" =~ ^[A-Za-z][A-Za-z0-9_]{1,28}[Bb][Oo][Tt]$ ]]
}

# Telegram chat/user ids: numeric, optionally negative (for groups/channels).
# Bot API ids are 64-bit signed; cap at 20 chars to fence absurd input.
valid_telegram_chat_id() {
  [[ "$1" =~ ^-?[0-9]{1,20}$ ]]
}

# Comma-separated list of telegram chat/user ids. No spaces — the API arg
# allowlist forbids them anyway, and we don't want to depend on shell IFS.
# DIVE-5133: the lite profile's /account button target. Same shape the
# telegram plugin accepts (liteAccountUrl: https:// or tg://, no whitespace), and
# nothing that could end the .env line or be read back as a second key.
valid_telegram_account_url() {
  (( ${#1} <= 512 )) && [[ "$1" =~ ^(https|tg)://[^[:space:]\"\'\`]+$ ]]
}

valid_telegram_chat_id_list() {
  local list="$1" id
  [[ -n "$list" ]] || return 1
  while IFS= read -r id; do
    [[ -n "$id" ]] || continue
    valid_telegram_chat_id "$id" || return 1
  done < <(printf '%s\n' "$list" | tr ',' '\n')
}

# Auth profile names become file/dir names under /var/lib/5dive/auth-profiles
# and also end up as AGENT_AUTH_PROFILE in the systemd env file — keep them
# filename-safe and short.
valid_profile_name() {
  [[ "$1" =~ ^[a-z][a-z0-9_-]{0,31}$ ]]
}

# Any printable non-space run >=10 chars. We don't pin to a specific provider
# format (Anthropic keys start with sk-ant-, OpenAI with sk-, others vary) —
# the live probe (if configured) is the real validation.
valid_api_key() {
  [[ "$1" =~ ^[[:graph:]]{10,}$ ]]
}

# Model identifier accepted by `agent config set model=`. We don't pin to a
# provider catalogue (codex/grok/gemini/claude all use different families that
# keep changing) — just a conservative charset that's safe to drop verbatim
# into a TOML "double-quoted" value or a JSON string without escaping: letters,
# digits, and ._:/-  (covers gpt-5.4, claude-opus-4-8, gemini-2.0-flash,
# provider/model forms). The CLI it feeds is the real validator.
valid_model() {
  [[ "$1" =~ ^[A-Za-z0-9._:/-]+$ ]]
}

# Short random id for non-TTY device-code sessions. 16 hex chars = 64 bits —
# plenty for a workflow that already requires root-on-host to poll.
gen_session_id() {
  head -c 8 /dev/urandom | od -An -tx1 | tr -d ' \n'
}

# Prompt for a secret if stdin is a terminal, otherwise return nonzero so
# callers can error out with a useful message (HTTP/exec path has no TTY).
prompt_secret() {
  local label="$1" out
  if [[ -t 0 ]]; then
    read -r -s -p "$label: " out; echo >&2
    printf '%s' "$out"
    return 0
  fi
  return 1
}

# Inline connector writer — replaces the suid 5dive-write-connector helper.
# Writes var=value to /etc/5dive/connectors/<fname> with mode 640, group
# claude-keys (DIVE-5690: not `claude`, which every standard seat is in).
_write_connector() {
  local fname="$1"
  [[ "$fname" =~ ^[a-zA-Z0-9_-]+\.env$ ]] || { echo "invalid connector filename: $fname" >&2; return 1; }
  local path="${CONNECTORS_DIR}/${fname}"
  cat > "$path"
  chmod 640 "$path"
  chown root "$path" 2>/dev/null || true   # refused to a non-root caller; the root reconcile re-tightens
  secret_file_secure "$path"
}

# Write /etc/5dive/connectors/<kind>-<name>.env with correct perms.
write_channel_secret() {
  local kind="$1" name="$2" var="$3" value="$4"
  local fname="${kind}-${name}.env"
  printf '%s=%s\n' "$var" "$value" | _write_connector "$fname"
}

remove_channel_secret() {
  local kind="$1" name="$2"
  rm -f "${CONNECTORS_DIR}/${kind}-${name}.env"
}


# --- node discovery (DIVE-1869) ---------------------------------------------
# `sudo 5dive council|constitution|memory ...` runs with root's NON-LOGIN PATH, and on a
# 5dive host node lives under the operator's nvm (`~/.nvm/versions/node/<ver>/bin`), not in
# /usr/local/bin. So every sudo-gated node-backed op died on a bare "needs node on PATH"
# that named neither where node is nor how to fix it — and council is sudo-gated by design
# (it seals root-owned records), so this bit EVERY council init/convene run that way.
#
# Locate node ourselves and prepend its dir to PATH. Version-ordered (`sort -V`, LAST wins)
# because an nvm dir holds several releases side by side and a plain glob picks the OLDEST
# — the exact trap DIVE-1882 hit. Returns 1 (no output, no exit) when nothing is found, so
# best-effort callers can degrade quietly and hard callers can `require_node`.
#
# Split out so the version-ordering is unit-testable against a fake nvm tree (the ordering is the
# part that silently rots): echo the NEWEST executable node under <home>/.nvm/versions/node, or
# nothing. `sort -V` + `tail -1` — a plain glob is lexicographic, so v9.9.9 would beat v10.0.0.
_nvm_newest_node() {
  local home="$1" c cand=""
  [[ -d "$home/.nvm/versions/node" ]] || return 1
  while IFS= read -r c; do
    [[ -x "$c" ]] && cand="$c"
  done < <(printf '%s\n' "$home"/.nvm/versions/node/*/bin/node 2>/dev/null | sort -V)
  [[ -n "$cand" ]] || return 1
  printf '%s' "$cand"
}

ensure_node_on_path() {
  command -v node >/dev/null 2>&1 && return 0
  local d c cand="" home
  for d in /usr/local/bin /usr/bin /opt/homebrew/bin /snap/bin; do
    [[ -x "$d/node" ]] && { cand="$d"; break; }
  done
  if [[ -z "$cand" ]]; then
    # The sudo caller's own nvm first (that's whose node the operator meant), then the
    # host's primary operator, then root's.
    for home in ${SUDO_USER:+"/home/$SUDO_USER"} /home/claude /root "${HOME:-/root}"; do
      c="$(_nvm_newest_node "$home")" || continue
      [[ -n "$c" ]] && { cand="$(dirname "$c")"; break; }
    done
  fi
  [[ -n "$cand" ]] || return 1
  PATH="$cand:$PATH"; export PATH
  return 0
}

# Hard requirement: locate node or die with the EXACT remediation, never a dead end.
require_node() {
  ensure_node_on_path && return 0
  local what="${1:-this command}"
  fail "$E_NOT_INSTALLED" "$what needs node on PATH and none was found (searched /usr/local/bin, /usr/bin, and ~/.nvm/versions/node for ${SUDO_USER:-root}/claude/root). Under \`sudo\`, root's PATH does not inherit nvm. Fix it with either:
  sudo env PATH=\"\$(dirname \"\$(readlink -f \"\$(command -v node)\")\"):\$PATH\" 5dive <cmd>   # run the inner part as the user who HAS node
  sudo ln -s \"\$(command -v node)\" /usr/local/bin/node                                    # make it permanent for every sudo-gated op"
}

# ======== skill id -> path containment (DIVE-2338, generalised DIVE-2370) ========
# Moved here from cmd_skill.sh because the guard is not verb-local: cmd_pack.sh
# (_install_bundled_skill, the manifest skills[] download) and lib/agent_setup.sh
# (install_default_skill_for_agent) build the same "<install_dir>/<id>" string.
# ONE implementation on purpose — skill_id_traversal_unit T6d asserts there is no
# second copy, and DIVE-2080 is the standing lesson that fixing the visible call
# site is not fixing the class.
# Validate skill id (the directory name that will end up under the per-type
# skills dir, e.g. .claude/skills/<id>). Same character class skills.sh uses.
#
# DIVE-2338 — THE CHARACTER CLASS IS NOT THE CHECK. `^[A-Za-z0-9._-]+$` rejects a
# SLASH, which is what made it look safe, and accepts `.` and `..`, which are the whole
# traversal token. No slash is needed because the CALLER supplies the separator:
# cmd_skill_rm builds `target="$INSTALL_DIR/$SKILL"` and then `rm -rf "$target"`, so
#   SKILL=..  ->  .claude/skills/..  ->  ~/.claude       (settings, creds, projects, memory)
#   SKILL=.   ->  .claude/skills/.   ->  every installed skill
# and the verb is reachable from the dashboard exec tunnel (`skill` is allowlisted in
# 5dive-api routes/agents.ts and `..` passes AGENT_ARG_RE).
#
# `.` is a LEGITIMATE character in a skill id and simultaneously the entire attack, so a
# character-class allowlist cannot separate the two — the predicate that matters is not
# "which characters" but "can the resulting NAME escape its directory". Hence both checks
# below: refusing the two tokens is exact, and refusing any all-dots name covers `...`
# and friends that some resolvers also normalise upward.
#
# This function only decides the NAME. Containment of the resulting PATH is asserted
# separately at the use site (skill_target_within), because a name-level check cannot see
# what the name is later concatenated to. The token refusal alone would be a two-token
# BLOCKLIST — the exact shape this codebase argues against — so it is the belt, and
# skill_target_within is the braces.
valid_skill_id() {
  [[ "$1" =~ ^[A-Za-z0-9._-]+$ ]] || return 1
  # No dot-only name: covers "." ".." and any "..." a normaliser might walk up.
  [[ "$1" =~ ^\.+$ ]] && return 1
  return 0
}

# DIVE-2338 — the STRUCTURAL half, and the one that survives a future edit to the regex.
# Re-derive the concatenated path and assert it is still strictly inside the install dir.
# `readlink -m` normalises `..` without requiring the path to exist, so this is decided on
# the resolved location rather than on the spelling of the input.
# skill_target_within <base_dir> <skill_id> -> 0 if <base_dir>/<id> stays under <base_dir>
skill_target_within() {
  local base="$1" id="$2" rbase rtarget
  rbase="$(readlink -m -- "$base")"    || return 1
  rtarget="$(readlink -m -- "$base/$id")" || return 1
  [[ "$rtarget" == "$rbase"/?* ]]
}

# -------- DIVE-5430: `caddy validate` with caddy.service's own environment --------
#
# A Caddyfile can read values the unit loads from its EnvironmentFile: a box that
# gets certificates by DNS challenge writes `dns cloudflare {env.CF_API_TOKEN}`
# and keeps the token in /etc/caddy/cf-dns.env. A bare `caddy validate` runs
# without that file, so it fails even on the unmodified Caddyfile (`API token ''
# appears invalid`) and every route this CLI adds is rolled back. These load the
# unit's files first, in a subshell, as KEY=VALUE data: parsed, never sourced.

# caddy_env_files — the EnvironmentFile paths systemd gives caddy.service, one a line.
caddy_env_files() {
  command -v systemctl >/dev/null 2>&1 || return 0
  # `/etc/caddy/cf-dns.env (ignore_errors=no) /other.env (ignore_errors=yes)`
  systemctl show -p EnvironmentFiles --value caddy 2>/dev/null | tr ' ' '\n' | grep '^/' || true
}

# _caddy_env_load <file> — export each KEY=VALUE line, the way systemd reads it.
_caddy_env_load() {
  local line k v
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line#"${line%%[![:space:]]*}"}"
    [[ "$line" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || continue
    k="${BASH_REMATCH[1]}" v="${BASH_REMATCH[2]}"
    v="${v%"${v##*[![:space:]]}"}"
    if [[ "$v" =~ ^\"(.*)\"$ || "$v" =~ ^\'(.*)\'$ ]]; then v="${BASH_REMATCH[1]}"; fi
    export "$k=$v"
  done <"$1"
}

# caddy_validate <caddyfile> [<caddy-bin>] — validate as the running unit would
# see the file. Returns validate's rc; validate's own output is passed through.
caddy_validate() {
  local cf="$1" bin="${2:-caddy}"
  (
    while IFS= read -r f; do
      if [[ -r "$f" ]]; then _caddy_env_load "$f"; fi
    done < <(caddy_env_files)
    "$bin" validate --config "$cf" --adapter caddyfile
  )
}

# caddy_validate_as_unit <caddyfile> [<caddy-bin>] — caddy_validate, run as the
# user caddy.service runs as when called by root (DIVE-9847, the DIVE-9016
# rule: a root validate leaves root-owned log files that break every reload).
# The unit's environment is loaded first, as root, and passes through runuser.
# Not root, no unit user, or the unit runs as root: plain caddy_validate.
caddy_validate_as_unit() {
  local cf="$1" bin="${2:-caddy}" u=""
  if [[ $EUID -eq 0 ]] && command -v systemctl >/dev/null 2>&1 && command -v runuser >/dev/null 2>&1; then
    u=$(systemctl show -p User --value caddy 2>/dev/null) || u=""
  fi
  if [[ -z "$u" || "$u" == root ]] || ! id -u "$u" >/dev/null 2>&1; then
    caddy_validate "$cf" "$bin"; return
  fi
  (
    while IFS= read -r f; do
      if [[ -r "$f" ]]; then _caddy_env_load "$f"; fi
    done < <(caddy_env_files)
    cd / && runuser -u "$u" -- "$bin" validate --config "$cf" --adapter caddyfile
  )
}

# caddy_validate_why <output> — the one line of validate's output that says why:
# `Error: …` (older Caddy) or the error log line's msg (2.11 logs it as JSON),
# kept to its last 300 characters, where the cause is.
caddy_validate_why() {
  local why
  why=$(grep -E '^Error:' <<<"$1" | tail -n 1) || why=""
  [[ -n "$why" ]] || why=$(grep -F '"level":"error"' <<<"$1" | tail -n 1 | sed -n 's/.*"msg":"\(\([^"\\]\|\\.\)*\)".*/\1/p') || why=""
  [[ -n "$why" ]] || why=$(grep -v '^[[:space:]]*$' <<<"$1" | tail -n 1) || why=""
  (( ${#why} <= 300 )) || why="…${why: -300}"
  printf '%s' "$why"
}

# DIVE-5664: `--connector=project-<app>` puts one variable into an app's own env
# file, so an agent never receives a key under a made-up tools name and copies it
# into the app by hand (the exact-swallow maps key, 2026-10-06). Any KEY name is
# fine: only that app reads the file, unlike tools.sh, which every seat sources.
# Hardcoded like CONNECTORS_DIR: a caller must not move where a secret lands.
SECRET_PROJECTS_DIR="/home/claude/projects"

# _secret_project_file <connector> — print the env file a project-<app> connector
# writes, or print why not and return 1. Read-only, so `task need` can refuse a
# link whose answer would have nowhere to land. <app> is the connector's own
# charset (no dots or slashes), so it cannot climb out of the projects folder.
# .env.local when it exists (Next.js, Vite), else .env, which every loader reads.
_secret_project_file() {
  local app="${1#project-}" d
  d="${SECRET_PROJECTS_DIR}/${app}"
  if [[ -z "$app" || ! -d "$d" || -L "$d" ]]; then
    printf 'no project folder %s (a real folder, not a link)' "$d"; return 1
  fi
  if [[ "$(stat -c %u "$d" 2>/dev/null)" == 0 ]]; then
    printf '%s is owned by root; a project secret is written as the folder owner' "$d"; return 1
  fi
  if [[ -e "$d/.env.local" || -L "$d/.env.local" ]]; then printf '%s/.env.local' "$d"
  else printf '%s/.env' "$d"; fi
}

# -------- who may read a key on this box (DIVE-5690) --------
#
# Group `claude` is the box's shared WORKSPACE group. Every standard and admin
# seat is in it, because the registry, the a2a ledger, the audit log and the
# shared checkouts are scoped to it. Until DIVE-5690 it was also the group of
# every secret under /etc/5dive. So a standard seat, including a third-party
# pack a customer hires from the marketplace, could `cat` the owner's Anthropic
# login, the OpenRouter key, the box identity (connectord.env: CONNECTORD_TOKEN,
# AUTOMATION_TOKEN) and every other agent's bot token.
#
# The secrets now carry their own group, SECRETS_GROUP (claude-keys):
#   members  the `claude` user and every admin or beyond-admin seat. Both can
#            already run the whole CLI as root, so the group gives them nothing
#            new. Standard and sandboxed seats are never members.
#   files    every regular file directly in the connectors dir except tools.sh,
#            plus connectord.env. Only a file whose group is `claude` is moved;
#            a root:root 600 file is already tighter and is left alone.
#   ACLs     u:claude:r on each moved file that group claude could read. A
#            process running as `claude` (the
#            dashboard's shelld rotating its token, the prod API on our own
#            host) took its groups when it started, and would lose the read
#            until a restart if it relied on the new group alone.
#            u:agent-<x>:r on telegram-<x>.env and discord-<x>.env, so a seat
#            still reads its OWN channel token (the unit hands it that value
#            anyway, through EnvironmentFile).
# profiles every account login, auth-profiles/<p>/combined.env, under the same
#            posture. Its seat readers are exactly the seats whose
#            agents.d/<x>-auth.env links to it (systemd reads it as root either
#            way), and the reconcile re-derives them every tick, so a seat moved
#            to another account loses the read of the old one. agents.d/<x>.env
#            carries only AGENT_* metadata and stays group claude.
# tools.sh stays root:claude 640. It is every seat's BASH_ENV by design
# (DIVE-5366), and a key an agent asks its owner for lands there (DIVE-5370).
#
# What this does NOT take away: the values the agent unit's EnvironmentFile
# lines put in a seat's environment. systemd reads those files as root, so a
# seat on the owner's Anthropic login holds that login in its own environment.
#
# Every writer that used to stamp root:claude on a secret now calls
# secret_file_secure. The reconcile runs on install/upgrade and on every root
# heartbeat tick, because one writer lives outside this repo: 5dive-api's shelld
# rewrites connectord.env as root:claude 640 when it rotates its token.

SECRETS_GROUP="${FIVEDIVE_SECRETS_GROUP:-claude-keys}"

# DIVE-9491 (DIVE-7974 step 3): the group read on telegram-<x>.env is going away
# (`setfacl -m g::---`), leaving root, `claude` (u:claude:r) and seat <x> itself
# (u:agent-<x>:r). So a verb a seat runs WITHOUT root, asked for ANOTHER seat's
# bot token, finds the file present and unreadable. That must never read as "no
# bot": hand the verb to root instead — require_root re-runs it under the seat's
# sudo grant when it has one, and otherwise refuses naming who on the box can.
# Absent file: no-op, the caller's own "no telegram connector" answer is right.
# _tg_token_unreadable is the one present-but-forbidden test every reader below
# asks FIRST, before it reads; a harness overrides it to model the post-setfacl
# box under a root runner (root ignores file modes).
_tg_token_unreadable() { [[ -e "$1" && ! -r "$1" ]]; }
tg_token_need_root() { # <token file> <verb words for require_root...>
  local f="$1"; shift
  _tg_token_unreadable "$f" || return 0
  require_root "$@"
}

# The workspace group the keys are moving OFF (create_agent_user's seam).
_sp_shared_group()   { printf '%s' "${AGENT_SHARED_GROUP:-claude}"; }
_sp_connectord_env() { printf '%s' "${FIVEDIVE_CONNECTORD_ENV:-/etc/5dive/connectord.env}"; }

# DIVE-8181: the channels a HIRE starts with. lodar, 2026-11-11: "should we
# install dashboard chat on default for single agents and teams leads? so human
# dont wait". The app's "Chat here" turned chat on at the first tap, and that
# restarts the agent (~1 min of "Getting X ready"). Set at create, the first
# start already has it. Scope is the hire only (`agent import`, and a team
# import's lead): DIVE-5406 took app chat off EVERY create because it put a
# plugin nobody used on every seat, and members stay as they were.
#
# box_has_app_chat — rc 0 when the app's chat reaches this box: a box 5dive runs
# (its connectord token, which the dashboard plugin reads) or a self-hosted box
# linked for chat (box_is_chat_only, header.sh).
box_has_app_chat() { box_is_chat_only || [[ -e "$(_sp_connectord_env)" ]]; }
# hire_app_chat <type> <channels> — <channels> with "dashboard" added after the
# rest (Telegram stays first) when the box has app chat and <type> has web chat;
# else <channels> unchanged. "" and "none" become "dashboard".
hire_app_chat() {
  local type="$1" ch="${2:-}"
  if ! type_has_web_chat "$type" || ! box_has_app_chat; then
    printf '%s' "$ch"; return 0
  fi
  case "$ch" in
    ""|none) printf 'dashboard' ;;
    *) if channel_in_list dashboard "$ch"; then printf '%s' "$ch"; else printf '%s,dashboard' "$ch"; fi ;;
  esac
}
_sp_connectors_dir() { printf '%s' "${CONNECTORS_DIR:-${FIVEDIVE_CONNECTOR_DIR:-/etc/5dive/connectors}}"; }
_sp_profiles_dir()   { printf '%s' "${AUTH_PROFILES_DIR:-/var/lib/5dive/auth-profiles}"; }
_sp_env_dir()        { printf '%s' "${ENV_DIR:-/var/lib/5dive/agents.d}"; }

# OS seams. The harness redefines these; nothing on a box does.
_sp_group_exists() { getent group "$1" >/dev/null 2>&1; }
_sp_groupadd()     { groupadd --system "$1" >/dev/null 2>&1; }
_sp_members()      { getent group "$1" 2>/dev/null | awk -F: '{print $4}' | tr ',' '\n' | sed '/^$/d'; }
_sp_member_add()   { gpasswd -a "$1" "$2" >/dev/null 2>&1; }
_sp_member_del()   { gpasswd -d "$1" "$2" >/dev/null 2>&1; }
_sp_user_exists()  { id -u "$1" >/dev/null 2>&1; }
_sp_file_group()   { stat -c %G "$1" 2>/dev/null; }
_sp_mode()         { stat -c %a "$1" 2>/dev/null; }
_sp_chgrp()        { chgrp "$1" "$2"; }
_sp_chmod()        { chmod "$1" "$2"; }
_sp_setfacl()      { command -v setfacl >/dev/null 2>&1 && setfacl -m "$1" "$2" 2>/dev/null; }
_sp_unsetfacl()    { command -v setfacl >/dev/null 2>&1 && setfacl -x "$1" "$2" 2>/dev/null; }
# The named users on a file's ACL, one per line (not the owner entry).
_sp_acl_users()    { command -v getfacl >/dev/null 2>&1 && getfacl -cp "$1" 2>/dev/null | sed -n 's/^user:\([^:][^:]*\):.*/\1/p'; }

_sp_is_member() { grep -qxF "$1" <<<"$(_sp_members "$2")"; }
_sp_group_readable() { [[ "$1" =~ ^[0-7]+$ ]] && (( (8#$1 & 8#040) )); }

# An account login: <profiles dir>/<p>/combined.env, one level deep.
_sp_is_profile_env() {
  local d; d=$(_sp_profiles_dir)
  [[ "$1" == "$d"/*/combined.env && "${1#"$d"/}" != */*/* ]]
}

# _sp_profile_seats <combined.env> — the seats bound to this login: each
# agents.d/<x>-auth.env that is a symlink to it. Prints <x>, one per line.
_sp_profile_seats() {
  local f="$1" l t
  for l in "$(_sp_env_dir)"/*-auth.env; do
    [[ -L "$l" ]] || continue
    t=$(readlink "$l") || continue
    [[ "$t" == "$f" ]] || [[ "$(readlink -f "$l")" == "$(readlink -f "$f")" ]] || continue
    l="${l##*/}"
    printf '%s\n' "${l%-auth.env}"
  done
}

# _sp_profile_readers_sync <combined.env> — the seat readers of one login are
# exactly its bound seats. `claude` is secret_file_secure's to keep.
_sp_profile_readers_sync() {
  _sp_seat_readers_sync "$1" "$(_sp_profile_seats "$1")"
}

# _sp_seat_readers_sync <file> <seat names, one per line> [perm] — make the
# agent-* readers of <file> exactly those seats: add the missing, drop any
# agent-* (or bare uid) not listed. Other named users are left alone. Counts
# changes in SP_ACL. <perm> is the entry granted (default r; a directory on the
# way to a login takes --x, DIVE-9747).
_sp_seat_readers_sync() {
  local f="$1" want have u perm="${3:-r}"
  want=$(sed '/^$/d; s/^/agent-/' <<<"$2" | sort -u)
  have=$(_sp_acl_users "$f")
  while IFS= read -r u; do
    [[ -n "$u" ]] && _sp_user_exists "$u" || continue
    grep -qxF "$u" <<<"$have" && continue
    _sp_setfacl "u:${u}:${perm}" "$f" && SP_ACL=$(( ${SP_ACL:-0} + 1 ))
  done <<<"$want"
  while IFS= read -r u; do
    # A bare uid is a deleted seat's entry: a new account given that uid
    # would inherit the read, so it goes too.
    [[ "$u" == agent-* || "$u" =~ ^[0-9]+$ ]] || continue
    grep -qxF "$u" <<<"$want" && continue
    _sp_unsetfacl "u:${u}" "$f" && SP_ACL=$(( ${SP_ACL:-0} + 1 ))
  done <<<"$have"
  return 0
}

# -------- vendor CLI logins inside an account (DIVE-5701) --------
#
# auth-profiles/<p>/<type>/ holds the codex/grok/hermes/openclaw/antigravity
# login a seat copies into its own home at start (5dive-agent-start, running as
# the seat). normalize_profile_seed_perms makes those files 0640 so a standard
# seat can read them without sudo (DIVE-1188). Left at group claude, that is
# EVERY seat, bound to the account or not. Here they move to SECRETS_GROUP like
# combined.env, and the seat readers are the seats that seed from the file:
#   * a seat whose agents.d/<x>.env says AGENT_TYPE=<type> and
#     AGENT_AUTH_PROFILE=<p>, and
#   * for the canonical codex account (auth-profiles/codex/codex/), every codex
#     seat with no AGENT_AUTH_PROFILE: it reads that file directly (DIVE-1322).
# The binding is read from agents.d/<x>.env, the file systemd hands the seat's
# start script, not from the registry. `agent create` writes it before the
# registry entry, so a seat created bound to an account can read the login on
# its first boot.
# A copy next to a seeded file (auth.json.bak-<ts>, a hand-made backup) is the
# same key. It moves too, with no seat reader: no seat seeds from it.
# The claude type is not here. Its token is in combined.env, and its
# .claude.json is written 0600.

# -------- the Antigravity login file (DIVE-11420) --------
#
# agy keeps a login in one of two files in ~/.gemini/antigravity-cli:
#   antigravity-oauth-token           the older sign-in
#   antigravity-oauth-token-unified   the newer "unified" Google sign-in
# and reads exactly one. Measured on 1.6.1 and 1.6.3 (strace, both files
# present): with antigravity-oauth-token-unified-session beside them it opens
# only -unified, without it only the old name; the marker's content is ignored.
# So a -unified token copied without its marker is a signed-out seat.
#
# _agy_cred_path <antigravity-cli dir> — the login file that counts there: the
# newest non-empty one, so an old leftover never beats a fresh sign-in; on a tie
# the marker decides. The old name when there is neither. `sudo -n` covers a
# seat home the caller cannot enter. Twins that cannot source this file:
# bin/5dive-agent-start (boot seed) and the python in cmd_agent.sh.
_agy_cred_path() {
  local old="$1/antigravity-oauth-token" uni="$1/antigravity-oauth-token-unified"
  if _agy_test -s "$uni" \
     && { ! _agy_test -s "$old" || _agy_test "$uni" -nt "$old" \
          || { _agy_test -e "${uni}-session" && ! _agy_test "$old" -nt "$uni"; }; }; then
    printf '%s\n' "$uni"
  else
    printf '%s\n' "$old"
  fi
}
# Inside a dir we can enter, our own answer is the answer: no sudo.
_agy_test() {
  test "$@" 2>/dev/null && return 0
  [[ $EUID -ne 0 && ! -x "$(dirname "${!#}")" ]] || return 1
  sudo -n test "$@" 2>/dev/null
}

# _agy_cred_install <src> <seat antigravity-cli dir> <user> — copy a login into
# a seat under the SAME name, and set or clear the marker so agy reads it.
_agy_cred_install() {
  local src="$1" dir="$2" user="$3" mark="$2/antigravity-oauth-token-unified-session"
  install -o "$user" -g "$user" -m 600 "$src" "$dir/${src##*/}" || return 1
  if [[ "$src" == *-unified ]]; then
    install -o "$user" -g "$user" -m 600 /dev/null "$mark"
  else
    rm -f -- "$mark"
  fi
}

SP_CRED_TYPES="codex grok hermes openclaw antigravity"
SP_CANONICAL_CODEX_PROFILE=codex

# _sp_cred_seeds <type> — the files 5dive-agent-start copies out of
# auth-profiles/<p>/<type>/, relative to it. Keep in step with that script's
# per-type seed blocks; tests/secrets_posture_unit.sh T13 checks each path
# against it.
_sp_cred_seeds() {
  local oc=.openclaw/agents/main/agent
  case "$1" in
    codex)       printf '%s\n' auth.json ;;
    hermes)      printf '%s\n' auth.json config.yaml ;;
    grok)        printf '%s\n' .grok/auth.json ;;
    antigravity) printf '%s\n' .gemini/antigravity-cli/antigravity-oauth-token \
                   .gemini/antigravity-cli/antigravity-oauth-token-unified ;;
    openclaw)    printf '%s\n' "$oc/openclaw-agent.sqlite" "$oc/openclaw-agent.sqlite-wal" \
                   "$oc/openclaw-agent.sqlite-shm" "$oc/auth-profiles.json" .openclaw/openclaw.json ;;
  esac
}

# _sp_env_var <agents.d/<x>.env> <VAR> — one AGENT_* value, quotes stripped.
_sp_env_var() {
  sed -n "s/^$2=//p" "$1" 2>/dev/null | tail -1 | sed -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'\$/\1/"
}

# _sp_cred_seats <profile> <type> — the seats that seed <type> from this
# account. Prints <x>, one per line.
_sp_cred_seats() {
  local p="$1" t="$2" e x st sp
  for e in "$(_sp_env_dir)"/*.env; do
    [[ -f "$e" && ! -L "$e" ]] || continue
    x="${e##*/}"; x="${x%.env}"
    st=$(_sp_env_var "$e" AGENT_TYPE)
    [[ "$st" == "$t" ]] || continue
    sp=$(_sp_env_var "$e" AGENT_AUTH_PROFILE)
    if [[ "$sp" == "$p" ]] \
       || [[ -z "$sp" && "$t" == codex && "$p" == "$SP_CANONICAL_CODEX_PROFILE" ]]; then
      printf '%s\n' "$x"
    fi
  done
}

# _sp_cred_secure <file> <seats> [open] — one vendor login file: off group
# claude if it is still there, then its seat readers set to <seats>. A file that
# is not group-readable moves but gains no reader: setfacl would raise its mask.
# With `open`, an owner-only file gets its seat readers anyway (DIVE-7335, see
# default_creds_secure): the raised mask is the only group bit, and its group
# entry stays ---, so the secrets group itself still reads nothing.
_sp_cred_secure() {
  local f="$1" seats="$2" open="${3:-}" g
  [[ -f "$f" && ! -L "$f" ]] || return 0
  g=$(secrets_group)
  [[ "$g" != "$(_sp_shared_group)" ]] || return 0
  if [[ "$(_sp_file_group "$f")" == "$(_sp_shared_group)" ]]; then
    secret_file_secure "$f" && SP_MOVED=$(( ${SP_MOVED:-0} + 1 ))
  fi
  # A refused chgrp (not root) leaves the group as it was: the ACLs wait for
  # the root heartbeat tick.
  [[ "$(_sp_file_group "$f")" == "$g" ]] || return 0
  [[ "$open" == open ]] || _sp_group_readable "$(_sp_mode "$f")" || return 0
  _sp_seat_readers_sync "$f" "$seats"
}

# -------- the way in, for a seat outside the group (DIVE-9747) --------
#
# The per-seat read above is on the FILE. The dirs above it (auth-profiles and
# auth-profiles/<p> are 2750 root:claude, <p>/<type> is g+rx) open only to group
# claude, and a sandboxed seat is outside it on purpose (DIVE-1033). So its file
# read was unreachable and the seat booted signed out. Such a seat gets
# traverse only (u:agent-<x>:--x: no read, no listing) on each dir from the
# store down to its login's dir, the posture /home/claude and the plugin record
# already have (DIVE-1033, DIVE-4730). Never group membership, never a read.
# A seat in the group gets no entry: the group already lets it through. The
# entries follow the readers: a seat that leaves (unbind, rebind, delete) loses
# them, and a deleted seat's bare uid goes, as on the file.

# _sp_outside_group <seats> — of <seats> (names, one per line), those whose
# agent-<x> exists and is not in the shared group.
_sp_outside_group() {
  local mem x
  mem=$(_sp_members "$(_sp_shared_group)")
  while IFS= read -r x; do
    [[ -n "$x" ]] && _sp_user_exists "agent-$x" || continue
    grep -qxF "agent-$x" <<<"$mem" || printf '%s\n' "$x"
  done <<<"$1"
}

# _sp_dir_open_to_others <dir> — the mode's other-x bit is set, so nobody needs
# a named entry to pass. `stat -c %a` is 4 digits on a setgid dir: read the last.
_sp_dir_open_to_others() {
  local m; m=$(_sp_mode "$1") || return 1
  [[ "$m" =~ ^[0-7]+$ ]] && (( ${m: -1} & 1 ))
}

# _sp_dir_traversers_sync <dir> <seats> — the traverse entries on one dir under
# the store are exactly <seats>. A dir open to others wants none.
_sp_dir_traversers_sync() {
  [[ -d "$1" && ! -L "$1" ]] || return 0
  if _sp_dir_open_to_others "$1"; then
    _sp_seat_readers_sync "$1" "" --x
  else
    _sp_seat_readers_sync "$1" "$2" --x
  fi
}

# _sp_cred_store_traversers — every seat outside the group that seeds a vendor
# login from some account: what the store dir itself must let through.
_sp_cred_store_traversers() {
  local e x t sp root; root=$(_sp_profiles_dir)
  for e in "$(_sp_env_dir)"/*.env; do
    [[ -f "$e" && ! -L "$e" ]] || continue
    x="${e##*/}"; x="${x%.env}"
    t=$(_sp_env_var "$e" AGENT_TYPE)
    [[ " $SP_CRED_TYPES " == *" $t "* ]] || continue
    sp=$(_sp_env_var "$e" AGENT_AUTH_PROFILE)
    [[ -n "$sp" || "$t" != codex ]] || sp=$SP_CANONICAL_CODEX_PROFILE
    [[ -n "$sp" && "$sp" != */* && -d "$root/$sp/$t" ]] || continue
    printf '%s\n' "$x"
  done | { _sp_outside_group "$(cat)"; }
}

# _sp_cred_store_traverse_sync — the store dir, and grant-only on the dirs above
# it that others cannot pass ($STATE_DIR is 2750). Those are not the store's
# to strip: other grants live there (DIVE-4730's on $STATE_DIR).
_sp_cred_store_traverse_sync() {
  local root want u p have
  root=$(_sp_profiles_dir)
  [[ -d "$root" ]] || return 0
  want=$(_sp_cred_store_traversers)
  _sp_dir_traversers_sync "$root" "$want"
  [[ -n "$want" ]] || return 0
  p=$(dirname "$root")
  while [[ "$p" == /?* ]]; do
    if [[ -d "$p" ]] && ! _sp_dir_open_to_others "$p"; then
      have=$(_sp_acl_users "$p")
      while IFS= read -r u; do
        [[ -n "$u" ]] && ! grep -qxF "agent-$u" <<<"$have" || continue
        _sp_setfacl "u:agent-${u}:--x" "$p" && SP_ACL=$(( ${SP_ACL:-0} + 1 ))
      done <<<"$want"
    fi
    p=$(dirname "$p")
  done
  return 0
}

# profile_creds_secure <profile> — every vendor login inside one account, and
# the way in to it for a seat outside the group (DIVE-9747).
# Idempotent; called by normalize_profile_seed_perms, link_agent_profile, agent
# remove and the reconcile. Always returns 0.
profile_creds_secure() {
  local p="$1" d t seats seeds f c out dir
  local -A trav=()
  [[ -n "$p" && "$p" != */* ]] || return 0
  d="$(_sp_profiles_dir)/$p"
  [[ -d "$d" ]] || return 0
  trav["$d"]=""
  for t in $SP_CRED_TYPES; do
    [[ -d "$d/$t" ]] || continue
    seats=$(_sp_cred_seats "$p" "$t")
    out=$(_sp_outside_group "$seats")
    seeds=$(_sp_cred_seeds "$t" | sed "s#^#$d/$t/#")
    trav["$d"]+="$out"$'\n'
    while IFS= read -r f; do
      _sp_cred_secure "$f" "$seats"
      for c in "$f".* "$f"-*; do
        # openclaw's -wal/-shm are seeds in their own right.
        grep -qxF "$c" <<<"$seeds" || _sp_cred_secure "$c" ""
      done
      # Every dir from <p>/<type> down to this seed's own.
      dir=$(dirname "$f")
      while [[ "$dir" == "$d/$t" || "$dir" == "$d/$t"/* ]]; do
        [[ -d "$dir" ]] && trav["$dir"]+="$out"$'\n'
        dir=$(dirname "$dir")
      done
    done <<<"$seeds"
  done
  for dir in "${!trav[@]}"; do
    _sp_dir_traversers_sync "$dir" "${trav[$dir]}"
  done
  _sp_cred_store_traverse_sync
  return 0
}

# -------- the default (no-account) vendor logins (DIVE-5714) --------
#
# A seat on no account seeds from the claude user's own home instead:
# /home/claude/.hermes/auth.json and config.yaml, .grok/auth.json,
# .gemini/antigravity-cli/antigravity-oauth-token, .openclaw/..., and
# .codex/auth.json (today a symlink to the canonical codex account, which
# profile_creds_secure covers). `agent create` makes the two hermes files 0640
# group claude so a standard hermes seat can read them (DIVE-1394), and that is
# every seat. Same posture as an account: claude-keys, and a per-seat read for
# the seats of that type with no AGENT_AUTH_PROFILE. Only the named files move:
# the home and its dirs are the claude user's, and a symlink is never followed.

# The home the defaults live in (a seam: the harness points it at a fixture).
_sp_default_home() { printf '%s' "${FIVEDIVE_DEFAULT_CRED_HOME:-/home/claude}"; }

# _sp_default_cred_dir <type> — where _sp_cred_seeds' paths start for the
# default login. codex and hermes keep theirs in a dot-dir; the HOME-redirect
# types (grok, openclaw, antigravity) use the same paths as under an account.
_sp_default_cred_dir() {
  case "$1" in
    codex|hermes) printf '%s/.%s' "$(_sp_default_home)" "$1" ;;
    *)            _sp_default_home ;;
  esac
}

# default_creds_secure — every default vendor login. Idempotent; called by
# link_agent_profile, agent create (after its hermes chmod), agent restart and
# the reconcile. Always returns 0.
# DIVE-7335: these seeds are given readers even when owner-only. `codex login`
# and `grok login` write ~/.codex/auth.json and ~/.grok/auth.json 0600 and no
# account normalizes them (an account login is made 0640 first), so a seat on
# no account could not read its own login and booted signed out.
default_creds_secure() {
  local t dir seats seeds f c
  for t in $SP_CRED_TYPES; do
    dir=$(_sp_default_cred_dir "$t")
    [[ -d "$dir" ]] || continue
    seats=$(_sp_cred_seats "" "$t")
    seeds=$(_sp_cred_seeds "$t" | sed "s#^#$dir/#")
    while IFS= read -r f; do
      _sp_cred_secure "$f" "$seats" open
      for c in "$f".* "$f"-*; do
        grep -qxF "$c" <<<"$seeds" || _sp_cred_secure "$c" ""
      done
    done <<<"$seeds"
  done
  return 0
}

# The group a secret is written with: SECRETS_GROUP, created on first use. A box
# where it cannot be created keeps the old group, so nobody who reads a key
# today is locked out by a failed groupadd; the next reconcile retries.
secrets_group() {
  if _sp_group_exists "$SECRETS_GROUP" || { _sp_groupadd "$SECRETS_GROUP" && _sp_group_exists "$SECRETS_GROUP"; }; then
    printf '%s' "$SECRETS_GROUP"
  else
    _sp_shared_group
  fi
}

# secret_file_secure <path> — the posture for one secret file: root:SECRETS_GROUP,
# no world bits, readable by `claude`, and by agent-<x> when it is x's own
# channel token, or by the seats bound to it when it is an account login
# (combined.env). Symlinks are never followed (chgrp would act on the target).
# tools.sh is refused here so no caller can lock every seat out of BASH_ENV.
secret_file_secure() {
  local f="$1" g base u mode
  [[ -f "$f" && ! -L "$f" ]] || return 0
  base="${f##*/}"
  [[ "$base" != tools.sh ]] || return 0
  mode=$(_sp_mode "$f") || mode=600
  g=$(secrets_group)
  # A host with neither group (a CI runner, a fresh container) keeps the file's
  # group: there is no seat in a missing group to lock out, and a key write that
  # worked before this posture must not start failing on it. World bits still go.
  if ! _sp_group_exists "$g"; then
    _sp_chmod o-rwx "$f" || return 1
    return 0
  fi
  # A non-root writer can only hand a file to a group it is in, so on a box with
  # the group (an installed-host test leg, a seat writing its own file) chgrp is
  # refused. That must not fail the write either: the file keeps the writer's
  # group, loses its world bits, and the root heartbeat reconcile moves it on
  # its next tick. The ACLs below need the owner or root, so they wait too.
  if ! _sp_chgrp "$g" "$f" 2>/dev/null; then
    _sp_chmod o-rwx "$f" || return 1
    return 0
  fi
  _sp_chmod o-rwx "$f" || return 1
  [[ "$g" != "$(_sp_shared_group)" ]] || return 0
  # The ACLs only keep a read that group claude HAD. A 600 root:claude file
  # (a key nobody but root reads) must not gain a reader by being moved.
  _sp_group_readable "$mode" || return 0
  _sp_user_exists claude && _sp_setfacl u:claude:r "$f"
  if _sp_is_profile_env "$f"; then
    _sp_profile_readers_sync "$f"
    return 0
  fi
  if [[ "$base" =~ ^(telegram|discord)-([a-z0-9][a-z0-9_-]*)\.env$ ]]; then
    u="agent-${BASH_REMATCH[2]}"
    _sp_user_exists "$u" && _sp_setfacl "u:${u}:r" "$f"
  fi
  return 0
}

# box_identity_file_secure <connectord.env> — DIVE-11015. That file holds the
# owner's dashboard key, the one that opens this box's shell. Its readers are
# root and `claude` (shelld) only: root:root, owning group ---, u:claude:r, no
# world bits, no other named reader. Admin seats leave it; they call the API
# with box-api.env (DIVE-11001). Group `claude` is every seat, so it is never
# the file's group. Applied only when it is safe:
#   * box-api.env holds a key: until then an admin seat's API calls have no
#     other key, so the file keeps the claude-keys posture (caller's elif);
#   * setfacl is there and user claude exists: otherwise shelld would lose its
#     own file.
# The ACL goes on first, so claude never loses read mid-move. rc 0 = changed
# the file; rc 1 = left it (already there, or not safe yet).
_sp_has_setfacl() { command -v setfacl >/dev/null 2>&1; }
box_identity_file_secure() {
  local f="$1" k u others=""
  [[ -f "$f" && ! -L "$f" ]] || return 1
  k="${FIVE_BOX_API_ENV:-${f%/*}/box-api.env}"   # _box_api_env_for, inlined: lib order
  grep -q '^BOX_API_TOKEN=..*' "$k" 2>/dev/null || return 1
  _sp_user_exists claude && _sp_has_setfacl || return 1
  for u in $(_sp_acl_users "$f"); do [[ "$u" == claude ]] || others+="$u "; done
  if [[ "$(_sp_file_group "$f")" == root && -z "$others" ]] \
     && grep -qxF claude <<<"$(_sp_acl_users "$f")"; then
    return 1
  fi
  _sp_setfacl u:claude:r "$f" || return 1
  _sp_setfacl g::--- "$f" || return 1
  _sp_chgrp root "$f" || return 1
  for u in $others; do _sp_unsetfacl "u:${u}" "$f"; done
  _sp_chmod o-rwx "$f" || return 1
  return 0
}

# secrets_member_sync <user> <isolation> — one seat's membership follows its
# tier: admin and beyond-admin are members, everything else is not. Called by
# create_agent_user (so a re-create at a new tier moves it) and the reconcile.
secrets_member_sync() {
  local user="$1" iso="$2" g
  case "$iso" in
    admin|beyond-admin)
      g=$(secrets_group)
      [[ "$g" != "$(_sp_shared_group)" ]] || return 0
      _sp_is_member "$user" "$g" || _sp_member_add "$user" "$g" ;;
    *)
      _sp_group_exists "$SECRETS_GROUP" || return 0
      _sp_is_member "$user" "$SECRETS_GROUP" || return 0
      _sp_member_del "$user" "$SECRETS_GROUP" ;;
  esac
}

# ── DIVE-5805: no seat reads the system journal ─────────────────────────────
# sudo logs every argv and every preserved variable WITH ITS VALUE into the
# system journal, and group systemd-journal reads all of it. Seats were minted
# into that group, so any seat could read any key that crossed a sudo line
# (measured on a customer box: six live credentials). Every agent-* user is
# taken out, whether or not the registry still knows it: an orphaned seat is
# exactly the identity nobody is watching. The `claude` user is not a seat and
# stays. A seat keeps reading its OWN processes' output through journald's
# per-uid file (user-<uid>.journal, read ACL for that uid).
#
# A running process keeps the groups it started with, so a seat that is up
# keeps the read until its unit restarts; the nightly update restarts every seat.
JOURNAL_GROUP="${FIVEDIVE_JOURNAL_GROUP:-systemd-journal}"

# journal_seat_members — the agent-* members of the journal group, one per line.
journal_seat_members() {
  _sp_group_exists "$JOURNAL_GROUP" || return 0
  _sp_members "$JOURNAL_GROUP" | grep -E '^agent-' || true
}

# journal_member_drop <user> — rc 0 when the user is (now) not a member.
journal_member_drop() {
  _sp_group_exists "$JOURNAL_GROUP" || return 0
  _sp_is_member "$1" "$JOURNAL_GROUP" || return 0
  _sp_member_del "$1" "$JOURNAL_GROUP"
}

# journal_seats_drop — take every agent-* member out. Sets JG_DROPPED; rc 1 if
# any removal failed (the rest are still attempted).
journal_seats_drop() {
  local u rc=0
  JG_DROPPED=0
  while IFS= read -r u; do
    [[ -n "$u" ]] || continue
    if journal_member_drop "$u"; then JG_DROPPED=$((JG_DROPPED + 1)); else rc=1; fi
  done < <(journal_seat_members)
  return "$rc"
}

# ── DIVE-10050: every seat can REACH tools.sh ──────────────────────────────
# tools.sh is the one file in the connectors dir every seat reads (BASH_ENV),
# so the dir has to stay enterable by group claude: root:claude, group r-x, no
# world bits. On a QA box (wavy-bloom, 2026-12-06) the dir sat at 700 and every
# agent got "Retell is not connected" while root's `tool ls` said connected:
# the shim's `[[ -r ]]` guard is silent by design, so nothing said why. The
# writers create the dir (install.sh, _tool_rewrite, secret write) but only
# `secret write` ever re-set the mode of an EXISTING one, and install.sh's
# --upgrade never reaches its `install -d -m 750`. So a wrong mode stuck. This
# runs inside the posture reconcile (install/upgrade + every root heartbeat
# tick) and after every tool-key write. It only ever opens group READ+ENTER on
# the dir and group READ on tools.sh; it never widens a key file (those are
# claude-keys and 640/600, secret_file_secure's job), never touches world bits
# except to clear them, and never follows a symlink.
_sp_owner()     { stat -c %U "$1" 2>/dev/null; }
_sp_chown()     { chown "$1" "$2"; }
# The ACL bits group claude actually gets: "group::" and, when present,
# "mask::". Prints "<group perms> <mask perms or ->"; empty with no getfacl.
_sp_acl_group() {
  command -v getfacl >/dev/null 2>&1 || return 0
  getfacl -cp "$1" 2>/dev/null | awk -F: '$1=="group" && $2=="" {g=$3} $1=="mask" {m=$3} END {if (g!="") print g, (m==""?"-":m)}'
}
# _sp_reach_fix <path> <want group bits: rx|r> — rc 0 changed, 1 already right, 2 failed.
_sp_reach_fix() {
  local f="$1" want="$2" ws mode g acl gp mp need changed=1
  ws=$(_sp_shared_group)
  mode=$(_sp_mode "$f") || return 2
  if [[ "$(_sp_owner "$f")" != root ]] && (( EUID == 0 )); then
    _sp_chown root "$f" || return 2; changed=0
  fi
  g=$(_sp_file_group "$f")
  if [[ "$g" != "$ws" ]] && _sp_group_exists "$ws"; then
    _sp_chgrp "$ws" "$f" || return 2; changed=0
  fi
  # g+r (and g+x on the dir), o-rwx. setgid/u bits are left as they are.
  [[ "$want" == rx ]] && need=$((8#050)) || need=$((8#040))
  if [[ ! "$mode" =~ ^[0-7]+$ ]] || (( (8#$mode & need) != need || (8#$mode & 8#007) )); then
    _sp_chmod "g+${want},o-rwx" "$f" || return 2; changed=0
  fi
  # An ACL can hold group claude out with the mode bits looking right: a
  # group:: entry of --- (chmod g+ only moves the mask once an ACL exists),
  # or a mask that drops r/x. Open exactly the bits wanted, nothing more.
  acl=$(_sp_acl_group "$f")
  if [[ -n "$acl" ]]; then
    gp=${acl% *}; mp=${acl#* }
    local miss=0 c
    for c in r x; do
      [[ "$want" == *"$c"* ]] || continue
      [[ "$gp" == *"$c"* ]] || miss=1
      [[ "$mp" == - || "$mp" == *"$c"* ]] || miss=1
    done
    if (( miss )); then
      local bits; [[ "$want" == rx ]] && bits=r-x || bits=r--
      _sp_setfacl "g::${bits}" "$f" || return 2
      [[ "$mp" == - ]] || _sp_setfacl "m::${bits}" "$f" || return 2
      changed=0
    fi
  fi
  return "$changed"
}

# connectors_reach_reconcile — root. Sets SP_REACH (paths changed); prints one
# line naming them when it changed anything; rc 1 when a fix failed.
connectors_reach_reconcile() {
  local d f rc=0 r fixed=()
  SP_REACH=0
  d=$(_sp_connectors_dir)
  [[ -d "$d" && ! -L "$d" ]] || return 0
  _sp_reach_fix "$d" rx; r=$?
  (( r == 0 )) && fixed+=("$d (now $(_sp_mode "$d") $(_sp_owner "$d"):$(_sp_file_group "$d"))")
  (( r == 2 )) && rc=1
  f="$d/tools.sh"
  if [[ -f "$f" && ! -L "$f" ]]; then
    _sp_reach_fix "$f" r; r=$?
    (( r == 0 )) && fixed+=("$f (now $(_sp_mode "$f") $(_sp_owner "$f"):$(_sp_file_group "$f"))")
    (( r == 2 )) && rc=1
  fi
  # DIVE-12039: the two folders of keys only some agents read. A seat that cannot
  # ENTER one is locked out of its own key without a word (the shim is silent).
  local sub
  for sub in teams keys; do
    [[ -d "$d/$sub" && ! -L "$d/$sub" ]] || continue
    _sp_reach_fix "$d/$sub" rx; r=$?
    (( r == 0 )) && fixed+=("$d/$sub (now $(_sp_mode "$d/$sub") $(_sp_owner "$d/$sub"):$(_sp_file_group "$d/$sub"))")
    (( r == 2 )) && rc=1
  done
  SP_REACH=${#fixed[@]}
  (( SP_REACH == 0 )) || printf 'connectors reach (DIVE-10050): reopened to group %s so every agent can read its tool keys: %s\n' \
    "$(_sp_shared_group)" "${fixed[*]}"
  (( rc == 0 )) || warn "could not reopen $d to group $(_sp_shared_group); agents cannot read the tool keys in $f (DIVE-10050)"
  return "$rc"
}

# ── DIVE-12039: a key only the agents the owner named can use ───────────────
#   keys/<KEY>.sh      640 root:root, one `export KEY='v'` line, one ACL per reader
#   keys/<KEY>.d/<KEY> the same, for a key that is a file ($KEY_FILE names it)
#   keys/readers.json  640 root:claude, {"<KEY>": ["<agent>", ...]}: names only
# The file existing is what makes a key limited; readers.json says to whom. The
# ACLs are derived from it, on every write and on every posture pass, so nothing
# that resets a mode or an ACL can widen a key or lock its readers out for long.
_key_dir()          { printf '%s/keys' "$(_sp_connectors_dir)"; }
_key_file()         { printf '%s/%s.sh' "$(_key_dir)" "$1"; }
_key_readers_file() { printf '%s/readers.json' "$(_key_dir)"; }
_key_named()        { [[ -f "$(_key_file "$1")" ]]; }
# _key_readers <KEY> — its named agents, one per line; rc 1 when the list cannot be read.
_key_readers() {
  jq -er --arg k "$1" '(.[$k] // []) | if type == "array" then "ok", .[] else error("shape") end' \
    "$(_key_readers_file)" 2>/dev/null | { IFS= read -r _ && cat; }
}
# _key_readers_store <jq filter> [jq args...] — rewrite the list, atomically.
_key_readers_store() {
  local filter="$1" f tmp cur='{}'; shift
  f=$(_key_readers_file)
  if [[ -e "$f" ]]; then
    cur=$(jq -ce 'select(type == "object")' "$f" 2>/dev/null) \
      || { warn "$f does not read as a list of who can use each key; nothing was changed"; return 1; }
  fi
  tmp=$(umask 077; mktemp "$f.XXXXXX") || return 1
  jq -c "$@" "$filter" <<<"$cur" >"$tmp" || { unlink "$tmp"; return 1; }
  chown root:"$(_sp_shared_group)" "$tmp" 2>/dev/null || true
  chmod 640 "$tmp" || { unlink "$tmp"; return 1; }
  mv -f "$tmp" "$f"
}
# key_readers_forget_agent <agent> — it left the box: a later agent of the same
# name must not inherit its keys.
key_readers_forget_agent() {
  [[ -f "$(_key_readers_file)" ]] || return 0
  _key_readers_store 'map_values(map(select(. != $a)))' --arg a "$1" || return 1
  key_readers_reconcile
}
# key_readers_reconcile — root. Re-derives every limited key's ACLs from the
# list where they differ (a stat and a getfacl per key when nothing does).
key_readers_reconcile() {
  local d f k want have m n=0
  d=$(_key_dir)
  [[ -d "$d" && ! -L "$d" ]] || return 0
  command -v getfacl >/dev/null 2>&1 || return 0
  declare -F _scoped_key_grant >/dev/null || return 0
  _sp_reach_fix "$(_key_readers_file)" r || true
  for f in "$d"/*.sh; do
    [[ -f "$f" && ! -L "$f" ]] || continue
    k="${f##*/}"; k="${k%.sh}"
    want=$(_key_readers "$k") || { warn "cannot read who may use $k ($(_key_readers_file)); its readers were left as they are"; continue; }
    want=$(while IFS= read -r m; do [[ -n "$m" ]] && _sp_user_exists "agent-$m" && printf 'agent-%s\n' "$m"; done <<<"$want" | sort)
    have=$(getfacl -cp "$f" 2>/dev/null | sed -nE 's/^user:([^:]+):r.*/\1/p; s/^(group:[^:]+):r.*/\1/p' | sort)
    [[ "$want" == "$have" && "$(_sp_mode "$f")" == 640 && "$(_sp_file_group "$f")" == root ]] && continue
    _scoped_key_grant "$f" root "$k" < <(_key_readers "$k"); n=$((n+1))
  done
  (( n == 0 )) || printf 'key readers (DIVE-12039): %d key(s) set back to the agents the owner chose\n' "$n"
}

# connectors_reach_blocker <path> — as the CALLER: the first path component
# that stops this process reading <path> (a dir it cannot enter, or the file
# itself), with its mode and owner. Empty when <path> is readable or absent.
connectors_reach_blocker() {
  local f="$1" p="" part rest
  [[ -r "$f" ]] && return 0
  rest="${f#/}"
  while [[ -n "$rest" ]]; do
    part="${rest%%/*}"; [[ "$rest" == */* ]] && rest="${rest#*/}" || rest=""
    p+="/$part"
    if [[ -n "$rest" ]]; then
      [[ -d "$p" ]] || return 0
      [[ -x "$p" ]] || { printf '%s' "$p"; return 0; }
    else
      [[ -e "$p" ]] || return 0
      printf '%s' "$p"; return 0
    fi
  done
}

# ---- DIVE-11063: /proc hidepid -----------------------------------------------
# A seat sees only its own processes in /proc (hidepid=invisible), so another
# user's command line, environment and open files are not readable to it. Group
# PROC_GROUP is exempt: claude, the admin seats (the same tier as the secrets
# group) and polkitd, which reads a caller's /proc entry to authorise it. Root
# sees everything either way, and every fleet scan (heartbeat, supervisor, reap,
# agent rm/switch, doctor's seat checks) runs as root.
#
# Mounted live (remount) and in /etc/fstab, so a reboot keeps it. A box can opt
# out with `off` in /etc/5dive/proc-hidepid: the reconcile then takes its own
# fstab line out and remounts /proc with hidepid=0. Group membership reaches a
# running seat at its next restart, as every group change does.
PROC_GROUP="${FIVEDIVE_PROC_GROUP:-5dive-proc}"
PROC_FSTAB_TAG="# 5dive: /proc hidepid (DIVE-11063)"
_ph_fstab()       { printf '%s' "${PROC_FSTAB:-/etc/fstab}"; }
_ph_mounts()      { printf '%s' "${PROC_MOUNTS:-/proc/self/mounts}"; }
_ph_off_file()    { printf '%s' "${PROC_HIDEPID_FILE:-/etc/5dive/proc-hidepid}"; }
_ph_gid()         { getent group "$1" 2>/dev/null | awk -F: '{print $3}'; }
_ph_remount()     { mount -o "remount,$1" /proc >/dev/null 2>&1; }
_ph_off()         { [[ "$(tr -d '[:space:]' 2>/dev/null < "$(_ph_off_file)")" == off ]]; }

# The live /proc options, comma-separated, or empty.
_ph_live_opts() {
  awk '$2 == "/proc" && $3 == "proc" {o = $4} END {print o}' "$(_ph_mounts)" 2>/dev/null
}
# Is <opts> hidepid=invisible (or 2, its older name) with gid=<gid>?
_ph_opts_ok() {
  local opts=",$1," gid="$2"
  [[ "$opts" == *,hidepid=invisible,* || "$opts" == *,hidepid=2,* ]] && [[ "$opts" == *,gid="$gid",* ]]
}
_ph_hidden() {  # <opts>: any hidepid other than 0/off
  local opts=",$1,"
  [[ "$opts" == *,hidepid=* && "$opts" != *,hidepid=0,* && "$opts" != *,hidepid=off,* ]]
}

# Rewrite fstab: drop every /proc line, add <line> (empty: add none). rc 0 when
# the file changed, 1 when it already said that, 2 when it could not be written.
_ph_fstab_set() {
  local want="$1" f tmp cur next
  f=$(_ph_fstab)
  cur=$(cat "$f" 2>/dev/null) || cur=""
  next=$(awk -v tag="$PROC_FSTAB_TAG" '$0 == tag {next} /^[[:space:]]*#/ || NF < 3 {print; next} $2 == "/proc" {next} {print}' <<<"$cur")
  [[ -z "$want" ]] || next+=$'\n'"$PROC_FSTAB_TAG"$'\n'"$want"
  next=$(sed '/./,$!d' <<<"$next")
  [[ "$next" != "$cur" ]] || return 1
  tmp="$f.5dive-tmp.$$"
  { printf '%s\n' "$next" > "$tmp" && chmod --reference="$f" "$tmp" 2>/dev/null; mv -f "$tmp" "$f"; } || { rm -f "$tmp"; return 2; }
  return 0
}

# proc_hide_reconcile [--quiet] [<registry json>] — idempotent, root. Prints a
# line when it changed something (always without --quiet). Sets PH_STATE to
# on | off | unsupported | failed.
proc_hide_reconcile() {
  local quiet=0 reg="" gid live name iso changed=() want rc=0
  [[ "${1:-}" == --quiet ]] && { quiet=1; shift; }
  reg="${1:-}"
  # Harnesses that run the whole posture pass as root (CI's root-arms job) set
  # this, so a test never remounts the runner's /proc or edits its fstab.
  [[ "${FIVEDIVE_PROC_HIDEPID:-}" != skip ]] || { PH_STATE=skipped; return 0; }
  PH_STATE=failed
  live=$(_ph_live_opts)
  [[ -n "$live" ]] || { PH_STATE=unsupported; (( quiet )) || printf 'proc hidepid (DIVE-11063): no /proc mount to change here\n'; return 0; }

  if _ph_off; then
    PH_STATE=off
    _ph_fstab_set ""; (( $? == 0 )) && changed+=("fstab line removed")
    if _ph_hidden "$live"; then
      _ph_remount "hidepid=0" && changed+=("/proc remounted hidepid=0") || rc=1
    fi
  else
    if ! _sp_group_exists "$PROC_GROUP"; then
      _sp_groupadd "$PROC_GROUP" && _sp_group_exists "$PROC_GROUP" \
        || { (( quiet )) || warn "could not create group ${PROC_GROUP}; /proc left as it is (DIVE-11063)"; return 1; }
      changed+=("group $PROC_GROUP created")
    fi
    gid=$(_ph_gid "$PROC_GROUP")
    [[ "$gid" =~ ^[0-9]+$ ]] || { (( quiet )) || warn "no gid for group ${PROC_GROUP}; /proc left as it is (DIVE-11063)"; return 1; }
    # Members before the mount, so the exempt set can see the moment it lands.
    for name in claude polkitd; do
      _sp_user_exists "$name" && ! _sp_is_member "$name" "$PROC_GROUP" \
        && _sp_member_add "$name" "$PROC_GROUP" && changed+=("$name added")
    done
    [[ -n "$reg" ]] || reg=$(registry_read 2>/dev/null) || reg=""
    if [[ -n "$reg" ]]; then
      while IFS=$'\t' read -r name iso; do
        [[ -n "$name" ]] && _sp_user_exists "agent-${name}" || continue
        if [[ "$iso" == admin || "$iso" == beyond-admin ]]; then
          _sp_is_member "agent-${name}" "$PROC_GROUP" \
            || { _sp_member_add "agent-${name}" "$PROC_GROUP" && changed+=("agent-${name} added"); }
        elif _sp_is_member "agent-${name}" "$PROC_GROUP"; then
          _sp_member_del "agent-${name}" "$PROC_GROUP" && changed+=("agent-${name} dropped")
        fi
      done < <(jq -r '.agents // {} | to_entries[] | [.key, (.value.isolation // "standard")] | @tsv' <<<"$reg" 2>/dev/null)
    fi
    want="proc /proc proc defaults,nosuid,nodev,noexec,hidepid=invisible,gid=${gid} 0 0"
    _ph_fstab_set "$want"; case $? in 0) changed+=("fstab line written") ;; 2) rc=1 ;; esac
    if _ph_opts_ok "$live" "$gid"; then
      PH_STATE=on
    elif _ph_remount "hidepid=invisible,gid=${gid}" || _ph_remount "hidepid=2,gid=${gid}"; then
      PH_STATE=on; changed+=("/proc remounted hidepid=invisible,gid=${gid}")
    else
      rc=1
    fi
  fi
  if (( rc )); then
    (( quiet )) || warn "proc hidepid (DIVE-11063): could not apply on this box (/proc: ${live})"
  elif (( ! quiet )) || (( ${#changed[@]} > 0 )); then
    local IFS=';'
    printf 'proc hidepid (DIVE-11063): %s%s\n' "$PH_STATE" "${changed:+: ${changed[*]}}"
  fi
  return "$rc"
}

# proc_blind_to <user> — true when THIS process cannot see <user>'s processes
# (hidepid is on, we are not root, not <user>, not in the exempt group). A
# reader that would count <user>'s processes says "unknown", never "none".
proc_blind_to() {
  (( EUID == 0 )) && return 1
  [[ "$1" == "$(id -un 2>/dev/null)" ]] && return 1
  _ph_hidden "$(_ph_live_opts)" || return 1
  local gid gs; gid=$(_ph_gid "$PROC_GROUP")
  [[ -n "$gid" ]] || return 0
  gs=" $(id -G 2>/dev/null) "
  [[ "$gs" == *" $gid "* ]] && return 1
  return 0
}

# secrets_posture_reconcile [--quiet] [<registry json>] — idempotent, root.
# Prints one summary line unless --quiet; with --quiet it prints only when it
# changed something. Sets SP_MOVED / SP_ADDED / SP_DROPPED for callers.
secrets_posture_reconcile() {
  local quiet=0 reg="" g d f name iso
  [[ "${1:-}" == --quiet ]] && { quiet=1; shift; }
  reg="${1:-}"
  SP_MOVED=0 SP_ADDED=0 SP_DROPPED=0 SP_ACL=0
  g=$(secrets_group)
  if [[ "$g" == "$(_sp_shared_group)" ]]; then
    warn "could not create group ${SECRETS_GROUP}; every seat in group $(_sp_shared_group) can still read this box's keys (DIVE-5690)"
    return 1
  fi

  # Members. The registry decides tier; an unreadable registry removes nobody.
  if _sp_user_exists claude && ! _sp_is_member claude "$g"; then
    _sp_member_add claude "$g" && SP_ADDED=$((SP_ADDED + 1))
  fi
  [[ -n "$reg" ]] || reg=$(registry_read 2>/dev/null) || reg=""
  if [[ -n "$reg" ]]; then
    while IFS=$'\t' read -r name iso; do
      [[ -n "$name" ]] || continue
      _sp_user_exists "agent-${name}" || continue
      if [[ "$iso" == admin || "$iso" == beyond-admin ]]; then
        _sp_is_member "agent-${name}" "$g" && continue
        _sp_member_add "agent-${name}" "$g" && SP_ADDED=$((SP_ADDED + 1))
      else
        _sp_is_member "agent-${name}" "$g" || continue
        _sp_member_del "agent-${name}" "$g" && SP_DROPPED=$((SP_DROPPED + 1))
      fi
    done < <(jq -r '.agents // {} | to_entries[] | [.key, (.value.isolation // "standard")] | @tsv' <<<"$reg" 2>/dev/null)
  fi

  command -v setfacl >/dev/null 2>&1 \
    || (( quiet )) || warn "setfacl is not installed (package acl): a process already running as claude cannot read the moved keys until it restarts (DIVE-5690)"
  # Files. Only what still carries group `claude` moves, so a tick with nothing
  # to do costs one stat per file.
  d=$(_sp_connectors_dir)
  for f in "$d"/*; do
    [[ -f "$f" && ! -L "$f" ]] || continue
    [[ "$f" != "$d/tools.sh" ]] || continue
    [[ "$(_sp_file_group "$f")" == "$(_sp_shared_group)" ]] || continue
    secret_file_secure "$f" && SP_MOVED=$((SP_MOVED + 1))
  done
  # The dashboard key: root and claude only once the box has its own API key
  # (DIVE-11015); until then the claude-keys posture above, as before.
  f=$(_sp_connectord_env)
  if box_identity_file_secure "$f"; then
    SP_MOVED=$((SP_MOVED + 1))
  elif [[ -f "$f" && ! -L "$f" && "$(_sp_file_group "$f")" == "$(_sp_shared_group)" ]]; then
    secret_file_secure "$f" && SP_MOVED=$((SP_MOVED + 1))
  fi
  # Account logins. A moved one is re-read every tick: binding a seat to an
  # account, or moving it off one, changes who may read it without touching
  # the file.
  for f in "$(_sp_profiles_dir)"/*/combined.env; do
    [[ -f "$f" && ! -L "$f" ]] || continue
    case "$(_sp_file_group "$f")" in
      "$(_sp_shared_group)") secret_file_secure "$f" && SP_MOVED=$((SP_MOVED + 1)) ;;
      "$g") _sp_group_readable "$(_sp_mode "$f")" && _sp_profile_readers_sync "$f" ;;
    esac
  done
  # Vendor CLI logins inside each account (DIVE-5701), re-read every tick for
  # the same reason: a seat's binding or type changes without the file changing.
  for d in "$(_sp_profiles_dir)"/*/; do
    [[ -d "$d" && ! -L "${d%/}" ]] || continue
    d="${d%/}"
    profile_creds_secure "${d##*/}"
  done
  default_creds_secure

  # DIVE-10050: the dir every seat must enter to reach tools.sh (BASH_ENV).
  connectors_reach_reconcile || true
  key_readers_reconcile || true

  # DIVE-5805: here, so every root heartbeat tick and every install carries it
  # to every box, not only a box someone runs doctor on.
  JG_DROPPED=0
  journal_seats_drop \
    || warn "could not remove every seat from group ${JOURNAL_GROUP}: $(journal_seat_members | tr '\n' ' ')can still read every secret sudo has logged (DIVE-5805)"
  (( JG_DROPPED == 0 )) \
    || printf 'journal posture (DIVE-5805): %d seat(s) removed from group %s\n' "$JG_DROPPED" "$JOURNAL_GROUP"
  # DIVE-11063: /proc hidepid rides the same root pass (install + every tick).
  if (( quiet )); then proc_hide_reconcile --quiet "$reg" || true; else proc_hide_reconcile "$reg" || true; fi
  if (( ! quiet )) || (( SP_MOVED + SP_ADDED + SP_DROPPED + SP_ACL > 0 )); then
    printf 'secrets posture (DIVE-5690): %d file(s) moved to group %s, %d member(s) added, %d dropped, %d login reader(s) changed\n' \
      "$SP_MOVED" "$g" "$SP_ADDED" "$SP_DROPPED" "$SP_ACL"
  fi
  return 0
}

cmd_secrets_posture() {
  require_root "_secrets_posture"
  [[ $# -le 1 && ( $# -eq 0 || "$1" == --quiet ) ]] || fail "$E_USAGE" "usage: 5dive _secrets_posture [--quiet]"
  secrets_posture_reconcile "$@"
}

# box_identity_elevate <verb> [args...] — the box-identity verbs a standard seat
# still runs (partner hire, hire-link) re-run themselves as root through an
# exact-path NOPASSWD grant once connectord.env is closed to the seat. The token
# never reaches the seat. Returns (does nothing) when the seat can read the file,
# when there is no file, when already root, or when sudo does not grant this
# exact command (a sandboxed seat, a seat whose sudoers predate the grant): the
# verb's own refusal then answers as before. `sudo -l` asks first, so a missing
# grant never turns into a password prompt or a bare sudo error.
box_identity_elevate() {
  local f; f=$(_sp_connectord_env)
  (( EUID != 0 )) || return 0
  [[ -e "$f" ]] || return 0
  # DIVE-11015: an admin seat reads box-api.env, not connectord.env: no root.
  declare -F lazy_need >/dev/null && lazy_need _box_key_readable
  if declare -F _box_key_readable >/dev/null; then
    ! _box_key_readable "$f" || return 0
  else
    [[ ! -r "$f" ]] || return 0
  fi
  local -a cmd=(/usr/local/bin/5dive "$@")   # the exact path the grant names
  (( ${JSON_MODE:-0} )) && cmd+=(--json)
  sudo -n -l "${cmd[@]}" >/dev/null 2>&1 || return 0
  exec sudo -n "${cmd[@]}"
}
