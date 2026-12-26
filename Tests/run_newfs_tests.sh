#!/usr/bin/env bash
# newfs_fskit and fsck_fskit against the live extension.
#
# This is the one path where macOS itself drives our formatter: fskitd loads
# the resource, hands startFormat a task, and the module builds the volume.
# The offline format suite proves what lands on disk; this proves the road to
# it -- which was broken for most of the project's history by our own
# loadResource refusing the unformatted media a format begins with.
#
# Needs the extension installed and enabled. The mounted suites' gate applies.
set -uo pipefail
export PATH="/opt/homebrew/opt/e2fsprogs/sbin:/opt/homebrew/opt/e2fsprogs/bin:$PATH"
export LC_ALL=C   # e2fsprogs translates its messages; see Tests/lib.sh

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/Tests/mount_retry.sh"
WORK="$ROOT/build/newfs"
DATA="$ROOT/build/bin/datafile"
IMG="$WORK/newfs.img"
MNT="/tmp/ext4-newfs-test"
DEV=""

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok    $*"; }
  # Must not return nonzero. `cmd && bad "x" || ok "x"` otherwise runs
  # BOTH arms when cmd succeeds, because the trailing test in bad is
  # false with no detail argument -- one assertion counted as a pass
  # and a failure at once. Seen for real: "FAIL ext2 has no journal"
  # immediately followed by "ok ext2 has no journal". lib.sh has
  # returned 0 for this reason since it was written.
bad() { FAIL=$((FAIL+1)); echo "  FAIL  $*"; shift; [ $# -gt 0 ] && echo "        $*"; return 0; }

cleanup() {
  umount "$MNT" 2>/dev/null
  [ -n "$DEV" ] && hdiutil detach "$DEV" -force >/dev/null 2>&1
}
trap cleanup EXIT

# Registered is not enabled, and this suite cannot tell the difference from
# its own failures: every cell just reports "Module ... is disabled!" and the
# stage reads as a code failure. Its sibling mounted suites exit 77 (skip) in
# this case; this one did not, so a machine awaiting the one approval only a
# person can give showed a permanent FAIL. check_extension.sh is the
# authoritative test -- it performs a real mount, which is the only thing that
# distinguishes installed, registered, and enabled.
if ! bash "$ROOT/scripts/check_extension.sh" >/dev/null 2>&1; then
  echo "the FSKit extension is not enabled; skipping"
  echo "  enable it: System Settings > General > Login Items & Extensions"
  echo "               > File System Extensions  ->  open_ext4 (ext2/3/4)"
  exit 77
fi

# Refuse-to-lie guard: are we measuring the build in this tree, or a stale
# install? Warns by default; EXT4_REQUIRE_FRESH=1 makes staleness fatal.
bash "$ROOT/scripts/check_install_freshness.sh" || exit 1

rm -rf "$WORK"; mkdir -p "$WORK" "$MNT"

echo "########## NEWFS THROUGH FSKIT ##########"
echo ""

# The device starts with a FAT signature planted on it, so the run also
# proves the foreign-signature wipe on the real path, not just offline.
dd if=/dev/zero of="$IMG" bs=1M count=64 2>/dev/null
printf '\xeb\x3c\x90MSDOS5.0' | dd of="$IMG" conv=notrunc 2>/dev/null
printf '\x55\xaa' | dd of="$IMG" bs=1 seek=510 conv=notrunc 2>/dev/null

DEV=$(hdiutil attach -imagekey diskimage-class=CRawDiskImage -nomount "$IMG" \
      | awk 'NR==1{print $1}')
[ -n "$DEV" ] || { echo "attach failed"; exit 1; }
RDEV="/dev/r${DEV#/dev/}"

# --- ext4 ------------------------------------------------------------------
out=$(newfs_fskit -t ext4 -L NEWFS4 "$DEV" 2>&1); rc=$?
[ $rc -eq 0 ] && ok "newfs_fskit -t ext4 exits 0" \
              || bad "newfs_fskit -t ext4 exits 0" "$out"
grep -q "startFormat entered" <<<"$out" \
  && ok "startFormat was reached (the task logged it)" \
  || bad "startFormat was reached (the task logged it)"

e2fsck -fn "$RDEV" >/dev/null 2>&1 \
  && ok "e2fsck accepts the ext4 volume" || bad "e2fsck accepts the ext4 volume"
feats=$(dumpe2fs -h "$RDEV" 2>/dev/null)
grep -q "volume name:   NEWFS4" <<<"$feats" \
  && ok "the label made it through" || bad "the label made it through"
grep -q "metadata_csum" <<<"$feats" \
  && ok "metadata_csum is on, as our format promises" \
  || bad "metadata_csum is on, as our format promises"
[ "$(dd if="$RDEV" bs=512 count=1 2>/dev/null | tr -d '\0' | wc -c | tr -d ' ')" = "0" ] \
  && ok "the planted FAT boot sector is gone" \
  || bad "the planted FAT boot sector is gone"

# --- the volume actually works ---------------------------------------------
if mount -F -t ext4 "${DEV#/dev/}" "$MNT" 2>/dev/null; then
  ok "the freshly formatted volume mounts"
  echo "newfs made me" > "$MNT/proof.txt" 2>/dev/null
  [ "$(cat "$MNT/proof.txt" 2>/dev/null)" = "newfs made me" ] \
    && ok "and takes a write" || bad "and takes a write"

  # A real file, read back COLD. The line above is a warm read of fourteen
  # bytes: the page cache answers it, so it cannot tell whether anything
  # reached the medium, and fourteen bytes exercise none of the write path
  # that matters. This writes a seeded megabyte with a partial trailing block
  # -- the shape that hid a corruption bug for a day, because every other size
  # in the suites was a multiple of 4096 -- and verifies it after a remount.
  "$DATA" write "$MNT/cold.bin" 1052136 4242 >/dev/null 2>&1 \
    && ok "a megabyte with a partial tail is written" \
    || bad "a megabyte with a partial tail is written"
  umount "$MNT" && ok "and unmounts" || bad "and unmounts"

  # Retried, for the reason the fsck_fskit block below already documents:
  # unmounting prods DiskArbitration into re-examining the device, and a mount
  # issued into that re-probe loses with a transient failure. Not a driver
  # fault, and a single attempt makes this cell flaky rather than meaningful.
  remounted=0
  for _ in 1 2 3 4 5; do
    mount -F -t ext4 "${DEV#/dev/}" "$MNT" 2>/dev/null && { remounted=1; break; }
    sleep 2
  done
  if [ "$remounted" = 1 ]; then
    if "$DATA" verify "$MNT/cold.bin" 1052136 4242 >/dev/null 2>&1; then
      ok "and it reads back byte-exact after a remount"
    else
      bad "and it reads back byte-exact after a remount" \
          "$("$DATA" verify "$MNT/cold.bin" 1052136 4242 2>&1 | head -2 | tr '\n' ' ')"
    fi
    # Checked, and retried, because everything below reads the raw device.
    # Discarding this cost a soak round: the unmount lost a transient race,
    # the volume stayed mounted, and then e2fsck read a live filesystem and
    # the three FSKit tools returned EBUSY -- seven red cells, none of which
    # named the unmount. Report it here, where it happened.
    if ! uerr=$(umount_ext4_retry "$MNT"); then
      bad "the volume unmounts after the cold read" "$uerr"
      note "  everything below reads the raw device and would only report"
      note "  that it is busy, so it is skipped rather than run"
      SKIP_RAW=1
    else
      ok "the volume unmounts after the cold read"
    fi
  else
    bad "the volume mounts again for the cold read"
  fi
  if [ "${SKIP_RAW:-0}" = 1 ]; then
    note "  (skipping the raw-device checks: the volume is still mounted)"
  else
  e2fsck -fn "$RDEV" >/dev/null 2>&1 \
    && ok "e2fsck clean after the mounted session" \
    || bad "e2fsck clean after the mounted session"
  fi
else
  bad "the freshly formatted volume mounts"
fi

# Everything from here reads or reformats the raw device. If the volume is
# still mounted, every one of them returns EBUSY -- which is how one lost
# unmount became seven red cells that named neither the unmount nor each
# other. One honest failure beats six confusing ones.
if [ "${SKIP_RAW:-0}" = 1 ]; then
  echo ""
  echo "  the volume is still mounted, so the raw-device checks below would"
  echo "  only report that it is busy. Skipping them."
  echo ""
  echo "passed: $PASS failed: $FAIL"
  exit 1
fi

# --- fsck_fskit ------------------------------------------------------------
# e2fsck above opened the raw device, which prods DiskArbitration into
# re-examining it; that re-probe races fsck_fskit's own load and the load
# loses with a transient ENOTSUP. It is not an fsck_fskit failure -- the check
# succeeds every time it is not racing DA -- so let the race settle and retry.
out=""
for _ in 1 2 3; do
  out=$(fsck_fskit -t ext4 "$DEV" 2>&1)
  grep -q "startCheck entered" <<<"$out" && break
  sleep 2
done
grep -q "startCheck entered" <<<"$out" \
  && ok "fsck_fskit -t ext4 reached startCheck" \
  || bad "fsck_fskit -t ext4 reached startCheck" "$out"

# --- the other generations, over the previous filesystem -------------------
out=$(newfs_fskit -t ext4 -g 3 -L NEWFS3 "$DEV" 2>&1) \
  && ok "reformat as ext3 over the ext4 volume" \
  || bad "reformat as ext3 over the ext4 volume" "$out"
out=$(newfs_fskit -t ext4 -g 2 -b 1024 -L NEWFS2 "$DEV" 2>&1) \
  && ok "reformat as ext2 with 1 KiB blocks" \
  || bad "reformat as ext2 with 1 KiB blocks" "$out"
feats=$(dumpe2fs -h "$RDEV" 2>/dev/null)
grep -q "volume name:   NEWFS2" <<<"$feats" && grep -q "Block size:               1024" <<<"$feats" \
  && ok "the last format's label and block size are on disk" \
  || bad "the last format's label and block size are on disk"
if grep -q "has_journal" <<<"$feats"; then
  bad "ext2 has no journal"
else
  ok "ext2 has no journal"
fi
e2fsck -fn "$RDEV" >/dev/null 2>&1 \
  && ok "e2fsck accepts the ext2 volume" || bad "e2fsck accepts the ext2 volume"

echo ""
echo "passed: $PASS failed: $FAIL"
[ "$FAIL" -eq 0 ]
