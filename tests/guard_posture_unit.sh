#!/usr/bin/env bash
# DIVE-11132 — `5dive guard look posture|web`: what only root can see, read-only,
# metadata only (src/guard_posture.sh).
#
#   P1  the four planted holes are each named with path (and line), who can
#       reach it, severity and a fix command: a 0644 Caddyfile holding a
#       basic_auth hash, a 0644 .env holding a fake key, a port on 0.0.0.0
#       with no firewall rule, sshd PasswordAuthentication yes (with the file
#       and line that set it).
#   P2  nothing is printed from a file's content: the fake key and the hash
#       never appear in the output.
#   P3  noise stays out: a 0600 .env, a .env.example, a 0644 Caddyfile with no
#       secret, a loopback port and a port the firewall filters are not findings.
#   P4  the Caddyfile finding names what re-breaks it (route add/rm on a CLI
#       without the DIVE-11120 fix), and says it is kept on one with it.
#   P5  ufw active with default deny: the open port is filtered; a database
#       port ufw allows from Anywhere is still high.
#   P7  the noise a real box showed stays out (migrations in a checkout, a
#       URL-only .env, code in a .bak, 5dive's own group-shared key files, a log
#       file a root cron writes to); a real database dump is a finding.
#   P6  what root runs: a root service whose script any account can write, a
#       group-writable folder in root's PATH.
#   N1  negative control: a clean box gives zero findings, a non-empty CHECKED
#       list and a NOT CHECKED list.
#   N2  the positive control failing (the probe account can read /etc/shadow)
#       says file reach was NOT checked instead of reporting clean.
#   W1  web: a source refused 20 times is listed; a 200 on /.htaccess and on
#       ?rest_route=/wp/v2/users are leaks; an ordinary 200 is not.
#   W2  web: query values are masked (a token in a query never prints).
#   W4  web: the box's own address is never a source; hosts lists the names served.
#   W3  web: no access log at all is a NOT CHECKED line with the fix, never clean.
#   W5  under set -euo pipefail, no log / no events / no sshd file match still
#       prints and exits 0 (a no-match grep -c must not kill the command).
#   T1  text mode prints severity, who, fix and re-breaks lines.
#
# Isolation: sources src/ directly; every reach of the box is a stubbed _gp_*
# seam over files in a temp dir. No root, no network.
# Run: bash tests/guard_posture_unit.sh
# shellcheck disable=SC1091,SC2016,SC2034,SC2154,SC2317
set -uo pipefail
# DIVE-2211: name the tree this harness grades (tests/lib/grading_tree.sh).
# Three-state: if the helper is unreachable (a staged copy that did not carry
# tests/lib/), the log says NO TREE WAS NAMED rather than falling silent, and a
# `set -e` harness is not killed by a failed source.
# NOTE the absence of `2>/dev/null`. Redirecting the source's stderr would also
# swallow the helper's own stderr line, which IS the payload.
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.." || exit 2
SRC=src
TMP="$(mktemp -d /tmp/guard-posture-unit.XXXXXX)"

# shellcheck disable=SC1090
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh lib/state.sh lib/audit.sh \
         lib/tasks_db.sh cmd_guard.sh guard_posture.sh; do
  source "$SRC/$f" 2>/dev/null
done
set +e
JSON_MODE=1
PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }
check() { if eval "$2"; then ok_t "$1"; else bad_t "$1" "${3:-}"; fi; }

declare -F _guard_look_posture >/dev/null || { echo "FAIL - _guard_look_posture is not defined"; exit 1; }

# ------------------------------------------------------------ the box, as files
NOW=1800000000
_guard_now() { printf '%s' "$NOW"; }
GP_ROOT_USER=$(id -un)
# The group seam never matches a real group, so a group-writable folder is reported whatever the
# seat's group is called (on CI the user and group are both "runner"; DIVE-11132 iteration 2).
GP_ROOT_GROUP=gp-no-such-group
R="$TMP/box"
mkdir -p "$R/etc/caddy" "$R/srv/shop" "$R/srv/blog" "$R/home/owner/app" "$R/etc/ssh/sshd_config.d" "$R/bin" "$R/opt/job"
_guard_passwd_lines() { printf 'root:x:0:0::/root:/bin/bash\nowner:x:1000:1000::/home/owner:/bin/bash\nagent-a:x:1001:1001::/home/agent-a:/bin/bash\nagent-b:x:1002:1002::/home/agent-b:/bin/bash\nwww-data:x:33:33::/var/www:/usr/sbin/nologin\n'; }
_guard_group_lines() { printf 'caddy:x:990:\nowner:x:1000:\n'; }
_gp_roots() { printf '%s\n' "$R/etc" "$R/srv" "$R/home"; }
_gp_as_nobody() {  # test -r|-w <path>: /etc/passwd yes, /etc/shadow per SHADOW_READABLE, else the "other" bits
  local op="$2" p="$3" m
  [[ "$p" == /etc/passwd ]] && return 0
  [[ "$p" == /etc/shadow ]] && { [[ "${SHADOW_READABLE:-0}" == 1 ]]; return; }
  m=$(stat -L -c %a -- "$p" 2>/dev/null) || return 1
  case "$op" in -r) (( (8#$m & 8#004) )) ;; -w) (( (8#$m & 8#002) )) ;; *) return 1 ;; esac
}
_gp_sshd_files() { printf '%s\n' "$R/etc/ssh/sshd_config"; }
_guard_sshd_ports() { printf '22\n'; }
_guard_pid_owner() { case "$1" in 50) printf 'root' ;; *) printf 'agent-a' ;; esac; }
_gp_proc_name() { case "$1" in 50) printf 'python3' ;; 60) printf 'redis-server' ;; 70) printf 'postgres' ;; *) printf 'node' ;; esac; }
_gp_cli_has_route_mode_fix() { [[ "${ROUTE_FIXED:-0}" == 1 ]]; }
_gp_secure_path() { printf '%s' "$R/bin"; }
_gp_root_cron() { :; }
_gp_etc_world_writable() { :; }
SERVICES=""; _gp_root_services() { [[ -n "$SERVICES" ]] && printf '%s\n' "$SERVICES"; return 0; }
UFW=""; NFT=""; IPT=""
_gp_ufw() { printf '%s' "$UFW"; }; _gp_nft() { printf '%s' "$NFT"; }; _gp_ipt() { printf '%s' "$IPT"; }
SSHD_T=""; _gp_sshd_T() { printf '%s' "$SSHD_T"; }
LISTEN=""; _gp_listen_addrs() { printf '%s' "$LISTEN"; }
LOGS=""; _gp_access_logs() { [[ -n "$LOGS" ]] && printf '%s\n' "$LOGS"; return 0; }
_gp_access_journal() { :; }
_gp_sudoers_files() { :; }

clean_box() {
  rm -rf "${R:?}/etc/caddy/"* "$R/srv/"*/.env* "$R/home/owner/app/"* "$R/opt/job/"*
  printf 'shop.example.com {\n\treverse_proxy 127.0.0.1:3000\n}\n' >"$R/etc/caddy/Caddyfile"; chmod 644 "$R/etc/caddy/Caddyfile"
  printf 'Port 22\nPasswordAuthentication no\n' >"$R/etc/ssh/sshd_config"
  SSHD_T=$'port 22\npasswordauthentication no\nkbdinteractiveauthentication no\npermitrootlogin prohibit-password\npermitemptypasswords no\nusepam yes\n'
  LISTEN=$'tcp\t0.0.0.0\t22\t1\ntcp\t*\t443\t2\ntcp\t127.0.0.1\t5432\t70\n'
  UFW=""; NFT=""; IPT=""; SERVICES=""
  chmod 755 "$R/bin"
}
plant() {
  # 1. a 0644 Caddyfile holding a basic_auth bcrypt hash (line 3)
  printf 'admin.example.com {\n\tbasic_auth {\n\t\tops $2a$14$AbCdEfGhIjKlMnOpQrStUuFAKEHASHFAKEHASHFAKEHASHFAKEHAS\n\t}\n\treverse_proxy 127.0.0.1:9000\n}\n' >"$R/etc/caddy/Caddyfile"
  chmod 644 "$R/etc/caddy/Caddyfile"
  # 2. a 0644 .env holding a fake key (line 2)
  printf 'NODE_ENV=production\nSTRIPE_SECRET_KEY=sk_live_FAKEFAKEFAKEFAKE1234\n' >"$R/srv/shop/.env"; chmod 644 "$R/srv/shop/.env"
  # 3. a port on 0.0.0.0 with no firewall rule
  LISTEN+=$'tcp\t0.0.0.0\t8080\t50\n'
  # 4. PasswordAuthentication yes, set in sshd_config line 2
  printf 'Port 22\nPasswordAuthentication yes\n' >"$R/etc/ssh/sshd_config"
  SSHD_T=${SSHD_T/passwordauthentication no/passwordauthentication yes}
}
noise() {
  printf 'API_KEY=sk_live_NOISENOISENOISE12345\n' >"$R/srv/blog/.env"; chmod 600 "$R/srv/blog/.env"
  printf 'API_KEY=sk_live_EXAMPLEEXAMPLE12345\n' >"$R/srv/blog/.env.example"; chmod 644 "$R/srv/blog/.env.example"
  printf 'www.example.com {\n\tfile_server\n}\n' >"$R/etc/caddy/site.caddy"; chmod 644 "$R/etc/caddy/site.caddy"
}
item() { jq -c --arg c "$1" '[.data.items[] | select(.check == $c)]' <<<"$OUT"; }

# ================================================================ P — planted
clean_box; plant; noise
OUT=$(_guard_look_posture 2>/dev/null)
CF=$(item secret-file | jq -c '[.[] | select(.where | test("Caddyfile"))][0]')
EV=$(item secret-file | jq -c '[.[] | select(.where | test("shop/.env "))][0]')
PT=$(item open-port | jq -c '.[0]')
SS=$(item ssh-passwords | jq -c '.[0]')
check "P1a the 0644 Caddyfile with a hash: path, line, mode, every account, high, chgrp caddy + chmod 640" \
  '[[ $(jq -r .where <<<"$CF") == "$R/etc/caddy/Caddyfile lines 3 (mode 644 "* && $(jq -r .sev <<<"$CF") == high \
     && $(jq -r .who <<<"$CF") == "every account on this server (3 accounts, every agent included)" \
     && $(jq -r .fix <<<"$CF") == "chgrp caddy "*"&& chmod 640 "* ]]' "$CF"
check "P1b the 0644 .env with a fake key: path, line 2, every account, high, chmod o-rwx" \
  '[[ $(jq -r .where <<<"$EV") == "$R/srv/shop/.env lines 2 (mode 644 "* && $(jq -r .sev <<<"$EV") == high \
     && $(jq -r .fix <<<"$EV") == "chmod o-rwx '"'"'$R/srv/shop/.env'"'"'"* ]]' "$EV"
check "P1c 0.0.0.0:8080 with no firewall rule: anyone on the internet, says root, offers guard fix port" \
  '[[ $(jq -r .where <<<"$PT") == "0.0.0.0:8080/tcp (python3, firewall: no rule)" && $(jq -r .who <<<"$PT") == "anyone on the internet" \
     && $(jq -r .why <<<"$PT") == *"runs as root"* && $(jq -r .fix <<<"$PT") == *"5dive guard fix port 8080/tcp"* ]]' "$PT"
check "P1d PasswordAuthentication yes: high, names the file and line that set it, the fix writes a 00- drop-in" \
  '[[ $(jq -r .sev <<<"$SS") == high && $(jq -r .where <<<"$SS") == *"set at $R/etc/ssh/sshd_config:2"* \
     && $(jq -r .fix <<<"$SS") == *"00-no-passwords.conf"*"sshd -t"* && $(jq -r .rebreak <<<"$SS") == *"FIRST value"* ]]' "$SS"
check "P2 no secret content is ever printed (fake key, hash)" \
  '[[ "$OUT" != *FAKEFAKE* && "$OUT" != *FAKEHASH* && "$OUT" != *NOISE* ]]'
check "P3 no finding for a 0600 .env, a .env.example, a Caddy file with no secret, a loopback port" \
  '[[ $(jq "[.data.items[] | select(.where | test(\"blog/|site.caddy|5432\"))] | length" <<<"$OUT") == 0 \
     && $(jq ".data.items | length" <<<"$OUT") == 4 ]]' "$(jq -c '.data.items | map(.where)' <<<"$OUT")"
check "P4 the Caddyfile names what re-breaks it: route add/rm 0644 before the fix" \
  '[[ $(jq -r .rebreak <<<"$CF") == *"route add/rm rewrites this file as 0644"* ]]' "$CF"
ROUTE_FIXED=1; OUT=$(_guard_look_posture 2>/dev/null); ROUTE_FIXED=0
check "P4b on a CLI with the fix it says route add/rm keeps the mode" \
  '[[ $(item secret-file | jq -r "[.[] | select(.where | test(\"Caddyfile\"))][0].rebreak") == *"keeps the mode now"* ]]'

# P5 — the firewall decides
UFW=$'Status: active\nDefault: deny (incoming), allow (outgoing), disabled (routed)\n\nTo                         Action      From\n--                         ------      ----\n22/tcp                     ALLOW IN    Anywhere\n6379/tcp                   ALLOW IN    Anywhere\n'
LISTEN+=$'tcp\t0.0.0.0\t6379\t60\n'
OUT=$(_guard_look_posture 2>/dev/null)
check "P5 ufw default deny filters 8080; Redis allowed from Anywhere is high; checked line names ufw" \
  '[[ $(item open-port | jq -r "map(.where) | join(\";\")") == "0.0.0.0:6379/tcp (redis-server, firewall: allowed)" \
     && $(item open-port | jq -r ".[0].sev") == high && $(jq -r ".data.checked | join(\" \")" <<<"$OUT") == *"firewall: ufw (active)"* ]]' \
  "$(item open-port)"
UFW=""; NFT=$'table inet filter {\n chain input {\n  type filter hook input priority 0; policy drop;\n  tcp dport 22 accept\n }\n}\n'
OUT=$(_guard_look_posture 2>/dev/null)
check "P5b nftables input policy drop filters both" '[[ $(item open-port | jq length) == 0 ]]' "$(item open-port)"
NFT=""

# P6 — what root runs
printf '#!/bin/sh\n' >"$R/opt/job/run.sh"; chmod 777 "$R/opt/job/run.sh"
SERVICES="shopjob.service	/bin/sh $R/opt/job/run.sh"
chmod 775 "$R/bin"
OUT=$(_guard_look_posture 2>/dev/null)
check "P6 a root service running a script any account can write; root's PATH folder writable by group" \
  '[[ $(item root-runs-writable | jq -r ".[0].where") == "$R/opt/job/run.sh (run by shopjob.service as root)" \
     && $(item root-runs-writable | jq -r ".[0].who") == "every account" \
     && $(item root-path | jq -r ".[0].where") == "$R/bin (in root'"'"'s PATH, mode 775 "* ]]' "$(jq -c .data.items <<<"$OUT")"

# P7 — the noise a real box showed (poke-two, 2026-12-21: 290 hits before, 52 after)
clean_box
mkdir -p "$R/home/owner/repo/.git" "$R/home/owner/repo/migrations" "$R/etc/5dive/connectors"
printf 'CREATE TABLE t (id int);\nINSERT INTO t VALUES (1);\n' >"$R/home/owner/repo/migrations/0001.sql"; chmod 644 "$R/home/owner/repo/migrations/0001.sql"
printf -- '-- PostgreSQL database dump\nCOPY public.users (id) FROM stdin;\n' >"$R/home/owner/shop-backup.sql"; chmod 644 "$R/home/owner/shop-backup.sql"
printf 'SECRET_DROP_BASE_URL=https://drop.example.com/v1\n' >"$R/home/owner/app/.env"; chmod 644 "$R/home/owner/app/.env"
printf 'BOT_TOKEN=1234567890:FAKEFAKEFAKEFAKEFAKE\n' >"$R/etc/5dive/connectors/bot.env"; chmod 640 "$R/etc/5dive/connectors/bot.env"; chgrp "$(id -gn)" "$R/etc/5dive/connectors/bot.env"
printf 'const token = getTokenFromSomewhereElse();\n' >"$R/home/owner/app/x.bak"; chmod 644 "$R/home/owner/app/x.bak"
printf 'log\n' >"$R/opt/job/out.log"; chmod 666 "$R/opt/job/out.log"
_gp_root_cron() { printf '%s\t%s\n' "/etc/cron.d/x:3" " /usr/bin/true >> $R/opt/job/out.log 2>&1"; }
OUT=$(_guard_look_posture 2>/dev/null)
_gp_root_cron() { :; }
check "P7 not findings: a migration in a git checkout, a URL-only .env, code in a .bak, 5dive's own group key file, a log a root cron appends to; a real dump is" \
  '[[ $(jq -r "[.data.items[].where | split(\" \")[0]] | join(\" \")" <<<"$OUT") == "$R/home/owner/shop-backup.sql" ]]' "$(jq -c '.data.items | map(.where)' <<<"$OUT")"
rm -rf "$R/home/owner/repo" "$R/home/owner/shop-backup.sql" "$R/etc/5dive" "$R/home/owner/app/"*

# ================================================================ N — controls
clean_box
OUT=$(_guard_look_posture 2>/dev/null)
check "N1 a clean box: zero findings, CHECKED lists each area, NOT CHECKED is not empty" \
  '[[ $(jq ".data.items | length" <<<"$OUT") == 0 && $(jq ".data.checked | length" <<<"$OUT") -ge 6 \
     && $(jq -r ".data.checked | join(\" \")" <<<"$OUT") == *"control: an ordinary account reads /etc/passwd and not /etc/shadow: ok"* \
     && $(jq ".data.not_checked | length" <<<"$OUT") -ge 2 ]]' "$OUT"
plant; SHADOW_READABLE=1; OUT=$(_guard_look_posture 2>/dev/null); SHADOW_READABLE=0
check "N2 a failed positive control: no secret-file findings AND a NOT CHECKED line says why" \
  '[[ $(item secret-file | jq length) == 0 && $(jq -r ".data.not_checked | join(\" \")" <<<"$OUT") == *"control failed"* ]]' "$OUT"

# ================================================================ W — web
LOGF="$TMP/access.log"; : >"$LOGF"
for i in $(seq 1 20); do
  printf '{"level":"info","ts":%s.5,"logger":"http.log.access","msg":"handled request","request":{"remote_ip":"203.0.113.9","client_ip":"203.0.113.9","method":"GET","host":"blog.example.com","uri":"/wp-login.php?x=%s"},"status":404}\n' "$((NOW - 100 + i))" "$i" >>"$LOGF"
done
printf '{"ts":%s.1,"request":{"client_ip":"198.51.100.4","host":"blog.example.com","uri":"/.htaccess"},"status":200}\n' "$((NOW - 50))" >>"$LOGF"
printf '{"ts":%s.1,"request":{"client_ip":"198.51.100.4","host":"blog.example.com","uri":"/?rest_route=/wp/v2/users&token=SEKRETVALUE"},"status":200}\n' "$((NOW - 40))" >>"$LOGF"
printf '{"ts":%s.1,"request":{"client_ip":"198.51.100.5","host":"blog.example.com","uri":"/index.html"},"status":200}\n' "$((NOW - 30))" >>"$LOGF"
printf '{"ts":%s.1,"request":{"client_ip":"198.51.100.6","host":"blog.example.com","uri":"/.env"},"status":200}\n' "$((NOW - 999999))" >>"$LOGF"
printf 'not json at all\n' >>"$LOGF"
for i in $(seq 1 20); do printf '{"ts":%s.1,"request":{"client_ip":"192.0.2.10","host":"blog.example.com","uri":"/.git/config"},"status":404}\n' "$((NOW - 20))" >>"$LOGF"; done
_guard_own_addrs() { printf '192.0.2.10\n'; }
LOGS="$LOGF"
OUT=$(_guard_look_web "" 2>/dev/null)
check "W1 refused source listed; /.htaccess and ?rest_route users are leaks; an ordinary 200 and an old one are not" \
  '[[ $(jq -c "[.data.sources[] | [.ip,.refused]]" <<<"$OUT") == "[[\"203.0.113.9\",20]]" \
     && $(jq -r "[.data.leaks[].path] | sort | join(\" \")" <<<"$OUT") == "/.htaccess /?rest_route=/wp/v2/users&token=…" \
     && $(jq .data.requests <<<"$OUT") == 43 ]]' "$OUT"
check "W4 the box's own address (its leak probe) is never a refused source; hosts lists the names served" \
  '[[ $(jq -c "[.data.sources[].ip]" <<<"$OUT") == "[\"203.0.113.9\"]" && $(jq -c "[.data.hosts[].host]" <<<"$OUT") == "[\"blog.example.com\"]" ]]' "$OUT"
check "W2 a query value never prints" '[[ "$OUT" != *SEKRETVALUE* ]]'
LOGS=""; OUT=$(_guard_look_web "" 2>/dev/null)
check "W3 no access log: NOT CHECKED with the log line to add, and no sources or leaks" \
  '[[ $(jq -r ".data.not_checked[0]" <<<"$OUT") == *"no access log"*"output file"* && $(jq ".data.leaks | length" <<<"$OUT") == 0 ]]' "$OUT"

# W5 under the CLI's own `set -euo pipefail` (header.sh) an empty probe must fall
# through, never kill the command silently: no access log (count 0), no events,
# a file with no secret line, sshd -T saying passwords yes while no listed file
# sets it. The strict run must print exactly what the lax run prints, rc 0.
strict() { set -euo pipefail; "$@" 2>/dev/null; echo "RC=$?"; }
LOGS=""
OUT=$(strict _guard_look_web "")
check "W5a strict mode, no access log and zero events: web still prints its NOT CHECKED line and exits 0" \
  '[[ "$OUT" == *"RC=0" && $(sed "\$d" <<<"$OUT" | jq -r ".data.not_checked[0]") == *"no access log"* ]]' "$OUT"
LOGS="$LOGF"; LAX=$(_guard_look_web "" 2>/dev/null); OUT=$(strict _guard_look_web "")
check "W5b strict mode, a real log: web prints the same as the lax run, rc 0" '[[ "$OUT" == "$LAX"$'"'"'\nRC=0'"'"' ]]' "$OUT"
clean_box; SSHD_T=${SSHD_T/passwordauthentication no/passwordauthentication yes}
OUT=$(strict _guard_look_posture)
check "W5c strict mode, sshd -T says passwords yes but no file line matches: named without a file:line, rc 0" \
  '[[ "$OUT" == *"RC=0" && $(sed "\$d" <<<"$OUT" | jq -r "[.data.items[] | select(.check == \"ssh-passwords\")][0].where") == "sshd PasswordAuthentication yes, port 22" ]]' "$OUT"
for box in clean planted; do
  clean_box; [[ "$box" == planted ]] && { plant; noise; }
  LAX=$(_guard_look_posture 2>/dev/null); OUT=$(strict _guard_look_posture)
  check "W5d strict mode, $box box: posture prints the same as the lax run, rc 0" \
    '[[ -n "$LAX" && "$OUT" == "$LAX"$'"'"'\nRC=0'"'"' ]]' "$OUT"
done
LOGS=""

# ================================================================ T — text mode
clean_box; plant
JSON_MODE=0; TXT=$(_guard_look_posture 2>/dev/null); JSON_MODE=1
check "T1 text mode: [high] lines with who, fix and re-breaks, then CHECKED and NOT CHECKED" \
  'grep -q "^\[high\] secret-file: " <<<"$TXT" && grep -q "^  fix: " <<<"$TXT" && grep -q "^  re-breaks: " <<<"$TXT" \
   && grep -q "^CHECKED: " <<<"$TXT" && grep -q "^NOT CHECKED: " <<<"$TXT"' "$TXT"
check "T2 the dispatcher routes look posture and look web (usage names both)" \
  '[[ "$(_guard_usage)" == *"guard look posture"* && "$(_guard_usage)" == *"guard look web"* ]] \
   && grep -q "posture) _guard_look_posture" "$SRC/cmd_guard.sh"'

echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
