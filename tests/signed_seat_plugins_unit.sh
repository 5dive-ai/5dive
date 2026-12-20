#!/usr/bin/env bash
# DIVE-11031: after a signed update, each seat's 5dive-plugins come from the
# signed file, never from 5dive-plugins main.
#
# Before: the managed nightly installed the release's signed file (DIVE-10961),
# then install.sh ran 5dive-refresh-plugins.sh, which ran `claude plugin
# marketplace update 5dive-plugins` per seat (a GitHub fetch of main) and
# 5dive-stage-fork-plugins.sh (main again, over the forks the signed file had
# just staged). Measured 2026-12-20 with a copy of a real seat: `claude plugin
# update` re-clones a marketplace whose lastUpdated is 2 h old, wiping a local
# commit, and leaves a seconds-old one alone.
#
# Arms:
#   R — the WHOLE shipped refresh script for one temp seat (sudo/id/getent/claude
#       are PATH stubs, as in refresh_plugins_failure_and_settings_unit.sh): on a
#       signed run or a marked box there is no 5dive-plugins marketplace fetch,
#       the seat is still re-pinned, the marketplace is stamped current so the
#       re-pin cannot fetch either, other marketplaces still update, and a stamp
#       that cannot be written skips the 5dive-plugins steps and counts a failure.
#   F — the fork staging script stops before touching its mirror.
#   S — self-update's _su_signed_seat_refresh, extracted verbatim: marker
#       written with the version, refresh run under FIVEDIVE_SIGNED_UPDATE=1,
#       stdout left clean for the JSON. Plus static wiring in cmd_self_update.
#   I — install.sh: no seat refresh of its own on a signed run, and a plain
#       upgrade removes the marker.
#
# Run: bash tests/signed_seat_plugins_unit.sh   (no root, no network)
# REFRESH_PLUGINS_SH / FORK_STAGE_SCRIPT=<path> grade another copy (a pre-fix tree).
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
SUMMARY_PRINTED=0
exec 8>&2
# shellcheck disable=SC2154  # rc is $? captured at trap time
trap 'rc=$?; chmod -R u+w "${WORK:-/nonexistent}" 2>/dev/null; rm -rf "${WORK:-}"; [[ "$SUMMARY_PRINTED" == 1 ]] || printf "ABORTED - signed_seat_plugins_unit exited early (rc=%s) before its summary; every assertion after the last ok above was SKIPPED, not passed\n" "$rc" >&8; echo "HARNESS-RC=$rc"' EXIT
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"; cd "$ROOT" || exit 1
PASS=0; FAIL=0
ok_t(){ PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t(){ FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }
SCRIPT="${REFRESH_PLUGINS_SH:-$ROOT/bin/5dive-refresh-plugins.sh}"
FORK_SCRIPT="${FORK_STAGE_SCRIPT:-$ROOT/bin/5dive-stage-fork-plugins.sh}"
command -v jq >/dev/null 2>&1 || { echo "jq required"; SUMMARY_PRINTED=1; exit 1; }
flat() { tr '\n' '|' <<<"$1"; }

WORK="$(mktemp -d)"
mkdir -p "$WORK/bin"
cat > "$WORK/bin/sudo" <<'STUB'
#!/bin/bash
while [[ "${1:-}" == -* ]]; do case "$1" in -u) shift 2 ;; *) shift ;; esac; done
exec "$@"
STUB
printf '#!/bin/bash\necho 4242\n' > "$WORK/bin/id"
cat > "$WORK/bin/getent" <<'STUB'
#!/bin/bash
u="${2:?}"; echo "$u:x:4242:4242::${SEAT_HOME:?}:/bin/bash"
STUB
# Records every argv, and the seat's 5dive-plugins lastUpdated at that moment.
cat > "$WORK/bin/claude" <<'STUB'
#!/bin/bash
lu=$(jq -r '."5dive-plugins".lastUpdated // "-"' "${SEAT_HOME:?}/.claude/plugins/known_marketplaces.json" 2>/dev/null)
printf '%s\t%s\n' "$*" "$lu" >> "${CLAUDE_LOG:?}"
[[ "$1 $2" == "plugin marketplace" ]] && { echo '✔ Successfully updated marketplace'; exit 0; }
echo '✔ already at the latest version'; exit 0
STUB
printf '#!/bin/bash\nexit 0\n' > "$WORK/bin/fork-stage"
chmod +x "$WORK/bin/"*

OLD='2026-09-23T00:00:00.000Z'
KM='{"5dive-plugins":{"source":{"source":"github","repo":"5dive-ai/5dive-plugins"},"installLocation":"/x","lastUpdated":"'"$OLD"'"},"acme":{"source":{"source":"github","repo":"acme/market"},"installLocation":"/y","lastUpdated":"'"$OLD"'"}}'
ST='{"extraKnownMarketplaces":{"5dive-plugins":{"source":{"source":"github","repo":"5dive-ai/5dive-plugins"}}},"enabledPlugins":{"telegram@5dive-plugins":true,"tool@acme":true}}'
INSTALLED='{"version":2,"plugins":{"telegram@5dive-plugins":[{"version":"0.5.49"}],"tool@acme":[{"version":"1.0.0"}]}}'
seat() {
  chmod -R u+w "$WORK/home" 2>/dev/null; rm -rf "${WORK:?}/home"; mkdir -p "$WORK/home/.claude/plugins"
  printf '%s\n' "$ST" > "$WORK/home/.claude/settings.json"
  printf '%s\n' "$KM" > "$WORK/home/.claude/plugins/known_marketplaces.json"
  printf '%s\n' "$INSTALLED" > "$WORK/home/.claude/plugins/installed_plugins.json"
}
run() { # [VAR=VALUE…] — the whole shipped script for seat s1
  : > "$WORK/claude.log"
  env -u BASH_ENV -u FIVEDIVE_SIGNED_UPDATE PATH="$WORK/bin:$PATH" SEAT_HOME="$WORK/home" CLAUDE_BIN="$WORK/bin/claude" \
      CLAUDE_LOG="$WORK/claude.log" GH_ORG=5dive-ai FORK_STAGE_SH="$WORK/bin/fork-stage" \
      AGENTS_REGISTRY="$WORK/no-registry.json" BOX_PLUGINS_JSON="$WORK/no-box.json" \
      SIGNED_PLUGINS_MARKER="$WORK/no-marker" "$@" bash "$SCRIPT" s1 2>&1
}
log() { cat "$WORK/claude.log"; }
lu() { jq -r ".\"$1\".lastUpdated" "$WORK/home/.claude/plugins/known_marketplaces.json"; }
today="$(date -u +%Y-%m-%d)"

# ================================================================ R — the seat refresh
check_signed() { # <label-prefix> <out>
  local p="$1" out="$2"
  if ! grep -q $'^plugin marketplace update 5dive-plugins\t' <(log); then
    ok_t "$p: no GitHub fetch of 5dive-plugins (no 'marketplace update 5dive-plugins')"
  else bad_t "$p: 5dive-plugins was fetched from GitHub" "log: $(flat "$(log)")"; fi
  if grep -q $'^plugin update telegram@5dive-plugins\t'"$today" <(log); then
    ok_t "$p: the seat is still re-pinned, and the marketplace already reads current when that runs"
  else bad_t "$p: re-pin missing, or ran against a stale marketplace (it would re-clone main)" "log: $(flat "$(log)")"; fi
  if [[ "$(lu 5dive-plugins)" == "$today"T* && "$(lu acme)" == "$OLD" ]]; then
    ok_t "$p: only the 5dive-plugins entry is stamped current"
  else bad_t "$p: stamp wrong" "5dive-plugins=$(lu 5dive-plugins) acme=$(lu acme)"; fi
  if grep -q $'^plugin marketplace update acme\t' <(log); then
    ok_t "$p: other marketplaces still update from their own source"
  else bad_t "$p: acme was not updated" "log: $(flat "$(log)")"; fi
  if grep -qF '[marketplace 5dive-plugins] from the signed update file' <<<"$out" && grep -q '^  refresh_failed_count: 0$' <<<"$out"; then
    ok_t "$p: the log says where the plugins came from, and no failure is counted"
  else bad_t "$p: log line or failure count wrong" "out: $(flat "$out")"; fi
}
seat; out="$(run FIVEDIVE_SIGNED_UPDATE=1)"; check_signed "R1 signed run" "$out"
seat; : > "$WORK/marker"; out="$(run SIGNED_PLUGINS_MARKER="$WORK/marker")"; check_signed "R2 marked box, no env (a later standalone refresh)" "$out"
seat; out="$(run)"
if grep -q $'^plugin marketplace update 5dive-plugins\t' <(log) && [[ "$(lu 5dive-plugins)" == "$OLD" ]]; then
  ok_t "R3 control: an unmarked box fetches 5dive-plugins as before and nothing is stamped"
else bad_t "R3 control: unmarked box behaviour changed" "log: $(flat "$(log)") lu=$(lu 5dive-plugins)"; fi
# A failing mktemp, not chmod: a root CI container ignores file modes.
mkdir -p "$WORK/nomk"; printf '#!/bin/bash\nexit 1\n' > "$WORK/nomk/mktemp"; chmod +x "$WORK/nomk/mktemp"
seat; out="$(run FIVEDIVE_SIGNED_UPDATE=1 PATH="$WORK/nomk:$WORK/bin:$PATH")"
if ! grep -q '@5dive-plugins' <(log) && grep -q $'^plugin update tool@acme\t' <(log) \
   && grep -qF '[marketplace 5dive-plugins] FAILED' <<<"$out" && grep -q '^  refresh_failed_count: 1$' <<<"$out"; then
  ok_t "R4 a stamp that cannot be written skips the 5dive-plugins steps (they would fetch main) and counts the seat failed; acme still runs"
else bad_t "R4 unwritable stamp not handled" "log: $(flat "$(log)") out: $(flat "$out")"; fi

# ================================================================ F — fork staging
fork_run() { env -u FIVEDIVE_SIGNED_UPDATE FORK_REPO_URL="file://$WORK/no-such-repo" FORK_MIRROR="$WORK/mirror.git" \
  FORK_STAGE_ROOT="$WORK/stage" SIGNED_PLUGINS_MARKER="$WORK/no-marker" "$@" bash "$FORK_SCRIPT" 2>&1; }
rm -rf "$WORK/mirror.git"; out="$(fork_run FIVEDIVE_SIGNED_UPDATE=1)"; rc=$?
if (( rc == 0 )) && grep -qF 'fork plugins: from the signed update file' <<<"$out" && [[ ! -e "$WORK/mirror.git" ]] && ! grep -q '^changed:' <<<"$out"; then
  ok_t "F1 signed run: fork staging stops before its mirror, staged copies untouched, nothing reported changed"
else bad_t "F1 fork staging ran on a signed run" "rc=$rc out: $(flat "$out")"; fi
: > "$WORK/marker"; out="$(fork_run SIGNED_PLUGINS_MARKER="$WORK/marker")"
if grep -qF 'fork plugins: from the signed update file' <<<"$out"; then ok_t "F2 marked box: fork staging stops too"
else bad_t "F2 fork staging ran on a marked box" "out: $(flat "$out")"; fi
out="$(fork_run)"
if ! grep -qF 'from the signed update file' <<<"$out"; then ok_t "F3 control: an unmarked box still stages forks from the ref"
else bad_t "F3 control: unmarked box skipped staging" "out: $(flat "$out")"; fi

# ================================================================ S — self-update
SU="$ROOT/src/cmd_selfupdate.sh"
BLOCK="$(sed -n '/^# >>> DIVE-11031 seat plugins follow the signed update file/,/^# <<< DIVE-11031 seat plugins follow the signed update file/p' "$SU")"
if [[ -n "$BLOCK" ]]; then
  warn() { echo "warn: $*" >&2; }; step() { echo "step: $*" >&2; }
  eval "$BLOCK"
  cat > "$WORK/bin/rp" <<'STUB'
#!/bin/bash
printf 'signed=%s marker=%s\n' "${FIVEDIVE_SIGNED_UPDATE:-}" "${SIGNED_PLUGINS_MARKER:-}" > "${RP_OUT:?}"
echo "refresh chatter"
STUB
  chmod +x "$WORK/bin/rp"
  so="$(_OU_VERSION=2.0.0 SIGNED_PLUGINS_MARKER="$WORK/st/m" SU_REFRESH_PLUGINS_SH="$WORK/bin/rp" RP_OUT="$WORK/rp.out" \
        _su_signed_seat_refresh 2>"$WORK/su.err")"; rc=$?
  if (( rc == 0 )) && [[ "$(cat "$WORK/st/m" 2>/dev/null)" == 2.0.0 ]]; then
    ok_t "S1 the box is marked with the signed version"
  else bad_t "S1 marker not written" "rc=$rc m=$(cat "$WORK/st/m" 2>&1)"; fi
  if [[ "$(cat "$WORK/rp.out" 2>/dev/null)" == "signed=1 marker=$WORK/st/m" ]]; then
    ok_t "S2 the seat refresh runs under FIVEDIVE_SIGNED_UPDATE=1 with that marker"
  else bad_t "S2 refresh not run signed" "$(cat "$WORK/rp.out" 2>&1)"; fi
  if [[ -z "$so" ]] && grep -q 'refresh chatter' "$WORK/su.err"; then ok_t "S3 its output goes to stderr; stdout stays clean for --json"
  else bad_t "S3 output leaked to stdout" "stdout: $(flat "$so")"; fi
  rc=0; SIGNED_PLUGINS_MARKER="$WORK/st/m2" SU_REFRESH_PLUGINS_SH="$WORK/none" _su_signed_seat_refresh 2>"$WORK/su.err" || rc=$?
  if (( rc == 0 )) && grep -q 'is missing' "$WORK/su.err"; then ok_t "S4 a missing refresh script is a warning, never a failed update"
  else bad_t "S4 missing refresh script mishandled" "rc=$rc $(cat "$WORK/su.err")"; fi
else
  bad_t "S DIVE-11031 block markers missing in $SU"
fi
body="$(sed -n '/^cmd_self_update() {/,/^}/p' "$SU")"
if grep -qF 'if [[ -n "$stage" && -z "$signed_tag" ]] && ! { declare -F local_only_on' <<<"$body" \
   && grep -qF 'if [[ -n "$signed_tag" ]]; then _su_signed_seat_refresh; fi' <<<"$body" \
   && grep -qF '_ou_refresh_checkout "$stage/plugins"' <<<"$body"; then
  ok_t "S5 static: a signed online run takes the checkout feed, then the re-pin; a --from on an online box does not"
else bad_t "S5 static: signed feed not wired in cmd_self_update"; fi

# ================================================================ I — install.sh
if grep -qF 'if [[ -x "$BIN_DIR/5dive-refresh-plugins.sh" ]] && ! signed_update; then' install.sh; then
  ok_t "I1 install.sh runs no seat refresh of its own on a signed run (self-update runs it after the feed)"
else bad_t "I1 install.sh still refreshes seats before the feed"; fi
blk="$(grep -A2 -F 'if ! offline_update && ! signed_update; then' install.sh)"
if grep -qF 'rm -f "${SIGNED_PLUGINS_MARKER:-/var/lib/5dive/plugins-from-signed-file}"' <<<"$blk"; then
  ok_t "I2 a plain online upgrade removes the marker, so that box follows main again"
else bad_t "I2 plain upgrade leaves the marker" "$blk"; fi

SUMMARY_PRINTED=1
echo "$PASS passed, $FAIL failed"
(( FAIL == 0 ))
