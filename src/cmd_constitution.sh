# cmd_constitution.sh — DIVE-1742
# Top-level `5dive constitution` verb family. The machine-enforced constitution (guardrails,
# thresholds, veto, ship/comms) is sealed + verified by the COUNCIL machinery; this namespace is a
# solo-user-friendly front door onto it — `show` now (READ), `init` (DIVE-1701) and `set` (DIVE-1743)
# land next in the same namespace. The dashboard (DIVE-1732) consumes `constitution show --json`
# instead of parsing constitution.yaml in-browser (DIVE-1731 no-mutation line + DIVE-1700 YAML bug
# class); the engine loadConstitution is the ONE shared parser for CLI + dashboard.
#
# DIVE-4893: the council left core for a plugin (5dive-ai/5dive-council). Everything this verb family
# does with no council — parse, show, render, merge, the SOLO seal and the lineage verify — is the
# constitution kernel's (src/constitution_kernel.sh). The one thing it hands off is a MULTI-seat
# amendment, which only the council can convene: `5dive council amend` when the plugin is installed,
# otherwise a refusal naming the install line.

cmd_constitution() {
  local action="${1:-show}"
  [[ $# -gt 0 ]] && shift
  case "$action" in
    show) _constitution_show "$@" ;;
    init) _constitution_init "$@" ;;
    set|edit) _constitution_set "$action" "$@" ;;
    verify) _constitution_verify_cmd "$@" ;;
    floor-rx) _constitution_floor_rx "$@" ;;
    -h|--help|help)
      cat >&2 <<'CONSTITUTION_HELP'
5dive constitution — view + amend the machine-enforced constitution (guardrails, thresholds, veto, seal state)

  sudo 5dive constitution init [--force] [--json]
      SEED path. Write the full default constitution.yaml — GUARDRAILS first
      (hard_gates / ship / comms, what a solo user edits), then the Council keys present but
      DORMANT and commented as optional. Creates NO council genesis/lineage: a one-agent user
      seeds + edits guardrails with zero Council. UNSEALED — edit it, then 'constitution edit' to
      seal. REFUSES to clobber a Council-sealed constitution (amend those via 'council amend');
      refuses an existing unsealed file unless --force.

  5dive constitution show [--json]
      Read the enforced constitution as ONE envelope: hard_gates (per-class ERE + default/custom
      flag), ship / comms, thresholds, veto, the sealed + live digest (sealedDigest is null when no
      council has sealed), drift + council-verify status, and the amendment receipts. Read-only, no
      root. --json emits the machine envelope the dashboard consumes.

  echo '{"hard_gates":{...},"ship":{"require_ci":true},"comms":{"public_requires_human":true}}' | sudo 5dive constitution set --json
      BROWSER-callable STRUCTURED write (the dashboard EDIT contract). Reads a JSON patch
      of the SOLO-editable guardrail fields from STDIN, MERGES it into the CURRENT constitution, and
      re-serializes + validates the YAML entirely in the CLI (no browser YAML:). Only
      hard_gates / ship / comms are settable — governance keys (council/quorum/veto/thresholds) are
      unreachable here (amend those via 'council amend'). Seals via the SAME routing as 'set --file='
      and emits the 'constitution show --json' envelope on success. A multi-seat council -> returns the
      machine amend-route and NEVER clobbers. Runs root over the exec tunnel: sudo.

  sudo 5dive constitution set --file=<constitution.yaml> [--principal=<human:agent|tg:id>] [--dry-run] [--json]
      WRITE path. Validate the proposed doc via the SAME parser as `show`, then route by mode:
        · a real multi-seat COUNCIL governs  -> a constitutional amendment (council amend:
          2/3 + full quorum + founder veto); sealed on pass, untouched on non-pass.
        · SOLO (no council, or a single-principal genesis) -> direct-seal via a single-principal
          genesis (no convene, no quorum/liveness). --principal names the solo authority the first
          time (default human:<you>); re-seals inherit it. Root-owned write, so run under sudo.
      Honors the sealed digest is the authority; a later hand-edit drifts + fails closed.

  sudo 5dive constitution edit [--json]
      Open the current constitution (or the v0 default) in $EDITOR, then seal the edited bytes via
      the same routing as `set`. No-op if you exit without changes.

  sudo 5dive constitution verify [--json]
      Verify the seal: the lineage hash chain is intact, every record re-seals to its stored digest
      on the root gate-proof rail, and the live constitution.yaml matches its sealed digest. Exits
      non-zero on any failure (fail-closed). What `council verify` reported before the council
      became a plugin; the plugin's `council verify` reaches the same verdict. Needs root (the key).

  5dive constitution floor-rx
      Print the SHIPPED tier-2 human-gate floor regex — the one `task need` enforces when the
      constitution is absent, invalid or drifted. The council plugin's `council floor-diff` reads it.

  (init → seeds the full default; today `set`/`edit` seal a proposed file.)
CONSTITUTION_HELP
      ;;
    *) fail "$E_USAGE" "unknown: 5dive constitution $action (want: show|init|set|edit|verify|floor-rx)" ;;
  esac
}

# DIVE-4893: the shipped tier-2 floor, for the council plugin's floor-diff (a plugin cannot read core's
# globals in-process). Plain text, one line, no JSON wrapper: a caller captures it verbatim.
_constitution_floor_rx() {
  [[ $# -eq 0 ]] || fail "$E_USAGE" "constitution floor-rx takes no arguments"
  printf '%s\n' "$_GATE_T2_FLOOR_RX"
}

# DIVE-4893: the solo box's `council verify`. The kernel computes the verdict; this is its front door.
_constitution_verify_cmd() {
  require_node "constitution verify"
  local a
  for a in "$@"; do
    case "$a" in
      --json) JSON_MODE=1 ;;
      -h|--help) cmd_constitution --help; return 0 ;;
      *) fail "$E_USAGE" "unknown flag for constitution verify: $a" ;;
    esac
  done
  [[ -f "$COUNCIL_LINEAGE" ]] || fail "$E_VALIDATION" "nothing to verify — no constitution has been sealed on this box (seal one: sudo 5dive constitution edit)"
  local dir res rc=0
  dir="$(mktemp -d -t 5dive-constitution-verify.XXXXXX)" || fail "$E_GENERIC" "mktemp failed"
  _constitution_write_runtime "$dir"
  res="$(_constitution_verify "$dir")" || rc=$?
  rm -rf "$dir"
  if (( JSON_MODE )); then
    jq -c --argjson ok "$([[ $rc -eq 0 ]] && echo true || echo false)" '{ok:$ok, data:.}' <<<"$res"
  elif (( rc == 0 )); then
    echo "constitution verify: OK — $(jq -r .records <<<"$res") record(s), chain intact + every record re-seals + constitution matches its sealed digest"
  else
    echo "constitution verify: FAILED" >&2
    jq -r '(if .chainOk then empty else "  chain: " + (.chain.reason // "broken") end),
           (if .resealOk then empty else "  re-seal: " + .resealBad end),
           (if .constitutionOk then empty else "  constitution: " + .constitution end)' <<<"$res" >&2
  fi
  # A failed verify has reported its reason on both rails, so it is a deliberate non-zero exit,
  # not a silent one (the DIVE-2711 double-report the council's verify once had).
  (( rc == 0 )) || { mark_reported; return "$E_GENERIC"; }
}

# Run `5dive council <args>` through the council plugin as a CHILD (not an exec, so the caller's
# temp dir survives and its trap still cleans it). 127 when no installed plugin claims `council`.
_constitution_council() {
  [[ -n "$(_plugin_verb_claims council 2>/dev/null)" ]] || return 127
  ( _plugin_dispatch_verb council "$@" )
}

# Compose the DIVE-1742 read envelope. node parses the constitution + lineage receipts (the shared
# loadConstitution parser); bash supplies the ROOT-sealed digests + the chain-verify passthrough (it
# owns the gate-proof key). Read-only: needs no root, never mutates.
_constitution_show() {
  require_node "constitution show"
  local a
  for a in "$@"; do
    case "$a" in
      --json) JSON_MODE=1 ;;
      -h|--help) cmd_constitution --help; return 0 ;;
      *) fail "$E_USAGE" "unknown flag for constitution show: $a" ;;
    esac
  done
  local dir path sealed live verify_file="" envelope rc=0 genesis_exists=0
  path="$(_constitution_path)"
  sealed="$(_constitution_sealed_digest 2>/dev/null || true)"
  live="$(_constitution_live_digest 2>/dev/null || true)"
  [[ -f "$COUNCIL_GENESIS" ]] && genesis_exists=1
  dir="$(mktemp -d -t 5dive-constitution-show.XXXXXX)" || fail "$E_GENERIC" "mktemp failed"
  _constitution_write_runtime "$dir"
  # Chain-verify status (re-seals each record; root owns the key). Best-effort: captured when a
  # lineage exists and the verify passes, else the envelope's verify field stays null. A verify that
  # can't run (no key / no root) or fails never fails the READ — the same null `council verify
  # --json | jq .data` produced under pipefail before the council left core.
  if [[ -f "$COUNCIL_LINEAGE" ]]; then
    verify_file="$dir/verify.json"
    if ! _constitution_verify "$dir" > "$verify_file" 2>/dev/null || [[ ! -s "$verify_file" ]]; then
      verify_file=""
    fi
  fi
  envelope="$(node "$dir/constitution-cli.mjs" constitution-show \
    --path="$path" --sealed="$sealed" --live="$live" --genesis-exists="$genesis_exists" \
    --lineage="$COUNCIL_LINEAGE" ${verify_file:+--verify-file="$verify_file"})" || rc=$?
  rm -rf "$dir"
  [[ "$rc" -eq 0 && -n "$envelope" ]] || fail "$E_GENERIC" "constitution show failed to compose the envelope"
  if (( JSON_MODE )); then
    printf '%s\n' "$envelope" | jq '{ok:true,data:.}'
  else
    _constitution_show_human "$envelope"
  fi
}

# Human render — a compact, honest snapshot (dashboard uses --json; this is the terminal view).
_constitution_show_human() {
  local env="$1"
  printf '%s' "$env" | jq -r '
    "Constitution  (" + (.source) + (if .valid then "" else "; INVALID: " + (.error // "") end) + ")\n" +
    "  file:    " + (.path // "(defaults)") + "\n" +
    "  sealed:  " + (if .sealedDigest == null then "(none — no council seal)" else (.sealedDigest[0:16] + "…") end) +
      (if .drifted then "   ⚠ DRIFT: " + (.driftReason // "") else "" end) + "\n" +
    "  verify:  " + (if .verify == null then "(not run)" else ("verified=" + (.verify.verified|tostring) + " chain=" + (.verify.chain|tostring) + " constitutionOk=" + (.verify.constitutionOk|tostring)) end) + "\n" +
    "  ship.require_ci: " + ((.ship.require_ci // "(unset)")|tostring) +
      "   comms.public_requires_human: " + ((.comms.public_requires_human // "(unset)")|tostring) + "\n" +
    "  hard_gates:\n" +
    ( [ .hard_gates | to_entries[] | "    - " + .key + " (" + (.value|tostring|.[0:52]) + (if (.value|length)>52 then "…" else "" end) + ")" ] | join("\n") ) + "\n" +
    "  amendments: " + ((.amendments|length)|tostring) + " sealed record(s)"
  '
}

# DIVE-1701 — SEED path. `constitution init` writes the full default constitution.yaml so a SOLO
# user who never wants a Council can still seed + edit the machine-enforced guardrails (hard_gates /
# ship / comms). It creates NO genesis/lineage: the Council governance keys are written present-but-
# DORMANT (they only take effect once `5dive council init` seals a real Council). The file is left
# UNSEALED — the solo user edits it, then `constitution edit`/`set` direct-seals it. Anti-clobber:
# HARD-refuses to overwrite a Council-SEALED constitution (route to `council amend`), and refuses an
# existing unsealed file unless --force. (v0.15 enforcement reads hard_gates independent of any
# Council; that wiring is out of scope here — this is the seed + the guard.)
_constitution_init() {
  require_node "constitution init"
  local force=0 a
  for a in "$@"; do
    case "$a" in
      --force)   force=1 ;;
      --json)    JSON_MODE=1 ;;
      -h|--help) cmd_constitution --help; return 0 ;;
      *) fail "$E_USAGE" "unknown flag for constitution init: $a" ;;
    esac
  done
  local cpath; cpath="$(_constitution_path)"

  # Anti-clobber (HARD): a Council has SEALED a constitution into the lineage. `init` must NEVER
  # silently rewrite governed policy — route to the sanctioned amend path. --force does NOT override.
  local sealed; sealed="$(_constitution_sealed_digest 2>/dev/null || true)"
  if [[ -n "$sealed" ]]; then
    fail "$E_VALIDATION" "this constitution is already SEALED (${sealed:0:12}…) — change it through the seal, not over it: sudo 5dive constitution edit (a multi-seat council routes that to 'council amend')"
  fi

  # Anti-clobber (soft): an unsealed constitution.yaml already exists — don't blow away hand edits
  # without an explicit --force.
  if [[ -f "$cpath" && $force -eq 0 ]]; then
    fail "$E_VALIDATION" "$cpath already exists (unsealed) — pass --force to replace it, or run: sudo 5dive constitution edit"
  fi

  local dir; dir="$(mktemp -d -t 5dive-constitution-init.XXXXXX)" || fail "$E_GENERIC" "mktemp failed"
  # shellcheck disable=SC2064
  trap "rm -rf '$dir'" RETURN
  _constitution_write_runtime "$dir"

  mkdir -p "$(dirname "$cpath")" 2>/dev/null || true
  if { [[ -e "$cpath" ]] && [[ ! -w "$cpath" ]]; } || { [[ ! -e "$cpath" ]] && [[ ! -w "$(dirname "$cpath")" ]]; }; then
    fail "$E_PERMISSION" "cannot write $cpath (need write access — re-run with sudo if it is root-owned): sudo 5dive constitution init"
  fi

  # Render the default (guardrails-first, Council keys dormant) and validate it parses BEFORE placing
  # it (ONE parser, fail-closed) — never leave a broken governance file on disk.
  local tmp="$dir/constitution.yaml"
  node "$dir/constitution-cli.mjs" constitution-render > "$tmp" || fail "$E_GENERIC" "could not render the default constitution"
  node "$dir/constitution-cli.mjs" constitution --path="$tmp" | jq -e '.valid == true' >/dev/null 2>&1 \
    || fail "$E_VALIDATION" "the rendered default constitution did not validate — refusing to write it (fail-closed)"
  ( umask 022; cat "$tmp" > "$cpath" ) || fail "$E_GENERIC" "could not write $cpath"

  if (( JSON_MODE )); then
    jq -nc --arg p "$cpath" '{ok:true,data:{path:$p,sealed:false,council:"dormant",wrote:true}}'
  else
    echo "constitution init: wrote the default guardrails to $cpath (UNSEALED, no Council)." >&2
    echo "  Edit the hard_gates / ship / comms guardrails, then seal them with: sudo 5dive constitution edit" >&2
    echo "  The Council keys are present but DORMANT — they only activate after: sudo 5dive council init" >&2
  fi
  return 0
}

# DIVE-1743 — WRITE path. `constitution set --file=` / `constitution edit`. Validate the proposed
# constitution via the SAME engine normalizer as the read verb (ONE parser, fail-closed), then route:
#   ORG  — a real MULTI-seat council governs -> a constitutional amendment via `council amend`
#          (2/3 + full quorum + founder veto). Sealed on pass, left untouched on a non-pass.
#   SOLO — no genesis, or a single-principal (solo) genesis -> DIRECT-seal via `council init` with a
#          single-principal genesis: NO convene, no quorum / DIVE-1739 liveness (no seats to poll).
#          Reuses the exact council lineage + ROOT-seal machinery, so DIVE-1695 drift detection and
#          `council verify` work identically. --principal names the solo authority the first time
#          (default human:<you>); re-seals inherit it from the existing genesis.
# Both write paths are root-owned (COUNCIL_DIR + constitution.yaml) => sudo (inherited from init/amend).
# <file>: let the caller edit it. Through sudo the editor runs as the account that
# called, on that account's own copy, which is then read back with its access.
_constitution_edit_copy() {
  if ! _own_rights_at_root || ! _sudo_caller >/dev/null; then "${EDITOR:-vi}" "$1"; return; fi
  local copy rc=0
  copy=$(_own_rights_run mktemp -t 5dive-constitution.XXXXXX) || return 1
  _own_rights_write "$copy" 077 <"$1" && _own_rights_run "${EDITOR:-vi}" "$copy" \
    && _own_rights_run cat -- "$copy" >"$1" || rc=1
  _own_rights_run rm -f -- "$copy" || :
  return "$rc"
}
_constitution_set() {
  local verb="${1:-set}"; [[ $# -gt 0 ]] && shift
  require_node "constitution $verb"
  command -v jq   >/dev/null 2>&1 || fail "$E_NOT_INSTALLED" "constitution $verb needs jq on PATH"
  local file="" principal="" dry=0 a named=""
  for a in "$@"; do
    case "$a" in
      --file=*)      file="${a#--file=}" ;;
      --principal=*) principal="${a#--principal=}" ;;
      --dry-run)     dry=1 ;;
      --json)        JSON_MODE=1 ;;
      -h|--help)     cmd_constitution --help; return 0 ;;
      *) fail "$E_USAGE" "unknown flag for constitution $verb: $a" ;;
    esac
  done

  local dir; dir="$(mktemp -d -t 5dive-constitution-set.XXXXXX)" || fail "$E_GENERIC" "mktemp failed"
  # shellcheck disable=SC2064
  trap "rm -rf '$dir'" RETURN
  _constitution_write_runtime "$dir"

  # `edit`: materialize the CURRENT constitution (or the v0 default when none) into a scratch file,
  # open $EDITOR on it, then seal the edited bytes through the same routing as `set`. No-op on no change.
  if [[ "$verb" == "edit" ]]; then
    [[ -z "$file" ]] || fail "$E_USAGE" "constitution edit opens \$EDITOR — pass no --file (use 'set --file=' for a non-interactive write)"
    local cur scratch before after
    cur="$(_constitution_path)"; scratch="$dir/constitution.yaml"
    if [[ -f "$cur" ]]; then cp "$cur" "$scratch"; else node "$dir/constitution-cli.mjs" constitution-render > "$scratch"; fi
    before="$(sha256sum < "$scratch" | awk '{print $1}')"
    _constitution_edit_copy "$scratch" || fail "$E_GENERIC" "editor exited non-zero — constitution unchanged"
    after="$(sha256sum < "$scratch" | awk '{print $1}')"
    [[ "$before" != "$after" ]] || { echo "constitution edit: no changes — nothing to seal" >&2; return 0; }
    file="$scratch"
  fi

  # DIVE-1751 — browser-callable STRUCTURED write. `constitution set --json` with NO --file reads a JSON
  # patch of the solo-editable guardrail fields {hard_gates,ship,comms} from STDIN, MERGES it into the
  # CURRENT constitution, and re-serializes a valid constitution.yaml — all in the CLI (the browser never
  # authors governance YAML: DIVE-1700). It then flows through the EXACT SAME validate + seat-count route
  # + seal path as `set --file=`. On a solo seal it emits the `constitution show --json` envelope the
  # dashboard (DIVE-1750) consumes; on a real multi-seat council it returns the machine amend-route and
  # NEVER clobbers. Governance keys (council/quorum/veto/thresholds) are unreachable via this path.
  local stdin_write=0
  if [[ "$verb" == "set" && -z "$file" ]] && (( JSON_MODE )); then
    stdin_write=1
    [[ ! -t 0 ]] || fail "$E_USAGE" "constitution set --json reads a JSON patch from STDIN — pipe it in, or use 'set --file=' for a full YAML write"
    local cur_path merged="$dir/merged.yaml" merr
    cur_path="$(_constitution_path)"
    if ! merr="$(node "$dir/constitution-cli.mjs" constitution-merge --path="$cur_path" 2>&1 >"$merged")"; then
      fail "$E_VALIDATION" "constitution set --json: ${merr:-could not merge the structured fields} — nothing sealed (fail-closed)"
    fi
    file="$merged"
  fi

  [[ -n "$file" ]] || fail "$E_USAGE" "constitution $verb needs --file=<constitution.yaml>, or 'set --json' with a JSON patch on STDIN"
  # DIVE-12087: a file the caller named is read with its access, once. The council, a
  # plugin that runs as the caller, is given the caller's own path.
  named="$file"
  if [[ -f "$file" && "$file" != "$dir"/* ]]; then _own_rights_take file "$file" || fail "$E_NOT_FOUND" "no such file: $named"; fi
  [[ -f "$file" ]] || fail "$E_NOT_FOUND" "no such file: $named"
  # ONE parser: validate the proposed doc with the SAME engine normalizer the read verb uses.
  # loadConstitution always exits 0 (it emits {valid, error} in the payload, defaulting when a file
  # can't parse), so gate on the `valid` flag — not the exit code — and surface its error. Fail-closed.
  local vout vvalid
  vout="$(node "$dir/constitution-cli.mjs" constitution --path="$file" 2>/dev/null)"
  vvalid="$(printf '%s' "$vout" | jq -r '.valid // false' 2>/dev/null)"
  [[ "$vvalid" == "true" ]] \
    || fail "$E_VALIDATION" "the proposed $named is not a valid constitution ($(printf '%s' "$vout" | jq -r '.error // "parse error"' 2>/dev/null)) — refusing to seal it (fail-closed)"

  # Route by mode: a REAL council = a sealed genesis whose head roster has MORE THAN ONE seat -> org
  # amend. No genesis, or a single-principal (solo) genesis -> direct seal. seatCount from the SEALED
  # lineage head (the same source `council amend` reads its roster from).
  local seat_count=0
  if [[ -f "$COUNCIL_GENESIS" && -f "$COUNCIL_LINEAGE" ]]; then
    seat_count="$(jq -sr 'map(select(.record.seats != null and (.record.seats|length)>0)) | (last.record.seats|length) // 0' "$COUNCIL_LINEAGE" 2>/dev/null)"
    [[ "$seat_count" =~ ^[0-9]+$ ]] || seat_count=0
  fi

  if [[ "$seat_count" -gt 1 ]]; then
    # DIVE-1751: the browser-callable STRUCTURED write NEVER convenes/clobbers a real council. A
    # multi-seat council governs -> return the machine amend-route so the dashboard renders read-only
    # and points at `council amend`. (The dashboard already gates edit-vs-readonly on seatCount>1, per
    # DIVE-1742; this is the fail-closed server-side backstop.) No seal, no convene, nothing touched.
    if (( stdin_write )); then
      jq -nc --argjson n "$seat_count" '{ok:true,data:{mode:"council",seats:$n,sealed:false,route:"council amend (constitutional)",reason:"a multi-seat council governs this constitution — structured writes are refused; amend via a constitutional council motion"}}'
      return 0
    fi
    # ORG-with-council: hand the proposed file to `council amend`, which owns validate -> convene
    # (constitutional class) -> seal-FIRST -> swap. We only route; it does the governance.
    if (( dry )); then
      if (( JSON_MODE )); then jq -nc --argjson n "$seat_count" '{ok:true,data:{mode:"council",seats:$n,dryRun:true,route:"council amend (constitutional)"}}'
      else echo "constitution $verb: a $seat_count-seat council governs — would convene a constitutional amendment (council amend)"; fi
      return 0
    fi
    # DIVE-4893: the amendment is the council plugin's. Run it as a child so this temp dir (which
    # may hold the edited file) outlives it; without the plugin, refuse — never seal around a council.
    local arc=0
    _constitution_council amend --file="$named" || arc=$?
    if (( arc == 127 )); then
      fail "$E_NOT_INSTALLED" "a $seat_count-seat council governs this constitution, and amending it is a council motion — the council is a plugin now. Install it once: 5dive plugin add 5dive-ai/5dive-council"
    fi
    return "$arc"
  fi

  # ---- SOLO direct-seal --------------------------------------------------------------------------
  local cpath; cpath="$(_constitution_path)"
  mkdir -p "$COUNCIL_DIR" 2>/dev/null || true
  if [[ ! -w "$COUNCIL_DIR" ]]; then
    fail "$E_PERMISSION" "constitution $verb writes root-owned governance files — run: sudo 5dive constitution $verb --file=$named"
  fi

  # A solo genesis already present -> re-seal (init --force), inheriting its principal. Otherwise a
  # first-time seal: --principal (or default human:<you>). init resolves + fails closed on a bad one.
  local forced="" existing_principal=""
  if [[ "$seat_count" -ge 1 && -f "$COUNCIL_GENESIS" ]]; then
    forced="--force"
    existing_principal="$(jq -r '.veto.principal // empty' "$COUNCIL_GENESIS" 2>/dev/null)"
  fi
  [[ -n "$principal" ]] || principal="$existing_principal"
  [[ -n "$principal" ]] || principal="human:$(id -un 2>/dev/null || echo solo)"
  local seat_id="${principal#*:}"; seat_id="${seat_id//[^A-Za-z0-9_-]/_}"; [[ -n "$seat_id" ]] || seat_id="solo"

  if (( dry )); then
    if (( JSON_MODE )); then jq -nc --arg p "$principal" --arg s "$seat_id" --argjson f "$([[ -n "$forced" ]] && echo true || echo false)" \
      '{ok:true,data:{mode:"solo",dryRun:true,principal:$p,seat:$s,reseal:$f,route:"solo seal (direct-seal, no convene)"}}'
    else echo "constitution $verb: would direct-seal (solo, principal=$principal, seat=$seat_id${forced:+, re-seal}) — no convene"; fi
    return 0
  fi

  # Place the proposed constitution as the LIVE file before init so init digests + seals ITS bytes
  # (init only renders the v0 default when no file exists). init then builds a single-principal
  # genesis, seals the constitution digest into it, and hash-chains the lineage — all with no convene.
  ( umask 022; cat "$file" > "$cpath" ) || fail "$E_GENERIC" "could not write the constitution to $cpath"
  # The structured (browser) write emits ONE envelope — the `constitution show --json` view below — so
  # swallow the seal's own JSON_MODE genesis envelope here (it would otherwise concatenate a second JSON
  # object onto stdout and break the dashboard's single-envelope parse). The file writes still happen.
  if (( stdin_write )); then
    _constitution_solo_seal "$dir" --seats="$seat_id:chair" --veto="$principal" $forced >/dev/null
  else
    _constitution_solo_seal "$dir" --seats="$seat_id:chair" --veto="$principal" $forced
  fi
  local rc=$?
  if (( rc != 0 )); then
    fail "$E_GENERIC" "solo direct-seal failed (seal rc=$rc) — $cpath may be updated but UNSEALED; re-run once fixed"
  fi
  # DIVE-1751: the browser-callable structured write emits the `constitution show --json` envelope the
  # dashboard consumes directly (the freshly sealed digest + guardrails, read back through the one parser).
  if (( stdin_write )); then
    _constitution_show --json
    return 0
  fi
  if (( ! JSON_MODE )); then
    echo "constitution $verb: SOLO direct-seal OK — sealed $cpath under a single-principal genesis (principal=$principal). No convene; DIVE-1695 drift + council verify now apply." >&2
  fi
  return 0
}
