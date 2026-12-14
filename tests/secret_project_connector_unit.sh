#!/usr/bin/env bash
# DIVE-5664: `secret write --connector=project-<app>` puts one variable into an
# app's own env file, so an agent never receives a key under a made-up tools name
# and copies it into the app by hand (exact-swallow, 2026-10-06: GOOGLE_MAPS_API
# was refused by --connector=tools and hand-copied into .env.local).
#   J1  a new key lands as KEY=value in <app>/.env (any name, e.g. GOOGLE_MAPS_API),
#       640, never echoed; --task clears the gate
#   J2  an existing .env.local wins over .env; other lines and the file's mode are
#       kept; a second write (and an `export KEY=` line) is replaced, not duplicated
#   J3  a value a .env line cannot hold as written is refused, nothing written
#   J4  a missing folder, a symlinked folder or a bare `project-` is refused BEFORE
#       the value is read (empty stdin would otherwise say "empty secret")
#   J5  a symlinked env file is refused and its target is untouched
#   J6  `task need` refuses to file a project gate for a folder that is not there,
#       and files one for a folder that is
#   J7  the --connector=tools refusal points at project-<app>
#   J10 the provided notice names the file the write used: <app>/.env or
#       .env.local, one or several keys; every other connector unchanged (DIVE-10644)
#   J11 the env file is git-ignored at write: once, only in a repo, only when no
#       rule covers it; a symlinked .gitignore is left alone (DIVE-10644)
#   J9  an existing env file the writer cannot READ (mode 200, 000) is refused:
#       its bytes are unchanged and no temp file is left (quinn, DIVE-5664 it1)
# Isolation: src/ sourced; a throwaway projects folder; `5dive` is a stub on PATH;
# no root, no network. The folder is owned by the running user, so the write runs
# directly; the runuser branch is graded only by J8 (source shape).
# Run: bash tests/secret_project_connector_unit.sh
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
TMP="$(mktemp -d /tmp/secret-project-unit.XXXXXX)"
export FIVEDIVE_CONNECTOR_DIR="$TMP/connectors"
mkdir -p "$FIVEDIVE_CONNECTOR_DIR" "$TMP/bin" "$TMP/projects"

cat > "$TMP/bin/5dive" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$TMP/answer.log"
EOF
chmod +x "$TMP/bin/5dive"
export PATH="$TMP/bin:$PATH"

for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh cmd_tool.sh cmd_secret.sh; do
  # shellcheck source=/dev/null
  source "src/$f"
done
SECRET_PROJECTS_DIR="$TMP/projects"
TOOLS_WRITE_LOCK="$TMP/tool.lock"
SECRET_WRITE_LOCK="$TMP/secret.lock"
require_root() { :; }
JSON_MODE=0
set +e

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }
put() { local v="$1"; shift; ( printf '%s\n' "$v" | _secret_write "$@" ) 2>&1; }

# --- J1: a new key lands in <app>/.env, any name ------------------------------
mkdir -p "$TMP/projects/maps"
: > "$TMP/answer.log"
out=$(put AIzaFAKE-maps_key.123 GOOGLE_MAPS_API --connector=project-maps --task=DIVE-7); rc=$?
E="$TMP/projects/maps/.env"
[[ $rc -eq 0 && "$(cat "$E" 2>/dev/null)" == "GOOGLE_MAPS_API=AIzaFAKE-maps_key.123" ]] \
  && ok_t "J1 GOOGLE_MAPS_API (no _KEY suffix) lands as one KEY=value line in <app>/.env" || bad_t "J1 write" "rc=$rc out=$out file=$(cat "$E" 2>&1)"
[[ "$(stat -c %a "$E" 2>/dev/null)" == 640 ]] && ok_t "J1 a new env file is 640" || bad_t "J1 mode" "$(stat -c %a "$E" 2>&1)"
[[ "$out" == *"$E"* && "$out" != *AIzaFAKE* ]] && ok_t "J1 says where it went, never the value" || bad_t "J1 message" "$out"
[[ "$(cat "$TMP/answer.log")" == "task answer DIVE-7 --human --from=drop" ]] \
  && ok_t "J1 --task clears the gate" || bad_t "J1 gate clear" "$(cat "$TMP/answer.log")"
[[ ! -e "$FIVEDIVE_CONNECTOR_DIR/project-maps.env" ]] && ! grep -qs GOOGLE_MAPS_API "$TOOLS_ENV_FILE" \
  && ok_t "J1 no connector file and nothing in tools.sh" || bad_t "J1 stray copy" "$(ls -A "$FIVEDIVE_CONNECTOR_DIR")"

# --- J2: .env.local wins; other lines and the mode survive; replace not append --
mkdir -p "$TMP/projects/web"
L="$TMP/projects/web/.env.local"
printf 'NEXT_PUBLIC_SITE=https://x.test\nexport GOOGLE_MAPS_API=old\nDB_URL=postgres://a\n' > "$L"
printf 'UNTOUCHED=1\n' > "$TMP/projects/web/.env"
chmod 600 "$L"
out=$(put AIzaNEW GOOGLE_MAPS_API --connector=project-web); rc=$?
want=$'NEXT_PUBLIC_SITE=https://x.test\nDB_URL=postgres://a\nGOOGLE_MAPS_API=AIzaNEW'
[[ $rc -eq 0 && "$(cat "$L")" == "$want" ]] \
  && ok_t "J2 .env.local is used when it exists; the old export line is replaced and the rest kept" || bad_t "J2 content" "rc=$rc $(cat "$L")"
[[ "$out" == *updated* ]] && ok_t "J2 reports updated" || bad_t "J2 action" "$out"
[[ "$(stat -c %a "$L")" == 600 ]] && ok_t "J2 the file's own mode (600) is kept" || bad_t "J2 mode" "$(stat -c %a "$L")"
[[ "$(cat "$TMP/projects/web/.env")" == "UNTOUCHED=1" ]] && ok_t "J2 .env is not touched when .env.local exists" || bad_t "J2 .env changed"
put AIzaTHIRD GOOGLE_MAPS_API --connector=project-web >/dev/null
[[ "$(grep -c '^GOOGLE_MAPS_API=' "$L")" == 1 && "$(grep '^GOOGLE_MAPS_API=' "$L")" == "GOOGLE_MAPS_API=AIzaTHIRD" ]] \
  && ok_t "J2 a second write replaces, never duplicates" || bad_t "J2 duplicate" "$(cat "$L")"
# -A: the temp file is ".env.local.XXXXXX", a dotfile plain ls never lists.
_left=$(ls -A "$TMP/projects/web")
grep -q '\.env\.local\.' <<<"$_left" && bad_t "J2 temp file left behind" "$_left" || ok_t "J2 no temp file left behind"

# --- J3: a value a .env line cannot hold as written is refused ----------------
before=$(cat "$L")
for bad in 'has space' "it's" 'a$HOME' 'x#y' 'q"q'; do
  out=$(put "$bad" GOOGLE_MAPS_API --connector=project-web); rc=$?
  [[ $rc -ne 0 && "$(cat "$L")" == "$before" && "$out" == *"nothing was saved"* ]] \
    && ok_t "J3 refused, file unchanged: $bad" || bad_t "J3 must refuse: $bad" "rc=$rc out=$out"
done
out=$(put $'line1\nEVIL=1' GOOGLE_MAPS_API --connector=project-web); rc=$?
[[ $rc -ne 0 && "$(cat "$L")" == "$before" && ! -e "$FIVEDIVE_CONNECTOR_DIR/project-web.d" ]] \
  && ok_t "J3 a multi-line value is refused; no .d value file" || bad_t "J3 multi-line" "rc=$rc $(ls -A "$FIVEDIVE_CONNECTOR_DIR")"

# --- J4: no folder, a symlinked folder, a bare project- -> refused before stdin --
ln -s "$TMP/elsewhere" "$TMP/projects/linked"; mkdir -p "$TMP/elsewhere"
for c in project-nope project-linked project-; do
  # Empty stdin: had the value been read first, the refusal would be "empty
  # secret on stdin". The folder must be the reason.
  out=$( ( _secret_write GOOGLE_MAPS_API --connector="$c" < /dev/null ) 2>&1 ); rc=$?
  [[ $rc -ne 0 && "$out" == *"no project folder"* && "$out" != *"empty secret"* ]] \
    && ok_t "J4 $c refused before the value is read" || bad_t "J4 $c" "rc=$rc out=$out"
done
[[ -z "$(ls -A "$TMP/elsewhere")" ]] && ok_t "J4 nothing written through the symlinked folder" || bad_t "J4 wrote through link" "$(ls -A "$TMP/elsewhere")"

# --- J5: a symlinked env file is refused, its target untouched -----------------
mkdir -p "$TMP/projects/sneaky"
printf 'ROOT_ONLY=1\n' > "$TMP/target.conf"
ln -s "$TMP/target.conf" "$TMP/projects/sneaky/.env.local"
out=$(put AIzaX GOOGLE_MAPS_API --connector=project-sneaky); rc=$?
[[ $rc -ne 0 && "$(cat "$TMP/target.conf")" == "ROOT_ONLY=1" && -L "$TMP/projects/sneaky/.env.local" ]] \
  && ok_t "J5 a symlinked .env.local is refused; the file it points at is unchanged" || bad_t "J5 symlink" "rc=$rc out=$out target=$(cat "$TMP/target.conf")"

# --- J9: an env file the writer cannot read is refused, never replaced ---------
# Root reads a mode-000 file, so this arm needs a non-root runner (the real
# write always runs as the folder owner, and a root-owned folder is refused).
if [[ $EUID -eq 0 ]]; then
  ok_t "J9 skipped: running as root, which reads any mode"
else
  for m in 200 000; do
    mkdir -p "$TMP/projects/locked$m"
    L="$TMP/projects/locked$m/.env.local"
    printf 'DATABASE_URL=postgres://x\nSTRIPE_SECRET_KEY=sk_test_1\n' > "$L"
    before="$(sha256sum < "$L")"
    chmod "$m" "$L"
    out=$(put AIzaNEW GOOGLE_MAPS_API --connector=project-locked$m); rc=$?
    mode="$(stat -c %a "$L")"; chmod 600 "$L"; after="$(sha256sum < "$L")"
    [[ $rc -ne 0 && "$out" == *"nothing was saved"* && "$out" != *"OK — "* && "$before" == "$after" && $((8#$mode)) -eq $((8#$m)) ]] \
      && ok_t "J9 mode $m .env.local is refused; its bytes and mode are unchanged" || bad_t "J9 mode $m" "rc=$rc mode=$mode out=$out file=$(cat "$L")"
    [[ "$(ls -A "$TMP/projects/locked$m")" == ".env.local" ]] \
      && ok_t "J9 mode $m no temp file left behind" || bad_t "J9 mode $m temp left" "$(ls -A "$TMP/projects/locked$m")"
  done
fi

# --- J6: task need checks the folder at filing --------------------------------
for f in lib/agent_setup.sh lib/state.sh lib/audit.sh lib/registry.sh lib/tasks_db.sh lib/actor.sh cmd_task.sh; do
  # shellcheck source=/dev/null
  source "src/$f"
done
SECRET_PROJECTS_DIR="$TMP/projects"
GATE_SEAM_INPROCESS=1
. "$(dirname "${BASH_SOURCE[0]}")/lib/gate_seam.sh" 2>/dev/null || true
STATE_DIR="$TMP/state"; TASKS_DIR="$STATE_DIR/tasks"; TASKS_DB="$TASKS_DIR/tasks.db"
mkdir -p "$TASKS_DIR"; JSON_MODE=1
tasks_db_init >/dev/null 2>&1
task_need_notify() { return 0; }
field() { db "SELECT COALESCE($2,'∅') FROM tasks WHERE ident='$1';"; }
db "INSERT INTO tasks (ident, title, status, created_by) VALUES ('DIVE-9101','t','todo','main'), ('DIVE-9102','t','todo','main');"
out=$(cmd_task_need DIVE-9101 --type=secret --ask="the Google Maps key for the site" --secret-key=GOOGLE_MAPS_API --connector=project-nope 2>&1); rc=$?
[[ $rc -eq 3 && "$out" == *"--connector=project-nope"* && "$out" == *"no project folder"* && "$(field DIVE-9101 need_type)" == "∅" ]] \
  && ok_t "J6 a gate for a missing project folder is refused at filing, no gate written" || bad_t "J6 refuse" "rc=$rc need_type=$(field DIVE-9101 need_type) out=$out"
cmd_task_need DIVE-9102 --type=secret --ask="the Google Maps key for the site" --secret-key=GOOGLE_MAPS_API --connector=project-maps >/dev/null 2>&1
got="$(field DIVE-9102 need_type)|$(field DIVE-9102 secret_key)|$(field DIVE-9102 connector)"
[[ "$got" == "secret|GOOGLE_MAPS_API|project-maps" ]] \
  && ok_t "J6 a gate for an existing folder files, with any variable name" || bad_t "J6 file" "got: $got"

# --- J7: the tools refusal names the way out ----------------------------------
out=$(put AIzaX GOOGLE_MAPS_API --connector=tools); rc=$?
[[ $rc -ne 0 && "$out" == *"--connector=project-<app>"* ]] \
  && ok_t "J7 --connector=tools refuses GOOGLE_MAPS_API and points at project-<app>" || bad_t "J7 hint" "rc=$rc out=$out"

# --- J8: the write drops to the folder owner, never root ----------------------
grep -qE 'runuser -u "\$powner" -- bash -c' src/cmd_secret.sh \
  && grep -qE 'stat -c %u "\$d"' src/lib/validation.sh \
  && ok_t "J8 a root caller writes as the folder owner (runuser), and a root-owned folder is refused" \
  || bad_t "J8 owner drop" "runuser branch or root-owned refusal missing"

# --- J10: DIVE-10644 — the provided notice names the file the write used ------
# Box report 212123121013: the notice named <connectors>/project-<app>.env, a
# root-only path that never exists, while the key sat in the app's own .env.
CONNECTORS_DIR="$FIVEDIVE_CONNECTOR_DIR"
msg=$(_secret_gate_provided_msg DIVE-1 GOOGLE_MAPS_API project-maps)
[[ "$msg" == "DIVE-1 secret gate provided — GOOGLE_MAPS_API is in $TMP/projects/maps/.env on this box (the app's own env file). Resume the task and load it from there, NOT from the task." ]] \
  && ok_t "J10 a project-<app> notice names <app>/.env, the file the write used" || bad_t "J10 project .env" "$msg"
[[ "$msg" != *"$FIVEDIVE_CONNECTOR_DIR"* ]] \
  && ok_t "J10 ...and never the connectors dir" || bad_t "J10 connectors path" "$msg"
msg=$(_secret_gate_provided_msg DIVE-2 GOOGLE_MAPS_API project-web)
[[ "$msg" == *" GOOGLE_MAPS_API is in $TMP/projects/web/.env.local on this box"* ]] \
  && ok_t "J10 .env.local is named when that is where the write goes" || bad_t "J10 .env.local" "$msg"
msg=$(_secret_gate_provided_msg DIVE-3 MAPS_KEY,MAPS_ID project-maps)
[[ "$msg" == "DIVE-3 secret gate provided — MAPS_KEY, MAPS_ID are in $TMP/projects/maps/.env on this box (the app's own env file). Resume the task and load them from there, NOT from the task." ]] \
  && ok_t "J10 a several-key project gate names the one file for all of them" || bad_t "J10 multi-key" "$msg"
msg=$(_secret_gate_provided_msg DIVE-4 GOOGLE_MAPS_API project-gone)
[[ "$msg" == "DIVE-4 secret gate marked provided — resume the task and load the key from where it was placed (its .env / your own channel), NOT from the task." ]] \
  && ok_t "J10 a project folder that is gone gets the plain line, never a made-up path" || bad_t "J10 gone" "$msg"
# Negative controls: every other connector prints exactly what it printed before.
CD="$FIVEDIVE_CONNECTOR_DIR"
msg=$(_secret_gate_provided_msg DIVE-5 ELEVENLABS_API_KEY tools)
[[ "$msg" == 'DIVE-5 secret gate provided — $ELEVENLABS_API_KEY is set in your environment from your next command. Resume the task and use it from there, NOT from the task.' ]] \
  && ok_t "J10 NEG tools: unchanged" || bad_t "J10 NEG tools" "$msg"
msg=$(_secret_gate_provided_msg DIVE-6 A_LOGIN,A_PASSWORD team-felix)
[[ "$msg" == 'DIVE-6 secret gate provided — $A_LOGIN, $A_PASSWORD are set in your environment from your next command. Resume the task and use them from there, NOT from the task.' ]] \
  && ok_t "J10 NEG team-*: unchanged" || bad_t "J10 NEG team" "$msg"
msg=$(_secret_gate_provided_msg DIVE-7 STRIPE_KEY stripe)
[[ "$msg" == "DIVE-7 secret gate provided — STRIPE_KEY is in $CD/stripe.env on this box. Resume the task and load it from there, NOT from the task." ]] \
  && ok_t "J10 NEG a plain connector: unchanged" || bad_t "J10 NEG plain" "$msg"
printf 'GCP_SA_FILE=%s/gcp.d/GCP_SA\n' "$CD" > "$CD/gcp.env"
msg=$(_secret_gate_provided_msg DIVE-8 GCP_SA gcp)
[[ "$msg" == "DIVE-8 secret gate provided — GCP_SA spans several lines, so it is the file $CD/gcp.d/GCP_SA on this box (gcp.env names it as GCP_SA_FILE). Resume the task and load it from there, NOT from the task." ]] \
  && ok_t "J10 NEG a plain connector's several-line value: unchanged" || bad_t "J10 NEG multi-line" "$msg"
msg=$(_secret_gate_provided_msg DIVE-9 "" "")
[[ "$msg" == "DIVE-9 secret gate marked provided — resume the task and load the key from where it was placed (its .env / your own channel), NOT from the task." ]] \
  && ok_t "J10 NEG no key or connector: unchanged" || bad_t "J10 NEG bare" "$msg"

# --- J11: DIVE-10644 — the env file is git-ignored when the key is written ----
if command -v git >/dev/null 2>&1; then
  g() { git -C "$1" "${@:2}" >/dev/null 2>&1; }
  # (a) a repo with no rule: /.env is added once, and a second write adds nothing.
  mkdir -p "$TMP/projects/repo"; g "$TMP/projects/repo" init -q
  printf 'node_modules' > "$TMP/projects/repo/.gitignore"   # no trailing newline
  out=$(put sk_live_FAKE1 STRIPE_SECRET_KEY --connector=project-repo); rc=$?
  [[ $rc -eq 0 && "$(cat "$TMP/projects/repo/.gitignore")" == $'node_modules\n/.env' ]] \
    && ok_t "J11 a repo with no rule gets /.env on its own line" || bad_t "J11 add" "rc=$rc out=$out gi=$(cat "$TMP/projects/repo/.gitignore")"
  git -C "$TMP/projects/repo" check-ignore -q .env \
    && ok_t "J11 git now ignores the .env" || bad_t "J11 ignored" "$(git -C "$TMP/projects/repo" status --short)"
  before=$(sha256sum < "$TMP/projects/repo/.gitignore")
  put sk_live_FAKE2 STRIPE_SECRET_KEY --connector=project-repo >/dev/null
  put sk_live_FAKE3 OTHER_KEY --connector=project-repo >/dev/null
  [[ "$(sha256sum < "$TMP/projects/repo/.gitignore")" == "$before" ]] \
    && ok_t "J11 idempotent: later writes leave .gitignore byte-identical" || bad_t "J11 idempotent" "$(cat "$TMP/projects/repo/.gitignore")"
  # (b) already covered by a wider rule (the Next.js template): no change.
  mkdir -p "$TMP/projects/next"; g "$TMP/projects/next" init -q
  printf '.env*\n' > "$TMP/projects/next/.gitignore"
  before=$(sha256sum < "$TMP/projects/next/.gitignore")
  put AIzaN GOOGLE_MAPS_API --connector=project-next >/dev/null
  [[ "$(sha256sum < "$TMP/projects/next/.gitignore")" == "$before" ]] \
    && ok_t "J11 a file a rule already covers: .gitignore unchanged" || bad_t "J11 covered" "$(cat "$TMP/projects/next/.gitignore")"
  # (c) a repo with no .gitignore at all: one is made holding the rule.
  mkdir -p "$TMP/projects/bare"; g "$TMP/projects/bare" init -q
  put AIzaB GOOGLE_MAPS_API --connector=project-bare >/dev/null
  [[ "$(cat "$TMP/projects/bare/.gitignore" 2>/dev/null)" == "/.env" ]] \
    && ok_t "J11 a repo with no .gitignore gets one holding /.env" || bad_t "J11 new gi" "$(ls -A "$TMP/projects/bare")"
  # (d) .env.local is the one named.
  mkdir -p "$TMP/projects/loc"; g "$TMP/projects/loc" init -q; : > "$TMP/projects/loc/.env.local"
  put AIzaL GOOGLE_MAPS_API --connector=project-loc >/dev/null
  [[ "$(cat "$TMP/projects/loc/.gitignore" 2>/dev/null)" == "/.env.local" ]] \
    && ok_t "J11 .env.local is the file ignored when it is the one written" || bad_t "J11 .env.local" "$(cat "$TMP/projects/loc/.gitignore" 2>&1)"
  # (e) NEG: not a repo -> no .gitignore is made (J1's maps folder is a plain folder).
  [[ ! -e "$TMP/projects/maps/.gitignore" ]] \
    && ok_t "J11 NEG a folder that is not a git repo gets no .gitignore" || bad_t "J11 NEG not a repo" "$(cat "$TMP/projects/maps/.gitignore")"
  # (f) a symlinked .gitignore is left alone; the key is still saved and the miss is said.
  mkdir -p "$TMP/projects/gl"; g "$TMP/projects/gl" init -q
  printf 'keep\n' > "$TMP/gi-target"; ln -s "$TMP/gi-target" "$TMP/projects/gl/.gitignore"
  out=$(put AIzaG GOOGLE_MAPS_API --connector=project-gl); rc=$?
  [[ $rc -eq 0 && "$(cat "$TMP/gi-target")" == keep && "$(cat "$TMP/projects/gl/.env")" == "GOOGLE_MAPS_API=AIzaG" && "$out" == *"could not be added"* ]] \
    && ok_t "J11 a symlinked .gitignore is not written through; the key is saved and the miss is said" || bad_t "J11 symlink" "rc=$rc out=$out target=$(cat "$TMP/gi-target")"
else
  ok_t "J11 skipped: git is not installed"
fi

printf '\nsecret project connector unit: %d passed, %d failed\n' "$PASS" "$FAIL"
[[ $FAIL -eq 0 ]] || exit 1
