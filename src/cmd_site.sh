# ── DIVE-9847: `5dive site domain add|rm|ls` — a client's own domain on a site ──
#
# An agent publishes a static site with no root at all: it puts files in
# /srv/sites/<agent>/<folder>/ and the box serves https://<box>/s/<agent>/<folder>/
# (DIVE-5167). Pointing the client's OWN domain (shop.example.com) at that folder
# needed a root Caddyfile edit, so on a partner box with no root seat a client's
# employee had to buy a paid setup to get it done.
#
# This verb does that one edit, for any seat, for its OWN folders:
#   site domain add <domain> <folder>    ->  <domain> { the folder, HTTPS }
#   site domain rm  <domain>             ->  removes a block this verb added (yours only)
#   site domain ls  [--json]             ->  your domains (root and claude: all)
#
# Refused, root-side, before anything is written:
#   - a domain whose A/AAAA records do not all point at this box (so nobody can
#     claim a name they do not control; the refusal says what to set);
#   - the box's own names and the platform's zones (*.5dive.ai …, and the zone the box itself lives in);
#   - a folder that is not a real folder owned by the caller under its own
#     /srv/sites/<agent>/ (another seat's folder, a symlink, a path outside it);
#   - a domain this Caddyfile already serves.
#
# The block serves the folder through the SANDBOXED sites server (5dive-sites on
# 127.0.0.1:3106), not a file_server in the main Caddy: Caddy's file_server
# follows symlinks, and the main Caddy can read its own TLS keys and access log
# (agent-sites.sh in 5dive-api says why). The path is rewritten onto /s/<agent>/<folder>
# and a trailing-slash redirect's Location is rewritten back, so a visitor never
# sees /s/. HTTPS is Caddy's own certificate (the domain is a site address).
#
# Root half: `_route_do`, the exact-path NOPASSWD rail every standard seat
# already holds (DIVE-5396), with two more ops: domain-add and domain-rm. The
# caller is SUDO_UID, never an argument. Each block is fenced by
# `# 5dive-site-domain:begin/end` comments, so rm never touches a block it did
# not write, and `agent rm` takes a removed seat's domains down with it.

SITE_DOMAIN_MAX=10
# Zones the platform owns: a box's own name lives under one of them.
SITE_DOMAIN_PLATFORM=" 5dive.ai 5dive.com 5dive.app "
SITE_DOMAIN_PORT=3106

# Test seams, the _route_trust_env rule: under sudo (root, SUDO_UID set) the
# sites root is the box's, whatever the environment says.
_site_trust_env() {
  [[ $EUID -eq 0 || "${1:-}" == 0 ]] || return 0
  [[ -n "${SUDO_UID:-}" ]] || return 0
  SITES_ROOT=/srv/sites
}
SITES_ROOT="${SITES_ROOT:-/srv/sites}"
_site_trust_env

# A DNS name: lowercase labels of letters, digits and dashes, at least two, no
# wildcard, no IP literal, no trailing dot. Upper case is folded by the caller.
_site_domain_ok() {
  local d="$1"
  (( ${#d} >= 4 && ${#d} <= 253 )) || return 1
  [[ "$d" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]([a-z0-9-]{0,61}[a-z0-9])?$ ]]
}
_site_folder_ok() { [[ "$1" =~ ^[a-z0-9][a-z0-9._-]{0,63}$ && "$1" != *..* ]]; }
_site_seat_ok() { [[ "$1" =~ ^[a-z0-9][a-z0-9_-]{0,31}$ ]]; }

# _site_domain_reserved <domain> <box domain> — the box's own name, a name under
# it, or a name in a platform zone (the box domain's parent zone included).
_site_domain_reserved() {
  local d="$1" box="${2:-}" z
  local zones="$SITE_DOMAIN_PLATFORM"
  if [[ -n "$box" ]]; then
    zones+=" $box "
    [[ "${box#*.}" == *.* ]] && zones+=" ${box#*.} "
  fi
  for z in $zones; do
    [[ "$d" == "$z" || "$d" == *".$z" ]] && return 0
  done
  return 1
}

# _site_lookup <name> — the addresses <name> resolves to, one a line (A then
# AAAA; a v4-mapped answer to the v6 query is the A record again, dropped).
_site_lookup() {
  { getent ahostsv4 "$1" 2>/dev/null | awk '{print $1}'
    getent ahostsv6 "$1" 2>/dev/null | awk '{print $1}' | grep ':' | grep -vi '^::ffff:'
  } | sort -u
}

# _site_box_addrs — every address that is this box: its public IP from
# provisioning, its global interface addresses, and what its own name resolves
# to (true by construction, and right behind a NAT where the interface is private).
_site_box_addrs() {
  local prov="${ROUTE_PROVISIONING:-/etc/5dive/provisioning.env}" ip d
  { if [[ -r "$prov" ]]; then
      ip=$(sed -n 's/^FIVE_SERVER_IP=//p' "$prov" | tail -1); ip="${ip//\"/}"
      [[ -n "$ip" ]] && printf '%s\n' "$ip"
    fi
    command -v ip >/dev/null 2>&1 && ip -o addr show scope global 2>/dev/null | awk '{sub(/\/.*/, "", $4); print $4}'
    d=$(_route_domain 2>/dev/null) && [[ -n "$d" ]] && _site_lookup "$d"
  } | grep -v '^$' | sort -u
}

# _site_dns_check <domain> — 0 when the domain resolves and every address is
# this box's. Otherwise 1, with what to set in _SITE_DNS_WHY.
_site_dns_check() {
  local d="$1" got box a v4="" v6="" bad=""
  _SITE_DNS_WHY=""
  box=$(_site_box_addrs)
  v4=$(grep -v ':' <<<"$box" | head -1) || v4=""; v6=$(grep ':' <<<"$box" | head -1) || v6=""
  [[ -n "$v4" ]] || v4="this server's IPv4 address"
  local want="an A record to $v4"
  [[ -n "$v6" ]] && want+=" (and an AAAA record to $v6, or no AAAA record)" || want+=" and no AAAA record"
  got=$(_site_lookup "$d")
  if [[ -z "$got" ]]; then
    _SITE_DNS_WHY="$d does not resolve yet. At your DNS provider, give $d ${want}, then run this again (a new record can take a few minutes)."
    return 1
  fi
  while read -r a; do
    [[ -n "$a" ]] || continue
    grep -qxF "$a" <<<"$box" || bad+="${bad:+, }$a"
  done <<<"$got"
  if [[ -n "$bad" ]]; then
    _SITE_DNS_WHY="$d points at $bad, not at this server. At your DNS provider, give $d ${want}, then run this again (a changed record can take a few minutes)."
    return 1
  fi
  return 0
}

# The managed blocks: one "<domain> <seat>/<folder> <by>" line each.
_site_domain_lines() {
  local cf="${1:-$ROUTE_CADDYFILE}"
  [[ -r "$cf" ]] || return 0
  sed -n 's|^# 5dive-site-domain:begin \([a-z0-9.-]*\) folder=\([a-z0-9_-]*/[a-z0-9._-]*\) by=\([a-z0-9_-]*\)$|\1 \2 \3|p' "$cf"
}

# _site_domain_served <caddyfile> <domain> — a site block anywhere in the file
# already answers this name (a line that opens a block and lists it).
_site_domain_served() {
  local cf="$1" d="${2//./\\.}" body
  body=$(grep -v '^[[:space:]]*#' "$cf") || body=""
  grep -qE "^[[:space:]]*([^{#]*[[:space:],])?(https?://)?${d}(:[0-9]+)?([[:space:]]*,[^{]*)?[[:space:]]*\\{[[:space:]]*\$" <<<"$body"
}

# _site_domain_render <base caddyfile> <domain> <seat> <folder> — the base with
# this domain's fenced block appended.
_site_domain_render() {
  local cf="$1" d="$2" seat="$3" folder="$4"
  cat "$cf"
  printf '\n# 5dive-site-domain:begin %s folder=%s/%s by=%s\n' "$d" "$seat" "$folder" "$seat"
  printf '%s {\n' "$d"
  # A ".." would climb out of the folder after the rewrite (file_server cleans
  # /s/<seat>/<folder>/../x to /s/<seat>/x). {path} is decoded, so %2e%2e and
  # %2f are caught too; a path_regexp matcher is not (it sees the cleaned path).
  printf "    @5dive_up expression {path}.contains('..')\n"
  printf '    respond @5dive_up 404\n'
  printf '    rewrite * /s/%s/%s{uri}\n' "$seat" "$folder"
  printf '    reverse_proxy 127.0.0.1:%s {\n' "$SITE_DOMAIN_PORT"
  printf '        header_down Location ^/s/%s/%s/ /\n' "$seat" "$folder"
  printf '    }\n'
  printf '}\n# 5dive-site-domain:end %s\n' "$d"
}

# _site_domain_strip <caddyfile> <domain>... — the file without those blocks
# (and the blank line add put above each), so add then rm is byte-identical.
_site_domain_strip() {
  local cf="$1"; shift
  awk -v names=" $* " '
    $0 ~ "^# 5dive-site-domain:begin " && index(names, " " $3 " ") { skip = 1; n = $3; held = 0; next }
    skip { if ($0 == "# 5dive-site-domain:end " n) skip = 0; next }
    held { print ""; held = 0 }
    $0 == "" { held = 1; next }
    { print }
    END { if (held) print "" }' "$cf"
}

# _site_seat_uid <seat> — the Linux uid a seat's files belong to.
_site_seat_uid() {
  if [[ "$1" == claude ]]; then id -u claude 2>/dev/null; else id -u "agent-$1" 2>/dev/null; fi
}

# _site_folder_check <seat> <folder> — a real folder (no symlink on the way)
# at <root>/<seat>/<folder>, both levels owned by that seat. Sets _SITE_FOLDER_WHY.
_site_folder_check() {
  local seat="$1" folder="$2" uid top dir
  _SITE_FOLDER_WHY=""
  uid=$(_site_seat_uid "$seat") || uid=""
  [[ "$uid" =~ ^[0-9]+$ ]] || { _SITE_FOLDER_WHY="no seat named $seat on this box"; return 1; }
  top="$SITES_ROOT/$seat"; dir="$top/$folder"
  if [[ -L "$top" || -L "$dir" || ! -d "$dir" ]]; then
    _SITE_FOLDER_WHY="no folder $dir (make it and put the site's files in it; a link is not accepted)"
    return 1
  fi
  if [[ "$(stat -c %u "$top" 2>/dev/null)" != "$uid" || "$(stat -c %u "$dir" 2>/dev/null)" != "$uid" ]]; then
    _SITE_FOLDER_WHY="$dir does not belong to $seat"
    return 1
  fi
}

# Who is asking, outside the root half: this seat's name ("" for root/claude).
_site_self() {
  local u; u=$(id -un 2>/dev/null) || u=""
  if [[ "$u" == agent-* ]]; then printf '%s' "${u#agent-}"; fi
}

_site_usage() {
  printf '%s\n' \
    "usage: 5dive site domain add <domain> <folder>   # your own domain on a site you made" \
    "       5dive site domain rm  <domain>            # take it down" \
    "       5dive site domain ls  [--json]            # your domains" \
    "" \
    "  <folder>  a folder of yours under $SITES_ROOT/<you>/ (already online at" \
    "            https://<this server>/s/<you>/<folder>/). root or claude: <agent>/<folder>." \
    "  First point the domain at this server (an A record to its IP address);" \
    "  add refuses a domain that does not point here, and says what to set." \
    "  HTTPS is automatic; the certificate can take a minute after add."
}

cmd_site() {
  local sub="${1:-}"; shift || true
  case "$sub" in
    domain|domains) ;;
    -h|--help|"") _site_usage; return 0 ;;
    *) fail "$E_USAGE" "unknown site subcommand '$sub' (domain)" ;;
  esac
  local op="${1:-}"; shift || true
  case "$op" in
    add|rm|remove|ls|list) ;;
    -h|--help|"") _site_usage; return 0 ;;
    *) fail "$E_USAGE" "unknown site domain subcommand '$op' (add, rm, ls)" ;;
  esac
  local -a pos=(); local a
  for a in "$@"; do
    case "$a" in
      --json) JSON_MODE=1 ;;
      -h|--help) _site_usage; return 0 ;;
      -*) fail "$E_USAGE" "unknown flag: $a" ;;
      *) pos+=("$a") ;;
    esac
  done

  if [[ "$op" == ls || "$op" == list ]]; then
    (( ${#pos[@]} == 0 )) || fail "$E_USAGE" "site domain ls takes no arguments"
    local me="" all=0 rows d f by out="[]"
    if [[ $EUID -eq 0 || "$(id -un 2>/dev/null)" == claude ]]; then all=1; else me=$(_site_self); fi
    rows=$(_site_domain_lines)
    while read -r d f by; do
      [[ -n "$d" ]] || continue
      (( all )) || [[ "$by" == "$me" ]] || continue
      out=$(jq -c --arg d "$d" --arg f "$f" --arg b "$by" \
        '. + [{domain:$d, folder:$f, by:$b, url:("https://" + $d + "/"), path_url:("/s/" + $f + "/")}]' <<<"$out")
    done <<<"$rows"
    if (( ${JSON_MODE:-0} )); then
      ok "site domains" '{domains:$r}' --argjson r "$out"
    else
      [[ "$out" != "[]" ]] || { echo "no domains added with 5dive site domain"; return 0; }
      jq -r '.[] | "\(.url)  ->  \(.folder)  (by \(.by))"' <<<"$out"
    fi
    return 0
  fi

  [[ "$op" == remove ]] && op=rm
  local domain="${pos[0]:-}"
  domain="${domain,,}"; domain="${domain%.}"
  [[ -n "$domain" ]] || fail "$E_USAGE" "site domain $op needs a domain: site domain $op <domain>$([[ $op == add ]] && echo ' <folder>')"
  local -a wire=()
  if [[ "$op" == add ]]; then
    (( ${#pos[@]} == 2 )) || fail "$E_USAGE" "site domain add takes a domain and a folder: site domain add shop.example.com shop"
    wire=(domain-add "$domain" "${pos[1]}")
  else
    (( ${#pos[@]} == 1 )) || fail "$E_USAGE" "site domain rm takes a domain only"
    wire=(domain-rm "$domain")
  fi
  if [[ $EUID -eq 0 ]]; then
    _site_domain_exec "${SUDO_UID:-0}" "${wire[@]}"
    return
  fi
  local mode=text rc=0
  (( ${JSON_MODE:-0} )) && mode=json
  printf '%s\0' "$mode" "${wire[@]}" | sudo -n /usr/local/bin/5dive _route_do || rc=$?
  (( rc == 0 )) || mark_reported
  exit "$rc"
}

# _site_domain_exec <caller uid> domain-add <domain> <folder> | domain-rm <domain> — root half.
_site_domain_exec() {
  _route_trust_env; _site_trust_env
  local uid="$1" op="$2" domain="$3" arg="${4:-}" by="" privileged=0
  [[ "$uid" =~ ^[0-9]+$ ]] || fail "$E_AUTH_REQUIRED" "site domain: no caller uid"
  if [[ "$uid" == 0 ]]; then
    by=root; privileged=1
  elif [[ "$(getent passwd "$uid" | cut -d: -f1)" == claude ]]; then
    by=claude; privileged=1
  else
    by=$(_gate_uid_to_agent "$uid")
    [[ -n "$by" ]] || fail "$E_AUTH_REQUIRED" "site domain: caller uid ${uid} is not an agent seat"
  fi
  _site_domain_ok "$domain" || fail "$E_VALIDATION" "'${domain:0:60}' is not a domain name (like shop.example.com)"
  local cf="$ROUTE_CADDYFILE" boxd=""
  [[ -f "$cf" ]] || fail "$E_NOT_FOUND" "no Caddyfile at $cf (this box does not serve a public domain)"
  boxd=$(_route_domain) || boxd=""

  { exec 9>"$ROUTE_LOCK"; } 2>/dev/null && flock -w 30 9 2>/dev/null || true

  local rows d f owner found="" ffolder=""
  rows=$(_site_domain_lines "$cf")
  while read -r d f owner; do [[ -n "$d" && "$d" == "$domain" ]] && { found="$owner"; ffolder="$f"; }; done <<<"$rows"

  if [[ "$op" == domain-rm ]]; then
    [[ -n "$found" ]] || fail "$E_NOT_FOUND" "no domain '$domain' added with 5dive site domain (site domain ls lists yours)"
    (( privileged )) || [[ "$found" == "$by" ]] \
      || fail "$E_PERMISSION" "domain '$domain' belongs to ${found}; only it (or the claude seat) can remove it"
    local cand; cand=$(mktemp "${cf}.new.XXXXXX") || fail "$E_GENERIC" "could not stage $cf"
    _site_domain_strip "$cf" "$domain" > "$cand"
    _route_apply "$cand"
    audit_log "_route_do domain-rm" ok 0 -- "by=$by" "$domain"
    ok "removed $domain; the folder is still online at its /s/ address" '{domain:$d, removed:true}' --arg d "$domain"
    return 0
  fi

  # add: <folder> is the caller's own; root and claude name <seat>/<folder>.
  local seat folder
  if [[ "$arg" == */* ]]; then
    seat="${arg%%/*}"; folder="${arg#*/}"
    (( privileged )) || [[ "$seat" == "$by" ]] \
      || fail "$E_PERMISSION" "$arg is not your folder; you can add a domain only for a folder under $SITES_ROOT/$by/"
  else
    (( privileged )) && [[ "$by" == root ]] && fail "$E_USAGE" "as root, name the folder as <agent>/<folder>"
    seat="$by"; folder="$arg"
  fi
  [[ "$folder" == */* ]] && fail "$E_VALIDATION" "a folder is one name directly under $SITES_ROOT/$seat/ (no sub-paths)"
  _site_seat_ok "$seat" || fail "$E_VALIDATION" "'${seat:0:40}' is not an agent name"
  _site_folder_ok "$folder" || fail "$E_VALIDATION" "folder '${folder:0:40}': lowercase letters, digits, dots, dashes and underscores, up to 64"

  if [[ -n "$found" ]]; then
    [[ "$ffolder" == "$seat/$folder" ]] \
      && fail "$E_CONFLICT" "$domain already serves $seat/$folder" \
      || fail "$E_CONFLICT" "$domain already serves ${ffolder} (by ${found}); remove it first with: site domain rm $domain"
  fi
  _site_domain_reserved "$domain" "$boxd" \
    && fail "$E_PERMISSION" "$domain is one of this server's own names; add a domain you own"
  _site_domain_served "$cf" "$domain" \
    && fail "$E_CONFLICT" "$domain is already served on this server by something else"
  _site_folder_check "$seat" "$folder" || fail "$E_NOT_FOUND" "$_SITE_FOLDER_WHY"
  local mine; mine=$(awk -v s="$seat" '$3 == s' <<<"$rows" | grep -c .) || mine=0
  (( mine < SITE_DOMAIN_MAX )) || fail "$E_CONFLICT" "$seat already has $SITE_DOMAIN_MAX domains; remove one first"
  _site_dns_check "$domain" || fail "$E_VALIDATION" "$_SITE_DNS_WHY"

  local cand; cand=$(mktemp "${cf}.new.XXXXXX") || fail "$E_GENERIC" "could not stage $cf"
  _site_domain_render "$cf" "$domain" "$seat" "$folder" > "$cand"
  _route_apply "$cand"
  audit_log "_route_do domain-add" ok 0 -- "by=$by" "$domain" "$seat/$folder"
  ok "https://$domain/ now serves $SITES_ROOT/$seat/$folder (the HTTPS certificate can take a minute)" \
    '{domain:$d, folder:$f, by:$b, url:("https://" + $d + "/")}' --arg d "$domain" --arg f "$seat/$folder" --arg b "$seat"
}

# DIVE-9847: a removed seat's domains go with it (called beside
# route_remove_seat in delete_agent_user). Never exits.
site_domain_remove_seat() {
  local seat="$1" cf d f by
  _route_trust_env
  cf="$ROUTE_CADDYFILE"
  [[ -n "$seat" && "$seat" != root && "$seat" != claude && -f "$cf" ]] || return 0
  { exec 9>"$ROUTE_LOCK"; } 2>/dev/null && flock -w 30 9 2>/dev/null || true
  local -a names=()
  local rows; rows=$(_site_domain_lines "$cf")
  while read -r d f by; do [[ -n "$d" && "$by" == "$seat" ]] && names+=("$d"); done <<<"$rows"
  (( ${#names[@]} )) || { exec 9>&-; return 0; }
  local cand rc=0
  cand=$(mktemp "${cf}.new.XXXXXX" 2>/dev/null) || rc=2
  if (( rc == 0 )); then
    _site_domain_strip "$cf" "${names[@]}" > "$cand"
    _route_try_apply "$cand" || rc=$?
  fi
  if (( rc == 0 )); then
    declare -F audit_log >/dev/null 2>&1 && audit_log "agent rm" "site-domain-removed" 0 -- "by=${seat}" "${names[@]}"
    step "removed domain(s) ${names[*]} added by ${seat}"
  else
    warn "domain(s) ${names[*]} added by ${seat} still serve its folder (caddy apply rc ${rc}${_ROUTE_APPLY_WHY:+: ${_ROUTE_APPLY_WHY}}). Remove them with: sudo 5dive site domain rm <domain>"
  fi
  exec 9>&-
  return 0
}
