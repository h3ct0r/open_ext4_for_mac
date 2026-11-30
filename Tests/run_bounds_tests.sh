#!/usr/bin/env bash
# Bounds, overflow, and POSIX-semantics checks for the bridge.
#
# Every case here is a way the bridge could be made to write out of bounds,
# wrap an arithmetic check, or accept an operation POSIX forbids -- found in
# the pre-release audit. Each is red before its fix. Offline, seconds.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/Tests/lib.sh"

DUMP="$ROOT/build/bin/ext4dump"
WORK="$ROOT/build/bounds"
[ -x "$DUMP" ] || { echo "build first: make tools"; exit 1; }
rm -rf "$WORK"; mkdir -p "$WORK"

echo "########## BOUNDS & SEMANTICS ##########"
echo ""

new_vol() {  # new_vol <img> <gen> <bsize>
  rm -f "$1"
  dd if=/dev/zero of="$1" bs=1M count=64 2>/dev/null
  "$DUMP" "$1" format "$2" "$3" BOUNDS >/dev/null 2>&1
}

# --- long-symlink heap overflow on a small-block volume ---------------------
# ext4 slow symlinks live in a single block, so a target at or beyond the
# block size is not representable -- and the old code memcpy'd it into a
# one-block buffer anyway. On a 1 KiB volume a 2000-byte target overflowed
# the heap by ~1000 bytes.
echo "long symlinks on small blocks"
IMG="$WORK/sym1k.img"; new_vol "$IMG" 4 1024
big=$(printf 'a%.0s' $(seq 1 2000))
out=$("$DUMP" "$IMG" symlink "$big" /link 2>&1); rc=$?
[ $rc -ne 0 ] && grep -qiE "name too long|too long" <<<"$out" \
  && ok "a 2000-byte target on a 1 KiB volume is refused, not overflowed" \
  || bad "a 2000-byte target on a 1 KiB volume is refused" "$out"
# and it left nothing behind
"$DUMP" "$IMG" stat /link >/dev/null 2>&1 \
  && bad "no dangling symlink entry remains after the refusal" \
  || ok "no dangling symlink entry remains after the refusal"
e2fsck -fn "$IMG" >/dev/null 2>&1 \
  && ok "e2fsck clean after the refused symlink" \
  || bad "e2fsck clean after the refused symlink"

# a target that DOES fit (block size minus the terminator) still works
mid=$(printf 'b%.0s' $(seq 1 1000))
"$DUMP" "$IMG" symlink "$mid" /ok >/dev/null 2>&1 \
  && ok "a 1000-byte target on a 1 KiB volume is stored" \
  || bad "a 1000-byte target on a 1 KiB volume is stored"
e2fsck -fn "$IMG" >/dev/null 2>&1 \
  && ok "e2fsck clean after a valid slow symlink" \
  || bad "e2fsck clean after a valid slow symlink"

# same, under batching -- a half-made symlink must not be committed
IMG="$WORK/sym1k_b.img"; new_vol "$IMG" 4 1024
EXT4B_TXN_BATCH=8 "$DUMP" "$IMG" symlink "$big" /link >/dev/null 2>&1
"$DUMP" "$IMG" stat /link >/dev/null 2>&1 \
  && bad "batched: no committed symlink after a refused one" \
  || ok "batched: no committed symlink after a refused one"

# --- write past the addressable end returns EFBIG, fast ---------------------
echo
echo "writes past the addressable end"
IMG="$WORK/big.img"; new_vol "$IMG" 4 4096
"$DUMP" "$IMG" create /f.bin >/dev/null 2>&1
# 4096-byte blocks address 2^32 blocks -> 2^44 bytes. Offset just past that
# used to truncate the logical block number to 32 bits and overwrite block 0.
huge=$(( (1 << 44) + 8192 ))
# No timeout(1) on macOS; perl's alarm bounds the (possibly hanging) call.
out=$(perl -e 'alarm 20; exec @ARGV' "$DUMP" "$IMG" write /f.bin "X" "$huge" 2>&1); rc=$?
[ $rc -ne 0 ] && grep -qiE "too large|file too large|EFBIG" <<<"$out" \
  && ok "a write past 2^44 bytes is refused with EFBIG" \
  || bad "a write past 2^44 bytes is refused with EFBIG" "$out(rc=$rc)"

# --- crafted superblock claiming more blocks than the device ----------------
echo
echo "oversized superblock"
IMG="$WORK/oversize.img"; new_vol "$IMG" 4 4096
# s_blocks_count_lo at offset 0x404; set it to 0xFFFFFFFF. With 64BIT off this
# is a 4-billion-block claim on a 64 MiB device -- must be refused.
printf '\xff\xff\xff\xff' | dd of="$IMG" bs=1 seek=$((0x400 + 0x4)) conv=notrunc 2>/dev/null
v=$("$DUMP" "$IMG" probe 2>/dev/null | head -1)
grep -qiE "UNSUPPORTED|larger than the device" <<<"$v" \
  && ok "a superblock larger than the device is refused" \
  || bad "a superblock larger than the device is refused" "$v"

# --- rename semantics -------------------------------------------------------
echo
echo "rename semantics"
IMG="$WORK/ren.img"; new_vol "$IMG" 4 4096
"$DUMP" "$IMG" mkdir /a >/dev/null 2>&1
"$DUMP" "$IMG" mkdir /a/b >/dev/null 2>&1
"$DUMP" "$IMG" mkdir /a/b/c >/dev/null 2>&1
# moving /a into /a/b/c would detach the subtree into a loop
out=$("$DUMP" "$IMG" mv /a /a/b/c/loop 2>&1); rc=$?
[ $rc -ne 0 ] \
  && ok "moving a directory into its own descendant is refused (EINVAL)" \
  || bad "moving a directory into its own descendant is refused" "$out"
e2fsck -fn "$IMG" >/dev/null 2>&1 \
  && ok "e2fsck clean after the refused loop-rename" \
  || bad "e2fsck clean after the refused loop-rename"

# file over an empty directory -> EISDIR
"$DUMP" "$IMG" mkdir /emptydir >/dev/null 2>&1
"$DUMP" "$IMG" create /file >/dev/null 2>&1
out=$("$DUMP" "$IMG" mv /file /emptydir 2>&1); rc=$?
[ $rc -ne 0 ] \
  && ok "renaming a file over a directory is refused (EISDIR)" \
  || bad "renaming a file over a directory is refused" "$out"

# --- hardlink over an existing name -> EEXIST -------------------------------
echo
echo "hardlink over an existing name"
IMG="$WORK/ln.img"; new_vol "$IMG" 4 4096
"$DUMP" "$IMG" create /target >/dev/null 2>&1
"$DUMP" "$IMG" create /taken >/dev/null 2>&1
out=$("$DUMP" "$IMG" ln /target /taken 2>&1); rc=$?
[ $rc -ne 0 ] && grep -qiE "exists|EEXIST" <<<"$out" \
  && ok "a hard link over an existing name is refused (EEXIST)" \
  || bad "a hard link over an existing name is refused" "$out"
e2fsck -fn "$IMG" >/dev/null 2>&1 \
  && ok "e2fsck clean after the refused hardlink" \
  || bad "e2fsck clean after the refused hardlink"

# --- a directory that cannot be searched is not free space -----------------
# Hostile fixture 0023: a root directory whose entries end four bytes short of
# its block. After lwext4 0081 the walk no longer reads past the block, but
# every caller still took its EIO for "no room here" or "no such name": a
# create appended a fresh block to the damaged directory and succeeded, a
# link and a rename did the same, and a lookup of a missing name said ENOENT.
# A name added that way is one whose uniqueness nobody checked (lwext4 0082).
echo "a damaged directory refuses new names"
IMG="$WORK/dir-short-tail.img"
gunzip -c "$ROOT/Tests/fixtures/hostile/0023-a-directory-entry-four-bytes-short-of-its-block.img.gz" > "$IMG"
first=$("$DUMP" "$IMG" ls / 2>/dev/null | awk '$1 == "file" { print $NF; exit }')
for op in "create /a" "ln $first /b" "mv $first /c"; do
  # shellcheck disable=SC2086
  out=$("$DUMP" "$IMG" $op 2>&1); rc=$?
  [ $rc -ne 0 ] && grep -qiE "I/O error|input/output" <<<"$out" \
    && ok "${op%% *} into it fails with EIO" \
    || bad "${op%% *} into it fails with EIO" "rc=$rc: $(grep -vm1 'core:' <<<"$out")"
done
size=$(debugfs -R "stat /" "$IMG" 2>/dev/null | sed -nE 's/.*Size: ([0-9]+).*/\1/p' | head -1)
[ "$size" = "1024" ] && ok "and it is still one block (no block appended)" \
                     || bad "and it is still one block" "root directory size is ${size:-unknown}"
out=$("$DUMP" "$IMG" cat /nope 2>&1); rc=$?
[ $rc -ne 0 ] && grep -qiE "I/O error|input/output" <<<"$out" \
  && ok "a lookup of a missing name there reports the damage, not ENOENT" \
  || bad "a lookup of a missing name there reports the damage, not ENOENT" "rc=$rc: $(grep -vm1 'core:' <<<"$out")"
out=$("$DUMP" "$IMG" cat "$first" 2>&1); rc=$?
[ $rc -eq 0 ] && ok "while a name before the damage is still found" \
              || bad "while a name before the damage is still found" "rc=$rc: $(grep -vm1 'core:' <<<"$out")"

# --- a directory block that fails its checksum is not written through -----
# Hostile fixture 0024: /lin's one block and a leaf of the indexed /idx each
# have one name byte changed and their checksums left stale. Every write path
# used to warn, modify the block and stamp a fresh checksum over it -- so the
# damage verified and e2fsck lost its evidence. Writes into those blocks now
# fail EIO; reads, and writes to the good leaves of the same directory, go on
# (lwext4 0083, the policy 0060 set for bitmaps).
echo "a directory block that fails its checksum refuses writes"
IMG="$WORK/dir-bad-csum.img"
gunzip -c "$ROOT/Tests/fixtures/hostile/0024-directory-blocks-that-fail-their-checksums.img.gz" > "$IMG"
for op in "create /lin/new" "rm /lin/l_b" "create /idx/n001" "rm /idx/i_004"; do
  # shellcheck disable=SC2086
  out=$("$DUMP" "$IMG" $op 2>&1); rc=$?
  [ $rc -ne 0 ] && grep -qiE "I/O error|input/output" <<<"$out" \
    && ok "$op fails with EIO" \
    || bad "$op fails with EIO" "rc=$rc: $(grep -vm1 'core:' <<<"$out")"
done
"$DUMP" "$IMG" cat /lin/l_b >/dev/null 2>&1 && "$DUMP" "$IMG" cat /idx/i_004 >/dev/null 2>&1 \
  && ok "reads from both still go ahead" \
  || bad "reads from both still go ahead" "cat /lin/l_b or /idx/i_004 failed"
fsck_out=$(e2fsck -fn "$IMG" 2>&1)
[ "$(grep -c 'passes checks but fails checksum' <<<"$fsck_out")" = "2" ] \
  && ok "and e2fsck still sees both failures afterwards (nothing re-stamped)" \
  || bad "e2fsck still sees both failures afterwards" "$(grep -m2 -iE 'checksum|clean' <<<"$fsck_out" | tr '\n' ' ')"
# The good leaves of the same directory are not collateral.
"$DUMP" "$IMG" rm /idx/i_000 >/dev/null 2>&1 && "$DUMP" "$IMG" create /idx/zz_new_in_good >/dev/null 2>&1 \
  && ok "while the good leaves of /idx still take a removal and a create" \
  || bad "the good leaves of /idx still take a removal and a create" "rm /idx/i_000 or create /idx/zz_new_in_good failed"

# --- an in-body attribute area off a 4-byte boundary is not used -----------
# Hostile fixture 0026: /f's inode says i_extra_isize 30, which the kernel
# refuses ("bad extra_isize") and e2fsck calls invalid, and its in-body
# attributes sit where 30 puts them. Every walk of them was 32-bit loads at odd
# addresses -- undefined, and reported only by UBSan -- and a setxattr wrote a
# new entry into the misplaced area. Such an area is corruption now, like one
# outside the inode: a set fails EIO and writes nothing, and a listing shows
# the attribute in the block and nothing from the misplaced area (lwext4 0086).
echo "an in-body attribute area off a 4-byte boundary is not used"
IMG="$WORK/xattr-misaligned.img"
gunzip -c "$ROOT/Tests/fixtures/hostile/0026-an-inode-whose-extra-size-is-not-a-multiple-of-four.img.gz" > "$IMG"
# Everything but the superblock (bytes 1024-2047 on this 1 KiB volume): a
# read-write mount records itself there whatever the operation does.
past_sb() { { head -c 1024 "$1"; tail -c +2049 "$1"; } | { md5 -q 2>/dev/null || md5sum | cut -d' ' -f1; }; }
before=$(past_sb "$IMG")
out=$("$DUMP" "$IMG" setxattr /f user.new v 2>&1); rc=$?
[ $rc -ne 0 ] && grep -qiE "I/O error|input/output" <<<"$out" \
  && ok "a setxattr on it fails with EIO" \
  || bad "a setxattr on it fails with EIO" "rc=$rc: $(grep -vm1 'core:' <<<"$out")"
[ "$(past_sb "$IMG")" = "$before" ] && ok "and writes nothing (past the superblock's mount record)" \
                                    || bad "and writes nothing (past the superblock's mount record)" "the image changed outside the superblock"
list=$("$DUMP" "$IMG" xattr /f 2>/dev/null)
grep -q 'user\.blk' <<<"$list" && ! grep -q 'user\.in' <<<"$list" \
  && ok "a listing shows the block's attribute and nothing from the misplaced area" \
  || bad "a listing shows the block's attribute and nothing from the misplaced area" "$(tr '\n' ' ' <<<"$list")"

# --- a superblock's misaligned extra size is not given to new inodes -------
# Hostile fixture 0027: s_want_extra_isize is 34, which e2fsck calls a bad
# desired extra isize. lwext4 gave every inode it created that size, so each
# new file was itself an inode e2fsck calls invalid, with an in-body attribute
# area 0086 refuses -- its first setxattr failed EIO. A new inode now gets no
# in-body area, as 0078 already gave one whose size did not fit, and its
# attributes go to a block (lwext4 0087).
echo "a superblock's misaligned extra size is not given to new inodes"
IMG="$WORK/want-extra-isize.img"
gunzip -c "$ROOT/Tests/fixtures/hostile/0027-a-superblock-that-asks-for-a-misaligned-extra-inode-size.img.gz" > "$IMG"
out=$( { "$DUMP" "$IMG" create /n && "$DUMP" "$IMG" setxattr /n user.x v; } 2>&1); rc=$?
[ $rc -eq 0 ] && "$DUMP" "$IMG" getxattr /n user.x 2>/dev/null | grep -qx 'v' \
  && ok "a new file there takes an attribute and gives it back" \
  || bad "a new file there takes an attribute and gives it back" "rc=$rc: $(grep -vm1 'core:' <<<"$out")"
fsck_out=$(e2fsck -fn "$IMG" 2>&1)
if grep -q 'has a extra size' <<<"$fsck_out"; then
  bad "and e2fsck finds no inode with an invalid extra size" "$(grep -m1 'has a extra size' <<<"$fsck_out")"
else
  ok "and e2fsck finds no inode with an invalid extra size"
fi

# --- oversize directory-entry name is rejected, not truncated ---------------
echo
echo "over-long names"
IMG="$WORK/name.img"; new_vol "$IMG" 4 4096
name256=$(printf 'n%.0s' $(seq 1 256))
out=$("$DUMP" "$IMG" create "/$name256" 2>&1); rc=$?
[ $rc -ne 0 ] && grep -qiE "too long|ENAMETOOLONG" <<<"$out" \
  && ok "a 256-byte name is refused, not truncated to 255" \
  || bad "a 256-byte name is refused" "$out"

# --- statfs reserved-block accounting ---------------------------------------
echo
echo "statfs reserved blocks"
# mke2fs reserves 5% by default; ours may reserve 0. Either way, available
# must never exceed free. The bug reported avail == free unconditionally.
IMG="$WORK/statfs.img"; new_vol "$IMG" 4 4096
hdr=$("$DUMP" "$IMG" ls / 2>/dev/null | grep 'blocks free' | head -1)
free=$(sed -E 's|.*# ([0-9]+)/[0-9]+ blocks free.*|\1|' <<<"$hdr")
avail=$(sed -E 's|.*avail=([0-9]+).*|\1|' <<<"$hdr")
if [ -n "$free" ] && [ -n "$avail" ] && [ "$avail" -le "$free" ]; then
  ok "statfs available ($avail) never exceeds free ($free)"
else
  bad "statfs available never exceeds free" "free=$free avail=$avail"
fi

# --- a volume claiming more free space than it has --------------------------
echo
echo "statfs impossible free count"
# A stick in the field reported 2,045,724 free blocks against 1,920,357 total,
# which df renders as a negative block count and Disk Utility as 106.5% free.
# The count is clamped so the OS is never handed an impossible number -- and
# `available` has to follow the clamped value, not the raw one. It did not:
# clamping only `free` left df still printing "Avail 8.9Gi" for a 7.3Gi
# volume, which made the clamp look ineffective for a week.
IMG="$WORK/statfs-impossible.img"; new_vol "$IMG" 4 4096
python3 - "$IMG" <<'EOF'
import struct, sys
# The superblock carries a crc32c of itself, so a field cannot be edited in
# place without re-stamping it -- an unstamped edit is rejected at mount as an
# unsupported feature, which never reaches the accounting code under test.
T = []
for i in range(256):
    c = i
    for _ in range(8):
        c = (c >> 1) ^ (0x82F63B78 if c & 1 else 0)
    T.append(c)
def crc32c(buf, crc=0xFFFFFFFF):
    for b in buf:
        crc = (crc >> 8) ^ T[(crc ^ b) & 0xFF]
    return crc
f = open(sys.argv[1], 'r+b')
f.seek(1024); sb = bytearray(f.read(1024))
total = struct.unpack_from('<I', sb, 4)[0]
struct.pack_into('<I', sb, 12,    total + 400085)    # free blocks > total
struct.pack_into('<I', sb, 0x158, 0)                 # and its high half
struct.pack_into('<I', sb, 0x3FC, crc32c(bytes(sb[:0x3FC])))
f.seek(1024); f.write(sb); f.close()
EOF
out=$("$DUMP" "$IMG" df 2>&1); rc=$?
tot=$(sed -nE 's/^total: *([0-9]+) blocks.*/\1/p' <<<"$out")
fre=$(sed -nE 's/^free: *([0-9]+) blocks.*/\1/p' <<<"$out")
avl=$(sed -nE 's/^available: *([0-9]+) blocks.*/\1/p' <<<"$out")
if [ -n "$avl" ] && [ -n "$tot" ] && [ "$avl" -le "$tot" ] && [ "$avl" -le "$fre" ]; then
  ok "available ($avl) follows the clamp, not the raw count (total $tot)"
else
  bad "available follows the clamped free count" "total=$tot free=$fre avail=$avl rc=$rc"
fi
if [ -n "$fre" ] && [ "$fre" -le "$tot" ]; then
  ok "free ($fre) is clamped to the volume size"
else
  bad "free is clamped to the volume size" "total=$tot free=$fre"
fi
if grep -q "only the cached total is impossible" <<<"$out"; then
  ok "the audit names which record is wrong (the cached total)"
else
  bad "the audit names which record is wrong" "$(grep -i accounting <<<"$out" | head -1)"
fi

# The clamp that keeps df honest also hides the corrupt value, which is the
# one worth seeing when the question is how far the accounting has drifted.
# `groups` reports the counter as stored and sets its exit code on the
# disagreement, so a damaged volume is detectable in a script.
gout=$("$DUMP" "$IMG" groups bad 2>&1); grc=$?
raw=$(sed -nE 's/^superblock says: +([0-9]+) free.*/\1/p' <<<"$gout")
sumd=$(sed -nE 's/^descriptors sum to: +([0-9]+) free.*/\1/p' <<<"$gout")
if [ "$raw" = "$((tot + 400085))" ]; then
  ok "groups reports the stored count ($raw), not the clamped one"
else
  bad "groups reports the stored count, not the clamped one" \
      "expected $((tot + 400085)), got ${raw:-none}"
fi
if [ -n "$sumd" ] && [ "$sumd" -le "$tot" ]; then
  ok "the descriptors still sum to something possible ($sumd)"
else
  bad "the descriptors still sum to something possible" "sum=${sumd:-none} total=$tot"
fi
# Exactly 1, not merely non-zero: an unrecognised verb also exits non-zero,
# so "not 0" would pass against a build that has no such command.
if [ "$grc" -eq 1 ]; then
  ok "groups exits 1 when the two records disagree"
else
  bad "groups exits 1 when the two records disagree" "rc=$grc"
fi

# --- an impossible group hidden behind a plausible sum ----------------------
echo
echo "per-group impossibility"
# The field stick had three groups claiming more free blocks than they hold
# while the descriptors still summed to less than the volume size. The audit
# tested the sum only, so it reported the damage as confined to the cached
# total -- the verdict that means "allocation is healthy, this is cosmetic".
# It was the opposite: the allocator was scanning groups for blocks that do
# not exist. With the two records made to agree as well, the pre-fix audit
# called the volume healthy at info level and exited 0.
IMG="$WORK/hidden-group.img"
rm -f "$IMG"; python3 -c "open('$IMG','wb').truncate(4*1024*1024*1024)"
"$DUMP" "$IMG" format 4 >/dev/null 2>&1
python3 - "$IMG" <<'EOF'
import sys, struct
T = []
for i in range(256):
    c = i
    for _ in range(8):
        c = (c >> 1) ^ (0x82F63B78 if c & 1 else 0)
    T.append(c)
def crc32c(buf, crc=0xFFFFFFFF):
    for b in buf:
        crc = (crc >> 8) ^ T[(crc ^ b) & 0xFF]
    return crc
f = open(sys.argv[1], 'r+b')
f.seek(1024); sb = bytearray(f.read(1024))
bs  = 1024 << struct.unpack_from('<I', sb, 24)[0]
bpg = struct.unpack_from('<I', sb, 32)[0]
fdb = struct.unpack_from('<I', sb, 20)[0]
inc = struct.unpack_from('<I', sb, 96)[0]
dsz = struct.unpack_from('<H', sb, 254)[0] if (inc & 0x80) else 32
if dsz == 0: dsz = 32
# Group 1 claims 20000 blocks more than the group physically holds...
off = (fdb + 1) * bs + dsz + 12          # group 1, free_blocks_count_lo
f.seek(off); cur = struct.unpack('<H', f.read(2))[0]
delta = (bpg + 20000) - cur
f.seek(off); f.write(struct.pack('<H', cur + delta))
# ...and the cached total is credited to match, so the sum still adds up and
# stays under the volume size. Only the per-group check can see this.
struct.pack_into('<I', sb, 12, struct.unpack_from('<I', sb, 12)[0] + delta)
struct.pack_into('<I', sb, 0x3FC, crc32c(bytes(sb[:0x3FC])))
f.seek(1024); f.write(sb); f.close()
EOF
out=$("$DUMP" "$IMG" groups 2>&1); rc=$?
if grep -q "the descriptors themselves are impossible" <<<"$out"; then
  ok "an impossible group is named even when the sum is plausible"
else
  bad "an impossible group is named even when the sum is plausible" \
      "$(grep -i accounting <<<"$out" | head -1)"
fi
if grep -q "free-space accounting agrees" <<<"$out"; then
  bad "a volume with an impossible group is not called healthy" \
      "the audit reported agreement"
else
  ok "a volume with an impossible group is not called healthy"
fi
if grep -qE "^1 group\(s\) claim more free blocks than they hold$" <<<"$out"; then
  ok "the count of impossible groups is reported"
else
  bad "the count of impossible groups is reported" "$(tail -2 <<<"$out")"
fi
if [ "$rc" -eq 1 ]; then
  ok "an impossible group sets the exit code (rc=1)"
else
  bad "an impossible group sets the exit code" "rc=$rc"
fi

# --- bigalloc keeps its read-only verdict --------------------------------------
echo
echo "a healthy bigalloc volume"
# mke2fs sets s_blocks_per_group to clusters_per_group x cluster_ratio, which
# is above 8 x block size for any ratio over 1. The first geometry gate compared
# against 8 x block size and refused every bigalloc volume as a damaged
# superblock -- "e2fsck is the fix" -- where before it had probed READ_ONLY,
# accurately named. Recorded red with that binary: verdict UNSUPPORTED.
BAIMG="$WORK/bigalloc.img"; rm -f "$BAIMG"; dd if=/dev/zero of="$BAIMG" bs=1M count=64 2>/dev/null
if mke2fs -q -F -t ext4 -b 4096 -O bigalloc -C 65536 "$BAIMG" >/dev/null 2>&1; then
  v=$("$DUMP" "$BAIMG" probe 2>&1 | awk '/^verdict:/{print $2}')
  n=$("$DUMP" "$BAIMG" probe 2>&1 | sed -n 's/^note: *//p' | head -1)
  # UNSUPPORTED, and it has to say bigalloc. Not READ_ONLY: lwext4 sizes the
  # bitmap checksum by blocks_per_group/8 with no cluster concept, so mounting
  # a bigalloc volume reads 64 KB out of a 4 KB buffer -- the read-only verdict
  # this driver used to give was never safe. And not "damaged": e2fsck reports
  # the volume clean, and sending its owner there is the wrong advice.
  case "$v:$n" in
    UNSUPPORTED:*damaged*) bad "bigalloc is refused by name, not mounted and not called damaged" "it was called damaged: $n" ;;
    UNSUPPORTED:*bigalloc*) ok "bigalloc is refused by name, not mounted and not called damaged ($n)" ;;
    *) bad "bigalloc is refused by name, not mounted and not called damaged" "verdict=$v: $n" ;;
  esac
else
  echo "  (this mke2fs cannot make a bigalloc volume; cell skipped)"
fi

# --- an inode count too small for its groups is refused ----------------------
echo
echo "an inode count that does not cover the groups"
# The blocks geometry decides how many groups a volume has; the inode count has
# to reach every one of them. ext4_inodes_in_group_cnt sizes the LAST group as
# inode_count - (groups - 1) x inodes_per_group, and when the inode count does
# not cover all but the last group that subtraction underflows to about four
# billion. The first create that reaches the last group then scans a one-block
# inode bitmap for that many bits -- a heap read straight off the end of the
# block, which the read-write fuzzer found as a heap-buffer-overflow in
# ext4_bmap_bit_find_clr on a nightly run. ^metadata_csum so lowering the count
# needs no re-stamp; this exact geometry is hostile fixture 0020.
GEOIMG="$WORK/inode-count-short.img"; rm -f "$GEOIMG"
dd if=/dev/zero of="$GEOIMG" bs=1024 count=5120 2>/dev/null
if mke2fs -q -F -t ext4 -b 1024 -O ^metadata_csum -O ^64bit -g 1024 "$GEOIMG" >/dev/null 2>&1; then
  before=$("$DUMP" "$GEOIMG" probe 2>&1 | awk '/^verdict:/{print $2}')
  # A healthy volume: mke2fs makes inode_count = inodes_per_group x groups, so
  # it must probe USABLE before the edit -- otherwise the cell proves nothing.
  [ "$before" = "USABLE" ] && ok "the healthy volume probes USABLE before the edit" \
                           || bad "the healthy volume probes USABLE before the edit" "verdict=$before"
  python3 - "$GEOIMG" <<'EOF'
import sys, struct
f = open(sys.argv[1], 'r+b'); f.seek(1024); sb = bytearray(f.read(1024))
ipg = struct.unpack_from('<I', sb, 0x28)[0]
# One group's worth of inodes on a five-group volume: the last group underflows.
struct.pack_into('<I', sb, 0, ipg)
f.seek(1024); f.write(sb); f.close()
EOF
  v=$("$DUMP" "$GEOIMG" probe 2>&1 | awk '/^verdict:/{print $2}')
  n=$("$DUMP" "$GEOIMG" probe 2>&1 | sed -n 's/^note: *//p' | head -1)
  case "$v:$n" in
    UNSUPPORTED:*"groups x inodes per group"*) ok "an inode count too small for its groups is refused ($n)" ;;
    UNSUPPORTED:*) bad "an inode count too small for its groups is refused for the right reason" "verdict=$v: $n" ;;
    *)             bad "an inode count too small for its groups is refused" "verdict=$v: $n" ;;
  esac
  # And too LARGE. The rule is equality -- the Linux kernel refuses "inodes
  # count not valid: 2056 vs 2048" and e2fsck says "should be 2048" -- and
  # the first gate checked only the small side. The soak's fuzzer found the
  # other: 4,294,967,295 inodes on a twelve-block volume, which the last
  # group then claims and every walk believes; a read-only walk of it took
  # 52 s and read as a hang. Fixture 0022. Eight extra inodes is enough.
  mke2fs -q -F -t ext4 -b 1024 -O ^metadata_csum -O ^64bit -g 1024 "$GEOIMG" >/dev/null 2>&1
  python3 - "$GEOIMG" <<'EOF'
import sys, struct
f = open(sys.argv[1], 'r+b'); f.seek(1024); sb = bytearray(f.read(1024))
struct.pack_into('<I', sb, 0, struct.unpack_from('<I', sb, 0)[0] + 8)
f.seek(1024); f.write(sb); f.close()
EOF
  v=$("$DUMP" "$GEOIMG" probe 2>&1 | awk '/^verdict:/{print $2}')
  [ "$v" = "UNSUPPORTED" ] && ok "an inode count eight past groups x inodes per group is refused too (the kernel's rule)" \
                           || bad "an inode count eight past groups x inodes per group is refused too" "verdict=$v"
else
  echo "  (this mke2fs cannot make the geometry; cell skipped)"
fi

# --- the block count the gate checks is the one lwext4 uses --------------------
echo
echo "a block count with a high half and no 64bit feature"
# lwext4 reads s_blocks_count_hi whether or not INCOMPAT_64BIT is set, as the
# Linux kernel does; the probe read it only with the flag, as e2fsprogs does.
# So the gate validated one number and lwext4 mounted another -- 2 blocks
# against eighteen quintillion on the nightly's input, hostile fixture 0029.
# Here on a healthy volume with one field changed. Without the fix: USABLE.
HIIMG="$WORK/blocks-hi.img"; rm -f "$HIIMG"
dd if=/dev/zero of="$HIIMG" bs=1024 count=4096 2>/dev/null
if mke2fs -q -F -t ext4 -b 1024 -O ^metadata_csum -O ^64bit "$HIIMG" >/dev/null 2>&1; then
  python3 - "$HIIMG" <<'EOF'
import sys, struct
f = open(sys.argv[1], 'r+b'); f.seek(1024 + 0x150); f.write(struct.pack('<I', 0x7FFF)); f.close()
EOF
  v=$("$DUMP" "$HIIMG" probe 2>&1 | awk '/^verdict:/{print $2}')
  n=$("$DUMP" "$HIIMG" probe 2>&1 | sed -n 's/^note: *//p' | head -1)
  case "$v:$n" in
    UNSUPPORTED:*"64 bits"*) ok "a 32-bit volume whose block count has a high half is refused, by name" ;;
    *) bad "a 32-bit volume whose block count has a high half is refused, by name" "verdict=$v: $n" ;;
  esac
else
  echo "  (this mke2fs cannot make the geometry; cell skipped)"
fi

# --- the group descriptor gate -------------------------------------------------
echo
echo "group descriptors that point somewhere impossible"
# Where each group says its bitmaps and inode table are. The superblock's own
# numbers can all be possible while a descriptor points past the volume or back
# at the superblock; such a volume used to mount read-write on whatever the
# descriptor said (hostile fixture 0028). The rules are the Linux kernel's
# ext4_check_descriptors. First, that healthy layouts still pass -- a gate that
# refuses a good volume is worse than the bug: flex_bg and not, 1 KiB and
# 4 KiB, several groups, and the 1 KiB volume one block past a group boundary,
# where lwext4 counts one group more than exist.
desc_edit() {  # desc_edit <img> <group> <field: 0 bbitmap, 4 ibitmap, 8 itable> <N | total+N | total-N>
  python3 - "$@" <<'EOF'
import sys, struct
img, g, field, val = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), sys.argv[4]
f = open(img, 'r+b'); f.seek(1024); sb = f.read(1024)
bs = 1024 << struct.unpack_from('<I', sb, 0x18)[0]
fdb = struct.unpack_from('<I', sb, 0x14)[0]
ds = max(struct.unpack_from('<H', sb, 0xFE)[0], 32)
new = struct.unpack_from('<I', sb, 4)[0] + int(val[5:]) if val.startswith('total') else int(val)
f.seek((fdb + 1) * bs + g * ds + field); f.write(struct.pack('<I', new)); f.close()
EOF
}
DGIMG="$WORK/desc-gate.img"
healthy=0; shapes=0
for shape in "-b 1024 -O ^flex_bg -g 1024 4096" "-b 1024 4096" "-b 4096 8192" \
             "-b 1024 -O ^flex_bg 8193" "-b 1024 8193" "-b 4096 -O ^flex_bg,^64bit 40000" \
             "-b 1024 -O 64bit,^metadata_csum 16384"; do
  rm -f "$DGIMG"
  # shellcheck disable=SC2086
  mke2fs -q -F -t ext4 ${shape% *} "$DGIMG" "${shape##* }" >/dev/null 2>&1 || continue
  shapes=$((shapes+1))
  v=$("$DUMP" "$DGIMG" probe 2>&1 | awk '/^verdict:/{print $2}')
  if [ "$v" = "USABLE" ]; then
    healthy=$((healthy+1))
  else
    echo "        mke2fs $shape: $v ($("$DUMP" "$DGIMG" probe 2>&1 | sed -n 's/^note: *//p'))"
  fi
done
if [ "$shapes" -ge 5 ] && [ "$healthy" -eq "$shapes" ]; then
  ok "healthy layouts pass the descriptor gate ($healthy of $shapes mke2fs shapes)"
else
  bad "healthy layouts pass the descriptor gate" "$healthy of $shapes probed USABLE"
fi
rm -f "$DGIMG"; dd if=/dev/zero of="$DGIMG" bs=1M count=32 2>/dev/null
if "$DUMP" "$DGIMG" format 4 4096 GATE >/dev/null 2>&1 && \
   [ "$("$DUMP" "$DGIMG" probe 2>&1 | awk '/^verdict:/{print $2}')" = "USABLE" ]; then
  ok "and so does a volume this driver formatted"
else
  bad "and so does a volume this driver formatted" "$("$DUMP" "$DGIMG" probe 2>&1 | sed -n 's/^note: *//p')"
fi

rm -f "$DGIMG"; dd if=/dev/zero of="$DGIMG" bs=1024 count=4096 2>/dev/null
if mke2fs -q -F -t ext4 -b 1024 -O ^metadata_csum -O ^64bit "$DGIMG" >/dev/null 2>&1; then
  cp "$DGIMG" "$DGIMG.pristine"
  desc_edit "$DGIMG" 0 8 total-2
  v=$("$DUMP" "$DGIMG" probe 2>&1 | awk '/^verdict:/{print $2}')
  n=$("$DUMP" "$DGIMG" probe 2>&1 | sed -n 's/^note: *//p' | head -1)
  case "$v:$n" in
    UNSUPPORTED:*"inode table"*"outside"*) ok "an inode table that runs past the volume is refused ($n)" ;;
    *) bad "an inode table that runs past the volume is refused" "verdict=$v: $n" ;;
  esac
  cp "$DGIMG.pristine" "$DGIMG"; desc_edit "$DGIMG" 0 0 total+7
  v=$("$DUMP" "$DGIMG" probe 2>&1 | awk '/^verdict:/{print $2}')
  if [ "$v" = "UNSUPPORTED" ]; then
    ok "a block bitmap past the end of the volume is refused"
  else
    bad "a block bitmap past the end of the volume is refused" "verdict=$v"
  fi
  # On the superblock: harmless to read, fatal to write -- the kernel allows
  # the first and refuses the second, and so does this.
  cp "$DGIMG.pristine" "$DGIMG"; desc_edit "$DGIMG" 0 0 1
  v=$("$DUMP" "$DGIMG" probe 2>&1 | awk '/^verdict:/{print $2}')
  if [ "$v" = "READ_ONLY" ]; then
    ok "a block bitmap on top of the superblock mounts read-only, never read-write"
  else
    bad "a block bitmap on top of the superblock mounts read-only, never read-write" "verdict=$v"
  fi
  out=$("$DUMP" "$DGIMG" mkdir /d 2>&1); rc=$?
  if [ "$rc" -ne 0 ] && [ "$rc" -lt 128 ]; then
    ok "and a write to it is refused (rc=$rc)"
  else
    bad "and a write to it is refused" "rc=$rc: $(tail -1 <<<"$out")"
  fi
  rm -f "$DGIMG.pristine"
else
  echo "  (this mke2fs cannot make the geometry; cells skipped)"
fi

# Two structures on one block. Each descriptor can be possible alone -- inside
# the volume, off the superblock -- while one group's inode table lies over
# another's bitmap, and then an inode is a piece of bitmap: the nightly's
# fuzzer wrote to a new file there and an allocation rewrote the file's own
# extent header (hostile fixture 0035). The kernel refuses such a volume
# through its block-validity map.
if gunzip -c "$ROOT/Tests/fixtures/hostile/"0035-*.img.gz > "$DGIMG" 2>/dev/null; then
  v=$("$DUMP" "$DGIMG" probe 2>&1 | awk '/^verdict:/{print $2}')
  n=$("$DUMP" "$DGIMG" probe 2>&1 | sed -n 's/^note: *//p' | head -1)
  case "$v:$n" in
    READ_ONLY:*"inode table"*"block bitmap"*"share block"*) ok "an inode table laid over a bitmap mounts read-only, never read-write ($n)" ;;
    *) bad "an inode table laid over a bitmap mounts read-only, never read-write" "verdict=$v: $n" ;;
  esac
  ov_before=$(md5 -q "$DGIMG" 2>/dev/null || md5sum "$DGIMG" | cut -d' ' -f1)
  {
    echo "mkdir /d"
    ov_i=1
    while [ $ov_i -le 30 ]; do echo "create /d/n$ov_i"; echo "write /d/n$ov_i 0123456789 0"; ov_i=$((ov_i+1)); done
  } | EXT4DUMP_SCRIPT_CONTINUE=1 run_deadline 40 "$DUMP" "$DGIMG" script - >/dev/null 2>&1; rc=$?
  ov_after=$(md5 -q "$DGIMG" 2>/dev/null || md5sum "$DGIMG" | cut -d' ' -f1)
  if [ "$rc" -lt 124 ] && [ "$ov_before" = "$ov_after" ]; then
    ok "and thirty creates and writes leave it byte-identical"
  else
    bad "and thirty creates and writes leave it byte-identical" "rc=$rc; $([ "$ov_before" = "$ov_after" ] && echo unchanged || echo "the image changed")"
  fi
else
  bad "hostile fixture 0035 unpacks"
fi

# --- the allocators do not hand out what the filesystem lives in ---------------
echo
echo "allocators and a damaged bitmap"
# A bitmap is a record like any other, and a volume with a few of its bits
# cleared passes every gate. What the inode allocator did with one: a mkdir
# was given inode 1, the bad-blocks inode, and said nothing (fixture 0030).
hostile_img() { gunzip -c "$ROOT/Tests/fixtures/hostile/$1"-*.img.gz > "$2" 2>/dev/null; }
ALIMG="$WORK/alloc.img"
if hostile_img 0030 "$ALIMG"; then
  out=$("$DUMP" "$ALIMG" mkdir /d 2>&1); rc=$?
  if grep -q '^created inode' <<<"$out"; then
    bad "a reserved inode the bitmap calls free is not handed out" "$(grep '^created inode' <<<"$out")"
  elif [ "$rc" -ge 128 ]; then
    bad "a reserved inode the bitmap calls free is not handed out" "rc=$rc"
  else
    ok "a reserved inode the bitmap calls free is not handed out ($(grep -v '^\[core' <<<"$out" | tail -1))"
  fi
  kind=$(debugfs -R "stat <1>" "$ALIMG" 2>/dev/null | sed -n 's/.*Type: \([a-z]*\).*/\1/p' | head -1)
  if [ "$kind" != "directory" ]; then
    ok "and the bad-blocks inode is not a directory afterwards"
  else
    bad "and the bad-blocks inode is not a directory afterwards" "inode 1 is a $kind"
  fi
else
  bad "hostile fixture 0030 unpacks"
fi
# And a healthy volume still gets the first free one: the refusal must not
# reach an allocation that was never near a reserved inode.
new_vol "$ALIMG" 4 4096
out=$("$DUMP" "$ALIMG" mkdir /d 2>&1)
case "$out" in
  *"created inode 12"*) ok "a healthy volume's first new inode is still 12" ;;
  *) bad "a healthy volume's first new inode is still 12" "$(grep -v '^\[core' <<<"$out" | tail -1)" ;;
esac

# The block allocator, same damage one structure over: the superblock's and
# the descriptor table's bits clear, and a mkdir wrote its directory block
# over them (fixture 0031).
if hostile_img 0031 "$ALIMG"; then
  gdt_before=$(dd if="$ALIMG" bs=1024 skip=2 count=1 2>/dev/null | sha256)
  out=$("$DUMP" "$ALIMG" mkdir /d 2>&1); rc=$?
  if grep -q '^created inode' <<<"$out" || [ "$rc" -ge 128 ]; then
    bad "the superblock's block, called free, is not handed out" "rc=$rc: $(grep -v '^\[core' <<<"$out" | tail -1)"
  else
    ok "the superblock's block, called free, is not handed out ($(grep -v '^\[core' <<<"$out" | tail -1))"
  fi
  gdt_after=$(dd if="$ALIMG" bs=1024 skip=2 count=1 2>/dev/null | sha256)
  if [ "$gdt_before" = "$gdt_after" ]; then
    ok "and the group descriptor table is byte-identical afterwards"
  else
    bad "and the group descriptor table is byte-identical afterwards"
  fi
else
  bad "hostile fixture 0031 unpacks"
fi

# And a block number of zero from somewhere other than the allocator: the
# directory's next block already mapped, to physical block 0 (fixture 0032).
# That was an assert, and the driver aborted on the create that filled the
# first block.
if hostile_img 0032 "$ALIMG"; then
  for i in $(seq 1 60); do echo "create /name-with-some-length-$i"; done > "$WORK/fill-root.txt"
  EXT4DUMP_SCRIPT_CONTINUE=1 "$DUMP" "$ALIMG" script "$WORK/fill-root.txt" > "$WORK/fill-root.out" 2>&1; rc=$?
  if [ "$rc" -ge 128 ]; then
    bad "an extent that maps the next directory block to block 0 is an error, not an abort" \
        "rc=$rc: $(grep -m1 assertion "$WORK/fill-root.out")"
  elif grep -q 'I/O error' "$WORK/fill-root.out" && grep -q '^script: 60 command' "$WORK/fill-root.out"; then
    ok "an extent that maps the next directory block to block 0 is an error, not an abort"
  else
    bad "an extent that maps the next directory block to block 0 is an error, not an abort" \
        "rc=$rc and no I/O error: the cell did not reach the mapped block"
  fi
else
  bad "hostile fixture 0032 unpacks"
fi

# An extent that covers no blocks (fixture 0034). Every block at or past its
# start tested as inside it, so a write found its block "already backed",
# skipped nothing and asked again: the write never came back. The nightly's
# fuzzer met it as a 55-second timeout.
if hostile_img 0034 "$ALIMG"; then
  out=$(run_deadline 20 "$DUMP" "$ALIMG" write /f x 0 2>&1); rc=$?
  if [ "$rc" -ge 124 ]; then
    bad "a write into a file with a zero-length extent returns" "rc=$rc: it was still running after 20 s"
  elif grep -q 'I/O error' <<<"$out"; then
    ok "a write into a file with a zero-length extent returns, with an error"
  else
    bad "a write into a file with a zero-length extent returns, with an error" \
        "rc=$rc: $(grep -v '^\[core' <<<"$out" | tail -1)"
  fi
  out=$(run_deadline 20 "$DUMP" "$ALIMG" cat /f 2>&1); rc=$?
  if [ "$rc" -lt 124 ] && grep -q 'I/O error' <<<"$out"; then
    ok "and a read of it is an error, not blocks the extent does not map"
  else
    bad "and a read of it is an error, not blocks the extent does not map" "rc=$rc"
  fi
else
  bad "hostile fixture 0034 unpacks"
fi

# A journal walk that circles (fixture 0036). The log walk stopped only on a
# block that failed to match or on coming back to exactly its start block; a
# two-block ring of descriptors with no commit, whose tags step over the start
# every lap, matched for ever. A read-write mount replays, so it never
# returned. A local run of the nightly's campaign met it as a 41-second
# timeout.
if hostile_img 0036 "$ALIMG"; then
  out=$(run_deadline 20 "$DUMP" "$ALIMG" mkdir /x 2>&1); rc=$?
  if [ "$rc" -ge 124 ]; then
    bad "a journal whose descriptors circle its ring is replayed in bounded time" "rc=$rc: it was still running after 20 s"
  elif grep -q 'journal replayed: 0 transaction(s)' <<<"$out"; then
    ok "a journal whose descriptors circle its ring is replayed in bounded time, with nothing to replay"
  else
    bad "a journal whose descriptors circle its ring is replayed in bounded time, with nothing to replay" \
        "rc=$rc: $(grep -v '^\[core' <<<"$out" | tail -1)"
  fi
  # And its log is two blocks, which cannot hold one transaction. The mkdir
  # used to report ENOSPC and then land anyway, unjournaled, at unmount
  # (lwext4 0104): the kernel refuses to write through a log under 1024 blocks
  # after replaying it, and so does the mount now.
  if grep -q 'journal too short' <<<"$out" && ! grep -q '^created inode' <<<"$out"; then
    ok "and a journal too short to hold a transaction refuses the read-write mount after replay"
  else
    bad "and a journal too short to hold a transaction refuses the read-write mount after replay" \
        "$(grep -v '^\[core' <<<"$out" | tail -1)"
  fi
  if ! debugfs -R "ls /" "$ALIMG" 2>/dev/null | grep -qw x; then
    ok "and the mkdir it refused is not on the volume afterwards"
  else
    bad "and the mkdir it refused is not on the volume afterwards" "/x exists"
  fi
  if e2fsck -fn "$ALIMG" >/dev/null 2>&1; then
    ok "and the volume is e2fsck-clean"
  else
    bad "and the volume is e2fsck-clean" "$(e2fsck -fn "$ALIMG" 2>&1 | grep -vE '^(Pass|e2fsck)' | head -2)"
  fi
else
  bad "hostile fixture 0036 unpacks"
fi

# --- an attribute name that is only a prefix -----------------------------------
echo
echo "a POSIX ACL attribute that carries a name"
# "system.posix_acl_access" names its attribute by itself. The name parser
# matched anything that merely began with it and returned a length with no
# name; the lookup compared that many bytes at address zero (fixture 0033).
if hostile_img 0033 "$ALIMG"; then
  listed=$("$DUMP" "$ALIMG" xattr /f 2>/dev/null | awk 'NF{print $1}' | grep '^system\.posix_acl_access' | head -1)
  out=$("$DUMP" "$ALIMG" getxattr /f "${listed:-system.posix_acl_accesssmall}" 2>&1); rc=$?
  if [ "$rc" -lt 128 ]; then
    ok "reading back the name listxattr printed does not crash (${listed:-none listed})"
  else
    bad "reading back the name listxattr printed does not crash" "rc=$rc"
  fi
  out=$("$DUMP" "$ALIMG" getxattr /f system.posix_acl_access 2>&1); rc=$?
  if [ "$rc" -lt 128 ]; then
    ok "and the bare ACL name is still a name of its own (rc=$rc)"
  else
    bad "and the bare ACL name is still a name of its own" "rc=$rc"
  fi
else
  bad "hostile fixture 0033 unpacks"
fi

# --- two xattrs on one inode list cleanly -------------------------------------
echo
echo "two extended attributes on one inode"
# ext4_xattr_list packs each list entry -- a struct that holds pointers --
# straight after the previous entry's name, so any name whose length plus its
# NUL is not a multiple of eight lands the next entry on an odd address:
# undefined behaviour ARM64 tolerates, which is why nothing ever crashed, and
# which UBSan reports from any listxattr of an inode with two attributes.
# macOS gives nearly every file two or three. Found by the soak's fuzzer on
# its fifth round (2026-09-05); fixture 0021 is this exact volume. Red under
# `make test-asan` before patch 0079: "runtime error: member access within
# misaligned address".
XAIMG="$WORK/two-xattrs.img"; new_vol "$XAIMG" 4 1024
"$DUMP" "$XAIMG" create /f 0644        >/dev/null 2>&1
"$DUMP" "$XAIMG" setxattr /f user.a 1  >/dev/null 2>&1
"$DUMP" "$XAIMG" setxattr /f user.bc 2 >/dev/null 2>&1
xaout=$(run_deadline 20 "$DUMP" "$XAIMG" xattr /f 2>&1); xarc=$?
if [ "$xarc" = 0 ] && grep -q "user.a" <<<"$xaout" && grep -q "user.bc" <<<"$xaout" \
   && ! grep -qE "runtime error|AddressSanitizer" <<<"$xaout"; then
  ok "two short-named xattrs on one inode list cleanly, every entry aligned"
else
  bad "two short-named xattrs on one inode list cleanly, every entry aligned" \
      "rc=$xarc: $(grep -m1 -E 'runtime error|AddressSanitizer' <<<"$xaout" || tail -1 <<<"$xaout")"
fi

# --- pre-recovery totals are labelled as such -------------------------------
echo
echo "unreplayed journal in the audit"
# A read-only mount does not replay, so the superblock it reads is whatever
# the last crash left. The field stick reported 2,471,492 free of 1,920,357
# that way; one read-write mount replayed the log and the same volume read
# 1,750,596, agreeing with its descriptors. The audit reported the stale
# number as corruption with nothing to say it was pre-recovery, and an
# investigation went after a value that recovery was about to correct.
IMG="$WORK/unreplayed.img"; new_vol "$IMG" 4 4096
out=$("$DUMP" "$IMG" groups 2>&1)
if grep -q "pre-recovery" <<<"$out"; then
  bad "a clean volume is not labelled pre-recovery" "$(grep -i pre-recovery <<<"$out" | head -1)"
else
  ok "a clean volume is not labelled pre-recovery"
fi
python3 - "$IMG" <<'EOF'
import sys, struct
T = []
for i in range(256):
    c = i
    for _ in range(8):
        c = (c >> 1) ^ (0x82F63B78 if c & 1 else 0)
    T.append(c)
def crc32c(buf, crc=0xFFFFFFFF):
    for b in buf:
        crc = (crc >> 8) ^ T[(crc ^ b) & 0xFF]
    return crc
f = open(sys.argv[1], 'r+b')
f.seek(1024); sb = bytearray(f.read(1024))
# INCOMPAT_RECOVER: the volume says it has a journal still to replay.
struct.pack_into('<I', sb, 96, struct.unpack_from('<I', sb, 96)[0] | 0x0004)
struct.pack_into('<I', sb, 0x3FC, crc32c(bytes(sb[:0x3FC])))
f.seek(1024); f.write(sb); f.close()
EOF
out=$("$DUMP" "$IMG" groups 2>&1)
# Level 3, not 2. The level is the whole difference between a line in a log
# nobody streams and a line the extension can put in front of the person
# holding the stick: the Swift logger routes >= 3 to os_log's error channel,
# and Part B's per-mount ring buffer captures level-3 lines into the event it
# writes for the app to read. "The files look old" is exactly the complaint
# this line answers, so it has to travel.
if grep -q "\[core:3\] read-only mount of an unreplayed journal" <<<"$out"; then
  ok "a read-only mount of a dirty volume says the contents predate the crash"
else
  bad "a read-only mount of a dirty volume says so, at level 3" \
      "$(grep -i unreplayed <<<"$out" | head -1)"
fi
if grep -q "pre-recovery" <<<"$out"; then
  ok "the audit labels its totals pre-recovery when the journal is unreplayed"
else
  bad "the audit labels its totals pre-recovery" \
      "$(grep -iE 'accounting|agrees' <<<"$out" | head -1)"
fi

# Reading an unrecovered volume must still work, and this is load-bearing.
# Structures caught mid-update legitimately fail their checksums there -- that
# is what the field log showed. The allocator refuses a write through a bitmap
# whose checksum failed, and that is only safe because a write cannot reach a
# volume in this state: WRITE_PROLOGUE returns EROFS on a read-only mount, and
# a read-write mount replays before anything else. If reads ever start failing
# here, every crash snapshot becomes unmountable and that refusal has to be
# reconsidered.
prerec_failed=""
for verb in "ls /" probe df groups check orphans; do
  if ! "$DUMP" "$IMG" $verb >/dev/null 2>&1; then
    prerec_failed="$prerec_failed ${verb%% *}"
  fi
done
if [ -z "${prerec_failed:-}" ]; then
  ok "an unrecovered volume can still be read"
else
  bad "an unrecovered volume can still be read" "failed:$prerec_failed"
fi

# --- freeing a range that overhangs the volume ------------------------------
echo
echo "out-of-range free"
# ext4_balloc_free_blocks divided its arguments into a first and last group id
# and walked between them without establishing that the last one exists. A
# range past the end of the medium was walked as if those groups were there,
# crediting a bitmap block's worth of free space per iteration through the
# descriptor table's address arithmetic. That is how a field volume ended up
# with groups claiming more free blocks than they hold.
# Sized so the last group is PARTIAL (33 groups, the last holding 5000 of
# 32768 blocks). A volume whose size divides evenly by the group size has no
# overhang for the walk to get wrong, and this cell passes against the unfixed
# core on such a fixture -- the same blind spot that let a single-block-group
# suite miss the lazy-group bug.
IMG="$WORK/oob-free.img"
rm -f "$IMG"; python3 -c "open('$IMG','wb').truncate((32*32768+5000)*4096)"
"$DUMP" "$IMG" format 4 >/dev/null 2>&1
"$DUMP" "$IMG" create /victim 0644 >/dev/null 2>&1
dd if=/dev/zero of="$WORK/payload" bs=1M count=4 2>/dev/null
"$DUMP" "$IMG" put /victim "$WORK/payload" >/dev/null 2>&1
python3 - "$IMG" <<'EOF'
import sys, struct
f = open(sys.argv[1], 'r+b')
f.seek(1024); sb = f.read(1024)
bs  = 1024 << struct.unpack_from('<I', sb, 24)[0]
isz = struct.unpack_from('<H', sb, 88)[0]
fdb = struct.unpack_from('<I', sb, 20)[0]
tot = struct.unpack_from('<I', sb, 4)[0]
inc = struct.unpack_from('<I', sb, 96)[0]
dsz = struct.unpack_from('<H', sb, 254)[0] if (inc & 0x80) else 32
if dsz == 0: dsz = 32
f.seek((fdb + 1) * bs)
itbl = struct.unpack_from('<I', f.read(dsz), 8)[0]
off = itbl * bs + (12 - 1) * isz          # inode 12, the file just created
f.seek(off + 40); ib = bytearray(f.read(60))
assert struct.unpack_from('<H', ib, 0)[0] == 0xF30A, "not an extent inode"
eb, el, shi, slo = struct.unpack_from('<IHHI', ib, 12)
# Start just inside the volume, run 30000 blocks past its end.
struct.pack_into('<IHHI', ib, 12, eb, 30000, 0, tot - 100)
f.seek(off + 40); f.write(bytes(ib)); f.close()
EOF
rmout=$("$DUMP" "$IMG" rm /victim 2>&1)
# lwext4's own debug output is compiled out of this build, so a refusal has to
# come through the shim's logger or nobody in the field can see it -- and the
# range is the only clue to whatever produced it.
if grep -q "past the end of a .* volume" <<<"$rmout"; then
  ok "the refused range is reported, not silently dropped"
else
  bad "the refused range is reported" "$(tail -2 <<<"$rmout" | tr '\n' ' ')"
fi
out=$("$DUMP" "$IMG" groups 2>&1); rc=$?
if grep -q "claim more free blocks than they hold" <<<"$out"; then
  bad "freeing past the end of the volume leaves no impossible group" \
      "$(grep 'claim more' <<<"$out" | head -1)"
else
  ok "freeing past the end of the volume leaves no impossible group"
fi
if [ "$rc" -eq 0 ]; then
  ok "the accounting still adds up after an out-of-range free"
else
  bad "the accounting still adds up after an out-of-range free" \
      "$(tail -3 <<<"$out" | tr '\n' ' ')"
fi

# --- the core stays quiet on a healthy volume -------------------------------
# lwext4's DBG_WARN lines were compiled out of this build, so twenty-two
# "extent block checksum failed" reports per suite run went unheard -- all of
# them spurious, from checksumming the in-inode extent root as though it were a
# block. Now that the level reaches the logger, the channel is only worth
# having if it is silent when nothing is wrong: one false positive per file
# teaches everyone to ignore the next real one.
echo
echo "core diagnostics on a healthy volume"
IMG="$WORK/quiet.img"; new_vol "$IMG" 4 4096
qout=$( { "$DUMP" "$IMG" mkdir /q
          "$DUMP" "$IMG" create /q/f 0644
          "$DUMP" "$IMG" write /q/f "some bytes"
          "$DUMP" "$IMG" setxattr /q/f user.k v
          "$DUMP" "$IMG" ls /
          "$DUMP" "$IMG" stat /q/f
          "$DUMP" "$IMG" extents /q/f; } 2>&1 )
qn=$(grep -cE "\[(warn|error)\]" <<<"$qout")
if [ "$qn" = 0 ]; then
  ok "an ordinary workload provokes no core warnings"
else
  bad "an ordinary workload provokes no core warnings" \
      "$(grep -oE '\[(warn|error)\].*' <<<"$qout" | sort -u | head -2 | tr '\n' ' ')"
fi

# --- a damaged superblock is not reported as an unsupported one -------------
echo
echo "damaged superblock wording"
# lwext4 folds its superblock-checksum test into the same boolean that reports
# feature problems, so a damaged superblock came back as "unsupported
# filesystem feature" -- which sends the user hunting for a missing driver
# feature instead of running e2fsck.
IMG="$WORK/statfs-damaged.img"; new_vol "$IMG" 4 4096
python3 - "$IMG" <<'EOF'
import struct, sys
f = open(sys.argv[1], 'r+b')
f.seek(1024 + 12); f.write(struct.pack('<I', 999999))   # edited, not re-stamped
f.close()
EOF
out=$("$DUMP" "$IMG" df 2>&1 || true)
if grep -q "superblock is damaged" <<<"$out"; then
  ok "a bad superblock checksum is reported as damage, not as a missing feature"
else
  bad "a bad superblock checksum is reported as damage" "$(head -2 <<<"$out")"
fi

# --- inspection commands neither fail nor write ------------------------------
echo
echo "read-only commands stay read-only"
# Every suite reads these verbs' stdout and asserts on its content; almost none
# looks at the exit code (68 call sites capture output, 6 check status). So a
# change that made the mount dirty -- correct output, then a failed write-back
# at unmount -- passed 114 cells while every read-only command exited 1. The
# cause was auditing group descriptors through ext4_fs_get_block_group_ref,
# which initializes and dirties any group still flagged BLOCK_UNINIT rather
# than merely reading it.
#
# The exit code is only half the guard. On a read-write mount that same change
# writes silently instead of failing, so the image itself must come back
# byte-identical.
# Sized for many groups on purpose. A small fixture has one block group, and
# group 0 is always written out at format, so nothing is left flagged
# BLOCK_UNINIT -- the very state that made the regression fire. Every fixture
# in the suite was single-group, which is why 114 cells stayed green against a
# build where this failed. Sparse, so it costs bytes, not gigabytes.
IMG="$WORK/readonly.img"
rm -f "$IMG"; python3 -c "open('$IMG','wb').truncate(4*1024*1024*1024)" 2>/dev/null \
  || python3 -c "import sys;open(sys.argv[1],'wb').truncate(4*1024*1024*1024)" "$IMG"
"$DUMP" "$IMG" format 4 >/dev/null 2>&1
uninit() { dumpe2fs "$1" 2>/dev/null | grep -c 'BLOCK_UNINIT'; }
fresh_uninit=$(uninit "$IMG")
if [ "${fresh_uninit:-0}" -gt 1 ]; then
  ok "the fixture keeps $fresh_uninit groups uninitialized after format"
else
  bad "the fixture keeps groups uninitialized after format" \
      "uninit groups=${fresh_uninit:-none} (is something materializing them?)"
fi
"$DUMP" "$IMG" mkdir /d              >/dev/null 2>&1
"$DUMP" "$IMG" create /d/f 0644      >/dev/null 2>&1
"$DUMP" "$IMG" write /d/f "content"  >/dev/null 2>&1
"$DUMP" "$IMG" setxattr /d/f user.k v >/dev/null 2>&1
# Writing one small file touches group 0, which format already initialized, so
# a healthy build consumes no lazy groups here. The regression consumes all of
# them on any read-write mount -- measured separately from inspection so each
# failure names the thing that actually caused it.
written_uninit=$(uninit "$IMG")
if [ "$fresh_uninit" = "$written_uninit" ]; then
  ok "writing one small file consumes no lazy groups ($written_uninit intact)"
else
  bad "writing one small file consumes no lazy groups" \
      "uninit groups $fresh_uninit -> $written_uninit"
fi

before=$(md5 -q "$IMG" 2>/dev/null || md5sum "$IMG" | cut -d' ' -f1)

ro_failed=""
while read -r verb args; do
  [ -z "$verb" ] && continue
  if ! "$DUMP" "$IMG" $verb $args >/dev/null 2>&1; then
    ro_failed="$ro_failed $verb"
  fi
done <<'VERBS'
probe
ls /
stat /d/f
cat /d/f
extents /d/f
xattr /d/f
orphans
check
df
groups
VERBS

if [ -z "$ro_failed" ]; then
  ok "every read-only command exits 0 on a healthy volume"
else
  bad "every read-only command exits 0 on a healthy volume" "failed:$ro_failed"
fi

after=$(md5 -q "$IMG" 2>/dev/null || md5sum "$IMG" | cut -d' ' -f1)
if [ "$before" = "$after" ]; then
  ok "inspecting a volume leaves it byte-identical"
else
  bad "inspecting a volume leaves it byte-identical" "$before -> $after"
fi

after_uninit=$(uninit "$IMG")
if [ "$written_uninit" = "$after_uninit" ]; then
  ok "inspection consumes no lazily-initialized groups ($after_uninit intact)"
else
  bad "inspection consumes no lazily-initialized groups" \
      "uninit groups $written_uninit -> $after_uninit"
fi

# Which groups are lazy, counted by us and by e2fsprogs independently. The
# mount-time audit reports one sum for the whole volume, which says that the
# accounting is wrong but not where; this is the breakdown that says where,
# and it is only trustworthy if it agrees with a tool that does not share our
# descriptor-addressing code.
gout=$("$DUMP" "$IMG" groups 2>/dev/null)
g_uninit=$(sed -nE 's/^[0-9]+ group\(s\), ([0-9]+) still BLOCK_UNINIT$/\1/p' <<<"$gout")
if [ -n "$g_uninit" ] && [ "$g_uninit" = "$after_uninit" ]; then
  ok "groups counts the same $g_uninit lazy groups dumpe2fs does"
else
  bad "groups counts the same lazy groups dumpe2fs does" \
      "groups=${g_uninit:-none} dumpe2fs=$after_uninit"
fi
if grep -q "^the two agree$" <<<"$gout"; then
  ok "the per-group counts add up to the cached total on a healthy volume"
else
  bad "the per-group counts add up to the cached total" \
      "$(grep -E 'disagree|superblock says' <<<"$gout" | head -2 | tr '\n' ' ')"
fi
if grep -qE '^ +[0-9]+ +[0-9]+ +[0-9]+ +[0-9]+ ' <<<"$gout"; then
  ok "the breakdown names groups individually, not just a total"
else
  bad "the breakdown names groups individually" "$(head -3 <<<"$gout")"
fi

# --- a failed assertion reports through the logger, not stdout --------------
echo
echo "assertion failure reporting"
# Sandboxed, the appex has no stdout anyone can read; a failed lwext4 assert
# used to printf there and vanish. It must go through the logger (stderr in
# the tool, os_log in the appex) instead.
so=$("$DUMP" x __assert_selftest 2>/dev/null)          # stdout only
se=$("$DUMP" x __assert_selftest 2>&1 >/dev/null)      # stderr only
if grep -qi "assertion" <<<"$so"; then
  bad "a tripped assertion does not print to stdout" "stdout: $so"
else
  ok "a tripped assertion does not print to stdout"
fi
if grep -qi "assertion failed at" <<<"$se"; then
  ok "a tripped assertion is reported through the logger (stderr)"
else
  bad "a tripped assertion is reported through the logger" "stderr: $se"
fi

# --- hostile journal geometry -----------------------------------------------
# Fields the journal superblock and revoke blocks state about themselves,
# believed before anything bounded them. blocksize larger than the real block
# turned every checksum pass and replay memcpy into an out-of-bounds access
# (the checksum helper WRITES past the buffer, zeroing the tail in place);
# a revoke count below its own header size underflowed to ~2^30 fabricated
# entries -- reads past the block, a heap allocation each, then an abort.
# Both are one corrupt field on a stick, hit during mount.
#
# The fixtures use mke2fs without metadata_csum so the journal superblock
# carries no self-checksum -- the checksummed format rejects blunt corruption
# by luck; the fields must be bounded regardless (a crafted image checksums
# itself consistently). A wedged driver is the failure mode here, so every
# run gets a deadline: a kill is a FAIL, not a hang.
echo ""
echo "hostile journal geometry"

# run_deadline comes from Tests/lib.sh.

# Is there a sanitizer watching?
#
# Captured, not piped into grep -q: under `set -o pipefail` grep -q exits at
# the first hit, nm takes SIGPIPE, and the pipeline reports failure -- so a
# present symbol reads as absent, intermittently, which is the worst way for
# a check to be wrong.
have_ubsan() {
  local syms; syms="$(nm "$DUMP" 2>/dev/null)"
  case "$syms" in *__ubsan*) return 0 ;; *) return 1 ;; esac
}

if ! command -v mke2fs >/dev/null; then
  echo "  (mke2fs not found; skipping journal-geometry cells)"
else
  JG="$WORK/jgeo.img"
  make_jgeo() {  # fresh no-csum journalled volume; prints the jsb byte offset
    rm -f "$JG"
    mke2fs -q -F -b 4096 -O ^metadata_csum,^64bit -J size=4 "$JG" 16384 \
      2>/dev/null
    local blk
    blk=$(debugfs -R "blocks <8>" "$JG" 2>/dev/null \
          | tr ' ' '\n' | grep -v '^$' | head -1)
    echo $(( blk * 4096 ))
  }

  # jbd superblock layout: 12-byte header, then s_blocksize at +12,
  # s_maxlen at +16, s_first at +20 -- all big-endian.
  poke_be32() {  # poke_be32 <img> <offset> <value>
    python3 - "$1" "$2" "$3" <<'PY'
import struct, sys
path, off, val = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
with open(path, 'r+b') as f:
    f.seek(off)
    f.write(struct.pack('>I', val))
PY
  }

  jsb=$(make_jgeo)
  poke_be32 "$JG" $((jsb + 12)) 65536        # blocksize 16x the real one
  run_deadline 15 "$DUMP" "$JG" create /x >/dev/null 2>&1; rc=$?
  if [ $rc -ge 1 ] && [ $rc -lt 128 ]; then
    ok "an oversized journal blocksize is refused, not believed (rc=$rc)"
  else
    bad "an oversized journal blocksize is refused" \
        "rc=$rc (0 = accepted, >=128 = crashed or wedged)"
  fi

  jsb=$(make_jgeo)
  poke_be32 "$JG" $((jsb + 16)) 0            # maxlen 0: wrap() divides by faith
  run_deadline 15 "$DUMP" "$JG" create /x >/dev/null 2>&1; rc=$?
  if [ $rc -ge 1 ] && [ $rc -lt 128 ]; then
    ok "a zero-length journal is refused, not believed (rc=$rc)"
  else
    bad "a zero-length journal is refused" "rc=$rc"
  fi

  # A revoke block whose count underflows. The fixture earns real revoke
  # blocks (directories created and removed in one session), the power-cut
  # knob leaves them unreplayed, then the count is set below its own header.
  jsb=$(make_jgeo)
  {
    for i in 1 2 3 4 5 6 7 8; do
      echo "mkdir /t$i"; echo "create /t$i/x"; echo "rm /t$i/x"; echo "rm /t$i"
      echo "create /f$i"
    done
  } > "$WORK/jgeo-load.txt"
  EXT4DUMP_FAIL_AFTER=60 "$DUMP" "$JG" script "$WORK/jgeo-load.txt" \
    >/dev/null 2>&1
  poked=$(python3 - "$JG" "$jsb" <<'PY'
import struct, sys
path, jsb = sys.argv[1], int(sys.argv[2])
JBD_MAGIC = 0xC03B3998
n = 0
with open(path, 'r+b') as f:
    # walk the 4 MiB journal region one block at a time
    for i in range(1, 1024):
        f.seek(jsb + i * 4096)
        hdr = f.read(12)
        if len(hdr) < 12:
            break
        magic, btype, _ = struct.unpack('>III', hdr)
        if magic == JBD_MAGIC and btype == 5:        # revoke block
            f.seek(jsb + i * 4096 + 12)
            f.write(struct.pack('>I', 12))           # < header size: underflow
            n += 1
print(n)
PY
)
  if [ "${poked:-0}" -eq 0 ]; then
    bad "revoke-count fixture holds no revoke blocks" \
        "the cut left none in the log; nothing was tested"
  else
    run_deadline 20 "$DUMP" "$JG" label AFTER >/dev/null 2>&1; rc=$?
    if [ $rc -lt 128 ]; then
      ok "an underflowing revoke count is bounded, not walked ($poked block(s), rc=$rc)"
    else
      bad "an underflowing revoke count is bounded" \
          "rc=$rc: recovery walked ~2^30 fabricated entries"
    fi
  fi
fi

# --- a corrupt extent header ------------------------------------------------
# The extent tree's own headers state how many entries they hold and how many
# they could hold, and both were believed. eh_max is used as the stride to the
# checksum tail (12 + 12 * eh_max, which for 0xFFFF is 786 KB past a 4 KB
# block) and eh_entries bounds the binary search, so a corrupt inode turned
# reading one file into a heap overflow -- read on every path, and write on the
# checksum-setting one. The root header made it worse: it lives inside the
# inode, never passed through the block reader, and so was the one header
# nothing validated, reachable without a single valid checksum anywhere.
#
# Confirmed with AddressSanitizer before the fix: `cat` on the file below was
# a heap-buffer-overflow in ext4_ext_binsearch, reached from a plain read.
# Run this suite under `make test-asan` for that to be the assertion; without
# the sanitizer it still catches a crash or a hang.
echo ""
echo "a corrupt extent header"

EXTIMG="$WORK/extent_hdr.img"
rm -f "$EXTIMG"; dd if=/dev/zero of="$EXTIMG" bs=1M count=64 2>/dev/null
"$DUMP" "$EXTIMG" format 4 >/dev/null 2>&1
"$DUMP" "$EXTIMG" create /victim >/dev/null 2>&1
"$DUMP" "$EXTIMG" write /victim hello-world >/dev/null 2>&1

imap=$(debugfs -R 'imap <12>' "$EXTIMG" 2>/dev/null)
blk=$(sed -n 's/.*located at block \([0-9]*\).*/\1/p' <<<"$imap")
off=$(sed -n 's/.*offset \(0x[0-9a-f]*\).*/\1/p' <<<"$imap")
if [ -z "$blk" ] || [ -z "$off" ]; then
  bad "could not locate the inode to corrupt" "debugfs said: $imap"
else
  python3 - "$EXTIMG" "$blk" "$off" <<'PYEOF'
import struct, sys
img, blk, off = sys.argv[1], int(sys.argv[2]), int(sys.argv[3], 16)
d = bytearray(open(img, 'rb').read())
hdr = blk * 4096 + off + 40          # i_block[] holds the root extent header
magic, entries, mx, depth = struct.unpack_from('<HHHH', d, hdr)
# Claim far more entries, and far more room, than 60 bytes can hold.
struct.pack_into('<HHHH', d, hdr, magic, 0x4000, 0xFFFF, depth)
open(img, 'wb').write(d)
PYEOF
  for verb in "cat /victim" "extents /victim" "write /victim x"; do
    out=$(run_deadline 20 "$DUMP" "$EXTIMG" $verb 2>&1); rc=$?
    if [ $rc -ge 128 ]; then
      bad "a corrupt extent header is refused ($verb)" "rc=$rc: crashed or hung"
    elif grep -qi 'AddressSanitizer' <<<"$out"; then
      bad "a corrupt extent header is refused ($verb)" "sanitizer reported an overflow"
    else
      ok "a corrupt extent header is refused, not walked ($verb)"
    fi
  done
fi

# --- undefined behaviour on ordinary media ----------------------------------
# Not a corrupt image: a perfectly ordinary one.
#
# ext4_xattr_list() sizes its output buffer in two loops -- one for the
# attributes stored in the inode body, one for those in a separate block --
# and both used the (char *)((T *)0 + 1) - (char *)(T *)0 idiom to spell
# sizeof. Patch 0003 fixed the first. The second went on undefined for as
# long as it did because reaching it needs attributes that do NOT fit in the
# inode, which means 128-byte inodes, and every fixture in this project used
# 256-byte ones. A fuzzing seed built with -I 128 found it on the first run,
# unmutated.
#
# This cell is only an assertion under `make test-asan`, where the tool is
# built with UBSan; in a release build there is nothing to detect and it says
# so rather than passing quietly.
echo ""
echo "undefined behaviour on ordinary media"

if ! command -v mke2fs >/dev/null; then
  echo "  (mke2fs not found; skipping the 128-byte-inode xattr cell)"
else
  UBIMG="$WORK/ub_xattr_block.img"
  rm -f "$UBIMG"; dd if=/dev/zero of="$UBIMG" bs=1M count=3 2>/dev/null
  # -I 128: no extra inode space at all, so every attribute goes to a block.
  mke2fs -q -F -b 1024 -N 128 -I 128 -O ^metadata_csum,^64bit,extent,dir_index \
      "$UBIMG" 2>/dev/null
  head -c 700 /dev/urandom | base64 | head -c 700 > "$WORK/ub_value"
  printf 'hello\n' > "$WORK/ub_file"
  debugfs -w -f /dev/stdin "$UBIMG" >/dev/null 2>&1 <<EOF
write $WORK/ub_file victim
quit
EOF
  debugfs -w -f /dev/stdin "$UBIMG" >/dev/null 2>&1 <<EOF
ea_set -f $WORK/ub_value /victim user.big
quit
EOF

  if ! debugfs -R "ea_list /victim" "$UBIMG" 2>/dev/null | grep -q "user.big"; then
    bad "a 128-byte-inode volume carries an xattr block" \
        "debugfs would not set the attribute; the cell tested nothing"
  else
    ubout=$(run_deadline 20 "$DUMP" "$UBIMG" xattr /victim 2>&1); ubrc=$?
    # Is there a sanitizer watching at all? Without one this proves nothing,
    # and saying "ok" would be a lie told once per release build.
    if have_ubsan; then
      if grep -q "runtime error:" <<<"$ubout"; then
        bad "listing an xattr block is free of undefined behaviour" \
            "$(grep -m1 'runtime error:' <<<"$ubout")"
      elif [ $ubrc -ge 128 ]; then
        bad "listing an xattr block is free of undefined behaviour" "rc=$ubrc"
      else
        ok "listing an xattr block is free of undefined behaviour (UBSan watching)"
      fi
    else
      echo "  note  the xattr-block UB cell needs 'make test-asan' to mean anything"
      echo "        (this build has no UBSan; the listing itself succeeded: rc=$ubrc)"
    fi
  fi

  # A read-write mount, which is a different question from a read-only one:
  # ext4_mount() writes the superblock to clear VALID_FS before the block
  # layer has been told its logical block size, and patch 0023's
  # cache-coherency update then took a modulo by that zero. Every read-write
  # mount, since 0023 landed, on every volume. Nothing noticed because UBSan
  # only prints when it is not made fatal, and no suite read the printing.
  RWIMG="$WORK/ub_rw_mount.img"
  rm -f "$RWIMG"; dd if=/dev/zero of="$RWIMG" bs=1M count=4 2>/dev/null
  mke2fs -q -F -b 1024 -N 128 -I 256 -O metadata_csum,64bit,extent,dir_index \
      -J size=1 "$RWIMG" 2>/dev/null
  rwout=$(run_deadline 20 "$DUMP" "$RWIMG" mkdir /ubdir 2>&1); rwrc=$?
  if have_ubsan; then
    if grep -q "runtime error:" <<<"$rwout"; then
      bad "a read-write mount is free of undefined behaviour" \
          "$(grep -m1 'runtime error:' <<<"$rwout")"
    elif [ $rwrc -ge 128 ]; then
      bad "a read-write mount is free of undefined behaviour" "rc=$rwrc"
    else
      ok "a read-write mount is free of undefined behaviour (UBSan watching)"
    fi
  else
    echo "  note  the read-write UB cell needs 'make test-asan' to mean anything"
    echo "        (this build has no UBSan; the mkdir itself returned rc=$rwrc)"
  fi

  # --- a feature this driver reads wrongly must be refused, not mounted ----
  # meta_bg scatters the group descriptors through the volume instead of
  # putting them after the superblock, and lwext4's placement arithmetic does
  # not agree with e2fsprogs about where they land past the first meta block
  # group. It was on the supported list until it was measured: on a volume
  # e2fsck calls clean the driver failed a descriptor checksum, could not read
  # an inode debugfs reads fine, and reported 137 GB of data from 5 MiB.
  # Writing was worse -- 150 creates left 59 inodes in groups still flagged
  # INODE_UNINIT.
  #
  # This cell is the whole claim: refused at the probe, and the volume
  # untouched by an attempted write. It needs no sanitizer to mean something.
  MBIMG="$WORK/meta_bg.img"
  rm -f "$MBIMG"; dd if=/dev/zero of="$MBIMG" bs=1M count=5 2>/dev/null
  if mke2fs -q -F -t ext4 -b 1024 -g 1024 -N 512 -I 256 \
       -O metadata_csum,64bit,extent,dir_index,meta_bg,^resize_inode \
       -J size=1 "$MBIMG" 2>/dev/null; then
    mb_verdict=$("$DUMP" "$MBIMG" probe 2>/dev/null | awk '/^verdict:/{print $2}')
    if [ "$mb_verdict" = "UNSUPPORTED" ]; then
      ok "a meta_bg volume is refused, not mounted"
    else
      bad "a meta_bg volume is refused, not mounted" \
          "verdict $mb_verdict: this driver reads meta_bg descriptors incorrectly"
    fi

    mb_before=$(md5 -q "$MBIMG" 2>/dev/null || md5sum "$MBIMG" | cut -d' ' -f1)
    {
      echo "mkdir /d"
      mb_i=1
      while [ $mb_i -le 150 ]; do echo "create /d/n$mb_i"; mb_i=$((mb_i+1)); done
    } | run_deadline 40 "$DUMP" "$MBIMG" script - >/dev/null 2>&1
    mb_after=$(md5 -q "$MBIMG" 2>/dev/null || md5sum "$MBIMG" | cut -d' ' -f1)
    if [ "$mb_before" = "$mb_after" ] && e2fsck -fn "$MBIMG" >/dev/null 2>&1; then
      ok "and a write to one leaves it untouched and e2fsck-clean"
    else
      bad "a write to a meta_bg volume leaves it untouched" \
          "$(e2fsck -fn "$MBIMG" 2>&1 | grep -m1 INODE_UNINIT || echo "the image changed")"
    fi
  else
    echo "  (this mke2fs cannot create meta_bg; skipping the refusal cell)"
  fi
fi

finish
