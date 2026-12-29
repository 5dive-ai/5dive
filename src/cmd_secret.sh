# cmd_secret — box-side secret-write primitive (DIVE-930/932, secure credential drop).
#
# The single hardened, allowlisted write-path that lands a credential in the
# box's secret store. Shared by BOTH callers in the DIVE-919 chain:
#   - api (DIVE-930): execOnServer(userId, ['5dive','secret','write',KEY,
#     '--connector='..], {stdin: value})  -> the hosted /drop endpoint.
#   - telegram plugin (DIVE-932): `sudo -n 5dive secret write ...` locally, the
#     burn-after-read safety net for accidental plaintext.
#
# Hard invariants (Marcus ship-gates these hardest, spec:
# community/wiki/secure-credential-drop-link-spec.md):
#   - value crosses on STDIN ONLY, never argv  -> never in ps/process-table,
#     shell history, or the audit log (main.sh audits argv, which omits value).
#   - atomic write: temp file in the same dir + rename; no partial/torn file.
#   - idempotent key update: replace an existing `KEY=` line in place, never
#     blind-append a duplicate.
#   - file perms 600, owner root:claude (connectors dir is root-owned).
#   - value is NEVER echoed back, logged, or persisted anywhere but the target.
#   - a value never puts a newline into the .env. DIVE-5384: a multi-line value
#     (PEM key, service-account JSON) lands whole in its own file,
#     /etc/5dive/connectors/<connector>.d/<KEY> (600, value + one newline), and the
#     .env gets ONE line naming it: KEY_FILE=<that path>. The same shape as
#     GITHUB_APP_PRIVATE_KEY_FILE. A single-line value is written exactly as before.
#
# Target (gate answer DIVE-932, 2026-07-03): per-connector file
#   /etc/5dive/connectors/<connector>.env
# ties the secret to the connector that consumes it (matches the existing
# anthropic.env / expo.env layout).

# CONNECTORS_DIR is the hardcoded global from header.sh (/etc/5dive/connectors).
# Intentionally NOT env-overridable — a caller must not be able to redirect where
# a secret lands.
SECRET_WRITE_LOCK="/run/5dive-secret-write.lock"

_secret_usage() {
  cat >&2 <<'EOF'
5dive secret — box-side secret store (secure credential drop,)

  5dive secret link <TASK-N> [--ttl=<minutes>] [--again]
      Mint a one-time link for an open secret gate: https://secrets.<box>/<token>.
      The owner opens it, pastes, taps once; the value goes from their browser to
      this box only, lands as the gate's KEY, and clears the gate. Single use,
      expires in 30 min by default. Root-only. Returns once the page answers over
      a valid certificate (at most ~20s on a box's first link); --json carries
      ready:false if it did not in time (the link still works a moment later).
      An agent asking while a link for the gate is live (the gate's alert
      carries one) is refused, exit 3; --again mints another anyway.
      To get a key from an owner with no terminal, this is the link to send them.

  5dive secret write <KEY> --connector=<name> [--task=<TASK-N>]   (value on STDIN)
      Write/replace KEY in /etc/5dive/connectors/<name>.env. Atomic,
      idempotent, 600 root:claude. The value is read from stdin and never
      appears in argv, logs, or output. Root-only. With --task, a confirmed
      write clears that task's pending secret gate (secure-drop path).

      echo -n "$TOKEN" | sudo 5dive secret write OPENAI_API_KEY --connector=openai
      A value of several lines (a PEM key, JSON) is saved whole in
      /etc/5dive/connectors/<name>.d/<KEY>, and <name>.env gets KEY_FILE=<that path>.
      Run at a terminal with nothing piped, it asks for the value (hidden input).
      A key with several parts (X's four, AWS's id + secret) is one call:
      KEY=A,B,C, one line per key on stdin in that order, or one hidden prompt
      each. All are checked before any is written (DIVE-7184).
      An agent seat with no root runs the same line without sudo for
      --connector=tools: it may add a new key, or replace one it saved itself,
      never one the owner or another seat saved (DIVE-7168).
      --agents=a,b (instead of --connector) saves it for those agents only: they
      see $KEY from their next command, the others see nothing (a key file is
      fine: its path is $KEY_FILE). `5dive tool ls` shows who can use each key;
      `5dive tool grant|revoke` changes it. This does not stop an agent with full
      root, which can read any key on the server.
      --connector=tools is the one store every agent reads: the key lands in
      /etc/5dive/connectors/tools.sh and agents see $KEY from their next command
      (one line, no spaces or quotes); a key already limited to some agents stays
      limited. Every other connector file is root-only.
      --connector=team-<team> is for ONE team's agents (DIVE-10041): the key
      lands in /etc/5dive/connectors/teams/<team>.sh, which only that team's
      agents read (from their next command). <team> is a team import's name, or
      pack-<agent> for an agent and the helpers it hired. A login's name may end
      _LOGIN or _USER beside its _PASSWORD. A key that is a file (BigQuery's
      JSON, a PEM key) is saved whole, and the agents get its path as $KEY_FILE.
      An agent asks for one with
      task need --type=secret --connector=team.
      --connector=project-<app> is for an app's own variable (any name): the
      value lands as KEY=value in /home/claude/projects/<app>/.env.local when
      that file exists, else .env, written as the project folder's owner.

  5dive secret link --save=<name> [--pair | --card | --signature | --document] [--ttl=<minutes>]
      A one-time link for a SAVED login with no task, kept on this box for
      agents to type into a site (DIVE-6844). The name is lowercase letters,
      digits and dashes (github). --pair asks for a login, a password and an
      optional 2FA setup key in one page; --card for a card's number, expiry,
      security code and name on card, with a caution to use a separate virtual
      card with a low limit (any agent on the box can use it); --signature
      for the owner's signature, drawn on the page or traced from a photo,
      with the name (and a title) to print under it; --document for one
      file, a PDF or a photo (JPG, PNG, HEIC) of up to 20 MB: company papers,
      an ID, a contract, kept encrypted and used only after the owner's yes
      each time (5dive browser); without any, one value.
      A link for a
      name already saved replaces it and never shows the old value. Saved values
      are encrypted with this box's key, /etc/5dive/vault.key, which no export
      or copy carries: on a new box, save them again.
  5dive secret link --tool=<id> [--agents=a,b|all] [--ttl=<minutes>]
      A one-time link for a tool's key (DIVE-10569), the way the app adds one:
      the owner pastes it on this box's own page, never in the app, and it is
      saved as `5dive tool set <id>` saves it, for every agent. <id> is one of
      the tool catalog's (`5dive tool --help`). With --agents=a,b only those can
      use it; a link an AGENT asks for is for its own team unless it says so.
  5dive secret saved [ls] [--json]      each name, its login (a card: its last 4
                                        digits) and its last use; never a
                                        password, a card number or a value.
                                        Root-only.
  5dive secret saved rm <name>          forget one. Root-only.
      An agent uses one in the browser by name, without seeing it:
      5dive browser act <url> --steps='[{"op":"fill","selector":"…","saved":"<name>.password"}]'
      (<name>.login, <name>.password, or <name>.2fa, which types the current
      code; a card's <name>.number, <name>.exp (MM/YY), <name>.cvc and
      <name>.holder; a bare <name> is a one-value item)
      A signature is used only through a signing step the owner approves each
      time: 5dive browser sign-pdf <file.pdf> --with=<name> …, or an upload step
      with "saved":"<name>.image" on a signing page (both ask the owner first).

  5dive secret https [status | enable --via=5dive-app|ip|sslip|domain|auto [--host=<name>] | disable]
      A self-hosted box (no 5dive domain) has no https name for those links, so
      its FIRST `secret link` makes one by itself: the box's own free
      <name>.5dive.app (5dive.app names a server when it links), else a Let's
      Encrypt certificate for the box's public IP, else <ip>.sslip.io, served by
      Caddy on this box (ports 80 and 443). Nothing about a value passes through 5dive's servers. Behind
      NAT or closed ports neither works: point your own domain at the box and run
      `sudo 5dive secret https enable --via=domain --host=box.example.com`, or use
      `secret write` at a terminal. --via=auto keeps the name the box has, else
      takes those first-link steps. The same front serves the browser's login
      screen (/browser/viewer/). Root-only (status is not).
  5dive secret serve [--listen=127.0.0.1:3127]
      The page behind those links. Started on demand by `secret link`; exits by
      itself once no link is live. Root-only.
EOF
}

# valid env-var name: leading letter/underscore, then upper alnum/underscore.
# Restricting to this charset also makes it safe to interpolate into the
# `^KEY=` grep pattern below without regex-escaping.
_valid_env_key() { [[ "$1" =~ ^[A-Z_][A-Z0-9_]*$ ]]; }
# DIVE-7184: a gate's KEY may be several, comma-joined (A,B,C): one link, one
# box per key. Each must be a valid name, none twice, at most SECRET_KEYS_MAX.
SECRET_KEYS_MAX=8
_valid_env_keys() {
  local k seen=","
  [[ "$1" == *[!A-Z0-9_,]* || "$1" == ,* || "$1" == *, || "$1" == *,,* ]] && return 1
  local -a ks=(); IFS=, read -ra ks <<<"$1"
  (( ${#ks[@]} >= 1 && ${#ks[@]} <= SECRET_KEYS_MAX )) || return 1
  for k in "${ks[@]}"; do
    _valid_env_key "$k" && [[ "$seen" != *",$k,"* ]] || return 1
    seen+="$k,"
  done
}
# "A,B,C" -> "A, B and C", for a sentence an owner reads.
_secret_keys_words() {
  local s="${1//,/, }"
  [[ "$s" == *", "* ]] && s="${s%, *} and ${s##*, }"
  printf '%s' "$s"
}
# connector filename stem: lower alnum + dashes; no dots/slashes -> no path
# traversal, no hidden double-extension.
_valid_connector() { [[ "$1" =~ ^[a-z0-9][a-z0-9-]*$ ]]; }

# DIVE-5664: SECRET_PROJECTS_DIR and _secret_project_file live in lib/validation.sh
# (core), because `task need` checks the folder at filing too.

# _secret_project_put <file> <key> — value on stdin. Runs AS THE FOLDER OWNER, not
# root (see _secret_write): a symlink the owner planted can then only reach what
# the owner could already write. Keeps every other line and the file's mode; a
# new file is 640 (the app's group reads it). Atomic: temp file + rename.
# A file the owner cannot READ is refused, never replaced: the owner can still
# rename over it (a root-owned 600 .env.local after a `sudo tee`), and doing so
# would drop every other line in it (DIVE-5664, quinn).
_secret_project_put() {
  local f="$1" key="$2" value tmp rc=0
  value="$(cat)"
  [[ -L "$f" ]] && { echo "$f is a symlink; nothing was saved" >&2; return 3; }
  [[ -e "$f" && ! ( -f "$f" && -r "$f" ) ]] \
    && { echo "$f is not a file $(id -un) can read, so its other lines cannot be kept; nothing was saved" >&2; return 3; }
  tmp="$(mktemp "${f}.XXXXXX")" || return 1
  chmod 600 "$tmp"
  # grep -v exits 1 when nothing is left (the file held only this key); 2 is a
  # read error, and writing on would replace the file with the lines it lost.
  if [[ -f "$f" ]]; then
    grep -vE "^(export[[:space:]]+)?${key}=" "$f" > "$tmp" || rc=$?
    (( rc <= 1 )) || { rm -f "$tmp"; echo "could not read $f (grep rc $rc); nothing was saved" >&2; return 1; }
  fi
  printf '%s=%s\n' "$key" "$value" >> "$tmp" || { rm -f "$tmp"; return 1; }
  # The mode last, once the content is in: a read-only mode copied first would
  # stop the append itself.
  if [[ -f "$f" ]]; then chmod --reference="$f" "$tmp"; else chmod 640 "$tmp"; fi \
    || { rm -f "$tmp"; return 1; }
  mv -f "$tmp" "$f" || { rm -f "$tmp"; return 1; }
}

# _secret_project_gitignore <env-file> — DIVE-10644 (box report 212123121013):
# the key landed in <app>/.env with no ignore rule, one `git add -A` from a
# commit. Runs AS THE FOLDER OWNER, like the put. Adds `/<name>` to the folder's
# own .gitignore only when the folder is inside a git work tree AND no ignore
# rule already covers the file (--no-index: a rule counts even for a tracked
# file), so a second write, an app whose template ignores .env*, and a folder
# that is not a repo change nothing. A git that refuses the folder (another
# user's repo, git not installed) reads as "not a repo".
_secret_project_gitignore() {
  local f="$1" d base gi
  d="${f%/*}"; base="${f##*/}"; gi="$d/.gitignore"
  command -v git >/dev/null 2>&1 || return 0
  [[ "$(git -C "$d" rev-parse --is-inside-work-tree 2>/dev/null)" == true ]] || return 0
  git -C "$d" check-ignore -q --no-index -- "$base" 2>/dev/null && return 0
  [[ -L "$gi" ]] && { echo "$gi is a symlink; left alone" >&2; return 3; }
  # A last line with no newline would glue our rule onto it.
  if [[ -s "$gi" && -n "$(tail -c1 "$gi")" ]]; then printf '\n' >> "$gi" || return 1; fi
  printf '/%s\n' "$base" >> "$gi"
}

cmd_secret() {
  [[ $# -gt 0 ]] || { _secret_usage; mark_reported; exit "$E_USAGE"; }
  local sub="$1"; shift
  case "$sub" in
    write) _secret_write "$@" ;;
    # DIVE-5319: the box-served drop link (src/cmd_secret_drop.sh).
    link)    _secret_link "$@" ;;
    saved)   _secret_saved "$@" ;;   # DIVE-6844
    _reveal) _secret_reveal "$@" ;;  # DIVE-6973: the browser's root hop
    serve)   _secret_serve "$@" ;;
    _peek)   _secret_drop_peek "$@" ;;
    _redeem) _secret_drop_redeem "$@" ;;
    _prewarm) _secret_drop_prewarm "$@" ;;   # DIVE-5372: install.sh
    https)   _secret_https "$@" ;;   # DIVE-7113: https on a self-hosted box
    -h|--help|help) _secret_usage ;;
    *) fail "$E_USAGE" "unknown secret command: $sub (write|link|saved|https|serve)" ;;
  esac
}

# ---- DIVE-6844 / DIVE-6973: the saved store (the owner's Vault) -------------
#
# A login or a detail the owner saves once for agents to type into a site. It is
# one more secret in the store, no new kind: lines in
# /etc/5dive/connectors/saved.env, 600 root, which no agent seat can read (unlike
# tools.sh, which every agent loads). The owner adds or rewrites one through the
# one-time link (`secret link --save=<name> [--pair]`, value phone -> box, never
# through the API), the app lists the NAMES (`secret saved ls`) and removes one
# (`saved rm`). Nothing here ever prints a password, a 2FA key or a one-value
# item. An agent uses one by name in a browser act; the browser's root hop asks
# `secret _reveal` for it and types it in (5dive-browser, DIVE-6844/6973).
#
# DIVE-6973, the item shapes (`__` cannot come from a name: names forbid `--`):
#   one value   KEY=v2:<b64>                       (DIVE-6844's items, unchanged)
#   a pair      KEY__LOGIN=v2:… KEY__PASSWORD=v2:… [KEY__2FA=v2:<base32 seed>]
#   a card      KEY__NUMBER=v2:… KEY__EXP=v2:<MM/YY> KEY__CVC=v2:… [KEY__HOLDER=v2:…]
# Saving one shape under a name drops the others, so a name is one item.
# DIVE-7381, a card (lodar 10-31 "just put caution when user inputs the card"):
# the page asks for a separate low-limit virtual card, because any agent on the
# box can use it and the limit is the guard. Unlike a login, a card is NOT bound
# to the site of its first use (5dive-browser): the point is paying at the next
# sign-up too. The guards are that limit and the browser's pay approval.
#
# DIVE-6973, encrypted at rest (lodar 03:24Z "can vault be encoded?"). Every
# value line is `v2:` + `openssl enc -aes-256-cbc -pbkdf2` under a per-box key,
# /etc/5dive/vault.key (400 root, 32 random bytes as hex, made on the first
# save). openssl reads the plaintext on STDIN and the key from its file, so no
# value and no key is ever on a command line; a value is decrypted only into a
# pipe or a shell variable, never a file. A plain line (a DIVE-6844 box) is
# encrypted in place the first time any saved verb runs as root.
# DIVE-7274, why v2: AES-CBC alone does not know its key. Under a wrong key
# openssl fails only on bad padding, and ~1 in 256 the padding comes out valid,
# so v1 answered garbage that the browser would type into a site. A v2 value
# encrypts SAVED_ENC_CHECK ahead of the plaintext and `_vault_dec` requires it
# back, so a wrong key is refused every time (no MAC: that would put the key on
# a command line). A v1 line is still read, behind a text check, and the same
# first root saved verb rewrites it as v2.
# WHAT IT IS NOT: a wall against root. Root can read vault.key, so an admin seat
# (the lead, anything with sudo) can decrypt. It keeps the values out of every
# copy of the file (a backup, a tar of /etc/5dive, a support paste); the
# separate-account tip on the save page is the guard against root.
#
# KEY EXCLUSION, and what a team copy does with the Vault (DIVE-6973, decided):
# nothing in this CLI tars or copies /etc/5dive. `agent export` (and the cloud
# move, which copies a team agent by agent) stages from a seat's home only, and
# its tripwire now refuses a stage holding vault.key or a saved.* file by name
# (_PACK_SECRET_FILE_RE, cmd_pack.sh). So the key NEVER travels, and the Vault
# does not move with a team: on a new box the owner saves his logins again (one
# link each). A saved.env carried over by hand without its key reads as names
# whose values `_reveal` refuses ("save it again"), never as garbage typed in.
SECRET_SAVED_CONNECTOR="saved"
SECRET_VAULT_KEY="/etc/5dive/vault.key"
SAVED_ENC_TAG="v2:"
SAVED_ENC_V1="v1:"
SAVED_ENC_CHECK="5DV2:"
# Every field an item can have, as the store spells it (KEY__<FIELD>).
SAVED_FIELDS="LOGIN|PASSWORD|2FA|NUMBER|EXP|CVC|HOLDER|IMAGE|SIGNER|TITLE|DOC"
_saved_name_ok() { [[ "$1" =~ ^[a-z][a-z0-9-]{0,39}$ && "$1" != *- && "$1" != *--* ]]; }
_saved_key() { local k="${1^^}"; printf '%s' "${k//-/_}"; }
_saved_name_of() { local n="${1,,}"; printf '%s' "${n//_/-}"; }
_saved_file() { printf '%s/%s.env' "$CONNECTORS_DIR" "$SECRET_SAVED_CONNECTOR"; }
# Which site each saved value is for: the browser binds one on first use
# (5dive-browser, 600 root). A new value or a remove frees it for its next site.
_saved_hosts_file() { printf '%s/%s.hosts' "$CONNECTORS_DIR" "$SECRET_SAVED_CONNECTOR"; }
# DIVE-6973: who used which item, when: `<name> <host> <agent> <utc>` per
# `_reveal`, 600 root, append-only. Never a value.
_saved_usage_file() { printf '%s/%s.usage' "$CONNECTORS_DIR" "$SECRET_SAVED_CONNECTOR"; }
_saved_unbind() {  # <KEY>
  local f tmp; f=$(_saved_hosts_file)
  [[ -f "$f" ]] && grep -qE "^${1}=" "$f" || return 0
  tmp="$(mktemp "${f}.XXXXXX")" || return 1
  chmod 600 "$tmp"
  grep -vE "^${1}=" "$f" > "$tmp" || true
  mv -f "$tmp" "$f"
}

# The secret-write lock every saved verb holds across read-modify-write.
_saved_lock() {
  exec 9>"$SECRET_WRITE_LOCK" || fail "$E_GENERIC" "cannot open secret-write lock"
  flock 9 || fail "$E_GENERIC" "cannot acquire secret-write lock"
}
_saved_unlock() { exec 9>&-; }

# The per-box key, made once (lock held). umask 077 from the first byte, 400
# root, renamed into place so a reader never sees half a key.
_vault_key_ensure() {
  local k="$SECRET_VAULT_KEY" tmp
  [[ -s "$k" ]] && return 0
  mkdir -p "$(dirname "$k")" || return 1
  tmp=$(umask 077; mktemp "${k}.XXXXXX") || return 1
  ( umask 077; openssl rand -hex 32 > "$tmp" ) 2>/dev/null || { rm -f "$tmp"; return 1; }
  [[ "$(wc -c < "$tmp")" -ge 64 ]] || { rm -f "$tmp"; return 1; }
  chown root:root "$tmp" 2>/dev/null || true
  chmod 400 "$tmp" && mv -f "$tmp" "$k" || { rm -f "$tmp"; return 1; }
}
# Plaintext on stdin -> `v2:<base64>` on stdout. The key is read from its file.
_vault_enc() {
  local c
  c=$( { printf '%s' "$SAVED_ENC_CHECK"; cat; } \
    | openssl enc -aes-256-cbc -pbkdf2 -iter 10000 -md sha256 -salt -a -A -pass "file:${SECRET_VAULT_KEY}" 2>/dev/null) \
    && [[ -n "$c" ]] || return 1
  printf '%s%s' "$SAVED_ENC_TAG" "$c"
}
# <base64> -> what it decrypts to under the box key, NUL read as \x01 (no real
# value holds a NUL, and bash would drop it with a warning). rc 1 = bad padding.
_vault_open() {
  ( set -o pipefail
    printf '%s' "$1" \
      | openssl enc -d -aes-256-cbc -pbkdf2 -iter 10000 -md sha256 -a -A -pass "file:${SECRET_VAULT_KEY}" 2>/dev/null \
      | tr '\0' '\1' )
}
# <v2:…> or <v1:…> -> the plaintext on stdout (a pipe or a $(…), never a file).
# rc 1 = not readable here (no key, another box's key, not a value line).
_vault_dec() {
  [[ -r "$SECRET_VAULT_KEY" ]] || return 1
  local p
  if [[ "$1" == "$SAVED_ENC_TAG"?* ]]; then
    p=$(_vault_open "${1#"$SAVED_ENC_TAG"}") && [[ "$p" == "$SAVED_ENC_CHECK"* ]] || return 1
    printf '%s' "${p#"$SAVED_ENC_CHECK"}"
  elif [[ "$1" == "$SAVED_ENC_V1"?* ]]; then
    # v1 carries no check, so a wrong key is caught by what it decrypts to: a
    # typed value is UTF-8 text, the garbage almost never is.
    p=$(_vault_open "${1#"$SAVED_ENC_V1"}") || return 1
    local LC_ALL=C ctl=$'[\x01-\x08\x0b\x0c\x0e-\x1f\x7f]'
    [[ "$p" != *$ctl* ]] || return 1
    printf '%s' "$p" | iconv -f UTF-8 -t UTF-8 >/dev/null 2>&1 || return 1
    printf '%s' "$p"
  else
    return 1
  fi
}

# rc 0 = the file still holds a value that is not v2 (in the clear, or v1).
_saved_has_plain() {
  [[ -f "$1" ]] || return 1
  awk -v t="$SAVED_ENC_TAG" '/^[A-Z][A-Z0-9_]*=/ && substr($0, index($0, "=") + 1, length(t)) != t { f = 1; exit }
    END { exit f ? 0 : 1 }' "$1"
}

# DIVE-6973 migration (lock held, root): encrypt every plain line in place, one
# rename. After it no value is in the file in the clear. DIVE-7274: a v1 line
# this box can read is rewritten as v2; one it cannot (another box's key) is
# kept as it is, and `_reveal` refuses it. Every other line is carried as it is.
_saved_migrate() {
  local f; f=$(_saved_file)
  _saved_has_plain "$f" || return 0
  _vault_key_ensure || fail "$E_GENERIC" "could not make the Vault key $SECRET_VAULT_KEY; nothing was changed"
  local tmp line enc mk val plain changed=0
  tmp=$(umask 077; mktemp "${f}.XXXXXX") || fail "$E_GENERIC" "mktemp failed"
  chmod 600 "$tmp"
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" =~ ^([A-Z][A-Z0-9_]*)=(.*)$ && "${BASH_REMATCH[2]}" != "$SAVED_ENC_TAG"* ]]; then
      mk="${BASH_REMATCH[1]}" val="${BASH_REMATCH[2]}"
      if [[ "$val" == "$SAVED_ENC_V1"* ]]; then
        plain=$(_vault_dec "$val") || { printf '%s\n' "$line" >> "$tmp"; continue; }
        enc=$(printf '%s' "$plain" | _vault_enc); plain=""
      else
        enc=$(printf '%s' "$val" | _vault_enc)
      fi
      [[ -n "$enc" ]] || { rm -f "$tmp"; fail "$E_GENERIC" "could not encrypt the saved store; nothing was changed"; }
      printf '%s=%s\n' "$mk" "$enc" >> "$tmp"; changed=1
    else
      printf '%s\n' "$line" >> "$tmp"
    fi
  done < "$f"
  val=""
  (( changed )) || { rm -f "$tmp"; return 0; }
  chown root:claude "$tmp" 2>/dev/null || true
  chmod 600 "$tmp"
  mv -f "$tmp" "$f"
}

# _saved_put <drop-ere> <KEY> <FIELD=value>... (lock held). Drops the lines the
# ERE names and writes each field encrypted, all in ONE rename, so an item is
# never half written. FIELD is empty for a one-value item ("=value"). The values
# are this function's arguments, in this process: they reach openssl on stdin.
_saved_put() {
  local drop="$1" key="$2"; shift 2
  local f tmp spec fld enc rc=0; f=$(_saved_file)
  _vault_key_ensure || return 1
  mkdir -p "$CONNECTORS_DIR"; chmod 750 "$CONNECTORS_DIR" 2>/dev/null || true
  tmp=$(umask 077; mktemp "${f}.XXXXXX") || return 1
  chmod 600 "$tmp"
  if [[ -f "$f" ]]; then
    grep -vE "$drop" "$f" > "$tmp" || rc=$?
    (( rc <= 1 )) || { rm -f "$tmp"; return 1; }
  fi
  for spec in "$@"; do
    fld="${spec%%=*}"
    enc=$(printf '%s' "${spec#*=}" | _vault_enc) || { rm -f "$tmp"; return 1; }
    printf '%s%s=%s\n' "$key" "${fld:+__$fld}" "$enc" >> "$tmp"
  done
  chown root:claude "$tmp" 2>/dev/null || true
  chmod 600 "$tmp"
  mv -f "$tmp" "$f"
  # DIVE-10699: a name is one item, so any other shape saved under it drops the
  # document's file too (a document's own write renames its file in first).
  local s doc=0; for s in "$@"; do [[ "$s" == DOC=* ]] && doc=1; done
  (( doc )) || rm -f -- "$(_saved_doc_file "$key")"
}

# An authenticator setup key, as the owner copies it (spaces, lower case, an
# otpauth:// link), down to its base32 seed. Empty output = not one.
_saved_2fa_seed() {
  local s="$1"
  [[ "$s" == otpauth://* && "$s" =~ [?\&]secret=([^\&]+) ]] && s="${BASH_REMATCH[1]}"
  s="${s^^}"; s="${s//[[:space:]-]/}"; s="${s//=/}"
  if [[ "$s" =~ ^[A-Z2-7]{16,128}$ ]]; then printf '%s' "$s"; fi
}

# DIVE-7381: card parts as the owner types them, down to what is stored. Empty
# output = refused. A number is 12-19 digits (spaces and dashes dropped) that
# pass the Luhn check, so a typo is caught here and not at a checkout.
_saved_card_number() {
  local n="${1//[[:space:]-]/}" i d sum=0 alt=0
  [[ "$n" =~ ^[0-9]{12,19}$ ]] || return 0
  for (( i=${#n}-1; i>=0; i-- )); do
    d=${n:i:1}
    if (( alt )); then d=$(( d * 2 )); (( d > 9 )) && d=$(( d - 9 )); fi
    sum=$(( sum + d )); alt=$(( !alt ))
  done
  (( sum % 10 == 0 )) && printf '%s' "$n"
  return 0
}
# MM/YY, M/YY, MM/YYYY, MM-YY, MM YY or MMYY -> MM/YY; a month that has passed is refused.
_saved_card_exp() {
  local e="${1//[[:space:]]/}" m y
  if [[ "$e" =~ ^([0-9]{1,2})[/-]([0-9]{2}|20[0-9]{2})$ ]]; then m="${BASH_REMATCH[1]}" y="${BASH_REMATCH[2]}"
  elif [[ "$e" =~ ^([0-9]{2})([0-9]{2})$ ]]; then m="${BASH_REMATCH[1]}" y="${BASH_REMATCH[2]}"
  else return 0; fi
  m=$(( 10#$m )); y=$(( 10#${y: -2} ))
  (( m >= 1 && m <= 12 )) || return 0
  (( (2000 + y) * 12 + m >= 10#$(date -u +%Y) * 12 + 10#$(date -u +%m) )) || return 0
  printf '%02d/%02d' "$m" "$y"
}
_saved_card_cvc() { [[ "$1" =~ ^[0-9]{3,4}$ ]] && printf '%s' "$1"; return 0; }
# One field of a card -> its stored form (HOLDER: one line of text, up to 100).
_saved_card_field() {  # <FIELD> <value>
  case "$1" in
    NUMBER) _saved_card_number "$2" ;;
    EXP)    _saved_card_exp "$2" ;;
    CVC)    _saved_card_cvc "$2" ;;
    HOLDER) local h="${2//[[:cntrl:]]/}"; h="${h#"${h%%[![:space:]]*}"}"; h="${h%"${h##*[![:space:]]}"}"
            (( ${#h} >= 1 && ${#h} <= 100 )) && printf '%s' "$h" ;;
  esac
  return 0
}

# DIVE-7381: a card item from the save page, on stdin: number, expiry, security
# code and the name on the card (may be empty), one per line. All of it or
# nothing, in one rename. rc 3 = refused.
_saved_write_card() {
  local key="$1" number="" exp="" cvc="" holder="" extra="" f spec
  IFS= read -r number || true
  IFS= read -r exp || true
  IFS= read -r cvc || true
  IFS= read -r holder || true
  IFS= read -r extra || true
  number="${number%$'\r'}"; exp="${exp%$'\r'}"; cvc="${cvc%$'\r'}"; holder="${holder%$'\r'}"
  [[ -z "$extra" ]] || return 3
  local specs=()
  for spec in "NUMBER=$number" "EXP=$exp" "CVC=$cvc"; do
    f=$(_saved_card_field "${spec%%=*}" "${spec#*=}")
    [[ -n "$f" ]] || { number="" cvc=""; return 3; }
    specs+=("${spec%%=*}=$f")
  done
  if [[ -n "$holder" ]]; then

    f=$(_saved_card_field HOLDER "$holder"); [[ -n "$f" ]] || return 3
    specs+=("HOLDER=$f")
  fi
  number="" cvc=""
  _saved_lock; _saved_migrate
  _saved_put "^${key}(__(${SAVED_FIELDS}))?=" "$key" "${specs[@]}" || { specs=(); _saved_unlock; return 1; }
  specs=()
  _saved_unbind "$key" || true
  _saved_unlock
}

# DIVE-10570: the owner's signature. A PNG (base64, one line), the name typed
# under it and an optional title (Director). The picture is checked to BE a PNG
# of a sane size before it is kept: the page draws or traces it, so anything else
# is a form from somewhere else. Empty output = refused.
SAVED_SIGNATURE_MAX_BYTES=262144
_saved_signature_png() {  # <base64> -> the same base64, when it is a usable PNG
  local b="${1//[[:space:]]/}" hex w h n
  b="${b#data:image/png;base64,}"
  [[ -n "$b" && "$b" =~ ^[A-Za-z0-9+/]+={0,2}$ ]] || return 0
  n=$(printf '%s' "$b" | base64 -d 2>/dev/null | wc -c) || return 0
  (( n >= 67 && n <= SAVED_SIGNATURE_MAX_BYTES )) || return 0
  # 8-byte PNG magic, then the IHDR chunk: its width and height (4 bytes each).
  hex=$(printf '%s' "$b" | base64 -d 2>/dev/null | head -c 24 | od -An -tx1 | tr -d ' \n')
  [[ "${hex:0:16}" == 89504e470d0a1a0a && "${hex:24:8}" == 49484452 ]] || return 0
  w=$(( 16#${hex:32:8} )); h=$(( 16#${hex:40:8} ))
  (( w >= 16 && w <= 2000 && h >= 8 && h <= 1000 )) || return 0
  printf '%s' "$b"
}
_saved_signature_text() {  # <value> -> one line of text, 1-100 characters
  local t="${1//[[:cntrl:]]/}"; t="${t#"${t%%[![:space:]]*}"}"; t="${t%"${t##*[![:space:]]}"}"
  (( ${#t} >= 1 && ${#t} <= 100 )) && printf '%s' "$t"
  return 0
}
# A signature item from the save page, on stdin: the picture, the name under it
# and the title (may be empty), one per line. All of it or nothing. A signature
# is not bound to a site: it is for whatever the owner approves signing. rc 3 =
# refused.
_saved_write_signature() {
  local key="$1" image="" signer="" title="" extra="" f
  IFS= read -r image || true
  IFS= read -r signer || true
  IFS= read -r title || true
  IFS= read -r extra || true
  image="${image%$'\r'}"; signer="${signer%$'\r'}"; title="${title%$'\r'}"
  [[ -z "$extra" ]] || return 3
  local specs=()
  f=$(_saved_signature_png "$image"); [[ -n "$f" ]] || { image=""; return 3; }
  specs+=("IMAGE=$f"); image="" f=""
  f=$(_saved_signature_text "$signer"); [[ -n "$f" ]] || { specs=(); return 3; }
  specs+=("SIGNER=$f")
  if [[ -n "${title//[[:space:]]/}" ]]; then
    f=$(_saved_signature_text "$title"); [[ -n "$f" ]] || { specs=(); return 3; }
    specs+=("TITLE=$f")
  fi
  _saved_lock; _saved_migrate
  _saved_put "^${key}(__(${SAVED_FIELDS}))?=" "$key" "${specs[@]}" || { specs=(); _saved_unlock; return 1; }
  specs=()
  _saved_unbind "$key" || true
  _saved_unlock
}

# DIVE-10699 (lodar 12-15 «can we also add documents to vault? like company
# papers / ids / contracts? … can it be done securely? maybe encrypted»): one
# file, a PDF or a photo (JPG, PNG, HEIC), up to 20 MB. Its bytes are encrypted
# under the same box key as every saved value (openssl enc, AES-256-CBC, PBKDF2,
# the key read from its file) into saved.docs/<KEY>.enc, 700/600 root, so no
# agent seat can read it. The item's one saved.env line, KEY__DOC, is a v2 value
# holding "<mime> <bytes> <sha256>": the sha256 is checked on every read, so a
# file under another box's key, or a changed one, is refused, never handed on.
# The plaintext is never written to disk here: the upload streams into openssl,
# and the checks read it back through a pipe.
# No per-document password, by decision (DIVE-10699 body): forgotten, the file
# is lost, and the browser asks the owner before each use anyway.
SAVED_DOC_MAX_BYTES=20971520
_saved_doc_dir() { printf '%s/%s.docs' "$CONNECTORS_DIR" "$SECRET_SAVED_CONNECTOR"; }
_saved_doc_file() { printf '%s/%s.enc' "$(_saved_doc_dir)" "$1"; }
_vault_file_enc() {  # stdin -> <out> (binary ciphertext)
  openssl enc -aes-256-cbc -pbkdf2 -iter 10000 -md sha256 -salt -pass "file:${SECRET_VAULT_KEY}" -out "$1" 2>/dev/null
}
_vault_file_dec() {  # <in> -> stdout (the plaintext, on a pipe)
  openssl enc -d -aes-256-cbc -pbkdf2 -iter 10000 -md sha256 -pass "file:${SECRET_VAULT_KEY}" -in "$1" 2>/dev/null
}
# The first 16 bytes as hex -> the file's type, or nothing (refused).
_saved_doc_mime() {
  local h="$1"
  case "$h" in
    255044462d*)        printf 'application/pdf' ;;           # %PDF-
    ffd8ff*)            printf 'image/jpeg' ;;
    89504e470d0a1a0a*)  printf 'image/png' ;;
    ????????6674797068656963*|????????6674797068656978*|????????667479706865696d*|????????6674797068656973*|\
    ????????6674797068657663*|????????667479706d696631*|????????667479706d736631*)
                        printf 'image/heic' ;;                # ftyp heic heix heim heis hevc mif1 msf1
  esac
}
_saved_doc_ext() { case "$1" in application/pdf) printf pdf ;; image/jpeg) printf jpg ;; image/png) printf png ;; image/heic) printf heic ;; *) printf bin ;; esac; }
# A document item from the save page: the file's bytes on stdin. rc 3 = refused
# (empty, over 20 MB, not a PDF/JPG/PNG/HEIC). All of it or nothing.
_saved_write_document() {
  local key="$1" dir tmp n sha hex mime
  _vault_key_ensure || return 1
  dir=$(_saved_doc_dir)
  ( umask 077; mkdir -p "$dir" ) || return 1
  chmod 700 "$dir" 2>/dev/null || true
  tmp=$(umask 077; mktemp "$dir/.up.XXXXXX") || return 1
  head -c "$((SAVED_DOC_MAX_BYTES + 1))" | _vault_file_enc "$tmp" || { rm -f "$tmp"; return 1; }
  n=$(_vault_file_dec "$tmp" | wc -c) || { rm -f "$tmp"; return 1; }
  (( n >= 1 && n <= SAVED_DOC_MAX_BYTES )) || { rm -f "$tmp"; return 3; }
  hex=$(_vault_file_dec "$tmp" | head -c 16 | od -An -tx1 | tr -d ' \n')
  mime=$(_saved_doc_mime "$hex"); [[ -n "$mime" ]] || { rm -f "$tmp"; return 3; }
  sha=$(_vault_file_dec "$tmp" | sha256sum | cut -d' ' -f1)
  [[ "$sha" =~ ^[0-9a-f]{64}$ ]] || { rm -f "$tmp"; return 1; }
  chmod 600 "$tmp"; chown root:root "$tmp" 2>/dev/null || true
  _saved_lock; _saved_migrate
  mv -f "$tmp" "$(_saved_doc_file "$key")" || { rm -f "$tmp"; _saved_unlock; return 1; }
  _saved_put "^${key}(__(${SAVED_FIELDS}))?=" "$key" "DOC=$mime $n $sha" \
    || { rm -f "$(_saved_doc_file "$key")"; _saved_unlock; return 1; }
  _saved_unbind "$key" || true
  _saved_unlock
}
# ROOT: a saved document's bytes as a data: URL on stdout, after its sha256 is
# checked against the item's line. rc 1 = unreadable here (no file, another
# box's key, changed). <KEY> <v2 value of KEY__DOC>
_saved_doc_data_url() {
  local key="$1" meta mime n sha f
  meta=$(_vault_dec "$2") || return 1
  read -r mime n sha <<<"$meta"
  [[ "$mime" =~ ^(application/pdf|image/(jpeg|png|heic))$ && "$sha" =~ ^[0-9a-f]{64}$ ]] || return 1
  f=$(_saved_doc_file "$key"); [[ -f "$f" && ! -L "$f" ]] || return 1
  [[ "$(_vault_file_dec "$f" | sha256sum | cut -d' ' -f1)" == "$sha" ]] || return 1
  printf 'data:%s;base64,' "$mime"
  _vault_file_dec "$f" | base64 -w0
}

# DIVE-6973: a pair item from the save page, on stdin: login, password and the
# 2FA setup key (may be empty), one per line. All of it or nothing; the host the
# name was bound to is freed (a new login may be for a new site). rc 3 = refused.
_saved_write_pair() {
  local key="$1" login="" password="" tfa="" extra="" seed=""
  IFS= read -r login || true
  IFS= read -r password || true
  IFS= read -r tfa || true
  IFS= read -r extra || true
  login="${login%$'\r'}"; password="${password%$'\r'}"; tfa="${tfa%$'\r'}"
  [[ -n "$login" && -n "$password" && -z "$extra" ]] || return 3
  local specs=("LOGIN=$login" "PASSWORD=$password")
  if [[ -n "$tfa" ]]; then
    seed=$(_saved_2fa_seed "$tfa"); [[ -n "$seed" ]] || return 3
    specs+=("2FA=$seed")
  fi
  _saved_lock; _saved_migrate
  _saved_put "^${key}(__(${SAVED_FIELDS}))?=" "$key" "${specs[@]}" || { _saved_unlock; return 1; }
  _saved_unbind "$key" || true
  _saved_unlock
}

# One record per item, sorted by name, fields joined by \x1f:
#   name, fields (comma list), login (decrypted, control chars dropped),
#   host, lastUsedAt, lastUsedBy, last4 (a card's, else empty).
# Never a password, a 2FA key, a one-value item's value, or a card's number
# (only its last 4 digits), expiry or code.
_saved_items() {
  local f; f=$(_saved_file)
  [[ -r "$f" ]] || return 0
  local -A one=() lg=() pw=() tf=() cn=() ce=() cc=() ch=() si=() dc=() host=() at=() by=()
  local line k base
  while IFS= read -r line; do
    [[ "$line" =~ ^([A-Z][A-Z0-9_]*)=(.*)$ ]] || continue
    k="${BASH_REMATCH[1]}"
    if [[ "$k" =~ ^(.+)__(${SAVED_FIELDS})$ ]]; then
      base="${BASH_REMATCH[1]}"
      case "${BASH_REMATCH[2]}" in
        LOGIN) lg[$base]="${line#*=}" ;; PASSWORD) pw[$base]=1 ;; 2FA) tf[$base]=1 ;;
        NUMBER) cn[$base]="${line#*=}" ;; EXP) ce[$base]=1 ;; CVC) cc[$base]=1 ;; HOLDER) ch[$base]=1 ;;
        IMAGE) si[$base]="${si[$base]:-}image" ;; SIGNER) si[$base]="${si[$base]:-}signer" ;; TITLE) si[$base]="${si[$base]:-}title" ;;
        DOC) dc[$base]=1 ;;
      esac
    else
      one[$k]=1
    fi
  done < "$f"
  local hf uf; hf=$(_saved_hosts_file); uf=$(_saved_usage_file)
  if [[ -r "$hf" ]]; then
    while IFS= read -r line; do
      [[ "$line" =~ ^([A-Z][A-Z0-9_]*)=(.+)$ ]] && host[${BASH_REMATCH[1]}]="${BASH_REMATCH[2]}"
    done < "$hf"
  fi
  if [[ -r "$uf" ]]; then
    local un uh ua ut
    while read -r un uh ua ut; do
      [[ -n "$ut" ]] || continue
      at[$un]="$ut"; by[$un]="$ua"
    done < "$uf"
  fi
  local keys name fields login last4
  keys=$(printf '%s\n' "${!one[@]}" "${!lg[@]}" "${!pw[@]}" "${!tf[@]}" "${!cn[@]}" "${!ce[@]}" "${!cc[@]}" "${!ch[@]}" "${!si[@]}" "${!dc[@]}" | sed '/^$/d' | sort -u)
  while IFS= read -r k; do
    [[ -n "$k" ]] || continue
    name=$(_saved_name_of "$k"); login="" last4=""
    if [[ -n "${dc[$k]+x}" ]]; then
      # DIVE-10699: a document is listed by its name only: never its type, size
      # or anything in it.
      fields="doc"
    elif [[ -n "${si[$k]+x}" ]]; then
      # DIVE-10570: a signature is listed by its name only: never the picture,
      # and not the name under it either.
      fields="image,signer"; [[ "${si[$k]}" == *title* ]] && fields+=",title"
    elif [[ -n "${cn[$k]+x}${ce[$k]+x}${cc[$k]+x}${ch[$k]+x}" ]]; then
      fields="number,exp,cvc"; [[ -n "${ch[$k]+x}" ]] && fields+=",holder"
      # The number is decrypted into this shell only, and only its last 4 leave.
      [[ -n "${cn[$k]+x}" ]] && last4=$(_vault_dec "${cn[$k]}") || last4=""
      [[ "$last4" =~ ^[0-9]{12,19}$ ]] && last4="${last4: -4}" || last4=""
    elif [[ -n "${lg[$k]+x}${pw[$k]+x}${tf[$k]+x}" ]]; then
      fields="login,password"; [[ -n "${tf[$k]+x}" ]] && fields+=",2fa"
      [[ -n "${lg[$k]+x}" ]] && login=$(_vault_dec "${lg[$k]}") || login=""
      login="${login//[[:cntrl:]]/}"
    else
      fields="value"
    fi
    printf '%s\x1f%s\x1f%s\x1f%s\x1f%s\x1f%s\x1f%s\n' "$name" "$fields" "$login" "${host[$k]:-}" "${at[$name]:-}" "${by[$name]:-}" "$last4"
  done <<<"$keys" | sort -t$'\x1f' -k1,1
}

# "2 hours ago" for an ISO-8601 UTC time.
_saved_ago() {
  local t now d
  t=$(date -u -d "$1" +%s 2>/dev/null) || { printf '%s' "$1"; return; }
  now=$(date -u +%s); d=$(( now - t ))
  if (( d < 60 )); then printf 'just now'
  elif (( d < 3600 )); then printf '%d min ago' $(( d / 60 ))
  elif (( d < 86400 )); then printf '%d h ago' $(( d / 3600 ))
  elif (( d < 172800 )); then printf 'yesterday'
  else printf '%d days ago' $(( d / 86400 )); fi
}

_secret_saved() {
  local sub="${1:-ls}"; [[ $# -gt 0 ]] && shift
  case "$sub" in
    ls|list)
      [[ $# -eq 0 ]] || fail "$E_USAGE" "usage: 5dive secret saved ls [--json]"
      require_root secret saved
      _saved_lock; _saved_migrate; _saved_unlock
      local recs; recs=$(_saved_items)
      # The records reach jq on a pipe, never as --arg: a login is not a secret,
      # but nothing read out of the store rides a command line.
      if (( JSON_MODE )); then
        printf '%s' "$recs" | jq -cRs '
          [split("\n")[] | select(length > 0) | split("\u001f")
           | {name: .[0], fields: (.[1] | split(",")),
              login: (if .[2] == "" then null else .[2] end),
              host: (if .[3] == "" then null else .[3] end),
              lastUsedAt: (if .[4] == "" then null else .[4] end),
              lastUsedBy: (if .[5] == "" then null else .[5] end),
              last4: (if (.[6] // "") == "" then null else .[6] end)}]
          | {ok: true, data: {names: map(.name), items: .}}'
      elif [[ -z "$recs" ]]; then
        echo "OK — (nothing saved)"
      else
        local n fl lo ho wa wb l4
        while IFS=$'\x1f' read -r n fl lo ho wa wb l4; do
          [[ -n "$l4" ]] && lo="card ending $l4"
          [[ ",$fl," == *,image,* ]] && lo="signature"
          [[ ",$fl," == *,doc,* ]] && lo="document"
          printf '%s%s, %s\n' "$n" "${lo:+ ($lo)}" \
            "$([[ -n "$wa" ]] && printf 'used by %s %s' "${wb:-an agent}" "$(_saved_ago "$wa")" || printf 'not used yet')"
        done <<<"$recs"
      fi ;;
    rm|remove)
      local name="${1:-}"
      [[ $# -eq 1 ]] || fail "$E_USAGE" "usage: 5dive secret saved rm <name>"
      _saved_name_ok "$name" || fail "$E_VALIDATION" "'$name' is not a saved name (lowercase letters, digits and dashes, starting with a letter)"
      require_root secret saved
      local f key tmp uf rc=0; f=$(_saved_file); key=$(_saved_key "$name"); uf=$(_saved_usage_file)
      _saved_lock; _saved_migrate
      [[ -f "$f" ]] && grep -qE "^${key}(__(${SAVED_FIELDS}))?=" "$f" || fail "$E_NOT_FOUND" "nothing is saved as $name"
      tmp="$(mktemp "${f}.XXXXXX")" || fail "$E_GENERIC" "mktemp failed"
      chmod 600 "$tmp"
      grep -vE "^${key}(__(${SAVED_FIELDS}))?=" "$f" > "$tmp" || rc=$?
      (( rc <= 1 )) || { rm -f "$tmp"; fail "$E_GENERIC" "could not read $f; nothing was removed"; }
      chown root:claude "$tmp" 2>/dev/null || true
      chmod 600 "$tmp"
      mv -f "$tmp" "$f"
      rm -f -- "$(_saved_doc_file "$key")"   # DIVE-10699: a document's file goes with it
      _saved_unbind "$key" || true
      # Its usage lines go with it: a new item under the name starts "not used yet".
      if [[ -f "$uf" ]]; then
        tmp="$(mktemp "${uf}.XXXXXX")" && chmod 600 "$tmp" \
          && { grep -v "^${name} " "$uf" > "$tmp" || true; } && mv -f "$tmp" "$uf"
      fi
      _saved_unlock
      ok "removed $name" '{removed: $n}' --arg n "$name" ;;
    *) fail "$E_USAGE" "usage: 5dive secret saved [ls] | rm <name>" ;;
  esac
}

# DIVE-6973: `secret _reveal --agent=<seat> --host=<host> <ref>...` (root,
# internal): the browser's root hop asks for what a fill types. ref = <name> (a
# one-value item) | <name>.login | <name>.password | <name>.2fa (the base32
# seed: the hop turns it into the current code, and only the code leaves root)
# | a card's <name>.number | .exp (MM/YY) | .cvc | .holder (DIVE-7381)
# | a signature's <name>.image (PNG, base64) | .signer | .title (DIVE-10570)
# | a document's <name>.doc (DIVE-10699): `data:<mime>;base64,<bytes>`, after its
#   sha256 is checked. The browser asks the owner before it asks for one.
# stdout: ONE JSON object {"<ref>": "<plaintext>"}, built on a pipe (never a
# --arg, which `ps` shows every seat). One usage line per distinct item name.
# A missing or unreadable ref: an error naming it on stderr, NOTHING on stdout
# and no usage line, whatever --json says.
_secret_reveal() {
  local agent="" host="" refs=() a
  local JSON_MODE=0   # an error here never reaches stdout, whatever --json says
  for a in "$@"; do
    case "$a" in
      --agent=*) agent="${a#*=}" ;;
      --host=*)  host="${a#*=}" ;;
      --json)    ;;
      --*)       fail "$E_USAGE" "unknown flag: $a" ;;
      *)         refs+=("$a") ;;
    esac
  done
  require_root secret _reveal
  (( ${#refs[@]} )) || fail "$E_USAGE" "usage: 5dive secret _reveal --agent=<seat> --host=<host> <name>[.login|.password|.2fa|.number|.exp|.cvc|.holder|.image|.signer|.title|.doc]..."
  [[ "$agent" =~ ^[a-z0-9][a-z0-9_.-]{0,63}$ ]] || fail "$E_USAGE" "--agent=<seat> is required (the seat the value is typed for)"
  [[ -z "$host" || "$host" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]{0,252})(:[0-9]{1,5})?$ ]] || fail "$E_VALIDATION" "--host '$host' is not a host name"
  local r name
  for r in "${refs[@]}"; do
    [[ "$r" =~ ^[a-z][a-z0-9-]{0,39}(\.(login|password|2fa|number|exp|cvc|holder|image|signer|title|doc))?$ ]] && _saved_name_ok "${r%%.*}" \
      || fail "$E_VALIDATION" "'$r' is not a saved name (<name>, <name>.login, <name>.password, <name>.2fa, a card's <name>.number, .exp, .cvc or .holder, a signature's <name>.image, .signer or .title, or a document's <name>.doc)"
  done
  _saved_lock; _saved_migrate
  local f; f=$(_saved_file)
  local -A enc=()
  local line
  if [[ -r "$f" ]]; then
    while IFS= read -r line; do
      [[ "$line" =~ ^([A-Z][A-Z0-9_]*)=(.*)$ ]] && enc[${BASH_REMATCH[1]}]="${BASH_REMATCH[2]}"
    done < "$f"
  fi
  local missing=() k fld
  local -a keys=()
  for r in "${refs[@]}"; do
    k=$(_saved_key "${r%%.*}")
    if [[ "$r" == *.* ]]; then fld="${r#*.}"; k+="__${fld^^}"; fi
    [[ -n "${enc[$k]+x}" ]] || missing+=("$r")
    keys+=("$k")
  done
  (( ${#missing[@]} == 0 )) || { _saved_unlock; fail "$E_NOT_FOUND" "nothing is saved as: ${missing[*]}"; }
  # Decrypt into this shell's memory first, so an unreadable ref is known before
  # anything is printed or logged.
  local -a vals=() unread=()
  local i v
  for i in "${!refs[@]}"; do
    if [[ "${refs[$i]}" == *.doc ]]; then
      v=$(_saved_doc_data_url "${keys[$i]%__DOC}" "${enc[${keys[$i]}]}") || { unread+=("${refs[$i]}"); continue; }
    else
      v=$(_vault_dec "${enc[${keys[$i]}]}") || { unread+=("${refs[$i]}"); continue; }
    fi
    vals[i]="$v"
  done
  v=""
  if (( ${#unread[@]} )); then
    vals=(); _saved_unlock
    fail "$E_CONFLICT" "cannot read ${unread[*]} on this box (saved under another Vault key, e.g. on another box); ask the owner to save it again"
  fi
  # Plaintext flows printf (a builtin, so no argv) -> a pipe -> jq's stdin.
  local json
  json=$(for i in "${!refs[@]}"; do printf '%s\0%s\0' "${refs[$i]}" "${vals[$i]}"; done \
    | jq -cRs 'split("\u0000") | .[:-1] as $a | reduce range(0; $a | length; 2) as $j ({}; .[$a[$j]] = $a[$j + 1])') \
    || { vals=(); _saved_unlock; fail "$E_GENERIC" "could not build the answer"; }
  vals=()
  local uf now; uf=$(_saved_usage_file); now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  ( umask 077; for name in $(printf '%s\n' "${refs[@]%%.*}" | sort -u); do
      printf '%s %s %s %s\n' "$name" "${host:--}" "$agent" "$now"
    done >> "$uf" ) || true
  chmod 600 "$uf" 2>/dev/null || true
  # Append-only, but bounded: past 2000 lines keep the newest 1000.
  if (( $(wc -l < "$uf" 2>/dev/null || echo 0) > 2000 )); then
    local ut; ut=$(mktemp "${uf}.XXXXXX") && chmod 600 "$ut" && tail -n 1000 "$uf" > "$ut" && mv -f "$ut" "$uf"
  fi
  _saved_unlock
  printf '%s\n' "$json"
}

# DIVE-7102: the ident of the one open secret gate naming <key> + <connector>.
# DIVE-7184: a gate asking for several keys names <key> when it is one of them;
# it then closes only once the last of them lands (task answer checks them all).
_secret_open_gate_for() { # <key> <connector>
  local rows
  declare -F db >/dev/null 2>&1 || return 1
  rows=$(db "SELECT ident FROM tasks WHERE need_type='secret' AND need_answered_at IS NULL
               AND instr(','||secret_key||',', $(sqlq ",$1,")) > 0 AND connector=$(sqlq "$2") ORDER BY id;" 2>/dev/null) || return 1
  [[ -n "$rows" && "$rows" != *$'\n'* ]] || return 1
  printf '%s' "$rows"
}

# DIVE-11117: a REWRITE keeps the readers the file already had. The write goes
# through a 600 root:claude temp file and a rename, so without this the rename
# replaced the old inode, its owner, its mode and its ACL with the temp file's.
# A rotated telegram-<seat>.env lost `user:<seat>:r` that way, and the seat's own
# gates then logged "no paired channel" though its bot was paired.
# Only an existing regular file is copied from: a NEW file stays 600 root:claude
# with no reader added (secret_file_secure, by design, adds none to a 600 file).
# World bits are never carried over: a secret file readable by everyone is a
# leak to close, not a posture to keep.
_secret_keep_posture() { # <existing target> <new temp file>
  local old="$1" new="$2"
  [[ -f "$old" && ! -L "$old" && -f "$new" ]] || return 0
  chown --reference="$old" "$new" 2>/dev/null || true
  chmod --reference="$old" "$new" 2>/dev/null || true
  if command -v getfacl >/dev/null 2>&1 && command -v setfacl >/dev/null 2>&1; then
    getfacl -p "$old" 2>/dev/null | setfacl --set-file=- "$new" 2>/dev/null || true
  fi
  chmod o-rwx "$new" 2>/dev/null || true
  return 0
}

_secret_write() {
  local key="" connector="" task="" agents=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --connector=*) connector="${1#*=}" ;;
      --connector)   connector="${2:-}"; shift ;;
      # DIVE-931: the originating secret gate. On a confirmed write we clear it
      # (equivalent to the "Provided" tap) — a secure drop IS the human providing
      # the credential. Optional: a plain `secret write` (no drop) omits it.
      --task=*)      task="${1#*=}" ;;
      --task)        task="${2:-}"; shift ;;
      # DIVE-12039: who can use it: named agents, or "all".
      --agents=*)    agents="${1#*=}"; [[ -n "$agents" ]] || fail "$E_USAGE" "--agents names who can use the key: --agents=<agent>[,<agent>...], or --agents=all" ;;
      --*)           fail "$E_USAGE" "unknown flag: $1" ;;
      *)             [[ -z "$key" ]] && key="$1" || fail "$E_USAGE" "unexpected argument: $1" ;;
    esac
    shift
  done

  if [[ -n "$agents" ]]; then
    [[ -z "$connector" || "$connector" == tools ]] \
      || fail "$E_USAGE" "--agents says who can use the key, so it goes without --connector=$connector"
    connector=tools
  fi
  # DIVE-7184: several keys at once (one gate's link, or the terminal line it prints).
  if [[ "$key" == *,* ]]; then
    _secret_write_many "$key" "$connector" "$task" "$agents"; return
  fi
  # DIVE-7168: a standard seat saves a key it made itself (tools only, a new
  # name or one it saved before) through its own grant; see _seat_secret_write.
  if [[ "$connector" == tools && -z "$task$agents" ]] && _seat_secret_eligible; then
    _seat_secret_cross "$key"
  fi
  require_root secret write
  [[ -n "$key" ]]       || fail "$E_USAGE" "usage: 5dive secret write <KEY> --connector=<name> (value on stdin)"
  [[ -n "$connector" ]] || fail "$E_USAGE" "--connector=<name> is required"
  _valid_env_key "$key"       || fail "$E_USAGE" "invalid KEY '$key' (env-var name: ^[A-Z_][A-Z0-9_]*\$)"
  _valid_connector "$connector" || fail "$E_USAGE" "invalid --connector '$connector' (^[a-z0-9][a-z0-9-]*\$)"
  # DIVE-12039: a gate filed with --agents names itself (agents-<task id>); the
  # list is on its row. From here on it is a tools key for those agents.
  local gconn="$connector"
  if [[ "$connector" == agents-* ]]; then
    agents=$(_secret_gate_agents "$connector") || fail "$E_NOT_FOUND" "$connector names no gate with a list of agents. Nothing was saved"
    connector=tools
  fi
  [[ -z "$agents" ]] || { _key_agents_resolve "$agents"; agents="$_KEY_AGENTS"; }
  # Before stdin is read: a refused name never asks for its value.
  if [[ "$connector" == tools ]] && _tools_var_reserved "$key"; then
    fail "$E_VALIDATION" "$key is not allowed for --connector=tools: every agent loads tools.sh, so it takes only a key name (ending _KEY, _TOKEN, _SECRET or _PASSWORD, and not a seat's own such as ANTHROPIC_API_KEY); anything else could override $key for every seat on the box. Use the tool's own variable name (e.g. ELEVENLABS_API_KEY), or --connector=project-<app> for one app's variable. Nothing was saved"
  fi
  # DIVE-10041: a team's login, readable by that team's agents only.
  if [[ "$connector" == team-* ]]; then
    _team_var_reserved "$key" \
      && fail "$E_VALIDATION" "$key is not allowed for --connector=$connector: every agent of the team loads that file, so it takes only a credential name (ending _KEY, _TOKEN, _SECRET, _PASSWORD, or _LOGIN/_USER for its login, and not a seat's own such as ANTHROPIC_API_KEY). Nothing was saved"
    _team_secret_team_ok "${connector#team-}" \
      || fail "$E_NOT_FOUND" "no team '${connector#team-}' on this box (a team import's name, or pack-<agent> for an agent and its helpers). Nothing was saved"
  fi
  local pfile=""
  if [[ "$connector" == project-* ]]; then
    pfile="$(_secret_project_file "$connector")" || fail "$E_VALIDATION" "--connector=$connector: $pfile. Nothing was saved"
  fi
  # DIVE-7102: on a self-hosted box the owner types the value on the self-host
  # page and the box's reporter writes it with no --task, so the gate that asked
  # for it would stay open and its agent would never hear. Close the ONE open
  # secret gate naming this exact key and connector; two or more stay as they are.
  if [[ -z "$task" ]] && box_is_chat_only; then
    task=$(_secret_open_gate_for "$key" "$connector") || task=""
  fi

  # Value on stdin ONLY, never argv. DIVE-5319: at a terminal (nothing piped) it
  # asks with hidden input, the fallback for a box no owner's browser can reach.
  local value
  if [[ -t 0 ]]; then
    printf 'Paste the value for %s (hidden), then Enter: ' "$key" >&2
    IFS= read -rs value || value=""
    printf '\n' >&2
  else
    value="$(cat)"
  fi
  # Strip a single trailing CR/LF pair left by echo / heredocs; preserve any
  # other bytes verbatim.
  value="${value%$'\n'}"; value="${value%$'\r'}"
  [[ -n "$value" ]] || fail "$E_USAGE" "empty secret on stdin — nothing to write"
  # An embedded newline must never reach the .env: it would smuggle `EVIL=...`
  # lines in. DIVE-5384: such a value goes whole into its own file instead, and
  # the .env names it with one line whose every byte we chose.
  local multi=0
  [[ "$value" == *$'\n'* ]] && multi=1
  # DIVE-6844: a saved value is typed into one field of a page, so it is one line.
  (( multi )) && [[ "$connector" == "$SECRET_SAVED_CONNECTOR" ]] \
    && fail "$E_VALIDATION" "a saved value is typed into one field, so it must be one line; nothing was saved"

  # DIVE-6973: the saved store is encrypted, one item per name (see above).
  # KEY is a one-value item, KEY__<FIELD> one field of a pair or a card; any
  # shape replaces the others, and a rewrite frees the name's site.
  if [[ "$connector" == "$SECRET_SAVED_CONNECTOR" ]]; then
    local sbase="$key" sfld="" sdrop action="created"
    if [[ "$key" =~ ^(.+)__(${SAVED_FIELDS})$ ]]; then
      sbase="${BASH_REMATCH[1]}"; sfld="${BASH_REMATCH[2]}"
      sdrop="^${sbase}(__${sfld})?="
    else
      sdrop="^${key}(__(${SAVED_FIELDS}))?="
    fi
    # DIVE-10699: a document is a file, saved only through its own page.
    [[ "$sfld" != DOC ]] || fail "$E_VALIDATION" "a document is saved through its page: 5dive secret link --save=${sbase,,} --document; nothing was saved"
    if [[ "$sfld" == 2FA ]]; then
      local sseed; sseed=$(_saved_2fa_seed "$value")
      [[ -n "$sseed" ]] || fail "$E_VALIDATION" "that is not a 2FA setup key (letters A-Z and digits 2-7, as the site shows it); nothing was saved"
      value="$sseed"
    fi
    if [[ "$sfld" =~ ^(NUMBER|EXP|CVC|HOLDER)$ ]]; then
      local scard; scard=$(_saved_card_field "$sfld" "$value")
      [[ -n "$scard" ]] || fail "$E_VALIDATION" "that is not a usable card ${sfld,,} (a number passes the card check, an expiry is MM/YY and not past, a code is 3 or 4 digits); nothing was saved"
      value="$scard"; scard=""
    fi
    local sf; sf=$(_saved_file)
    _saved_lock; _saved_migrate
    [[ -f "$sf" ]] && grep -qE "^${key}=" "$sf" && action="updated"
    _saved_put "$sdrop" "$sbase" "${sfld}=${value}" \
      || fail "$E_GENERIC" "could not write the saved store; nothing was saved"
    value=""
    _saved_unbind "$sbase" || true
    _saved_unlock
    _secret_write_done "$key" "$connector" "$action" "$sf" "the saved store (encrypted)" "$task"
    return 0
  fi

  # DIVE-5370: `--connector=tools` is the one store every agent reads: tools.sh,
  # loaded by each agent command through BASH_ENV (DIVE-5366). Every other
  # connector file below is 600 root, which no agent seat can read, so a key an
  # agent asks its owner for through a secret gate's link goes here instead.
  local action="created" where="${connector}.env"
  if [[ "$connector" == tools ]]; then
    [[ " $(_tool_set_vars | tr '\n' ' ') " == *" $key "* ]] && action="updated"
    _tool_put_var "$key" "$value" "$agents"
    # DIVE-7168: the owner's write makes it the owner's key; no seat may replace it.
    [[ -f "$SEAT_SECRET_WRITERS" ]] && _seat_secret_forget "$key"
    if [[ "$_KEY_AGENTS" == all ]]; then
      where="every agent's environment, as \$${key}"
      _secret_write_done "$key" "$gconn" "$action" "$TOOLS_ENV_FILE" "$where" "$task"
    else
      where="the environment of $(_key_words "$_KEY_AGENTS"), as \$${key}"
      _team_value_is_file "$value" && where+=" (a key file: its path is \$${key}_FILE)"
      _secret_write_done "$key" "$gconn" "$action" "$(_key_file "$key")" "$where" "$task"
    fi
    return 0
  fi

  if [[ "$connector" == team-* ]]; then
    local tkey="${connector#team-}" tf
    tf=$(_team_secret_file "$tkey")
    [[ -f "$tf" ]] && grep -qE "^export ${key}='" "$tf" && action="updated"
    if _team_value_is_file "$value"; then
      [[ -f "$tf" ]] && grep -qE "^export ${key}_FILE='" "$tf" && action="updated"
      _team_secret_put "$tkey" "$key" "$value"
      value=""
      _secret_write_done "$key" "$connector" "$action" "$tf" "team ${tkey}'s agents, as the file \$${key}_FILE names" "$task"
      return 0
    fi
    _team_secret_put "$tkey" "$key" "$value"
    value=""
    _secret_write_done "$key" "$connector" "$action" "$tf" "team ${tkey}'s agents' environment, as \$${key}" "$task"
    return 0
  fi

  # DIVE-5664: one app's env file. One line, bare KEY=value, so a value must be
  # one that dotenv, Next's $-expansion and a shell `source` all read the same:
  # no spaces, quotes, $, # or newline. Real API keys fit; anything else is refused
  # rather than written in a form one of those readers would change.
  if [[ -n "$pfile" ]]; then
    [[ "$value" =~ ^[A-Za-z0-9_./:+=@,~-]+$ ]] \
      || fail "$E_VALIDATION" "this value has a character a .env line cannot hold as written (space, quote, \$, # or a newline); nothing was saved — use --connector=<name> and set it in the app yourself"
    [[ -f "$pfile" ]] && grep -qE "^(export[[:space:]]+)?${key}=" "$pfile" 2>/dev/null && action="updated"
    local powner _prc=0
    powner="$(stat -c %U "$(dirname "$pfile")")"
    if [[ "$(id -un)" == "$powner" ]]; then
      printf '%s' "$value" | _secret_project_put "$pfile" "$key" || _prc=$?
    else
      printf '%s' "$value" | runuser -u "$powner" -- bash -c "$(declare -f _secret_project_put); _secret_project_put \"\$@\"" _ "$pfile" "$key" || _prc=$?
    fi
    (( _prc == 0 )) || fail "$E_GENERIC" "could not write $pfile as $powner (rc $_prc); nothing was saved"
    # DIVE-10644: keep it out of the app's git history. The value is saved
    # either way; a rule we could not add is said, never a failed save.
    local _gi_rc=0
    if [[ "$(id -un)" == "$powner" ]]; then
      _secret_project_gitignore "$pfile" || _gi_rc=$?
    else
      runuser -u "$powner" -- bash -c "$(declare -f _secret_project_gitignore); _secret_project_gitignore \"\$@\"" _ "$pfile" || _gi_rc=$?
    fi
    (( _gi_rc == 0 )) || warn "saved, but ${pfile##*/} could not be added to ${pfile%/*}/.gitignore (rc $_gi_rc); add it there so the key is never committed"
    _secret_write_done "$key" "$connector" "$action" "$pfile" "$pfile" "$task"
    return 0
  fi

  local target="${CONNECTORS_DIR}/${connector}.env"
  local vdir="${CONNECTORS_DIR}/${connector}.d"
  local vfile="${vdir}/${key}" pointer="${key}_FILE=${vdir}/${key}"
  mkdir -p "$CONNECTORS_DIR"; chmod 750 "$CONNECTORS_DIR" 2>/dev/null || true

  # Serialize concurrent writers (two keys into the same file must not lose an
  # update through read-modify-write interleaving). One global lock is plenty at
  # this volume. flock releases when fd 9 closes (process exit or the exec below).
  exec 9>"$SECRET_WRITE_LOCK" || fail "$E_GENERIC" "cannot open secret-write lock"
  flock 9 || fail "$E_GENERIC" "cannot acquire secret-write lock"

  if [[ -f "$target" ]]; then
    grep -qE "^${key}=" "$target" && action="updated"
    grep -qxF "$pointer" "$target" && action="updated"
    (( multi )) && grep -qE "^${key}_FILE=" "$target" && action="updated"
  fi

  if (( multi )); then
    # The value file first, so the .env never names a file that is not there.
    mkdir -p "$vdir"; chown root:claude "$vdir" 2>/dev/null || true; chmod 750 "$vdir" 2>/dev/null || true
    local vtmp; vtmp="$(mktemp "${vfile}.XXXXXX")" || fail "$E_GENERIC" "mktemp failed"
    chmod 600 "$vtmp"
    printf '%s\n' "$value" > "$vtmp"
    chown root:claude "$vtmp" 2>/dev/null || true
    chmod 600 "$vtmp"
    _secret_keep_posture "$vfile" "$vtmp"
    mv -f "$vtmp" "$vfile"
  fi

  # Temp file in the SAME dir so the final mv is a rename (atomic), never a
  # cross-filesystem copy. mktemp is 600 by default; set it explicitly anyway so
  # the secret is never briefly group/world-readable.
  local tmp; tmp="$(mktemp "${target}.XXXXXX")" || fail "$E_GENERIC" "mktemp failed"
  chmod 600 "$tmp"
  # Carry every OTHER key forward; drop the old line for this key (idempotent
  # replace), in either form. A single-line write drops only OUR pointer line, so
  # a key someone else named <KEY>_FILE survives it. `|| true`: grep -v exits 1
  # when the result is empty (file held only this key) — not an error under set -e.
  if [[ -f "$target" ]]; then
    if (( multi )); then
      grep -vE "^${key}(_FILE)?=" "$target" > "$tmp" || true
    else
      grep -vE "^${key}=" "$target" | grep -vxF "$pointer" > "$tmp" || true
    fi
  fi
  if (( multi )); then
    printf '%s\n' "$pointer" >> "$tmp"
  else
    printf '%s=%s\n' "$key" "$value" >> "$tmp"
  fi
  chown root:claude "$tmp" 2>/dev/null || true
  chmod 600 "$tmp"
  _secret_keep_posture "$target" "$tmp"
  mv -f "$tmp" "$target"
  # A single line replacing a multi-line value: the old file is no longer named.
  (( multi )) || rm -f "$vfile"
  exec 9>&-
  if (( multi )); then
    where="${connector}.d/${key}"
    _secret_write_done "$key" "$connector" "$action" "$target" "$where" "$task" "$vfile"
  else
    _secret_write_done "$key" "$connector" "$action" "$target" "$where" "$task"
  fi
}

# ---- DIVE-10041: a login the owner adds for ONE team ------------------------
#
# `--connector=tools` reaches every agent on the box, and every other connector
# file is root-only, so a login one of Felix's agents held was out of reach of
# his other agents until it went box-wide. A box can host more than one
# business, so the scope is the team, never the box (main's call):
#
#   /etc/5dive/connectors/teams/<key>.sh   640 root:team-<key>, `export KEY='v'`
#
# The connector is team-<key>. Its readers are the team's members (team_members,
# or a pack seat and its helpers, see cmd_pack_helpers.sh): the file's group is
# the team's own (the one its shared folder uses), plus a named ACL per member,
# because a seat already running does not pick up a new group until it
# restarts. The ACL is rebuilt from the member list on every write, every team
# import or hire (_team_handoff_ensure) and every `team leave`, so a leaver loses
# it. The agent's BASH_ENV shim sources every teams/*.sh this seat can read,
# after tools.sh, so a team's key wins over a box-wide one of the same name.
# A sandboxed seat cannot reach /etc/5dive at all and gets none (as tools.sh).
TEAM_SECRETS_DIR="${CONNECTORS_DIR}/teams"

# _secret_default_team <agent> — the team a key this agent asks for goes to
# (DIVE-12039): its own; pack-<lead> (itself and the helpers it hired) when it is
# in none, in several, or in one whose name no connector can hold.
_secret_default_team() {
  local me="$1" ks lead
  ks=$(_team_secret_keys_of "$me" 2>/dev/null | sed '/^$/d')
  if [[ -z "$ks" || "$ks" == *$'\n'* || ! "team-$ks" =~ ^[a-z0-9][a-z0-9-]{0,63}$ ]]; then
    lead=$(registry_read 2>/dev/null | jq -r --arg n "$me" '.agents[$n].helperOf // $n' 2>/dev/null)
    ks="${HELPER_FAMILY_PREFIX:-pack-}${lead:-$me}"
  fi
  printf '%s' "$ks"
}
# _secret_who <connector> — who will be able to use the key, in words an owner
# reads ("carol, bob"); empty when that is every agent, or not agents at all.
_secret_who() {
  case "$1" in
    agents-*) _secret_gate_agents "$1" | sed 's/,/, /g' ;;
    team-*) _team_secret_members "${1#team-}" | sed '/^$/d' | paste -sd, - | sed 's/,/, /g' ;;
  esac
}

# _secret_gate_agents <agents-<task id>> — who a gate filed with --agents is for
# (DIVE-12039), comma-separated; rc 1 when that row names nobody.
_secret_gate_agents() {
  local id="${1#agents-}" a
  [[ "$id" =~ ^[0-9]+$ ]] || return 1
  a=$(db "SELECT COALESCE(secret_agents,'') FROM tasks WHERE id=${id};" 2>/dev/null)
  # One that left since is dropped; the rest still get their key.
  a=$(_key_agents_filter "$a")
  [[ -n "$a" ]] || return 1
  printf '%s' "$a"
}
_team_secret_file() { printf '%s/%s.sh' "$TEAM_SECRETS_DIR" "$1"; }

# A team file takes the names tools.sh takes, plus the login half of a pair
# (ARCHIVE_LOGIN, ARCHIVE_USER, ARCHIVE_USERNAME) whose password name would pass.
_team_var_reserved() {
  case "$1" in
    ?*_LOGIN|?*_USER|?*_USERNAME) _tools_var_reserved "${1%_*}_PASSWORD"; return ;;
  esac
  _tools_var_reserved "$1"
}

# Who is in team <key>, one name per line.
_team_secret_members() {
  if declare -F _helper_team_members >/dev/null 2>&1; then
    _helper_team_members "$1"
  else
    db "SELECT agent FROM team_members WHERE team=$(sqlq "$1") ORDER BY rowid;" 2>/dev/null
  fi
}

# Does team <key> exist on this box (has at least one member)?
_team_secret_team_ok() { [[ -n "$(_team_secret_members "$1" | head -1)" ]]; }

# The teams <seat> may name with a bare --connector=team: its lead's teams (a
# helper shares its lead's), one key per line.
_team_secret_keys_of() {
  local seat="$1" lead
  lead=$(registry_read 2>/dev/null | jq -r --arg n "$seat" '.agents[$n].helperOf // $n' 2>/dev/null)
  [[ -n "$lead" ]] || lead="$seat"
  if declare -F _helper_team_keys >/dev/null 2>&1; then
    _helper_team_keys "$lead"
  else
    db "SELECT team FROM team_members WHERE agent=$(sqlq "$lead") ORDER BY rowid;" 2>/dev/null
  fi
}

# _team_secret_grant <key> — the team file's readers are exactly its members.
_team_secret_grant() {
  local key="$1" f grp
  f=$(_team_secret_file "$key")
  [[ -f "$f" && ! -L "$f" ]] || return 0
  grp=$(_team_handoff_group "$key")
  _sp_group_exists "$grp" || _sp_groupadd "$grp" || true
  _scoped_key_grant "$f" "$grp" "team '$key''s logins" < <(_team_secret_members "$key")
}

# _scoped_key_grant <file.sh> <group> <what> — the readers named on stdin (one
# agent per line) become the ONLY agents that read <file.sh> and its key files.
# Shared by the team store and the named-reader store (DIVE-12039).
_scoped_key_grant() {
  local f="$1" grp="$2" what="$3" m
  [[ -f "$f" && ! -L "$f" ]] || return 0
  # DIVE-11332: the team's key files and their folder get the same readers.
  local d="${f%.sh}.d" p; local -a ps=("$f")
  if [[ -d "$d" && ! -L "$d" ]]; then
    ps+=("$d")
    for p in "$d"/*; do [[ -f "$p" && ! -L "$p" ]] && ps+=("$p"); done
  fi
  for p in "${ps[@]}"; do
    chown "root:${grp}" "$p" 2>/dev/null || chown root:root "$p" 2>/dev/null || true
    if [[ -d "$p" ]]; then chmod 750 "$p" 2>/dev/null || true; else chmod 640 "$p" 2>/dev/null || true; fi
  done
  command -v setfacl >/dev/null 2>&1 || return 0
  for p in "${ps[@]}"; do setfacl -b "$p" 2>/dev/null || true; done
  while IFS= read -r m; do
    [[ -n "$m" ]] && _sp_user_exists "agent-${m}" || continue
    setfacl -m "u:agent-${m}:r" "$f" 2>/dev/null || warn "could not let $m read $what"
    for p in "${ps[@]:1}"; do
      if [[ -d "$p" ]]; then setfacl -m "u:agent-${m}:rx" "$p" 2>/dev/null || true
      else setfacl -m "u:agent-${m}:r" "$p" 2>/dev/null || warn "could not let $m read $what (the key file)"; fi
    done
  done
}

# _team_secret_put <key> <VAR> <value> — one line into the team's file.
_team_value_is_file() { [[ "$1" == *$'\n'* || "$1" == "{"* ]]; }
_team_secret_put() {
  local key="$1"
  _scoped_key_put "$(_team_secret_file "$key")" "team '$key''s logins" \
    "# 5dive team logins for team $key (DIVE-10041). Read by this team's agents only, through BASH_ENV." "$2" "$3"
  _team_secret_grant "$key"
}

# _scoped_key_put <file.sh> <what> <header line> <VAR> <value> — the line into a
# file only some agents read. It stays 600 root until the caller grants readers.
_scoped_key_put() {
  local f="$1" what="$2" header="$3" var="$4" value="$5" tmp vdir vfile="" vtmp="" dir="${1%/*}"
  vdir="${f%.sh}.d"
  # DIVE-11332: a key that is a FILE (BigQuery's service-account JSON, a PEM key)
  # has line breaks, spaces and quotes no export line can hold. It lands whole in
  # teams/<key>.d/<KEY>, same readers as the .sh, which names it as $<KEY>_FILE.
  if _team_value_is_file "$value"; then vfile="$vdir/$var"; fi
  [[ -n "$vfile" ]] || _tool_value_ok "$value" \
    || fail "$E_VALIDATION" "$var must be one line of printable characters, no spaces or quotes. Nothing was saved"
  [[ -d "$dir" ]] || install -d -m 750 -g claude "$dir" 2>/dev/null || mkdir -p "$dir"
  chmod 750 "$dir" 2>/dev/null || true
  [[ -L "$f" || -L "$vdir" ]] && fail "$E_GENERIC" "$f is a link; nothing was saved"
  exec 9>"$SECRET_WRITE_LOCK" || fail "$E_GENERIC" "cannot open secret-write lock"
  flock 9 || fail "$E_GENERIC" "cannot acquire secret-write lock"
  tmp=$(umask 077; mktemp "${f}.XXXXXX") || fail "$E_GENERIC" "could not stage $what"
  if [[ -n "$vfile" ]]; then
    # The key file first, so the .sh never names a file that is not there.
    { [[ -d "$vdir" ]] || mkdir -m 750 "$vdir"; } \
      && vtmp=$(umask 077; mktemp "$vdir/.${var}.XXXXXX") \
      && printf '%s\n' "$value" > "$vtmp" && mv -f "$vtmp" "$vfile" \
      || { unlink "$tmp" 2>/dev/null; [[ -z "$vtmp" ]] || unlink "$vtmp" 2>/dev/null; fail "$E_GENERIC" "could not save $what (the key file)"; }
  fi
  {
    if [[ -f "$f" ]]; then
      grep -vE "^export ${var}(_FILE)?=" "$f" || true
    else
      printf '%s\n' "$header"
    fi
    if [[ -n "$vfile" ]]; then printf "export %s_FILE='%s'\n" "$var" "$vfile"
    else printf "export %s='%s'\n" "$var" "$value"; fi
  } > "$tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" "$f" || { unlink "$tmp" 2>/dev/null; fail "$E_GENERIC" "could not save $what"; }
  # One line replacing a key file: the old file is no longer named.
  [[ -n "$vfile" || ! -f "$vdir/$var" ]] || unlink "$vdir/$var" 2>/dev/null || true
  exec 9>&-
}

# _scoped_key_drop <file.sh> <VAR> — forget VAR in one scoped file (its key file too).
_scoped_key_drop() {
  local f="$1" var="$2" tmp
  [[ -f "$f" && ! -L "$f" ]] || return 0
  exec 9>"$SECRET_WRITE_LOCK" || fail "$E_GENERIC" "cannot open secret-write lock"
  flock 9 || fail "$E_GENERIC" "cannot acquire secret-write lock"
  tmp=$(umask 077; mktemp "${f}.XXXXXX") || fail "$E_GENERIC" "could not stage $f"
  grep -vE "^export ${var}(_FILE)?=" "$f" > "$tmp" || true
  _secret_keep_posture "$f" "$tmp"
  mv -f "$tmp" "$f" || { unlink "$tmp" 2>/dev/null; fail "$E_GENERIC" "could not save $f"; }
  [[ ! -f "${f%.sh}.d/$var" || -L "${f%.sh}.d/$var" ]] || unlink "${f%.sh}.d/$var" 2>/dev/null || true
  exec 9>&-
}

# The tail both stores share: clear the gate, then report where the value is.
# ---- DIVE-7168: a seat saves a key it made ---------------------------------
#
# Under lodar's rule (10-28, "from now all browser does any job - human not
# needed") the browser seat makes the accounts and API keys a team needs. It
# could not keep one: `secret write` is root, and a standard seat's grant holds
# neither it nor the root CLI, so Clicker's CJ_API_KEY had to be read off the
# page a second time by the lead.
#
# One sudoers line, exact path, NO args (render_standard_sudoers), on the
# _self_account template. The key name and the value travel on stdin, the seat
# is derived from SUDO_UID, and only --connector=tools is reachable, under the
# same reserved-name rule as a root write. A seat may NOT replace a key it did
# not save: a name already in tools.sh that this seat did not write first is
# refused, so a seat can add a key to every agent's environment but can never
# swap the owner's (or another seat's) key for its own. Who saved what is kept
# in tools.writers (root 600, beside tools.sh). The value is never printed.
SEAT_SECRET_WRITERS="${CONNECTORS_DIR}/tools.writers"

_seat_secret_forget() {  # <key> — no seat saved it any more
  ( umask 077; awk -v k="$1" '$1 != k' "$SEAT_SECRET_WRITERS" > "$SEAT_SECRET_WRITERS.tmp" \
      && mv -f "$SEAT_SECRET_WRITERS.tmp" "$SEAT_SECRET_WRITERS" ) || warn "could not clear who saved $1"
}

_seat_secret_eligible() {
  _gate_is_root && return 1
  sudo -n -l /usr/local/bin/5dive _seat_secret >/dev/null 2>&1
}

# Caller half: validate what needs no root, read the value, cross, exit.
_seat_secret_cross() {
  local key="$1" value rc=0
  [[ -n "$key" ]] || fail "$E_USAGE" "usage: 5dive secret write <KEY> --connector=tools (value on stdin)"
  _valid_env_key "$key" || fail "$E_USAGE" "invalid KEY '$key' (env-var name: ^[A-Z_][A-Z0-9_]*\$)"
  if [[ -t 0 ]]; then
    printf 'Paste the value for %s (hidden), then Enter: ' "$key" >&2
    IFS= read -rs value || value=""
    printf '\n' >&2
  else
    value="$(cat)"
  fi
  printf '%s\0%s' "$key" "$value" | sudo -n /usr/local/bin/5dive _seat_secret || rc=$?
  value=""
  (( rc == 0 )) || mark_reported
  exit "$rc"
}

# Root half. Reached ONLY through the exact-path NOPASSWD grant (or by root).
cmd_seat_secret_write() {
  _gate_is_root || fail "$E_PERMISSION" "_seat_secret is a privileged internal primitive (reachable only through the exact-path NOPASSWD grant)."
  [[ $# -eq 0 ]] || fail "$E_USAGE" "_seat_secret takes no arguments (the key and value are read from stdin, the seat from the sudo caller)."
  local ruid="${SUDO_UID:-}" seat key value
  [[ "$ruid" =~ ^[0-9]+$ && "$ruid" != 0 ]] || fail "$E_AUTH_REQUIRED" "_seat_secret requires sudo from an agent seat."
  seat=$(_gate_uid_to_agent "$ruid")
  [[ -n "$seat" ]] || fail "$E_AUTH_REQUIRED" "_seat_secret caller uid ${ruid} is not an agent seat."
  IFS= read -r -d '' key || fail "$E_VALIDATION" "_seat_secret needs a key name, NUL-terminated, then the value on stdin."
  value="$(cat)"
  _seat_secret_put "$seat" "$key" "$value"
}

# The write itself, for <seat>. Split from the uid check so a harness can run it.
_seat_secret_put() {  # <seat> <key> <value>
  local seat="$1" key="$2" value="$3" action="created" prev=""
  _valid_env_key "$key" || fail "$E_USAGE" "invalid KEY '$key' (env-var name: ^[A-Z_][A-Z0-9_]*\$)"
  _tools_var_reserved "$key" \
    && fail "$E_VALIDATION" "$key is not allowed: every agent loads tools.sh, so it takes only a key name (ending _KEY, _TOKEN, _SECRET or _PASSWORD, and not a seat's own such as ANTHROPIC_API_KEY). Nothing was saved"
  value="${value%$'\n'}"; value="${value%$'\r'}"
  [[ -n "$value" ]] || fail "$E_USAGE" "empty secret on stdin — nothing to write"
  [[ "$value" != *$'\n'* ]] || fail "$E_VALIDATION" "$key must be one line. Nothing was saved"
  if [[ " $(_tool_set_vars | tr '\n' ' ') " == *" $key "* ]]; then
    [[ -f "$SEAT_SECRET_WRITERS" ]] && prev=$(awk -v k="$key" '$1 == k { w = $2 } END { print w }' "$SEAT_SECRET_WRITERS")
    [[ "$prev" == "$seat" ]] \
      || fail "$E_PERMISSION" "$key is already saved on this box by ${prev:-the owner}, so this agent cannot replace it. Save yours under another name, or ask the owner to replace it. Nothing was saved"
    action="updated"
  fi
  _tool_put_var "$key" "$value"
  value=""
  ( umask 077
    { [[ -f "$SEAT_SECRET_WRITERS" ]] && awk -v k="$key" '$1 != k' "$SEAT_SECRET_WRITERS"; printf '%s %s\n' "$key" "$seat"; } \
      > "$SEAT_SECRET_WRITERS.tmp" && mv -f "$SEAT_SECRET_WRITERS.tmp" "$SEAT_SECRET_WRITERS" ) \
    || warn "saved, but who saved $key was not recorded"
  _secret_write_done "$key" tools "$action" "$TOOLS_ENV_FILE" "every agent's environment, as \$${key} (saved by ${seat})" ""
}

# DIVE-7184: write several keys from one paste: one line per key on stdin, in
# order, or one hidden prompt each at a terminal. Every value is checked against
# its store's rule before the first is written, so a refusal saves nothing and
# the owner's retry is whole. Each key then goes through the one-key path above.
_secret_write_many() { # <K1,K2,...> <connector> <task> [<agents>]
  local keys="$1" connector="$2" task="$3" agents="${4:-}" k i
  require_root secret write
  _valid_env_keys "$keys" \
    || fail "$E_USAGE" "invalid KEY list '$keys' (up to $SECRET_KEYS_MAX env-var names, comma-separated, none twice)"
  _valid_connector "$connector" || fail "$E_USAGE" "invalid --connector '$connector' (^[a-z0-9][a-z0-9-]*\$)"
  [[ "$connector" == "$SECRET_SAVED_CONNECTOR" ]] \
    && fail "$E_USAGE" "a saved value is one name; for a login use: secret link --save=<name> --pair"
  local -a ks=() vals=(); IFS=, read -ra ks <<<"$keys"
  if [[ "$connector" == agents-* ]]; then
    agents=$(_secret_gate_agents "$connector") || fail "$E_NOT_FOUND" "$connector names no gate with a list of agents. Nothing was saved"
  fi
  [[ -z "$agents" ]] || _key_agents_resolve "$agents"
  if [[ "$connector" == tools || "$connector" == agents-* ]]; then
    for k in "${ks[@]}"; do
      _tools_var_reserved "$k" && fail "$E_VALIDATION" "$k is not allowed for --connector=tools (a tools key ends _KEY, _TOKEN, _SECRET or _PASSWORD and is not a seat's own). Nothing was saved"
    done
  fi
  if [[ "$connector" == project-* ]]; then
    local pfile; pfile="$(_secret_project_file "$connector")" || fail "$E_VALIDATION" "--connector=$connector: $pfile. Nothing was saved"
  fi
  # DIVE-10041: a team login (ARCHIVE_LOGIN,ARCHIVE_PASSWORD) is one call too.
  if [[ "$connector" == team-* ]]; then
    for k in "${ks[@]}"; do
      _team_var_reserved "$k" && fail "$E_VALIDATION" "$k is not allowed for --connector=$connector (a team key ends _KEY, _TOKEN, _SECRET, _PASSWORD, or _LOGIN/_USER for its login, and is not a seat's own). Nothing was saved"
    done
    _team_secret_team_ok "${connector#team-}" \
      || fail "$E_NOT_FOUND" "no team '${connector#team-}' on this box. Nothing was saved"
  fi
  local v
  if [[ -t 0 ]]; then
    for k in "${ks[@]}"; do
      printf 'Paste the value for %s (hidden), then Enter: ' "$k" >&2
      IFS= read -rs v || v=""
      printf '\n' >&2
      vals+=("$v")
    done
  else
    while IFS= read -r v || [[ -n "$v" ]]; do vals+=("${v%$'\r'}"); done
  fi
  v=""
  local got=${#vals[@]}
  (( got == ${#ks[@]} )) \
    || { vals=(); fail "$E_VALIDATION" "${keys} takes ${#ks[@]} values, one line each, got ${got}. Nothing was saved"; }
  for i in "${!ks[@]}"; do
    [[ -n "${vals[$i]}" ]] || { vals=(); fail "$E_VALIDATION" "${ks[$i]} is empty. Nothing was saved"; }
    case "$connector" in
      tools|team-*|agents-*) _tool_value_ok "${vals[$i]}" ;;
      project-*) [[ "${vals[$i]}" =~ ^[A-Za-z0-9_./:+=@,~-]+$ ]] ;;
      *) true ;;
    esac || { vals=(); fail "$E_VALIDATION" "${ks[$i]}: $(_secret_drop_rule "$connector") Nothing was saved"; }
  done
  for i in "${!ks[@]}"; do
    # printf is a builtin: the value never reaches an argv.
    local to="--connector=$connector"; [[ -z "$agents" ]] || to="--agents=$agents"
    printf '%s' "${vals[$i]}" | ( _secret_write "${ks[$i]}" "$to" ) >/dev/null 2>&1 \
      || { vals=(); fail "$E_GENERIC" "could not save ${ks[$i]}; $(( i )) of ${#ks[@]} were saved before it. Run the same command again"; }
  done
  vals=()
  local where="$connector"
  case "$connector" in
    tools|agents-*)
      where="every agent's environment"
      [[ -z "$agents" || "$agents" == all ]] || where="the environment of ${agents//,/, }" ;;
    team-*) where="team ${connector#team-}'s agents' environment" ;;
    project-*) where="$(_secret_project_file "$connector")" ;;
    *) where="${CONNECTORS_DIR}/${connector}.env" ;;
  esac
  if [[ -n "$task" ]]; then
    local _ans_out _ans_rc=0
    _ans_out=$(5dive task answer "$task" --human --from=drop 2>&1 >/dev/null) || _ans_rc=$?
    (( _ans_rc == 0 )) || warn "saved, but $task was not marked provided (${_ans_out:-rc $_ans_rc}); tell its agent the values are in ${where}"
  fi
  ok "secret saved: $(_secret_keys_words "$keys") -> ${where}" \
     '{connector: $c, keys: ($k | split(",")), path: $p}' \
     --arg c "$connector" --arg k "$keys" --arg p "$where"
}

_secret_write_done() {
  local key="$1" connector="$2" action="$3" target="$4" where="$5" task="$6" vfile="${7:-}"
  # DIVE-931 gate auto-resolve: the credential is now safely on the box, so clear
  # the originating secret gate (equivalent to the human tapping "Provided"). We
  # are root here (require_root above) — a sanctioned human-equivalent path, so
  # `task answer` accepts it; --human marks it human-sourced. Shelled out (not an
  # in-process call) so its `fail`/exit on an already-answered or closed gate can
  # NEVER abort this command: the write has succeeded and must report success.
  # DIVE-5319: the write still reports success when the clear is refused (the
  # value IS on the box), but it says so instead of swallowing it. The page path
  # (`secret _redeem`) clears with its own evidence and checks the row itself.
  if [[ -n "$task" ]]; then
    local _ans_out _ans_rc=0
    _ans_out=$(5dive task answer "$task" --human --from=drop 2>&1 >/dev/null) || _ans_rc=$?
    (( _ans_rc == 0 )) || warn "saved, but $task was not marked provided (${_ans_out:-rc $_ans_rc}); tell its agent the value is in ${where}"
  fi

  if [[ -n "$vfile" ]]; then
    ok "secret $action: $key -> ${where} (several lines; ${connector}.env names it as ${key}_FILE)" \
       '{connector: $c, key: $k, action: $a, path: $p, value_file: $f}' \
       --arg c "$connector" --arg k "$key" --arg a "$action" --arg p "$target" --arg f "$vfile"
  else
    ok "secret $action: $key -> ${where}" \
       '{connector: $c, key: $k, action: $a, path: $p}' \
       --arg c "$connector" --arg k "$key" --arg a "$action" --arg p "$target"
  fi
}
