#!/usr/bin/env bash
# DIVE-1900 unit: the per-type credential seed blocks in `5dive-agent-start`
# must work for an agent with NO passwordless sudo.
#
# The defect: the antigravity and openclaw blocks routed *every* probe through
# `sudo -n` (test -e, test -nt, cat). Standard-isolation agents get no NOPASSWD
# sudoers rule, so the first `sudo -n test -e` failed, the whole branch was
# skipped, and nothing was printed. A SUCCESSFUL login sat in the auth profile
# while the agent home had no token at all — the agent then fell back to its own
# auth-code exchange and died with `invalid_grant "Malformed auth code"`, which
# reads as an EXPIRED credential. Profile contents, `5dive agent list` and the
# seat row all said healthy.
#
# This test runs the real seed blocks, extracted from the real script, with
# `sudo` stubbed to always fail (exactly what a standard agent sees) and asserts
# the credential still arrives. Pure, no root, no network:
#   bash tests/agent_start_cred_seed_unit.sh
set -uo pipefail

# DIVE-2211: name the tree this harness grades (tests/lib/grading_tree.sh).
# Three-state: if the helper is unreachable (a staged copy that did not carry
# tests/lib/), the log says NO TREE WAS NAMED rather than falling silent, and a
# `set -e` harness is not killed by a failed source.
# NOTE the absence of `2>/dev/null`. The obvious hardening -- redirect the
# source's stderr so bash's "No such file" does not litter the log -- also
# swallows the helper's own stderr line, which IS the payload. That silenced all
# 210 harnesses at once while every other check in this change stayed green.
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT   # DIVE-2692: fires on every exit path (incl. SKIP/precondition-fail early-exits); folds in tempdir cleanup so the two EXIT traps don't clobber each other.
cd "$(dirname "$0")/.."
START=bin/5dive-agent-start
TMP="$(mktemp -d /tmp/agent-start-seed-unit.XXXXXX)"

fail=0
check() { if [[ "$2" == "$3" ]]; then echo "ok: $1"; else echo "FAIL: $1 (want=$3 got=$2)"; fail=1; fi; }
has()   { if grep -q "$2" <<<"$1"; then echo "ok: $3"; else echo "FAIL: $3"; fail=1; fi; }

# A standard-isolation agent: `sudo -n <anything>` fails with status 1.
mkdir -p "$TMP/bin"
printf '#!/bin/sh\nexit 1\n' > "$TMP/bin/sudo"
chmod +x "$TMP/bin/sudo"

# Pull a block out of the real script by its exact `if [[ "$TYPE" == ... ` guard
# line so this test can never drift from the shipped code. Exact match (not a
# regex) so the plain type block isn't confused with the `&& CHANNELS` one that
# follows it; the closing `fi` is the only one at column 0.
extract_block() { # <type>
  awk -v marker="if [[ \"\$TYPE\" == \"$1\" ]]; then" '
    $0 == marker { on=1 }
    on { print }
    on && $0 == "fi" { exit }
  ' "$START"
}

extract_last_block() { # <type> — for types with more than one top-level block
  awk -v marker="if [[ \"\$TYPE\" == \"$1\" ]]; then" '
    $0 == marker { on=1; block="" }
    on { block = block $0 ORS }
    on && $0 == "fi" { last=block; on=0 }
    END { printf "%s", last }
  ' "$START"
}

# The blocks call helper functions defined once above them — pull the real
# definitions in too so a block still runs standalone.
#
# DIVE-2137: this used to extract assert_cred_seeded ONLY. When the seed blocks
# grew cred_seed_failed/cred_seed_ok, the extracted blocks kept calling them and
# the harness kept passing — bash reports an unknown function as a non-fatal
# "command not found" on stderr, and nothing here was looking. Every block was
# being exercised in a universe where its own helpers did not exist, and a
# mutation to cred_seed_failed's output left the suite green. So: extract EVERY
# top-level helper the blocks rely on, and then assert (below) that no function
# a block calls is missing — the harness now fails loudly instead of measuring
# a script that could never run.
extract_fn() { # <name>
  # Literal prefix match: the name contains "()" which are ERE metacharacters,
  # so a regex compare silently matches the wrong thing (it matched a bare
  # "name {" and therefore nothing at all). Definitions may carry a trailing
  # comment ("cred_seed_failed() { # <reason>"), so prefix, not equality.
  awk -v m="$1() {" 'substr($0,1,length(m))==m { on=1 } on { print } on && $0 == "}" { exit }' "$START"
}
HELPER=""
for _fn in assert_cred_seeded cred_seed_breadcrumb_path cred_seed_breadcrumb_write cred_seed_failed cred_seed_ok cred_src_readable cred_seed_why; do
  _def="$(extract_fn "$_fn")"
  [[ -n "$_def" ]] || { echo "FAIL: could not extract $_fn from $START"; exit 1; }
  HELPER+="$_def"$'\n'
done

# Non-vacuity guard: a block that calls an undefined function would otherwise
# run to completion with only a stderr grumble. Assert the run environment can
# actually resolve every 5dive-defined helper the block invokes.
assert_no_missing_fn() { # <label> <block>
  local label="$1" block="$2" missing=""
  local fn
  for fn in $(grep -oE '\b(assert_cred_seeded|cred_seed_breadcrumb_path|cred_seed_breadcrumb_write|cred_seed_failed|cred_seed_ok|cred_src_readable|cred_seed_why)\b' <<<"$block" | sort -u); do
    grep -qE "^${fn}\(\) \{" <<<"$HELPER" || missing+=" $fn"
  done
  if [[ -n "$missing" ]]; then
    echo "FAIL: $label calls helper(s) the harness never defines:$missing"; fail=1
  else
    echo "ok: $label — every helper it calls is defined in the run environment"
  fi
}

run_block() { # <block> <extra-env-assignments...>  -> stdout+stderr of the block
  local block="$1"; shift
  env PATH="$TMP/bin:$PATH" "$@" bash -c "
    set -uo pipefail
    $HELPER
    $block
  " 2>&1
}

# ---------- antigravity ----------
AGY_BLOCK="$(extract_block antigravity)"
[[ -n "$AGY_BLOCK" ]] || { echo "FAIL: could not extract antigravity block"; exit 1; }
assert_no_missing_fn "antigravity block" "$AGY_BLOCK"

PROFILE="$TMP/profile-agy"
AGY_SHARED="$PROFILE/.gemini/antigravity-cli/antigravity-oauth-token"
mkdir -p "$(dirname "$AGY_SHARED")"
printf 'ya29.valid-agy-token\n' > "$AGY_SHARED"   # 0644: normalized + traversable
AGY_HOME="$TMP/home-agy"
mkdir -p "$AGY_HOME"

out=$(run_block "$AGY_BLOCK" TYPE=antigravity HOME="$AGY_HOME" \
        PROFILE_STATE_DIR="$PROFILE" WORKDIR="$TMP")
LOCAL_AGY="$AGY_HOME/.gemini/antigravity-cli/antigravity-oauth-token"
check "agy: token seeded with sudo unavailable" \
      "$( [[ -s "$LOCAL_AGY" ]] && cat "$LOCAL_AGY" )" "ya29.valid-agy-token"
check "agy: no false alarm on a successful seed" \
      "$(grep -c 'ERROR: antigravity credential EXISTS' <<<"$out")" "0"

# DIVE-11420: a -unified login. agy reads it only with the marker beside it.
agy_seed() { run_block "$AGY_BLOCK" TYPE=antigravity HOME="$1" PROFILE_STATE_DIR="$2" WORKDIR="$TMP"; }
UP="$TMP/profile-agy-uni"; UD="$UP/.gemini/antigravity-cli"; mkdir -p "$UD"
UH="$TMP/home-agy-uni"; UL="$UH/.gemini/antigravity-cli"; mkdir -p "$UL"
N=antigravity-oauth-token
echo old-stale > "$UL/$N"; touch -d '2 hours ago' "$UL/$N"      # the seat's earlier login
echo stale > "$UD/$N"; touch -d '1 hour ago' "$UD/$N"; echo fresh-uni > "$UD/$N-unified"
out=$(agy_seed "$UH" "$UP")
check "agy unified: the fresh -unified login is seeded under its own name" "$(cat "$UL/$N-unified" 2>/dev/null)" "fresh-uni"
check "agy unified: the marker that makes agy read it is written" "$([[ -e "$UL/$N-unified-session" ]] && echo yes)" yes
check "agy unified: 0600 on the seat" "$(stat -c %a "$UL/$N-unified" 2>/dev/null)" 600
check "agy unified: no false alarm" "$(grep -c 'ERROR\|warn: antigravity' <<<"$out")" 0
echo seat-refreshed > "$UL/$N-unified"; agy_seed "$UH" "$UP" >/dev/null
check "agy unified: a restart keeps the seat's own newer copy" "$(cat "$UL/$N-unified")" seat-refreshed
sleep 0.05; echo back-to-old > "$UD/$N"; agy_seed "$UH" "$UP" >/dev/null
check "agy unified: a later old-name sign-in is seeded" "$(cat "$UL/$N")" back-to-old
check "agy unified: and the marker goes, so agy reads the old name" "$([[ -e "$UL/$N-unified-session" ]] && echo yes)" ""

# ---------- claude degraded-start verdict ----------
# The Claude block reads a fixed system path, so intercept only that one grep
# and leave every ordinary grep in this harness delegated to the real binary.
# This drives the shipped block twice: first without a credential (writes the
# breadcrumb), then with one (must clear it). Deleting cred_seed_ok from the
# successful arm therefore leaves a concrete stale-red failure.
CLAUDE_BLOCK="$(extract_last_block claude)"
[[ -n "$CLAUDE_BLOCK" ]] || { echo "FAIL: could not extract claude block"; exit 1; }
assert_no_missing_fn "claude block" "$CLAUDE_BLOCK"
REAL_GREP=$(command -v grep)
printf '#!/usr/bin/env bash\ncase " $* " in *" /etc/5dive/connectors/anthropic.env "*) [[ "${MOCK_CLAUDE_CRED:-0}" == 1 ]]; exit;; esac\nexec "%s" "$@"\n' "$REAL_GREP" > "$TMP/bin/grep"
chmod +x "$TMP/bin/grep"
CLAUDE_HOME="$TMP/home-claude"; mkdir -p "$CLAUDE_HOME"
CLAUDE_BC="$CLAUDE_HOME/.5dive-cred-seed-failed"
run_block "$CLAUDE_BLOCK" TYPE=claude NAME=test-claude PROFILE= HOME="$CLAUDE_HOME" \
  PROFILE_STATE_DIR="$TMP/profile-claude" WORKDIR="$TMP" CLAUDE_AUTH_WAIT_SECS=0 \
  MOCK_CLAUDE_CRED=0 >/dev/null
check "claude: absent credential persists degraded-start breadcrumb" \
      "$( [[ -s "$CLAUDE_BC" ]] && echo yes )" yes
run_block "$CLAUDE_BLOCK" TYPE=claude NAME=test-claude PROFILE= HOME="$CLAUDE_HOME" \
  PROFILE_STATE_DIR="$TMP/profile-claude" WORKDIR="$TMP" CLAUDE_AUTH_WAIT_SECS=0 \
  MOCK_CLAUDE_CRED=1 >/dev/null
check "claude: successful credential observation clears stale breadcrumb" \
      "$( [[ -e "$CLAUDE_BC" ]] && echo yes )" ""

# Re-seed on a NEWER profile token (the re-auth path) — this is what `agent
# restart` is documented to do and what silently never happened.
sleep 1
printf 'ya29.rotated-agy-token\n' > "$AGY_SHARED"
run_block "$AGY_BLOCK" TYPE=antigravity HOME="$AGY_HOME" \
  PROFILE_STATE_DIR="$PROFILE" WORKDIR="$TMP" >/dev/null
check "agy: rotated token re-seeded on restart" "$(cat "$LOCAL_AGY")" "ya29.rotated-agy-token"

# Unreadable profile + no sudo => must be LOUD, not a silent no-op. (Skipped
# under root, which can read anything.)
if [[ $EUID -ne 0 ]]; then
  chmod 0000 "$AGY_SHARED"
  AGY_HOME2="$TMP/home-agy-2"; mkdir -p "$AGY_HOME2"
  out=$(run_block "$AGY_BLOCK" TYPE=antigravity HOME="$AGY_HOME2" \
          PROFILE_STATE_DIR="$PROFILE" WORKDIR="$TMP")
  has "$out" 'ERROR: antigravity credential EXISTS' \
      "agy: unreadable-but-present credential is announced, not silent"
  has "$out" 'Malformed auth code' \
      "agy: warning names the misleading downstream symptom"
  chmod 0644 "$AGY_SHARED"

  # ROTATION BLIND SPOT (main, PR #151 flag 2): a PRESENT local token plus an
  # unreadable shared one re-seeds nothing. Before this it also SAID nothing —
  # the agent kept running on a token no re-auth could ever replace, which is
  # the exact silent shape this block exists to kill.
  #
  # DIVE-3455: "announced" meant announced TO JOURNALD. `agent list`'s health rail
  # and selfcheck_cred_reached_agent both read ~/.5dive-cred-seed-failed and
  # NEITHER reads journald, so this branch stayed exactly as invisible as the bug
  # DIVE-3442 fixed. Grade the FILE, not the stderr string — the stderr line was
  # already there and the seat was still rendered healthy.
  BC_AGY="$AGY_HOME/.5dive-cred-seed-failed"
  rm -f "$BC_AGY"   # precondition, not decoration: a leftover from an earlier arm
                    # would satisfy the assertion below without the code doing a thing
  check "agy: no stale breadcrumb going in (the arm below is not pre-satisfied)" \
        "$( [[ -e "$BC_AGY" ]] && echo yes )" ""
  chmod 0000 "$AGY_SHARED"
  out=$(run_block "$AGY_BLOCK" TYPE=antigravity HOME="$AGY_HOME" \
          PROFILE_STATE_DIR="$PROFILE" WORKDIR="$TMP")
  check "agy: stale-local case keeps the local token" \
        "$(cat "$LOCAL_AGY")" "ya29.rotated-agy-token"
  has "$out" 'may be STALE' \
      "agy: present-local + unreadable-shared is announced, not silent"
  check "agy: stale-local case leaves the breadcrumb the health rail reads" \
        "$( [[ -s "$BC_AGY" ]] && echo yes )" "yes"
  has "$(cat "$BC_AGY" 2>/dev/null)" 'may be STALE' \
      "agy: breadcrumb names the STALE fault, not just that something went wrong"
  # STALE and UNAUTHENTICATED are different faults with different repairs (this
  # seat is running; the other cannot start), and collapsing them is the failure
  # mode cred_seed_why exists to prevent.
  if grep -q 'UNAUTHENTICATED' "$BC_AGY" 2>/dev/null; then
    echo "FAIL: agy: stale breadcrumb collapses STALE into UNAUTHENTICATED"; fail=1
  else
    echo "ok: agy: stale breadcrumb does not claim the seat is UNAUTHENTICATED"
  fi
  chmod 0644 "$AGY_SHARED"
  # ...and it must not outlive the fault: a breadcrumb nobody clears turns into a
  # permanent red on a seat that is now seeding fine.
  sleep 1
  printf 'ya29.recovered-agy-token\n' > "$AGY_SHARED"
  run_block "$AGY_BLOCK" TYPE=antigravity HOME="$AGY_HOME" \
    PROFILE_STATE_DIR="$PROFILE" WORKDIR="$TMP" >/dev/null
  check "agy: a successful re-seed clears the stale breadcrumb" \
        "$( [[ -e "$BC_AGY" ]] && echo yes )" ""

  # ...and an UNTRAVERSABLE profile dir must not read as "no credential" —
  # unknown has to fail toward the alarm, never toward a false all-clear.
  chmod 0000 "$(dirname "$AGY_SHARED")"
  out=$(run_block "$AGY_BLOCK" TYPE=antigravity HOME="$AGY_HOME" \
          PROFILE_STATE_DIR="$PROFILE" WORKDIR="$TMP")
  has "$out" 'ERROR: antigravity credential' \
      "agy: untraversable profile dir alarms rather than reporting absence"
  if grep -q 'has no credential' <<<"$out"; then
    echo "FAIL: agy: untraversable dir was misreported as 'no credential'"; fail=1
  else
    echo "ok: agy: untraversable dir not misreported as absence"
  fi
  chmod 0755 "$(dirname "$AGY_SHARED")"
fi

# A genuinely ABSENT credential is a different fault with a different fix, and
# must not be dressed up as a perms alarm.
ABSENT_PROFILE="$TMP/profile-absent"; mkdir -p "$ABSENT_PROFILE/.gemini/antigravity-cli"
ABSENT_HOME="$TMP/home-absent"; mkdir -p "$ABSENT_HOME"
out=$(run_block "$AGY_BLOCK" TYPE=antigravity HOME="$ABSENT_HOME" \
        PROFILE_STATE_DIR="$ABSENT_PROFILE" WORKDIR="$TMP")
has "$out" 'has no credential' "agy: absent credential reported as absent"
if grep -q 'ERROR: antigravity credential' <<<"$out"; then
  echo "FAIL: agy: absent credential raised a perms alarm"; fail=1
else
  echo "ok: agy: absent credential does not raise a perms alarm"
fi

# ---------- openclaw ----------
OC_BLOCK="$(extract_block openclaw)"
[[ -n "$OC_BLOCK" ]] || { echo "FAIL: could not extract openclaw block"; exit 1; }
assert_no_missing_fn "openclaw block" "$OC_BLOCK"

PROFILE_OC="$TMP/profile-oc"
# DIVE-3489: the credential this block must seed is the sqlite auth STORE.
# openclaw does not read auth-profiles.json at all, so seeding the JSON left the
# agent booting UNAUTHENTICATED while this block reported cred_seed_ok. The
# assertion is unchanged in intent — the credential reaches the seat on a plain
# read with no sudo — only the file that IS the credential moved.
OC_SHARED="$PROFILE_OC/.openclaw/agents/main/agent/openclaw-agent.sqlite"
OC_SHARED_JSON="$PROFILE_OC/.openclaw/agents/main/agent/auth-profiles.json"
mkdir -p "$(dirname "$OC_SHARED")"
printf '{"token":"oc-valid"}\n' > "$OC_SHARED"
printf '{"token":"oc-legacy"}\n' > "$OC_SHARED_JSON"
OC_HOME="$TMP/home-oc"; mkdir -p "$OC_HOME"

out=$(run_block "$OC_BLOCK" TYPE=openclaw HOME="$OC_HOME" \
        PROFILE_STATE_DIR="$PROFILE_OC" WORKDIR="$TMP")
LOCAL_OC="$OC_HOME/.openclaw/agents/main/agent/openclaw-agent.sqlite"
check "openclaw: auth store seeded with sudo unavailable" \
      "$( [[ -s "$LOCAL_OC" ]] && cat "$LOCAL_OC" )" '{"token":"oc-valid"}'
check "openclaw: legacy auth-profiles.json still carried alongside the store" \
      "$( [[ -s "$OC_HOME/.openclaw/agents/main/agent/auth-profiles.json" ]] && cat "$OC_HOME/.openclaw/agents/main/agent/auth-profiles.json" )" \
      '{"token":"oc-legacy"}'

if [[ $EUID -ne 0 ]]; then
  chmod 0000 "$OC_SHARED"
  OC_HOME2="$TMP/home-oc-2"; mkdir -p "$OC_HOME2"
  out=$(run_block "$OC_BLOCK" TYPE=openclaw HOME="$OC_HOME2" \
          PROFILE_STATE_DIR="$PROFILE_OC" WORKDIR="$TMP")
  has "$out" 'ERROR: openclaw credential EXISTS' \
      "openclaw: unreadable-but-present credential is announced, not silent"
  chmod 0644 "$OC_SHARED"
fi

# ---------- openclaw 2026.10.x: the key is in the state db (DIVE-7101) ----------
# On 2026.10.7 the legacy store above never exists: the key is a row of
# ~/.openclaw/state/openclaw.sqlite. The boot seed has to carry that row, and a
# seat left with no key in EITHER layout must leave the breadcrumb that turns
# `agent list` and `auth status --agent` from ok to degraded/stale. Before this,
# the absent case printed one journal line and left no breadcrumb at all.
oc_state() { # <db> <with-key 0|1> — openclaw's config_machine_state, WAL
  mkdir -p "$(dirname "$1")"
  python3 -I - "$1" "$2" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1]); c.execute("PRAGMA journal_mode=WAL")
c.execute("CREATE TABLE config_machine_state (state_key TEXT NOT NULL PRIMARY KEY, value_json TEXT NOT NULL, updated_at_ms INTEGER NOT NULL) STRICT")
c.execute("INSERT INTO config_machine_state VALUES ('config.lastTouchedAt', '\"x\"', 1)")
if sys.argv[2] == "1":
    c.execute("INSERT INTO config_machine_state VALUES ('authProfiles.store', '{\"version\":1,\"profiles\":{\"openrouter:manual\":{\"type\":\"api_key\",\"provider\":\"openrouter\",\"key\":\"sk-or-test-7101\"}}}', 3)")
c.commit(); c.close()
PY
}
oc_has_key() { python3 -I -c 'import sqlite3,sys; r=sqlite3.connect(sys.argv[1]).execute("SELECT value_json FROM config_machine_state WHERE state_key=?",("authProfiles.store",)).fetchone(); print("yes" if r and "openrouter:manual" in r[0] else "no")' "$1" 2>/dev/null || echo no; }

P7101="$TMP/profile-oc7101"
oc_state "$P7101/.openclaw/state/openclaw.sqlite" 1
H7101="$TMP/home-oc7101"; mkdir -p "$H7101"
out=$(run_block "$OC_BLOCK" TYPE=openclaw HOME="$H7101" NAME=theo PROFILE=theo-or \
        PROFILE_STATE_DIR="$P7101" WORKDIR="$TMP")
check "openclaw 2026.10.x: the state-db key reaches the seat with sudo unavailable" \
      "$(oc_has_key "$H7101/.openclaw/state/openclaw.sqlite")" "yes"
check "openclaw 2026.10.x: a carried key leaves no breadcrumb" \
      "$( [[ -e "$H7101/.5dive-cred-seed-failed" ]] && echo present || echo absent )" "absent"
check "openclaw 2026.10.x: no misleading legacy-path 'boot unauthenticated' line" \
      "$(grep -c 'will boot unauthenticated' <<<"$out")" "0"

# A second boot over the seat's own (now live) db re-carries without clobbering.
out=$(run_block "$OC_BLOCK" TYPE=openclaw HOME="$H7101" NAME=theo PROFILE=theo-or \
        PROFILE_STATE_DIR="$P7101" WORKDIR="$TMP")
check "openclaw 2026.10.x: a re-boot over a live seat db keeps the key" \
      "$(oc_has_key "$H7101/.openclaw/state/openclaw.sqlite")" "yes"

# The account holds no key (openclaw ran there, nobody pasted one): not ok.
P7101N="$TMP/profile-oc7101-nokey"
oc_state "$P7101N/.openclaw/state/openclaw.sqlite" 0
H7101N="$TMP/home-oc7101-nokey"; mkdir -p "$H7101N"
out=$(run_block "$OC_BLOCK" TYPE=openclaw HOME="$H7101N" NAME=theo PROFILE=theo-or \
        PROFILE_STATE_DIR="$P7101N" WORKDIR="$TMP")
has "$(cat "$H7101N/.5dive-cred-seed-failed" 2>/dev/null)" "has no API key: its account holds none" \
    "openclaw: a seat whose account holds no key leaves the breadcrumb (was: silent, read ok)"

# No key anywhere at all (fresh account dir, nothing written): the same verdict.
H7101E="$TMP/home-oc7101-empty"; mkdir -p "$H7101E" "$TMP/profile-oc7101-empty"
out=$(run_block "$OC_BLOCK" TYPE=openclaw HOME="$H7101E" NAME=theo \
        PROFILE_STATE_DIR="$TMP/profile-oc7101-empty" WORKDIR="$TMP")
has "$(cat "$H7101E/.5dive-cred-seed-failed" 2>/dev/null)" "has no API key" \
    "openclaw: no key in any layout leaves the breadcrumb"

if [[ $EUID -ne 0 ]]; then
  chmod 0000 "$P7101/.openclaw/state/openclaw.sqlite"
  H7101U="$TMP/home-oc7101-unread"; mkdir -p "$H7101U"
  out=$(run_block "$OC_BLOCK" TYPE=openclaw HOME="$H7101U" NAME=theo PROFILE=theo-or \
          PROFILE_STATE_DIR="$P7101" WORKDIR="$TMP")
  has "$(cat "$H7101U/.5dive-cred-seed-failed" 2>/dev/null)" "is not readable by" \
      "openclaw: an unreadable account key store is named as a perms fault, with the root fix"
  has "$(cat "$H7101U/.5dive-cred-seed-failed" 2>/dev/null)" "sudo 5dive agent restart theo" \
      "openclaw: the breadcrumb names the command that pushes the key in as root"
  chmod 0644 "$P7101/.openclaw/state/openclaw.sqlite"
fi

# ---------- DIVE-8195: a clean start clears the stale breadcrumb ----------
# teal-fox 2026-11-11: the nightly booted an antigravity seat on an unreadable
# token (breadcrumb: STALE), a root restart fixed the perms, and doctor/`auth
# status` still said STALE, because the start that fixed it re-copied nothing
# (chmod moves no mtime) and only a re-copy cleared the file. B is that exact
# sequence driven through the shipped block; C1/C2 are the negative controls:
# a token that is still NEWER than the seat's copy keeps the breadcrumb.
if [[ $EUID -ne 0 ]]; then
  for t in antigravity openclaw; do
    case "$t" in
      antigravity) BLK="$AGY_BLOCK"; P8="$TMP/profile-8195-agy"; SH8="$P8/.gemini/antigravity-cli/antigravity-oauth-token"
                   LOC_REL=".gemini/antigravity-cli/antigravity-oauth-token" ;;
      openclaw)    BLK="$OC_BLOCK";  P8="$TMP/profile-8195-oc";  SH8="$P8/.openclaw/agents/main/agent/openclaw-agent.sqlite"
                   LOC_REL=".openclaw/agents/main/agent/openclaw-agent.sqlite" ;;
    esac
    H8="$TMP/home-8195-$t"; BC8="$H8/.5dive-cred-seed-failed"
    mkdir -p "$(dirname "$SH8")" "$H8"
    printf 'tok-8195-%s\n' "$t" > "$SH8"
    run8() { run_block "$BLK" TYPE="$t" HOME="$H8" NAME="s8195" PROFILE_STATE_DIR="$P8" WORKDIR="$TMP" "$@"; }
    run8 >/dev/null                                   # first boot: seeds the seat's copy
    check "$t 8195 precondition: the seat holds a current copy, no breadcrumb" \
          "$( [[ -s "$H8/$LOC_REL" && ! -e "$BC8" ]] && echo yes )" yes
    chmod 0000 "$SH8"                                 # the nightly's 0600, no seat ACL
    run8 >/dev/null
    check "$t 8195 precondition: the unreadable boot leaves the STALE breadcrumb" \
          "$(grep -c 'may be STALE' "$BC8" 2>/dev/null)" 1
    chmod 0644 "$SH8"                                 # root restart fixed perms; mtime unchanged
    out=$(run8)
    check "$t 8195 B: perms fixed + local copy current -> the next start clears the breadcrumb" \
          "$( [[ -e "$BC8" ]] && echo present || echo absent )" absent
    check "$t 8195 B: and that start prints no ERROR line" "$(grep -c '^ERROR' <<<"$out")" 0

    # C1: the shared token is NEWER than the seat's copy and unreadable.
    sleep 1; printf 'tok-8195-%s-rotated\n' "$t" > "$SH8"; chmod 0000 "$SH8"
    run8 >/dev/null
    check "$t 8195 C1: newer + unreadable shared token keeps the STALE breadcrumb" \
          "$(grep -c 'may be STALE' "$BC8" 2>/dev/null)" 1
    # C2: the shared token is NEWER and READABLE, but this start's copy fails.
    # The readable branch must not wipe the copy failure's breadcrumb.
    chmod 0644 "$SH8"; rm -f "$BC8"
    mkdir -p "$TMP/bin-mktemp-fails"; printf '#!/bin/sh\nexit 1\n' > "$TMP/bin-mktemp-fails/mktemp"
    cp "$TMP/bin/sudo" "$TMP/bin-mktemp-fails/sudo"; chmod +x "$TMP/bin-mktemp-fails/"*
    env PATH="$TMP/bin-mktemp-fails:$TMP/bin:$PATH" TYPE="$t" HOME="$H8" NAME=s8195 \
        PROFILE_STATE_DIR="$P8" WORKDIR="$TMP" bash -c "set -uo pipefail
$HELPER
$BLK" >/dev/null 2>&1
    check "$t 8195 C2: newer + readable but the copy failed -> breadcrumb kept" \
          "$( [[ -s "$BC8" ]] && echo present || echo absent )" present
    check "$t 8195 C2: the seat still holds its OLD copy (the copy really failed)" \
          "$(cat "$H8/$LOC_REL")" "tok-8195-$t"
    # ...and once a start does copy it, the breadcrumb goes (no permanent red).
    run8 >/dev/null
    check "$t 8195: the next good copy clears it" \
          "$( [[ -e "$BC8" ]] && echo present || echo absent )" absent
  done
else
  echo "SKIP: DIVE-8195 B/C arms need a non-root uid (root reads a 0000 file)"
fi

# ---------- guard: no seed block may be sudo-ONLY again ----------
# Every credential seed must attempt a plain read before falling back to sudo.
# Catches a future block (or a revert) that reintroduces the DIVE-1900 shape.
for guard in 'antigravity' 'openclaw' 'grok' 'hermes'; do
  blk="$(extract_block "$guard")"
  if [[ -z "$blk" ]]; then
    echo "FAIL: could not extract $guard seed block"; fail=1; continue
  fi
  if grep -qE '^[[:space:]]*if[[:space:]]+sudo -n test -e' <<<"$blk"; then
    echo "FAIL: $guard seed block still gates on a bare 'sudo -n test -e' (DIVE-1900 regression)"
    fail=1
  else
    echo "ok: $guard seed block does not gate solely on sudo"
  fi
done

exit $fail
