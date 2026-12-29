#!/usr/bin/env bash
# DIVE-9924 — every agent on a box 5dive built gets <agent>@<name>.5dive.app with
# no owner step. install.sh's _agent_mail_ensure asks 5dive's API (as the box)
# whether this box gets mail, adds the email plugin once, and runs
# `email server setup --5dive-app --if-needed`; agent create schedules the same
# for a new agent.
#
# The block is extracted VERBATIM from install.sh (its >>> / <<< markers) and run
# against a stub `5dive` and a stub `curl`, both recording their argv:
#   M1  built box, token, API names it -> plugin add 5dive-ai/5dive-email --yes, then setup --5dive-app --if-needed
#   M2  the API asks with the box token, at the default https://api.5dive.com/server/mail, bearer on curl's stdin
#   M2s the box token is never on curl's argv (DIVE-10951)
#   M3  API answers no name (a partner's box, a test box) -> nothing added, nothing set up
#   P1  a box sold under a partner's offer: API names it <name>.<partner mail domain> -> plugin add + setup (DIVE-10295)
#   P2  refused names: bare domain, 5dive.com/5dive.ai and names under them, two labels under 5dive.app, junk -> nothing
#   M4  self-hosted (no provisioning.env)                  -> no call at all, not even the API
#   M5  no box token                                       -> no call at all
#   M6  offline update                                     -> no call at all
#   M7  email already enabled -> no add; setup --if-needed still runs (new agents, a missed setup)
#   M7b email under that name from another source           -> warns, its setup is not run
#   M7c a CLI released before the source question          -> not asked, setup runs as before
#   M8  email installed but disabled by the owner          -> left alone
#   M9  a failed add warns, sets nothing up, returns 0
#   M10 a failed setup warns and returns 0 (never blocks an upgrade)
#   M11 the API is down -> nothing, returns 0
#   E1  under install.sh's own `set -euo pipefail`: a failed add warns and the NEXT install step still runs
#   E2  the same for a failed setup, a down API, and the happy path (the caller always carries on)
#   W1  the upgrade branch and the fresh install each call it once
#   A1  agent create calls agent_mail_for_new_seat after the registry write and BEFORE the first start (DIVE-10519)
#   A2  agent_mail_for_new_seat: no 5dive-signed mail server -> nothing run
#   A3  a 5dive-signed mail server: setup --if-needed runs NOW (no timer), then waits out config's queued try-restart
#   A4  a failed setup warns, schedules nothing, returns 0
#   A6  inside create's registry lock, the setup child's own lock (its `agent config`) does not wait on it (DIVE-10576)
#   A7  after the setup, ok or failed, the seat's app chat dirs are handed back to it before the first start (DIVE-10628)
# Run: bash tests/agent_mail_install_unit.sh   (no root, no network)
set -uo pipefail

# DIVE-2211: name the tree this harness grades (tests/lib/grading_tree.sh).
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2

# shellcheck disable=SC2154
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.." || exit 2
TMP="$(mktemp -d "${TMPDIR:-/tmp}/agent-mail-install.XXXXXX")"

pass=0; fail=0
ok_t()  { pass=$((pass+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { fail=$((fail+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }

BLOCK="$TMP/block.sh"
sed -n '/^# >>> DIVE-9924 agent mail/,/^# <<< DIVE-9924 agent mail/p' install.sh >"$BLOCK"
[[ -s "$BLOCK" ]] && grep -q '^_agent_mail_ensure()' "$BLOCK" \
  && ok_t "the block is in install.sh between its markers" \
  || { bad_t "the block is in install.sh between its markers" "extracted nothing"; echo "TESTS pass=$pass fail=$fail"; exit 1; }

STATE="$TMP/state"
mkdir -p "$TMP/bin" "$STATE/plugins/enabled" "$TMP/cache/email"
cat >"$TMP/bin/5dive" <<'STUB'
#!/usr/bin/env bash
[[ "$1 ${2:-}" == "plugin _is-ours" ]] && exit "${STUB_OURS_RC:-0}"   # DIVE-12077: has _plugin_key_is_ours, so it is asked; not a call to count
printf '%s\n' "$*" >>"$STUB_DIR/calls"
case "$1 ${2:-}" in
  "plugin add") [[ "${STUB_ADD_RC:-0}" == 0 ]] || { echo "add failed"; exit "$STUB_ADD_RC"; }
    ln -sfn "$STUB_DIR/cache/email" "$STUB_STATE/plugins/enabled/email@5dive-email"; echo "installed" ;;
  "email server") echo "Mail for great-flint.5dive.app is on."; exit "${STUB_SETUP_RC:-0}" ;;
esac
STUB
cat >"$TMP/bin/curl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$STUB_DIR/curl"
[[ " $* " == *" -H @- "* ]] && cat >>"$STUB_DIR/curl.stdin"
[[ "${STUB_API:-}" == down ]] && exit 7
printf '%s' "${STUB_API:-}"
STUB
chmod +x "$TMP/bin/5dive" "$TMP/bin/curl"
export STUB_DIR="$TMP" STUB_STATE="$STATE"
NAMED='{"domain":"great-flint.5dive.app","sending":"ok"}'

# case_run <prov 0|1> <token 0|1> — run the block once; sets CALLS, CURLS, OUT, ERR, RC.
case_run() {
  rm -f "$TMP/calls" "$TMP/curl" "$TMP/curl.stdin" "$TMP/prov" "$TMP/conn"; : >"$TMP/calls"; : >"$TMP/curl"; : >"$TMP/curl.stdin"
  [[ "$1" == 1 ]] && : >"$TMP/prov"
  [[ "$2" == 1 ]] && printf 'CONNECTORD_TOKEN=tok-abc\n' >"$TMP/conn" || printf 'CONNECTORD_TOKEN=\n' >"$TMP/conn"
  # shellcheck disable=SC2034  # read by the sourced block
  ( PATH="$TMP/bin:$PATH" BIN_DIR="$TMP/bin" STATE_DIR="$STATE" GH_ORG=5dive-ai
    offline_update() { [[ "${FIVEDIVE_OFFLINE_UPDATE:-0}" == 1 ]]; }
    say() { echo "→ $*"; }
    FIVEDIVE_PROVISIONING_ENV="$TMP/prov" FIVEDIVE_CONNECTORD_ENV="$TMP/conn"
    # shellcheck source=/dev/null
    source "$BLOCK"; _agent_mail_ensure ) >"$TMP/out" 2>"$TMP/err"; RC=$?
  CALLS=$(cat "$TMP/calls"); CURLS=$(cat "$TMP/curl"); CURL_IN=$(cat "$TMP/curl.stdin"); OUT=$(cat "$TMP/out"); ERR=$(cat "$TMP/err")
}
disable() { rm -f "$STATE/plugins/enabled/email@5dive-email" "$STATE/plugins/installed.json"; }
ADD='plugin add 5dive-ai/5dive-email --yes'
SETUP='email server setup --5dive-app --if-needed'

disable; STUB_API=$NAMED case_run 1 1
[[ "$CALLS" == "$ADD"$'\n'"$SETUP" && $RC -eq 0 && "$OUT" == *"every agent gets its own address at great-flint.5dive.app"* ]] \
  && ok_t "M1 a built box 5dive names: the plugin is added, then setup --5dive-app --if-needed" || bad_t "M1 add + setup" "rc=$RC calls=$CALLS out=$OUT"
[[ "$CURLS" == "-fsS -m 20 -H @- https://api.5dive.com/server/mail" && "$CURL_IN" == "authorization: Bearer tok-abc" ]] \
  && ok_t "M2 the API is asked as the box, at https://api.5dive.com/server/mail, the bearer read from stdin" || bad_t "M2 api call" "argv=$CURLS stdin=$CURL_IN"
# M2s (DIVE-10951): the box token never reaches curl's argv.
[[ -n "$CURLS" && "$CURLS" != *tok-abc* ]] \
  && ok_t "M2s the box token is not on curl's argv" || bad_t "M2s token on argv" "$CURLS"
# M2k (DIVE-11001): box-api.env next to connectord.env -> its key is the bearer.
printf 'BOX_API_TOKEN="api-key-xyz"\n' >"$TMP/box-api.env"
disable; STUB_API=$NAMED case_run 1 1
[[ "$CURL_IN" == "authorization: Bearer api-key-xyz" ]] \
  && ok_t "M2k box-api.env there: the API is asked with its key, not the dashboard key" || bad_t "M2k api key" "stdin=$CURL_IN"
rm -f "$TMP/box-api.env"
disable; STUB_API='{"domain":null,"sending":"no_name"}' case_run 1 1
[[ -z "$CALLS" && $RC -eq 0 ]] && ok_t "M3 5dive gives no name (a partner's or a test box): nothing added, nothing set up" || bad_t "M3 no name" "calls=$CALLS"
# P1-P2 — DIVE-10295: a box sold under a partner's offer is named under the partner's mail domain.
disable; STUB_API='{"domain":"quiet-oak.mail-partner.example","sending":"ok"}' case_run 1 1
[[ "$CALLS" == "$ADD"$'\n'"$SETUP" && $RC -eq 0 && "$OUT" == *"every agent gets its own address at quiet-oak.mail-partner.example"* ]] \
  && ok_t "P1 a partner-offer box the API names <name>.<partner domain>: the plugin is added, then setup" || bad_t "P1 partner name" "rc=$RC calls=$CALLS out=$OUT"
p2=""
for bad in mail-partner.example example 5dive.com quiet-oak.5dive.com quiet-oak.5dive.ai 5dive.app a.b.5dive.app \
           quiet-oak.5dive.com.  -quiet.mail-partner.example 'quiet oak.mail-partner.example' QUIET.mail-partner.example \
           'quiet-oak.mail-partner.example;id' quiet-oak.mail-partner.e1; do
  disable; STUB_API="{\"domain\":\"$bad\",\"sending\":\"ok\"}" case_run 1 1
  [[ -z "$CALLS" && $RC -eq 0 ]] || p2+=" [$bad] calls=$CALLS"
done
[[ -z "$p2" ]] && ok_t "P2 a bare domain, 5dive's own domains, two labels under 5dive.app and malformed names: nothing added" || bad_t "P2 refusals" "$p2"
STUB_API=$NAMED case_run 0 1
[[ -z "$CALLS" && -z "$CURLS" && $RC -eq 0 ]] && ok_t "M4 a self-hosted box (no provisioning.env): not even the API is asked" || bad_t "M4 self-hosted" "calls=$CALLS curl=$CURLS"
STUB_API=$NAMED case_run 1 0
[[ -z "$CALLS" && -z "$CURLS" && $RC -eq 0 ]] && ok_t "M5 no box token: nothing" || bad_t "M5 no token" "calls=$CALLS curl=$CURLS"
FIVEDIVE_OFFLINE_UPDATE=1 STUB_API=$NAMED case_run 1 1
[[ -z "$CALLS" && -z "$CURLS" && $RC -eq 0 ]] && ok_t "M6 an offline update: nothing" || bad_t "M6 offline" "calls=$CALLS"
disable; ln -sfn "$TMP/cache/email" "$STATE/plugins/enabled/email@5dive-email"; STUB_API=$NAMED case_run 1 1
[[ "$CALLS" == "$SETUP" && $RC -eq 0 ]] && ok_t "M7 email already enabled: no add; setup --if-needed still runs" || bad_t "M7 enabled" "calls=$CALLS"
disable; ln -sfn "$TMP/cache/email" "$STATE/plugins/enabled/email@5dive-email"; STUB_OURS_RC=1 STUB_API=$NAMED case_run 1 1
[[ -z "$CALLS" && $RC -eq 0 && "$ERR" == *"not from 5dive"* ]] && ok_t "M7b a plugin of that name from another source: its setup is not run" || bad_t "M7b source" "calls=$CALLS err=$ERR"
# M7c: install.sh is live at merge, the CLI's `plugin _is-ours` at the next release. Until then it answers "unknown", rc 2.
cp "$TMP/bin/5dive" "$TMP/5dive.new"
sed 's/^\[\[ .*_is-ours.*$/[[ "$1 ${2:-}" == "plugin _is-ours" ]] \&\& { echo "asked" >>"$STUB_DIR\/calls"; echo unknown >\&2; exit 2; }/' "$TMP/5dive.new" >"$TMP/bin/5dive"
disable; ln -sfn "$TMP/cache/email" "$STATE/plugins/enabled/email@5dive-email"; STUB_API=$NAMED case_run 1 1
! grep -q _plugin_key_is_ours "$TMP/bin/5dive" && [[ "$CALLS" == "$SETUP" && $RC -eq 0 && "$ERR" != *"not from 5dive"* ]] \
  && ok_t "M7c a CLI without the source question is not asked: setup runs, no warning" || bad_t "M7c older CLI" "calls=$CALLS err=$ERR"
cp "$TMP/5dive.new" "$TMP/bin/5dive"
disable; printf '{"email@5dive-email":{"plugin":"email","enabled":false}}\n' >"$STATE/plugins/installed.json"; STUB_API=$NAMED case_run 1 1
[[ -z "$CALLS" && $RC -eq 0 ]] && ok_t "M8 email installed but disabled by the owner: left alone" || bad_t "M8 disabled" "calls=$CALLS"
disable; STUB_ADD_RC=1 STUB_API=$NAMED case_run 1 1
[[ "$CALLS" == "$ADD" && $RC -eq 0 && "$ERR" == *"email plugin not added"* ]] && ok_t "M9 a failed add warns, sets nothing up, returns 0" || bad_t "M9 failed add" "rc=$RC calls=$CALLS err=$ERR"
disable; STUB_SETUP_RC=4 STUB_API=$NAMED case_run 1 1
[[ $RC -eq 0 ]] && grep -qx "$SETUP" "$TMP/calls" && ok_t "M10 a failed setup returns 0 (never blocks an upgrade)" || bad_t "M10 failed setup" "rc=$RC"
disable; STUB_API=down case_run 1 1
[[ -z "$CALLS" && $RC -eq 0 ]] && ok_t "M11 the API is down: nothing, returns 0" || bad_t "M11 api down" "calls=$CALLS"

# E1-E2 — the cases above run the block WITHOUT errexit, so they cannot see a line that kills install.sh,
# which runs under `set -euo pipefail` (install.sh:44). Here the block runs in its own bash under exactly
# that, followed by a sentinel standing in for the next install step. The sentinel is read from STDOUT:
# nothing is attached to the child with ||, because an errexit-exempt context would mask the death.
DRIVER="$TMP/errexit.sh"
cat >"$DRIVER" <<'DRV'
set -euo pipefail
offline_update() { [[ "${FIVEDIVE_OFFLINE_UPDATE:-0}" == 1 ]]; }
say() { echo "→ $*"; }
# shellcheck source=/dev/null
source "$1"
_agent_mail_ensure
echo "NEXT-INSTALL-STEP"
DRV
errexit_run() { # like case_run, under set -euo pipefail; sets OUT, ERR, RC.
  rm -f "$TMP/calls"; : >"$TMP/calls"; : >"$TMP/prov"; printf 'CONNECTORD_TOKEN=tok-abc\n' >"$TMP/conn"
  # shellcheck disable=SC2031  # PATH is set for the child bash only, on purpose
  OUT=$(PATH="$TMP/bin:$PATH" BIN_DIR="$TMP/bin" STATE_DIR="$STATE" GH_ORG=5dive-ai \
        FIVEDIVE_PROVISIONING_ENV="$TMP/prov" FIVEDIVE_CONNECTORD_ENV="$TMP/conn" \
        bash "$DRIVER" "$BLOCK" 2>"$TMP/err"); RC=$?
  ERR=$(cat "$TMP/err")
}
disable; STUB_ADD_RC=1 STUB_API=$NAMED errexit_run
[[ "$OUT" == *NEXT-INSTALL-STEP* && $RC -eq 0 && "$ERR" == *"email plugin not added"* ]] \
  && ok_t "E1 under set -euo pipefail a failed plugin add warns and the next install step still runs" \
  || bad_t "E1 failed add under errexit" "rc=$RC out=$OUT err=$ERR"
e2=""
disable; STUB_SETUP_RC=4 STUB_API=$NAMED errexit_run; [[ "$OUT" == *NEXT-INSTALL-STEP* && $RC -eq 0 ]] || e2+=" failed-setup(rc=$RC)"
disable; STUB_API=down errexit_run;                   [[ "$OUT" == *NEXT-INSTALL-STEP* && $RC -eq 0 ]] || e2+=" api-down(rc=$RC)"
disable; STUB_API=$NAMED errexit_run;                 [[ "$OUT" == *NEXT-INSTALL-STEP* && $RC -eq 0 ]] || e2+=" happy(rc=$RC)"
disable; printf '{"email@5dive-email":{"plugin":"email","enabled":false}}\n' >"$STATE/plugins/installed.json"
STUB_API=$NAMED errexit_run;                          [[ "$OUT" == *NEXT-INSTALL-STEP* && $RC -eq 0 ]] || e2+=" owner-disabled(rc=$RC)"
[[ -z "$e2" ]] && ok_t "E2 under set -euo pipefail a failed setup, a down API, the owner's disabled plugin and the happy path all carry on" \
  || bad_t "E2 errexit" "$e2"

# W1 — wired once in each path, after the hosted plugin.
n=$(grep -cE '^\s*_agent_mail_ensure( |$)' install.sh) || n=0
up=$(sed -n '/^  _hosted_plugin_ensure   # DIVE-9324/{n;p}' install.sh)
fresh=$(sed -n '/^_hosted_plugin_ensure$/{n;p}' install.sh)
[[ "$n" == 2 && "$up" == *_agent_mail_ensure* && "$fresh" == _agent_mail_ensure* ]] \
  && ok_t "W1 the upgrade branch and the fresh install each call it once, right after the hosted plugin" || bad_t "W1 wiring" "n=$n up=$up fresh=$fresh"

# A1-A4 — a new agent (DIVE-10519: before its first start, never on a timer).
reg_ln=$(grep -n '| registry_write$' src/cmd_agent_create.sh | tail -1 | cut -d: -f1) || reg_ln=""
call_ln=$(grep -n '^  agent_mail_for_new_seat "\$name" || true' src/cmd_agent_create.sh | cut -d: -f1) || call_ln=""
start_ln=$(grep -n 'systemctl enable --now "5dive-agent@\${name}.service"' src/cmd_agent_create.sh | head -1 | cut -d: -f1) || start_ln=""
[[ "$(grep -c '^  agent_mail_for_new_seat "\$name"' src/cmd_agent_create.sh)" == 1 && -n "$reg_ln" && -n "$call_ln" && -n "$start_ln" \
   && "$reg_ln" -lt "$call_ln" && "$call_ln" -lt "$start_ln" ]] \
  && ok_t "A1 agent create gives the new agent its address once, after the registry write, before the first start" \
  || bad_t "A1 create wiring" "registry=$reg_ln call=$call_ln start=$start_ln"
FN="$TMP/fn.sh"
sed -n '/^agent_mail_for_new_seat() {/,/^}/p' src/cmd_agent_create.sh >"$FN"
mkdir -p "$TMP/mail" "$TMP/abin"; printf '{"domain":"example.com","agents":{}}\n' >"$TMP/mail/server.json"
cat >"$TMP/abin/5dive" <<'STUB'
#!/usr/bin/env bash
printf 'RAN %s\n' "$*" >>"$STUB_LOG"
exit "${STUB_RC:-0}"
STUB
chmod +x "$TMP/abin/5dive"
export STUB_LOG="$TMP/ran"
out=$( step() { echo "step $*"; }; warn() { echo "warn $*"; }; _plugin_verb_is_ours() { [[ "$1" == email ]]; }
       systemd-run() { echo "SCHEDULED $*"; }; sleep() { echo "SLEPT $*"; }
       # shellcheck source=/dev/null
       source "$FN"; BIN_DIR="$TMP/abin" FIVEDIVE_MAIL_ETC="$TMP/mail" agent_mail_for_new_seat max 2>&1 )
[[ -z "$out" && ! -s "$TMP/ran" ]] && ok_t "A2 a box whose mail is not signed by 5dive: nothing run" || bad_t "A2 own mail" "$out"
printf '{"domain":"great-flint.5dive.app","signer":{"api":"x"},"agents":{}}\n' >"$TMP/mail/server.json"
rc=0
out=$( step() { echo "step $*"; }; warn() { echo "warn $*"; }; _plugin_verb_is_ours() { [[ "$1" == email ]]; }
       systemd-run() { echo "SCHEDULED $*"; }; sleep() { echo "SLEPT $*"; }
       # shellcheck source=/dev/null
       source "$FN"; BIN_DIR="$TMP/abin" FIVEDIVE_MAIL_ETC="$TMP/mail" agent_mail_for_new_seat max 2>&1 ) || rc=$?
ran=$(cat "$TMP/ran" 2>/dev/null)
[[ "$rc" == 0 && "$ran" == "RAN email server setup --5dive-app --if-needed" && "$out" != *SCHEDULED* \
   && "$out" == *"step Giving agent-max its email address at great-flint.5dive.app before it starts"* \
   && "$out" == *"SLEPT 2"* && "$out" != *warn* ]] \
  && ok_t "A3 a 5dive-signed mail server: setup --if-needed runs now, nothing is scheduled, config's queued try-restart is waited out" \
  || bad_t "A3 runs now" "rc=$rc ran=$ran out=$out"
: >"$TMP/ran"; rc=0
out=$( step() { :; }; warn() { echo "warn $*"; }; _plugin_verb_is_ours() { [[ "$1" == email ]]; }
       systemd-run() { echo "SCHEDULED $*"; }; sleep() { :; }
       # shellcheck source=/dev/null
       source "$FN"; STUB_RC=7 BIN_DIR="$TMP/abin" FIVEDIVE_MAIL_ETC="$TMP/mail" agent_mail_for_new_seat max 2>&1 ) || rc=$?
[[ "$rc" == 0 && -s "$TMP/ran" && "$out" == *"warn agent-max has no email address yet"* && "$out" != *SCHEDULED* ]] \
  && ok_t "A4 a failed setup warns, schedules no later restart, and returns 0" || bad_t "A4 failed setup" "rc=$rc out=$out"
grep -q 'on-active=20' "$FN" && bad_t "A5 no +20 s timer left in agent_mail_for_new_seat" || ok_t "A5 no +20 s timer left in agent_mail_for_new_seat"

# A6 — DIVE-10576: create/import run agent_mail_for_new_seat under the registry
# lock, and the email plugin's `agent config` takes that lock in a NEW process.
# The real with_registry_lock holds it here; the stub `5dive` takes it again the
# way `agent config` does. Pre-fix the child waited out its lock wait and failed.
cat >"$TMP/lockseams.sh" <<'SEAMS'
E_TIMEOUT=11
fail() { printf '%s\n' "$2" >&2; exit "$1"; }
ensure_state() { :; }
SEAMS
cat >"$TMP/abin/5dive" <<STUB
#!/usr/bin/env bash
. "$TMP/lockseams.sh"
. "$PWD/src/lib/registry.sh"
saw() { echo "config in=\${IN_REGISTRY_LOCK:-unset}" >>"\$STUB_LOG"; }
with_registry_lock saw
STUB
chmod +x "$TMP/abin/5dive"
: >"$TMP/ran"; rc=0
t0=$SECONDS
out=$( step() { :; }; warn() { echo "warn $*"; }; _plugin_verb_is_ours() { [[ "$1" == email ]]; }
       sleep() { :; }
       # shellcheck source=/dev/null
       . "$TMP/lockseams.sh"
       . src/lib/registry.sh
       # shellcheck source=/dev/null
       source "$FN"
       REGISTRY_LOCK="$TMP/registry.lock" FIVEDIVE_REGISTRY_LOCK_WAIT=3 FIVEDIVE_CREATE_MAIL_TIMEOUT=15 \
         BIN_DIR="$TMP/abin" FIVEDIVE_MAIL_ETC="$TMP/mail" with_registry_lock agent_mail_for_new_seat max 2>&1 ) || rc=$?
el=$((SECONDS - t0))
ran=$(cat "$TMP/ran" 2>/dev/null) || ran=""
[[ "$rc" == 0 && "$ran" == "config in=1" && "$out" != *warn* && "$el" -lt 3 ]] \
  && ok_t "A6 inside create's registry lock, the setup child's own lock does not wait on it (DIVE-10576)" \
  || bad_t "A6 lock handed down" "rc=$rc el=${el}s ran=$ran out=$out"

# A7 — DIVE-10628: the email plugin (<= 0.5.6) left ~/.claude/channels root's on a
# new hire, so its app chat never started. The setup is followed, whatever it
# returned, by seat_claude_dir_ensure for the seat (DIVE-10445's per-dir repair).
cat >"$TMP/abin/5dive" <<'STUB'
#!/usr/bin/env bash
printf 'RAN %s\n' "$*" >>"$STUB_LOG"
exit "${STUB_RC:-0}"
STUB
for a7rc in 0 7; do
  : >"$TMP/ran"; rc=0
  out=$( step() { :; }; warn() { :; }; _plugin_verb_is_ours() { [[ "$1" == email ]]; }
         sleep() { :; }; seat_claude_dir_ensure() { echo "ENSURED $*" >>"$STUB_LOG"; }
         # shellcheck source=/dev/null
         source "$FN"; STUB_RC=$a7rc BIN_DIR="$TMP/abin" FIVEDIVE_MAIL_ETC="$TMP/mail" agent_mail_for_new_seat max 2>&1 ) || rc=$?
  ran=$(cat "$TMP/ran" 2>/dev/null)
  [[ "$rc" == 0 && "$ran" == $'RAN email server setup --5dive-app --if-needed\nENSURED agent-max' ]] \
    && ok_t "A7 setup rc=$a7rc: the seat's app chat dirs are handed back to it after the mail step (DIVE-10628)" \
    || bad_t "A7 setup rc=$a7rc: chat dirs handed back" "rc=$rc ran=$ran"
done

echo "TESTS pass=$pass fail=$fail"
(( fail == 0 ))
