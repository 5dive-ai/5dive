#!/usr/bin/env bash
# DIVE-1479 isolated unit harness for the tasks-db silent-recreate trap guard.
#
# The 2026-07-19 04:20 wipe: tasks.db was unlinked, then a routine reader ran
# tasks_db_init which SILENTLY recreated it empty and everyone proceeded on a
# blank board. The guard added in src/lib/tasks_db.sh makes that class LOUD +
# self-healing: a durable sentinel records that the board was initialized once;
# a missing table alongside that sentinel (or a backup snapshot) triggers an
# alarm + auto-restore from the newest tasks-backups snapshot, and a loud fail
# when there is nothing to restore — never a silent empty create.
#
# Everything runs on a throwaway STATE_DIR (DIVE-1475 isolation override), so it
# never touches the live board. Run: bash tests/tasks_db_restore_guard_unit.sh
# (no root, no network).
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
trap 'rc=$?; for t in "${TREES[@]}"; do rm -rf "${t:-}"; done; echo "HARNESS-RC=$rc"' EXIT   # DIVE-2692: fires on every exit path (incl. SKIP/precondition-fail early-exits); folds in tempdir cleanup so the two EXIT traps don't clobber each other.
cd "$(dirname "$0")/.."
SRC=src

# shellcheck disable=SC1090
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/tasks_db.sh; do
  # shellcheck source=/dev/null
  source "$SRC/$f"
done

JSON_MODE=0
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  FAIL %s\n' "$1"; }

# Fresh isolated tree per case so state never leaks between assertions.
fresh_tree() {
  TMP="$(mktemp -d /tmp/tasksdb-restore-unit.XXXXXX)"
  STATE_DIR="$TMP"
  TASKS_DIR="$STATE_DIR/tasks"
  TASKS_DB="$TASKS_DIR/tasks.db"
  mkdir -p "$TASKS_DIR"          # simulate the group-writable dir already present
  TREES+=("$TMP")
}
TREES=()

# Emulate 5dive-tasks-backup.sh: snapshot the (non-empty) live db into tasks-backups.
snapshot() {
  local dir="$STATE_DIR/tasks-backups"; mkdir -p "$dir"
  local out="$dir/tasks-$1.db"
  sqlite3 "$TASKS_DB" ".backup '$out'" >/dev/null 2>&1
  gzip -f "$out"
}

seed_rows() { db "INSERT INTO tasks(title) VALUES('alpha'),('beta'),('gamma');" >/dev/null 2>&1; }
row_count() { sqlite3 "$TASKS_DB" "SELECT count(*) FROM tasks;" 2>/dev/null || echo ERR; }

set +e   # header.sh enabled `set -e`; asserts below deliberately probe states

# --- Case 1: genuine fresh box -> silent create is CORRECT, sentinel stamped ---
fresh_tree
out=$(tasks_db_init 2>&1); rc=$?
[[ $rc -eq 0 ]] && ok "fresh: init succeeds" || bad "fresh: init rc=$rc ($out)"
[[ -f "$(_tasks_sentinel)" ]] && ok "fresh: sentinel stamped" || bad "fresh: no sentinel"
grep -q 'AUTO-RESTORED\|MISSING' <<<"$out" && bad "fresh: unexpected alarm ($out)" || ok "fresh: no alarm"

# --- Case 2: pre-1479 board (no sentinel) -> init BACKFILLS the sentinel --------
fresh_tree
tasks_db_init >/dev/null 2>&1
seed_rows
rm -f "$(_tasks_sentinel)"                       # simulate a board that predates this fix
[[ ! -f "$(_tasks_sentinel)" ]] || bad "case2: sentinel not cleared for setup"
tasks_db_init >/dev/null 2>&1                     # healthy table present -> migrate + backfill
[[ -f "$(_tasks_sentinel)" ]] && ok "backfill: sentinel re-stamped on healthy re-init" || bad "backfill: sentinel missing"
[[ "$(row_count)" == "3" ]] && ok "backfill: rows untouched" || bad "backfill: rows=$(row_count)"

# --- Case 3: wipe WITH a backup -> loud alarm + auto-restore of the rows --------
fresh_tree
tasks_db_init >/dev/null 2>&1
seed_rows
snapshot "20260719T050000Z"                       # a good snapshot exists
rm -f "$TASKS_DB" "$TASKS_DB-wal" "$TASKS_DB-shm"  # the wipe: unlink the db, sentinel survives
[[ -f "$(_tasks_sentinel)" ]] || bad "case3: sentinel should survive a bare rm tasks.db"
out=$(tasks_db_init 2>&1); rc=$?
[[ $rc -eq 0 ]] && ok "restore: init succeeds after wipe" || bad "restore: rc=$rc ($out)"
[[ "$(row_count)" == "3" ]] && ok "restore: 3 rows recovered from snapshot" || bad "restore: rows=$(row_count)"
grep -q 'AUTO-RESTORED 3 rows' <<<"$out" && ok "restore: emitted AUTO-RESTORED alarm" || bad "restore: no alarm ($out)"
[[ -f "$STATE_DIR/tasks-backups/RESTORE-INCIDENTS.log" ]] && ok "restore: incident log written" || bad "restore: no incident log"

# --- Case 4: wipe with sentinel but NO backup -> LOUD FAIL, never silent empty --
fresh_tree
tasks_db_init >/dev/null 2>&1
seed_rows
rm -f "$TASKS_DB" "$TASKS_DB-wal" "$TASKS_DB-shm"  # wipe, and there is no snapshot to restore from
out=$( ( tasks_db_init ) 2>&1 ); rc=$?             # fail() exits the subshell
[[ $rc -ne 0 ]] && ok "no-backup: init fails LOUDLY (rc=$rc)" || bad "no-backup: init silently succeeded"
grep -q 'MANUAL recovery required\|no backup' <<<"$out" && ok "no-backup: alarm names manual recovery" || bad "no-backup: weak msg ($out)"

# --- Case 5: idempotency -> healthy re-init preserves rows, no alarm ------------
fresh_tree
tasks_db_init >/dev/null 2>&1
seed_rows
out=$(tasks_db_init 2>&1); rc=$?
[[ $rc -eq 0 && "$(row_count)" == "3" ]] && ok "idempotent: re-init keeps rows" || bad "idempotent: rc=$rc rows=$(row_count)"
grep -q 'MISSING\|AUTO-RESTORED' <<<"$out" && bad "idempotent: spurious alarm ($out)" || ok "idempotent: no alarm"

# --- Case 6 (DIVE-1986): TASKS_DB aimed elsewhere must NOT inherit this board --
# The reported shape: TASKS_DB overridden ALONE at a throwaway path, STATE_DIR (and
# so TASKS_DIR + tasks-backups) left pointing at a populated board. Before the fix
# the sentinel and the snapshots of THIS board answered "has the board existed?"
# for a store they have never met, and init auto-restored every row of it into the
# throwaway path. Here the populated tree stands in for prod, so the case runs the
# real shape without going near the live board.
fresh_tree
tasks_db_init >/dev/null 2>&1
seed_rows
snapshot "20260725T154721Z"                        # this board HAS a restorable history
home_db="$TASKS_DB"; home_sentinel="$(_tasks_sentinel)"
foreign="$TMP/foreign"; mkdir -p "$foreign"        # a dir the caller just created
TASKS_DB="$foreign/tasks.db"                       # ONLY TASKS_DB moves — the reported shape
out=$(tasks_db_init 2>&1); rc=$?
[[ $rc -eq 0 ]] && ok "foreign: init succeeds" || bad "foreign: rc=$rc ($out)"
[[ "$(row_count)" == "0" ]] && ok "foreign: store is EMPTY (no rows imported)" \
  || bad "foreign: imported $(row_count) rows from another board"
grep -q 'AUTO-RESTORED' <<<"$out" && bad "foreign: auto-restored into a foreign store ($out)" \
  || ok "foreign: no auto-restore alarm"
[[ -f "$foreign/.board-initialized" ]] && ok "foreign: sentinel stamped BESIDE the foreign store" \
  || bad "foreign: sentinel not scoped to the store"
[[ ! -e "$TASKS_DIR/.recover.lock" ]] && ok "foreign: no recover lock left in the other board's dir" \
  || bad "foreign: wrote .recover.lock into the other board's dir"
# The board that was NOT the target must be untouched by any of the above.
[[ "$(sqlite3 "$home_db" 'SELECT count(*) FROM tasks;' 2>/dev/null)" == "3" ]] \
  && ok "foreign: the other board still has its 3 rows" || bad "foreign: the other board changed"
[[ -f "$home_sentinel" ]] && ok "foreign: the other board's sentinel intact" || bad "foreign: other sentinel gone"

# --- Case 7 (DIVE-1986): a foreign store still gets the guard ON ITS OWN TERMS --
# Scoping the lookup must not disarm the guard for non-prod stores: once a store
# has its own sentinel, a vanished table there is still an incident, and with no
# snapshot of ITS OWN it must fail loudly rather than silently create an empty
# board — and must not reach for the other board's snapshots to fill the gap.
rm -f "$TASKS_DB" "$TASKS_DB-wal" "$TASKS_DB-shm"   # wipe the foreign store; its sentinel survives
[[ -f "$foreign/.board-initialized" ]] || bad "case7: foreign sentinel should survive a bare rm"
out=$( ( tasks_db_init ) 2>&1 ); rc=$?
[[ $rc -ne 0 ]] && ok "foreign-wipe: fails LOUDLY (rc=$rc)" || bad "foreign-wipe: silently succeeded"
grep -q 'MANUAL recovery required\|no backup' <<<"$out" \
  && ok "foreign-wipe: alarm names manual recovery" || bad "foreign-wipe: weak msg ($out)"
[[ "$(row_count)" == "ERR" || "$(row_count)" == "0" ]] \
  && ok "foreign-wipe: no rows pulled from the other board's snapshot" \
  || bad "foreign-wipe: imported $(row_count) rows from the other board"

# --- Case 8 (DIVE-1986): an explicit TASKS_BACKUP_DIR pairing still restores ----
# The caller who names a backup dir is pairing it with their store deliberately,
# so the scoping check must not fence that off — otherwise recovering a relocated
# board by hand becomes impossible.
fresh_tree
tasks_db_init >/dev/null 2>&1
seed_rows
snapshot "20260725T160000Z"
paired_backups="$STATE_DIR/tasks-backups"
elsewhere="$TMP/elsewhere"; mkdir -p "$elsewhere"
TASKS_DB="$elsewhere/tasks.db"
out=$(TASKS_BACKUP_DIR="$paired_backups" tasks_db_init 2>&1); rc=$?
[[ $rc -eq 0 ]] && ok "paired: init succeeds" || bad "paired: rc=$rc ($out)"
[[ "$(row_count)" == "3" ]] && ok "paired: explicit TASKS_BACKUP_DIR still restores" \
  || bad "paired: rows=$(row_count) ($out)"

# --- Case 9 (DIVE-2808): canonical schema is complete at birth ----------------
# Eight columns lived only in the migration list. The completed CREATE must have
# the full 78-column tasks surface before the skip-gate is allowed to save work.
# (71 at the time this case was written; DIVE-2853 added recurring_stall_escalated_at
# on main, DIVE-2848 added gate_rubber_stamp, DIVE-3098 added graded_at+graded_by, and
# DIVE-3128 added need_answered_relay + need_answered_tap_uid, and DIVE-2354 added
# gate_mode.
# DIVE-3171 added route_provenance, the ROUTING axis's provenance beside
# floor_provenance's TIER axis.
# DIVE-2272 added on_overlap + overlap_bound, the per-template overlap policy
# (79 -> 81). Both nullable on purpose: NULL means 'skip' / 'the default bound',
# so the migration is a no-op for every template predating the column AND an
# unclassified template stays visibly unclassified.
# DIVE-3218 added THREE more at once — nudge_escalated_at, nudge_escalated_n and
# nudge_parked_at, the two rungs of the nudge-enforcement ladder plus the count
# rung 1 fired at. 81 -> 84.
#
# DIVE-2730 added verify_optout, the persisted add-time `--no-verify` (84 -> 85).
#
# DIVE-3251 added first_started_at, the durable first-start clock split out of
# started_at so the reclaim ladder can keep resetting the age without destroying
# the evidence that work happened (85 -> 86). 85 was READ AT THE MERGED BASE
# (bb07d4b, DIVE-2730 already landed), not carried from any pre-merge figure, and
# 86 was confirmed by RUNNING this case against the merged tree — not predicted
# from the addition. See the note below: on this literal, prediction is how the
# last three branches each got it wrong.
#
# DIVE-3342 added human_owner, the person a gate belongs to, stamped at filing so
# delivery names a clearer rather than the bot's last chat (86 -> 87). 87 was
# MEASURED by running this case on the REBASED tree (base 7bd8dae), not predicted:
# the branch was first delivered based on c1dafe2 with this literal left at 86, and
# this case is what caught it — CI red on the delivered sha, on exactly the
# additive-column path the note below describes, found by the verifier and not by
# the 25-harness regression set the branch chose for itself. main had since moved
# to 7bd8dae, which adds no column, so the rebase left 87 standing rather than 88.
#
# THIS LITERAL WAS RESOLVED BY ARITHMETIC, NOT BY PICKING A SIDE (2026-08-11), and
# it has now been resolved that way TWICE in one day, by two different branches.
# First pass: DIVE-3218 and DIVE-2272 both forked at 79 and each was internally
# right — 82 and 81 — so either taken verbatim ships a count wrong by the other's
# columns. 79+3+2=84. Second pass, this branch: DIVE-2730 forked from 81 and read
# 82 while main had moved to 84, so the same trap re-armed against the same file
# within the hour. 84+1=85. BOTH numbers were confirmed by running this case
# against the merged tree rather than trusted from the addition.
# The count is asserted literally on purpose — this case exists to catch a canonical
# CREATE that silently drops a column, so it must not derive its own expectation from
# the thing under test.)
#
# NOTE for the next person who merges main into a branch that adds a column: this
# literal is exactly where that merge goes wrong SILENTLY. Two branches each adding
# one column merge with no textual conflict — the CREATE gains both lines — and the
# count is then wrong by one with nothing in the diff to show it. DIVE-2848 landed
# that way: 72 on both sides, 73 after the merge, and the only signal was this case.
# DIVE-2207 landed the same way (86 -> 87): main added the DIVE-2853/3218 columns
# while the branch added gate_answered_nudged_at, the rebase took both with no
# textual conflict, and this literal was the only thing that noticed. 87 was READ
# from this case's own failure detail on the merged tree, not derived by adding one.
#
# AND IT RE-ARMED ON THE SAME BRANCH (87 -> 88, 2026-08-16). DIVE-2207 sat open
# behind a closed row for 11 days; by the time it was rebased for landing, main had
# moved another 61 commits and added one more column, so the 87 this branch had
# already measured-and-fixed once was stale AGAIN. The literal is not wrong once per
# branch, it is wrong once per REBASE — re-read it on every base change, not only
# when you are the one adding the column.
#
# READ IT LIKE THIS, because `bad` takes a detail argument and never prints it, so
# "read it from the failure detail" is not followable as the harness stands:
#   sed -i '41s/.*/bad() { FAIL=$((FAIL+1)); printf "  FAIL %s | %s\\n" "$1" "$2"; }/' <this file>
# run, read `count=`, revert. 88 was obtained that way on base 83d130e, with
# got==want in the same line (so the count was the ONLY thing failing).
#
# 88 -> 90 (DIVE-3430, base 37e7ef0): +graded_verdict, +graded_verdict_at. Read the
# same way — a same-seat CONTROL worktree at origin/main scored 56/0 on this harness
# while the branch scored 55/1, which is what separated "my two columns" from a
# pre-existing tree red before the literal was touched at all. Do that control first:
# editing this number to make a red go away is the one change that cannot fail loudly.
#
# 90 -> 91 (DIVE-3483, base a95bce2): +stranded_pinged_at, the per-row throttle for
# the stranded-on-a-busy-seat sweep arm. Control done as instructed above and BEFORE
# touching the literal: a clean clone at origin/main a95bce2 scored 56/0 on this
# harness while this branch scored 55/1 with got==want, so the count was the only
# thing failing and the one column is the whole delta.
#
# 91 -> 92 (DIVE-3474, merge of origin/main b898240 into dive-3474-a2a-wake):
# +gate_urgent. THIS IS THE COLLISION THE PARAGRAPHS ABOVE PREDICT, and it is the
# first time it has been caught by something other than this literal. Both sides
# independently moved the SAME literal 90 -> 91 — DIVE-3483 for stranded_pinged_at
# on main, DIVE-3474 for gate_urgent on the branch — and each control run was
# correct against its own base. The merged tree has BOTH columns, so 91 is wrong on
# it while looking exactly like a number that was already justified. The value below
# was READ off the merged tree the way this file instructs (patch `bad` to print its
# detail, run, read `count=`, revert): count=92. Do not derive it by adding one.
#
# 92 -> 96 (DIVE-3823): +merge_proof_at/by/ref/cmd, the recorded merge evidence a
# credential-less verifier's close reads. READ off this tree the way this file
# instructs (fresh_tree, tasks_db_init, count pragma_table_info), not derived by
# adding four.
#
# 96 -> 98 (DIVE-4111): +reap_escalated_at/_n, the latch that makes the heartbeat's
# hard-cap auto-pause fire ONCE per (row, owner) instead of on every reap past the
# threshold. READ off this tree the way this file instructs — `bad` patched to print
# its detail, one run, `count=98` with got==want and rc=0, patch reverted — not
# derived by adding two.

# 96 -> 98 (DIVE-4137): +merge_owner/merge_hold_reason, the recorded disposition of
# a graded pull request — WHO owes the merge and WHY, so a hold names the seat that
# can clear it instead of the board re-deriving `maker_agent` per render. READ off
# this tree the way this file instructs, not derived by adding two.
#
# 100 -> 101 (DIVE-4251, 2026-09-11): `verify_forced` — the persisted mirror of
# `verify_optout`, so a row's `--verify` override survives the process that typed
# it. READ off a fresh tasks_db_init on the MERGED tree, as the header above
# instructs; not derived by adding this branch's one-column delta.
#
# 98 -> 100 (DIVE-4111 + DIVE-4137 merge): both branches independently moved the
# same 96-column literal to 98 for different pairs: reap_escalated_at/_n here and
# merge_owner/merge_hold_reason on main. The merged tree contains both pairs, so
# the value below was READ from a fresh tasks_db_init result on the merged tree;
# it was not derived by adding either branch's delta.
#
# 101 -> 102 (DIVE-4324, 2026-09-11): `review_mode` — the persisted filing-time
# reviewer choice (none | check | temp | seat:<agent>), so a row records WHO was
# asked to grade it at the moment it was filed. READ off a fresh tasks_db_init on
# the MERGED tree, as the header above instructs (`bad` patched to print its
# detail, one run, `count=102` with got==want and rc=0, patch reverted); not
# derived by adding this branch's one-column delta.
#
# 102 -> 103 (DIVE-4623, 2026-09-19): `mutant_command` — the persisted negative
# control for a command-graded row (`--mutant=<cmd>`, or `none: <reason>` for the
# audited `--no-mutant` escape), so a `--review=check` grade can prove the check it
# runs is capable of failing. READ off a fresh tasks_db_init on the MERGED tree, as
# the header above instructs (`bad` patched to print its detail, one run,
# `count=103` with got==want and rc=0, patch reverted); not derived by adding this
# branch's one-column delta. Control done first, as the DIVE-3483 entry instructs:
# a same-seat worktree at bare origin/main ce8f463a scored 56/0 on this harness
# while this branch scored 55/1 with got==want, so the count was the only thing
# failing and the one column is the whole delta.
#
# 103 -> 107 (DIVE-4654, 2026-09-20): +merge_landed_at/_sha/_by/_ref, the recorded
# landing of a pull request merged on the FORGE rather than through `task merge` —
# what lets a row leave stage MERGING when the grading seat holds no merge rail.
# READ off a fresh tasks_db_init on the MERGED tree (this branch merged with
# origin/main f21d02d5), as the header above instructs (`bad` patched to print its
# detail, one run, `count=107` with got==want and rc=0, patch reverted); not derived
# by adding this branch's four-column delta. Control done first, as the DIVE-3483
# entry instructs: a same-seat worktree at bare origin/main f21d02d5 scored 56/0 on
# this harness while the merged tree scored 55/1 with got==want, so the count was
# the only thing failing and the four columns are the whole delta. COLLISION, of the
# kind the DIVE-3474 entry above describes: PR #1034 (DIVE-4634) moves this SAME
# literal for +delivery_repo_path/+delivered_sha and was unmerged at this read.
# Whichever of the two lands second must RE-READ off the merged tree — git will
# conflict on this line, and the resolution is a read, not 107 + 2.
#
# 109 -> 113 (DIVE-4778, 2026-09-21): +merge_declined_at/_by/_ref/_reason, the
# recorded refusal of a pull request that is NOT the one that will land — what lets
# a row leave stage MERGING when no merge is owed by anybody, without asserting a
# landing the forge never reported. READ off a fresh tasks_db_init on THIS tree the
# way this file instructs (`bad` patched at line 41 to print its detail, one run,
# `count=113` with rc=0 and got==want, patch reverted); not derived by adding this
# branch's four-column delta. Control done first, as the DIVE-3483 entry instructs:
# a same-seat detached worktree at bare origin/main 5c155882 scored 56/0 on this
# harness while this branch scored 55/1 with got==want, so the count was the ONLY
# thing failing and the four columns are the whole delta.
#
# 113 -> 114 (DIVE-4817, 2026-09-22): +gate_prev_status, the row's status at the
# moment a gate was FILED, so retiring the gate restores it instead of asserting
# 'todo' and dropping an in_progress row out from under the maker still working on
# it. READ off a fresh tasks_db_init on THIS tree the way this file instructs
# (`bad` patched at line 41 to print its detail AND the literal held at 113, one run,
# `count=114` with rc=0 and got==want, both patches reverted); NOT derived as
# 113 + 1. Control done first, as the DIVE-3483 entry instructs: a same-seat
# detached worktree at bare origin/main 9e224524 scored 56/0 on this harness while
# this branch scored 55/1 with got==want, so the count was the ONLY thing failing
# and the one column is the whole delta. The read was reproduced on the pushed tree
# itself (base 13661c22, one commit behind that control) because the branch is
# stacked on the delivered sha rather than rebased -- DIVE-4698 landed in between
# and adds no `tasks` column, which is why both bases read 113 without it.
#
# AND THIS ENTRY IS THE DIVE-4778 ENTRY'S LESSON COLLECTED A THIRD TIME, by the
# delivery below it rather than by CI: the column was added to BOTH the CREATE TABLE
# and `_TASKS_ADDITIVE_COLUMNS`, the branch's own migration arm graded the additive
# half on a pre-existing store, and this harness was still missed -- because the
# maker ran `scripts/changed-harnesses.sh`, which selects the harnesses a diff
# EDITED, and a schema change does not edit the guard whose whole job is to notice
# one. A column-adding diff owes this harness a run even when nothing it touched is
# named in it, and no changed-file selector will ever say so.
#
# AND THIS IS THE ENTRY'S OWN LESSON, paid for once more: the literal was missed on
# the first delivery of this branch and CI caught it (`core-pristine (2)`), because
# the four columns were added to BOTH the CREATE TABLE and `_TASKS_ADDITIVE_COLUMNS`
# and the branch's own migration arm graded only the additive half. The two schema
# lists agreeing is necessary and is not what this arm grades — it grades the COUNT,
# which every column-adding branch must re-read here. A column-adding diff owes this
# harness a run even when nothing it touched is named in the harness.
#
# 107 -> 109 (DIVE-4634, 2026-09-20, the SECOND of the collision the entry above
# predicted): `delivery_repo_path` + `delivered_sha` — the checkout and immutable
# head from which a grader materializes its private detached worktree without
# cloning. This branch's own earlier entry read 105 off ITS tree, before DIVE-4654
# landed; that number is dead and is deliberately not carried forward, because a
# provenance line that names a count nobody can reproduce on the merged tree is
# worse than no line. RE-READ off a fresh tasks_db_init on the MERGED tree, as both
# the header and DIVE-4654's entry instruct, and NOT as 107 + 2: `bad` patched to
# print its detail, one run on the merged tree, `count=109` with rc=0 and got==want,
# patch reverted. Control done first, as the DIVE-3483 entry instructs: this same
# seat's worktree at bare origin/main 00da4a22 scored 56/0 on this harness while the
# merged tree scored 55/1 with got==want, so the count was the only thing failing and
# the two columns are the whole delta. (109 also equals 107 + 2. That it agrees is a
# result, not the method — the arithmetic was not consulted.)

fresh_tree
out=$(tasks_db_init 2>&1); rc=$?
required='delivered_at delivery_ref delivery_ref_iteration escalated_at escalated_by human_evidence park_reason parked_at schedule_tz'
actual=$(sqlite3 "$TASKS_DB" \
  "SELECT name FROM pragma_table_info('tasks')
    WHERE name IN ('delivery_ref','delivered_at','delivery_ref_iteration','parked_at','park_reason','escalated_at','escalated_by','human_evidence','schedule_tz')
    ORDER BY name;" 2>/dev/null | tr '\n' ' ' | sed 's/ $//')
column_count=$(sqlite3 "$TASKS_DB" "SELECT count(*) FROM pragma_table_info('tasks');" 2>/dev/null)
# THE COUNT MOVES WHEN THE SCHEMA MOVES, and that is the arm working rather than
# breaking: it is a CENSUS, so it is invalidated by an ADDED column exactly as
# surely as by a dropped one, and it matches no text a grep for the new column
# would find. 114 -> 115 on DIVE-4833 (+tasks.need_expires_at, the approval
# offer's deadline); 115 -> 116 on DIVE-4899 (+tasks.delivery_companions, the
# pull requests bound beside delivery_ref); 116 -> 118 on DIVE-4911
# (+tasks.gate_renag_failed_at/_via, the re-nag's negative receipt); 118 -> 119
# on DIVE-5348 (+tasks.delivery_unbound, the pull requests a row dropped and why);
# 119 -> 120 on DIVE-5364 (+tasks.last_skip_reason, why a recurring slot was
# skipped — a pace hold now says so); 120 -> 123 on DIVE-5465 (+tasks.need_quote,
# need_quote_file, need_quote_sha, the text a gate asks a person to approve);
# 123 -> 125 on DIVE-5852 (+tasks.tell_me_by/told_at, the filer's opt-in wake);
# 125 -> 126 on DIVE-5913 (+tasks.schedule_tz, a recurring template's zone);
# 126 -> 129 on DIVE-9565 (+model_pick/model_why/model_escalated_at, the Auto
# model pick recorded on the row); 129 -> 130 on DIVE-10059 (+asked_by, who
# handed a row to the owner's AI assistant); 130 -> 132 on DIVE-11021
# (+file_path/file_at, the step's latest output file); 132 -> 133 on DIVE-11118
# (+unparked_at, when a park last ended: the stranded rail's clock); 133 -> 134
# on DIVE-11187 (+verify_command_by, the seat that wrote the stored check);
# 134 -> 135 on DIVE-12039 (+secret_agents, who a secret gate's key is for).
# Anyone adding a column lands here, which is the point — the
# schema and its migration twin are two writes, and this arm is what proves the
# fresh-store half actually produced them.
[[ $rc -eq 0 && "$actual" == "$required" && "$column_count" == "135" ]] \
  && ok "fresh schema: all 135 columns, including the eight former holes and schedule_tz, are present" \
  || bad "fresh schema: init returned a partial tasks table" "rc=$rc count=$column_count got=[$actual] want=[$required] out=$out"

# --- Case 10 (DIVE-2197): migrate arm still rejects a failed ALTER ------------
fresh_tree
tasks_db_init >/dev/null 2>&1
real_sqlite=$(command -v sqlite3)
"$real_sqlite" "$TASKS_DB" "ALTER TABLE tasks DROP COLUMN delivery_ref;"
mkdir -p "$TMP/bin"
cat > "$TMP/bin/sqlite3" <<'SQLITE_SHIM'
#!/usr/bin/env bash
if [[ "${DIVE2197_FAIL_COLUMN:-}" == "delivery_ref" \
      && "$*" == *"ALTER TABLE tasks ADD COLUMN delivery_ref"* ]]; then
  exit 1
fi
exec "$DIVE2197_REAL_SQLITE" "$@"
SQLITE_SHIM
chmod +x "$TMP/bin/sqlite3"
out=$(DIVE2197_FAIL_COLUMN=delivery_ref DIVE2197_REAL_SQLITE="$real_sqlite" \
      PATH="$TMP/bin:$PATH" tasks_db_init 2>&1); rc=$?
actual=$("$real_sqlite" "$TASKS_DB" \
  "SELECT name FROM pragma_table_info('tasks')
    WHERE name IN ('delivery_ref','delivered_at','parked_at','park_reason','escalated_at','escalated_by')
    ORDER BY name;" 2>/dev/null | tr '\n' ' ' | sed 's/ $//')
[[ $rc -ne 0 ]] \
  && ok "failed ALTER: tasks_db_init fails instead of accepting a partial schema" \
  || bad "failed ALTER: init silently returned success" "rc=$rc out=$out"
grep -q 'schema incomplete.*delivery_ref' <<<"$out" \
  && ok "failed ALTER: refusal names the missing column" \
  || bad "failed ALTER: refusal does not identify the hole" "out=$out"
[[ "$actual" == 'delivered_at escalated_at escalated_by park_reason parked_at' ]] \
  && ok "failed ALTER: mutation applied and only delivery_ref remains absent" \
  || bad "failed ALTER: mutation precondition/result is not the intended one-column hole" "got=[$actual]"

# --- Case 11 (DIVE-2808): skip arm retains the resulting-set assertion --------
# Force the gate to lie over a one-column hole. Removing the skip-arm assertion
# makes this mutation green, so the test proves that path is connected too.
fresh_tree
tasks_db_init >/dev/null 2>&1
sqlite3 "$TASKS_DB" "ALTER TABLE tasks DROP COLUMN delivery_ref;"
out=$( ( _tasks_db_migration_needed() {
           _TASKS_DB_GATE_COLUMNS=$(sqlite3 "$TASKS_DB" \
             "SELECT name FROM pragma_table_info('tasks');" 2>/dev/null)
           return 1
         }
         tasks_db_init ) 2>&1); rc=$?
[[ $rc -ne 0 ]] \
  && ok "skip assertion: a lying gate cannot accept a partial schema" \
  || bad "skip assertion: partial schema was silently accepted" "rc=$rc out=$out"
grep -q 'schema incomplete.*delivery_ref' <<<"$out" \
  && ok "skip assertion: refusal names the missing column" \
  || bad "skip assertion: refusal does not identify the hole" "out=$out"

# --- Case 12 (DIVE-2808): gate derives its list from the migration array ------
# Change the array alone. The gate must immediately follow that new requirement,
# and the same array must drive the ALTER that satisfies it.
fresh_tree
tasks_db_init >/dev/null 2>&1
if _tasks_db_migration_needed; then
  bad "derived gate: complete canonical schema unexpectedly needs migration"
else
  ok "derived gate: complete canonical schema takes the skip path"
fi
_TASKS_ADDITIVE_COLUMNS+=('dive2808_probe TEXT')
if _tasks_db_migration_needed; then
  ok "derived gate: array-only column addition enters migration"
else
  bad "derived gate: array-only column addition was ignored"
fi
out=$(_tasks_db_migrate 2>&1); rc=$?
probe=$(sqlite3 "$TASKS_DB" \
  "SELECT count(*) FROM pragma_table_info('tasks') WHERE name='dive2808_probe';" 2>/dev/null)
[[ $rc -eq 0 && "$probe" == "1" ]] \
  && ok "derived gate: migration follows the same array and adds its column" \
  || bad "derived gate: migration did not follow the array" "rc=$rc probe=$probe out=$out"
unset '_TASKS_ADDITIVE_COLUMNS[${#_TASKS_ADDITIVE_COLUMNS[@]}-1]'

# --- Case 13 (DIVE-2808): epoch covers non-tasks migration surfaces -----------
# A tasks-only gate would skip this store because all 72 tasks columns remain.
# A pre-epoch store with a hole elsewhere must run the whole migration once and
# earn the receipt only after the canonical surface is complete.
fresh_tree
tasks_db_init >/dev/null 2>&1
sqlite3 "$TASKS_DB" "ALTER TABLE gate_history DROP COLUMN floor_provenance;
                     DELETE FROM task_prefs WHERE key='schema_epoch';"
if _tasks_db_migration_needed; then
  ok "schema epoch: a non-tasks hole on a pre-epoch store enters migration"
else
  bad "schema epoch: tasks-only currency hid a non-tasks migration"
fi
out=$(tasks_db_init 2>&1); rc=$?
gh_col=$(sqlite3 "$TASKS_DB" \
  "SELECT count(*) FROM pragma_table_info('gate_history') WHERE name='floor_provenance';")
epoch=$(sqlite3 "$TASKS_DB" "SELECT value FROM task_prefs WHERE key='schema_epoch';")
[[ $rc -eq 0 && "$gh_col" == "1" && "$epoch" == "$_TASKS_SCHEMA_EPOCH" ]] \
  && ok "schema epoch: full migration repairs the hole and stamps its receipt" \
  || bad "schema epoch: repair/receipt incomplete" "rc=$rc column=$gh_col epoch=$epoch out=$out"

# --- Case 14 (DIVE-2808): _tasks_schema stays REPLAY-IDEMPOTENT ---------------
# Every statement the canonical block emits is `CREATE ... IF NOT EXISTS`, so
# applying it twice to one store must be a no-op. The migration driver and four
# other harnesses (ledger, rollback_rate, whoami_for_chain, policy_refusals)
# replay it, and they all failed CI at 6e48ee0 with a single bare INSERT in that
# block: "UNIQUE constraint failed: task_prefs.key". Nothing in the tasks-db
# suite was watching the contract, so the break surfaced as four unrelated reds.
# This arm keeps the epoch stamp's call site honest: it belongs to the fresh-init
# path, never to the replayable DDL.
fresh_tree
sqlite3 "$TASKS_DB" < <(_tasks_schema) >/dev/null 2>&1
out=$(sqlite3 "$TASKS_DB" < <(_tasks_schema) 2>&1); rc=$?
[[ $rc -eq 0 ]] \
  && ok "schema replay: applying the canonical schema twice is a no-op" \
  || bad "schema replay: canonical schema is not idempotent" "rc=$rc out=$out"
# And the block must not carry the stamp, which is what made it non-idempotent.
if _tasks_schema | grep -q "schema_epoch"; then
  bad "schema replay: the epoch stamp is back inside the replayable DDL"
else
  ok "schema replay: the epoch stamp stays out of the replayable DDL"
fi
# Belt and braces: a fresh store must still be born stamped, so moving the
# stamp out of the DDL cannot have quietly dropped it.
fresh_tree
tasks_db_init >/dev/null 2>&1
epoch=$(sqlite3 "$TASKS_DB" "SELECT value FROM task_prefs WHERE key='schema_epoch';" 2>/dev/null)
[[ "$epoch" == "$_TASKS_SCHEMA_EPOCH" ]] \
  && ok "schema replay: a fresh store is still born at the current epoch" \
  || bad "schema replay: fresh store lost its epoch stamp" "epoch=$epoch"

# --- Case 15 (DIVE-2808): a legacy store must not be BRICKED by the receipt -----
# The first cut of the epoch asserted every canonical table, index and non-tasks
# column after migrating, and `fail`ed tasks_db_init when that did not hold. It
# cannot hold — the curated migration was never a convergence engine, and
# `CREATE TABLE IF NOT EXISTS` cannot widen an existing table nor index a column
# that is absent — so the assertion took down every `5dive task` invocation on a
# legacy-shaped store. Four unrelated harnesses (ledger, policy_refusals,
# rollback_rate, whoami_for_chain) went red on exactly this fixture shape. This arm
# is that store: init must COMPLETE, and the gate must not re-enter the migration
# forever afterwards.
fresh_tree
sqlite3 "$TASKS_DB" "CREATE TABLE tasks (id INTEGER PRIMARY KEY, ident TEXT);
                     CREATE TABLE supervisor_events (id INTEGER PRIMARY KEY, agent TEXT, classification TEXT);
                     CREATE TABLE policy_refusals (id INTEGER PRIMARY KEY, policy TEXT);"
: > "$STATE_DIR/tasks/.board-initialized"    # pre-existing board (DIVE-1479 guard)
out=$(tasks_db_init 2>&1); rc=$?
[[ $rc -eq 0 ]] \
  && ok "legacy store: tasks_db_init completes rather than failing on an unrepairable surface" \
  || bad "legacy store: init hard-failed on a legacy store" "rc=$rc out=$out"
epoch=$(sqlite3 "$TASKS_DB" "SELECT value FROM task_prefs WHERE key='schema_epoch';" 2>/dev/null)
[[ "$epoch" == "$_TASKS_SCHEMA_EPOCH" ]] \
  && ok "legacy store: a completed migration earns the epoch receipt" \
  || bad "legacy store: no receipt after a successful migration" "epoch=$epoch"
# The receipt must also settle the store: a second init takes the skip path.
if _tasks_db_migration_needed; then
  bad "legacy store: gate still demands migration after a completed one"
else
  ok "legacy store: the receipt settles the gate on the next invocation"
fi
# And the migration must still have done its actual job on this store.
ship=$(sqlite3 "$TASKS_DB" \
  "SELECT count(*) FROM sqlite_schema WHERE type='table' AND name='ship_events';" 2>/dev/null)
[[ "$ship" == "1" ]] \
  && ok "legacy store: the curated migration still ran (ship_events created)" \
  || bad "legacy store: migration did not run" "ship=$ship"

# --- Case 16 (DIVE-2808): the migration SEEDS, it does not only reshape ---------
# `_tasks_db_migrate` re-inserts several task_prefs rows (INSERT OR IGNORE) on every
# pass, so before the gate existed a deleted row healed itself on the next
# invocation, and a fresh store got one on the way in. A gate that reasons only about
# SHAPE drops both: the store is shape-perfect and semantically wrong, which no
# schema comparison can see. tests/whoami_for_chain_unit.sh caught the
# `ledger_started` self-heal half as "H/REACHABILITY: marker did not self-heal";
# nothing was watching the fresh half.
#
# The first cut of this case hand-listed `ledger_started` and stopped there, so the
# SECOND seeded pref — `gate_history_coverage` (DIVE-2133) — went out unguarded and
# reddened tests/gate_history_unit.sh in the nightly sweep only, two cases deep in a
# harness this branch never touched. Enumerating one member of a class is not
# covering the class. So the key set is now DERIVED FROM THE MIGRATION'S OWN SOURCE
# and compared with $_TASKS_SELFHEAL_PREFS in BOTH directions, exactly as Case 12
# derives the column list from the additive array: a seed added to the migration
# without being added to the gate's model reds HERE, at the source of the drift,
# instead of somewhere downstream that happens to read the row.
fresh_tree
tasks_db_init >/dev/null 2>&1
# Parse the seeded keys out of _tasks_db_migrate's body. Two spellings exist in the
# migration (a VALUES tuple and a SELECT projection), so take the first single-quoted
# literal within three lines of the INSERT. Scoped to the function body on purpose:
# `schema_epoch` is stamped elsewhere and is already the gate's first arm.
mapfile -t SEEDED_KEYS < <(
  awk '
    /^_tasks_db_migrate\(\)/      { inf = 1; next }
    inf && /^}/                   { inf = 0 }
    inf && /INSERT OR IGNORE INTO task_prefs/ { grab = 3 }
    grab > 0 {
      if (match($0, /'"'"'[A-Za-z_][A-Za-z0-9_]*'"'"'/)) {
        print substr($0, RSTART + 1, RLENGTH - 2); grab = 0; next
      }
      grab--
    }
  ' "$SRC/lib/tasks_db.sh" | LC_ALL=C sort -u
)
printf '%s\n' ${SEEDED_KEYS[@]+"${SEEDED_KEYS[@]}"} | LC_ALL=C sort -u > "$TMP/seeded.txt"
printf '%s\n' "${_TASKS_SELFHEAL_PREFS[@]}"      | LC_ALL=C sort -u > "$TMP/modelled.txt"
# Liveness: a parse that finds nothing would make both comparisons below vacuous, and
# a silently-empty derivation is the same failure mode as a gate that never fires.
(( ${#SEEDED_KEYS[@]} >= 2 )) \
  && ok "seed drift: the derivation really read seeds out of the migration (${#SEEDED_KEYS[@]})" \
  || bad "seed drift: derived NO seeds — the parse broke, so the two arms below prove nothing" \
         "keys=[${SEEDED_KEYS[*]-}]"
unmodelled=$(LC_ALL=C comm -23 "$TMP/seeded.txt" "$TMP/modelled.txt" | tr '\n' ' ' | sed 's/ $//')
phantom=$(LC_ALL=C comm -13 "$TMP/seeded.txt" "$TMP/modelled.txt" | tr '\n' ' ' | sed 's/ $//')
[[ -z "$unmodelled" ]] \
  && ok "seed drift: every pref the migration seeds is in the gate's model" \
  || bad "seed drift: the migration seeds a pref the gate does not know about (it will be skipped away)" \
         "unmodelled=[$unmodelled]"
[[ -z "$phantom" ]] \
  && ok "seed drift: the gate models no pref the migration cannot re-seed" \
  || bad "seed drift: gate demands a pref the migration never writes (every invocation would re-migrate)" \
         "phantom=[$phantom]"

# Behaviour, per modelled key: born on a fresh store, self-heals when deleted from an
# otherwise-current store, and the healed store settles back onto the skip path.
for seed_key in "${_TASKS_SELFHEAL_PREFS[@]}"; do
  fresh_tree
  tasks_db_init >/dev/null 2>&1
  marker=$(sqlite3 "$TASKS_DB" "SELECT count(*) FROM task_prefs WHERE key='$seed_key';" 2>/dev/null)
  [[ "$marker" == "1" ]] \
    && ok "seed $seed_key: a FRESH store is born with it" \
    || bad "seed $seed_key: fresh store lacks it (the reader sees absence, not a stamped boundary)" "marker=$marker"
  sqlite3 "$TASKS_DB" "DELETE FROM task_prefs WHERE key='$seed_key';"
  if _tasks_db_migration_needed; then
    ok "seed $seed_key: a missing row on a shape-perfect store still enters migration"
  else
    bad "seed $seed_key: shape-only gate skipped a store that lost a seeded row"
  fi
  out=$(tasks_db_init 2>&1); rc=$?
  marker=$(sqlite3 "$TASKS_DB" "SELECT count(*) FROM task_prefs WHERE key='$seed_key';" 2>/dev/null)
  [[ $rc -eq 0 && "$marker" == "1" ]] \
    && ok "seed $seed_key: it self-heals through tasks_db_init" \
    || bad "seed $seed_key: no self-heal" "rc=$rc marker=$marker out=$out"
  if _tasks_db_migration_needed; then
    bad "seed $seed_key: store never settles — every invocation re-migrates"
  else
    ok "seed $seed_key: a healed store settles back onto the skip path"
  fi
done

# --- Case 17 (DIVE-2808): the canonical CREATE and the additive array PARTITION -
# The row warned about a THIRD copy of the column list drifting. Merging main into
# this branch produced a FOURTH axis nobody had named: DIVE-2853 added
# recurring_stall_escalated_at to the canonical CREATE *and* to the old inline
# migration list, and because this branch replaces that inline list with
# $_TASKS_ADDITIVE_COLUMNS, the textual conflict resolved cleanly while the array
# silently lost the column. Canonical had 72, the array drove 59, and a legacy store
# would never have been given the 72nd. Nothing was watching, because both of the
# guards that exist compare a store to the ARRAY -- so an array that is short of
# canonical is invisible to them by construction.
#
# So: the canonical tasks surface must partition exactly into a pinned BASE set (the
# columns of the original table, which no migration ever adds) and the additive
# array. Both directions matter and fail differently:
#   - a canonical column in neither  => a legacy store never receives it
#   - an array entry not in canonical => a fresh store is born needing migration
# The base set is written out literally. That is the point: growing the canonical
# CREATE must force an explicit decision here rather than passing silently.
fresh_tree
tasks_db_init >/dev/null 2>&1
base_want='assignee body created_at created_by done_at id ident parent_id priority started_at status title updated_at'
sqlite3 "$TASKS_DB" "SELECT name FROM pragma_table_info('tasks');" | LC_ALL=C sort > "$TMP/canon.txt"
printf '%s\n' "${_TASKS_ADDITIVE_COLUMNS[@]}" | awk '{print $1}' | LC_ALL=C sort > "$TMP/arr.txt"
# LC_ALL=C on both sides: sqlite orders bytewise, and a locale-collated sort puts
# `_` on the other side of the letters, which makes comm print bogus differences.
base_got=$(LC_ALL=C comm -23 "$TMP/canon.txt" "$TMP/arr.txt" | tr '\n' ' ' | sed 's/ $//')
orphans=$(LC_ALL=C comm -13 "$TMP/canon.txt" "$TMP/arr.txt" | tr '\n' ' ' | sed 's/ $//')
[[ "$base_got" == "$base_want" ]] \
  && ok "schema partition: canonical minus the additive array is exactly the base set" \
  || bad "schema partition: a canonical column is in NO migration list (a legacy store never gets it)" \
         "unexpected=[$base_got] want=[$base_want]"
[[ -z "$orphans" ]] \
  && ok "schema partition: every additive-array column exists in the canonical CREATE" \
  || bad "schema partition: array names a column the canonical CREATE lacks (fresh store born needing migration)" \
         "orphans=[$orphans]"

echo
echo "tasks-db restore guard: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
