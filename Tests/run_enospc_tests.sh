#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Every operation that can change a volume, run batched on a volume that is
# full, and judged two ways: e2fsck must find nothing, and each operation must
# have either happened completely or not at all.
#
# Why batched and why full. The mounted driver shares one journal transaction
# between many operations, and a failed operation is committed with its
# siblings, not rolled back -- so an operation that changes something and then
# fails leaves that change behind for good. The realistic way for an operation
# to fail halfway is to run out of space halfway. A one-shot ext4dump command
# is alone in its transaction and hides all of this, which is how a failed
# create left a half-made inode for months.
#
# Why journal-less too. On ext2 (and ext4 without a journal) there is no
# transaction at all: whatever a failing operation did before it failed is on
# the volume, and the same "all or nothing" has to hold by construction.
#
# How "happened or not" is judged. `script` names every line that failed; for
# each operation the suite knows what it would change, and checks that a
# failed one changed none of it and a successful one all of it. e2fsck alone
# would call a half-done rename clean if the half it did was self-consistent --
# a file renamed over another and lost, with neither name left pointing at it.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/Tests/lib.sh"

DUMP="$ROOT/build/bin/ext4dump"
[ -x "$DUMP" ] || { echo "build first: make tools"; exit 1; }
command -v mke2fs >/dev/null || { echo "  mke2fs is needed (brew install e2fsprogs)"; exit 77; }

WORK=$(mktemp -d "${TMPDIR:-/tmp}/enospc.XXXXXX")
# ENOSPC_KEEP=1 keeps the images and scripts for a look afterwards.
[ -n "${ENOSPC_KEEP:-}" ] && echo "  (keeping $WORK)" || trap 'rm -rf "$WORK"' EXIT

K=24                                  # rounds of each operation
LONG_TARGET=$(printf 'target-%.0s' $(seq 1 12))   # 84 bytes: a slow symlink
BIG_VALUE=$(printf 'v%.0s' $(seq 1 1500))         # needs an xattr block
APPEND=$(printf 'a%.0s' $(seq 1 3000))            # three 1 KiB blocks
# Long names, so the directories they go into have to grow while the volume
# is full: fifteen of these fill a 1 KiB directory block. Short ones fitted
# in the space the directories already had, and create, ln and both renames
# were never refused at all.
PAD=$(printf 'x%.0s' $(seq 1 52))
long() { printf '%s-%s' "$1" "$PAD"; }

# One configuration: build, fill, run the batch, judge.
run_config() {  # run_config <label> <mke2fs args...>
  local label="$1"; shift
  local img="$WORK/$label.img"
  echo ""
  echo "$label"

  rm -f "$img"; dd if=/dev/zero of="$img" bs=1048576 count=16 2>/dev/null
  if ! mke2fs -q -F -N 2048 "$@" "$img" >/dev/null 2>&1; then
    echo "  (this mke2fs cannot make it; skipped)"; return
  fi

  # What the operations act on, made while there is room.
  {
    echo "mkdir /src"; echo "mkdir /dst"; echo "mkdir /dirs"; echo "mkdir /new"
    echo "mkdir /x"; echo "mkdir /a"; echo "mkdir /t"
    for i in $(seq 1 $K); do
      echo "create /src/m$i"; echo "write /src/m$i m$i"
      echo "create /src/v$i"; echo "write /src/v$i n$i"          # 2-3 bytes
      echo "create /dst/v$i"; echo "write /dst/v$i old-victim-$i" # longer
      echo "mkdir /dirs/d$i"; echo "create /dirs/d$i/inner"
      echo "create /x/f$i"
      echo "create /a/f$i"; echo "write /a/f$i seed"
      echo "create /t/f$i"
    done
  } > "$WORK/setup.txt"
  if ! "$DUMP" "$img" script "$WORK/setup.txt" >/dev/null 2>&1; then
    bad "$label: the fixture could be built" "$("$DUMP" "$img" script "$WORK/setup.txt" 2>&1 | tail -2)"
    return
  fi

  # Fill it: a put larger than the volume stops at ENOSPC with the space
  # gone. In 4 KiB writes, under the size at which a write reserves space
  # ahead of itself: a 1 MiB put leaves its reservation to be trimmed at
  # unmount, which handed the "full" volume a few hundred free blocks back.
  dd if=/dev/urandom of="$WORK/fill.bin" bs=1048576 count=20 2>/dev/null
  "$DUMP" "$img" put /fill "$WORK/fill.bin" 4096 >/dev/null 2>&1
  local fill_size
  fill_size=$("$DUMP" "$img" ls / 2>/dev/null | awk '$NF == "/fill" { print $2 }')

  # The batch. Half the rounds at full; then a little space is handed back
  # and the rest run until it is gone again, so the batch mixes operations
  # that succeed with operations that fail, in one transaction.
  : > "$WORK/ops.txt"; : > "$WORK/expect.txt"
  op() {  # op <kind> <args...> -- one script line, and what it should change
    local kind="$1"; shift
    case "$kind" in
      create|mkdir) echo "$kind $1" >> "$WORK/ops.txt" ;;
      symlink)      echo "symlink $LONG_TARGET $1" >> "$WORK/ops.txt" ;;
      ln)           echo "ln $1 $2" >> "$WORK/ops.txt" ;;
      mv)           echo "mv $1 $2" >> "$WORK/ops.txt" ;;
      setxattr)     echo "setxattr $1 user.big $BIG_VALUE" >> "$WORK/ops.txt" ;;
      append)       echo "append $1 $APPEND" >> "$WORK/ops.txt" ;;
      truncate)     echo "truncate $1 $2" >> "$WORK/ops.txt" ;;
      *)            echo "$kind $*" >> "$WORK/ops.txt" ;;
    esac
    echo "$kind $*" >> "$WORK/expect.txt"
  }
  local half=$(( K / 2 )) i
  for i in $(seq 1 $K); do
    if [ "$i" -eq $(( half + 1 )) ]; then
      op free-some /fill $(( fill_size - 24 * 1024 ))
    fi
    op create   "/new/$(long c$i)"
    op mkdir    "/new/d$i"
    op symlink  "/new/s$i"
    op ln       "/src/m$i" "/new/$(long l$i)"
    op mv       "/src/m$i" "/dst/$(long moved$i)"
    op mv-over  "/src/v$i" "/dst/v$i"
    op mv-dir   "/dirs/d$i" "/dst/$(long dir$i)"
    op setxattr "/x/f$i"
    op append   "/a/f$i"
    op truncate "/t/f$i" 5000
  done
  # free-some and the two mv kinds need their script spelling.
  sed -i.bak -E 's#^free-some (/[^ ]+) ([0-9]+)$#truncate \1 \2#; s#^mv-over #mv #; s#^mv-dir #mv #' "$WORK/ops.txt"

  EXT4DUMP_SCRIPT_CONTINUE=1 "$DUMP" "$img" script "$WORK/ops.txt" > "$WORK/run.out" 2>&1
  # "<file>:<line>: <cmd> failed"
  sed -nE 's#^.*ops\.txt:([0-9]+): .* failed$#\1#p' "$WORK/run.out" | sort -n > "$WORK/failed.txt"
  local nfail nall
  nfail=$(wc -l < "$WORK/failed.txt" | tr -d ' ')
  nall=$(wc -l < "$WORK/ops.txt" | tr -d ' ')

  if [ "$nfail" -eq 0 ]; then
    bad "$label: the volume filled" "no operation was refused, so this tested nothing"
    return
  fi
  if [ "$nfail" -eq "$nall" ]; then
    bad "$label: some operations still fit" "every one of $nall was refused, so success was never judged"
    return
  fi

  local fsck
  if fsck=$(e2fsck -fn "$img" 2>&1); then
    ok "$label: $nfail of $nall refused for space in one batch, and e2fsck finds nothing"
  else
    bad "$label: e2fsck is clean after $nfail refused operations" \
        "$(grep -vE '^(Pass|e2fsck|[^ ]+: [0-9]+/[0-9]+ files)' <<<"$fsck" | head -6)"
  fi

  # The judging. One listing answers every name and size question.
  "$DUMP" "$img" ls / 2>/dev/null > "$WORK/ls.txt"
  # A symlink is listed as "<path> -> <target>".
  exists() { awk -v p="$1" 'NF >= 3 && ($NF == p || ($(NF-1) == "->" && $(NF-2) == p)) { f = 1 }
                            END { exit !f }' "$WORK/ls.txt"; }
  size_of() { awk -v p="$1" '$NF == p { print $2 }' "$WORK/ls.txt"; }

  # What each successful write reported, in order: the only "wrote" lines in
  # the batch's output are the appends that were not refused.
  grep -oE '^wrote [0-9]+ bytes' "$WORK/run.out" | awk '{ print $2 }' > "$WORK/wrote.txt"
  local n=0 wrong=0 kind a b failed did appends=0 reported
  : > "$WORK/wrong.txt"; : > "$WORK/tally.txt"
  while read -r kind a b; do
    n=$((n + 1))
    if grep -qx "$n" "$WORK/failed.txt"; then failed=1; else failed=0; fi
    case "$kind" in
      free-some) continue ;;
      create|mkdir|symlink) exists "$a" && did=1 || did=0 ;;
      ln)       exists "$b" && did=1 || did=0 ;;
      mv)       if exists "$b" && ! exists "$a"; then did=1
                elif exists "$a" && ! exists "$b"; then did=0
                else did=half; fi ;;
      mv-over)  # the victim is either still there with its own bytes, or
                # replaced by the source's; never gone with the source kept.
                local vs; vs=$(size_of "$b")
                if ! exists "$a" && [ "$vs" = "$(printf 'n%s' "${a##*v}" | wc -c | tr -d ' ')" ]; then did=1
                elif exists "$a" && [ "$vs" = "$(printf 'old-victim-%s' "${b##*v}" | wc -c | tr -d ' ')" ]; then did=0
                else did=half; fi ;;
      mv-dir)   if exists "$b/inner" && ! exists "$a"; then did=1
                elif exists "$a/inner" && ! exists "$b"; then did=0
                else did=half; fi ;;
      setxattr) "$DUMP" "$img" xattr "$a" 2>/dev/null | grep -q "user.big" && did=1 || did=0 ;;
      append)   # A short write is allowed -- the caller is told how much
                # went in and asks again for the rest, which is refused --
                # so long as the count is the truth and the bytes are the
                # first ones asked for. A refused append writes nothing.
                local sz; sz=$(size_of "$a")
                if [ "$failed" = 1 ]; then
                  [ "$sz" = 4 ] && did=0 || did=half
                else
                  appends=$((appends + 1))
                  reported=$(sed -n "${appends}p" "$WORK/wrote.txt")
                  if [ "$sz" = $(( 4 + ${reported:-0} )) ] && [ "${reported:-0}" -gt 0 ] \
                     && [ "$("$DUMP" "$img" cat "$a" 2>/dev/null)" = "seed${APPEND:0:$reported}" ]; then
                    did=1
                  else
                    did=half
                  fi
                fi ;;
      truncate) case "$(size_of "$a")" in "$b") did=1 ;; 0) did=0 ;; *) did=half ;; esac ;;
    esac
    echo "$kind $failed" >> "$WORK/tally.txt"
    if [ "$did" = half ] || { [ "$failed" = 1 ] && [ "$did" = 1 ]; } \
                         || { [ "$failed" = 0 ] && [ "$did" = 0 ]; }; then
      wrong=$((wrong + 1))
      echo "line $n: $kind $a $b -- $([ "$failed" = 1 ] && echo refused || echo succeeded), but $([ "$did" = half ] && echo "half done" || { [ "$did" = 1 ] && echo "it happened" || echo "it did not happen"; })" >> "$WORK/wrong.txt"
    fi
  done < "$WORK/expect.txt"

  # Which operations met the full volume at all: one that never did is
  # covered only on its success path here.
  echo "  refused/run: $(sort "$WORK/tally.txt" | awk '{ k[$1]++; if ($2) r[$1]++ }
       END { for (x in k) printf "%s %d/%d  ", x, r[x], k[x] }')"
  if [ "$wrong" -eq 0 ]; then
    ok "$label: every one of the $(( n - 1 )) operations happened completely or not at all"
  else
    bad "$label: every operation happened completely or not at all" \
        "$wrong did not; first ones: $(head -4 "$WORK/wrong.txt" | tr '\n' ';')"
  fi
}

echo "########## every operation, batched, on a full volume ##########"
run_config ext4                -t ext4
run_config ext4-no-journal     -t ext4 -O ^has_journal
run_config ext3                -t ext3
run_config ext2                -t ext2

finish
