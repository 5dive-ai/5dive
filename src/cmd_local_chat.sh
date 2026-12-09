# ── DIVE-7558: the office chat server — `5dive local serve|pair|devices|status` ─
#
# A local-only box (DIVE-7557) has no chat page: the hosted app and api.5dive.com
# are outside the office. This serves one from the box itself:
#
#   sudo 5dive local serve [--addr=<office IP>] [--port=8443]   start it (local-only on runs this)
#   sudo 5dive local serve --domain=team.firm.com [--cert=<pem> --key=<pem>]
#                                                               on the firm's own name (DIVE-8565)
#   sudo 5dive local serve --stop                               stop it, put the API base back
#   sudo 5dive local pair [--owner]                             one-time code + cert fingerprint
#                                                               (--owner: the device may also open /panel, DIVE-7576)
#   sudo 5dive local devices ls | revoke <id>                   who is let in
#        5dive local status
#
# HOW THE AGENT SIDE STAYS UNCHANGED. The server answers the same endpoints the
# dashboard adapter's root rail calls on api.5dive.com, with the same box-token
# bearer, on a loopback listener. `serve` writes that loopback URL into
# /etc/5dive/api-base, which the root rail reads (sudo resets FIVE_API_BASE, so
# the root-owned file is the only redirect a standard seat cannot forge).
#
# THE UNIT. One systemd service, as a dedicated system user (5dive-chat), never
# root: the box token, the cert and its key reach it as systemd credentials
# (LoadCredential), so the user itself reads none of /etc/5dive. The bun source
# is staged root-owned in /usr/local/lib/5dive/local-chat. Admin steps (a pair
# code, the device list) run the same file as 5dive-chat against its own sqlite.
#
# No end-to-end sealing here: the box is the only server and TLS covers the LAN
# hop. `chat e2e enable` is refused while local-only is on (src/lib/local_only.sh).
#
# DIVE-8565: THE FIRM'S OWN NAME. `--domain=team.firm.com` serves the page as
# https://team.firm.com (port 443 unless --port says otherwise) from this box,
# so a Private customer's people open the firm's own address and nothing passes
# through my.5dive.ai or api.5dive.com. The listener still binds the office
# address: the firm's IT points the name at it in its own DNS (we never touch
# DNS). With `--cert/--key` (the firm's certificate, from its own authority or
# a public one) the browser shows no warning; without them the box makes a
# self-signed one that also names the domain. A firm certificate is never
# replaced by a self-signed one on a later `serve`: it is kept until it no longer
# covers the name, and `local status` shows when it runs out. Port 443 is below
# 1024, so the unit gives the never-root user only CAP_NET_BIND_SERVICE.
# Sign-in stays the paired-device code (no 5dive or Clerk account).
#
# DIVE-8611: RENEWALS. The certificate is COPIED in (the never-root unit reads
# it as a credential), and a copy goes stale: when IT renewed it (Let's Encrypt
# every 60-90 days, any authority yearly) the chat served the old copy until it
# ran out, then every browser refused the page. Now serve also keeps where the
# files came from (CERT_SRC/KEY_SRC: the path as given, so certbot's live/ links
# keep pointing at each new file) and `local _cert-sync` — a daily timer, plus
# certbot's deploy hook when certbot is on the box — takes a changed pair after
# the same checks serve does and restarts the chat on it. A renewal that fails
# them is not taken (the old one stays, the reason is logged). 14 days before
# the served one runs out it warns: the server's login message, `local
# status`, the timer's journal and the owner's panel.
#
# Test seams: FIVE_LOCAL_CHAT_ROOT prefixes every path this file writes;
# systemctl/useradd/runuser/openssl/ip are looked up on PATH.
_lc_root()   { printf '%s' "${FIVE_LOCAL_CHAT_ROOT:-}"; }
_lc_etc()    { printf '%s/etc/5dive/local-chat' "$(_lc_root)"; }
_lc_conf()   { printf '%s/config' "$(_lc_etc)"; }
_lc_lib()    { printf '%s/usr/local/lib/5dive/local-chat' "$(_lc_root)"; }
_lc_state()  { printf '%s/var/lib/5dive-local-chat' "$(_lc_root)"; }
_lc_unit()   { printf '%s/etc/systemd/system/5dive-local-chat.service' "$(_lc_root)"; }
_lc_user()   { printf '5dive-chat'; }
_lc_svc()    { printf '5dive-local-chat.service'; }
_lc_bun() {
  local c
  for c in /usr/local/bin/bun /home/claude/.bun/bin/bun "$(command -v bun 2>/dev/null)"; do
    [[ -n "$c" && -x "$c" ]] && { printf '%s' "$c"; return 0; }
  done
  fail "$E_NOT_INSTALLED" "the office chat runs on bun, and this server has none (the 5dive install puts it at /usr/local/bin/bun)."
}

# _lc_conf_get <KEY> — one value from the config file (KEY=value lines); empty
# and 0 when there is no file yet. DIVE-7566: no pipe, so a missing file is not
# a pipefail exit (that killed the first `local serve` on every box with rc 2).
_lc_conf_get() {
  local f v; f=$(_lc_conf)
  [[ -r "$f" ]] || return 0
  v=$(sed -n "s/^$1=//p" "$f" 2>/dev/null) || v=""
  printf '%s' "${v%%$'\n'*}"
}

# DIVE-8565: the page's address — the firm's name when one is set, else the
# office IP; ":443" is left out. Reads the saved config.
_lc_url() {
  local host port
  host=$(_lc_conf_get DOMAIN); [[ -n "$host" ]] || host=$(_lc_conf_get LAN_ADDR)
  [[ -n "$host" ]] || return 0
  port=$(_lc_conf_get LAN_PORT)
  if [[ -z "$port" || "$port" == 443 ]]; then printf 'https://%s' "$host"; else printf 'https://%s:%s' "$host" "$port"; fi
}

# A hostname with at least one dot, labels of letters, digits and hyphens.
LC_DOMAIN_RE='^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]([a-z0-9-]{0,61}[a-z0-9])?$'

# DIVE-7566: the token the agents' chat rail and the office chat share. A box
# linked to 5dive.app has one (connectord.env); a box never linked, which is
# exactly the offline office, gets one minted here, root-only, kept across
# restarts. It is never written to connectord.env: other parts of 5dive read
# that file's presence as "linked to the app".
_lc_minted_token() { printf '%s/token.env' "$(_lc_etc)"; }
_lc_token_file() {
  local f; f=$(_sp_connectord_env)
  if [[ -r "$f" ]] && grep -q '^CONNECTORD_TOKEN=..*' "$f" 2>/dev/null; then printf '%s' "$f"; return 0; fi
  f=$(_lc_minted_token)
  if ! grep -q '^CONNECTORD_TOKEN=..*' "$f" 2>/dev/null; then
    local t; t=$(openssl rand -hex 32 2>/dev/null) || t=""
    [[ "$t" =~ ^[0-9a-f]{64}$ ]] || return 1
    ( umask 077; printf 'CONNECTORD_TOKEN=%s\n' "$t" >"$f.tmp" && mv -f "$f.tmp" "$f" ) || return 1
  fi
  chmod 0600 "$f" 2>/dev/null || true
  printf '%s' "$f"
}

# _lc_token_for_base <api base> <default file> — the token file the root rail
# uses for <api base>: the office chat's own when the base is the loopback
# listener `serve` wrote, else <default>. So a minted token goes ONLY to this
# box's own office chat, never to api.5dive.com.
_lc_token_for_base() {
  local base="${1%/}" def="$2" loop tf
  loop=$(_lc_conf_get LOOP_PORT); tf=$(_lc_conf_get TOKEN_FILE)
  if [[ -n "$loop" && -n "$tf" && "$base" == "http://127.0.0.1:${loop}" && -r "$tf" ]]; then printf '%s' "$tf"
  else printf '%s' "$def"; fi
}

# The office address. A public address is never chosen by itself, so the page
# is not put on the internet by accident.
#
# DIVE-7579 (D1): a box on TWO private networks — the model link (a cable to the
# office's AI computer) and the office LAN — was given the FIRST private address,
# which on the run-5 box was the model link: the office could not open the page,
# and `local-only on` still said ON. Now the network the box uses to reach its
# model server is skipped: every saved AI account's address is routed
# (`ip route get`) and that interface is left out. One private address left → it.
# Still more than one → rc 2, and the caller names the choices and --addr=.
#
# `_lc_private_addrs` — "<iface> <IPv4>" per private address, interface order.
_lc_private_addrs() {
  local ifc a seen=" "
  while read -r ifc a; do
    a="${a%%/*}"
    [[ "$a" =~ ^(10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.) ]] || continue
    [[ "$seen" == *" $a "* ]] && continue
    seen+="$a "; printf '%s %s\n' "$ifc" "$a"
  done < <(ip -4 -o addr show scope global 2>/dev/null | awk '{print $2, $4}')
  [[ "$seen" != " " ]] && return 0
  for a in $(hostname -I 2>/dev/null); do
    [[ "$a" =~ ^(10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.) ]] && printf '%s %s\n' "?" "$a"
  done
  return 0
}

# `_lc_model_ifaces` — the interface this box reaches each saved model server
# on, one per line (only servers on a private network: those are the model link).
_lc_model_ifaces() {
  local d p u host ip r
  for d in "${AUTH_PROFILES_DIR:-/var/lib/5dive/auth-profiles}"/*/; do
    [[ -d "$d" ]] || continue
    p=$(basename "$d")
    while IFS= read -r u; do
      host="${u#*://}"; host="${host%%/*}"; host="${host##*@}"; host="${host%:*}"
      [[ -n "$host" ]] || continue
      if [[ "$host" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then ip="$host"
      else ip=$(getent ahostsv4 "$host" 2>/dev/null | awk 'NR == 1 {print $1}') || ip=""; fi
      [[ -n "$ip" && "$ip" != 127.* ]] || continue
      r=$(ip -4 route get "$ip" 2>/dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -1) || r=""
      [[ -n "$r" ]] && printf '%s\n' "$r"
    done < <(_lo_profile_model_urls "$p")
  done | sort -u
  return 0
}

# `_lc_lan_addr` — prints the office address (rc 0); rc 1 = no private address;
# rc 2 = more than one network could be the office's.
_lc_lan_addr() {
  local -a all=() keep=() model=()
  local l
  mapfile -t all < <(_lc_private_addrs)
  (( ${#all[@]} )) || return 1
  (( ${#all[@]} == 1 )) && { printf '%s' "${all[0]#* }"; return 0; }
  mapfile -t model < <(_lc_model_ifaces)
  for l in "${all[@]}"; do
    [[ " ${model[*]} " == *" ${l%% *} "* ]] || keep+=("$l")
  done
  (( ${#keep[@]} == 1 )) && { printf '%s' "${keep[0]#* }"; return 0; }
  return 2
}

# The refusal when the office network cannot be told: the choices, and the flag.
_lc_addr_ambiguous() {
  local l list=""
  while IFS= read -r l; do
    [[ -n "$l" ]] && list+="${list:+, }${l#* }$([[ "${l%% *}" != "?" ]] && printf ' (%s)' "${l%% *}")"
  done < <(_lc_private_addrs)
  fail "$E_VALIDATION" "local chat: this server is on more than one private network (${list}) and cannot tell which one your office uses, so the chat was NOT started. Name the office one: sudo 5dive local serve --addr=<that address>"
}

_lc_usage() {
  printf '%s\n' \
    "usage: sudo 5dive local serve [--addr=<office IP>] [--port=<port>]   # start the office chat" \
    "       sudo 5dive local serve --domain=team.yourfirm.com [--cert=<file> --key=<file>]" \
    "                                                   # on your firm's own name (port 443); --domain=none undoes it" \
    "       sudo 5dive local serve --stop" \
    "       sudo 5dive local pair [--owner] [--name=<person>]  # a one-time code to connect a phone or laptop" \
    "                                                   # --owner: it may also manage the server at /panel" \
    "       sudo 5dive local devices ls | revoke <id>" \
    "       sudo 5dive local app install <file>         # serve the 5dive app at / (the old page moves to /lite)" \
    "            5dive local status"
}

cmd_local() {
  local sub="${1:-}"; shift || true
  case "$sub" in
    serve)   _lc_serve "$@" ;;
    pair)    _lc_pair "$@" ;;
    devices) _lc_devices "$@" ;;
    status)  _lc_status "$@" ;;
    app)     _oa_cmd "$@" ;;       # DIVE-8809: the office app (src/lib/office_app.sh)
    _agents) _lc_agents_write ;;
    _restage) _lc_restage ;;       # DIVE-7579 (D6): install.sh --upgrade runs it
    _cert-sync) _lc_cert_sync ;;   # DIVE-8611: the daily timer and certbot's deploy hook run it
    _panel-update-run) _lp_update_run ;;   # DIVE-7579 (D4): the panel's transient update unit
    panel-exec) _lp_exec "$@" ;;   # DIVE-7576: the panel's one root entry (src/cmd_local_panel.sh)
    ""|-h|--help|help) _lc_usage ;;
    *) fail "$E_USAGE" "local: unknown subcommand '$sub' (serve, pair, devices, status, app)." ;;
  esac
}

# Stage the server source root-owned; rewrite only when it changed.
_lc_stage() {
  local lib tmp
  lib=$(_lc_lib)
  [[ -L "$lib" ]] && fail "$E_PERMISSION" "local chat: $lib is a symlink."
  install -d -m 0755 -- "$lib" || fail "$E_GENERIC" "local chat: cannot create $lib."
  tmp=$(mktemp -p "$lib" ".stage.XXXXXX") || fail "$E_GENERIC" "local chat: cannot write in $lib."
  _local_chat_server_ts >"$tmp"
  if cmp -s -- "$tmp" "$lib/server.ts"; then rm -f -- "$tmp"
  else { chmod 0644 -- "$tmp" && mv -fT -- "$tmp" "$lib/server.ts"; } || fail "$E_GENERIC" "local chat: cannot install $lib/server.ts."; fi
}

# DIVE-7579 (D6): `local _restage` — bring a running office chat to THIS CLI's
# server source and units. install.sh --upgrade runs it after every update, from
# a disk or online: before, only `local serve` wrote server.ts, so a fix to the
# page or the panel never reached a box by update. Restarts the chat only when
# something changed; a box with no office chat is left alone.
_lc_restage() {
  require_root
  [[ -f "$(_lc_unit)" ]] || { printf '%s\n' "not set up on this server (nothing to refresh)"; return 0; }
  local lib changed=0 sock_changed=0 before after
  lib=$(_lc_lib)
  before=$(sha256sum "$lib/server.ts" 2>/dev/null | cut -d' ' -f1) || before=""
  _lc_stage
  after=$(sha256sum "$lib/server.ts" 2>/dev/null | cut -d' ' -f1) || after=""
  [[ "$before" == "$after" ]] || changed=1
  # The unit itself, from the saved settings (a newer CLI may write it differently).
  local addr port loop tokf bun want
  addr=$(_lc_conf_get LAN_ADDR); port=$(_lc_conf_get LAN_PORT); loop=$(_lc_conf_get LOOP_PORT); tokf=$(_lc_conf_get TOKEN_FILE)
  if [[ -n "$addr" && -n "$port" && -n "$loop" && -n "$tokf" ]] && bun=$(_lc_bun 2>/dev/null); then
    want=$(_lc_unit_text "$bun" "$addr" "$port" "$loop" "$tokf")
    if [[ "$want" != "$(cat "$(_lc_unit)" 2>/dev/null)" ]]; then
      printf '%s\n' "$want" >"$(_lc_unit)" && changed=1
    fi
  fi
  # The panel's socket and per-call service.
  if [[ -f "$(_lp_socket_unit)" || -f "$(_lp_service_unit)" ]]; then
    [[ "$(_lp_socket_text)" == "$(cat "$(_lp_socket_unit)" 2>/dev/null)" ]] \
      || { _lp_socket_text >"$(_lp_socket_unit)" && sock_changed=1; }
    [[ "$(_lp_service_text)" == "$(cat "$(_lp_service_unit)" 2>/dev/null)" ]] \
      || { _lp_service_text >"$(_lp_service_unit)" && sock_changed=1; }
  fi
  # DIVE-8611: a box set up before the daily certificate check gets it here.
  _lc_cert_watch_install
  (( changed || sock_changed )) && { systemctl daemon-reload >/dev/null 2>&1 || true; }
  (( sock_changed )) && { systemctl restart 5dive-local-panel.socket >/dev/null 2>&1 || warn "office panel: could not restart 5dive-local-panel.socket"; }
  if (( changed )); then
    systemctl try-restart "$(_lc_svc)" >/dev/null 2>&1 \
      || fail "$E_GENERIC" "local chat: the new server did not start (journalctl -u $(_lc_svc))."
    printf '%s\n' "refreshed and restarted"
  else
    printf '%s\n' "already current$( (( sock_changed )) && printf ' (panel units refreshed)')"
  fi
}

# The certificate: the firm's own (DIVE-8565, CERT=own in the config) while it
# still covers the domain, else a self-signed one for the office address and the
# domain; the self-signed one is remade when either changed.
# _lc_cert <addr> [<domain>]
_lc_cert() {
  local addr="$1" domain="${2:-}" etc san; etc=$(_lc_etc)
  if [[ "$(_lc_conf_get CERT)" == own && -n "$domain" && -s "$etc/cert.pem" && -s "$etc/key.pem" ]]; then
    san=$(openssl x509 -in "$etc/cert.pem" -noout -checkhost "$domain" 2>/dev/null) || san=""
    grep -q 'does match' <<<"$san" && return 0
    warn "local chat: your certificate no longer covers ${domain}; using a self-signed one until you give a new one (--cert= --key=)."
  fi
  if [[ -s "$etc/cert.pem" && -s "$etc/key.pem" ]]; then
    san=$(openssl x509 -in "$etc/cert.pem" -noout -ext subjectAltName 2>/dev/null) || san=""
    if grep -qF "IP Address:${addr}" <<<"$san" && { [[ -z "$domain" ]] || grep -qF "DNS:${domain}" <<<"$san"; }; then
      _lc_conf_set CERT self; return 0
    fi
  fi
  ( umask 077
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 825 \
      -subj "/CN=${domain:-5dive office chat}" -addext "subjectAltName=IP:${addr}${domain:+,DNS:${domain}}" \
      -keyout "$etc/key.pem" -out "$etc/cert.pem" >/dev/null 2>&1 ) \
    || fail "$E_GENERIC" "local chat: could not make the TLS certificate (openssl)."
  chmod 0644 "$etc/cert.pem"; chmod 0600 "$etc/key.pem"
  _lc_conf_set CERT self
}

# _lc_conf_set <KEY> <value> — replace or add one line of the config.
_lc_conf_set() {
  local f; f=$(_lc_conf)
  { if [[ -r "$f" ]]; then grep -v "^$1=" "$f" || true; fi; printf '%s=%s\n' "$1" "$2"; } >"$f.tmp" && mv -f "$f.tmp" "$f"
  return $?
}

# DIVE-8565: take the firm's certificate. Checked BEFORE anything is written:
# it must be a certificate for <domain>, not expired, and <key> must be its key.
# The full chain in <cert> is kept as given (the browser needs the middle ones).
# _lc_cert_check_own <cert> <key> <domain> — fails with the reason, else 0.
_lc_cert_check_own() {
  local cert="$1" key="$2" domain="$3" a b m
  [[ -r "$cert" && -s "$cert" ]] || fail "$E_VALIDATION" "local chat: cannot read the certificate file ($cert)."
  [[ -r "$key" && -s "$key" ]] || fail "$E_VALIDATION" "local chat: cannot read the key file ($key)."
  openssl x509 -in "$cert" -noout >/dev/null 2>&1 || fail "$E_VALIDATION" "local chat: $cert is not a PEM certificate."
  m=$(openssl x509 -in "$cert" -noout -checkhost "$domain" 2>/dev/null) || m=""
  grep -q 'does match' <<<"$m" \
    || fail "$E_VALIDATION" "local chat: that certificate is not for ${domain}, so browsers would refuse it. Ask your IT for one that names ${domain}."
  openssl x509 -in "$cert" -noout -checkend 0 >/dev/null 2>&1 \
    || fail "$E_VALIDATION" "local chat: that certificate has expired ($(openssl x509 -in "$cert" -noout -enddate 2>/dev/null | sed 's/^notAfter=//'))."
  a=$(openssl x509 -in "$cert" -noout -pubkey 2>/dev/null | openssl pkey -pubin -outform DER 2>/dev/null | sha256sum | cut -d' ' -f1)
  b=$(openssl pkey -in "$key" -pubout -outform DER 2>/dev/null | sha256sum | cut -d' ' -f1)
  [[ -n "$a" && "$a" == "$b" && "$b" != e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855 ]] \
    || fail "$E_VALIDATION" "local chat: that key does not belong to that certificate (or is protected by a password; give the key without one)."
}

# ── DIVE-8611: renewals and the expiry warning (see the header) ───────────────
LC_CERT_WARN_DAYS=14
_lc_cert_svc_unit()   { printf '%s/etc/systemd/system/5dive-local-chat-cert.service' "$(_lc_root)"; }
_lc_cert_timer_unit() { printf '%s/etc/systemd/system/5dive-local-chat-cert.timer' "$(_lc_root)"; }
_lc_certbot_hooks()   { printf '%s/etc/letsencrypt/renewal-hooks/deploy' "$(_lc_root)"; }
_lc_cert_motd()       { printf '%s/etc/motd.d/5dive-office-chat-certificate' "$(_lc_root)"; }

# _lc_cert_days <pem> — whole days until it runs out, negative once it has.
_lc_cert_days() {
  local end e now
  [[ -s "$1" ]] || return 1
  end=$(openssl x509 -in "$1" -noout -enddate 2>/dev/null) || return 1
  e=$(date -d "${end#notAfter=}" +%s 2>/dev/null) || return 1
  now=$(date +%s)
  if (( e >= now )); then printf '%s' $(( (e - now) / 86400 )); else printf '%s' $(( -((now - e + 86399) / 86400) )); fi
}

# _lc_cert_warning — one plain sentence when the served certificate is the
# firm's and runs out within LC_CERT_WARN_DAYS days (or already has); else nothing.
_lc_cert_warning() {
  [[ "$(_lc_conf_get CERT)" == own ]] || return 0
  local f d on src; f="$(_lc_etc)/cert.pem"
  d=$(_lc_cert_days "$f") || return 0
  (( d <= LC_CERT_WARN_DAYS )) || return 0
  on=$(openssl x509 -in "$f" -noout -enddate 2>/dev/null) || on=""
  on=$(date -u -d "${on#notAfter=}" +%Y-%m-%d 2>/dev/null) || on="${on#notAfter=}"
  src=$(_lc_conf_get CERT_SRC)
  if (( d < 0 )) || ! openssl x509 -in "$f" -noout -checkend 0 >/dev/null 2>&1; then
    printf "The office chat's certificate ran out on %s. Phones and laptops refuse the chat until your IT renews it%s" "$on" \
      "$([[ -n "$src" ]] && printf ' at %s.' "$src" || printf ' and runs: sudo 5dive local serve --cert=<file> --key=<file>')"
  else
    printf "The office chat's certificate runs out in %s day%s, on %s. Ask your IT to renew it%s" "$d" "$([[ $d == 1 ]] || printf s)" "$on" \
      "$([[ -n "$src" ]] && printf ' at %s: the chat takes the new one by itself.' "$src" || printf ', then run: sudo 5dive local serve --cert=<file> --key=<file>')"
  fi
}

# _lc_cert_json — the same for the owner's panel: {mine, until, daysLeft, renewsBySelf, warning}.
_lc_cert_json() {
  local mine=false until="" d="" f; f="$(_lc_etc)/cert.pem"
  [[ "$(_lc_conf_get CERT)" == own ]] && mine=true
  d=$(_lc_cert_days "$f") || d=""
  until=$(openssl x509 -in "$f" -noout -enddate 2>/dev/null) && until=$(date -u -d "${until#notAfter=}" +%Y-%m-%d 2>/dev/null) || until=""
  jq -cn --argjson m "$mine" --arg u "$until" --arg d "$d" --argjson r "$([[ $mine == true && -n "$(_lc_conf_get CERT_SRC)" ]] && echo true || echo false)" \
    --arg w "$(_lc_cert_warning)" \
    '{mine:$m, until:$u, daysLeft:(if $d == "" then null else ($d | tonumber) end), renewsBySelf:$r, warning:$w}'
}

# _lc_cert_src_ok <file> — a renewal is only followed from a file root owns that
# no other user can change (nor its folder): else a user who can write there
# could put their own certificate on the office chat's name.
_lc_cert_src_ok() {
  local f d st
  f=$(readlink -f -- "$1" 2>/dev/null) || return 1
  [[ -f "$f" ]] || return 1
  d=$(dirname -- "$f")
  for st in "$(stat -c '%u %a' -- "$f" 2>/dev/null)" "$(stat -c '%u %a' -- "$d" 2>/dev/null)"; do
    # (the test seam names its own user only under the test root)
    [[ "${st%% *}" == "$([[ -n "$(_lc_root)" ]] && printf '%s' "${LC_CERT_SRC_UID:-0}" || printf 0)" ]] || return 1
    (( (8#${st##* } & 8#022) == 0 )) || return 1
  done
}

# _lc_cert_take — take a renewed pair from CERT_SRC/KEY_SRC when it changed and
# passes serve's checks; copies first, checks the COPIES, then swaps them in.
# Prints what it did; never fails (a timer has no one to read an exit code).
_lc_cert_take() {
  [[ "$(_lc_conf_get CERT)" == own ]] || return 0
  local etc src ksrc domain msg; etc=$(_lc_etc)
  src=$(_lc_conf_get CERT_SRC); ksrc=$(_lc_conf_get KEY_SRC); domain=$(_lc_conf_get DOMAIN)
  [[ -n "$src" && -n "$ksrc" && -n "$domain" ]] || return 0
  if cmp -s -- "$src" "$etc/cert.pem" && cmp -s -- "$ksrc" "$etc/key.pem"; then return 0; fi
  if ! _lc_cert_src_ok "$src" || ! _lc_cert_src_ok "$ksrc"; then
    warn "local chat: a new certificate at ${src} was NOT taken: it (or its key, or their folder) is missing or can be changed by a user other than root."
    return 0
  fi
  rm -f -- "$etc/.cert.new" "$etc/.key.new"
  if ! ( umask 077; install -m 0644 -- "$src" "$etc/.cert.new" && install -m 0600 -- "$ksrc" "$etc/.key.new" ) 2>/dev/null; then
    rm -f -- "$etc/.cert.new" "$etc/.key.new"
    warn "local chat: could not read the new certificate at ${src}; still serving the old one."; return 0
  fi
  if ! msg=$( (_lc_cert_check_own "$etc/.cert.new" "$etc/.key.new" "$domain") 2>&1 ); then
    rm -f -- "$etc/.cert.new" "$etc/.key.new"
    msg=$(sed -e 's/^error: //' -e "s#$etc/\.cert\.new#${src}#g" <<<"$msg" | tail -n 1)
    warn "local chat: the new certificate at ${src} was NOT taken; still serving the old one. ${msg#local chat: }"
    return 0
  fi
  mv -f -- "$etc/.key.new" "$etc/key.pem" && mv -f -- "$etc/.cert.new" "$etc/cert.pem" \
    || { warn "local chat: could not swap in the new certificate."; return 0; }
  systemctl try-restart "$(_lc_svc)" >/dev/null 2>&1 \
    || warn "local chat: took the new certificate, but the chat did not restart on it (journalctl -u $(_lc_svc))."
  printf 'local chat: took the renewed certificate from %s, valid until %s.\n' "$src" \
    "$(openssl x509 -in "$etc/cert.pem" -noout -enddate 2>/dev/null | sed 's/^notAfter=//')"
}

# _lc_cert_warn_refresh — the server's login message carries the warning while
# it holds (pam_motd reads /etc/motd.d), and is cleared once a new one is in.
_lc_cert_warn_refresh() {
  local w m; m=$(_lc_cert_motd)
  w=$(_lc_cert_warning)
  if [[ -n "$w" ]]; then
    warn "$w"
    { install -d -m 0755 -- "$(dirname -- "$m")" && printf '\n⚠️  5dive: %s\n\n' "$w" >"$m.tmp" && chmod 0644 -- "$m.tmp" && mv -f -- "$m.tmp" "$m"; } 2>/dev/null \
      || warn "local chat: could not write the login message $m"
  else
    rm -f -- "$m"
  fi
  return 0
}

# `local _cert-sync` (root): what the daily timer and certbot's hook run.
_lc_cert_sync() {
  require_root
  [[ -f "$(_lc_unit)" ]] || { printf '%s\n' "the office chat is not set up on this server"; return 0; }
  _lc_cert_take
  _lc_cert_warn_refresh
  return 0
}

_lc_cert_svc_text() {
  printf '%s\n' \
    "# DIVE-8611: written by \`sudo 5dive local serve\`. Do not edit; re-run it." \
    "[Unit]" \
    "Description=5dive office chat: take a renewed certificate, warn before it runs out" \
    "" \
    "[Service]" \
    "Type=oneshot" \
    "ExecStart=/usr/local/bin/5dive local _cert-sync"
}
_lc_cert_timer_text() {
  printf '%s\n' \
    "# DIVE-8611: written by \`sudo 5dive local serve\`. Do not edit; re-run it." \
    "[Unit]" \
    "Description=5dive office chat: daily certificate check" \
    "" \
    "[Timer]" \
    "OnCalendar=daily" \
    "RandomizedDelaySec=1h" \
    "Persistent=true" \
    "" \
    "[Install]" \
    "WantedBy=timers.target"
}
_lc_certbot_hook_text() {
  printf '%s\n' "#!/bin/sh" \
    "# DIVE-8611: written by \`sudo 5dive local serve\`: the office chat takes the renewed certificate now." \
    "exec /usr/local/bin/5dive local _cert-sync"
}

# The daily timer on every office chat (a no-op on a self-signed one), and
# certbot's deploy hook when the firm's files are followed and certbot is here.
# Rewrites only what changed; never fails the caller.
_lc_cert_watch_install() {
  local changed=0 hooks hook
  [[ "$(_lc_cert_svc_text)" == "$(cat "$(_lc_cert_svc_unit)" 2>/dev/null)" ]] || { _lc_cert_svc_text >"$(_lc_cert_svc_unit)" && changed=1; }
  [[ "$(_lc_cert_timer_text)" == "$(cat "$(_lc_cert_timer_unit)" 2>/dev/null)" ]] || { _lc_cert_timer_text >"$(_lc_cert_timer_unit)" && changed=1; }
  if (( changed )); then
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl enable --now 5dive-local-chat-cert.timer >/dev/null 2>&1 \
      || warn "local chat: could not start the daily certificate check (5dive-local-chat-cert.timer)"
  fi
  hooks=$(_lc_certbot_hooks); hook="$hooks/5dive-office-chat"
  if [[ "$(_lc_conf_get CERT)" == own && -n "$(_lc_conf_get CERT_SRC)" && -d "$(dirname -- "$hooks")" ]]; then
    if [[ "$(_lc_certbot_hook_text)" != "$(cat "$hook" 2>/dev/null)" ]]; then
      { install -d -m 0755 -- "$hooks" && _lc_certbot_hook_text >"$hook" && chmod 0755 -- "$hook"; } 2>/dev/null \
        || warn "local chat: could not add certbot's renewal hook ($hook); the daily check still takes renewals"
    fi
  else
    rm -f -- "$hook"
  fi
  return 0
}

_lc_cert_watch_remove() {
  systemctl disable --now 5dive-local-chat-cert.timer >/dev/null 2>&1 || true
  rm -f -- "$(_lc_cert_svc_unit)" "$(_lc_cert_timer_unit)" "$(_lc_certbot_hooks)/5dive-office-chat" "$(_lc_cert_motd)"
}

# DIVE-8565: who already holds <port>? Prints the process name, rc 0 when taken
# by something other than the office chat itself.
_lc_port_holder() {
  local port="$1" line
  line=$(ss -Hltnp "sport = :${port}" 2>/dev/null | head -1) || return 1
  [[ -n "$line" ]] || return 1
  grep -q '"bun"' <<<"$line" && systemctl is-active --quiet "$(_lc_svc)" 2>/dev/null && return 1
  sed -n 's/.*users:(("\([^"]*\)".*/\1/p' <<<"$line" | grep . || printf 'another program'
}

_lc_fingerprint() {
  openssl x509 -in "$(_lc_etc)/cert.pem" -noout -fingerprint -sha256 2>/dev/null | sed 's/^.*=//'
}

# The agent list the page shows, from the seat registry (root, at each start).
_lc_agents_write() {
  require_root
  local out="$(_lc_etc)/agents.json" names
  names=$("$0" --json agent list 2>/dev/null | jq -c '[.data[]?.name | select(type == "string")]' 2>/dev/null) || names=""
  [[ "$names" == \[* ]] || names='[]'
  printf '%s\n' "$names" >"$out.tmp" && chmod 0644 "$out.tmp" && mv -f "$out.tmp" "$out" \
    || warn "local chat: could not write $out (the page's agent list stays as it was)"
  return 0
}

_lc_unit_text() {
  local bun="$1" addr="$2" port="$3" loop="$4" tokf="${5:-$(_sp_connectord_env)}"
  printf '%s\n' \
    "# DIVE-7558: written by \`sudo 5dive local serve\`. Do not edit; re-run it." \
    "[Unit]" \
    "Description=5dive office chat (the box serves its own chat page on the office network)" \
    "After=network-online.target" \
    "Wants=network-online.target" \
    "" \
    "[Service]" \
    "User=$(_lc_user)" \
    "Group=$(_lc_user)" \
    "ExecStartPre=-+/usr/local/bin/5dive local _agents" \
    "ExecStartPre=-+/usr/bin/install -m 0400 -o $(_lc_user) -g $(_lc_user) ${tokf} %t/5dive-local-chat/token" \
    "ExecStartPre=-+/usr/bin/install -m 0400 -o $(_lc_user) -g $(_lc_user) $(_lc_etc)/cert.pem %t/5dive-local-chat/cert" \
    "ExecStartPre=-+/usr/bin/install -m 0400 -o $(_lc_user) -g $(_lc_user) $(_lc_etc)/key.pem %t/5dive-local-chat/key" \
    "ExecStart=${bun} $(_lc_lib)/server.ts serve" \
    "Environment=LC_STATE=$(_lc_state) LC_LAN_ADDR=${addr} LC_LAN_PORT=${port} LC_LOOP_PORT=${loop}" \
    "Environment=LC_AGENTS_FILE=$(_lc_etc)/agents.json" \
    "LoadCredential=token:${tokf}" \
    "LoadCredential=cert:$(_lc_etc)/cert.pem" \
    "LoadCredential=key:$(_lc_etc)/key.pem" \
    "RuntimeDirectory=5dive-local-chat" \
    "RuntimeDirectoryMode=0700" \
    "StateDirectory=5dive-local-chat" \
    "StateDirectoryMode=0700" \
    "NoNewPrivileges=yes" \
    "ProtectSystem=strict" \
    "ProtectHome=read-only" \
    "PrivateTmp=yes" \
    "Restart=on-failure" \
    "RestartSec=3"
  # DIVE-8565: port 443 (the firm's own name) is below 1024. Only that one
  # capability, kept by the never-root user; NoNewPrivileges stays on.
  (( port < 1024 )) && printf '%s\n' \
    "AmbientCapabilities=CAP_NET_BIND_SERVICE" \
    "CapabilityBoundingSet=CAP_NET_BIND_SERVICE"
  printf '%s\n' "" "[Install]" "WantedBy=multi-user.target"
}

_lc_serve() {
  local addr="" port="" stop=0 a domain="" domain_set=0 cert="" key=""
  for a in "$@"; do
    case "$a" in
      --addr=*) addr="${a#--addr=}" ;;
      --port=*) port="${a#--port=}" ;;
      --domain=*) domain="${a#--domain=}"; domain_set=1 ;;
      --cert=*) cert="${a#--cert=}" ;;
      --key=*)  key="${a#--key=}" ;;
      --stop)   stop=1 ;;
      *) fail "$E_USAGE" "unknown flag: $a (see: 5dive local --help)" ;;
    esac
  done
  require_root
  (( stop )) && { _lc_serve_stop; return 0; }
  [[ -n "$addr" ]] || addr=$(_lc_conf_get LAN_ADDR)
  if [[ -z "$addr" ]]; then
    local arc
    addr=$(_lc_lan_addr) && arc=0 || arc=$?
    (( arc == 2 )) && _lc_addr_ambiguous
    (( arc == 0 )) || fail "$E_VALIDATION" "local chat: this server has no office (private) address. Name one: sudo 5dive local serve --addr=<IP>"
  fi
  [[ "$addr" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || fail "$E_VALIDATION" "local chat: --addr must be an IPv4 address ($addr)."
  # DIVE-8565: the firm's own name. --domain=none (or empty) goes back to the IP.
  if (( domain_set )); then
    domain="${domain,,}"; domain="${domain%.}"
    [[ "$domain" == none ]] && domain=""
    [[ -z "$domain" || "$domain" =~ $LC_DOMAIN_RE ]] \
      || fail "$E_VALIDATION" "local chat: --domain must be a name like team.yourfirm.com (got: ${domain:0:80})."
  else
    domain=$(_lc_conf_get DOMAIN)
  fi
  [[ -n "$cert" || -n "$key" ]] && {
    [[ -n "$cert" && -n "$key" ]] || fail "$E_USAGE" "local chat: give the certificate and its key together: --cert=<file> --key=<file>."
    [[ -n "$domain" ]] || fail "$E_USAGE" "local chat: a certificate needs the name it is for: --domain=team.yourfirm.com"
    _lc_cert_check_own "$cert" "$key" "$domain"
    # DIVE-8611: kept as given (absolute, links NOT resolved), so a renewal at
    # the same path is found. One config line each, so no newline in it.
    [[ "$cert$key" != *$'\n'* ]] || fail "$E_VALIDATION" "local chat: a file name with a line break is not supported."
    cert=$(realpath -s -m -- "$cert"); key=$(realpath -s -m -- "$key")
  }
  # A new name on this call without --port: the standard https port, so the
  # address is just https://<name>.
  [[ -z "$port" && $domain_set == 1 && -n "$domain" ]] && port=443
  [[ -n "$port" ]] || port=$(_lc_conf_get LAN_PORT); port="${port:-8443}"
  [[ "$port" =~ ^[0-9]{2,5}$ ]] && (( port == 443 || (port >= 1024 && port <= 65535) )) \
    || fail "$E_VALIDATION" "local chat: --port must be 443 or 1024-65535 ($port)."
  local holder
  if holder=$(_lc_port_holder "$port"); then
    fail "$E_VALIDATION" "local chat: port ${port} is already used by ${holder} on this server, so the chat was NOT started. Free it, or pick another: --port=<port>."
  fi
  local loop; loop=$(_lc_conf_get LOOP_PORT); loop="${loop:-8480}"
  local bun; bun=$(_lc_bun)

  install -d -m 0755 -- "$(_lc_etc)" || fail "$E_GENERIC" "local chat: cannot create $(_lc_etc)."
  local tokf; tokf=$(_lc_token_file) || fail "$E_GENERIC" "local chat: could not make the chat's access key (openssl)."
  local certmode csrc ksrc; certmode=$(_lc_conf_get CERT); csrc=$(_lc_conf_get CERT_SRC); ksrc=$(_lc_conf_get KEY_SRC)
  [[ -n "$cert" ]] && { csrc="$cert"; ksrc="$key"; }
  printf 'LAN_ADDR=%s\nLAN_PORT=%s\nLOOP_PORT=%s\nTOKEN_FILE=%s\nDOMAIN=%s\nCERT=%s\nCERT_SRC=%s\nKEY_SRC=%s\n' \
    "$addr" "$port" "$loop" "$tokf" "$domain" "$certmode" "$csrc" "$ksrc" >"$(_lc_conf)"
  getent passwd "$(_lc_user)" >/dev/null 2>&1 \
    || useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin "$(_lc_user)" \
    || fail "$E_GENERIC" "local chat: could not create the $(_lc_user) system user."
  _lc_stage
  if [[ -n "$cert" ]]; then
    ( umask 077; install -m 0644 -- "$cert" "$(_lc_etc)/cert.pem" && install -m 0600 -- "$key" "$(_lc_etc)/key.pem" ) \
      || fail "$E_GENERIC" "local chat: could not copy the certificate into $(_lc_etc)."
    _lc_conf_set CERT own
  fi
  _lc_cert "$addr" "$domain"
  _lc_cert_watch_install
  _lc_agents_write
  _lc_unit_text "$bun" "$addr" "$port" "$loop" "$tokf" >"$(_lc_unit)" || fail "$E_GENERIC" "local chat: cannot write $(_lc_unit)."
  _lp_install
  systemctl daemon-reload >/dev/null 2>&1 || true
  systemctl enable "$(_lc_svc)" >/dev/null 2>&1 || warn "could not enable $(_lc_svc) at boot"
  systemctl restart "$(_lc_svc)" >/dev/null 2>&1 \
    || fail "$E_GENERIC" "local chat: the server did not start (journalctl -u $(_lc_svc))."
  # Point the agents' chat rail here only once the server is up.
  printf 'http://127.0.0.1:%s\n' "$loop" >"$(five_api_base_file).tmp" \
    && chmod 0644 "$(five_api_base_file).tmp" && mv -f "$(five_api_base_file).tmp" "$(five_api_base_file)" \
    || fail "$E_GENERIC" "local chat: cannot write $(five_api_base_file)."
  printf '%s\n' "Office chat is ON: $(_lc_url)" \
    "Connect a phone or laptop: sudo 5dive local pair   (the owner's: --owner, to manage at /panel)" \
    "Restart each agent once so its chat moves here: sudo 5dive agent restart <name>"
  [[ -n "$domain" ]] && printf '%s\n' \
    "Your IT points ${domain} at ${addr} in the office's own DNS." \
    "$([[ "$(_lc_conf_get CERT)" == own ]] && printf 'Certificate: yours, valid until %s.%s' "$(openssl x509 -in "$(_lc_etc)/cert.pem" -noout -enddate 2>/dev/null | sed 's/^notAfter=//')" \
        "$([[ -n "$(_lc_conf_get CERT_SRC)" ]] && printf ' When IT renews it at %s, the chat takes the new one by itself (checked daily).' "$(_lc_conf_get CERT_SRC)")" \
      || printf 'Certificate: self-signed, so browsers warn once. For no warning: sudo 5dive local serve --cert=<file> --key=<file>')"
  _lc_cert_warn_refresh
  return 0
}

_lc_serve_stop() {
  systemctl disable --now "$(_lc_svc)" >/dev/null 2>&1 || true
  rm -f -- "$(_lc_unit)"
  _lp_remove
  _lc_cert_watch_remove
  systemctl daemon-reload >/dev/null 2>&1 || true
  # Put the API base back only if it is the one serve wrote.
  local f; f=$(five_api_base_file)
  grep -qE '^http://127\.0\.0\.1:[0-9]+/?$' "$f" 2>/dev/null && rm -f -- "$f"
  printf '%s\n' "Office chat is OFF. Messages and paired devices are kept in $(_lc_state)."
}

# _lc_admin <op> [args] — the server file, run as its own user, on its own db.
_lc_admin() {
  local bun; bun=$(_lc_bun)
  [[ -s "$(_lc_lib)/server.ts" ]] || fail "$E_NOT_FOUND" "local chat is not set up: sudo 5dive local serve"
  runuser -u "$(_lc_user)" -- env LC_STATE="$(_lc_state)" "$bun" "$(_lc_lib)/server.ts" admin "$@"
}

# DIVE-10262: `agent rm` on an office: archive the agent's chat on the office
# server, so a new agent of the same name starts with an empty chat (and no
# staff login's access). Best-effort and silent where there is no office chat:
# it never fails the remove. A subshell keeps _lc_admin's fail() from exiting it.
_lc_chat_archive() {
  local name="$1" out
  (( EUID == 0 )) || return 0
  [[ -s "$(_lc_lib)/server.ts" ]] || return 0
  if out=$( (_lc_admin chat-archive "$name") 2>&1 ); then
    printf '%s' "$out"
    return 0
  fi
  warn "office chat: could not archive ${name}'s chat (${out:0:200}). A new agent named ${name} would see it."
  return 0
}

# 8 characters from the 31-letter alphabet, unbiased: a byte is kept only
# below 248 (8 x 31) and maps to b % 31. Reads bounded chunks, no pipe.
_lc_pair_code() {
  local a='ABCDEFGHJKMNPQRSTUVWXYZ23456789' b out="" n=0
  while (( ${#out} < 8 && n < 8 )); do
    n=$((n + 1))
    for b in $(od -An -tu1 -N32 /dev/urandom); do
      (( b < 248 )) || continue
      out+="${a:$(( b % 31 )):1}"
      (( ${#out} == 8 )) && break
    done
  done
  printf '%s' "$out"
}

# A person's name for the device a code makes (DIVE-7599: the panel's "Invite a
# person"). The same characters the server keeps from a browser-typed name, so
# the name the owner typed is the name the device list shows.
LC_NAME_RE="^[A-Za-z0-9]([A-Za-z0-9 ._'-]{0,38}[A-Za-z0-9._'-])?$"

_lc_pair() {
  local role=chat a name=""
  for a in "$@"; do
    case "$a" in
      --owner) role=owner ;;
      --name=*) name="${a#--name=}"
        [[ "$name" =~ $LC_NAME_RE ]] || fail "$E_VALIDATION" "local pair: a name is 1-40 letters, digits, spaces and . _ ' - (got: ${name:0:40})." ;;
      *) fail "$E_USAGE" "local pair takes --owner and --name=<name> (unknown: $a)." ;;
    esac
  done
  require_root
  local addr port code hash exp
  addr=$(_lc_conf_get LAN_ADDR); port=$(_lc_conf_get LAN_PORT)
  [[ -n "$addr" ]] || fail "$E_NOT_FOUND" "local chat is not set up: sudo 5dive local serve"
  local url own=0; url=$(_lc_url); [[ "$(_lc_conf_get CERT)" == own ]] && own=1
  # 8 characters from an alphabet with no look-alikes (no 0/O, 1/I/L).
  # DIVE-7566: bounded input, so tr ends on EOF and never takes the SIGPIPE
  # `tr </dev/urandom | head` did under pipefail (rc 141 on every run).
  code=$(_lc_pair_code)
  [[ ${#code} == 8 ]] || fail "$E_GENERIC" "local chat: could not make a code."
  hash=$(printf '%s' "$code" | sha256sum | cut -d' ' -f1)
  exp=$(( $(date +%s) + 900 ))
  _lc_admin pair-add "$hash" "$exp" "$role" ${name:+"$name"} >/dev/null || fail "$E_GENERIC" "local chat: could not save the code."
  if (( JSON_MODE )); then
    jq -cn --arg u "$url" --arg c "${code:0:4}-${code:4}" --arg f "$(_lc_fingerprint)" --argjson e "$exp" --arg r "$role" --arg n "$name" --argjson o "$own" \
      '{ok:true, data:({url:$u, code:$c, fingerprint:$f, expires:$e, role:$r, certificate:(if $o == 1 then "own" else "self-signed" end)} + (if $n == "" then {} else {name:$n} end))}'
    return 0
  fi
  if (( own )); then
    printf '%s\n' \
      "1. On the phone or laptop, open:  ${url}" \
      "2. Type this code:  ${code:0:4}-${code:4}   (works once, for 15 minutes)"
  else
    printf '%s\n' \
      "1. On the phone or laptop, open:  ${url}" \
      "2. Your browser warns the certificate is self-signed. Check it ends with:" \
      "     $(_lc_fingerprint | tail -c 24)" \
      "   (full SHA-256: $(_lc_fingerprint)) — then continue." \
      "3. Type this code:  ${code:0:4}-${code:4}   (works once, for 15 minutes)"
  fi
  printf '%s\n' "$([[ $role == owner ]] && printf '%s' "This device may also manage the server: ${url}/panel" || printf '%s' "This device can chat. To manage the server too: sudo 5dive local pair --owner")"
}

_lc_devices() {
  local sub="${1:-ls}"; shift || true
  require_root
  case "$sub" in
    ls|list)
      local out; out=$(_lc_admin devices-ls) || fail "$E_GENERIC" "local chat: could not read the device list."
      if (( JSON_MODE )); then jq -c '{ok:true, data:.}' <<<"$out"; return 0; fi
      jq -r 'if length == 0 then "No devices yet. Connect one: sudo 5dive local pair" else
        (["ID","NAME","ROLE","ADDED","LAST SEEN","STATE"] | @tsv),
        (.[] | [.id, .name, (.role // "chat"), (.created | strftime("%Y-%m-%d")), (.last_seen | strftime("%Y-%m-%d %H:%M")),
                (if .revoked == 1 then "revoked" else "active" end)] | @tsv) end' <<<"$out" | column -t -s $'\t' ;;
    revoke)
      (( $# == 1 )) || fail "$E_USAGE" "usage: sudo 5dive local devices revoke <id>"
      _lc_admin devices-revoke "$1" >/dev/null || fail "$E_NOT_FOUND" "no active device with id $1 (sudo 5dive local devices ls)."
      ok "Device $1 can no longer open the office chat." ;;
    *) fail "$E_USAGE" "usage: sudo 5dive local devices ls | revoke <id>" ;;
  esac
}

_lc_status() {
  local url state base domain cmode until="" days="" csrc warnmsg
  url=$(_lc_url); domain=$(_lc_conf_get DOMAIN); cmode=$(_lc_conf_get CERT); csrc=$(_lc_conf_get CERT_SRC)
  days=$(_lc_cert_days "$(_lc_etc)/cert.pem") || days=""
  warnmsg=$(_lc_cert_warning)
  [[ -s "$(_lc_etc)/cert.pem" ]] && until=$(openssl x509 -in "$(_lc_etc)/cert.pem" -noout -enddate 2>/dev/null | sed 's/^notAfter=//')
  state=$(systemctl is-active "$(_lc_svc)" 2>/dev/null) || true
  base=$(five_api_base)
  if (( JSON_MODE )); then
    jq -cn --arg s "${state:-inactive}" --arg u "$url" --arg b "$base" --arg d "$domain" --arg c "${cmode:-self}" --arg x "$until" \
      --arg n "$days" --arg r "$([[ "$cmode" == own ]] && printf '%s' "$csrc")" --arg w "$warnmsg" \
      '{ok:true, data:{state:$s, url:$u, apiBase:$b, domain:$d, certificate:(if $c == "own" then "own" else "self-signed" end), certificateUntil:$x,
        certificateDaysLeft:(if $n == "" then null else ($n | tonumber) end), certificateRenewsFrom:$r, certificateWarning:$w}}'
    return 0
  fi
  if [[ "$state" == active ]]; then
    printf '%s\n' "Office chat: on — ${url}" "Agents' chat goes to: ${base}"
    [[ -n "$until" ]] && printf '%s\n' "Certificate: $([[ "$cmode" == own ]] && printf 'yours' || printf 'self-signed'), valid until ${until}"
    [[ "$cmode" == own && -n "$csrc" ]] && printf '%s\n' "Renewals: taken from ${csrc} by themselves (checked daily)"
    [[ "$cmode" == own && -z "$csrc" ]] && printf '%s\n' "Renewals: not followed. Give the files once more so they are: sudo 5dive local serve --cert=<file> --key=<file>"
    [[ -n "$warnmsg" ]] && printf '⚠️  %s\n' "$warnmsg"
  else
    printf '%s\n' "Office chat: off${url:+ (set up for ${url}; start: sudo 5dive local serve)}"
  fi
  return 0
}

# local_chat_notice <agent|""> <text> — show a notice in the office chat (a gate
# notice, an owner question) instead of Telegram. 0 only when the server took
# it. Callable by any seat: the notice listener is loopback-only and needs no
# token, so a seat can post a notice, never read the chat or act as an agent's
# reply (the agent rail needs the box token).
local_chat_notice() {
  local agent="$1" text="$2" loop body
  loop=$(_lc_conf_get LOOP_PORT); loop="${loop:-8480}"
  [[ "$loop" =~ ^[0-9]+$ ]] || return 1
  body=$(jq -cn --arg a "$agent" --arg t "${text:0:8000}" '{text:$t} + (if $a == "" then {} else {agent:$a} end)') || return 1
  curl -sS --max-time 5 -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' \
    --data-binary "$body" "http://127.0.0.1:${loop}/local/notice" 2>/dev/null | grep -qx 200
}

# A Telegram-formatted text as plain text: tags out, entities back.
local_chat_plain() {
  sed -e 's/<[^>]*>//g' -e 's/&lt;/</g' -e 's/&gt;/>/g' -e 's/&quot;/"/g' -e "s/&#39;/'/g" -e 's/&amp;/\&/g' <<<"$1"
}
