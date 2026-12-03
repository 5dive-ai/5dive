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
  # DIVE-9865: on a one-address (.5dive.app) box the app is the path /<name>.
  local rname; rname=$(_route_norm "$name")
  local n p by owner="" routes
  routes=$(_route_list_lines)
  while read -r n p by; do [[ -n "$n" && "$n" == "$rname" ]] && owner="$by"; done <<<"$routes"
  if [[ "$owner" == "$seat" ]]; then
    step "pack app '$name' already in My apps: $(_route_url "$rname")"
    _pack_app_result "$(_route_url "$rname")" "$port" true ""; return 0
  fi
  if [[ -n "$owner" ]]; then
    warn "pack app '$name' runs on port $port but the name is taken by ${owner}'s app; publish it under another name: 5dive route add <name> --port=$port"
    _pack_app_result "" "$port" false "name taken by $owner"; return 0
  fi
  local -a fields=()
  [[ -n "$title" ]] && fields+=("title=$title")
  [[ -n "$icon" ]] && fields+=("icon=$icon")
  local out rc=0
  out=$( JSON_MODE=1; _route_exec "$uid" add "$rname" "$port" "${fields[@]+"${fields[@]}"}" 2>&1 ) || rc=$?
  if (( rc != 0 )); then
    warn "pack app '$name' runs on port $port but did not reach My apps: $(grep '^{' <<<"$out" | tail -1 | jq -r '.error.message // empty' 2>/dev/null)"
    _pack_app_result "" "$port" false "route add failed"; return 0
  fi
  step "pack app '$name' is in My apps (private): $(_route_url "$rname")"
  _pack_app_result "$(_route_url "$rname")" "$port" true ""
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

# ── DIVE-9720: export packs the seat's own apps (the other half of DIVE-9644) ─
#
# `agent export <seat>` carries the apps My apps shows for the seat (the routes
# whose builder is the seat) as apps[] + apps/<name>/, so importing the pack
# brings them back up. Only two shapes are packed, because only for those is
# the start known rather than guessed:
#   - a pack app (a 5dive-app@agent-<seat>.<app> unit): its folder and its
#     start command, read back from the unit;
#   - a static server (python3 -m http.server) the seat runs on a folder in its
#     own home: that folder, no start (import serves it static again).
# Anything else is named and left out: no unit, no folder, no start to give.
# The files are read AS the seat (a link it planted reaches only what it could
# read anyway), links are dropped, build/dependency folders are skipped, and the
# whole stage then goes through the export's secret tripwire like every file.

PACK_APP_EXPORT_SKIP=(.git node_modules .venv venv __pycache__ .cache .npm .pnpm-store)
PACK_APP_EXPORT_FILE_MAX=$((10 * 1024 * 1024))
PACK_APP_EXPORT_MAX_BYTES=$((50 * 1024 * 1024))

# _pack_app_exec_unquote <quoted> — the inverse of _pack_app_exec_quote.
_pack_app_exec_unquote() {
  local s="$1" out="" c n i
  [[ "$s" == \"*\" && ${#s} -ge 2 ]] || return 1
  s="${s:1:${#s}-2}"
  for (( i = 0; i < ${#s}; i++ )); do
    c="${s:i:1}"; n="${s:i+1:1}"
    if [[ "$c" == \\ && ( "$n" == \\ || "$n" == \" ) ]]; then out+="$n"; i=$((i + 1))
    elif [[ "$c" == '$' && "$n" == '$' ]] || [[ "$c" == % && "$n" == % ]]; then out+="$c"; i=$((i + 1))
    else out+="$c"; fi
  done
  printf '%s' "$out"
}

# _pack_app_unit_read <unit-file> — "<dir>\t<start>" of a pack-app unit; the
# start is empty for a static one. 1 when the file is not one we wrote.
_pack_app_unit_read() {
  local f="$1" dir exec start=""
  [[ -f "$f" && ! -L "$f" ]] || return 1
  dir=$(sed -n 's/^WorkingDirectory=//p' "$f" | head -1)
  exec=$(sed -n 's/^ExecStart=//p' "$f" | head -1)
  [[ -n "$dir" && -n "$exec" ]] || return 1
  case "$exec" in
    '/bin/sh -c "'*) start=$(_pack_app_exec_unquote "${exec#/bin/sh -c }") || return 1 ;;
    '/usr/bin/env python3 -m http.server '*) start="" ;;
    *) return 1 ;;
  esac
  printf '%s\t%s\n' "$dir" "$start"
}

# Test seam: what listens on <port>: its uid, its cwd, then one argv word a line.
_pack_app_listener() {
  local port="$1" pid
  pid=$(ss -Hltnp "( sport = :$port )" 2>/dev/null | grep -o 'pid=[0-9]*' | head -1) || return 1
  pid="${pid#pid=}"; [[ -n "$pid" && -d "/proc/$pid" ]] || return 1
  stat -c %u "/proc/$pid" || return 1
  readlink "/proc/$pid/cwd" || return 1
  tr '\0' '\n' <"/proc/$pid/cmdline" || return 1
  return 0
}

# _pack_app_static_dir <seat-uid> <port> — the folder a seat's own python
# http.server on <port> serves. 1 for any other listener.
_pack_app_static_dir() {
  local uid="$1" port="$2" luid cwd dir="" i
  local -a argv=()
  mapfile -t argv < <(_pack_app_listener "$port" 2>/dev/null)
  (( ${#argv[@]} >= 3 )) || return 1
  luid="${argv[0]}"; cwd="${argv[1]}"; argv=("${argv[@]:2}")
  [[ "$luid" == "$uid" ]] || return 1
  [[ "${argv[0]##*/}" =~ ^python3?(\.[0-9]+)?$ ]] || return 1
  local mod=0
  for (( i = 1; i < ${#argv[@]}; i++ )); do
    case "${argv[i]}" in
      -m) [[ "${argv[i+1]:-}" == http.server ]] && mod=1 ;;
      -d|--directory) dir="${argv[i+1]:-}" ;;
      --directory=*) dir="${argv[i]#--directory=}" ;;
    esac
  done
  (( mod )) || return 1
  [[ -n "$dir" ]] || dir="$cwd"
  [[ "$dir" == /* ]] || dir="$cwd/$dir"
  printf '%s' "$dir"
}

# _pack_app_stage_files <user> <src> <dst> — copy an app folder into the stage,
# read as <user>. Prints "<files> <bytes>"; 1 when nothing could be read.
# Any further arguments name top-level folders of <src> to leave out too
# (DIVE-9814: a single-app export leaves the app's own data/ behind).
_pack_app_stage_files() {
  local user="$1" src="$2" dst="$3" x big
  shift 3
  local -a prune=()
  for x in "${PACK_APP_EXPORT_SKIP[@]}"; do prune+=(-o -name "$x"); done
  for x in "$@"; do prune+=(-o -path "$src/$x"); done
  prune=(\( "${prune[@]:1}" \) -prune -o)
  mkdir -p "$dst" || return 1
  # Pick the files first, as the seat: only regular files (a pack never carries
  # a link; import refuses one) at or under the per-file cap, so a multi-GB
  # video never reaches the stage disk.
  big=$(_pack_app_as "$user" find "$src" -mindepth 1 "${prune[@]}" \
          -type f -size "+${PACK_APP_EXPORT_FILE_MAX}c" -printf x 2>/dev/null | wc -c)
  _pack_app_as "$user" find "$src" -mindepth 1 "${prune[@]}" \
      -type f -size "-$((PACK_APP_EXPORT_FILE_MAX + 1))c" -printf '%P\0' 2>/dev/null \
    | _pack_app_as "$user" tar -C "$src" --null --no-recursion -T - -cf - 2>/dev/null \
    | tar -x -C "$dst" --no-same-owner 2>/dev/null
  find "$dst" -mindepth 1 ! -type f ! -type d -delete 2>/dev/null
  (( big )) && warn "app folder $src: left out $big file(s) over $((PACK_APP_EXPORT_FILE_MAX / 1024 / 1024)) MB"
  chmod -R u+rwX,go+rX "$dst" 2>/dev/null
  local n b
  n=$(find "$dst" -type f 2>/dev/null | wc -l)
  b=$(find "$dst" -type f -printf '%s\n' 2>/dev/null | awk '{s+=$1} END {print s+0}')
  (( n > 0 )) || return 1
  printf '%s %s\n' "$n" "$b"
}

_pack_app_human_size() {
  local b="$1"
  if (( b >= 1048576 )); then awk -v b="$b" 'BEGIN { printf "%.1f MB", b / 1048576 }'
  elif (( b >= 1024 )); then printf '%d KB' $(( (b + 1023) / 1024 ))
  else printf '%d B' "$b"; fi
}

# _pack_export_apps <seat> <stage> [<only> [<skip>...]] — stage the seat's own
# apps under <stage>/apps/<name>/ and print the manifest's apps[] (a JSON array).
# Every app left out is named on stderr with why. Never fails the export by
# itself. DIVE-9814: <only> stages that one app alone; each <skip> is a
# top-level folder of the app left out (route export: data).
_pack_export_apps() {
  local seat="$1" stage="$2" only="${3:-}" user="agent-$1" home uid
  local -a tskip=("${@:4}")
  home="$PACK_APP_HOME_ROOT/$user"
  local out='[]' n port by name dir start kind e why files bytes total=0 count=0
  uid=$(id -u "$user" 2>/dev/null) || { echo '[]'; return 0; }
  _pack_app_note() { warn "app '$1' not packed: $2"; }
  while read -r n port by; do
    [[ -n "$n" && "$by" == "$seat" ]] || continue
    name="${n#/}"
    [[ -z "$only" || "$n" == "$only" ]] || continue
    dir="" start="" kind=""
    local uline
    if uline=$(_pack_app_unit_read "$PACK_APP_UNIT_DIR/$(_pack_app_unit_name "$seat" "$name")"); then
      dir="${uline%%$'\t'*}"; start="${uline#*$'\t'}"; kind=unit
    elif dir=$(_pack_app_static_dir "$uid" "$port"); then
      kind=static
    else
      _pack_app_note "$name" "no start command; run it as a pack app first"; continue
    fi
    # Only a folder inside the seat's own home travels.
    local real; real=$(realpath -e -- "$dir" 2>/dev/null) || real=""
    if [[ -z "$real" || ! -d "$real" || "$real" != "$home"/* ]]; then
      _pack_app_note "$name" "its folder ${dir:-?} is not inside $home"; continue
    fi
    e=$(jq -cn --arg n "$name" --arg t "$(_route_meta "$n" title)" --arg i "$(_route_meta "$n" icon)" \
              --arg s "$start" --arg p "$port" \
      '{name:$n} + (if $t == "" then {} else {title:$t} end) + (if $i == "" then {} else {icon:$i} end)
       + (if $s == "" then {} else {start:$s} end) + (if ($p | test("^[0-9]+$")) then {port:($p | tonumber)} else {} end)')
    why=$(_pack_app_spec_why "$e")
    if [[ -n "$why" ]]; then _pack_app_note "$name" "$why"; continue; fi
    if (( count >= PACK_APP_MAX )); then _pack_app_note "$name" "a pack carries at most $PACK_APP_MAX apps"; continue; fi
    rm -rf "${stage:?}/apps/$name"
    local fb
    if ! fb=$(_pack_app_stage_files "$user" "$real" "$stage/apps/$name" "${tskip[@]+"${tskip[@]}"}"); then
      rm -rf "${stage:?}/apps/$name"; _pack_app_note "$name" "nothing readable in $real"; continue
    fi
    files="${fb% *}"; bytes="${fb#* }"
    if (( total + bytes > PACK_APP_EXPORT_MAX_BYTES )); then
      rm -rf "${stage:?}/apps/$name"
      _pack_app_note "$name" "$(_pack_app_human_size "$bytes") would take the pack's apps over $((PACK_APP_EXPORT_MAX_BYTES / 1024 / 1024)) MB"; continue
    fi
    total=$((total + bytes)); count=$((count + 1))
    out=$(jq -c --argjson e "$e" '. + [$e]' <<<"$out")
    step "app '$name' packed ($kind$([[ -n "$start" ]] && printf ', start: %s' "$start")): $files file(s), $(_pack_app_human_size "$bytes")"
  done < <(_route_list_lines)
  (( count )) || rm -rf "${stage:?}/apps"
  (( count )) && step "apps added $(_pack_app_human_size "$total") to the pack"
  printf '%s\n' "$out"
}

# ── DIVE-9679: removing a pack's agent can KEEP its app ───────────────────────
# `agent rm <seat> --keep-apps` runs this BEFORE the seat is torn down. Each of
# the seat's app units is moved to the claude seat: its files are copied to
# ~claude/apps/<name> (the copy is made AS the seat, so it reads only what the
# agent could read, and links and special files are dropped before claude takes
# it), the unit becomes 5dive-app@claude.<name>.service with User=claude and the
# same port and start command, and the route's by= becomes claude. The key, the
# guests and the title stay, so the owner's link and every invite keep working.
# The old unit is left in place for agent rm to disable and delete as usual.
# Prints a JSON array, one {name, kept, url, why} per app. Never exits.
PACK_APP_KEEP_USER="${PACK_APP_KEEP_USER:-claude}"

_pack_app_kept_unit_name() { printf '5dive-app@%s.%s.service' "$PACK_APP_KEEP_USER" "$1"; }

_pack_apps_keep() {
  local seat="$1" f app out="[]" r
  for f in "$PACK_APP_UNIT_DIR"/5dive-app@agent-"$seat".*.service; do
    [[ -f "$f" && ! -L "$f" ]] || continue
    app="${f##*/}"; app="${app#5dive-app@agent-"${seat}".}"; app="${app%.service}"
    _route_name_ok "$app" || continue
    r=$(_pack_app_keep_one "$seat" "$app" "$f")
    out=$(jq -c --argjson r "$r" '. + [$r]' <<<"$out")
  done
  printf '%s\n' "$out"
}

# _pack_app_keep_one <seat> <app> <unit-file> — one app; prints its result object.
_pack_app_keep_one() {
  local seat="$1" app="$2" f="$3" user="agent-$1" to="$PACK_APP_KEEP_USER"
  _pack_app_kept() { jq -cn --arg n "$app" --argjson k "$1" --arg u "$2" --arg w "$3" \
    '{name:$n, kept:$k, url:(if $u == "" then null else $u end), why:(if $w == "" then null else $w end)}'; }
  local port src dest home nunit nfile
  port=$(_pack_app_unit_port "$f") || { _pack_app_kept false "" "its unit names no port"; return 0; }
  home="$PACK_APP_HOME_ROOT/$user"
  src="$home/apps/$app"
  [[ "$(sed -n 's/^WorkingDirectory=//p' "$f" | head -1)" == "$src" && -d "$src" && ! -L "$src" && ! -L "$home/apps" ]] \
    || { _pack_app_kept false "" "its folder is not $src"; return 0; }
  dest="$PACK_APP_HOME_ROOT/$to/apps/$app"
  [[ ! -e "$dest" ]] || { _pack_app_kept false "" "$dest already exists"; return 0; }
  nunit=$(_pack_app_kept_unit_name "$app"); nfile="$PACK_APP_UNIT_DIR/$nunit"
  [[ ! -e "$nfile" ]] || { _pack_app_kept false "" "$nunit already exists"; return 0; }

  # Files: read AS the seat into a staging copy, drop anything not a plain file
  # or folder, then claude copies it into its own home.
  local tmpd cprc=1
  if tmpd=$(mktemp -d 2>/dev/null); then
    { chown "$user" "$tmpd" && _pack_app_as "$user" cp -R "$src/." "$tmpd/" \
      && chown -R root:root "$tmpd" && find "$tmpd" -mindepth 1 ! -type f ! -type d -delete \
      && chmod -R a+rX,go-w "$tmpd" \
      && _pack_app_as "$to" mkdir -p "$dest" && _pack_app_as "$to" cp -R "$tmpd/." "$dest/"; } 2>/dev/null && cprc=0
    rm -rf "$tmpd"
  fi
  (( cprc == 0 )) || { _pack_app_kept false "" "could not copy its files"; return 0; }

  # Unit: the same file with the new user and folder; ExecStart is kept byte for byte
  # (a static app's --directory moves with the folder).
  local tmpu; tmpu=$(mktemp "${nfile}.XXXXXX" 2>/dev/null) || { _pack_app_kept false "" "could not write its unit"; return 0; }
  awk -v u="$user" -v t="$to" -v s="$src" -v d="$dest" -v a="$app" '
    $0 == "User=" u { print "User=" t; next }
    $0 == "WorkingDirectory=" s { print "WorkingDirectory=" d; next }
    /^Description=/ { print "Description=5dive app " a " (kept from a removed agent)"; next }
    /^ExecStart=\/usr\/bin\/env python3 -m http\.server / { n = index($0, " --directory " s); if (n && substr($0, n) == " --directory " s) { print substr($0, 1, n - 1) " --directory " d; next } }
    { print }' "$f" > "$tmpu"
  grep -qx "User=$to" "$tmpu" && ! grep -q "agent-$seat" "$tmpu" \
    || { rm -f "$tmpu"; _pack_app_kept false "" "its unit could not be moved"; return 0; }
  chmod 644 "$tmpu"; mv -f "$tmpu" "$nfile"
  _pack_app_systemctl stop "${f##*/}"
  _pack_app_systemctl daemon-reload
  if ! { _pack_app_systemctl enable "$nunit" && _pack_app_systemctl restart "$nunit"; }; then
    warn "kept app '$app': its service did not start as $to (journalctl -u $nunit)"
  fi
  _ROUTE_REHOMED=""
  if route_rehome_port "$seat" "$port" "$to"; then
    step "kept app '$app': it runs as $to now, same link: $(_route_url "$_ROUTE_REHOMED")"
    _pack_app_kept true "$(_route_url "$_ROUTE_REHOMED")" ""
  else
    warn "kept app '$app' runs as $to on port $port, but its route did not move; publish it again: sudo 5dive route add $app --port=$port"
    _pack_app_kept true "" "route not moved"
  fi
}
