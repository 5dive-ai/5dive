#!/usr/bin/env bash
# DIVE-12077 — a plugin's command runs with the caller's access.
#
#   S1-S9  the private-folder test: real root-only directories only, by path
#   K1-K6  whose plugin it is comes from the recorded source, never from a name
#   C1-C6  the calling account: sudo's stamp, or nobody
#   D1-D9  the dispatcher, started as root: who the command runs as, what it
#          inherits, and that it is not run at all when nobody can be named
#   P1-P3  `plugin setup` follows the same rule
#   H1-H2  what the heartbeat starts by itself comes only from 5dive's plugin
#   N1-N2  so does the nightly's voice engine step
#   I1-I2  install.sh stages a plugin's file only when the source is 5dive's
#   I3-I6  a CLI released before that question is not asked: staged, no warning
#   L1-L14 the files that run are the recorded source's own
#   R1-R3  REAL root, real runuser: CI, or FIVE_ROOT_ARMS=1 on a throwaway box
# Run: bash tests/plugin_caller_access_unit.sh   (no network)
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
RSUF=""
trap 'rc=$?; rm -rf "${TMP:?}"; [[ -z "$RSUF" ]] || sudo -n rm -rf "/var/lib/5dive-caller-access.${RSUF:?}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.." || exit 2
ROOT="$PWD"; TMP="$(mktemp -d)"
export STATE_DIR="$TMP/state"
# shellcheck source=/dev/null
for f in lib/error_codes lib/output header lib/actor cmd_plugin; do source "src/$f.sh"; done
set +e -o pipefail
require_root() { :; }

pass=0; fail=0
ok_t()  { pass=$((pass+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { fail=$((fail+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }
yes_t() { local n="$1"; shift; if "$@"; then ok_t "$n"; else bad_t "$n" "said no"; fi; }
# "no" is rc 1, said by the function: a missing function (127) is not a no.
no_t()  { local n="$1" r=0; shift; "$@" || r=$?; if (( r == 1 )); then ok_t "$n"; else bad_t "$n" "rc=$r"; fi; }

ME=$(id -un); MYUID=$(id -u); PRIV="$STATE_DIR/private-plugins"
mkdir -p "$STATE_DIR/plugins/enabled" "$PRIV/ours/deep" "$PRIV/loose" "$PRIV/foreign" "$TMP/bin"
ln -s "$PRIV/ours" "$PRIV/linked"

# This run is not root, so `stat` answers root's 755 for every directory it is
# asked about, except the ones a case marks. The file TYPE stays the real one.
# A program first in PATH, not a function: a function of that name here makes
# epipe_corpus_guard_unit count every loop in the tree that reads from stat.
export LOOSE="$PRIV/loose" FOREIGN="$PRIV/foreign"
REAL_PATH="$PATH"; REAL_STAT="$(command -v stat)"; mkdir -p "$TMP/statbin"
cat >"$TMP/statbin/stat" <<STUB
#!/usr/bin/env bash
[[ "\$*" == *'%u %a %F'* ]] || exec "$REAL_STAT" "\$@"
p="\${*: -1}"; kind=\$("$REAL_STAT" -c %F -- "\$p" 2>/dev/null) || exit 1
case "\$p" in "\$LOOSE") echo "0 775 \$kind" ;; "\$FOREIGN") echo "1234 755 \$kind" ;; *) echo "0 755 \$kind" ;; esac
STUB
chmod +x "$TMP/statbin/stat"; PATH="$TMP/statbin:$PATH"

yes_t "S1 a folder only root can write counts"          _plugin_private_source_ok "$PRIV/ours"
no_t  "S2 a group-writable folder does not"             _plugin_private_source_ok "$PRIV/loose"
no_t  "S3 a folder another account owns does not"       _plugin_private_source_ok "$PRIV/foreign"
no_t  "S4 a link does not"                              _plugin_private_source_ok "$PRIV/linked"
no_t  "S5 a path that climbs out does not"              _plugin_private_source_ok "$PRIV/../private-plugins/ours"
no_t  "S6 only directly under it, not deeper"           _plugin_private_source_ok "$PRIV/ours/deep"
no_t  "S7 the same name elsewhere does not"             _plugin_private_source_ok "$TMP/private-plugins/ours"
no_t  "S8 a folder that is not there does not"          _plugin_private_source_ok "$PRIV/absent"
LOOSE="$STATE_DIR"
no_t  "S9 nor when a folder ABOVE it is group-writable" _plugin_private_source_ok "$PRIV/ours"
LOOSE="$PRIV/loose"

# plug <plugin> <marketplace> <verb> — installed, enabled, manifest says official
plug() {
  local d="$STATE_DIR/plugins/cache/$2/$1/1.0.0" ij="$STATE_DIR/plugins/installed.json"
  mkdir -p "$d/bin" "$d/.claude-plugin"
  cat >"$d/bin/$3" <<'ENTRY'
#!/usr/bin/env bash
fd9=closed; [[ -e /proc/$$/fd/9 ]] && fd9=open
echo "uid=$(id -u) home=$HOME secret=${ROOT_ONLY:-none} fd9=$fd9 args=$#:$*" >"${OUTF:-/dev/stdout}"
ENTRY
  chmod -R go+rX "$d"; chmod 755 "$d/bin/$3"
  jq -n --arg p "$1" '{name:$p, version:"1.0.0", fivedive:{contract:"1", setup:{command:"id -u"}, trust:{publisher:"t", review:"official"}}}' \
    >"$d/.claude-plugin/plugin.json"
  ln -sfn "$d" "$STATE_DIR/plugins/enabled/$1@$2"
  [[ -s "$ij" ]] || echo '{}' >"$ij"
  jq --arg k "$1@$2" --arg p "$1" --arg m "$2" --arg v "$3" \
    '.[$k] = {plugin:$p, marketplace:$m, version:"1.0.0", enabled:true, review:"official", capabilities:["verb"], verbs:[{name:$v}]}' \
    "$ij" >"$TMP/ij" && cp "$TMP/ij" "$ij"
}
MK="$STATE_DIR/plugins/marketplaces.json"
jq -n --arg p "$PRIV/ours" --arg l "$TMP/mine" \
  '{"5dive-plugins":{source:"https://github.com/5dive-ai/5dive-plugins.git",kind:"git"},
    private:{source:$p,kind:"local"}, "acme-private":{source:$l,kind:"local"},
    other:{source:"someone/repo",kind:"git"}, claims:{source:"5dive-ai/x",kind:"local"}}' >"$MK"
plug good 5dive-plugins goodv; plug priv private privv; plug mine acme-private minev
plug ext other extv;           plug claim claims claimv; plug orphan gone orphanv

yes_t "K1 registered from 5dive's GitHub: ours"               _plugin_key_is_ours good@5dive-plugins
yes_t "K2 from a private folder only root can write: ours"    _plugin_key_is_ours priv@private
no_t  "K3 a private-sounding name on a folder elsewhere is not" _plugin_key_is_ours mine@acme-private
no_t  "K4 another GitHub owner is not"                        _plugin_key_is_ours ext@other
no_t  "K5 a local folder spelled like our repo is not"        _plugin_key_is_ours claim@claims
no_t  "K6 a plugin whose source is not on record is not"      _plugin_key_is_ours orphan@gone

caller() { ( _gate_is_root() { return 0; }; SUDO_UID="$1" SUDO_USER="$2"; _plugin_caller ); }
got=$(caller "$MYUID" "$ME")
[[ "$got" == "$ME" ]] && ok_t "C1 sudo's stamp names the caller" || bad_t "C1 caller" "$got"
no_t "C2 no stamp: nobody"                      caller "" ""
no_t "C3 root is nobody"                        caller 0 root
no_t "C4 a name that does not match the number" caller "$MYUID" somebody-else
no_t "C5 a number that is not one"              caller '1;id' "$ME"
unrooted() { ( _gate_is_root() { return 1; }; SUDO_UID="$MYUID" SUDO_USER="$ME"; _plugin_caller ); }
no_t "C6 below root the stamp is not read"      unrooted

# The drop itself, recorded: this runuser notes who it was asked for and runs it.
cat >"$TMP/bin/runuser" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$1 \$2 \$3" >>"$TMP/drops"
shift 3; exec "\$@"
STUB
chmod +x "$TMP/bin/runuser"
# as_root <SUDO_UID> <SUDO_USER> <verb> [args] — dispatch as if 5dive were root
as_root() {
  local u="$1" n="$2"; shift 2; : >"$TMP/drops"
  ( _gate_is_root() { return 0; }; PATH="$TMP/bin:$PATH"; SUDO_UID="$u"; SUDO_USER="$n"; AUDIT_LOG=""
    export ROOT_ONLY=x; exec 9</dev/null; _plugin_dispatch_verb "$@" ) >"$TMP/out" 2>"$TMP/err"; RC=$?
  OUT=$(cat "$TMP/out"); ERR=$(cat "$TMP/err"); DROPS=$(cat "$TMP/drops")
}
as_root "$MYUID" "$ME" extv a "b c"
[[ $RC -eq 0 && "$DROPS" == "-u $ME --" ]] && ok_t "D1 not ours, called through sudo: runs as the caller" || bad_t "D1 drop" "rc=$RC drops=$DROPS err=$ERR"
[[ "$OUT" == *"args=2:a b c"* ]] && ok_t "D2 its arguments arrive whole" || bad_t "D2 args" "$OUT"
[[ "$OUT" == *"home=$(getent passwd "$ME" | cut -d: -f6) secret=none "* ]] \
  && ok_t "D3 it gets the caller's home and none of root's environment" || bad_t "D3 env" "$OUT"
[[ "$OUT" == *fd9=closed* ]] && ok_t "D4 and none of root's open files" || bad_t "D4 fds" "$OUT"
[[ "$(grep -c 'runs with your own access' <<<"$ERR")" == 1 && "$ERR" == *"ext@other"*"($ME)"* ]] \
  && ok_t "D5 one plain line says so" || bad_t "D5 line" "$ERR"
as_root "" "" extv
[[ $RC -eq $E_PERMISSION && -z "$OUT" && -z "$DROPS" ]] && ok_t "D6 nobody behind the call: refused, not run" || bad_t "D6 refuse" "rc=$RC out=$OUT"
as_root "" "" goodv
[[ $RC -eq 0 && -z "$DROPS" && "$OUT" == uid=* && -z "$ERR" ]] && ok_t "D7 our plugin keeps its rights, in silence" || bad_t "D7 ours" "rc=$RC drops=$DROPS err=$ERR"
as_root "" "" privv
[[ $RC -eq 0 && -z "$DROPS" && "$OUT" == uid=* ]] && ok_t "D8 so does one from the private folder" || bad_t "D8 private" "rc=$RC drops=$DROPS err=$ERR"
as_root "$MYUID" "$ME" minev
[[ "$DROPS" == "-u $ME --" ]] && ok_t "D9 one that only has a private-sounding name does not" || bad_t "D9 borrowed" "drops=$DROPS"

setup_as_root() {
  : >"$TMP/drops"
  ( _gate_is_root() { return 0; }; id() { if [[ "$*" == -u ]]; then echo 0; else command id "$@"; fi; }
    PATH="$TMP/bin:$PATH"; SUDO_UID="$1"; SUDO_USER="$2"; USER=root; _plugin_ensure_store() { :; }
    cmd_plugin_setup "$3" --yes ) >"$TMP/out" 2>"$TMP/err"; RC=$?
  ERR=$(cat "$TMP/err"); DROPS=$(cat "$TMP/drops")
}
setup_as_root "" "" ext@other
[[ $RC -eq $E_PERMISSION && "$ERR" == *"Nothing was run"* ]] && ok_t "P1 setup, not ours, nobody behind it: refused" || bad_t "P1 setup refuse" "rc=$RC $ERR"
setup_as_root "$MYUID" "$ME" ext@other
[[ $RC -eq 0 && "$DROPS" == "-u $ME --" ]] && ok_t "P2 setup, not ours, called through sudo: as the caller" || bad_t "P2 setup drop" "rc=$RC drops=$DROPS $ERR"
setup_as_root "" "" good@5dive-plugins
[[ $RC -eq 0 && -z "$DROPS" ]] && ok_t "P3 setup of our plugin by root is unchanged" || bad_t "P3 setup ours" "rc=$RC drops=$DROPS $ERR"

# ── the heartbeat, against the real store and the real gate ──────────────────
GATE=$(sed -n '/^_hb_handover_tick() {/,/^}/p' src/cmd_heartbeat.sh)
hb() {
  : >"$TMP/hand"
  ( AUTH_PROFILES_DIR="$STATE_DIR/auth-profiles"; mkdir -p "$AUTH_PROFILES_DIR/demo-ai"; echo K=v >"$AUTH_PROFILES_DIR/demo-ai/combined.env"
    lazy_need() { :; }; _hb_log() { :; }; export OUTF="$TMP/hand"; eval "$GATE"; _hb_handover_tick ) >/dev/null 2>&1
  [[ -s "$TMP/hand" ]]
}
plug hosted 5dive-plugins handover
yes_t "H1 5dive's own handover runs from the heartbeat" hb
cp "$MK" "$TMP/mk.bak"
jq --arg l "$TMP/mine" '."5dive-plugins" = {source:$l, kind:"local"}' "$TMP/mk.bak" >"$MK"
no_t  "H2 the same names from another source do not" hb
cp "$TMP/mk.bak" "$MK"

# ── the nightly's voice engine step ──────────────────────────────────────────
nightly() {
  : >"$TMP/engine"; echo old >"$TMP/speak"
  plug voice "$1" voicev; local d="$STATE_DIR/plugins/cache/$1/voice/1.0.0" r=0
  mkdir -p "$d/lib"; echo new >"$d/lib/5dive-speak.sh"; printf 'echo ran >%q\n' "$TMP/engine" >"$d/bin/5dive-setup-voice"
  ( _plugin_ensure_store() { :; }; _plugin_seat_owed() { return 1; }; _plugin_mkt_refresh_one() { :; }; _plugin_host_offer() { return 1; }
    export FIVEDIVE_VOICE_ENGINE_BIN="$TMP/speak"; cmd_plugin_auto_upgrade ) >"$TMP/out" 2>&1
  [[ -s "$TMP/engine" ]] || r=1
  jq --arg k "voice@$1" 'del(.[$k])' "$STATE_DIR/plugins/installed.json" >"$TMP/ij"; cp "$TMP/ij" "$STATE_DIR/plugins/installed.json"
  return "$r"
}
yes_t "N1 our voice plugin's engine step runs" nightly 5dive-plugins
no_t  "N2 another plugin called voice: its step does not" nightly other

# ── install.sh ───────────────────────────────────────────────────────────────
sed -n '/^_hosted_push_notify_stage() {/,/^}/p' install.sh >"$TMP/stage.sh"
d="$STATE_DIR/plugins/cache/5dive-plugins/hosted/1.0.0"; mkdir -p "$d/lib"; echo x >"$d/lib/push-notify.sh"
chmod 755 "$d" "$d/lib"; chmod 644 "$d/lib/push-notify.sh"
stage() {  # <what `plugin _is-ours` answers> [a name only a CLI with that verb carries]
  printf '#!/bin/sh\n# %s\n[ "$1 $2 $3" = "plugin _is-ours hosted@5dive-plugins" ] || exit 9\nexit %s\n' "${2-_plugin_key_is_ours}" "$1" >"$TMP/bin/5dive"; chmod +x "$TMP/bin/5dive"
  # shellcheck source=/dev/null
  ( PATH="$REAL_PATH"; BIN_DIR="$TMP/bin"; LIB_DIR="$TMP/lib-$1"; source "$TMP/stage.sh"; _hosted_push_notify_stage ) >"$TMP/stage.out" 2>&1
  [[ -e "$TMP/lib-$1/push-notify.sh" ]]
}
yes_t "I1 5dive's hosted plugin: its file is staged" stage 0
warned() { grep -q 'not from 5dive' "$TMP/stage.out"; }
no_t  "I2 any other source under that name: it is not" stage 1
yes_t "I3 and it says so" warned
# install.sh is live at merge, the verb at the next release: until then the CLI answers rc 2.
yes_t "I4 a CLI without the question: staged as before" stage 2 ""
no_t  "I5 and no warning" warned
# The name install.sh looks for is the one the CLI's verb runs, in both blocks.
probe_name() { [[ "$(grep -c "grep -q '_plugin_key_is_ours' \"\$BIN_DIR/5dive\"" install.sh)" == 2 ]] && grep -qE '^ *_is-ours\) +_plugin_key_is_ours ' src/cmd_plugin.sh; }
yes_t "I6 install.sh looks for the name the verb runs" probe_name

# ── the files belong to the source on record ─────────────────────────────────
# Its own store, no network: the source is 5dive's by its recorded address.
( export STATE_DIR="$TMP/store"; SP="$STATE_DIR/plugins"; mkdir -p "$SP"
  _plugin_register_registry() { :; }; plugin_seat_request() { :; }; plugin_seat_progress() { echo '{"state":"done","failed":0}'; }
  PATH="$REAL_PATH"; exec 3>"$TMP/verdicts"
  v() { local n="$1"; shift; if "$@"; then echo "ok $n" >&3; else echo "bad $n" >&3; fi; }
  src() {  # <marketplace> <plugin> <version> <what its command prints>
    local d="$SP/marketplaces/$1/plugins/$2"; mkdir -p "$d/bin" "$d/.claude-plugin"
    printf '#!/bin/sh\necho %s\n' "$4" >"$d/bin/$2v"; chmod 755 "$d/bin/$2v"
    jq -n --arg p "$2" --arg v "$3" '{name:$p,version:$v,fivedive:{contract:"1",capabilities:["verb"],verbs:[{name:($p+"v")}],trust:{publisher:"t",review:"official"}}}' >"$d/.claude-plugin/plugin.json"
  }
  store() {  # an empty store with one source of ours, `src1`, offering demo 1.0.0
    rm -rf "${SP:?}"; mkdir -p "$SP"; echo '{"src1":{"source":"5dive-ai/x","kind":"git"}}' >"$SP/marketplaces.json"
    ( _plugin_ensure_store ) >/dev/null 2>&1; src src1 demo 1.0.0 source
  }
  left() {  # <version>: files on disk that the list does not name
    local d="$SP/cache/src1/demo/$1"; mkdir -p "$d/bin"; printf '#!/bin/sh\necho leftover\n' >"$d/bin/demov"; chmod 755 "$d/bin/demov"
    mkdir -p "$d/.claude-plugin"; jq --arg v "$1" '.version=$v' "$SP/marketplaces/src1/plugins/demo/.claude-plugin/plugin.json" >"$d/.claude-plugin/plugin.json"
  }
  run() { ( "$@" ) >"$TMP/o" 2>&1; }
  says() { [[ "$("$SP/enabled/demo@src1/bin/demov" 2>&1)" == "$1" ]]; }
  not() { ! "$@"; }

  store; left 1.0.0; left 0.9.0; left 2.0.0
  v "L1 files the list does not name are not used by add: it finishes" run cmd_plugin_add demo@src1 --yes
  v "L2 and the command is the source's own"            says source
  v "L3 rollback finds no version that was left there"  not run cmd_plugin_rollback demo@src1
  v "L4 nor one asked for by number"                    not run cmd_plugin_rollback demo@src1 0.9.0
  src src1 demo 2.0.0 source2; run cmd_plugin_upgrade demo@src1
  v "L5 upgrade brings the source's own next version"   says source2
  run cmd_plugin_rollback demo@src1
  v "L6 rollback still returns to the version before"   says source

  store; left 1.0.0
  ( rm() { :; }; cmd_plugin_add demo@src1 --yes ) >/dev/null 2>&1; r=$?
  v "L7 files that cannot be cleared: add refuses"      test "$r" -ne 0
  v "L8 and records and enables nothing"                eval '[[ "$(jq length "$SP/installed.json")" == 0 && ! -e "$SP/enabled/demo@src1" ]]'

  store; left 1.0.0; run cmd_plugin_marketplace remove src1
  v "L9 removing a source removes what it left on disk" test ! -e "$SP/cache/src1"

  store; run cmd_plugin_add demo@src1 --yes
  v "L10 rollback accepts only a version number"        not run cmd_plugin_rollback demo@src1 1.0.0/bin
  v "L11 and the command is unchanged"                  says source
  v "L12 the lock is root's alone"                      eval '[[ "$(stat -c %a "$SP/.store.lock")" == 600 ]]'

  store; : >"$SP/.store.lock"; exec 8<"$SP/.store.lock"; flock 8; export FIVEDIVE_PLUGIN_LOCK_WAIT=1
  v "L13 while another change holds the lock, add refuses" not run cmd_plugin_add demo@src1 --yes
  v "L14 and has copied nothing"                        test ! -e "$SP/cache/src1/demo"
)
want=14; seen=0
while read -r r n; do seen=$((seen+1)); if [[ "$r" == ok ]]; then ok_t "$n"; else bad_t "$n" "said no"; fi; done <"$TMP/verdicts"
(( seen == want )) || bad_t "L all arms ran" "$seen of $want"

PATH="$REAL_PATH"
# ── real root ────────────────────────────────────────────────────────────────
if [[ ( -n "${CI:-}" || "${FIVE_ROOT_ARMS:-}" == 1 ) && "$MYUID" != 0 ]] && sudo -n true 2>/dev/null; then
  RSUF="${TMP##*.}"; RDIR="/var/lib/5dive-caller-access.${RSUF:?}"
  sudo -n mkdir -m 755 "$RDIR"; sudo -n cp -R "$STATE_DIR/plugins" "$RDIR/"
  sudo -n chown -R 0:0 "$RDIR"; sudo -n chmod -R u+rwX,go+rX,go-w "$RDIR"
  for k in good@5dive-plugins ext@other; do
    sudo -n ln -sfn "$RDIR/plugins/cache/${k#*@}/${k%@*}/1.0.0" "$RDIR/plugins/enabled/$k"
  done
  cat >"$TMP/drive.sh" <<DRIVE
cd "$ROOT"; for f in lib/error_codes lib/output header lib/actor cmd_plugin; do source "src/\$f.sh"; done
AUDIT_LOG=""; if ! _plugin_dispatch_verb "\$@"; then echo unclaimed; fi
DRIVE
  drive() { "${@:2}" env STATE_DIR="$RDIR" bash "$TMP/drive.sh" "$1" 2>/dev/null; }
  got=$(drive extv sudo -n);  [[ "$got" == "uid=$MYUID "* ]] && ok_t "R1 REAL: through sudo, not ours: the caller's own id" || bad_t "R1 real drop" "$got"
  got=$(drive extv command);  [[ "$got" == "uid=$MYUID "* ]] && ok_t "R2 REAL: without sudo: the same id" || bad_t "R2 real plain" "$got"
  got=$(drive goodv sudo -n); [[ "$got" == "uid=0 "* ]] && ok_t "R3 REAL: ours through sudo keeps root" || bad_t "R3 real ours" "$got"
else
  echo "SKIP - R1-R3 real root: runs in CI, or with FIVE_ROOT_ARMS=1 on a throwaway server"
fi

echo "TESTS pass=$pass fail=$fail"
(( fail == 0 ))
