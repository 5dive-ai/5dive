#!/usr/bin/env bash
# DIVE-1318: dashboard --model override reaches hermes/openclaw BYO providers.
# _apply_byo_hermes/_apply_byo_openclaw shell out to sudo + real binaries, so we
# assert structurally (against the parsed function bodies) that an operator
# --model is threaded through and wins over the per-provider catalog default.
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
trap 'rc=$?; echo "HARNESS-RC=$rc"' EXIT   # DIVE-2692: fires on every exit path (incl. SKIP/precondition-fail early-exits); folds in tempdir cleanup so the two EXIT traps don't clobber each other.
cd "$(dirname "$0")/.."
SRC=src
# DIVE-10882: the defaults now read the provider's live model list; this
# harness grades the literal fallback, so no list is reachable here.
export FIVEDIVE_MODEL_CATALOG_OFFLINE=1 MODEL_CATALOG_DIR=/nonexistent/model-catalog
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh lib/models.sh lib/model_catalog.sh cmd_auth.sh cmd_agent_create.sh; do
  # shellcheck source=/dev/null
  source "$SRC/$f" 2>/dev/null || { echo "source FAIL: $f"; exit 7; }
done
set +e

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }

# apply_byo_provider forwards its 5th arg ($model) to hermes AND openclaw, not
# just claude — otherwise a dashboard --model is silently dropped for them.
disp=$(declare -f apply_byo_provider)
grep -Eq '_apply_byo_hermes "\$native" "\$canonical" "\$api_key" "\$profile" "\$model"' <<<"$disp" \
  && ok_t "apply_byo_provider forwards \$model to hermes" \
  || bad_t "hermes not passed \$model" "$disp"
grep -Eq '_apply_byo_openclaw "\$native" "\$canonical" "\$api_key" "\$profile" "\$model"' <<<"$disp" \
  && ok_t "apply_byo_provider forwards \$model to openclaw" \
  || bad_t "openclaw not passed \$model" "$disp"

# hermes accepts override_model ($5) and uses it in place of the catalog
# default on BOTH the moonshot env-var path and the general auth-add path.
h=$(declare -f _apply_byo_hermes)
grep -q 'override_model="${5:-}"' <<<"$h" \
  && ok_t "_apply_byo_hermes binds override_model=\$5" \
  || bad_t "hermes missing override_model param" "$h"
[[ $(grep -c 'override_model:-$(byo_runtime_default_model hermes' <<<"$h") -eq 2 ]] \
  && ok_t "_apply_byo_hermes override wins on both model paths" \
  || bad_t "hermes override not applied on both paths" "$h"

# openclaw accepts override_model and prefers it over OPENCLAW_PROVIDER_MODEL.
o=$(declare -f _apply_byo_openclaw)
grep -q 'override_model="${5:-}"' <<<"$o" \
  && ok_t "_apply_byo_openclaw binds override_model=\$5" \
  || bad_t "openclaw missing override_model param" "$o"
grep -qF 'override_model:-$(byo_runtime_default_model openclaw' <<<"$o" \
  && ok_t "_apply_byo_openclaw override wins over catalog default" \
  || bad_t "openclaw override not applied" "$o"

# Backward-compat: a 4-arg call (auth re-login path) still resolves to the
# catalog default (override_model defaults to empty).
# DIVE-2809 gave `auth set` its own --model/--base-url, so the call is now 6-arg
# and forwards both. Anchor on that shape: the arm exists to catch the forward
# being DROPPED, and a fallback that ok_t's either way cannot (it did not).
grep -q 'apply_byo_provider "$type" "$byo_provider" "$api_key" "$profile" "$byo_model" "$base_url"$' src/cmd_auth.sh \
  && ok_t "auth set forwards \$model (and \$base_url) to apply_byo_provider" \
  || bad_t "auth set no longer forwards \$model to apply_byo_provider" \
           "$(grep -n 'apply_byo_provider "\$type"' src/cmd_auth.sh)"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
