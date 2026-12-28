#!/usr/bin/env bash
# DIVE-10767 — `5dive guard`: the fixed steps a security seat may take on its
# own, each lifting by itself after 24 hours (src/cmd_guard.sh).
#
#   F1-F3  the fixed list: an unknown step and `url` are refused; the display
#          order names only steps the case knows; steps --json lists url as
#          not available.
#   G1     the sudoers line: exact path, no wildcard, classified cli-scoped with
#          no extra entry, and the python classifier knows it.
#   O1-O4  on/off: a seat cannot turn a step on by itself; the owner can (and the
#          every-minute timer is written); a block is refused while a step is
#          off and when it is on for another seat; that other seat cannot turn
#          it off.
#   N1     never-touch, ip: private/loopback/link-local/CGNAT (the IPv4 ranges
#          are written in their IPv4-mapped IPv6 hex form, which also grades the
#          unwrap), the box's own address, a live SSH source (ss and who), a
#          recent login (journal and last), 5dive's own servers; a malformed one.
#   B1-B2  block ip: applied as one nft rule tagged with its id, one card with
#          gu:/gk: buttons and the plain-words text; the same block again is
#          the same id with no second card.
#   P1-P2  proof: a wrong nonce and an Undo nonce used as Keep (and the reverse)
#          are refused; the Keep nonce keeps the block.
#   U1     undo from a seat with the Undo proof lifts the rule; undo again says
#          so and changes nothing.
#   S1-S3  the sweep: puts back a rule a reboot dropped, lifts a block past 24
#          hours, says nothing when there is nothing, and refuses a seat caller.
#   R1-R2  rate cap: the 11th block in an hour and the 31st in force are refused.
#   K1-K3  key: baseline key refused (fresh rule), a key in a seat's home and a
#          5dive-marked key refused (never-touch), a new key is switched off by
#          prefix and undo restores the file byte for byte.
#   K4     DIVE-10817: the key file is read and rewritten AS the account whose
#          home holds it (uid:gid from passwd), never by a root redirect; trailing
#          blank lines survive block + undo; an over-cap file is refused, untouched;
#          a file no passwd home claims is not rewritten.
#   U2     user: system user, agent user, baseline user, a logged-in user and
#          the caller are refused; a new user is locked and unlocked.
#   T1     port: the sshd port, a baseline port, an agent's and 5dive's listener
#          are refused; a new port is blocked by an nft dport rule.
#   L1     look: auth-fails counts per IP; keys never print a key body.
#   L2-L7  DIVE-11488 the login log rotates: a login only in auth.log.1 or only in
#          auth.log.2.gz is found; a log shorter than --since, a damaged file and
#          no log at all are not_checked, never a clean empty list; a short journal
#          is filled in from the files without counting a line twice; the old stamp
#          with no year; the 500-row cap says so.
#   Y1-Y5  DIVE-11776 look users lists the system accounts: the ones there on the
#          first look are `before`; a new one, or an old one that gets a shell, is
#          an item; an unread passwd is an error, never a clean list.
#   J1-J7  DIVE-11574 look cron lists at jobs and systemd timers: what is there on
#          the first look is `before`, a later one is an item once and stays the
#          same row; cron rows keep their three keys; the at hash leaves the
#          environment out and nothing prints it; an account's timers are asked as
#          that account; a manager that gives no answer is not_checked.
#   J8-J11 DIVE-11645 a unit read that fails once is read again; one that stays
#          unreadable is not_checked, never a new item; a changed or missing file is.
#   D1     the root half reads its operation from stdin.
#   A1-A3  ask + the owner's tap: one card with gon:<rid>:<nonce32>, at most 3
#          lines; a wrong proof is refused; the right one turns the step on FOR
#          THE ASKING SEAT.
#   X1-X5  DIVE-11019 one fix, one yes: never-touch refused at offer time; one
#          card with gfx:<rid>:<nonce32>; the offering seat cannot apply it; the
#          owner's tap applies exactly that block (fresh rule waived, no 24h
#          lift, Undo only); a second tap and the sweep change nothing. X6 the
#          migration adds guard_requests.target to an existing store.
#   H1-H9  DIVE-11423 file: hostile paths (a link, a link folder, .., a folder, a
#          newline, a system path, a second name, a program) are refused at offer
#          time; a path with spaces works; only the tap closes it, mode only;
#          a second tap changes nothing; a file swapped between offer and tap is
#          left alone; Undo needs the tap and never reopens a changed file.
#   M1-M10 DIVE-11423 ssh passwords: refused with no working key, with a person who
#          only has a password, with a Match rule; the drop-in sorts first and
#          wins; bad or losing settings are rolled back; Undo removes it.
#   V1-V9  DIVE-11518 the owner who only uses the app: the output names the app chat
#          when the button is there, and says NO BUTTON when nothing reached the
#          owner; `guard cards` lists what to tap with no proof in it; the app's
#          exec applies and undoes, the offering seat running the same line does
#          not; the seat is told; port 25 of 5dive's own mail is never offered,
#          whatever its process calls itself.
#   W1-W15 DIVE-11530 the timer: fix, block, keep and on each set it up; when it
#          cannot be, the block stands and the card and the answer say it will not
#          survive a restart (or lift by itself); the update step repairs a box
#          that has blocks and no working timer, and is silent otherwise.
#   C1     every callback_data fits Telegram's 64 bytes, at a 12-digit id.
#   Z1     no real firewall/usermod/systemctl binary was ever reached.
#
# Isolation: sources src/ directly; nft, iptables, usermod, ss, who, last, sshd,
# ip, getent, journalctl, systemctl and ssh-keygen are shell functions, and the
# same names on PATH are traps that log. No root, no network, no firewall.
# Run: bash tests/guard_unit.sh
# shellcheck disable=SC1091,SC2016,SC2034,SC2069,SC2154,SC2164,SC2317  # the eval'd check strings read these; err_of keeps stderr only, on purpose
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
SRC=src
TMP="$(mktemp -d /tmp/guard-unit.XXXXXX)"

# Traps on PATH: if any real binary of these names would have run, it logs.
TRAPLOG="$TMP/real-calls"; : >"$TRAPLOG"
mkdir -p "$TMP/bin"
for b in nft iptables ip6tables usermod systemctl; do
  printf '#!/bin/sh\necho "%s $*" >>"%s"\nexit 1\n' "$b" "$TRAPLOG" >"$TMP/bin/$b"
  chmod +x "$TMP/bin/$b"
done
export PATH="$TMP/bin:$PATH"

# shellcheck disable=SC1090
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/agent_setup.sh lib/state.sh lib/audit.sh lib/registry.sh \
         lib/tasks_db.sh lib/actor.sh lib/box_token.sh cmd_task.sh task/routing.sh task/notify.sh \
         cmd_people.sh cmd_agent_create.sh cmd_owner_ask.sh cmd_guard.sh; do
  source "$SRC/$f" 2>/dev/null
done
set +e
unset SUDO_USER SUDO_UID

STATE_DIR="$TMP"; TASKS_DIR="$STATE_DIR/tasks"; TASKS_DB="$TASKS_DIR/tasks.db"
mkdir -p "$TASKS_DIR"
JSON_MODE=1

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }
check() { if eval "$2"; then ok_t "$1"; else bad_t "$1" "${3:-}"; fi; }

# ---------------------------------------------------------------- the stubs
NOW=1800000000
_guard_now() { printf '%s' "$NOW"; }
_gate_is_root() { return 0; }
audit_log() { :; }
# DIVE-11963: the real route is graded in owner_note_via_lead_unit.sh; here the seat has its own bot.
_task_agent_channel() { TASK_CH_AGENT="$1"; return 0; }
_owner_ask_route() { OA_OWNER_HID=""; _task_agent_channel "$1"; }
_task_resolve_gate_notifier() { printf 'root'; }
CARDS="$TMP/cards"; CARDS_TEXT="$TMP/cards.text"; : >"$CARDS"; : >"$CARDS_TEXT"
_task_send_owner() { printf '%s\n' "$2" >>"$CARDS"; printf '%s\n' "$4" >>"$CARDS_TEXT"; TASK_SEND_DELIVERED=1; }
_owner_app_linked() { return "${APP_LINKED:-1}"; }; box_is_chat_only() { return "${CHAT_ONLY:-1}"; }
registry_read() { printf '{"agents":{"root":{"channels":"%s"}}}' "${ROOT_CH:-dashboard}"; }
TOLD="$TMP/told"; : >"$TOLD"; _owner_ask_wake() { printf '%s|%s\n' "$1" "$2" >>"$TOLD"; }
_guard_pid_cgroup() { case "$1" in 60) printf '0::/system.slice/5dive-mail.service\n' ;; 61) printf '0::/system.slice/system-5dive\\x2dapp.slice/5dive-app@claude.shop.service\n' ;; 62) printf '0::/user.slice/user-1002.slice/user@1002.service/app.slice/5dive-mail.service\n' ;; *) printf '0::/system.slice/other.service\n' ;; esac; }
_guard_unit_dir() { printf '%s' "$TMP/units"; }
_guard_fix_lock_file() { printf '%s' "$TMP/fix.lock"; }
mkdir -p "$TMP/units"

H="$TMP/home"
PASSWD="$TMP/passwd"
cat >"$PASSWD" <<EOF
root:x:0:0::$H/root:/bin/bash
daemon:x:1:1::/usr/sbin:/usr/sbin/nologin
claude:x:1000:1000::$H/claude:/bin/bash
agent-root:x:1001:1000::$H/agent-root:/bin/bash
bob:x:1002:1002::$H/bob:/bin/bash
EOF
_guard_passwd_lines() { cat "$PASSWD"; }
ASLOG="$TMP/as.log"; : >"$ASLOG"
_guard_as() { printf '%s:%s %s %s\n' "$1" "$2" "$3" "${*: -1}" >>"$ASLOG"; shift 2; "$@"; }  # setpriv needs root: log who, run as us
_guard_group_lines() { printf 'sudo:x:27:bob\nusers:x:100:bob,claude\n'; }
for u in root claude agent-root bob; do mkdir -p "$H/$u/.ssh"; done
printf 'ssh-ed25519 ROOTKEY root@laptop\n' >"$H/root/.ssh/authorized_keys"
printf 'ssh-ed25519 CLAUDEKEY owner@laptop\n' >"$H/claude/.ssh/authorized_keys"
printf '# my keys\nssh-ed25519 BOBOLD bob@laptop\n' >"$H/bob/.ssh/authorized_keys"
fp_of() { local b="$1"; while (( ${#b} < 43 )); do b+="A"; done; printf 'SHA256:%s' "$b"; }

ssh-keygen() {  # -l -E sha256 -f <file>: the "blob" padded is its fingerprint
  local f="${*: -1}" line w i t="" blob="" comment=""
  IFS= read -r line <"$f"
  read -r -a w <<<"$line"
  for (( i=0; i<${#w[@]}; i++ )); do
    if [[ "${w[$i]}" == ssh-* ]]; then t="${w[$i]}"; blob="${w[$((i+1))]:-}"; comment="${w[*]:$((i+2))}"; break; fi
  done
  [[ -n "$t" && -n "$blob" ]] || return 255
  printf '256 %s %s (ED25519)\n' "$(fp_of "$blob")" "${comment:-no comment}"
}

# nft keeps its rules in a file, so a subshell's add is seen by the next call.
NFTRULES="$TMP/nft.rules"; : >"$NFTRULES"; printf '0' >"$TMP/nft.h"
nft() {
  case "$*" in
    "-f -")
      local l h; while IFS= read -r l; do
        if [[ "$l" == "add rule inet fivedive_guard input "* ]]; then
          h=$(( $(cat "$TMP/nft.h") + 1 )); printf '%s' "$h" >"$TMP/nft.h"
          printf '%s # handle %s\n' "${l#add rule inet fivedive_guard input }" "$h" >>"$NFTRULES"
        fi
      done ;;
    "-a list chain inet fivedive_guard input") cat "$NFTRULES" ;;
    "delete rule inet fivedive_guard input handle "*)
      grep -v "# handle ${*: -1}\$" "$NFTRULES" >"$NFTRULES.t"; mv "$NFTRULES.t" "$NFTRULES" ;;
  esac
  return 0
}
iptables() { return 0; }
ip6tables() { return 0; }
USERMODLOG="$TMP/usermod.log"; : >"$USERMODLOG"
usermod() { printf '%s\n' "$*" >>"$USERMODLOG"; return 0; }
systemctl() { printf 'systemctl %s\n' "$*" >>"$TMP/systemctl.log"; return 0; }
sshd() { printf 'port 2222\nloglevel INFO\n'; }
ip() { printf '2: eth0    inet 198.51.100.2/24 brd 198.51.100.255 scope global eth0\n'; }
getent() {
  case "$1" in
    ahosts) printf '198.51.100.77 STREAM %s\n198.51.100.77 DGRAM\n' "$2" ;;
    shadow) [[ "$2" == eve ]] && printf '%s\n' 'eve:$6$salt$hash:19000:0:99999:7:::' ;;
  esac
  return 0
}
LISTEN_EXTRA=""
ss() {
  if [[ "$*" == *"state established"* ]]; then
    printf '0 0 192.0.2.5:2222 198.51.100.13:51000 users:(("sshd",pid=901,fd=4))\n'
  else
    printf 'tcp LISTEN 0 128 0.0.0.0:2222 0.0.0.0:* users:(("sshd",pid=900,fd=3))\n'
    printf 'tcp LISTEN 0 511 0.0.0.0:80 0.0.0.0:* users:(("nginx",pid=10,fd=6),("nginx",pid=11,fd=6))\n'
    [[ -n "$LISTEN_EXTRA" ]] && printf '%s\n' "$LISTEN_EXTRA"
  fi
  return 0
}
_guard_pid_owner() { case "$1" in 30) printf 'agent-root' ;; *) printf 'root' ;; esac; }
who() { printf 'carol    pts/1        2026-12-16 03:00 (198.51.100.12)\n'; }
last() { printf 'alice    pts/0        198.51.100.11    Mon Dec 14 10:00 - 11:00  (01:00)\n'; }
journalctl() {
  printf '%s.000001 box sshd[1]: Accepted publickey for bob from 198.51.100.10 port 5555 ssh2\n' "$((NOW - 86400))"
  printf '%s.000001 box sshd[2]: Failed password for bob from 203.0.113.50 port 1 ssh2\n' "$((NOW - 60))"
  printf '%s.000001 box sshd[3]: Failed password for bob from 203.0.113.50 port 2 ssh2\n' "$((NOW - 50))"
  printf '%s.000001 box sshd[4]: Invalid user admin from 203.0.113.51 port 3\n' "$((NOW - 40))"
  printf '%s.000001 box sshd[4]: Failed password for invalid user admin from 203.0.113.51 port 3 ssh2\n' "$((NOW - 39))"
  return 0
}
_guard_auth_log_bases() { printf '%s\n' "$TMP/log/auth.log" "$TMP/log/secure"; }   # never this box's own login log

G() { _guard_run "$@"; }        # G <caller> <verb> … — caller "" = the owner
rc_of() { ( G "$@" ) >/dev/null 2>&1; echo $?; }
out_of() { ( G "$@" ) 2>/dev/null; }
err_of() { ( G "$@" ) 2>&1 >/dev/null; }
active_rules() { grep -c "5dive-guard:$1\"" "$NFTRULES"; }

# ================================================================ F — the fixed list
check "F1 an unknown step is refused" \
  '[[ $(rc_of "" block dns 203.0.113.9 --why=x) == "$E_VALIDATION" && $(err_of "" ask dns) == *"not a guard step"* ]]'
check "F2 url is listed but refused in v1 (block, ask, on)" \
  '[[ $(err_of "" block url https://example.com --why=x) == *"not available on this box yet"* \
     && $(rc_of root ask url) == "$E_VALIDATION" && $(rc_of "" on url --seat=root) == "$E_VALIDATION" ]]'
order_ok=1
for s in $_GUARD_STEP_ORDER; do _guard_step "$s" >/dev/null || order_ok=0; done
case_steps=$(sed -n '/^_guard_step() {/,/^}/p' "$SRC/cmd_guard.sh" | grep -oE '^    [a-z]+\)' | tr -d ' )' | sort | tr '\n' ' ')
check "F3 the display order names only listed steps; the case is the whole list; steps --json shows url off" \
  '(( order_ok )) && [[ "$case_steps" == "file ip key port ssh url user " \
     && $(out_of "" steps | jq -c "[.data.steps[] | select(.step==\"url\") | .available]") == "[false]" ]]' "case=$case_steps"

# ================================================================ G — the grant
SUD=$(render_standard_sudoers agent-root 0 0)
check "G1 one exact-path _guard sudoers line, no wildcard, classified cli-scoped with no extra; python copy knows it" \
  '[[ $(grep -cE "^agent-root ALL=\(root\) NOPASSWD: /usr/local/bin/5dive _guard$" <<<"$SUD") == 1 \
     && "$(classify_sudo_grant <<<"$SUD")" == "cli-scoped|root|0" ]] \
   && grep -qF "command == \"/usr/local/bin/5dive _guard\"" "$SRC/cmd_agent.sh"'

# ================================================================ O — on / off
check "O1 a seat cannot turn a step on by itself" '[[ $(rc_of root on ip --seat=root) == "$E_PERMISSION" ]]'
check "O2 block is refused while the step is off" \
  '[[ $(rc_of root block ip 203.0.113.9 --why=x) == "$E_PERMISSION" && $(err_of root block ip 203.0.113.9 --why=x) == *"is off"* ]]'
O3=$(out_of "" on ip --seat=root)
check "O3 the owner turns ip on for root; the every-minute timer is written and enabled" \
  '[[ $(jq -r .data.seat <<<"$O3") == root && -f "$TMP/units/5dive-guard.timer" ]] \
   && grep -q "ExecStart=/usr/local/bin/5dive guard _sweep" "$TMP/units/5dive-guard.service" \
   && grep -q "Persistent=true" "$TMP/units/5dive-guard.timer" && grep -q "enable --now 5dive-guard.timer" "$TMP/systemctl.log"' "$O3"
check "O4 block refused for a seat the step is not on for; that seat cannot turn it off" \
  '[[ $(err_of ops block ip 203.0.113.9 --why=x) == *"on for root, not for you"* && $(rc_of ops off ip) == "$E_PERMISSION" ]]'

# ================================================================ N — never-touch, ip
nt() { err_of root block ip "$1" --why=x; }
# The hex forms below are IPv4-mapped addresses in 10/8, 100.64/10 (CGNAT),
# 169.254/16 (link-local) and 192.168/16.
check "N1a private, loopback, link-local and CGNAT addresses (v4, v6 and v4-mapped) are never blocked" \
  '[[ $(nt 127.0.0.1) == *private* && $(nt ::ffff:a00:1) == *private* && $(nt ::ffff:6440:101) == *private* \
     && $(nt ::ffff:a9fe:101) == *private* && $(nt ::ffff:c0a8:101) == *private* \
     && $(nt ::1) == *private* && $(nt fe80::1) == *private* && $(nt fd00::5) == *private* ]]'
check "N1b the box's own address, live SSH sources (ss + who), recent logins (journal + last), 5dive's servers" \
  '[[ $(nt 198.51.100.2) == *"own address"* && $(nt 198.51.100.13) == *"right now"* && $(nt 198.51.100.12) == *"right now"* \
     && $(nt 198.51.100.10) == *"30 days"* && $(nt 198.51.100.11) == *"30 days"* && $(nt 198.51.100.77) == *"5dive"* \
     && $(nt ::ffff:c633:640d) == *"right now"* ]]'
check "N1c a malformed address is refused" \
  '[[ $(rc_of root block ip 1.2.3 --why=x) == "$E_VALIDATION" && $(rc_of root block ip "192.0.2.4;id" --why=x) == "$E_VALIDATION" ]]'

# ================================================================ B — block
: >"$CARDS"; : >"$CARDS_TEXT"
B1=$(out_of root block ip 203.0.113.9 --why="40 failed logins in one minute" --sign=Root)
B1ID=$(jq -r .data.id <<<"$B1")
B1MK=$(head -n1 "$CARDS")
UN=$(jq -r '.inline_keyboard[0][0].callback_data' <<<"$B1MK"); KN=$(jq -r '.inline_keyboard[0][1].callback_data' <<<"$B1MK")
check "B1 block applies one nft drop rule tagged with its id and sends one Undo/Keep card in plain words" \
  '[[ "$B1ID" =~ ^[0-9]+$ ]] && grep -q "ip saddr 203.0.113.9 counter drop comment \"5dive-guard:$B1ID\"" "$NFTRULES" \
   && [[ $(wc -l <"$CARDS") == 1 && "$UN" =~ ^gu:$B1ID:[0-9a-f]{32}$ && "$KN" =~ ^gk:$B1ID:[0-9a-f]{32}$ ]] \
   && grep -qxF "Root blocked 203.0.113.9: 40 failed logins in one minute. It lifts by itself in 24 hours." "$CARDS_TEXT" \
   && [[ $(jq -r .data.undo_at <<<"$B1") == $((NOW + 86400)) ]]' "$B1 / $B1MK"
B2=$(out_of root block ip 203.0.113.9 --why=again)
check "B2 the same block again is the same id, no second card, no second rule" \
  '[[ $(jq -r .data.id <<<"$B2") == "$B1ID" && $(jq -r .data.existing <<<"$B2") == true && $(wc -l <"$CARDS") == 1 \
     && $(active_rules "$B1ID") == 1 ]]'

# ================================================================ P — proof
UNONCE="${UN##*:}"; KNONCE="${KN##*:}"
check "P1 a seat with a wrong nonce cannot undo; an Undo nonce cannot Keep; a Keep nonce cannot Undo; no proof cannot Keep" \
  '[[ $(rc_of ops undo "$B1ID" --proof=00000000000000000000000000000000 --by=telegram:1234567890) == "$E_PERMISSION" \
     && $(rc_of ops keep "$B1ID" --proof="$UNONCE" --by=telegram:1234567890) == "$E_PERMISSION" \
     && $(rc_of ops undo "$B1ID" --proof="$KNONCE" --by=telegram:1234567890) == "$E_PERMISSION" \
     && $(rc_of root keep "$B1ID") == "$E_PERMISSION" \
     && $(db "SELECT status||COALESCE(undo_at,\"-\") FROM guard_blocks WHERE id=$B1ID;") == "active$((NOW + 86400))" ]]'
check "P2 the Keep nonce keeps the block (no undo time left)" \
  '[[ $(out_of ops keep "$B1ID" --proof="$KNONCE" --by=telegram:1234567890 | jq -r .data.status) == kept \
     && $(db "SELECT status||COALESCE(undo_at,\"-\") FROM guard_blocks WHERE id=$B1ID;") == "active-" ]]'

# ================================================================ U — undo
U1=$(out_of ops undo "$B1ID" --proof="$UNONCE" --by=telegram:1234567890)
U1B=$(out_of ops undo "$B1ID" --proof="$UNONCE" --by=telegram:1234567890)
check "U1 the Undo tap lifts the rule; a second undo says so and changes nothing" \
  '[[ $(jq -r .data.words <<<"$U1") == "Undone: 203.0.113.9 can reach the server again." \
     && $(active_rules "$B1ID") == 0 \
     && $(jq -r .data.changed <<<"$U1B") == false && $(jq -r .data.status <<<"$U1B") == undone \
     && $(db "SELECT ended_by FROM guard_blocks WHERE id=$B1ID;") == telegram:1234567890 ]]' "$U1 / $U1B"

# ================================================================ S — sweep
S1ID=$(out_of root block ip 203.0.113.10 --why="scan" | jq -r .data.id)
S2ID=$(out_of root block ip 203.0.113.11 --why="scan" | jq -r .data.id)
NOW=$((NOW + 600))
grep -v "5dive-guard:$S2ID\"" "$NFTRULES" >"$NFTRULES.t"; mv "$NFTRULES.t" "$NFTRULES"   # a reboot dropped S2's rule
SW1=$(out_of "" _sweep)
check "S1 the sweep puts back a rule a reboot dropped, and lifts nothing early" \
  '[[ $(jq -c .data.reapplied <<<"$SW1") == "[$S2ID]" && $(jq -c .data.undone <<<"$SW1") == "[]" && $(active_rules "$S2ID") == 1 ]]' "$SW1"
NOW=$((NOW + 86400))
SW2=$(out_of "" _sweep)
SW3=$(JSON_MODE=0; out_of "" _sweep)
check "S2 the sweep lifts every block past 24 hours, then says nothing when there is nothing" \
  '[[ $(jq -c .data.undone <<<"$SW2") == "[$S1ID,$S2ID]" && $(db "SELECT COUNT(*) FROM guard_blocks WHERE status=\"active\";") == 0 \
     && $(db "SELECT ended_by FROM guard_blocks WHERE id=$S1ID;") == timer && $(grep -c "5dive-guard:" "$NFTRULES") == 0 && -z "$SW3" ]]' "$SW2 / $SW3"
check "S3 a seat cannot run the sweep" '[[ $(rc_of root _sweep) == "$E_PERMISSION" ]]'

# ================================================================ R — rate cap
NOW=$((NOW + 7200))
for i in 1 2 3 4 5 6 7 8 9 10; do ( G root block ip "203.0.113.$((100 + i))" --why=flood ) >/dev/null 2>&1; done
check "R1 the 11th block in one hour is refused" \
  '[[ $(db "SELECT COUNT(*) FROM guard_blocks WHERE status=\"active\";") == 10 && $(rc_of root block ip 203.0.113.120 --why=flood) == "$E_CONFLICT" ]]'
NOW=$((NOW + 3601))
for i in $(seq 1 20); do
  db "INSERT INTO guard_blocks (step,target,seat,why,created_at,undo_at,undo_hash,keep_hash) VALUES ('ip','192.0.2.$i','root','x',$((NOW - 7200)),$((NOW + 9999)),'h','h');" >/dev/null
done
check "R2 the 31st block in force is refused" \
  '[[ $(err_of root block ip 203.0.113.121 --why=flood) == *"30 blocks are in force"* ]]'
db "DELETE FROM guard_blocks WHERE status='active';" >/dev/null; : >"$NFTRULES"

# ================================================================ K — key
( G "" on key --seat=root ) >/dev/null 2>&1
BOBOLD=$(fp_of BOBOLD); BOBNEW=$(fp_of BOBNEW)
printf 'ssh-ed25519 SNEAKY a@b\n' >>"$H/claude/.ssh/authorized_keys"
printf 'ssh-ed25519 SUPPORT 5dive-support\n' >>"$H/bob/.ssh/authorized_keys"
printf 'no-pty ssh-ed25519 BOBNEW mallory\n' >>"$H/bob/.ssh/authorized_keys"
BEFORE=$(cat "$H/bob/.ssh/authorized_keys")
check "K1 a key that was there when the step was turned on is not touched (fresh rule)" \
  '[[ $(err_of root block key "$BOBOLD" --why=x) == *"already here"* ]]'
check "K2 a key in a seat's home and a 5dive-marked key are never switched off; an unknown key is not found" \
  '[[ $(err_of root block key "$(fp_of SNEAKY)" --why=x) == *"account 5dive runs on (claude)"* \
     && $(err_of root block key "$(fp_of SUPPORT)" --why=x) == *"belongs to 5dive"* \
     && $(rc_of root block key "$(fp_of NOPE)" --why=x) == "$E_NOT_FOUND" && $(rc_of root block key SHA256:short --why=x) == "$E_VALIDATION" ]]'
printf 'ssh-ed25519 ROOTNEW mallory\n' >>"$H/root/.ssh/authorized_keys"
check "K2b a key on root that was there at turn-on is not touched; one planted on root since is switched off" \
  '[[ $(err_of root block key "$(fp_of ROOTKEY)" --why=x) == *"already here"* \
     && $(out_of root block key "$(fp_of ROOTNEW)" --why=x | jq -r .data.step) == key \
     && "$(cat "$H/root/.ssh/authorized_keys")" == *"#5dive-guard:"*"ssh-ed25519 ROOTNEW mallory"* ]]'
K3=$(out_of root block key "$BOBNEW" --why="added from a new place"); K3ID=$(jq -r .data.id <<<"$K3")
K3F=$(cat "$H/bob/.ssh/authorized_keys")
( G "" undo "$K3ID" ) >/dev/null 2>&1
NL=$'\n'
check "K3 a new key's line is switched off by prefix; undo restores the file byte for byte" \
  '[[ "$K3F" == *"#5dive-guard:$K3ID no-pty ssh-ed25519 BOBNEW mallory"* && "$K3F" == *"${NL}ssh-ed25519 BOBOLD bob@laptop${NL}"* \
     && "$(cat "$H/bob/.ssh/authorized_keys")" == "$BEFORE" ]]' "$K3 / $K3F"

# ---------------------------------------------------------------- K4 — as the account (DIVE-10817)
BF="$H/bob/.ssh/authorized_keys"
check "K4a bob's file is read and rewritten as bob (1002:1002), root's as root (0:0), every read and write through the account" \
  '[[ $(grep -c "^1002:1002 timeout $BF\$" "$ASLOG") -ge 1 && $(grep -c "^1002:1002 tee $BF\$" "$ASLOG") -ge 2 \
     && $(grep -c "^0:0 tee $H/root/.ssh/authorized_keys\$" "$ASLOG") -ge 1 \
     && -z $(grep " $BF\$" "$ASLOG" | grep -v "^1002:1002 ") ]]' "$(cat "$ASLOG")"
check "K4b no root redirect writes or reads a key file: the rewrite and the listing touch it only through _guard_as" \
  '! declare -f _guard_key_rewrite _guard_key_lines | grep -Eq "[<>] *\"?\\\$f"'
printf 'no-pty ssh-ed25519 BOBNL mallory\n\n\n' >>"$BF"; cp "$BF" "$TMP/bf.before"
K4=$(out_of root block key "$(fp_of BOBNL)" --why=x); K4ID=$(jq -r .data.id <<<"$K4")
grep -q "#5dive-guard:$K4ID no-pty ssh-ed25519 BOBNL" "$BF"; K4OFF=$?
( G "" undo "$K4ID" ) >/dev/null 2>&1
check "K4c block + undo keeps the file byte for byte, trailing blank lines included" \
  '(( K4OFF == 0 )) && cmp -s "$BF" "$TMP/bf.before"' "$K4 / $(od -c "$BF" | tail -3)"
printf 'ssh-ed25519 BOBBIG mallory\n' >>"$BF"; cp "$BF" "$TMP/bf.before"
check "K4d an over-cap key file is refused and left untouched; a file no passwd home claims is not rewritten" \
  '[[ $(GUARD_KEY_MAX_BYTES=20; rc_of root block key "$(fp_of BOBBIG)" --why=x) != 0 ]] && cmp -s "$BF" "$TMP/bf.before" \
     && ! _guard_key_owner "$TMP/elsewhere/.ssh/authorized_keys" && [[ $(_guard_key_owner "$BF") == 1002:1002 ]]'

# ================================================================ U2 — user
( G "" on user --seat=root ) >/dev/null 2>&1
printf 'carol:x:1003:1003::%s/carol:/bin/bash\neve:x:1004:1004::%s/eve:/bin/bash\nfrank:x:1005:1005::%s/frank:/bin/bash\n' "$H" "$H" "$H" >>"$PASSWD"
check "U2a system users, agent users, a baseline user, a logged-in user and the caller are never locked" \
  '[[ $(err_of root block user daemon --why=x) == *"system user"* && $(err_of root block user root --why=x) == *"system user"* \
     && $(err_of root block user agent-root --why=x) == *"5dive runs on"* && $(err_of root block user bob --why=x) == *"already here"* \
     && $(err_of root block user carol --why=x) == *"logged in right now"* \
     && $(SUDO_USER=frank err_of "" block user frank --why=x) == *"cannot lock yourself"* \
     && $(rc_of root block user ghost --why=x) == "$E_NOT_FOUND" ]]'
: >"$USERMODLOG"
U2=$(out_of root block user eve --why="made at 3am"); U2ID=$(jq -r .data.id <<<"$U2")
( G "" undo "$U2ID" ) >/dev/null 2>&1
check "U2b a new user is locked (usermod -L, -e 1) and unlocked with the old expiry back" \
  '[[ "$(cat "$USERMODLOG")" == "-L eve${NL}-e 1 eve${NL}-U eve${NL}-e  eve" ]]' "$U2 / $(cat "$USERMODLOG")"

# ================================================================ T — port
( G "" on port --seat=root ) >/dev/null 2>&1
LISTEN_EXTRA='tcp LISTEN 0 5 0.0.0.0:4444 0.0.0.0:* users:(("nc",pid=20,fd=3))
tcp LISTEN 0 5 127.0.0.1:3000 0.0.0.0:* users:(("node",pid=30,fd=3))
tcp LISTEN 0 5 [::]:7777 [::]:* users:(("5dive-relay",pid=40,fd=3))'
check "T1a the sshd port, a baseline port, an agent's and 5dive's listener are never closed; a bad port is refused" \
  '[[ $(err_of root block port 2222 --why=x) == *"log in"* && $(err_of root block port 80/tcp --why=x) == *"already open"* \
     && $(err_of root block port 3000 --why=x) == *"belongs to an agent"* && $(err_of root block port 7777 --why=x) == *"5dive itself"* \
     && $(rc_of root block port 99999 --why=x) == "$E_VALIDATION" ]]'
T1=$(out_of root block port 4444 --why="a listener nobody started")
check "T1b a new port is closed with one nft dport rule" \
  '[[ $(jq -r .data.target <<<"$T1") == 4444/tcp ]] && grep -q "tcp dport 4444 counter drop comment \"5dive-guard:$(jq -r .data.id <<<"$T1")\"" "$NFTRULES"' "$T1"

# ================================================================ L — look
L1=$(out_of root look auth-fails --since=$((NOW - 1000000)))
L2=$(out_of root look keys)
check "L1 look auth-fails counts per address; look keys never prints a key body or a full comment" \
  '[[ $(jq -c "[.data.items[] | [.ip,.fails]]" <<<"$L1") == "[[\"203.0.113.50\",2],[\"203.0.113.51\",1]]" \
     && $(jq -r ".data.items | length" <<<"$L2") -ge 4 && "$L2" != *ssh-ed25519* && "$L2" != *laptop* \
     && $(jq -r "[.data.items[] | select(.account==\"bob\") | .comment] | first" <<<"$L2") == "bo…" ]]' "$L1 / $L2"

# L2-L7 the rotated login log. AL <file> <age in seconds> <message>: one line, new stamp.
AD="$TMP/log"; mkdir -p "$AD"; eval "$(declare -f journalctl | sed '1s/journalctl/_real_journalctl/')"; journalctl() { :; }
AL() { printf '%s box %s\n' "$(date -u -d "@$((NOW - $2))" +%Y-%m-%dT%H:%M:%S.000001+00:00)" "$3" >>"$AD/$1"; }
DAY=86400; ACC() { printf 'sshd[7]: Accepted publickey for %s from 198.51.100.%s port 5555 ssh2' "$1" "$2"; }
AL auth.log.2 $((9*DAY)) "CRON[1]: session opened"; AL auth.log.2 $((8*DAY)) "$(ACC gail 21)"; AL auth.log.2 $((8*DAY)) "sshd[7]: Invalid user x from 203.0.113.61 port 3"
AL auth.log.1 $((6*DAY)) "CRON[1]: session opened"; AL auth.log.1 $((5*DAY)) "sshd-session[7]: $(ACC hank 22 | cut -d' ' -f2-)"; AL auth.log $DAY "CRON[1]: session opened"
gzip "$AD/auth.log.2"; printf 'not a log\n' >"$AD/auth.log.bak"
who_in() { jq -c '[.data.items[].user]' <<<"$1"; }; nc_of() { jq -r '.data.not_checked[]' <<<"$1"; }
L2A=$(out_of root look logins --since=$((NOW - 8*DAY - 60))); L2B=$(out_of root look auth-fails --since=$((NOW - 8*DAY - 60))); L2C=$(out_of root look logins)
check "L2 a login only in auth.log.1 and one only in auth.log.2.gz are both found, oldest first; auth-fails too; nothing is not_checked" \
  '[[ $(who_in "$L2A") == "[\"gail\",\"hank\"]" && $(jq -c ".data.not_checked" <<<"$L2A") == "[]" && $(jq -r .data.items[].ip <<<"$L2B") == 203.0.113.61 \
     && $(jq -c "[.data.items, .data.not_checked]" <<<"$L2C") == "[[],[]]" ]]' "$L2A / $L2B / $L2C"
L3A=$(out_of root look logins --since=$((NOW - 20*DAY))); L3B=$(JSON_MODE=0; out_of root look auth-fails --since=$((NOW - 20*DAY)))
check "L3 a log that starts later than --since is reported as not checked, with its start, in JSON and in text" \
  '[[ $(jq -r .data.log_from <<<"$L3A") == $((NOW - 9*DAY)) && $(nc_of "$L3A") == "logins before $(_guard_when $((NOW - 9*DAY))): the login log starts there"* && "$L3B" == *"NOT CHECKED: logins before "* ]]' "$L3A / $L3B"
journalctl() {   # a journal that only holds the last 5 days, with a line the file has too
  printf '%s.000001 box sshd[7]: Accepted publickey for hank from 198.51.100.22 port 5555 ssh2\n%s.000001 box sshd[7]: Accepted publickey for ivy from 198.51.100.23 port 5555 ssh2\n' "$((NOW - 5*DAY))" "$((NOW - 60))"; }
L4=$(out_of root look logins --since=$((NOW - 8*DAY - 60))); L4B=$(_guard_recent_login_sources)
check "L4 a journal shorter than --since is filled in from the files, no line twice; a block sees those logins too" \
  '[[ $(who_in "$L4") == "[\"gail\",\"hank\",\"ivy\"]" && $(jq -c .data.not_checked <<<"$L4") == "[]" && "$L4B" == *198.51.100.21* && "$L4B" != *"#start"* ]]' "$L4 / $L4B"
journalctl() { :; }
mv "$AD/auth.log.1" "$TMP/ok1"; printf 'junk' >"$AD/auth.log.1.gz"; touch -d "@$((NOW - 2*DAY))" "$AD/auth.log.1.gz"
L5=$(out_of root look logins --since=$((NOW - 8*DAY - 60))); rm "$AD/auth.log.1.gz"; mkdir "$TMP/away"; mv "$AD"/auth.log* "$TMP/away/"; L5B=$(out_of root look logins)
check "L5 a damaged file is a hole: older logins still listed, not checked from there; no log at all is said, not an empty clean list" \
  '[[ $(who_in "$L5") == "[\"gail\"]" && $(jq -r .data.log_from <<<"$L5") == $((NOW - DAY)) && $(nc_of "$L5") == "logins before "* && $(jq -c .data.log_from <<<"$L5B") == null && $(nc_of "$L5B") == "logins: no login log could be read on this server" ]]' "$L5 / $L5B"
OLD() { date -d "@$((NOW - $1))" "+%b %e %H:%M:%S"; }   # NOW is 15 January: 20 days back is last year
printf '%s box CRON[1]: x\n%s box %s\n' "$(OLD $((25*DAY)))" "$(OLD $((20*DAY)))" "$(ACC judy 24)" >"$AD/secure-20270101"; : >"$AD/secure"; touch -d "@$((NOW - 14*DAY))" "$AD/secure-20270101"
L6=$(out_of root look logins --since=$((NOW - 21*DAY)))
check "L6 the old stamp without a year, in a dated file of last year, beside an empty live one" \
  '[[ $(jq -c "[.data.items[] | [.user,.at]]" <<<"$L6") == "[[\"judy\",$((NOW - 20*DAY))]]" && $(jq -c .data.not_checked <<<"$L6") == "[]" ]]' "$L6"
rm "$AD"/secure*; AL auth.log $((2*DAY)) "CRON[1]: x"; L7L=$(AL auth.log 90 "$(ACC kim 25)"; tail -n 1 "$AD/auth.log"); for ((i = 0; i < 500; i++)); do printf '%s\n' "$L7L"; done >>"$AD/auth.log"
L7=$(out_of root look logins)
check "L7 more than 500 logins: the newest 500, and it says so" '[[ $(jq ".data.items | length" <<<"$L7") == 500 && $(nc_of "$L7") == "the full list: only 500 of 501 are shown (the newest)" ]]' "${L7: -300}"
rm -r "$AD"; eval "$(declare -f _real_journalctl | sed '1s/_real_journalctl/journalctl/')"

# ================================================================ Y — system accounts (look users)
Y1=$(out_of root look users)
check "Y1 the first look: the system accounts there are \`before\` with shell and groups; items hold none" \
  '[[ $(jq -c "[.data.before[] | [.name, .uid, .shell, .groups]]" <<<"$Y1") == "[[\"daemon\",1,\"/usr/sbin/nologin\",[]]]" \
     && $(jq -c "[.data.items[].uid | select(. > 0 and . < 1000)]" <<<"$Y1") == "[]" && $(jq "[.data.items[].name] | contains([\"root\", \"bob\"])" <<<"$Y1") == true ]]' "$Y1"
cp "$PASSWD" "$TMP/passwd.keep"
printf 'svc-new:x:988:981::/nonexistent:/bin/bash\nnobody2:x:65534:65534::/:/bin/sh\n' >>"$PASSWD"; NOW=$((NOW + 60)); Y2=$(out_of root look users)
check "Y2 a new account under 1000 (and one on 65534) is a new item, seen now; the old one is not" \
  '[[ $(jq -c "[.data.items[] | select(.uid > 0 and (.uid < 1000 or .uid == 65534)) | [.name, .uid, .shell, .first_seen]]" <<<"$Y2") == "[[\"svc-new\",988,\"/bin/bash\",$NOW],[\"nobody2\",65534,\"/bin/sh\",$NOW]]" \
     && $(jq -c "[.data.before[].name]" <<<"$Y2") == "[\"daemon\"]" ]]' "$Y2"
Y3T=$NOW; NOW=$((NOW + 60)); Y3=$(out_of root look users); Y3S=$(out_of root look users --since="$NOW")
check "Y3 the next look prints the same rows; --since leaves out what was seen before it" \
  '[[ $(jq -cS .data.items <<<"$Y3") == "$(jq -cS .data.items <<<"$Y2")" && $(jq -c "[.data.items, .data.before]" <<<"$Y3S") == "[[],[]]" && $Y3T -lt $NOW ]]' "$Y3S"
sed -i 's|^daemon:.*|daemon:x:1:1::/usr/sbin:/bin/bash|' "$PASSWD"; Y4=$(out_of root look users)
check "Y4 an old system account that gets a login shell is a new item" \
  '[[ $(jq -c "[.data.items[] | select(.name == \"daemon\") | [.shell, .first_seen]]" <<<"$Y4") == "[[\"/bin/bash\",$NOW]]" ]]' "$Y4"
db "DELETE FROM guard_seen WHERE kind LIKE 'sysuser%';"; : >"$PASSWD"; Y5=$(rc_of root look users); cp "$TMP/passwd.keep" "$PASSWD"; Y5B=$(out_of root look users)
check "Y5 an unread passwd is an error, not a clean list, and not the first look" \
  '[[ $Y5 != 0 && $(jq -c "[.data.before[].name]" <<<"$Y5B") == "[\"daemon\"]" ]]' "$Y5 $Y5B"

# ================================================================ J — at jobs and timers (look cron)
AT="$TMP/at"; UN="$TMP/tunits"; RU="$TMP/run-user"; mkdir -p "$AT" "$UN/system" "$UN/user" "$RU/1002/systemd"
python3 -c 'import socket,sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$RU/1002/systemd/private"
_guard_at_dirs() { printf '%s\n' "$AT"; }; _guard_run_user_dir() { printf '%s' "$RU"; }
_guard_cron_lines() { printf '/etc/crontab\taaaaaaaaaaaaaaaa\n'; }
eval "$(declare -f systemctl | sed '1s/systemctl/_log_systemctl/')"; eval "$(declare -f _guard_as | sed '1s/_guard_as/_log_guard_as/')"
_fails() {   # <file>: holds how many more reads fail; one is used up
  local n; n=$(cat "$1" 2>/dev/null) && (( n > 0 )) || return 1
  echo $((n - 1)) >"$1"
}
systemctl() {   # units are files in $UN/<scope>; <unit>.on holds the time it was started
  local d="$UN/${1#--}" u="${*: -1}"
  [[ ! -e "$d/dead" ]] || return 1
  case "$2" in
    list-units) (cd "$d" && for u in *.timer; do [[ ! -f "$u" ]] || printf '%s loaded active waiting x\n' "$u"; done) ;;
    list-unit-files) printf 'tmpl@.timer enabled enabled\n' ;;
    show) ! _fails "$d/$u.show" || return 1
      if [[ "$*" == *LoadState* ]]; then
        if [[ -e "$d/$u" || -e "$d/$u.loaded" ]]; then printf 'LoadState=loaded\nActiveState=active\nFragmentPath=%s\n' "$d/$u"
        else printf 'LoadState=not-found\nActiveState=%s\nFragmentPath=\n' "$([[ -e "$d/$u.gone" ]] && echo inactive || echo active)"; fi
      else printf 'Unit=%s\nActiveEnterTimestampMonotonic=%s\n' "${u%.timer}.service" "$(cat "$d/$u.on" 2>/dev/null || echo 1)"; fi ;;
    cat) ! _fails "$d/$u.cat" || return 1; cat "$d/$u" 2>/dev/null ;;
    *) _log_systemctl "$@" ;;
  esac
}
_guard_as() { if [[ "${*: -1}" == *"_guard_timer_read --user"* ]]; then printf '%s:%s timers\n' "$1" "$2" >>"$ASLOG"; (eval "${*: -1}"); else _log_guard_as "$@"; fi; }
ATJ() {   # <file> <env value> <command>: a job as `at` writes it
  printf '#!/bin/sh\n# atrun uid=1002 gid=1002\numask 2\nAPI_KEY=%s; export API_KEY\ncd /tmp || {\n\t echo x >&2\n\t exit 1\n}\n%s\n' "$2" "$3" >"$AT/$1"; }
TM() { printf '[Timer]\nOnCalendar=%s\n' "$3" >"$UN/$1/$2.timer"; printf '[Service]\nExecStart=%s\n' "$4" >"$UN/$1/$2.service"; }
ATJ a0000101b77400 SECRETONE 'echo hi'; TM system old daily /bin/old; TM user bobold daily /bin/bobold; printf 'x' >"$AT/.SEQ"
row() { jq -c --arg w "$2" '.data.items[] | select(.where == $w)' <<<"$1"; }; n_items() { jq '.data.items | length' <<<"$1"; }
J1=$(out_of root look cron)
check "J1 the first look: what is already there is \`before\`, no new item; a cron row keeps exactly its three keys" \
  '[[ $(jq -c "[.data.items[] | keys]" <<<"$J1") == "[[\"first_seen\",\"line_hash\",\"where\"]]" && $(jq -c "[.data.before[] | [.where,.owner]] | sort" <<<"$J1") == "[[\"at job 1\",\"$(id -un)\"],[\"timer bobold.timer\",\"bob\"],[\"timer old.timer\",\"root\"]]" \
     && $(jq -c .data.not_checked <<<"$J1") == "[]" ]]' "$J1"
ATJ a0000201b77401 SECRETTWO 'echo hi'; TM system new daily /bin/new; TM user bobnew daily /bin/bobnew; NOW=$((NOW + 60)); J2=$(out_of root look cron)
check "J2 a new at job, system timer and account timer are one item each, with owner and run time" \
  '[[ $(n_items "$J2") == 4 && $(row "$J2" "at job 2" | jq -c "[.owner,.runs_at,.first_seen]") == "[\"$(id -un)\",$((16#01b77401 * 60)),$NOW]" \
     && $(row "$J2" "timer new.timer" | jq -r .owner) == root && $(row "$J2" "timer bobnew.timer" | jq -r .owner) == bob ]]' "$J2"
J3T=$(JSON_MODE=0; out_of root look cron)
check "J3 the at hash leaves the environment out; no key, command or unit text is printed" \
  '[[ $(row "$J2" "at job 2" | jq -r .line_hash) == $(jq -r ".data.before[] | select(.where == \"at job 1\") | .line_hash" <<<"$J2") && "$J2$J3T" != *SECRET* && "$J2$J3T" != *"echo hi"* && "$J2$J3T" != */bin/* && "$J3T" == *"THERE BEFORE THE FIRST LOOK: at job 1"* ]]' "$J2 / $J3T"
mv "$AT/a0000201b77401" "$AT/=0000201b77401"; NOW=$((NOW + 60)); J4=$(out_of root look cron); rm "$AT/=0000201b77401"; J4B=$(out_of root look cron); J4C=$(out_of root look cron --since="$NOW")
check "J4 the next look prints the same rows, also while the at job runs; gone, it leaves the list and nothing new appears" \
  '[[ $(jq -c "[.data.items[]] | sort" <<<"$J4") == "$(jq -c "[.data.items[]] | sort" <<<"$J2")" && $(jq -c "[.data.items[]] | sort" <<<"$J4B") == "$(jq -c "[.data.items[] | select(.where != \"at job 2\")] | sort" <<<"$J2")" && $(jq -c "[.data.items, .data.before]" <<<"$J4C") == "[[],[]]" ]]' "$J4 / $J4B / $J4C"
TM system old daily /bin/evil; TM system quick daily /bin/quick; read -r up _ </proc/uptime; printf '%s000000' "${up%.*}" >"$UN/system/quick.timer.on"; J5=$(out_of root look cron)
check "J5 an old timer that starts something else is a new item; one started this second waits for the next look" \
  '[[ $(row "$J5" "timer old.timer" | jq -r .first_seen) == "$NOW" && -z $(row "$J5" "timer quick.timer") && "$J5" != *tmpl@* ]]' "$J5"
touch "$UN/user/dead"; J6=$(out_of root look cron)
check "J6 an account whose systemd gives no answer is not_checked by name, the rest is still listed; it was asked as that account" \
  '[[ $(nc_of "$J6") == "timers of bob: their systemd gave no answer" && -n $(row "$J6" "timer new.timer") ]] && grep -qx "1002:1002 timers" "$ASLOG"' "$J6"
db "DELETE FROM guard_seen WHERE kind LIKE 'job%';"; touch "$UN/system/dead"; J7A=$(out_of root look cron); rm "$UN"/*/dead; J7=$(out_of root look cron)
check "J7 a first look systemd did not answer is not the first look: its timers still land in \`before\`" \
  '[[ $(nc_of "$J7A") == *"systemd timers: systemd gave no answer"* && $(n_items "$J7") == 1 && $(jq "[.data.before[] | select(.where | startswith(\"timer\"))] | length" <<<"$J7") == 4 ]]' "$J7A / $J7"
# DIVE-11645: a read that fails while systemd reloads is not a changed timer.
same() { [[ "$(jq -c '[.data.items, .data.before] | map(sort)' <<<"$1")" == "$(jq -c '[.data.items, .data.before] | map(sort)' <<<"$2")" ]]; }
echo 1 >"$UN/system/quick.timer.on"; NOW=$((NOW + 60)); J8A=$(out_of root look cron)
echo 1 >"$UN/system/old.timer.cat"; echo 1 >"$UN/system/new.service.cat"; echo 1 >"$UN/system/quick.timer.show"; echo 1 >"$UN/user/bobold.timer.cat"; J8=$(out_of root look cron)
check "J8 a timer, its service or its settings that cannot be read once are read again: the usual hashes, no new item" \
  'same "$J8A" "$J8" && [[ $(nc_of "$J8") == "" && $(cat "$UN"/*/*.cat "$UN"/*/*.show | sort -u) == 0 ]]' "$J8A / $J8"
echo 99 >"$UN/system/old.timer.cat"; echo 99 >"$UN/system/new.service.cat"; echo 99 >"$UN/system/quick.timer.show"; echo 99 >"$UN/user/bobold.timer.cat"; J9=$(out_of root look cron); rm "$UN"/*/*.cat "$UN"/*/*.show; J9B=$(out_of root look cron)
check "J9 one that stays unreadable is not_checked by name, never a new item; read again later it is the same row" \
  '[[ $(n_items "$J9") == 1 && $(nc_of "$J9" | sort) == "$(printf "%s\n" "timer bobold.timer of bob: their systemd could not read it" "timer new.timer of root: systemd could not read it" "timer old.timer of root: systemd could not read it" "timer quick.timer of root: systemd could not read it" | sort)" \
     && $(jq -c "[.data.before[] | .where] | sort" <<<"$J9") == "[\"at job 1\",\"timer bobnew.timer\"]" ]] && same "$J8A" "$J9B"' "$J9 / $J9B"
TM system old weekly /bin/evil; rm "$UN/system/new.service"; touch "$UN/system/quick.service.loaded"; rm "$UN/system/quick.service"; J10=$(out_of root look cron); NOFILE=$(sha256sum <<<"no file" | cut -c1-16)
check "J10 a timer whose file changed is still a new item; so is one whose service file is gone, unloaded or still loaded" \
  '[[ $(row "$J10" "timer old.timer" | jq -r .first_seen) == "$NOW" && $(row "$J10" "timer new.timer" | jq -r .starts_hash) == "$NOFILE" && $(row "$J10" "timer quick.timer" | jq -r .starts_hash) == "$NOFILE" && $(nc_of "$J10") == "" ]]' "$J10"
eval "$(declare -f systemctl | sed '1s/systemctl/_j_systemctl/')"
systemctl() { _j_systemctl "$@" || return; [[ "$2" != list-units || "$1" != --system ]] || printf 'ended.timer loaded active waiting x\nhidden.timer loaded active waiting x\n'; }
touch "$UN/system/ended.timer.gone"; J11=$(out_of root look cron)
check "J11 a timer that ended during the look is left out; one that still runs without a file is an item" \
  '[[ -z $(row "$J11" "timer ended.timer") && $(row "$J11" "timer hidden.timer" | jq -r .line_hash) == "$NOFILE" && $(nc_of "$J11") == "" ]]' "$J11"
rm -r "$AT" "$RU"; NOW=1800000000
eval "$(declare -f _log_systemctl | sed '1s/_log_systemctl/systemctl/')"; eval "$(declare -f _log_guard_as | sed '1s/_log_guard_as/_guard_as/')"

# ================================================================ D — the root half
_people_caller_seat() { printf 'root'; }
D1=$(printf 'json\0steps\0' | cmd_guard_delegated 2>/dev/null)
D2=$( (printf 'json\0on\0ip\0--seat=root\0' | cmd_guard_delegated) >/dev/null 2>&1; echo "rc=$?")
check "D1 the root half reads mode + operation from stdin and derives the seat itself" \
  '[[ $(jq -r "[.data.steps[] | select(.on) | .step] | join(\",\")" <<<"$D1") == "ip,key,user,port" && "$D2" == "rc=$E_PERMISSION" ]] \
   && [[ $( (cmd_guard_delegated extra </dev/null) >/dev/null 2>&1; echo $?) == "$E_USAGE" ]]' "$D1 / $D2"
unset -f _people_caller_seat

# ================================================================ A — ask + the tap
( G "" off ip ) >/dev/null 2>&1
: >"$CARDS"; : >"$CARDS_TEXT"
A1=$(out_of root ask ip --why="someone keeps guessing passwords"); RID=$(jq -r .data.request <<<"$A1")
GON=$(jq -r '.inline_keyboard[0][0].callback_data' <"$CARDS")
check "A1 ask sends one card of at most 3 lines with gon:<rid>:<nonce32>; asking again re-cards nothing" \
  '[[ "$GON" =~ ^gon:$RID:[0-9a-f]{32}$ && $(wc -l <"$CARDS") == 1 && $(wc -l <"$CARDS_TEXT") -le 3 ]] \
   && grep -qxF "Root asks: may he block attacking addresses on his own?" "$CARDS_TEXT" \
   && [[ $(out_of root ask ip | jq -r .data.request) == "$RID" && $(wc -l <"$CARDS") == 1 ]]' "$A1 / $(cat "$CARDS_TEXT")"
check "A2 a wrong proof on the tap is refused and the step stays off" \
  '[[ $(rc_of ops on --request="$RID" --proof=00000000000000000000000000000000 --by=telegram:1234567890) == "$E_PERMISSION" \
     && -z "$(db "SELECT seat FROM guard_steps WHERE step=\"ip\";")" ]]'
A3=$(out_of ops on --request="$RID" --proof="${GON##*:}" --by=telegram:1234567890)
check "A3 the owner's tap turns the step on for the ASKING seat, whoever relays the tap" \
  '[[ $(jq -r .data.seat <<<"$A3") == root && $(db "SELECT seat FROM guard_steps WHERE step=\"ip\";") == root \
     && $(db "SELECT status||\" \"||answered_by FROM guard_requests WHERE id=$RID;") == "on telegram:1234567890" ]]' "$A3"

# ================================================================ X — one fix, one yes (DIVE-11019)
# Port 80 was open when the port step was turned on, so `block` refuses it (T1a,
# fresh rule). An owner-approved FIX may reach it; never-touch still holds.
: >"$CARDS"; : >"$CARDS_TEXT"
check "X1 a fix is never offered on what may never be touched (the login port, an agent's or 5dive's listener)" \
  '[[ $(err_of root fix port 2222 --why=x) == *"log in"* && $(err_of root fix port 3000 --why=x) == *"belongs to an agent"* \
     && $(err_of root fix port 7777 --why=x) == *"5dive itself"* && $(rc_of root fix port 80) == "$E_USAGE" && ! -s "$CARDS" ]]'
X2=$(out_of root fix port 80 --why="an admin page on port 80 opens for anyone, found by reading the open ports")
XRID=$(jq -r .data.request <<<"$X2"); GFX=$(jq -r '.inline_keyboard[0][0].callback_data' <"$CARDS")
check "X2 the offer is one card: what was found, the fix, one Apply button gfx:<rid>:<nonce32>; nothing is blocked yet" \
  '[[ "$GFX" =~ ^gfx:$XRID:[0-9a-f]{32}$ && $(wc -l <"$CARDS") == 1 && $(wc -l <"$CARDS_TEXT") -le 3 \
     && $(jq -r ".inline_keyboard[0] | length" <"$CARDS") == 1 ]] \
   && grep -qxF "Root found: an admin page on port 80 opens for anyone, found by reading the open ports." "$CARDS_TEXT" \
   && grep -qxF "The fix: block port 80/tcp. It stays until you tap Undo." "$CARDS_TEXT" \
   && ! grep -q "dport 80 " "$NFTRULES" && [[ $(out_of root fix port 80 --why=again | jq -r .data.request) == "$XRID" && $(wc -l <"$CARDS") == 1 ]]' "$X2 / $(cat "$CARDS_TEXT")"
check "X3 the seat that offered the fix cannot apply it: no proof, a wrong proof, and a Turn-on request id are refused" \
  '[[ $(rc_of root fix --request="$XRID") == "$E_PERMISSION" \
     && $(rc_of root fix --request="$XRID" --proof=00000000000000000000000000000000) == "$E_PERMISSION" \
     && $(rc_of root fix --request="$RID" --proof="${GON##*:}") == "$E_VALIDATION" && ! $(grep -c "dport 80 " "$NFTRULES") -gt 0 ]]'
: >"$CARDS"; : >"$CARDS_TEXT"
X4=$(out_of root fix --request="$XRID" --proof="${GFX##*:}" --by=telegram:1234567890); X4ID=$(jq -r .data.id <<<"$X4")
check "X4 the owner tap applies exactly that block: one nft rule, no 24h lift, an Undo-only card, the request marked applied" \
  '[[ $(jq -r .data.target <<<"$X4") == 80/tcp && $(jq -r .data.undo_at <<<"$X4") == null ]] \
   && grep -q "tcp dport 80 counter drop comment \"5dive-guard:$X4ID\"" "$NFTRULES" \
   && [[ -z "$(db "SELECT undo_at FROM guard_blocks WHERE id=$X4ID;")" \
     && $(db "SELECT status||\" \"||answered_by FROM guard_requests WHERE id=$XRID;") == "applied telegram:1234567890" \
     && $(jq -r ".inline_keyboard[0] | length" <"$CARDS") == 1 && $(jq -r ".inline_keyboard[0][0].callback_data" <"$CARDS") =~ ^gu:$X4ID: \
     && $(db "SELECT act FROM guard_log WHERE block=$X4ID;") == fix ]] \
   && grep -qxF "Fixed with your yes: Root blocked port 80/tcp. It stays until you tap Undo." "$CARDS_TEXT"' "$X4 / $(cat "$CARDS_TEXT")"
NOW=$((NOW + 90000)); ( G "" _sweep ) >/dev/null 2>&1
check "X5 a tap again changes nothing, the sweep does not lift an applied fix, and an offer on it says it is blocked" \
  '[[ $(out_of root fix --request="$XRID" --proof="${GFX##*:}" | jq -r .data.changed) == false \
     && $(db "SELECT status FROM guard_blocks WHERE id=$X4ID;") == active \
     && $(out_of root fix port 80 --why=x | jq -r .data.status) == blocked ]]'
NOW=$((NOW - 90000))

# X6 — a 10801-era store already HAS guard_requests without target: only the
# ALTER adds it, and its old Turn-on row stays one (target NULL).
X6=$(
  TASKS_DIR="$TMP/x6"; TASKS_DB="$TASKS_DIR/tasks.db"; mkdir -p "$TASKS_DIR"
  cp "$STATE_DIR/tasks/tasks.db" "$TASKS_DB"
  sqlite3 "$TASKS_DB" "DROP TABLE guard_requests;
    CREATE TABLE guard_requests (id INTEGER PRIMARY KEY AUTOINCREMENT, seat TEXT NOT NULL, step TEXT NOT NULL, why TEXT,
      nonce_hash TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'pending', created_at INTEGER NOT NULL, answered_at INTEGER, answered_by TEXT);
    INSERT INTO guard_requests (seat, step, nonce_hash, created_at) VALUES ('root','ip','h',1);
    UPDATE task_prefs SET value='10801-1' WHERE key='schema_epoch';"
  tasks_db_init >/dev/null 2>&1
  sqlite3 "$TASKS_DB" "SELECT COALESCE(target,'NULL')||':'||step FROM guard_requests; SELECT name FROM pragma_table_info('guard_requests') WHERE name='ident'; SELECT value FROM task_prefs WHERE key='schema_epoch';" | paste -sd' '
)
check "X6 an existing guard_requests gains target by ALTER; its old Turn-on row keeps target NULL" \
  '[[ "$X6" == "NULL:ip ident $_TASKS_SCHEMA_EPOCH" ]]' "$X6"

# X7 — a store at 11404-1, the epoch main shipped before 11423-1: it has target
# but no ident. Two arms, because deleting the title-fill marker forces a
# migration by itself: only X7, which keeps the marker, tests the epoch.
x7store() { # <dir> <extra sql>  -> "<ident before>><ident after> <title> <epoch>"
  local TASKS_DIR="$TMP/$1" TASKS_DB="$TMP/$1/tasks.db" before; mkdir -p "$TASKS_DIR"
  cp "$STATE_DIR/tasks/tasks.db" "$TASKS_DB"
  sqlite3 "$TASKS_DB" "ALTER TABLE guard_requests DROP COLUMN ident;
    INSERT OR IGNORE INTO task_prefs (key, value) VALUES ('team_titles_filled','x');
    INSERT INTO agents_org (name, role, title) VALUES ('x7lead','Manager coordinator',NULL);
    INSERT INTO team_members (team, agent) VALUES ('x7','x7lead');
    UPDATE task_prefs SET value='11404-1' WHERE key='schema_epoch'; $2"
  x7cols() { sqlite3 "$TASKS_DB" "SELECT COUNT(*) FROM pragma_table_info('guard_requests') WHERE name='ident';"; }
  before=$(x7cols)
  tasks_db_init >/dev/null 2>&1
  printf '%s>%s %s' "$before" "$(x7cols)" "$(sqlite3 "$TASKS_DB" "SELECT COALESCE(title,'NULL') FROM agents_org WHERE name='x7lead'; SELECT value FROM task_prefs WHERE key='schema_epoch';" | paste -sd' ')"
}
X7=$(x7store x7 "")
check "X7 a store at 11404-1 gains ident; its titles were already filled and are left alone" \
  '[[ "$X7" == "0>1 NULL $_TASKS_SCHEMA_EPOCH" ]]' "$X7"
X7B=$(x7store x7b "DELETE FROM task_prefs WHERE key='team_titles_filled';")
check "X7b one that never had the 11404 title fill gets both" \
  '[[ "$X7B" == "0>1 Manager $_TASKS_SCHEMA_EPOCH" ]]' "$X7B"

# X8 — DIVE-11979: a store at 11423-1, the epoch before tg_from.
X8=$(
  TASKS_DIR="$TMP/x8" TASKS_DB="$TMP/x8/tasks.db"; mkdir -p "$TASKS_DIR"; cp "$STATE_DIR/tasks/tasks.db" "$TASKS_DB"
  sqlite3 "$TASKS_DB" "ALTER TABLE guard_requests DROP COLUMN tg_from; DELETE FROM guard_requests;
    INSERT INTO guard_requests (seat, step, nonce_hash, created_at) VALUES ('root','ip','h',1);
    UPDATE task_prefs SET value='11423-1' WHERE key='schema_epoch';"
  tasks_db_init >/dev/null 2>&1
  sqlite3 "$TASKS_DB" "SELECT step||':'||COALESCE(tg_from,'NULL') FROM guard_requests; SELECT value FROM task_prefs WHERE key='schema_epoch';" | paste -sd' '
)
check "X8 a store at 11423-1 gains tg_from; a request already there reads as never sent" '[[ "$X8" == "ip:NULL $_TASKS_SCHEMA_EPOCH" ]]' "$X8"

# ================================================================ H — file (DIVE-11423)
db "DELETE FROM guard_blocks; DELETE FROM guard_requests;" >/dev/null; : >"$NFTRULES"
F="$TMP/files"; mkdir -p "$F/srv/shop" "$F/etc"; chmod 755 "$F" "$F/srv" "$F/srv/shop"
_guard_file_roots() { printf '%s' "$F/srv"; }
mk() { printf 'OPENAI_API_KEY=made-up-value\n' >"$1"; chmod "${2:-644}" "$1"; }
mode() { stat -c %a -- "$1"; }
offer() { : >"$CARDS"; : >"$CARDS_TEXT"; OUT=$(out_of root fix "$1" "$2" --why="${3:-every account can read a key in it}"); ORID=$(jq -r '.data.request // empty' <<<"$OUT"); ON=$(jq -r '.inline_keyboard[0][0].callback_data' <"$CARDS" 2>/dev/null); ON=${ON##*:}; }
tap() { out_of root fix --request="$ORID" --proof="$ON" --by=telegram:1234567890; }
E="$F/srv/shop/.env"; mk "$E"; mk "$F/etc/outside.env"; mkdir "$F/srv/shop/dir.env"
ln -s "$E" "$F/srv/shop/link.env"; ln -s "$F/srv/shop" "$F/srv/linkdir"; ln -s "$F/etc" "$F/srv/out"
mk "$F/srv/shop/two.env"; ln "$F/srv/shop/two.env" "$F/srv/shop/two-b.env"; mk "$F/srv/shop/run.sh" 755
mkfifo -m 644 "$F/srv/shop/pipe.env"
: >"$CARDS"; H1BAD=""
for p in "$F/srv/shop/link.env" "$F/srv/linkdir/.env" "$F/srv/out/outside.env" "$F/srv/../etc/outside.env" "$F/srv/shop/../shop/.env" \
         "$F/srv/shop/dir.env" "$F/srv/shop" "$F/srv" "$F/srv//shop/.env" "$F/srv/shop/.env/" "srv/shop/.env" "$F/etc/outside.env" /etc/passwd /etc/shadow \
         "$F/srv/shop/two.env" "$F/srv/shop/run.sh" "$F/srv/shop/pipe.env" "$F/srv/shop/none.env" "$E$NL" "$E${NL}x" "$E"$'\t' "$E"$'\u202e'; do
  [[ $(rc_of root fix file "$p" --why=x) != 0 ]] || H1BAD+="[$p] "
done
check "H1 hostile paths are refused at offer time: links, .., folders, a pipe, a second name, a program, a system path, control characters; no card, no mode changed" \
  '[[ -z "$H1BAD" && ! -s "$CARDS" && $(mode "$E") == 644 && $(mode "$F/etc/outside.env") == 644 && $(mode "$F/srv/shop/two.env") == 644 ]]' "$H1BAD"
check "H2 file and ssh can never be turned on or used as a block, by a seat or the owner" \
  '[[ $(rc_of "" on file --seat=root) == "$E_PERMISSION" && $(rc_of root ask ssh) == "$E_PERMISSION" \
     && $(rc_of "" block file "$E" --why=x) == "$E_PERMISSION" && $(rc_of root block ssh passwords --why=x) == "$E_PERMISSION" && $(mode "$E") == 644 \
     && $(out_of "" steps | jq -c "[.data.steps[] | select(.fix_only) | .step]") == "[\"file\",\"ssh\"]" ]]'
offer file "$E"; H3=$OUT
check "H3 the offer is one card naming the file and the fix; nothing changes, and the seat cannot apply it" \
  '[[ $(wc -l <"$CARDS") == 1 && $(mode "$E") == 644 && $(rc_of root fix --request="$ORID") == "$E_PERMISSION" && $(mode "$E") == 644 ]] \
   && grep -qxF "The fix: close the file $E to the other accounts on this server. It stays until you tap Undo. If an app stops working, tap it." "$CARDS_TEXT"' "$H3 $(cat "$CARDS_TEXT")"
: >"$CARDS"; : >"$CARDS_TEXT"
H4=$(tap); H4ID=$(jq -r .data.id <<<"$H4"); UNF=$(jq -r '.inline_keyboard[0][0].callback_data' <"$CARDS"); UNF=${UNF##*:}
check "H4 the tap takes the other accounts' rights away and nothing else; the undo is recorded; one Undo card" \
  '[[ $(mode "$E") == 640 && $(cat "$E") == OPENAI_API_KEY=made-up-value && $(jq -r .data.target <<<"$H4") == null \
     && $(db "SELECT undo_data FROM guard_blocks WHERE id=$H4ID;" | jq -r .old) == 420 && $(wc -l <"$CARDS") == 1 ]] \
   && grep -qxF "Fixed with your yes: Root closed the file $E to the other accounts on this server. It stays until you tap Undo." "$CARDS_TEXT"' "$H4 $(mode "$E") $(cat "$CARDS_TEXT")"
check "H5 a second tap changes nothing and sends no second card; an offer on a closed file says closed" \
  '[[ $(tap | jq -r .data.changed) == false && $(wc -l <"$CARDS") == 1 && $(db "SELECT COUNT(*) FROM guard_blocks;") == 1 \
     && $(out_of root fix file "$E" --why=x | jq -r .data.status) == closed ]]'
check "H6 the seat cannot undo its own fix without the tap; the Undo tap restores the old mode" \
  '[[ $(rc_of root undo "$H4ID") == "$E_PERMISSION" && $(mode "$E") == 640 \
     && $(out_of root undo "$H4ID" --proof="$UNF" | jq -r .data.status) == undone && $(mode "$E") == 644 ]]'
offer file "$E"; mv "$E" "$E.was"; mk "$E"
H7RC=$(rc_of root fix --request="$ORID" --proof="$ON"); H7M=$(mode "$E"); R1=$ORID
offer file "$E"; rm "$E"; ln -s "$F/etc/outside.env" "$E"; H7RC2=$(rc_of root fix --request="$ORID" --proof="$ON")
check "H7 a file swapped between offer and tap (another file, a link) is not touched; a new offer can be made" \
  '[[ $H7RC == "$E_CONFLICT" && $H7M == 644 && "$ORID" != "$R1" && $H7RC2 != 0 && $(mode "$F/etc/outside.env") == 644 && $(db "SELECT COUNT(*) FROM guard_blocks WHERE status=\"active\";") == 0 ]]' "$H7RC $H7RC2 $R1 $ORID"
rm "$E"; mk "$E" 664; offer file "$E"; H8=$(tap); H8ID=$(jq -r .data.id <<<"$H8"); H8M=$(mode "$E"); chmod 644 "$E"   # something undoes the fix
offer file "$E"; H8R=$ORID; H8B=$(tap); UN2=$(jq -r '.inline_keyboard[0][0].callback_data' <"$CARDS" | tail -n1)
check "H8 a fix something else undid can be offered and applied again; the old row is closed" \
  '[[ $H8M == 660 && -n "$H8R" && $(mode "$E") == 640 && $(db "SELECT status||\" \"||ended_by FROM guard_blocks WHERE id=$H8ID;") == "undone something else" ]]' "$H8 / $H8B"
H9ID=$(jq -r .data.id <<<"$H8B"); chmod 600 "$E"; H9RC=$(rc_of "" undo "$H9ID")
S9="$F/srv/shop/my shop.env"; mk "$S9"; offer file "$S9"; tap >/dev/null
check "H9 Undo never widens a file changed since; a path with spaces is closed like any other" \
  '[[ $H9RC == "$E_CONFLICT" && $(mode "$E") == 600 && $(mode "$S9") == 640 ]]' "$H9RC $(mode "$E") $(mode "$S9")"

# ================================================================ M — ssh passwords (DIVE-11423)
D="$TMP/sshd.d"; mkdir -p "$D"; MAIN="$TMP/sshd_config"; : >"$MAIN"
printf 'PasswordAuthentication yes\n' >"$D/00-5dive-hardening.conf"
_guard_sshd_dropin_dir() { printf '%s' "$D"; }
_guard_sshd_files() { printf '%s\n' "$MAIN" "$D"/*.conf; }
SSHD_VALID=0; SSHD_EXTRA=""; RELOADS="$TMP/reloads"; : >"$RELOADS"
_guard_sshd_test() { return "$SSHD_VALID"; }
_guard_sshd_reload() { echo r >>"$RELOADS"; }
_guard_sshd_T() {  # the first value in name order wins, as sshd reads it
  local v; v=$(LC_ALL=C; cat "$D"/*.conf | awk '$1 == "PasswordAuthentication" { print $2; exit }')
  printf 'port 22\npermitrootlogin prohibit-password\npubkeyauthentication yes\npasswordauthentication %s\nkbdinteractiveauthentication no\nusepam yes\nauthorizedkeysfile .ssh/authorized_keys .ssh/authorized_keys2\n%s' "$v" "$SSHD_EXTRA"
}
KEYS_OFF=0; eval "$(declare -f _guard_key_lines | sed '1s/_guard_key_lines/_real_key_lines/')"
_guard_key_lines() { (( KEYS_OFF )) || _real_key_lines; }
chmod -R go-w "$H"
N_CONF="$D/$GUARD_SSH_DROPIN"
KEYS_OFF=1; M1=$(err_of root fix ssh passwords --why=x); KEYS_OFF=0
chmod -R g+w "$H"; M1B=$(err_of root fix ssh passwords --why=x); chmod -R go-w "$H"
check "M1 no login key, or only key files sshd ignores: refused, nobody is locked out" '[[ "$M1" == *"No login key works"* && "$M1B" == *"No login key works"* && ! -e "$N_CONF" ]]' "$M1 / $M1B"
eval "$(declare -f journalctl | sed '1s/journalctl/_real_journalctl/')"
journalctl() { printf '%s.000001 box sshd[9]: Accepted password for frank from 198.51.100.10 port 5555 ssh2\n' "$((NOW - 9000))"; }
M2=$(err_of root fix ssh passwords --why=x); eval "$(declare -f _real_journalctl | sed '1s/_real_journalctl/journalctl/')"
printf 'Match User bob\n  PasswordAuthentication yes\n' >"$MAIN"; M2B=$(err_of root fix ssh passwords --why=x); : >"$MAIN"
SSHD_EXTRA=$'authenticationmethods publickey,password\n'; M2C=$(err_of root fix ssh passwords --why=x); SSHD_EXTRA=""
check "M2 refused: someone who logs in with a password and has no key, a Match rule that keeps passwords, a password as second step; any other target" \
  '[[ "$M2" == *"frank logs in with a password"* && "$M2B" == *"A Match rule"* && "$M2C" == *"second step"* && $(rc_of root fix ssh "passwords;id" --why=x) == "$E_VALIDATION" ]]' "$M2 / $M2B / $M2C"
offer ssh passwords "SSH accepts passwords"
check "M3 the offer changes nothing and says what stays" \
  '[[ -n "$ORID" && ! -e "$N_CONF" && ! -s "$RELOADS" ]] && grep -qxF "The fix: turn off logins with a password. Login keys keep working. It stays until you tap Undo." "$CARDS_TEXT"' "$OUT $(cat "$CARDS_TEXT")"
SSHD_VALID=1; M4=$(rc_of root fix --request="$ORID" --proof="$ON"); SSHD_VALID=0
check "M4 settings sshd calls invalid are rolled back" '[[ $M4 != 0 && ! -e "$N_CONF" && $(_guard_sshd_T) == *"passwordauthentication yes"* && $(db "SELECT COUNT(*) FROM guard_blocks WHERE step=\"ssh\" AND status=\"active\";") == 0 ]]' "$M4"
printf 'PasswordAuthentication yes\n' >"$D/00-0-first.conf"; M5=$(rc_of root fix --request="$ORID" --proof="$ON"); rm "$D/00-0-first.conf"
check "M5 a drop-in that still loses to an earlier one is not called fixed" '[[ $M5 != 0 && ! -e "$N_CONF" ]]' "$M5"
: >"$RELOADS"; : >"$CARDS"; M6=$(tap); M6ID=$(jq -r .data.id <<<"$M6"); UNS=$(jq -r '.inline_keyboard[0][0].callback_data' <"$CARDS"); UNS=${UNS##*:}
check "M6 the tap writes a drop-in that wins over 00-5dive-hardening.conf and reloads once" \
  '[[ -f "$N_CONF" && $(mode "$N_CONF") == 644 && $(_guard_sshd_T) == *"passwordauthentication no"* && $(wc -l <"$RELOADS") == 1 \
     && $(out_of root fix ssh passwords --why=x | jq -r .data.status) == closed ]]' "$M6 $(ls "$D")"
check "M7 Undo needs the tap and removes exactly that drop-in" \
  '[[ $(rc_of root undo "$M6ID") == "$E_PERMISSION" && -f "$N_CONF" && $(out_of root undo "$M6ID" --proof="$UNS" | jq -r .data.status) == undone \
     && ! -e "$N_CONF" && -f "$D/00-5dive-hardening.conf" && -z "$(ls -A "$D" | grep "^\.5dive")" ]]'
ln -s "$F/etc/outside.env" "$N_CONF"; offer ssh passwords; M8=$(rc_of root fix --request="$ORID" --proof="$ON")
check "M8 a link planted at the drop-in's name is not written through" '[[ $M8 != 0 && $(cat "$F/etc/outside.env") == OPENAI_API_KEY=made-up-value ]]' "$M8"
rm -f "$N_CONF"; db "UPDATE guard_requests SET status='stale' WHERE status='pending';" >/dev/null
# M9 under the CLI's own `set -euo pipefail` (header.sh) nothing falls out silently.
strict() { ( set -euo pipefail; G "$@" ) 2>/dev/null; }
printf 'ssh-ed25519 LOOSE loose\n' >"$H/frank.keys"; mkdir -p "$H/frank/.ssh"; mv "$H/frank.keys" "$H/frank/.ssh/authorized_keys"; chmod 777 "$H/frank/.ssh"   # a last account whose key does not count
: >"$CARDS"; M9=$(strict root fix ssh passwords --why=x); ORID=$(jq -r .data.request <<<"$M9"); ON=$(jq -r '.inline_keyboard[0][0].callback_data' <"$CARDS"); ON=${ON##*:}
M9B=$(strict root fix --request="$ORID" --proof="$ON"); mk "$S9"; : >"$CARDS"
M9C=$(strict root fix file "$S9" --why=x); ORID=$(jq -r .data.request <<<"$M9C"); ON=$(jq -r '.inline_keyboard[0][0].callback_data' <"$CARDS"); ON=${ON##*:}
M9D=$(strict root fix --request="$ORID" --proof="$ON")
check "M9 strict mode: both steps offer and apply" '[[ $(jq -r .ok <<<"$M9B") == true && -f "$N_CONF" && $(jq -r .ok <<<"$M9D") == true && $(mode "$S9") == 640 ]]' "$M9 / $M9B / $M9C / $M9D"
# M10 the real sshd, on scratch settings: the name wins, the old suggested one does not.
if SSHD_REAL=$(type -P sshd || ls /usr/sbin/sshd 2>/dev/null) && [[ -n "$SSHD_REAL" ]]; then
  V="$TMP/real"; mkdir -p "$V/d"; command ssh-keygen -q -t ed25519 -N '' -f "$V/hk"
  printf 'HostKey %s\nInclude %s/*.conf\n' "$V/hk" "$V/d" >"$V/c"; printf 'PasswordAuthentication yes\n' >"$V/d/00-5dive-hardening.conf"
  real() { "$SSHD_REAL" -T -f "$V/c" 2>&1 | awk '$1 == "passwordauthentication" { print $2 }'; }
  printf 'PasswordAuthentication no\n' >"$V/d/00-no-passwords.conf"; M10A=$(real); rm "$V/d/00-no-passwords.conf"
  printf 'PasswordAuthentication no\n' >"$V/d/$GUARD_SSH_DROPIN"; M10B=$(real)
  if [[ -z "$M10A$M10B" ]]; then echo "skip - M10 this sshd prints no settings here"; else
  check "M10 the real sshd reads the new drop-in first (the old suggested name lost)" '[[ "$M10A" == yes && "$M10B" == no ]]' "$M10A $M10B"; fi
else echo "skip - M10 no sshd here"; fi

# ================================================================ W — the timer (DIVE-11530)
# Each arm starts on a box with no unit files and no step turned on.
UT="$TMP/units/5dive-guard.timer"; US="$TMP/units/5dive-guard.service"
wreset() {
  db "DELETE FROM guard_blocks; DELETE FROM guard_requests; DELETE FROM guard_steps;" >/dev/null
  : >"$NFTRULES"; : >"$CARDS"; : >"$CARDS_TEXT"; : >"$TMP/systemctl.log"; rm -f "$UT" "$US"
}
armed() { [[ -f "$UT" && -f "$US" ]] && grep -q "enable --now 5dive-guard.timer" "$TMP/systemctl.log"; }
dead_systemctl() { printf 'systemctl %s\n' "$*" >>"$TMP/systemctl.log"; return 1; }
wstep() { db "INSERT INTO guard_steps (step, seat, on_at, on_by, baseline) VALUES ('$1','root',$NOW,'t','[]');" >/dev/null; }  # on, as an older box has it: no timer
wrow() { db "INSERT INTO guard_blocks (step,target,seat,why,created_at,undo_at,undo_hash,keep_hash) VALUES ('$1','$2','root','x',$((NOW - 7200)),$3,'h','h'); SELECT last_insert_rowid();"; }

wreset; offer port 25 "mail port open"; W1A=0; armed && W1A=1; W1=$(tap)
check "W1 fix: the owner's tap on a port with no step ever turned on sets the timer up; the offer alone does not" \
  '[[ $W1A == 0 && $(jq -r .data.target <<<"$W1") == 25/tcp && $(jq -r ".data.warning // \"none\"" <<<"$W1") == none ]] && armed \
   && grep -qxF "Fixed with your yes: Root blocked port 25/tcp. It stays until you tap Undo." "$CARDS_TEXT"' "$W1"
: >"$NFTRULES"; W2=$(out_of "" _sweep)   # the restart
check "W2 what that timer runs puts the block back after a restart" '[[ $(jq -c ".data.reapplied | length" <<<"$W2") == 1 ]] && grep -q "tcp dport 25 " "$NFTRULES"' "$W2"
wreset; wstep ip; W3=$(out_of root block ip 203.0.113.60 --why=scan)
check "W3 a 24-hour block sets the timer up" '[[ $(jq -r .data.undo_at <<<"$W3") == $((NOW + 86400)) ]] && armed' "$W3"
NOW=$((NOW + 86401)); W4=$(out_of "" _sweep); NOW=$((NOW - 86401))
check "W4 what that timer runs lifts it after 24 hours" '[[ $(jq -c ".data.undone | length" <<<"$W4") == 1 && ! -s "$NFTRULES" ]]' "$W4"
wreset; W5ID=$(wrow port 587/tcp $((NOW + 9999))); W5=$(out_of "" keep "$W5ID")
check "W5 keep sets the timer up" '[[ $(jq -r .data.changed <<<"$W5") == true ]] && armed' "$W5"
wreset; W6=$(out_of "" on port --seat=root); check "W6 on still sets the timer up" '[[ $(jq -r .data.changed <<<"$W6") == true ]] && armed' "$W6"

# the timer cannot be set up: the block stands and the owner is told
eval "ok_$(declare -f systemctl)"; eval "$(declare -f dead_systemctl | sed '1s/dead_systemctl/systemctl/')"
wreset; offer port 25 "mail port open"; : >"$CARDS_TEXT"; W7=$(strict root fix --request="$ORID" --proof="$ON")
check "W7 fix with no timer (strict mode): blocked, and the card and the answer say it will not survive a restart" \
  '[[ $(jq -r .ok <<<"$W7") == true && $(jq -r .data.warning <<<"$W7") == *"will not survive a restart"* ]] \
   && grep -q "tcp dport 25 " "$NFTRULES" && grep -q "^Careful: this block will not survive a restart of the server, because" "$CARDS_TEXT"' "$W7 / $(cat "$CARDS_TEXT")"
wreset; wstep ip; W8=$(out_of root block ip 203.0.113.61 --why=scan)
check "W8 a 24-hour block with no timer never promises to lift by itself" \
  '[[ $(jq -r .data.warning <<<"$W8") == *"will not lift by itself"* ]] && ! grep -q "It lifts by itself" "$CARDS_TEXT" && grep -q "and will not lift by itself" "$CARDS_TEXT"' "$W8 / $(cat "$CARDS_TEXT")"
W8ID=$(jq -r .data.id <<<"$W8"); : >"$CARDS_TEXT"; W9=$(strict "" keep "$W8ID"); W9T=$(JSON_MODE=0; out_of "" keep "$W8ID")
check "W9 keep with no timer: kept, and the card and the answer say it" \
  '[[ $(jq -r .data.status <<<"$W9") == kept && $(jq -r .data.warning <<<"$W9") == *"will not survive a restart"* && "$W9T" == *"will not survive a restart"* ]] && grep -q "will not survive a restart" "$CARDS_TEXT"' "$W9 / $W9T"
W10RC=$(rc_of "" _timer_heal); W10=$(err_of "" _timer_heal; out_of "" _timer_heal)
check "W10 the update step says so when it cannot set the timer up" '[[ $W10RC != 0 ]]' "$W10"
eval "$(declare -f ok_systemctl | sed '1s/ok_systemctl/systemctl/')"

# the update step
W11F=0; [[ -f "$UT" ]] && W11F=1; systemctl() { printf 'systemctl %s\n' "$*" >>"$TMP/systemctl.log"; [[ "$1" != is-* ]] || [[ -f "$TMP/enabled" ]]; }
: >"$TMP/systemctl.log"; W11=$(out_of "" _timer_heal)
check "W11 unit files left by a failed enable are not taken for a working timer" '[[ $W11F == 1 && $(jq -r .data.changed <<<"$W11") == true ]] && armed' "$W11"
: >"$TMP/enabled"; : >"$TMP/systemctl.log"; W12=$( (set -euo pipefail; G "" _timer_heal) 2>&1; echo "rc=$?")
check "W12 a second run is silent and enables nothing" '[[ "$W12" == rc=0 ]] && ! grep -q "enable --now" "$TMP/systemctl.log"' "$W12"
wreset; W13=$(out_of "" _timer_heal; echo "rc=$?"); W13F=0; [[ -e "$UT" ]] && W13F=1
W13ID=$(wrow port 25/tcp NULL); db "UPDATE guard_blocks SET status='undone' WHERE id=$W13ID;" >/dev/null; wrow file /srv/x.env NULL >/dev/null
W13B=$(out_of "" _timer_heal; echo "rc=$?")
check "W13 no block, an undone one, or a closed file: silent, nothing written" '[[ "$W13" == rc=0 && "$W13B" == rc=0 && $W13F == 0 && ! -e "$UT" ]]' "$W13 / $W13B"
W14BAD=""
for w in "port 25/tcp NULL" "ip 203.0.113.62 NULL" "user mallory $((NOW + 9999))"; do
  wreset; read -r a b c <<<"$w"; wrow "$a" "$b" "$c" >/dev/null; out_of "" _timer_heal >/dev/null; armed || W14BAD+="[$w] "
done
check "W14 an active port or ip block, or any 24-hour one, gets the timer on update" '[[ -z "$W14BAD" ]]' "$W14BAD"
check "W15 install.sh --upgrade runs the step, only on a CLI that has it" \
  'awk "/^if \[\[ \"\\$\{1:-\}\" == \"--upgrade\" \]\]/{u=1} u && /grep -q ._guard_timer_heal/{g=1} g && /guard _timer_heal/{f=1} /^# --- Install \(default\)/{u=0} END{exit !f}" install.sh'

# ================================================================ V — the owner who only uses the app
db "DELETE FROM guard_requests; UPDATE guard_blocks SET status='undone'; DELETE FROM guard_steps;" >/dev/null
NOW=$((NOW + 100000)); LISTEN_EXTRA='tcp LISTEN 0 5 0.0.0.0:4501 0.0.0.0:* users:(("nc",pid=20,fd=3))
tcp LISTEN 0 5 0.0.0.0:4502 0.0.0.0:* users:(("nc",pid=20,fd=3))
tcp LISTEN 0 5 0.0.0.0:4503 0.0.0.0:* users:(("nc",pid=20,fd=3))
tcp LISTEN 0 5 0.0.0.0:25 0.0.0.0:* users:(("MainThread",pid=60,fd=3))
tcp LISTEN 0 5 0.0.0.0:4600 0.0.0.0:* users:(("node",pid=61,fd=3))
tcp LISTEN 0 5 0.0.0.0:4601 0.0.0.0:* users:(("node",pid=62,fd=3))'
_task_agent_channel() { return 1; }   # no Telegram on this box
: >"$CARDS"; JSON_MODE=0
V1=$(out_of root fix port 4501 --why="an open port"); V1A=$(out_of root fix port 4501 --why=again); V1C=$(out_of root ask ip --why=x)
check "V1 nothing reaches the owner: the plain output says NO BUTTON and what to say, first time, asked again, and for Turn on" \
  '[[ "$V1" == *"NO BUTTON reached the owner"*"sudo 5dive guard fix --request="* && "$V1" != *"Asked the owner"* \
     && "$V1A" == *"NO BUTTON"* && "$V1C" == *"NO BUTTON"*"guard on --request="* && ! -s "$CARDS" ]]' "$V1 / $V1A / $V1C"
APP_LINKED=0
V2=$(out_of root fix port 4502 --why="another open port"); V2A=$(out_of root fix port 4502 --why=again)
check "V2 the app reaches the owner: the output says the button is in the app chat, not Telegram" \
  '[[ "$V2" == *"Asked the owner"*"in your chat in the 5dive app."* && "$V2" != *Telegram* && "$V2A" == *"in your chat in the 5dive app."* ]]' "$V2 / $V2A"
CHAT_ONLY=0; V3=$(out_of root fix port 4502 --why=x); CHAT_ONLY=1; ROOT_CH=telegram; V3B=$(out_of root fix port 4502 --why=x); ROOT_CH=dashboard
check "V3 a server the app cannot call, or an agent with no app chat, has no button in the app" '[[ "$V3" == *"NO BUTTON"* && "$V3B" == *"NO BUTTON"* ]]' "$V3 / $V3B"
JSON_MODE=1
# DIVE-11979: the resent button is a real one: its tap applies the fix.
eval "$(declare -f _task_agent_channel | sed '1s/_task_agent_channel/_v_no_channel/')"
out_of root fix ip 198.51.100.178 --why="guessing passwords" >/dev/null; : >"$CARDS"
_task_agent_channel() { TASK_CH_AGENT="$1"; return 0; }
V10=$(out_of root fix ip 198.51.100.178 --why=again); V10M=$(jq -r '.inline_keyboard[0][0].callback_data' "$CARDS"); IFS=: read -r _ V10R V10N <<<"$V10M"
_task_agent_channel() { _v_no_channel "$@"; }
V10B=$(rc_of root fix --request="$V10R" --proof=00000000000000000000000000000000); V10T=$(out_of root fix --request="$V10R" --proof="$V10N" --by=tap)
check "V10 a waiting fix no Telegram got is sent when asked again (carded), and only that button's tap applies it" \
  '[[ $(jq -r .data.carded <<<"$V10") == true && $(jq -r .data.request <<<"$V10") == "$V10R" && "$V10B" == "$E_PERMISSION" && $(jq -r .data.target <<<"$V10T") == 198.51.100.178 ]]' "$V10 / $V10M / $V10B / $V10T"
db "DELETE FROM guard_requests WHERE target='198.51.100.178'; UPDATE guard_blocks SET status='undone' WHERE target='198.51.100.178';" >/dev/null; : >"$CARDS"
check "V4 --json: carded and via" '[[ $(out_of root fix port 4503 --why=x | jq -c "[.data.carded, .data.via]") == "[true,\"app\"]" ]]'
V5=$(out_of "" cards --seat=root); VR=$(jq -r '.data.requests[] | select(.words | test("4501")) | .id' <<<"$V5")
check "V5 cards lists each offer and the Turn on ask with words and why, oldest first, no proof; another seat's list is empty" \
  '[[ $(jq -c "[.data.requests[] | .kind]" <<<"$V5") == "[\"fix\",\"on\",\"fix\",\"fix\"]" && $(jq -r ".data.requests[0] | .why + \"|\" + .words" <<<"$V5") == "an open port|block port 4501/tcp" \
     && ! "$V5" =~ [0-9a-f]{32} && $(out_of "" cards --seat=other | jq -c .data) == "{\"requests\":[],\"blocks\":[]}" ]]' "$V5"
check "V6 the agent running the app's own line is refused, and nothing is blocked" \
  '[[ $(rc_of root fix --request="$VR" --by=app) == "$E_PERMISSION" && $(rc_of - fix --request="$VR" --by=app) == "$E_PERMISSION" ]] && ! grep -q "dport 4501 " "$NFTRULES"'
V7=$(out_of "" fix --request="$VR" --by=app); VB=$(jq -r .data.id <<<"$V7")
for _ in 1 2 3 4 5 6 7 8 9 10; do [[ -s "$TOLD" ]] && break; sleep 0.1; done
V7C=$(out_of "" cards --seat=root)
check "V7 the app's tap applies it; the card moves to in force with Undo; the agent is told once" \
  '[[ $(jq -r ".data.blocks[] | select(.id == $VB) | .words + \"|\" + (.undo_at|tostring)" <<<"$V7C") == "blocked port 4501/tcp|null" \
     && $(jq -r ".data.requests | map(.id) | index($VR)" <<<"$V7C") == null && $(grep -c "^root|The owner tapped Apply on fix #$VR " "$TOLD") == 1 ]] && grep -q "dport 4501 " "$NFTRULES"' "$V7 / $V7C / $(cat "$TOLD")"
check "V7b DIVE-11666: with no Telegram of its own the agent is told how its answer reaches the app chat" \
  'grep -q "comes undone\. Then tell the owner .*5dive agent send owner .*never reaches them\.$" "$TOLD"' "$(cat "$TOLD")"
V7D=$(_task_agent_channel() { return 0; }; _guard_answer_words root); V7E=$(CHAT_ONLY=0 _guard_answer_words root)
check "V7c ...with its own Telegram, or with no app chat to the owner, it is told nothing more" '[[ -z "$V7D$V7E" ]]' "$V7D / $V7E"
check "V8 the app's Undo lifts it" '[[ $(out_of "" undo "$VB" --by=app | jq -r .data.status) == undone ]] && ! grep -q "dport 4501 " "$NFTRULES"'
db "INSERT INTO guard_requests (seat, step, why, target, nonce_hash, created_at) VALUES ('root','port','old offer','25/tcp','x',$NOW);" >/dev/null
check "V9 5dive's own mail port is never offered, though its process says MainThread; an old offer of it is not drawn; an app the owner runs and a look-alike user unit are still closable" \
  '[[ $(err_of root fix port 25 --why=x) == *"5dive itself"* && $(out_of "" cards | jq -c "[.data.requests[] | select(.why == \"old offer\")]") == "[]" \
     && $(rc_of root fix port 4600 --why=x) == 0 && $(rc_of root fix port 4601 --why=x) == 0 ]]'
_task_agent_channel() { return 0; }; APP_LINKED=1

# ================================================================ C — callback size
n32="0123456789abcdef0123456789abcdef"
check "C1 gu:/gk:/gon:/gfx: callback_data fits 64 bytes, also at a 12-digit id" \
  '(( ${#UN} <= 64 && ${#KN} <= 64 && ${#GON} <= 64 && ${#GFX} <= 64 )) && (( $(printf "gfx:%s:%s" 999999999999 "$n32" | wc -c) <= 64 ))'

# ================================================================ Z — no real binary
check "Z1 no real firewall, usermod or systemctl binary was reached" '[[ ! -s "$TRAPLOG" ]]' "$(cat "$TRAPLOG")"

printf '\nguard_unit: %d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
