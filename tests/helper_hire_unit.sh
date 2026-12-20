#!/usr/bin/env bash
# DIVE-9897: a pack seat hires its own helper (src/cmd_pack_helpers.sh).
#
#   G  the grant: one exact line in render_standard_sudoers, still cli-scoped
#      (bash and python classifiers)
#   M  the manifest's helpers list, normalized (third-party bytes)
#   H  helper hire: only a pack the caller's OWN pack lists, at the caller's tier
#      or narrower, reporting to the caller; refusals for everything else
#   K  after the hire, agent _skill_give caller -> helper passes the teammate rule
#   C  caps: per seat, and the account's plan (409 / partner 403 / no answer)
#   D  helper model: only a helper this seat hired, aliases resolved
#   N  negative controls: the verb source is copied, one check is cut with sed,
#      and the arm that proves it must go RED on the mutant
#
# COVERAGE LIMIT: no unix users, no real import. cmd_import is a stub that
# records its argv and registers the agent the way the real one does (registry
# entry + env file); cmd_config records its argv. The marketplace and the plan
# check are seams. The org chart and the teammate rule run for real against a
# scratch tasks db.
#
# Run: bash tests/helper_hire_unit.sh   (no root, no network)
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
cd "$(dirname "$0")/.."
SRC=src
TMP=$(mktemp -d /tmp/helper-hire.XXXXXX); TMP=$(readlink -f "$TMP")
trap 'rc=$?; rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT
export STATE_DIR="$TMP/state"
mkdir -p "$STATE_DIR/tasks" "$STATE_DIR/agents.d" "$STATE_DIR/teams"
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh lib/agent_setup.sh lib/models.sh \
  lib/state.sh lib/audit.sh lib/registry.sh lib/agent_env.sh lib/tasks_db.sh lib/actor.sh \
  cmd_agent_create.sh cmd_org.sh cmd_agent_rights.sh lib/box_token.sh cmd_pack_helpers.sh; do
  # shellcheck source=/dev/null
  source "$SRC/$f"
done
set +e +u
REGISTRY="$STATE_DIR/agents.json"; ENV_DIR="$STATE_DIR/agents.d"
TASKS_DIR="$STATE_DIR/tasks"; TASKS_DB="$TASKS_DIR/tasks.db"
IN_REGISTRY_LOCK=1; JSON_MODE=0
P=0; F=0
pass(){ P=$((P+1)); printf 'ok   %s\n' "$1"; }
nope(){ F=$((F+1)); printf 'FAIL %s\n' "$1" >&2; }
check(){ local name="$1"; shift; if "$@"; then pass "$name"; else nope "$name"; fi; }

# ── G: the grant ───────────────────────────────────────────────────────────────
SUD=$(render_standard_sudoers agent-felix 0 0)
[[ $(grep -cxF 'agent-felix ALL=(root) NOPASSWD: /usr/local/bin/5dive helpers _do *' <<<"$SUD") == 1 ]] \
  && pass 'G1 helpers _do line rendered once, exact' || nope 'G1 helpers _do line rendered once, exact'
[[ "$(classify_sudo_grant <<<"$SUD")" == 'cli-scoped|root|0' ]] \
  && pass 'G2 rendered grant still classifies cli-scoped, extra=0' || nope "G2 classifies cli-scoped (got $(classify_sudo_grant <<<"$SUD"))"
[[ "$(printf 'agent-x ALL=(root) NOPASSWD: /usr/local/bin/5dive helpers *\n' | classify_sudo_grant)" == 'custom|root|0' ]] \
  && pass 'G3 a wider helper line is NOT recognised as scoped' || nope 'G3 a wider helper line is not scoped'
PYC=$(awk '/^def classify_sudo\(/{p=1} p&&/^sudo_sources = \[\]/{exit} p' "$SRC/cmd_agent.sh")
if [[ -n "$PYC" ]] && command -v python3 >/dev/null; then
  got=$(SUDTXT="$SUD" python3 -c "import os, re
$PYC
r = classify_sudo(os.environ['SUDTXT'], True)
print(r['grant'], r['impliedIsolation'], r['extraEntries'])")
  [[ "$got" == 'cli-scoped standard False' ]] && pass 'G4 python classifier: standard, no extra entries' \
    || nope "G4 python classifier (got $got)"
else
  nope 'G4 python classifier extractable'
fi

# ── M: manifest normalization ──────────────────────────────────────────────────
cat >"$TMP/m.json" <<'JSON'
{"helpers":["ada",{"pack":"theo","model":"sonnet"},{"pack":"../x"},{"pack":"Bad"},{"pack":"ok2","model":"a b;rm"},42,"ada"]}
JSON
got=$(_helper_manifest_helpers "$TMP/m.json")
[[ "$got" == '[{"pack":"ada","model":""},{"pack":"ok2","model":""},{"pack":"theo","model":"sonnet"}]' ]] \
  && pass 'M1 strings and objects kept, bad slugs/models/types dropped, deduped' || nope "M1 normalization (got $got)"
[[ "$(printf '{}' >"$TMP/e.json"; _helper_manifest_helpers "$TMP/e.json")" == '[]' && "$(printf 'not json' | _helper_normalize)" == '[]' ]] \
  && pass 'M2 no helpers / garbage -> []' || nope 'M2 no helpers / garbage -> []'

# ── the fake box ───────────────────────────────────────────────────────────────
# felix: standard, from the marketplace pack felix (lists ada on sonnet, theo).
# boss: admin, pack lists ada.  sandy: sandboxed, pack lists ada.  nomeas: no tier.
# carol: standard, came from a FILE pack that recorded helpers [ada] at import.
seed() {
  cat >"$REGISTRY" <<'JSON'
{"agents":{
 "felix":{"type":"claude","isolation":"standard","pack":{"source":"marketplace","slug":"felix","helpers":[]}},
 "boss":{"type":"claude","isolation":"admin","pack":{"source":"marketplace","slug":"bosspack"}},
 "sandy":{"type":"claude","isolation":"sandboxed","pack":{"source":"marketplace","slug":"felix"}},
 "nomeas":{"type":"claude","pack":{"source":"marketplace","slug":"felix"}},
 "carol":{"type":"claude","isolation":"standard","pack":{"source":"file","slug":"carolpack","helpers":[{"pack":"ada","model":""}]}},
 "sysadmin":{"type":"claude","isolation":"admin","system":true}
}}
JSON
  rm -f "$ENV_DIR"/*.env
  for n in felix carol; do printf 'AGENT_ISOLATION=standard\n' >"$ENV_DIR/$n.env"; done
  printf 'AGENT_ISOLATION=admin\n' >"$ENV_DIR/boss.env"
  printf 'AGENT_ISOLATION=sandboxed\n' >"$ENV_DIR/sandy.env"
  db "DELETE FROM agents_org; DELETE FROM team_members;" >/dev/null 2>&1
}
tasks_db_init >/dev/null 2>&1
seed

ROOT=1
_gate_is_root() { (( ROOT )); }
actor_uid_to_name() {
  case "$1" in 2001) echo agent-felix ;; 2002) echo agent-boss ;; 2003) echo agent-sandy ;; 2004) echo agent-nomeas ;;
    2005) echo agent-carol ;; 2006) echo agent-ada ;; *) echo "user$1" ;; esac
}
audit_log() { printf '%s\n' "$*" >>"$TMP/audit"; }
registry_write() { cat >"$REGISTRY.tmp" && mv "$REGISTRY.tmp" "$REGISTRY"; }
require_root() { (( ROOT )) || fail "$E_PERMISSION" "must run as root"; }
_rights_seat_user() { true; }
MARKET_UP=1
_helper_market_manifest() {
  (( MARKET_UP )) || return 1
  case "$1" in
    felix)    printf '{"helpers":[{"pack":"ada","model":"sonnet"},"theo","quill","pip"]}' ;;
    bosspack) printf '{"helpers":["ada"]}' ;;
    *) return 1 ;;
  esac
}
CAP_CODE="200"; CAP_BODY='{"ok":true}'
_helper_cap_call() { printf '%s\n' "$1" >>"$TMP/cap"; HELPER_CAP_CODE="$CAP_CODE"; HELPER_CAP_BODY="$CAP_BODY"; }
IMPORT_FAIL=0
cmd_import() {
  printf '%s\n' "$*" >>"$TMP/import"
  (( IMPORT_FAIL )) && fail "$E_GENERIC" "import broke"
  local slug="$1" as="" iso="admin" a; shift
  for a in "$@"; do case "$a" in --as=*) as="${a#--as=}" ;; --isolation=*) iso="${a#--isolation=}" ;; esac; done
  registry_read | jq --arg n "$as" --arg i "$iso" --arg s "$slug" \
    '.agents[$n] = {type:"claude", isolation:$i, pack:{source:"marketplace", slug:$s}}' | registry_write
  printf 'AGENT_ISOLATION=%s\n' "$iso" >"$ENV_DIR/$as.env"
}
cmd_config() { printf '%s\n' "$*" >>"$TMP/config"; }
reset() { : >"$TMP/import"; : >"$TMP/audit"; : >"$TMP/cap"; : >"$TMP/config"; }
# Hermetic: the ambient SUDO_UID (sudo, the computed grade, task verify) never
# leaks in. A bare helper() call IS root; as_seat() sets the seat's uid itself.
helper() { reset; ( unset SUDO_UID; [[ -n "${_SEAT_UID:-}" ]] && export SUDO_UID="$_SEAT_UID"; cmd_pack_helpers_do "$@" ) >"$TMP/out" 2>"$TMP/err"; RC=$?; }
as_seat() { local uid="$1"; shift; _SEAT_UID="$uid" helper "$@"; }
no_import() { [[ ! -s "$TMP/import" ]]; }
reg() { jq -r "$1" "$REGISTRY"; }

# ── H: helper hire ─────────────────────────────────────────────────────────────
arm_H1() { seed; as_seat 2001 hire ada; [[ $RC == 0 ]] \
  && [[ "$(cat "$TMP/import")" == 'ada --as=ada --isolation=standard --model=sonnet' ]] \
  && [[ "$(reg '.agents.ada.helperOf')" == felix && "$(reg '.agents.ada.helperPack')" == ada ]] \
  && [[ "$(db "SELECT reports_to FROM agents_org WHERE name='ada';")" == felix ]] \
  && grep -q '^helpers hire ok 0 -- by=felix pack=ada as=ada isolation=standard model=sonnet$' "$TMP/audit"; }
check 'H1 standard felix hires ada: standard tier, the pack-declared sonnet, helperOf + org row, audited' arm_H1
arm_H2() { seed; as_seat 2001 hire theo --as=theo2 --model=haiku; [[ $RC == 0 ]] \
  && [[ "$(cat "$TMP/import")" == 'theo --as=theo2 --isolation=standard --model=haiku' ]] \
  && [[ "$(reg '.agents.theo2.helperOf')" == felix ]]; }
check 'H2 --as names the helper and --model overrides the declared one' arm_H2
arm_H3() { seed; as_seat 2001 hire olivia; [[ $RC == "$E_PERMISSION" ]] && no_import \
  && grep -q "does not list 'olivia'" "$TMP/err" && grep -q 'it lists: ada, pip, quill, theo' "$TMP/err" \
  && grep -q '^helpers hire refused' "$TMP/audit"; }
check 'H3 a pack NOT in the caller'"'"'s helper list: refused with the list, nothing imported, audited' arm_H3
arm_H4() { seed; as_seat 2001 hire olivia --helpers=olivia; [[ $RC != 0 ]] && no_import; }
check 'H4 argv cannot add to the list (unknown flag refused)' arm_H4
arm_H5() { seed; MARKET_UP=0; as_seat 2001 hire ada; local r=$RC; MARKET_UP=1; [[ $r == "$E_PERMISSION" ]] && no_import; }
check 'H5 marketplace unreachable: the recorded list (empty for felix) decides, so refused' arm_H5
arm_H6() { seed; as_seat 2005 hire ada; [[ $RC == 0 && "$(cat "$TMP/import")" == 'ada --as=ada --isolation=standard' ]]; }
check 'H6 a file-imported seat hires from the list root recorded at its import' arm_H6
arm_H7() { seed; as_seat 2002 hire ada; [[ $RC == 0 && "$(cat "$TMP/import")" == 'ada --as=ada' ]]; }
check 'H7 admin caller: no --isolation (import never goes past admin)' arm_H7
arm_H8() { seed; as_seat 2003 hire ada; [[ $RC == 0 && "$(cat "$TMP/import")" == 'ada --as=ada --isolation=sandboxed --model=sonnet' ]]; }
check 'H8 sandboxed caller: the helper is sandboxed too' arm_H8
arm_H9() { seed; as_seat 2004 hire ada; [[ $RC == "$E_PERMISSION" ]] && no_import && grep -q 'not measured' "$TMP/err"; }
check 'H9 caller with no measured tier: refused (fail closed)' arm_H9
arm_H10() { seed; as_seat 2001 hire ada >/dev/null; as_seat 2006 hire theo; [[ $RC == "$E_PERMISSION" ]] && no_import \
  && grep -q 'a helper does not hire helpers' "$TMP/err"; }
check 'H10 a helper cannot hire helpers' arm_H10
arm_H11() { seed; as_seat 2001 hire ada --as=felix; [[ $RC == "$E_CONFLICT" ]] && no_import && grep -q "already an agent named 'felix'" "$TMP/err"; }
check 'H11 a taken name: refused' arm_H11
arm_H12() { seed; as_seat 2001 hire ada --by=boss; [[ $RC == "$E_USAGE" ]] && no_import; }
check 'H12 a seat cannot name another hirer with --by' arm_H12
arm_H13() { seed; helper hire ada; local a=$RC; helper hire ada --by=felix; [[ $a == "$E_USAGE" && $RC == 0 ]] \
  && [[ "$(reg '.agents.ada.helperOf')" == felix ]]; }
check 'H13 root must name the hirer; with --by=felix it hires for felix' arm_H13
arm_H17() { seed; as_seat 1019 hire ada --by=felix; [[ $RC == "$E_AUTH_REQUIRED" ]] && no_import \
  && grep -q 'not an agent seat' "$TMP/err" && grep -q 'root shell' "$TMP/err"; }
check 'H17 sudo from a human login (a non-seat uid) is refused and points at a root shell' arm_H17
arm_H14() { seed; IMPORT_FAIL=1; as_seat 2001 hire ada; local r=$RC; IMPORT_FAIL=0
  [[ $r != 0 && "$(reg '.agents.ada // empty')" == "" ]] && ! grep -q 'helpers hire ok' "$TMP/audit" \
  && grep -q 'setting up .ada. from pack .ada. failed' "$TMP/err"; }
check 'H14 a failed import: non-zero, no helper record, no ok audit' arm_H14
arm_H15() { seed; ROOT=0; helper hire ada --by=felix; local r=$RC; ROOT=1; [[ $r == "$E_PERMISSION" ]] && no_import; }
check 'H15 the root half refuses a non-root caller' arm_H15
arm_H16() { seed; as_seat 2001 hire 'ada;id'; local a=$RC; as_seat 2001 hire ada --as=Ada; [[ $a == "$E_VALIDATION" && $RC == "$E_VALIDATION" ]] && no_import; }
check 'H16 bad pack / name shapes refused before anything runs' arm_H16

# ── K: the skill give that failed on chill-gorge now passes the teammate rule ──
arm_K1() { seed; as_seat 2001 hire ada >/dev/null 2>&1; [[ $RC == 0 ]] \
  && ( _rights_scope_target "agent _skill_give" felix ada ) >/dev/null 2>&1; }
check 'K1 after the hire, agent _skill_give felix -> ada passes every scope check' arm_K1
arm_K2() { seed; as_seat 2001 hire ada >/dev/null 2>&1; [[ $RC == 0 ]] \
  && ! ( _rights_scope_target "agent _skill_give" carol ada ) >/dev/null 2>&1; }
check "K2 the hire makes ada felix's teammate only: carol still cannot give her a skill" arm_K2

# ── C: caps ────────────────────────────────────────────────────────────────────
arm_C1() { seed; local n
  for n in ada theo quill; do as_seat 2001 hire "$n" >/dev/null || return 1; done
  as_seat 2001 hire pip; [[ $RC == "$E_CONFLICT" ]] && no_import && grep -q 'already have 3 helpers' "$TMP/err"; }
check 'C1 a seat holds at most 3 helpers; the 4th is refused in a plain line' arm_C1
arm_C2() { seed; CAP_CODE=409; CAP_BODY='{"error":"plan_agent_cap","maxAgents":10,"agents":10}'
  as_seat 2001 hire ada; local r=$RC; CAP_CODE=200
  [[ $r == "$E_CONFLICT" ]] && no_import && grep -q 'the plan includes 10 agents and the team has 10' "$TMP/err" \
  && [[ "$(cat "$TMP/cap")" == 5 ]]; }
check 'C2 plan full (409): refused in a plain line, nothing imported; team counted without system seats' arm_C2
arm_C3() { seed; CAP_CODE=403; CAP_BODY='{"error":"partner_box"}'; as_seat 2001 hire ada; local r=$RC; CAP_CODE=200
  [[ $r == "$E_PERMISSION" ]] && no_import && grep -q '5dive partner hire ada' "$TMP/err"; }
check 'C3 partner box (403): refused, pointing at partner hire' arm_C3
arm_C4() { seed; CAP_CODE=""; CAP_BODY=""; as_seat 2001 hire ada; local r=$RC; CAP_CODE=200; [[ $r == 0 ]]; }
check 'C4 no answer from 5dive: the hire goes ahead (fails open, as the API does)' arm_C4

# ── D: helper model ────────────────────────────────────────────────────────────
arm_D1() { seed; as_seat 2001 hire ada >/dev/null; as_seat 2001 model ada sonnet
  [[ $RC == 0 && "$(cat "$TMP/config")" == 'ada set model=claude-sonnet-5-5' ]] \
  && grep -q '^helpers model ok 0 -- by=felix target=ada model=claude-sonnet-5-5$' "$TMP/audit"; }
check 'D1 felix switches his helper ada to sonnet (alias resolved to the full id), audited' arm_D1
arm_D2() { seed; as_seat 2001 model carol haiku; [[ $RC == "$E_PERMISSION" && ! -s "$TMP/config" ]]; }
check 'D2 helper model on a seat that is not my helper: refused' arm_D2
arm_D3() { seed; as_seat 2002 hire ada >/dev/null; as_seat 2001 model ada haiku; [[ $RC == "$E_PERMISSION" && ! -s "$TMP/config" ]]; }
check "D3 helper model on another seat's helper: refused" arm_D3
arm_D4() { seed; as_seat 2001 hire ada >/dev/null; as_seat 2001 model ada 'x;rm -rf'; [[ $RC == "$E_VALIDATION" && ! -s "$TMP/config" ]]; }
check 'D4 a malformed model refused before config' arm_D4

# ── L: list ────────────────────────────────────────────────────────────────────
arm_L1() { seed; as_seat 2001 hire ada >/dev/null; as_seat 2001 list
  [[ $RC == 0 ]] && grep -q '^Your pack lists: ada (sonnet), pip, quill, theo$' "$TMP/out" && grep -q '^You hired: ada$' "$TMP/out"; }
check 'L1 list shows the declared helpers and the hired ones' arm_L1

# ── W: wiring ──────────────────────────────────────────────────────────────────
grep -qx '  src/cmd_pack_helpers.sh' build.sh && pass 'W1 build.sh bundles cmd_pack_helpers.sh' || nope 'W1 build.sh bundles cmd_pack_helpers.sh'
grep -q 'cmd_pack_helpers_do "\$@"' "$SRC/main.sh" && grep -q 'cmd_pack_helpers "\$@"' "$SRC/main.sh" \
  && pass 'W2 main dispatches helpers and helpers _do' || nope 'W2 main dispatches helpers and helpers _do'
grep -q 'exec sudo -n /usr/local/bin/5dive helpers _do "\$@"' "$SRC/cmd_pack_helpers.sh" \
  && pass 'W3 the public form crosses exactly the granted line' || nope 'W3 public form crosses the granted line'
grep -q '_helper_manifest_helpers "\$stage/manifest.json"' "$SRC/cmd_pack.sh" \
  && pass 'W4 import records the pack helpers in the registry' || nope 'W4 import records the pack helpers'

# ── N: negative controls, on a mutated COPY of the verb source ─────────────────
mutant() {  # mutant <label> <sed-expr> <arm> — the arm must go RED on the mutant
  local label="$1" expr="$2" arm="$3" m="$TMP/mutant.sh"
  sed "$expr" "$SRC/cmd_pack_helpers.sh" >"$m"
  if cmp -s "$m" "$SRC/cmd_pack_helpers.sh"; then nope "N $label: the mutation did not apply"; return; fi
  local out
  out=$( ( source "$m"
       _helper_market_manifest() { (( MARKET_UP )) || return 1
         case "$1" in felix) printf '{"helpers":[{"pack":"ada","model":"sonnet"},"theo","quill","pip"]}' ;;
           bosspack) printf '{"helpers":["ada"]}' ;; *) return 1 ;; esac; }
       _helper_cap_call() { printf '%s\n' "$1" >>"$TMP/cap"; HELPER_CAP_CODE="$CAP_CODE"; HELPER_CAP_BODY="$CAP_BODY"; }
       arm_H7 && echo control-green
       "$arm" && echo arm-green ) 2>/dev/null | grep -E '^(control|arm)-green$' | paste -sd, )
  case "$out" in
    control-green) pass "N $label: $arm goes RED on the mutant (control arm_H7 stays green on it)" ;;
    *arm-green*)   nope "N $label: $arm stayed GREEN on the mutant (it proves nothing)" ;;
    *)             nope "N $label: the mutant is broken (control arm_H7 red), so the red proves nothing" ;;
  esac
}
mutant 'declared-list check removed'   's/^  if \[\[ -z "\$entry" \]\]; then$/  if false; then/' arm_H3
mutant 'tier narrowing removed'        "s/^    2) printf 'standard' ;;$/    2) printf '' ;;/" arm_H1
mutant 'helper-of check removed (model)' 's/^  \[\[ -n "\$of" && "\$of" == "\$by" \]\] \\$/  true \\/' arm_D3
mutant 'helpers-cannot-hire removed'   's/^  \[\[ -z "\$(jq -r --arg n "\$by" .\.agents\[\$n\]\.helperOf \/\/ empty. <<<"\$reg")" \]\] \\$/  true \\/' arm_H10
mutant 'per-seat cap removed'          's/^  (( mine < HELPER_MAX_PER_SEAT )) \\$/  true \\/' arm_C1
mutant 'plan check removed'            's/^  _helper_plan_check "\$by" "\$pack"$/  :/' arm_C2

printf '\n%d passed, %d failed\n' "$P" "$F"
(( F == 0 ))
