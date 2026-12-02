#!/usr/bin/env bash
# DIVE-9847: `5dive site domain add|rm|ls` — any seat points a client's own
# domain at one of its OWN published site folders, through the _route_do rail.
# Refused: a domain not pointed at this box (with what to set), the box's own
# and the platform's names, another seat's folder, a link or a path outside it,
# a name already served. `agent rm` takes a seat's domains down with it.
# CADDY_BIN=<real caddy> also validates every written file with real Caddy.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" || true
cd "$(dirname "$0")/.."
SRC=src; TMP=$(mktemp -d /tmp/site-domain.XXXXXX)
trap 'rc=$?; rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT
export STATE_DIR="$TMP/state"
mkdir -p "$STATE_DIR"
export SITES_ROOT="$TMP/sites"
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh lib/state.sh lib/audit.sh \
  lib/registry.sh lib/verify_policy.sh cmd_route.sh cmd_site.sh; do
  source "$SRC/$f"
done
set +e
P=0; F=0
pass(){ P=$((P+1)); printf 'ok   %s\n' "$1"; }
bad(){ F=$((F+1)); printf 'FAIL %s\n' "$1" >&2; }
audit_log(){ printf 'AUDIT %s\n' "$*" >>"$TMP/audit"; }

CF="$TMP/Caddyfile"; PROV="$TMP/provisioning.env"
cat >"$CF" <<'EOF'
{
    admin off
}

box.example.oinoa.com {
    handle /s/* {
        reverse_proxy 127.0.0.1:3106
    }
    handle /files/* {
        reverse_proxy localhost:3101
    }
}

legacy.example.net {
    respond "hand-made" 200
}
EOF
printf 'FIVE_DOMAIN=box.example.oinoa.com\nFIVE_SERVER_IP=203.0.113.7\n' >"$PROV"
if [[ -n "${CADDY_BIN:-}" ]]; then REAL=1; CB="$CADDY_BIN"; else
  REAL=0; printf '#!/usr/bin/env bash\n[[ "$1" == validate ]]\n' >"$TMP/caddy"; chmod +x "$TMP/caddy"; CB="$TMP/caddy"; fi
export ROUTE_CADDYFILE="$CF" ROUTE_PROVISIONING="$PROV" ROUTE_CADDY_BIN="$CB" ROUTE_LOCK="$TMP/route.lock" ROUTE_RELOAD_CMD=true
ME=$(command id -u)
_gate_uid_to_agent(){ case "$1" in 1042) printf felix ;; 1043) printf olivia ;; *) printf '' ;; esac; }
# felix's files are the harness user's; olivia's uid owns nothing here.
WHO=agent-felix
id(){ case "$1 ${2:-}" in
  "-u agent-felix") echo "$ME" ;; "-u agent-olivia") echo 99999 ;; "-u claude") echo 99998 ;;
  "-un ") echo "$WHO" ;; *) command id "$@" ;; esac; }
# DNS seam: "<name> <addr>" lines; the box is 203.0.113.7 and 2001:db8::7.
: >"$TMP/dns"
_site_lookup(){ awk -v n="$1" '$1 == n { print $2 }' "$TMP/dns" | sort -u; }
_site_box_addrs(){ printf '203.0.113.7\n2001:db8::7\n'; }
dns(){ printf '%s %s\n' "$1" "$2" >>"$TMP/dns"; }
run(){ ( JSON_MODE=1; _site_domain_exec "$@" ) 2>&1 | grep '^{' | tail -1; }
blk(){ awk -v n="$1" '$0 == "# 5dive-site-domain:begin " n || index($0, "# 5dive-site-domain:begin " n " ") == 1 { f = 1 } f { print } f && $0 == ("# 5dive-site-domain:end " n) { f = 0 }' "$CF"; }
real_ok(){ (( REAL )) || return 0; "$CB" validate --config "$CF" --adapter caddyfile >/dev/null 2>&1; }

mkdir -p "$SITES_ROOT/felix/shop/sub" "$SITES_ROOT/felix/blog" "$SITES_ROOT/olivia/shop"
echo '<h1>shop</h1>' >"$SITES_ROOT/felix/shop/index.html"
ln -s "$SITES_ROOT/felix/shop" "$SITES_ROOT/felix/linked"
ORIG=$(cat "$CF")

# ── add: a domain pointed here, a folder of the caller's own ──────────────────
dns shop.example.org 203.0.113.7
R=$(run 1042 domain-add shop.example.org shop)
jq -e '.ok and .data.domain == "shop.example.org" and .data.folder == "felix/shop" and .data.url == "https://shop.example.org/"' <<<"$R" >/dev/null \
  && pass 'add answers the domain, the folder and its https address' || bad "add ($R)"
B=$(blk shop.example.org)
[[ "$B" == *"shop.example.org {"* && "$B" == *"rewrite * /s/felix/shop{uri}"* && "$B" == *"reverse_proxy 127.0.0.1:3106 {"* \
   && "$B" == *"header_down Location ^/s/felix/shop/ /"* ]] \
  && pass 'the block serves the folder through the sandboxed sites server, /s/ hidden from redirects' || bad "block ($B)"
[[ "$B" == *"@5dive_up expression {path}.contains('..')"* && "$B" == *"respond @5dive_up 404"* ]] \
  && pass 'a ".." path is refused before the rewrite (no climbing to a sibling folder)' || bad "dotdot guard ($B)"
[[ "$B" != *file_server* ]] && pass 'no file_server in the main Caddy (it follows symlinks to its own keys)' || bad 'file_server in main'
[[ "$(_site_domain_lines)" == "shop.example.org felix/shop felix" ]] && pass 'the fence lists domain, folder and owner' || bad "lines ($(_site_domain_lines))"
grep -q '^AUDIT _route_do domain-add ok 0 -- by=felix shop.example.org felix/shop$' "$TMP/audit" && pass 'add is audited with the caller' || bad "audit ($(cat "$TMP/audit"))"
real_ok && pass "the written Caddyfile validates (real caddy: $REAL)" || bad 'real caddy validate after add'
[[ -z "$(_route_list_lines)" ]] && pass 'route ls does not see a domain block' || bad 'route lines'

# ── DNS: refused until the domain points here, with what to set ───────────────
BEFORE=$(cat "$CF")
R=$(run 1042 domain-add new.example.org shop)
M=$(jq -r '.error.message // .message // empty' <<<"$R")
jq -e '.ok == false' <<<"$R" >/dev/null && [[ "$R" == *"does not resolve yet"* && "$R" == *"A record to 203.0.113.7"* && "$R" == *"AAAA record to 2001:db8::7, or no AAAA"* ]] \
  && pass 'a domain that does not resolve is refused, saying which records to set' || bad "no-resolve ($R)"
dns elsewhere.example.org 198.51.100.9
R=$(run 1042 domain-add elsewhere.example.org shop)
[[ "$R" == *"points at 198.51.100.9, not at this server"* && "$R" == *"A record to 203.0.113.7"* ]] \
  && pass 'a domain pointed elsewhere is refused, naming where it points and what to set' || bad "elsewhere ($R)"
dns split.example.org 203.0.113.7; dns split.example.org 2001:db8::99
R=$(run 1042 domain-add split.example.org shop)
[[ "$R" == *"points at 2001:db8::99"* ]] && pass 'an AAAA record pointing elsewhere is refused too (every address must be this box)' || bad "split ($R)"
dns v6.example.org 2001:db8::7
R=$(run 1042 domain-add v6.example.org blog); jq -e '.ok' <<<"$R" >/dev/null && pass 'a domain on this box by AAAA only is accepted' || bad "v6 ($R)"
run 1042 domain-rm v6.example.org >/dev/null
[[ "$(cat "$CF")" == "$BEFORE" ]] && pass 'every refusal left the Caddyfile untouched' || bad 'refusal wrote'

# ── names that are never the client's ─────────────────────────────────────────
for d in box.example.oinoa.com x.box.example.oinoa.com other-box.oinoa.com oinoa.com my.5dive.ai 5dive.app; do
  dns "$d" 203.0.113.7
  R=$(run 1042 domain-add "$d" shop)
  [[ "$R" == *"one of this server's own names"* ]] && pass "refused: $d (the box's own or a platform name)" || bad "reserved $d ($R)"
done
dns legacy.example.net 203.0.113.7
R=$(run 1042 domain-add legacy.example.net shop)
[[ "$R" == *"already served on this server by something else"* ]] && pass 'a name the Caddyfile already serves is refused' || bad "served ($R)"
R=$(run 1042 domain-add shop.example.org blog)
[[ "$R" == *"already serves felix/shop"* ]] && pass 'a domain this verb already added is refused (rm it first)' || bad "dup ($R)"
for d in 203.0.113.7 '*.example.org' example 'a_b.example.org' '-x.example.org' 'x..example.org'; do
  R=$(run 1042 domain-add "$d" shop)
  [[ "$R" == *"is not a domain name"* ]] && pass "refused as not a domain: $d" || bad "bad name $d ($R)"
done

# ── folders: only the caller's own, real, under its own root ──────────────────
dns ok.example.org 203.0.113.7
R=$(run 1042 domain-add ok.example.org olivia/shop)
[[ "$R" == *"is not your folder"* ]] && pass "another seat's folder is refused" || bad "foreign ($R)"
R=$(run 1043 domain-add ok.example.org shop)
[[ "$R" == *"does not belong to olivia"* ]] && pass 'a folder in your name that another user owns is refused' || bad "owner ($R)"
R=$(run 1042 domain-add ok.example.org linked)
[[ "$R" == *"a link is not accepted"* ]] && pass 'a symlinked folder is refused' || bad "symlink ($R)"
R=$(run 1042 domain-add ok.example.org nope)
[[ "$R" == *"no folder $SITES_ROOT/felix/nope"* ]] && pass 'a folder that does not exist is refused, naming where to make it' || bad "missing ($R)"
for fo in shop/sub ../olivia .hidden 'a b'; do
  R=$(run 1042 domain-add ok.example.org "$fo")
  jq -e '.ok == false' <<<"$R" >/dev/null && [[ "$(_site_domain_lines | grep -c ok.example.org)" == 0 ]] \
    && pass "refused folder: $fo" || bad "folder $fo ($R)"
done
R=$(run 0 domain-add ok.example.org shop)
[[ "$R" == *"name the folder as <agent>/<folder>"* ]] && pass 'root must name the seat' || bad "root bare ($R)"
R=$(run 0 domain-add ok.example.org felix/blog)
jq -e '.ok and .data.folder == "felix/blog"' <<<"$R" >/dev/null && [[ "$(_site_domain_lines | grep ok.example.org)" == "ok.example.org felix/blog felix" ]] \
  && pass "root adds for a seat's folder; the seat owns it (by=felix)" || bad "root add ($R)"
R=$(run 1077 domain-add ok2.example.org shop)
[[ "$R" == *"is not an agent seat"* ]] && pass 'a caller that is not a seat is refused' || bad "non-seat ($R)"

# ── ls: per seat ───────────────────────────────────────────────────────────────
mkdir -p "$SITES_ROOT/olivia/page"
id(){ case "$1 ${2:-}" in
  "-u agent-felix") echo 99997 ;; "-u agent-olivia") echo "$ME" ;; "-u claude") echo 99998 ;;
  "-un ") echo "$WHO" ;; *) command id "$@" ;; esac; }
dns olivia.example.org 203.0.113.7
R=$(run 1043 domain-add olivia.example.org page); jq -e '.ok' <<<"$R" >/dev/null && pass 'a second seat adds its own' || bad "olivia add ($R)"
WHO=agent-felix
L=$( (JSON_MODE=1; cmd_site domain ls --json) 2>&1 | grep '^{' | tail -1)
[[ "$(jq -c '[.data.domains[].domain] | sort' <<<"$L")" == '["ok.example.org","shop.example.org"]' ]] \
  && pass 'ls as felix: his only' || bad "ls felix ($L)"
WHO=agent-olivia
L=$( (JSON_MODE=1; cmd_site domain ls --json) 2>&1 | grep '^{' | tail -1)
[[ "$(jq -c '[.data.domains[].domain]' <<<"$L")" == '["olivia.example.org"]' ]] && pass 'ls as olivia: hers only' || bad "ls olivia ($L)"
WHO=claude
L=$( (JSON_MODE=1; cmd_site domain ls --json) 2>&1 | grep '^{' | tail -1)
[[ "$(jq '.data.domains | length' <<<"$L")" == 3 ]] && pass 'ls as claude: all of them' || bad "ls claude ($L)"

# ── rm: owner only; add then rm is byte-identical ─────────────────────────────
R=$(run 1043 domain-rm shop.example.org)
[[ "$R" == *"belongs to felix"* ]] && pass "rm of another seat's domain is refused" || bad "rm foreign ($R)"
R=$(run 1042 domain-rm nothere.example.org)
[[ "$R" == *"no domain 'nothere.example.org'"* ]] && pass 'rm of an unknown domain says so' || bad "rm unknown ($R)"
R=$(run 1042 domain-rm legacy.example.net)
[[ "$R" == *"no domain 'legacy.example.net' added with"* && "$(cat "$CF")" == *'respond "hand-made" 200'* ]] \
  && pass 'rm never touches a block this verb did not write' || bad "rm legacy ($R)"
R=$(run 1042 domain-rm ok.example.org); jq -e '.ok and .data.removed' <<<"$R" >/dev/null && pass 'rm by the owner' || bad "rm ($R)"

# ── agent rm: the seat's domains go with it, others stay ──────────────────────
step(){ :; }; warn(){ printf 'WARN %s\n' "$*" >&2; }
site_domain_remove_seat felix
[[ "$(_site_domain_lines)" == "olivia.example.org olivia/page olivia" ]] && pass "removing felix takes felix's domains down, olivia's stay" || bad "remove seat ($(_site_domain_lines))"
real_ok && pass 'the file still validates after the removals' || bad 'real validate after removals'
run 1043 domain-rm olivia.example.org >/dev/null
[[ "$(cat "$CF")" == "$ORIG" ]] && pass 'every add, then its removal, leaves the Caddyfile byte for byte as it was' || bad "not identical: $(diff <(printf '%s\n' "$ORIG") "$CF")"

# ── cap per seat ────────────────────────────────────────────────────────────────
id(){ case "$1 ${2:-}" in "-u agent-felix") echo "$ME" ;; "-un ") echo "$WHO" ;; *) command id "$@" ;; esac; }
for i in $(seq 1 10); do dns "c$i.example.org" 203.0.113.7; run 1042 domain-add "c$i.example.org" shop >/dev/null; done
dns c11.example.org 203.0.113.7
R=$(run 1042 domain-add c11.example.org shop)
[[ "$(_site_domain_lines | grep -c .)" == 10 && "$R" == *"already has 10 domains"* ]] && pass 'a seat holds at most 10 domains' || bad "cap ($R)"
site_domain_remove_seat felix

# ── the rail: _route_do carries exactly these two shapes ──────────────────────
D=$(sed -n '/^cmd_route_delegated() {/,/^}/p' "$SRC/cmd_route.sh")
grep -q 'domain-add) (( ${#wire\[@\]} == 4 ))' <<<"$D" && grep -q 'domain-rm)  (( ${#wire\[@\]} == 3 ))' <<<"$D" \
  && pass '_route_do takes domain-add (domain, folder) and domain-rm (domain), nothing else new' || bad 'delegated arity'
grep -q 'site_domain_remove_seat "$name"' "$SRC/cmd_agent_create.sh" && pass 'agent rm calls the domain removal' || bad 'agent rm hook'
grep -qx '  src/cmd_site.sh' build.sh && pass 'the bundle includes cmd_site.sh' || bad 'build.sh'
( cmd_site domain add onlyone ) >/dev/null 2>&1; [[ $? -ne 0 ]] && pass 'add with no folder is a usage error' || bad 'usage'

printf '\n%d passed, %d failed\n' "$P" "$F"
(( F == 0 ))
