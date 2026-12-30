#!/usr/bin/env bash
# DIVE-8088 — CI steps survive a mirror or download hiccup without a human re-run.
#
#   R1  apt-shaped 404 on attempt 1, clean on attempt 2: the step passes, ran twice
#   R2  NEGATIVE CONTROL: a download that fails every time still fails the step,
#       with its own exit code, and the last lines name the mirror error
#   R3  a failure that is NOT a download (a bad package name, a failing check) is
#       never retried: one run, same exit code, no net-retry line
#   R4  green on attempt 1: one run, nothing added
#   W1  every image build and apt step on the 2026-11-10 red list goes through
#       scripts/net-retry.sh (a step dropped from the wrapper turns this red)
#   W2  every curl in the install-contract job (its step and its script) retries (DIVE-11704)
#   P1  every "Fetch 5dive-plugins" step in the workflows, run as written against a
#       stub git: one 403 then clean passes, a 403 every time still fails (DIVE-11474),
#       and a runner refused on every ANONYMOUS try passes once the retry signs in (DIVE-12100)
#   H1  the Hermes recipe's own curl flags survive one 429 from a local server
#   H2  MUTATION: the same flags without --retry fail on that same single 429, so
#       H1 is green because of the flag, not because the server healed
#   H3  the CLI's own team template fetch (_teams_get) survives one bad answer, and
#       H4 the same function without --retry reports it as an HTTP error (DIVE-11704)
#
# No root, no docker, no outside network: stub commands and a loopback server.
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
cd "$(dirname "$0")/.." || exit 1
TMP=$(mktemp -d /tmp/net-retry.XXXXXX)
SRV_PID=""
trap 'rc=$?; [[ -n "$SRV_PID" ]] && kill "$SRV_PID" 2>/dev/null; rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }

RETRY="$PWD/scripts/net-retry.sh"
export NET_RETRY_SLEEPS="0 0"   # three attempts, no waiting

# A stub step: fails with <msg> and exit <rc> for its first <n> runs, then passes.
# Counts its runs in $TMP/<name>.n.
mkstub() {
  local name="$1" n="$2" rc="$3" msg="$4"
  cat > "$TMP/$name" <<EOF
#!/usr/bin/env bash
c=\$(( \$(cat "$TMP/$name.n" 2>/dev/null || echo 0) + 1 )); echo "\$c" > "$TMP/$name.n"
if (( c <= $n )); then printf '%s\n' "$msg" >&2; exit $rc; fi
echo "step done"
EOF
  chmod +x "$TMP/$name"
}
runs() { cat "$TMP/$1.n" 2>/dev/null || echo 0; }

MIRROR='E: Failed to fetch http://security.ubuntu.com/ubuntu/pool/main/p/perl/perl-base_5.34.0-3ubuntu1.10_amd64.deb  404  Not Found [IP: 192.0.2.10 80]'

# R1
mkstub r1 1 100 "$MIRROR"
out="$("$RETRY" "$TMP/r1" 2>&1)"; rc=$?
if (( rc == 0 )) && [[ "$(runs r1)" == 2 ]] && grep -q 'attempt 1/3 failed on a download error' <<<"$out"; then
  ok_t "R1 mirror 404 once, then clean: passes on attempt 2"
else bad_t "R1 mirror 404 once" "rc=$rc runs=$(runs r1) out=$out"; fi

# R2 — negative control
mkstub r2 99 100 "$MIRROR"
out="$("$RETRY" "$TMP/r2" 2>&1)"; rc=$?
last3="$(tail -3 <<<"$out")"
if (( rc == 100 )) && [[ "$(runs r2)" == 3 ]] && grep -qF '404  Not Found' <<<"$last3"; then
  ok_t "R2 mirror 404 every time: still fails (rc 100) after 3 attempts, mirror error in the last lines"
else bad_t "R2 negative control" "rc=$rc runs=$(runs r2) tail=$last3"; fi

# R3 — not a download error
mkstub r3 99 100 'E: Unable to locate package shellchek'
out="$("$RETRY" "$TMP/r3" 2>&1)"; rc=$?
if (( rc == 100 )) && [[ "$(runs r3)" == 1 ]] && ! grep -q 'net-retry' <<<"$out"; then
  ok_t "R3 a non-download failure fails at once, unretried"
else bad_t "R3 non-download failure" "rc=$rc runs=$(runs r3) out=$out"; fi
mkstub r3b 99 1 'FAIL: package 0.1 installed but the box runs 0.2'
out="$("$RETRY" "$TMP/r3b" 2>&1)"; rc=$?
if (( rc == 1 )) && [[ "$(runs r3b)" == 1 ]]; then ok_t "R3 a failing check fails at once, unretried"
else bad_t "R3 failing check" "rc=$rc runs=$(runs r3b)"; fi

# R4
mkstub r4 0 0 ""
out="$("$RETRY" "$TMP/r4" 2>&1)"; rc=$?
if (( rc == 0 )) && [[ "$(runs r4)" == 1 ]] && [[ "$out" == "step done" ]]; then ok_t "R4 green first time: one run, output unchanged"
else bad_t "R4 green first time" "rc=$rc runs=$(runs r4) out=$out"; fi

# W1 — the wiring. Every docker build/run that pulls from an Ubuntu mirror, and every
# runner apt step, in the workflows that went red on 2026-11-10.
w1_bad=""
for f in install-smoke docker-image init-smoke harness-smoke apt-repo offline-update; do
  y=".github/workflows/$f.yml"
  while IFS= read -r line; do
    w1_bad+="$f: $line"$'\n'
  done < <(grep -E '^\s*(run: )?(sudo apt-get update|docker build |docker run --rm (--network host )?-v .*ubuntu:24\.04)' "$y" \
             | grep -v 'net-retry' || true)
  grep -q 'net-retry.sh' "$y" || w1_bad+="$f: no net-retry at all"$'\n'
done
if [[ -z "$w1_bad" ]]; then ok_t "W1 every image build and apt step on the red list goes through net-retry"
else bad_t "W1 unwrapped fetch steps" "$w1_bad"; fi

# W2 — the install-contract job reads the published registries. Its workflow fetch goes
# through net-retry; the script runs inside the container, so its curls carry --retry.
# At least 8 of them: curl's backoff doubles from 1s, so 5 gives up after 31s, and one
# file on raw.githubusercontent.com stayed down longer than that (DIVE-11741).
w2_all="$(grep -nE '(^|[^-[:alnum:]])curl -' .github/workflows/install-smoke.yml scripts/install-contract.sh \
  | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#')"
w2_bad="$(grep -vE 'net-retry\.sh curl|curl [^"]*--retry ([89]|[1-9][0-9]) ' <<<"$w2_all" || true)"
w2_n="$(grep -c . <<<"$w2_all")"
if (( w2_n >= 4 )) && [[ -z "$w2_bad" ]]; then ok_t "W2 all $w2_n registry fetches of the install-contract job retry"
else bad_t "W2 registry fetches without a long enough retry ($w2_n found, want at least 4)" "$w2_bad"; fi

# P1 — the plugins fetch runs BEFORE actions/checkout, so it cannot use net-retry.sh
# and carries its own loop. Each step's script is lifted out of the workflow and run.
mkdir -p "$TMP/bin" "$TMP/p1"
cat > "$TMP/bin/git" <<EOF
#!/usr/bin/env bash
[[ " \$* " == *" fetch "* ]] || exit 0
c=\$(( \$(cat "$TMP/p1.n" 2>/dev/null || echo 0) + 1 )); echo "\$c" > "$TMP/p1.n"
want="AUTHORIZATION: basic \$(printf 'x-access-token:p1tok' | base64 -w0)"
signed=0; [[ "\${GIT_CONFIG_COUNT:-0} \${GIT_CONFIG_KEY_0:-} \${GIT_CONFIG_VALUE_0:-}" == "1 http.https://github.com/.extraheader \$want" ]] && signed=1
(( c > 1 || ! signed )) || { echo "first try must be anonymous" >&2; exit 99; }
[[ "\$P1_BAD" != anon ]] || P1_BAD=\$(( signed ? 0 : 99 ))
(( c > P1_BAD )) || { echo "fatal: The requested URL returned error: 403" >&2; exit 128; }
EOF
printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/sleep"
chmod +x "$TMP/bin/git" "$TMP/bin/sleep"
for f in .github/workflows/*.yml; do
  awk -v pre="$TMP/p1/$(basename "$f" .yml)" '
    /^      - / { if (out) close(out); out=""; run=0; if ($0 ~ /name: Fetch 5dive-plugins/) out=pre "." ++n; next }
    out && /^        run: \|/ { run=1; next }
    out && run && /^          / { print substr($0, 11) > out }' "$f"
done
sites="$(grep -hE 'RUNNER_TEMP/5dive-plugins" fetch ' .github/workflows/*.yml | grep -c .)"
steps=0; p1_bad=""
for s in "$TMP"/p1/*; do
  [[ -f "$s" ]] || continue
  steps=$((steps+1))
  for want in "0 0 1" "1 0 2" "99 1 4" "anon 0 2"; do
    read -r bad_n want_rc want_runs <<<"$want"
    rm -f "$TMP/p1.n"
    PATH="$TMP/bin:$PATH" P1_BAD="$bad_n" RUNNER_TEMP="$TMP" GITHUB_ENV=/dev/null \
      PLUGINS_REF=x DEVTEAM_PLUGINS_REF=x GH_TOKEN=p1tok bash -e "$s" >/dev/null 2>&1; rc=$?
    [[ "$rc $(runs p1)" == "$want_rc $want_runs" ]] \
      || p1_bad+="$(basename "$s"): $bad_n bad fetches gave rc=$rc runs=$(runs p1), want rc=$want_rc runs=$want_runs"$'\n'
  done
done
if (( steps > 0 && steps == sites )) && [[ -z "$p1_bad" ]]; then
  ok_t "P1 all $steps plugins fetch steps survive one 403, sign in to retry, and still fail on a lasting one"
else bad_t "P1 plugins fetch steps ($steps run, $sites fetch lines)" "$p1_bad"; fi

# H1/H2 — the Hermes download, with the recipe's own curl flags.
flags="$(grep -oE 'curl( -[-a-zA-Z0-9]+( [0-9]+)?)+ https://raw\.githubusercontent\.com/NousResearch' src/header.sh \
         | head -1 | sed -E 's#^curl ##; s# https://.*##')"
if [[ "$flags" != *--retry* ]]; then
  bad_t "H1 Hermes recipe curl has --retry" "flags='$flags'"
elif ! command -v python3 >/dev/null; then
  bad_t "H1 needs python3 for the local 429 server" ""
else
  cat > "$TMP/srv.py" <<'PY'
import http.server, sys, os
state = sys.argv[2]
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        n = int(open(state).read()) if os.path.exists(state) else 0
        open(state, "w").write(str(n + 1))
        if n == 0:
            self.send_response(429); self.send_header("Retry-After", "1"); self.end_headers(); return
        body = b"echo installer\n"
        self.send_response(200); self.send_header("Content-Length", str(len(body))); self.end_headers()
        self.wfile.write(body)
    def log_message(self, *a): pass
s = http.server.HTTPServer(("localhost", 0), H)
open(sys.argv[1], "w").write(str(s.server_address[1]))
s.serve_forever()
PY
  python3 "$TMP/srv.py" "$TMP/port" "$TMP/hits" & SRV_PID=$!
  for _ in $(seq 50); do [[ -s "$TMP/port" ]] && break; sleep 0.1; done
  url="http://localhost:$(cat "$TMP/port")/scripts/install.sh"
  # shellcheck disable=SC2086  # the recipe's flags, word-split as the recipe does
  if body="$(curl $flags "$url" 2>"$TMP/h1.err")" && [[ "$body" == "echo installer" ]] && [[ "$(cat "$TMP/hits")" == 2 ]]; then
    ok_t "H1 recipe flags ($flags) survive one 429"
  else bad_t "H1 recipe flags vs one 429" "body=$body hits=$(cat "$TMP/hits" 2>/dev/null)"; fi
  rm -f "$TMP/hits"
  bare="$(sed -E 's/--retry [0-9]+//' <<<"$flags")"
  # shellcheck disable=SC2086
  if ! curl $bare "$url" >/dev/null 2>&1; then ok_t "H2 mutation: without --retry the same 429 fails"
  else bad_t "H2 mutation: without --retry the 429 did not fail — H1 proves nothing" ""; fi

  # H3/H4 — the shipped function, lifted out of the source and run.
  fn="$(sed -n '/^_teams_get() {/,/^}/p' src/cmd_compose.sh)"
  rm -f "$TMP/hits"
  ( eval "$fn"; _teams_get "$url" "$TMP/h3.out" ); rc=$?
  if (( rc == 0 )) && [[ "$(cat "$TMP/h3.out")" == "echo installer" && "$(cat "$TMP/hits")" == 2 ]]; then
    ok_t "H3 team template fetch survives one bad answer"
  else bad_t "H3 team template fetch vs one bad answer" "rc=$rc hits=$(cat "$TMP/hits" 2>/dev/null)"; fi
  rm -f "$TMP/hits"
  ( eval "$(sed -E 's/--retry [0-9]+ //' <<<"$fn")"; _teams_get "$url" "$TMP/h4.out" ); rc=$?
  if (( rc == 2 )); then ok_t "H4 mutation: without --retry the same answer is an HTTP error"
  else bad_t "H4 mutation: without --retry" "rc=$rc, want 2 — H3 proves nothing"; fi
fi

echo "---"
echo "net-retry: $PASS passed, $FAIL failed"
(( FAIL == 0 ))
