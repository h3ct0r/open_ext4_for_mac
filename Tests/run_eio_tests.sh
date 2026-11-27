#!/usr/bin/env bash
# Errors surface, not vanish.
#
# The journal-replay incident had a second lesson hiding behind the first: the
# replay path *lost write errors* -- a void callback discarded the flush
# result, and recovery then cleared a journal whose contents never reached the
# medium. The audit that followed found the same shape in a dozen places:
# checkpoint writes whose failure advances the log tail anyway, a cache
# release that swallows the flush of nearly every metadata block, a format
# that reports success over a filesystem that never landed, an unmount that
# reports clean through four layers of discarded results.
#
# None of that is testable with a device that never fails. EXT4DUMP_FAIL_AFTER
# models a power cut -- writes vanish *silently*, because a cut hands the
# driver no errno. This suite uses the opposite model: EXT4DUMP_EIO_READ_AT /
# EXT4DUMP_EIO_WRITE_AT make the N-th device command answer EIO, the way a
# failing stick does. Every cell asserts two things: the injected fault
# actually fired (the EIO-INJECT line -- a red test whose fault was never
# reached proves nothing), and the failure came OUT: nonzero exit, an intact
# journal, an e2fsck-clean medium.
#
# Ordinals are deterministic: ext4dump is single-threaded, so for a fixed
# fixture and command the N-th read is always the same block. Cells that need
# a specific block first map ordinal to offset with EXT4DUMP_TRACE
# (`TRC R seq=` is 0-based; the knob is 1-based, so knob = seq + 1).
#
# Runs everywhere: plain images, no Docker. Writes build/eio-report.txt.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/Tests/lib.sh"

DUMP="$ROOT/build/bin/ext4dump"
WORK="$ROOT/build/eio"
REPORT="$ROOT/build/eio-report.txt"

[ -x "$DUMP" ] || { echo "build first: make tools"; exit 1; }

rm -rf "$WORK"; mkdir -p "$WORK"
: > "$REPORT"
trap 'rm -rf "$WORK"' EXIT

note() { echo "$*" | tee -a "$REPORT"; }
# Route the tallies through the report as well.
ok()  { PASS=$((PASS+1)); note "  ok    $*"; }
bad() { FAIL=$((FAIL+1)); note "  FAIL  $*"; shift; [ $# -gt 0 ] && note "        $*"; return 0; }

# fresh <name> [gen]: a small formatted image to hurt.
fresh() {
  local img="$WORK/$1.img" gen="${2:-4}"
  rm -f "$img"
  truncate -s 64m "$img"
  "$DUMP" "$img" format "$gen" 4096 >/dev/null 2>&1 || { echo "format failed" >&2; return 1; }
  echo "$img"
}

note "########## errors surface, not vanish ##########"
note ""
note "the injector itself"
note ""

# ------------------------------------------------------------ self-tests --
# Prove the knob works before trusting any cell that uses it. Each asserts
# both halves: the fault fired, and the command noticed.

img=$(fresh self)

EXT4DUMP_EIO_READ_AT=1 "$DUMP" "$img" ls / >/dev/null 2>"$WORK/r1.err"
rc=$?
if [ $rc -ne 0 ] && grep -q '^EIO-INJECT read #1 ' "$WORK/r1.err"; then
  ok "a failed read fails the command (rc=$rc)"
else
  bad "read injection self-test" "rc=$rc; $(grep EIO-INJECT "$WORK/r1.err" || echo 'fault never fired')"
fi

EXT4DUMP_EIO_WRITE_AT=1 "$DUMP" "$img" label EIOTEST >/dev/null 2>"$WORK/w1.err"
rc=$?
if [ $rc -ne 0 ] && grep -q '^EIO-INJECT write #1 ' "$WORK/w1.err"; then
  ok "a failed write fails the command (rc=$rc)"
else
  bad "write injection self-test" "rc=$rc; $(grep EIO-INJECT "$WORK/w1.err" || echo 'fault never fired')"
fi

EXT4DUMP_EIO_READ_AT=1 EXT4DUMP_EIO_STICKY=1 "$DUMP" "$img" ls / >/dev/null 2>"$WORK/rs.err"
rc=$?
fired=$(grep -c '^EIO-INJECT read' "$WORK/rs.err")
if [ $rc -ne 0 ] && [ "${fired:-0}" -ge 1 ]; then
  ok "sticky mode keeps failing ($fired reads refused)"
else
  bad "sticky injection self-test" "rc=$rc fired=$fired"
fi

# A fault aimed past the end of the run must leave everything green -- the
# negative control for every cell below.
EXT4DUMP_EIO_READ_AT=999999 "$DUMP" "$img" ls / >/dev/null 2>"$WORK/none.err"
rc=$?
if [ $rc -eq 0 ] && ! grep -q 'EIO-INJECT' "$WORK/none.err"; then
  ok "an unreached fault changes nothing"
else
  bad "unreached-fault control" "rc=$rc"
fi

# ------------------------------------------- orphan cleanup, unreadable bitmap --
# The mid-release crash state: an inode freed by the release, still on the
# orphan list because the head publish never landed. ext2 (gen 2), because
# without a journal the free and the head publish are separate writes and this
# state is exactly what a cut between them leaves. Cleanup's job here is to
# drop the entry WITHOUT touching the inode -- freeing it again corrupts the
# group counters.
#
# The cell aims EIO at cleanup's inode-bitmap read: the walk cannot tell
# whether the inode is in use, and the only safe answer is to stop and leave
# the list for the next mount. The old fallback guessed "in use" and routed an
# unreadable bitmap into truncate-and-free: e2fsck then showed the double-free
# ("Free inodes count wrong") while the mount reported success.
note ""
note "orphan cleanup on a medium that cannot answer"
note ""

img=$(fresh orphan 2)
"$DUMP" "$img" create /f >/dev/null 2>&1
ino=$("$DUMP" "$img" rm-open /f 2>/dev/null | sed -n 's/.*inode \([0-9]*\).*/\1/p')
if [ -z "$ino" ]; then
  bad "orphan fixture: rm-open reported no inode"
else
  # Complete the free by hand, the way the interrupted release would have:
  # bitmap bit cleared, deletion time set, both free counters bumped.
  gfree=$(dumpe2fs "$img" 2>/dev/null | sed -n 's/.* \([0-9]*\) free inodes.*/\1/p' | head -1)
  debugfs -w -R "freei <$ino>" "$img" >/dev/null 2>&1
  debugfs -w -R "sif <$ino> dtime 1000000000" "$img" >/dev/null 2>&1
  debugfs -w -R "set_bg 0 free_inodes_count $((gfree+1))" "$img" >/dev/null 2>&1
  debugfs -w -R "ssv free_inodes_count $((gfree+1))" "$img" >/dev/null 2>&1

  # Control: with a readable bitmap, cleanup drops the entry and e2fsck is
  # fully clean afterwards. This proves the fixture, not the fix.
  cp "$img" "$WORK/orphan-ctl.img"
  "$DUMP" "$WORK/orphan-ctl.img" label CTL >/dev/null 2>&1
  if e2fsck -fn "$WORK/orphan-ctl.img" >/dev/null 2>&1; then
    ok "fixture: a readable bitmap settles the entry cleanly"
  else
    bad "orphan fixture is not self-consistent" \
        "$(e2fsck -fn "$WORK/orphan-ctl.img" 2>&1 | grep -Ev '^e2fsck|^Pass' | head -2 | tr '\n' ' ')"
  fi

  # Aim: the bitmap block's offset comes from dumpe2fs, its read ordinal from
  # a traced control mount (TRC R seq is 0-based; the knob is 1-based).
  bblk=$(dumpe2fs "$img" 2>/dev/null | sed -n 's/.*Inode bitmap at \([0-9]*\).*/\1/p' | head -1)
  cp "$img" "$WORK/orphan-trc.img"
  seqs=$(EXT4DUMP_TRACE=- "$DUMP" "$WORK/orphan-trc.img" label TRC 2>&1 >/dev/null \
         | sed -n "s/^TRC R seq=\([0-9]*\) off=$((bblk * 4096)) .*/\1/p")
  if [ -z "$seqs" ]; then
    bad "could not locate the inode-bitmap read in the trace"
  fi
  for seq in $seqs; do
    cp "$img" "$WORK/orphan-red.img"
    EXT4DUMP_EIO_READ_AT=$((seq + 1)) \
      "$DUMP" "$WORK/orphan-red.img" label EIO >/dev/null 2>"$WORK/orphan-red.err"
    if ! grep -q '^EIO-INJECT read' "$WORK/orphan-red.err"; then
      bad "bitmap-read fault never fired (ordinal $((seq + 1)))"
      continue
    fi
    # The failure must say what and why -- errno and progress, not a shrug.
    if grep -q 'orphan-list cleanup failed (errno [0-9]*)' "$WORK/orphan-red.err"; then
      ok "the failed cleanup reports its errno"
    else
      bad "cleanup failed without saying why" \
          "$(grep 'core:' "$WORK/orphan-red.err" | head -1)"
    fi
    # The next mount, with the medium answering again, must settle the list --
    # and nothing about the failed attempt may have touched the counters.
    "$DUMP" "$WORK/orphan-red.img" label OK2 >/dev/null 2>&1
    if e2fsck -fn "$WORK/orphan-red.img" >/dev/null 2>&1; then
      ok "an unreadable bitmap defers the entry instead of freeing it (read #$((seq + 1)))"
    else
      bad "cleanup guessed instead of stopping (read #$((seq + 1)))" \
          "$(e2fsck -fn "$WORK/orphan-red.img" 2>&1 | grep -Ei 'wrong|differ' | head -2 | tr '\n' ' ')"
    fi
  done
fi

# ------------------------------------- replay of the superblock, write refused --
# Superblock updates are journaled (patch 0023), so recovery replays them
# through a dedicated branch that writes the superblock's home directly. That
# write's failure used to be discarded: recovery then RELOADED the superblock
# from the medium -- the stale copy its own write had just failed to replace
# -- cleared the RECOVER flag over it, and the journaled content (an orphan
# list head, free counts) was gone for good. Measured: one aimed EIO left a
# volume e2fsck rejects, behind a mount that reported success.
#
# The cell sweeps EVERY write to the superblock's home during a recovery
# mount (off=1024 in the trace: the probe read is widened to the same spot,
# so the offset identifies the block). For each, the invariant is the end
# state: whatever the injected mount reported, a clean remount afterwards
# must leave a volume e2fsck accepts -- either the failure kept the journal
# (and the remount replays it), or the write landed elsewhere first. Losing
# data quietly is the only wrong answer.
note ""
note "replay of the superblock against a write the medium refused"
note ""

img=$(fresh sbreplay 4)
awk 'BEGIN{ for (i = 0; i < 120; i++) {
  printf "create /f%d\n", i;
  if (i % 20 == 10) printf "rm-open /f%d\n", i - 5;
} }' > "$WORK/sbload.txt"
# The batch size is pinned, not inherited. This fixture needs the cut to land
# after a commit and before the journal is checkpointed, and where that is
# depends on how many operations share a transaction -- so a change to the
# shipping default silently moved the cut outside the window and the fixture
# came out with a clean journal, reporting a driver failure that was really a
# stale constant. What this cell tests is superblock replay, which the batch
# size has nothing to do with.
EXT4B_TXN_BATCH=16 EXT4DUMP_FAIL_AFTER=60 "$DUMP" "$img" script "$WORK/sbload.txt" >/dev/null 2>&1
if ! dumpe2fs -h "$img" 2>/dev/null | grep -q needs_recovery; then
  bad "superblock-replay fixture: the cut left a clean journal"
else
  cp "$img" "$WORK/sb-trc.img"
  ords=$(EXT4DUMP_TRACE=- "$DUMP" "$WORK/sb-trc.img" label TRC 2>&1 >/dev/null \
         | sed -n 's/^TRC W seq=\([0-9]*\) off=1024 .*/\1/p')
  if [ -z "$ords" ]; then
    bad "no superblock writes found in the recovery mount trace"
  fi
  swept=0; dirty=0
  for seq in $ords; do
    cp "$img" "$WORK/sb-red.img"
    EXT4DUMP_EIO_WRITE_AT=$((seq + 1)) \
      "$DUMP" "$WORK/sb-red.img" label EIO >/dev/null 2>"$WORK/sb-red.err"
    grep -q '^EIO-INJECT write' "$WORK/sb-red.err" || continue
    swept=$((swept + 1))
    "$DUMP" "$WORK/sb-red.img" label OK2 >/dev/null 2>&1
    if ! e2fsck -fn "$WORK/sb-red.img" >/dev/null 2>&1; then
      dirty=$((dirty + 1))
      note "        write #$((seq + 1)) refused -> volume stays damaged"
    fi
  done
  if [ "$swept" -eq 0 ]; then
    bad "superblock-write sweep never fired an injection"
  elif [ "$dirty" -eq 0 ]; then
    ok "every refused superblock write is survivable ($swept swept)"
  else
    bad "a refused superblock write loses journaled state for good" \
        "$dirty of $swept sweep points end e2fsck-dirty"
  fi
fi

# ------------------------------------------- a checkpoint onto a bad sector --
# The bad-sector model (EXT4DUMP_EIO_WRITE_OFF): every write covering one
# offset fails, everything else succeeds. Ordinal injection cannot express
# this -- the block cache legitimately retries a failed write-back at the
# next flush point, so a once-only fault is healed by its own retry.
#
# The victim offset is a home location that checkpointing writes (an inode
# table block). The journal holds the only good copy; with the home dead,
# the tail must not advance past the transaction and unmount must not clear
# the RECOVER flag. It did both: trans->error was recorded by the completion
# callback and read by nothing, so the count completed, the tail moved, stop
# declared the log replayed -- and forty files' inodes were gone behind a
# script that exited 0 ("Entry 'f0' in / has deleted/unused inode 12", forty
# times). The remount here runs with the medium healthy again: recovery gets
# to redo what checkpointing could not.
note ""
note "a checkpoint whose home writes keep failing"
note ""

img=$(fresh cp 4)
awk 'BEGIN{ for (i = 0; i < 40; i++) printf "create /f%d\n", i }' > "$WORK/cpload.txt"

# Pick the victim: the most-written non-journal block of a clean run.
debugfs -R "blocks <8>" "$img" 2>/dev/null | tr ' ' '\n' | grep -v '^$' > "$WORK/cp-jb.txt"
cp "$img" "$WORK/cp-trc.img"
victim=$(EXT4DUMP_TRACE=- "$DUMP" "$WORK/cp-trc.img" script "$WORK/cpload.txt" 2>&1 >/dev/null \
  | awk 'NR==FNR { jb[$1] = 1; next }
         /^TRC W / { split($4, a, "="); off = a[2] + 0; blk = int(off / 4096);
                     if (off >= 4096 && !(blk in jb)) n[off]++ }
         END { best = ""; for (o in n) if (best == "" || n[o] > n[best]) best = o;
               print best }' "$WORK/cp-jb.txt" -)
if [ -z "$victim" ]; then
  bad "checkpoint fixture: no home write found in the trace"
else
  cp "$img" "$WORK/cp-red.img"
  EXT4DUMP_EIO_WRITE_OFF=$victim \
    "$DUMP" "$WORK/cp-red.img" script "$WORK/cpload.txt" >/dev/null 2>"$WORK/cp-red.err"
  if ! grep -q '^EIO-INJECT write' "$WORK/cp-red.err"; then
    bad "bad-sector fault never fired (offset $victim)"
  else
    if dumpe2fs -h "$WORK/cp-red.img" 2>/dev/null | grep -q needs_recovery; then
      ok "the journal still covers the failed checkpoint"
    else
      bad "the tail advanced past a checkpoint that never landed" \
          "needs_recovery cleared with home block at $victim unwritten"
    fi
    "$DUMP" "$WORK/cp-red.img" label OK2 >/dev/null 2>&1
    if e2fsck -fn "$WORK/cp-red.img" >/dev/null 2>&1 \
       && "$DUMP" "$WORK/cp-red.img" stat /f0 >/dev/null 2>&1 \
       && "$DUMP" "$WORK/cp-red.img" stat /f39 >/dev/null 2>&1; then
      ok "recovery redoes what checkpointing could not"
    else
      bad "files written before the bad sector are gone for good" \
          "$(e2fsck -fn "$WORK/cp-red.img" 2>&1 | grep -Ei 'deleted|wrong|differ' | head -2 | tr '\n' ' ')"
    fi
  fi
fi

# ---------------------------------------------- metadata write-back, refused --
# On a journal-less volume (ext2) every metadata write reaches the device
# through the cache's release-time flush -- whose result ext4_bcache_free
# discarded outright. A create onto a bad sector reported success and left
# an image e2fsck rejects: the dirent landed, the inode-table block never
# did. The cache now latches the first swallowed write-back error and the
# flush entry points report it; here that surfaces through unmount, so the
# command exits nonzero. (No consistency assertion on the image: ext2 has
# no journal to redo from -- the point is that the caller finds out.)
note ""
note "a metadata write-back the medium refused"
note ""

img=$(fresh wb 2)
cp "$img" "$WORK/wb-trc.img"
victim=$(EXT4DUMP_TRACE=- "$DUMP" "$WORK/wb-trc.img" create /x 2>&1 >/dev/null \
         | awk '/^TRC W /{ split($4,a,"="); off=a[2]+0; if (off >= 4096) last=off } END{ print last }')
if [ -z "$victim" ]; then
  bad "write-back fixture: no metadata write found in the trace"
else
  cp "$img" "$WORK/wb-red.img"
  EXT4DUMP_EIO_WRITE_OFF=$victim \
    "$DUMP" "$WORK/wb-red.img" create /x >/dev/null 2>"$WORK/wb-red.err"
  rc=$?
  if ! grep -q '^EIO-INJECT write' "$WORK/wb-red.err"; then
    bad "write-back fault never fired (offset $victim)"
  elif [ $rc -ne 0 ]; then
    ok "a swallowed write-back error reaches the exit code (rc=$rc)"
  else
    bad "metadata write-back failed and the command exited 0" \
        "offset $victim never landed; e2fsck will reject the image"
  fi
fi

# --------------------------------------------------- a read that fails midway --
# A file of five blocks whose last block the medium refuses. ext4b_read used
# to report the four successful blocks as rc 0 -- indistinguishable from EOF,
# so `cp` off a failing stick produced silently truncated files. The command
# must fail; how far it got is the caller's to inspect, not a reason to lie.
note ""
note "a read that fails midway is a failure"
note ""

img=$(fresh partial)
"$DUMP" "$img" create /f >/dev/null 2>&1
"$DUMP" "$img" prealloc /f 20000 >/dev/null 2>&1
"$DUMP" "$img" truncate /f 20000 >/dev/null 2>&1
nreads=$(EXT4DUMP_TRACE=- "$DUMP" "$img" cat /f 2>&1 >/dev/null | grep -c 'TRC R')
EXT4DUMP_EIO_READ_AT=$nreads "$DUMP" "$img" cat /f >"$WORK/partial.out" 2>"$WORK/partial.err"
rc=$?
if ! grep -q '^EIO-INJECT read' "$WORK/partial.err"; then
  bad "mid-file read fault never fired (aimed at read #$nreads of $nreads)"
elif [ $rc -ne 0 ]; then
  ok "a truncated read fails instead of posing as EOF (rc=$rc)"
else
  bad "a mid-file EIO was reported as success" \
      "rc=0 with $(wc -c < "$WORK/partial.out" | tr -d ' ') of 20000 bytes"
fi

# ------------------------------------------------- a rename that meets EIO --
echo ""
note "a batched directory move that meets EIO is all or nothing"
# Moving a directory to another parent adds its new name, then repoints its
# "..", which is the first time the directory's own block is read. An EIO on
# that read returned with the new name in place, and under batching -- the
# mounted driver's normal state, `script` here -- the failure is committed,
# not rolled back: the directory under both parents, ".." in the old one,
# and e2fsck "entry '..' in ... has link count" errors. Swept over every read
# the batch makes, because which ordinal is that block depends on the layout.
eio_move_sweep() {  # eio_move_sweep <label> <mke2fs features> <entries> <over-existing 0|1>
  local label="$1" feats="$2" entries="$3" over="$4"
  local base="$WORK/move-$label.img" t="$WORK/move-t.img" n fired=0 half=0 dirty=0 first=""
  rm -f "$base"; dd if=/dev/zero of="$base" bs=1048576 count=16 2>/dev/null
  mke2fs -q -F -t ext4 -O "$feats" "$base" >/dev/null 2>&1 || { note "  (cannot make $label; skipped)"; return; }
  { echo "mkdir /a"; echo "mkdir /b"; echo "mkdir /a/sub"
    for i in $(seq 1 "$entries"); do echo "create /a/sub/entry-with-a-longish-name-$i"; done
    [ "$over" = 1 ] && echo "mkdir /b/sub"; } | "$DUMP" "$base" script - >/dev/null 2>&1
  printf 'create /before\nmv /a/sub /b/sub\ncreate /after\n' > "$WORK/move.txt"
  for n in $(seq 1 60); do
    cp "$base" "$t"
    out=$(EXT4DUMP_EIO_READ_AT=$n EXT4DUMP_SCRIPT_CONTINUE=1 "$DUMP" "$t" script "$WORK/move.txt" 2>&1)
    grep -q '^EIO-INJECT read' <<<"$out" || continue
    fired=$((fired + 1))
    local l under_a under_b
    l=$("$DUMP" "$t" ls / 2>/dev/null)
    under_a=$(grep -c " /a/sub/entry-with-a-longish-name-1$" <<<"$l")
    under_b=$(grep -c " /b/sub/entry-with-a-longish-name-1$" <<<"$l")
    if [ $(( under_a + under_b )) -ne 1 ]; then half=$((half + 1)); first=${first:-"read $n: under /a $under_a, under /b $under_b"}; fi
    # After the next mount, which settles anything left on the orphan list
    # (a replaced directory whose block could not be freed, below).
    "$DUMP" "$t" mkdir /the-next-mount >/dev/null 2>&1
    e2fsck -fn "$t" >/dev/null 2>&1 || { dirty=$((dirty + 1)); first=${first:-"read $n: e2fsck"}; }
  done
  if [ "$fired" -eq 0 ]; then
    bad "$label: the sweep reached the move" "no injected read fired"
  elif [ "$half" -eq 0 ] && [ "$dirty" -eq 0 ]; then
    ok "$label: an EIO at any of $fired reads leaves the directory in exactly one place, e2fsck clean after a mount"
  else
    bad "$label: an EIO at any read leaves the directory in exactly one place, e2fsck clean" \
        "$half half-moved, $dirty dirty of $fired; first: $first"
  fi
}
eio_move_sweep linear   "^dir_index" 3   0
eio_move_sweep htree    "dir_index"  120 0
eio_move_sweep over-dir "^dir_index" 3   1

# Renaming over something that exists: the destination is taken out, the new
# name put in, the old name removed -- three steps, and a failure after the
# first would lose the file that was there without the rename having
# happened. It does not come to that: both names are looked up before
# anything changes, which leaves every block the three steps touch in the
# cache. This pins it. After an EIO at any read the rename either happened
# (source gone, destination is the new one) or did not (both as they were).
eio_replace_sweep() {  # eio_replace_sweep <label> <mke2fs features> <file|dir>
  local label="$1" feats="$2" kind="$3"
  local base="$WORK/repl.img" t="$WORK/repl-t.img" n fired=0 half=0 dirty=0 first="" l s d c
  rm -f "$base"; dd if=/dev/zero of="$base" bs=1048576 count=16 2>/dev/null
  mke2fs -q -F -t ext4 -O "$feats" "$base" >/dev/null 2>&1 || { note "  (cannot make $label; skipped)"; return; }
  # The two names sit in the middle of directories several blocks long.
  { echo "mkdir /a"; echo "mkdir /b"
    for i in $(seq 1 150); do echo "create /a/filler-with-a-longish-name-$i"; echo "create /b/filler-with-a-longish-name-$i"; done
    if [ "$kind" = file ]; then
      printf 'create /a/src\nwrite /a/src NEW\ncreate /b/dst\nwrite /b/dst OLD\n'
    else
      printf 'mkdir /a/src\ncreate /a/src/NEW\nmkdir /b/dst\n'
    fi
    for i in $(seq 151 300); do echo "create /a/filler-with-a-longish-name-$i"; echo "create /b/filler-with-a-longish-name-$i"; done
  } | "$DUMP" "$base" script - >/dev/null 2>&1
  printf 'create /before\nmv /a/src /b/dst\ncreate /after\n' > "$WORK/repl.txt"
  for n in $(seq 1 80); do
    cp "$base" "$t"
    out=$(EXT4DUMP_KEEP_ORPHANS=1 EXT4DUMP_EIO_READ_AT=$n EXT4DUMP_SCRIPT_CONTINUE=1 "$DUMP" "$t" script "$WORK/repl.txt" 2>&1)
    grep -q '^EIO-INJECT read' <<<"$out" || continue
    fired=$((fired + 1))
    l=$("$DUMP" "$t" ls / 2>/dev/null)
    s=$(grep -c " /a/src$" <<<"$l"); d=$(grep -c " /b/dst$" <<<"$l")
    if [ "$kind" = file ]; then c=$("$DUMP" "$t" cat /b/dst 2>/dev/null); else c=$(grep -c " /b/dst/NEW$" <<<"$l"); fi
    case "$kind $s $d $c" in
      "file 1 1 OLD"|"file 0 1 NEW"|"dir 1 1 0"|"dir 0 1 1") ;;
      *) half=$((half + 1)); first=${first:-"read $n: source $s, destination $d, holding [$c]"} ;;
    esac
    "$DUMP" "$t" mkdir /the-next-mount >/dev/null 2>&1
    e2fsck -fn "$t" >/dev/null 2>&1 || { dirty=$((dirty + 1)); first=${first:-"read $n: e2fsck"}; }
  done
  if [ "$fired" -eq 0 ]; then
    bad "$label: the sweep reached the rename" "no injected read fired"
  elif [ "$half" -eq 0 ] && [ "$dirty" -eq 0 ]; then
    ok "$label: an EIO at any of $fired reads and the rename happened or did not, e2fsck clean after a mount"
  else
    bad "$label: an EIO at any read and the rename happened or did not, e2fsck clean" \
        "$half half-done, $dirty dirty of $fired; first: $first"
  fi
}
eio_replace_sweep "a file over a file, linear"     "^dir_index" file
eio_replace_sweep "a file over a file, htree"      "dir_index"  file
eio_replace_sweep "a folder over a folder, linear" "^dir_index" dir
eio_replace_sweep "a folder over a folder, htree"  "dir_index"  dir

# ---------------------------------------- freeing that meets EIO is recoverable --
echo ""
note "space that cannot be freed is left recoverable, not leaked"
# Freeing reads the block bitmap. lwext4 threw that error away -- truncate,
# unlink and rename reported success over blocks still marked in use -- and
# its indirect-file path cleared the pointer before the free, so a failed
# free lost the only reference to the block. And the shim marked the inode
# deleted before freeing, so whatever was not freed was not on the orphan
# list either: a leak only a repair could find ("Block bitmap differences").
# Now a free that fails stops with the block still mapped, and an inode that
# cannot be emptied goes on the orphan list. The judge is the NEXT mount,
# which settles the list: after it, e2fsck must find nothing.
eio_free_sweep() {  # eio_free_sweep <gen> <op line> <label> [reads to sweep]
  local gen="$1" what="$2" label="$3" upto="${4:-60}"
  local base="$WORK/free-$gen.img" t="$WORK/free-t.img" n fired=0 dirty=0 first=""
  if [ ! -f "$base" ]; then
    dd if=/dev/zero of="$base" bs=1048576 count=40 2>/dev/null
    mke2fs -q -F -t "$gen" -O ^dir_index "$base" >/dev/null 2>&1 || { note "  (cannot make $gen; skipped)"; return; }
    head -c 300000 /dev/urandom > "$WORK/free-300k.bin"
    # /huge is several extents, at least one of them running across a block
    # group (1 KiB blocks: a group is 8 MiB); /holes begins with a hole and
    # has another in the middle. A free that fails partway through either is
    # a different animal from one that fails before it starts: what the
    # second attempt finds is a file with its front already gone.
    head -c 12000000 /dev/urandom > "$WORK/free-12m.bin"
    printf 'mkdir /d\ncreate /f\nwrite /f hello\ncreate /big\nput /big %s\ncreate /g\nwrite /g goodbye\ncreate /huge\nput /huge %s\ncreate /holes\nwrite /holes x 3000000\nwrite /holes y 9000000\n' \
      "$WORK/free-300k.bin" "$WORK/free-12m.bin" | "$DUMP" "$base" script - >/dev/null 2>&1
    EXT4DUMP_KEEP_ORPHANS=1 "$DUMP" "$base" rm-open /g >/dev/null 2>&1
  fi
  printf 'create /before\n%s\ncreate /after\n' "$what" > "$WORK/free.txt"
  for n in $(seq 1 "$upto"); do
    cp "$base" "$t"
    out=$(EXT4DUMP_KEEP_ORPHANS=1 EXT4DUMP_EIO_READ_AT=$n EXT4DUMP_SCRIPT_CONTINUE=1 \
          "$DUMP" "$t" script "$WORK/free.txt" 2>&1)
    grep -q '^EIO-INJECT read' <<<"$out" || continue
    fired=$((fired + 1))
    "$DUMP" "$t" mkdir /the-next-mount >/dev/null 2>&1
    if ! e2fsck -fn "$t" >/dev/null 2>&1; then
      dirty=$((dirty + 1))
      first=${first:-"read $n: $(e2fsck -fn "$t" 2>&1 | grep -vE '^Pass|^e2fsck|Fix. no|^$|WARNING|files \(' | head -1)"}
    fi
  done
  if [ "$fired" -eq 0 ]; then
    bad "$gen $label: the sweep reached the operation" "no injected read fired"
  elif [ "$dirty" -eq 0 ]; then
    ok "$gen $label: an EIO at any of $fired reads, then a mount, and e2fsck finds nothing"
  else
    bad "$gen $label: an EIO at any read, then a mount, and e2fsck finds nothing" \
        "$dirty of $fired dirty; first: $first"
  fi
}
for gen in ext4 ext3 ext2; do
  eio_free_sweep "$gen" "rm /f"              "rm of a file"
  eio_free_sweep "$gen" "rm /d"              "rm of a directory"
  eio_free_sweep "$gen" "rm /big"            "rm of a 300 KB file"
  eio_free_sweep "$gen" "truncate /big 1000" "truncate"
  eio_free_sweep "$gen" "mv /f /big"         "rename over a file"
  eio_free_sweep "$gen" "rm /huge"               "rm of a 12 MB file across block groups" 120
  eio_free_sweep "$gen" "truncate /huge 5000000" "truncate of it"                         120
  eio_free_sweep "$gen" "rm /holes"              "rm of a file that begins with a hole"
  # The deferred half of an unlink -- what the mounted driver does for every
  # removal: the inode was put on the orphan list by rm-open, and this is
  # the release at last close.
  eio_free_sweep "$gen" "release $("$DUMP" "$WORK/free-$gen.img" orphans 2>/dev/null | sed -n 's/^orphan head: //p')" \
                 "release of a removed file"
done

# One extent, two block groups. Freeing it clears bits in two bitmaps, and
# the second one failing to read used to leave the first group's share free
# under an extent still mapped whole: the retry freed it again and the
# group's count came out double ("Free blocks count wrong for group #3").
# mke2fs's flex_bg packs the bitmaps into group 0, so a long file's extents
# run straight over group boundaries -- checked below, because a fixture
# with no such extent would pass here whatever the driver did.
xg="$WORK/free-xgroup.img"
dd if=/dev/zero of="$xg" bs=1048576 count=64 2>/dev/null
if mke2fs -q -F -t ext4 -b 1024 "$xg" >/dev/null 2>&1; then
  head -c 30000000 /dev/urandom > "$WORK/free-30m.bin"
  printf 'create /huge\nput /huge %s\n' "$WORK/free-30m.bin" | "$DUMP" "$xg" script - >/dev/null 2>&1
  bpg=$(dumpe2fs -h "$xg" 2>/dev/null | sed -n 's/^Blocks per group: *//p')
  first=$(dumpe2fs -h "$xg" 2>/dev/null | sed -n 's/^First block: *//p')
  # Leaf rows of `debugfs ex` carry two ranges, logical then physical.
  crossing=$(debugfs -R "ex /huge" "$xg" 2>/dev/null | python3 -c "
import re, sys
bpg, first, n = int(sys.argv[1]), int(sys.argv[2]), 0
for line in sys.stdin:
    r = re.findall(r'(\d+) - (\d+)', line)
    if len(r) == 2:
        s, e = map(int, r[1])
        n += (s - first) // bpg != (e - first) // bpg
print(n)" "$bpg" "$first")
  if [ "${crossing:-0}" -ge 1 ]; then
    ok "fixture: an extent of /huge runs across a block-group boundary"
    eio_free_sweep xgroup "rm /huge"                "rm of a file with an extent in two groups" 60
    eio_free_sweep xgroup "truncate /huge 20000000" "truncate inside that extent"                   60
  else
    bad "fixture: an extent of /huge runs across a block-group boundary" \
        "$(debugfs -R "ex /huge" "$xg" 2>/dev/null | tail -3 | tr '\n' ';')"
  fi
else
  note "  (cannot make the cross-group fixture; skipped)"
fi

# ------------------------------ a refused data write on ext2/ext3 leaves no block --
echo ""
note "a block given to a file for a write the medium refused is taken back"
# An extent file gets new blocks unwritten: a data write that fails leaves
# them reading as zeros. ext2 and ext3 have no such state -- a block mapped
# into a hole is readable the moment it is mapped, with whatever its last
# owner left in it. The write path mapped it, tried the data, and on EIO
# left it there: inside the file's size, a deleted file's bytes read back;
# past it, blocks hung beyond the end. The blocks whose data did not land
# are unmapped again now.
eio_fresh_sweep() {  # eio_fresh_sweep <gen> <op line> <label>
  local gen="$1" what="$2" label="$3"
  local base="$WORK/fresh-$gen.img" t="$WORK/fresh-t.img" n fired=0 leaked=0 dirty=0 first=""
  if [ ! -f "$base" ]; then
    dd if=/dev/zero of="$base" bs=1048576 count=16 2>/dev/null
    mke2fs -q -F -t "$gen" "$base" >/dev/null 2>&1 || { note "  (cannot make $gen; skipped)"; return; }
    python3 -c "import sys; sys.stdout.buffer.write(b'SECRET__' * (12 * 1024 * 1024 // 8))" > "$WORK/fresh-secret.bin"
    head -c 300000 /dev/urandom | LC_ALL=C tr 'S' 's' > "$WORK/fresh-300k.bin"
    # Fill the volume with a recognisable file and delete it, so that every
    # block the allocator hands out afterwards holds its bytes.
    printf 'create /junk\nput /junk %s\nrm /junk\ncreate /f\ntruncate /f 400000\n' \
      "$WORK/fresh-secret.bin" | EXT4DUMP_SCRIPT_CONTINUE=1 "$DUMP" "$base" script - >/dev/null 2>&1
  fi
  printf '%s\n' "$what" > "$WORK/fresh.txt"
  for n in $(seq 1 40); do
    cp "$base" "$t"
    out=$(EXT4DUMP_EIO_WRITE_AT=$n EXT4DUMP_SCRIPT_CONTINUE=1 "$DUMP" "$t" script "$WORK/fresh.txt" 2>&1)
    grep -q '^EIO-INJECT write' <<<"$out" || continue
    fired=$((fired + 1))
    if "$DUMP" "$t" cat /f 2>/dev/null | LC_ALL=C grep -q 'SECRET__'; then
      leaked=$((leaked + 1)); first=${first:-"write $n: /f reads back the deleted file"}
    fi
    "$DUMP" "$t" mkdir /the-next-mount >/dev/null 2>&1
    if ! e2fsck -fn "$t" >/dev/null 2>&1; then
      dirty=$((dirty + 1))
      first=${first:-"write $n: $(e2fsck -fn "$t" 2>&1 | grep -vE '^Pass|^e2fsck|Fix. no|^$|WARNING|files \(' | head -1)"}
    fi
  done
  if [ "$fired" -eq 0 ]; then
    bad "$gen $label: the sweep reached the write" "no injected write fired"
  elif [ "$leaked" -eq 0 ] && [ "$dirty" -eq 0 ]; then
    ok "$gen $label: an EIO at any of $fired writes shows no deleted file's bytes, e2fsck clean after a mount"
  else
    bad "$gen $label: an EIO at any write shows no deleted file's bytes, e2fsck clean after a mount" \
        "$leaked of $fired disclose, $dirty dirty; first: $first"
  fi
}
for gen in ext2 ext3; do
  eio_fresh_sweep "$gen" "put /f $WORK/fresh-300k.bin" "whole blocks into a hole"
  eio_fresh_sweep "$gen" "write /f DATA 50000"         "part of a block into a hole"
  eio_fresh_sweep "$gen" "write /f TAIL 900000"        "a block past the end"
done

# A batch of blocks whose write failed was still counted as written when the
# call settled up: the caller was told bytes had landed that the medium had
# refused, on every layout. Overwrite a file and fail each write in turn:
# however many bytes the put says went in, that many must read back new.
img=$(fresh count)
head -c 300000 /dev/urandom > "$WORK/count-old.bin"
head -c 300000 /dev/urandom > "$WORK/count-new.bin"
printf 'create /o\nput /o %s\n' "$WORK/count-old.bin" | "$DUMP" "$img" script - >/dev/null 2>&1
fired=0 wrong=0 first=""
for n in $(seq 1 30); do
  cp "$img" "$WORK/count-t.img"
  out=$(EXT4DUMP_EIO_WRITE_AT=$n "$DUMP" "$WORK/count-t.img" put /o "$WORK/count-new.bin" 2>&1)
  grep -q '^EIO-INJECT write' <<<"$out" || continue
  claimed=$(sed -n 's/.*short write (\([0-9]*\) of .*/\1/p' <<<"$out" | head -1)
  [ -n "$claimed" ] || continue
  fired=$((fired + 1))
  if ! cmp -s -n "$claimed" "$WORK/count-new.bin" <("$DUMP" "$WORK/count-t.img" cat /o 2>/dev/null); then
    wrong=$((wrong + 1)); first=${first:-"write $n: $claimed bytes claimed"}
  fi
done
if [ "$fired" -eq 0 ]; then
  bad "a short write was produced to check" "no injected write cut a put short"
elif [ "$wrong" -eq 0 ]; then
  ok "a write cut short by EIO claims only bytes that landed ($fired cuts)"
else
  bad "a write cut short by EIO claims only bytes that landed" "$wrong of $fired; first: $first"
fi

finish
