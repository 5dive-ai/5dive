#!/usr/bin/env bash
# DIVE-9925: every app an agent publishes installs on a phone as its own
# home-screen app. The route's block answers /__5dive/app (the install page),
# manifest.webmanifest, sw.js and icon.svg beside the app, behind the key on a
# private route; route ls --json hands My apps the install_url; an older block
# gets the paths with `route set <name> --installable`.
# The live arms run a real caddy when one is on PATH (or ROUTE_TEST_CADDY names
# one): the rendered Caddyfile served on 127.0.0.1, every path fetched. Without
# one they print SKIP, and the structural arms still run.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" || true
cd "$(dirname "$0")/.."
SRC=src; TMP=$(mktemp -d /tmp/route-install.XXXXXX)
CPID=""; BPID=""
trap 'rc=$?; [[ -n "$CPID" ]] && kill "$CPID" 2>/dev/null; [[ -n "$BPID" ]] && kill "$BPID" 2>/dev/null; rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT
export STATE_DIR="$TMP/state"
mkdir -p "$STATE_DIR"
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh lib/state.sh lib/audit.sh \
  lib/registry.sh lib/verify_policy.sh cmd_route.sh; do
  source "$SRC/$f"
done
set +e
P=0; F=0
pass(){ P=$((P+1)); printf 'ok   %s\n' "$1"; }
bad(){ F=$((F+1)); printf 'FAIL %s\n' "$1" >&2; }
audit_log(){ :; }

CF="$TMP/Caddyfile"; PROV="$TMP/provisioning.env"
cat >"$CF" <<'EOF'
box.example.com {
    handle /shell/* {
        reverse_proxy localhost:3101
    }
    handle /files/* {
        reverse_proxy localhost:3101
    }
}
EOF
printf 'FIVE_DOMAIN=box.example.com\n' >"$PROV"
printf '#!/usr/bin/env bash\n[[ "$1" == validate ]]\n' >"$TMP/caddy"; chmod +x "$TMP/caddy"
export ROUTE_CADDYFILE="$CF" ROUTE_PROVISIONING="$PROV" ROUTE_CADDY_BIN="$TMP/caddy" ROUTE_LOCK="$TMP/route.lock" ROUTE_RELOAD_CMD=true
_gate_uid_to_agent(){ case "$1" in 1042) printf felix ;; *) printf '' ;; esac; }
_route_port_owner_ok(){ return 0; }
run(){ ( JSON_MODE=1; _route_exec "$@" ) 2>&1 | grep '^{' | tail -1; }
blk(){ awk -v n="$1" 'index($0, "# 5dive-route:begin " n " ") { f = 1 } f { print } f && $0 ~ ("# 5dive-route:end " n "$") { f = 0 }' "$CF"; }
lsj(){ ( JSON_MODE=1; cmd_route ls --json ) 2>&1 | grep '^{' | tail -1; }
app(){ lsj | jq -c --arg n "$1" '.data.routes[] | select(.name == $n)'; }

BPORT=$(( 20000 + RANDOM % 20000 )); CPORT=$(( BPORT + 1 ))

# ── render ───────────────────────────────────────────────────────────────────
run 1042 add family "$BPORT" 'title=Family {env.HOME} "tree"' icon=/icon.png >/dev/null
run 1042 add /notes "$BPORT" >/dev/null
run 1042 add pub "$BPORT" public >/dev/null
run 1042 add /pubp "$BPORT" public >/dev/null
K=$(_route_key family); KN=$(_route_key /notes)
[[ "$K" =~ ^[0-9a-f]{32}$ && "$KN" =~ ^[0-9a-f]{32}$ ]] && pass 'setup: two private routes (a subdomain, a path), two public' || bad "setup ($(cat "$CF"))"
B=$(blk family)
[[ "$(awk '/handle @5dive_in_family \{/{f=1} f && /handle \/__5dive\/manifest\.webmanifest \{/{print "y"; exit}' <<<"$B")" == y ]] \
  && pass 'a private app answers its install paths only inside the key'"'"'s cookie pass' || bad "pwa not behind the cookie ($B)"
grep -qF 'redir /__5dive/app /__5dive/app 303' <<<"$B" && grep -qF 'redir * / 303' <<<"$B" \
  && pass 'the open link on the install page lands back on it; every other open link still lands on the home' || bad "open redirects ($B)"
for pth in app manifest.webmanifest sw.js icon.svg; do
  grep -qF "handle /__5dive/$pth {" <<<"$B" || bad "no /__5dive/$pth"
done
pass 'the four paths: app, manifest.webmanifest, sw.js, icon.svg'
! grep -v '^# 5dive-route:' <<<"$B" | grep -qF '{env.HOME}' && ! grep -q 'Family env.HOME tree.*Family {' <<<"$B" && grep -qF 'Family env.HOME tree' <<<"$B" \
  && pass 'a title loses its braces and quotes before a respond body ({env.*}/{file.*} would expand)' || bad "title escaping ($(grep -F 'Family' <<<"$B" | head -2))"
grep -qF '# 5dive-route:title Family {env.HOME} "tree"' <<<"$B" \
  && pass 'the stored title (the comment My apps reads) is unchanged' || bad 'stored title changed'
[[ "$(grep -c 'reverse_proxy 127.0.0.1:'"$BPORT" <<<"$B")" == 2 ]] \
  && pass 'the app itself is still proxied (the icon pass, the cookie pass)' || bad "proxy count ($B)"
BP=$(blk pub)
grep -qF 'handle /__5dive/manifest.webmanifest {' <<<"$BP" && grep -q 'start_url\\":\\"/\\"' <<<"$BP" \
  && pass 'a public app answers them to anyone, start_url its plain home' || bad "public ($BP)"
BN=$(blk /notes)
grep -qF 'redir /__5dive/app /notes/__5dive/app 303' <<<"$BN" && grep -q 'start_url\\":\\"/notes/?5dive_key='"$KN" <<<"$BN" && grep -q 'scope\\":\\"/notes/\\"' <<<"$BN" \
  && pass 'a path route: install page, start_url and scope under /notes/' || bad "path ($BN)"

# ── route ls --json ──────────────────────────────────────────────────────────
A=$(app family)
[[ "$(jq -r .install_url <<<"$A")" == "https://family.box.example.com/__5dive/app?5dive_key=$K" ]] \
  && pass 'ls --json: install_url is the install page with the owner key' || bad "install_url ($A)"
[[ "$(app pub | jq -r .install_url)" == "https://pub.box.example.com/__5dive/app" ]] \
  && pass 'ls --json: a public app'"'"'s install_url carries no key' || bad "pub install_url ($(app pub))"
[[ "$(app /notes | jq -r .install_url)" == "https://box.example.com/notes/__5dive/app?5dive_key=$KN" ]] \
  && pass 'ls --json: a path route'"'"'s install_url' || bad "notes install_url ($(app /notes))"

# ── a block from before DIVE-9925, and --installable ─────────────────────────
python3 - "$CF" <<'PY'
import re, sys
p = sys.argv[1]; s = open(p).read()
a = s.index('# 5dive-route:begin family '); z = s.index('# 5dive-route:end family')
b = re.sub(r'\n( +)handle /__5dive/[^\n]* \{\n(?:\1    [^\n]*\n)*?\1\}', '', s[a:z])
b = b.replace('        redir /__5dive/app /__5dive/app 303\n', '')
b = re.sub(r'\n( +)@5dive_ru_[^\n]* \{\n(?:\1    [^\n]*\n)*?\1\}', '', b)
b = re.sub(r'\n +redir @5dive_ru_[^\n]*', '', b)
open(p, 'w').write(s[:a] + b + s[z:])
PY
[[ "$(app family | jq -r .install_url)" == null ]] && ! _route_installable family \
  && pass 'an older block: install_url is null (My apps offers --installable)' || bad "old block ($(app family))"
R=$(run 1042 set family refresh)
A=$(app family)
jq -e .ok <<<"$R" >/dev/null && [[ "$(jq -r .install_url <<<"$A")" == "https://family.box.example.com/__5dive/app?5dive_key=$K" && "$(_route_key family)" == "$K" ]] \
  && pass 'route set --installable writes the paths back, same key (the owner'"'"'s link keeps working)' || bad "refresh ($R / $A)"
[[ "$(jq -r .title <<<"$A")" == 'Family {env.HOME} "tree"' ]] && pass '--installable keeps the title' || bad "title after refresh ($A)"
R=$(run 1042 set family refresh refresh); jq -e '.ok == false' <<<"$R" >/dev/null && pass 'refresh once' || bad "refresh twice ($R)"
R=$(run 1042 add again "$BPORT" refresh); jq -e '.ok == false' <<<"$R" >/dev/null && pass 'refresh is for route set only' || bad "add refresh ($R)"

# ── a guest key gets its own install path and start_url ──────────────────────
R=$(run 1042 invite family to=Mom)
G=$(jq -r '.data.guest.open_url | sub(".*5dive_key="; "")' <<<"$R")
B=$(blk family)
grep -q "start_url\\\\\":\\\\\"/?5dive_key=$G" <<<"$B" \
  && [[ "$(awk '/handle @5dive_in_family_1 \{/{f=1} f && /handle \/__5dive\/app \{/{print "y"; exit}' <<<"$B")" == y ]] \
  && pass 'a guest'"'"'s cookie pass answers the install page too, its manifest carrying the guest'"'"'s own key' || bad "guest pwa ($B)"

# ── an unbranded box: the install link names no brand (DIVE-9823 follow-up) ──
export BOX_CONFIG="$TMP/box.json"
printf '{"unbranded_links":"on"}\n' >"$BOX_CONFIG"
run 1042 add neat "$BPORT" 'title=Neat' >/dev/null
run 1042 add npub "$BPORT" public >/dev/null
KU=$(_route_key neat); AU=$(app neat); IU=$(jq -r .install_url <<<"$AU")
[[ "$IU" == "https://neat.box.example.com/__app/app?app_key=$KU" && "$IU" != *5dive* ]] \
  && pass 'unbranded: install_url is /__app/app?app_key=…, no brand in it' || bad "unbranded install_url ($AU)"
BU=$(blk neat)
grep -qF 'handle /__app/manifest.webmanifest {' <<<"$BU" && ! grep -qF '/__5dive/' <<<"$BU" \
  && grep -qF 'redir @5dive_ru_neat /__app/app?lang=ru 303' <<<"$BU" && grep -qF 'redir /__app/app /__app/app 303' <<<"$BU" \
  && pass 'unbranded: the block answers /__app/ only, and the open link keeps ?lang=ru' || bad "unbranded block ($BU)"
[[ "$(app npub | jq -r .install_url)" == "https://npub.box.example.com/__app/app" ]] && pass 'unbranded: a public app installs from /__app/app' || bad "unbranded public ($(app npub))"
# an app installed under /__5dive before the setting moves to /__app on --installable, same key
R=$(run 1042 set family refresh)
[[ "$(app family | jq -r .install_url)" == "https://family.box.example.com/__app/app?app_key=$K" && "$(_route_key family)" == "$K" ]] \
  && ! blk family | grep -qF '/__5dive/' \
  && pass 'unbranded: route set --installable moves an older app to /__app, same key (app_key, as any DIVE-9823 rewrite)' || bad "unbranded refresh ($R / $(app family))"
printf '{}\n' >"$BOX_CONFIG"
R=$(run 1042 set npub 'title=Npub two')
[[ "$(app npub | jq -r .install_url)" == "https://npub.box.example.com/__app/app" ]] \
  && pass 'a public /__app app keeps /__app on a rewrite after the setting is off (links handed out keep working)' || bad "keep neutral ($R / $(app npub))"
[[ "$(app pub | jq -r .install_url)" == "https://pub.box.example.com/__5dive/app" ]] && pass 'setting off: other apps keep /__5dive' || bad "branded kept ($(app pub))"
R=$(run 1042 set family refresh)
[[ "$(app family | jq -r .install_url)" == "https://family.box.example.com/__app/app?app_key=$K" ]] \
  && pass 'a private app on /__app keeps /__app (and app_key) on a rewrite with the setting off' || bad "keep neutral private ($R / $(app family))"

# ── live: a real caddy serves the rendered file ──────────────────────────────
CADDY="${ROUTE_TEST_CADDY:-$(command -v caddy 2>/dev/null)}"
if [[ -z "$CADDY" || ! -x "$CADDY" ]]; then
  echo "SKIP live arms: no caddy on PATH (set ROUTE_TEST_CADDY=/path/to/caddy)"
else
  mkdir -p "$TMP/www"; printf 'THE-AGENT-APP\n' >"$TMP/www/index.html"; printf 'PNG' >"$TMP/www/icon.png"
  ( cd "$TMP/www" && exec python3 -m http.server "$BPORT" --bind 127.0.0.1 ) >/dev/null 2>&1 & BPID=$!
  # The same blocks over plain http on one port; caddy reads the site names as hosts.
  { printf '{\n    admin off\n    auto_https off\n}\n'
    sed -E "s#^([a-z0-9.-]+\\.example\\.com) \\{#http://\\1:$CPORT {#" "$CF"; } >"$TMP/Live"
  if "$CADDY" validate --config "$TMP/Live" --adapter caddyfile >"$TMP/v.log" 2>&1; then
    pass 'caddy validate accepts every block (private, public, subdomain, path, guest)'
  else bad "caddy validate: $(tail -3 "$TMP/v.log")"; fi
  "$CADDY" run --config "$TMP/Live" --adapter caddyfile >"$TMP/c.log" 2>&1 & CPID=$!
  for _ in $(seq 50); do curl -s -o /dev/null "http://127.0.0.1:$CPORT/" -H 'Host: pub.box.example.com' && break; sleep 0.1; done
  get(){ local host="$1" path="$2"; shift 2; curl -s --max-time 5 -H "Host: $host" "$@" "http://127.0.0.1:$CPORT$path"; }
  code(){ local host="$1" path="$2"; shift 2; curl -s -o /dev/null -w '%{http_code}' --max-time 5 -H "Host: $host" "$@" "http://127.0.0.1:$CPORT$path"; }
  H=family.box.example.com; CK="Cookie: 5dive_app_family=$K"
  FP=/__app
  [[ "$(code $H $FP/app)" == 403 && "$(get $H $FP/manifest.webmanifest)" == *'This app is private'* ]] \
    && pass 'live: no key, no install page and no manifest (the private page)' || bad "live no key ($(code $H $FP/app))"
  HD=$(curl -s -D - -o /dev/null --max-time 5 -H "Host: $H" "http://127.0.0.1:$CPORT$FP/app?app_key=$K")
  grep -qi '^location: /__app/app' <<<"$HD" && grep -qi "^set-cookie: 5dive_app_family=$K" <<<"$HD" \
    && pass 'live: the install link sets the cookie and lands on the install page, key gone' || bad "live open ($HD)"
  HTML=$(get $H $FP/app -H "$CK")
  [[ "$HTML" == *'<link rel="manifest" href="manifest.webmanifest" crossorigin="use-credentials">'* && "$HTML" == *'<title>Family env.HOME tree</title>'* \
     && "$HTML" == *"addEventListener('beforeinstallprompt',function(e){e.preventDefault();p=e;b.hidden=false;hide('m')});"* \
     && "$HTML" == *'Tap Share, then Add to Home Screen.'* && "$HTML" != *"$HOME"* ]] \
    && pass 'live: the install page links the manifest, keeps its script byte for byte, says the iPhone steps; {env.HOME} never expanded' || bad "live html ($HTML)"
  M=$(get $H $FP/manifest.webmanifest -H "$CK")
  jq -e --arg k "$K" '.start_url == "/?app_key=" + $k and .scope == "/" and .id == "/" and .display == "standalone"
      and .name == "Family env.HOME tree" and (.icons | map(.src)) == ["/icon.png", "/__app/icon.svg"]' <<<"$M" >/dev/null \
    && pass 'live: the manifest is JSON: own name, start_url carries the key, standalone, own icon then the letter icon' || bad "live manifest ($M)"
  [[ "$(curl -s -o /dev/null -w '%{content_type}' -H "Host: $H" -H "$CK" "http://127.0.0.1:$CPORT$FP/manifest.webmanifest")" == application/manifest+json ]] \
    && pass 'live: served as application/manifest+json' || bad 'live manifest type'
  SW=$(get $H $FP/sw.js -H "$CK"); SV=$(get $H $FP/icon.svg -H "$CK")
  [[ "$SW" == *"self.addEventListener('fetch',function(e){e.respondWith(fetch(e.request))});" && "$SV" == "<svg "*'>F</text></svg>' ]] \
    && pass 'live: the worker and the letter icon answer intact' || bad "live sw/svg ($SW / $SV)"
  [[ "$(get $H / -H "$CK")" == THE-AGENT-APP && "$(get $H /icon.png)" == PNG ]] \
    && pass 'live: the app itself and its public icon are untouched' || bad 'live app'
  GM=$(get $H $FP/manifest.webmanifest -H "Cookie: 5dive_app_family=$G")
  jq -e --arg g "$G" '.start_url == "/?app_key=" + $g' <<<"$GM" >/dev/null \
    && pass 'live: a guest gets a manifest with the guest'"'"'s own key' || bad "live guest ($GM)"
  N=box.example.com
  HD=$(curl -s -D - -o /dev/null --max-time 5 -H "Host: $N" "http://127.0.0.1:$CPORT/notes/__5dive/app?5dive_key=$KN")
  NM=$(get $N /notes/__5dive/manifest.webmanifest -H "Cookie: 5dive_app_notes=$KN")
  grep -qi '^location: /notes/__5dive/app' <<<"$HD" && jq -e '.scope == "/notes/" and .id == "/notes/" and .name == "Notes"' <<<"$NM" >/dev/null \
     && [[ "$(get $N /notes/ -H "Cookie: 5dive_app_notes=$KN")" == THE-AGENT-APP ]] \
    && pass 'live: a path route installs under its own path, named from the route' || bad "live path ($HD / $NM)"
  PM=$(get pub.box.example.com /__5dive/manifest.webmanifest); PPM=$(get $N /pubp/__5dive/manifest.webmanifest)
  jq -e '.start_url == "/" and .name == "Pub" and (.icons | length) == 1' <<<"$PM" >/dev/null && jq -e '.start_url == "/pubp/"' <<<"$PPM" >/dev/null \
     && [[ "$(get pub.box.example.com /)" == THE-AGENT-APP ]] \
    && pass 'live: public apps answer the manifest to anyone; no own icon means the letter icon only' || bad "live public ($PM / $PPM)"
  # unbranded: /__app, the Russian words, and ?lang=ru kept through the key hop
  U=neat.box.example.com
  HD=$(curl -s -D - -o /dev/null --max-time 5 -H "Host: $U" "http://127.0.0.1:$CPORT/__app/app?app_key=$KU&lang=ru")
  HD2=$(curl -s -D - -o /dev/null --max-time 5 -H "Host: $U" "http://127.0.0.1:$CPORT/__app/app?app_key=$KU")
  grep -qi '^location: /__app/app?lang=ru' <<<"$HD" && grep -qi "^set-cookie: 5dive_app_neat=$KU" <<<"$HD" && grep -qi '^location: /__app/app'$'\r''$' <<<"$HD2" \
    && pass 'live unbranded: the link lands on /__app/app, ?lang=ru kept, the key gone' || bad "live unbranded open ($HD / $HD2)"
  UH=$(get $U '/__app/app?lang=ru' -H "Cookie: 5dive_app_neat=$KU")
  [[ "$UH" == *'Установить'* && "$UH" == *'«На экран Домой»'* && "$UH" == *"<html lang=\"en\">"* && "$UH" == *"d.getElementById(x).textContent=R[x]"* && "$UH" != *5dive* ]] \
    && pass 'live unbranded: the page carries its Russian words and names no brand' || bad "live unbranded html ($UH)"
  # The page's own script, run against a stub page: which words a person reads.
  if command -v node >/dev/null 2>&1; then
    words(){ printf '%s' "$UH" | node -e '
      const h=require("fs").readFileSync(0,"utf8"), js=h.slice(h.indexOf("<script>")+8, h.lastIndexOf("</script>"));
      const el={}, ids=[...h.matchAll(/ id="([a-z0-9]+)"/g)].map(m=>m[1]);
      for (const i of ids) el[i]={hidden:true,textContent:"",onclick:null};
      const document={documentElement:{lang:"en"},getElementById:i=>el[i]};
      const navigator={userAgent:"Android",platform:"Linux",maxTouchPoints:5,languages:[process.argv[1]],language:process.argv[1]};
      const location={search:process.argv[2],replace(){}};
      new Function("document","navigator","location","matchMedia","addEventListener","setTimeout",js)(
        document,navigator,location,()=>({matches:false}),()=>{},()=>{});
      process.stdout.write(document.documentElement.lang+"|"+el.i.textContent+"|"+el.o.textContent);' "$1" "$2"; }
    [[ "$(words ru-RU '')" == 'ru|Установить|Открыть приложение' && "$(words en-US '?lang=ru')" == 'ru|Установить|Открыть приложение' \
       && "$(words en-US '')" == 'en||' && "$(words ru '?lang=en')" == 'en||' ]] \
      && pass 'live unbranded: the page reads Russian on a Russian phone or with ?lang=ru, English otherwise' \
      || bad "live unbranded words ($(words ru-RU '') / $(words en-US '?lang=ru') / $(words en-US ''))"
  else echo 'SKIP the page-script arm: no node'; fi
  UM=$(get $U /__app/manifest.webmanifest -H "Cookie: 5dive_app_neat=$KU")
  jq -e --arg k "$KU" '.start_url == "/?app_key=" + $k and (.icons | map(.src)) == ["/__app/icon.svg"]' <<<"$UM" >/dev/null \
     && [[ "$(get $U /__5dive/app -H "Cookie: 5dive_app_neat=$KU")" != *'rel="manifest"'* ]] \
    && pass 'live unbranded: the manifest names /__app only; /__5dive is just the app'"'"'s own path' || bad "live unbranded manifest ($UM)"
fi

printf '\n%d passed, %d failed\n' "$P" "$F"
(( F == 0 ))
