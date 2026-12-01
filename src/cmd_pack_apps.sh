# ── DIVE-9644: a pack ships its own app, and it lands PRIVATE in My apps ──────
#
# A pack can carry up to PACK_APP_MAX apps. Each one is an `apps[]` entry in its
# manifest.json plus the app's files in the pack:
#
#   "apps": [{ "name": "family",            route name: https://family.<domain>/
#              "title": "Family tree",       optional, what My apps shows
#              "icon": "/icon.png",          optional, a path the app serves
#              "dir": "apps/family",         optional, default apps/<name>
#              "start": "node server.js",    optional; none = serve dir as static files
#              "port": 8080 }]               optional; a free one is picked otherwise
#
# On import (root) the files are copied to ~agent-<seat>/apps/<name>/, owned by
# the seat. The app runs as a system unit, 5dive-app@agent-<seat>.<name>.service,
# as the seat's user, with PORT and HOST in its environment. The unit is named
# into the `*@agent-<seat>.*` set that `agent rm` already disables
# (_rm_disable_seat_units), and the route is the seat's own, so `agent rm`
# takes both down (route_remove_seat). Then the CLI runs the root half of
# `route add` AS the seat: the route is private (DIVE-9579), its builder is the
# pack's agent (so Edit in My apps opens that agent's chat), and it shows in My
# apps on the next list.
#
# Re-running it is idempotent: the files are synced again, the unit keeps its
# port, and a route the seat already owns is left as it is (its key too, so the
# owner's open link keeps working).
#
# A start command runs as the seat, exactly like anything the agent itself runs,
# so it grants nothing the agent does not have. The unit restarts the app when
# it exits, so the agent restarts its own app by stopping its own process.

PACK_APP_MAX=3
PACK_APP_UNIT_DIR="${PACK_APP_UNIT_DIR:-/etc/systemd/system}"
PACK_APP_HOME_ROOT="${PACK_APP_HOME_ROOT:-/home}"
PACK_APP_WAIT="${PACK_APP_WAIT:-15}"
# A picked port comes from this range; a port the pack names is used if free.
PACK_APP_PORT_LO=20000 PACK_APP_PORT_HI=29999

_pack_app_unit_name() { printf '5dive-app@agent-%s.%s.service' "$1" "$2"; }

# _pack_app_relpath_ok <dir> — a path inside the pack: relative, plain segments.
_pack_app_relpath_ok() {
  local rel="$1" seg n=0
  [[ -n "$rel" && "$rel" != /* ]] || return 1
  rel="${rel%/}"
  local IFS=/
  for seg in $rel; do
    [[ "$seg" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]{0,63}$ && "$seg" != *..* ]] || return 1
    n=$((n + 1))
  done
  (( n >= 1 && n <= 4 ))
}

# A start command: one line, 1-300 characters, no control characters.
_pack_app_start_ok() { [[ -n "$1" && ${#1} -le 300 && "$1" != *[[:cntrl:]]* ]]; }

# _pack_app_spec_why <entry-json> — empty when the entry is usable, else why not.
_pack_app_spec_why() {
  local e="$1" v
  v=$(jq -r '.name // "" | tostring' <<<"$e"); _route_name_ok "$v" || { echo "name must be lowercase letters, digits and dashes"; return; }
  [[ "$ROUTE_RESERVED_SUBS" != *" $v "* ]] || { echo "'$v' is reserved for the box itself"; return; }
  if jq -e 'has("title")' <<<"$e" >/dev/null; then v=$(jq -r '.title | tostring' <<<"$e"); _route_title_ok "$v" || { echo "title: 1-120 characters on one line"; return; }; fi
  if jq -e 'has("icon")' <<<"$e" >/dev/null; then v=$(jq -r '.icon | tostring' <<<"$e"); _route_icon_ok "$v" || { echo "icon: a path the app serves, like /icon.png"; return; }; fi
  if jq -e 'has("dir")' <<<"$e" >/dev/null; then v=$(jq -r '.dir | tostring' <<<"$e"); _pack_app_relpath_ok "$v" || { echo "dir: a folder inside the pack, like apps/family"; return; }; fi
  if jq -e 'has("start")' <<<"$e" >/dev/null; then v=$(jq -r '.start | tostring' <<<"$e"); _pack_app_start_ok "$v" || { echo "start: one command line, up to 300 characters"; return; }; fi
  if jq -e 'has("port")' <<<"$e" >/dev/null; then
    v=$(jq -r '.port | tostring' <<<"$e")
    [[ "$v" =~ ^[0-9]+$ ]] && (( v >= 1024 && v <= 65535 )) || { echo "port: 1024-65535"; return; }
    [[ "$ROUTE_RESERVED_PORTS" != *" $v "* ]] || { echo "port $v is one of the box's own services"; return; }
  fi
  return 0
}

# _pack_app_entries <manifest.json> — the apps[] entries, one compact object a
# line, at most PACK_APP_MAX (the rest are named in a warning).
_pack_app_entries() {
  local mf="$1" n
  jq -e '(.apps // []) | type == "array"' "$mf" >/dev/null 2>&1 || { warn "pack apps: 'apps' is not a list; no app installed"; return 0; }
  n=$(jq '(.apps // []) | length' "$mf")
  (( n > PACK_APP_MAX )) && warn "pack apps: $n apps listed, only the first $PACK_APP_MAX are installed"
  jq -c --argjson m "$PACK_APP_MAX" '(.apps // [])[:$m][] | select(type == "object")' "$mf"
}

# Test seams: running as the seat, the port probe, systemctl, and the wait.
_pack_app_as() { local u="$1"; shift; runuser -u "$u" -- "$@"; }
_pack_app_port_busy() { [[ -n "$(ss -Hltn "( sport = :$1 )" 2>/dev/null)" ]]; }
_pack_app_systemctl() { systemctl "$@" >/dev/null 2>&1; }
_pack_app_wait_port() {
  local port="$1" i
  for (( i = 0; i < PACK_APP_WAIT; i++ )); do
    _pack_app_port_busy "$port" && return 0
    sleep 1
  done
  _pack_app_port_busy "$port"
}

# _pack_app_pick_port <wanted|""> — the pack's port when it is free, else the
# first free port in the range. Prints it; 1 when none is free.
_pack_app_pick_port() {
  local want="$1" p
  if [[ -n "$want" ]] && ! _pack_app_port_busy "$want"; then printf '%s' "$want"; return 0; fi
  for (( p = PACK_APP_PORT_LO; p <= PACK_APP_PORT_HI; p++ )); do
    _pack_app_port_busy "$p" || { printf '%s' "$p"; return 0; }
  done
  return 1
}

# _pack_app_exec_quote <string> — one ExecStart argument, systemd-quoted so it
# reaches the process byte for byte: no specifier (%), no variable ($), no
# escape is read by systemd. sh then expands $PORT from the unit's environment.
_pack_app_exec_quote() {
  local s="$1"
  s="${s//\\/\\\\}"; s="${s//\"/\\\"}"; s="${s//%/%%}"; s="${s//\$/\$\$}"
  printf '"%s"' "$s"
}

# _pack_app_unit <seat> <app> <dir> <port> <start|""> — the unit file.
_pack_app_unit() {
  local seat="$1" app="$2" dir="$3" port="$4" start="$5" exec
  if [[ -n "$start" ]]; then
    exec="/bin/sh -c $(_pack_app_exec_quote "$start")"
  else
    exec="/usr/bin/env python3 -m http.server $port --bind 127.0.0.1 --directory $dir"
  fi
  cat <<EOF
# 5dive pack app (DIVE-9644). Written by agent import; agent rm takes it down.
[Unit]
Description=5dive app ${app} of agent ${seat}
After=network-online.target

[Service]
User=agent-${seat}
WorkingDirectory=${dir}
Environment=PORT=${port} HOST=127.0.0.1
ExecStart=${exec}
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
}

# _pack_app_unit_port <unit-file> — the port an existing unit was given.
_pack_app_unit_port() {
  [[ -f "$1" ]] || return 1
  sed -n 's/^Environment=PORT=\([0-9]\{4,5\}\) HOST=127\.0\.0\.1$/\1/p' "$1" | head -1 | grep .
}

# _pack_install_app <seat> <stage> <entry-json> — one app. Never exits. Prints
# one result object: {name, url, port, private, routed, why}.
_pack_install_app() {
  local seat="$1" stage="$2" e="$3" why
  local name title icon rel start want
  name=$(jq -r '.name // "" | tostring' <<<"$e")
  _pack_app_result() { jq -cn --arg n "$name" --arg u "$1" --arg p "$2" --argjson r "$3" --arg w "$4" \
    '{name:$n, url:(if $u == "" then null else $u end), port:(if $p == "" then null else ($p|tonumber) end), private:true, routed:$r, why:(if $w == "" then null else $w end)}'; }
  why=$(_pack_app_spec_why "$e")
  if [[ -n "$why" ]]; then warn "pack app '${name:0:32}' skipped: $why"; _pack_app_result "" "" false "$why"; return 0; fi
  title=$(jq -r '.title // "" | tostring' <<<"$e"); icon=$(jq -r '.icon // "" | tostring' <<<"$e")
  rel=$(jq -r --arg d "apps/$name" '.dir // $d | tostring' <<<"$e"); rel="${rel%/}"
  start=$(jq -r '.start // "" | tostring' <<<"$e"); want=$(jq -r '.port // "" | tostring' <<<"$e")

  local src="$stage/$rel" user="agent-$seat" home uid
  home="$PACK_APP_HOME_ROOT/$user"
  if [[ ! -d "$src" || -L "$src" ]]; then
    warn "pack app '$name' skipped: the pack has no folder $rel"; _pack_app_result "" "" false "no folder $rel in the pack"; return 0
  fi
  [[ -n "$start" || -f "$src/index.html" ]] || warn "pack app '$name': no start command and no index.html; its address will list the folder"
  uid=$(id -u "$user" 2>/dev/null) || { _pack_app_result "" "" false "no user $user"; return 0; }

  # Files: the pack's copy wins on every run; anything the agent added stays.
  # The write into the home runs AS the seat, so a link the agent left there
  # can only ever redirect it to somewhere the agent could write anyway. Root
  # only fills a fresh readable copy for it to take from.
  local dest="$home/apps/$name" tmpd cprc=1
  if tmpd=$(mktemp -d 2>/dev/null); then
    { chmod 755 "$tmpd" && cp -R --no-preserve=ownership "$src/." "$tmpd/" && chmod -R a+rX "$tmpd" \
      && _pack_app_as "$user" mkdir -p "$dest" && _pack_app_as "$user" cp -R "$tmpd/." "$dest/"; } 2>/dev/null && cprc=0
    rm -rf "$tmpd"
  fi
  if (( cprc )); then
    warn "pack app '$name' skipped: could not copy its files to $dest"; _pack_app_result "" "" false "could not copy files"; return 0
  fi

  # Unit: an existing one keeps its port, so the route still points at it.
  local unit ufile port
  unit=$(_pack_app_unit_name "$seat" "$name"); ufile="$PACK_APP_UNIT_DIR/$unit"
  port=$(_pack_app_unit_port "$ufile") || port=$(_pack_app_pick_port "$want") \
    || { warn "pack app '$name' skipped: no free port"; _pack_app_result "" "" false "no free port"; return 0; }
  [[ -z "$want" || "$port" == "$want" ]] || step "pack app '$name': port $want is taken, using $port"
  local tmpu; tmpu=$(mktemp "${ufile}.XXXXXX" 2>/dev/null) \
    || { _pack_app_result "" "$port" false "could not write its unit"; return 0; }
  _pack_app_unit "$seat" "$name" "$dest" "$port" "$start" >"$tmpu"
  chmod 644 "$tmpu"; mv -f "$tmpu" "$ufile"
  _pack_app_systemctl daemon-reload
  if ! { _pack_app_systemctl enable "$unit" && _pack_app_systemctl restart "$unit"; }; then
    warn "pack app '$name': its service did not start (journalctl -u $unit)"
    _pack_app_result "" "$port" false "service did not start"; return 0
  fi
  if ! _pack_app_wait_port "$port"; then
    warn "pack app '$name': nothing listens on port $port after ${PACK_APP_WAIT}s, so it is not in My apps yet (journalctl -u $unit; then 5dive route add $name --port=$port as $seat)"
    _pack_app_result "" "$port" false "not listening on $port"; return 0
  fi

  # Route: the seat's own, private. One the seat already has is kept as it is.
  local n p by owner="" routes
  routes=$(_route_list_lines)
  while read -r n p by; do [[ -n "$n" && "$n" == "$name" ]] && owner="$by"; done <<<"$routes"
  if [[ "$owner" == "$seat" ]]; then
    step "pack app '$name' already in My apps: $(_route_url "$name")"
    _pack_app_result "$(_route_url "$name")" "$port" true ""; return 0
  fi
  if [[ -n "$owner" ]]; then
    warn "pack app '$name' runs on port $port but the name is taken by ${owner}'s app; publish it under another name: 5dive route add <name> --port=$port"
    _pack_app_result "" "$port" false "name taken by $owner"; return 0
  fi
  local -a fields=()
  [[ -n "$title" ]] && fields+=("title=$title")
  [[ -n "$icon" ]] && fields+=("icon=$icon")
  local out rc=0
  out=$( JSON_MODE=1; _route_exec "$uid" add "$name" "$port" "${fields[@]+"${fields[@]}"}" 2>&1 ) || rc=$?
  if (( rc != 0 )); then
    warn "pack app '$name' runs on port $port but did not reach My apps: $(grep '^{' <<<"$out" | tail -1 | jq -r '.error.message // empty' 2>/dev/null)"
    _pack_app_result "" "$port" false "route add failed"; return 0
  fi
  step "pack app '$name' is in My apps (private): $(_route_url "$name")"
  _pack_app_result "$(_route_url "$name")" "$port" true ""
}

# _pack_install_apps <seat> <stage> — every app of the pack. Prints a JSON array.
_pack_install_apps() {
  local seat="$1" stage="$2" e out="[]" r
  [[ -f "$stage/manifest.json" ]] || { echo '[]'; return 0; }
  while IFS= read -r e; do
    [[ -n "$e" ]] || continue
    r=$(_pack_install_app "$seat" "$stage" "$e")
    out=$(jq -c --argjson r "$r" '. + [$r]' <<<"$out")
  done < <(_pack_app_entries "$stage/manifest.json")
  printf '%s\n' "$out"
}

# DIVE-9644: `agent rm` disables the unit (_rm_disable_seat_units); this removes
# its file, so a seat re-created under the same name does not inherit it.
_pack_apps_remove_units() {
  local seat="$1" f any=0
  for f in "$PACK_APP_UNIT_DIR"/5dive-app@agent-"$seat".*.service; do
    [[ -f "$f" && ! -L "$f" && "${f##*/}" == "5dive-app@agent-${seat}."*.service ]] || continue
    rm -f -- "$f" && any=1
  done
  (( any )) && _pack_app_systemctl daemon-reload
  return 0
}
