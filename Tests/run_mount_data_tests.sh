#!/usr/bin/env bash
# Does a file written through a real FSKit mount read back byte-exact?
#
# Nothing asked that before this suite. Of the five suites that take a real
# mount, only the LUKS one checksums a file; run_throughput_tests.sh writes
# /dev/zero and asserts on size, which cannot see corruption because zeros stay
# zeros whatever happens to them. The differential suite against Linux is the
# strongest oracle in the tree and never mounts at all -- it drives ext4dump.
# So the mounted data path, which is the only path a user's files ever take,
# was covered by nothing, and a field report of corrupted images was the first
# thing to notice.
#
# Everything here runs on an attached disk image: no hardware, no sudo, no
# operator. `mount -F -t ext4` works unprivileged on an hdiutil device owned by
# the attaching user.
#
# Contents come from tools/datafile.c, seeded rather than checksummed, so a
# failure reports the first wrong byte and its alignment instead of "the hash
# differs". Block-aligned zeros and a ragged few bytes are different bugs.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/Tests/lib.sh"

export PATH="/opt/homebrew/opt/e2fsprogs/sbin:/opt/homebrew/opt/e2fsprogs/bin:$PATH"

DUMP="$ROOT/build/bin/ext4dump"
DATA="$ROOT/build/bin/datafile"
WORK="$ROOT/build/mountdata"
MNT="$WORK/mnt"
DEV=""
# The log checks read from this second on, and `log show --start` counts in
# whole seconds; a run started the second the last one ended read that run's
# read-only volume as its own. So the run starts on a fresh second.
STARTED_AT=$(( $(date +%s) + 1 ))
while [ "$(date +%s)" -lt "$STARTED_AT" ]; do sleep 0.1; done

[ -x "$DUMP" ] || { echo "build first: make tools"; exit 1; }
[ -x "$DATA" ] || { echo "build first: make tools"; exit 1; }

rm -rf "$WORK"; mkdir -p "$WORK" "$MNT"

note() { printf "        %s\n" "$*"; }

cleanup() {
    umount "$MNT" 2>/dev/null
    [ -n "$DEV" ] && hdiutil detach "$DEV" -force >/dev/null 2>&1
    return 0
}
trap cleanup EXIT

echo "########## MOUNTED DATA INTEGRITY ##########"
echo ""

# --------------------------------------------------------------- primitives --

attach_and_mount() {  # attach_and_mount <image>
    DEV=$(hdiutil attach -imagekey diskimage-class=CRawDiskImage -nomount "$1" \
          | head -1 | awk '{print $1}')
    [ -n "$DEV" ] || { note "could not attach $1"; exit 1; }
    local out
    if ! out=$(mount -F -t ext4 "${DEV#/dev/}" "$MNT" 2>&1); then
        if printf '%s' "$out" | grep -q "is disabled"; then
            note "the extension is installed but not enabled."
            note "System Settings > General > Login Items & Extensions"
            note "  > File System Extensions, then run this again."
            note "SKIPPED"
            hdiutil detach "$DEV" >/dev/null 2>&1; DEV=""
            exit 77
        fi
        note "mount failed: $out"
        exit 1
    fi
    assert_mounted "after mounting"
}

# Every write below goes through a path, not a handle. If the volume stops
# being mounted the path still resolves, the writes still succeed, and they
# land on the boot disk -- so the run continues and reports on a volume nothing
# ever touched. Borrowed from run_mount_crash_tests.sh, which learned it first.
assert_mounted() {  # assert_mounted <when>
    if ! mount | grep -q "^$DEV on .*$(basename "$MNT") "; then
        note "the volume is not mounted at $MNT ($1)"
        note "everything below would measure the boot disk, so stopping here"
        exit 1
    fi
}

detach_volume() {
    umount "$MNT" 2>/dev/null
    hdiutil detach "$DEV" >/dev/null 2>&1
    DEV=""
}

# Unmount and mount again before reading. Without this the page cache answers
# every read with the bytes just written and the volume is never consulted --
# the single easiest way to write a data-integrity suite that cannot fail.
remount() {  # remount <image>
    umount "$MNT" 2>/dev/null
    hdiutil detach "$DEV" >/dev/null 2>&1
    DEV=""
    attach_and_mount "$1"
}

# A volume with the requested geometry. `blocks` is chosen by the caller so
# that both an evenly-dividing volume and one with a short last group get
# exercised: an overhanging free range is only mis-walked when the last group
# is partial, which is how one bug stayed invisible until the fixture changed.
make_volume() {  # make_volume <image> <blocks> [generation] [block size]
    local img="$1" blocks="$2" gen="${3:-4}" bs="${4:-4096}"
    rm -f "$img"
    python3 -c "open('$img','wb').truncate($blocks * $bs)"
    "$DUMP" "$img" format "$gen" "$bs" MOUNTDATA >/dev/null 2>&1
}

# Blocks per group is the number of bits in one bitmap block, so it follows the
# block size: 32768 at 4 KiB, 8192 at 1 KiB. A "partial last group" fixture has
# to be built from the right one -- get it wrong and the volume divides evenly,
# which tests nothing and looks identical from the outside. That is exactly how
# the out-of-range free bug stayed hidden until a fixture changed.
blocks_per_group() { echo $(( $1 * 8 )); }
even_groups()   { echo $(( 32 * $(blocks_per_group "$1") )); }
partial_group() { echo $(( 32 * $(blocks_per_group "$1") + 5000 )); }

# ------------------------------------------------------------------- cells --

# name : bytes : datafile flags
#
# The sizes bracket the boundaries the write path actually branches on: below a
# block, exactly a block, a few blocks, a run long enough to coalesce, and one
# large enough to cross block groups. The --prealloc rows are the shape macOS
# uses before every large copy, which takes a different branch again --
# ext4_write.c writes into the still-unwritten extent and marks it written
# afterwards, skipping the zeroing pass. That branch had no test at all.
#
# The two plain tail-* rows carry the same partial-tail shape WITHOUT
# preallocation, which is the only way it reaches ext2 and ext3: every
# prealloc row is skipped there, and without these the generations using
# indirect mapping would have been tested on five block-aligned sizes and a
# single sub-block file -- missing the exact shape that caused the worst bug
# found this week, in the one path that has never been mounted.
#
# The prealloc-tail rows exist because every size above is either sub-block or
# an exact multiple of 4096, and that omission hid a live data-corruption bug
# for the whole of this suite's first day. A preallocated write whose LAST
# bytes are a partial block put that tail at the start of the write instead of
# at its own offset, because the block was classified as past-the-end:
# have_blocks comes from i_size, and preallocated space lies beyond i_size.
# Real files are not multiples of the block size, so this hit almost
# everything a user copied while every cell here stayed green.
CASES=$(cat <<'EOF'
sub-block|1000|
one-block|4096|
few-blocks|65536|
one-megabyte|1048576|
eight-megabytes|8388608|
preallocated-1m|1048576|--prealloc
preallocated-8m|8388608|--prealloc
preallocated-64m|67108864|--prealloc
tail-131313|131313|
tail-3000001|3000001|
prealloc-tail-4097|4097|--prealloc
prealloc-tail-5000|5000|--prealloc
prealloc-tail-131313|131313|--prealloc
prealloc-tail-40424|40424|--prealloc
prealloc-tail-3000001|3000001|--prealloc
EOF
)

# Preallocation needs extents, and ext2/ext3 do not have them -- their files use
# indirect block mapping. So the --prealloc rows do not apply there; the
# question "what does F_PREALLOCATE do on an indirect file" gets its own
# assertion below rather than being smuggled in as a silent skip.
case_applies() {  # case_applies <generation> <flags>
    [ "$1" -ge 4 ] || [ -z "$2" ]
}

run_geometry() {  # run_geometry <label> <blocks> [generation] [block size]
    local label="$1" blocks="$2" gen="${3:-4}" bs="${4:-4096}"
    local img="$WORK/$label.img"
    echo "$label volume ($blocks blocks, ext$gen, ${bs}-byte blocks)"

    make_volume "$img" "$blocks" "$gen" "$bs"
    attach_and_mount "$img"

    local seed=1000
    # --- write every case -----------------------------------------------
    while IFS='|' read -r name bytes flags; do
        [ -z "$name" ] && continue
        seed=$((seed + 1))
        case_applies "$gen" "$flags" || continue
        if ! out=$($DATA write "$MNT/$name.bin" "$bytes" "$seed" $flags 2>&1); then
            bad "$label: writing $name" "$out"
            continue
        fi
        assert_mounted "after writing $name"
    done <<< "$CASES"

    # --- cold read back -------------------------------------------------
    remount "$img"
    seed=1000
    local failed=0
    while IFS='|' read -r name bytes flags; do
        [ -z "$name" ] && continue
        seed=$((seed + 1))
        case_applies "$gen" "$flags" || continue
        if out=$($DATA verify "$MNT/$name.bin" "$bytes" "$seed" 2>&1); then
            :
        else
            bad "$label: $name reads back byte-exact" "$out"
            failed=1
        fi
    done <<< "$CASES"
    [ "$failed" = 0 ] && ok "$label: every file reads back byte-exact after a remount"

    # --- overwrite in place, then re-verify -----------------------------
    # Its own file, not one from CASES: the offline pass below re-derives every
    # case from its original seed, and overwriting one of them there would make
    # that pass fail on a file this cell deliberately changed.
    $DATA write "$MNT/overwrite.bin" 1048576 2000 >/dev/null 2>&1
    $DATA write "$MNT/overwrite.bin" 1048576 2001 >/dev/null 2>&1
    assert_mounted "after overwriting"
    remount "$img"
    if out=$($DATA verify "$MNT/overwrite.bin" 1048576 2001 2>&1); then
        ok "$label: overwriting a file in place leaves the new contents"
    else
        bad "$label: overwriting a file in place leaves the new contents" "$out"
    fi

    # --- concurrent writers ---------------------------------------------
    # The mounted driver is multi-threaded -- a field copy showed seven worker
    # threads -- while every offline suite is serial. Nothing tested this.
    local pids=() i
    for i in 1 2 3 4 5 6; do
        $DATA write "$MNT/conc$i.bin" 4194304 $((3000 + i)) >/dev/null 2>&1 &
        pids+=($!)
    done
    local conc_ok=1
    for i in "${!pids[@]}"; do wait "${pids[$i]}" || conc_ok=0; done
    [ "$conc_ok" = 1 ] || bad "$label: six concurrent writers all succeed" "a writer exited non-zero"
    assert_mounted "after concurrent writes"

    remount "$img"
    local cfail=0
    for i in 1 2 3 4 5 6; do
        if ! out=$($DATA verify "$MNT/conc$i.bin" 4194304 $((3000 + i)) 2>&1); then
            bad "$label: concurrent file $i reads back byte-exact" "$out"
            cfail=1
        fi
    done
    [ "$cfail" = 0 ] && ok "$label: six files written concurrently all read back byte-exact"

    detach_volume

    # --- the same bytes, read by the core instead of FSKit ---------------
    # A mounted-only check cannot tell a bad write from a bad read: both make
    # the file wrong through the mount. ext4dump shares the core and none of
    # FSKit, so agreement here means the bytes on the medium are right.
    seed=1001
    local ofail=0 checked=0
    while IFS='|' read -r name bytes flags; do
        [ -z "$name" ] && continue
        if ! case_applies "$gen" "$flags"; then seed=$((seed + 1)); continue; fi
        "$DUMP" "$img" cat "/$name.bin" > "$WORK/offline.bin" 2>/dev/null
        if ! out=$($DATA verify "$WORK/offline.bin" "$bytes" "$seed" 2>&1); then
            bad "$label: $name reads correctly offline through the core" "$out"
            ofail=1
        fi
        checked=$((checked + 1))
        seed=$((seed + 1))
    done <<< "$CASES"
    [ "$ofail" = 0 ] && ok "$label: all $checked files read correctly offline through the core"

    # --- every read-only verb still exits 0 --------------------------------
    # The historical failure this guards: a change made the mount dirty, so
    # every read-only command exited 1 while 114 cells that only inspected
    # OUTPUT stayed green. run_bounds_tests.sh sweeps for it, but only on an
    # image ext4dump wrote. This is the same sweep on a volume written through
    # the MOUNT, which is where every bug found in this driver has been.
    ro_failed=""
    while read -r verb args; do
        [ -z "$verb" ] && continue
        "$DUMP" "$img" $verb $args >/dev/null 2>&1 || ro_failed="$ro_failed $verb"
    done <<'ROVERBS'
probe
ls /
stat /one-megabyte.bin
cat /one-megabyte.bin
xattr /one-megabyte.bin
df
groups
orphans
check
ROVERBS
    if [ -z "$ro_failed" ]; then
        ok "$label: every read-only verb exits 0 after a mounted write"
    else
        bad "$label: every read-only verb exits 0 after a mounted write" \
            "failed:$ro_failed"
    fi

    # --- what preallocation does where there are no extents ----------------
    if [ "$gen" -lt 4 ]; then
        attach_and_mount "$img"
        if "$DATA" write "$MNT/prealloc-probe.bin" 131313 4242 --prealloc \
               >/dev/null 2>&1; then
            bad "$label: F_PREALLOCATE is refused where extents do not exist" \
                "it was accepted; an indirect file cannot carry an unwritten range"
        else
            ok "$label: F_PREALLOCATE is refused where extents do not exist"
        fi
        detach_volume
    fi

    # --- structure --------------------------------------------------------
    if out=$(e2fsck -fn "$img" 2>&1); then
        ok "$label: e2fsck finds nothing to repair"
    else
        bad "$label: e2fsck finds nothing to repair" "$(printf '%s' "$out" | head -6 | tr '\n' ' ')"
    fi
}

# 32 groups exactly, and 33 groups with the last holding 5000 of 32768 blocks.
run_geometry "even-groups"   "$(even_groups 4096)"
echo ""
run_geometry "partial-group" "$(partial_group 4096)"

# Small blocks. Every mounted test in this driver's life has run at 4096, so
# none of the arithmetic that scales with block size -- blocks per group, the
# bits in a bitmap, the offset within a block a partial write lands at -- has
# ever been exercised through a mount. 1024 is the smallest ext4 allows and the
# one where those numbers differ most.
echo ""
run_geometry "even-1k"    "$(even_groups 1024)"   4 1024
echo ""
run_geometry "partial-1k" "$(partial_group 1024)" 4 1024

# The generations without extents. EXT2_SUPPORTED_FINCOM and
# EXT3_SUPPORTED_FINCOM do not include EXT4_FINCOM_EXTENTS, so files here use
# indirect block mapping -- a separate implementation with its own branches in
# the shim, and until now no mounted coverage at all. Every bug found in this
# driver this week was in the extent path.
echo ""
run_geometry "ext3-4k" "$(partial_group 4096)" 3 4096
echo ""
run_geometry "ext2-1k" "$(partial_group 1024)" 2 1024

# --- a directory big enough to need an htree --------------------------------
# A directory outgrows a single block and ext4 builds a hash tree for it.
# ext4_dir_idx.c owns seven of the twenty-two checksum sites in the tree, and
# nothing mounted has ever built one: every directory in these suites holds a
# handful of entries. The field corpus put 407 files in one directory and
# worked, which is evidence but not a test.
#
# readdir and lookup are different paths -- listing walks the leaf blocks in
# order, resolving a name descends the index -- so this checks both, and checks
# them cold.
echo ""
echo "a directory with an htree"
HTIMG="$WORK/htree.img"
HTN=3000
make_volume "$HTIMG" "$(partial_group 4096)"
attach_and_mount "$HTIMG"
mkdir -p "$MNT/many"
i=0
while [ "$i" -lt "$HTN" ]; do
    i=$((i + 1))
    printf 'x' > "$MNT/many/entry-$(printf '%05d' $i).txt"
done
assert_mounted "after filling the directory"
remount "$HTIMG"

listed=$(ls "$MNT/many" | wc -l | tr -d ' ')
if [ "$listed" = "$HTN" ]; then
    ok "a directory of $HTN entries lists them all after a remount"
else
    bad "a directory of $HTN entries lists them all after a remount" \
        "listed $listed"
fi

# Every name resolved individually, which is the index rather than the listing.
missing=0; i=0
while [ "$i" -lt "$HTN" ]; do
    i=$((i + 1))
    [ -f "$MNT/many/entry-$(printf '%05d' $i).txt" ] || missing=$((missing + 1))
done
if [ "$missing" = 0 ]; then
    ok "every one of the $HTN names resolves by lookup, not just by listing"
else
    bad "every one of the $HTN names resolves by lookup" "$missing did not"
fi

# Removing half exercises the index the other way.
i=0
while [ "$i" -lt "$HTN" ]; do
    i=$((i + 2))
    rm -f "$MNT/many/entry-$(printf '%05d' $i).txt"
done
assert_mounted "after removing half the entries"
remount "$HTIMG"
left=$(ls "$MNT/many" | wc -l | tr -d ' ')
if [ "$left" = "$((HTN / 2))" ]; then
    ok "removing half leaves exactly the other half"
else
    bad "removing half leaves exactly the other half" "found $left"
fi
detach_volume

if out=$(e2fsck -fn "$HTIMG" 2>&1); then
    ok "e2fsck finds nothing to repair in the hashed directory"
else
    bad "e2fsck finds nothing to repair in the hashed directory" \
        "$(printf '%s' "$out" | head -4 | tr '\n' ' ')"
fi

# --- the real copy path, not a synthetic one --------------------------------
# `cp` goes through copyfile(3), which is what Finder uses and what the field
# report came from. It found the preallocated-tail bug when every synthetic
# size in this suite passed, because those sizes were block multiples and real
# files are not. Keeping it means the suite exercises whatever copyfile
# actually does today rather than our model of it.
echo ""
echo "the real copy path"
CPIMG="$WORK/copyfile.img"
CPSRC="$WORK/cpsrc"
mkdir -p "$CPSRC"
for n in 40424 131313 1052136 3000001; do
    "$DATA" write "$CPSRC/f$n.bin" "$n" "$n" >/dev/null 2>&1
done
# macOS attaches these to very nearly every file it touches, so a real copy
# always carries them and cp(1) brings them along. Without them this cell was
# only testing file data, and it missed a volume that reported "still has
# errors" for 408 files whose bytes were all intact: mkfs was not claiming
# ext_attr, which makes every i_file_acl illegal to e2fsck.
xattr -w com.apple.quarantine "0081;68deb4c6;Chrome;TESTGUID" "$CPSRC/f40424.bin"
xattr -w com.apple.metadata:kMDItemWhereFroms "https://example.invalid/x" \
      "$CPSRC/f131313.bin"
xattr -w user.plain "value" "$CPSRC/f1052136.bin" 2>/dev/null
make_volume "$CPIMG" $((32 * 32768 + 5000))
attach_and_mount "$CPIMG"
cp "$CPSRC"/*.bin "$MNT/" 2>/dev/null
assert_mounted "after cp"
remount "$CPIMG"
if out=$("$ROOT/scripts/verify_copy.sh" "$CPSRC" "$MNT" 2>&1); then
    ok "cp(1) preserves every byte of every file"
else
    bad "cp(1) preserves every byte of every file" \
        "$(grep -E '^(DIFFERS|MISSING|SIZE)' <<<"$out" | head -3 | tr '\n' ' ')"
fi
# Did the attributes actually make the crossing? A cell that only checks data
# would pass on a volume where every xattr was silently dropped.
if [ -n "$(xattr "$MNT/f40424.bin" 2>/dev/null)" ]; then
    ok "extended attributes survive the copy"
else
    bad "extended attributes survive the copy" "the copy carries none"
fi
# ... and under the names macOS gave them. ext4 files a macOS attribute under
# its user namespace, so on disk it is "user.com.apple.metadata:...", and the
# list path handed that on-disk name straight back: every tool that lists
# before it copies -- Finder, cp off the volume, a backup -- then recreated
# the attribute on APFS under the wrong name. Found on the 2026-09-05
# hardware loop; this cell was green for weeks because it only asked whether
# an attribute survived. Red against the extension before the fix:
# "user.com.apple.metadata:kMDItemWhereFroms".
names=$(xattr "$MNT/f131313.bin" 2>/dev/null | tr '\n' ' ')
case "$names" in
    *"user."*) bad "listed attribute names are the names macOS set, without the on-disk namespace" "$names" ;;
    *"com.apple.metadata:kMDItemWhereFroms"*) ok "listed attribute names are the names macOS set, without the on-disk namespace" ;;
    *) bad "listed attribute names are the names macOS set, without the on-disk namespace" "listed: '$names'" ;;
esac
# The full round trip that actually bit: set on the volume, list, and get by
# the LISTED name -- what a copying tool does.
xattr -w com.apple.roundtrip rt "$MNT/f40424.bin" 2>/dev/null
listed=$(xattr "$MNT/f40424.bin" 2>/dev/null | grep roundtrip | head -1)
if [ "$listed" = "com.apple.roundtrip" ] && [ "$(xattr -p "$listed" "$MNT/f40424.bin" 2>/dev/null)" = "rt" ]; then
    ok "an attribute set on the volume lists under its own name and reads back by it"
else
    bad "an attribute set on the volume lists under its own name and reads back by it" "listed as '$listed'"
fi
detach_volume

# e2fsck, which is where the missing ext_attr feature showed up. The cell
# above passed for a day while every file on the volume carried an xattr
# block e2fsck wanted to strip.
if out=$(e2fsck -fn "$CPIMG" 2>&1); then
    ok "e2fsck finds nothing to repair after a copy carrying xattrs"
else
    bad "e2fsck finds nothing to repair after a copy carrying xattrs" \
        "$(grep -E 'i_file_acl|i_blocks|Block bitmap' <<<"$out" | head -2 | tr '\n' ' ')"
fi

# --- a preallocated write does not shred the extent tree --------------------
# Each mark_written splits the extent it lands in, so a preallocated write used
# to end with roughly one extent per write chunk: 3 MB in four extents where a
# plain write of the same bytes is one, and 512 MB in 256 against ten. macOS
# preallocates before every Finder copy, so that was every copied file --
# e2fsck counts each as "non-contiguous" and suggests narrowing the tree, and
# the extra depth is what made the three-way split reachable at all (0055).
#
# The bound is deliberately loose. What matters is that adjacent written runs
# fold back together, not the exact count, which depends on where the
# allocator happened to put things.
echo ""
echo "extent tree after a preallocated write"
FRAGIMG="$WORK/frag.img"
make_volume "$FRAGIMG" $((32 * 32768 + 5000))
attach_and_mount "$FRAGIMG"
"$DATA" write "$MNT/plain.bin"  3000001 61            >/dev/null 2>&1
"$DATA" write "$MNT/pre.bin"    3000001 61 --prealloc >/dev/null 2>&1
assert_mounted "after writing the extent-tree pair"
detach_volume

count_extents() {  # count_extents <image> <path>
    "$DUMP" "$1" extents "$2" 2>/dev/null | head -1 |
        sed -nE 's/.*, ([0-9]+) extent\(s\).*/\1/p'
}
pl=$(count_extents "$FRAGIMG" /plain.bin)
pr=$(count_extents "$FRAGIMG" /pre.bin)
if [ -n "$pr" ] && [ "$pr" -le 2 ]; then
    ok "a preallocated 3 MB write lands in $pr extent(s), like a plain one ($pl)"
else
    bad "a preallocated write folds its converted runs together" \
        "preallocated=${pr:-?} extents against plain=${pl:-?}; adjacent written runs are not merging"
fi

# --- every ordinary operation, and its effect ------------------------------
# setAttributes returned success and did nothing for the whole life of this
# driver, because nothing here ever checked an operation's EFFECT -- only that
# it did not error. These are the cheapest possible guards against the next one
# of those: do the thing, then look.
echo ""
echo "ordinary operations"
OPSIMG="$WORK/ops.img"
make_volume "$OPSIMG" $((32 * 32768 + 5000))
attach_and_mount "$OPSIMG"

opck() {  # opck <name> <got> <want>
    if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "got '$2', wanted '$3'"; fi
}

echo "hello" > "$MNT/f.txt"
opck "a file reads back what was written"  "$(cat "$MNT/f.txt")" "hello"
mkdir -p "$MNT/d/sub"
opck "mkdir -p creates the whole path"     "$([ -d "$MNT/d/sub" ] && echo y)" "y"
mv "$MNT/f.txt" "$MNT/g.txt"
opck "rename moves the name"               "$([ -f "$MNT/g.txt" ] && [ ! -e "$MNT/f.txt" ] && echo y)" "y"
ln "$MNT/g.txt" "$MNT/h.txt" 2>/dev/null
opck "a hard link raises the link count"   "$(stat -f %l "$MNT/g.txt")" "2"
ln -s g.txt "$MNT/s.txt" 2>/dev/null
opck "a symlink keeps its target"          "$(readlink "$MNT/s.txt")" "g.txt"
printf 'more' >> "$MNT/g.txt"
opck "append lands at the end"             "$(cat "$MNT/g.txt")" "$(printf 'hello\nmore')"
rm "$MNT/h.txt"
opck "unlink removes the name"             "$([ ! -e "$MNT/h.txt" ] && echo y)" "y"
rmdir "$MNT/d/sub"
opck "rmdir removes the directory"         "$([ ! -e "$MNT/d/sub" ] && echo y)" "y"
xattr -w user.k v1 "$MNT/g.txt" 2>/dev/null
opck "an xattr reads back"                 "$(xattr -p user.k "$MNT/g.txt" 2>/dev/null)" "v1"
xattr -d user.k "$MNT/g.txt" 2>/dev/null
opck "an xattr can be removed"             "$(xattr "$MNT/g.txt" 2>/dev/null | grep -c user.k)" "0"
# A value longer than the device's sector. The extension read attributes into
# a buffer the size of a DEVICE block, 512 here, and returned the first 512
# bytes of anything longer as though that were the value. Every value this
# suite used was a handful of bytes; a real kMDItemWhereFroms is not.
big=$(python3 -c "import sys; sys.stdout.write('0123456789abcdef' * 125)")
xattr -w user.big "$big" "$MNT/g.txt" 2>/dev/null
opck "a 2000-byte xattr reads back whole"  "$(xattr -p user.big "$MNT/g.txt" 2>/dev/null | wc -c | tr -d ' ')" "2001"
opck "and reads back the same"             "$(xattr -p user.big "$MNT/g.txt" 2>/dev/null)" "$big"
mkdir "$MNT/rn"; mv "$MNT/rn" "$MNT/rn2"; mv "$MNT/rn2" "$MNT/rn"
opck "a folder renamed in place is still there" "$([ -d "$MNT/rn" ] && echo y)" "y"
# A file replaced by a rename while a descriptor is open on it: the atomic
# save. The descriptor must go on reading the file it opened. The replaced
# inode used to be freed on the spot.
echo "the original" > "$MNT/held.txt"; echo "the replacement" > "$MNT/held.new"
opck "an open file renamed over keeps its contents for the descriptor" "$(python3 -c "
import os
f = open('$MNT/held.txt'); os.rename('$MNT/held.new', '$MNT/held.txt')
open('$MNT/after.txt', 'w').write('a new file, which used to take the freed inode')
print(f.read().strip())")" "the original"
opck "and the name reads the replacement"   "$(cat "$MNT/held.txt")" "the replacement"
# A deleted file's space comes back without waiting for an unmount. Every
# removed file is now held until FSKit lets go of it; this is the cell that
# says FSKit does let go.
dd if=/dev/urandom of="$MNT/space.bin" bs=1048576 count=8 2>/dev/null; sync
before=$(df -k "$MNT" | awk 'NR==2{print $4}')
rm "$MNT/space.bin"; sync; sleep 3
after=$(df -k "$MNT" | awk 'NR==2{print $4}')
opck "deleting an 8 MB file frees its space within seconds" "$([ $((after - before)) -ge 8000 ] && echo y || echo "freed $((after - before)) KiB")" "y"
# Nanoseconds and the creation time survive a preserved copy.
python3 -c "import os; os.utime('$MNT/g.txt', ns=(1700000000123456789, 1700000000123456789))" 2>/dev/null
opck "a modification time keeps its nanoseconds" "$(python3 -c "import os; print(os.stat('$MNT/g.txt').st_mtime_ns)")" "1700000000123456789"
touch "$MNT/d/x"; echo z > "$MNT/d/y"
opck "a directory lists what it holds"     "$(ls "$MNT/d" | tr '\n' ' ' | xargs)" "x y"
python3 -c "
f = open('$MNT/sp.bin', 'wb'); f.seek(1048576); f.write(b'END'); f.close()" 2>/dev/null
opck "a sparse write sets the size"        "$(stat -f %z "$MNT/sp.bin")" "1048579"
opck "a hole reads back as zeros"          "$(python3 -c "print(open('$MNT/sp.bin','rb').read(16) == b'\x00' * 16)")" "True"
echo "over" > "$MNT/o1"; echo "written" > "$MNT/o2"; mv -f "$MNT/o2" "$MNT/o1"
opck "rename over an existing name wins"   "$(cat "$MNT/o1")" "written"

remount "$OPSIMG"
opck "contents survive a remount"          "$(cat "$MNT/g.txt")" "$(printf 'hello\nmore')"
opck "a symlink survives a remount"        "$(readlink "$MNT/s.txt")" "g.txt"
opck "a listing survives a remount"        "$(ls "$MNT/d" | tr '\n' ' ' | xargs)" "x y"
detach_volume

# --- setAttributes actually sets attributes ---------------------------------
# It did not. FSKit reports what the caller asked for through isValid(_:), and
# uses consumedAttributes for the FILESYSTEM to report back what it applied.
# Reading consumedAttributes as though it were the request meant it arrived
# empty, every branch was skipped, and setAttributes did nothing at all while
# returning success -- chmod, chown, utimes and truncate alike.
#
# Truncate is the one that costs data: a file kept its old length and its old
# tail, so anything rewriting a file shorter left the difference behind. It is
# checked cold, because the size that matters is the one on the medium.
echo ""
echo "setAttributes"
SAIMG="$WORK/setattr.img"
make_volume "$SAIMG" $((32 * 32768 + 5000))
attach_and_mount "$SAIMG"
"$DATA" write "$MNT/sa.bin" 8388608 71 >/dev/null 2>&1
python3 -c "import os; os.truncate('$MNT/sa.bin', 1048576)" 2>/dev/null
chmod 0641 "$MNT/sa.bin" 2>/dev/null
python3 -c "import os; os.utime('$MNT/sa.bin', (1000000000, 1000000000))" 2>/dev/null
assert_mounted "after setAttributes"
remount "$SAIMG"

sz=$(stat -f %z "$MNT/sa.bin" 2>/dev/null)
md=$(stat -f %Lp "$MNT/sa.bin" 2>/dev/null)
mt=$(stat -f %m "$MNT/sa.bin" 2>/dev/null)
[ "$sz" = 1048576 ] \
  && ok "truncate shrinks the file, and it stays shrunk across a remount" \
  || bad "truncate shrinks the file" "size is $sz, expected 1048576"
[ "$md" = 641 ] \
  && ok "chmod survives a remount" || bad "chmod survives a remount" "mode is $md"
[ "$mt" = 1000000000 ] \
  && ok "utimes survives a remount" || bad "utimes survives a remount" "mtime is $mt"

# The bytes past the new end must be gone, not merely hidden by i_size.
if "$DATA" verify "$MNT/sa.bin" 1048576 71 >/dev/null 2>&1; then
    ok "what remains after a truncate is the head of the original"
else
    bad "what remains after a truncate is the head of the original" \
        "the first megabyte no longer matches"
fi
detach_volume

# --- surprise removal while data is in flight -------------------------------
# The field event this driver exists to survive: the stick is pulled mid-write.
# `hdiutil detach -force` on a mounted image is the unattended stand-in -- the
# device disappears under a live volume, exactly as a yank does.
#
# The bar is not that the in-flight file survives; it cannot, and pretending
# otherwise would be the wrong test. It is that a file CLOSED AND FSYNCED
# before the pull is still byte-exact afterwards, and that the volume comes
# back. A filesystem that loses acknowledged data on removal is not usable on
# removable media, and nothing here checked it before.
echo ""
echo "surprise removal"
PULLIMG="$WORK/pull.img"
make_volume "$PULLIMG" $((32 * 32768 + 5000))
attach_and_mount "$PULLIMG"
$DATA write "$MNT/before.bin" 8388608 4242 >/dev/null 2>&1
assert_mounted "before the pull"

# The pull follows the write, not the clock. A fixed sleep before the detach
# went stale twice: 200 MB finished inside it at ~70 MB/s, and 1 GiB did once
# checksums moved to the CPU's instruction (~900 MB/s). So the writer gets most
# of the volume, and the detach comes as soon as 64 MiB of it has landed --
# early in a write that, at any speed this driver has had, has seconds left.
# The interruption is still asserted below rather than assumed: a pull that
# arrives after the write has finished proves nothing, and would pass quietly
# forever.
$DATA write "$MNT/during.bin" 3221225472 4243 >/dev/null 2>&1 &
inflight=$!
waited=0
while [ "$(stat -f %z "$MNT/during.bin" 2>/dev/null || echo 0)" -lt 67108864 ] &&
      [ "$waited" -lt 300 ] && kill -0 "$inflight" 2>/dev/null; do
    sleep 0.1
    waited=$((waited + 1))
done
# A forced detach can still be refused, and once was: the write ran to the end
# and the volume unmounted cleanly afterwards. So it is retried while the
# writer runs, and what hdiutil said goes into the verdict.
pulled_at=$(stat -f %z "$MNT/during.bin" 2>/dev/null || echo 0)
until detach_out=$(hdiutil detach "$DEV" -force 2>&1); do
    kill -0 "$inflight" 2>/dev/null || break
    sleep 0.2
done
wait "$inflight" 2>/dev/null; inflight_rc=$?
umount "$MNT" 2>/dev/null
hdiutil detach "$DEV" -force >/dev/null 2>&1   # only if the pull never landed
DEV=""

if [ "$inflight_rc" -ne 0 ]; then
    ok "the write was actually in flight when the device went away (rc=$inflight_rc)"
else
    bad "the write was actually in flight when the device went away" \
        "the writer finished before the detach, so this cell tested nothing" \
        "(file at $((pulled_at / 1048576)) MiB when the pull began; hdiutil: $(tail -1 <<<"$detach_out"))"
fi

# Remount: the journal replays here, which is the recovery a pull depends on.
if attach_and_mount "$PULLIMG" 2>/dev/null; then
    ok "the volume mounts again after a surprise removal"
    if out=$($DATA verify "$MNT/before.bin" 8388608 4242 2>&1); then
        ok "a file closed before the pull is still byte-exact"
    else
        bad "a file closed before the pull is still byte-exact" "$out"
    fi
    detach_volume
else
    bad "the volume mounts again after a surprise removal" "mount failed"
fi

# Structure afterwards. e2fsck -fn, never -fy: a checker that repairs what it
# finds always agrees with itself, and this project has already lost time to
# using a repairing e2fsck as an oracle.
if out=$(e2fsck -fn "$PULLIMG" 2>&1); then
    ok "the volume is structurally sound after a surprise removal"
else
    bad "the volume is structurally sound after a surprise removal" \
        "$(printf '%s' "$out" | head -4 | tr '\n' ' ')"
fi

# --- a pendrive's ordinary life: many mount cycles ---------------------------
# Write, remount, append, remount, verify. Repeated mount/unmount is what a
# removable volume actually does, and it is barely exercised anywhere: the
# offline suites mount once per command and the mounted suites mount once per
# run.
echo ""
echo "repeated mount cycles"
CYCIMG="$WORK/cycles.img"
make_volume "$CYCIMG" $((32 * 32768 + 5000))
attach_and_mount "$CYCIMG"
cyc_ok=1
for round in 1 2 3 4 5; do
    $DATA write "$MNT/c$round.bin" 4194304 $((5000 + round)) >/dev/null 2>&1 \
        || cyc_ok=0
    assert_mounted "in cycle $round"
    remount "$CYCIMG"
    # every file written in an earlier round must still be intact
    for prev in $(seq 1 "$round"); do
        $DATA verify "$MNT/c$prev.bin" 4194304 $((5000 + prev)) >/dev/null 2>&1 \
            || { bad "cycle $round: c$prev.bin survived $((round - prev + 1)) remount(s)" \
                     "contents changed"; cyc_ok=0; }
    done
done
detach_volume
[ "$cyc_ok" = 1 ] && ok "five write-and-remount cycles leave every file byte-exact"

if out=$(e2fsck -fn "$CYCIMG" 2>&1); then
    ok "e2fsck finds nothing to repair after five mount cycles"
else
    bad "e2fsck finds nothing to repair after five mount cycles" \
        "$(printf '%s' "$out" | head -4 | tr '\n' ' ')"
fi

# --- the allocator's out-of-range guard must never fire on real work --------
# Patch 0054 refuses a free whose range leaves the volume. That is a corrupt
# range by definition, so an ordinary workload must never produce one; if this
# ever trips, the guard is protecting us from ourselves and the cause is a bug
# upstream of it, not a reason to relax the check.
echo ""
echo "the out-of-range guard"
# From this run's first second (see STARTED_AT), not "the last N seconds plus
# slack": slack reached back into a run that had just finished, and that run's
# read-only volume (the last cell below) logs a warning that belongs to it.
logwin=$(/usr/bin/log show --start "$(date -r "$STARTED_AT" '+%Y-%m-%d %H:%M:%S')" \
         --predicate 'subsystem == "dev.h3ct0r.ext4"' --info 2>/dev/null)

if grep -q "refused a free of" <<<"$logwin"; then
    bad "no legitimate write produces an out-of-range free" \
        "the allocator refused a free during this run"
else
    ok "no legitimate write produces an out-of-range free"
fi

# closeVolume used to drop ext4b_unmount's result and say "volume closed"
# regardless. It reports now -- so an ordinary run must show the success line
# and no failures. The failure path itself has no natural trigger from out
# here: a force-detached device still unmounts cleanly, and the extension has
# no fault injection because fskitd launches it and environment variables do
# not reach it. It was proved by hand instead, by making ext4b_unmount return
# 5 in a throwaway build; this guards the half that can be automated.
if grep -qE "core: \[(warn|error)\]" <<<"$logwin"; then
    bad "the core logs no warnings during an ordinary mounted workload" \
        "$(grep -oE 'core: \[(warn|error)\][^[]*' <<<"$logwin" | sort -u | head -2 | tr '\n' ' ')"
else
    ok "the core logs no warnings during an ordinary mounted workload"
fi

if grep -q "unmount failed" <<<"$logwin"; then
    bad "no volume in this run failed to unmount" \
        "$(grep -o 'unmount failed.*' <<<"$logwin" | head -1)"
elif grep -q "volume closed" <<<"$logwin"; then
    ok "every volume in this run closed with its unmount result checked"
else
    bad "every volume in this run closed with its unmount result checked" \
        "no close was logged at all, so the result was not observed"
fi

echo ""
echo "a volume this driver can only read, plugged in"
# Quotas, project quotas and fs-verity are features this driver reads but
# will not write, so such a volume mounts read-only -- by `mount -F`. Plugged
# in, it did not mount at all: the probe answered FSKit "usable but limited",
# DiskArbitration does not automount that answer, and the person got "no
# mountable file systems" and the "not readable" dialog. This attaches the way
# a plugged-in disk arrives, with DiskArbitration doing the mounting.
# After the log checks above, on purpose: such a volume makes the core log
# "unsupported features read only", which is right here and would read as a
# warning from the ordinary workload those checks judge.
ROIMG="$WORK/quota.img"; rm -f "$ROIMG"
dd if=/dev/zero of="$ROIMG" bs=1048576 count=32 2>/dev/null
if mke2fs -q -F -t ext4 -O quota "$ROIMG" >/dev/null 2>&1; then
  out=$(hdiutil attach -imagekey diskimage-class=CRawDiskImage "$ROIMG" 2>&1)
  rodev=$(awk '/^\/dev\/disk/{print $1; exit}' <<<"$out")
  if [ -n "$rodev" ] && mount | grep -q "^$rodev on .*read-only"; then
    ok "it mounts by itself, read-only"
  else
    bad "it mounts by itself, read-only" "$(tail -1 <<<"$out")"
  fi
  [ -n "$rodev" ] && { hdiutil detach "$rodev" >/dev/null 2>&1 || hdiutil detach -force "$rodev" >/dev/null 2>&1; }
else
  echo "  (this mke2fs cannot make a quota volume; cell skipped)"
fi
rm -f "$ROIMG"

finish
