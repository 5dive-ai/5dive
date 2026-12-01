#!/usr/bin/env bash
# DIVE-9724: a pack's demo page (demo/) survives agent export -> import -> export.
# The copy helper is third-party-input safe (links, subfolders, odd names and
# oversize folders never travel), and cmd_export / cmd_import call it.
set -uo pipefail
# DIVE-2211: name the tree this harness grades (tests/lib/grading_tree.sh).
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
cd "$(dirname "$0")/.." || exit 1
SRC=src; TMP=$(mktemp -d /tmp/pack-demo.XXXXXX)
trap 'rc=$?; rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT
for f in header.sh lib/error_codes.sh lib/output.sh cmd_pack.sh; do
  # shellcheck disable=SC1090
  source "$SRC/$f"
done
set +e
P=0; F=0
ok(){ P=$((P+1)); printf 'ok   %s\n' "$1"; }
bad(){ F=$((F+1)); printf 'FAIL %s\n' "$1" >&2; }

# A seat's ~/.claude with a demo: demo.json, a video and two pictures (bytes, not media).
seat="$TMP/seat/.claude"; mkdir -p "$seat/demo"
printf '{"demoVersion":1,"video":{"src":"video.mp4","poster":"poster.jpg","seconds":42},"examples":[]}\n' >"$seat/demo/demo.json"
head -c 4096 /dev/urandom >"$seat/demo/video.mp4"
head -c 512 /dev/urandom >"$seat/demo/poster.jpg"
head -c 256 /dev/urandom >"$seat/demo/shop.jpg"

# T1-T3: export -> tarball -> import -> export again, byte for byte.
stage="$TMP/stage"; mkdir -p "$stage"
_pack_demo_export "$seat" "$stage" 2>/dev/null
diff -r "$seat/demo" "$stage/demo" >/dev/null && ok "T1 export puts ~/.claude/demo into the pack's demo/" || bad "T1 export staged demo/"
tar -czf "$TMP/pack.tar.gz" -C "$stage" . && mkdir -p "$TMP/in" && tar -xzf "$TMP/pack.tar.gz" -C "$TMP/in"
seat2="$TMP/seat2/.claude"; mkdir -p "$seat2"
_pack_demo_import "$TMP/in" "$seat2" "$(id -un)" 2>/dev/null
diff -r "$seat/demo" "$seat2/demo" >/dev/null && ok "T2 import keeps the pack's demo at ~/.claude/demo" || bad "T2 import kept demo"
stage2="$TMP/stage2"; mkdir -p "$stage2"
_pack_demo_export "$seat2" "$stage2" 2>/dev/null
diff -r "$seat/demo" "$stage2/demo" >/dev/null && ok "T3 the re-export carries the same demo, byte for byte" || bad "T3 re-export"

# T4: no demo, nothing new: no folder appears on either side.
empty="$TMP/empty/.claude"; mkdir -p "$empty"; st="$TMP/st4"; mkdir -p "$st"
_pack_demo_export "$empty" "$st" 2>/dev/null
[[ ! -e "$st/demo" ]] && ok "T4 an agent without a demo exports no demo/" || bad "T4 empty export made demo/"
# T5: a pack without demo/ leaves the seat's own demo alone.
_pack_demo_import "$st" "$seat2" "$(id -un)" 2>/dev/null
[[ -f "$seat2/demo/video.mp4" ]] && ok "T5 importing a pack with no demo keeps the seat's demo" || bad "T5 demo wiped"

# T6-T9: third-party input. A link, a subfolder, a dot file and an odd name never travel.
evil="$TMP/evil/demo"; mkdir -p "$evil/sub"
cp "$seat/demo/demo.json" "$evil/"
ln -s /etc/hostname "$evil/link.jpg"
echo x >"$evil/sub/inner.jpg"; echo x >"$evil/.hidden"; echo x >"$evil/Bad Name.jpg"
_pack_demo_copy "$evil" "$TMP/out6"; rc=$?
[[ $rc == 0 && -f "$TMP/out6/demo.json" ]] && ok "T6 a demo with junk still copies its real files" || bad "T6 rc=$rc"
[[ ! -e "$TMP/out6/link.jpg" ]] && ok "T7 a symlink never travels" || bad "T7 link copied"
[[ ! -e "$TMP/out6/sub" && ! -e "$TMP/out6/.hidden" ]] && ok "T8 a subfolder or a dot file never travels" || bad "T8 sub/dot copied"
[[ ! -e "$TMP/out6/Bad Name.jpg" ]] && ok "T9 a name that is not plain never travels" || bad "T9 odd name copied"

# T10: demo.json that is not JSON is refused, and nothing is left behind.
nj="$TMP/nj/demo"; mkdir -p "$nj"; echo 'not json' >"$nj/demo.json"; echo x >"$nj/a.jpg"
mkdir -p "$TMP/out10"; echo old >"$TMP/out10/keep"
_pack_demo_copy "$nj" "$TMP/out10/demo"; rc=$?
[[ $rc == 2 && ! -e "$TMP/out10/demo" ]] && ok "T10 a demo.json that is not JSON is refused (rc 2), nothing copied" || bad "T10 rc=$rc"
# T11: no demo.json at all is 'nothing to copy', not a refusal.
mkdir -p "$TMP/nd/demo"; echo x >"$TMP/nd/demo/a.jpg"
_pack_demo_copy "$TMP/nd/demo" "$TMP/out11"; rc=$?
[[ $rc == 1 && ! -e "$TMP/out11" ]] && ok "T11 a folder with no demo.json copies nothing (rc 1)" || bad "T11 rc=$rc"
# T12-T13: the caps. Over the file count or the byte total: refused, the half copy removed.
many="$TMP/many/demo"; mkdir -p "$many"; cp "$seat/demo/demo.json" "$many/"
for i in $(seq 1 12); do echo "$i" >"$many/p$i.jpg"; done
_pack_demo_copy "$many" "$TMP/out12"; rc=$?
[[ $rc == 2 && ! -e "$TMP/out12" ]] && ok "T12 more than ${PACK_DEMO_MAX_FILES} files is refused, nothing left" || bad "T12 rc=$rc"
( PACK_DEMO_MAX_BYTES=1000; _pack_demo_copy "$seat/demo" "$TMP/out13" ); rc=$?
[[ $rc == 2 && ! -e "$TMP/out13" ]] && ok "T13 over the byte cap is refused, nothing left" || bad "T13 rc=$rc"
# T14: a refused import warns in words and leaves no folder.
mkdir -p "$TMP/st14/demo"; echo 'nope' >"$TMP/st14/demo/demo.json"; seat14="$TMP/s14/.claude"; mkdir -p "$seat14"
w=$(_pack_demo_import "$TMP/st14" "$seat14" "$(id -un)" 2>&1)
[[ "$w" == *"demo page was not kept"* && ! -e "$seat14/demo" ]] && ok "T14 a refused demo is named on import and not kept" || bad "T14 w=$w"

# T15-T18: the wiring. cmd_export stages it before the tarball, cmd_import keeps it,
# the single-file export says it dropped it, and the helpers sit beside their call sites.
exp=$(sed -n '/^cmd_export()/,/^}/p' "$SRC/cmd_pack.sh")
imp=$(sed -n '/^cmd_import()/,/^}/p' "$SRC/cmd_pack.sh")
grep -q '_pack_demo_export "\$cdir" "\$stage"' <<<"$exp" && ok "T15 cmd_export stages ~/.claude/demo" || bad "T15 export wiring"
grep -q '_pack_demo_import "\$stage" "\$cdir" "agent-\${as}"' <<<"$imp" && ok "T16 cmd_import keeps demo/ for the seat" || bad "T16 import wiring"
grep -q 'dropped the demo page' <<<"$exp" && ok "T17 the single-file export names the dropped demo" || bad "T17 agents-md warn"
grep -q '^_pack_demo_copy() {' "$SRC/cmd_pack.sh" && grep -q '^_pack_demo_import() {' "$SRC/cmd_pack.sh" && ok "T18 the helpers live in cmd_pack.sh, beside their call sites" || bad "T18 helpers outside cmd_pack.sh"

echo "pack_demo_unit: $P passed, $F failed"
(( F == 0 ))
