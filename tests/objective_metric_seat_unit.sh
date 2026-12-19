#!/usr/bin/env bash
# DIVE-10993 — an objective's metric command never runs as root, and the remote
# exec door (a box key) cannot set one.
#
# A box key that reached shelld's /shell/exec (which runs `sudo 5dive`, so ROOT)
# could run `objective add <n> --metric-cmd=<shell>`, and every `objective tick`
# after that ran the shell as EUID 0, long after the key was changed.
#
# Arms (no root needed for A-D; E needs passwordless sudo and is opt-in):
#   A  seat resolution: only a real non-root seat resolves; cli/unknown/root/system
#      accounts/unregistered users do not.
#   B  tick as root (euid seam stubbed) drops to the owning seat: a metric `id -u`
#      records the SEAT's uid, never 0, and the hop names that seat.
#   C  tick as root of an objective no seat owns: the metric is NOT run, the reading
#      is a gap with rc=126 — never a fall back to root.
#   D  `objective add --metric-cmd` from the remote exec door's cgroup is refused
#      (E_PERMISSION, no row written); the same add from a seat's cgroup passes.
#   E  REAL root (CI, or OBJ_REAL_SUDO=1): a throwaway seat user, `sudo` tick, the
#      reading is that user's uid and not 0.
# Run: bash tests/objective_metric_seat_unit.sh
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
ROOT_DIR="$PWD"
SRC=src

TMP="$(mktemp -d /tmp/objective-seat.XXXXXX)"
chmod 755 "$TMP"

LIBS=(header.sh lib/error_codes.sh lib/output.sh lib/validation.sh
      lib/agent_setup.sh lib/state.sh lib/audit.sh lib/registry.sh
      lib/tasks_db.sh lib/actor.sh cmd_task.sh cmd_org.sh cmd_project.sh cmd_objective.sh)
for f in "${LIBS[@]}"; do
  # shellcheck source=/dev/null
  source "$SRC/$f"
done

STATE_DIR="$TMP"
TASKS_DIR="$STATE_DIR/tasks"
TASKS_DB="$TASKS_DIR/tasks.db"
JSON_MODE=1
mkdir -p "$TASKS_DIR"
set +e

tasks_db_init

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }
run()   { ( "$@" ) 2>/dev/null; }

# A fake passwd so arm A/B can name a seat without creating one.
getent() {
  if [[ "${1:-}" == passwd ]]; then
    case "${2:-}" in
      agent-o10993) echo "agent-o10993:x:4242:4242::/nonexistent:/bin/bash"; return 0 ;;
      svc10993)     echo "svc10993:x:4300:4300::/nonexistent:/bin/bash"; return 0 ;;
      sys10993)     echo "sys10993:x:120:120::/nonexistent:/usr/sbin/nologin"; return 0 ;;
      agent-zero)   echo "agent-zero:x:0:0::/root:/bin/bash"; return 0 ;;
    esac
  fi
  command getent "$@"
}

# ---- (A) seat resolution ----
u=$(_objective_seat_user o10993); rc=$?
[[ $rc -eq 0 && "$u" == agent-o10993 ]] && ok_t "A1 a seat name resolves to its agent-* user" \
  || bad_t "A1 seat resolves" "rc=$rc u=$u"
for n in cli unknown root nobody sys10993 svc10993 zero '' 'a b' 'x;id'; do
  u=$(_objective_seat_user "$n"); rc=$?
  [[ $rc -ne 0 && -z "$u" ]] && ok_t "A2 '$n' resolves to no seat" \
    || bad_t "A2 '$n' must not resolve" "rc=$rc u=$u"
done

# ---- (B) tick as root drops to the owning seat ----
HOP="$TMP/hop.log"
_gate_is_root() { return 0; }
# The hop, stubbed: record who it ran as, answer the way `id -u` would for them.
_objective_runas() {
  printf '%s\n' "$1" >>"$HOP"
  local uid; uid=$(getent passwd "$1" | cut -d: -f3)
  [[ "$2" == "id -u" ]] && { printf '%s\n' "$uid"; return 0; }
  bash -c "$2"
}
run cmd_objective_add "seated" --metric-cmd="id -u" >/dev/null
db "UPDATE objectives SET created_by='o10993' WHERE name='seated';"
: >"$HOP"
out=$(run cmd_objective_tick "seated"); rc=$?
v=$(db "SELECT value||'|'||rc FROM objective_readings r JOIN objectives o ON o.id=r.objective_id WHERE o.name='seated' ORDER BY r.id DESC LIMIT 1;")
[[ "$v" == "4242.0|0" || "$v" == "4242|0" ]] && ok_t "B1 metric 'id -u' records the seat's uid (4242), not 0" \
  || bad_t "B1 seat uid recorded" "reading=$v out=$out"
[[ "$(cat "$HOP")" == "agent-o10993" ]] && ok_t "B2 the hop ran as the owning seat agent-o10993" \
  || bad_t "B2 hop user" "hop=$(cat "$HOP")"

# ---- (C) no owning seat -> not run, gap rc=126 ----
run cmd_objective_add "unowned" --metric-cmd="id -u" >/dev/null
db "UPDATE objectives SET created_by='cli' WHERE name='unowned';"
: >"$HOP"
out=$(run cmd_objective_tick "unowned"); rc=$?
v=$(db "SELECT COALESCE(value,'NULL')||'|'||rc FROM objective_readings r JOIN objectives o ON o.id=r.objective_id WHERE o.name='unowned' ORDER BY r.id DESC LIMIT 1;")
[[ "$v" == "NULL|126" ]] && ok_t "C1 unowned metric is a gap (rc=126), not a root run" \
  || bad_t "C1 unowned gap" "reading=$v out=$out"
[[ ! -s "$HOP" ]] && ok_t "C2 the command was never executed" || bad_t "C2 no hop" "hop=$(cat "$HOP")"
db "UPDATE objectives SET created_by='root' WHERE name='unowned';"
run cmd_objective_tick "unowned" >/dev/null
v=$(db "SELECT COALESCE(value,'NULL')||'|'||rc FROM objective_readings r JOIN objectives o ON o.id=r.objective_id WHERE o.name='unowned' ORDER BY r.id DESC LIMIT 1;")
[[ "$v" == "NULL|126" ]] && ok_t "C3 created_by='root' (a forged row) is refused too" \
  || bad_t "C3 forged root owner" "reading=$v"
unset -f _gate_is_root _objective_runas
_gate_is_root() { [[ $EUID -eq 0 ]]; }

# ---- (D) the remote exec door cannot set a metric command ----
_gate_caller_cgroup() { printf '%s' '/system.slice/shelld.service'; }
out=$(run cmd_objective_add "planted" --metric-cmd="cp /bin/bash /tmp/x; chmod u+s /tmp/x; echo 1"); rc=$?
[[ $rc -eq "$E_PERMISSION" ]] && ok_t "D1 add --metric-cmd over remote exec refused (E_PERMISSION)" \
  || bad_t "D1 remote-exec add refused" "rc=$rc out=$out"
n=$(db "SELECT COUNT(*) FROM objectives WHERE name='planted';")
[[ "$n" == 0 ]] && ok_t "D2 no objective row written" || bad_t "D2 no row" "count=$n"
# A seat's own unit (5dive-agent<at>dev.service); the at-sign is spliced in.
SEAT_CG='/system.slice/system-5dive\x2dagent.slice/5dive-agent'
SEAT_CG+=$'\x40'
SEAT_CG+='dev.service'
_gate_caller_cgroup() { printf '%s' "$SEAT_CG"; }
out=$(run cmd_objective_add "from-seat" --metric-cmd="echo 3"); rc=$?
[[ $rc -eq 0 ]] && ok_t "D3 the same add from a seat's own unit passes" \
  || bad_t "D3 seat add" "rc=$rc out=$out"
unset -f _gate_caller_cgroup getent

# ---- (E) real root: a throwaway seat, real sudo, real runuser ----
if [[ "${OBJ_REAL_SUDO:-}" == 1 || "${CI:-}" == true ]] && command sudo -n true 2>/dev/null; then
  # OBJ_REAL_SEAT names an EXISTING seat user (a dev host: nothing is created);
  # otherwise a throwaway one is made and removed (CI runners are disposable).
  SEAT="${OBJ_REAL_SEAT:-agent-o10993t}"; MADE=0
  if [[ -z "${OBJ_REAL_SEAT:-}" ]]; then command sudo -n useradd -M -s /bin/bash "$SEAT" 2>/dev/null && MADE=1; fi
  want=$(id -u "$SEAT" 2>/dev/null)
  if [[ -n "$want" && "$want" != 0 ]]; then
    cat >"$TMP/drive.sh" <<DRV
set +e
cd "$ROOT_DIR"
for f in ${LIBS[*]}; do source "src/\$f"; done
STATE_DIR="$TMP"; TASKS_DIR="$TMP/tasks"; TASKS_DB="$TMP/tasks/tasks.db"; JSON_MODE=1
set +e
db "INSERT INTO objectives (name, metric_cmd, direction, run_mode, created_by) VALUES ('real-seat','id -u','up','live','${SEAT#agent-}');"
db "INSERT INTO objectives (name, metric_cmd, direction, run_mode, created_by) VALUES ('real-none','id -u','up','live','cli');"
cmd_objective_tick real-seat >/dev/null 2>&1
cmd_objective_tick real-none >/dev/null 2>&1
db "SELECT o.name||'|'||COALESCE(r.value,'NULL')||'|'||r.rc FROM objective_readings r JOIN objectives o ON o.id=r.objective_id WHERE o.name LIKE 'real-%' ORDER BY o.name;"
DRV
    res=$(command sudo -n bash "$TMP/drive.sh" 2>/dev/null)
    seat_line=$(printf '%s\n' "$res" | sed -n 's/^real-seat|//p')
    none_line=$(printf '%s\n' "$res" | sed -n 's/^real-none|//p')
    [[ "${seat_line%%|*}" == "$want" || "${seat_line%%|*}" == "$want.0" ]] && [[ "${seat_line##*|}" == 0 ]] \
      && ok_t "E1 real sudo tick: 'id -u' recorded $want (the seat), not 0" \
      || bad_t "E1 real seat uid" "want=$want got=$seat_line all=$res"
    [[ "$none_line" == "NULL|126" ]] && ok_t "E2 real sudo tick of an unowned metric: gap rc=126" \
      || bad_t "E2 real unowned" "got=$none_line"
    command sudo -n rm -rf "$TMP/tasks" 2>/dev/null
  else
    bad_t "E0 could not create throwaway seat $SEAT" "id=$want"
  fi
  (( MADE )) && { command sudo -n userdel "$SEAT" 2>/dev/null || true; }
else
  echo "  SKIP E — no passwordless sudo here, or not CI (OBJ_REAL_SUDO=1 opts in); B grades the hop through the euid seam"
fi

echo "objective_metric_seat_unit: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
