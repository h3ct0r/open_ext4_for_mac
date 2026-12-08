#!/usr/bin/env bash
# Build the LVM fixtures committed under Tests/fixtures/lvm, with real LVM.
#
#     bash Tests/make_lvm_fixtures.sh        (needs Docker, or Linux + lvm2)
#
# Run it when a fixture has to change, then commit what it wrote. The suite
# that reads them, Tests/run_lvm_tests.sh, needs no Docker: these files are
# what lets the macOS CI job -- which has none -- check the LVM reader against
# Linux on every push. Each fixture is a physical volume image, gzipped, and
# beside it what Linux read from it:
#
#   <name>.img.gz        the physical volume (only the first, for multipv)
#   <name>.<lv>.sha256   every regular file in that LV, from a read-only mount
#   <name>.segments      LVM's own segment table for the visible linear LVs
#   <name>.lvs           every LV and its segment type, as `lvs -a` says
#
# The LUKS fixtures are not here: a ciphertext does not compress, and two of
# them would cost more repository than everything else together. The suite
# builds those live when Docker is available.
#
# Exit 77 (SKIP) without a Linux oracle.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/Tests/lib.sh"

WORK="$ROOT/build/lvm-fixtures"
OUT="$ROOT/Tests/fixtures/lvm"
ORACLE_IMAGE="$DOCKER_LVM_IMAGE"

if ! have_linux; then
  echo "$(no_linux_reason); only LVM can make an LVM fixture"
  exit 77
fi
oracle_needs lvm pvcreate vgcfgrestore cryptsetup mkfs.ext4 mkswap losetup || exit 77

ensure_lvm_oracle_image

rm -rf "$WORK"; mkdir -p "$WORK/out"
cp "$ROOT/Tests/lvm_oracle.sh" "$WORK/"

cat > "$WORK/fixtures.sh" <<'BUILDERS'
# shellcheck shell=bash
# One function per fixture. Each leaves <name>.img and its records in out/,
# and detaches everything it attached.

finish_fixture() {  # finish_fixture <name> <vg>
  segments "$2" "out/$1.segments"
  segtypes "$2" > "out/$1.lvs"
  e4_cleanup
  mv "$1.img" "out/$1.img"
}

# The plain case: one linear LV, nothing else in the group.
fx_single() {
  newpv single.img 16; newvg single-vg "$DEV"
  newlv -n root -L 8M single-vg
  populate "$(lvpath single-vg root)" ext4 SINGLE 1500000
  manifest "$(lvpath single-vg root)" out/single.root.sha256
  finish_fixture single single-vg
}

# One LV in three segments, and not in physical order: logical extents 0-1
# sit at physical 1-2, extent 2 at physical 0 -- BEFORE the first -- and 3-7
# at physical 10-14. A mapper that assumed segments ascend, or that the LV is
# contiguous, reads the wrong megabyte. The big file is ~3 MB on a 1 KiB-block
# filesystem whose data starts past its 1 MiB journal, so it crosses all three.
fx_segments() {
  newpv segments.img 24; local pv="$DEV"; newvg segments-vg "$pv"
  newlv -n gap0 -l 1 segments-vg "$pv:0-0"
  newlv -n root -l 2 segments-vg "$pv:1-2"
  newlv -n gap1 -l 1 segments-vg "$pv:3-3"
  lvremove -qq -y segments-vg/gap0 >/dev/null
  lvextend -qq -l +1 segments-vg/root "$pv:0-0" >/dev/null
  lvextend -qq -l +5 segments-vg/root "$pv:10-14" >/dev/null
  lvremove -qq -y segments-vg/gap1 >/dev/null
  populate "$(lvpath segments-vg root)" ext4 SEGMENTS 3000000
  manifest "$(lvpath segments-vg root)" out/segments.root.sha256
  finish_fixture segments segments-vg
}

# What Ubuntu's encrypted install lays down -- a group named with a dash, a
# root and a swap_1 -- plus a home that is BIGGER than root, so "the largest"
# and "the one named root" disagree and the rule has to be the one written
# down.
fx_named() {
  newpv named.img 40; newvg xubuntu-vg "$DEV"
  newlv -n root -L 10M xubuntu-vg
  newlv -n swap_1 -L 4M xubuntu-vg
  newlv -n home -L 12M xubuntu-vg
  populate "$(lvpath xubuntu-vg root)" ext4 ROOTFS 1000000
  populate "$(lvpath xubuntu-vg home)" ext4 HOMEFS 500000
  mkswap "$(lvpath xubuntu-vg swap_1)" >/dev/null
  manifest "$(lvpath xubuntu-vg root)" out/named.root.sha256
  manifest "$(lvpath xubuntu-vg home)" out/named.home.sha256
  finish_fixture named xubuntu-vg
}

# No root: two ext filesystems of different generations and sizes, and an LV
# with nothing on it. The largest ext one is chosen.
fx_largest() {
  newpv largest.img 24; newvg largest-vg "$DEV"
  newlv -n small -L 4M largest-vg
  newlv -n big -L 8M largest-vg
  newlv -n blank -L 2M largest-vg
  populate "$(lvpath largest-vg small)" ext2 SMALLFS 300000
  populate "$(lvpath largest-vg big)" ext3 BIGFS 1000000
  manifest "$(lvpath largest-vg small)" out/largest.small.sha256
  manifest "$(lvpath largest-vg big)" out/largest.big.sha256
  finish_fixture largest largest-vg
}

# The current metadata split across the end of the metadata area's ring. A
# small area and enough commits make LVM itself wrap it.
mda_wrapped() {  # the first metadata area is at 4096 on a fresh PV
  local size off len
  size=$(od -An -tu8 -j $((4096 + 32)) -N8 "$1" | tr -d ' ')
  off=$(od -An -tu8 -j $((4096 + 40)) -N8 "$1" | tr -d ' ')
  len=$(od -An -tu8 -j $((4096 + 48)) -N8 "$1" | tr -d ' ')
  [ $((off + len)) -gt "$size" ]
}
fx_wrapped() {
  newpv wrapped.img 16 --metadatasize 16k; newvg wrapped-vg "$DEV"
  newlv -n root -L 8M wrapped-vg
  populate "$(lvpath wrapped-vg root)" ext4 WRAPPED 400000
  manifest "$(lvpath wrapped-vg root)" out/wrapped.root.sha256
  local i
  for i in $(seq 1 400); do
    lvchange -qq --addtag "commit$i" wrapped-vg/root >/dev/null
    sync
    mda_wrapped wrapped.img && break
  done
  mda_wrapped wrapped.img || { echo "wrapped: metadata never wrapped"; return 1; }
  echo "wrapped after $i commits"
  finish_fixture wrapped wrapped-vg
}

# ---- the refusals. Each has a filesystem worth mounting where one can exist,
# so a refusal that leaked would be a mount, not a quiet no-op.

# A group across two physical volumes, with root entirely on the first. Only
# the first is committed: it is what a reader is handed.
fx_multipv() {
  newpv multipv.img 16; local pv1="$DEV"
  newpv multipv-2.img 16; local pv2="$DEV"
  newvg multipv-vg "$pv1" "$pv2"
  newlv -n root -L 8M multipv-vg "$pv1"
  populate "$(lvpath multipv-vg root)" ext4 MULTIPV 300000
  finish_fixture multipv multipv-vg
  rm -f multipv-2.img
}

# Two stripes on one PV: LVM allows it with --alloc anywhere, and the
# kernel's dm-striped is there to mkfs through.
fx_striped() {
  newpv striped.img 24; newvg striped-vg "$DEV"
  newlv -i2 -I64k --alloc anywhere -n data -L 8M striped-vg
  populate "$(lvpath striped-vg data)" ext4 STRIPED 300000
  finish_fixture striped striped-vg
}

# The rest are metadata only: this kernel has no target to activate them with.
restored() {  # restored <name> <text-function> <want: "lv segtype"...>
  local name="$1" fn="$2"; shift 2
  newpv "$name.img" 24; newvg "$name-vg" "$DEV"
  "$fn" > "$name.extra"
  with_extra_lvs "$name-vg" "$name.extra"
  rm -f "$name.extra"
  local want
  for want in "$@"; do
    segtypes "$name-vg" | grep -qxF "$want" \
      || { echo "$name: LVM does not read back '$want':"; segtypes "$name-vg"; return 1; }
  done
}

raid1_lvs() {
  cat <<T
data {
id = "$(lvmid)"
status = ["READ", "WRITE", "VISIBLE"]
flags = []
segment_count = 1
segment1 {
start_extent = 0
extent_count = 4
type = "raid1"
device_count = 2
region_size = 1024
raids = [
"data_rmeta_0", "data_rimage_0",
"data_rmeta_1", "data_rimage_1"
]
}
}
T
  linear_lv data_rmeta_0 0 1 0; linear_lv data_rimage_0 0 4 1
  linear_lv data_rmeta_1 0 1 5; linear_lv data_rimage_1 0 4 6
}
fx_raid1() { restored raid1 raid1_lvs "data raid1"; finish_fixture raid1 raid1-vg; }

mirror_lvs() {
  cat <<T
data {
id = "$(lvmid)"
status = ["READ", "WRITE", "VISIBLE"]
flags = []
segment_count = 1
segment1 {
start_extent = 0
extent_count = 4
type = "mirror"
mirror_count = 2
region_size = 1024
mirrors = [
"data_mimage_0", 0,
"data_mimage_1", 0
]
}
}
T
  linear_lv data_mimage_0 0 4 0; linear_lv data_mimage_1 0 4 4
}
fx_mirror() { restored mirror mirror_lvs "data mirror"; finish_fixture mirror mirror-vg; }

thin_lvs() {  # pool and one thin volume, from extent $1 (default 0)
  local at="${1:-0}"
  cat <<T
pool {
id = "$(lvmid)"
status = ["READ", "WRITE", "VISIBLE"]
flags = []
segment_count = 1
segment1 {
start_extent = 0
extent_count = 8
type = "thin-pool"
metadata = "pool_tmeta"
pool = "pool_tdata"
transaction_id = 1
chunk_size = 128
discards = "passdown"
zero_new_blocks = 1
}
}
data {
id = "$(lvmid)"
status = ["READ", "WRITE", "VISIBLE"]
flags = []
segment_count = 1
segment1 {
start_extent = 0
extent_count = 16
type = "thin"
thin_pool = "pool"
transaction_id = 0
device_id = 1
}
}
T
  linear_lv lvol0_pmspare 0 1 "$at"
  linear_lv pool_tmeta 0 1 $((at + 1))
  linear_lv pool_tdata 0 8 $((at + 2))
}
fx_thin() { restored thin thin_lvs "data thin" "pool thin-pool"; finish_fixture thin thin-vg; }

cache_lvs() {
  cat <<T
data {
id = "$(lvmid)"
status = ["READ", "WRITE", "VISIBLE"]
flags = []
segment_count = 1
segment1 {
start_extent = 0
extent_count = 8
type = "cache"
cache_pool = "cpool"
origin = "data_corig"
}
}
cpool {
id = "$(lvmid)"
status = ["READ", "WRITE"]
flags = []
segment_count = 1
segment1 {
start_extent = 0
extent_count = 4
type = "cache-pool"
data = "cpool_cdata"
metadata = "cpool_cmeta"
chunk_size = 128
cache_mode = "writethrough"
policy = "smq"
metadata_format = 2
}
}
T
  linear_lv lvol0_pmspare 0 1 0; linear_lv cpool_cmeta 0 1 1
  linear_lv cpool_cdata 0 4 2; linear_lv data_corig 0 8 6
}
fx_cache() { restored cache cache_lvs "data cache" "[cpool] cache-pool"; finish_fixture cache cache-vg; }

# A real ext4 origin with a snapshot of it. The origin's bytes are current --
# old-style snapshots copy the OLD chunks out -- and it is refused anyway: a
# snapshot is outside what this reader claims to understand.
snapshot_lvs() {
  linear_lv snap 1 4 20
  cat <<T
snapshot0 {
id = "$(lvmid)"
status = ["READ", "WRITE", "VISIBLE"]
flags = []
segment_count = 1
segment1 {
start_extent = 0
extent_count = 8
type = "snapshot"
chunk_size = 8
origin = "data"
cow_store = "snap"
}
}
T
}
fx_snapshot() {
  newpv snapshot.img 32; newvg snapshot-vg "$DEV"
  newlv -n data -L 8M snapshot-vg
  populate "$(lvpath snapshot-vg data)" ext4 SNAPORIGIN 300000
  snapshot_lvs > snapshot.extra
  with_extra_lvs snapshot-vg snapshot.extra; rm -f snapshot.extra
  segtypes snapshot-vg | grep -qxF "snap linear" || { segtypes snapshot-vg; return 1; }
  [ "$(lvs --noheadings -o origin snapshot-vg/snap | tr -d ' ')" = data ] \
    || { echo "snapshot: LVM does not see snap as a snapshot of data"; return 1; }
  finish_fixture snapshot snapshot-vg
}

# A usable root beside a thin pool: the refused LVs are passed over, named,
# and do not stop the one that can be read.
fx_mixed() {
  newpv mixed.img 40; newvg mixed-vg "$DEV"
  newlv -n root -L 8M mixed-vg
  populate "$(lvpath mixed-vg root)" ext4 MIXEDROOT 500000
  manifest "$(lvpath mixed-vg root)" out/mixed.root.sha256
  thin_lvs 20 > mixed.extra
  with_extra_lvs mixed-vg mixed.extra; rm -f mixed.extra
  segtypes mixed-vg | grep -qxF "data thin" || { segtypes mixed-vg; return 1; }
  finish_fixture mixed mixed-vg
}

build_all() {
  local f
  for f in single segments named largest wrapped multipv striped raid1 mirror thin cache snapshot mixed; do
    echo "== $f"
    "fx_$f"
  done
  echo BUILT
}
BUILDERS

echo "building LVM fixtures with real LVM tools"
in_linux "$WORK" '. ./lvm_oracle.sh; . ./fixtures.sh; build_all' 2>&1 | sed 's/^/  /'
[ -f "$WORK/out/mixed.img" ] || { echo "fixtures were not built"; exit 1; }

mkdir -p "$OUT"
rm -f "$OUT"/*.img.gz "$OUT"/*.sha256 "$OUT"/*.segments "$OUT"/*.lvs
for img in "$WORK"/out/*.img; do
  gzip -9n -c "$img" > "$OUT/$(basename "$img").gz"
done
cp "$WORK"/out/*.sha256 "$WORK"/out/*.segments "$WORK"/out/*.lvs "$OUT/"
echo ""
echo "wrote $(ls "$OUT"/*.img.gz | wc -l | tr -d ' ') fixtures to Tests/fixtures/lvm ($(du -sh "$OUT" | cut -f1))"
