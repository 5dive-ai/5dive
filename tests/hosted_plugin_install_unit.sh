#!/usr/bin/env bash
# DIVE-9324 — `5dive partner hire` left core for hosted@5dive-plugins, so install.sh
# must put that plugin on every box 5dive built in the SAME run that removed the
# built-in, and never on a self-hosted box.
#
# The block is extracted VERBATIM from install.sh (its >>> / <<< markers) and run
# against a stub `5dive` that records its argv:
#   I1  5dive-built (provisioning.env + box token), no `partner` yet -> plugin add hosted@5dive-plugins --yes
#   I2  self-hosted (no provisioning.env)                            -> nothing
#   I3  built but no box token                                       -> nothing
#   I4  hosted already enabled                                       -> no add, no marketplace refresh
#   I4b DIVE-9546: `partner --help` exits 0 (core's usage) but hosted is NOT installed -> still adds
#   I4c hosted installed but disabled by the owner                   -> left alone
#   I5  offline update                                               -> nothing
#   I6  a failed add warns and still returns 0 (never blocks an upgrade)
#   I7  DIVE-9546: stale registry clone without hosted -> refresh, THEN add, and the add succeeds
#   I8  the refresh fails (no registry registered yet) -> the add still runs
#   P1  DIVE-9330: self-hosted, box token, a premium team on the box -> add (team update lives there), no push-notify stage
#   P2  self-hosted with a premium team but no box token             -> nothing
#   S1  DIVE-9327: a plugin carrying lib/push-notify.sh -> staged at $LIB_DIR/push-notify.sh, 0755, same bytes
#   S2  hosted already enabled -> still staged (the add is skipped, the stage is not)
#   S3  an older plugin (no lib/push-notify.sh) -> the copy already on the box stays
#   S4  a plugin file writable by group/other -> refused with a warning, the old copy stays
#   S5  no hosted plugin enabled, and a self-hosted box -> nothing staged
#   S6  core no longer ships hooks/push-notify.sh, and the hook loop no longer fetches it
#   W1  the upgrade branch and the fresh install each call it once
#   W3  DIVE-9546: the fresh install adds the plugin BEFORE its health check grades it
#   D1-D5 DIVE-9546: doctor names a 5dive-built box without hosted; silent on a self-hosted box
#   W2  `partner` is no longer a core verb: no case arm, not in FIVEDIVE_BUILTIN_VERBS,
#       and _moved_verb_repo points it at the plugin
# Run: bash tests/hosted_plugin_install_unit.sh   (no root, no network)
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.." || exit 2
TMP="$(mktemp -d "${TMPDIR:-/tmp}/hosted-plugin-install.XXXXXX")"

pass=0; fail=0
ok_t()  { pass=$((pass+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { fail=$((fail+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }

BLOCK="$TMP/block.sh"
sed -n '/^# >>> DIVE-9324 hosted plugin/,/^# <<< DIVE-9324 hosted plugin/p' install.sh >"$BLOCK"
[[ -s "$BLOCK" ]] && grep -q '^_hosted_plugin_ensure()' "$BLOCK" \
  && ok_t "the block is in install.sh between its markers" \
  || { bad_t "the block is in install.sh between its markers" "extracted nothing"; echo "TESTS pass=$pass fail=$fail"; exit 1; }

mkdir -p "$TMP/bin"
cat >"$TMP/bin/5dive" <<'STUB'
#!/usr/bin/env bash
[[ "$1 ${2:-}" == "plugin _is-ours" ]] && exit 0   # DIVE-12077: has _plugin_key_is_ours, so it is asked
printf '%s\n' "$*" >>"$STUB_DIR/calls"
case "$1 ${2:-}" in
  "partner "*) exit "${STUB_PARTNER_RC:-1}" ;;
  # DIVE-9546: the registry clone is stale (no hosted) until a refresh runs.
  "plugin marketplace") : >"$STUB_DIR/refreshed"; exit "${STUB_REFRESH_RC:-0}" ;;
  "plugin add")
    [[ "${STUB_STALE:-0}" == 1 && ! -e "$STUB_DIR/refreshed" ]] \
      && { echo "error: no plugin 'hosted' in marketplace '5dive-plugins'"; exit 4; }
    [[ "${STUB_ADD_RC:-0}" == 0 ]] || { echo "add failed"; exit "$STUB_ADD_RC"; }; echo "installed" ;;
esac
STUB
chmod +x "$TMP/bin/5dive"
export STUB_DIR="$TMP"

# The hosted plugin as `plugin add` leaves it: enabled/<key> -> its cache dir.
STATE="$TMP/state"; LIBD="$TMP/lib5dive"
mkdir -p "$STATE/plugins/enabled" "$STATE/plugins/cache/hosted/lib"
chmod 755 "$STATE/plugins/cache/hosted" "$STATE/plugins/cache/hosted/lib"
LINK="$STATE/plugins/enabled/hosted@5dive-plugins"
enable_hosted()  { ln -sfn "$STATE/plugins/cache/hosted" "$LINK"; }
disable_hosted() { rm -f "$LINK"; }
PN="$STATE/plugins/cache/hosted/lib/push-notify.sh"
printf '#!/bin/sh\n# plugin copy\n' >"$PN"; chmod 755 "$PN"

# case <prov 0|1> <token 0|1> — run the block once; sets CALLS, OUT, ERR, RC.
case_run() {
  rm -f "$TMP/calls" "$TMP/prov" "$TMP/conn" "$TMP/refreshed"; : >"$TMP/calls"
  [[ "$1" == 1 ]] && : >"$TMP/prov"
  [[ "$2" == 1 ]] && printf 'CONNECTORD_TOKEN=tok-abc\n' >"$TMP/conn" || printf 'CONNECTORD_TOKEN=\n' >"$TMP/conn"
  ( BIN_DIR="$TMP/bin" STATE_DIR="$STATE" LIB_DIR="$LIBD"
    offline_update() { [[ "${FIVEDIVE_OFFLINE_UPDATE:-0}" == 1 ]]; }
    say() { echo "→ $*"; }
    FIVEDIVE_PROVISIONING_ENV="$TMP/prov" FIVEDIVE_CONNECTORD_ENV="$TMP/conn"
    # shellcheck source=/dev/null
    source "$BLOCK"; _hosted_plugin_ensure ) >"$TMP/out" 2>"$TMP/err"; RC=$?
  CALLS=$(cat "$TMP/calls"); OUT=$(cat "$TMP/out"); ERR=$(cat "$TMP/err")
}
added() { grep -qx 'plugin add hosted@5dive-plugins --yes' "$TMP/calls"; }
refreshed() { grep -qx 'plugin marketplace upgrade 5dive-plugins' "$TMP/calls"; }
refresh_then_add() {
  [[ "$(grep -n . "$TMP/calls" | grep -E 'plugin (marketplace upgrade 5dive-plugins|add hosted@5dive-plugins --yes)$' | cut -d: -f2-)" \
     == $'plugin marketplace upgrade 5dive-plugins\nplugin add hosted@5dive-plugins --yes' ]]
}

disable_hosted; case_run 1 1
added && refresh_then_add && [[ $RC -eq 0 && "$OUT" == *"Installing the hosted plugin"* ]] \
  && ok_t "I1 a 5dive-built box without hosted refreshes 5dive-plugins, then: plugin add hosted@5dive-plugins --yes" \
  || bad_t "I1 built box gets the plugin" "rc=$RC calls=$CALLS"
case_run 0 1
[[ -z "$CALLS" && $RC -eq 0 ]] && ok_t "I2 a self-hosted box (no provisioning.env) is never touched" || bad_t "I2 self-hosted untouched" "calls=$CALLS"
case_run 1 0
[[ -z "$CALLS" && $RC -eq 0 ]] && ok_t "I3 a built box with no box token is not touched" || bad_t "I3 no token" "calls=$CALLS"
enable_hosted; STUB_PARTNER_RC=0 case_run 1 1
! added && ! refreshed && [[ $RC -eq 0 ]] && ok_t "I4 hosted already enabled -> no add, no marketplace refresh" || bad_t "I4 already installed" "calls=$CALLS"
disable_hosted; STUB_PARTNER_RC=0 case_run 1 1
added && [[ $RC -eq 0 ]] && ok_t "I4b 'partner --help' exits 0 but hosted is not installed -> still adds" || bad_t "I4b partner rc0, no plugin" "calls=$CALLS"
printf '{"hosted@5dive-plugins":{"plugin":"hosted","marketplace":"5dive-plugins","enabled":false}}\n' >"$STATE/plugins/installed.json"
case_run 1 1
! added && ! refreshed && [[ $RC -eq 0 ]] && ok_t "I4c hosted installed but disabled by the owner -> left alone" || bad_t "I4c disabled" "calls=$CALLS"
rm -f "$STATE/plugins/installed.json"
FIVEDIVE_OFFLINE_UPDATE=1 case_run 1 1
[[ -z "$CALLS" && $RC -eq 0 ]] && ok_t "I5 an offline update is not touched" || bad_t "I5 offline" "calls=$CALLS"
STUB_ADD_RC=1 case_run 1 1
added && [[ $RC -eq 0 && "$ERR" == *"hosted plugin not installed"* ]] \
  && ok_t "I6 a failed add warns and returns 0" || bad_t "I6 failed add" "rc=$RC err=$ERR"
STUB_STALE=1 case_run 1 1
refresh_then_add && [[ $RC -eq 0 && "$OUT" == *installed* && "$ERR" != *"not installed"* ]] \
  && ok_t "I7 a stale registry clone without hosted is refreshed first, and the add succeeds" \
  || bad_t "I7 stale clone" "rc=$RC calls=$CALLS out=$OUT err=$ERR"
STUB_REFRESH_RC=5 case_run 1 1
refresh_then_add && [[ $RC -eq 0 ]] && ok_t "I8 a failed refresh (no registry yet) still runs the add" || bad_t "I8 refresh fails" "rc=$RC calls=$CALLS"

# P1-P2 — DIVE-9330: a premium team's buyer keeps `team update` on any box with a token.
mkdir -p "$STATE/premium-teams"; printf '{"team":"research","version":"1.0.0"}\n' >"$STATE/premium-teams/research.json"
rm -rf "$LIBD"; case_run 0 1
added && [[ $RC -eq 0 && ! -e "$LIBD/push-notify.sh" ]] \
  && ok_t "P1 self-hosted with a box token and a premium team gets the plugin, and no push-notify stage" \
  || bad_t "P1 premium box gets the plugin" "rc=$RC calls=$CALLS $(ls "$LIBD" 2>&1)"
case_run 0 0
[[ -z "$CALLS" && $RC -eq 0 ]] && ok_t "P2 a premium team but no box token -> nothing" || bad_t "P2 no token" "calls=$CALLS"
rm -rf "$STATE/premium-teams"

# S1-S6 — DIVE-9327: push-notify.sh comes from the plugin, at the granted path.
staged_is_plugin() { [[ -x "$LIBD/push-notify.sh" && "$(stat -c %a "$LIBD/push-notify.sh")" == 755 ]] && cmp -s "$PN" "$LIBD/push-notify.sh"; }
enable_hosted; rm -rf "$LIBD"; case_run 1 1
staged_is_plugin && [[ $RC -eq 0 && ! -e "$LIBD/.push-notify.sh.new" ]] \
  && ok_t "S1 the plugin's lib/push-notify.sh is staged at \$LIB_DIR/push-notify.sh, 0755, same bytes" \
  || bad_t "S1 staged" "rc=$RC err=$ERR $(ls -l "$LIBD" 2>&1)"
rm -rf "$LIBD"; STUB_PARTNER_RC=0 case_run 1 1
! added && staged_is_plugin && ok_t "S2 hosted already enabled -> no add, still staged" || bad_t "S2 staged without add" "calls=$CALLS $(ls -l "$LIBD" 2>&1)"
mkdir -p "$LIBD"; printf 'old copy\n' >"$LIBD/push-notify.sh"; mv "$PN" "$TMP/pn.aside"
case_run 1 1
[[ "$(cat "$LIBD/push-notify.sh")" == "old copy" && $RC -eq 0 ]] \
  && ok_t "S3 an older plugin without lib/push-notify.sh leaves the box's copy in place" || bad_t "S3 old plugin" "$(cat "$LIBD/push-notify.sh" 2>&1)"
mv "$TMP/pn.aside" "$PN"; chmod 775 "$PN"
case_run 1 1
[[ "$(cat "$LIBD/push-notify.sh")" == "old copy" && $RC -eq 0 && "$ERR" == *"not staging push-notify.sh"* ]] \
  && ok_t "S4 a group-writable plugin file is refused with a warning; the old copy stays" || bad_t "S4 unsafe file" "rc=$RC err=$ERR"
chmod 755 "$PN"; chmod 777 "$STATE/plugins/cache/hosted/lib"
case_run 1 1
[[ "$(cat "$LIBD/push-notify.sh")" == "old copy" && "$ERR" == *"not staging"* ]] \
  && ok_t "S4b a world-writable plugin lib/ is refused too" || bad_t "S4b unsafe dir" "err=$ERR"
chmod 755 "$STATE/plugins/cache/hosted/lib"
rm -rf "$LIBD"; rm "$STATE/plugins/enabled/hosted@5dive-plugins"; case_run 1 1
[[ ! -e "$LIBD/push-notify.sh" && $RC -eq 0 ]] || { bad_t "S5 no plugin enabled -> nothing staged" "$(ls -l "$LIBD" 2>&1)"; }
ln -s "$STATE/plugins/cache/hosted" "$STATE/plugins/enabled/hosted@5dive-plugins"; case_run 0 1
[[ ! -e "$LIBD/push-notify.sh" && $RC -eq 0 ]] && ok_t "S5 no hosted plugin, or a self-hosted box -> nothing staged" \
  || bad_t "S5 self-hosted -> nothing staged" "$(ls -l "$LIBD" 2>&1)"
loop=$(sed -n '/^  for hook in stop-failure-telegram.sh/,/; do$/p' install.sh)
[[ ! -e hooks/push-notify.sh && -n "$loop" && "$loop" != *push-notify* ]] \
  && ok_t "S6 core ships no hooks/push-notify.sh and the hook loop does not fetch it" || bad_t "S6 core copy gone" "loop=$loop"

# W1 — wiring: one call in the --upgrade branch (after the partner migration), one on a fresh install.
up=$(awk '/^if \[\[ "\$\{1:-\}" == "--upgrade" \]\]; then$/{on=1} on && /^fi$/{exit} on' install.sh | grep -c '^  _hosted_plugin_ensure')
fresh=$(awk '/^if \[\[ "\$\{1:-\}" == "--upgrade" \]\]; then$/{skip=1} skip && /^fi$/{skip=0; next} !skip' install.sh | grep -c '^_hosted_plugin_ensure$')
[[ "$up" == 1 && "$fresh" == 1 ]] && ok_t "W1 called once on --upgrade and once on a fresh install" \
  || bad_t "W1 wiring" "upgrade=$up fresh=$fresh"

# W3 — DIVE-9546: on a fresh install the ensure runs before the health check that grades it.
ens=$(grep -n '^_hosted_plugin_ensure$' install.sh | cut -d: -f1); hc=$(grep -n '^say "Running health check"$' install.sh | cut -d: -f1)
[[ -n "$ens" && -n "$hc" && "$ens" -lt "$hc" ]] && ok_t "W3 the fresh install adds hosted before its health check" \
  || bad_t "W3 ensure before health check" "ensure=$ens health=$hc"

# D1-D5 — DIVE-9546: doctor names a 5dive-built box without the hosted plugin.
doc_row() {  # doc_row <prov 0|1> <token 0|1> — prints the plugins/hosted row, or nothing
  rm -f "$TMP/prov"; [[ "$1" == 1 ]] && : >"$TMP/prov"
  [[ "$2" == 1 ]] && printf 'CONNECTORD_TOKEN=tok-abc\n' >"$TMP/conn" || printf 'CONNECTORD_TOKEN=\n' >"$TMP/conn"
  ( source src/header.sh >/dev/null 2>&1; source src/lib/error_codes.sh; source src/lib/output.sh
    source src/cmd_doctor.sh; set +e; step() { :; }
    DOCTOR_CHECKS='[]'; doctor_check_hosted_plugin "$TMP/prov" "$TMP/conn" "$STATE/plugins"
    jq -c '.[] | select(.category=="plugins" and .name=="hosted")' <<<"$DOCTOR_CHECKS" ) 2>/dev/null
}
disable_hosted; rm -f "$STATE/plugins/installed.json"
row=$(doc_row 1 1)
[[ "$(jq -r .severity <<<"$row")" == error && "$row" == *"plugin add hosted@5dive-plugins"* ]] \
  && ok_t "D1 built box without hosted -> doctor error naming the fix" || bad_t "D1 doctor fires" "row=$row"
printf '{"hosted@5dive-plugins":{"enabled":false}}\n' >"$STATE/plugins/installed.json"
row=$(doc_row 1 1)
[[ "$(jq -r .severity <<<"$row")" == warn && "$row" == *"plugin enable hosted@5dive-plugins"* ]] \
  && ok_t "D2 built box with hosted disabled -> doctor warn naming 'plugin enable'" || bad_t "D2 disabled" "row=$row"
rm -f "$STATE/plugins/installed.json"; enable_hosted
row=$(doc_row 1 1)
[[ "$(jq -r .severity <<<"$row")" == ok ]] && ok_t "D3 built box with hosted enabled -> doctor ok" || bad_t "D3 enabled passes" "row=$row"
disable_hosted
row=$(doc_row 0 1); [[ -z "$row" ]] && ok_t "D4 self-hosted box (no provisioning.env) -> no row" || bad_t "D4 self-hosted" "row=$row"
row=$(doc_row 1 0); [[ -z "$row" ]] && ok_t "D5 built box with no box token -> no row" || bad_t "D5 no token" "row=$row"
w=$(grep -c '^    doctor_check_hosted_plugin$' src/cmd_doctor.sh)
[[ "$w" == 1 ]] && ok_t "D6 doctor's plugins section calls the check" || bad_t "D6 wiring" "calls=$w"

# W2 — `partner` left core, so the plugin's verb claim can resolve.
arm=$(grep -c '^    partner)$' src/main.sh)
inlist=$(grep -m1 'readonly FIVEDIVE_BUILTIN_VERBS=' src/cmd_plugin.sh | grep -cw partner)
repo=$(grep -E "^    partner\) printf 'hosted@5dive-plugins" src/main.sh | wc -l)
[[ "$arm" == 0 && "$inlist" == 0 && "$repo" == 1 && ! -e src/cmd_partner.sh ]] \
  && ok_t "W2 partner is not a core verb and _moved_verb_repo names hosted@5dive-plugins" \
  || bad_t "W2 partner left core" "arm=$arm inlist=$inlist repo=$repo"

echo
echo "TESTS pass=$pass fail=$fail"
[[ $fail -eq 0 ]]
