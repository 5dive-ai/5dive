#!/usr/bin/env bash
# DIVE-11751 — one 503 on the nvm download left a fresh box with no Node while
# install.sh printed "✓ nvm installed" and "✓ Node.js 22" and ended on
# "installed successfully" (harness-smoke run 51864826337, pi / ubuntu-22.04).
#
# The REAL Node step and the REAL closing lines of install.sh run here, re-rooted
# at a sandbox home. curl is stubbed to answer 503 its first N times, nvm to fail
# its first M installs, and sleep to record its argument and return.
# INSTALL_SH=<file> grades another tree's installer (the negative control).
#
# Run: bash tests/install_node_download_retry_unit.sh (no root, no network)
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
TMP="$(mktemp -d)"
trap 'rc=$?; rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.." || exit 1
INSTALL_SH="${INSTALL_SH:-install.sh}"

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n' "$1"; sed 's/^/   | /' <<<"${2:-}"; }
has()   { if grep -qF -- "$2" <<<"$OUT"; then ok_t "$1"; else bad_t "$1 (no '$2')" "$OUT"; fi; }
hasnt() { if grep -qF -- "$2" <<<"$OUT"; then bad_t "$1 (found '$2')" "$OUT"; else ok_t "$1"; fi; }
is()    { if [[ "$2" == "$3" ]]; then ok_t "$1"; else bad_t "$1 (want '$3', got '$2')" "$OUT"; fi; }

node_step=$(sed -n '/^# nvm + node (needed/,/^# bun (needed/p' "$INSTALL_SH")
closing=$(sed -n '/^"\$BIN_DIR\/5dive" self-update --write-pubkey/,/^# DIVE-9324/p' "$INSTALL_SH" | sed 1d)
next_step=$(sed -n '/^# DIVE-7333: one step, the wizard/,/^echo "To upgrade later/p' "$INSTALL_SH")
[[ -n "$node_step" && -n "$closing" && -n "$next_step" ]] \
  || { bad_t "the three parts of $INSTALL_SH were found"; exit 1; }

# run <curl-503s> <nvm-install-failures>; sets OUT, RC, SLEEPS, NODE
run() {
  local box; box=$(mktemp -d "$TMP/box.XXXXXX")
  local home="$box/home/claude"; mkdir -p "$home" "$box/stubs"
  : > "$box/curls"; : > "$box/nvms"; : > "$box/sleeps"
  # What nvm's own installer does, as far as this step can see: put nvm.sh down.
  cat > "$box/nvm-installer" <<NVM
mkdir -p "$home/.nvm"
cat > "$home/.nvm/nvm.sh" <<'SH'
nvm() {
  case "\$1" in
    install)
      echo x >> "$box/nvms"
      if (( \$(wc -l < "$box/nvms") <= $2 )); then echo "curl: (22) The requested URL returned error: 503" >&2; return 3; fi
      mkdir -p "$home/.nvm/bin"; printf '#!/bin/sh\necho v22.0.0\n' > "$home/.nvm/bin/node"; chmod +x "$home/.nvm/bin/node"
      echo "Now using node v22.0.0" ;;
    use) [ -x "$home/.nvm/bin/node" ] && export PATH="$home/.nvm/bin:\$PATH" ;;
    alias) return 0 ;;
  esac
}
SH
NVM
  cat > "$box/stubs/curl" <<CURL
#!/usr/bin/env bash
echo x >> "$box/curls"
if (( \$(wc -l < "$box/curls") <= $1 )); then echo "curl: (22) The requested URL returned error: 503" >&2; exit 22; fi
cat "$box/nvm-installer"
CURL
  printf '#!/bin/sh\necho "$1" >> "%s"\n' "$box/sleeps" > "$box/stubs/sleep"
  # sudo -u claude <cmd...> => <cmd...> with claude's home
  printf '#!/usr/bin/env bash\nshift 2\nHOME="%s" exec "$@"\n' "$home" > "$box/stubs/sudo"
  chmod +x "$box/stubs/"*
  { printf '%s\n' 'set -euo pipefail' 'NODE_VERSION=22' 'offline_update() { return 1; }'
    grep -E '^(ok|say|die)\(\)' "$INSTALL_SH"
    printf '%s\n' "$node_step" "$closing" "$next_step"; } | sed "s#/home/claude#$home#g" > "$box/step.sh"
  OUT=$(PATH="$box/stubs:$PATH" bash "$box/step.sh" 2>&1); RC=$?
  SLEEPS=$(paste -sd, "$box/sleeps")
  NODE=absent; [[ -x "$home/.nvm/bin/node" ]] && NODE=present
}

echo "# every download works"
run 0 0
is    "exit 0" "$RC" 0
is    "node is there" "$NODE" present
is    "nothing waited" "$SLEEPS" ""
has   "nvm tick" "✓ nvm installed"
has   "node tick" "✓ Node.js 22"
has   "says success" "5dive installed successfully."
has   "next step is the wizard" "sudo 5dive init"

echo "# the nvm download answers 503 once, then 200"
run 1 0
is    "exit 0" "$RC" 0
is    "node is there" "$NODE" present
is    "one wait" "$SLEEPS" 5
has   "nvm tick" "✓ nvm installed"
has   "node tick" "✓ Node.js 22"
has   "says success" "5dive installed successfully."

echo "# the nvm download always answers 503"
run 99 0
is    "the rest of the install still runs" "$RC" 0
is    "node is absent" "$NODE" absent
is    "three waits, then stop" "$SLEEPS" 5,15,30
hasnt "no nvm tick" "✓ nvm installed"
hasnt "no node tick" "✓ Node.js"
hasnt "no success line" "installed successfully"
has   "says Node is missing" "Node.js is missing"
has   "names the repair" "curl -fsSL https://install.5dive.ai | sudo bash"
hasnt "does not send them to the wizard" "5dive init"

echo "# nvm arrives, the Node download fails once"
run 0 1
is    "node is there" "$NODE" present
is    "one wait" "$SLEEPS" 5
has   "node tick" "✓ Node.js 22"

echo "# nvm arrives, the Node download always fails"
run 0 99
is    "the rest of the install still runs" "$RC" 0
has   "nvm tick is true, so it prints" "✓ nvm installed"
hasnt "no node tick" "✓ Node.js"
hasnt "no success line" "installed successfully"
has   "says Node is missing" "Node.js is missing"

echo "passed=$PASS failed=$FAIL"
[[ "$FAIL" -eq 0 ]]
