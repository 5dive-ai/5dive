#!/usr/bin/env bash
# DIVE-12078 unit: no code path gives the agents' group write access to the
# shared Hermes folder. Agents run Hermes from it and read the login there, so
# every mode set on it must keep group read and search, and must not add write.
# A sandboxed agent is not in that group (it reaches /home/claude by its own ACL
# entry), so others must be able to pass through too, and neither list nor write:
# at 2750 a sandboxed Hermes agent died at start with exit 126.
# Hermes itself puts the folder back to 0700 at every login write, which is why
# the 5dive-hermes-perms units exist: they stay, with a closed mode.
# Reads the source only. No root, no network, nothing real is touched.
#   bash tests/hermes_shared_dir_closed_unit.sh
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
TMP="$(mktemp -d /tmp/hermes-dir-closed-unit.XXXXXX)"

pass=0; fail=0
ok()  { echo "ok   - $1"; pass=$((pass+1)); }
bad() { echo "FAIL - $1"; fail=$((fail+1)); }

# modes_in <file> — "<line>:<mode>" for each chmod or `install -d -m` whose
# target is the shared folder itself: spelled out, through $hermes_home (the
# key setup), or as /home/claude/.${type} (linking a login). Comments are skipped.
modes_in() {
  awk '
    /^[[:space:]]*#/ { next }
    { line = $0
      while (match(line, /(chmod|install -d -m) +[0-7][0-7][0-7][0-7]?[^;&|]*/)) {
        cmd = substr(line, RSTART, RLENGTH); line = substr(line, RSTART + RLENGTH)
        if (cmd !~ /(\/home\/claude\/\.hermes|\$\{?hermes_home\}?|\/home\/claude\/\.\$\{type\})"?([[:space:]]|$)/) continue
        match(cmd, /[0-7][0-7][0-7][0-7]?/); print FNR ":" substr(cmd, RSTART, RLENGTH)
      } }' "$1"
}
closed() { (( (8#$1 & 8#026) == 0 )); }  # no group write, others neither read nor write
usable() { (( (8#$1 & 8#050) == 8#050 )); }
passable() { (( (8#$1 & 8#001) == 1 )); }  # not asked of the line shared with Codex

# The reader itself: it must see an open mode, and must not see its neighbours.
cat > "$TMP/probe" <<'P'
# chmod 1775 /home/claude/.hermes
ExecStart=/bin/chmod 1775 /home/claude/.hermes
{ a && chmod 2750 /home/claude/.hermes; } && b
install -d -m 0775 -o claude -g claude "$hermes_home"
install -d -m 2770 -o claude -g claude "/home/claude/.${type}"
chmod 0640 "/home/claude/.hermes/auth.json"
chmod 700 "$HOME/.hermes"
P
got=$(modes_in "$TMP/probe" | paste -sd' ')
[[ "$got" == "2:1775 3:2750 4:0775 5:2770" ]] && ok "the reader finds the folder's modes and nothing else" \
  || bad "the reader found '$got'"

# The line shared with Codex must not be the one Hermes takes.
awk '/install -d -m 2751 -o claude -g claude \/home\/claude\/\.hermes/ { h = NR } /install -d -m [0-7]+ .*\/home\/claude\/\.\$\{type\}/ { c = NR } END { exit !(h && c && h < c) }' src/cmd_auth.sh \
  && ok "linking a login: Hermes has its own line before the shared one" || bad "linking a login: Hermes takes the line shared with Codex"

# Every place known to set the mode is still found, so a rename cannot make this
# test pass by finding nothing.
for f in systemd/5dive-hermes-perms.service install.sh src/header.sh src/cmd_agent_create.sh src/cmd_auth.sh; do
  [[ -n "$(modes_in "$f")" ]] && ok "$f: a mode is found" || bad "$f: no mode found; if it no longer sets one, drop it from this list"
done

while IFS= read -r f; do
  while IFS=: read -r n m; do
    [[ -n "$m" ]] || continue
    closed "$m" && ok "$f:$n: $m, agents cannot write" || bad "$f:$n: $m lets every agent write in the shared Hermes folder"
    usable "$m" && ok "$f:$n: $m, agents can read and pass through" || bad "$f:$n: $m stops agents from starting Hermes"
    grep -qF '/home/claude/.${type}' <<<"$(sed -n "${n}p" "$f")" && continue
    passable "$m" && ok "$f:$n: $m, a sandboxed agent can pass through" || bad "$f:$n: $m stops a sandboxed agent from starting Hermes"
  done < <(modes_in "$f")
done < <(printf '%s\n' install.sh; find src systemd bin -type f | sort)

echo "$pass pass, $fail fail"
(( fail == 0 ))
