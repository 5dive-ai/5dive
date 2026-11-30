#!/usr/bin/env bash
# DIVE-9633 unit: an OpenAI API key runs the Codex agents on an account.
#
# The defect: `account set <n> --type=codex --api-key=-` wrote OPENAI_API_KEY
# into the account's combined.env. Codex never signs in from that variable (it
# reads $CODEX_HOME/auth.json, auth_mode "apikey", and with only the variable it
# shows its sign-in menu), so every seat on the account booted signed out.
#
# WHAT IS ASSERTED (against the shipped code, sourced or extracted)
#   K1-K3  the key lands as the account's Codex login: Codex's own writer (key on
#          stdin, never argv), or the same two-field JSON when Codex is missing;
#          nothing in combined.env
#   K4     --provider=openai is the same write
#   K5     the codex seats on the account restart; parked, other-type and
#          other-account seats do not
#   K6     the replace guard refuses a second write, --replace goes through and
#          is audited as provider=openai, never the key; a ChatGPT login on the
#          account is replaced only with --replace too
#   K7     `account list --json`: types has "codex", signins.codex.provider is
#          "openai" and no model; a ChatGPT login still reports no provider
#   K8     auth_creds_present / _create_has_login count the account
#   K9     the ChatGPT write-back sync never touches the key login
#   S1-S4  the seat seed (5dive-agent-start, extracted): a new seat gets the key;
#          a seat moved from ChatGPT gets it even when its copy is NEWER than the
#          key; a rotated key reaches the seat; moving back to ChatGPT works
#   M1     mutation: without the DIVE-9633 re-seed rule, S2 goes red
#
#   bash tests/dive9633_codex_openai_key_unit.sh   (no root, no network)
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
TMP=""
trap 'rc=$?; [[ -n "$TMP" ]] && rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
command -v jq >/dev/null 2>&1 || { echo "FAIL - jq missing: arms NOT REACHED"; exit 1; }
TMP="$(mktemp -d)"

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n' "$1"; }
eq_t()  { if [[ "$2" == "$3" ]]; then ok_t "$1"; else bad_t "$1 (expected '$2', got '$3')"; fi; }

for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh lib/models.sh \
         lib/agent_setup.sh lib/state.sh lib/audit.sh lib/registry.sh lib/actor.sh \
         lib/codex_login_sync.sh cmd_agent_create.sh cmd_auth.sh cmd_account.sh; do
  # shellcheck source=/dev/null
  source "src/$f"
done
set +e
STATE_DIR="$TMP"; JSON_MODE=0
export AUTH_PROFILES_DIR="$TMP/profiles" ENV_DIR="$TMP/agents.d" AGENT_HOME_ROOT="$TMP/home"
export FIVEDIVE_DEFAULT_CRED_HOME="$TMP/claude" FIVEDIVE_CLS_ANY_USER=1 FIVEDIVE_CLS_LOCK="$TMP/cls.lock"
mkdir -p "$AUTH_PROFILES_DIR" "$ENV_DIR" "$AGENT_HOME_ROOT" "$FIVEDIVE_DEFAULT_CRED_HOME"

# --- The box, stubbed out ----------------------------------------------------
require_root()  { :; }
chown()         { :; }
# Like a CI runner, the harness has no claude user: an install owned by claude
# fails (profile_type_dir swallows it), so the code must make the dir itself.
install()       { [[ " $* " == *" claude "* ]] && return 1; command install "$@"; }
step()          { :; }
warn()          { :; }
_self_account_eligible() { return 1; }
REGISTRY="$TMP/registry.json"
cat > "$REGISTRY" <<'JSON'
{"agents":{
 "ann":{"type":"codex","authProfile":"client-openai"},
 "bob":{"type":"codex","authProfile":"client-openai","desiredState":"running"},
 "cat":{"type":"codex","authProfile":"client-openai","desiredState":"stopped"},
 "dan":{"type":"claude","authProfile":"client-openai"},
 "eve":{"type":"codex","authProfile":"elsewhere"}}}
JSON
registry_read() { cat "$REGISTRY"; }
SYSCTL="$TMP/sysctl"; : > "$SYSCTL"
systemctl()     { printf '%s\n' "$*" >> "$SYSCTL"; }
unit()          { printf 'restart 5dive-agent@%s.service' "$1"; }
AUDIT="$TMP/audit"; : > "$AUDIT"
audit_log()     { printf '%s\n' "$*" >> "$AUDIT"; }
# `sudo -u claude -i env CODEX_HOME=<dir> <codex> login --with-api-key`: run it
# as this user (the harness has no claude user).
sudo() { [[ "$1" == -u ]] && shift 3; "$@"; }

# A stand-in Codex whose `login --with-api-key` writes what codex-cli 0.153.3
# writes (measured on poke-two with a fake key: exactly these two fields), and
# logs its argv so the key's absence from it is graded.
FAKE="$TMP/bin/codex"; mkdir -p "$TMP/bin"
cat > "$FAKE" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FAKE_ARGV_LOG:?}"
[[ "$1 $2" == "login --with-api-key" ]] || exit 2
jq -Rs '{auth_mode: "apikey", OPENAI_API_KEY: .}' > "$CODEX_HOME/auth.json"
SH
chmod +x "$FAKE"
export FAKE_ARGV_LOG="$TMP/argv"; : > "$FAKE_ARGV_LOG"

K1='sk-fixture-openai-key-one-0001'
K2='sk-fixture-openai-key-two-0002'
PA="$AUTH_PROFILES_DIR/client-openai"
authf() { printf '%s/%s/codex/auth.json' "$AUTH_PROFILES_DIR" "$1"; }
mode_key() { jq -r '[.auth_mode, .OPENAI_API_KEY, (keys | join(","))] | join("|")' "$1" 2>/dev/null; }
run_in() { local k="$1"; shift; ( printf '%s' "$k" | "$@" ) >"$TMP/out" 2>"$TMP/err"; printf '%s' "$?"; }
chatgpt_login() {   # <file> <refresh> <last_refresh> — a ChatGPT login, the shape DIVE-7724 grades
  mkdir -p "$(dirname "$1")"
  jq -n --arg rt "$2" --arg lr "$3" \
    '{auth_mode:"chatgpt", OPENAI_API_KEY:null, tokens:{id_token:"x", access_token:("at-"+$rt), refresh_token:$rt, account_id:"acct-1"}, last_refresh:$lr}' > "$1"
}

# --- K1-K3: the key is the account's Codex login -----------------------------
TYPE_BIN[codex]="$FAKE"
RC=$(run_in "$K1" cmd_account_set client-openai --type=codex --api-key=-)
eq_t "K1a account set --type=codex --api-key=- succeeds" "0" "$RC"
eq_t "K1b the account's codex auth.json is an API-key login with the key" "apikey|$K1|OPENAI_API_KEY,auth_mode" "$(mode_key "$(authf client-openai)")"
grep -qx 'login --with-api-key' "$FAKE_ARGV_LOG" \
  && ok_t "K1c it was written by Codex's own login --with-api-key" || bad_t "K1c codex login not called: $(cat "$FAKE_ARGV_LOG")"
grep -qF "$K1" "$FAKE_ARGV_LOG" && bad_t "K2a the key reached Codex's argv" || ok_t "K2a the key never rides argv (stdin only)"
grep -q '^OPENAI_API_KEY=' "$PA/combined.env" 2>/dev/null \
  && bad_t "K2b the key was also written to combined.env (the variable Codex ignores)" \
  || ok_t "K2b combined.env does not carry it (Codex reads auth.json, not the variable)"

TYPE_BIN[codex]="$TMP/bin/not-installed"
RC=$(run_in "$K1" cmd_account_set direct-key --type=codex --api-key=-)
eq_t "K3a with Codex missing the write still succeeds" "0" "$RC"
eq_t "K3b ... and writes the same shape Codex writes" "$(jq -S . "$(authf client-openai)")" "$(jq -S . "$(authf direct-key)" 2>/dev/null)"
# Codex present but wrote something else (an old Codex that kept tokens): the
# direct write wins, never a login the sync would read as ChatGPT.
cat > "$TMP/bin/odd" <<'SH'
#!/usr/bin/env bash
printf '{"auth_mode":"chatgpt","tokens":{"refresh_token":"r","account_id":"a"}}' > "$CODEX_HOME/auth.json"
SH
chmod +x "$TMP/bin/odd"; TYPE_BIN[codex]="$TMP/bin/odd"
RC=$(run_in "$K1" cmd_account_set odd-codex --type=codex --api-key=-)
eq_t "K3c a Codex that writes something else is overwritten with the key login" "0|apikey|$K1|OPENAI_API_KEY,auth_mode" "$RC|$(mode_key "$(authf odd-codex)")"
TYPE_BIN[codex]="$FAKE"

# --- K4: --provider=openai is the same thing -----------------------------------
RC=$(run_in "$K1" cmd_account_set prov-openai --type=codex --provider=openai --api-key=-)
eq_t "K4 --provider=openai writes the same login" "0|apikey|$K1|OPENAI_API_KEY,auth_mode" "$RC|$(mode_key "$(authf prov-openai)")"

# --- K5: restarts ----------------------------------------------------------------
: > "$SYSCTL"
RC=$(run_in "$K2" cmd_account_set client-openai --type=codex --api-key=- --replace)
eq_t "K5 only the running codex seats on the account restart (not parked, not claude, not elsewhere)" \
  "$(unit ann)|$(unit bob)" "$(sort "$SYSCTL" | paste -sd'|')"

# --- K6: the replace guard and the audit row -----------------------------------
eq_t "K6a --replace rotates the key" "0|$K2" "$RC|$(jq -r .OPENAI_API_KEY "$(authf client-openai)")"
grep -q 'profile=client-openai.*type=codex.*provider=openai' "$AUDIT" \
  && ok_t "K6b the replace is audited as provider=openai" || bad_t "K6b audit: $(cat "$AUDIT")"
grep -qF -e "$K1" -e "$K2" "$AUDIT" && bad_t "K6c the audit row carries the key" || ok_t "K6c ... and never the key"
before=$(cksum < "$(authf client-openai)")
RC=$(run_in "$K1" cmd_account_set client-openai --type=codex --api-key=-)
{ [[ "$RC" != 0 ]] && grep -q -- '--replace' "$TMP/err" && [[ "$(cksum < "$(authf client-openai)")" == "$before" ]]; } \
  && ok_t "K6d a second write without --replace is refused and the login is untouched" || bad_t "K6d rc=$RC $(head -2 "$TMP/err")"
mkdir -p "$AUTH_PROFILES_DIR/chatgpt-acct"; : > "$AUTH_PROFILES_DIR/chatgpt-acct/combined.env"
chatgpt_login "$(authf chatgpt-acct)" RT0 2026-11-01T00:00:00Z
RC=$(run_in "$K1" cmd_account_set chatgpt-acct --type=codex --api-key=-)
[[ "$RC" != 0 && "$(jq -r .auth_mode "$(authf chatgpt-acct)")" == chatgpt ]] \
  && ok_t "K6e a ChatGPT login is not replaced by a key without --replace" || bad_t "K6e rc=$RC"

# --- K7: account list ------------------------------------------------------------
JSON_MODE=1
LIST=$(cmd_account_list 2>/dev/null)
row() { jq -c --arg n "$1" '.data[] | select(.name == $n)' <<<"$LIST"; }
eq_t "K7a the key account lists codex among its types" "true" "$(row client-openai | jq -r '.types | index("codex") != null')"
eq_t "K7b signins.codex.provider is openai" "openai" "$(row client-openai | jq -r '.signins.codex.provider')"
eq_t "K7c ... with no model (the owner picks one per agent)" "null" "$(row client-openai | jq -r '.signins.codex.model')"
eq_t "K7d a ChatGPT login still reports no provider" "null|true" \
  "$(row chatgpt-acct | jq -r '[(.signins.codex.provider | tostring), (.types | index("codex") != null)] | join("|")')"
JSON_MODE=0

# --- K8: the account counts as signed in for Codex -------------------------------
auth_creds_present codex client-openai && ok_t "K8a auth_creds_present codex counts the key account" || bad_t "K8a auth_creds_present"
_create_has_login codex client-openai && ok_t "K8b agent create sees a Codex login on it" || bad_t "K8b _create_has_login"

# --- K9: the ChatGPT write-back never touches a key login ------------------------
printf 'AGENT_TYPE=codex\nAGENT_AUTH_PROFILE=client-openai\n' > "$ENV_DIR/ann.env"
chatgpt_login "$AGENT_HOME_ROOT/agent-ann/.codex/auth.json" RT9 2026-11-29T00:00:00Z
normalize_profile_seed_perms client-openai
eq_t "K9 a newer ChatGPT copy on a seat is never synced back over the key" "apikey|$K2" \
  "$(jq -r '[.auth_mode, .OPENAI_API_KEY] | join("|")' "$(authf client-openai)")"

# --- S1-S4: the seat seed ----------------------------------------------------------
START=bin/5dive-agent-start
fn_from() { awk -v m="$2() {" 'substr($0,1,length(m))==m { on=1 } on { print } on && $0 == "}" { exit }' "$1"; }
SEED=$(awk '$0 == "if [[ \"$TYPE\" == \"codex\" ]]; then" { on=1 } on && /# Set <key> = true under \[features\]/ { exit } on { print }' "$START")
SEED+=$'\nfi'
HELPER=""
for f in cred_seed_breadcrumb_path cred_seed_breadcrumb_write cred_seed_failed cred_seed_ok cred_src_readable cred_seed_why; do
  d=$(fn_from "$START" "$f"); [[ -n "$d" ]] || { bad_t "could not extract $f"; exit 1; }; HELPER+="$d"$'\n'
done
grep -q 'SHARED_AUTH' <<<"$SEED" || { bad_t "codex seed block not found in $START"; exit 1; }
seed_seat() {   # <seat> <profile> [seed-block]
  local home="$AGENT_HOME_ROOT/agent-$1"
  mkdir -p "$home"
  env HOME="$home" TYPE=codex PROFILE_STATE_DIR="$AUTH_PROFILES_DIR/$2/codex" \
    bash -c "set -uo pipefail; sudo() { return 1; }; $HELPER ${3:-$SEED}" >/dev/null 2>&1
}
seat_auth() { printf '%s/agent-%s/.codex/auth.json' "$AGENT_HOME_ROOT" "$1"; }

seed_seat newseat client-openai
eq_t "S1 a new seat on the key account seeds the key login" "apikey|$K2" "$(jq -r '[.auth_mode, .OPENAI_API_KEY] | join("|")' "$(seat_auth newseat)")"
# The seat was on ChatGPT and its copy was refreshed AFTER the key was written.
chatgpt_login "$(seat_auth mover)" RT5 2026-11-30T00:00:00Z
touch -d '2026-11-30 12:00' "$(seat_auth mover)"; touch -d '2026-11-30 11:00' "$(authf client-openai)"
cp "$(seat_auth mover)" "$TMP/mover.chatgpt"
seed_seat mover client-openai
eq_t "S2 a seat moved from ChatGPT gets the key even when its old copy is newer" "apikey|$K2" \
  "$(jq -r '[.auth_mode, .OPENAI_API_KEY] | join("|")' "$(seat_auth mover)")"
# Key rotated with an older mtime than the seat's copy (clock skew, restored file).
jq -n --arg k "$K1" '{auth_mode:"apikey", OPENAI_API_KEY:$k}' > "$(authf client-openai)"
touch -d '2026-11-30 10:00' "$(authf client-openai)"
seed_seat mover client-openai
eq_t "S3 a rotated key reaches the seat whatever the mtimes" "$K1" "$(jq -r .OPENAI_API_KEY "$(seat_auth mover)")"
touch -d '2026-11-30 13:00' "$(seat_auth mover)"; before=$(stat -c %Y "$(seat_auth mover)")
seed_seat mover client-openai
eq_t "S3b a seat already on the key is not rewritten" "$before" "$(stat -c %Y "$(seat_auth mover)")"
seed_seat mover chatgpt-acct
eq_t "S4 moved back to a ChatGPT account, the seat gets the ChatGPT login (DIVE-1322 rule)" "chatgpt" "$(jq -r .auth_mode "$(seat_auth mover)")"

# --- M1: without the DIVE-9633 rule, S2 is red --------------------------------------
MUT=$(awk '/# DIVE-9633: an OpenAI API key on the account/ { skip=1 } skip && /^  fi$/ { skip=0; next } !skip { print }' <<<"$SEED")
if [[ "$MUT" == "$SEED" ]] || grep -q 'DIVE-9633' <<<"$MUT"; then
  bad_t "M1 the mutation did not apply"
else
  cp "$TMP/mover.chatgpt" "$(seat_auth mover)"
  jq -n --arg k "$K2" '{auth_mode:"apikey", OPENAI_API_KEY:$k}' > "$(authf client-openai)"
  touch -d '2026-11-30 12:00' "$(seat_auth mover)"; touch -d '2026-11-30 11:00' "$(authf client-openai)"
  seed_seat mover client-openai "$MUT"
  eq_t "M1 mutation: without the rule the moved seat keeps its ChatGPT copy (S2 would be red)" "chatgpt" "$(jq -r .auth_mode "$(seat_auth mover)")"
fi

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
