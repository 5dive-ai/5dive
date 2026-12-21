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
#   route set <name> --public|--private|--title=<t>|--icon=</path>  (DIVE-9579)
#   route invite <name> --to=<who> | --rm=<n>                        (DIVE-9679)
# DIVE-9579: an app is PRIVATE unless added with --public. Its block answers only
# a browser holding that app's key in a cookie (Caddy's own matchers, no extra
# service); everyone else gets a "this app is private" page. The key reaches the
# owner one way: `route ls --json` (over the owner's signed-in tunnel) hands the
# app an `open_url` carrying it, which sets the cookie and drops the key from the
# address. «My apps» in the 5dive app is that list, one row per route.
# DIVE-9579 (redesign): a route may carry a display title and an icon path on the
# app, as `# 5dive-route:title|icon` comment lines inside its fence. The icon path
# (default /favicon.ico) answers without the key, so the owner's list can draw it.
# `route set` changes visibility, title or icon in place (the owner's app: Make
# private/public, Rename); the key of a route that stays private is kept.
# DIVE-9679: the owner can invite one person: a SECOND key on the same gate
# (`@5dive_open_<id>_<n>` and `@5dive_in_<id>_<n>`), its label kept as a
# `# 5dive-route:guest <n> <label>` line inside the fence. Removing it drops that
# key only; the owner's key never changes, and making the app public drops all.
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
ROUTE_RESERVED_PATHS=" shell browser s a files api secret hooks "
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

# DIVE-9865: a box whose only name is <name>.5dive.app has ONE address and one
# certificate: no wildcard record, and .app has no self-signed fallback, so a
# <app>.<name>.5dive.app block would never resolve and would cost a second
# certificate. There every route is a path: a bare name means /<name>.
# A partner server with one name (<name>.<partner domain>) is the same shape;
# provisioning says so with FIVE_ONE_NAME=1 in provisioning.env.
_route_one_address() {
  local d; d=$(_route_domain) || return 1
  [[ "$d" == *.5dive.app ]] && return 0
  [[ -r "$ROUTE_PROVISIONING" && "$(sed -n 's/^FIVE_ONE_NAME=//p' "$ROUTE_PROVISIONING" | tail -1)" =~ ^\"?1\"?$ ]]
}
# _route_norm <name|/name> — the name as this box stores it.
_route_norm() { if [[ "$1" != /* ]] && _route_one_address; then printf '/%s' "$1"; else printf '%s' "$1"; fi; }

# _route_url <name|/name> — the public link a route answers on.
_route_url() {
  local d; d=$(_route_domain) || d="<your-domain>"
  if [[ "$1" == /* ]] || _route_one_address; then printf 'https://%s/%s/' "$d" "${1#/}"; else printf 'https://%s.%s/' "$1" "$d"; fi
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
    inb && line ~ /^@5dive_open_[a-z0-9-]+ query (5dive_key|app_key)=[0-9a-f]+$/ { sub(/.*_key=/, "", line); print line; exit }' "$cf"
}

# DIVE-9714: the query parameter a private route's open link carries. A box set
# to `config unbranded-links=on` (DIVE-9823) hands a link with no brand in it:
# app_key, and a plain locked page. Every other box keeps 5dive_key, so every
# link already handed out keeps working. A route keeps the parameter it was
# written with: a rewrite (route set, an invite) of a block that already checks
# app_key keeps app_key and the plain page, whatever the setting says now, so
# a link already handed out (the owner's or a guest's) never starts to hit the
# locked page. _ROUTE_KEEP_UNBRANDED is set by the rewrite, from the old block.
_route_unbranded() { [[ "${_ROUTE_KEEP_UNBRANDED:-}" == 1 ]] && return 0; box_unbranded_links; }
_route_new_key_param() { if _route_unbranded; then printf 'app_key'; else printf '5dive_key'; fi; }

# _route_key_param <name> [caddyfile] — the parameter a private route's block
# checks (5dive_key when the block names none it knows).
_route_key_param() {
  local name="$1" cf="${2:-$ROUTE_CADDYFILE}" p=""
  [[ -r "$cf" ]] && p=$(awk -v n="$name" '
    { line = $0; sub(/^[ \t]+/, "", line) }
    line ~ "^# 5dive-route:begin " && $3 == n { inb = 1; next }
    inb && line == "# 5dive-route:end " n { exit }
    inb && line ~ /^@5dive_open_[a-z0-9-]+ query app_key=[0-9a-f]+$/ { print "app_key"; exit }' "$cf")
  printf '%s' "${p:-5dive_key}"
}

# DIVE-9579: a route's display title or icon path ("" when it has none), from
# the `# 5dive-route:<field> <value>` lines inside its fence.
_route_meta() {
  local name="$1" field="$2" cf="${3:-$ROUTE_CADDYFILE}"
  [[ -r "$cf" ]] || return 0
  awk -v n="$name" -v f="# 5dive-route:$2 " '
    { line = $0; sub(/^[ \t]+/, "", line) }
    line ~ "^# 5dive-route:begin " && $3 == n { inb = 1; next }
    inb && line == "# 5dive-route:end " n { exit }
    inb && index(line, f) == 1 { print substr(line, length(f) + 1); exit }' "$cf"
}

# DIVE-9679: the people invited to a private route, one "<n> <key> <label>" line
# each: the label from `# 5dive-route:guest <n> <label>`, the key from that
# guest's own open matcher. A guest line with no key (hand-edited) is skipped.
_route_guests() {
  local name="$1" cf="${2:-$ROUTE_CADDYFILE}"
  [[ -r "$cf" ]] || return 0
  awk -v n="$name" '
    { line = $0; sub(/^[ \t]+/, "", line) }
    line ~ "^# 5dive-route:begin " && $3 == n { inb = 1; next }
    inb && line == "# 5dive-route:end " n { inb = 0; exit }
    inb && line ~ /^# 5dive-route:guest [0-9]+ / {
      split(line, w, " "); g = w[3]; lab = line; sub(/^# 5dive-route:guest [0-9]+ /, "", lab)
      if (!(g in label)) { label[g] = lab; order[++cnt] = g } next }
    inb && line ~ /^@5dive_open_[a-z0-9-]+_[0-9]+ query (5dive_key|app_key)=[0-9a-f]+$/ {
      split(line, w, " "); g = w[1]; sub(/.*_/, "", g); k = line; sub(/.*_key=/, "", k); key[g] = k }
    END { for (i = 1; i <= cnt; i++) { g = order[i]; if (key[g] != "") print g " " key[g] " " label[g] } }' "$cf"
}
ROUTE_GUEST_MAX=20

# A guest's label: what the owner calls them ("Mom"), held to a title's rule (one line, 1-120 bytes).
_route_label_ok() { _route_title_ok "$1"; }

# A title the owner reads: 1-120 bytes, no control characters (it lives on one
# Caddyfile comment line). An icon: a path on the app, plain characters, no "..".
_route_title_ok() { [[ -n "$1" && ${#1} -le 120 && "$1" != *[[:cntrl:]]* && "$1" != [[:space:]]* && "$1" != *[[:space:]] ]]; }
_route_icon_ok() { [[ "$1" =~ ^/[A-Za-z0-9._~/-]{1,120}$ && "$1" != *..* ]]; }

# A fresh key: 128 random bits, hex, so it is safe in a Caddyfile, a cookie and a URL.
_route_new_key() { od -An -tx1 -N16 /dev/urandom | tr -d ' \n'; }

# What a stranger sees at a private app's address.
ROUTE_PRIVATE_PAGE='<!DOCTYPE html><html><head><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"><title>Private app</title></head><body style=\"font-family:system-ui;max-width:28rem;margin:4rem auto;padding:0 1rem\"><h1>This app is private</h1><p>Its owner opens it from My apps in the 5dive app.</p><p><a href=\"https://my.5dive.ai\">Open 5dive</a></p></body></html>'
# DIVE-9714/9823: with `config unbranded-links=on` the page names no one.
ROUTE_PRIVATE_PAGE_NEUTRAL='<!DOCTYPE html><html><head><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"><title>Private app</title></head><body style=\"font-family:system-ui;max-width:28rem;margin:4rem auto;padding:0 1rem\"><h1>This app is private</h1><p>Only its owner can open it, from their list of apps.</p></body></html>'

# DIVE-10723: the unbranded page names the box's own app when the box says
# which (config unbranded-app-name / unbranded-app-url, set on a partner's
# all-in box), else no one. Both values are validated plain text (verify_policy.sh).
_route_private_page_neutral() {
  local name url
  name=$(box_unbranded_app_name 2>/dev/null || true)
  url=$(box_unbranded_app_url 2>/dev/null || true)
  if [[ -z "$name" ]]; then printf '%s' "$ROUTE_PRIVATE_PAGE_NEUTRAL"; return 0; fi
  local body="<h1>This app is private</h1><p>Its owner opens it in the ${name} app.</p>"
  [[ -n "$url" ]] && body+="<p><a href=\\\"${url}\\\">Open ${name}</a></p>"
  printf '%s' "${ROUTE_PRIVATE_PAGE_NEUTRAL%%<h1>*}${body}</body></html>"
}

# _route_private_body <indent> <name> <port> <key> <home> <icon> [<guests>] — the handlers
# of a private route: the open link sets the cookie and moves to <home> (the key
# leaves the address bar), the cookie passes, the icon path passes (the owner's
# list draws it from another site, with no cookie), anything else gets the page.
# The cookie and matcher names carry the route name: path routes share one site.
# Each invited guest (DIVE-9679, "<n> <key> <label>" lines) gets the same pair of
# handlers for its own key, matcher names suffixed _<n>; the cookie name is the same.
# `redir *`: a bare `redir / 303` reads "/" as a path MATCHER and redirects to "303".
_route_private_body() {
  local i="$1" n="$2" p="$3" k="$4" home="$5" icon="${6:-/favicon.ico}" guests="${7:-}" title="${8:-}" id="${2#/}" cpath="/"
  [[ "$n" == /* ]] && cpath="$n/"
  printf '%s@5dive_icon_%s path %s\n' "$i" "$id" "$icon"
  printf '%shandle @5dive_icon_%s {\n' "$i" "$id"
  printf '%s    reverse_proxy 127.0.0.1:%s\n' "$i" "$p"
  printf '%s}\n' "$i"
  local kp; kp=$(_route_new_key_param)
  _route_key_handlers "$i" "$id" "" "$p" "$k" "$home" "$cpath" "$kp" "$n" "$title" "$icon"
  local gn gk _gl
  while read -r gn gk _gl; do
    [[ "$gn" =~ ^[0-9]+$ && "$gk" =~ ^[0-9a-f]{32}$ ]] || continue
    _route_key_handlers "$i" "$id" "_$gn" "$p" "$gk" "$home" "$cpath" "$kp" "$n" "$title" "$icon"
  done <<<"$guests"
  printf '%shandle {\n' "$i"
  printf '%s    header Content-Type "text/html; charset=utf-8"\n' "$i"
  local page="$ROUTE_PRIVATE_PAGE"
  _route_unbranded && page=$(_route_private_page_neutral)
  printf '%s    respond "%s" 403\n' "$i" "$page"
  printf '%s}\n' "$i"
}

# _route_key_handlers <indent> <id> <suffix> <port> <key> <home> <cookie path> [<key param>] [<name> <title> <icon>] —
# one key's open link (sets the cookie, drops the key from the address) and its
# cookie pass. The owner's key has no suffix; a guest's is _<n>.
# DIVE-9925: the open link on the install page lands back on the install page
# (My apps' «Install on phone»), and behind the cookie the block answers the
# app's /__5dive/ install paths (_route_pwa_handlers) before the app itself.
_route_key_handlers() {
  local i="$1" id="$2" sx="$3" p="$4" k="$5" home="$6" cpath="$7" kp="${8:-5dive_key}" n="${9:-}" title="${10:-}" icon="${11:-}"
  printf '%s@5dive_open_%s%s query %s=%s\n' "$i" "$id" "$sx" "$kp" "$k"
  printf '%shandle @5dive_open_%s%s {\n' "$i" "$id" "$sx"
  printf '%s    header Set-Cookie "5dive_app_%s=%s; Path=%s; Max-Age=31536000; HttpOnly; Secure; SameSite=Lax"\n' "$i" "$id" "$k" "$cpath"
  if [[ -n "$n" ]]; then
    local pp; pp=$(_route_pwa_path)
    # ?lang=ru on the install link survives the hop that drops the key
    # (a fixed value, never the request's own text).
    printf '%s    @5dive_ru_%s%s {\n%s        path %s/app\n%s        query lang=ru\n%s    }\n' "$i" "$id" "$sx" "$i" "$pp" "$i" "$i"
    printf '%s    redir @5dive_ru_%s%s %s%s/app?lang=ru 303\n' "$i" "$id" "$sx" "$home" "${pp#/}"
    printf '%s    redir %s/app %s%s/app 303\n' "$i" "$pp" "$home" "${pp#/}"
  fi
  printf '%s    redir * %s 303\n' "$i" "$home"
  printf '%s}\n' "$i"
  printf '%s@5dive_in_%s%s header Cookie *5dive_app_%s=%s*\n' "$i" "$id" "$sx" "$id" "$k"
  printf '%shandle @5dive_in_%s%s {\n' "$i" "$id" "$sx"
  if [[ -n "$n" ]]; then
    _route_pwa_handlers "$i    " "$n" "$home" "$title" "$icon" "${home}?${kp}=${k}"
    printf '%s    handle {\n' "$i"
    printf '%s        reverse_proxy 127.0.0.1:%s\n' "$i" "$p"
    printf '%s    }\n' "$i"
  else
    printf '%s    reverse_proxy 127.0.0.1:%s\n' "$i" "$p"
  fi
  printf '%s}\n' "$i"
}

# ── DIVE-9925: every app installs on a phone as its own home-screen app ──────
# lodar 2026-12-03: the apps the agents build should each install on a phone in
# one tap, with their own name and icon. A browser installs a page that links a
# web app manifest, and the agent's own files are never rewritten, so the
# route's block itself answers four paths beside the app, under /__5dive/:
#   app                    the install page My apps opens: it links the manifest
#                          and offers the install (Android: the browser's own
#                          prompt behind one button; iPhone: Share, then Add to
#                          Home Screen); opened from the home screen, it goes
#                          straight to the app.
#   manifest.webmanifest   the app's title and icon, display standalone,
#                          start_url and scope the app's home.
#   sw.js                  a minimal worker, scoped to /__5dive/ ONLY: it never
#                          sits in front of the agent's pages and never replaces
#                          a worker the agent registered itself.
#   icon.svg               a letter icon, for an app whose own icon (default
#                          /favicon.ico) is too small for a home screen.
# On a private route they answer only behind a key (inside each key's cookie
# pass), and the manifest's start_url carries that key: the installed app sets
# its own cookie on launch (an iPhone home-screen app has its own cookie jar),
# then lands on the app's home with the key gone from the address.
# A title reaches respond bodies, where Caddy expands {placeholders} ({file.*}
# reads a file, {env.*} a secret): _route_pwa_text drops braces, quotes,
# backslashes and markup before it gets there.
ROUTE_PWA_PATH=/__5dive
# A box set to `config unbranded-links=on` (DIVE-9823) serves the same
# four paths under /__app, so the install link a person taps names no brand.
# A block keeps the path it was written with until it is written again.
ROUTE_PWA_PATH_NEUTRAL=/__app
_route_pwa_path() {
  if [[ "${_ROUTE_KEEP_PWA_NEUTRAL:-}" == 1 ]] || _route_unbranded; then printf '%s' "$ROUTE_PWA_PATH_NEUTRAL"; else printf '%s' "$ROUTE_PWA_PATH"; fi
}
_route_pwa_text() { printf '%s' "$1" | tr -d '"\\{}<>&`$' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//'; }
# «password-vault» → «Password vault»: the name My apps shows for an app with no title.
_route_pwa_label() { local l="${1#/}"; l="${l//-/ }"; printf '%s' "${l^}"; }

# _route_pwa_handlers <indent> <name> <home> <title> <icon> <start> — the four
# /__5dive/ paths, for a block whose app answers at <home> (/ or /<name>/).
# Every quote below is \" : these are Caddyfile respond bodies.
_route_pwa_handlers() {
  local i="$1" name="$2" home="$3" icon="${5:-}" start="$6" t q='\"' letter
  t=$(_route_pwa_text "$4"); [[ -n "$t" ]] || t=$(_route_pwa_label "$name")
  letter=$(printf '%s' "${name#/}" | cut -c1 | tr '[:lower:]' '[:upper:]')
  local pp; pp=$(_route_pwa_path)
  local base="${home}${pp#/}/" own="" img
  # The app's own icon when it named one; the default favicon is rarely big enough.
  [[ -n "$icon" && "$icon" != /favicon.ico ]] && own="${home}${icon#/}"
  img="${own:-${base}icon.svg}"
  local icons="{${q}src${q}:${q}${base}icon.svg${q},${q}sizes${q}:${q}any${q},${q}type${q}:${q}image/svg+xml${q},${q}purpose${q}:${q}any maskable${q}}"
  [[ -n "$own" ]] && icons="{${q}src${q}:${q}${own}${q},${q}sizes${q}:${q}any${q}},${icons}"
  local man="{${q}name${q}:${q}${t}${q},${q}short_name${q}:${q}${t}${q},${q}id${q}:${q}${home}${q},${q}start_url${q}:${q}${start}${q},${q}scope${q}:${q}${home}${q},${q}display${q}:${q}standalone${q},${q}background_color${q}:${q}#ffffff${q},${q}theme_color${q}:${q}#ffffff${q},${q}icons${q}:[${icons}]}"
  local svg="<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 512 512'><rect width='512' height='512' fill='#2f6fed'/><text x='256' y='256' dy='.35em' font-family='system-ui,-apple-system,Segoe UI,Roboto,sans-serif' font-size='280' font-weight='600' text-anchor='middle' fill='#ffffff'>${letter}</text></svg>"
  local sw="self.addEventListener('install',function(){self.skipWaiting()});self.addEventListener('activate',function(e){e.waitUntil(self.clients.claim())});self.addEventListener('fetch',function(e){e.respondWith(fetch(e.request))});"
  local js="var d=document,n=navigator,b=d.getElementById('i'),p=null;"
  js+="if(matchMedia('(display-mode: standalone)').matches||n.standalone===true)location.replace('${home}');"
  js+="if(n.serviceWorker)n.serviceWorker.register('sw.js').catch(function(){});"
  js+="function show(x){d.getElementById(x).hidden=false}function hide(x){d.getElementById(x).hidden=true}"
  js+="if(/iPhone|iPad|iPod/.test(n.userAgent)||(n.platform==='MacIntel'&&n.maxTouchPoints>1)){show('ios');show('ios2')}else setTimeout(function(){if(!p&&b.hidden)show('m')},1500);"
  js+="addEventListener('beforeinstallprompt',function(e){e.preventDefault();p=e;b.hidden=false;hide('m')});"
  js+="b.onclick=function(){if(!p)return;p.prompt();p.userChoice.then(function(c){if(c.outcome==='accepted'){b.hidden=true;show('ok')}});p=null};"
  js+="addEventListener('appinstalled',function(){b.hidden=true;hide('m');show('ok')});"
  # The page's own words in ru: ?lang=ru|en on the link, else the phone's language.
  # No backslash and no double quote: the script lives in a Caddyfile respond body.
  js+="var L=(location.search.match(/[?&]lang=(ru|en)(&|$)/)||[])[1]||String((n.languages&&n.languages[0])||n.language||'').slice(0,2).toLowerCase();"
  js+="if(L==='ru'){d.documentElement.lang='ru';var R={s:'Добавьте это приложение на главный экран.',i:'Установить',ios:'Нажмите «Поделиться», затем «На экран Домой».',ios2:'Нет «Поделиться» внизу? Она в меню ••• рядом с адресом.',m:'Откройте меню браузера ⋮ и выберите «Установить приложение» или «Добавить на главный экран».',ok:'Установлено. Откройте его с главного экрана.',o:'Открыть приложение'};for(var x in R)d.getElementById(x).textContent=R[x]}"
  local html="<!DOCTYPE html><html lang=${q}en${q}><head><meta charset=${q}utf-8${q}><meta name=${q}viewport${q} content=${q}width=device-width,initial-scale=1${q}><title>${t}</title>"
  html+="<link rel=${q}manifest${q} href=${q}manifest.webmanifest${q} crossorigin=${q}use-credentials${q}><link rel=${q}apple-touch-icon${q} href=${q}${img}${q}>"
  html+="<meta name=${q}apple-mobile-web-app-capable${q} content=${q}yes${q}><meta name=${q}mobile-web-app-capable${q} content=${q}yes${q}><meta name=${q}apple-mobile-web-app-title${q} content=${q}${t}${q}><meta name=${q}theme-color${q} content=${q}#ffffff${q}></head>"
  html+="<body style=${q}font-family:system-ui,-apple-system,sans-serif;max-width:24rem;margin:0 auto;padding:3.5rem 1.25rem;text-align:center;color:#111;background:#fff${q}>"
  html+="<img src=${q}${img}${q} alt=${q}${q} width=${q}96${q} height=${q}96${q} style=${q}border-radius:22px;object-fit:cover${q} onerror=${q}this.onerror=null;this.src='${base}icon.svg'${q}>"
  html+="<h1 style=${q}font-size:1.5rem;margin:1rem 0 .25rem${q}>${t}</h1><p id=${q}s${q} style=${q}color:#666;margin:0 0 2rem${q}>Put this app on your home screen.</p>"
  html+="<button id=${q}i${q} hidden style=${q}font:inherit;font-weight:600;font-size:1.0625rem;width:100%;padding:.9rem;border:0;border-radius:14px;background:#2f6fed;color:#fff${q}>Install</button>"
  html+="<p id=${q}ios${q} hidden style=${q}font-size:1.0625rem${q}>Tap Share, then Add to Home Screen.</p><p id=${q}ios2${q} hidden style=${q}color:#888;font-size:.875rem${q}>No Share at the bottom? It is under ••• next to the address.</p>"
  html+="<p id=${q}m${q} hidden style=${q}font-size:1.0625rem${q}>Open the browser menu ⋮, then Install app or Add to Home screen.</p>"
  html+="<p id=${q}ok${q} hidden style=${q}font-size:1.0625rem${q}>Installed. Open it from your home screen.</p>"
  html+="<p style=${q}margin-top:2rem${q}><a id=${q}o${q} href=${q}${home}${q} style=${q}color:#2f6fed${q}>Open the app</a></p><script>${js}</script></body></html>"
  local path ct body
  for path in app manifest.webmanifest sw.js icon.svg; do
    case "$path" in
      app) ct="text/html; charset=utf-8"; body="$html" ;;
      manifest.webmanifest) ct="application/manifest+json"; body="$man" ;;
      sw.js) ct="text/javascript; charset=utf-8"; body="$sw" ;;
      icon.svg) ct="image/svg+xml"; body="$svg" ;;
    esac
    printf '%shandle %s/%s {\n' "$i" "$pp" "$path"
    printf '%s    header Content-Type "%s"\n' "$i" "$ct"
    printf '%s    header Cache-Control "no-cache"\n' "$i"
    printf '%s    respond "%s" 200\n' "$i" "$body"
    printf '%s}\n' "$i"
  done
}

# _route_installable <name> [caddyfile] — the block answers the install paths
# (written by a CLI with DIVE-9925; an older block gets them on its next
# rewrite: `route set <name> --installable`).
_route_installable() { [[ -n "$(_route_pwa_path_of "$@")" ]]; }

# _route_pwa_path_of <name> [caddyfile] — the path the block's install pages
# answer under (/__5dive, or /__app on an unbranded box), or nothing for a block without them.
_route_pwa_path_of() {
  local name="$1" cf="${2:-$ROUTE_CADDYFILE}"
  [[ -r "$cf" ]] || return 0
  awk -v n="$name" -v a="handle ${ROUTE_PWA_PATH}/manifest.webmanifest {" -v b="handle ${ROUTE_PWA_PATH_NEUTRAL}/manifest.webmanifest {" \
      -v pa="$ROUTE_PWA_PATH" -v pb="$ROUTE_PWA_PATH_NEUTRAL" '
    { line = $0; sub(/^[ \t]+/, "", line) }
    line ~ "^# 5dive-route:begin " && $3 == n { inb = 1; next }
    inb && line == "# 5dive-route:end " n { exit }
    inb && line == a { print pa; exit }
    inb && line == b { print pb; exit }' "$cf"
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

# _route_cand_like_live <candidate> <live> — the candidate gets the live file's
# owner, group and mode. No live file (or no reading it): 0644, as before.
_route_cand_like_live() {
  local cand="$1" cf="$2"
  if [[ -e "$cf" ]]; then
    chown --reference="$cf" "$cand" 2>/dev/null || true
    chmod --reference="$cf" "$cand" 2>/dev/null || chmod 644 "$cand" 2>/dev/null || true
  else
    chmod 644 "$cand" 2>/dev/null || true
  fi
}

# _route_try_apply <candidate> — validate, swap in, reload; on any failure the
# live file is left (or put back) exactly as it was. Returns 0 applied, 1 did
# not validate (the reason in _ROUTE_APPLY_WHY), 2 no backup, 3 reload failed.
# It never exits: `agent rm` calls it mid-teardown (DIVE-5807).
_route_try_apply() {
  local cand="$1" cf="$ROUTE_CADDYFILE" bak out
  _ROUTE_APPLY_WHY=""
  # DIVE-9847: validated as the user caddy.service runs as (a root validate
  # creates Caddy's log files as root and every reload after it fails,
  # DIVE-9016), so that user must be able to read the candidate. It takes the
  # live file's owner, group and mode, which that user already reads: a
  # Caddyfile kept 0640 root:caddy (inline basic_auth hashes) stays 0640, never
  # widened to 0644 for every seat (DIVE-11120).
  _route_cand_like_live "$cand" "$cf"
  if ! out=$(caddy_validate_as_unit "$cand" "$ROUTE_CADDY_BIN" 2>&1); then
    rm -f "$cand"
    _ROUTE_APPLY_WHY=$(caddy_validate_why "$out")
    return 1
  fi
  bak=$(mktemp "${cf}.route.XXXXXX") || { rm -f "$cand"; return 2; }
  cp -p "$cf" "$bak"
  _route_cand_like_live "$cand" "$cf"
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

# DIVE-9679: `agent rm --keep-apps` — the route on <port> published by <seat>
# becomes <to>'s (the begin line's by=), key, guests and title untouched, so
# every link already handed out keeps working. Never exits; 0 when moved.
route_rehome_port() {
  local seat="$1" port="$2" to="$3" cf n p by name="" cand rc=0
  _route_trust_env
  cf="$ROUTE_CADDYFILE"
  [[ -n "$seat" && "$port" =~ ^[0-9]+$ && "$to" =~ ^[a-z0-9_-]+$ && -f "$cf" ]] || return 1
  { exec 9>"$ROUTE_LOCK"; } 2>/dev/null && flock -w 30 9 2>/dev/null || true
  local rows
  rows=$(_route_list_lines "$cf")
  while read -r n p by; do [[ -n "$n" && "$by" == "$seat" && "$p" == "$port" ]] && name="$n"; done <<<"$rows"
  [[ -n "$name" ]] || { exec 9>&-; return 1; }
  cand=$(mktemp "${cf}.new.XXXXXX" 2>/dev/null) || { exec 9>&-; return 1; }
  awk -v n="$name" -v p="$port" -v s="$seat" -v t="$to" '
    { line = $0; sub(/^[ \t]+/, "", line) }
    line == "# 5dive-route:begin " n " port=" p " by=" s { sub(/ by=[a-z0-9_-]+$/, " by=" t) }
    { print }' "$cf" > "$cand"
  _route_try_apply "$cand" || rc=$?
  exec 9>&-
  (( rc == 0 )) || return 1
  declare -F audit_log >/dev/null 2>&1 && audit_log "agent rm" "route-kept" 0 -- "from=${seat}" "to=${to}" "$name"
  _ROUTE_REHOMED="$name"
  return 0
}

_route_usage() {
  printf '%s\n' \
    "usage: 5dive route add <name>|/<name> --port=<port> [--public] [--title=<title>] [--icon=</path>]" \
    "       5dive route set <name>|/<name> [--public|--private] [--title=<title>] [--icon=</path>] [--installable]" \
    "       5dive route invite <name>|/<name> --to=<who> | --rm=<n>  # a personal link for one person" \
    "       5dive route rm  <name>|/<name>                 # take down a route you added" \
    "       5dive route ls  [--json]                       # the routes added this way" \
    "       sudo 5dive route export <name> [-o <path>]     # the app as <name>.app.tar.gz (not its data/)" \
    "       sudo 5dive route import <file|url|slug> [--agent=<seat>] [--as=<name>]  # install one" \
    "       5dive route inspect <file|url|slug>            # what import would do" \
    "" \
    "  <name>   https://<name>.<your-domain>/  (its own subdomain)" \
    "  /<name>  https://<your-domain>/<name>/  (a path; the app sees paths from /)" \
    "  Private by default: only your owner opens it, from My apps in the 5dive app." \
    "  --public lets anyone with the address open it (a public site, a webhook)." \
    "  --title  the name My apps shows (default: from <name>)." \
    "  --icon   the app's own icon, a path it serves (default /favicon.ico); serve one." \
    "  --installable  an app added before install pages: give it one (/__5dive/app, or /__app/app with unbranded-links on)." \
    "  invite   --to=<who> makes a private app's link for one person (route ls --json .guests);" \
    "           --rm=<n> takes that link back. Your own link never changes." \
    "  Start the app first: a route is refused for a port you are not listening on."
}

cmd_route() {
  local sub="${1:-}"; shift || true
  case "$sub" in
    add|set|invite|rm|remove|ls|list) ;;
    # DIVE-9814: one app as its own .gz (src/cmd_route_app.sh).
    export|import|inspect) "cmd_route_$sub" "$@"; return ;;
    -h|--help|"") _route_usage; return 0 ;;
    *) fail "$E_USAGE" "unknown route subcommand '$sub' (add, set, invite, rm, ls, export, import, inspect)" ;;
  esac
  local name="" port="" vis="" a inv=""
  local -a meta=()
  for a in "$@"; do
    case "$a" in
      --json) JSON_MODE=1 ;;
      --public) [[ "$vis" != private ]] || fail "$E_USAGE" "--public or --private, not both"; vis=public ;;
      --private) [[ "$vis" != public ]] || fail "$E_USAGE" "--public or --private, not both"; vis=private ;;
      --port=*) port="${a#*=}" ;;
      --title=*) _route_title_ok "${a#*=}" || fail "$E_USAGE" "--title: 1-120 characters on one line"; meta+=("title=${a#*=}") ;;
      --icon=*) _route_icon_ok "${a#*=}" || fail "$E_USAGE" "--icon: a path your app serves, like /icon.png"; meta+=("icon=${a#*=}") ;;
      --installable) [[ " ${meta[*]} " != *" refresh "* ]] || fail "$E_USAGE" "--installable once"; meta+=("refresh") ;;
      --to=*) [[ -z "$inv" ]] || fail "$E_USAGE" "--to or --rm, once"; _route_label_ok "${a#*=}" || fail "$E_USAGE" "--to: who the link is for, 1-120 characters on one line"; inv="to=${a#*=}" ;;
      --rm=*) [[ -z "$inv" ]] || fail "$E_USAGE" "--to or --rm, once"; [[ "${a#*=}" =~ ^[0-9]{1,4}$ ]] || fail "$E_USAGE" "--rm: the link's number (route ls --json .guests[].n)"; inv="rm=${a#*=}" ;;
      -*) fail "$E_USAGE" "unknown flag: $a" ;;
      *) [[ -z "$name" ]] || fail "$E_USAGE" "one route at a time"; name="$a" ;;
    esac
  done

  if [[ "$sub" == ls || "$sub" == list ]]; then
    local rows; rows=$(_route_list_lines)
    if (( ${JSON_MODE:-0} )); then
      local out="[]" n p by u k kp ti ic gs inst pwa
      while read -r n p by; do
        [[ -n "$n" ]] || continue
        u=$(_route_url "$n"); k=$(_route_key "$n"); ti=$(_route_meta "$n" title); ic=$(_route_meta "$n" icon)
        kp=$(_route_key_param "$n")
        _route_icon_ok "$ic" || ic=/favicon.ico
        # DIVE-9679: who has a personal link (a private route only), each with its own open link.
        gs="[]"
        [[ -n "$k" ]] && gs=$(_route_guests "$n" | jq -Rnc --arg u "$u" --arg kp "$kp" \
          '[inputs | capture("^(?<n>[0-9]+) (?<k>[0-9a-f]+) (?<l>.*)$") | {n:(.n|tonumber), label:.l, open_url:($u + "?" + $kp + "=" + .k)}]')
        # DIVE-9579: open_url is the one-tap link the owner's app opens; for a
        # private route it carries the key (the Caddyfile beside it already does).
        # icon_url answers without the key (the block lets that one path through).
        # DIVE-9925: install_url, the page that puts the app on a phone's home
        # screen (null for a block written before it: route set --installable).
        pwa=$(_route_pwa_path_of "$n"); inst=false; [[ -n "$pwa" ]] && inst=true
        out=$(jq -c --arg n "$n" --argjson p "$p" --arg b "$by" --arg u "$u" --arg k "$k" --arg kp "$kp" --arg t "$ti" --arg i "${ic#/}" \
          --argjson g "$gs" --argjson inst "$inst" --arg pwa "${pwa#/}/app" \
          '. + [{name:$n, port:$p, by:$b, url:$u, private:($k != ""), guests:$g,
                 open_url:(if $k != "" then $u + "?" + $kp + "=" + $k else $u end),
                 install_url:(if $inst then $u + $pwa + (if $k != "" then "?" + $kp + "=" + $k else "" end) else null end),
                 title:(if $t != "" then $t else null end), icon_url:($u + $i)}]' <<<"$out")
      done <<<"$rows"
      ok "routes" '{routes:$r}' --argjson r "$out"
    else
      [[ -n "$rows" ]] || { echo "no routes added with 5dive route"; return 0; }
      local n p by
      local v
      while read -r n p by; do
        v=public; [[ -n "$(_route_key "$n")" ]] && v=private
        printf '%-20s port %-5s by %-12s %-8s %s\n' "$n" "$p" "$by" "$v" "$(_route_url "$n")"
      done <<<"$rows"
    fi
    return 0
  fi

  [[ "$sub" == remove ]] && sub=rm
  [[ -n "$name" ]] || fail "$E_USAGE" "route $sub needs a name: route $sub <name> (route ls lists them)"
  case "$sub" in
    add)
      [[ -z "$inv" ]] || fail "$E_USAGE" "--to and --rm are for route invite"
      [[ " ${meta[*]} " != *" refresh "* ]] || fail "$E_USAGE" "--installable is for route set (route add makes an app installable already)"
      [[ "$port" =~ ^[0-9]+$ ]] || fail "$E_USAGE" "route add needs --port=<port> (the port your app listens on)"
      [[ "$vis" != private ]] || fail "$E_USAGE" "route add is private already; --public is the other way" ;;
    set)
      [[ -z "$inv" ]] || fail "$E_USAGE" "--to and --rm are for route invite"
      [[ -z "$port" ]] || fail "$E_USAGE" "route set takes no --port (rm it and add it again)"
      [[ -n "$vis" || ${#meta[@]} -gt 0 ]] || fail "$E_USAGE" "route set needs --public, --private, --title=, --icon= or --installable" ;;
    invite)
      [[ -n "$inv" ]] || fail "$E_USAGE" "route invite needs --to=<who> (a new link) or --rm=<n> (take one back)"
      [[ -z "$port" && -z "$vis" && ${#meta[@]} -eq 0 ]] || fail "$E_USAGE" "route invite takes only --to= or --rm=" ;;
    rm)
      [[ -z "$port" ]] || fail "$E_USAGE" "route rm takes no --port"
      [[ -z "$vis" && -z "$inv" && ${#meta[@]} -eq 0 ]] || fail "$E_USAGE" "route rm takes no other flags" ;;
  esac

  # The wire: mode, op, name, [port], then the optional fields (public|private,
  # title=…, icon=…). The root half re-checks every field.
  local -a wire=("$sub" "$name")
  [[ "$sub" == add ]] && wire+=("$port")
  [[ -n "$vis" ]] && wire+=("$vis")
  wire+=("${meta[@]}")
  [[ -n "$inv" ]] && wire+=("$inv")

  # Root runs it in-process (SUDO_UID is sudo's stamp, read only under this guard);
  # a non-root caller crosses the scoped root rail.
  if [[ $EUID -eq 0 ]]; then
    _route_exec "${SUDO_UID:-0}" "${wire[@]}"
    return
  fi
  local mode=text rc=0
  (( ${JSON_MODE:-0} )) && mode=json
  printf '%s\0' "$mode" "${wire[@]}" | sudo -n /usr/local/bin/5dive _route_do || rc=$?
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
    add) (( ${#wire[@]} >= 4 )) || fail "$E_VALIDATION" "_route_do add takes a name and a port." ;;
    set) (( ${#wire[@]} >= 4 )) || fail "$E_VALIDATION" "_route_do set takes a name and at least one change." ;;
    invite) (( ${#wire[@]} == 4 )) || fail "$E_VALIDATION" "_route_do invite takes a name and to=<who> or rm=<n>." ;;
    rm)  (( ${#wire[@]} == 3 )) || fail "$E_VALIDATION" "_route_do rm takes a name." ;;
    # DIVE-9847: a client's own domain on a seat's site folder (src/cmd_site.sh).
    domain-add) (( ${#wire[@]} == 4 )) || fail "$E_VALIDATION" "_route_do domain-add takes a domain and a folder."
      _site_domain_exec "${SUDO_UID:-0}" "${wire[@]:1}"; return ;;
    domain-rm)  (( ${#wire[@]} == 3 )) || fail "$E_VALIDATION" "_route_do domain-rm takes a domain."
      _site_domain_exec "${SUDO_UID:-0}" "${wire[@]:1}"; return ;;
    *)   fail "$E_VALIDATION" "_route_do allows only add, set, invite, rm, domain-add or domain-rm." ;;
  esac
  _route_exec "${SUDO_UID:-0}" "${wire[@]:1}"
}

# _route_fields <op> <field>... — parse the optional wire fields into
# _RF_VIS (public|private|""), _RF_TITLE, _RF_ICON (each "" = unchanged), each
# at most once, or fail. add takes public only (private is its default).
_route_fields() {
  local op="$1" f; shift
  _RF_VIS="" _RF_TITLE="" _RF_ICON="" _RF_REFRESH=""
  local seen=" "
  for f in "$@"; do
    case "$f" in
      public|private)
        [[ -z "$_RF_VIS" ]] || fail "$E_VALIDATION" "route: one of public or private"
        [[ "$op" == set || "$f" == public ]] || fail "$E_VALIDATION" "route add: private is the default"
        _RF_VIS="$f" ;;
      title=*)
        [[ "$seen" != *" title "* ]] || fail "$E_VALIDATION" "route: one title"; seen+="title "
        _route_title_ok "${f#title=}" || fail "$E_VALIDATION" "route title: 1-120 characters on one line"
        _RF_TITLE="${f#title=}" ;;
      icon=*)
        [[ "$seen" != *" icon "* ]] || fail "$E_VALIDATION" "route: one icon"; seen+="icon "
        _route_icon_ok "${f#icon=}" || fail "$E_VALIDATION" "route icon: a path the app serves, like /icon.png"
        _RF_ICON="${f#icon=}" ;;
      # DIVE-9925: write the block again as it is, which adds the install paths.
      refresh)
        [[ "$op" == set && -z "$_RF_REFRESH" ]] || fail "$E_VALIDATION" "route: refresh is for route set, once"
        _RF_REFRESH=1 ;;
      *) fail "$E_VALIDATION" "route: unknown field '${f:0:20}' (public, private, title=, icon=, refresh)" ;;
    esac
  done
}

# _route_render <base caddyfile> <name> <port> <by> <key> <title> <icon> <domain> [<guests>]
# — prints <base> with this route's fenced block added (private when <key> is
# set; <guests> "<n> <key> <label>" lines are kept only then). Returns 1 for a
# path route on a file with no main-site anchor.
_route_render() {
  local cf="$1" name="$2" port="$3" by="$4" key="$5" title="$6" icon="$7" domain="$8" guests="${9:-}"
  [[ -n "$key" ]] || guests=""
  local glines=""
  [[ -n "$guests" ]] && glines=$(awk 'NF >= 3 && $1 ~ /^[0-9]+$/ { n = $1; sub(/^[0-9]+ [^ ]+ /, ""); print "# 5dive-route:guest " n " " $0 }' <<<"$guests")
  if [[ "$name" != /* ]]; then
    cat "$cf"
    printf '\n# 5dive-route:begin %s port=%s by=%s\n' "$name" "$port" "$by"
    [[ -n "$title" ]] && printf '# 5dive-route:title %s\n' "$title"
    [[ -n "$icon" ]] && printf '# 5dive-route:icon %s\n' "$icon"
    [[ -n "$glines" ]] && printf '%s\n' "$glines"
    printf '%s.%s {\n' "$name" "$domain"
    if [[ -n "$key" ]]; then
      _route_private_body "    " "$name" "$port" "$key" "/" "$icon" "$guests" "$title"
    else
      # DIVE-9925: a public app answers its install paths to anyone, like the app.
      _route_pwa_handlers "    " "$name" "/" "$title" "$icon" "/"
      printf '    handle {\n        reverse_proxy 127.0.0.1:%s\n    }\n' "$port"
    fi
    printf '}\n# 5dive-route:end %s\n' "$name"
    return 0
  fi
  # Inside the main site, before its `handle /files/* {` (the anchor the box's
  # own heals insert at), at that block's indent.
  local ind
  ind=$(sed -n 's/^\([[:space:]]\{1,\}\)handle \/files\/\* {.*/\1/p' "$cf" | head -1)
  [[ -n "$ind" ]] || return 1
  local inner=""
  if [[ -n "$key" ]]; then
    inner=$(_route_private_body "$ind$ind" "$name" "$port" "$key" "$name/" "$icon" "$guests" "$title")
  else
    inner=$(_route_pwa_handlers "$ind$ind" "$name" "$name/" "$title" "$icon" "$name/"
      printf '%shandle {\n%s    reverse_proxy 127.0.0.1:%s\n%s}' "$ind$ind" "$ind$ind" "$port" "$ind$ind")
  fi
  # The handlers and the title go in through ENVIRON: awk -v would eat the page's \" escapes.
  _ROUTE_INNER="$inner" _ROUTE_TITLE="$title" _ROUTE_GUESTS="$glines" awk -v i="$ind" -v n="$name" -v p="$port" -v b="$by" -v ic="$icon" '
    BEGIN { inner = ENVIRON["_ROUTE_INNER"]; title = ENVIRON["_ROUTE_TITLE"]; gl = ENVIRON["_ROUTE_GUESTS"] }
    !done && $0 ~ /^[ \t]+handle \/files\/\* \{/ {
      print i "# 5dive-route:begin " n " port=" p " by=" b
      if (title != "") print i "# 5dive-route:title " title
      if (ic != "") print i "# 5dive-route:icon " ic
      if (gl != "") { ng = split(gl, gs, "\n"); for (g = 1; g <= ng; g++) print i gs[g] }
      print i "redir " n " " n "/ 308"
      print i "handle_path " n "/* {"
      if (inner != "") print inner; else print i i "reverse_proxy 127.0.0.1:" p
      print i "}"
      print i "# 5dive-route:end " n
      done = 1
    }
    { print }' "$cf"
}

# _route_exec <caller uid> <add|set|invite|rm> <name> [<port>] [<field>...] — runs as root.
_route_exec() {
  _route_trust_env
  local uid="$1" op="$2" name="$3" port="" by="" privileged=0 inv=""
  shift 3
  if [[ "$op" == add ]]; then port="${1:-}"; shift || true; fi
  if [[ "$op" == rm ]] && (( $# )); then fail "$E_VALIDATION" "route rm takes a name only"; fi
  if [[ "$op" == invite ]]; then
    # DIVE-9679: exactly one of to=<label> (a new guest key) or rm=<n> (revoke one).
    (( $# == 1 )) || fail "$E_VALIDATION" "route invite takes to=<who> or rm=<n>"
    inv="$1"; shift
    case "$inv" in
      to=*) _route_label_ok "${inv#to=}" || fail "$E_VALIDATION" "route invite: who it is for, 1-120 characters on one line" ;;
      rm=*) [[ "${inv#rm=}" =~ ^[0-9]{1,4}$ ]] || fail "$E_VALIDATION" "route invite rm=<n>: a link's number" ;;
      *) fail "$E_VALIDATION" "route invite takes to=<who> or rm=<n>" ;;
    esac
  fi
  _route_fields "$op" "$@"
  [[ "$op" != set || -n "$_RF_VIS$_RF_TITLE$_RF_ICON$_RF_REFRESH" ]] || fail "$E_VALIDATION" "route set: nothing to change"
  [[ "$uid" =~ ^[0-9]+$ ]] || fail "$E_AUTH_REQUIRED" "route: no caller uid"
  if [[ "$uid" == 0 ]]; then
    by=root; privileged=1
  elif [[ "$(getent passwd "$uid" | cut -d: -f1)" == claude ]]; then
    # The claude seat already holds unrestricted sudo; holding it to its own
    # listeners would protect nothing. (shelld runs as claude: the owner's app.)
    by=claude; privileged=1
  else
    by=$(_gate_uid_to_agent "$uid")
    [[ -n "$by" ]] || fail "$E_AUTH_REQUIRED" "route: caller uid ${uid} is not an agent seat"
  fi

  # DIVE-9865: on a one-address (.5dive.app) box, myapp means /myapp.
  name=$(_route_norm "$name")
  local bare="${name#/}" kind=sub
  [[ "$name" == /* ]] && kind=path
  _route_name_ok "$bare" || fail "$E_VALIDATION" "route name '${name:0:40}': lowercase letters, digits and dashes, up to 32 (e.g. myapp or /myapp)"
  local cf="$ROUTE_CADDYFILE" domain
  [[ -f "$cf" ]] || fail "$E_NOT_FOUND" "no Caddyfile at $cf (this box does not serve a public domain)"
  domain=$(_route_domain) || fail "$E_NOT_FOUND" "this box has no public domain (FIVE_DOMAIN in $ROUTE_PROVISIONING)"

  # One writer at a time; best-effort (no lock dir means no concurrent writer).
  { exec 9>"$ROUTE_LOCK"; } 2>/dev/null && flock -w 30 9 2>/dev/null || true

  if [[ "$op" == rm || "$op" == set || "$op" == invite ]]; then
    local n p owner found="" fport="" rows
    rows=$(_route_list_lines "$cf")
    while read -r n p owner; do [[ -n "$n" && "$n" == "$name" ]] && { found="$owner"; fport="$p"; }; done <<<"$rows"
    [[ -n "$found" ]] || fail "$E_NOT_FOUND" "no route '$name' added with 5dive route (route ls lists them)"
    (( privileged )) || [[ "$found" == "$by" ]] \
      || fail "$E_PERMISSION" "route '$name' belongs to ${found}; only it (or the claude seat) can change it"
    local cand; cand=$(mktemp "${cf}.new.XXXXXX") || fail "$E_GENERIC" "could not stage $cf"
    if [[ "$op" == rm ]]; then
      _route_strip "$cf" "$name" > "$cand"
      _route_apply "$cand"
      audit_log "_route_do rm" ok 0 -- "by=$by" "$name"
      # DIVE-9814: an imported app's note leaves its agent's instructions with it.
      declare -F _route_app_note_remove >/dev/null 2>&1 && _route_app_note_remove "$found" "$name"
      ok "removed route $name" '{name:$n, removed:true}' --arg n "$name"
      return 0
    fi
    # set: the same block, written again with the changes. The owner seat and
    # the port stay; a route that stays private keeps its key (the owner's
    # cookie keeps working), one made private gets a fresh one.
    local key title icon base guests
    key=$(_route_key "$name" "$cf"); title=$(_route_meta "$name" title "$cf"); icon=$(_route_meta "$name" icon "$cf")
    guests=$(_route_guests "$name" "$cf")
    # DIVE-9823: an unbranded block stays unbranded on a rewrite (see _route_unbranded).
    local _ROUTE_KEEP_UNBRANDED="" _ROUTE_KEEP_PWA_NEUTRAL=""
    [[ -n "$key" && "$(_route_key_param "$name" "$cf")" == app_key ]] && _ROUTE_KEEP_UNBRANDED=1
    # Install pages already under /__app stay there.
    [[ "$(_route_pwa_path_of "$name" "$cf")" == "$ROUTE_PWA_PATH_NEUTRAL" ]] && _ROUTE_KEEP_PWA_NEUTRAL=1
    if [[ "$op" == invite ]]; then
      # DIVE-9679: a second key on the same gate, or one taken back. The owner's
      # key is never touched, so the owner's own link keeps working either way.
      [[ -n "$key" ]] || { rm -f "$cand"; fail "$E_CONFLICT" "route '$name' is public; anyone with the address opens it already (route set $name --private first)"; }
      local gn="" glabel="" gkey="" gopen=""
      if [[ "$inv" == to=* ]]; then
        glabel="${inv#to=}"
        (( $(grep -c . <<<"$guests") < ROUTE_GUEST_MAX )) \
          || { rm -f "$cand"; fail "$E_CONFLICT" "route '$name' already has $ROUTE_GUEST_MAX personal links; take one back first"; }
        gn=$(awk 'BEGIN { m = 0 } $1 + 0 > m { m = $1 + 0 } END { print m + 1 }' <<<"$guests")
        gkey=$(_route_new_key)
        [[ "$gkey" =~ ^[0-9a-f]{32}$ && "$gkey" != "$key" ]] || { rm -f "$cand"; fail "$E_GENERIC" "could not make a key for the link"; }
        guests=$(printf '%s\n%s %s %s' "$guests" "$gn" "$gkey" "$glabel" | grep .) || guests=""
      else
        gn="${inv#rm=}"
        awk -v g="$gn" '$1 == g { f = 1 } END { exit !f }' <<<"$guests" \
          || { rm -f "$cand"; fail "$E_NOT_FOUND" "route '$name' has no personal link $gn (route ls --json .guests)"; }
        guests=$(awk -v g="$gn" '$1 != g' <<<"$guests")
      fi
    fi
    [[ -n "$_RF_TITLE" ]] && title="$_RF_TITLE"
    [[ -n "$_RF_ICON" ]] && icon="$_RF_ICON"
    if [[ "$_RF_VIS" == public ]]; then key=""
    elif [[ "$_RF_VIS" == private && -z "$key" ]]; then key=$(_route_new_key)
    fi
    [[ "$_RF_VIS" != private || "$key" =~ ^[0-9a-f]{32}$ ]] || { rm -f "$cand"; fail "$E_GENERIC" "could not make a key for a private route"; }
    base=$(mktemp "${cf}.new.XXXXXX") || { rm -f "$cand"; fail "$E_GENERIC" "could not stage $cf"; }
    _route_strip "$cf" "$name" > "$base"
    if ! _route_render "$base" "$name" "$fport" "$found" "$key" "$title" "$icon" "$domain" "$guests" > "$cand"; then
      rm -f "$base" "$cand"
      fail "$E_NOT_FOUND" "this box's Caddyfile has no main-site anchor for a path route"
    fi
    rm -f "$base"
    _route_apply "$cand"
    if [[ "$op" == invite ]]; then
      if [[ "$inv" == to=* ]]; then
        gopen="$(_route_url "$name")?$(_route_key_param "$name")=${gkey}"
        audit_log "_route_do invite" ok 0 -- "by=$by" "$name" "guest=$gn"
        ok "a link to $name for ${glabel}: $gopen" '{name:$n, guest:{n:$g, label:$l, open_url:$o}}' \
          --arg n "$name" --argjson g "$gn" --arg l "$glabel" --arg o "$gopen"
      else
        audit_log "_route_do invite" ok 0 -- "by=$by" "$name" "removed=$gn"
        ok "took back link $gn to $name; that browser now gets the private page" '{name:$n, removed:$g}' --arg n "$name" --argjson g "$gn"
      fi
      return 0
    fi
    audit_log "_route_do set" ok 0 -- "by=$by" "$name" "$@"
    ok "updated route $name ($([[ -n "$key" ]] && echo private || echo public))" \
      '{name:$n, url:$u, private:$v, title:(if $t != "" then $t else null end)}' \
      --arg n "$name" --arg u "$(_route_url "$name")" --argjson v "$([[ -n "$key" ]] && echo true || echo false)" --arg t "$title"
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
  local key="" public=0
  [[ "$_RF_VIS" == public ]] && public=1
  (( public )) || key=$(_route_new_key)
  [[ "$public" == 1 || "$key" =~ ^[0-9a-f]{32}$ ]] || { rm -f "$cand"; fail "$E_GENERIC" "could not make a key for a private route"; }
  if ! _route_render "$cf" "$name" "$port" "$by" "$key" "$_RF_TITLE" "$_RF_ICON" "$domain" > "$cand"; then
    rm -f "$cand"
    fail "$E_NOT_FOUND" "this box's Caddyfile has no main-site anchor for a path route; use a subdomain (route add $bare --port=$port)"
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
