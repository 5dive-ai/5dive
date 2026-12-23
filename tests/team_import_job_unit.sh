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
touch "$TMP/active-\$unit"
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

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[[ "$FAIL" == 0 ]]
