#!/usr/bin/env bash
# DIVE-12024: `bun install`, which a plugin install or update runs, writes its
# packages at mode 666 whatever the umask or the folder's default ACL. Another
# seat could change code that this seat loads at its next start. Every path that
# installs plugin code outside a start must leave it closed.
#   R1  a refresh whose install leaves a 666 file and a 777 one ends 644 / 755
#   R2  the same when the plugin step failed
#   R3  it is closed before the restart is scheduled
#   R4  a link is not followed: its target outside the plugins dir keeps its mode
#   R5  code that could not be closed is said, and the seat counts as failed
#   P1  `5dive plugin install` on a running seat (SEAT_PLUGIN_REGISTER)
#   P2  the channel install at setup, on a failed exit too, exit code kept
#   F1  the fork stager, whose bun install has the same modes
#   D*  the same from a folder the seat cannot enter, as root's cron starts in /root:
#       GNU find runs no -exec there (DIVE-12069)
#   M*  each arm goes red with its line removed
# The real scripts run; sudo, id, getent, claude, bun and systemd-run are stubs.
# Run: bash tests/plugin_code_closed_after_install_unit.sh   (no root, no network)
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
cd "$(dirname "$0")/.." || exit 1
W=$(mktemp -d); SUMMARY_PRINTED=0
exec 8>&2  # the marker keeps the real stderr when a caller redirects ours
# shellcheck disable=SC2154  # rc is $? captured at trap time
trap 'rc=$?; rm -rf "$W"; [[ "$SUMMARY_PRINTED" == 1 ]] || echo "ABORTED before the summary (rc=$rc)" >&8; echo "HARNESS-RC=$rc"' EXIT
PASS=0; FAIL=0
t() { if [[ "$2" == "$3" ]]; then PASS=$((PASS+1)); echo "ok   - $1"; else FAIL=$((FAIL+1)); printf 'FAIL - %s\n   expected: %s\n   got:      %s\n' "$1" "$2" "$3"; fi; }

mkdir -p "$W/bin"
cat > "$W/bin/sudo" <<'S'
#!/bin/bash
while [[ "${1:-}" == -* ]]; do case "$1" in -u) shift 2 ;; *) shift ;; esac; done
exec "$@"
S
printf '#!/bin/bash\necho 4242\n' > "$W/bin/id"
printf '#!/bin/bash\necho "$2:x:4242:4242::$SEAT_HOME:/bin/bash"\n' > "$W/bin/getent"
# What bun does: the mode is set outright, no umask applies.
cat > "$W/bin/claude" <<'S'
#!/bin/bash
[[ "$2" == install || "$2" == update ]] || exit 0
d="$SEAT_HOME/.claude/plugins/cache/m/p/2/node_modules"; mkdir -p "$d"
echo x > "$d/a.js"; echo x > "$d/bin.js"; chmod 666 "$d/a.js"; chmod 777 "$d/bin.js"
f="$SEAT_HOME/.claude/plugins/installed_plugins.json"
[[ ! -f "$f" ]] || sed -i 's/"version":"1"/"version":"2"/' "$f"
exit "${PL_RC:-0}"
S
cat > "$W/bin/bun" <<'S'
#!/bin/bash
mkdir -p node_modules; echo x > node_modules/a.js; chmod 666 node_modules/a.js
S
cat > "$W/bin/systemd-run" <<'S'
#!/bin/bash
stat -c %a "$SEAT_HOME/.claude/plugins/cache/m/p/2/node_modules/a.js" > "$SEAT_HOME/at-restart"
S
printf '#!/bin/bash\nexit 0\n' > "$W/bin/fork-stage"
chmod +x "$W/bin/"*
export SEAT_HOME="$W/home" CLAUDE_BIN="$W/bin/claude"
NM="$SEAT_HOME/.claude/plugins/cache/m/p/2/node_modules"
seat() {
  rm -rf "$SEAT_HOME"; mkdir -p "$SEAT_HOME/.claude/plugins"
  echo '{"plugins":{"p@m":[{"version":"1"}]}}' > "$SEAT_HOME/.claude/plugins/installed_plugins.json"
}
modes() { stat -c %a "$NM/a.js" "$NM/bin.js" 2>&1 | paste -sd' '; }
# refresh <script> [PATH prefix]
refresh() {
  env -u BASH_ENV PATH="${2:+$2:}$W/bin:$PATH" GH_ORG=5dive-ai FORK_STAGE_SH="$W/bin/fork-stage" \
    AGENTS_REGISTRY="$W/none" BOX_PLUGINS_JSON="$W/none" FIVEDIVE_SIGNED_UPDATE=0 \
    bash "$1" --restart s1 2>&1
}
R="$PWD/bin/5dive-refresh-plugins.sh"
mkdir "$W/noentry"
from_closed() { ( cd "$W/noentry" && chmod 000 . && "$@" ); local rc=$?; chmod 700 "$W/noentry"; return "$rc"; }

# --- the nightly refresh
seat; refresh "$R" >/dev/null
t "R1 a refresh leaves new plugin code closed" "644 755" "$(modes)"
t "R3 it was closed before the restart was scheduled" "644" "$(cat "$SEAT_HOME/at-restart" 2>&1)"
seat; out=$(PL_RC=1 refresh "$R")
t "R2 a failed plugin step is closed too" "644 755" "$(modes)"
t "R2 control: that step did fail" "  refresh_failed_count: 1" "$(grep refresh_failed_count <<<"$out")"
seat; echo x > "$W/outside"; chmod 666 "$W/outside"; ln -s "$W/outside" "$SEAT_HOME/.claude/plugins/link"
refresh "$R" >/dev/null
t "R4 a link's target keeps its mode" "666" "$(stat -c %a "$W/outside")"
mkdir -p "$W/nochmod"; printf '#!/bin/bash\nexit 1\n' > "$W/nochmod/chmod"; chmod +x "$W/nochmod/chmod"
# The claude stub needs a real chmod, so only the script's own find sees the broken one.
sed 's#^\#!/bin/bash#&\nPATH=/usr/bin:/bin#' "$W/bin/claude" > "$W/nochmod/claude"; chmod +x "$W/nochmod/claude"
seat; out=$(CLAUDE_BIN="$W/nochmod/claude" refresh "$R" "$W/nochmod")
t "R5 code left open is said" "1" "$(grep -c 'WARN: plugin code of agent-s1 is still writable by other accounts (files left open: [1-9]' <<<"$out")"
t "R5 and the seat counts as failed" "  refresh_failed_count: 1" "$(grep refresh_failed_count <<<"$out")"
grep -v '_close_plugin_code "\$user" "\$home"' "$R" > "$W/mutant.sh"
seat; refresh "$W/mutant.sh" >/dev/null
t "M1 without the call the code stays open" "666 777" "$(modes)"
if [[ $EUID -ne 0 ]]; then
  seat; out=$(from_closed refresh "$R")
  t "D1 a refresh from a closed folder leaves it closed too" "644 755" "$(modes)"
  t "D1 and no seat counts as failed" "  refresh_failed_count: 0" "$(grep refresh_failed_count <<<"$out")"
  sed '/^    cd \/$/d' "$R" > "$W/mutant-cd.sh"
  seat; from_closed refresh "$W/mutant-cd.sh" >/dev/null
  t "M D1 without the cd the code stays open" "666 777" "$(modes)"
else echo 'skip - D1/D2: root can enter any folder'; fi

# --- the two seat scripts the CLI runs. $1 file, $2 heredoc tag
body() { awk -v tag="$2" '!on && index($0, "<<\047" tag "\047") { on = 1; next } on && $0 == tag { exit } on' "$1"; }
stubs='marketplace_checkout_settled() { mkdir -p "$2"; }; plugin_deps_complete() { :; }; git() { :; }'
# run_body <script text>: as the seat, HOME is its home; prints the exit code
run_body() {
  printf '%s\n%s\n' "$stubs" "$1" | env -u BASH_ENV HOME="$SEAT_HOME" PLUGIN=nosuch MARKETPLACE=m MKT_REPO=https://github.com/x/y.git \
    MKT_FROM="" MKT_LOCAL="$W" DASH_NM="$W/none" bash -s >/dev/null 2>&1; echo $?
}
for arm in "P1 SEAT_PLUGIN_REGISTER src/lib/plugin_seats.sh 0" "P2 AGENT_PLUGIN_INSTALL src/lib/agent_setup.sh 1"; do
  read -r n tag file want <<<"$arm"
  b=$(body "$file" "$tag")
  seat; rc=$(run_body "$b")
  t "$n $tag leaves new plugin code closed" "644 755" "$(modes)"
  t "$n its exit code is unchanged" "$want" "$rc"
  seat; run_body "$(grep -v '^trap .*chmod go-w' <<<"$b")" >/dev/null
  t "M $n without the line the code stays open" "666 777" "$(modes)"
  [[ $EUID -ne 0 ]] || continue
  seat; from_closed run_body "$b" >/dev/null
  t "D2 $n from a closed folder leaves it closed too" "644 755" "$(modes)"
  seat; from_closed run_body "${b/trap \'cd \/; /trap \'}" >/dev/null
  t "M D2 $n without the cd the code stays open" "666 777" "$(modes)"
done

# --- the fork stager
UP="$W/up"; mkdir -p "$UP/plugins/telegram-f"
echo 1 > "$UP/plugins/telegram-f/server.ts"; echo '{"name":"f"}' > "$UP/plugins/telegram-f/package.json"; echo l > "$UP/plugins/telegram-f/bun.lock"
git init -q "$UP"; git -C "$UP" add -A; git -C "$UP" -c user.email=t@example.com -c user.name=t commit -qm one; git -C "$UP" branch -M main
stage() { # <script> <dir name>
  mkdir -p "$W/$2"
  env -u BASH_ENV PATH="$W/bin:$PATH" FORK_REPO_URL="file://$UP" FORK_MIRROR="$W/$2.git" FORK_STAGE_ROOT="$W/$2" bash "$1" >/dev/null 2>&1
  stat -c %a "$W/$2/telegram-f/node_modules/a.js" 2>&1
}
S=bin/5dive-stage-fork-plugins.sh
t "F1 the fork stager leaves its packages closed" "644" "$(stage "$S" st1)"
sed 's/-exec chmod go-w {} +/-exec true {} +/' "$S" > "$W/stage-mutant.sh"
t "M F1 without the line they stay open" "666" "$(stage "$W/stage-mutant.sh" st2)"

echo; echo "$PASS passed, $FAIL failed"
SUMMARY_PRINTED=1
[[ "$FAIL" == 0 ]]
