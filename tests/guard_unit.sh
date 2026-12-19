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
#   D1     the root half reads its operation from stdin.
#   A1-A3  ask + the owner's tap: one card with gon:<rid>:<nonce32>, at most 3
#          lines; a wrong proof is refused; the right one turns the step on FOR
#          THE ASKING SEAT.
#   X1-X5  DIVE-11019 one fix, one yes: never-touch refused at offer time; one
#          card with gfx:<rid>:<nonce32>; the offering seat cannot apply it; the
#          owner's tap applies exactly that block (fresh rule waived, no 24h
#          lift, Undo only); a second tap and the sweep change nothing. X6 the
#          migration adds guard_requests.target to an existing store.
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
         lib/tasks_db.sh lib/actor.sh cmd_task.sh task/routing.sh task/notify.sh \
         cmd_people.sh cmd_agent_create.sh cmd_guard.sh; do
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
_task_agent_channel() { return 0; }
_task_resolve_gate_notifier() { printf 'root'; }
CARDS="$TMP/cards"; CARDS_TEXT="$TMP/cards.text"; : >"$CARDS"; : >"$CARDS_TEXT"
_task_send_owner() { printf '%s\n' "$2" >>"$CARDS"; printf '%s\n' "$4" >>"$CARDS_TEXT"; TASK_SEND_DELIVERED=1; }
_guard_unit_dir() { printf '%s' "$TMP/units"; }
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
  '(( order_ok )) && [[ "$case_steps" == "ip key port url user " \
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
  sqlite3 "$TASKS_DB" "SELECT COALESCE(target,'NULL')||':'||step FROM guard_requests; SELECT value FROM task_prefs WHERE key='schema_epoch';" | paste -sd' '
)
check "X6 an existing guard_requests gains target by ALTER; its old Turn-on row keeps target NULL" \
  '[[ "$X6" == "NULL:ip $_TASKS_SCHEMA_EPOCH" ]]' "$X6"

# ================================================================ C — callback size
n32="0123456789abcdef0123456789abcdef"
check "C1 gu:/gk:/gon:/gfx: callback_data fits 64 bytes, also at a 12-digit id" \
  '(( ${#UN} <= 64 && ${#KN} <= 64 && ${#GON} <= 64 && ${#GFX} <= 64 )) && (( $(printf "gfx:%s:%s" 999999999999 "$n32" | wc -c) <= 64 ))'

# ================================================================ Z — no real binary
check "Z1 no real firewall, usermod or systemctl binary was reached" '[[ ! -s "$TRAPLOG" ]]' "$(cat "$TRAPLOG")"

printf '\nguard_unit: %d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
