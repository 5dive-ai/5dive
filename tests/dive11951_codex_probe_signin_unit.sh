#!/usr/bin/env bash
# DIVE-11951 — two faults that kept Codex seats on a retired model or a dead sign-in.
#   A. the live probe, through REAL sudo (a faithful `sudo -i` stand-in where sudo
#      asks for a password), not the FIVEDIVE_MODEL_PROBE_CMD seam: a model that
#      answers passes, one that does not fails; the claude and quota probes share it;
#   B. a seat on a retired gpt-5.6 id moves through that same path;
#   C. `account rename` moves the start file too; a leftover is repaired and the new
#      sign-in reaches the seat; a seat whose records agree is not written;
#   D. a sign-in a probe was refused on reads dead until the seat holds another one.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
TMP=$(mktemp -d)
trap 'rc=$?; rm -rf "${TMP:?}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.." || exit 1
pass=0; failn=0
okt() { pass=$((pass+1)); printf 'ok   %s\n' "$1"; }
no()  { failn=$((failn+1)); printf 'FAIL %s\n' "$1"; }
is()  { [[ "$2" == "$3" ]] && okt "$1" || no "$1 (got '$2', want '$3')"; }

export STATE_DIR="$TMP/state"; mkdir -p "$STATE_DIR"
# shellcheck disable=SC1090
for f in header lib/error_codes lib/output lib/validation lib/models lib/registry lib/seat_refusal \
         lib/codex_login_sync lib/agent_env cmd_auth cmd_account cmd_agent_create; do source "src/$f.sh"; done
set +eu
for fn in cmd_agent_retire_codex_models _codex_model_probe _codex_seat_login_probe _codex_toml_top_key write_runtime_model; do
  eval "$(sed -n "/^$fn()/,/^}/p" src/cmd_agent.sh)"
done
for fn in _hb_quota_probe_run _hb_quota_probe_run_codex; do eval "$(sed -n "/^$fn()/,/^}/p" src/cmd_heartbeat.sh)"; done
STATE_DIR="$TMP/state"
ENV_DIR="$STATE_DIR/agents.d"; AUTH_PROFILES_DIR="$STATE_DIR/auth-profiles"; REGISTRY="$STATE_DIR/agents.json"
export AGENT_HOME_ROOT="$TMP/home" FIVEDIVE_CLS_ANY_USER=1 FIVEDIVE_CLS_LOCK="$TMP/lock" FIVEDIVE_DEFAULT_CRED_HOME="$TMP/claude"
export CODEX_REFUSED_DIR="$TMP/refused"
_sp_env_dir() { printf '%s' "$ENV_DIR"; }; _sp_profiles_dir() { printf '%s' "$AUTH_PROFILES_DIR"; }
mkdir -p "$ENV_DIR" "$AUTH_PROFILES_DIR" "$TMP/claude"
unset FIVEDIVE_MODEL_PROBE_CMD
require_root() { :; }; ensure_state() { :; }; warn() { :; }; step() { :; }; ok() { :; }
audit_log() { printf '%s\n' "$*" >>"$TMP/audit"; }; systemctl() { :; }
registry_read() { cat "$REGISTRY"; }
registry_write() { local t; t=$(mktemp -p "$TMP"); cat >"$t"; mv "$t" "$REGISTRY"; }
getent() { if [[ "${2:-}" == agent-* ]]; then echo "$2:x:1:1::/:/bin/sh"; else command getent "$@"; fi; }
_hb_quota_probe_seat_user() { printf 'agent-%s' "$1"; }

# Every run-as is this user; the rest of the sudo call is the shipped one.
ME=$(id -un)
if command sudo -n true 2>/dev/null; then
  echo "sudo: real"
  sudo() {
    local a=() u=0 x
    for x in "$@"; do
      if (( u )); then a+=("$ME"); u=0; continue; fi
      [[ "$x" == -u ]] && u=1
      a+=("$x")
    done
    command sudo -n "${a[@]}"
  }
else
  echo "sudo: stand-in (escapes like sudo -i)"
  sudo() {
    local login=0 c="" x i ch
    while [[ "$1" == -* ]]; do case "$1" in -u) shift ;; -i) login=1 ;; esac; shift; done
    (( login )) || { "$@"; return; }
    for x in "$@"; do
      for (( i=0; i<${#x}; i++ )); do
        ch="${x:i:1}"
        [[ "$ch" == [A-Za-z0-9_\$-] ]] && c+="$ch" || c+="\\$ch"
      done
      c+=" "
    done
    bash -lc "$c"
  }
fi

# A Codex that answers only for the models in $TMP/models, unless $TMP/dead or $TMP/wall.
cat >"$TMP/codex" <<P
#!/usr/bin/env bash
o=""; m="default"; last=""
while (( \$# )); do case "\$1" in -o) o="\$2"; shift ;; -m) m="\$2"; shift ;; esac; last="\$1"; shift; done
echo "user"; echo "\$last"
if [ -e "$TMP/dead" ]; then
  echo "ERROR: Your access token could not be refreshed because your refresh token was revoked. Please log out and sign in again."; exit 1
fi
if [ -e "$TMP/wall" ]; then echo "ERROR: You've hit your usage limit."; exit 1; fi
grep -qxF "\$m" "$TMP/models" || { echo "ERROR: model \$m is not supported"; exit 1; }
printf '%s' "\${last##* }" >"\$o"
P
chmod 755 "$TMP" "$TMP/codex"; TYPE_BIN[codex]="$TMP/codex"
printf 'default\ngpt-6.1-terra\ngpt-6.2-sol\n' >"$TMP/models"
login() { mkdir -p "$(dirname "$1")"; jq -n --arg r "$2" --arg l "$3" '{auth_mode:"chatgpt",tokens:{access_token:"fixture",refresh_token:$r,account_id:"acct"},last_refresh:$l}' >"$1"; }
sa() { printf '%s/agent-%s/.codex/auth.json' "$AGENT_HOME_ROOT" "$1"; }
seat() { # name registry-account start-file-account link-account model
  login "$(sa "$1")" old-token 2026-12-20T03:00:00Z
  printf 'model = "%s"\n' "$5" >"$AGENT_HOME_ROOT/agent-$1/.codex/config.toml"
  printf 'AGENT_NAME=%s\nAGENT_TYPE=codex\nAGENT_AUTH_PROFILE=%s\nAGENT_ISOLATION=standard\n' "$1" "$3" >"$ENV_DIR/$1.env"
  ln -sfn "$AUTH_PROFILES_DIR/$4/combined.env" "$ENV_DIR/$1-auth.env"
  [[ -s "$REGISTRY" ]] || echo '{"agents":{}}' >"$REGISTRY"
  jq --arg n "$1" --arg p "$2" '.agents[$n]={type:"codex",authProfile:$p}' "$REGISTRY" | registry_write
}
acct() { login "$AUTH_PROFILES_DIR/$1/codex/auth.json" "$2" "$3"; : >"$AUTH_PROFILES_DIR/$1/combined.env"; }
envp() { sed -n 's/^AGENT_AUTH_PROFILE=//p' "$ENV_DIR/$1.env"; }
model() { _codex_toml_top_key "$AGENT_HOME_ROOT/agent-$1/.codex/config.toml" model; }

echo "== A. the probe =="
acct codex old-token 2026-12-20T03:00:00Z
seat q codex codex codex gpt-5.6-terra
_codex_model_probe q gpt-6.2-sol codex && okt "A1 a model that answers passes" || no "A1 a model that answers passes"
_codex_model_probe q gpt-0-none codex && no "A2 a model that does not answer fails" || okt "A2 a model that does not answer fails"
[[ "${_CODEX_PROBE_WHY:-}" == *"gpt-0-none is not supported"* ]] && okt "A3 the refusal text is kept for the log" || no "A3 why='${_CODEX_PROBE_WHY:-}'"
_HB_QUOTA_PROBE_SENTINEL=QSENT _HB_QUOTA_PROBE_TIMEOUT_SEC=60
[[ "$(_hb_quota_probe_run_codex q codex)" == *QSENT* ]] && okt "A4 the Codex limit probe reads the reply" || no "A4 the Codex limit probe reads the reply"
# shellcheck disable=SC2016
printf '#!/bin/sh\nfor a; do l="$a"; done; echo "${l##* }"\n' >"$TMP/claude-cli"; chmod 755 "$TMP/claude-cli"
TYPE_BIN[claude]="$TMP/claude-cli"
[[ "$(_hb_quota_probe_run codex)" == *QSENT* ]] && okt "A5 the Claude limit probe still answers" || no "A5 the Claude limit probe still answers"
TYPE_PROBE[claude]="echo Not logged in"; auth_probe_one claude; is "A6 the Claude sign-in probe: refused is stale" "$?" 1
TYPE_PROBE[claude]="echo Pong"; auth_probe_one claude; is "A7 and an answer is ok" "$?" 0
is "A8 the probe starts in the home of the user it runs as" "$(auth_probe_output claude "" 30 'pwd' | tail -n1)" "$(cd ~ && pwd)"

echo "== B. the retired model =="
seat nope codex codex codex gpt-5.6-sol; printf 'default\ngpt-6.1-terra\n' >"$TMP/models"
cmd_agent_retire_codex_models 2>"$TMP/moves"
is "B1 gpt-5.6-terra moves" "$(model q)" gpt-6.1-terra
is "B2 a seat whose new model does not answer stays" "$(model nope)" gpt-5.6-sol
grep -q 'kept: nope .*did not answer: ERROR: model gpt-6.2-sol is not supported' "$TMP/moves" && okt "B3 the log says why it stayed" || no "B3 $(cat "$TMP/moves")"

echo "== C. the start file =="
# A second box, so nothing from A and B is on it.
ENV_DIR="$TMP/box2/agents.d"; AUTH_PROFILES_DIR="$TMP/box2/auth-profiles"; REGISTRY="$TMP/box2/agents.json"
mkdir -p "$ENV_DIR" "$AUTH_PROFILES_DIR"
acct elm old-token 2026-12-20T03:00:00Z
seat elm elm elm elm gpt-6.1-terra
( cmd_account_rename elm codex ) >/dev/null 2>&1
is "C0 the rename went through" "$(jq -r .agents.elm.authProfile "$REGISTRY")" codex
is "C1 rename: the start file names the new account" "$(envp elm)" codex
is "C2 and keeps its other lines" "$(grep -vc AGENT_AUTH_PROFILE "$ENV_DIR/elm.env")" 3
# The state an older rename left: registry and link on codex, start file on elm.
seat elm codex elm codex gpt-6.1-terra
seat agree codex codex codex gpt-6.1-terra
seat twolive codex other other gpt-6.1-terra; acct other x 2026-12-01T00:00:00Z
acct codex new-token 2026-12-21T11:15:00Z
before=$(stat -c '%i %Y' "$ENV_DIR/agree.env")
codex_login_sync >/dev/null
is "C3 control: before the repair the new sign-in misses the seat" "$(jq -r .tokens.refresh_token "$(sa elm)")" old-token
is "C4 the leftover is repaired and said" "$(agent_profile_env_repair 2>&1)" "repaired: elm start file elm -> codex"
codex_login_sync >/dev/null
is "C5 the new sign-in reaches the seat" "$(jq -r .tokens.refresh_token "$(sa elm)")" new-token
is "C6 control: a seat whose records agree is not written" "$(stat -c '%i %Y' "$ENV_DIR/agree.env")" "$before"
is "C7 two live accounts: not guessed" "$(envp twolive)" other
[[ "$(agent_profile_drift twolive codex)" == 'registry=codex env=other link=other' ]] && okt "C8 and reported" || no "C8 not reported"
is "C9 a second pass changes nothing" "$(agent_profile_env_repair 2>&1)" ""

echo "== D. a refused sign-in on an idle seat =="
seat_started_epoch() { echo 0; }
state() { local s; s=$(agent_auth_health codex codex "$1"); echo "${s%%|*}"; }
is "D1 before the probe the idle seat reads ok" "$(state agree)" ok
touch "$TMP/wall"; _codex_seat_login_probe agree codex; rm -f "$TMP/wall"
is "D2 a usage limit is not a dead sign-in" "$(state agree)" ok
touch "$TMP/dead"; _codex_seat_login_probe agree codex; rm -f "$TMP/dead"
is "D3 refused in a probe: no longer ok" "$(state agree)" refused
[[ "$(seat_turn_trouble agree)" == refused*"Codex sign-in expired or was revoked"*"Sign in again"* ]] && okt "D4 with the plain reason" || no "D4 $(seat_turn_trouble agree)"
is "D5 control: another seat on the account still reads ok" "$(state elm)" ok
cat >"$TMP/list.py" <<'P'
import datetime as dt, os, re, sys
home_root = os.environ["AGENT_HOME_ROOT"]
def read_bytes(p):
    try:
        with open(p, "rb") as fh:
            return fh.read()
    except OSError:
        return None
def read_text(p):
    raw = read_bytes(p)
    return None if raw is None else raw.decode()
src = open("src/cmd_agent.sh", encoding="utf-8").read()
m = re.search(r"^def codex_probe_refused.*?(?=^def )", src, re.M | re.S)
exec(m.group(0) if m else "def codex_probe_refused(n): return None")
print("refused" if codex_probe_refused(sys.argv[1]) else "ok")
P
lst() { python3 "$TMP/list.py" "$1"; }
is "D6 agent list reads the same" "$(lst agree) $(lst elm)" "refused ok"
login "$(sa agree)" newer-token 2026-12-22T00:00:00Z
is "D7 a new sign-in clears it with no second probe" "$(state agree) $(lst agree)" "ok ok"
touch "$TMP/dead"; _hb_quota_probe_run_codex agree codex >/dev/null; rm -f "$TMP/dead"
is "D8 the limit probe records a refusal too" "$(state agree)" refused
_codex_seat_login_probe agree codex
is "D9 a probe that answers clears it" "$(state agree)" ok

printf '\n%d passed, %d failed\n' "$pass" "$failn"
(( failn == 0 ))
