#!/usr/bin/env bash
# DIVE-9650 mutants. Sourced by tests/heartbeat_codex_quota_probe_unit.sh when
# MUTANT=<n> is set; each must turn that harness red. Run all:
#   for m in 1 2 3 4; do MUTANT=$m bash tests/heartbeat_codex_quota_probe_unit.sh >/dev/null && echo "m$m SURVIVED" || echo "m$m killed"; done
set -uo pipefail
# DIVE-2211: name the tree this harness grades (tests/lib/grading_tree.sh).
. "$(dirname "${BASH_SOURCE[0]}")/../lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2

# m1: the measured early reset is never folded in (the next tick re-parks).
mutant_1() {
  codex_quota_with_early() { [[ -n "${1:-}" ]] && printf '%s\n' "$1"; return 0; }
}

# m2: the release restarts the seat, as the Claude path does.
mutant_2() {
  eval "$(declare -f _hb_quota_probe_release_codex | sed 's/released=\$((released + 1))/released=$((released + 1)); systemctl restart "5dive-agent@${seat}.service"/')"
}

# m3: every walled seat on a login is probed, not one per login.
mutant_3() {
  eval "$(declare -f _hb_quota_probe_codex_pass | sed 's/<<< "\$pairs" | sort -u)/<<< "$pairs")/')"
}

# m4: the release ignores the operator park.
mutant_4() {
  _hb_agent_is_parked() { return 1; }
}
