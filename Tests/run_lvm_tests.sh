#!/usr/bin/env bash
# ext2/3/4 inside an LVM2 logical volume, read-only.
#
# What is claimed, and so what is tested: a volume group on ONE physical
# volume, logical volumes made of linear segments only, reached directly or
# inside a LUKS container. Everything else -- a group across two physical
# volumes, striped, RAID, mirrored, thin, cached, snapshotted -- is refused
# by name, and each refusal has a cell here that was red before the reader
# existed.
#
# The oracle is never our own reader. Every fixture was made by real LVM
# (Tests/make_lvm_fixtures.sh; the committed ones live in
# Tests/fixtures/lvm), and beside each is what Linux read: the sha256 of every
# file from a read-only mount, and LVM's own segment table. The reader has to
# reproduce both. A mapper that sent one extent to the wrong place would read
# a block that names a different offset, and could not compare equal.
#
# Three parts:
#   * the committed fixtures -- needs nothing but this checkout, so it runs
#     on the macOS CI runner, which has no Docker;
#   * metadata that LVM would never write, made by Tests/lvm_meta.py with
#     checksums that are right, so the bounds checks are what refuses it;
#   * LVM inside LUKS1 and LUKS2, built live -- needs a Linux oracle, and
#     only this part skips without one.
#
# Runs unattended. Writes build/lvm-report.txt.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/Tests/lib.sh"

DUMP="$ROOT/build/bin/ext4dump"
REPLAY="$ROOT/build/bin/lvm_replay"
FIX="$ROOT/Tests/fixtures/lvm"
WORK="$ROOT/build/lvm"
REPORT="$ROOT/build/lvm-report.txt"
META=(python3 -I "$ROOT/Tests/lvm_meta.py")

note() { echo "$*" | tee -a "$REPORT"; }
ok()   { PASS=$((PASS+1)); note "  ok    $1"; }
bad()  { FAIL=$((FAIL+1)); note "  FAIL  $1"; [ $# -gt 1 ] && note "        $2"; return 0; }
expect_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$2] got [$3]"; fi; }
expect_has() { case "$3" in *"$2"*) ok "$1" ;; *) bad "$1" "expected [$2] in [$3]" ;; esac; }

[ -x "$DUMP" ] || { echo "build first: make tools"; exit 1; }
command -v python3 >/dev/null || { echo "python3 is needed for the metadata cells"; exit 1; }

rm -rf "$WORK"; mkdir -p "$WORK"
: > "$REPORT"

fx() { gunzip -c "$FIX/$1.img.gz" > "$WORK/$1.img"; }
# What the reader says about the volume group, one field.
lvm_field() {  # lvm_field <img> <field> [env...]
  local img="$1" f="$2"; shift 2
  env "$@" "$DUMP" "$img" lvm 2>/dev/null | sed -n "s/^$f: *//p"
}
# Its segment lines, in the oracle's four columns.
lvm_segments() {  # lvm_segments <img> [env...]
  local img="$1"; shift
  env "$@" "$DUMP" "$img" lvm 2>/dev/null | awk '$1 == "segment" { print $2, $3, $4, $5 }' | LC_ALL=C sort
}
# Why opening a logical volume was refused: the "lvm:" line, or nothing.
lv_refusal() {  # lv_refusal <img> <lv> [env...]
  local img="$1" lv="$2"; shift 2
  env "$@" EXT4DUMP_LV="$lv" "$DUMP" "$img" probe 2>&1 >/dev/null | sed -n 's/^lvm: *//p' | head -1
}

# Every file Linux read, read back through the mapper, byte for byte -- and
# no file Linux did not have.
compare_lv() {  # compare_lv <what> <img> <lv> <manifest> [env...]
  local what="$1" img="$2" lv="$3" man="$4"; shift 4
  local want got sum path s wrong=0 n=0
  want=$(cut -c67- "$man" | LC_ALL=C sort)
  got=$(env "$@" EXT4DUMP_LV="$lv" "$DUMP" "$img" ls / 2>/dev/null \
          | awk '$1 == "file" { print $NF }' | LC_ALL=C sort)
  if [ -n "$want" ] && [ "$got" = "$want" ]; then
    ok "$what: the same $(printf '%s\n' "$want" | wc -l | tr -d ' ') files as Linux"
  else
    bad "$what: the same files as Linux" "linux: $(echo $want) / ours: $(echo $got)"
  fi
  while read -r sum path; do
    n=$((n+1))
    s=$(env "$@" EXT4DUMP_LV="$lv" "$DUMP" "$img" cat "$path" 2>/dev/null | sha256)
    [ "$s" = "$sum" ] || { wrong=$((wrong+1)); note "        differs: $path"; }
  done < "$man"
  if [ "$n" -gt 0 ] && [ "$wrong" -eq 0 ]; then
    ok "$what: every file's bytes equal what Linux read ($n files)"
  else
    bad "$what: every file's bytes equal what Linux read" "$wrong of $n differ"
  fi
}

note "########## LVM ##########"
note ""
note "the committed fixtures (made by LVM, read by Linux)"
note ""

for f in single segments named largest wrapped mixed multipv striped raid1 mirror thin cache snapshot; do
  fx "$f"
done

# A physical volume is still not ext, and the probe still says what it is:
# reaching the filesystem is opt-in, through the logical volume.
expect_eq "a physical volume on its own is not ext" "NOT_EXT" \
  "$("$DUMP" "$WORK/single.img" probe 2>/dev/null | sed -n 's/^verdict: *//p')"
expect_eq "and the probe still names it" "an LVM physical volume" \
  "$("$DUMP" "$WORK/single.img" probe 2>/dev/null | sed -n 's/^contains: *//p')"

# LVM's own segment table, reproduced -- including the LV whose second
# segment sits BEFORE its first on the physical volume.
for f in single segments named largest wrapped mixed snapshot; do
  expect_eq "$f: the segment table is LVM's own" \
    "$(cat "$FIX/$f.segments")" "$(lvm_segments "$WORK/$f.img")"
done
expect_eq "the volume group's name is read, dash and all" "xubuntu-vg" \
  "$(lvm_field "$WORK/named.img" "volume group")"
expect_eq "and the extent size, in sectors" "2048" \
  "$(lvm_field "$WORK/single.img" "extent size")"

note ""
note "choosing the volume (FSKit presents one per device)"
note ""

expect_eq "one LV with ext on it: that one" "root (the only logical volume holding an ext filesystem)" \
  "$(lvm_field "$WORK/single.img" chosen)"
expect_eq "nothing passed over when there was nothing else" "" \
  "$(lvm_field "$WORK/single.img" "passed over")"
# home is the bigger of the two, so the name has to win over the size.
expect_eq "several: the one named root, even when it is not the largest" "root (named root)" \
  "$(lvm_field "$WORK/named.img" chosen)"
expect_eq "and the others are named, with what is on them" "swap_1 (swap), home (ext4)" \
  "$(lvm_field "$WORK/named.img" "passed over")"
expect_eq "several and no root: the largest holding ext" \
  "big (the largest logical volume holding an ext filesystem)" \
  "$(lvm_field "$WORK/largest.img" chosen)"
expect_eq "and an LV with nothing on it is passed over as such" "small (ext2), blank (not ext)" \
  "$(lvm_field "$WORK/largest.img" "passed over")"
expect_eq "a refused LV does not stop a linear one beside it" \
  "root (the only logical volume holding an ext filesystem)" \
  "$(lvm_field "$WORK/mixed.img" chosen)"
expect_eq "and is passed over by what it is" "pool (thin pool), data (thin-provisioned)" \
  "$(lvm_field "$WORK/mixed.img" "passed over")"

# An ext filesystem this driver cannot read is not a candidate while one it
# can read is there: named root, it won by its name, and the device was
# declined although home would have mounted. The block size shift, made
# impossible, is the probe's first refusal, ahead of any checksum.
unreadable_root() {  # unreadable_root <fixture>: copy it to cell.img, root's ext made unsupported
  local off ext pe
  cp "$WORK/$1.img" "$WORK/cell.img"
  off=$(lvm_field "$WORK/cell.img" "data offset")
  ext=$(( $(lvm_field "$WORK/cell.img" "extent size") * 512 ))
  pe=$("$DUMP" "$WORK/cell.img" lvm 2>/dev/null | awk '$1 == "segment" && $2 == "root" && $3 == 0 { print $5 }')
  printf '\007\000\000\000' | dd of="$WORK/cell.img" bs=1 seek=$(( off + pe * ext + 1024 + 24 )) \
    conv=notrunc 2>/dev/null
}
unreadable_root named
expect_eq "an ext filesystem that cannot be read does not win by its name" \
  "home (the only logical volume holding an ext filesystem Ext4Mac can read)" \
  "$(lvm_field "$WORK/cell.img" chosen)"
expect_eq "and is passed over as what it is" "root (ext, unsupported), swap_1 (swap)" \
  "$(lvm_field "$WORK/cell.img" "passed over")"
# Alone, it is still chosen: the refusal that names its ext problem is the
# one its owner should hear, not "no logical volume holds ext".
unreadable_root single
expect_eq "but alone it is still chosen, so its own refusal can be told" \
  "root (the only logical volume holding an ext filesystem)" \
  "$(lvm_field "$WORK/cell.img" chosen)"

note ""
note "reading through the mapper, against what Linux read"
note ""

compare_lv "single" "$WORK/single.img" root "$FIX/single.root.sha256"
compare_lv "three segments out of order" "$WORK/segments.img" root "$FIX/segments.root.sha256"
compare_lv "named: root" "$WORK/named.img" root "$FIX/named.root.sha256"
compare_lv "named: home, asked for by name" "$WORK/named.img" home "$FIX/named.home.sha256"
compare_lv "largest: big, ext3" "$WORK/largest.img" big "$FIX/largest.big.sha256"
compare_lv "largest: small, ext2" "$WORK/largest.img" small "$FIX/largest.small.sha256"
compare_lv "metadata that wraps the ring" "$WORK/wrapped.img" root "$FIX/wrapped.root.sha256"
compare_lv "root beside a thin pool" "$WORK/mixed.img" root "$FIX/mixed.root.sha256"
# The rule, not a name: what the extension does.
compare_lv "EXT4DUMP_LV=auto picks by the rule" "$WORK/named.img" auto "$FIX/named.root.sha256"

expect_eq "an LV that is not there is refused by name" \
  "no logical volume named nosuch in the LVM volume group single-vg" \
  "$(lv_refusal "$WORK/single.img" nosuch)"
# Something that is not LVM: root's ext filesystem, cut out of the single
# fixture where the reader says it lies. Not a generated fixture such as
# Tests/fixtures/ext4_64m.img, which exists only once another suite has made
# it, so this cell failed on a fresh checkout.
off=$(lvm_field "$WORK/single.img" "data offset")
ext=$(( $(lvm_field "$WORK/single.img" "extent size") * 512 ))
read -r count pe <<<"$("$DUMP" "$WORK/single.img" lvm 2>/dev/null \
  | awk '$1 == "segment" && $2 == "root" { print $4, $5 }')"
tail -c +$(( off + pe * ext + 1 )) "$WORK/single.img" | head -c $(( count * ext )) > "$WORK/notlvm.img"
expect_eq "root cut out of its physical volume is ext" "SINGLE" \
  "$("$DUMP" "$WORK/notlvm.img" probe 2>/dev/null | sed -n 's/^label: *//p')"
expect_eq "LVM on something that is not LVM is refused" "this is not an LVM physical volume" \
  "$(lv_refusal "$WORK/notlvm.img" auto)"

note ""
note "out of scope, refused by name (red before the reader existed)"
note ""

refused() {  # refused <what> <fixture> <expected reason fragment> [lv]
  local r
  r=$(lvm_field "$WORK/$2.img" refused)
  expect_has "$1" "$3" "$r"
  # And the same refusal when the volume is asked for outright: no path
  # around it by naming the LV.
  r=$(lv_refusal "$WORK/$2.img" "${4:-auto}")
  expect_has "$1, also when asked for by name" "$3" "$r"
}
refused "a group across two physical volumes" multipv \
  "the LVM volume group multipv-vg spans 2 physical volumes" root
refused "a striped LV" striped "the LVM logical volume data is striped (2 stripes)" data
refused "a RAID LV" raid1 "the LVM logical volume data is RAID (raid1)" data
refused "a mirrored LV" mirror "the LVM logical volume data is mirrored" data
refused "a thin LV" thin "the LVM logical volume data is thin-provisioned" data
refused "a cached LV" cache "the LVM logical volume data is cached" data
# The origin holds a perfectly good ext4 -- and is still refused.
refused "a snapshot's origin" snapshot "the LVM logical volume data has a snapshot" data
expect_has "and the snapshot itself" "the LVM logical volume snap is a snapshot" \
  "$(lv_refusal "$WORK/snapshot.img" snap)"
expect_has "every refusal says what would be read instead" "linear logical volumes" \
  "$(lvm_field "$WORK/thin.img" refused)"

note ""
note "read-only, and never formatted over"
note ""

before=$(md5of "$WORK/single.img")
out=$(EXT4DUMP_LV=root "$DUMP" "$WORK/single.img" mkdir /x 2>&1)
rc=$?
[ $rc -ne 0 ] && ok "a write through the mapper fails" || bad "a write through the mapper fails" "$out"
expect_eq "and the physical volume is untouched" "$before" "$(md5of "$WORK/single.img")"
out=$(EXT4DUMP_LV=root "$DUMP" "$WORK/single.img" format 2>&1)
rc=$?
[ $rc -ne 0 ] && ok "a format inside a logical volume fails" || bad "a format inside a logical volume fails" "$out"
expect_eq "and changes nothing" "$before" "$(md5of "$WORK/single.img")"
out=$("$DUMP" "$WORK/single.img" format 2>&1)
rc=$?
[ $rc -ne 0 ] && ok "a format over a physical volume fails" || bad "a format over a physical volume fails" "$out"
expect_has "and says why" "LVM physical volume" "$out"
expect_eq "and changes nothing" "$before" "$(md5of "$WORK/single.img")"

note ""
note "metadata LVM would never write (checksums right, contents not)"
note ""

# Only as trustworthy as its checksums: they must agree with LVM's.
crc_ok=0
for f in single segments named largest wrapped mixed multipv striped raid1 mirror thin cache snapshot; do
  [ "$("${META[@]}" check "$WORK/$f.img" 2>&1)" = ok ] && crc_ok=$((crc_ok+1))
done
expect_eq "the helper's checksums agree with LVM's on every fixture" 13 "$crc_ok"

damaged() {  # damaged <what> <img> <expected fragment>
  local r
  r=$(lvm_field "$1" refused)
  expect_has "$2" "$3" "$r"
}
# A copy of single.img per cell; each cell breaks one thing.
cell() { cp "$WORK/single.img" "$WORK/cell.img"; }
flip() { printf '\377' | dd of="$WORK/cell.img" bs=1 seek="$1" conv=notrunc 2>/dev/null; }
text_edit() {  # text_edit <sed-expression>: rewrite the metadata text, checksums fixed
  "${META[@]}" text "$WORK/cell.img" | sed -E "$1" > "$WORK/cell.txt"
  "${META[@]}" put "$WORK/cell.img" "$WORK/cell.txt"
}

# The label is in sector 1 on these: offset 512.
cell; flip $((512 + 48))
damaged "$WORK/cell.img" "a label whose checksum is wrong" "the LVM label's checksum does not match"
cell; flip $((4096 + 300))
damaged "$WORK/cell.img" "a metadata area header whose checksum is wrong" \
  "the LVM metadata area header's checksum does not match"
cell; flip $((4096 + 1536 + 40))
damaged "$WORK/cell.img" "metadata text whose checksum is wrong" \
  "the LVM metadata text's checksum does not match"

cell; "${META[@]}" rlocn "$WORK/cell.img" size 2000000
damaged "$WORK/cell.img" "a text larger than its ring" "LVM metadata is damaged"
cell; "${META[@]}" rlocn "$WORK/cell.img" offset 100
damaged "$WORK/cell.img" "a text that starts inside the area's own header" "LVM metadata is damaged"
cell; "${META[@]}" mda "$WORK/cell.img" start 8192
damaged "$WORK/cell.img" "an area header that is not where the label says" "LVM metadata is damaged"
cell; "${META[@]}" pvh "$WORK/cell.img" mda_offset 999999999999
damaged "$WORK/cell.img" "a metadata area past the end of the device" "LVM metadata is damaged"
cell; "${META[@]}" pvh "$WORK/cell.img" mda_size 100
damaged "$WORK/cell.img" "a metadata area smaller than its own header" "LVM metadata is damaged"

cell; text_edit 's/^extent_size = .*/extent_size = 0/'
damaged "$WORK/cell.img" "an extent size of zero" "LVM metadata is damaged"
cell; text_edit 's/^extent_size = .*/extent_size = 99999999999999999999999/'
damaged "$WORK/cell.img" "a number that does not fit in 64 bits" "LVM metadata is damaged"
cell; text_edit 's/^pv0 \{/pv0 {{/'
damaged "$WORK/cell.img" "a brace too many" "LVM metadata is damaged"
cell; text_edit 's/^id = "(.*)"$/id = "\1/'
damaged "$WORK/cell.img" "a string that never ends" "LVM metadata is damaged"
cell; printf 'v {\n%s\n' "$(printf 'a {%.0s' $(seq 1 5000))" > "$WORK/cell.txt"
"${META[@]}" put "$WORK/cell.img" "$WORK/cell.txt"
damaged "$WORK/cell.img" "five thousand nested sections" "LVM metadata is damaged"
cell; text_edit 's/^id = "[^"]*"$/&/; /^pv0 \{/,/^\}/ s/^id = ".*"/id = "AAAAAA-AAAA-AAAA-AAAA-AAAA-AAAA-AAAAAA"/'
damaged "$WORK/cell.img" "metadata that does not list this physical volume" \
  "does not list this physical volume"

# Bounds on what a segment may address: refused for the LV, not crashed on.
cell; text_edit '/^stripes = \[/,/\]/ s/^"pv0", 0$/"pv0", 20/'
expect_has "a segment past the end of the physical volume" \
  "the LVM logical volume root maps past the end of its physical volume" \
  "$(lvm_field "$WORK/cell.img" refused)"
cell; text_edit 's/^pe_count = .*/pe_count = 100/; /^stripes = \[/,/\]/ s/^"pv0", 0$/"pv0", 90/'
expect_has "a segment past the end of the device" \
  "the LVM logical volume root extends past the end of the device" \
  "$(lvm_field "$WORK/cell.img" refused)"
cell; text_edit '/^stripes = \[/,/\]/ s/^"pv0", 0$/"pv7", 0/'
expect_has "a segment on a physical volume that is not this one" \
  "the LVM logical volume root is not on this physical volume" \
  "$(lvm_field "$WORK/cell.img" refused)"
cell; text_edit 's/^start_extent = 0$/start_extent = 3/'
expect_has "segments that leave a hole in the LV" \
  "the LVM logical volume root has segments that do not add up" \
  "$(lvm_field "$WORK/cell.img" refused)"
# A segment that does not parse, after two that did. The volume is refused,
# and keeps nothing of what was read before the bad one: lvm.h promises no
# segments for a volume that is not linear throughout.
cp "$WORK/segments.img" "$WORK/cell.img"
text_edit '/^segment3 \{/,/^\}/{/^type = /d;}'
expect_has "a segment with no type, after good ones" \
  "the LVM logical volume root has segments that do not add up" \
  "$(lvm_field "$WORK/cell.img" refused)"
expect_eq "and none of its segments are listed" "" "$(lvm_segments "$WORK/cell.img")"
head -c $((1024 * 1024 + 65536)) "$WORK/cell.img" > "$WORK/replay-badsegment.bin"
head -c $((6 * 1024 * 1024)) "$WORK/single.img" > "$WORK/cell.img"
expect_has "a device cut short under its LV" \
  "the LVM logical volume root extends past the end of the device" \
  "$(lvm_field "$WORK/cell.img" refused)"

# The fuzz target's own replay, over the real thing: whatever libFuzzer has
# not yet found, these at least go through the whole parser cleanly.
if [ -x "$REPLAY" ]; then
  for f in single segments named wrapped mixed multipv striped raid1 mirror thin cache snapshot; do
    head -c $((1024 * 1024 + 65536)) "$WORK/$f.img" > "$WORK/replay-$f.bin"
  done
  if "$REPLAY" "$WORK"/replay-*.bin >"$WORK/replay.log" 2>&1; then
    ok "the fuzz target replays every fixture's metadata"
  else
    bad "the fuzz target replays every fixture's metadata" "$(tail -3 "$WORK/replay.log")"
  fi
else
  bad "the fuzz target replays every fixture's metadata" "$REPLAY is not built (make tools)"
fi

note ""
note "LVM inside LUKS1 and LUKS2, built live"
note ""

if ! have_linux; then
  note "  skipped: $(no_linux_reason) (the cells above do not need one)"
elif ! why=$(oracle_needs lvm cryptsetup mkfs.ext4 mkswap losetup); then
  # oracle_needs fails only in local form, where this machine was named as
  # the oracle: a missing tool is a runner that was not provisioned, and a
  # quiet skip here would read as green on CI's Linux job.
  bad "the Linux oracle has lvm2 and cryptsetup" "$why"
else
  ORACLE_IMAGE="$DOCKER_LVM_IMAGE"
  ensure_lvm_oracle_image
  cp "$ROOT/Tests/lvm_oracle.sh" "$WORK/"
  printf 'correct horse battery staple' > "$WORK/pass.txt"
  # The shape Ubuntu's encrypted install lays down: LUKS, one PV, root and
  # swap_1. LUKS2 with 4096-byte encryption sectors, so the cipher's sector
  # and the LVM extent arithmetic are both exercised off 512.
  in_linux "$WORK" '
. ./lvm_oracle.sh
luks_fx() {  # luks_fx <name> <fs block size> <luksFormat args...>
  local name="$1" bs="$2"; shift 2
  newluks "$name.img" 48 "$name" "$@"
  newvg "$name-vg" "$DEV"
  newlv -n root -L 16M "$name-vg"
  newlv -n swap_1 -L 4M "$name-vg"
  populate "$(lvpath "$name-vg" root)" ext4 "${name^^}ROOT" 1500000 "$bs"
  mkswap "$(lvpath "$name-vg" swap_1)" >/dev/null
  manifest "$(lvpath "$name-vg" root)" "$name.root.sha256"
  segments "$name-vg" "$name.segments"
  e4_cleanup
}
luks_fx luks1 1024 --type luks1 --pbkdf-force-iterations 1000
luks_fx luks2 4096 --type luks2 --sector-size 4096 --pbkdf pbkdf2 --pbkdf-force-iterations 1000
echo BUILT
' 2>&1 | tail -3 | sed 's/^/  /'
  if [ ! -f "$WORK/luks2.root.sha256" ]; then
    bad "LUKS fixtures were built" "see above"
  else
    for v in luks1 luks2; do
      K=(EXT4DUMP_LUKS_KEYFILE="$WORK/pass.txt")
      expect_eq "$v: the container's payload probes as a physical volume" "an LVM physical volume" \
        "$(env "${K[@]}" "$DUMP" "$WORK/$v.img" probe 2>/dev/null | sed -n 's/^contains: *//p')"
      expect_eq "$v: the segment table is LVM's own" \
        "$(cat "$WORK/$v.segments")" "$(lvm_segments "$WORK/$v.img" "${K[@]}")"
      expect_eq "$v: root is chosen" "root (the only logical volume holding an ext filesystem)" \
        "$(lvm_field "$WORK/$v.img" chosen "${K[@]}")"
      expect_eq "$v: swap_1 is passed over as swap" "swap_1 (swap)" \
        "$(lvm_field "$WORK/$v.img" "passed over" "${K[@]}")"
      compare_lv "$v: root" "$WORK/$v.img" auto "$WORK/$v.root.sha256" "${K[@]}"
    done
    # 4096-byte device blocks under the mapper, as a 4Kn disk would present.
    compare_lv "luks2 on a 4096-byte-sector device" "$WORK/luks2.img" auto \
      "$WORK/luks2.root.sha256" EXT4DUMP_LUKS_KEYFILE="$WORK/pass.txt" EXT4DUMP_DEVICE_BSIZE=4096
  fi
fi

note ""
note "passed: $PASS failed: $FAIL"
[ "$FAIL" -eq 0 ]
