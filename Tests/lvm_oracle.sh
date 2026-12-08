# shellcheck shell=bash
# LVM fixtures, made by LVM itself.
#
# Sourced INSIDE the Linux oracle -- the container, or the CI runner in local
# form -- as root, with the work directory as the working directory. The two
# callers (Tests/make_lvm_fixtures.sh, which builds the fixtures committed
# under Tests/fixtures/lvm, and Tests/run_lvm_tests.sh, which builds the LUKS
# ones live) copy it into that directory and source it from a fragment.
#
# Everything on disk is written by real LVM tools: pvcreate, vgcreate,
# lvcreate, lvextend, and -- for the shapes this machine's kernel cannot
# activate -- vgcfgrestore. Docker Desktop's kernel carries dm-linear,
# dm-striped and dm-crypt and nothing else, so lvcreate refuses raid, mirror,
# thin, cache and snapshot outright ("Required device-mapper target(s) not
# detected"). For those the metadata is written as text and vgcfgrestore puts
# it on the volume; it validates what it is given, and `lvs` is then asked to
# read each one back, so a shape LVM does not recognise as the one intended
# fails here rather than becoming a fixture.
#
# What Linux reads is recorded beside each fixture, file by file, from a
# read-only mount of the logical volume: the sha256 of every regular file
# (<fixture>.<lv>.sha256), and LVM's own segment table for every visible
# linear volume (<fixture>.segments). Those are the oracle; our reader never
# grades itself.

set -euo pipefail

# A private configuration, so nothing here touches the host's /etc/lvm. The
# filter is the important line: only loop devices and our own LUKS mappings
# are ever looked at, so a CI runner's real disks are invisible, and a
# fixture's volume group can never be confused with one that is not ours.
export LVM_SYSTEM_DIR="$PWD/lvmconf"
mkdir -p "$LVM_SYSTEM_DIR"
cat > "$LVM_SYSTEM_DIR/lvm.conf" <<'CONF'
devices {
    use_devicesfile = 0
    obtain_device_list_from_udev = 0
    global_filter = [ "a|^/dev/loop[0-9]+$|", "a|^/dev/mapper/e4lvm-|", "r|.*|" ]
}
activation {
    udev_sync = 0
    udev_rules = 0
    monitoring = 0
}
backup {
    backup = 0
    archive = 0
}
CONF

# Everything attached is detached on the way out, whatever happened: a loop
# device left behind in Docker's VM outlives the container, and a later run
# that sees its volume group twice cannot tell which is which.
E4_LOOPS=()
E4_VGS=()
E4_CRYPT=()
e4_cleanup() {
  # `local -`: the +e ends with the function. A bare `set +e` here turned
  # errexit off for every fixture after the first, and a builder that failed
  # its own check carried on and printed BUILT.
  local -
  set +e
  umount /mnt/e4lvm 2>/dev/null
  local x
  for x in "${E4_VGS[@]+"${E4_VGS[@]}"}"; do vgchange -qq -an "$x" >/dev/null 2>&1; done
  for x in "${E4_CRYPT[@]+"${E4_CRYPT[@]}"}"; do cryptsetup close "$x" 2>/dev/null; done
  for x in "${E4_LOOPS[@]+"${E4_LOOPS[@]}"}"; do losetup -d "$x" 2>/dev/null; done
  E4_VGS=(); E4_CRYPT=(); E4_LOOPS=()
}
trap e4_cleanup EXIT

# newpv <image> <MiB> [pvcreate args...]: a zeroed image, attached, made a
# physical volume. Sets DEV (a global, not an echo: a helper called as
# $(newpv) would lose its cleanup record in the subshell).
newpv() {
  local img="$1" mib="$2"; shift 2
  dd if=/dev/zero of="$img" bs=1M count="$mib" status=none
  DEV=$(losetup -f --show "$img")
  E4_LOOPS+=("$DEV")
  pvcreate -qq -ff -y "$@" "$DEV" >/dev/null
}

# newluks <image> <MiB> <name> <luksFormat args...>: a LUKS container on an
# image, opened as /dev/mapper/e4lvm-<name>, made a physical volume. Sets DEV
# to the mapping. The passphrase is pass.txt in the work directory.
newluks() {
  local img="$1" mib="$2" name="$3"; shift 3
  dd if=/dev/zero of="$img" bs=1M count="$mib" status=none
  local loop
  loop=$(losetup -f --show "$img")
  E4_LOOPS+=("$loop")
  cryptsetup luksFormat -q --batch-mode --key-file pass.txt "$@" "$loop"
  cryptsetup open --key-file pass.txt "$loop" "e4lvm-$name"
  E4_CRYPT+=("e4lvm-$name")
  DEV="/dev/mapper/e4lvm-$name"
  pvcreate -qq -ff -y "$DEV" >/dev/null
}

newvg() {  # newvg <vg> <pv>...   1 MiB extents, so fixtures stay small
  local vg="$1"; shift
  vgcreate -qq -s 1M "$vg" "$@" >/dev/null
  E4_VGS+=("$vg")
}

# No wiping and no zeroing: both want udev, and the container has none
# ("Failed to wipe start of new LV"). The images start zeroed anyway.
newlv() { lvcreate -qq -y -Zn -Wn "$@" >/dev/null; }

lvpath() { lvs --noheadings -o lv_dm_path "$1/$2" | tr -d ' '; }

# Contents that say where they are. Every 1 KiB block carries its file's name
# and its own index, so a block read from the wrong place -- one extent over,
# one segment early -- can never compare equal, and the image still gzips to
# almost nothing, which is what lets these fixtures live in the repository.
blocky() {  # blocky <file> <bytes>
  awk -v n="$2" -v tag="$(basename "$1")" 'BEGIN {
    fill = sprintf("%1000s", ""); gsub(/ /, "x", fill)
    for (i = 0; i * 1024 < n; i++) {
      s = sprintf("%s blk %08d ", tag, i)
      printf "%s\n", substr(s fill, 1, 1023)
    }
  }' | head -c "$2" > "$1"
}

# populate <device> <fstype> <label> <bigbytes>: make a filesystem and put a
# known tree on it through the Linux kernel's own driver. Sizes include odd
# tails on purpose; a suite whose files are all whole blocks misses the last
# partial one.
populate() {  # [block size]: 1024 unless given; a 4096-byte-sector device needs 4096
  local dev="$1" fs="$2" label="$3" big="$4" bs="${5:-1024}"
  case "$fs" in
    ext2|ext3|ext4) "mkfs.$fs" -q -F -b "$bs" -L "$label" "$dev" ;;
  esac
  mkdir -p /mnt/e4lvm
  mount "$dev" /mnt/e4lvm
  mkdir -p /mnt/e4lvm/docs/deep/er
  printf 'hello from %s on Linux LVM\n' "$label" > /mnt/e4lvm/hello.txt
  blocky /mnt/e4lvm/big.bin "$big"
  blocky /mnt/e4lvm/docs/odd.bin 70001
  head -c 8191 /dev/urandom > /mnt/e4lvm/docs/deep/er/random.bin
  : > /mnt/e4lvm/docs/empty
  ln -s ../hello.txt /mnt/e4lvm/docs/link
  sync
  umount /mnt/e4lvm
}

# manifest <device> <out>: what Linux reads back, from a fresh read-only
# mount -- not what was written, which would be the same claim twice.
manifest() {
  mkdir -p /mnt/e4lvm
  mount -o ro "$1" /mnt/e4lvm
  ( cd /mnt/e4lvm && find . -type f | sed 's|^\./|/|' | LC_ALL=C sort |
      while IFS= read -r f; do
        printf '%s  %s\n' "$(sha256sum ".$f" | cut -d' ' -f1)" "$f"
      done ) > "$2"
  umount /mnt/e4lvm
}

# segments <vg> <out>: LVM's own segment table for the visible linear volumes,
# as "<lv> <first logical extent> <extents> <first physical extent>". The
# reader under test prints the same four columns; the two must agree.
segments() {
  lvs --noheadings --segments --separator ' ' \
      -o lv_name,seg_start_pe,seg_size_pe,segtype,seg_pe_ranges "$1" |
    awk '$4 == "linear" { n = split($5, a, ":"); split(a[n], b, "-"); print $1, $2, $3, b[1] }' |
    LC_ALL=C sort > "$2"
}

# An LVM UUID: 32 characters from [A-Za-z0-9], grouped 6-4-4-4-4-4-6.
lvmid() {
  head -c 600 /dev/urandom | tr -dc 'A-Za-z0-9' | head -c 32 |
    sed -E 's/^(.{6})(.{4})(.{4})(.{4})(.{4})(.{4})(.{6})$/\1-\2-\3-\4-\5-\6-\7/'
}

# linear_lv <name> <visible:1|0> <extents> <first PE>: one linear LV, as text.
linear_lv() {
  local status='"READ", "WRITE"'
  [ "$2" = 1 ] && status='"READ", "WRITE", "VISIBLE"'
  cat <<T
$1 {
id = "$(lvmid)"
status = [$status]
flags = []
segment_count = 1
segment1 {
start_extent = 0
extent_count = $3
type = "striped"
stripe_count = 1
stripes = [
"pv0", $4
]
}
}
T
}

# with_extra_lvs <vg> <text-file>: add logical volumes to a volume group by
# rewriting its metadata and restoring it. The way to have a shape whose
# kernel target this machine lacks: LVM still writes and validates the
# metadata, and it is only the metadata this driver reads.
with_extra_lvs() {
  local vg="$1" extra="$2"
  vgchange -qq -an "$vg" >/dev/null
  vgcfgbackup -q -f "$vg.base" "$vg" >/dev/null
  awk -v extra="$extra" '
    function dump(  l) { while ((getline l < extra) > 0) print l; close(extra) }
    /^\tlogical_volumes \{/ && !done { print; dump(); done = 1; next }
    /^}/ && !done { print "\tlogical_volumes {"; dump(); print "\t}"; done = 1 }
    { print }' "$vg.base" > "$vg.restore"
  vgcfgrestore -q --force -f "$vg.restore" "$vg" >/dev/null
  rm -f "$vg.base" "$vg.restore"
}

# segtypes <vg>: what LVM itself makes of the volume group, every LV
# including the hidden ones -- the check that a restored shape is the shape.
segtypes() { lvs -a --noheadings -o lv_name,segtype "$1" | tr -s ' ' | sed 's/^ //; s/ *$//'; }
