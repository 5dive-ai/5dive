#!/usr/bin/env bash
# DIVE-11402 — a team import runs to its end on the server, whoever is watching.
#
# The box's shell service kills a call at 300 s and a three-agent hire takes longer
# on a new server, so the import died before its last part (no first task, no team
# record). `team import` now runs in its own unit. Pinned: a caller killed at its
# limit does not end the import, a second call joins it, output / exit code / stdin
# / line times survive, and no secret reaches the unit's command line. Finishing an
# import that WAS cut is tests/team_import_finish_unit.sh.
#
# systemd-run and systemctl are PATH stubs: the "unit" is a process in its own
# session whose liveness is a marker file.
#
# Run: bash tests/team_import_job_unit.sh   (no root, no network)
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
cd "$(dirname "$0")/.." || exit 1
TMP="$(mktemp -d)"
PASS=0; FAIL=0
ok_t()  { printf 'ok   - %s\n' "$1"; PASS=$((PASS+1)); }
bad_t() { printf 'FAIL - %s\n       %s\n' "$1" "${2:-}"; FAIL=$((FAIL+1)); }
eq_t()  { if [[ "$2" == "$3" ]]; then ok_t "$1"; else bad_t "$1" "expected [$2], got [$3]"; fi; }
has_t() { if [[ "$3" == *"$2"* ]]; then ok_t "$1"; else bad_t "$1" "no [$2] in: ${3:0:400}"; fi; }
export STATE_DIR="$TMP/state"; mkdir -p "$STATE_DIR" "$TMP/stubs"
for f in src/header.sh src/lib/error_codes.sh src/lib/output.sh src/lib/validation.sh src/lib/state.sh src/cmd_compose.sh; do
  # shellcheck source=/dev/null
  source "$f"
done
set +e
# shellcheck disable=SC2154
trap 'rc=$?; [[ -n "${KEEP_TMP:-}" ]] || rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT

export PATH="$TMP/stubs:$PATH"
cat >"$TMP/stubs/systemctl" <<STUB
#!/usr/bin/env bash
[[ "\$1" == is-active ]] && { for u in "\$@"; do :; done; [[ -f "$TMP/active-\$u" ]]; exit; }
exit 0
STUB
# The "unit": its own session, held by a marker file, out of the caller's reach.
cat >"$TMP/stubs/systemd-run" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$@" >>"$TMP/sdrun-argv"; echo call >>"$TMP/sdrun-calls"
[[ -e "$TMP/refuse" ]] && exit 1
unit=""; while [[ "\$1" != -- ]]; do [[ "\$1" == --unit=* ]] && unit="\${1#--unit=}"; shift; done; shift
touch "$TMP/active-\$unit"; printf '/system.slice/%s.service' "\$unit" >"$TMP/cgroup"
setsid bash -c 'm="\$1"; shift; "\$@"; rm -f "\$m"' _ "$TMP/active-\$unit" "\$@" >/dev/null 2>&1 </dev/null &
exit 0
STUB
chmod +x "$TMP/stubs/"*
# Plays the import: says it started, takes SLOW seconds, then does its last part.
cat >"$TMP/slow-import" <<SH
#!/usr/bin/env bash
echo "\$*" >>"$TMP/runs"; echo "first member ready" >&2
cat >"$TMP/got-stdin"; sleep "\${SLOW:-1}"
echo "last part" >&2; echo "\${SECRET_ENV:-none}" >"$TMP/last-part"
echo '{"ok":true,"data":{"n":1}}'; exit "\${EXIT:-0}"
SH
fresh_job() { rm -rf "$TMP/jobs" "$TMP/runs" "$TMP/last-part" "$TMP"/sdrun-* "$TMP"/active-* "$TMP/got-stdin"; : >"$TMP/runs"; }
job() { ( export FIVEDIVE_TEAM_IMPORT_DIR="$TMP/jobs"; _compose_self() { printf '%s' "$TMP/slow-import"; }; JSON_MODE=1; _team_import_job "$@" ); }
wait_for() { local _; for _ in $(seq 100); do [[ -e "$1" ]] && return 0; sleep 0.1; done; return 1; }

started() { local _; for _ in $(seq 100); do [[ -s "$TMP/runs" ]] && return 0; sleep 0.1; done; return 1; }

fresh_job
SLOW=2 job hotel >/dev/null 2>&1 & p1=$!
started; kill -KILL "$p1"; wait "$p1" 2>/dev/null
eq_t 'A1 the caller is killed at its limit, before the import ended' '137|no' "$?|$([[ -e "$TMP/last-part" ]] && echo yes || echo no)"
wait_for "$TMP/last-part" && ok_t 'A2 ACCEPTANCE: the import still reached its last part' || bad_t 'A2 the import outlasts its caller' "$(cat "$TMP/runs")"
sleep 0.5

fresh_job
SLOW=2 job hotel >"$TMP/o1" 2>"$TMP/e1" & p1=$!
started; job hotel >"$TMP/o2" 2>"$TMP/e2"; r2=$?; wait "$p1"; r1=$?
eq_t 'A3 a second call while it runs joins it: one import' 1 "$(grep -c . "$TMP/runs")"
eq_t 'A4 both callers get its answer and exit code' '0|0|{"ok":true,"data":{"n":1}}|{"ok":true,"data":{"n":1}}' "$r1|$r2|$(cat "$TMP/o1")|$(cat "$TMP/o2")"
has_t 'A5 and its progress' $'first member ready\nlast part' "$(cat "$TMP/e1")"
_log="$(cat "$STATE_DIR/team-import/hotel.log")"
[[ "$_log" =~ [0-9]{4}-[0-9-]+T[0-9:]+[+-][0-9]+\ first\ member\ ready ]] && ok_t 'A6 the log has the time of every line' || bad_t 'A6 timed log' "$_log"
eq_t 'A7 the log is root-only' 600 "$(stat -c %a "$STATE_DIR/team-import/hotel.log")"

fresh_job
printf 'tok-123' | SECRET_ENV=env-456 SLOW=0 job hotel --telegram-token=- >/dev/null 2>&1
eq_t 'A8 stdin and the environment reach the import' 'tok-123|env-456' "$(cat "$TMP/got-stdin")|$(cat "$TMP/last-part")"
grep -qE 'tok-123|env-456' "$TMP/sdrun-argv" && bad_t 'A9 no secret on the unit command line' "$(cat "$TMP/sdrun-argv")" || ok_t 'A9 no secret on the unit command line'
eq_t 'A10 nor left on disk' '' "$(grep -rlE 'tok-123|env-456' "$TMP/jobs" "$STATE_DIR/team-import")"
fresh_job; EXIT=3 SLOW=0 job hotel >/dev/null 2>&1; eq_t 'A11 a failed import fails for the caller too' 3 "$?"
fresh_job; touch "$TMP/refuse"
( _r=0; cmd_team() { echo "here $*"; return 4; }; job hotel ) >"$TMP/o1" 2>&1; eq_t 'A12 no unit to be had: it runs in place' '4|here import hotel' "$?|$(cat "$TMP/o1")"
rm -f "$TMP/refuse"
( FIVEDIVE_TEAM_IMPORT_DETACH=1; _team_import_wants_job import x ) && ! ( FIVEDIVE_TEAM_IMPORT_DETACH=1; FIVEDIVE_TEAM_IMPORT_JOB=1; _team_import_wants_job import x ) \
  && ! ( FIVEDIVE_TEAM_IMPORT_DETACH=1; _team_import_wants_job import --help ) \
  && ok_t 'A13 the job does not hand itself on, and --help stays a question' || bad_t 'A13 wants_job' ''

echo '== who asked, inside the unit (DIVE-11457) =='
# A team import that names no account takes the box's demo AI for the owner and never
# for an agent. In its own unit every caller looked like an agent, so a team hired in
# the app came up with no AI. The caller's cgroup is $TMP/cgroup; the systemd-run stub
# puts the unit's own there, as systemd does.
fn() { awk -v n="$2" '$0 ~ "^"n"\\(\\) \\{" { on = 1 } on { print } on && $0 == "}" { exit }' "$1"; }
{ fn src/lib/tasks_db.sh _gate_cgroup_human_capable; fn src/cmd_agent_create.sh _create_caller_is_agent
  fn src/cmd_pack.sh _import_demo_ai_default; grep -m1 '^IMPORT_DEMO_AI_ACCOUNT=' src/cmd_pack.sh
  printf '_gate_is_root() { return 0; }\n_gate_caller_cgroup() { cat %q; }\n' "$TMP/cgroup"
} >"$TMP/rule.sh"
mkdir -p "$TMP/profiles/demo-ai"
cat >"$TMP/who-import" <<SH
#!/usr/bin/env bash
. "$TMP/rule.sh"; lazy_need() { :; }; AUTH_PROFILES_DIR="$TMP/profiles"
auth_creds_present() { [[ "\$1|\${2:-}" == 'claude|demo-ai' ]]; }
_import_demo_ai_default claude && ai=demo-ai || ai=refused
_create_caller_is_agent && who=agent || who=owner
echo "\$who \$ai"
SH
# asks <caller cgroup> <team> [env...] -> what the import, in its unit, decided
asks() {
  local cg="$1" team="$2"; shift 2
  fresh_job; printf '%s' "$cg" >"$TMP/cgroup"
  ( export FIVEDIVE_TEAM_IMPORT_DIR="$TMP/jobs" SUDO_UID=1000 "$@"; . "$TMP/rule.sh"
    _compose_self() { printf '%s' "$TMP/who-import"; }; _team_import_job "$team" ) 2>/dev/null
}
SEAT='/system.slice/system-5dive\x2dagent.slice/5dive-agent@'olivia.service
eq_t 'B1 hired in the app (shelld): the demo AI' 'owner demo-ai' "$(asks /system.slice/shelld.service hotel)"
eq_t 'B2 it did run in a unit' 1 "$(grep -c . "$TMP/sdrun-calls")"
eq_t 'B3 from a login session: the demo AI' 'owner demo-ai' "$(asks /user.slice/user-1000.slice/session-3.scope hotel)"
eq_t 'B4 from an agent: refused' 'agent refused' "$(asks "$SEAT" hotel)"
eq_t 'B5 it ran in a unit too' 1 "$(grep -c . "$TMP/sdrun-calls")"
eq_t "B6 an agent's cron job: refused" 'agent refused' "$(asks /system.slice/cron.service hotel)"
eq_t "B7 a team named like the owner's unit does not make an agent the owner" 'agent refused|agent refused' \
  "$(asks "$SEAT" 5dive-owner-team-import-hotel)|$(asks "$SEAT" owner-team-import-hotel)"
eq_t 'B8 nor does an environment variable' 'agent refused' \
  "$(asks "$SEAT" hotel unit=5dive-owner-team-import-hotel running=5dive-owner-team-import-hotel owner=1)"
cg_who() { printf '%s' "$1" >"$TMP/cgroup"; ( . "$TMP/rule.sh"; SUDO_UID=1000 _create_caller_is_agent ) && echo agent || echo owner; }
eq_t 'B9 only that unit, whole, in the system slice' 'owner|agent|agent|agent' \
  "$(cg_who /system.slice/5dive-owner-team-import-hotel.service)|$(cg_who /system.slice/5dive-team-import-hotel.service)|$(cg_who /user.slice/user-1.slice/user@1.service/app.slice/5dive-owner-team-import-hotel.service)|$(cg_who /system.slice/5dive-owner-team-import-hotel.service/x.service)"
( . "$TMP/rule.sh"; printf /system.slice/5dive-owner-team-import-hotel.service >"$TMP/cgroup"; _gate_cgroup_human_capable ) \
  && bad_t "B10 the import's unit is no proof for the owner's gates" '' || ok_t "B10 the import's unit is no proof for the owner's gates"
# The app asks again while the first run is on: the second caller joins it whoever it is.
fresh_job; printf /system.slice/shelld.service >"$TMP/cgroup"
( . "$TMP/rule.sh"; export SUDO_UID=1000; SLOW=2 job hotel ) >"$TMP/o1" 2>/dev/null & p1=$!
started; printf '%s' "$SEAT" >"$TMP/cgroup"
( . "$TMP/rule.sh"; export SUDO_UID=1000; job hotel ) >"$TMP/o2" 2>/dev/null; wait "$p1"
eq_t 'B11 an agent asking for a team the owner is setting up joins that run' '1|same' \
  "$(grep -c . "$TMP/runs")|$(cmp -s "$TMP/o1" "$TMP/o2" && echo same)"

echo '== the result names a member with no AI sign-in (DIVE-11457) =='
no_ai() { (
  registry_read() { echo '{"agents":{"ok":{"type":"claude","authProfile":"demo-ai"},"empty":{"type":"claude","authProfile":"empty"},"late":{"type":"codex","authProfile":"x"},"own":{"type":"claude"}}}'; }
  _agent_startup_credential_health() { [[ "$1" == late ]] && echo 'degraded|no codex sign-in' || echo 'unknown|'; }
  auth_creds_present() { [[ "$2" == demo-ai ]]; }
  _compose_no_ai "$@" | paste -sd' '
) }
eq_t 'C1 the empty account and the launcher verdict, not the working seat' 'empty late' "$(no_ai ok empty late own)"
eq_t 'C2 a team that all signed in, or made nobody: none' '|' "$(no_ai ok own)|$(no_ai)"

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[[ "$FAIL" == 0 ]]
