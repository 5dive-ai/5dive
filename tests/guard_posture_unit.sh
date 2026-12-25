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
#   P9  DIVE-11604: root's own crontab (no account column) gets the same tests as the
#       system files: a group-writable script is high, the same script at 755 is not,
#       a writable folder above it is; an unreadable crontab is NOT CHECKED by name;
#       a command line, which can hold a key, never prints.
#   N1  negative control: a clean box gives zero findings, a non-empty CHECKED
#       list and a NOT CHECKED list.
#   N2  the positive control failing (the probe account can read /etc/shadow)
#       says file reach was NOT checked instead of reporting clean.
#   N3  DIVE-11637: a file nobody else can reach is never opened (that was the slow part).
#   N4  a batched read that stops part way is NOT CHECKED, never "nobody can read it".
#   G5  each member of a group is asked once for all its files.
#   W1  web: a source refused 20 times is listed; a 200 on /.htaccess and on
#       ?rest_route=/wp/v2/users are leaks; an ordinary 200 is not.
#   W2  web: query values are masked (a token in a query never prints).
#   W4  web: the box's own address is never a source; hosts lists the names served.
#   W3  web: no access log at all is a NOT CHECKED line with the fix, never clean.
#   W5  under set -euo pipefail, no log / no events / no sshd file match still
#       prints and exits 0 (a no-match grep -c must not kill the command).
#   G1  a group-readable secret in a 700 folder is not a finding, the same file in a
#       755 folder is, and only the accounts that really read it are named.
#   G2  a member the probe cannot run as is a NOT CHECKED line, never "cannot read".
#   G3  the real probe (runuser, no stub) tells the two folders apart; needs root.
#   G4  the module sourced inside a function, as the shipped CLI loads it, under
#       set -euo pipefail: the group branch still handles an account name with a hyphen.
#   W6  web: a request only in the rotated log inside the window is counted (nginx
#       .1, a dated .gz, Caddy's own roll), and a covered window has no gap line.
#   W7  web: a log that starts inside the window is NOT CHECKED with its start time;
#       so are an empty log and a journal that starts late.
#   P5g  DIVE-11518: a port one of 5dive's own services holds is never a finding.
#   P5c-P8b, W9  DIVE-11423: a port the firewall closes is named, one it opens to all
#       is a finding, one opened to a single address is not; a program owned by an
#       account with full sudo is no finding; the box's own probe is no leak.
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
_gp_as_account() {  # <account> test -r <path>: the group bits of the file, and every folder up to $R open to others
  local a="$1" p="$4" m d
  [[ " ${BROKEN_ACCOUNTS:-} " == *" $a "* ]] && return 1
  [[ "$p" == /etc/passwd ]] && return 0
  m=$(stat -L -c %a -- "$p") || return 1; (( 8#$m & 8#040 )) || return 1
  d=$(dirname -- "$p")
  while [[ "$d" == "$R"/* ]]; do m=$(stat -c %a -- "$d"); (( 8#$m & 8#001 )) || return 1; d=$(dirname -- "$d"); done
}
# the two batched reads, over the stubs above; NOBODY_STOPS_AT=<n> cuts the first one short after n paths
NOBODY_STOPS_AT=""
_gp_nobody_reads() { local p i=0; while IFS= read -r p; do [[ "$NOBODY_STOPS_AT" != "$i" ]] || { cat >/dev/null; return 1; }; i=$((i+1)); ! _gp_as_nobody test -r "$p" || printf '%s\n' "$p"; done; return 0; }
_gp_account_reads() { local p; echo "$1" >>"$TMP/account-asks"; while IFS= read -r p; do ! _gp_as_account "$1" test -r "$p" || printf '%s\n' "$p"; done; return 0; }
_gp_sshd_files() { printf '%s\n' "$R/etc/ssh/sshd_config"; }
_guard_sshd_ports() { printf '22\n'; }
_guard_pid_owner() { case "$1" in 50) printf 'root' ;; *) printf 'agent-a' ;; esac; }
_gp_proc_name() { case "$1" in 50) printf 'python3' ;; 60) printf 'redis-server' ;; 70) printf 'postgres' ;; *) printf 'node' ;; esac; }
_gp_cli_has_route_mode_fix() { [[ "${ROUTE_FIXED:-0}" == 1 ]]; }
_gp_secure_path() { printf '%s' "$R/bin"; }
CRON_FILES=""; UNREAD=""   # "system|own\t<file>" lines; the one file whose read fails
_gp_cron_files() { [[ -z "$CRON_FILES" ]] || printf '%s\n' "$CRON_FILES"; }
_gp_read_file() { [[ "$1" != "$UNREAD" ]] && cat -- "$1"; }
_gp_etc_world_writable() { :; }
SERVICES=""; _gp_root_services() { [[ -n "$SERVICES" ]] && printf '%s\n' "$SERVICES"; return 0; }
UFW=""; NFT=""; IPT=""
_gp_ufw() { printf '%s' "$UFW"; }; _gp_nft() { printf '%s' "$NFT"; }; _gp_ipt() { printf '%s' "$IPT"; }
SSHD_T=""; _gp_sshd_T() { printf '%s' "$SSHD_T"; }
LISTEN=""; _gp_listen_addrs() { printf '%s' "$LISTEN"; }
LOGS=""; _gp_access_logs() { [[ -n "$LOGS" ]] && printf '%s\n' "$LOGS"; return 0; }
JOURNAL=""; _gp_access_journal() { [[ -n "$JOURNAL" ]] && printf '%s\n' "$JOURNAL"; return 0; }
JSTART=""; _gp_journal_start() { printf '%s' "$JSTART"; }
_gp_sudoers_files() { :; }
REAL_FULL_SUDO=$(declare -f _gp_full_sudo)
FULL_SUDO=""; _gp_full_sudo() { [[ " $FULL_SUDO " == *" $1 "* ]]; }
_guard_file_roots() { printf '%s' "$R/srv:$R/home"; }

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
check "P1b the 0644 .env with a fake key: path, line 2, every account, high, one guard fix" \
  '[[ $(jq -r .where <<<"$EV") == "$R/srv/shop/.env lines 2 (mode 644 "* && $(jq -r .sev <<<"$EV") == high \
     && $(jq -r .fix <<<"$EV") == "5dive guard fix file '"'"'$R/srv/shop/.env'"'"' --why="* ]]' "$EV"
check "P1c 0.0.0.0:8080 with no firewall rule: anyone on the internet, says root, offers guard fix port" \
  '[[ $(jq -r .where <<<"$PT") == "0.0.0.0:8080/tcp (python3, firewall: no rule)" && $(jq -r .who <<<"$PT") == "anyone on the internet" \
     && $(jq -r .why <<<"$PT") == *"runs as root"* && $(jq -r .fix <<<"$PT") == *"5dive guard fix port 8080/tcp"* ]]' "$PT"
check "P1d PasswordAuthentication yes: high, names the file and line that set it, the fix is one guard fix" \
  '[[ $(jq -r .sev <<<"$SS") == high && $(jq -r .where <<<"$SS") == *"set at $R/etc/ssh/sshd_config:2"* \
     && $(jq -r .fix <<<"$SS") == "5dive guard fix ssh passwords --why="* && $(jq -r .rebreak <<<"$SS") == *"FIRST value"* ]]' "$SS"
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
check "P5c the port the firewall closes is named in CHECKED, with who reaches it" \
  '[[ $(jq -r ".data.checked | join(\" \")" <<<"$OUT") == *"nobody outside reaches them: 8080/tcp (python3)"* ]]' "$OUT"
UFW+=$'8080/tcp                   ALLOW IN    Anywhere\n'; OUT=$(_guard_look_posture 2>/dev/null)
check "P5d an ordinary port someone opened in the firewall is a finding: which, and that anyone reaches it" \
  '[[ $(item open-port | jq -r "[.[] | select(.where | test(\":8080/\"))][0] | .where + \"|\" + .who + \"|\" + .sev") == "0.0.0.0:8080/tcp (python3, firewall: allowed)|anyone on the internet|medium" \
     && $(item open-port | jq -r "[.[] | select(.where | test(\":8080/\"))][0].why") == *"a firewall rule lets everyone in"* ]]' "$(item open-port)"
_guard_pid_cgroup() { [[ "$1" == 50 ]] && printf '0::/system.slice/5dive-mail.service\n'; return 0; }; OUT=$(_guard_look_posture 2>/dev/null)
check "P5g DIVE-11518: a port a 5dive service holds is no finding whatever its process is called; it is named in CHECKED" \
  '[[ $(item open-port | jq -r "map(.where) | join(\" \")") != *:8080* && $(jq -r ".data.checked | join(\" \")" <<<"$OUT") == *"5dive'"'"'s own services need open"*"8080/tcp (5dive-mail)"* ]]' "$OUT"
_guard_pid_cgroup() { :; }
UFW=${UFW/8080\/tcp                   ALLOW IN    Anywhere/8080\/tcp                   ALLOW IN    198.51.100.7}; OUT=$(_guard_look_posture 2>/dev/null)
check "P5e a port opened for one address only is not open to everyone" '[[ $(item open-port | jq -r "map(.where) | join(\" \")") != *:8080* ]]' "$(item open-port)"
UFW=""; NFT=$'table inet filter {\n chain input {\n  type filter hook input priority 0; policy drop;\n  ip saddr 198.51.100.7 tcp dport 8080 accept\n }\n}\n'
OUT=$(_guard_look_posture 2>/dev/null)
check "P5f the same in nftables" '[[ $(item open-port | jq length) == 0 ]]' "$(item open-port)"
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

# P8 — a program root runs, owned by an account that is already root by sudo (a 5dive
# server's own node): not a finding, said in CHECKED. The same file owned by anyone else is.
clean_box; printf '#!/bin/sh\n' >"$R/opt/job/node"; chmod 755 "$R/opt/job" "$R/opt/job/node"; SERVICES="mail.service	$R/opt/job/node"
GP_ROOT_USER=gp-nobody; FULL_SUDO="$(id -un)"; OUT=$(_guard_look_posture 2>/dev/null); FULL_SUDO=""; OUT2=$(_guard_look_posture 2>/dev/null); GP_ROOT_USER=$(id -un)
check "P8 a root service's program owned by an account with full sudo is no finding but is named in CHECKED; owned by an ordinary account it is high" \
  '[[ $(jq ".data.items | length" <<<"$OUT") == 0 && $(jq -r ".data.checked | join(\" \")" <<<"$OUT") == *"already has full control of this server, so no new way in: $R/opt/job/node"* \
     && $(jq -r "[.data.items[] | select(.check == \"root-runs-writable\") | .sev] | first" <<<"$OUT2") == high ]]' "$OUT / $(jq -c .data.items <<<"$OUT2")"
SERVICES=""; rm -f "$R/opt/job/node"
SU=$(sudo() { printf 'User x may run the following commands on h:\n    %s\n' "$LINE"; }; eval "$REAL_FULL_SUDO"
     for LINE in '(ALL) NOPASSWD: ALL' '(ALL : ALL) NOPASSWD: ALL' '(ALL : ALL) ALL' '(root) NOPASSWD: /usr/local/bin/5dive _guard' '(claude) NOPASSWD: ALL'; do _gp_full_sudo x && printf y || printf n; done)
check "P8b full sudo is only ALL, as root, with no password" '[[ "$SU" == yynnn ]]' "$SU"

# P7 — the noise a real box showed (poke-two, 2026-12-21: 290 hits before, 52 after)
clean_box
mkdir -p "$R/home/owner/repo/.git" "$R/home/owner/repo/migrations" "$R/etc/5dive/connectors"
printf 'CREATE TABLE t (id int);\nINSERT INTO t VALUES (1);\n' >"$R/home/owner/repo/migrations/0001.sql"; chmod 644 "$R/home/owner/repo/migrations/0001.sql"
printf -- '-- PostgreSQL database dump\nCOPY public.users (id) FROM stdin;\n' >"$R/home/owner/shop-backup.sql"; chmod 644 "$R/home/owner/shop-backup.sql"
printf 'SECRET_DROP_BASE_URL=https://drop.example.com/v1\n' >"$R/home/owner/app/.env"; chmod 644 "$R/home/owner/app/.env"
printf 'BOT_TOKEN=1234567890:FAKEFAKEFAKEFAKEFAKE\n' >"$R/etc/5dive/connectors/bot.env"; chmod 640 "$R/etc/5dive/connectors/bot.env"; chgrp "$(id -gn)" "$R/etc/5dive/connectors/bot.env"
printf 'const token = getTokenFromSomewhereElse();\n' >"$R/home/owner/app/x.bak"; chmod 644 "$R/home/owner/app/x.bak"
printf 'log\n' >"$R/opt/job/out.log"; chmod 666 "$R/opt/job/out.log"
printf '* * * * * root /usr/bin/true >> %s 2>&1\n' "$R/opt/job/out.log" >"$TMP/cron-x"; CRON_FILES="system	$TMP/cron-x"
OUT=$(_guard_look_posture 2>/dev/null)
CRON_FILES=""
check "P7 not findings: a migration in a git checkout, a URL-only .env, code in a .bak, 5dive's own group key file, a log a root cron appends to; a real dump is" \
  '[[ $(jq -r "[.data.items[].where | split(\" \")[0]] | join(\" \")" <<<"$OUT") == "$R/home/owner/shop-backup.sql" ]]' "$(jq -c '.data.items | map(.where)' <<<"$OUT")"
rm -rf "$R/home/owner/repo" "$R/home/owner/shop-backup.sql" "$R/etc/5dive" "$R/home/owner/app/"*

# P9 — root's own crontab (DIVE-11604)
clean_box; J="$R/opt/job/run.sh"; C="$TMP/crontab-root"; chmod 755 "$R" "$R/opt" "$R/opt/job"   # whatever this seat's umask made them
said() { jq -r ".data.$1 | join(\"\n\")" <<<"$OUT"; }
printf '#!/bin/sh\n' >"$J"; chmod 775 "$J"
printf '# a comment\nMAILTO=a b c d e f g\n*/2 * * * * API_KEY=SEKRETCRON %s >/dev/null 2>&1\n' "$J" >"$C"; CRON_FILES="own	$C"
OUT=$(_guard_look_posture 2>/dev/null)
check "P9 a script the group can write, in root's own crontab, is high and names the line; the command line never prints" \
  '[[ $(item root-runs-writable | jq -r "map(.where + \" \" + .sev + \" \" + .who) | join(\"|\")") == "$J (root cron job at $C:3) high group $(id -gn)" \
     && $(said checked) == *"root'"'"'s own crontab: 1 lines"* && "$OUT" != *SEKRETCRON* ]]' "$OUT"
chmod 755 "$J"; OUT=$(_guard_look_posture 2>/dev/null)
check "P9b the same script at 755 is no finding, and the line still counts as checked" \
  '[[ $(jq ".data.items | length" <<<"$OUT") == 0 && $(said checked) == *"root'"'"'s own crontab: 1 lines"* ]]' "$OUT"
chmod 775 "$J"; UNREAD="$C"; OUT=$(_guard_look_posture 2>/dev/null); UNREAD=""; chmod 755 "$J"
check "P9c a crontab that cannot be read is NOT CHECKED by name and is not in CHECKED" \
  '[[ $(said not_checked) == *"root'"'"'s scheduled jobs in $C: the file could not be read"* && $(said checked) != *"own crontab"* ]]' "$OUT"
chmod 777 "$R/opt"; OUT=$(_guard_look_posture 2>/dev/null); chmod 1777 "$R/opt"; OUT2=$(_guard_look_posture 2>/dev/null); chmod 755 "$R/opt"
check "P9d a folder above it that any account can write is high, and its fix leaves that folder's owner alone; a sticky one is not a finding" \
  '[[ $(item root-runs-writable | jq -r ".[0] | .where + \" \" + .who") == "$J (root cron job at $C:3, through the folder $R/opt) every account" \
     && $(item root-runs-writable | jq -r ".[0].fix") == install* && $(jq ".data.items | length" <<<"$OUT2") == 0 ]]' "$OUT / $OUT2"
chmod 775 "$J"; printf '@reboot %s\n0 1 * * * bash -c "%s;true"\n0 2 * * * cd /srv && ./job.sh\n' "$J" "$J" >"$C"
printf '@daily root %s\n0 1 * * * owner %s\n' "$J" "$J" >"$TMP/cron-x"; CRON_FILES="own	$C"$'\n'"system	$TMP/cron-x"
OUT=$(_guard_look_posture 2>/dev/null); OUT2=$(set -euo pipefail; _guard_look_posture 2>/dev/null); RC=$?; CRON_FILES=""
check "P9f strict mode, as the CLI runs it: the same answer, rc 0" '[[ $RC == 0 && "$OUT2" == "$OUT" ]]' "rc=$RC $OUT2"
check "P9e @reboot, a quoted path and a system @daily line are read; another account's line is not; a relative script is NOT CHECKED" \
  '[[ $(item root-runs-writable | jq -r "map(.where | split(\" at \")[1]) | sort | join(\" \")") == "$(printf "%s\n" "$C:1)" "$C:2)" "$TMP/cron-x:1)" | LC_ALL=C sort | paste -sd" ")" \
     && $(said not_checked) == *"root cron job at $C:3 names without its full path"* ]]' "$OUT"
rm -f "$J"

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

clean_box; plant; noise
rm -f "$R/home/owner/app/.env"   # P7's leftover: clean_box keeps dotfiles
eval "$(declare -f _gp_secret_lines | sed '1s/_gp_secret_lines/_real_secret_lines/')"
_gp_secret_lines() { echo "$1" >>"$TMP/opened"; _real_secret_lines "$@"; }
: >"$TMP/opened"; OUT=$(_guard_look_posture 2>/dev/null)
eval "$(declare -f _real_secret_lines | sed '1s/_real_secret_lines/_gp_secret_lines/')"
check "N3 DIVE-11637: a file nobody else can reach is never opened, and still counts as a candidate" \
  '! grep -qF "$R/srv/blog/.env" "$TMP/opened" && grep -qF "$R/srv/shop/.env" "$TMP/opened" \
     && [[ $(jq -r ".data.checked | join(\" \")" <<<"$OUT") == *"secret files: 5 candidates"*", 2 reachable"* ]]' "$(cat "$TMP/opened") $(jq -c .data.checked <<<"$OUT")"
NOBODY_STOPS_AT=2; OUT=$(_guard_look_posture 2>/dev/null); NOBODY_STOPS_AT=""
check "N4 an answer that stops part way is NOT CHECKED, never a count of reachable files" \
  '[[ $(jq -r ".data.not_checked | join(\" \")" <<<"$OUT") == *"stopped part way, so file reach was not checked"* \
     && $(jq -r ".data.checked | join(\" \")" <<<"$OUT") != *"secret files:"* && $(item ssh-passwords | jq length) == 1 ]]' "$OUT"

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
cp "$LOGF" "$LOGF.own"; printf '{"ts":%s.1,"request":{"client_ip":"192.0.2.10","host":"blog.example.com","uri":"/.env"},"status":200}\n' "$((NOW - 10))" >>"$LOGF.own"
_gp_route_urls() { printf 'https://box.example.com/shop/\n'; }
LOGS="$LOGF.own"; OUT=$(_guard_look_web "" 2>/dev/null)
check "W9 the server's own probe is never a leak a stranger got; a stranger's still is" \
  '[[ $(jq -r "[.data.leaks[].path] | sort | join(\" \")" <<<"$OUT") == "/.htaccess /?rest_route=/wp/v2/users&token=…" ]]' "$OUT"
check "W9b the web view lists every published route, for the leak probe" '[[ $(jq -c .data.routes <<<"$OUT") == "[\"https://box.example.com/shop/\"]" ]]' "$OUT"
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
clean_box; plant; OUT=$(_gp_sshd_T() { return 255; }; strict _guard_look_posture)
check "W5e strict mode, sshd -T fails (DIVE-11637): SSH is NOT CHECKED, the rest of the view still prints, rc 0" \
  '[[ "$OUT" == *"RC=0" && $(sed "\$d" <<<"$OUT" | jq -r ".data.not_checked | join(\" \")") == *"sshd -T printed nothing"* \
     && $(sed "\$d" <<<"$OUT" | jq "[.data.items[] | select(.check == \"secret-file\")] | length") == 2 ]]' "$OUT"
for box in clean planted; do
  clean_box; [[ "$box" == planted ]] && { plant; noise; }
  LAX=$(_guard_look_posture 2>/dev/null); OUT=$(strict _guard_look_posture)
  check "W5d strict mode, $box box: posture prints the same as the lax run, rc 0" \
    '[[ -n "$LAX" && "$OUT" == "$LAX"$'"'"'\nRC=0'"'"' ]]' "$OUT"
done
LOGS=""

# ================================================================ G — the group branch tries the read
clean_box
mkdir -p "$R/srv/closed" "$R/srv/open"
for d in closed open; do printf 'API_KEY=sk_live_GROUPGROUPGROUP12345\n' >"$R/srv/$d/.env"; chmod 640 "$R/srv/$d/.env"; done
chmod 700 "$R/srv/closed"; chmod 755 "$R/srv/open"
# the group is whatever this seat's files carry; the finding needs owner != group, so name the group here
eval "$(declare -f _gp_secret_candidates | sed '1s/_gp_secret_candidates/_real_candidates/')"
_gp_secret_candidates() { _real_candidates "$@" | awk -F'\t' -v OFS='\t' -v r="$R/srv/" 'index($4, r) == 1 { $3 = "team" } 1'; }
eval "$(declare -f _guard_group_lines | sed '1s/_guard_group_lines/_real_group_lines/')"
_guard_group_lines() { _real_group_lines; printf 'team:x:991:agent-a,agent-b,root,%s\n' "$(id -un)"; }
OUT=$(_guard_look_posture 2>/dev/null)
check "G1 group-readable: the file in the 700 folder is not listed, the same file in the 755 folder is, to the members besides owner and root" \
  '[[ $(item secret-file | jq -r "map(.where | split(\" \")[0]) | join(\" \")") == "$R/srv/open/.env" \
     && $(item secret-file | jq -r ".[0].who") == "group team: agent-a,agent-b" && $(item secret-file | jq -r ".[0].sev") == medium \
     && $(jq -r ".data.not_checked | join(\" \")" <<<"$OUT") != *"could not be tried"* ]]' "$(item secret-file)"
mkdir -p "$R/srv/open2"; chmod 755 "$R/srv/open2"; printf 'API_KEY=sk_live_GROUPGROUPGROUP12345\n' >"$R/srv/open2/.env"; chmod 640 "$R/srv/open2/.env"
: >"$TMP/account-asks"; OUT=$(_guard_look_posture 2>/dev/null); rm -rf "$R/srv/open2"
check "G5 DIVE-11637: three group files are asked as each member once, not once per file, and both open ones are found" \
  '[[ $(paste -sd" " "$TMP/account-asks") == "agent-a agent-b" \
     && $(item secret-file | jq -r "map(.who) | unique | join(\"|\")") == "group team: agent-a,agent-b" && $(item secret-file | jq length) == 2 ]]' "$(cat "$TMP/account-asks") $OUT"
BROKEN_ACCOUNTS="agent-b"; OUT=$(_guard_look_posture 2>/dev/null); BROKEN_ACCOUNTS=""
check "G2 a member the probe cannot run as: named in NOT CHECKED, not in who" \
  '[[ $(item secret-file | jq -r ".[0].who") == "group team: agent-a" \
     && $(jq -r ".data.not_checked | join(\" \")" <<<"$OUT") == *"could not be tried as agent-b"* ]]' "$OUT"
STUBS=$(declare -f)   # sourcing again puts the real seams back; this restores the stubs after it
lazy_source() { source "$SRC/guard_posture.sh"; }
OUT=$(set -euo pipefail; unset _GP_READERS; lazy_source; eval "$STUBS"; BROKEN_ACCOUNTS="agent-b"; _guard_look_posture 2>"$TMP/g4.err"; echo "RC=$?")
G4RC=${OUT##*$'\n'}; OUT=${OUT%$'\n'*}
check "G4 sourced inside a function (the lazy loader), strict mode: hyphenated members are probed one by one, rc 0" \
  '[[ "$G4RC" == RC=0 && $(item secret-file | jq -r ".[0].who") == "group team: agent-a" \
     && $(jq -r ".data.not_checked | join(\" \")" <<<"$OUT") == *"could not be tried as agent-b"* ]]' "$G4RC $(cat "$TMP/g4.err")"
unset -f _gp_secret_candidates _guard_group_lines lazy_source
eval "$(declare -f _real_candidates | sed '1s/_real_candidates/_gp_secret_candidates/')"
eval "$(declare -f _real_group_lines | sed '1s/_real_group_lines/_guard_group_lines/')"
rm -rf "$R/srv/closed" "$R/srv/open"

AS_ROOT=(); (( EUID == 0 )) || AS_ROOT=(sudo -n)
if "${AS_ROOT[@]}" true 2>/dev/null; then
  G3=$("${AS_ROOT[@]}" bash -c '
    source "$1/guard_posture.sh"
    d=$(mktemp -d /tmp/guard-posture-real.XXXXXX); trap "rm -rf \"$d\"" EXIT; chmod 755 "$d"; mkdir -m 755 "$d/open"; mkdir -m 700 "$d/closed"
    g=$(id -gn nobody)
    for x in open closed; do echo x >"$d/$x/f"; chgrp "$g" "$d/$x/f"; chmod 640 "$d/$x/f"; _gp_as_account nobody test -r "$d/$x/f" && echo "$x"; done
    _gp_as_account nobody test -r /etc/shadow && echo shadow
    printf "%s\n" "$d/open/f" "$d/closed/f" /etc/shadow /etc/passwd | _gp_account_reads nobody | sed "s#^$d/##"
    printf "%s\n" "$d/open/f" /etc/shadow /etc/passwd | _gp_nobody_reads | sed "s#^$d/##"; true' _ "$PWD/$SRC" 2>/dev/null)
  check "G3 the real probe reads the file in the 755 folder and not in the 700 one, asked one by one and all at once" \
    '[[ "$G3" == $'"'"'open\nopen/f\n/etc/passwd\nopen/f\n/etc/passwd'"'"' ]]' "$G3"
else
  echo "skip - G3 needs root (no passwordless sudo on this seat)"
fi

# ================================================================ W6/W7 — rotated logs
mkdir -p "$TMP/nginx" "$TMP/caddy"
ng() { printf '%s - - [%s] "GET %s HTTP/1.1" %s 12 "-" "x"\n' "$2" "$(date -u -d "@$1" '+%d/%b/%Y:%H:%M:%S +0000')" "$3" "$4"; }
cj() { printf '{"ts":%s.1,"request":{"client_ip":"%s","host":"blog.example.com","uri":"%s"},"status":%s}\n' "$1" "$2" "$3" "$4"; }
NL="$TMP/nginx/access.log"
ng "$((NOW - 60))" 198.51.100.1 /now 200 >"$NL"
{ ng "$((NOW - 90000))" 198.51.100.2 /.git/old 200; ng "$((NOW - 7200))" 198.51.100.2 /.env 200; } >"$NL.1"; touch -d "@$((NOW - 7000))" "$NL.1"
LOGS="$NL"$'\n'"$NL.1"
OUT=$(_guard_look_web "" 2>/dev/null)
check "W6a nginx: the request only in access.log.1 inside the window is counted, the older line is not, no gap line" \
  '[[ $(jq .data.requests <<<"$OUT") == 2 && $(jq -c "[.data.leaks[].path]" <<<"$OUT") == "[\"/.env\"]" && $(jq -c .data.not_checked <<<"$OUT") == "[]" ]]' "$OUT"
: >"$NL"; gzip -c "$NL.1" >"$NL-20270115.gz"; touch -d "@$((NOW - 7000))" "$NL-20270115.gz"
LOGS="$NL"$'\n'"$NL-20270115.gz"; OUT=$(_guard_look_web "" 2>/dev/null)
check "W6b a dated, compressed rotation is read, and an empty live log it covers is no gap" \
  '[[ $(jq .data.requests <<<"$OUT") == 1 && $(jq -c .data.not_checked <<<"$OUT") == "[]" ]]' "$OUT"
CL="$TMP/caddy/shop.log"; CR="$TMP/caddy/shop-2027-01-15T06-00-00.000-size.log.gz"
cj "$((NOW - 60))" 198.51.100.1 / 200 >"$CL"; { cj "$((NOW - 90000))" 198.51.100.2 / 200; cj "$((NOW - 7200))" 198.51.100.2 /.env 200; } | gzip >"$CR"; touch -d "@$((NOW - 7000))" "$CR"
LOGS="$CL"$'\n'"$CR"; OUT=$(_guard_look_web "" 2>/dev/null)
check "W6c Caddy's own rolled .log.gz is read as the same log" \
  '[[ $(jq .data.requests <<<"$OUT") == 2 && $(jq -c "[.data.leaks[].path]" <<<"$OUT") == "[\"/.env\"]" && $(jq -c .data.not_checked <<<"$OUT") == "[]" ]]' "$OUT"
touch -d "@$((NOW - 88000))" "$CR"; OUT=$(_guard_look_web "" 2>/dev/null)
check "W6d a rotated file last written before the window is skipped, and shows the log reaches back" \
  '[[ $(jq .data.requests <<<"$OUT") == 1 && $(jq -c .data.not_checked <<<"$OUT") == "[]" ]]' "$OUT"
LOGS="$CL"; OUT=$(_guard_look_web "" 2>/dev/null)
check "W7a a log that starts inside the window: NOT CHECKED names it and the time it starts" \
  '[[ $(jq ".data.not_checked | length" <<<"$OUT") == 1 && $(jq -r ".data.not_checked[0]" <<<"$OUT") == "web traffic before $(_guard_when "$((NOW - 60))") in $CL: "* ]]' "$OUT"
: >"$NL"; LOGS="$NL"$'\n'"$CL"; OUT=$(strict _guard_look_web "")
check "W7b strict mode: an empty log and a short one are each NOT CHECKED, rc 0" \
  '[[ "$OUT" == *"RC=0" && $(sed "\$d" <<<"$OUT" | jq ".data.not_checked | length") == 2 && $(sed "\$d" <<<"$OUT" | jq -r ".data.not_checked[0]") == "web traffic in $NL: no request line"* ]]' "$OUT"
LOGS=""; JOURNAL=$(cj "$((NOW - 60))" 198.51.100.1 / 200); JSTART=$((NOW - 3600)); OUT=$(_guard_look_web "" 2>/dev/null)
check "W7c a journal that starts inside the window is NOT CHECKED before that; its request still counts" \
  '[[ $(jq .data.requests <<<"$OUT") == 1 && $(jq -r ".data.not_checked[0]" <<<"$OUT") == "web traffic before $(_guard_when "$((NOW - 3600))") in the system journal"* ]]' "$OUT"
JSTART=$((NOW - 999999)); OUT=$(_guard_look_web "" 2>/dev/null)
check "W7d a journal that reaches back past the window: no gap line" '[[ $(jq -c .data.not_checked <<<"$OUT") == "[]" ]]' "$OUT"
JOURNAL=""; JSTART=""
check "W8 a rotated name maps to its live log; a live name with a number in it stays itself" \
  '[[ $(_gp_log_series /var/log/nginx/access.log.2.gz) == /var/log/nginx/access.log && $(_gp_log_series /var/log/nginx/access.log) == /var/log/nginx/access.log \
     && $(_gp_log_series /var/log/caddy/a-2026-12-22T00-00-00.000.log) == /var/log/caddy/a.log && $(_gp_log_series /var/log/caddy/shop-2.log) == /var/log/caddy/shop-2.log ]]'

W8B=$(bash -c 'set -euo pipefail; source "$1/guard_posture.sh"; _gp_access_logs >/dev/null; echo alive' _ "$PWD/$SRC" 2>/dev/null)
check "W8b strict mode: the real log list survives patterns that match nothing" '[[ "$W8B" == alive ]]' "$W8B"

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
