# DIVE-1002 + DIVE-6410 + DIVE-7143: the tier of a new seat whose create names
# no --isolation. $1 = how many agents the registry holds before this one.
# Under by-role (box_seat_rule, the default) a seat created on its own has no
# team lead, so it is admin; team import names a member's standard itself.
_create_default_isolation() {
  local rule=by-role
  declare -F box_seat_rule >/dev/null 2>&1 && rule=$(box_seat_rule)
  case "$rule" in
    standard) [[ "$1" == "0" ]] && printf 'admin' || printf 'standard' ;;
    *)        printf 'admin' ;;
  esac
}

create_agent_user() {
  # DIVE-1002: least-privilege by default — callers pass an explicitly resolved
  # tier (cmd_create resolves standard-by-default + bootstrap-admin). The
  # fallback here is 'standard', never 'admin', so no path silently grants root.
  local name="$1" isolation="${2:-standard}" can_push="${3:-0}"
  local can_deploy="${4:-0}"     # INST-5: the broker's delegated-deploy surface
  local user="agent-${name}"
  if ! id -u "$user" &>/dev/null; then
    adduser --disabled-password --gecos "" "$user" >/dev/null
  fi
  # Admin/standard join the claude group (shared workspace access); sandboxed stays isolated.
  # DIVE-3294: this ONE predicate decides both the group membership and whether the
  # home is minted traversable. Do not add a second `!= sandboxed` test elsewhere in
  # this function: two predicates encoding one policy is how a sandboxed agent ends up
  # group-claude on one path and not the other, with nothing failing loudly on drift.
  # AGENT_SHARED_GROUP is the same STATE_DIR-style test seam as AGENT_HOME_ROOT, and it
  # is the single source of the group name so the membership line and the home group
  # cannot disagree.
  local shared_group="${AGENT_SHARED_GROUP:-claude}"
  # DIVE-5805: NOT systemd-journal. That group reads the whole system journal,
  # and sudo logs every argv and preserved variable into it with its value, so
  # membership was a read of every key that ever crossed a sudo line. The seat
  # still reads its OWN processes' output without it: journald's default
  # SplitMode=uid writes them to user-<uid>.journal, which carries a read ACL
  # for that uid (`journalctl -u 5dive-agent@<me>` / `5dive agent logs <me>`).
  local groups=""
  if [[ "$isolation" != "sandboxed" ]]; then
    groups="${shared_group}"
    # DIVE-3294: adduser mints the home 0750 with a PRIVATE group of one (HOME_MODE in
    # /etc/login.defs + USERGROUPS=yes), so no sibling can traverse it. A worktree an
    # agent puts in its own home is then unstattable from every other seat, prints as
    # `prunable` in their `git worktree list` while fully intact, and the next prune
    # anywhere in the shared checkout deletes its .git/worktrees/<name> admin dir —
    # silently, and `git worktree repair` cannot rebuild one that was deleted.
    # Mint the shape the host user already proves correct: /home/claude is 0750
    # claude:claude and every agent traverses it (install.sh). chgrp alone is not
    # enough on a host whose HOME_MODE is 0700, hence the explicit g+x.
    # NOT `chmod o+x`: that is smaller in permission bits and LARGER in principals
    # (every uid vs exactly the shared group), so it would hand every future sandboxed
    # agent traversal into every home minted after it — reinstating precisely what the
    # DIVE-1033 teardown exists to revoke.
    local home="${AGENT_HOME_ROOT:-/home}/${user}"
    if [[ -d "$home" ]]; then
      chgrp "$shared_group" "$home" && chmod g+x "$home" \
        || warn "could not make ${home} traversable by group ${shared_group} — worktrees this agent creates there will be invisible to every other seat and a prune will destroy them (DIVE-3294)"
      # DIVE-12015: no default ACL here. The unit's UMask=0022 is what keeps a
      # seat's new files its own; an ACL would override `umask 077` as well.
    fi
  fi
  [[ -z "$groups" ]] || usermod -aG "$groups" "$user"
  # A re-create of a seat minted before DIVE-5805 is still a member: drop it.
  journal_member_drop "$user" \
    || warn "could not remove ${user} from group ${JOURNAL_GROUP}; it can read every secret sudo has logged until 'sudo 5dive doctor --fix' removes it (DIVE-5805)"
  # DIVE-5690: the box's keys are group claude-keys, not claude. Only an admin
  # seat (which can already run the whole CLI as root) reads them directly; a
  # re-create at a lower tier drops the membership.
  secrets_member_sync "$user" "$isolation" \
    || warn "could not set ${user}'s membership of ${SECRETS_GROUP} for tier ${isolation}; 'sudo 5dive _secrets_posture' retries (DIVE-5690)"
  # DIVE-1033: sandboxed agents are NOT in the claude group, so /home/claude
  # (0750) is unreachable — but the shared runtime lives there (claude at
  # ~/.local/bin, node at ~/.nvm). Without traverse access both the plugin
  # install (install_channel_plugin_for_agent runs as the agent user) and
  # 5dive-agent-start fail to exec claude ("Permission denied"). Grant
  # traverse-ONLY (--x: no read, no directory listing) on /home/claude so the
  # agent can exec binaries by their known path while still being unable to
  # enumerate or read claude's home; secrets stay behind their own 0600/0700
  # perms, unreachable. bun lives in /usr/local/bin (world-rx) so needs no grant.
  # The real fix (relocate the runtime out of /home/claude) is DIVE-1034.
  if [[ "$isolation" == "sandboxed" ]]; then
    if ! setfacl -m "u:${user}:--x" /home/claude 2>/dev/null; then
      warn "setfacl failed granting ${user} traverse on /home/claude — install the 'acl' package, then re-run"
    fi
    # DIVE-4730: the SAME grant, for the same reason, on the other path a
    # sandboxed seat needs and the shared group is the only thing that opens —
    # the box plugin record. A plugin is enabled for the BOX and its record is
    # read per SEAT, so a seat outside the group loses EVERY enabled plugin
    # verb (DIVE-4709), silently, and any unit running one fails on every fire.
    # $STATE_DIR is 2750 root:<group> on a stock install; everything under it is
    # already 2755, so in practice this grants on exactly one directory and
    # no-ops on the rest. Deliberately NOT `gpasswd -a`: that is the repair for
    # a seat that fell OUT of the group, and this seat was never in it —
    # DIVE-1033 keeps sandboxed seats out because the group is what the box's
    # shared credentials are scoped to.
    local _pr_granted
    if _pr_granted=$(plugin_root_traverse_grant "$user" "${STATE_DIR:-/var/lib/5dive}/plugins" 2>/dev/null); then
      [[ -z "$_pr_granted" ]] || step "granted ${user} traverse-only on $(tr '\n' ' ' <<<"$_pr_granted" | sed 's/ $//') (box plugin record, DIVE-4730)"
    else
      warn "could not grant ${user} traverse on the box plugin record under ${STATE_DIR:-/var/lib/5dive}/plugins — every plugin verb enabled on this box will read as 'unknown command' for this seat, and any unit running one will fail on every fire (DIVE-4730). Install the 'acl' package and re-run, or grant by hand: setfacl -m u:${user}:--x ${STATE_DIR:-/var/lib/5dive}"
    fi
  fi
  # Admin gets sudo SCOPED to fleet-management ops (not blanket root). standard
  # gets a NARROW grant for real-time inter-agent send (DIVE-1065: ONLY the
  # hardened `5dive agent _deliver` subcommand, nothing else). sandboxed gets only its
  # self-only rails, written by sync_sandboxed_chat_sudoers once the seat exists (DIVE-9004).
  if [[ "$isolation" == "admin" ]]; then
    write_admin_sudoers "$user"
  elif [[ "$isolation" == "standard" ]]; then
    write_standard_sudoers "$user" "$can_push" "$can_deploy"
  else
    rm -f "/etc/sudoers.d/${user}"
  fi
  seed_agent_git_identity "$name"
}

# DIVE-2051: give every agent user an EXPLICIT, non-personal git identity at
# provisioning time, so who authors a commit is never left to be inferred.
#
# The gap this closes: git refuses to commit with no identity ("Please tell me
# who you are"), which puts an agent one step from resolving one itself — and
# the most available value on the box is the operator's personal email, because
# Claude Code injects it into every agent's system prompt BY DEFAULT with no
# opt-out (anthropics/claude-code#81138, where it bit a user upstream by
# overwriting their repo's anonymized commit email with their personal one). A
# box with a deliberate identity never reaches that step. This is not
# hypothetical downstream: `5dive proof publish` authors PUBLIC commits with
# whatever identity it finds, on a daily cron.
#
# Deliberately NON-CLOBBERING: an identity the operator already set always wins,
# on a fresh create and on a re-run. Deliberately synthetic and obviously so —
# nobody should mistake it for a real mailbox — and a repo with an author policy
# of its own can still override it per-checkout (`git config user.email`).
_agent_git_identity_email() { printf 'agent-%s@agents.noreply.5dive.ai\n' "$1"; }

seed_agent_git_identity() {
  local name="$1" user="agent-${1}"
  command -v git >/dev/null 2>&1 || return 0
  id -u "$user" &>/dev/null || return 0
  local have_name have_email
  have_name="$(sudo -u "$user" -H git config --global user.name 2>/dev/null || true)"
  have_email="$(sudo -u "$user" -H git config --global user.email 2>/dev/null || true)"
  [[ -n "$have_name" && -n "$have_email" ]] && return 0
  # A half-set identity is completed rather than left alone: git fills the
  # missing half from the environment (user@hostname), which is the same guess
  # this exists to prevent.
  if [[ -z "$have_name" ]]; then
    sudo -u "$user" -H git config --global user.name "5dive agent ${name}" 2>/dev/null \
      || warn "could not set a git identity for ${user}; it will have to resolve one itself before it can commit, and the most available value is the operator's personal email (DIVE-2051)"
  fi
  if [[ -z "$have_email" ]]; then
    sudo -u "$user" -H git config --global user.email "$(_agent_git_identity_email "$name")" 2>/dev/null \
      || warn "could not set a git email for ${user} (DIVE-2051)"
  fi
  return 0
}

_openagent_id_candidate() {
  printf 'oa-%s\n' "$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')"
}

mint_agent_openagent_id() {
  local registry_json="$1" candidate attempts=0
  while (( attempts < 32 )); do
    candidate=$(_openagent_id_candidate)
    if [[ "$candidate" =~ ^oa-[0-9a-f]{12}$ ]] \
      && ! jq -e --arg id "$candidate" '.agents[]? | select(.openagentId == $id)' <<<"$registry_json" >/dev/null; then
      printf '%s\n' "$candidate"
      return 0
    fi
    attempts=$((attempts + 1))
  done
  return 1
}

cmd_agent_reconcile_coauthors() {
  [[ $# -eq 0 ]] || fail "$E_USAGE" "agent _reconcile_coauthors takes no arguments"
  require_root
  local reg name openagent_id changed=0 failed=0
  reg=$(registry_read)
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    openagent_id=$(jq -r --arg n "$name" '.agents[$n].openagentId // empty' <<<"$reg")
    if [[ ! "$openagent_id" =~ ^oa-[0-9a-f]{12}$ ]]; then
      openagent_id=$(mint_agent_openagent_id "$reg") || { failed=$((failed + 1)); continue; }
      reg=$(jq --arg n "$name" --arg id "$openagent_id" '.agents[$n].openagentId = $id' <<<"$reg")
      changed=1
    fi
    install_agent_coauthor_hook "$name" "$openagent_id" \
      || { warn "could not install the co-author hook for agent-${name}"; failed=$((failed + 1)); }
  done < <(jq -r '.agents | keys[]?' <<<"$reg")
  (( changed == 0 )) || registry_write <<<"$reg"
  (( failed == 0 )) || return 1
  ok "agent co-author hooks reconciled"
}

# DIVE-1002: an 'admin' agent can run the company, not `rm -rf` the box. Its sudo
# is scoped to a single mediated surface — the 5dive CLI (the sanctioned API for
# create/rm/provision/restart agents and box ops). Service lifecycle (start|stop|
# restart of the box's 5dive systemd units) is done THROUGH the CLI, which is
# already root under this grant, so no raw `systemctl` entry is required.
#
# DIVE-1088: the previous version also granted raw `systemctl <verb> 5dive-agent@*`
# / `5dive-*.service`. sudo-rs (visudo-rs, the DEFAULT sudo on Ubuntu 26.04) REJECTS
# wildcards INSIDE a command argument ("wildcards are not allowed in command
# arguments"), so those lines made `5dive agent create` (default admin isolation)
# fail on 26.04 with no partial install. A bare trailing `*` (any-args, e.g.
# `/usr/local/bin/5dive *`) IS accepted by sudo-rs — that's why standard isolation
# worked. Fix: drop the raw systemctl lines (redundant — the CLI runs systemctl
# internally as root via `5dive *`, and `5dive agent restart|start|stop` +
# `5dive agent _svc <verb> <5dive-unit>` cover every case the raw grant did),
# leaving only sudo-rs-valid bare-`*` forms.
#
# What is deliberately NOT granted, and why (all are one-line root escapes):
#   - `systemd-run *`    runs ANY command as root (`systemd-run --pty bash`) —
#                        a wildcard on it == NOPASSWD: ALL. Agents that need a
#                        deferred self-restart use `5dive agent restart --defer`,
#                        which runs systemd-run internally under the already-root
#                        CLI, so no raw grant is required.
#
# DIVE-2079 — say this outright, because two agents read the `systemd-run *` line
# above as a claim about the grant this function WRITES and concluded their own
# `/usr/local/bin/5dive *` was equivalent to `NOPASSWD: ALL`:
#
#   It is not, and the difference is not the wildcard. `systemd-run *` collapses
#   to full root because systemd-run's PURPOSE is to exec an arbitrary command as
#   root — any argument wildcard on such a binary hands over everything. The
#   5dive CLI is the opposite case: it is only as wide as its own subcommands,
#   and the standing invariant stated below (no 5dive subcommand may exec
#   agent-controlled input as root) is precisely what keeps `5dive *` from
#   collapsing the same way. The invariant is load-bearing, not decorative — the
#   day one subcommand execs caller input as root, `cli-root` DOES become
#   `root-all` and this grant stops being a boundary.
#
#   What this grant genuinely does NOT give is a runas target. Every line this
#   function and render_standard_sudoers write is `(root)` only, so neither an
#   admin nor a standard agent can `sudo -u claude ...` — they cannot borrow the
#   `claude` user's authenticated gh/GitHub identity. A legacy pre-DIVE-1002
#   `(ALL) NOPASSWD: ALL` agent can. That runas breadth, not the command
#   scoping, is the real split between the two populations that both report
#   `isolation=admin` today, which is why agent_sudo_grant reports runas
#   separately from class.
#   - `journalctl *`     pages through less by default -> `!sh` GTFOBins escape.
#                        Logs go through `5dive agent logs` (--no-pager path).
#   - `systemctl status` also pages by default -> same `!sh` escape. Service
#                        lifecycle goes through the non-paging `5dive agent _svc`.
#   - `sudo bash|su|-u <x> -i` — direct root/other-user shells.
# Granting the whole `5dive` CLI as root makes it a standing invariant that NO
# 5dive subcommand may exec agent-controlled input as root (else it becomes an
# admin->root vector). See DIVE-756/916 (sudo reduction), DIVE-950 (forge).
#
# The file is `visudo -c` validated before install so a malformed entry can never
# lock the box out; on failure we remove it and fail loudly.
# DIVE-6410: the exact text write_admin_sudoers installs, so `agent grant <name>
# admin` can compare byte-for-byte (the render_root_sudoers pattern).
render_admin_sudoers() {
  local user="$1"
  # Only bare-trailing-`*` (any-args) forms — the single wildcard shape sudo-rs
  # accepts (DIVE-1088). The CLI-as-root grant covers all fleet + service ops.
  cat <<SUDOERS
# Managed by 5dive (DIVE-1002/1088). Fleet-management scope for admin agent ${user}.
# Do not edit by hand; regenerated on agent create/provision.
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive, /usr/local/bin/5dive *
SUDOERS
}

write_admin_sudoers() {
  local user="$1"
  local f="${SUDOERS_D:-/etc/sudoers.d}/${user}"
  local tmp
  tmp=$(mktemp)
  render_admin_sudoers "$user" > "$tmp"
  chmod 440 "$tmp"
  if visudo -cf "$tmp" >/dev/null 2>&1; then
    chown root:root "$tmp"
    mv "$tmp" "$f"
    chmod 440 "$f"
  else
    rm -f "$tmp"
    fail "$E_GENERIC" "generated sudoers for ${user} failed visudo validation; aborting (no partial install)"
  fi
}

# DIVE-4557: render the UNRESTRICTED root policy — the `root-all` class that
# classify_sudo_grant has reported since DIVE-2079 and that nothing could write.
#
# WHY THIS EXISTS AND WHY IT IS NOT THE TIER DIVE-3213 REFUSED.
# DIVE-3213 proposed a fourth isolation tier scoped to systemctl/journalctl/
# crontab/unit writes. lodar answered B on 2026-08-11: no tier, build the verbs —
# because each of those four is an independent one-line root escape, so the tier
# would have READ `host-admin` in `agent info` and MEANT `root-all`. The refusal
# was of a MISLABELLED grant, not of root itself.
#
# This function is the opposite shape. It writes root, says root, and classifies
# root: `agent info` reports grant `root-all`, the registry label becomes
# `beyond-admin`, and `diverges` is false because the two agree. Nobody can
# reason from the label and be wrong, which was the whole DIVE-2079 complaint.
#
# WHAT IT CLOSES. The legacy seats (`dev`, `main`, `olivia` on this host) hold
# `ALL=(ALL) NOPASSWD: ALL` from before DIVE-1002, and no flag re-emits it — so
# an operator who approves "give that seat host root" names a grant the tooling
# cannot produce (community/wiki/the-top-isolation-tier-no-longer-reproduces-the-
# oldest-agents-grant.md). The only route left was a hand-written drop-in: not
# visudo-checked by us, not audited, not visible to `agent info` except as a
# DISAGREE warning, and invisible to the digest.
#
# WHAT IT IS NOT. It is not a way to get host work done inside the admin
# boundary — `5dive host` (DIVE-3221) is that, and it needs no sudoers change.
# Reach for this only when a seat genuinely needs the whole box, and know that it
# also confers a RUNAS target: `(ALL)` lets the seat become `claude`, whose gh
# credential is the human's GitHub identity. That runas breadth, not the command
# scoping, is the real step up from `admin` (see the DIVE-2079 note below).
# The exact text write_root_sudoers installs, without installing it — so the
# plan half can compare byte-for-byte and the unit harness can grade the shape
# without root or a real /etc/sudoers.d.
render_root_sudoers() {
  local user="$1"
  cat <<SUDOERS
# Managed by 5dive (DIVE-4557). UNRESTRICTED root for beyond-admin agent ${user}.
# This seat can run any command as any user, including \`claude\`. Do not edit by
# hand; \`5dive agent grant ${user#agent-} root\` re-renders it.
${user} ALL=(ALL) NOPASSWD: ALL
SUDOERS
}

write_root_sudoers() {
  local user="$1"
  local d="${SUDOERS_D:-/etc/sudoers.d}"
  local f="${d}/${user}"
  local tmp
  tmp=$(mktemp)
  # One renderer, one text: the plan half compares against render_root_sudoers,
  # so a second copy here is exactly the drift the DIVE-4183 harness exists to
  # catch one level up.
  render_root_sudoers "$user" > "$tmp"
  chmod 440 "$tmp"
  if visudo -cf "$tmp" >/dev/null 2>&1; then
    chown root:root "$tmp"
    mv "$tmp" "$f"
    chmod 440 "$f"
  else
    rm -f "$tmp"
    fail "$E_GENERIC" "generated sudoers for ${user} failed visudo validation; aborting (no partial install)"
  fi
}

# DIVE-2079: read back a user's ENFORCED sudo grant and classify it — the inverse
# of the two writers above, so `agent info` can report what an agent can actually
# do rather than only the label the registry happens to store.
#
# Why this exists: `isolation` in the registry is a STORED LABEL, not a
# measurement, and nothing keeps it honest. The DIVE-1002 v1->v2 migration
# stamped isolation:"admin" on every pre-existing agent WITHOUT looking at its
# sudoers file, so an agent provisioned before least-privilege (blanket
# `(ALL) NOPASSWD: ALL`) reports the same `admin` as one provisioned after it
# (the CLI-scoped grant write_admin_sudoers emits). Measured 2026-07-26 on
# poke-two: agent-dev/main/olivia/marketing/community/creative are the former,
# agent-dev2/dev3/codex/don the latter, and `agent info` called all of them
# admin. Two agents reasoned about their own privilege from that label and got
# it wrong in OPPOSITE directions. A label that cannot be wrong is worth more
# than one that is convenient, so we now report the measurement beside it.
#
# Classes, in DESCENDING breadth (classify_sudo_grant reports the widest match):
#   root-all   `NOPASSWD: ALL` — any command. WIDER than today's `admin`.
#   cli-root   the whole 5dive CLI as root — exactly what `admin` means today.
#   cli-scoped only the named hidden subcommands render_standard_sudoers emits
#              (`agent _deliver|_capture|_self_restart|buzz inbound`,
#              `_audit_append`, and `_push_do` under --can-push) — what
#              `standard` means.
#   none       no sudoers entries at all — what `sandboxed` means.
#   custom     entries matching none of the above (hand-edited / drifted).
#   unknown    not measurable from where this ran (see sudo_grant_lines).
#
# Runas breadth is reported SEPARATELY because it, not the command scoping, is
# what actually separates the two `admin` populations in practice: every grant
# this CLI writes is `(root)` only, so a standard-or-modern-admin agent cannot
# `sudo -u claude ...` at all, while a legacy `(ALL)` agent can become any user
# on the box — including `claude`, whose gh credential is the human's GitHub
# identity. That is the difference an operator is really asking about.

# Emit the raw grant lines for a user on stdout; rc=1 if unmeasurable from here.
#
# Precedence is deliberate: `sudo -l` is the AUTHORITATIVE answer (it resolves
# /etc/sudoers, group entries and drop-ins together), so we prefer it and only
# fall back to reading the managed drop-in directly.
#
# SUDOERS_D overridden by the caller means "measure from these files only" —
# that is the test seam, and it also stops a root-run harness from consulting
# the live policy for a fixture user that does not exist.
#
# DIVE-2152: that contract is enforced by ONE predicate, used by BOTH escalating
# paths — the `sudo -l` below and the privileged dump. Every way of asking a
# more-powerful process to answer is gated on the dir being the real one, so an
# overridden SUDOERS_D cannot mean "these files, unless the caller can escalate
# past the permissions the fixture set". Escalation defeats a fixture's mode
# bits, so without this the same commit reads 37/0 as a cli-scoped caller and
# 30/7 as a full-sudo one — a harness grading its runner, not the code. A stub
# fixes that per harness and must be REMEMBERED; the predicate fixes the class.
sudoers_dir_is_real() { [[ "${1:-}" == "/etc/sudoers.d" ]]; }

sudo_grant_lines() {
  local user="$1" d="${SUDOERS_D:-/etc/sudoers.d}" out=""
  if sudoers_dir_is_real "$d"; then
    # root may list any user; a non-root caller may list only itself, and that
    # answer is authoritative for it (this is the `sudo -n -l` an agent is told
    # to run on itself). -n so a policy needing a password never blocks `info`.
    # DIVE-2538 item 3: both predicates were PATH-resolved `id` calls, and both
    # decide. `id -u == 0` picks the "may list any user" branch; `$user == $(id -un)`
    # decides whether `sudo -n -l` (which reports the CALLER's grants) may be
    # published as the answer for $user. A shim printing a peer's name made this
    # function return the caller's OWN sudo grants labelled as that peer's — a
    # wrong answer about who may do what. Both now read $EUID (a bash builtin, so
    # unshimmable) — the root test through `_gate_is_root`, which is the codebase's
    # existing spelling of it and keeps the branch stubbable from a harness without
    # being reachable from a PATH shim.
    if _gate_is_root; then
      if out=$(sudo -n -l -U "$user" 2>/dev/null); then printf '%s\n' "$out"; return 0; fi
    elif [[ "$user" == "$(actor_caller_unix_name)" ]]; then
      if out=$(sudo -n -l 2>/dev/null); then printf '%s\n' "$out"; return 0; fi
    fi
  fi
  [[ -r "${d}/${user}" ]] && { cat "${d}/${user}"; return 0; }
  # Drop-in absent AND the directory readable => genuinely no managed grant.
  # (An UNREADABLE directory is not evidence of absence — that is `unknown`.)
  [[ -r "$d" && ! -e "${d}/${user}" ]] && return 0
  # DIVE-2135: everything above is CALLER-SCOPED, and /etc/sudoers.d is 0700
  # root, so for any realistic non-root caller every PEER fell out here as
  # `unknown` — measured by olivia 2026-07-27 as agent-olivia AND as `claude`
  # (the dashboard's caller). Honest, but the three-populations-render-
  # identically problem DIVE-2079/2088 exist to solve is only un-lied-about,
  # not solved, until the measurement can actually see a peer. Last resort: ask
  # sudo to do the read. Fails closed to `unknown` (rc=1) by every path.
  sudo_grant_lines_privileged "$user" "$d"
}

# --- DIVE-2135: the privileged read -----------------------------------------
#
# One protocol serves both readers. The dump is only trusted when it is
# COMPLETE: it opens with an OK marker and closes with an END marker, and a
# missing END discards the WHOLE dump. That is the absent-vs-forbidden
# discipline (DIVE-2120) surviving batching — a read that half-succeeded must
# never let the entries it could not cover inherit the ones it could, because
# "no file for this user" means `none` ONLY if the whole directory was seen.
_SUDOERS_DUMP_OK='===5DIVE-SUDOERS-DUMP-OK'
_SUDOERS_DUMP_END='===5DIVE-SUDOERS-DUMP-END'
_SUDOERS_DUMP_FILE='===5DIVE-SUDOERS-FILE:'

# The one place a privileged read is attempted — the seam a test overrides so
# the harness never depends on the real sudo policy of whoever runs it (that
# caller-scoping is the defect under repair; a test that inherits it grades the
# runner, not the code). Args are passed POSITIONALLY to sh, never interpolated
# into the snippet, so a name can never become shell.
#
# NOT attempted as root: root already got an authoritative `sudo -l -U` above,
# and re-entering sudo would only turn a settled answer into a second exec.
#
# NOT attempted for any directory but the real one (DIVE-2152) — the guard lives
# HERE, at the single seam, rather than at the two call sites, for two reasons:
# it covers `sudo_grant_batch_load`'s call as well as `sudo_grant_lines`', and a
# harness that overrides the seam still reaches the whole fallback path with a
# fixture dir, because its stub replaces the function this guard sits inside.
# Confinement and testability are not in tension; placement is what reconciles
# them. In production SUDOERS_D is never set, so this costs no real capability.
sudoers_privileged_dump() {
  local dir="$1" one="${2:-}"
  sudoers_dir_is_real "$dir" || return 1
  [[ "$(id -u)" == "0" ]] && return 1
  command -v sudo >/dev/null 2>&1 || return 1
  sudo -n /bin/sh -c '
    d=$1; one=$2
    [ -d "$d" ] || exit 3
    printf "%s\n" "'"$_SUDOERS_DUMP_OK"'"
    if [ -n "$one" ]; then
      if [ -f "$d/$one" ]; then
        printf "%s%s\n" "'"$_SUDOERS_DUMP_FILE"'" "$one"
        cat "$d/$one" || exit 4
      fi
    else
      for f in "$d"/*; do
        [ -f "$f" ] || continue
        printf "%s%s\n" "'"$_SUDOERS_DUMP_FILE"'" "${f##*/}"
        cat "$f" || exit 4
      done
    fi
    printf "%s\n" "'"$_SUDOERS_DUMP_END"'"
  ' sh "$dir" "$one" 2>/dev/null
}

# rc=0 only for a dump that is well-formed AND complete.
_sudoers_dump_valid() {
  [[ "$1" == "$_SUDOERS_DUMP_OK"* ]] || return 1
  [[ "$1" == *"$_SUDOERS_DUMP_END" ]] || return 1
  return 0
}

# Per-user privileged read — the `agent info` path, which resolves ONE agent and
# so pays the exec once. Echoes the drop-in (empty output = the directory was
# fully seen and holds no file for this user, i.e. a real `none`); rc=1 when the
# read was denied or unavailable, which the caller renders as `unknown`.
sudo_grant_lines_privileged() {
  local user="$1" d="$2" dump=""
  # A batch already loaded by `agent list` answers without another exec.
  if [[ "${_SUDOERS_BATCH_STATE:-}" == "ok" ]]; then
    printf '%s' "${_SUDOERS_BATCH[$user]:-}"
    return 0
  fi
  [[ "${_SUDOERS_BATCH_STATE:-}" == "failed" ]] && return 1
  dump=$(sudoers_privileged_dump "$d" "$user") || return 1
  _sudoers_dump_valid "$dump" || return 1
  _sudoers_dump_extract "$dump" "$user"
  return 0
}

# Echo one user's lines out of a validated dump. No output is a legitimate
# answer here (`none`), which is why validity is decided by the caller BEFORE
# this runs and never inferred from emptiness.
_sudoers_dump_extract() {
  local dump="$1" want="$2" line cur="" out=""
  while IFS= read -r line; do
    case "$line" in
      "$_SUDOERS_DUMP_FILE"*) cur="${line#"$_SUDOERS_DUMP_FILE"}"; continue ;;
      "$_SUDOERS_DUMP_OK"|"$_SUDOERS_DUMP_END") continue ;;
    esac
    [[ "$cur" == "$want" ]] && out+="$line"$'\n'
  done <<<"$dump"
  printf '%s' "$out"
}

# Batched privileged read for the SURVEY reader (`agent list`).
#
# WHY list batches and info does not — expect this question, it is not an
# inconsistency to tidy away: sharing the MEASUREMENT (`sudo_grant_lines` stays
# the one instrument for both readers — that is the whole point of DIVE-2088, and
# a second cheaper measurement under a friendlier name is the defect DIVE-2079
# removed) does not oblige sharing the CALL PATTERN. `info` resolves one agent
# and pays one exec; `list` resolves the fleet — 16 agents on this host today —
# so a per-row fallback would write 16 auth-log rows EVERY TIME anyone runs the
# survey. The cost that bites is not latency, it is making the honest-fleet-
# survey feature the noisiest writer in the audit log, whose predictable end
# state is someone silencing it and taking the honesty with it.
#
# Idempotent per process; `_SUDOERS_BATCH_STATE=failed` is remembered so a
# denied dir is not re-probed once per row.
sudo_grant_batch_load() {
  local d="${SUDOERS_D:-/etc/sudoers.d}" dump="" line cur=""
  [[ -n "${_SUDOERS_BATCH_STATE:-}" ]] && return 0
  declare -gA _SUDOERS_BATCH=()
  # Nothing to gain where the plain read already works (a readable dir — which
  # includes every root caller, whose per-row `sudo -l -U` is authoritative and
  # never reaches the fallback): keep those on the per-row path untouched. The
  # test is the DIRECTORY's readability, not who the caller is, so a harness
  # grades this code rather than the sudo policy of whoever ran it.
  if [[ -r "$d" ]]; then _SUDOERS_BATCH_STATE="skip"; return 0; fi
  if ! dump=$(sudoers_privileged_dump "$d") || ! _sudoers_dump_valid "$dump"; then
    # Denied, unavailable, or truncated => EVERY row reports `unknown`. Never
    # the stored label, never a measured `none`.
    _SUDOERS_BATCH_STATE="failed"; return 0
  fi
  while IFS= read -r line; do
    case "$line" in
      "$_SUDOERS_DUMP_FILE"*) cur="${line#"$_SUDOERS_DUMP_FILE"}"; _SUDOERS_BATCH[$cur]=""; continue ;;
      "$_SUDOERS_DUMP_OK"|"$_SUDOERS_DUMP_END") continue ;;
    esac
    [[ -n "$cur" ]] && _SUDOERS_BATCH[$cur]+="$line"$'\n'
  done <<<"$dump"
  _SUDOERS_BATCH_STATE="ok"
}

# Test seam / long-lived-process hygiene: forget a loaded batch.
sudo_grant_batch_reset() { unset _SUDOERS_BATCH_STATE; declare -gA _SUDOERS_BATCH=(); }

# Classify grant lines read from stdin. Echoes `class|runas|extra`:
#   class  one of the classes documented above (never `unknown` — the caller
#          decides that from sudo_grant_lines' rc, since no output legitimately
#          means `none`).
#   runas  `any` if any entry allows an ALL runas (can become any user incl.
#          claude), else `root`, else `-` when there are no entries.
#   extra  1 when unrecognised entries exist ALONGSIDE a wider recognised one,
#          so a drifted grant is never silently absorbed into a known class.
#
# Parses both shapes with one pass, since both carry `(runas)` then commands:
#   sudoers file  `agent-x ALL=(root) NOPASSWD: /usr/local/bin/5dive, ...`
#   sudo -l       `    (root) NOPASSWD: /usr/local/bin/5dive, ...`
# `sudo -l`'s "Matching Defaults entries" preamble carries no parens, so it is
# skipped by the same test.
# NOTE FOR THE NEXT EDITOR (DIVE-3160): the recognized-verb list below is a
# SECOND copy of the verbs render_standard_sudoers emits, and the two drift
# silently in one direction only — a verb added there and not here lands as
# `has_other`, which flags every correctly-provisioned agent as carrying an
# unrecognized grant. That is how this comment came to be written: the
# `_task_answer` line was added to the renderer, and agent_sudo_grant_unit.sh +
# gh_actor_routing_unit.sh both went red on `extra=1` within the same run. The
# duplication is deliberate (the classifier must also read drop-ins this CLI did
# NOT write), so the guard is the harnesses, not a shared constant.
classify_sudo_grant() {
  local line runas cmds cmd
  local has_all=0 has_cli=0 has_a2a=0 has_chat=0 has_other=0 any=0 runas_any=0
  while IFS= read -r line; do
    line="${line%%#*}"
    [[ "$line" == *"("*")"* ]] || continue
    runas="${line#*\(}"; runas="${runas%%\)*}"
    cmds="${line#*\)}"
    cmds="${cmds#*:}"   # drop the NOPASSWD:/PASSWD: tag; a no-colon tail is unchanged
    # Split on commas WITHOUT word-splitting: a grant legitimately contains `*`
    # and IFS-splitting an unquoted `$cmds` would glob-expand it against the cwd.
    while [[ -n "$cmds" ]]; do
      case "$cmds" in
        *,*) cmd="${cmds%%,*}"; cmds="${cmds#*,}" ;;
        *)   cmd="$cmds"; cmds="" ;;
      esac
      cmd="${cmd#"${cmd%%[![:space:]]*}"}"; cmd="${cmd%"${cmd##*[![:space:]]}"}"
      [[ -n "$cmd" ]] || continue
      any=1
      [[ "$runas" == *ALL* ]] && runas_any=1
      case "$cmd" in
        ALL)                                            has_all=1 ;;
        # DIVE-8284: the two self-only web chat rails. Alone they are `chat-only`
        # (a sandboxed seat with web chat); beside any other scoped verb the seat
        # is still cli-scoped.
        # DIVE-9004: the sandboxed seat's own team rail joins them; same class.
        "/usr/local/bin/5dive _dashboard_relay"|"/usr/local/bin/5dive _chat_e2e"|"/usr/local/bin/5dive _team_self") has_chat=1 ;;
        "/usr/local/bin/5dive"|"/usr/local/bin/5dive *") has_cli=1 ;;
        "/usr/local/bin/5dive agent _deliver"*|"/usr/local/bin/5dive agent _capture"*|\
        "/usr/local/lib/5dive/agent-list-snapshot"|\
        "/usr/local/bin/5dive agent buzz inbound"*|\
        "/usr/local/bin/5dive agent _self_restart"*|"/usr/local/bin/5dive _audit_append"*|\
        "/usr/local/bin/5dive agent _a2a_turn_end"|\
        "/usr/local/bin/5dive _push_do"*|\
        "/usr/local/bin/5dive _deploy_do"*|\
        "/usr/local/bin/5dive _gh_do"*|\
        "/usr/local/bin/5dive _task_answer"*|\
        "/usr/local/bin/5dive _task_channel"*|\
        "/usr/local/bin/5dive partner hire *"|"/usr/local/bin/5dive hire-link *"|\
        "/usr/local/lib/5dive/push-notify.sh *"|\
        "/usr/local/bin/5dive reflex status"|"/usr/local/bin/5dive reflex status *"|\
        "/usr/local/bin/5dive reflex pick-ref"|"/usr/local/bin/5dive reflex pick-ref *"|\
        "/usr/local/bin/5dive reflex login-marker"|"/usr/local/bin/5dive reflex login-marker *"|\
        "/usr/local/bin/5dive _self_account"*|\
        "/usr/local/bin/5dive _guard"|\
        "/usr/local/bin/5dive _seat_secret"|\
        "/usr/local/bin/5dive browser _connect"|\
        "/usr/local/bin/5dive agent _telegram_open"|\
        "/usr/local/bin/5dive people knock file *"|"/usr/local/bin/5dive people knock answer *"|\
        "/usr/local/bin/5dive _merge_do"*|\
        "/usr/local/bin/5dive _route_do"|"/usr/local/bin/5dive _pkg_do"|\
        "/usr/local/bin/5dive _secret_link_notify"|\
        "/usr/local/bin/5dive _gate_card_retire"|\
        "/usr/local/bin/5dive _owner_ask"|\
        "/usr/local/bin/5dive agent _peek *"|"/usr/local/bin/5dive agent _skill_give *"|\
        "/usr/local/bin/5dive heartbeat _self on"|"/usr/local/bin/5dive heartbeat _self off"|\
        "/usr/local/bin/5dive helpers _do *"|\
        "/usr/local/bin/5dive wallet show"|"/usr/local/bin/5dive wallet show *"|\
        "/usr/local/bin/5dive wallet pay *"|\
        "/usr/local/bin/5dive wallet freeze"|"/usr/local/bin/5dive wallet freeze *"|\
        "/usr/local/bin/5dive sysadmin _broker"|"/usr/local/bin/5dive --json sysadmin _broker") has_a2a=1 ;;
        *)                                              has_other=1 ;;
      esac
    done
  done
  local class extra=0
  if   (( has_all )); then class="root-all"
  elif (( has_cli )); then class="cli-root"
  elif (( has_a2a )); then class="cli-scoped"
  elif (( has_chat )); then class="chat-only"
  elif (( has_other )); then class="custom"
  else class="none"
  fi
  [[ "$class" != "custom" ]] && (( has_other )) && extra=1
  local runas="-"
  (( any )) && { runas="root"; (( runas_any )) && runas="any"; }
  printf '%s|%s|%s\n' "$class" "$runas" "$extra"
}

# The isolation label each class WOULD justify. `root-all` maps to `beyond-admin`
# rather than being rounded down to the nearest label an operator would misread.
#
# DIVE-4557 UPDATE: this used to read "nothing this CLI can provision is that
# wide". That is no longer true — `agent grant <name> root` provisions it and
# STAMPS this label, which is what makes `diverges` false for such a seat. The
# mapping is unchanged; only the reason it exists is. It was the read-back of an
# unreachable state, and it is now also the writer's contract: if these two ever
# drift apart, every root seat starts reporting a DISAGREE warning against its
# own managed policy.
isolation_implied_by_grant() {
  case "$1" in
    root-all) printf 'beyond-admin\n' ;;
    cli-root) printf 'admin\n' ;;
    cli-scoped) printf 'standard\n' ;;
    # DIVE-8284: the two self-only web chat rails and nothing else is what a
    # sandboxed seat with the dashboard channel holds.
    chat-only|none) printf 'sandboxed\n' ;;
    custom)   printf 'custom\n' ;;
    # DIVE-2098: `unknown` is NOT a class, it is the absence of a measurement,
    # and it used to fall through the catch-all into `custom` — a GENUINE class
    # in this vocabulary, so an unmeasurable grant rendered as a confident
    # privilege claim. Map it (and any class this function does not recognise)
    # to `unknown`: a derived class must never be more certain than the
    # measurement it is derived from.
    *)        printf 'unknown\n' ;;
  esac
}

# One-line human summary of a class, for `agent info`.
sudo_grant_english() {
  case "$1" in
    root-all) printf 'any command, no restriction\n' ;;
    cli-root) printf 'the 5dive CLI only\n' ;;
    cli-scoped) printf 'a few named 5dive subcommands only\n' ;;
    chat-only) printf 'its own tasks, team messages and web chat only\n' ;;
    none)     printf 'no sudo\n' ;;
    custom)   printf 'entries this CLI did not write\n' ;;
    *)        printf 'not measurable from here\n' ;;
  esac
}

# Measure + classify in one call. Echoes `class|runas|extra`, or
# `unknown|-|0` when the grant could not be read from where this ran.
agent_sudo_grant() {
  local lines
  if ! lines=$(sudo_grant_lines "$1" 2>/dev/null); then
    printf 'unknown|-|0\n'; return 0
  fi
  printf '%s\n' "$lines" | classify_sudo_grant
}

# DIVE-1065/1074: scoped operational grants for a 'standard'-isolation agent.
# A standard agent has NO broad sudo, so it can't run the `sudo -u agent-X tmux`
# inject/capture that `5dive agent send`/`ask` use (those need root). This grants
# EXACTLY the hidden, single-purpose subcommands rendered below as root,
# NOPASSWD. The fleet snapshot grant is read-only and returns verdicts only.
#   * `5dive agent _deliver` (DIVE-1065) — the send/ask INJECT half.
#   * `5dive agent _capture` (DIVE-1074) — the ask reply-READ half.
#   * `5dive _audit_append`  (DIVE-1268) — append-only audit-log write (so a
#     non-root agent's mutating actions still land in the tamper-evident log;
#     re-stamps the real caller, never execs input).
#
# Why this is safe (same invariant as write_admin_sudoers above): both are
# single-purpose primitives that NEVER exec caller-controlled input (no eval /
# sh -c / printf-format), so the `*` wildcard on their args cannot become an
# agent->root vector. `_deliver` does ONLY a LITERAL tmux inject (send-keys -l --)
# of a provenance-wrapped message into a validated, registered target. `_capture`
# does ONLY a read-back of that target's pane, server-side-sliced to the caller's
# OWN reply window (lines after its marker id, up to the next marker) — it cannot
# read a peer's pre-existing pane or unbounded later activity. The worst a standard
# agent can do is inject text into a peer's pane and read the reply to its own
# question — precisely the sanctioned a2a capability this feature exists to give.
#
# Crucially this does NOT grant the whole `5dive` CLI as root — that stays
# admin-only. Only the one hardened subcommand is reachable, upholding the
# write_admin_sudoers standing invariant that no 5dive subcommand execs
# agent-controlled input as root (DIVE-756/916/950).
#
# visudo -c validated before install so a malformed entry can never lock the box
# out; on failure we remove it and fail loudly.
# render_standard_sudoers <user> <can_push> — emit (to stdout) the sudoers policy
# for a standard-isolation agent. The a2a + audit grants are UNCONDITIONAL. The
# delegated-push grant (`_push_do`) is added ONLY when can_push=1 — i.e. a BUILDER
# agent explicitly given the push capability (`agent create --can-push`), NOT
# every standard agent (DIVE-1462/STEER-4: a QA or art-director standard agent
# must not be able to ship). Exact command path with params over stdin (no arg
# wildcard) so the grant holds identically under classic sudo and sudo-rs. Kept
# pure (no root, no I/O) so it's unit-testable without a box; the writer below
# visudo-validates + installs it.
render_standard_sudoers() {
  local user="$1" can_push="${2:-0}"
  # INST-5: delegated deploy, the broker's second surface, on its own axis.
  local can_deploy="${3:-0}"
  cat <<SUDOERS
# Managed by 5dive (DIVE-1065/1074). Scoped inter-agent a2a grants for standard agent ${user}.
# Do not edit by hand; regenerated on agent create/provision.
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive agent _deliver *
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive agent _capture *
${user} ALL=(root) NOPASSWD: /usr/local/lib/5dive/agent-list-snapshot
# DIVE-3573: the buzz bridge's inbound router. Since DIVE-6934 core hands this
# spelling to the buzz plugin's verb (official buzz@5dive-plugins only), and on a
# box without that plugin it refuses. The buzz plugin runs AS this agent
# and cannot inject into a pane, so the trust decision and the delivery both have
# to happen root-side. This grant confers no authority over any OTHER seat: the
# verb has NO target argument and derives the pane it drives from SUDO_USER, so
# the only session this agent can drive with it is its own. It also re-derives the
# sender from the PUBLIC KEY via the registry rather than believing an identity
# the caller asserts, which is why a wildcard here is safe: the arguments it
# accepts are a key, a file path and two ids, all validated in the verb.
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive agent buzz inbound *
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive _audit_append
# DIVE-1813: let this agent restart its OWN service (so /model + /restart work).
# EXACT path, NO args, NO wildcard — the target unit is derived from SUDO_USER
# inside _self_restart, never from argv, so it can restart ONLY itself, never a
# peer. Deferred internally; needs no raw systemd-run/systemctl grant.
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive agent _self_restart
# DIVE-10752: let this agent's Stop hook drain its OWN a2a spool at turn end.
# EXACT path, NO args: the seat is derived from SUDO_USER inside _a2a_turn_end,
# so it can type into ONLY its own pane, never a peer's.
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive agent _a2a_turn_end
# DIVE-3160: let this agent's LEAD-CLEAR land SIGNED. A cli-scoped seat can clear
# a gate it is routed and cannot sign it (signing needs the root-only key), so its
# closure stores unsigned and a delegated push or deploy is refused later, on
# someone else's round-trip, as tampering. EXACT path, NO args, NO wildcard: the
# parameters travel over stdin, the caller is derived from SUDO_UID inside
# _task_answer, and the lead-clear STANDING is re-derived there from the task row
# as root. UNCONDITIONAL on purpose, unlike the push and deploy grants: this verb
# confers no authority of its own - it refuses unless the row already routes the
# clear to this agent - so gating it behind a flag would only recreate the split
# between standing and capability that it exists to close. It cannot stamp a
# human answer: every human-evidence form is refused inside the primitive.
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive _task_answer
# DIVE-4609: let this seat relay a paired-human Telegram answer without granting
# the bare root task surface. EXACT path, NO args, NO wildcard. The operation and
# arguments travel over stdin; _task_channel allows only answer / clear-recs,
# derives the seat from SUDO_UID, and re-verifies its own access.json before any
# signed write. This is unconditional because every standard Telegram seat needs
# working gate taps, while the primitive grants no authority without channel proof.
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive _task_channel
# DIVE-5690: the box identity (connectord.env) is no longer readable by this
# seat. The three things a standard seat did with it run as root instead, so the
# token never reaches the seat: hire a colleague on a partner box, mint the
# owner's one-tap hire link, and send a native push event. Each is a single API
# call with a fixed URL. The verbs validate their own arguments (a pack slug, an
# agent name) and write nothing on the box. push-notify.sh builds its body with
# jq and posts to one endpoint. sudo resets the environment, so the caller cannot
# redirect the API base. telegram-app link is deliberately NOT here: it signs a
# Telegram user into the owner's account, and this seat controls its own allowlist.
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive partner hire *
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive hire-link *
${user} ALL=(root) NOPASSWD: /usr/local/lib/5dive/push-notify.sh *
# DIVE-5894: the fourth thing, missed by DIVE-5690 - this seat's dashboard chat
# adapter polls, acks and replies with the box identity. EXACT path, NO args, NO
# wildcard: the operation travels on stdin, the seat is derived from SUDO_UID
# and is the agent of every call, so it reads and replies as ITSELF only. The
# root side builds each body itself and posts to one of three fixed URLs.
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive _dashboard_relay
# DIVE-6878: and, on a server with encrypted chat, opens and seals each message
# through root, so the box key never reaches this seat. EXACT path, NO args, NO
# wildcard: one JSON request on stdin (open, seal, seal-file only); root writes
# the message type itself, so a seat cannot make a body read as a device list.
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive _chat_e2e
# DIVE-5367: let this seat read the account usage board and switch ITSELF
# between accounts the box already holds, so the owner Telegram /account
# picker and /usage work on a standard seat. EXACT path, NO args, NO wildcard:
# the operation travels on stdin, and the seat is derived from SUDO_UID inside
# _self_account, so there is no target to name and no other seat to reach. It
# cannot add, sign in, rename or remove an account, and nothing box-wide.
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive _self_account
# DIVE-10767: let this seat use the guard (5dive guard). EXACT path, NO args, NO
# wildcard: the operation travels NUL-separated on stdin and the seat is derived
# from SUDO_UID. Root allows only the fixed steps, only once the owner turned
# that step on for THIS seat, never on the box's own access (its addresses, live
# and recent logins, the SSH port, the keys and users 5dive runs on), and every
# block lifts by itself after 24 hours unless the owner keeps it.
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive _guard
# DIVE-7168: let this seat save an API key it made itself (the browser seat
# signs up for a supplier and makes the key). EXACT path, NO args, NO wildcard:
# the key name and value travel on stdin, the seat is derived from SUDO_UID, and
# only the shared tools store is reachable, under the reserved-name rule. It
# adds a new key or replaces one THIS seat saved; one the owner or another seat
# saved is refused, so it cannot swap anyone's key for its own.
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive _seat_secret
# DIVE-5495: let this seat ask its paired owner, over Telegram, to get it past a
# login or a captcha (browser connect-request), and let the owner's tap on that
# button open the one-time viewer. EXACT path, NO args beyond the verb, NO
# wildcard: the operation travels NUL-separated on stdin. The verb was built for
# a non-root caller: root derives the seat from SUDO_UID, mints the one-time
# code and keeps only its hash, and on the tap re-checks the code, that the tap
# came through this same seat's bot and that the tapper is its paired owner. So
# the seat cannot mint a code, read one or register a bind by itself.
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive browser _connect
# DIVE-6930: let this seat's telegram plugin lift Telegram's owner-only lock on
# ITS OWN bot after the owner taps Allow on a request to let someone in.
# EXACT path, NO args, NO wildcard: the agent is derived from SUDO_UID, so the
# only bot this seat can open is its own. One POST to a fixed URL with the box
# identity, read as root; nothing is written on the box. Opening is not letting
# in: access.json stays the gate, and the plugin adds the person only on the tap.
# The seat can run it untapped too; all that does is let strangers reach pending,
# which is what the owner's Invite tap in the Mini App already does.
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive agent _telegram_open
# DIVE-8035: let this seat's Teams channel HOLD a stranger and ask the owner
# (knock file), and let its Telegram channel apply the owner's Allow / Admin / No
# tap (knock answer). The wildcard is safe because every argument is validated
# in the verb: knock file takes the agent from SUDO_UID, never from argv, so a
# seat files only for itself, capped at 5 waiting per agent; knock answer from a
# seat refuses without the owner's tap proof, a nonce whose raw value exists only
# in the button on the owner's card (only its hash is stored).
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive people knock file *
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive people knock answer *
# DIVE-3474: let a VERIFIER merge the pull request on a row IT ITSELF graded PASS.
# EXACT path, NO args, NO wildcard: one task ident travels over stdin, the caller
# is derived from SUDO_UID inside _merge_do, and the merge standing is re-derived
# there from the row as root over the same graded-awaiting-merge predicate the
# board paints. The pull request comes from that row, never from the caller.
# UNCONDITIONAL for the _task_answer reason and NOT alongside the push grant: this
# verb confers no authority of its own - it refuses on any row this seat did not
# grade - so gating it behind can-push would recreate the split between standing
# and capability it exists to close, and would hand a grader the push capability
# the writer-is-not-grader rail says a grader must not hold.
# NOTE FOR THE NEXT EDITOR: this heredoc is UNQUOTED, so a backtick or a dollar
# sign in a COMMENT is executed and its output lands in the sudoers file. Keep
# this block free of both.
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive _merge_do
# DIVE-7128: let this seat's secret gate reach its owner WITH the one-time link,
# without the seat ever holding it. EXACT path, NO args, NO wildcard: the task
# ident travels on stdin and the seat is derived from SUDO_UID. Root refuses
# unless the gate is open, names a place on this box and was filed by this seat,
# and while a link for it is live. Root mints and sends the alert itself and
# prints only that it was sent, so nothing the seat can read carries the link.
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive _secret_link_notify
# DIVE-9345: let a gate this seat closed take its card out of the owner chat.
# The card went out on another seat's bot, whose token this seat cannot read, so
# without this the card stayed live with working-looking buttons forever. EXACT
# path, NO args, NO wildcard: the task ident travels on stdin and the seat is
# derived from SUDO_UID. Root refuses while the gate is still open unless this
# seat filed it, and edits only the messages the gate itself recorded.
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive _gate_card_retire
# DIVE-11691: let this seat send its own browser ask to its owner, and put it on
# an approval gate it filed. EXACT path, NO args, NO wildcard: the operation
# (send or bind) travels on stdin and the seat is derived from SUDO_UID. Root
# refuses another seat's ask and a gate this seat did not file, never prints the
# owner's proof, and approves nothing: only the owner's own answer does.
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive _owner_ask
# DIVE-5396: every hired agent can publish its own app and install a system
# package, without holding root. EXACT paths, NO args, NO wildcard: the
# operation travels on stdin and the caller is derived from SUDO_UID. The route
# writer adds or removes only its own fenced reverse-proxy blocks, refuses the
# box's own names and ports, and publishes only a port this seat listens on.
# The package verb runs apt INSTALL only, names only, with no-remove, from the
# box's configured repositories. Both audit root-side.
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive _route_do
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive _pkg_do
# DIVE-6115: let this seat use reflex without reading the box OpenRouter key,
# which is group claude-keys (DIVE-5690) and stays closed to it. The browser's
# broken-step retry and its new-site login drafts ask reflex through exactly
# these lines, and status is how they see that reflex is set up. The key is
# read root-side and only the decision comes back. A wildcard reaches root with
# the seat's arguments, so a call from a seat that does not hold the whole CLI
# is narrowed before it runs (lib/reflex.sh, reflex_scoped_args): the built-in
# backend only, no output file, and every input file read as this seat.
# Each verb twice because a sudoers wildcard does not match zero arguments, and
# the browser asks sudo -l about the bare verb before it calls it with arguments.
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive reflex status
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive reflex status *
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive reflex pick-ref
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive reflex pick-ref *
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive reflex login-marker
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive reflex login-marker *
# DIVE-7143: three acts a team member needs, each scoped to exactly that act.
# Peek reads a TEAMMATE pane with one fixed tmux capture, at most 500 lines.
# Skill give copies one of this seat's own skills into a TEAMMATE skills dir:
# packed as this seat, placed as the recipient, regular files and dirs only,
# 5 MB and 500 files at most, never over an existing skill without replace.
# For both, the caller is derived from SUDO_UID, every argument is validated
# in the verb and nothing it is given is executed. A teammate is a registered,
# non-sandboxed agent that shares a team with this seat, or that manages it or
# reports to it. Heartbeat self takes NO arguments beyond on or off, one exact
# line each: the seat it enrols or pauses is the sudo caller, never a name.
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive agent _peek *
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive agent _skill_give *
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive heartbeat _self on
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive heartbeat _self off
# DIVE-9897: hire a helper that this seat's OWN pack lists, or switch the AI of
# a helper it hired. The caller is derived from SUDO_UID; the packs it may hire
# are read root-side from the registry and the marketplace, never from argv or
# this seat's home. The helper is made at this seat's tier or narrower, reports
# to it, and counts against the account's plan. A helper cannot hire helpers.
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive helpers _do *
# DIVE-10565: let this seat pay from the box wallet, read it, and stop it. Every
# payment passes the owner's caps root-side, and with ask on (the default) pay
# only FILES the payment: the owner's Approve sends it. The caller is derived
# from SUDO_UID, never argv, so create, caps, approve, decline and unfreeze
# refuse from a seat whatever it passes. Bare verbs twice: a wildcard does not
# match zero arguments.
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive wallet show
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive wallet show *
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive wallet pay *
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive wallet freeze
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive wallet freeze *
SUDOERS
  if [[ "$can_push" == "1" ]]; then
    cat <<SUDOERS
# DIVE-1462/STEER-4: delegated-push capability (builder agent). Exact command
# path; params travel over stdin (never argv), so no arg wildcard is needed and
# the grant is sudo-rs-safe. Gates re-verified authoritatively inside _push_do.
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive _push_do
# DIVE-2448: the same builder capability, one surface over -- actor-routed gh.
# A builder that may ship must also be able to have its WRITES recorded as the
# machine account rather than the human's (DIVE-2232), or attribution stays a
# thing each agent has to remember. Exact command path, args over stdin; _gh_do
# re-derives the routing class as root and refuses admin-class calls, so this
# grant cannot become a general "act as the bot" capability.
# NOTE FOR THE NEXT EDITOR: this heredoc is UNQUOTED (it interpolates ${user}),
# so a backtick or $ in a COMMENT is executed and its output lands in the
# sudoers file. A backtick-quoted word here once injected gh's help text and
# visudo rejected the result. Keep this block free of backticks and $.
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive _gh_do
SUDOERS
  fi
  if [[ "$can_deploy" == "1" ]]; then
    cat <<SUDOERS
# INST-5: delegated-deploy capability, the capability broker's SECOND surface.
# Same template as the push grant: exact command path, params over stdin (no arg
# wildcard, so it holds identically under classic sudo and sudo-rs), gate
# re-verified authoritatively inside _deploy_do under signature, and the target
# bound to the Deploy line the task itself declares.
# Deliberately a SEPARATE axis from can_push: shipping a branch for review and
# shipping to PRODUCTION are different authorities, and the capability registry
# records them under different names.
# NOTE FOR THE NEXT EDITOR: this heredoc is UNQUOTED (it interpolates the user),
# so a backtick or a dollar sign in a COMMENT is executed and its output lands
# in the sudoers file. Keep this block free of both.
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive _deploy_do
SUDOERS
  fi
}

write_standard_sudoers() {
  local user="$1" can_push="${2:-0}"
  local can_deploy="${3:-0}"
  local f="/etc/sudoers.d/${user}" tmp
  tmp=$(mktemp)
  render_standard_sudoers "$user" "$can_push" "$can_deploy" > "$tmp"
  chmod 440 "$tmp"
  if visudo -cf "$tmp" >/dev/null 2>&1; then
    chown root:root "$tmp"
    mv "$tmp" "$f"
    chmod 440 "$f"
    # DIVE-2102: mint the capability rows HERE, on the same file that just
    # passed `visudo -c` and is now installed — not alongside it later. The env
    # file's AGENT_CAN_PUSH is documented in-tree as an "informational" second
    # copy of a fact written authoritatively by create_agent_user, and two
    # copies minted at different moments IS the drift shape. This is the record
    # OF the authoritative write, taken at the instant it succeeds.
    # Best-effort: it never fails the install (see capability_declare_standard).
    capability_declare_standard "$user" "$can_push" provisioned "$can_deploy"
  else
    rm -f "$tmp"
    fail "$E_GENERIC" "generated sudoers for ${user} failed visudo validation; aborting (no partial install)"
  fi
}

# DIVE-8284 + DIVE-9004: the sandboxed seat's self-only rails, and nothing else.
#
# A sandboxed seat holds no general sudo by design. Two things still have to
# cross to root for it, each through ONE exact-path line with no argv:
#
#   _team_self (DIVE-9004, always): the seat's own board rows and team messages.
#     The board is root:claude 2770 and the seat is outside `claude`, so without
#     this the heartbeat dispatched rows the seat could not read or close, and
#     `agent send` had no route. The verb takes its operation on stdin, derives
#     the seat from SUDO_UID, serves sandboxed seats only, and writes only rows
#     assigned to the caller (src/task/self.sh).
#   _dashboard_relay + _chat_e2e (DIVE-8284, only with the dashboard channel):
#     the web chat adapter reaches the app only through root, and on an
#     encrypted server opens and seals each message only through root.
#
# None of them gives the seat the box token, the box key, the shared group, any
# other seat's files, or any other command. classify_sudo_grant reports this
# file as `chat-only`, which still implies sandboxed.
render_sandboxed_chat_sudoers() {
  local user="$1" channels="${2:-dashboard}"
  cat <<SUDOERS
# Managed by 5dive (DIVE-8284, DIVE-9004). Self-only rails for sandboxed agent ${user}.
# Do not edit by hand; rewritten when the agent's channels change.
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive _team_self
SUDOERS
  channel_in_list dashboard "$channels" || return 0
  cat <<SUDOERS
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive _dashboard_relay
${user} ALL=(root) NOPASSWD: /usr/local/bin/5dive _chat_e2e
SUDOERS
}

# _sandboxed_sudoers_is_managed <file-content> — 0 when the content is a drop-in
# this function family wrote (either era), so a rewrite never clobbers a
# hand-placed policy.
_sandboxed_sudoers_is_managed() {
  [[ "$1" == '# Managed by 5dive (DIVE-8284). Web chat only, for sandboxed agent '* \
  || "$1" == '# Managed by 5dive (DIVE-8284, DIVE-9004). Self-only rails for sandboxed agent '* ]]
}

# sync_sandboxed_chat_sudoers <user> <channels> — bring the seat's drop-in to the
# render for <channels>. Writes a missing file or one this family wrote; leaves a
# hand-placed policy alone. Prints one word: written | current | kept.
sync_sandboxed_chat_sudoers() {
  local user="$1" channels="${2:-none}" d="${SUDOERS_D:-/etc/sudoers.d}" f tmp want cur
  f="${d}/${user}"
  want=$(render_sandboxed_chat_sudoers "$user" "$channels")
  if [[ -e "$f" ]]; then
    cur=$(cat -- "$f" 2>/dev/null)
    [[ "$cur" == "$want" ]] && { printf 'current\n'; return 0; }
    _sandboxed_sudoers_is_managed "$cur" || { printf 'kept\n'; return 0; }
  fi
  tmp=$(mktemp)
  printf '%s\n' "$want" > "$tmp"
  chmod 440 "$tmp"
  if visudo -cf "$tmp" >/dev/null 2>&1; then
    chown root:root "$tmp" 2>/dev/null || true
    mv "$tmp" "$f"
    chmod 440 "$f"
    printf 'written\n'
  else
    rm -f "$tmp"
    fail "$E_GENERIC" "generated sandboxed-seat sudoers for ${user} failed visudo validation; aborting (no partial install)"
  fi
}

# DIVE-9004: the sandboxed seat's unit drop-in. Resource limits (as before) AND
# its own primary group. The template unit runs every seat with `Group=claude`,
# so a sandboxed seat's LIVE process held gid claude: measured on a test box
# (hazy-fern, 2026-11-21) it could rw the whole board, read agents.json and list
# every other seat's home (`agent-X:claude 0750`) — the filesystem sandbox
# DIVE-1033 draws at the account was dissolved one layer up. The seat's own
# group closes that; its board work and messages go through _team_self.
render_sandboxed_isolation_dropin() {
  local grp="$1"
  printf '[Service]\nMemoryMax=512M\nCPUQuota=50%%\n# DIVE-9004: own group, not the template'"'"'s Group=claude (sandboxed seats stay outside the shared group)\nGroup=%s\n' "$grp"
}

# sync_sandboxed_isolation_dropin <name> — write the drop-in when it differs.
# Prints written | current. The caller daemon-reloads; the new group binds at
# the seat's next start.
sync_sandboxed_isolation_dropin() {
  local name="$1" d grp want f
  d="${SYSTEMD_UNIT_DIR:-/etc/systemd/system}/5dive-agent@${name}.service.d"
  f="${d}/isolation.conf"
  grp=$(id -gn "agent-${name}" 2>/dev/null) || grp=""
  [[ -n "$grp" && "$grp" != claude ]] \
    || fail "$E_GENERIC" "agent-${name} has no primary group of its own (got '${grp:-none}'); a sandboxed seat must not run as group claude"
  want=$(render_sandboxed_isolation_dropin "$grp")
  [[ -f "$f" && "$(cat -- "$f" 2>/dev/null)" == "$want" ]] && { printf 'current\n'; return 0; }
  mkdir -p "$d"
  printf '%s\n' "$want" > "$f"
  chmod 644 "$f"
  printf 'written\n'
}

# DIVE-4081: bring EXISTING standard seats forward when the managed sudoers
# template grows a new narrow primitive. create_agent_user writes the canonical
# policy for NEW seats, but a seat created before DIVE-3160 kept its old drop-in
# forever: the bundle knew how to delegate a signed gate answer through
# _task_answer, while the routed reviewer had no grant to reach it.
#
# Reconcile only a registry-labelled standard seat whose CURRENT per-user file
# is both 5dive-managed and cleanly classified cli-scoped. Missing, custom,
# admin, root-all, and extra-entry policies are left untouched. Preserve the two
# conditional broker capabilities from the enforced file itself, never from a
# registry label or stale env copy. The writer still visudo-validates and swaps
# atomically.
_reconcile_standard_sudoers_one() {
  local user="$1" d="${SUDOERS_D:-/etc/sudoers.d}" f current grant cls rest extra
  local can_push=0 can_deploy=0 wanted
  f="${d}/${user}"
  [[ -r "$f" ]] || { printf 'skipped\n'; return 0; }
  current=$(cat "$f")
  [[ "$current" == '# Managed by 5dive '* ]] || { printf 'skipped\n'; return 0; }
  grant=$(printf '%s\n' "$current" | classify_sudo_grant)
  cls="${grant%%|*}"; rest="${grant#*|}"; extra="${rest##*|}"
  [[ "$cls" == "cli-scoped" && "$extra" == "0" ]] \
    || { printf 'skipped\n'; return 0; }
  grep -qE '^[^#]*NOPASSWD: /usr/local/bin/5dive _push_do[[:space:]]*$' "$f" && can_push=1
  grep -qE '^[^#]*NOPASSWD: /usr/local/bin/5dive _deploy_do[[:space:]]*$' "$f" && can_deploy=1
  wanted=$(render_standard_sudoers "$user" "$can_push" "$can_deploy")
  [[ "$current" != "$wanted" ]] || { printf 'current\n'; return 0; }
  write_standard_sudoers "$user" "$can_push" "$can_deploy"
  printf 'updated\n'
}

cmd_agent_reconcile_sudoers() {
  require_root "agent _reconcile_sudoers"
  [[ $# -eq 0 ]] || fail "$E_USAGE" "agent _reconcile_sudoers takes no arguments"
  local reg name state updated=0 current=0 skipped=0
  reg=$(registry_read)
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    state=$(_reconcile_standard_sudoers_one "agent-${name}")
    case "$state" in
      updated) updated=$((updated + 1)) ;;
      current) current=$((current + 1)) ;;
      *)       skipped=$((skipped + 1)) ;;
    esac
  done < <(jq -r '.agents | to_entries[] | select(.value.isolation == "standard") | .key' <<<"$reg")
  # DIVE-8284: a sandboxed seat that already had web chat before its chat-only
  # drop-in existed gets it on this update; one without the channel loses it.
  local chans sandboxed=0 units=0
  while IFS=$'\t' read -r name chans; do
    [[ -n "$name" ]] || continue
    case "$(sync_sandboxed_chat_sudoers "agent-${name}" "$chans")" in
      written|removed) sandboxed=$((sandboxed + 1)) ;;
    esac
    # DIVE-9004: and its unit's own group. A subshell: a seat whose account is
    # gone (a registry orphan) is skipped, not allowed to end the pass.
    id "agent-${name}" >/dev/null 2>&1 || continue
    [[ "$( (sync_sandboxed_isolation_dropin "$name") 2>/dev/null)" == written ]] && units=$((units + 1))
  done < <(jq -r '.agents | to_entries[] | select(.value.isolation == "sandboxed") | "\(.key)\t\(.value.channels // "none")"' <<<"$reg")
  # The new group binds at each seat's next start; install.sh restarts agents
  # after this pass.
  (( units == 0 )) || systemctl daemon-reload 2>/dev/null || true
  ok "standard-seat sudoers reconciled: updated=${updated}, current=${current}, skipped=${skipped}; sandboxed chat grants changed=${sandboxed}; sandboxed units regrouped=${units}" \
     '{updated:($u|tonumber), current:($c|tonumber), skipped:($s|tonumber), sandboxedChat:($x|tonumber), sandboxedUnits:($g|tonumber)}' \
     --arg u "$updated" --arg c "$current" --arg s "$skipped" --arg x "$sandboxed" --arg g "$units"
}

# DIVE-4183: `agent grant <name> <merge|push|deploy>` — re-render ONE existing
# standard seat's managed sudoers from the CURRENT template, so a capability the
# template already knows how to emit reaches a seat that was created before it.
#
# The shape this closes. `_merge_do` is UNCONDITIONAL in render_standard_sudoers
# (DIVE-3474), but the policy is written ONLY by the create path, so both grader
# seats — provisioned before that line existed — held a four-grant drop-in and
# `5dive task merge` on a row they graded PASS returned "this seat holds no
# _merge_do grant, so NOTHING RAN". Every PASS became a message to an operator
# and a hand relay. `_reconcile_sudoers` (DIVE-4081) already re-renders, but it is
# a hidden fleet-wide installer migration: it names no seat, names no capability,
# and is not something an operator can reach for one seat and read the result of.
#
# What this verb is NOT: a way to widen a seat. The scope stays exactly what the
# template emits (exact command paths, params over stdin); a cli-root, root-all,
# custom or hand-edited policy is REFUSED, never rewritten — those are the files
# whose contents this CLI did not author and cannot re-derive.
#
# _agent_grant_plan <user> <capability> — the pure decision half, so the refusals
# are unit-gradeable without root, a real /etc/sudoers.d or an adduser. Reads the
# seat's ENFORCED policy through the documented SUDOERS_D seam and prints
#   <state>|<can_push>|<can_deploy>|<detail>
# where state is refuse | current | update. The two conditional broker
# capabilities are read back from the enforced FILE, never from a registry label
# or a stale env copy, so re-rendering for one axis cannot silently drop another.
_agent_grant_plan() {
  local user="$1" cap="$2" d="${SUDOERS_D:-/etc/sudoers.d}" f current grant cls rest extra
  local can_push=0 can_deploy=0 wanted
  f="${d}/${user}"
  if [[ ! -r "$f" ]]; then
    printf 'refuse|0|0|%s has no readable 5dive-managed sudoers policy at %s — a sandboxed seat holds none by design, and `agent grant` re-renders an existing policy rather than minting one\n' "$user" "$f"
    return 0
  fi
  current=$(cat "$f")
  if [[ "$current" != '# Managed by 5dive '* ]]; then
    printf 'refuse|0|0|%s is not a 5dive-managed policy (no managed header) — refusing to overwrite a file this CLI did not write\n' "$f"
    return 0
  fi
  grant=$(printf '%s\n' "$current" | classify_sudo_grant)
  cls="${grant%%|*}"; rest="${grant#*|}"; extra="${rest##*|}"
  if [[ "$cls" != "cli-scoped" ]]; then
    printf 'refuse|0|0|%s enforces a %s grant, not cli-scoped — `agent grant` re-renders the STANDARD template only, and applying it here would REPLACE a broader policy rather than extend a narrow one\n' "$user" "$cls"
    return 0
  fi
  if [[ "$extra" != "0" ]]; then
    printf 'refuse|0|0|%s carries sudoers entries this CLI did not write — re-rendering from the template would delete them. Reconcile the file by hand first\n' "$user"
    return 0
  fi
  grep -qE '^[^#]*NOPASSWD: /usr/local/bin/5dive _push_do[[:space:]]*$' "$f" && can_push=1
  grep -qE '^[^#]*NOPASSWD: /usr/local/bin/5dive _deploy_do[[:space:]]*$' "$f" && can_deploy=1
  # merge needs no axis: the template emits `_merge_do` unconditionally, so
  # re-rendering IS the grant. push and deploy each turn their own axis on and
  # never turn the other off.
  case "$cap" in
    merge)  : ;;
    push)   can_push=1 ;;
    deploy) can_deploy=1 ;;
  esac
  wanted=$(render_standard_sudoers "$user" "$can_push" "$can_deploy")
  if [[ "$current" == "$wanted" ]]; then
    printf 'current|%s|%s|%s already enforces the rendered policy for %s — nothing to do\n' "$can_push" "$can_deploy" "$user" "$cap"
    return 0
  fi
  printf 'update|%s|%s|re-render %s from the current template (can_push=%s, can_deploy=%s)\n' \
    "$can_push" "$can_deploy" "$f" "$can_push" "$can_deploy"
}

# DIVE-4557: the decision half of `agent grant <name> root`. Pure — reads the
# seat's ENFORCED policy through the documented SUDOERS_D seam, writes nothing,
# so every refusal is unit-gradeable without root or a real /etc/sudoers.d.
#
# Prints `<state>|<detail>`, where state is one of:
#   update  the seat is narrower than root (or holds no policy at all) — this is
#           the WIDENING case, and the only one that changes what the seat can do.
#   adopt   the seat ALREADY enforces root-all through a file this CLI did not
#           write (the pre-DIVE-1002 hand-written drop-in every legacy seat
#           carries). Capability does not change; management and the honest
#           label do. This is the case that must not read as `current`, because
#           `current` would mean "nothing to do" and leave the file unmanaged.
#   current the managed root policy is already installed, byte for byte.
#   refuse  a file this CLI did not write whose grant is NARROWER than root.
#           Re-rendering would DELETE an operator's policy rather than widen it;
#           they move it aside first, so the destruction is their act, not ours.
#
# Note the asymmetry with _agent_grant_plan: that verb refuses to MINT (it
# re-renders an existing standard policy), this one mints deliberately. Root is
# conferred, not reconciled — a sandboxed seat with no drop-in is a legitimate
# target for it, and the missing file is not evidence of anything.
_agent_grant_root_plan() {
  local user="$1" d="${SUDOERS_D:-/etc/sudoers.d}" f current grant cls wanted
  f="${d}/${user}"
  wanted=$(render_root_sudoers "$user")
  if [[ ! -r "$f" ]]; then
    printf 'update|%s holds no sudoers policy — minting the managed root policy at %s\n' "$user" "$f"
    return 0
  fi
  current=$(cat "$f")
  if [[ "$current" == "$wanted" ]]; then
    printf 'current|%s already enforces the managed root policy — nothing to do\n' "$user"
    return 0
  fi
  grant=$(printf '%s\n' "$current" | classify_sudo_grant)
  cls="${grant%%|*}"
  if [[ "$current" != '# Managed by 5dive '* ]]; then
    if [[ "$cls" == "root-all" ]]; then
      printf 'adopt|%s already enforces root-all through a policy this CLI did not write — replacing it with the managed equivalent (no change to what the seat can do)\n' "$user"
    else
      printf 'refuse|%s is not a 5dive-managed policy (no managed header) and enforces a %s grant, narrower than root — refusing to DELETE a policy this CLI did not write. Move %s aside first, then re-run\n' "$f" "$cls" "$f"
    fi
    return 0
  fi
  printf 'update|%s enforces a %s grant — widening it to unrestricted root\n' "$user" "$cls"
}

# DIVE-6410: the decision half of `agent grant <name> admin` — re-isolate ONE
# existing seat to admin, rendered exactly as `agent create --isolation=admin`
# renders it. Pure, through the SUDOERS_D seam, like _agent_grant_root_plan.
# Prints `<state>|<detail>`:
#   update   the seat holds a managed policy that is not the admin one (standard's
#            scoped grants, or managed root) or no policy at all.
#   current  the managed admin policy is already installed, byte for byte.
#   refuse   a file this CLI did not write. Replacing it could narrow a hand-made
#            root grant or delete an operator's own lines; they move it aside first.
_agent_grant_admin_plan() {
  local user="$1" d="${SUDOERS_D:-/etc/sudoers.d}" f current grant cls
  f="${d}/${user}"
  if [[ ! -r "$f" ]]; then
    printf 'update|%s holds no sudoers policy — minting the managed admin policy at %s\n' "$user" "$f"
    return 0
  fi
  current=$(cat "$f")
  if [[ "$current" == "$(render_admin_sudoers "$user")" ]]; then
    printf 'current|%s already enforces the managed admin policy — nothing to do\n' "$user"
    return 0
  fi
  grant=$(printf '%s\n' "$current" | classify_sudo_grant)
  cls="${grant%%|*}"
  if [[ "$current" != '# Managed by 5dive '* ]]; then
    printf 'refuse|%s is not a 5dive-managed policy (no managed header; it enforces a %s grant) — refusing to replace a policy this CLI did not write. Move %s aside first, then re-run\n' "$f" "$cls" "$f"
    return 0
  fi
  printf 'update|%s enforces a %s grant — re-rendering it as the admin policy (the 5dive CLI as root)\n' "$user" "$cls"
}

# DIVE-6410: the write half. The same three steps create runs for an admin seat
# (write_admin_sudoers, the label on both sources, the claude-keys membership),
# in that order: a label is never stamped over a failed write (DIVE-2079).
# A sandboxed seat is refused: it sits outside the shared group and holds ACLs
# instead, which only a re-create re-derives.
_cmd_agent_grant_admin() {
  local name="$1" user="$2" iso="$3"
  local plan state detail
  [[ "$iso" != "sandboxed" ]] \
    || fail "$E_USAGE" "agent '${name}' is sandboxed — it is outside the shared group and holds no sudoers, so re-isolating it needs a re-create (\`5dive agent create ${name} --isolation=admin\` after removing it), not a re-render"
  plan=$(_agent_grant_admin_plan "$user")
  state="${plan%%|*}"; detail="${plan#*|}"
  case "$state" in
    refuse) fail "$E_USAGE" "$detail" ;;
    update) write_admin_sudoers "$user" ;;
  esac
  local label_changed=false
  if [[ "$iso" != "admin" ]]; then
    _agent_stamp_isolation "$name" "admin"
    label_changed=true
  fi
  secrets_member_sync "$user" "admin" \
    || warn "could not add ${user} to ${SECRETS_GROUP}; 'sudo 5dive _secrets_posture' retries (DIVE-5690)"
  if [[ "$state" == "current" && "$label_changed" == false ]]; then
    ok "${name}: already admin (managed policy and label both in place)" \
       '{agent:$a, capability:"admin", changed:false, labelChanged:false, isolation:"admin"}' --arg a "$name"
    return 0
  fi
  ok "${name}: isolation is now admin (was ${iso}) — the 5dive CLI as root; a running seat gets the claude-keys group at its next restart" \
     '{agent:$a, capability:"admin", changed:($s=="update"), labelChanged:($l=="true"), isolation:"admin", previousIsolation:$i}' \
     --arg a "$name" --arg i "$iso" --arg s "$state" --arg l "$label_changed"
}

# DIVE-7143: plan for `agent grant <name> standard`, `<state>|<detail>`:
#   update   a 5dive-managed policy that is not the standard one (admin, root),
#            or no policy at all.
#   current  the managed standard policy (no push, no deploy) is installed.
#   refuse   a file this CLI did not write, as _agent_grant_admin_plan.
_agent_grant_standard_plan() {
  local user="$1" d="${SUDOERS_D:-/etc/sudoers.d}" f current grant cls
  f="${d}/${user}"
  if [[ ! -r "$f" ]]; then
    printf 'update|%s holds no sudoers policy — minting the managed standard policy at %s\n' "$user" "$f"
    return 0
  fi
  current=$(cat "$f")
  if [[ "$current" == "$(render_standard_sudoers "$user" 0 0)" ]]; then
    printf 'current|%s already enforces the managed standard policy — nothing to do\n' "$user"
    return 0
  fi
  grant=$(printf '%s\n' "$current" | classify_sudo_grant)
  cls="${grant%%|*}"
  if [[ "$current" != '# Managed by 5dive '* ]]; then
    printf 'refuse|%s is not a 5dive-managed policy (no managed header; it enforces a %s grant) — refusing to replace a policy this CLI did not write. Move %s aside first, then re-run\n' "$f" "$cls" "$f"
    return 0
  fi
  printf 'update|%s enforces a %s grant — re-rendering it as the standard policy (exact 5dive verbs only)\n' "$user" "$cls"
}

# DIVE-7143: the write half, the mirror of _cmd_agent_grant_admin: the standard
# policy (no push or deploy grant: a builder seat gets those with `agent grant
# <name> push|deploy` after), the label on both sources, and out of claude-keys.
# The sudo narrowing holds from the next sudo call; a RUNNING seat keeps the
# claude-keys group it started with until its next restart, which this does not
# do (a client's agent mid-task must not die): the nightly update restarts it.
_cmd_agent_grant_standard() {
  local name="$1" user="$2" iso="$3"
  local plan state detail
  [[ "$iso" != "sandboxed" ]] \
    || fail "$E_USAGE" "agent '${name}' is sandboxed — narrower than standard already; widening it needs a re-create, not a re-render"
  plan=$(_agent_grant_standard_plan "$user")
  state="${plan%%|*}"; detail="${plan#*|}"
  case "$state" in
    refuse) fail "$E_USAGE" "$detail" ;;
    update) write_standard_sudoers "$user" 0 0 ;;
  esac
  local label_changed=false
  if [[ "$iso" != "standard" ]]; then
    _agent_stamp_isolation "$name" "standard"
    label_changed=true
  fi
  secrets_member_sync "$user" "standard" \
    || warn "could not take ${user} out of ${SECRETS_GROUP}; 'sudo 5dive _secrets_posture' retries (DIVE-5690)"
  if [[ "$state" == "current" && "$label_changed" == false ]]; then
    ok "${name}: already standard (managed policy and label both in place)" \
       '{agent:$a, capability:"standard", changed:false, labelChanged:false, isolation:"standard", restartPending:false}' --arg a "$name"
    return 0
  fi
  ok "${name}: isolation is now standard (was ${iso}) — exact 5dive verbs only, from its next sudo call; a running seat leaves the claude-keys group at its next restart (not done here)" \
     '{agent:$a, capability:"standard", changed:($s=="update"), labelChanged:($l=="true"), isolation:"standard", previousIsolation:$i, restartPending:true}' \
     --arg a "$name" --arg i "$iso" --arg s "$state" --arg l "$label_changed"
}

# DIVE-4557: stamp the isolation LABEL on both sources of truth at once.
#
# There are two, they are independent, and nothing reconciles them (DIVE-2218):
# the registry, and `${ENV_DIR}/<name>.env`. agent_isolation_2src lets the ENV
# FILE win a disagreement, because that is what the call sites act on — so
# writing only the registry would leave every env-reading site still calling this
# seat `admin` while `agent info` called it `beyond-admin`. Both, or neither.
#
# Best-effort on the env file: a seat can legitimately have no env file, and a
# label that could not be stamped is WARNED, never silently dropped — the sudoers
# write has already happened by then and the operator needs to know the label
# lags the grant.
_agent_stamp_isolation() {
  local name="$1" label="$2"
  # Two `local`s on purpose: within ONE `local`, later initialisers do not see
  # the names declared beside them (SC2318), so a single line here would have
  # expanded the CALLER's $name into the env path.
  local ef="${ENV_DIR}/${name}.env"
  registry_read \
    | jq --arg n "$name" --arg i "$label" '.agents[$n].isolation = $i' \
    | registry_write
  if [[ -f "$ef" ]]; then
    if grep -q '^AGENT_ISOLATION=' "$ef"; then
      sed -i "s/^AGENT_ISOLATION=.*/AGENT_ISOLATION=${label}/" "$ef" \
        || warn "could not rewrite AGENT_ISOLATION in ${ef} — the registry says ${label} and the env file does not; every env-reading call site will keep using the old tier until you fix it by hand"
    else
      printf 'AGENT_ISOLATION=%s\n' "$label" >> "$ef" \
        || warn "could not append AGENT_ISOLATION to ${ef} — see above"
    fi
  else
    warn "no env file at ${ef} — the registry label is ${label} and nothing else records it"
  fi
}

# DIVE-4557: the write half of `agent grant <name> root`.
#
# Root-only to RUN (require_root, in the caller), refused to a seat caller that
# is not already root (DIVE-7982, _agent_grant_caller_refusal), and loud in the receipt, because
# root is a capability an operator confers rather than a default a seat drifts
# into. `main.sh` already routes this verb through the generic AUDIT_CMD path, so
# the audit row — who ran it, when, with what arguments — is written for free and
# is not re-implemented here.
#
# The label is stamped AFTER the sudoers write, never before: a stamped label
# over a failed write is the DIVE-2079 defect (a seat that reads more privileged
# than it is) manufactured by the tool that exists to prevent it. write_root_
# sudoers visudo-validates and fails loudly without a partial install, so the
# only reachable orderings are (no write, no stamp) and (write, stamp).
_cmd_agent_grant_root() {
  local name="$1" user="$2" iso="$3"
  local plan state detail
  plan=$(_agent_grant_root_plan "$user")
  state="${plan%%|*}"; detail="${plan#*|}"
  case "$state" in
    refuse) fail "$E_USAGE" "$detail" ;;
    current)
      # The policy is ours and correct; the LABEL may still lag it (a seat
      # granted root by an older build, or a registry restored from a backup).
      if [[ "$iso" != "beyond-admin" ]]; then
        _agent_stamp_isolation "$name" "beyond-admin"
        ok "${name}: already enforces the managed root policy — isolation label corrected to beyond-admin (was ${iso})" \
           '{agent:$a, capability:"root", changed:false, labelChanged:true, isolation:"beyond-admin", previousIsolation:$i}' \
           --arg a "$name" --arg i "$iso"
        return 0
      fi
      ok "${name}: already root (managed policy and beyond-admin label both in place)" \
         '{agent:$a, capability:"root", changed:false, labelChanged:false, isolation:"beyond-admin"}' \
         --arg a "$name"
      return 0 ;;
  esac
  write_root_sudoers "$user"
  _agent_stamp_isolation "$name" "beyond-admin"
  if [[ "$state" == "adopt" ]]; then
    warn "${name} ALREADY held unrestricted root through a hand-written drop-in — this did not widen the seat, it put an existing grant under management and made the label honest. ${detail}"
  else
    warn "${name} NOW HAS UNRESTRICTED ROOT on this box: any command, as any user, no password. That includes becoming \`claude\`, whose GitHub credential is the human operator's identity. This is wider than \`admin\`, which is the 5dive CLI as root and nothing else. If what this seat actually needed was host remediation, \`5dive host\` (units, journals, crontabs) already reaches it from inside the admin boundary with no sudoers change. Narrowing it again: \`5dive agent grant ${name} admin\` (DIVE-6410)."
  fi
  ok "${name}: $(if [[ "$state" == "adopt" ]]; then printf 'existing root policy brought under management'; else printf 'unrestricted root granted'; fi) — isolation label is now beyond-admin (was ${iso})" \
     '{agent:$a, capability:"root", changed:true, labelChanged:true, isolation:"beyond-admin", previousIsolation:$i, adopted:($s=="adopt")}' \
     --arg a "$name" --arg i "$iso" --arg s "$state"
}

# DIVE-7982: may THIS caller confer <cap>? rc 0 = yes; rc 1 = no, with the
# refusal text on stdout.
#
# `require_root` is not a caller check. An admin seat holds
# `NOPASSWD: /usr/local/bin/5dive *`, and `sudo 5dive …` IS EUID 0, so before this
# an admin seat could run `sudo 5dive agent grant <itself> root` and be root one
# command later. Admin was root-equivalent from DIVE-4557 (2026-09-15) on.
#
# The refused set is a seat caller widening a seat to admin or root. Allowed:
#   - a caller that is not a seat: direct root (no SUDO_UID), `claude` and a
#     human login under sudo. That is the box owner and the lead, unchanged.
#   - a seat whose own managed drop-in already grants ALL. It is root now, so
#     nothing it can confer is wider than what it holds.
#   - every other capability (standard, merge, push, deploy). Standard is a
#     downgrade, and the other three re-render the standard template, which
#     stays inside the 5dive CLI.
#
# WHO is asked uid-first through `_gate_authenticated_actor` (lib/actor.sh):
# EUID, then SUDO_UID only behind a real root check. sudo writes SUDO_UID, and a
# seat whose sudoers line names only /usr/local/bin/5dive cannot pass env vars
# through it, so it cannot clear or forge that value. $SUDO_USER is NOT read: it
# is a plain env var.
#
# Inventory of verbs that write sudoers, root units or root cron (2026-11-09):
# write_root_sudoers has exactly one caller, this verb's root path.
# write_admin_sudoers is reached from here and from `agent create`, which makes
# a NEW seat at most as wide as the admin caller (lateral, and the by-role
# default for every hire, so a lead seat must keep it). Every unit and
# /etc/cron.d writer (host unit repoint, team bot, local chat and panel,
# local-only, heartbeat driver) writes a fixed shape no caller argument reaches.
_agent_grant_caller_refusal() {
  local cap="$1" name="$2" caller f cls
  case "$cap" in root|admin) ;; *) return 0 ;; esac
  caller=$(_gate_authenticated_actor)
  [[ -n "$caller" ]] || return 0
  f="${SUDOERS_D:-/etc/sudoers.d}/agent-${caller}"
  if [[ -r "$f" ]]; then
    cls=$(classify_sudo_grant < "$f"); cls="${cls%%|*}"
    [[ "$cls" == "root-all" ]] && return 0
  fi
  printf "agent grant %s %s: refused — this command came from the agent '%s', and an agent can't give itself or another agent %s. Ask the box owner to run it from their own login (or as root)." \
    "$name" "$cap" "$caller" "$cap"
  return 1
}

cmd_agent_grant() {
  require_root "agent grant"
  local name="${1:-}" cap="${2:-}"
  [[ $# -eq 2 && -n "$name" && -n "$cap" ]] \
    || fail "$E_USAGE" "usage: 5dive agent grant <name> <merge|push|deploy|admin|root|standard>"
  case "$cap" in
    merge|push|deploy|admin|root|standard) ;;
    *) fail "$E_USAGE" "unknown capability '${cap}' — one of: merge, push, deploy, admin, root, standard" ;;
  esac
  # DIVE-7982: before any read or write, so a refused call touches nothing.
  local refusal
  refusal=$(_agent_grant_caller_refusal "$cap" "$name") || fail "$E_PERMISSION" "$refusal"
  local user="agent-${name}" reg iso
  reg=$(registry_read)
  jq -e --arg n "$name" '.agents[$n] != null' <<<"$reg" >/dev/null 2>&1 \
    || fail "$E_USAGE" "no agent named '${name}' in the registry"
  iso=$(jq -r --arg n "$name" '.agents[$n].isolation // "unknown"' <<<"$reg")
  # DIVE-4557: `root` is a CONFERRAL, not a re-render, so it takes its own path
  # and accepts any starting tier. Everything below this block is the DIVE-4183
  # standard-template re-render and is unchanged.
  if [[ "$cap" == "root" ]]; then
    _cmd_agent_grant_root "$name" "$user" "$iso"
    return $?
  fi
  # DIVE-6410: `admin` re-isolates the seat to the admin tier, from standard or
  # from managed root. Its own path for the same reason as root.
  if [[ "$cap" == "admin" ]]; then
    _cmd_agent_grant_admin "$name" "$user" "$iso"
    return $?
  fi
  # DIVE-7143: `standard` re-isolates an admin (or managed-root) seat DOWN to the
  # standard tier, the box pass that puts existing seats on the by-role rule.
  if [[ "$cap" == "standard" ]]; then
    _cmd_agent_grant_standard "$name" "$user" "$iso"
    return $?
  fi
  [[ "$iso" == "standard" ]] \
    || fail "$E_USAGE" "agent '${name}' is labelled isolation='${iso}', not standard — \`agent grant\` re-renders the standard template only (an admin seat already reaches the whole CLI as root; a sandboxed seat holds no policy by design). To give this seat the whole box instead: \`5dive agent grant ${name} root\`"
  local plan state push deploy detail
  plan=$(_agent_grant_plan "$user" "$cap")
  state="${plan%%|*}"; plan="${plan#*|}"
  push="${plan%%|*}";  plan="${plan#*|}"
  deploy="${plan%%|*}"; detail="${plan#*|}"
  case "$state" in
    refuse) fail "$E_USAGE" "$detail" ;;
    current)
      ok "${name}: ${cap} grant already in place (no change)" \
         '{agent:$a, capability:$c, changed:false, canPush:($p=="1"), canDeploy:($d=="1")}' \
         --arg a "$name" --arg c "$cap" --arg p "$push" --arg d "$deploy"
      return 0 ;;
  esac
  # write_standard_sudoers visudo-validates the rendered file BEFORE it installs
  # it and fails loudly without a partial write, so a malformed template can
  # never lock the box out through this path either.
  write_standard_sudoers "$user" "$push" "$deploy"
  ok "${name}: managed sudoers re-rendered — ${cap} grant applied" \
     '{agent:$a, capability:$c, changed:true, canPush:($p=="1"), canDeploy:($d=="1")}' \
     --arg a "$name" --arg c "$cap" --arg p "$push" --arg d "$deploy"
}

# DIVE-2138 (gh#222, A-MO7SEN): where agent homes live, and where a removed
# agent's home goes. Quarantine, not delete — an agent home can hold work the
# operator still wants, and teardown is not the moment to make that call
# irreversibly. Root-owned 0700 so a RECYCLED uid cannot read what it inherits
# the number of. AGENT_HOME_ROOT is the same STATE_DIR-style override the rest
# of the CLI uses; it is what lets the rootless unit harness drive these paths.
AGENT_HOME_ROOT="${AGENT_HOME_ROOT:-/home}"
REAPED_DIR="${REAPED_DIR:-${AGENT_HOME_ROOT}/.5dive-reaped}"

# DIVE-2138: move a removed agent's home into the reaped area.
#
# `deluser` here runs WITHOUT --remove-home (deliberately, see delete_agent_user),
# so /home/agent-<name> outlived the user — and `adduser` RECYCLES freed uids.
# The next agent created therefore took the dead agent's uid and with it
# ownership of the dead agent's home, auth.json / credentials.toml / channel
# .env files included. Not a privilege escalation, but no operator expects
# `agent rm` to leave that behind. Moving the home aside is what actually
# closes it: after this, the recycled uid inherits a number and nothing else.
#
# Sets _RM_HOME_DISPOSITION for the caller's JSON/receipt. Best-effort: a
# failure here is LOUD (it is the security-relevant half) but never fails the
# remove, which has already torn down the unit and the secrets.
quarantine_agent_home() {
  local name="$1" home="$2" purge="${3:-0}"
  _RM_HOME_DISPOSITION="absent"
  [[ -n "$home" && -d "$home" ]] || return 0
  # Hard guard. `home` comes from getent, i.e. from a file this code does not
  # own, and everything below is a recursive chown or an rm -rf. Act ONLY on
  # the exact conventional path for THIS agent; anything else (a custom
  # --home, /home/claude, /, a symlink target) is reported and left alone.
  if [[ "$home" != "${AGENT_HOME_ROOT}/agent-${name}" || -L "$home" ]]; then
    _RM_HOME_DISPOSITION="left-in-place"
    warn "home for agent '${name}' is '${home}', not the expected ${AGENT_HOME_ROOT}/agent-${name} — leaving it untouched. Check it by hand: a home left on disk can be inherited by a later agent that recycles this uid (DIVE-2138)."
    return 0
  fi
  if [[ "$purge" == "1" ]]; then
    if rm -rf -- "$home" 2>/dev/null; then
      _RM_HOME_DISPOSITION="purged"
      step "purged home ${home} (--purge-home)"
    else
      _RM_HOME_DISPOSITION="failed"
      warn "could not purge ${home} — it stays on disk and a later agent recycling this uid would inherit it. Remove it by hand: sudo rm -rf ${home}"
    fi
    return 0
  fi
  local ts dest
  ts=$(date +%Y%m%d%H%M%S)
  dest="${REAPED_DIR}/${name}-${ts}"
  if ! mkdir -p "$REAPED_DIR" 2>/dev/null; then
    _RM_HOME_DISPOSITION="failed"
    warn "could not create ${REAPED_DIR} — ${home} stays on disk and a later agent recycling this uid would inherit it (DIVE-2138). Move it aside by hand."
    return 0
  fi
  chown root:root "$REAPED_DIR" 2>/dev/null || true
  chmod 0700 "$REAPED_DIR" 2>/dev/null || true
  if mv -- "$home" "$dest" 2>/dev/null; then
    # Order matters: chown BEFORE chmod is fine either way here because the
    # destination is already inside a 0700 root-only directory, so nothing
    # unprivileged can traverse into it at any point in between.
    chown -R root:root "$dest" 2>/dev/null || true
    chmod 0700 "$dest" 2>/dev/null || true
    _RM_HOME_DISPOSITION="quarantined:${dest}"
    step "quarantined home ${home} -> ${dest} (root-only 0700; delete when you are sure)"
  else
    _RM_HOME_DISPOSITION="failed"
    warn "could not move ${home} aside — it stays on disk and a later agent recycling this uid would inherit it, credentials included (DIVE-2138). Move it by hand: sudo mv ${home} ${dest}"
  fi
}

# DIVE-4340: the OS half of a removal can fail, and it used to fail SILENTLY.
# `deluser` ran as `deluser ... 2>/dev/null || true` and the caller deleted the
# registry row regardless, so on exact-swallow 8 of 12 `agent-*` accounts
# outlived the seats that owned them — each still holding its home AND its
# membership in the shared credential group — while `agent rm` printed
# "removed." and returned removed:true. With the row gone the supported retry
# was gone too: `agent rm` answers E_NOT_FOUND for a name the registry no longer
# knows. So the reason a teardown could not finish is written to the audit log
# and named on stderr, and `5dive doctor --category=registry --fix` is the
# second chance (doctor_check_orphan_seats).
_rm_audit_teardown_failure() {
  local user="$1" reason="$2"
  declare -F audit_log >/dev/null 2>&1 || return 0
  audit_log "agent rm" "os-teardown-incomplete" 1 -- "$user" "$reason" || true
  return 0
}

# DIVE-4340 (iteration 2): membership in the shared credential group can
# OUTLIVE the passwd entry. `deluser` drops a user from every group it belongs
# to, so the two normally move together — but they come apart exactly in the
# cases this row exists for: a teardown that half-ran, a group file edited by
# hand, an account removed by something that was not `agent rm`. Iteration 1
# returned at the `id -u` guard for such a name and left the membership in
# place, while the caller (`doctor --fix`) went on to report the seat reaped.
# That group is what this box scopes its shared credentials to, so a member
# with no account is the more dangerous half of the pair, not the lesser one.
#
# Sets _RM_GROUP_DISPOSITION: absent (never a member) / dropped / present.
_rm_drop_group_membership() {
  local user="agent-${1}" group="${AGENT_SHARED_GROUP:-claude}"
  _RM_GROUP_DISPOSITION="absent"
  _rm_in_group() {
    getent group "$group" 2>/dev/null | awk -F: '{print $4}' | tr ',' '\n' \
      | grep -qx "$user"
  }
  _rm_in_group || { unset -f _rm_in_group; return 0; }
  local gp_err="" gp_rc=0
  # gpasswd -d is the narrow form: it removes ONE membership and never touches
  # the account, which is the whole point here — there is no account to touch.
  gp_err=$(gpasswd -d "$user" "$group" 2>&1) || gp_rc=$?
  if _rm_in_group; then
    _RM_GROUP_DISPOSITION="present"
    local reason
    if [[ $EUID -ne 0 ]]; then
      reason="not root (EUID=$EUID): dropping a group membership needs root"
    else
      reason="gpasswd -d exited ${gp_rc}: $(printf '%s' "$gp_err" | tr '\n\t' '  ' | cut -c1-200)"
    fi
    _rm_audit_teardown_failure "$user" "group ${group}: ${reason}"
    warn "${user} has no account but is STILL a member of group '${group}' (${reason}) — the group this box's shared credentials are scoped to. Drop it with: sudo gpasswd -d ${user} ${group} (DIVE-4340)"
  else
    _RM_GROUP_DISPOSITION="dropped"
  fi
  unset -f _rm_in_group
  return 0
}

# DIVE-5308: every systemd unit instance named for the seat, not just the agent
# unit. Plugins instance their own templates on the seat's USER name — the
# browser plugin's `5dive-browser-probe@agent-<name>.timer` is the measured one
# — and the remove only ever stopped `5dive-agent@<name>.service`, so after a
# reap that timer stayed enabled and fired every 6h for a user that no longer
# existed. Enumerated by pattern rather than listed, so a plugin's next unit is
# covered without this file learning its name. `list-unit-files` as well as
# `list-units`: an enabled timer whose unit is not loaded is still enabled.
#
# The sandbox drop-in goes too. It is written per NAME at create time and was
# never removed, so a later STANDARD seat re-created under the same name came
# up with the old seat's MemoryMax/CPUQuota.
_rm_disable_seat_units() {
  local name="$1" u
  local -a units=()
  mapfile -t units < <(
    {
      printf '%s\n' "5dive-agent@${name}.service"
      systemctl list-units --all --plain --no-legend "*@agent-${name}.*" 2>/dev/null
      systemctl list-unit-files --plain --no-legend "*@agent-${name}.*" 2>/dev/null
    } | awk '{ for (i = 1; i <= NF; i++) if ($i ~ /@/) { print $i; break } }' | sort -u
  )
  for u in "${units[@]}"; do
    # The glob is the filter systemd applied; this is the one we trust. A name
    # is never a prefix match: `agent-a.` cannot select `agent-ab.timer`.
    [[ "$u" == "5dive-agent@${name}.service" || "$u" == *"@agent-${name}."* ]] || continue
    systemctl disable --now "$u" >/dev/null 2>&1 || true
    systemctl reset-failed "$u" >/dev/null 2>&1 || true
  done
  # DIVE-9644: a pack app's unit file goes too (the loop above only disabled it).
  declare -F _pack_apps_remove_units >/dev/null 2>&1 && _pack_apps_remove_units "$name"
  local dropin="${SYSTEMD_UNIT_DIR:-/etc/systemd/system}/5dive-agent@${name}.service.d"
  if [[ -d "$dropin" && ! -L "$dropin" ]]; then
    rm -rf -- "$dropin" 2>/dev/null \
      || warn "could not remove ${dropin} — a seat re-created as '${name}' would inherit its limits. Remove it by hand: sudo rm -rf ${dropin}"
    systemctl daemon-reload >/dev/null 2>&1 || true
  fi
  return 0
}

# DIVE-5308: files OUTSIDE the home that the freed uid still owns. DIVE-2138
# quarantined the home because adduser recycles uids; the same recycling hands
# the next seat everything else the old uid owned — measured: its browser
# profile under browser-profiles/agent-<name> (logged-in site sessions), and
# shared logs such as notify/audit-drops.log. Run AFTER deluser, with the uid
# resolved BEFORE it.
#
#   - a path named for the seat (a component that is `agent-<name>`, or begins
#     `agent-<name>.` / `agent-<name>_`) is seat-private: the topmost such path
#     is moved into the quarantine, root-only, exactly like the home;
#   - anything else is a shared file the seat happened to create: it stays put
#     and is handed to root:<shared group>, so it keeps working for the others.
#
# DIVE-5481: under --purge-home the seat-private paths are DELETED, not moved
# into a `-files` quarantine. --purge-home is the operator's opt-in to an
# irreversible delete; keeping a root-only copy of the dead seat's logged-in
# browser sessions after it is the opposite of what was asked. Invisible until
# DIVE-5478 gave every new seat a browser store at create. The shared-file
# chown half is the same either way.
#
# Sets _RM_FILES_DISPOSITION: none / swept:<chowned>+<quarantined> /
# purged:<chowned>+<deleted> (--purge-home) / incomplete.
SEAT_SWEEP_ROOTS="${SEAT_SWEEP_ROOTS:-${STATE_DIR:-/var/lib/5dive} /var/log/5dive}"
_rm_sweep_uid_files() {
  local name="$1" uid="$2" purge="${3:-0}" group="${AGENT_SHARED_GROUP:-claude}"
  _RM_FILES_DISPOSITION="none"
  # A uid that is root, not a number, or that already resolves to an account is
  # not a freed uid, and everything below hands its files to someone else.
  [[ "$uid" =~ ^[0-9]+$ ]] && (( uid > 0 )) || return 0
  if getent passwd "$uid" >/dev/null 2>&1; then
    warn "uid ${uid} of the removed agent-${name} already belongs to another account — not sweeping its files (DIVE-5308)"
    return 0
  fi
  local -a roots=() hits=()
  local r
  for r in $SEAT_SWEEP_ROOTS; do [[ -d "$r" && ! -L "$r" ]] && roots+=("$r"); done
  (( ${#roots[@]} )) || return 0
  mapfile -d '' -t hits < <(find "${roots[@]}" -uid "$uid" -print0 2>/dev/null)
  (( ${#hits[@]} )) || return 0

  local f rel top comp ts dest qroot="" moved=0 purged=0 chowned=0 failed=0
  local -A private=()
  for f in "${hits[@]}"; do
    for r in "${roots[@]}"; do
      [[ "$f" == "$r"/* ]] || continue
      rel="${f#"$r"/}"; top="$r"
      while [[ -n "$rel" ]]; do
        comp="${rel%%/*}"; top="${top}/${comp}"
        if [[ "$comp" == "agent-${name}" || "$comp" == "agent-${name}."* || "$comp" == "agent-${name}_"* ]]; then
          private["$top"]=1; break
        fi
        [[ "$rel" == */* ]] && rel="${rel#*/}" || rel=""
      done
      break
    done
  done
  if (( ${#private[@]} )) && [[ "$purge" == "1" ]]; then
    local -a tops=()
    mapfile -t tops < <(printf '%s\n' "${!private[@]}" | sort)
    for top in "${tops[@]}"; do
      [[ -e "$top" || -L "$top" ]] || continue   # inside a path already deleted
      if rm -rf -- "$top" 2>/dev/null && [[ ! -e "$top" && ! -L "$top" ]]; then
        purged=$((purged+1))
      else
        failed=$((failed+1))
        warn "could not purge ${top} — a later agent recycling uid ${uid} would inherit it. Remove it by hand: sudo rm -rf ${top}"
      fi
    done
  elif (( ${#private[@]} )); then
    ts=$(date +%Y%m%d%H%M%S)
    qroot="${REAPED_DIR}/${name}-${ts}-files"
    if mkdir -p "$qroot" 2>/dev/null; then
      chown root:root "$REAPED_DIR" "$qroot" 2>/dev/null || true
      chmod 0700 "$REAPED_DIR" "$qroot" 2>/dev/null || true
      local -a tops=()
      mapfile -t tops < <(printf '%s\n' "${!private[@]}" | sort)
      for top in "${tops[@]}"; do
        [[ -e "$top" || -L "$top" ]] || continue   # inside a path already moved
        dest="${qroot}${top}"
        if mkdir -p "$(dirname "$dest")" 2>/dev/null && mv -- "$top" "$dest" 2>/dev/null; then
          chown -hR root:root "$dest" 2>/dev/null || true
          moved=$((moved+1))
        else
          failed=$((failed+1))
          warn "could not move ${top} aside — a later agent recycling uid ${uid} would inherit it. Move it by hand into ${qroot}"
        fi
      done
    else
      failed=$((failed+${#private[@]}))
      warn "could not create ${qroot} — the paths named for agent-${name} stay in place, owned by the freed uid ${uid}"
    fi
  fi
  for f in "${hits[@]}"; do
    [[ -e "$f" || -L "$f" ]] || continue   # moved or purged with a seat-private path
    [[ "$(stat -c %u -- "$f" 2>/dev/null)" == "$uid" ]] || continue
    if chown -h "root:${group}" -- "$f" 2>/dev/null; then
      chowned=$((chowned+1))
    else
      failed=$((failed+1))
    fi
  done
  if (( failed )); then
    _RM_FILES_DISPOSITION="incomplete"
    _rm_audit_teardown_failure "agent-${name}" "uid ${uid}: ${failed} file(s) under ${SEAT_SWEEP_ROOTS} could not be handed back"
    warn "${failed} file(s) still owned by the freed uid ${uid} — a later agent on that uid inherits them. List them with: sudo find ${SEAT_SWEEP_ROOTS} -uid ${uid} (DIVE-5308)"
  elif [[ "$purge" == "1" ]]; then
    _RM_FILES_DISPOSITION="purged:${chowned}+${purged}"
  else
    _RM_FILES_DISPOSITION="swept:${chowned}+${moved}"
  fi
  (( purged )) && step "purged ${purged} path(s) named for agent-${name} (--purge-home)"
  (( moved )) && step "quarantined ${moved} path(s) named for agent-${name} -> ${qroot}"
  (( chowned )) && step "handed ${chowned} shared file(s) of the freed uid ${uid} to root:${group}"
  return 0
}

# DIVE-5807: stop everything the seat still runs, BEFORE deluser. `userdel`
# refuses a user with a live process (exit 8), and on divine-owl that is how a
# removed seat survived: the removal ran in the same second as the seat's own
# cron job, so the account, its groups, the process (a public server on
# 0.0.0.0, reparented to PID 1 inside cron.service, its launching script
# already deleted) all stayed. Stopping the agent unit does not reach a process
# cron or a login session started, so: drop the crontab first (no new job), end
# its logind sessions, then signal by uid until none is left — TERM once, then
# KILL. Real and effective uid both, so a setuid child is not missed.
#
# Kills by uid ONLY when that uid resolves to exactly this seat's account: an
# empty, root, or someone-else's uid here would be a box-wide kill.
#
# Sets _RM_PROCS_DISPOSITION: none / stopped:<n> / survived:<n>.
RM_PROC_WAIT_TRIES="${RM_PROC_WAIT_TRIES:-20}"
_rm_seat_pids() { { pgrep -U "$1"; pgrep -u "$1"; } 2>/dev/null | sort -un; }
_rm_stop_seat_processes() {
  local user="$1" uid="$2" i sig=TERM p
  local -a pids=()
  local -A seen=()
  _RM_PROCS_DISPOSITION="none"
  [[ "$uid" =~ ^[0-9]+$ ]] && (( uid > 0 )) || return 0
  [[ "$(getent passwd "$uid" 2>/dev/null | cut -d: -f1)" == "$user" ]] || return 0
  crontab -u "$user" -r >/dev/null 2>&1 || true
  if command -v loginctl >/dev/null 2>&1; then
    loginctl terminate-user "$user" >/dev/null 2>&1 || true
  fi
  for (( i = 0; i < RM_PROC_WAIT_TRIES; i++ )); do
    mapfile -t pids < <(_rm_seat_pids "$uid")
    (( ${#pids[@]} )) || break
    for p in "${pids[@]}"; do seen["$p"]=1; done
    kill -"$sig" "${pids[@]}" 2>/dev/null || true
    sig=KILL
    sleep 0.25
  done
  mapfile -t pids < <(_rm_seat_pids "$uid")
  if (( ${#pids[@]} )); then
    _RM_PROCS_DISPOSITION="survived:${#pids[@]}"
    _rm_audit_teardown_failure "$user" "uid ${uid}: ${#pids[@]} process(es) survived SIGKILL: ${pids[*]}"
    warn "${#pids[@]} process(es) of ${user} survived SIGKILL (pids ${pids[*]}) — deluser will refuse the account while they run. Check: ps -o pid,user,args -u ${uid} (DIVE-5807)"
  elif (( ${#seen[@]} )); then
    _RM_PROCS_DISPOSITION="stopped:${#seen[@]}"
    step "stopped ${#seen[@]} process(es) still running as ${user}"
  fi
  return 0
}

delete_agent_user() {
  local name="$1" purge_home="${2:-0}"
  local user="agent-${name}"
  _RM_HOME_DISPOSITION="absent"
  _RM_USER_DISPOSITION="absent"
  _RM_GROUP_DISPOSITION="absent"
  _RM_FILES_DISPOSITION="none"
  _RM_PROCS_DISPOSITION="none"
  _RM_ROUTES_DISPOSITION="none"
  # DIVE-5308: units are matched by name, so this runs with or without an
  # account — a unit can outlive the passwd entry it was started for.
  _rm_disable_seat_units "$name"
  # DIVE-5807: so are the seat's public routes (route_remove_seat, cmd_route.sh).
  declare -F route_remove_seat >/dev/null 2>&1 && route_remove_seat "$name"
  # DIVE-9847: and the client domains it pointed at its sites (cmd_site.sh).
  declare -F site_domain_remove_seat >/dev/null 2>&1 && site_domain_remove_seat "$name"
  if ! id -u "$user" &>/dev/null; then
    # No passwd entry is NOT the same as nothing left to do.
    _rm_drop_group_membership "$name"
    return 0
  fi
  _RM_USER_DISPOSITION="deleted"
  # DIVE-5308: the uid, while the name still resolves — the file sweep below
  # runs after deluser and can only find what the freed uid owns by number.
  local old_uid
  old_uid=$(id -u "$user" 2>/dev/null) || old_uid=""
  # DIVE-2138: resolve the home from passwd BEFORE deluser, while the name
  # still resolves — afterwards there is no record of where it was.
  local home
  home=$(getent passwd "$user" | cut -d: -f6)
  [[ -n "$home" ]] || home="${AGENT_HOME_ROOT}/agent-${name}"
  # DIVE-1033: drop any traverse ACL we granted a sandboxed agent on
  # /home/claude BEFORE deluser, while the name still resolves — afterwards the
  # entry would linger as a bare numeric uid. No-op (harmless) for admin/standard.
  setfacl -x "u:${user}" /home/claude 2>/dev/null || true
  # Skip --remove-home: DIVE-2138 quarantines the home below instead, so the
  # operator keeps whatever was in it while a recycled uid inherits nothing.
  #
  # DIVE-4340: keep deluser's own words. The verdict below is not its exit code
  # but whether the account is STILL THERE afterwards — the two disagree (a
  # non-root caller, a busy uid, a deluser that half-ran), and only the second
  # one is the thing an operator cares about.
  #
  # DIVE-5807: nothing of the seat may still run when deluser looks, and a cron
  # job can start in the gap — so a refusal gets one more stop and one retry.
  _rm_stop_seat_processes "$user" "$old_uid"
  local du_err="" du_rc=0
  du_err=$(deluser --quiet "$user" 2>&1) || du_rc=$?
  if id -u "$user" &>/dev/null; then
    _rm_stop_seat_processes "$user" "$old_uid"
    du_rc=0
    du_err=$(deluser --quiet "$user" 2>&1) || du_rc=$?
  fi
  if id -u "$user" &>/dev/null; then
    _RM_USER_DISPOSITION="present"
    local reason group
    group="${AGENT_SHARED_GROUP:-claude}"
    if [[ $EUID -ne 0 ]]; then
      reason="not root (EUID=$EUID): deleting a user needs root"
    else
      reason="deluser exited ${du_rc}: $(printf '%s' "$du_err" | tr '\n\t' '  ' | cut -c1-200)"
    fi
    _rm_audit_teardown_failure "$user" "$reason"
    warn "user ${user} SURVIVED the remove (${reason}). It keeps its home and its membership in group '${group}' — the group this box's shared credentials are scoped to. Reap it with: sudo 5dive doctor --category=registry --fix (DIVE-4340)"
  fi
  rm -f "/etc/sudoers.d/${user}"
  # DIVE-2102: the grant is gone as of the line above, so the capability rows
  # recording it stop being true HERE. Mirrors the mint site: rows are written
  # on the write that installs the grant and dropped on the write that removes
  # it. Without this a reaped agent stays a CONFIRMED holder forever — and
  # confirmed-holder is the only claim this registry makes, so a stale one is
  # the only kind of wrong answer it can produce. DIVE-2138 documents that
  # names and uids really are recycled on this host, so the successor would
  # inherit its predecessor's confirmations.
  capability_forget_agent "$user" || true
  quarantine_agent_home "$name" "$home" "$purge_home"
  # Only a uid that is actually free: if the account survived deluser, its
  # files are still its own.
  [[ "$_RM_USER_DISPOSITION" == "deleted" ]] && _rm_sweep_uid_files "$name" "$old_uid" "$purge_home"
  return 0
}

# DIVE-2138 (gh#222, A-MO7SEN): refuse a create whose home dir is a leftover.
#
# The reported failure was NOT the warning — it was WHERE the warning landed.
# `adduser` only warns on an existing home ("Not touching this directory"), so
# create sailed on, registered the agent in agents.json AND attached it to the
# team bot, and only THEN died on the first write into a directory it did not
# own. That left a half-created agent in the registry. Checked here, up front,
# before any mutation, the same box state is a clean refusal.
#
# Returns 0 (silent) for the two legitimate shapes: no home at all, and a home
# already owned by the user we are about to (re-)provision.
agent_home_conflict_check() {
  local name="$1"
  # Separate lines: a same-`local` ${name} is not yet assigned, which under
  # `set -u` aborts the whole CLI rather than merely reading empty.
  local user="agent-${name}"
  local home="${AGENT_HOME_ROOT}/agent-${name}"
  [[ -e "$home" ]] || return 0
  local owner_u owner_n
  owner_u=$(stat -c '%u' "$home" 2>/dev/null) || return 0
  owner_n=$(stat -c '%U' "$home" 2>/dev/null || echo "$owner_u")
  # Existing user that already owns it => ordinary re-provision, not a leftover.
  if id -u "$user" &>/dev/null && [[ "$owner_u" == "$(id -u "$user")" ]]; then
    return 0
  fi
  # Name the uid explicitly: the whole failure mode is uid recycling, and on the
  # reported box the owner did not resolve to a name at all (uid 1006, no such
  # user) — a report that only prints a name says nothing in exactly that case.
  fail "$E_CONFLICT" "${home} is a leftover home owned by ${owner_n} (uid ${owner_u}) — move it aside before creating ${name}"
}

# DIVE-499: accepted autonomy modes. 'son-of-anton' is a yolo synonym (a Silicon
# Valley nod); the runtime (5dive-agent-start) maps both to the same directive.
# DIVE-8853: 'full' is YOLO team freedom: no hard gates either (5dive-agent-start).
valid_autonomy() { [[ "$1" =~ ^(standard|yolo|son-of-anton|full)$ ]]; }

write_agent_env() {
  local name="$1" type="$2" channels="$3" workdir="${4:-}" profile="${5:-}" isolation="${6:-standard}"
  local env_file="${ENV_DIR}/${name}.env"
  # DIVE-499: per-agent autonomy mode (standard|yolo, alias son-of-anton). The
  # caller sets _AUTONOMY_OVERRIDE to change it (create --yolo / `set autonomy=`);
  # otherwise we PRESERVE whatever is already in the file, so an unrelated rewrite
  # (channels/workdir/auth set) never silently drops it. 'standard' = no line.
  local autonomy="${_AUTONOMY_OVERRIDE:-}"
  if [[ -z "$autonomy" && -r "$env_file" ]]; then
    autonomy=$(sed -n 's/^AGENT_AUTONOMY=//p' "$env_file" | head -1)
  fi
  # DIVE-1462/STEER-4: delegated-push capability, same PRESERVE-unless-overridden
  # discipline as autonomy. The caller sets _CAN_PUSH_OVERRIDE (create --can-push)
  # to change it; otherwise keep the file's current value so an unrelated rewrite
  # doesn't silently drop the builder capability. '1' = builder; anything else = no
  # line. Informational/audit record + future re-provision source (the sudoers
  # grant itself is written authoritatively by create_agent_user at create time).
  local can_push="${_CAN_PUSH_OVERRIDE:-}"
  if [[ -z "$can_push" && -r "$env_file" ]]; then
    can_push=$(sed -n 's/^AGENT_CAN_PUSH=//p' "$env_file" | head -1)
  fi
  # INST-5: same PRESERVE-unless-overridden discipline for delegated deploy.
  local can_deploy="${_CAN_DEPLOY_OVERRIDE:-}"
  if [[ -z "$can_deploy" && -r "$env_file" ]]; then
    can_deploy=$(sed -n 's/^AGENT_CAN_DEPLOY=//p' "$env_file" | head -1)
  fi
  # DIVE-6345: Claude in Chrome for this agent (`agent config set chrome=on|off`),
  # same discipline. '1' = on; anything else = no line.
  local chrome="${_CHROME_OVERRIDE:-}"
  if [[ -z "$chrome" && -r "$env_file" ]]; then
    chrome=$(sed -n 's/^AGENT_CHROME=//p' "$env_file" | head -1)
  fi
  # DIVE-9253: a chat-only agent (`agent create --chat-only`). Sticky: no
  # rewrite (channels, model, autonomy) can drop it; only removing the agent does.
  local chat_only="${_CHAT_ONLY_OVERRIDE:-}"
  if [[ -z "$chat_only" && -r "$env_file" ]]; then
    chat_only=$(sed -n 's/^AGENT_CHAT_ONLY=//p' "$env_file" | head -1)
  fi
  # DIVE-7333: the openclaw/hermes model pin (`agent config set model=`), same
  # discipline. Empty = no line: the seat runs its account's model.
  local model_pin="${_MODEL_OVERRIDE:-}"
  if [[ -z "$model_pin" && -r "$env_file" ]]; then
    model_pin=$(sed -n 's/^AGENT_MODEL=//p' "$env_file" | head -1)
  fi
  # DIVE-8294: an OpenClaw seat's own gateway port (src/lib/agent_env.sh). Kept
  # across every rewrite; a seat that is no longer openclaw drops it.
  local oc_port=""
  if [[ "$type" == openclaw && -r "$env_file" ]]; then
    oc_port=$(sed -n 's/^AGENT_OPENCLAW_PORT=//p' "$env_file" | head -1)
  fi
  {
    printf 'AGENT_NAME=%s\n' "$name"
    printf 'AGENT_TYPE=%s\n' "$type"
    printf 'AGENT_CHANNELS=%s\n' "$channels"
    [[ -n "$workdir" ]] && printf 'AGENT_WORKDIR=%s\n' "$workdir"
    [[ -n "$profile" ]] && printf 'AGENT_AUTH_PROFILE=%s\n' "$profile"
    printf 'AGENT_ISOLATION=%s\n' "$isolation"
    [[ -n "$autonomy" && "$autonomy" != "standard" ]] && printf 'AGENT_AUTONOMY=%s\n' "$autonomy"
    [[ "$can_push" == "1" ]] && printf 'AGENT_CAN_PUSH=1\n'
    [[ "$can_deploy" == "1" ]] && printf 'AGENT_CAN_DEPLOY=1\n'
    [[ "$chrome" == "1" ]] && printf 'AGENT_CHROME=1\n'
    [[ "$chat_only" == "1" ]] && printf 'AGENT_CHAT_ONLY=1\n'
    [[ -n "$model_pin" ]] && valid_model "$model_pin" && printf 'AGENT_MODEL=%s\n' "$model_pin"
    [[ -n "$oc_port" ]] && openclaw_port_valid "$oc_port" && printf 'AGENT_OPENCLAW_PORT=%s\n' "$oc_port"
    # New telegram agents flow through our 5dive-plugins fork (bundled
    # hooks, richer slash commands). 5dive-agent-start reads this var to
    # build the runtime --channels arg, defaulting to claude-plugins-official
    # when unset — so existing agents created before this change keep
    # routing to the upstream plugin until manually migrated. Membership
    # check, not equality: "telegram,dashboard" must still get the var or
    # the telegram plugin resolves against the wrong marketplace and the
    # session boots with no telegram tool (DIVE-856).
    channel_in_list telegram "$channels" && printf 'AGENT_CHANNEL_MARKETPLACE=5dive-plugins\n'
  } > "$env_file"
  chown root:claude "$env_file"
  chmod 640 "$env_file"
  # DIVE-8294: a new OpenClaw seat gets a port no other seat holds, so two
  # OpenClaw agents on one box do not fight over 127.0.0.1:18789.
  if [[ "$type" == openclaw ]] && declare -F openclaw_port_ensure >/dev/null \
     && ! openclaw_port_valid "$oc_port"; then
    openclaw_port_ensure "$name" >/dev/null \
      || warn "no free OpenClaw gateway port for agent '$name'; it will try the default 18789"
  fi
}

# Point /var/lib/5dive/agents.d/<name>-auth.env at the profile's combined.env
# (systemd picks it up via EnvironmentFile=-/var/lib/5dive/agents.d/%i-auth.env).
# Empty <profile> removes the link — agent falls back to the shared
# /etc/5dive/connectors/*.env files, same as before profiles existed.
link_agent_profile() {
  local name="$1" profile="${2:-}"
  local link="${ENV_DIR}/${name}-auth.env" old=""
  [[ -L "$link" ]] && old=$(readlink "$link")
  rm -f "$link"
  # DIVE-5690: a login's readers are its bound seats, so the one this seat
  # leaves stops being readable to it now, not on the next heartbeat tick.
  [[ -z "$old" ]] || ! declare -F secret_file_secure >/dev/null || secret_file_secure "$old"
  # DIVE-5701: the same for the vendor logins inside the account it leaves, and
  # for the canonical codex account, which an unbound codex seat reads directly
  # (so binding or unbinding one changes who reads it).
  if declare -F profile_creds_secure >/dev/null; then
    [[ -z "$old" ]] || profile_creds_secure "$(basename "$(dirname "$old")")"
    profile_creds_secure codex
    default_creds_secure   # DIVE-5714: the no-account logins, same reason
  fi
  [[ -n "$profile" ]] || return 0
  local target="${AUTH_PROFILES_DIR}/${profile}/combined.env"
  [[ -f "$target" ]] \
    || fail "$E_NOT_FOUND" "auth profile '$profile' not configured — run: sudo 5dive agent auth set <type> --api-key=... --auth-profile=$profile"
  ln -s "$target" "$link"
  ! declare -F secret_file_secure >/dev/null || secret_file_secure "$target"
  # DIVE-1188: a NEW agent bound to an EXISTING profile (no re-login in between)
  # must still be able to seed codex/grok auth.json without sudo, so normalize
  # the profile's file creds to 0640 group=claude at bind time. Guarded because
  # this lib is also sourced in contexts without cmd_auth.sh.
  declare -F normalize_profile_seed_perms >/dev/null 2>&1 \
    && normalize_profile_seed_perms "$profile"
  return 0   # DIVE-2751: the guard above is the point — in a context WITHOUT
             # cmd_auth.sh the declare fails, and as the last statement that
             # false test became this function's rc at five bare call sites.
}

# Write a BYO (bring-your-own) API-key credential for hermes/openclaw into
# the canonical state dir that 5dive-agent-start.sh seeds from at launch.
# Called from cmd_create (--provider=<canonical> --api-key=<key>) and
# cmd_auth_set (same flags, on already-created agents). Runs as the
# `claude` user so the resulting files land owned by claude:claude — the
# agent's start hook re-copies them into agent-<name>'s home with mode 0600.
#
# <type> hermes uses `hermes auth add <provider> --type api-key --api-key`
# which writes ~/.hermes/auth.json with the right base_url auto-resolved
# from hermes' built-in provider catalog. <type> openclaw has no scriptable
# auth-add path (paste-token requires TTY) — write auth-profiles.json
# directly with the {type:"api_key", provider, key} shape. Both binaries
# read what we write at startup; cmd_auth_set restarts every agent bound
# to the profile so the seed loop in 5dive-agent-start.sh picks up the
# new files and bounces the hermes/openclaw gateway daemon.
apply_byo_provider() {
  local type="$1" canonical="$2" api_key="$3" profile="${4:-}" model="${5:-}" base_url="${6:-}"
  valid_api_key "$api_key" \
    || fail "$E_VALIDATION" "api key looks wrong (>=10 printable non-space chars)"

  # DIVE-2757: an operator-supplied --base-url is the ONE case where the vendor
  # catalog is not consulted — the endpoint came from argv, so there is no
  # catalog entry to look up and nothing for valid_byo_provider /
  # resolve_native_provider to resolve. It is claude-only: hermes and openclaw
  # keep their own URL tables (HERMES_PROVIDER_URL / OPENCLAW_PROVIDER_URL) and
  # speak different wire formats, so one flag cannot serve all three.
  if [[ -n "$base_url" ]]; then
    [[ "$type" == "claude" ]] \
      || fail "$E_VALIDATION" "--base-url is only supported for --type=claude (got: $type)"
    _apply_byo_claude "$canonical" "$api_key" "$profile" "$model" "$base_url"
    return 0
  fi

  valid_byo_provider "$canonical" \
    || fail "$E_VALIDATION" "unknown provider '$canonical' (known: ${!BYO_PROVIDER_LABEL[*]})"
  local native
  native=$(resolve_native_provider "$type" "$canonical")
  [[ -n "$native" ]] \
    || fail "$E_VALIDATION" "$type does not support provider '$canonical' (${BYO_PROVIDER_LABEL[$canonical]})"

  case "$type" in
    hermes)   _apply_byo_hermes "$native" "$canonical" "$api_key" "$profile" "$model" ;;
    openclaw) _apply_byo_openclaw "$native" "$canonical" "$api_key" "$profile" "$model" ;;
    claude)   _apply_byo_claude "$canonical" "$api_key" "$profile" "$model" ;;
    *) fail "$E_VALIDATION" "BYO provider not supported for type '$type' (only: hermes, openclaw, claude)" ;;
  esac
}

# Claude (Claude Code) BYO custom-provider path. Unlike hermes/openclaw — which
# write native auth.json/auth-profiles.json — the claude harness reads its
# credentials and endpoint from the environment, so we upsert the override env
# vars into the auth-profile's combined.env. systemd loads that as
# EnvironmentFile=%i-auth.env *after* the shared anthropic.env (last-wins), so
# these override any default-account OAuth token that template otherwise leaks
# in. profile_set_var takes the value on stdin (keeps secrets out of argv).
_apply_byo_claude() {
  local canonical="$1" api_key="$2" profile="${3:-}" override_model="${4:-}" url_override="${5:-}"
  [[ -n "$profile" ]] \
    || fail "$E_USAGE" "claude BYO provider requires --auth-profile (custom-provider creds are profile-scoped)"
  local base_url="${CLAUDE_PROVIDER_BASEURL[$canonical]:-}"
  # DIVE-2757: --base-url wins over the catalog. Two shapes reach here:
  #   * a KNOWN vendor redirected to a different host of the same vendor (a CN
  #     endpoint, a corporate gateway) — the catalog's per-tier model ids still
  #     apply, because the models did not change, only where they are served;
  #   * a CUSTOM endpoint with no catalog row at all (self-hosted open weights),
  #     where there are no model ids to inherit — see the --model gate below.
  if [[ -n "$url_override" ]]; then
    valid_base_url "$url_override" \
      || fail "$E_VALIDATION" "invalid --base-url '$url_override' (https:// required — http:// only for localhost/127.0.0.1/[::1]; no whitespace or quotes)"
    base_url="$url_override"
  fi
  [[ -n "$base_url" ]] \
    || fail "$E_VALIDATION" "claude does not support provider '$canonical' (${BYO_PROVIDER_LABEL[$canonical]:-unknown}: no Anthropic-compatible endpoint). Pass --base-url=<url> to point at one yourself."
  # DIVE-2809 GUARD BEGIN — do not let a catalog re-derivation silently revert
  # an operator's endpoint.
  #
  # Everything above this point resolves ANTHROPIC_BASE_URL from argv or the
  # catalog and then WRITES it. That is correct on a first apply and wrong on a
  # re-apply: `agent auth set claude --provider=<vendor> --auth-profile=<p>`
  # (a routine key rotation) reaches here with url_override EMPTY, so the
  # catalog's url wins and a profile created with --base-url loses its endpoint.
  #
  # The failure is not that the agent breaks — it is that it does not. The value
  # written is a real vendor URL, so nothing downstream looks wrong, and a
  # self-hosted agent quietly resumes sending its traffic AND ITS KEY to a vendor
  # the operator deliberately moved off. Silence is the whole defect.
  #
  # Preserving silently is not the fix either: an operator who genuinely wants
  # this profile back on a catalog vendor has to have a path that says so. So
  # REFUSE, and name both exits with the same flag — keep, or move, but state
  # which. The predicate is "the stored url is not in the catalog", not "the
  # stored url differs": a profile already on vendor A that is re-pointed at
  # vendor B was named on the command line by --provider and is not silent.
  if [[ -z "$url_override" ]]; then
    local stored_url
    stored_url=$(profile_env_value "$profile" ANTHROPIC_BASE_URL)
    if [[ -n "$stored_url" && -z "$(claude_baseurl_catalog_provider "$stored_url")" ]]; then
      fail "$E_VALIDATION" "auth profile '$profile' is pinned to custom endpoint ${stored_url}, which provider '$canonical' would replace with ${base_url} — pass --base-url=${stored_url} to keep it, or --base-url=${base_url} to move it"
    fi
  fi
  # DIVE-2809 GUARD END
  step "Configuring claude BYO provider '$canonical' → ${base_url} (profile=$profile)"
  printf '%s' "$base_url"  | profile_set_var "$profile" ANTHROPIC_BASE_URL
  printf '%s' "$api_key"   | profile_set_var "$profile" ANTHROPIC_AUTH_TOKEN
  # DIVE-1103: an operator-supplied --model overrides the primary (opus+sonnet)
  # tiers with any slug the provider serves (OpenRouter translates every family;
  # the Chinese providers serve their own). The background/fast HAIKU slot stays
  # on the catalogue's caching-capable default so background turns stay cheap.
  local opus_model="${CLAUDE_PROVIDER_OPUS_MODEL[$canonical]:-}"
  local sonnet_model="${CLAUDE_PROVIDER_SONNET_MODEL[$canonical]:-}"
  local haiku_model="${CLAUDE_PROVIDER_HAIKU_MODEL[$canonical]:-}"
  if [[ -n "$override_model" ]]; then opus_model="$override_model"; sonnet_model="$override_model"; fi
  # DIVE-2757: a custom endpoint has no catalog row, so there is no per-tier
  # default to inherit and --model has to supply all three. The HAIKU slot is
  # the one that would fail silently: it is never the tier the operator selects,
  # it is what the harness reaches for on background turns, and an empty value
  # here leaves the variable unset — so the agent works interactively and 404s
  # on its own background traffic. An unpinned haiku is not a smaller version of
  # a working agent; it is a broken one that looks fine for the first minute.
  [[ -n "$haiku_model" ]] || haiku_model="$override_model"
  [[ -n "$opus_model" && -n "$sonnet_model" && -n "$haiku_model" ]] \
    || fail "$E_USAGE" "--base-url with a custom provider requires --model=<slug> (no catalog entry for '$canonical', so there are no per-tier model ids to fall back to)"
  printf '%s' "$opus_model"   | profile_set_var "$profile" ANTHROPIC_DEFAULT_OPUS_MODEL
  printf '%s' "$sonnet_model" | profile_set_var "$profile" ANTHROPIC_DEFAULT_SONNET_MODEL
  printf '%s' "$haiku_model"  | profile_set_var "$profile" ANTHROPIC_DEFAULT_HAIKU_MODEL
  # Custom endpoints (esp. z.ai during peak hours) can be slow; raise the
  # client-side request timeout so long tool turns don't get cut off.
  printf '%s' "3000000" | profile_set_var "$profile" API_TIMEOUT_MS
  # DIVE-7573 (D4): a custom endpoint on a LOCAL model (self-hosted, Ollama, the
  # office model) gets tool search OFF. Claude Code hides the chat's reply tool
  # behind it and a small model never searches, so it never replies.
  # DIVE-7624: and no usage stats or error reports to Anthropic, local-only or
  # not (LOCAL_MODEL_QUIET_ENV). Each var is written only when the profile has no
  # value for it, so an operator's own setting survives.
  # DIVE-8799: keyed on a LOCAL host (claude_baseurl_is_local), not on "no catalog
  # row". DISABLE_TELEMETRY also turns off Claude Code's feature flags, channels
  # among them, so a cloud vendor the catalog lacks (Qwen Beijing) lost Telegram
  # and dashboard chat. A public custom host now gets what a catalog vendor gets:
  # none of them. A profile written before this fix still holds them, so a
  # re-apply on a public custom host removes each one that still has exactly the
  # value we wrote; any other value is the operator's and stays.
  if [[ -z "$(claude_baseurl_catalog_provider "$base_url")" ]]; then
    local _tse _is_local=0
    claude_baseurl_is_local "$base_url" && _is_local=1
    for _tse in "${LOCAL_MODEL_SEAT_ENV[@]:-ENABLE_TOOL_SEARCH=false}" \
                ${LOCAL_MODEL_QUIET_ENV[@]+"${LOCAL_MODEL_QUIET_ENV[@]}"}; do
      if (( _is_local )); then
        [[ -z "$(profile_env_value "$profile" "${_tse%%=*}")" ]] || continue
        printf '%s' "${_tse#*=}" | profile_set_var "$profile" "${_tse%%=*}"
      elif [[ "$(profile_env_value "$profile" "${_tse%%=*}")" == "${_tse#*=}" ]]; then
        profile_unset_var "$profile" "${_tse%%=*}"
      fi
    done
  fi
  # DIVE-5255: OpenRouter pre-authorises every turn's max_tokens against what is
  # LEFT on the key. Claude Code asks for 128000 on an opus-named model, so a key
  # with about $1 left (the my.5dive demo key, a partner allowance near its end)
  # 402s on the very first "hi" with almost nothing spent. 16000 was measured
  # live to answer. Written only when the profile has no value yet, so an
  # operator's own cap survives a key rotation.
  if [[ "$canonical" == "openrouter" && -z "$(profile_env_value "$profile" CLAUDE_CODE_MAX_OUTPUT_TOKENS)" ]]; then
    printf '%s' "$CLAUDE_OPENROUTER_MAX_OUTPUT_TOKENS" | profile_set_var "$profile" CLAUDE_CODE_MAX_OUTPUT_TOKENS
  fi
  # Neutralize any shared-account creds the template's unconditional
  # anthropic.env EnvironmentFile= would inject ahead of our override —
  # combined.env loads last so empty values win, forcing the harness onto
  # ANTHROPIC_AUTH_TOKEN + ANTHROPIC_BASE_URL instead of OAuth-to-Anthropic.
  printf '%s' "" | profile_set_var "$profile" CLAUDE_CODE_OAUTH_TOKEN
  printf '%s' "" | profile_set_var "$profile" ANTHROPIC_API_KEY
}

# claude_create_start_model <--model> <--provider> <--base-url> — the model a new
# claude agent's settings.json starts on. Empty means "no pin", and the preseed
# then falls back to the Anthropic opus id.
#
# DIVE-5127: that fallback is wrong for OpenRouter. With no --model, the preseed
# pins claude-opus-5-5, and OpenRouter serves that id as anthropic/claude-opus-5.5.
# The CLAUDE_PROVIDER_*_MODEL tiers never get a say, because the profile's
# ANTHROPIC_DEFAULT_* variables translate tier ALIASES only. So an OpenRouter agent
# created with no --model ran on Opus. Start it on the catalog's opus-tier default
# instead. An explicit --model always wins. Scope is the openrouter catalog row only:
# a --base-url endpoint has no row, and the direct vendors (deepseek, moonshot,
# qwen, zai) resolve the Anthropic id on their own side. Moving them is a separate
# decision.
#
# DIVE-5359: the same hole, reached through an EXISTING account instead of
# --provider. `agent create|import --auth-profile=demo-ai` with no model (a
# custom agent's pack carries none) skipped the branch above, the preseed pinned
# claude-opus-5-5, and a my.5dive box's $1 demo key paid about $0.07 per turn
# for real Opus. So with no --model and no --provider, a profile that maps the
# tiers (its own base URL plus ANTHROPIC_DEFAULT_OPUS_MODEL) starts the agent on
# its opus-tier id. An Anthropic profile has no map, so the default is unchanged.
claude_create_start_model() {
  local model="${1:-}" provider="${2:-}" base_url="${3:-}" profile="${4:-}"
  if [[ -z "$model" && "$provider" == "openrouter" && -z "$base_url" ]]; then
    model="${CLAUDE_PROVIDER_OPUS_MODEL[openrouter]:-}"
  fi
  if [[ -z "$model" && -z "$provider" && -n "$profile" ]]; then
    model=$(profile_alias_model "$profile" opus)
  fi
  printf '%s' "$model"
}

_apply_byo_hermes() {
  # override_model (DIVE-1318): an operator-supplied --model wins over the
  # per-provider catalog default (HERMES_PROVIDER_MODEL) — e.g. dashboard
  # openrouter creates pass a concrete slug instead of "openrouter/auto".
  local native="$1" canonical="$2" api_key="$3" profile="${4:-}" override_model="${5:-}"
  local bin="${TYPE_BIN[hermes]}"
  [[ -x "$bin" ]] || fail "$E_NOT_INSTALLED" "hermes not installed at $bin"

  # HERMES_HOME is the dir that contains auth.json/config.yaml directly —
  # `profile_type_dir` already returns that for profiled installs, matching
  # the path 5dive-agent-start.sh syncs from. Appending /.hermes here put
  # the credential one dir too deep and the per-agent seed silently no-op'd
  # (left every BYO-key hermes agent stuck on whatever auth was there at
  # create time). Default profile keeps writing to the shared dir.
  local hermes_home="/home/claude/.hermes"
  if [[ -n "$profile" ]]; then
    hermes_home="$(profile_type_dir "$profile" hermes)"
  fi

  # Kimi/Moonshot env-var path: hermes' Kimi provider reads KIMI_API_KEY from
  # ~/.hermes/.env at gateway startup; there is no `hermes auth add moonshot`
  # to populate auth.json. Write the env var into the shared dir (cmd_create
  # mirrors it into the agent-user's .env via seed_hermes_byo_env before the
  # gateway starts) and stamp a minimal auth.json so the cmd_create auth gate
  # (auth_creds_present → `-s ${TYPE_AUTH[hermes]}`) doesn't reject the agent
  # for "no credentials." `{}` is hermes' own pre-login shape.
  if [[ "$canonical" == "moonshot" ]]; then
    step "Writing hermes BYO credential for '$canonical' (KIMI_API_KEY → ${hermes_home}/.env)"
    install -d -m 2751 -o claude -g claude "$hermes_home"  # agents read, claude writes (DIVE-12078)
    # DIVE-5805: the values ride STDIN ahead of the script, never argv —
    # sudo logs argv (COMMAND=) into the system journal.
    if ! { printf 'export HERMES_HOME=%q KEY=%q\n' "$hermes_home" "$api_key"; cat <<'KIMI_ENV'; } | sudo -u claude -H bash -s >&2
set -euo pipefail
ENV_FILE="$HERMES_HOME/.env"
touch "$ENV_FILE"
chmod 600 "$ENV_FILE"
TMP=$(mktemp --tmpdir="$HERMES_HOME" .env.XXXXXX)
chmod 600 "$TMP"
grep -v '^KIMI_API_KEY=' "$ENV_FILE" > "$TMP" || true
printf 'KIMI_API_KEY=%s\n' "$KEY" >> "$TMP"
mv "$TMP" "$ENV_FILE"
AUTH_FILE="$HERMES_HOME/auth.json"
if [[ ! -s "$AUTH_FILE" ]]; then
  printf '{}\n' > "$AUTH_FILE"
  chmod 600 "$AUTH_FILE"
fi
KIMI_ENV
    then
      fail "$E_GENERIC" "hermes BYO env write failed for moonshot"
    fi
    # Point hermes at the Kimi provider so first launch doesn't hit the
    # "Hermes isn't configured yet" prompt. Non-fatal: if hermes' CLI rejects
    # the value, the agent can still run (KIMI_API_KEY is in .env) and the
    # user can pick the model via `5dive agent <name> tui`. `kimi` is an
    # alias on the upstream kimi-coding provider — see
    # plugins/model-providers/kimi-coding/__init__.py.
    sudo -u claude -H env HERMES_HOME="$hermes_home" \
      "$bin" config set model.provider "$native" >&2 \
      || warn "hermes config set model.provider=$native failed (user can pick the model in TUI)"
    local model="${override_model:-${HERMES_PROVIDER_MODEL[$canonical]:-}}"
    if [[ -n "$model" ]]; then
      sudo -u claude -H env HERMES_HOME="$hermes_home" \
        "$bin" config set model.default "$model" >&2 \
        || warn "hermes config set model.default=$model failed"
    fi
    return 0
  fi

  step "Writing hermes BYO credential for '$canonical' (native id: $native)"
  # Pass the key on STDIN only, never on argv. `hermes auth add` reads the key
  # from its secure prompt (getpass), which falls back to reading stdin when
  # there's no tty — verified against hermes v0.19.0: the piped key lands in
  # auth.json with no --api-key argv. Passing --api-key "$api_key" here would
  # expose the BYO secret in /proc/<pid>/cmdline + ps for the life of the call
  # (DIVE-1818).
  # DIVE-7330: "no tty" has to be made, not assumed. Run from `5dive init` on a
  # real terminal, getpass opened /dev/tty, ignored the pipe and asked the
  # person for the key a second time ("Paste your API key:"), which looked like
  # a hang. setsid (inside sudo: use_pty gives the command a pty of its own)
  # drops the controlling terminal, so getpass falls back to stdin; its
  # fallback chatter (and the prompt) is shown only on a failure.
  local _auth_out
  if ! _auth_out=$(printf '%s' "$api_key" | sudo -u claude -H setsid -w env HERMES_HOME="$hermes_home" \
      "$bin" auth add "$native" --type api-key --label "${canonical}-byo" 2>&1); then
    printf '%s\n' "$_auth_out" >&2
    fail "$E_GENERIC" "hermes auth add $native failed"
  fi
  sudo -u claude -H env HERMES_HOME="$hermes_home" \
    "$bin" config set model.provider "$native" >&2 \
    || warn "hermes config set model.provider=$native failed (rerun: sudo -u claude -H $bin config set model.provider $native)"
  # hermes auto-resolves model.base_url from its provider catalog when
  # model.base_url is unset, and we unset any stale value so a prior openai-codex
  # oauth base_url can't pin the agent to chatgpt.com. But for a provider whose
  # catalog entry resolves the WRONG endpoint, the unset lets hermes hit a URL
  # the key won't auth against. z.ai is exactly this: its coding models are served
  # in anthropic wire format at api.z.ai/api/anthropic (what pi + the claude
  # anthropic-skin use), but hermes' catalog resolves a different zai URL, so
  # hermes+zai failed "Provider authentication failed" even with a correct key
  # (DIVE-1819). When we have a verified override for this provider, pin it
  # explicitly; otherwise fall back to the stale-value-clearing unset.
  local hermes_base_url="${HERMES_PROVIDER_URL[$canonical]:-}"
  if [[ -n "$hermes_base_url" ]]; then
    sudo -u claude -H env HERMES_HOME="$hermes_home" \
      "$bin" config set model.base_url "$hermes_base_url" >&2 2>/dev/null \
      || warn "hermes config set model.base_url=$hermes_base_url failed"
  else
    sudo -u claude -H env HERMES_HOME="$hermes_home" \
      "$bin" config set model.base_url "" >&2 2>/dev/null || true
  fi
  # z.ai key-TYPE hint (DIVE-1819): the anthropic endpoint we pin above is z.ai's
  # officially-supported *coding* route, which authorizes a GLM Coding-Plan key.
  # A standard prepaid/API-only z.ai key may 401 "Provider authentication failed"
  # there. Surface it so an auth failure reads as key-type, not a broken config.
  if [[ "$canonical" == "zai" ]]; then
    step "z.ai note: GLM coding models need your GLM Coding-Plan key; a prepaid API key may fail auth here"
  fi
  local model="${override_model:-${HERMES_PROVIDER_MODEL[$canonical]:-}}"
  if [[ -n "$model" ]]; then
    sudo -u claude -H env HERMES_HOME="$hermes_home" \
      "$bin" config set model.default "$model" >&2 \
      || warn "hermes config set model.default=$model failed"
  fi
}

# DIVE-3113: normalise an openclaw model id against the provider that was
# selected on the command line. Pure (no root, no runtime) so it is unit-gradable
# — everything else on this path shells out to sudo + a real binary.
#
# An openclaw model id is `<openclaw-provider-id>/<model>`, and THE FIRST SEGMENT
# SELECTS THE PROVIDER — and therefore which auth profile is consulted. So a
# prefix that disagrees with --provider is not a cosmetic naming slip: the request
# goes to a vendor we never wrote a credential for and comes back HTTP 401 on a
# perfectly good key, with the error naming auth and hiding provider selection.
# That is DIVE-3112.
#
# Graded against the runtime's own catalog (openclaw 2026.7.1-2,
# `openclaw models list --provider <p> --plain`):
#
#     openai/gpt-5.4 · anthropic/claude-sonnet-5 · deepseek/deepseek-chat
#     openrouter/auto · openrouter/moonshotai/kimi-k2.6
#
# Note the last one: OPENROUTER NESTS THE VENDOR ONE LEVEL DOWN. That single fact
# decides the whole function, because it means a two-segment id is ambiguous —
# `openai/gpt-5.6-luna` is a valid openclaw id (provider openai) AND a valid
# OpenRouter catalog slug (vendor openai). Only --provider disambiguates it.
#
# Three shapes reach us and each has exactly one right answer:
#   1. no slash (`gpt-5.6`)          -> prefix with the selected provider.
#   2. first segment == the provider -> already correct, pass through untouched.
#   3. a FOREIGN first segment       -> under openrouter it is an OpenRouter
#      catalog slug whose openclaw id is that slug nested under `openrouter/`
#      (the DIVE-3112 payload), so re-prefix. Under any other provider the two
#      names genuinely disagree and there is nothing to infer, so REFUSE — a
#      guess here writes a config that authenticates against the wrong vendor,
#      which is the exact failure this function exists to stop.
#
# Echoes the normalised id. rc 1 == case 3 under a non-openrouter provider; the
# caller owns the error text (it has --provider/--model spellings to quote back).
openclaw_normalize_model() {
  local native="$1" model="$2"
  [[ -n "$model" ]] || return 0
  # No provider segment at all: the operator named a model, we supply the
  # provider they already selected.
  [[ "$model" == */* ]] || { printf '%s/%s' "$native" "$model"; return 0; }
  local first="${model%%/*}"
  [[ "$first" == "$native" ]] && { printf '%s' "$model"; return 0; }
  # openrouter is the one provider whose ids carry a second, vendor-scoped
  # segment, so a foreign-looking prefix here is a catalog slug, not a provider.
  [[ "$native" == "openrouter" ]] && { printf 'openrouter/%s' "$model"; return 0; }
  return 1
}

_apply_byo_openclaw() {
  # override_model (DIVE-1318): --model wins over OPENCLAW_PROVIDER_MODEL default.
  local native="$1" canonical="$2" api_key="$3" profile="${4:-}" override_model="${5:-}"
  local base="/home/claude"

  # ── DIVE-3113 PRECONDITIONS ────────────────────────────────────────────────
  # EVERYTHING THAT CAN ABORT RUNS BEFORE THE KEY WRITE. This block used to sit
  # below, between the credential write and the config writes, and the ordering
  # was the bug: `agent create` wrote auth-profiles.json, then hit the runtime
  # guard and aborted, leaving a profile that HOLDS A KEY AND NO MODEL PIN. That
  # state does not read as broken — `agent list` prints AUTH ok (the sentinel is
  # the file, and the file is there) and `agent info` prints `model: —` without
  # calling it a fault. Worse, the documented retry
  # (`agent create <name> --auth-profile=<existing>`) does not re-run this
  # function at all, so the pin never lands and openclaw silently falls back to
  # its BUILT-IN default — a different provider, hence no credential, hence 401.
  # Measured on 65.109.170.211: key on disk 19:10:55, runtime 19:12. See
  # community/wiki/an-unconfigured-model-authenticates-against-the-wrong-provider.md.
  #
  # So: resolve the model id and the runtime FIRST. A refusal now costs the
  # operator a re-run with nothing written; a refusal after the credential write
  # costs them a profile that lies about being healthy.
  local openclaw_base_url="${OPENCLAW_PROVIDER_URL[$canonical]:-}"
  local model="${override_model:-${OPENCLAW_PROVIDER_MODEL[$canonical]:-}}"
  # DIVE-3130: KEY WRITTEN + NO MODEL PIN IS A REFUSAL FOR EVERY PROVIDER, not
  # only for the ones the check below can reach. The DIVE-3113 block above fails
  # closed on a model id that names the WRONG provider — but it is guarded by
  # `[[ -n "$model" ]]`, so a canonical id with NO OPENCLAW_PROVIDER_MODEL row and
  # no --model resolves to the empty string and walks straight through it. That
  # produces the exact state DIVE-3113 exists to prevent: openclaw falls back to
  # its BUILT-IN default (openai/gpt-5.5), whose first path segment picks the
  # provider AND the credential, so the seat authenticates as openai with no
  # openai key and every message dies on "auth or provider access failed for
  # openai" — while `agent list` still prints AUTH ok, because the sentinel is
  # the credential file and the credential file is there.
  # Measured 2026-08-10 on this host (openclaw 2026.7.1-2) via --provider=zai;
  # the same hole is open for qwen and huggingface, which also have an
  # OPENCLAW_PROVIDER_ID row and no model row. minimax was in that set until
  # DIVE-3184 graded an id for it (3 in its per-provider list) and added the row
  # — which is the intended exit from this refusal: supply the thing it asks for.
  # The remedy is deliberately NOT "add a model row": an id must be graded
  # against `openclaw models list --provider <native> --plain` first (see the
  # OPENCLAW_PROVIDER_MODEL header), and for zai that list is empty on this
  # version — so the honest outcome is an explicit --model from the operator,
  # not a pin we guessed.
  [[ -n "$model" ]] \
    || fail "$E_VALIDATION" "openclaw has no default model for provider '$canonical' (native id: $native), and no --model was given. Writing the key with no model pin would create a seat that reports AUTH ok and returns 401 on every message: openclaw would fall back to its built-in default, whose provider prefix selects a credential you have not supplied. Pass --model=<id> that openclaw routes to '$native' — grade it with: openclaw models list --provider $native --plain"
  if [[ -n "$model" ]]; then
    local normalized
    if ! normalized=$(openclaw_normalize_model "$native" "$model"); then
      fail "$E_VALIDATION" "openclaw model '$model' selects provider '${model%%/*}', but --provider=$canonical selects '$native' — in openclaw the first path segment picks the provider AND the credential, so this would authenticate against '${model%%/*}' with no key and return HTTP 401. Pass --model=${native}/${model#*/} (or drop the prefix: --model=${model#*/})."
    fi
    if [[ "$normalized" != "$model" ]]; then
      step "openclaw model id normalised for provider '$native': $model → $normalized"
    fi
    model="$normalized"
  fi

  local openclaw_bin="${TYPE_BIN[openclaw]}"
  local openclaw_node="/home/claude/.local/bin/node"
  # DIVE-3489: UNCONDITIONAL now. This block used to be gated on
  # `[[ -n "$openclaw_base_url" || -n "$model" ]]` because the runtime was only
  # needed for the openclaw.json writes — the credential itself was a jq
  # heredoc that needed no openclaw at all. It is not any more: the key write
  # below goes through openclaw's own CLI, so the runtime is a precondition of
  # EVERY openclaw BYO apply, not just the ones that also pin a model.
  #
  # The npm launcher uses `#!/usr/bin/env node`. Do not rely on sudo/systemd's
  # PATH to resolve that shebang during fresh create: invoke the stable Node
  # link installed alongside OpenClaw explicitly. Keep ~/.local/bin on PATH
  # for any subprocess OpenClaw starts while writing the config.
  #
  # Install-on-demand rather than an immediate refusal, because the two
  # preconditions are NOT the same check: `agent create`'s install gate tests
  # ${TYPE_BIN[openclaw]}, while the write below also needs the node link the
  # same recipe creates. A box where those two disagree (a dangling node link
  # after an nvm prune, or `agent auth set` on an openclaw-less box — that path
  # has no install gate at all) passes the gate and fails here.
  if [[ ! -x "$openclaw_node" || ! -x "$openclaw_bin" ]] \
     && declare -F cmd_install >/dev/null 2>&1; then
    step "openclaw runtime incomplete — installing before writing any credential"
    local _prev_json="${JSON_MODE:-0}"
    JSON_MODE=0
    cmd_install openclaw >&2 || true
    JSON_MODE="$_prev_json"
  fi
  [[ -x "$openclaw_node" ]] \
    || fail "$E_NOT_INSTALLED" "node runtime missing for openclaw (run: 5dive agent install openclaw --upgrade)"
  [[ -e "$openclaw_bin" ]] \
    || fail "$E_NOT_INSTALLED" "openclaw missing (run: 5dive agent install openclaw --upgrade)"
  # ── end DIVE-3113 preconditions; writes start here ─────────────────────────

  if [[ -n "$profile" ]]; then
    base="$(profile_type_dir "$profile" openclaw)"
    install -d -m 2750 -o claude -g claude "$base"
  fi
  local oc_dir="${base}/.openclaw/agents/main/agent"
  install -d -m 0750 -o claude -g claude \
    "${base}/.openclaw" \
    "${base}/.openclaw/agents" \
    "${base}/.openclaw/agents/main" \
    "$oc_dir"

  # ── DIVE-3489: write through openclaw's own CLI, never the store ───────────
  # This used to hand-write `{version:1, profiles:{…}}` into auth-profiles.json.
  # openclaw moved its per-agent auth into a sqlite store and does not read that
  # file at all — not even as a migration source. Measured on 2026-08-16 against
  # openclaw 2026.7.1-2, in a throwaway HOME, both directions:
  #
  #   * NEGATIVE: a byte-valid auth-profiles.json with the correct provider id
  #     and profile id present on disk ->
  #       Auth state store: ~/.openclaw/agents/main/agent/openclaw-agent.sqlite
  #       Profiles: (none)
  #   * POSITIVE: the command below, same HOME ->
  #       Auth profile: openrouter:manual (openrouter/api_key)
  #     and openclaw-agent.sqlite appears (110592 bytes, +-wal/-shm).
  #
  # So every openclaw BYO create since that migration shipped a credential the
  # runtime never consulted: the seat reported AUTH ok (our sentinel was the
  # file we had just written) and failed at first use with ProviderAuthError.
  #
  # Do NOT "fix" this by teaching us to write sqlite. The store format is
  # openclaw's, it has now moved once, and cmd_auth.sh:488 already records that
  # an openclaw upgrade invalidates assumptions graded against the old shape.
  # Hand-writing a second private format buys the same debt again.
  #
  # The CLI also does a half a file write cannot: it REGISTERS the profile in
  # openclaw.json under `auth.profiles.<id> = {provider, mode}`. The key stays
  # in the sqlite; the registration is what makes it selectable.
  #
  # Flag placement is load-bearing: `--agent` belongs to the `models auth`
  # PARENT, not to `paste-api-key` (on the subcommand it errors with
  # `OpenClaw does not recognize option "--agent"`). `--profile-id` defaults to
  # `<provider>:manual`, which is the exact id the old jq write constructed, so
  # this is behaviour-preserving for anything reading the profile id.
  #
  # Key travels on STDIN, never in argv — argv is world-readable in /proc.
  local profile_id="${native}:manual"
  step "Writing openclaw BYO credential for '$canonical' via openclaw models auth (native id: $native, profile: $profile_id)"
  printf '%s\n' "$api_key" \
    | sudo -u claude -H env \
        HOME="$base" \
        PATH="/home/claude/.local/bin:/usr/bin:/bin" \
        "$openclaw_node" "$openclaw_bin" \
        models auth --agent main paste-api-key \
        --provider "$native" --profile-id "$profile_id" >&2 \
    || fail "$E_GENERIC" "openclaw models auth paste-api-key failed for provider '$native' (HOME=$base). No credential was written; re-run once the openclaw runtime is healthy."

  # Grade our own write rather than trusting the exit code: openclaw is the only
  # thing that can say whether the store took, and asking it costs one process.
  # This is the check whose absence let the old path report success for months.
  local _oc_seen
  _oc_seen=$(sudo -u claude -H env \
      HOME="$base" \
      PATH="/home/claude/.local/bin:/usr/bin:/bin" \
      "$openclaw_node" "$openclaw_bin" \
      models auth --agent main list 2>/dev/null) || _oc_seen=""
  grep -qF "$profile_id" <<<"$_oc_seen" \
    || fail "$E_GENERIC" "openclaw accepted the key write but does not list profile '$profile_id' back (HOME=$base). Do not treat this seat as authenticated — it is the DIVE-3489 shape: a credential in a store the runtime does not read."

  local auth_store="${oc_dir}/openclaw-agent.sqlite"

  # Any openclaw.json write (provider base_url pin and/or default model) goes
  # through the same stable-node invocation — resolved in the precondition block
  # above, so by here the runtime is known present and the model id known to
  # match the provider whose key we just wrote.
  if [[ -n "$openclaw_base_url" || -n "$model" ]]; then
    # DIVE-1826: pin the provider endpoint when we have a verified override.
    # openclaw's zai provider otherwise defaults to the GENERAL /paas/v4 surface
    # (its zai-api-key auto-detect probes general endpoints before the Coding Plan
    # ones, and a bare BYO auth profile never runs that probe), so a GLM
    # Coding-Plan key 401s there. models.providers.<id>.baseUrl (a mode:merge
    # overlay on openclaw's built-in catalog) points the provider at the correct
    # endpoint. NOTE: for z.ai this is the openai-compat *coding* URL, NOT the
    # api.z.ai/api/anthropic endpoint hermes/pi pin — openclaw talks
    # openai-completions to z.ai (see OPENCLAW_PROVIDER_URL).
    if [[ -n "$openclaw_base_url" ]]; then
      sudo -u claude -H env \
        HOME="$base" \
        PATH="/home/claude/.local/bin:/usr/bin:/bin" \
        "$openclaw_node" "$openclaw_bin" \
        config set "models.providers.${native}.baseUrl" "$openclaw_base_url" >&2 \
        || warn "openclaw config set models.providers.${native}.baseUrl=$openclaw_base_url failed"
    fi

    # DIVE-11709: openclaw refuses the model pin below for a model it does not know,
    # and 2026.11.x knows no Moonshot model until this entry names it.
    if [[ "$native" == "moonshot" ]]; then
      local _oc_kimi
      _oc_kimi=$(sudo -u claude cat "${base}/.openclaw/openclaw.json" 2>/dev/null | openclaw_kimi_provider /dev/stdin) || _oc_kimi=""
      jq -cn --argjson p "${_oc_kimi:-null}" '{models: {providers: {moonshot: $p}}}' \
        | sudo -u claude -H env \
            HOME="$base" \
            PATH="/home/claude/.local/bin:/usr/bin:/bin" \
            "$openclaw_node" "$openclaw_bin" \
            config patch --stdin >&2 \
        || warn "openclaw config patch models.providers.moonshot failed"
    fi

    # Default model lands in openclaw.json's agents.defaults.model.primary;
    # 5dive-agent-start.sh syncs it from the shared/profile copy into the
    # per-agent openclaw.json on every launch.
    #
    # DIVE-3113: this is a `fail`, not a `warn`, and the asymmetry with the
    # baseUrl write above is deliberate. A missing baseUrl override falls back to
    # openclaw's own endpoint for the SAME provider — degraded, still that
    # vendor, still our key. A missing MODEL falls back to openclaw's built-in
    # default, which carries a DIFFERENT provider prefix and therefore consults a
    # credential that does not exist. So the two failure modes are not the same
    # size: one is a worse endpoint, the other is a profile that reports AUTH ok
    # and cannot authenticate. The credential is already on disk by this point
    # and cannot be un-written, so the only honest exit is to say so loudly and
    # name the repair rather than let create return success over it.
    if [[ -n "$model" ]]; then
      sudo -u claude -H env \
        HOME="$base" \
        PATH="/home/claude/.local/bin:/usr/bin:/bin" \
        "$openclaw_node" "$openclaw_bin" \
        config set agents.defaults.model.primary "$model" >&2 \
        || fail "$E_GENERIC" "openclaw model pin failed (agents.defaults.model.primary=$model). The key IS written to ${auth_store}, so this profile now holds a credential with no model — openclaw would fall back to its built-in default, whose provider is not '$native', and 401. Repair with: sudo -u claude -H env HOME=$base PATH=/home/claude/.local/bin:/usr/bin:/bin $openclaw_node $openclaw_bin config set agents.defaults.model.primary $model"
    fi
  fi

  # z.ai key-TYPE hint (DIVE-1826, the openclaw sibling of the DIVE-1819 hermes
  # note): the coding endpoint we pin above authorizes a GLM Coding-Plan key. A
  # standard prepaid / API-only z.ai key may 401 there, so surface it — an auth
  # failure then reads as key-type, not a broken config.
  if [[ "$canonical" == "zai" ]]; then
    step "z.ai note: GLM coding models need your GLM Coding-Plan key; a prepaid API key may fail auth here"
  fi
}

# ── DIVE-7101: openclaw's key in its app-wide state db ─────────────────────
# OPENCLAW_STATE_AUTH_PY (header.sh) is the reader/writer of that db's auth rows.

# openclaw_carry_state_auth <src_db> <dst_state_dir> <seat_user> — copy the key
# rows of one openclaw state db into a seat's. Reads the source through a
# private snapshot (the db and its -wal), so the source is never opened in place:
# a root-opened WAL db can leave a root-owned -shm that locks claude out of its
# own store. rc 0 carried, 3 the source holds no key, other = failure.
openclaw_carry_state_auth() {
  local src="$1" dst_dir="$2" user="$3" tmp rows rc=0
  local dst="${dst_dir}/openclaw.sqlite"
  tmp=$(mktemp -d) || return 1
  cat "$src" > "${tmp}/openclaw.sqlite" 2>/dev/null || { rm -rf "$tmp"; return 1; }
  if [[ -e "${src}-wal" ]]; then cat "${src}-wal" > "${tmp}/openclaw.sqlite-wal" 2>/dev/null || true; fi
  rows=$(python3 -I -c "$OPENCLAW_STATE_AUTH_PY" extract "${tmp}/openclaw.sqlite") || rc=$?
  if (( rc )); then rm -rf "$tmp"; return "$rc"; fi
  install -d -m 700 -o "$user" -g "$user" "$dst_dir" 2>/dev/null || mkdir -p "$dst_dir" 2>/dev/null || { rm -rf "$tmp"; return 1; }
  if [[ -s "$dst" ]]; then
    # As the seat, so a -wal/-shm the write creates belongs to the seat.
    local -a as_seat=()
    (( EUID == 0 )) && as_seat=(sudo -u "$user")
    printf '%s' "$rows" | "${as_seat[@]}" python3 -I -c "$OPENCLAW_STATE_AUTH_PY" apply "$dst" || rc=$?
  else
    # No state db yet (a seat openclaw has never run in): the snapshot, whole.
    python3 -I -c 'import sqlite3,sys; s=sqlite3.connect(sys.argv[1]); d=sqlite3.connect(sys.argv[2]); s.backup(d); d.close()' \
      "${tmp}/openclaw.sqlite" "${tmp}/seat.sqlite" || rc=$?
    if (( ! rc )); then
      chown "$user":"$user" "${tmp}/seat.sqlite" 2>/dev/null || true
      chmod 0600 "${tmp}/seat.sqlite"
      mv "${tmp}/seat.sqlite" "$dst" || rc=1
    fi
  fi
  rm -rf "$tmp"
  return "$rc"
}

# ── DIVE-3442: push openclaw state INTO the seat, as root ───────────────────
# Everything _apply_byo_openclaw writes lands under /home/claude/.openclaw (or
# the profile dir) owned by claude. The seat was supposed to pick it up at every
# launch: 5dive-agent-start has a seed block that copies auth-profiles.json and
# agents.defaults.model into $HOME/.openclaw. On the BYO path it never fires.
#
# Measured on a live throwaway seat (openclaw + openrouter, --isolation=standard):
# the seat's auth-profiles.json DID NOT EXIST and its openclaw.json carried
# primary=null, while /home/claude's copy was correct on every field. Both arms of
# the seed's guard fail:
#   * the plain read — /home/claude/.openclaw is 0700 claude:claude, so a seat in
#     group claude cannot even TRAVERSE it (and the credential itself is 0600);
#   * the `sudo -n` fallback — a standard-isolation seat has no NOPASSWD sudo.
# The seed's own DIVE-1900 comment says creds are "normalized 0640 g=claude under
# group-traversable dirs". That is true of the PROFILE path only
# (normalize_profile_seed_perms relaxes it at bind time) and of hermes' shared dir
# (cmd_create chmods it 0775 + 0640 before enabling the unit). openclaw's DEFAULT
# no-profile dir is normalized by nobody, so the fast path can never fire for a
# BYO seat. Symptom: telegram works (the channel/gateway config is written
# straight into the seat at create time and needs no credential) and every message
# to the provider dies at auth.
#
# The tempting fix is to chmod the shared tree group-readable. REJECTED: that
# makes the operator's real provider key readable by every seat in group claude,
# which is the open question in DIVE-3305, and a bug fix must not pre-empt it.
#
# So push instead of pull. `agent create` and `agent auth set` both already run
# as root, which is the one context that can read claude's private dir AND write
# a 0600 file owned by the seat. Nothing here depends on the seat being able to
# read anything of claude's, so it is correct at every isolation level.
#
# Copies (never moves) two things:
#   1. the AUTH STORE openclaw-agent.sqlite (with its -wal/-shm siblings) ->
#      $HOME/.openclaw/agents/main/agent/, 0600, seat-owned.
#      DIVE-3489: this was auth-profiles.json. openclaw moved per-agent auth into
#      a sqlite store and does not read the JSON at all, so copying it pushed an
#      inert file into the seat and the seat still booted UNAUTHENTICATED — the
#      same defect as the write side, one hop later. Legacy auth-profiles.json is
#      still carried when present so a profile written by an older CLI is not
#      silently dropped; it is additive, and it is not what authenticates.
#   2. agents.defaults.model, models.providers AND auth.profiles, deep-merged
#      into the seat's own openclaw.json. models.providers is in the set on
#      purpose: the boot seed syncs only agents.defaults, so a provider baseUrl
#      override (zai — see OPENCLAW_PROVIDER_URL) written by _apply_byo_openclaw
#      reached the shared config and never the seat. auth.profiles joins it for
#      DIVE-3489: `models auth paste-api-key` writes the key to the sqlite and
#      the REGISTRATION (`{provider, mode}`, no key) to openclaw.json. Both
#      halves have to land or the store holds a credential nothing selects.
# Merge, not overwrite: the seat's openclaw.json already holds its channels,
# gateway mode and gateway token by the time we run.
#
# WAL safety on the sqlite copy: every writer we have is openclaw's own one-shot
# CLI, which has exited by the time either caller reaches here, so there is no
# live writer to tear a page. The -wal/-shm siblings are copied with it rather
# than assumed checkpointed — the measured post-write state had a 0-byte -wal and
# a 32K -shm, so the set is what is known good, not the .sqlite alone.
#
# Best-effort by contract (warn, never fail): the credential is on disk either
# way, and the boot seed remains as the second chance. Returns 0 always.
#
# DIVE-7101: openclaw 2026.10.x moved the key AGAIN, out of any per-agent file:
# `models auth paste-api-key` now writes it into the app-wide state db,
# ~/.openclaw/state/openclaw.sqlite, as the `authProfiles.store` row of
# config_machine_state (beside `auth.sharedStore = {"location":"state-db"}`).
# agents/main/agent/ is never created, so the copy below found nothing, the
# seat booted with no key, and every turn died on `No API key found for
# provider "openrouter"` (measured on 2026.10.7 in a throwaway HOME; same
# message as the 10-27 QA). That db is ALSO the seat's own live state, so it is
# never overwritten: only the auth rows are carried, upserted into the seat's db
# as the seat user (sqlite's own locking, safe beside a running gateway). A seat
# with no state db yet takes the source db whole.
seed_openclaw_state_into_seat() { # <name> [profile]
  local name="$1" profile="${2:-}"
  local user="agent-${name}"
  local home="${AGENT_HOME_ROOT:-/home}/${user}"
  [[ -d "$home" ]] || return 0

  local base="/home/claude"
  if [[ -n "$profile" ]]; then
    base="$(profile_type_dir "$profile" openclaw)" || return 0
  fi
  local src_store="${base}/.openclaw/agents/main/agent/openclaw-agent.sqlite"
  local src_auth="${base}/.openclaw/agents/main/agent/auth-profiles.json"
  local src_cfg="${base}/.openclaw/openclaw.json"
  local src_state="${base}/.openclaw/state/openclaw.sqlite"
  local dst_dir="${home}/.openclaw/agents/main/agent"
  local dst_cfg="${home}/.openclaw/openclaw.json"

  [[ -s "$src_store" || -s "$src_auth" || -s "$src_cfg" || -s "$src_state" ]] || return 0
  step "Seeding openclaw credential + model default into ${home}/.openclaw"

  # -o/-g only work as root; fall back to a plain mkdir so the function stays
  # runnable (and unit-gradable) unprivileged, where ownership is moot anyway.
  install -d -m 700 -o "$user" -g "$user" \
    "${home}/.openclaw" "${home}/.openclaw/agents" \
    "${home}/.openclaw/agents/main" "$dst_dir" 2>/dev/null \
    || mkdir -p "$dst_dir" 2>/dev/null \
    || { warn "openclaw seed: could not create ${dst_dir} — the agent may boot UNAUTHENTICATED"; return 0; }

  # DIVE-3489: the auth STORE first — this is the one that authenticates.
  # openclaw-agent.sqlite plus whichever of its -wal/-shm siblings exist; each
  # lands atomically via a temp in the destination dir so a failed copy cannot
  # leave a half-written store where a whole one used to be.
  if [[ -s "$src_store" ]]; then
    local _sf _base _tmp _copied=1
    for _sf in "$src_store" "${src_store}-wal" "${src_store}-shm"; do
      [[ -e "$_sf" ]] || continue
      _base=$(basename "$_sf")
      if _tmp=$(mktemp -p "$dst_dir" ".${_base}.XXXXXX" 2>/dev/null) \
         && cat "$_sf" > "$_tmp" 2>/dev/null; then
        chown "$user":"$user" "$_tmp" 2>/dev/null || true
        chmod 0600 "$_tmp"
        mv "$_tmp" "${dst_dir}/${_base}"
      else
        rm -f "${_tmp:-}" 2>/dev/null || true
        _copied=0
      fi
    done
    (( _copied )) \
      || warn "openclaw seed: could not copy the auth store $src_store into $dst_dir — the agent will boot UNAUTHENTICATED and every message will fail with ProviderAuthError"
  fi

  # DIVE-7101: the 2026.10.x home of the key (see the header above).
  if [[ -s "$src_state" ]]; then
    local _oc_rc=0
    openclaw_carry_state_auth "$src_state" "${home}/.openclaw/state" "$user" || _oc_rc=$?
    case "$_oc_rc" in
      0|3) ;;   # carried, or the source holds no key (nothing to carry)
      *) warn "openclaw seed: could not carry the key from $src_state into ${home}/.openclaw/state — the agent will boot UNAUTHENTICATED and every message will fail with 'No API key found'" ;;
    esac
  fi

  # Legacy JSON, additive: still carried when a pre-DIVE-3489 profile has one, so
  # a downgrade or an older third-party reader is not left with nothing. It is
  # NOT what authenticates — do not treat its presence as a credential witness.
  if [[ -s "$src_auth" ]]; then
    local tmp
    if tmp=$(mktemp -p "$dst_dir" .auth-profiles.XXXXXX 2>/dev/null) && cat "$src_auth" > "$tmp" 2>/dev/null && [[ -s "$tmp" ]]; then
      chown "$user":"$user" "$tmp" 2>/dev/null || true
      chmod 0600 "$tmp"
      mv "$tmp" "${dst_dir}/auth-profiles.json"
    else
      rm -f "${tmp:-}" 2>/dev/null || true
      warn "openclaw seed: could not copy legacy $src_auth into $dst_dir (the auth store above is what authenticates)"
    fi
  fi

  if [[ -s "$src_cfg" ]]; then
    local patch
    # DIVE-3489: auth.profiles joins the set. `models auth paste-api-key` splits
    # its write — the KEY into openclaw-agent.sqlite, the REGISTRATION
    # (`auth.profiles.<id> = {provider, mode}`, no key) into openclaw.json. The
    # store copied above is inert without the registration, so seeding one and
    # not the other reproduces this row's defect with the halves swapped.
    patch=$(jq -c '
      (.agents.defaults.model? // null) as $m
      | (.models.providers? // null) as $p
      | (.auth.profiles? // null) as $a
      | (if $m == null then {} else {agents: {defaults: {model: $m}}} end)
        * (if $p == null then {} else {models: {providers: $p}} end)
        * (if $a == null then {} else {auth: {profiles: $a}} end)' \
      "$src_cfg" 2>/dev/null) || patch=""
    if [[ -n "$patch" && "$patch" != "{}" && "$patch" != "null" ]]; then
      [[ -s "$dst_cfg" ]] || printf '{}\n' > "$dst_cfg"
      local ctmp
      if ctmp=$(mktemp -p "${home}/.openclaw" .openclaw.json.XXXXXX 2>/dev/null) \
         && jq -s '.[0] * .[1]' "$dst_cfg" <(printf '%s' "$patch") > "$ctmp" 2>/dev/null \
         && [[ -s "$ctmp" ]]; then
        chown "$user":"$user" "$ctmp" 2>/dev/null || true
        chmod 0600 "$ctmp"
        mv "$ctmp" "$dst_cfg"
      else
        rm -f "${ctmp:-}" 2>/dev/null || true
        warn "openclaw seed: could not merge model defaults into $dst_cfg — the agent may fall back to openclaw's built-in default model and 401"
      fi
    fi
  fi
  return 0
}

# ── DIVE-7102: write a BYO key into the SEAT's own openclaw store ───────────
# openclaw 2026.8.1+ keeps an API key in ~/.openclaw/state/openclaw.sqlite.
# Measured 2026-10-27 on openclaw 2026.10.7 in a throwaway HOME: `models auth
# --agent main paste-api-key` wrote state/openclaw.sqlite and openclaw.json, and
# made no agents/main/agent/ at all ("Auth state store:
# ~/.openclaw/state/openclaw.sqlite"). seed_openclaw_state_into_seat above copies
# only agents/main/agent/openclaw-agent.sqlite, and so does the boot seed in
# 5dive-agent-start, so a seat given a key (create --provider/--api-key, or
# `agent auth set openclaw --provider=…`) received the registration in
# openclaw.json and no key: every turn failed with `No API key found for
# provider "openrouter"` while the seat looked configured.
#
# Copying state/openclaw.sqlite is not the fix: it is openclaw's whole app store,
# created lazily by openclaw itself (see _openclaw_cred_path, DIVE-3834). Asking
# openclaw to write the key with HOME set to the seat's home lands it wherever
# this openclaw version keeps it, owned by the seat, through openclaw's own CLI
# (the DIVE-3489 rule: never hand-write its store). The key travels on stdin.
#
# Best-effort like the seed above (warn, never fail): the agent user and unit
# already exist when this runs.
paste_openclaw_key_into_seat() { # <name> <native-provider> <key>
  local name="$1" native="$2" key="$3"
  local user="agent-${name}"
  local home="${AGENT_HOME_ROOT:-/home}/${user}"
  local node="${OPENCLAW_SEAT_NODE:-/home/claude/.local/bin/node}" bin="${TYPE_BIN[openclaw]}"
  [[ -d "$home" && -n "$native" && -n "$key" ]] || return 0
  local pid="${native}:manual" seen=""
  step "Writing the $native key into agent-${name}'s own openclaw store"
  if ! printf '%s\n' "$key" \
      | sudo -u "$user" -H env HOME="$home" PATH="/home/claude/.local/bin:/usr/bin:/bin" \
          "$node" "$bin" models auth --agent main paste-api-key \
          --provider "$native" --profile-id "$pid" >&2 2>&1; then
    warn "openclaw could not store the key in agent-${name}'s own home — it will boot with no AI key and every message fails with 'No API key found'. Re-run: sudo 5dive agent auth set openclaw --provider=<id> --api-key=- --auth-profile=<its account>"
    return 0
  fi
  seen=$(sudo -u "$user" -H env HOME="$home" PATH="/home/claude/.local/bin:/usr/bin:/bin" \
           "$node" "$bin" models auth --agent main list 2>/dev/null) || seen=""
  grep -qF "$pid" <<<"$seen" \
    || warn "openclaw took the key for agent-${name} but does not list '$pid' back in its own home — do not treat this seat as signed in"
  return 0
}

# ── DIVE-990: memory-as-onboarding ──────────────────────────────────────────
# A new hire should boot knowing the company instead of cold-starting. When
# `create --inherit-memory=<scope>` is passed we seed the new agent's own recall
# store (~/.claude/projects/<slug>/memory/) so `5dive memory search` returns
# team knowledge from the first minute. Scope is a comma-list of sources:
#   wiki            the shared team wiki — canonical shared facts. Resolved by
#                   _memory_wiki_root: $FIVEDIVE_WIKI_ROOT, then the per-box
#                   /var/lib/5dive/wiki the installer provisions, then our own
#                   fleet's community/wiki checkout (DIVE-4128).
#   <agent-name>    that sibling's SHAREABLE facts only (reference/project, never
#                   user/feedback — deny-by-default, same L1 scoping as `export`)
#   all | team      wiki + every sibling agent's shareable facts
# Everything copied is safe-to-share by construction; private facts (who the
# human is / how to work with them) never leave their owner's 0600 store.

# Copy the shared wiki (index first — the onboarding entry point) into <target>.
# Echoes the number of files seeded. Pure (no root/chown) so it's unit-testable.
# DIVE-4128: this used to return a bare `0` when there was no wiki root, and
# the caller then printed "Inherited 0 memory file(s)" as a SUCCESS step. On a
# customer box that was every agent ever created: seeded nothing, said nothing,
# booted cold. A seeding pass that seeded nothing must say so and say WHY —
# the count alone cannot distinguish "no wiki on this box" from "the wiki is
# empty", and those have different fixes.
_seed_wiki_memory() {
  local target="$1" wiki wf b n=0
  wiki=$(_memory_wiki_root)
  if [[ -z "$wiki" ]]; then
    warn "inherit-memory: seeded 0 files from the wiki — no shared team wiki root on this box (looked for \$FIVEDIVE_WIKI_ROOT, /var/lib/5dive/wiki, ~/projects/5dive/community/wiki). Re-run the 5dive installer to provision /var/lib/5dive/wiki, then re-seed."
    printf '0'; return 0
  fi
  for wf in "$wiki"/index.md "$wiki"/*.md; do
    [[ -f "$wf" ]] || continue
    b=$(basename "$wf")
    [[ "$b" == "index.md" ]] && b="wiki-index.md" || b="wiki-${b}"
    [[ -e "$target/$b" ]] && continue   # index.md matches both globs; dedup
    cp "$wf" "$target/$b" 2>/dev/null && n=$((n+1))
  done
  (( n == 0 )) && warn "inherit-memory: seeded 0 files from the wiki — the shared wiki root $wiki exists but holds no pages yet. Nothing to inherit; this agent boots without team knowledge."
  printf '%s' "$n"
}

# Copy a sibling agent's SHAREABLE facts (via the same deny-by-default scoping
# `agent export` uses) into <target>, prefixed with the source name to avoid
# collisions across multiple sources. Echoes the count. Pure (no root).
_seed_agent_memory() {
  local src_agent="$1" target="$2" memdir tmp f b n=0
  memdir=$(_pack_memory_dir "$src_agent") || { printf '0'; return 0; }
  [[ -n "$memdir" && -d "$memdir" ]] || { printf '0'; return 0; }
  tmp=$(mktemp -d) || { printf '0'; return 0; }
  _pack_scope_memory "$memdir" "$tmp" >/dev/null 2>&1 || true
  for f in "$tmp"/*.md; do
    [[ -e "$f" ]] || continue
    b=$(basename "$f")
    [[ "$b" == "MEMORY.md" ]] && continue
    [[ -e "$target/${src_agent}-${b}" ]] && continue
    cp "$f" "$target/${src_agent}-${b}" 2>/dev/null && n=$((n+1))
  done
  rm -rf "$tmp"
  printf '%s' "$n"
}

# Regenerate a MEMORY.md index over everything seeded into <dir> so the agent's
# recall boots with a browsable table of contents (same shape the memory rules
# expect). Pure (no root).
_rebuild_inherited_index() {
  local dir="$1" f nm desc
  {
    echo "# Memory Index (inherited at hire — DIVE-990)"
    echo
    echo "Seeded from shared team knowledge so this agent starts warm. Search with \`5dive memory search \"<query>\"\`; add your own facts with \`5dive memory add\`."
    echo
    echo "This index grows on its own: \`5dive memory consolidate\` distils your FINISHED"
    echo "session transcripts into atoms here, scheduled for you, never touching the live"
    echo "session, and never leaving this box. You still hand-compile JUDGEMENT-shaped"
    echo "knowledge (a decision and its reason, a cause, a wiki page) — the pipeline can"
    echo "only lift what is stated in the transcript, and it cannot publish to a shared"
    echo "store at all."
    echo
    for f in "$dir"/*.md; do
      [[ -e "$f" ]] || continue
      [[ "$(basename "$f")" == "MEMORY.md" ]] && continue
      nm=$(awk '/^---[[:space:]]*$/{n++; next} n==1 && /^name:[[:space:]]*/{sub(/^name:[[:space:]]*/,""); print; exit}' "$f")
      desc=$(awk '/^---[[:space:]]*$/{n++; next} n==1 && /^description:[[:space:]]*/{sub(/^description:[[:space:]]*/,""); gsub(/^"|"$/,""); print; exit}' "$f")
      [[ -n "$nm" ]] || nm=$(basename "$f" .md)
      echo "- [$nm]($(basename "$f")) — ${desc}"
    done
  } > "$dir/MEMORY.md"
}

# Expand a scope string into a deduped list of concrete source tokens
# (wiki + agent names), resolving all/team against the live registry.
# $1=scope  $2=agent-being-created (excluded from all/team). Echoes one per line.
_resolve_inherit_sources() {
  local scope="$1" self="$2" t a seen=" " out=()
  local IFS=,
  for t in $scope; do
    case "$t" in
      all|team)
        out+=("wiki")
        while read -r a; do
          [[ -n "$a" && "$a" != "$self" ]] && out+=("$a")
        done < <(registry_read | jq -r '(.agents // {}) | keys[]' 2>/dev/null)
        ;;
      *) out+=("$t") ;;
    esac
  done
  unset IFS
  for t in "${out[@]}"; do
    [[ "$seen" == *" $t "* ]] && continue
    seen+="$t "
    printf '%s\n' "$t"
  done
}

# DIVE-7574: can the seat's chat plugin START? Run 3 of the fully-local proof
# printed "self-check PASS" and `agent list` said ready while the office chat
# plugin had no packages where Claude Code runs it, so the agent never heard a
# message. Checked where Claude Code really runs it (the checkout, for a
# directory-source marketplace) and Claude Code's own 15-minute failure cache.
# Emits `ok:` / `issue:` lines; never fails. Root reads the seat's files.
# DIVE-11539: whose mail reaches a new seat without the owner's Allow, as its team
# file says (a hotel's Desk: its guests are nearly all new senders). Runs before the
# seat gets its address: the email plugin keeps the setting in the owner's record and
# the connect takes it from there, tonight or whenever the owner turns email on, so
# no restart is owed. Best-effort: without it the seat has the ordinary door.
agent_mail_settings_for_new_seat() {  # <name> <inbound: open|""> <sites: a,b|"">
  [[ -n "$2$3" ]] || return 0
  declare -F _plugin_verb_is_ours >/dev/null 2>&1 && _plugin_verb_is_ours email || return 0
  local bin="${BIN_DIR:-/usr/local/bin}/5dive" sites=()
  if [[ "$2" == open ]]; then
    IN_REGISTRY_LOCK="${IN_REGISTRY_LOCK:-0}" timeout 30 "$bin" email gate "$1" inbound off </dev/null >&2 \
      || warn "a first email from someone new to $1 waits for your Allow; let them in: sudo 5dive email gate $1 inbound off"
  fi
  if [[ -n "$3" ]]; then
    IFS=, read -r -a sites <<<"$3"
    IN_REGISTRY_LOCK="${IN_REGISTRY_LOCK:-0}" timeout 30 "$bin" email notices "$1" "${sites[@]}" </dev/null >&2 \
      || warn "notices from ${sites[*]} are not let in to $1 yet: sudo 5dive email notices $1 ${sites[*]}"
  fi
  return 0
}

# DIVE-9924: on a box whose agents each have <agent>@<name>.5dive.app (the email
# plugin's mail server, signed by 5dive), a new agent gets its address too, on
# its own. `--if-needed` gives only agents without an address theirs.
# DIVE-10519: it runs NOW, before the seat's first start, never on a timer after
# it. Connecting turns the email channel on (an agent config change), and on a
# running seat that is a restart: the old +20 s timer landed ~50 s after the app
# showed the seat ready, so a fresh hire's first chat message died mid-turn.
# On a seat that has not started yet the change is only saved, and the first
# start comes up with dashboard AND email. Best-effort: a failure (no API, a
# slow box) leaves the seat without an address, and the nightly update's own
# `--if-needed` gives it one. It never schedules a later restart.
agent_mail_for_new_seat() {  # <name>
  local conf="${FIVEDIVE_MAIL_ETC:-/etc/5dive/mail}/server.json"
  [[ -r "$conf" ]] && jq -e '.signer' "$conf" >/dev/null 2>&1 || return 0
  declare -F _plugin_verb_is_ours >/dev/null 2>&1 && _plugin_verb_is_ours email || return 0
  local bin="${BIN_DIR:-/usr/local/bin}/5dive" rc=0
  step "Giving agent-$1 its email address at $(jq -r .domain "$conf") before it starts"
  # DIVE-10576: create/import hold the registry lock (main.sh), and the email
  # plugin turns the channel on with `agent config` in a NEW process, which takes
  # that lock again. IN_REGISTRY_LOCK is not exported, so it waited on its own
  # grandparent until `timeout` killed it: every hire ~2 min slower and left with
  # no email channel (DIVE-5526's deadlock, cmd_account.sh). Hand it down to this
  # one child, which runs inside our critical section while we wait for it.
  IN_REGISTRY_LOCK="${IN_REGISTRY_LOCK:-0}" timeout "${FIVEDIVE_CREATE_MAIL_TIMEOUT:-120}" "$bin" email server setup --5dive-app --if-needed </dev/null >&2 || rc=$?
  # `agent config` queues its try-restart ~1 s out (systemd-run --on-active=1).
  # On this not-yet-started seat it is a no-op, unless the first start below
  # beats it: then it would restart the fresh session. Let it fire first.
  sleep "${FIVEDIVE_CREATE_MAIL_SETTLE:-2}"
  # DIVE-10628: the email plugin (<= 0.5.6) wrote ~/.claude/channels/email with
  # one root `install -d`, which left channels/ itself root's on a new hire: its
  # app chat then cannot make channels/dashboard and never starts. Hand the chat
  # path back before the first start, whatever plugin version made it.
  ! declare -F seat_claude_dir_ensure >/dev/null || seat_claude_dir_ensure "agent-$1" || true
  if (( rc != 0 )); then
    warn "agent-$1 has no email address yet (it gets one with the nightly update); now: sudo 5dive email connect $1 --self-hosted"
  fi
  return 0
}

# DIVE-10519: does this create still owe DIVE-3568's warm-up restart? No, by
# default. That restart treated a virgin box's first claude-code session
# ignoring --channels (jolly-birch, claude-code 2.1.234, August), observed once
# and never reproduced. On snowy-hill (2026-12-13), a VIRGIN box (no seat and no
# claude-code run before the hire), the first session heard its dashboard
# channel and ran the owner's first job; the restart ~45 s after the app showed
# the seat ready is what killed it. Its poll key (`cached*` in ~/.claude.json)
# is gone from current claude-code too, so it always waited the full budget.
# FIVEDIVE_CREATE_WARM_RESTART=always brings it back if the deaf first session
# returns. Returns 0 when the restart is owed.
create_warm_restart_owed() {  # <name>
  [[ "${FIVEDIVE_CREATE_WARM_RESTART:-never}" == always ]]
}

selfcheck_chat_plugin_ready() { # <name> <plugin or plugin channel>
  local name="$1" plugin="$2" home d bad="" mkt=5dive-plugins _pce
  # DIVE-8315: a plugin channel is installed as its own plugin@marketplace.
  if [[ " ${PLUGIN_CHANNEL_BUILTINS:-none telegram discord dashboard buzz teams} " != *" $plugin "* ]] && declare -F plugin_channel >/dev/null && _pce=$(plugin_channel "$plugin"); then
    plugin=$(jq -r .plugin <<<"$_pce"); mkt=$(jq -r .marketplace <<<"$_pce")
  fi
  home="${FIVEDIVE_AGENT_HOME_ROOT:-/home}/agent-${name}"
  [[ -f "$home/.claude/plugins/installed_plugins.json" ]] || return 0
  jq -e --arg k "$plugin@$mkt" '.plugins | has($k)' "$home/.claude/plugins/installed_plugins.json" >/dev/null 2>&1 \
    || return 0   # not a Claude Code plugin install (the install step reports its own failure)
  while IFS= read -r d; do
    plugin_deps_complete "$d" || bad="$d"
  done < <(seat_plugin_run_dirs "$home" "$plugin@$mkt")
  if [[ -n "$bad" ]]; then
    printf 'issue:%s\n' "$plugin chat plugin CANNOT START (agent is DEAF: no packages in $bad) — run: sudo 5dive self-update while online, then sudo 5dive agent restart $name"
  elif jq -e --arg k "plugin:$plugin:$plugin" 'has($k)' "$home/.claude/mcp-needs-auth-cache.json" >/dev/null 2>&1; then
    printf 'issue:%s\n' "$plugin chat plugin FAILED to start (agent is DEAF; Claude Code will skip it for 15 min) — run: sudo rm $home/.claude/mcp-needs-auth-cache.json && sudo 5dive agent restart $name"
  else
    printf 'ok:%s\n' "$plugin chat plugin can start"
  fi
}

# DIVE-7848: the self-check's line for a seat created with deferred auth.
# `agent import` on a box with no AI yet marks the seat awaitsAi and the first
# AI added to the box moves it onto that login (adopt_ai_waiting_agents), so the
# per-agent `auth login … --auth-profile=<agent>` line is the wrong advice
# there: it binds the seat to an empty account of its own. Import says which
# case this is through FIVEDIVE_CREATE_AWAITS_AI=1 on its cmd_create call.
selfcheck_deferred_auth_issue() {
  local type="$1" profile="$2"
  if [[ "${FIVEDIVE_CREATE_AWAITS_AI:-0}" == 1 ]]; then
    printf '%s\n' "no AI on this server yet (agent can't think until you add one; it starts by itself then): sudo 5dive init"
  else
    printf '%s\n' "auth was deferred (agent is UNAUTHED — can't think until you log in): sudo 5dive agent auth login $type${profile:+ --auth-profile=$profile}"
  fi
}

# DIVE-2025: can the agent actually READ its credential?
#
# The self-check used to answer this by reading `defer_auth` — a flag recording
# what the OPERATOR CHOSE, not what the agent GOT. On the completed-login path
# nothing was checked at all (not even an ok entry), so a credential that
# silently never reached the agent still printed "self-check PASS — reachable &
# autonomous". That is the DIVE-1900 shape: every status surface agrees and
# every one is wrong.
#
# THE PROBE MUST BE GROUNDED IN THE AGENT'S UID. `agent create` runs as root,
# and root reads every credential on the box, so a readability test run from
# here would pass unconditionally and prove nothing — it would replace a lie
# with a vacuous truth. Presence is answered as root (root traverses every
# 0700 dir, so its `-e` is the only trustworthy ABSENT verdict); readability is
# answered as agent-<name>. Two different questions, two different uids.
#
# ABSENT and UNREADABLE stay distinct because they take different fixes:
# absence is "go log in", unreadability is "the credential is fine, the perms
# are not" (and presents as `invalid_grant "Malformed auth code"`, which reads
# as an EXPIRED token, so the intuitive fix — a re-tap — changes nothing).
#
# The single seam where the agent-uid read happens, so a harness can stub it
# without needing a real agent user, real sudo, or root.
cred_readable_by_agent() { # <agent-user> <path>
  sudo -n -u "$1" test -r "$2" 2>/dev/null
}

# selfcheck_cred_reached_agent <name> <type> <profile> <byo_provider>
# Emits zero or more `ok:<text>` / `issue:<text>` lines on stdout. Never fails.
# Kept as a named function (rather than inlined in the self-check) so the
# agent-list health-badge rail (DIVE-1219) can call the same probe and re-check
# continuously instead of only once at creation.
selfcheck_cred_reached_agent() { # <name> <type> <profile> <byo_provider>
  local name="$1" type="$2" profile="$3" byo="${4:-}"
  local user="agent-${name}"

  # Witness 1: the boot seed's own breadcrumb. 5dive-agent-start runs AS the
  # agent and records a failed seed at ~/.5dive-cred-seed-failed (removing it
  # on success), with ABSENT vs UNREADABLE already resolved by cred_seed_why.
  # Until now that verdict only reached the unit's journal, where nobody looks.
  # Reading it here costs nothing and duplicates no path knowledge.
  # AGENT_HOME_ROOT is a test seam (default /home, as everywhere else in this
  # file); a harness cannot create /home/agent-<name> without root.
  local bc="${AGENT_HOME_ROOT:-/home}/${user}/.5dive-cred-seed-failed" why=""
  if [[ -s "$bc" ]]; then
    why=$(tr -d '\n' < "$bc" 2>/dev/null | cut -c1-400)
    # DIVE-3455: the fixed half of this line must not name a fault the breadcrumb
    # may not be describing. Two faults reach here now — the seat booted with NO
    # credential, and the seat booted on a LOCAL one that could not be compared
    # with the profile's (STALE, and no re-auth will replace it). "It is UNAUTHED"
    # is false for the second and sends the operator looking for a dead seat that
    # is in fact running. The recorded reason below distinguishes them; this half
    # states only what is true of both.
    printf 'issue:credential did NOT reach the agent (a completed login is not proof the seat received it) — the boot seed recorded: %s. Re-seed as root: sudo 5dive agent restart %s\n' \
      "$why" "$name"
    return 0
  fi

  # Witness 1b (DIVE-3442, openclaw only): grade the SEAT, not the source. Every
  # other witness here asks whether the shared/profile credential is reachable;
  # openclaw is the type where that question has been answered "yes" while the
  # seat itself had nothing — the pull-side seed no-ops on a 0700 shared dir and
  # a seat with no sudo. Witness 2 cannot see it either: on the BYO path with no
  # --auth-profile it resolves src="" and returns without a word, which is why a
  # measured-broken seat printed a clean create. Two things must be true on the
  # seat and both are cheap to read: a non-empty auth STORE, and a
  # non-null agents.defaults.model.primary (a null primary sends openclaw to its
  # built-in default, whose provider prefix picks a credential we never wrote —
  # DIVE-3113/3130, and it 401s while looking configured).
  #
  # DIVE-3489: the credential witness is openclaw-agent.sqlite, NOT
  # auth-profiles.json. Reading the JSON here is what made a dead credential
  # print as a healthy seat: the witness confirmed our own write into a file the
  # runtime does not read, which is the same fail-open shape the row was filed
  # for. A witness must read the store the RUNTIME reads.
  if [[ "$type" == "openclaw" ]]; then
    local _oc_home="${AGENT_HOME_ROOT:-/home}/${user}"
    # DIVE-3834: this witness is the THIRD reader of openclaw's credential store
    # and it was the one left hardcoded. On 2026.8.1 the sqlite below is created
    # and stays EMPTY, so a seat whose credential is present and correct printed
    # `issue:openclaw credential never reached the seat` and told the customer to
    # re-seed a seat that is fine — the same wrong instruction, on the create
    # path, that this row was filed for. Resolve through the layout ladder and
    # keep the DIVE-3489 constant as the no-rung fallback, so a pre-2026.8.1 box
    # and a genuinely unauthenticated seat both behave exactly as before.
    local _oc_auth
    _oc_auth=$(_openclaw_cred_path "$_oc_home") \
      || _oc_auth="${_oc_home}/.openclaw/agents/main/agent/openclaw-agent.sqlite"
    local _oc_cfg="${_oc_home}/.openclaw/openclaw.json"
    if [[ ! -s "$_oc_auth" ]]; then
      printf 'issue:openclaw credential never reached the seat (%s is missing/empty) — the agent boots UNAUTHENTICATED and every message fails with ProviderAuthError while the profile itself looks fine. Re-seed as root: sudo 5dive agent restart %s\n' \
        "$_oc_auth" "$name"
    else
      local _oc_primary
      # model is `{primary: …}` on every path we write, but openclaw also accepts
      # a bare string there — indexing a string with .primary is a jq ERROR, not
      # a null, so branch on the type instead of chaining `//`.
      _oc_primary=$(jq -r '(.agents.defaults.model) as $m
        | if ($m|type) == "object" then ($m.primary // "")
          elif ($m|type) == "string" then $m
          else "" end' "$_oc_cfg" 2>/dev/null) || _oc_primary=""
      if [[ -z "$_oc_primary" ]]; then
        printf 'issue:openclaw seat has a credential but NO model pin (agents.defaults.model.primary is null in %s) — openclaw falls back to its built-in default, whose provider prefix selects a credential that was never written, and returns 401 on every message. Re-seed as root: sudo 5dive agent restart %s\n' \
          "$_oc_cfg" "$name"
      else
        printf 'ok:openclaw seat has its own credential and model pin (%s)\n' "$_oc_primary"
        # DIVE-7333: the key reached the seat, and that is the whole question.
        # Root carries it in from the account's store (create, and restart:
        # DIVE-7101), which a seat is not meant to read, so witness 2 below
        # would call that by-design layout a perms fault.
        return 0
      fi
    fi
  fi

  # Witness 2: the source the seed reads from, probed as the agent. Catches
  # what the breadcrumb cannot — a seed that never ran because the unit had not
  # reached it yet, and the no-seed types that never write a breadcrumb at all.
  local src=""
  if [[ -n "$byo" ]]; then
    # BYO writes an API key into combined.env, not the type's OAuth sentinel;
    # probing the sentinel would report a false ABSENT.
    [[ -n "$profile" ]] && src="${AUTH_PROFILES_DIR}/${profile}/combined.env"
  elif [[ -n "$profile" && -s "${AUTH_PROFILES_DIR}/${profile}/combined.env" ]]; then
    # api-key / claude-OAuth path: create's own auth gate accepts combined.env
    # in place of the per-type file, so the probe has to accept it too.
    src="${AUTH_PROFILES_DIR}/${profile}/combined.env"
  else
    src=$(profile_type_auth_path "$profile" "$type" 2>/dev/null) || src=""
    # `claude` is the one type whose shared sentinel is a `path:jsonkey` pair
    # (DIVE-1803); every other type's is a bare path.
    src="${src%%:*}"
  fi
  [[ -n "$src" ]] || return 0        # opencode/pi/devin: no credential sentinel

  if [[ ! -e "$src" ]]; then
    printf 'issue:no auth credential at %s (agent is UNAUTHED — it cannot think until you log in): sudo 5dive agent auth login %s%s\n' \
      "$src" "$type" "${profile:+ --auth-profile=$profile}"
  elif [[ ! -s "$src" ]]; then
    printf 'issue:auth credential at %s is EMPTY (a login was started but never finalized) — re-run: sudo 5dive agent auth login %s%s\n' \
      "$src" "$type" "${profile:+ --auth-profile=$profile}"
  elif cred_readable_by_agent "$user" "$src"; then
    printf 'ok:auth credential readable by %s\n' "$user"
  else
    printf 'issue:auth credential EXISTS at %s but is NOT readable by %s — a perms fault, NOT an expired token (the agent will fail token exchange with '"'"'Malformed auth code'"'"'; re-tapping the login changes nothing). Re-normalize perms as root: sudo 5dive agent restart %s\n' \
      "$src" "$user" "$name"
  fi
  return 0
}

# selfcheck_allow_count <type> <name> <channel> — how many senders the seat's
# <channel> allowlist holds, as create's self-check reads it; 0 when the store
# is missing or unreadable. DIVE-7333: openclaw keeps it in openclaw.json
# (channels.<ch>.allowFrom) and hermes in ~/.hermes/.env (<CH>_ALLOWED_USERS),
# where install_channel_for_openclaw_agent / _hermes_agent write it. Reading
# access.json for those two called a paired, answering seat DEAF.
selfcheck_allow_count() {
  local type="$1" name="$2" ch="$3" home n=0
  home="${AGENT_HOME_ROOT:-/home}/agent-${name}"
  case "$type" in
    openclaw)
      [[ -f "$home/.openclaw/openclaw.json" ]] \
        && n=$(jq -r --arg c "$ch" '(.channels[$c].allowFrom // []) | length' "$home/.openclaw/openclaw.json" 2>/dev/null) || n=0 ;;
    hermes)
      [[ -f "$home/.hermes/.env" ]] \
        && n=$(sed -n "s/^${ch^^}_ALLOWED_USERS=//p" "$home/.hermes/.env" | tail -1 | tr ',' '\n' | grep -c '[^[:space:]]') || n=0 ;;
    *)
      [[ -f "$home/.${type}/channels/${ch}/access.json" ]] \
        && n=$(jq -r '(.allowFrom // []) | length' "$home/.${type}/channels/${ch}/access.json" 2>/dev/null) || n=0 ;;
  esac
  [[ "$n" =~ ^[0-9]+$ ]] || n=0
  printf '%s\n' "$n"
}

# Top-level seeding (root): builds the target store, seeds every resolved
# source, rebuilds the index, and hands the whole tree to the agent user.
seed_inherited_memory() {
  local name="$1" scope="$2" workdir="$3"
  local user="agent-${name}" slug target t seeded=0 got
  slug=$(printf '%s' "$workdir" | sed 's:/:-:g')   # matches the running agent's project slug
  target="/home/${user}/.claude/projects/${slug}/memory"
  install -d -m 700 -o "$user" -g "$user" \
    "/home/${user}/.claude" "/home/${user}/.claude/projects" \
    "/home/${user}/.claude/projects/${slug}" "$target" || {
      warn "inherit-memory: could not create store for $user — skipping"; return 0; }
  while read -r t; do
    [[ -n "$t" ]] || continue
    if [[ "$t" == "wiki" ]]; then
      got=$(_seed_wiki_memory "$target")
    else
      got=$(_seed_agent_memory "$t" "$target")
    fi
    seeded=$((seeded + ${got:-0}))
  done < <(_resolve_inherit_sources "$scope" "$name")
  _rebuild_inherited_index "$target"
  chown -R "$user":"$user" "/home/${user}/.claude/projects/${slug}"
  # DIVE-4128: zero is not a success. Reporting it as a normal step is what let
  # a whole box of cold-booted agents look correctly provisioned.
  if (( seeded == 0 )); then
    warn "Inherited 0 memory file(s) into agent-${name}'s recall (scope: $scope) — agent-${name} boots COLD. See the reason(s) printed above."
  else
    step "Inherited $seeded memory file(s) into agent-${name}'s recall (scope: $scope)"
  fi
}

# DIVE-5478 — a hired seat gets its OWN browser store at create, or it cannot browse.
#
# The browser plugin refuses every page verb (`shot`, `snapshot`, …) from a seat
# with no store under $STATE_DIR/browser-profiles/<seat>, and only root can make
# one (`5dive browser setup`, which derives the seat from SUDO_USER or
# FIVEDIVE_BROWSER_SEAT). Nothing ran it for a new seat, so on chill-gorge a seat
# hired onto a box with the plugin enabled box-wide failed its first job at
# `5dive browser shot` until somebody ran setup for it by hand.
#
# Prints one status word on stdout — made | nostack | absent | sandboxed | failed — and says
# what happened on stderr. Never fails the create: the agent is already provisioned
# and a missing store is fixable with the one command the warning names.
#
# Gated on an ENABLED plugin claiming the `browser` verb, the same lookup dispatch
# uses, so a box without the plugin gets no store, no timer and no sudoers file.
# Must run AFTER the registry entry is written: setup refuses an `agent-*` account
# that is not in the registry (DIVE-4730).
#
# FIVEDIVE_BROWSER_AGENT_GROUP is pinned to the shared group, deliberately. Setup
# defaults the group to the seat's PRIMARY group and rewrites the box-wide
# on-demand-serve grant (/etc/sudoers.d/5dive-browser) as one `%<group>` line. A
# 5dive seat's primary group is its private `agent-<name>`, so the default would
# re-point that grant at the newest hire on every create, taking it from every
# other seat. The shared group is the one the plugin's own design names, and the
# one create_agent_user puts admin and standard seats in.
#
# A SANDBOXED seat is skipped and told so. It is not in the shared group, and
# either choice of group is wrong for it: its own group steals the box grant as
# above, and the shared group would let the team reach logins it connects.
seed_browser_store_for_seat() {  # <name> <isolation>
  local name="$1" isolation="${2:-standard}"
  local seat="agent-$1" group="${AGENT_SHARED_GROUP:-claude}" out rc=0
  if ! declare -F _plugin_verb_is_ours >/dev/null 2>&1 \
     || ! _plugin_verb_is_ours browser; then
    echo absent; return 0
  fi
  if [[ "$isolation" == "sandboxed" ]]; then
    warn "no browser store made for sandboxed ${seat}: it cannot browse until it has one. Make it with: sudo env FIVEDIVE_BROWSER_SEAT=${seat} FIVEDIVE_BROWSER_AGENT_GROUP=${group} 5dive browser setup (this lets ${group} seats use the logins it connects)"
    echo sandboxed; return 0
  fi
  out=$( JSON_MODE=0
         export FIVEDIVE_BROWSER_SEAT="$seat" FIVEDIVE_BROWSER_AGENT_GROUP="$group"
         _plugin_dispatch_verb browser setup 2>&1 ) || rc=$?
  if (( rc == 0 )); then
    step "browser store ready for ${seat} (DIVE-5478): it can browse public pages now"
    echo made
  elif (( rc == 69 )) && [[ "$(tail -n 1 <<<"$out")" == *"no browser stack"* ]]; then
    # DIVE-7075: the store IS made; the box lacks the stack, and only a person
    # installs that (DIVE-6112). The fix is the box's one line, not a per-seat one.
    step "browser store made for ${seat}; this box has no browser stack yet, so it cannot browse until you run once: sudo 5dive browser setup"
    echo nostack
  else
    warn "browser setup for ${seat} failed (exit $rc: $(tail -n 1 <<<"$out")). The agent is up but cannot browse. Retry: sudo env FIVEDIVE_BROWSER_SEAT=${seat} FIVEDIVE_BROWSER_AGENT_GROUP=${group} 5dive browser setup"
    echo failed
  fi
  return 0
}

# DIVE-4698 — the two reads/writes `--human=` needs, kept local and TOLERANT.
#
# Not `_human_transport_id` / `cmd_human_link` directly: the first is fine but the
# second is a VERB — it calls require_root and fails the process, which would turn
# a bookkeeping miss into a failed agent creation after the agent is already up.
# These carry the same SQL and the same one-agent-one-owner rule, and report by
# exit status so the caller can decide (it warns, it does not fail).
_create_human_telegram_id() {
  local id="${1:-}"
  [[ -n "$id" ]] || return 0
  declare -F tasks_db_init >/dev/null 2>&1 || return 0
  tasks_db_init >/dev/null 2>&1 || return 0
  db "SELECT COALESCE(telegram_id,'') FROM humans WHERE id=$(sqlq "$id") LIMIT 1;" 2>/dev/null || true
}

# Subshell + explicit status, for _pair_record_human's reason: `db`/`tasks_db_init`
# exit on failure, and this call happens AFTER the agent is running — a hard exit
# here would report a working agent as a failed create.
_create_human_link() {
  ( _create_human_link_do "$@" )
}

_create_human_link_do() {
  local id="${1:-}" agent="${2:-}"
  [[ -n "$id" && -n "$agent" ]] || return 1
  declare -F tasks_db_init >/dev/null 2>&1 || return 1
  tasks_db_init >/dev/null 2>&1 || return 1
  local exists; exists=$(db "SELECT 1 FROM humans WHERE id=$(sqlq "$id");" 2>/dev/null) || return 1
  [[ -n "$exists" ]] || return 1
  # Replace, never accumulate — `human link`'s rule: two owners on one agent is
  # the arbitrary-recipient defect the registry exists to end.
  db "DELETE FROM human_agents WHERE agent=$(sqlq "$agent");
      INSERT OR IGNORE INTO human_agents (human_id, agent) VALUES ($(sqlq "$id"), $(sqlq "$agent"));" 2>/dev/null || return 1
  audit_log "human link" ok 0 -- "human=$id" "agent=$agent" "source=create" 2>/dev/null || true
  return 0
}

# DIVE-6843: the box's free demo AI is the OWNER's trial, not a budget a lead
# agent may hand to a new agent. On a fresh box Olivia built a Grok trend agent
# on it (`--auth-profile=demo-ai`, with the demo key read from the connector
# store and piped to --api-key=-); one research run of 45 turns used the whole
# allowance, her own chat died on the same key, and the owner heard nothing.
#
# WHO is refused: an agent seat. The owner's own surfaces still hire on it — the
# Mini App and dashboard reach this CLI through shelld (/system.slice/
# shelld.service), and a person who logs in and sudo's lands in a login session;
# _gate_cgroup_human_capable accepts exactly those two. Root itself (no SUDO_UID:
# provisioning, cloud-init, a root timer) is not an agent either. Everything else
# that came through sudo is: an agent unit, the primary claude session, and the
# cron or at jobs an agent schedules.
#
# A SPEED BUMP, NOT A SECURITY BOUNDARY, like the grok marker above: an agent
# with sudo can strip SUDO_UID or wrap the call in systemd-run. What it buys is
# that the ordinary path, the one a lead takes, refuses with the right next
# step — create it with --defer-auth and send the owner the sign-in link.
CREATE_DEMO_AI_ACCOUNT="demo-ai"

_create_caller_is_agent() {
  # Below root SUDO_UID is a plain env var (DIVE-1413); create is require_root
  # anyway, so only a value sudo stamped is read.
  _gate_is_root || return 1
  [[ -n "${SUDO_UID:-}" ]] || return 1
  _gate_cgroup_human_capable && return 1
  # DIVE-11457: a team import runs in its own unit, where the owner's shelld or login
  # session is out of sight. _team_import_unit (cmd_compose.sh) read it before the
  # hand-over and gave an owner's import this unit name; an agent's has another. Only
  # here, not in _gate_cgroup_human_capable: an import never answers the owner's gates.
  [[ "$(_gate_caller_cgroup)" =~ ^/system\.slice/5dive-owner-team-import-[a-z0-9-]+\.service$ ]] && return 1
  return 0
}

# DIVE-7028: _create_sole_account <type> — the box's one signed-in Claude
# account, printed, rc 0. rc 1 for any other type, for none or several, or when
# the shared login holds a credential (a seat with no account uses that, as
# before). The demo AI never counts: it is the owner's trial (DIVE-6843).
# DIVE-7084: codex and grok too: their sign-in lives in the account's own
# <type>/ dir, so a Claude-only account is never one of theirs.
_create_sole_account() {
  local type="${1:-}" d p found=""
  [[ "$type" == "claude" || "$type" == "codex" || "$type" == "grok" ]] || return 1
  [[ -n "${AUTH_PROFILES_DIR:-}" && -d "${AUTH_PROFILES_DIR:-}" ]] || return 1
  lazy_need auth_creds_present
  auth_creds_present "$type" >/dev/null 2>&1 && return 1
  for d in "${AUTH_PROFILES_DIR}"/*/; do
    [[ -d "$d" ]] || continue
    p=$(basename "$d")
    _create_uses_demo_ai "$p" "" && continue
    _create_has_login "$type" "$p" || continue
    [[ -z "$found" ]] || return 1
    found="$p"
  done
  [[ -n "$found" ]] || return 1
  printf '%s\n' "$found"
}

# DIVE-7084: _create_has_login <type> [account] — rc 0 when the account (or, with
# none, the box's shared login) holds a sign-in for this type. For codex and grok
# that is the account's own credential file or that harness's API key: the
# account fallback in auth_creds_present takes ANY key in combined.env, so there
# a Claude account reads as signed in to Codex, and a codex seat bound to it
# boots on Codex's sign-in menu. Paths are built here, not by profile_type_dir,
# which creates the dir it names.
_create_has_login() {
  local type="${1:-}" acct="${2:-}" f="" var
  lazy_need auth_creds_present
  if [[ -z "$acct" || ( "$type" != "codex" && "$type" != "grok" ) ]]; then
    auth_creds_present "$type" "$acct" >/dev/null 2>&1
    return
  fi
  case "$type" in
    codex) f="${AUTH_PROFILES_DIR}/${acct}/codex/auth.json" ;;
    grok)  f="${AUTH_PROFILES_DIR}/${acct}/grok/.grok/auth.json" ;;
  esac
  [[ -s "$f" ]] && return 0
  var="${TYPE_API_VAR[$type]:-}"
  [[ -n "$var" ]] || return 1
  grep -Eq "^${var}=.+" "${AUTH_PROFILES_DIR}/${acct}/combined.env" 2>/dev/null
}

# DIVE-7028: the marker self-host-link.sh (5dive-api) writes when it links this
# box to 5dive.app for chat.
_create_chat_only_mark() { printf '%s' "${FIVEDIVE_CHAT_ONLY_MARK:-/etc/5dive/chat-only}"; }

# _create_demo_ai_key [account] — the account's key, or empty; demo-ai's by
# default. It lives in combined.env (the demo is an OpenRouter key in the
# Anthropic token slot).
_create_demo_ai_key() {
  local f="${AUTH_PROFILES_DIR:-}/${1:-$CREATE_DEMO_AI_ACCOUNT}/combined.env"
  [[ -r "$f" ]] || return 0
  grep -E '^(ANTHROPIC_AUTH_TOKEN|ANTHROPIC_API_KEY|OPENROUTER_API_KEY)=.' "$f" 2>/dev/null | head -n 1 \
    | sed -E 's/^[A-Z_]+=//; s/^["'"'"'](.*)["'"'"']$/\1/' | tr -d ' \r\n'
}

# _create_uses_demo_ai <profile> <api_key> — rc 0 when the create would run on
# the demo AI: by naming its account, by passing its key, or by naming another
# account the key was saved into first (`agent auth set ... --api-key=-`).
_create_uses_demo_ai() {
  local profile="${1:-}" key="${2:-}" demo
  [[ "$profile" == "$CREATE_DEMO_AI_ACCOUNT" ]] && return 0
  demo=$(_create_demo_ai_key)
  [[ -n "$demo" ]] || return 1
  [[ -n "$key" && "$key" == "$demo" ]] && return 0
  [[ -n "$profile" && "$(_create_demo_ai_key "$profile")" == "$demo" ]]
}

# DIVE-7102: _create_api_type_login <openclaw|hermes> [account] — rc 0 when the
# account (or, with none, the box's shared login) holds a sign-in in this type's
# OWN store. auth_creds_present cannot answer this for an account: its fallback
# takes ANY key in combined.env, so a Claude account read as an openclaw login
# and the seat bound to it booted with no AI (the 2026-10-27 self-host run,
# `agent config theo set auth-profile=or-test`). Paths are built here, not by
# profile_type_dir, which creates the dir it names.
_create_api_type_login() {
  local type="${1:-}" acct="${2:-}" d
  lazy_need auth_creds_present _openclaw_cred_path
  if [[ -z "$acct" ]]; then
    auth_creds_present "$type" >/dev/null 2>&1
    return
  fi
  d="${AUTH_PROFILES_DIR:-}/${acct}/${type}"
  case "$type" in
    openclaw) _openclaw_cred_path "$d" >/dev/null 2>&1 ;;
    hermes)   { [[ -s "$d/auth.json" ]] && ! jq -e 'length == 0' "$d/auth.json" >/dev/null 2>&1; } \
                || grep -Eq '^[A-Z][A-Z0-9_]*_API_KEY=.+' "$d/.env" 2>/dev/null ;;
    *)        return 1 ;;
  esac
}

# DIVE-7102: _create_box_api_key <type> [account...] — an AI key this box already
# holds that a new openclaw/hermes seat can run on: an OpenRouter key or an
# Anthropic API key in an account's combined.env (a Claude account set up with
# --provider=openrouter keeps its key as ANTHROPIC_AUTH_TOKEN under the
# OpenRouter base URL). The accounts named first are tried first (the one the
# seat was given, then the caller's own), then every other account by name. Never
# the demo AI, by account or by key, and never its connector file
# (/etc/5dive/connectors/openrouter.env is not read here at all): that is the
# owner's trial, not a budget for new agents (DIVE-6843). A Claude sign-in token
# is not an API key and is skipped. DIVE-7186: after every account, the box's
# default Claude login (connectors/anthropic.env, where `5dive init` saves an
# Anthropic API key) — its ANTHROPIC_API_KEY only, under no other vendor's URL.
# Sets _CREATE_REUSE_{ACCOUNT,PROVIDER,KEY}; the account is empty for the default
# login. rc 1 when the box holds none.
_create_box_api_key() {
  local type="${1:-}"; shift || true
  _CREATE_REUSE_ACCOUNT="" _CREATE_REUSE_PROVIDER="" _CREATE_REUSE_KEY=""
  local -a order=()
  local a d seen=" " demo key prov url f
  demo=$(_create_demo_ai_key)
  for a in "$@"; do [[ -n "$a" ]] && order+=("$a"); done
  if [[ -n "${AUTH_PROFILES_DIR:-}" && -d "${AUTH_PROFILES_DIR}" ]]; then
    for d in "${AUTH_PROFILES_DIR}"/*/; do [[ -d "$d" ]] && order+=("$(basename "$d")"); done
  else
    order=()
  fi
  for a in "${order[@]+"${order[@]}"}"; do
    [[ "$seen" == *" $a "* ]] && continue
    seen+="$a "
    valid_profile_name "$a" || continue
    [[ "$a" == "$CREATE_DEMO_AI_ACCOUNT" ]] && continue
    [[ -r "${AUTH_PROFILES_DIR}/${a}/combined.env" ]] || continue
    prov="" url=$(profile_env_value "$a" ANTHROPIC_BASE_URL)
    key=$(profile_env_value "$a" OPENROUTER_API_KEY)
    if [[ -n "$key" ]]; then
      prov=openrouter
    else
      key=$(profile_env_value "$a" ANTHROPIC_AUTH_TOKEN)
      if [[ -n "$key" && "$url" =~ ^https://openrouter\.ai(/|$) ]]; then
        prov=openrouter
      elif [[ -z "$url" || "$url" =~ ^https://api\.anthropic\.com(/|$) ]]; then
        key=$(profile_env_value "$a" ANTHROPIC_API_KEY)
        [[ -n "$key" ]] || key=$(profile_env_value "$a" ANTHROPIC_AUTH_TOKEN)
        [[ -n "$key" && "$key" != sk-ant-oat* ]] && prov=anthropic
      fi
    fi
    [[ -n "$prov" ]] || continue
    [[ -n "$demo" && "$key" == "$demo" ]] && continue
    valid_api_key "$key" || continue
    [[ -n "$(resolve_native_provider "$type" "$prov")" ]] || continue
    _CREATE_REUSE_ACCOUNT="$a" _CREATE_REUSE_PROVIDER="$prov" _CREATE_REUSE_KEY="$key"
    return 0
  done
  f="${CONNECTORS_DIR:-/etc/5dive/connectors}/anthropic.env"
  [[ -r "$f" ]] || return 1
  url=$(grep -E '^ANTHROPIC_BASE_URL=' "$f" 2>/dev/null | tail -1 | cut -d= -f2-) || url=""
  url="${url%\"}"; url="${url#\"}"
  [[ -z "$url" || "$url" =~ ^https://api\.anthropic\.com(/|$) ]] || return 1
  key=$(grep -E '^ANTHROPIC_API_KEY=' "$f" 2>/dev/null | tail -1 | cut -d= -f2-) || key=""
  key="${key%\"}"; key="${key#\"}"
  [[ -n "$key" && "$key" != sk-ant-oat* ]] || return 1
  [[ -n "$demo" && "$key" == "$demo" ]] && return 1
  valid_api_key "$key" || return 1
  [[ -n "$(resolve_native_provider "$type" anthropic)" ]] || return 1
  _CREATE_REUSE_PROVIDER=anthropic _CREATE_REUSE_KEY="$key"
  return 0
}

# DIVE-7102: the account the calling agent runs on, or nothing.
_create_caller_account() {
  local who
  who=$(actor_routing_agent 2>/dev/null) || return 0
  [[ -n "$who" ]] || return 0
  registry_read 2>/dev/null | jq -r --arg n "$who" '.agents[$n].authProfile // empty' 2>/dev/null || true
}

# DIVE-8189: the line `agent create` prints after enrolment — which heartbeat
# mode the seat got and why (the org-chart default from _hb_fresh_default, or
# the --fresh/--no-fresh the caller passed), plus the one command that flips it.
# The owner should never have to know `heartbeat on --fresh` exists to get a
# clean worker. Silent when the seat has no heartbeat record.
_create_heartbeat_fresh_line() { # <name>
  local name="$1" reg fr fw
  reg=$(registry_read)
  fr=$(jq -r --arg n "$name" 'if .agents[$n].heartbeat == null then "" elif .agents[$n].heartbeat.fresh == true then "on" else "off" end' <<<"$reg" 2>/dev/null) || fr=""
  fw=$(jq -r --arg n "$name" '.agents[$n].heartbeat.freshWhy // ""' <<<"$reg" 2>/dev/null) || fw=""
  case "$fr" in
    on)  step "heartbeat fresh=on${fw:+ ($fw)} — each task starts in a clean context (keep its context instead: sudo 5dive heartbeat on $name --no-fresh)" ;;
    off) step "heartbeat fresh=off${fw:+ ($fw)} — it keeps its context between tasks (start each task clean instead: sudo 5dive heartbeat on $name --fresh)" ;;
  esac
}

cmd_create() {
  local name="" type="" channels="none" channels_set=0 telegram_token="" discord_token="" workdir="" profile=""
  local telegram_home_channel="" telegram_allowed_users="" telegram_cos="" telegram_cos_avatar=""
  local telegram_profile=""   # DIVE-5306: explicit --telegram-profile=lite|default
  local cos_owner_id=""
  local byo_provider="" byo_api_key="" byo_model="" byo_effort="" byo_base_url=""
  local skills_arg="" skills_set=0 no_skills=0 defer_auth=0
  local own_login=0           # DIVE-7084/7989: a separate claude/codex/grok sign-in, on the owner's ask
  local isolation="" isolation_explicit=0 no_team_bot=0
  # DIVE-4269: a created seat is ENROLLED in the heartbeat by default. See the
  # enrolment block near the self-check for why the default flipped.
  local no_heartbeat=0 heartbeat_every="" _hb_driver=""
  local heartbeat_fresh=""   # DIVE-8189: --fresh / --no-fresh; "" = org-chart default
  local autonomy="standard"   # DIVE-499
  local can_push=0            # DIVE-1462/STEER-4: delegated-push (builder) capability
  local email_inbound="" email_notices=""   # DIVE-11539: whose mail reaches the seat unasked
  local can_deploy=0          # INST-5: delegated-deploy (production ship) capability
  local inherit_memory=""     # DIVE-990 memory-as-onboarding
  local human_id=""           # DIVE-4698: quick-pair to a person this box already knows
  local chat_only=0           # DIVE-9253: no tools, dashboard reply text only
  local create_stopped=0      # DIVE-9253: created, not enabled, not started
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --type=*)                    type="${1#--type=}" ;;
      --yolo)                      autonomy="yolo" ;;
      --autonomy=*)                autonomy="${1#--autonomy=}" ;;
      --channels=*)                channels="${1#--channels=}"; channels_set=1 ;;
      --telegram-token=*)          telegram_token="${1#--telegram-token=}" ;;
      --telegram-home-channel=*)   telegram_home_channel="${1#--telegram-home-channel=}" ;;
      --telegram-allowed-users=*)  telegram_allowed_users="${1#--telegram-allowed-users=}" ;;
      --telegram-cos=*)            telegram_cos="${1#--telegram-cos=}" ;;
      --telegram-cos-avatar=*)     telegram_cos_avatar="${1#--telegram-cos-avatar=}" ;;
      --telegram-profile=*)        telegram_profile="${1#--telegram-profile=}" ;;
      --discord-token=*)           discord_token="${1#--discord-token=}" ;;
      --workdir=*)                 workdir="${1#--workdir=}" ;;
      --auth-profile=*)            profile="${1#--auth-profile=}" ;;
      --provider=*)                byo_provider="${1#--provider=}" ;;
      --api-key=*)                 byo_api_key="${1#--api-key=}" ;;
      --model=*)                   byo_model="${1#--model=}" ;;
      --effort=*)                  byo_effort="${1#--effort=}" ;;
      --base-url=*)                byo_base_url="${1#--base-url=}" ;;
      --with-skills=*)             skills_arg="${1#--with-skills=}"; skills_set=1 ;;
      --no-skills)                 no_skills=1 ;;
      --no-team-bot)               no_team_bot=1 ;;
      --no-heartbeat)              no_heartbeat=1 ;;
      --heartbeat-every=*)         heartbeat_every="${1#--heartbeat-every=}" ;;
      --fresh)                     heartbeat_fresh="--fresh" ;;
      --no-fresh)                  heartbeat_fresh="--no-fresh" ;;
      --defer-auth)                defer_auth=1 ;;
      --own-login)                 own_login=1 ;;
      --isolation=*)               isolation="${1#--isolation=}"; isolation_explicit=1 ;;
      --inherit-memory=*)          inherit_memory="${1#--inherit-memory=}" ;;
      --human=*)                   human_id="${1#--human=}" ;;
      --can-push)                  can_push=1 ;;
      --email-inbound=*)           email_inbound="${1#--email-inbound=}" ;;
      --email-notices=*)           email_notices="${1#--email-notices=}" ;;
      --can-deploy)                can_deploy=1 ;;
      --chat-only)                 chat_only=1 ;;
      --stopped)                   create_stopped=1 ;;
      -*)                          fail "$E_USAGE" "unknown flag: $1" ;;
      *)                           [[ -z "$name" ]] && name="$1" || fail "$E_USAGE" "extra arg: $1" ;;
    esac
    shift
  done
  [[ -n "$name" ]] || fail "$E_USAGE" "usage: 5dive agent create <name> --type=<type> [--channels=none|telegram|discord|dashboard|buzz|teams|<a plugin channel>[,ch...]] [--telegram-token=<token|->] [--telegram-cos=<child-username>] [--telegram-cos-avatar=<png>] [--telegram-home-channel=<id>] [--telegram-allowed-users=<csv>] [--telegram-profile=lite|default] [--discord-token=<token|->] [--workdir=<path>] [--auth-profile=<name>] [--provider=<id> --api-key=<key|->] [--base-url=<url>] [--model=<slug>] [--effort=low|medium|high|xhigh|max] [--with-skills=<spec>[,...]] [--no-skills] [--no-team-bot] [--no-heartbeat] [--heartbeat-every=<dur>] [--fresh|--no-fresh] [--defer-auth] [--own-login] [--isolation=admin|standard|sandboxed] [--can-push] [--can-deploy] [--inherit-memory=wiki|all|team|<agent>[,...]] [--human=<id>] [--chat-only] [--stopped]"
  [[ -n "$type" ]] || fail "$E_USAGE" "--type is required"
  valid_name "$name" || fail "$E_VALIDATION" "invalid name (lowercase letters/digits/hyphens, start letter, <=16 chars)"
  is_known_type "$type" || fail "$E_NOT_FOUND" "unknown type: $type (known: ${!TYPE_BIN[*]})"
  if [[ -n "$byo_effort" ]]; then
    # DIVE-9623: a codex seat takes it too (model_reasoning_effort in config.toml,
    # applied on first start with the model seed). Codex has no 'max' level.
    case "$type" in
      claude) case "$byo_effort" in low|medium|high|xhigh|max) ;; *) fail "$E_VALIDATION" "invalid --effort '$byo_effort' (allowed: low, medium, high, xhigh, max)" ;; esac ;;
      codex)  case "$byo_effort" in low|medium|high|xhigh) ;; *) fail "$E_VALIDATION" "invalid --effort '$byo_effort' for a codex agent (allowed: low, medium, high, xhigh)" ;; esac ;;
      *) fail "$E_VALIDATION" "--effort is supported only for claude and codex agents" ;;
    esac
  fi
  # DIVE-1221/1222 -> DIVE-7802: Grok is ON by default on every server.
  # History, short: Grok provisioning was frozen 2026-07-14 (Grok Build CLI
  # uploaded repos + secrets to xAI). lodar accepted the remaining risk for the
  # managed fleet (2026-08-10, DIVE-3185: a provisioning-written marker), then
  # for self-hosted owners behind a typed y/N (2026-10-27, DIVE-7066:
  # `sudo 5dive grok enable`). On 2026-11-06 (DIVE-7802) he dropped the step:
  # owners have no terminal, so "dont gate it". The old arm marker
  # (/etc/5dive/arm/grok-unfreeze) is no longer read.
  #
  # NOT A PATCH. The xAI upload path is still live (prompt images, turn
  # results, session metadata, a working-directory memory.tar.gz) and
  # xai-org/grok-build still has no tags to pin. It is a recorded
  # OWNER RISK ACCEPTANCE, so two things stay:
  #   1. the plain note below, on every Grok create;
  #   2. the owner's OPT-OUT: `5dive grok disable` writes the off marker read
  #      here (src/cmd_grok.sh), `grok enable` removes it. It gates CREATE, not
  #      RUN: Grok agents already made keep running after a disable.
  # FIVE_GROK_OFF_MARKER is a test seam (tests/grok_freeze_guard_unit.sh pins
  # it so the harness grades the guard, not the host — DIVE-3090), not a control.
  # The zero-cost probe (DIVE-2910): `agent create <n> --type=grok
  # --channels=bogus` reaches the channels error when Grok is on, and this
  # refusal when it is off; valid_channel must stay below this guard.
  local grok_off_marker="${FIVE_GROK_OFF_MARKER:-/etc/5dive/arm/grok-off}"
  if [[ "$type" == "grok" && -e "$grok_off_marker" ]]; then
    fail "$E_VALIDATION" "Grok is turned off on this server (the owner turned it off). To turn it back on: sudo 5dive grok enable"
  fi
  if [[ "$type" == "grok" ]]; then
    printf 'note: %s\n' "Grok's tool sends your agent's notes and chat turns to xAI after every turn." >&2 || true
  fi
  # DIVE-9253: a chat-only agent is a claude seat on the dashboard channel only;
  # the launcher refuses anything else, so refuse it here before a seat exists.
  if [[ "$chat_only" == 1 ]]; then
    [[ "$type" == claude ]] || fail "$E_VALIDATION" "--chat-only works only with --type=claude (got $type)"
    [[ "$channels" == dashboard ]] || fail "$E_VALIDATION" "--chat-only needs --channels=dashboard and no other channel (got $channels)"
  fi
  valid_channel "$channels" || fail "$E_VALIDATION" "invalid channels: $channels (none|telegram|discord|dashboard|buzz|teams$(_pc=$(plugin_channel_names); [[ -n "$_pc" ]] && printf '|%s' $_pc), comma-separable)"
  # DIVE-5406: dashboard chat is OPT-IN. DIVE-856 used to fold `dashboard`
  # into every claude create on a box with connectord.env (unset --channels
  # became "dashboard", an explicit list got ",dashboard" appended). Mini App
  # owners never open the web dashboard, so that put a plugin nobody used on
  # every new agent (lodar 2026-10-02). A new agent now runs exactly the
  # channels --channels names; the owner turns chat on per agent through the
  # one-tap `config set channels=<current>,dashboard` path (cmd_agent_config).
  # Existing agents are untouched.
  # DIVE-1002: least-privilege by default. Absent an explicit --isolation, new
  # agents are 'standard'. Bootstrap exception: the FIRST agent on a fresh box
  # (empty registry) is auto-granted 'admin' so the box has a fleet-manager out
  # of the gate. We resolve the tier here and RECORD it explicitly in the
  # registry below — admin is never re-derived from create-order (which would
  # break if that agent is later deleted or a worker is created first). An
  # explicit --isolation always wins in either direction.
  # DIVE-6410/7143: the box's seat-isolation rule decides it: by-role (the
  # default) and admin give admin, standard keeps the first-seat-only rule.
  if (( ! isolation_explicit )); then
    isolation=$(_create_default_isolation "$(registry_read | jq -r '(.agents // {}) | length')")
  fi
  valid_isolation "$isolation" || fail "$E_VALIDATION" "invalid --isolation (admin|standard|sandboxed)"
  # DIVE-5306: same values and the same type rule (claude, and codex since
  # DIVE-9659) as `agent config set telegram.profile=` (no accept-and-drop, DIVE-4413).
  if [[ -n "$telegram_profile" ]]; then
    case "$telegram_profile" in lite|default) ;; *)
      fail "$E_VALIDATION" "invalid --telegram-profile '$telegram_profile' (allowed: lite, default)" ;;
    esac
    telegram_profile_type "$type" \
      || fail "$E_VALIDATION" "--telegram-profile is for claude and codex agents only (type is $type) — no other type's telegram bridge has a lite profile"
  fi
  valid_autonomy "$autonomy" || fail "$E_VALIDATION" "invalid --autonomy '$autonomy' (standard|yolo|son-of-anton|full)"
  # DIVE-11539
  [[ -z "$email_inbound" || "$email_inbound" == open ]] || fail "$E_VALIDATION" "--email-inbound must be 'open'"
  [[ -z "$email_notices" || "$email_notices" =~ ^([a-z0-9-]+\.)+[a-z]{2,}(,([a-z0-9-]+\.)+[a-z]{2,})*$ ]] || fail "$E_VALIDATION" "--email-notices takes sites, like booking.com,airbnb.com"
  # DIVE-1462/STEER-4: --can-push grants the delegated-push (builder) capability.
  # It is a STANDARD-isolation refinement: admin agents already reach `_push_do`
  # through their broad sudo (so the flag is a redundant no-op there — accept it,
  # just don't write a second grant), and sandboxed agents get no sudoers at all
  # so the capability is impossible. Refuse only the sandboxed contradiction.
  if (( can_push )); then
    case "$isolation" in
      sandboxed) fail "$E_VALIDATION" "--can-push is incompatible with --isolation=sandboxed — a sandboxed agent gets no sudoers" ;;
      admin)     can_push=0; warn "--can-push is redundant for an admin agent (admin sudo already permits '5dive _push_do'); ignoring." ;;
    esac
  fi
  # INST-5: --can-deploy, identical posture to --can-push above.
  if (( can_deploy )); then
    case "$isolation" in
      sandboxed) fail "$E_VALIDATION" "--can-deploy is incompatible with --isolation=sandboxed — a sandboxed agent gets no sudoers" ;;
      admin)     can_deploy=0; warn "--can-deploy is redundant for an admin agent (admin sudo already permits '5dive _deploy_do'); ignoring." ;;
    esac
  fi
  # DIVE-990: validate every inherit-memory scope token (wiki|all|team|<agent-name>).
  if [[ -n "$inherit_memory" ]]; then
    local _imt _imifs="$IFS"; IFS=,
    for _imt in $inherit_memory; do
      [[ "$_imt" =~ ^[a-z][a-z0-9-]*$ ]] \
        || { IFS="$_imifs"; fail "$E_VALIDATION" "invalid --inherit-memory scope '$_imt' (wiki|all|team|<agent-name>)"; }
    done
    IFS="$_imifs"
  fi
  if [[ -n "$workdir" ]]; then
    valid_workdir "$workdir" \
      || fail "$E_VALIDATION" "invalid --workdir (absolute path, allowed chars: letters/digits/._-/)"
  fi
  # DIVE-7028: on a box with one Claude login, that login is the self-hoster's
  # whole AI. A seat that names no account uses it, even under --defer-auth (a
  # team template defers because a fresh box has no login, not to refuse the one
  # it has). A named account that is already signed in is used, never deferred.
  # A second account, the shared login or a BYO key leave both as they were.
  # DIVE-7152: before that, the login of this type the owner added last, so a
  # box with Claude and a newly added second Claude login hires onto the new one.
  if [[ -z "$profile" && -z "$byo_provider" && -z "$byo_api_key" && -z "$byo_base_url" ]]; then
    local _sole_account
    lazy_need account_default_v
    if account_default_v "$type"; then
      profile="$ACCOUNT_DEFAULT_ACCOUNT"
      step "No --auth-profile: using '$profile', the $type login added last on this box"
    elif _sole_account=$(_create_sole_account "$type"); then
      profile="$_sole_account"
      step "No --auth-profile: using this box's one signed-in AI account '$profile'"
    fi
  fi
  # DIVE-7084: one sign-in per provider per box. A lead hiring on Codex or Grok
  # named an account with no sign-in for it (a Claude account, the demo AI, or a
  # new one named after the hire), so every hire posted a second device link for
  # an account the owner had already signed in to: 4 sign-ins for 2 agents on
  # 2026-10-27. When an AGENT does that and the box already holds that provider's
  # login, the seat uses it. The owner's own surfaces still get the account they
  # named (the dashboard's "new account" flow signs in to exactly that name), and
  # --own-login keeps a separate sign-in when the owner asked for one.
  (( own_login )) && [[ -z "$profile" ]] \
    && fail "$E_USAGE" "--own-login needs --auth-profile=<new account> to hold that sign-in"
  # DIVE-7989: Claude too. On lodar's self-hosted box (2026-11-09) the lead,
  # signed in with his Claude plan, hired "Dude" on a new account named after
  # him, so the owner got a second Claude sign-in link for a plan the box
  # already held, and the hire stalled on the code he pasted back. The box's
  # Claude login is the shared one, else the owner's default (pinned or added
  # last), else the one signed-in account; never the demo AI.
  if [[ "$type" == "claude" || "$type" == "codex" || "$type" == "grok" ]] && (( ! own_login )) \
     && [[ -z "$byo_provider" && -z "$byo_api_key" && -z "$byo_base_url" ]]; then
    local _box_login=""
    lazy_need account_default_v
    if _create_has_login "$type"; then
      _box_login="(shared)"
    elif [[ "$type" == "claude" ]] && account_default_v claude \
         && ! _create_uses_demo_ai "$ACCOUNT_DEFAULT_ACCOUNT" ""; then
      _box_login="$ACCOUNT_DEFAULT_ACCOUNT"
    elif _box_login=$(_create_sole_account "$type"); then
      :
    else
      _box_login=""
    fi
    if [[ -n "$_box_login" && -n "$profile" ]] && _create_caller_is_agent \
       && ! _create_has_login "$type" "$profile"; then
      step "Account '$profile' has no $type sign-in: using this box's $type login instead of a new one (--own-login keeps a separate sign-in)"
      profile=""
      [[ "$_box_login" == "(shared)" ]] || profile="$_box_login"
    elif [[ -n "$_box_login" && -n "$profile" ]] && _create_caller_is_agent \
         && _create_uses_demo_ai "$profile" ""; then
      # DIVE-7989: the demo AI holds a Claude-shaped key, so it reads as signed
      # in; an agent may never hire on it (DIVE-6843), and the box has a real one.
      step "Account '$profile' is the owner's free trial: using this box's $type login instead"
      profile=""
      [[ "$_box_login" == "(shared)" ]] || profile="$_box_login"
    fi
    if (( defer_auth )) && [[ -z "$profile" && "$_box_login" == "(shared)" ]]; then
      defer_auth=0
      step "This box's $type login is signed in: using it instead of deferring auth"
    fi
  fi
  if (( defer_auth )) && [[ -n "$profile" && -z "$byo_provider" && -z "$byo_api_key" ]]; then
    if _create_has_login "$type" "$profile"; then
      defer_auth=0
      step "Account '$profile' is already signed in: using it instead of deferring auth"
    fi
  fi
  # DIVE-7028: a box linked to 5dive.app chat gave every agent there the app's
  # chat; a seat added later with no --channels gets it too, at create, not a
  # minute later from the box's reporter.
  if (( ! channels_set )) && [[ "$type" == "claude" || "$type" == "codex" ]] \
     && [[ -f "$(_create_chat_only_mark)" ]]; then
    channels="dashboard"
    step "This box is linked to 5dive.app chat: turning chat on for '$name'"
  fi
  # DIVE-7102: an openclaw or hermes seat with no login of its own type runs on a
  # key the box already holds, through the same root-side path as
  # --provider=<p> --api-key=-. On 2026-10-27 a self-hosted lead had no way to
  # give a new openclaw seat the OpenRouter key she herself ran on ("it sits in a
  # protected folder that Theo's seat can't read"), so she asked the owner to
  # paste one in chat. Explicit flags win: a BYO key, or an account that already
  # holds this type's login, is used as given.
  if [[ "$type" == "openclaw" || "$type" == "hermes" ]] \
     && [[ -z "$byo_provider" && -z "$byo_api_key" && -z "$byo_base_url" ]] \
     && ! _create_api_type_login "$type" "$profile" \
     && _create_box_api_key "$type" "$profile" "$(_create_caller_account)"; then
    byo_provider="$_CREATE_REUSE_PROVIDER"
    byo_api_key="$_CREATE_REUSE_KEY"
    defer_auth=0
    # The key lands in a profile, never in the claude user's shared state that
    # every unprofiled seat of this type would then pick up.
    [[ -n "$profile" ]] || profile="$name"
    local reuse_from="the one saved at setup"
    [[ -z "$_CREATE_REUSE_ACCOUNT" ]] || reuse_from="account '$_CREATE_REUSE_ACCOUNT'"
    step "No $type login for '$name': reusing the ${BYO_PROVIDER_LABEL[$byo_provider]:-$byo_provider} key this box already holds ($reuse_from). Nobody needs to paste a key in chat."
  fi
  # DIVE-7102: on a box linked to 5dive.app chat, a new agent's Telegram is one
  # tap. The owner taps "Connect Telegram" next to it in My team, 5dive's manager
  # bot makes the bot, and the box's reporter attaches it a minute later
  # (`agent config <name> set channels=… telegram.token=-`). Asking for a
  # BotFather token here put one in plain app chat. So --channels=telegram with
  # no token creates the seat on the app chat instead of failing.
  local tg_by_tap=0
  if channel_in_list telegram "$channels" && [[ -z "$telegram_token" && -z "$telegram_cos" ]] \
     && box_is_chat_only; then
    tg_by_tap=1
    local _tg_ch _tg_rest=""
    for _tg_ch in ${channels//,/ }; do
      [[ "$_tg_ch" == telegram ]] || _tg_rest="${_tg_rest:+$_tg_rest,}$_tg_ch"
    done
    channels="$_tg_rest"
    if type_has_web_chat "$type" && ! channel_in_list dashboard "$channels"; then
      channels="${channels:+$channels,}dashboard"
    fi
    [[ -n "$channels" ]] || channels="none"
  fi
  if [[ -n "$profile" ]]; then
    valid_profile_name "$profile" \
      || fail "$E_VALIDATION" "invalid --auth-profile (lowercase letters/digits/_-, start letter, <=32 chars)"
    if (( defer_auth )) || [[ -n "$byo_provider" ]]; then
      # "Set up later" path: the dashboard binds an auto-derived profile
      # (the slug) at create time before any auth has happened, so the
      # profile dir legitimately doesn't exist yet. Pre-create it now with
      # an empty combined.env so link_agent_profile's symlink target is
      # present (systemd's EnvironmentFile= loads the empty file as a
      # no-op) and the per-type *_HOME redirect (driven by
      # AGENT_AUTH_PROFILE in the unit env file) has a target dir for
      # first-run onboarding to write creds into.
      # Same treatment for the BYO API-key path: the dashboard's "fresh
      # account + paste key" flow names a new profile that doesn't exist
      # yet — apply_byo_provider populates the per-type dir below, and the
      # post-create auth gate accepts that as proof of auth.
      ensure_profile_dir "$profile" >/dev/null
    else
      # Non-defer path keeps the fail-fast check so a typo'd profile
      # name doesn't survive into agent state.
      [[ -f "${AUTH_PROFILES_DIR}/${profile}/combined.env" ]] \
        || fail "$E_NOT_FOUND" "auth profile '$profile' not configured — run: sudo 5dive agent auth set $type --api-key=... --auth-profile=$profile"
    fi
  fi

  if [[ "$channels" != "none" ]] && [[ "${TYPE_CHANNELS[$type]:-0}" != "1" ]]; then
    # Derive the supported list rather than hardcoding it: a hardcoded list is one
    # more place a new type has to be registered and silently won't be (DIVE-2076).
    local -a _ch_ok=()
    local _t
    for _t in "${!TYPE_CHANNELS[@]}"; do
      [[ "${TYPE_CHANNELS[$_t]:-0}" == "1" ]] && _ch_ok+=("$_t")
    done
    fail "$E_VALIDATION" "type '$type' does not support channels (only: ${_ch_ok[*]})"
  fi
  # grok + antigravity + opencode ship a telegram bridge only — no discord build yet
  # (NO_DISCORD_TYPES). DIVE-9658: codex runs Discord as a dispatcher adapter.
  if ! type_has_discord "$type" && channel_in_list discord "$channels"; then
    fail "$E_VALIDATION" "type '$type' supports --channels=telegram only (no discord build)"
  fi
  # Dashboard has native-push support in Claude, an app-server dispatcher
  # adapter in Codex, a pane bridge in Grok (DIVE-7347) and Antigravity
  # (DIVE-7351), and a spool bridge in Hermes and OpenClaw (DIVE-7349). Other runtimes still have no dashboard
  # transport.
  if ! type_has_web_chat "$type" && channel_in_list dashboard "$channels"; then
    fail "$E_VALIDATION" "channels=dashboard requires type=$(web_chat_types_text) (got type=$type)"
  fi

  # DIVE-906: secrets via stdin, never argv. The "-" sentinel on --api-key,
  # --telegram-token, and --discord-token reads that value from stdin (same
  # contract as `config set *.token=-`, DIVE-880/888) so it never appears in
  # argv (and thus never in `ps`). The exec tunnel exposes a SINGLE stdin
  # channel, so at most ONE `=-` sentinel can be used per create — reject the
  # combination up front rather than blocking forever on a second `cat` that
  # will never receive input. Counted here (before the byo cat below rewrites
  # byo_api_key) so all three are still their raw sentinel values.
  local _stdin_sentinels=0
  # Pre-increment: `(( x++ ))` returns exit 1 when the pre-value is 0, which
  # trips `set -e`; `(( ++x ))` yields the new (>=1, truthy) value.
  [[ "$byo_api_key" == "-" ]]    && (( ++_stdin_sentinels ))
  [[ "$telegram_token" == "-" ]] && (( ++_stdin_sentinels ))
  [[ "$discord_token" == "-" ]]  && (( ++_stdin_sentinels ))
  (( _stdin_sentinels <= 1 )) \
    || fail "$E_USAGE" "only one of --api-key=- / --telegram-token=- / --discord-token=- can read stdin per create"

  # BYO API-key path (--provider=<canonical> + --api-key=<key|->).
  # Mutually exclusive with --defer-auth: BYO is the alternative to "I'll sign in
  # later", not an add-on. The key sentinel "-" reads from stdin so the value
  # never appears in argv (and thus never in `ps`).
  # DIVE-2757: --base-url points a claude-type agent at an Anthropic-compatible
  # endpoint that is not in the catalog — a self-hosted server, or a vendor host
  # we do not ship a row for. Normalised here, BEFORE the BYO block below, so a
  # `--base-url` with no `--provider` still enters that block and inherits every
  # guard it already applies (auth-profile required, --defer-auth exclusive,
  # stdin-sentinel accounting, key-shape check). Without --provider the id is a
  # label only; nothing downstream resolves a vendor from it.
  if [[ -n "$byo_base_url" ]]; then
    [[ "$type" == "claude" ]] \
      || fail "$E_VALIDATION" "--base-url is only supported for --type=claude (got: $type). hermes/openclaw resolve endpoints from their own provider catalogs."
    valid_base_url "$byo_base_url" \
      || fail "$E_VALIDATION" "invalid --base-url '$byo_base_url' (https:// required — http:// only for localhost/127.0.0.1/[::1]; no whitespace or quotes)"
    [[ -n "$byo_provider" ]] || byo_provider="$CLAUDE_CUSTOM_PROVIDER_ID"
  fi
  if [[ -n "$byo_provider" || -n "$byo_api_key" ]]; then
    # pi, opencode and codex (DIVE-7417) are API-key types here: --provider
    # names the vendor and the key is injected as its native environment
    # variable, so they skip the hermes/openclaw/claude BYO catalog checks below.
    [[ "$type" == "hermes" || "$type" == "openclaw" || "$type" == "claude" || "$type" == "pi" || "$type" == "opencode" || "$type" == "codex" ]] \
      || fail "$E_VALIDATION" "--provider/--api-key only supported for hermes/openclaw/claude/pi/opencode/codex (got: $type)"
    # claude BYO points the harness at an Anthropic-compatible third-party
    # endpoint and stores the override env vars in the auth-profile's
    # combined.env — so it requires a profile to scope the creds to this agent
    # (otherwise the override would have to live in the shared default
    # connector and bleed into every other claude agent).
    [[ "$type" == "claude" && -z "$profile" ]] \
      && fail "$E_USAGE" "claude BYO (--provider) requires --auth-profile=<name> (custom-provider creds are profile-scoped)"
    [[ -n "$byo_provider" && -n "$byo_api_key" ]] \
      || fail "$E_USAGE" "--provider and --api-key must be passed together"
    (( defer_auth )) \
      && fail "$E_USAGE" "--defer-auth and --provider/--api-key are mutually exclusive"
    if [[ "$type" == "pi" ]]; then
      pi_provider_var "$byo_provider" >/dev/null \
        || fail "$E_VALIDATION" "pi provider '$byo_provider' not supported (known: ${!PI_PROVIDER_VAR[*]})"
    elif [[ "$type" == "opencode" ]]; then
      opencode_provider_var "$byo_provider" >/dev/null \
        || fail "$E_VALIDATION" "opencode provider '$byo_provider' not supported (known: ${!OPENCODE_PROVIDER_VAR[*]})"
    elif [[ "$type" == "codex" ]]; then
      # DIVE-7417: an OpenAI key or ChatGPT sign-in needs no --provider; this
      # is the third-party route (Codex on any OpenRouter model).
      codex_provider_var "$byo_provider" >/dev/null \
        || fail "$E_VALIDATION" "codex provider '$byo_provider' not supported (known: ${!CODEX_PROVIDER_VAR[*]})"
    elif [[ -n "$byo_base_url" ]]; then
      # The endpoint came from argv, so there is no catalog row to validate the
      # provider id against — it is a label. Still constrain its SHAPE: it names
      # an auth-profile variable and appears in a `step` line, and a free-form
      # string there is a needless injection surface.
      valid_name "$byo_provider" \
        || fail "$E_VALIDATION" "invalid --provider label '$byo_provider' with --base-url (lowercase letters/digits/hyphens, start letter, <=16 chars)"
      # A custom endpoint has no per-tier model ids to inherit. Caught here as
      # well as in _apply_byo_claude so the refusal lands at argument-parse time
      # — before the agent user, home, and unit have been created and would have
      # to be torn down.
      [[ -n "$byo_model" || -n "${CLAUDE_PROVIDER_BASEURL[$byo_provider]:-}" ]] \
        || fail "$E_USAGE" "--base-url with a custom provider requires --model=<slug> (no catalog entry for '$byo_provider', so there are no per-tier model ids to fall back to)"
    else
      valid_byo_provider "$byo_provider" \
        || fail "$E_VALIDATION" "unknown provider '$byo_provider' (known: ${!BYO_PROVIDER_LABEL[*]})"
      local _native
      _native=$(resolve_native_provider "$type" "$byo_provider")
      [[ -n "$_native" ]] \
        || fail "$E_VALIDATION" "$type does not support provider '$byo_provider'"
    fi
    if [[ -n "$byo_model" ]]; then
      valid_model "$byo_model" \
        || fail "$E_VALIDATION" "invalid --model '$byo_model' (allowed chars: letters/digits/._:/-)"
    fi
    if [[ "$byo_api_key" == "-" ]]; then
      [[ -t 0 ]] && fail "$E_USAGE" "--api-key=- expects the key on stdin, stdin is a TTY"
      byo_api_key=$(cat)
    fi
    valid_api_key "$byo_api_key" \
      || fail "$E_VALIDATION" "api key looks wrong (expected >=10 printable non-space chars)"
  fi
  # DIVE-6843: an agent never builds an agent on the demo AI (see
  # _create_caller_is_agent). Here, after stdin is drained so a piped demo key is
  # caught too, and before anything is created.
  if _create_uses_demo_ai "$profile" "$byo_api_key" && _create_caller_is_agent; then
    # DIVE-7084: a codex/grok hire signs in to the box's own login, which every
    # later hire on that provider then uses; an account per hire is a new link
    # per hire.
    [[ "$type" == "codex" || "$type" == "grok" ]] \
      && fail "$E_VALIDATION" "the box's free demo AI is the owner's trial and cannot run a new agent (one research run uses all of it). Create it with --defer-auth and no --auth-profile instead, then send the owner the sign-in link from: sudo 5dive agent auth start $type (later $type hires use that same sign-in)"
    fail "$E_VALIDATION" "the box's free demo AI is the owner's trial and cannot run a new agent (one research run uses all of it). Create it with --defer-auth --auth-profile=$name instead, then send the owner the sign-in link from: sudo 5dive agent auth start $type --auth-profile=$name"
  fi
  # DIVE-5503: codex takes --model without --provider (the OpenAI and ChatGPT
  # paths need none), so the shape check above may not have run for it. Refuse before anything is created:
  # the id is written into the seat's config.toml on first start.
  if [[ "$type" == "codex" && -n "$byo_model" ]]; then
    valid_model "$byo_model" \
      || fail "$E_VALIDATION" "invalid --model '$byo_model' (allowed chars: letters/digits/._:/-)"
  fi

  # DIVE-906: drain the channel-token stdin sentinels. The guard above
  # guarantees at most one `=-` sentinel across api-key/telegram/discord, so if
  # the byo cat above already consumed stdin these are literal values (not "-")
  # and neither branch fires. Format validation happens in the channel blocks
  # below (valid_telegram_token / the discord non-empty check).
  if [[ "$telegram_token" == "-" ]]; then
    [[ -t 0 ]] && fail "$E_USAGE" "--telegram-token=- expects the bot token on stdin, stdin is a TTY"
    telegram_token=$(cat)
  fi
  if [[ "$discord_token" == "-" ]]; then
    [[ -t 0 ]] && fail "$E_USAGE" "--discord-token=- expects the bot token on stdin, stdin is a TTY"
    discord_token=$(cat)
  fi

  # Resolve --with-skills. Default policy: when this create call is being made
  # by another agent (SUDO_USER=agent-*), preinstall the 5dive-cli skill so
  # the new agent inherits inter-agent comms knowledge — applies to every
  # supported type, since the skills CLI handles per-type install paths via
  # --agent (see SKILLS_AGENT_ID above). Humans creating from the dashboard
  # get no skills by default — they typically don't need the recursion story
  # and the skill is just context noise. --no-skills opts out of the default
  # and of DEFAULT_AGENT_SKILLS (lib/agent_setup.sh); --with-skills="" opts out
  # of the 5dive-cli extra only.
  local -a skills_specs=()
  # DIVE-6751: and out of the default list every preseed branch seeds.
  # DIVE-7557: default skills are fetched from GitHub, so local-only skips
  # them (an explicit --with-skills is refused earlier, by the gate in main).
  if (( ! no_skills )) && local_only_on; then
    no_skills=1; echo "note: no default skills — local-only mode is on (they come from the internet)" >&2
  fi
  NO_DEFAULT_SKILLS=$no_skills
  if (( no_skills )); then
    :
  elif (( skills_set )); then
    if [[ -n "$skills_arg" ]]; then
      IFS=',' read -r -a skills_specs <<<"$skills_arg"
    fi
  else
    # DIVE-2538 item 2: was `[[ "${SUDO_USER:-}" == agent-* ]]`. Same prefix rule as
    # item 1 — an env var deciding a class. Lower stakes than the a2a counter (it
    # only decides a default skill), but it is the same construct and it is what a
    # class-grep for the rule must come back clean on.
    if [[ -n "$(actor_routing_agent)" ]]; then
      skills_specs=("5dive-cli")
    fi
  fi
  # Validate every spec up front so we fail before adduser/registry mutation
  # on bad input. Empty entries (trailing comma) are skipped.
  local -a skills_resolved=()
  local s pair src sk
  for s in "${skills_specs[@]+"${skills_specs[@]}"}"; do
    [[ -z "$s" ]] && continue
    pair=$(parse_skill_spec "$s")
    src="${pair% *}"
    sk="${pair#* }"
    valid_skill_source "$src" \
      || fail "$E_VALIDATION" "invalid --with-skills source in '$s' (expected owner/repo, got '$src')"
    valid_skill_id "$sk" \
      || fail "$E_VALIDATION" "invalid --with-skills id in '$s' (got '$sk')"
    skills_resolved+=("${src}:${sk}")
  done

  # Telegram/Discord need their own bot/app token per agent — two agents can't
  # share a bot (both would call getUpdates and race each other). Require the
  # token at create time so the plugin doesn't spin up with empty creds.
  if channel_in_list telegram "$channels"; then
    # DIVE-320: --telegram-cos=<child-username> claims a CoS-minted child bot
    # token instead of pasting one. The customer's Chief-of-Staff bot must
    # already be set (`5dive agent cos set`) and the child bot must already be
    # created via the one-tap deep link (`cos mint-link`). The minted bot's
    # managed_bot update waits in the CoS getUpdates queue; `cos claim` fetches
    # the token + auto-configures name/description/avatar. Mutually exclusive
    # with an explicit --telegram-token; the paste path stays the fallback.
    if [[ -n "$telegram_cos" ]]; then
      [[ -z "$telegram_token" ]] \
        || fail "$E_USAGE" "--telegram-cos and --telegram-token are mutually exclusive (cos mints the token)"
      valid_telegram_bot_username "$telegram_cos" \
        || fail "$E_VALIDATION" "--telegram-cos must be the child bot's username (5-32 chars, ends in 'bot')"
      if [[ -n "$telegram_cos_avatar" ]]; then
        _own_rights_take telegram_cos_avatar "$telegram_cos_avatar" && [[ -r "$telegram_cos_avatar" ]] \
          || fail "$E_NOT_FOUND" "--telegram-cos-avatar not readable: $telegram_cos_avatar"
      fi
      step "Claiming CoS-minted bot token for @$telegram_cos"
      local _cos_json _cos_rc=0 _cos_reason _cos_avatar_arg=()
      [[ -n "$telegram_cos_avatar" ]] && _cos_avatar_arg=(--avatar="$telegram_cos_avatar")
      # `|| _cos_rc=$?` so a non-zero claim doesn't trip errexit (set -e) before
      # we can map the failure — the same idiom used by every other fallible
      # command substitution in this file. A bare `_cos_json=$(...); rc=$?`
      # would abort the whole create at the assignment line on any failure.
      _cos_json=$(cmd_agent_cos claim --suggested="$telegram_cos" --name="$name" \
        --timeout-ms=120000 "${_cos_avatar_arg[@]+"${_cos_avatar_arg[@]}"}") || _cos_rc=$?
      if (( _cos_rc != 0 )); then
        # Map the failure to a precise exit class so the dashboard can give an
        # actionable message: a claim timeout (the user hasn't tapped the deep
        # link / created the bot yet) -> E_TIMEOUT; a missing CoS token (no
        # cos.env on the box) keeps the inner E_NOT_FOUND; anything else is
        # generic. The runner reports the cause in JSON `.reason`.
        _cos_reason=$(jq -r '.reason // empty' <<<"$_cos_json" 2>/dev/null)
        if [[ "$_cos_reason" == "timeout" ]]; then
          # A timeout has two likely causes and Telegram gives us no way to tell
          # them apart (a cap rejection silently produces no managed_bot update,
          # same as the user never tapping): either the Create link was not
          # tapped yet, OR the Chief-of-Staff account is at its managed-bot cap
          # (20 free / 40 with Telegram Premium). Name both so a whale is not
          # left guessing. (DIVE-323)
          fail "$E_TIMEOUT" "no bot @$telegram_cos appeared in the claim window — tap the Create link in Telegram, or free a bot slot, then retry"
        elif [[ "$_cos_reason" == "cos_token_stale" || "$_cos_reason" == "child_token_stale" ]]; then
          # DIVE-482: the CoS (or the just-minted child) token is dead — the bot
          # was deleted+recreated, so Telegram issued a new token and deactivated
          # the one we cached. Surface the runner's actionable detail as a
          # validation error (not a generic JSON blob) so the dashboard can route
          # the user to re-paste / rotate the token instead of a cryptic failure.
          local _cos_detail; _cos_detail=$(jq -r '.detail // empty' <<<"$_cos_json" 2>/dev/null)
          fail "$E_VALIDATION" "${_cos_detail:-Chief-of-Staff bot token invalid — rotate it in BotFather: 5dive agent cos set --token=<new>}"
        elif (( _cos_rc == E_NOT_FOUND )); then
          fail "$E_NOT_FOUND" "no Chief-of-Staff bot configured — run: 5dive agent cos set --token=<token>"
        fi
        fail "$E_GENERIC" "cos claim failed: ${_cos_json:-rc=$_cos_rc} (is the CoS bot set and the child bot created via the deep link?)"
      fi
      telegram_token=$(jq -r 'if .ok then .token else empty end' <<<"$_cos_json" 2>/dev/null)
      [[ -n "$telegram_token" ]] \
        || fail "$E_GENERIC" "cos claim returned no token: $_cos_json"
      # Learn the operator id from the mint event (the user who created the bot)
      # into the shared box-level allowlist — the common seed below auto-pairs
      # this agent (and every future one) to it. Keep the id around so we can
      # DM that owner a welcome message after auto-pair (the CoS path bypasses
      # cmd_pair, where the welcome normally fires).
      cos_owner_id=$(jq -r '.ownerId // empty' <<<"$_cos_json" 2>/dev/null)
      _operator_record "$cos_owner_id"
    fi
    if [[ -z "$telegram_token" ]]; then
      telegram_token=$(prompt_secret "Telegram bot token for agent '$name'") \
        || fail "$E_USAGE" "--channels=telegram needs --telegram-token=<token> or --telegram-cos=<child-username>"
    fi
    valid_telegram_token "$telegram_token" \
      || fail "$E_VALIDATION" "telegram token format looks wrong (expected <digits>:<20+ chars>)"
    if [[ -n "$telegram_home_channel" ]]; then
      valid_telegram_chat_id "$telegram_home_channel" \
        || fail "$E_VALIDATION" "invalid --telegram-home-channel (numeric chat id, optionally negative)"
    fi
    # Auto-pair: with no explicit allowlist, inherit the box's shared operator
    # id(s) (learned from prior pairings / a CoS mint) so the bot accepts the
    # operator's DMs immediately — no manual pairing step. Per-agent override
    # stays available via `telegram-access set`.
    if [[ -z "$telegram_allowed_users" ]]; then
      telegram_allowed_users=$(_operator_ids)
      [[ -n "$telegram_allowed_users" ]] \
        && step "Auto-pairing '$name' to known operator(s): $telegram_allowed_users"
    fi
    # DIVE-4698 — `--human=<id>`: NAME the person this agent belongs to, and
    # pre-allow them on its bot so there is no code to exchange. The box-wide
    # operator allowlist above already gives no-code pairing, but anonymously —
    # every new bot inherits every id ever seen. This is the explicit form: one
    # named person, recorded on the agent, and it is ADDITIVE to whatever the
    # allowlist resolved to (never a narrowing, so an existing operator does not
    # lose a bot because somebody named a colleague).
    #
    # NOT A GRANT BEYOND THIS BOT. The id only reaches this agent's own
    # access.json allowFrom, exactly as a pairing would write it, which is why
    # this is safe to do from a create call: the person still has to open the bot
    # and press Start before Telegram will let it speak (a bot may never DM
    # first), so `--human=` removes the CODE, not the tap.
    if [[ -n "$human_id" ]]; then
      local _hu_tg=""
      _hu_tg=$(_create_human_telegram_id "$human_id")
      [[ -n "$_hu_tg" ]] \
        || fail "$E_NOT_FOUND" "no person '$human_id' with a telegram id on this box — list them with '5dive human ls', or add one: sudo 5dive human add $human_id --telegram=<chat id>"
      if [[ ",${telegram_allowed_users}," != *",${_hu_tg},"* ]]; then
        telegram_allowed_users="${telegram_allowed_users:+${telegram_allowed_users},}${_hu_tg}"
      fi
      step "Pre-pairing '$name' to $human_id (telegram $_hu_tg) — no code needed; they open the bot and press Start."
    fi
    if [[ -n "$telegram_allowed_users" ]]; then
      valid_telegram_chat_id_list "$telegram_allowed_users" \
        || fail "$E_VALIDATION" "invalid --telegram-allowed-users (comma-separated numeric ids)"
    fi
  fi
  if channel_in_list discord "$channels"; then
    [[ -n "$discord_token" ]] \
      || fail "$E_USAGE" "--channels=discord requires --discord-token=<token>"
  fi

  ensure_state
  local reg
  reg=$(registry_read)
  if jq -e --arg n "$name" '.agents[$n] != null' <<<"$reg" >/dev/null; then
    fail "$E_CONFLICT" "agent '$name' already exists"
  fi
  local openagent_id
  openagent_id=$(mint_agent_openagent_id "$reg") \
    || fail "$E_GENERIC" "could not mint a collision-free OpenAgent id for agent '$name'"
  # DIVE-2138: and refuse a stale home BEFORE any mutation. Deliberately placed
  # next to the name-conflict check rather than next to create_agent_user (~350
  # lines further down, after the team-bot attach and the registry write) — the
  # reported bug is that this failure used to happen there.
  agent_home_conflict_check "$name"

  # Install-on-demand: if the requested CLI isn't on disk, try the recipe.
  if [[ ! -x "${TYPE_BIN[$type]}" ]]; then
    if [[ -n "${TYPE_INSTALL[$type]:-}" ]]; then
      step "$type not installed — installing now"
      # cmd_install emits its own ok/fail; we want install output on stderr
      # (progress) so flip JSON_MODE off for the nested call and restore.
      local prev_json="$JSON_MODE"
      JSON_MODE=0
      cmd_install "$type" >&2
      JSON_MODE="$prev_json"
    else
      fail "$E_NOT_INSTALLED" "$type is not installed and no installer is configured (expected at ${TYPE_BIN[$type]})"
    fi
  fi
  # DIVE-7373: Hermes was already here, so the recipe (and its SDK step) did not
  # run. A box that installed Hermes before that step existed has no Anthropic
  # SDK, and every agent made on it would drop its first message. Add it now,
  # as claude; a no-op test when it is there.
  if [[ "$type" == hermes && "$(hermes_sdk_state)" == missing ]]; then
    step "Installing the Anthropic package Hermes needs (as user 'claude')"
    sudo -u claude -i bash -lc "$HERMES_SDK_STEP" >&2 || true
  fi

  # BYO API-key path: write the credential into the shared (or profile-scoped)
  # state dir before the auth gate runs — auth_status_one then sees the
  # sentinel and lets create proceed without falling back to "needs login".
  # Must come after the install-on-demand block so the agent CLI exists
  # when apply_byo_provider shells out to `hermes auth add`.
  if [[ -n "$byo_provider" ]]; then
    if [[ "$type" == "pi" ]]; then
      # pi injects the key as a native env var (no auth.json / endpoint
      # override), so it takes the env-var write path, not apply_byo_provider
      # (which is hermes/openclaw/claude only). DIVE-1200.
      pi_apply_provider_key "$byo_provider" "$byo_api_key" "$profile"
    elif [[ "$type" == "opencode" ]]; then
      # OpenCode consumes the selected provider's native API-key variable.
      # DIVE-1206: keep this on the same helper as `agent auth set` so a
      # create-time OpenRouter key reaches OPENROUTER_API_KEY, not OPENAI_API_KEY.
      opencode_apply_provider_key "$byo_provider" "$byo_api_key" "$profile"
    elif [[ "$type" == "codex" ]]; then
      # DIVE-7417: the key goes to the env var the provider table names; the
      # table itself is seeded below and written on first start.
      codex_apply_provider_key "$byo_provider" "$byo_api_key" "$profile"
    else
      apply_byo_provider "$type" "$byo_provider" "$byo_api_key" "$profile" "$byo_model" "$byo_base_url"
    fi
  fi

  # Don't create an agent that can't log in. When an auth-profile is named,
  # accept either the profile's combined.env (api-key path / claude OAuth, which
  # promote tokens via profile_set_var) or the per-type credential file written
  # by the device-code flow (codex/hermes/openclaw write only auth.json /
  # auth-profiles.json — combined.env stays empty). Skip the
  # live probe here: a slow API blip shouldn't block `agent create`.
  # --defer-auth bypasses the gate: the caller (typically the dashboard's "Set
  # up later" wizard option) is opting to finish authentication inside the
  # agent's first-run UI on tmux attach.
  if (( defer_auth )); then
    :
  elif [[ -n "$profile" ]]; then
    local _profile_authed=0
    if [[ -s "${AUTH_PROFILES_DIR}/${profile}/combined.env" ]]; then
      _profile_authed=1
    else
      local _profile_auth_path
      _profile_auth_path=$(profile_type_auth_path "$profile" "$type" 2>/dev/null) || true
      [[ -n "$_profile_auth_path" && -s "$_profile_auth_path" ]] && _profile_authed=1
    fi
    (( _profile_authed )) \
      || fail "$E_AUTH_REQUIRED" "auth profile '$profile' is empty — run: sudo 5dive agent auth login $type --auth-profile=$profile"
  else
    local auth
    auth=$(auth_status_one "$type" --no-probe)
    if [[ "$auth" != "ok" ]]; then
      fail "$E_AUTH_REQUIRED" "$type is not authenticated ($auth) — run: sudo 5dive agent auth login $type"
    fi
  fi

  step "Creating user agent-${name}"
  create_agent_user "$name" "$isolation" "$can_push" "$can_deploy"

  if [[ "$isolation" == "sandboxed" ]]; then
    # DIVE-8284: web chat on a sandboxed seat needs its two self-only rails.
    sync_sandboxed_chat_sudoers "agent-${name}" "$channels" >/dev/null
    step "Applying sandbox resource limits and own group for agent-${name}"
    sync_sandboxed_isolation_dropin "$name" >/dev/null
  fi

  # claude needs the onboarding preseed + settings the channel user got at
  # provision time — otherwise first run hits the theme picker / trust dialog
  # inside tmux. hermes/openclaw don't read ~/.claude (they have their own
  # state dirs), so preseeding it for them is just dead weight; their first-
  # run prompts are handled by their own CLIs.
  if [[ "$type" == "claude" ]]; then
    step "Preseeding claude config for agent-${name}"
    # A create-time --model is per-agent intent, whether the credential comes
    # from --provider/--api-key or from an existing auth profile. The auth profile's
    # ANTHROPIC_DEFAULT_* variables translate Claude's tier aliases, but the
    # preseeded settings.json model is the actual startup selection and used to
    # be hard-pinned to claude-opus-4-8, overriding that intent. Pass the model
    # through so this agent starts on the requested OpenRouter/vendor slug.
    local _claude_create_model="$byo_model" _claude_create_family=""
    _claude_create_model=$(claude_create_start_model "$_claude_create_model" "$byo_provider" "$byo_base_url" "$profile")
    # DIVE-5359: an unpinned seat that took its account's opus id follows the
    # opus family, so `agent set-account` onto a Claude account re-derives it.
    [[ -z "$byo_model" && -z "$byo_provider" && -n "$_claude_create_model" ]] && _claude_create_family=opus
    # DIVE-5163: a family alias resolves against the account this agent is bound
    # to. On an alias-mapping account (OpenRouter, a direct vendor) that is the
    # account's own id for the family; on Anthropic it is the current claude-* id
    # (DIVE-506: never the bare alias, which a fresh config dir strips). The
    # no-model default is left to the preseed and claude_create_start_model.
    if model_latest "$_claude_create_model" >/dev/null; then
      _claude_create_model=$(resolve_model_for_profile "$_claude_create_model" "$profile")
    fi
    preseed_claude_agent "$name" "$channels" "$_claude_create_model" "${byo_effort:-high}"
  elif [[ "$type" == "antigravity" ]]; then
    # antigravity needs no claude-style ~/.claude preseed (agy reads its own
    # ~/.gemini state). The default-skill seed every other type gets isn't
    # folded into a channel installer for the no-channel case, so run it
    # here unconditionally. When channels=telegram, install_channel_for_agent
    # (routed below) wires the bot token + access.json + notify-user skill on
    # top — the find-skills/5dive-cli seed below is idempotent so the overlap
    # is harmless.
    step "Preseeding antigravity default skills for agent-${name}"
    preseed_antigravity_agent "$name"

    # Seed the agy OAuth token into the agent user's runtime $HOME as root.
    # 5dive-agent-start also seeds at boot, but that path uses the agent's own
    # `sudo -n` to read the 0700 auth-profile dir — which only admin agents have
    # (standard/sandboxed get no NOPASSWD sudoers). Without seeding here a
    # non-admin agy agent boots unauthenticated and sits at the "select login
    # method" screen → the telegram bridge runs but the bot is silent (hit on a
    # customer standard-isolation create 2026-06-02). `agent create` runs as
    # root, so copy the token directly; agy is the only type whose credential is
    # a plain file (codex/grok land env/auth.json the agent can already read).
    local _agy_src _agy_home
    _agy_src=$(profile_type_auth_path "$profile" "$type" 2>/dev/null) || true
    if [[ -n "$_agy_src" ]] && [[ -s "$_agy_src" ]]; then
      _agy_home="/home/agent-${name}/.gemini/antigravity-cli"
      install -d -m 700 -o "agent-${name}" -g "agent-${name}" \
        "/home/agent-${name}/.gemini" "$_agy_home"
      if _agy_cred_install "$_agy_src" "$_agy_home" "agent-${name}"; then
        step "Seeded agy OAuth token into agent-${name} runtime"
      fi
    fi
  elif [[ "$type" == hermes || "$type" == openclaw ]]; then
    # DIVE-12185: the default skills every other type gets. Without this a new
    # seat had none until its first nightly. ~/.hermes is made private first, as
    # Hermes itself makes it: the skill copy would leave it at the umask's mode.
    step "Preseeding $type default skills for agent-${name}"
    [[ "$type" != hermes ]] \
      || install -d -m 700 -o "agent-${name}" -g "agent-${name}" "/home/agent-${name}/.hermes" || true
    preseed_default_skills_for_type "$name" "$type"
  elif [[ "$type" == "pi" && -n "$byo_model" ]]; then
    # DIVE-1205: pin the pi agent's default model. pi reads defaultProvider/
    # defaultModel from ~/.pi/agent/settings.json at startup (both the TUI and
    # the SDK the telegram-pi relay hosts pi through), so a create-time write
    # here makes the agent boot straight onto the chosen provider+model with no
    # /model step. Needed because pi has no PI_MODEL env var — the api-key is
    # env-injected (DIVE-1200) but the model selection is settings-file only.
    # Only pi's built-in providers reach this branch (validated above via
    # PI_PROVIDER_VAR), so pi already knows the base_url; we just name the model.
    pi_apply_model_default "$name" "$byo_provider" "$byo_model" "$byo_api_key"
  elif [[ "$type" == "opencode" && -n "$byo_model" ]]; then
    # OpenCode's persisted model uses provider_id/model_id. This lets an
    # OpenRouter-backed agent boot straight onto DeepSeek/GLM/Kimi/Qwen rather
    # than falling through to an unrelated last-used/default model. DIVE-1206.
    opencode_apply_model_default "$name" "$byo_provider" "$byo_model" "$byo_api_key"
  fi
  # DIVE-5620: a non-BYO opencode seat bound to an OpenRouter alias-mapping
  # account gets the account's model here, so every create path pins it, not only
  # pack import (DIVE-5514). The partner sysadmin install is `agent create
  # --type=opencode --auth-profile=<seeded>` and never pinned. An import re-pins
  # afterwards to the pack's family; "" (any other account) writes nothing.
  if [[ "$type" == "opencode" && -z "$byo_provider" && -n "$profile" ]]; then
    local _oc_acct_model; _oc_acct_model=$(opencode_profile_model "$profile" "$byo_model")
    if [[ -n "$_oc_acct_model" ]]; then
      opencode_apply_model_default "$name" openrouter "$_oc_acct_model" \
        || warn "could not pin '$name' to ${_oc_acct_model}, so it runs on OpenCode's default model"
    fi
  fi

  # DIVE-3966: give every new codex agent the managed operating baseline,
  # including the DIVE-1410 return channel. Marker-delimited reconciliation
  # preserves user-authored instructions and is safe to run repeatedly.
  if [[ "$type" == "codex" ]]; then
    step "Reconciling Codex operating baseline for agent-${name} (DIVE-3966)"
    preseed_codex_return_channel "$name" >/dev/null || true
    # DIVE-5503: the model this seat starts on, the operator's --model or the
    # current Sol default. Before this nothing pinned it, so a new seat ran on
    # whatever the Codex CLI defaulted to (gpt-6-astra on poke-two).
    # DIVE-7417: on OpenRouter the same model goes by its openai/ slug.
    local _codex_model="${byo_model:-${byo_provider:+openai/}$(codex_model_default)}"
    if [[ -n "$byo_provider" ]]; then
      step "Codex provider for agent-${name}: ${byo_provider} (applied on first start)"
      seed_codex_provider "$name" "$byo_provider" \
        || fail "$E_GENERIC" "could not seed the codex provider for agent-${name}: without it the seat would start on OpenAI with no OpenAI key"
    fi
    step "Codex model for agent-${name}: ${_codex_model}${byo_effort:+, effort ${byo_effort}} (applied on first start)"
    seed_codex_model "$name" "$_codex_model" "$byo_effort" \
      || warn "could not seed the codex model for agent-${name} — it will start on the Codex CLI default (rerun: 5dive agent config ${name} set model=${_codex_model} after its first start)"
  fi

  # DIVE-990: memory-as-onboarding. Seed the new agent's recall store from
  # shared team knowledge so it boots knowing the company. Runs after the user
  # exists (create_agent_user above) and before channels come up, so the store
  # is warm the moment the runtime starts. Store convention is ~/.claude/... for
  # every type (that's where `5dive memory` looks), so this is type-agnostic.
  if [[ -n "$inherit_memory" ]]; then
    step "Seeding inherited memory for agent-${name} (scope: $inherit_memory)"
    # Slug names the project dir under the agent's OWN home; `5dive memory`
    # globs every ~/.claude/projects/*/memory so the exact slug isn't load-
    # bearing, but running from the box's projects root (`projects-root`,
    # DIVE-9315) merges the seed with their working store.
    seed_inherited_memory "$name" "$inherit_memory" "${workdir:-$(box_projects_root)}"
  fi

  # Channel registration is type-aware (see install_channel_for_agent's
  # comment above): claude installs claude-plugins-official's bun server,
  # openclaw shells out to `openclaw channels add`, hermes writes
  # ~/.hermes/.env. Each runs as agent-${name} so credentials land in that
  # user's home with correct ownership.
  local _ch
  for _ch in ${channels//,/ }; do
    case "$_ch" in
      telegram)
        install_channel_for_agent "$type" telegram "$name" "$telegram_token" \
          "$telegram_home_channel" "$telegram_allowed_users" ;;
      discord)
        install_channel_for_agent "$type" discord  "$name" "$discord_token" ;;
      # DIVE-841 dashboard chat: no token — the plugin reads the box's
      # connectord token from /etc/5dive/connectord.env itself.
      dashboard)
        install_channel_for_agent "$type" dashboard "$name" "" ;;
      # DIVE-3509 buzz: the sixth wiring site, and the one that was missed.
      # valid_channel accepted buzz, the registry recorded it, and
      # 5dive-agent-start emitted --channels plugin:buzz@5dive-plugins — but
      # with no arm here the plugin was NEVER FETCHED, so the flag named a
      # plugin that did not exist on the box and the create still printed OK.
      # `agent config set channels=…,buzz` had this install (DIVE-3333); only
      # the create path did not.
      buzz)
        install_channel_for_agent "$type" buzz "$name" "" ;;
      # DIVE-7658: the plugin is installed here; it stays quiet until
      # `5dive agent teams connect` writes the bot's settings.
      teams)
        install_channel_for_agent "$type" teams "$name" "" ;;
      # DIVE-8315: a channel a plugin declares; its own verb writes the settings later.
      *)
        if plugin_channel "$_ch" >/dev/null; then
          install_channel_for_agent "$type" "$_ch" "$name" ""
        fi ;;
    esac
  done
  # DIVE-5306: a sandboxed claude seat starts on the lite Telegram bot profile;
  # standard and admin seats keep the stock bot. It is written into the channel
  # .env through the same setter as `agent config set telegram.profile=`, and
  # after the telegram install above, whose token writer keeps every other line.
  # With no bot yet, the line is staged the way DIVE-5227 stages it, so a bot
  # connected later also comes up lite. This runs only at create.
  local _tg_create_profile
  _tg_create_profile=$(create_telegram_profile_default "$type" "$isolation" "$telegram_profile")
  if [[ -n "$_tg_create_profile" ]]; then
    step "Writing TELEGRAM_PROFILE=${_tg_create_profile} for agent '$name' (isolation ${isolation})"
    set_claude_telegram_env_key "$name" TELEGRAM_PROFILE "$_tg_create_profile" "$type"
  fi

  # DIVE-4522: a new seat gets every seat-facing plugin the BOX already has
  # enabled, not only its own channel plugins. Per-seat registration used to run
  # here for channels alone, which is why `plugin add` before a create and
  # `agent create` after a `plugin add` were BOTH blind — the same gap from two
  # ends. Best-effort: a marketplace hiccup must not fail an otherwise good
  # create, and `doctor` reports whatever did not land.
  if declare -F plugin_seat_backfill >/dev/null 2>&1; then
    step "Registering enabled 5dive plugins with agent-${name}"
    plugin_seat_backfill "$name" "$type" || true
  fi

  # DIVE-4936: on a box that turned it on (`5dive config mod-seat=on` — OUR box;
  # off everywhere else by default; the code is the devteam plugin's since
  # DIVE-9307, so a box without it has no mod_seat_enabled), a new claude seat
  # gets the mod and its
  # function-hooks flag BEFORE the unit starts below, so the first session loads
  # the tool-call guard. Switch off: nothing here runs. Best-effort: a failed
  # seating leaves the seat exactly as it would have been, and
  # `doctor --category=mod` reports it.
  if [[ "$type" == claude ]] && declare -F mod_seat_enabled >/dev/null 2>&1 && mod_seat_enabled; then
    step "Seating the mod guard on agent-${name}"
    mod_seat_ensure "$name" \
      || warn "the mod guard was NOT seated on agent-${name} — it runs without the tool-call guard"
  fi

  # Hermes BYO Kimi/Moonshot: KIMI_API_KEY lives in the agent user's
  # ~/.hermes/.env (hermes' Kimi provider reads it directly; there is no
  # `hermes auth add moonshot`). apply_byo_provider stamped it into the
  # shared dir for profile reuse; mirror it into the agent-user's .env here
  # so the gateway (started a few steps below) picks it up at first boot.
  # Runs after install_channel_for_agent so channel-token upserts can't
  # overwrite the KIMI_API_KEY line (they only touch their own var).
  if [[ "$type" == "hermes" && "$byo_provider" == "moonshot" ]]; then
    step "Seeding KIMI_API_KEY into ~/.hermes/.env for agent-${name}"
    seed_hermes_byo_env "$name" KIMI_API_KEY "$byo_api_key"
  fi

  # DIVE-3442: put openclaw's credential and model pin INSIDE the seat while we
  # still have root. The boot-time pull in 5dive-agent-start cannot reach
  # /home/claude/.openclaw (0700) from a standard-isolation seat, so without this
  # a BYO seat boots with no auth-profiles.json and primary=null — telegram wired,
  # every provider call 401. Runs after the channel install so the merge lands on
  # top of the seat's channel/gateway config rather than under it.
  if [[ "$type" == "openclaw" ]]; then
    seed_openclaw_state_into_seat "$name" "$profile"
    # DIVE-7102: and the key itself, into the seat's own store (see the helper).
    if [[ -n "$byo_provider" && -n "$byo_api_key" ]]; then
      paste_openclaw_key_into_seat "$name" "$(resolve_native_provider openclaw "$byo_provider")" "$byo_api_key"
    fi
  fi

  if [[ -n "$telegram_token" ]]; then
    step "Writing telegram bot token (${CONNECTORS_DIR}/telegram-${name}.env)"
    write_channel_secret telegram "$name" TELEGRAM_BOT_TOKEN "$telegram_token"
  fi
  # CoS-create welcome DM: --telegram-cos auto-pairs the minting owner into
  # access.json at create time, which bypasses cmd_pair (where the welcome
  # message normally fires on a code-roundtrip pairing). Send it here so a
  # CoS-created bot greets its owner immediately. Best-effort — a send hiccup
  # must not fail an otherwise-successful create, so never abort on it.
  if [[ -n "$cos_owner_id" && -n "$telegram_token" ]] && channel_in_list telegram "$channels"; then
    step "Sending welcome DM to CoS owner ($cos_owner_id)"
    local cos_welcome_rc=0
    send_welcome_message "$cos_owner_id" "$telegram_token" "$name" "$type" || cos_welcome_rc=$?
    # rc 3 (DIVE-1768): the auto-paired owner has never opened this bot, so the
    # proactive welcome 403'd. Don't fail the create, but make the pending state
    # loud instead of silent so the owner knows to open the bot.
    if [[ "$cos_welcome_rc" -eq 3 ]]; then
      warn "Owner $cos_owner_id is allowlisted but has not opened this bot — welcome DM is pending. Open it in Telegram and press Start (or send any message) to receive it."
    fi
  fi
  if [[ -n "$discord_token" ]]; then
    step "Writing discord token (${CONNECTORS_DIR}/discord-${name}.env)"
    write_channel_secret discord "$name" DISCORD_BOT_TOKEN "$discord_token"
  fi

  # Sandboxed agents can't access /home/claude/projects (not in claude group).
  # Default their workdir to their own home so the TUI starts somewhere useful.
  if [[ "$isolation" == "sandboxed" && -z "$workdir" ]]; then
    workdir="/home/agent-${name}"
  fi

  step "Writing agent env"
  # DIVE-499: stamp the autonomy mode into the env file (yolo/son-of-anton add the
  # approved directive at launch; standard = nothing).
  _AUTONOMY_OVERRIDE="$autonomy" _CAN_PUSH_OVERRIDE="$can_push" _CAN_DEPLOY_OVERRIDE="$can_deploy" \
  _CHAT_ONLY_OVERRIDE="$chat_only" \
    write_agent_env "$name" "$type" "$channels" "$workdir" "$profile" "$isolation"
  link_agent_profile "$name" "$profile"

  # Resolve bot @username via Telegram getMe so the dashboard's agent list
  # can render a t.me/<bot> deep link without an extra round-trip per row.
  # Best-effort: a network blip here shouldn't fail agent creation — the
  # `agent telegram-info <name>` command can backfill on demand later.
  local bot_username=""
  if channel_in_list telegram "$channels" && [[ -n "$telegram_token" ]]; then
    bot_username=$(fetch_bot_username "$telegram_token" 2>/dev/null) || bot_username=""
  fi

  step "Registering in $REGISTRY"
  # DIVE-5163: a claude agent created with a family alias remembers the family,
  # so `agent set-account` can re-derive its model for another account.
  local _model_family=""
  [[ "$type" == "claude" ]] && model_latest "$byo_model" >/dev/null && _model_family="$byo_model"
  [[ "$type" == "claude" && -z "$_model_family" ]] && _model_family="${_claude_create_family:-}"
  # DIVE-10882: whether the model was CHOSEN (--model) or DEFAULTED. Only a
  # defaulted seat is moved by `agent _float_provider_models`, and only within
  # its family, when a reviewed bump of codex_model_default ships to the box.
  # A chosen model is never touched.
  local _model_source=default
  [[ -n "$byo_model" ]] && _model_source=chosen
  jq --arg n "$name" --arg t "$type" --arg c "$channels" --arg w "$workdir" --arg p "$profile" --arg bu "$bot_username" --arg ts "$(date -Iseconds)" --arg iso "$isolation" --arg oid "$openagent_id" --arg mf "$_model_family" --arg ms "$_model_source" --argjson ns "$no_skills" \
    '.agents[$n] = (
      {type: $t, channels: $c, createdAt: $ts, isolation: $iso, openagentId: $oid, modelSource: $ms}
      + (if $ns == 1 then {noSkills: true} else {} end)
      + (if $w == "" then {} else {workdir: $w} end)
      + (if $p == "" then {} else {authProfile: $p} end)
      + (if $bu == "" then {} else {botUsername: $bu} end)
      + (if $mf == "" then {} else {modelFamily: $mf} end)
    )' <<<"$reg" | registry_write
  # DIVE-5187: on a partner box (the one kind that has the sysadmin seat) the
  # seat user lingers, so its own `systemctl --user` app outlives a turn and a
  # reboot. 5dive's own boxes are unchanged.
  if jq -e '.agents.sysadmin != null' "$REGISTRY" >/dev/null 2>&1; then
    loginctl enable-linger "agent-${name}" >/dev/null 2>&1 || true
  fi

  # DIVE-5478: after the registry write (setup refuses an unregistered seat) and
  # before the unit's first boot, so the agent's first turn can already browse.
  local browser_store
  browser_store=$(seed_browser_store_for_seat "$name" "$isolation")

  # Git reads hooksPath on each commit, so this covers every coding tool and
  # needs no service restart. Identity is stored before installation so a
  # partial hook write can be repaired idempotently by the upgrade reconciler.
  install_agent_coauthor_hook "$name" "$openagent_id" \
    || warn "could not install the co-author hook for agent-${name}; re-run 5dive install --upgrade"

  # DIVE-4589: a seat's FIRST binding is a binding event like any other. Without
  # it the agent's whole history before its first rebind has no event at or
  # before it, and every turn it ever ran reads as `current-binding-fallback` —
  # true but needlessly weak, since creation is the one moment we know exactly.
  # Emitted here, right after the registry entry exists and before the unit is
  # enabled, so it still precedes the first token this seat can spend.
  if [[ -n "$profile" ]] && declare -F account_binding_record >/dev/null 2>&1; then
    account_binding_record "$name" "$profile" "create" || true
  fi

  # users.sh creates /home/claude/.hermes at 2770, but `hermes auth add
  # openai-codex` (kicked off by `agent auth start hermes` before create)
  # tightens it back to 0700 when writing auth.json. The chmod in the
  # install recipe only fires on the install path — short-circuited when the
  # binary already exists, and bypassed when auth runs after install. Without
  # group-traverse the systemd unit (which runs as agent-<name> in the claude
  # group) can't reach /home/claude/.hermes/hermes-agent/venv/bin/hermes and
  # crash-loops with `binary not installed`. Repair perms unconditionally
  # right before `systemctl enable --now`, regardless of what tightened them.
  if [[ "$type" == "hermes" ]] && [[ -d /home/claude/.hermes ]]; then
    chmod 2751 /home/claude/.hermes  # DIVE-12078: agents read, claude writes (see 5dive-hermes-perms.service)
    # DIVE-1394: hermes writes config.yaml/auth.json mode 0600 owner=claude, so
    # a standard-isolation agent (no passwordless sudo) can't read them and the
    # boot-time seed no-op'd — leaving the agent unconfigured on the Nous setup
    # wizard. Normalize the shared (no-profile) seed source to 0640 g=claude so
    # the plain-read seed path works for group-member agents. The profiled path
    # is already normalized by normalize_profile_seed_perms at bind time.
    for _hf in config.yaml auth.json; do
      if [[ -f "/home/claude/.hermes/${_hf}" ]]; then
        chgrp claude "/home/claude/.hermes/${_hf}" 2>/dev/null || true
        chmod 0640 "/home/claude/.hermes/${_hf}" 2>/dev/null || true
      fi
    done
    # DIVE-5714: group claude is every seat. Hand the read to the hermes seats
    # on no account only (this one included: its env file is written above).
    ! declare -F default_creds_secure >/dev/null || default_creds_secure
  fi

  # Hermes onboarding finalization. The chat CLI's first-run check
  # (_has_any_provider_configured) inspects ~/.hermes/config.yaml for an
  # explicit model.provider/base_url. Without those, every fresh hermes
  # invocation hits "It looks like Hermes isn't configured yet -- run:
  # hermes setup" and the tmux loop sits at the prompt forever. Pin the
  # values to what the device-code OAuth flow already wrote into
  # auth.json's credential_pool, so the first launch lands straight in
  # chat. Skipped when --defer-auth is set: the user opted to finish
  # setup interactively on tmux attach, and we don't know which provider
  # they'll pick. Also skipped on the BYO path — apply_byo_provider
  # already wrote model.provider/model.default for the user's chosen
  # vendor; overwriting with openai-codex here would clobber the BYO
  # choice and route the agent at chatgpt.com instead of e.g. Anthropic.
  # The pin only matters when the profile *doesn't* already carry a
  # config.yaml. If it does (BYO write, or a prior device-code login that
  # left one behind), agent-start.sh will content-sync it into the agent's
  # per-user dir — and pinning openai-codex here would land a fresher
  # config.yaml at the per-user path, beating the seed's content-diff and
  # silently routing the agent back to chatgpt.com regardless of what the
  # profile says. Matches the same skip we apply when --provider is on argv.
  # DIVE-7330: with no profile the seed is the box's own /home/claude/.hermes
  # (agent-start's SHARED_HERMES_DIR default), which `5dive init` and
  # `agent auth set hermes` write, and hermes' installer always leaves one.
  # agent-start copies it over the seat's at every start, so the openai-codex
  # pin below never survived there; it only told an Anthropic seat's owner to
  # set openai-codex. Skip it there too.
  local _profile_has_hermes_cfg=0
  if [[ -n "$profile" ]] \
     && [[ -s "${AUTH_PROFILES_DIR}/${profile}/hermes/config.yaml" ]]; then
    _profile_has_hermes_cfg=1
  elif [[ -z "$profile" && -s /home/claude/.hermes/config.yaml ]]; then
    _profile_has_hermes_cfg=1
  fi
  if [[ "$type" == "hermes" ]] && (( ! defer_auth )) && [[ -z "$byo_provider" ]] \
     && (( ! _profile_has_hermes_cfg )); then
    step "Pinning hermes model.provider for agent-${name}"
    local hermes_bin="${TYPE_BIN[hermes]}"
    sudo -u "agent-${name}" -H "$hermes_bin" config set model.provider openai-codex >&2 \
      || warn "hermes config set model.provider failed — first launch may show setup prompt (rerun: sudo -u agent-${name} -H $hermes_bin config set model.provider openai-codex)"
    sudo -u "agent-${name}" -H "$hermes_bin" config set model.base_url https://chatgpt.com/backend-api/codex >&2 \
      || warn "hermes config set model.base_url failed for agent '$name'"
    sudo -u "agent-${name}" -H "$hermes_bin" config set model.default gpt-5.5 >&2 \
      || warn "hermes config set model.default failed for agent '$name'"
  fi

  # For hermes telegram/discord channels, install + start the per-user
  # hermes messaging gateway. Skipped when --defer-auth: no auth means
  # the gateway can't talk to the model. See ensure_hermes_gateway for
  # the underlying systemd-user plumbing.
  if [[ "$type" == "hermes" ]] \
      && { channel_in_list telegram "$channels" || channel_in_list discord "$channels" \
           || channel_in_list dashboard "$channels"; } \
      && (( ! defer_auth )); then
    ensure_hermes_gateway "$name"
  fi

  # DIVE-248 — auto-attach to the shared team bot. When this box has a team
  # bot configured (token + group persisted by `team-bot shared`), every new
  # relay-eligible agent (no personal bot, plugin-capable type) joins the team
  # group by default: own forum topic, send-only on the shared token, group
  # allowlisted. Opt out with --no-team-bot. Best-effort — a Telegram hiccup
  # must not roll back an otherwise healthy create.
  # Only channel-less creates qualify: the shared-attach path flips the agent
  # to channels=telegram (send-only), which would clobber a personal telegram
  # or discord setup requested in this very create.
  # MUST run before the service's first boot: the booting session races the
  # marketplace git clone inside the plugin install (ERR_STREAM_PREMATURE_CLOSE),
  # and the session should come up with the plugin already staged anyway.
  # _team_bot_do_shared's own restart at the end doubles as the first start.
  # "Channel-less" here means no personal bot (telegram/discord) — a
  # dashboard channel (opt-in since DIVE-5406) is not a bot and must not
  # disqualify an agent from the shared team group.
  local team_bot_status="off"
  if (( ! no_team_bot )) \
      && ! channel_in_list telegram "$channels" \
      && ! channel_in_list discord "$channels" \
      && [[ -r /etc/5dive/team-bot.token && -r /etc/5dive/team-bot.json ]]; then
    local tb_token tb_group tb_owner
    tb_token=$(cat /etc/5dive/team-bot.token 2>/dev/null)
    tb_group=$(jq -r '.group // empty' /etc/5dive/team-bot.json 2>/dev/null)
    tb_owner=$(jq -r '.owner // empty' /etc/5dive/team-bot.json 2>/dev/null)
    if [[ -z "$tb_token" || -z "$tb_group" ]]; then
      team_bot_status="off"
    elif grep -qxF "$name" < <(_team_bot_relay_agent_list); then
      step "Attaching $name to the shared team bot (group $tb_group)"
      local tb_prev_json="$JSON_MODE"
      JSON_MODE=0
      # Two attempts: on a never-booted agent, claude's first `plugin
      # marketplace add` reports a spurious ERR_STREAM_PREMATURE_CLOSE while
      # still completing the clone in the background (~5s) — the retry's
      # `marketplace update` then finds it and the install goes through.
      local tb_attached=0 tb_try
      for tb_try in 1 2; do
        if ( _team_bot_do_shared "$tb_group" "$tb_owner" "$name" "$tb_token" ) >/dev/null; then
          tb_attached=1; break
        fi
        (( tb_try == 1 )) && sleep 10
      done
      if (( tb_attached )); then
        team_bot_status="attached"
      else
        team_bot_status="failed"
        warn "team-bot auto-attach failed — agent is up; retry: sudo 5dive agent team-bot shared --group=$tb_group --agents=$name --token=<shared bot token>"
      fi
      JSON_MODE="$tb_prev_json"
    else
      # Team bot configured but this agent isn't a relay candidate (it has its
      # own personal bot, or its type ships no telegram plugin).
      team_bot_status="skipped"
    fi
  fi

  # DIVE-9924/10519: the new agent's email address, after the registry and env
  # writes (`agent config` refuses an unregistered seat) and BEFORE the first
  # start, so that start is the only one: never a restart once the app shows it.
  # (No-op with --stopped too: the seat is not running, the change is saved.)
  agent_mail_settings_for_new_seat "$name" "$email_inbound" "$email_notices" || true
  agent_mail_for_new_seat "$name" || true
  local _ch_now
  _ch_now=$(jq -r --arg n "$name" '.agents[$n].channels // empty' "$REGISTRY" 2>/dev/null) || _ch_now=""
  [[ -n "$_ch_now" ]] && channels="$_ch_now"

  # DIVE-7478: the owner is greeted now, and sees "typing" until the session
  # below has booted and polls, instead of ~40 s of silence.
  if channel_in_list telegram "$channels" && [[ -n "$telegram_token" && -n "$telegram_allowed_users" ]]; then
    _tg_connect_greet_launch "$name" "$type"
  fi
  # DIVE-9253: `--stopped` creates the agent STOPPED and not enabled: whoever
  # made it starts it when it is needed (`systemctl start`), never at boot.
  if [[ "$create_stopped" == 1 ]]; then
    step "Leaving 5dive-agent@${name}.service stopped and not enabled (--stopped)"
    systemctl daemon-reload
  else
    step "Enabling 5dive-agent@${name}.service"
    systemctl daemon-reload
    systemctl enable --now "5dive-agent@${name}.service" >&2
  fi

  # Install any preseeded skills. A failed install does NOT roll back the
  # agent — networks flake, the agent itself is fine, and the user can rerun
  # `5dive agent skill <name> add ...` to retry. We toggle JSON_MODE off
  # around cmd_skill_add and redirect its stdout so its own ok envelope
  # doesn't collide with this command's envelope; the failure path runs
  # under set -e because cmd_skill_add calls `fail` which exits — wrap in
  # a subshell so only the subshell exits, then catch the status.
  local installed_skills_json='[]' failed_skills_json='[]'
  if (( ${#skills_resolved[@]} > 0 )); then
    local prev_json="$JSON_MODE"
    JSON_MODE=0
    local entry pair src sk status
    for entry in "${skills_resolved[@]}"; do
      src="${entry%%:*}"
      sk="${entry##*:}"
      status=0
      ( cmd_skill_add "$name" --source="$src" --skill="$sk" ) >/dev/null || status=$?
      if (( status == 0 )); then
        installed_skills_json=$(jq -c --arg s "$src" --arg k "$sk" \
          '. + [{source:$s, skill:$k}]' <<<"$installed_skills_json")
      else
        warn "skill install failed for '$sk' from '$src' (exit $status) — agent is up; rerun: sudo 5dive agent skill $name add --source=$src --skill=$sk"
        failed_skills_json=$(jq -c --arg s "$src" --arg k "$sk" \
          '. + [{source:$s, skill:$k}]' <<<"$failed_skills_json")
      fi
    done
    JSON_MODE="$prev_json"
  fi

  # Wire paperclipai (running as user `claude`) to the new agent's auth so
  # its inner CLI-connection check stops reporting "not logged in" for this
  # type. No-op when the host-default credential location already holds a
  # real file — manual host logins win. Best-effort; never fails the create.
  paperclip_seed_for_type "$type" "$profile" 2>/dev/null || true

  # DIVE-3568: hand the customer a session whose channel flags are WARM. The
  # first boot above is a warm-up; this restarts into the session they keep.
  # Only claude takes a runtime --channels flag (see 5dive-agent-start's
  # channel switch) — the poll-fork runtimes re-read their channel state from
  # disk on every tick, so they have no cold-flag window to close and are
  # skipped rather than paid for. See warm_channel_capability_restart().
  local warm_restart="skipped"
  if [[ "$type" == "claude" ]] && [[ -n "$channels" && "$channels" != "none" ]] \
     && ! create_warm_restart_owed "$name"; then
    # DIVE-10519: the first session is the one the owner keeps: no stop+start
    # under their first message.
    step "Not restarting ${name}: its first session is the one it keeps (DIVE-10519)"
    warm_restart="not-needed"
  elif [[ "$type" == "claude" ]] && [[ -n "$channels" && "$channels" != "none" ]]; then
    step "Restarting ${name} once so its channel flags are warm (DIVE-3568)"
    if warm_channel_capability_restart "$name"; then
      warm_restart="restarted"
    else
      warm_restart="failed"
      warn "channel warm-up restart failed for '$name' — the agent is UP but its channels may be ignored for this session: sudo systemctl restart 5dive-agent@${name}.service"
    fi
  fi

  local effective_workdir="${workdir:-$DEFAULT_WORKDIR}"
  # autoPaired: telegram agent whose allowFrom was seeded at create (explicit
  # --telegram-allowed-users or the shared operator store), so it accepts the
  # operator's DMs immediately — the dashboard uses this to safely skip the
  # pairing step only when pairing genuinely already happened.
  local auto_paired="false"
  [[ -n "$telegram_allowed_users" ]] && channel_in_list telegram "$channels" && auto_paired="true"
  # DIVE-1197: post-create self-health check — never leave a silently-deaf
  # agent looking healthy. Supersedes the DIVE-1190 telegram-only pair hint and
  # generalizes it: a freshly-created agent can look up-and-running yet be
  #   deaf     — a telegram/discord channel with an empty allowlist drops every DM
  #   mute     — the systemd unit / poller isn't actually active
  #   blind    — telegram getMe fails (token wrong/revoked)
  #   asleep   — no heartbeat, so it never self-acts on board work
  #   unauthed — auth was deferred, so its first turn stalls on login
  # We print a single PASS line when clean, or an itemized what-to-fix list with
  # the exact one-tap command for each gap. All to stderr so --json stdout stays
  # a clean envelope.
  local _hc_issues=() _hc_ok=()
  # reachability: systemd unit / poller actually running
  if systemctl is-active --quiet "5dive-agent@${name}.service" 2>/dev/null; then
    _hc_ok+=("poller up")
  elif [[ "$create_stopped" != 1 ]]; then   # DIVE-12212: asked for with --stopped, so not a fault
    _hc_issues+=("service not active (agent is MUTE) — start it: sudo systemctl start 5dive-agent@${name}.service")
  fi
  # reachability: channel allowlist non-empty (deaf check) for each personal bot.
  # claude-family plugins persist access.json under ~/.<type>/channels/<ch>/;
  # a missing file or empty allowFrom means every inbound DM is refused.
  # DIVE-7333: openclaw and hermes keep theirs elsewhere (selfcheck_allow_count).
  local _ch _n_allow _idlabel
  for _ch in telegram discord; do
    channel_in_list "$_ch" "$channels" || continue
    _n_allow=$(selfcheck_allow_count "$type" "$name" "$_ch")
    if (( _n_allow > 0 )); then
      _hc_ok+=("$_ch paired (${_n_allow} allowed)")
    else
      if [[ "$_ch" == "discord" ]]; then
        _idlabel="yourDiscordUserId (enable Developer Mode, right-click your name -> Copy User ID)"
      else
        _idlabel="yourTelegramUserId (DM @userinfobot for your id)"
      fi
      _hc_issues+=("$_ch is DEAF (allowlist empty) — pair it: 5dive agent pair $name --user-id=<$_idlabel>")
    fi
  done
  # DIVE-6934: the create-time buzz wiring check (DIVE-3509) left core with the
  # buzz verbs; the buzz plugin's `5dive agent buzz status <name>` is that check.
  # reachability: telegram getMe (the token actually resolves a live bot).
  # bot_username is only populated above for an exact channels==telegram create,
  # so re-probe here when telegram is present in a multi-channel set.
  if channel_in_list telegram "$channels" && [[ -n "$telegram_token" ]]; then
    local _bu="$bot_username"
    [[ -z "$_bu" ]] && _bu=$(fetch_bot_username "$telegram_token" 2>/dev/null || echo "")
    if [[ -n "$_bu" ]]; then
      _hc_ok+=("telegram getMe ok (@$_bu)")
    else
      _hc_issues+=("telegram getMe FAILED (agent is BLIND) — token may be wrong/revoked; re-check: 5dive agent telegram-getme --token=<token>")
    fi
  fi
  # ---- DIVE-4269: ENROL THE SEAT. The default flipped, and here is why. -----
  #
  # Create used to wire no heartbeat at all, and the self-check below merely
  # REPORTED the gap ("that's the point", said the old comment). Measured on a
  # customer box 2026-09-11: 7 of 37 seats enrolled, 65 open rows addressed to
  # the other 30, and every surface — `task assign`, `task ls`, this verb's own
  # PASS line — reporting success over a board nothing would ever pick up. A
  # warning that is printed once at create and then never again does not survive
  # contact with a 37-seat fleet; it is read as a to-do and lost.
  #
  # WHAT THE DEFAULT ACTUALLY ASSERTS: "a seat you created is meant to work."
  # That is the same thing `create` already asserted by calling its absence an
  # ISSUE. The old behaviour was the product disagreeing with itself, and the
  # honest reading of that disagreement is that the report was right and the
  # default was wrong.
  #
  # THE OPT-OUT IS REAL AND NAMED: `--no-heartbeat` for a seat a human drives.
  # The self-check then reports it as a CHOICE, not a gap, so the one case the
  # old default served is the one case that now has to be typed.
  #
  # SPEND: an enrolled seat with an empty queue costs a tick that reads the board
  # and returns — `_hb_wake` fires only on a dispatchable todo. The cost is a
  # seat that works the rows you assigned it, which is the cost of creating it.
  #
  # An enrolment failure NEVER fails the create: the agent is already up. It
  # falls through to the self-check below, which then reports the seat asleep in
  # the same words it always did.
  if (( no_heartbeat )); then
    step "heartbeat NOT enrolled for '$name' (--no-heartbeat) — nothing will wake it, so board rows assigned to it wait for a human to drive it"
  else
    local -a _hb_args=( "$name" )
    [[ -n "$heartbeat_every" ]] && _hb_args+=( "--every=$heartbeat_every" )
    [[ -n "$heartbeat_fresh" ]] && _hb_args+=( "$heartbeat_fresh" )
    # SUBSHELL, deliberately. `cmd_heartbeat_on` ends in `ok` and guards itself
    # with `require_root`/`require_agent`, all three of which EXIT. Called inline
    # that would end `create` at the last step of a successful provision — either
    # silently (`ok`) or on a root check create has already passed. The subshell
    # turns every one of those exits into a status this block can report on,
    # which is the only behaviour that is safe here: the agent is already up, so
    # nothing about enrolment may fail the create.
    if ( with_registry_lock cmd_heartbeat_on "${_hb_args[@]}" ) >/dev/null 2>&1; then
      # DIVE-6853: enrolment is config; the cron that runs the tick is the driver.
      # An OSS box had none, so the create promised a tick that never ran there.
      # Make sure one exists, and only promise the tick when it does.
      _hb_driver=$(_hb_driver_ensure 2>/dev/null) || _hb_driver="failed:driver check did not run"
      case "$_hb_driver" in
        installed:*|made:*)
          [[ "$_hb_driver" == made:* ]] && step "heartbeat driver installed: ${_hb_driver#made:} (every 5 min; remove with: sudo 5dive heartbeat uninstall)"
          step "heartbeat enrolled for '$name'${heartbeat_every:+ (every $heartbeat_every)} — the tick will hand it board work (opt out at create with --no-heartbeat; turn it off later with: sudo 5dive heartbeat off $name)" ;;
        *)
          warn "heartbeat enrolled for '$name', but there is no heartbeat driver on this box (${_hb_driver#*:}): board work will not start by itself; run: sudo 5dive heartbeat install" ;;
      esac
      # DIVE-8189: say which mode enrolment picked, and why.
      _create_heartbeat_fresh_line "$name"
    else
      warn "heartbeat enrolment FAILED for '$name' — the agent is up but nothing will wake it. Enrol it by hand: sudo 5dive heartbeat on $name"
    fi
  fi

  # autonomy: heartbeat enrolled so the agent self-acts on board tasks. Since
  # DIVE-4269 create enrols by default, so this fires only after --no-heartbeat
  # or a failed enrolment — and those two want different words, because one is a
  # choice and the other is a defect.
  local _hb
  _hb=$(jq -r --arg n "$name" '.agents[$n].heartbeat.enabled // false' <<<"$(registry_read)" 2>/dev/null || echo false)
  if [[ "$_hb" == "true" ]]; then
    case "$_hb_driver" in
      installed:*|made:*) _hc_ok+=("heartbeat on") ;;
      *) _hc_issues+=("heartbeat on but NO DRIVER on this box (board rows will not start by themselves): sudo 5dive heartbeat install") ;;
    esac
  elif (( no_heartbeat )); then
    _hc_ok+=("heartbeat off by request (--no-heartbeat) — human-driven seat, board rows assigned here are not auto-dispatched")
  else
    _hc_issues+=("no heartbeat (agent is ASLEEP — won't self-act on board work): sudo 5dive heartbeat on $name")
  fi
  # DIVE-5478: only on a box whose browser plugin is enabled; `absent` says nothing.
  case "$browser_store" in
    made)   _hc_ok+=("browser store ready") ;;
    nostack) _hc_issues+=("no browser on this box yet (agent CANNOT BROWSE): sudo 5dive browser setup") ;;
    failed) _hc_issues+=("no browser store (agent CANNOT BROWSE): sudo env FIVEDIVE_BROWSER_SEAT=agent-${name} FIVEDIVE_BROWSER_AGENT_GROUP=${AGENT_SHARED_GROUP:-claude} 5dive browser setup") ;;
  esac
  # auth: deferred login still pending, so the first turn will stall.
  if (( defer_auth )); then
    _hc_issues+=("$(selfcheck_deferred_auth_issue "$type" "$profile")")
  else
    # DIVE-2025: a completed login used to be checked by NOTHING — not even an
    # ok entry — so a credential that never reached the agent still printed
    # "self-check PASS". Probe the credential itself, as the agent's own uid.
    local _cred_line
    while IFS= read -r _cred_line; do
      [[ -n "$_cred_line" ]] || continue
      case "$_cred_line" in
        ok:*)    _hc_ok+=("${_cred_line#ok:}") ;;
        issue:*) _hc_issues+=("${_cred_line#issue:}") ;;
      esac
    done < <(selfcheck_cred_reached_agent "$name" "$type" "$profile" "$byo_provider")
  fi
  # DIVE-7574: the chat plugin itself, where Claude Code runs it.
  if [[ "$type" == claude ]]; then
    local _cp _cp_line
    for _cp in dashboard buzz teams $(plugin_channel_names); do
      channel_in_list "$_cp" "$channels" || continue
      while IFS= read -r _cp_line; do
        case "$_cp_line" in
          ok:*)    _hc_ok+=("${_cp_line#ok:}") ;;
          issue:*) _hc_issues+=("${_cp_line#issue:}") ;;
        esac
      done < <(selfcheck_chat_plugin_ready "$name" "$_cp")
    done
  fi
  # DIVE-7330: the harness itself, run the way the seat runs it (its own uid and
  # HOME). Hermes 0.21.6+ died on every seat's first start while the unit, the
  # pane and this check all said up: its tmux loop restarts a dead binary forever.
  if [[ "$type" == hermes ]]; then
    local _start_out _start_rc=0
    _start_out=$(cd / && sudo -u "agent-${name}" -H timeout 60 "${TYPE_BIN[hermes]}" --version 2>&1) || _start_rc=$?
    if (( _start_rc == 0 )); then
      _hc_ok+=("hermes starts")
    else
      _hc_issues+=("hermes does NOT start as agent-${name} (agent is DEAD — exit ${_start_rc}: $(printf '%s' "$_start_out" | grep -v '^[[:space:]]*$' | tail -1 | cut -c1-200)) — check: sudo -u agent-${name} -H ${TYPE_BIN[hermes]} --version")
    fi
  fi
  if (( ${#_hc_issues[@]} == 0 )); then
    warn "self-check PASS for '$name' — reachable & autonomous (${_hc_ok[*]})."
  else
    warn "self-check for '$name': ${#_hc_issues[@]} issue(s) will make it look broken until fixed:"
    local _hc_i
    for _hc_i in "${_hc_issues[@]}"; do warn "  - $_hc_i"; done
    (( ${#_hc_ok[@]} > 0 )) && warn "  (ok: ${_hc_ok[*]})"
  fi
  # DIVE-4698: the link lands AFTER the agent exists, so a failed create leaves
  # no dangling ownership row. Best-effort like every other post-create record:
  # the agent is up, and a missing link is repairable with one command, while a
  # failure here would report a working agent as broken.
  if [[ -n "$human_id" ]]; then
    if _create_human_link "$human_id" "$name"; then
      step "$human_id owns ${name}'s gates (5dive human show $human_id)"
    else
      warn "could not link '$human_id' to '$name' — the agent is fine; link it with: sudo 5dive human link $human_id --agent=$name"
    fi
  fi
  # DIVE-9637: a new agent takes no Team freedom level (no switch moves, no
  # Proactive raise); it only drops a level left under its name by an agent
  # removed before it. src/cmd_team_freedom.sh says why.
  _freedom_new_agent_fresh "$name" || true
  # DIVE-7102: said last, so it is the line the lead relays. Never a token ask.
  if (( tg_by_tap )); then
    step "Telegram for '$name': the owner taps \"Connect Telegram\" next to $name in My team on 5dive.app. One tap: no BotFather, no token in chat. Do not ask the owner for a bot token."
  fi
  ok "agent '$name' (type=$type, channels=$channels${profile:+, profile=$profile}) is running." \
     '{name:$n, type:$t, channels:$c, workdir:$w, authProfile:$p, created:true, autoPaired:$ap, human:(($hu|select(length>0)) // null), skills:{installed:$inst, failed:$fail}, teamBot:$tb, channelWarmRestart:$wr, telegramConnect:(if $tt == "1" then "owner-taps-connect-in-my-team" else null end)}' \
     --arg tt "$tg_by_tap" \
     --arg n "$name" --arg t "$type" --arg c "$channels" --arg w "$effective_workdir" --arg p "${profile:-}" \
     --arg hu "${human_id:-}" \
     --arg wr "$warm_restart" \
     --argjson ap "$auto_paired" \
     --argjson inst "$installed_skills_json" --argjson fail "$failed_skills_json" --arg tb "$team_bot_status"
}
