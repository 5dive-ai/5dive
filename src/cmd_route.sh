# ── DIVE-5396: `5dive route add|rm|ls` — put an agent's app online ───────────
#
# A static page needs no route (/srv/sites, DIVE-5167). An app with its own
# backend needs Caddy to proxy to it, and until now only the claude seat could
# do that, by piping a WHOLE Caddyfile into `sudo 5dive-write-caddyfile`. That
# helper is free-form on purpose and must stay off agents: a free-form Caddyfile
# can drop the /shell/* handle's protection.
#
# So this verb does exactly one shape of edit, and any agent can run it:
#   route add <name>  --port=N   ->  <name>.<FIVE_DOMAIN> { reverse_proxy 127.0.0.1:N }
#   route add /<name> --port=N   ->  handle_path /<name>/* inside the main site
#   route rm  <name>|/<name>     ->  removes a block this verb added (yours only)
#   route ls                     ->  the blocks this verb added
# DIVE-9579: an app is PRIVATE unless added with --public. Its block answers only
# a browser holding that app's key in a cookie (Caddy's own matchers, no extra
# service); everyone else gets a "this app is private" page. The key reaches the
# owner one way: `route ls --json` (over the owner's signed-in tunnel) hands the
# app an `open_url` carrying it, which sets the cookie and drops the key from the
# address. «My apps» in the 5dive app is that list, one tile per route.
# Each block is fenced by `# 5dive-route:begin/end` comments, so rm can never
# touch a block it did not write. The box's own names are refused, and a seat
# may only publish a port IT is listening on: a route to shelld's port (3101)
# would put a shell on the internet with no login in front of it.
#
# Root half: `_route_do`, one exact-path NOPASSWD line in every standard seat's
# sudoers (render_standard_sudoers). The operation travels NUL-separated on
# stdin and the seat is derived from SUDO_UID, so no argument names the owner.
# The candidate file is validated with `caddy validate` (caddy_validate: with the
# unit's EnvironmentFiles loaded, DIVE-5430) before it replaces the
# live one, and a failed reload restores the previous file.

# Test seams. Under sudo (root, SUDO_UID set) they are ignored whatever the
# environment carries, ROUTE_RELOAD_CMD (an eval) above all: env_reset strips
# them today, and the root half must not depend on that staying true.
# $1 stands in for a root euid in the harness; it can only narrow (reset to defaults).
_route_trust_env() {
  [[ $EUID -eq 0 || "${1:-}" == 0 ]] || return 0
  [[ -n "${SUDO_UID:-}" ]] || return 0
  ROUTE_CADDYFILE=/etc/caddy/Caddyfile ROUTE_PROVISIONING=/etc/5dive/provisioning.env
  ROUTE_CADDY_BIN=caddy ROUTE_LOCK=/run/5dive-route.lock
  unset ROUTE_RELOAD_CMD
}
ROUTE_CADDYFILE="${ROUTE_CADDYFILE:-/etc/caddy/Caddyfile}"
ROUTE_PROVISIONING="${ROUTE_PROVISIONING:-/etc/5dive/provisioning.env}"
ROUTE_CADDY_BIN="${ROUTE_CADDY_BIN:-caddy}"
ROUTE_LOCK="${ROUTE_LOCK:-/run/5dive-route.lock}"
_route_trust_env
# Names the box itself serves or will serve. A subdomain block for one of these
# would shadow (or be shadowed by) the box's own.
ROUTE_RESERVED_SUBS=" shell secrets paperclip buzz relay www mail api admin dashboard "
# Path prefixes the main site already routes (services.sh, agent-sites.sh).
ROUTE_RESERVED_PATHS=" shell browser s a files api "
# The box's own backends. Refused for every caller, root included, so a typo
# cannot publish one of them; a seat is also held to ports it listens on.
ROUTE_RESERVED_PORTS=" 2019 3101 3106 3127 5432 6379 "

_route_name_ok() { [[ "$1" =~ ^[a-z0-9]([a-z0-9-]{0,30}[a-z0-9])?$ ]]; }

# FIVE_DOMAIN from provisioning, only in a shape safe to put in a Caddyfile.
_route_domain() {
  local d=""
  [[ -r "$ROUTE_PROVISIONING" ]] && d=$(sed -n 's/^FIVE_DOMAIN=//p' "$ROUTE_PROVISIONING" | tail -1)
  d="${d%\"}"; d="${d#\"}"
  [[ "$d" =~ ^[a-z0-9_]([a-z0-9_.-]*[a-z0-9])?$ && "$d" == *.* ]] || return 1
  printf '%s' "$d"
}

# _route_url <name|/name> — the public link a route answers on.
_route_url() {
  local d; d=$(_route_domain) || d="<your-domain>"
  if [[ "$1" == /* ]]; then printf 'https://%s%s/' "$d" "$1"; else printf 'https://%s.%s/' "$1" "$d"; fi
}

# The managed blocks: one "<name> <port> <by>" line each.
_route_list_lines() {
  local cf="${1:-$ROUTE_CADDYFILE}"
  [[ -r "$cf" ]] || return 0
  sed -n 's/^[[:space:]]*# 5dive-route:begin \([^ ]*\) port=\([0-9]*\) by=\([a-z0-9_-]*\)$/\1 \2 \3/p' "$cf"
}

# DIVE-9579: the key a private block checks, or nothing for a public one. Read
# from inside the fenced block, so the begin line keeps the shape older CLIs parse.
_route_key() {
  local name="$1" cf="${2:-$ROUTE_CADDYFILE}"
  [[ -r "$cf" ]] || return 0
  awk -v n="$name" '
    { line = $0; sub(/^[ \t]+/, "", line) }
    line ~ "^# 5dive-route:begin " && $3 == n { inb = 1; next }
    inb && line == "# 5dive-route:end " n { exit }
    inb && line ~ /^@5dive_open_[a-z0-9-]+ query 5dive_key=[0-9a-f]+$/ { sub(/.*5dive_key=/, "", line); print line; exit }' "$cf"
}

# A fresh key: 128 random bits, hex, so it is safe in a Caddyfile, a cookie and a URL.
_route_new_key() { od -An -tx1 -N16 /dev/urandom | tr -d ' \n'; }

# What a stranger sees at a private app's address.
ROUTE_PRIVATE_PAGE='<!DOCTYPE html><html><head><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"><title>Private app</title></head><body style=\"font-family:system-ui;max-width:28rem;margin:4rem auto;padding:0 1rem\"><h1>This app is private</h1><p>Its owner opens it from My apps in the 5dive app.</p><p><a href=\"https://my.5dive.ai\">Open 5dive</a></p></body></html>'

# _route_private_body <indent> <name> <port> <key> <home> — the handlers of a
# private route: the open link sets the cookie and moves to <home> (the key
# leaves the address bar), the cookie passes, anything else gets the page.
# The cookie and matcher names carry the route name: path routes share one site.
# `redir *`: a bare `redir / 303` reads "/" as a path MATCHER and redirects to "303".
_route_private_body() {
  local i="$1" n="$2" p="$3" k="$4" home="$5" id="${2#/}" cpath="/"
  [[ "$n" == /* ]] && cpath="$n/"
  printf '%s@5dive_open_%s query 5dive_key=%s\n' "$i" "$id" "$k"
  printf '%shandle @5dive_open_%s {\n' "$i" "$id"
  printf '%s    header Set-Cookie "5dive_app_%s=%s; Path=%s; Max-Age=31536000; HttpOnly; Secure; SameSite=Lax"\n' "$i" "$id" "$k" "$cpath"
  printf '%s    redir * %s 303\n' "$i" "$home"
  printf '%s}\n' "$i"
  printf '%s@5dive_in_%s header Cookie *5dive_app_%s=%s*\n' "$i" "$id" "$id" "$k"
  printf '%shandle @5dive_in_%s {\n' "$i" "$id"
  printf '%s    reverse_proxy 127.0.0.1:%s\n' "$i" "$p"
  printf '%s}\n' "$i"
  printf '%shandle {\n' "$i"
  printf '%s    header Content-Type "text/html; charset=utf-8"\n' "$i"
  printf '%s    respond "%s" 403\n' "$i" "$ROUTE_PRIVATE_PAGE"
  printf '%s}\n' "$i"
}

# _route_taken <caddyfile> <name|/name> <domain> — true when the name is
# already served, by this verb or by anything else in the file.
_route_taken() {
  local cf="$1" name="$2" d="$3" n rows
  rows=$(_route_list_lines "$cf")
  while read -r n _; do [[ -n "$n" && "$n" == "$name" ]] && return 0; done <<<"$rows"
  if [[ "$name" == /* ]]; then
    grep -qE "^[[:space:]]*(handle|handle_path|route|redir)[[:space:]]+${name}(/|\\*|[[:space:]]|\$)" "$cf"
  else
    grep -qE "^[[:space:]]*(https?://)?${name}\\.${d//./\\.}(:[0-9]+)?[[:space:]]*(,|\\{|\$)" "$cf"
  fi
}

# _route_port_owner_ok <port> <uid> — every process listening on the port runs
# as <uid>. Root-side only (ss -p sees other users' sockets only as root).
_route_port_owner_ok() {
  local port="$1" uid="$2" line pid seen=0 puid socks
  socks=$(ss -Hltnp "( sport = :${port} )" 2>/dev/null)
  while IFS= read -r line; do
    while [[ "$line" =~ pid=([0-9]+) ]]; do
      pid="${BASH_REMATCH[1]}"; line="${line/pid=${pid}/}"
      puid=$(stat -c %u "/proc/$pid" 2>/dev/null) || return 1
      [[ "$puid" == "$uid" ]] || return 1
      seen=1
    done
  done <<<"$socks"
  (( seen ))
}

# _route_reload — apply the validated file. A synchronous reload: the verb is
# run from an agent's shell, never through the box's /shell proxy.
_route_reload() {
  [[ -n "${ROUTE_RELOAD_CMD:-}" ]] && { eval "$ROUTE_RELOAD_CMD"; return; }
  systemctl reload caddy >/dev/null 2>&1
}

# _route_try_apply <candidate> — validate, swap in, reload; on any failure the
# live file is left (or put back) exactly as it was. Returns 0 applied, 1 did
# not validate (the reason in _ROUTE_APPLY_WHY), 2 no backup, 3 reload failed.
# It never exits: `agent rm` calls it mid-teardown (DIVE-5807).
_route_try_apply() {
  local cand="$1" cf="$ROUTE_CADDYFILE" bak out
  _ROUTE_APPLY_WHY=""
  if ! out=$(caddy_validate "$cand" "$ROUTE_CADDY_BIN" 2>&1); then
    rm -f "$cand"
    _ROUTE_APPLY_WHY=$(caddy_validate_why "$out")
    return 1
  fi
  bak=$(mktemp "${cf}.route.XXXXXX") || { rm -f "$cand"; return 2; }
  cp -p "$cf" "$bak"
  chmod 644 "$cand"; chown --reference="$cf" "$cand" 2>/dev/null || true
  mv -f "$cand" "$cf"
  if ! _route_reload; then
    mv -f "$bak" "$cf"; _route_reload || true
    return 3
  fi
  rm -f "$bak"
}

# _route_apply <candidate> — the verb's form: the same, and any failure fails.
_route_apply() {
  local rc=0
  _route_try_apply "$1" || rc=$?
  case "$rc" in
    0) ;;
    1) fail "$E_VALIDATION" "the new route did not pass caddy validate; nothing changed (${_ROUTE_APPLY_WHY})" ;;
    2) fail "$E_GENERIC" "could not back up $ROUTE_CADDYFILE" ;;
    *) fail "$E_GENERIC" "caddy did not reload with the new route; the previous Caddyfile is back" ;;
  esac
}

# _route_strip <caddyfile> <name>... — the file without the managed blocks of
# those names. The blank line add put above a block goes with it, so add then
# rm leaves the file byte for byte as it was.
_route_strip() {
  local cf="$1"; shift
  awk -v names=" $* " '
    { line = $0; sub(/^[ \t]+/, "", line) }
    line ~ "^# 5dive-route:begin " && index(names, " " $3 " ") { skip = 1; n = $3; held = 0; next }
    skip { if (line == "# 5dive-route:end " n) skip = 0; next }
    held { print ""; held = 0 }
    $0 == "" { held = 1; next }
    { print }
    END { if (held) print "" }' "$cf"
}

# DIVE-5807: a removed seat's routes go with it. On divine-owl a removed seat's
# app stayed public on its subdomain after the seat was gone, because nothing in
# the removal knew routes existed. Called by delete_agent_user (so `agent rm`
# and `doctor --fix` both run it), as root, with or without an account: a route
# is keyed by seat NAME, and outlives the passwd entry exactly like a unit does.
# Never exits. Sets _RM_ROUTES_DISPOSITION: none / removed:<names> / failed:<names>.
route_remove_seat() {
  local seat="$1" cf n p by
  _RM_ROUTES_DISPOSITION="none"
  _route_trust_env
  cf="$ROUTE_CADDYFILE"
  [[ -n "$seat" && "$seat" != root && "$seat" != claude && -f "$cf" ]] || return 0
  { exec 9>"$ROUTE_LOCK"; } 2>/dev/null && flock -w 30 9 2>/dev/null || true
  local -a names=()
  while read -r n p by; do
    [[ -n "$n" && "$by" == "$seat" ]] && names+=("$n")
  done < <(_route_list_lines "$cf")
  (( ${#names[@]} )) || { exec 9>&-; return 0; }
  local cand rc=0
  cand=$(mktemp "${cf}.new.XXXXXX" 2>/dev/null) || rc=2
  if (( rc == 0 )); then
    _route_strip "$cf" "${names[@]}" > "$cand"
    _route_try_apply "$cand" || rc=$?
  fi
  if (( rc == 0 )); then
    _RM_ROUTES_DISPOSITION="removed:${names[*]}"
    declare -F audit_log >/dev/null 2>&1 && audit_log "agent rm" "route-removed" 0 -- "by=${seat}" "${names[@]}"
    step "removed route(s) ${names[*]} published by ${seat}"
  else
    _RM_ROUTES_DISPOSITION="failed:${names[*]}"
    declare -F _rm_audit_teardown_failure >/dev/null 2>&1 \
      && _rm_audit_teardown_failure "agent-${seat}" "route(s) ${names[*]}: apply rc ${rc} ${_ROUTE_APPLY_WHY:-}"
    warn "route(s) ${names[*]} published by ${seat} are STILL public (caddy apply rc ${rc}${_ROUTE_APPLY_WHY:+: ${_ROUTE_APPLY_WHY}}). Remove them with: sudo 5dive route rm <name> (DIVE-5807)"
  fi
  exec 9>&-
  return 0
}

_route_usage() {
  printf '%s\n' \
    "usage: 5dive route add <name>|/<name> --port=<port> [--public]  # publish an app you run on 127.0.0.1:<port>" \
    "       5dive route rm  <name>|/<name>                 # take down a route you added" \
    "       5dive route ls  [--json]                       # the routes added this way" \
    "" \
    "  <name>   https://<name>.<your-domain>/  (its own subdomain)" \
    "  /<name>  https://<your-domain>/<name>/  (a path; the app sees paths from /)" \
    "  Private by default: only your owner opens it, from My apps in the 5dive app." \
    "  --public lets anyone with the address open it (a public site, a webhook)." \
    "  Start the app first: a route is refused for a port you are not listening on."
}

cmd_route() {
  local sub="${1:-}"; shift || true
  case "$sub" in
    add|rm|remove|ls|list) ;;
    -h|--help|"") _route_usage; return 0 ;;
    *) fail "$E_USAGE" "unknown route subcommand '$sub' (add, rm, ls)" ;;
  esac
  local name="" port="" public=0 a
  for a in "$@"; do
    case "$a" in
      --json) JSON_MODE=1 ;;
      --public) public=1 ;;
      --port=*) port="${a#*=}" ;;
      -*) fail "$E_USAGE" "unknown flag: $a" ;;
      *) [[ -z "$name" ]] || fail "$E_USAGE" "one route at a time"; name="$a" ;;
    esac
  done

  if [[ "$sub" == ls || "$sub" == list ]]; then
    local rows; rows=$(_route_list_lines)
    if (( ${JSON_MODE:-0} )); then
      local out="[]" n p by u k
      while read -r n p by; do
        [[ -n "$n" ]] || continue
        u=$(_route_url "$n"); k=$(_route_key "$n")
        # DIVE-9579: open_url is the one-tap link the owner's app opens; for a
        # private route it carries the key (the Caddyfile beside it already does).
        out=$(jq -c --arg n "$n" --argjson p "$p" --arg b "$by" --arg u "$u" --arg k "$k" \
          '. + [{name:$n, port:$p, by:$b, url:$u, private:($k != ""),
                 open_url:(if $k != "" then $u + "?5dive_key=" + $k else $u end)}]' <<<"$out")
      done <<<"$rows"
      ok "routes" '{routes:$r}' --argjson r "$out"
    else
      [[ -n "$rows" ]] || { echo "no routes added with 5dive route"; return 0; }
      local n p by
      local vis
      while read -r n p by; do
        vis=public; [[ -n "$(_route_key "$n")" ]] && vis=private
        printf '%-20s port %-5s by %-12s %-8s %s\n' "$n" "$p" "$by" "$vis" "$(_route_url "$n")"
      done <<<"$rows"
    fi
    return 0
  fi

  [[ "$sub" == remove ]] && sub=rm
  [[ -n "$name" ]] || fail "$E_USAGE" "$(_route_usage | head -2 | tail -1 | sed 's/^ *//')"
  if [[ "$sub" == add ]]; then
    [[ "$port" =~ ^[0-9]+$ ]] || fail "$E_USAGE" "route add needs --port=<port> (the port your app listens on)"
  else
    [[ -z "$port" ]] || fail "$E_USAGE" "route rm takes no --port"
    (( ! public )) || fail "$E_USAGE" "route rm takes no --public"
  fi

  # Root runs it in-process (SUDO_UID is sudo's stamp, read only under this guard);
  # a non-root caller crosses the scoped root rail.
  if [[ $EUID -eq 0 ]]; then
    _route_exec "$sub" "$name" "$port" "${SUDO_UID:-0}" "$public"
    return
  fi
  local mode=text rc=0
  (( ${JSON_MODE:-0} )) && mode=json
  if [[ "$sub" == add ]] && (( public )); then
    printf '%s\0' "$mode" add "$name" "$port" public | sudo -n /usr/local/bin/5dive _route_do || rc=$?
  elif [[ "$sub" == add ]]; then
    printf '%s\0' "$mode" add "$name" "$port" | sudo -n /usr/local/bin/5dive _route_do || rc=$?
  else
    printf '%s\0' "$mode" rm "$name" | sudo -n /usr/local/bin/5dive _route_do || rc=$?
  fi
  (( rc == 0 )) || mark_reported
  exit "$rc"
}

# Root half. Reached ONLY through the exact-path NOPASSWD grant (or by root).
cmd_route_delegated() {
  _gate_is_root || fail "$E_PERMISSION" "_route_do is a privileged internal primitive (reachable only through the exact-path NOPASSWD grant)."
  [[ $# -eq 0 ]] || fail "$E_USAGE" "_route_do takes no arguments (the operation is read from stdin, the caller from sudo)."
  local -a wire=(); local a
  while IFS= read -r -d '' a; do wire+=("$a"); done
  (( ${#wire[@]} >= 3 )) || fail "$E_VALIDATION" "_route_do requires an output mode, an operation and a name on stdin."
  case "${wire[0]}" in json) JSON_MODE=1 ;; text) JSON_MODE=0 ;; *) fail "$E_VALIDATION" "_route_do output mode must be json or text." ;; esac
  case "${wire[1]}" in
    add) (( ${#wire[@]} == 4 )) || { (( ${#wire[@]} == 5 )) && [[ "${wire[4]}" == public ]]; } \
           || fail "$E_VALIDATION" "_route_do add takes a name, a port and optionally 'public'." ;;
    rm)  (( ${#wire[@]} == 3 )) || fail "$E_VALIDATION" "_route_do rm takes a name." ;;
    *)   fail "$E_VALIDATION" "_route_do allows only add or rm." ;;
  esac
  local pub=0; [[ "${wire[4]:-}" == public ]] && pub=1
  _route_exec "${wire[1]}" "${wire[2]}" "${wire[3]:-}" "${SUDO_UID:-0}" "$pub"
}

# _route_exec <add|rm> <name> <port> <caller uid> [<public 0|1>] — runs as root.
_route_exec() {
  _route_trust_env
  local op="$1" name="$2" port="$3" uid="$4" public="${5:-0}" by="" privileged=0
  [[ "$uid" =~ ^[0-9]+$ ]] || fail "$E_AUTH_REQUIRED" "route: no caller uid"
  if [[ "$uid" == 0 ]]; then
    by=root; privileged=1
  elif [[ "$(getent passwd "$uid" | cut -d: -f1)" == claude ]]; then
    # The claude seat already holds unrestricted sudo; holding it to its own
    # listeners would protect nothing.
    by=claude; privileged=1
  else
    by=$(_gate_uid_to_agent "$uid")
    [[ -n "$by" ]] || fail "$E_AUTH_REQUIRED" "route: caller uid ${uid} is not an agent seat"
  fi

  local bare="${name#/}" kind=sub
  [[ "$name" == /* ]] && kind=path
  _route_name_ok "$bare" || fail "$E_VALIDATION" "route name '${name:0:40}': lowercase letters, digits and dashes, up to 32 (e.g. myapp or /myapp)"
  local cf="$ROUTE_CADDYFILE" domain
  [[ -f "$cf" ]] || fail "$E_NOT_FOUND" "no Caddyfile at $cf (this box does not serve a public domain)"
  domain=$(_route_domain) || fail "$E_NOT_FOUND" "this box has no public domain (FIVE_DOMAIN in $ROUTE_PROVISIONING)"

  # One writer at a time; best-effort (no lock dir means no concurrent writer).
  { exec 9>"$ROUTE_LOCK"; } 2>/dev/null && flock -w 30 9 2>/dev/null || true

  if [[ "$op" == rm ]]; then
    local n p owner found="" rows
    rows=$(_route_list_lines "$cf")
    while read -r n p owner; do [[ -n "$n" && "$n" == "$name" ]] && found="$owner"; done <<<"$rows"
    [[ -n "$found" ]] || fail "$E_NOT_FOUND" "no route '$name' added with 5dive route (route ls lists them)"
    (( privileged )) || [[ "$found" == "$by" ]] \
      || fail "$E_PERMISSION" "route '$name' belongs to ${found}; only it (or the claude seat) can remove it"
    local cand; cand=$(mktemp "${cf}.new.XXXXXX") || fail "$E_GENERIC" "could not stage $cf"
    _route_strip "$cf" "$name" > "$cand"
    _route_apply "$cand"
    audit_log "_route_do rm" ok 0 -- "by=$by" "$name"
    ok "removed route $name" '{name:$n, removed:true}' --arg n "$name"
    return 0
  fi

  [[ "$port" =~ ^[0-9]+$ ]] && (( port >= 1024 && port <= 65535 )) \
    || fail "$E_VALIDATION" "port must be 1024-65535 (got '${port:0:12}')"
  [[ "$ROUTE_RESERVED_PORTS" != *" $port "* ]] \
    || fail "$E_PERMISSION" "port $port is one of the box's own services; publish your app's port"
  if [[ "$kind" == sub ]]; then
    [[ "$ROUTE_RESERVED_SUBS" != *" $bare "* ]] || fail "$E_PERMISSION" "'$bare' is reserved for the box itself; pick another name"
  else
    [[ "$ROUTE_RESERVED_PATHS" != *" $bare "* ]] || fail "$E_PERMISSION" "'/$bare' is reserved for the box itself; pick another path"
  fi
  _route_taken "$cf" "$name" "$domain" && fail "$E_CONFLICT" "'$name' is already routed on this box (route ls; route rm it first if it is yours)"
  if (( ! privileged )); then
    _route_port_owner_ok "$port" "$uid" \
      || fail "$E_PERMISSION" "nothing of yours is listening on port $port; start the app on 127.0.0.1:$port first"
  fi

  local cand; cand=$(mktemp "${cf}.new.XXXXXX") || fail "$E_GENERIC" "could not stage $cf"
  local key=""
  (( public )) || key=$(_route_new_key)
  [[ "$public" == 1 || "$key" =~ ^[0-9a-f]{32}$ ]] || { rm -f "$cand"; fail "$E_GENERIC" "could not make a key for a private route"; }
  if [[ "$kind" == sub && -n "$key" ]]; then
    { cat "$cf"; printf '\n# 5dive-route:begin %s port=%s by=%s\n%s.%s {\n' "$name" "$port" "$by" "$name" "$domain"
      _route_private_body "    " "$name" "$port" "$key" "/"
      printf '}\n# 5dive-route:end %s\n' "$name"; } > "$cand"
  elif [[ "$kind" == sub ]]; then
    { cat "$cf"; printf '\n# 5dive-route:begin %s port=%s by=%s\n%s.%s {\n    reverse_proxy 127.0.0.1:%s\n}\n# 5dive-route:end %s\n' \
        "$name" "$port" "$by" "$name" "$domain" "$port" "$name"; } > "$cand"
  else
    # Inside the main site, before its `handle /files/* {` (the anchor the
    # box's own heals insert at), at that block's indent.
    local ind
    ind=$(sed -n 's/^\([[:space:]]\{1,\}\)handle \/files\/\* {.*/\1/p' "$cf" | head -1)
    if [[ -z "$ind" ]]; then
      rm -f "$cand"
      fail "$E_NOT_FOUND" "this box's Caddyfile has no main-site anchor for a path route; use a subdomain (route add $bare --port=$port)"
    fi
    local inner=""
    [[ -n "$key" ]] && inner=$(_route_private_body "$ind$ind" "$name" "$port" "$key" "$name/")
    # The handlers go in through ENVIRON: awk -v would eat the page's \" escapes.
    _ROUTE_INNER="$inner" awk -v i="$ind" -v n="$name" -v p="$port" -v b="$by" '
      BEGIN { inner = ENVIRON["_ROUTE_INNER"] }
      !done && $0 ~ /^[ \t]+handle \/files\/\* \{/ {
        print i "# 5dive-route:begin " n " port=" p " by=" b
        print i "redir " n " " n "/ 308"
        print i "handle_path " n "/* {"
        if (inner != "") print inner; else print i i "reverse_proxy 127.0.0.1:" p
        print i "}"
        print i "# 5dive-route:end " n
        done = 1
      }
      { print }' "$cf" > "$cand"
  fi
  _route_apply "$cand"
  audit_log "_route_do add" ok 0 -- "by=$by" "$name" "--port=$port"
  local url vis; url=$(_route_url "$name")
  if [[ -n "$key" ]]; then
    vis="private: your owner opens it from My apps in the 5dive app; add it with --public for anyone"
  else
    vis="public: anyone with the address can open it"
  fi
  ok "$url -> 127.0.0.1:$port, $vis (a new subdomain can take a minute for its certificate)" \
    '{name:$n, port:$p, url:$u, private:$v}' --arg n "$name" --argjson p "$port" --arg u "$url" --argjson v "$([[ -n "$key" ]] && echo true || echo false)"
}
