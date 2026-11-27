#!/usr/bin/env bash
# Write-path correctness suite.
#
# The rule here: e2fsck runs after EVERY mutating operation, not at the end of
# the suite. A write path that corrupts the filesystem and then repairs it two
# operations later is still a write path that loses data on power failure, and
# only per-operation checking catches that.
#
# Results are cross-checked against debugfs — an independent implementation —
# rather than against our own reader, so the suite cannot agree with a bug.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/Tests/lib.sh"

DUMP="$ROOT/build/bin/ext4dump"
FIX="$ROOT/Tests/fixtures"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

FSCK_RUNS=0
# Its own ok/bad: lib.sh's are plain, these are coloured.
ok()  { PASS=$((PASS+1)); printf '  \033[32mok\033[0m   %s\n' "$1"; }
# `bad` must end in a success status. Without it the trailing test is the
# function's exit code, and it is false whenever there is no detail argument --
# so the common `cmd && bad "..." || ok "..."` idiom runs *both* arms and the
# suite reports a failure and a pass for the same check.
bad() { FAIL=$((FAIL+1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; [ $# -gt 1 ] && printf '         %s\n' "$2"; return 0; }
expect_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$2] got [$3]"; fi; }


# Pull one labelled field out of `debugfs -R stat`. That output packs several
# fields onto a line ("Inode: 5   Type: directory   Mode:  0755"), so match the
# label rather than counting columns.
dbg_field() {  # dbg_field <path> <label>
  debugfs -R "stat $1" "$IMG" 2>/dev/null \
    | grep -oE "$2:[[:space:]]*[^[:space:]]+" | head -1 \
    | sed -E "s|$2:[[:space:]]*||"
}

IMG=""
new_image() {  # new_image <fixture>
  IMG="$TMP/work.img"
  cp "$FIX/$1.img" "$IMG"
}

# Run a mutating command, then immediately verify the filesystem is still sound.
op() {  # op <description> <args...>
  local desc="$1"; shift
  local out
  if ! out="$("$DUMP" "$IMG" "$@" 2>&1)"; then
    bad "$desc" "command failed: $out"
    return 1
  fi
  fsck_clean "after: $desc" || return 1
  return 0
}

# Same, but the command is expected to be rejected.
op_must_fail() {  # op_must_fail <description> <expected-substring> <args...>
  local desc="$1" want="$2"; shift 2
  local out
  if out="$("$DUMP" "$IMG" "$@" 2>&1)"; then
    bad "$desc" "expected failure, but it succeeded"
    return 1
  fi
  if ! grep -qi "$want" <<<"$out"; then
    bad "$desc" "expected error matching '$want', got: $out"
    return 1
  fi
  fsck_clean "after rejected: $desc" && ok "$desc"
}

fsck_clean() {  # fsck_clean <context>
  FSCK_RUNS=$((FSCK_RUNS+1))
  local out
  out="$(e2fsck -fn "$IMG" 2>&1)"
  if [ $? -ne 0 ]; then
    bad "e2fsck clean $1" "$(grep -vE '^e2fsck |^Pass |^$' <<<"$out" | head -4)"
    return 1
  fi
  return 0
}

[ -x "$DUMP" ] || { echo "build first: make tools"; exit 1; }
[ -f "$FIX/ext4_4k.img" ] || bash "$ROOT/Tests/make_fixtures.sh"

# ===================================================================== dirs ==
echo "directories"
new_image ext4_4k

op "mkdir /a"        mkdir /a          && ok "mkdir"
op "mkdir /a/b"      mkdir /a/b        && ok "nested mkdir"
op "mkdir /a/b/c"    mkdir /a/b/c      && ok "deeper mkdir"

# debugfs must agree the directory exists and is a directory.
mode=$(dbg_field /a/b Type)
expect_eq "debugfs sees /a/b as a directory" "directory" "$mode"

op_must_fail "mkdir over existing name is refused" "exist" mkdir /a
op_must_fail "rmdir of a non-empty directory is refused" "not empty" rm /a/b

op "rm /a/b/c"       rm /a/b/c         && ok "rmdir empty directory"
op "rm /a/b"         rm /a/b           && ok "rmdir after emptying"

# Parent link count must come back down; a leak here is what fsck pass 4 catches.
links=$(dbg_field /a Links)
expect_eq "parent link count restored after rmdir" "2" "$links"

# ==================================================================== files ==
echo
echo "files"
new_image ext4_4k

op "create /f.txt"   create /f.txt     && ok "create empty file"
sz=$("$DUMP" "$IMG" stat /f.txt | awk '/^size:/{print $2}')
expect_eq "new file is empty" "0" "$sz"

op "write /f.txt"    write /f.txt "hello world" && ok "write to file"
expect_eq "content reads back" "hello world" "$("$DUMP" "$IMG" cat /f.txt)"

# debugfs is the independent check.
debugfs -R "cat /f.txt" "$IMG" 2>/dev/null > "$TMP/viaDebugfs"
expect_eq "debugfs agrees on content" "hello world" "$(cat "$TMP/viaDebugfs")"

op "append /f.txt"   append /f.txt "!!" && ok "append to file"
expect_eq "append landed" "hello world!!" "$("$DUMP" "$IMG" cat /f.txt)"

op "chmod /f.txt"    chmod /f.txt 600  && ok "chmod"
m=$(dbg_field /f.txt Mode)
expect_eq "debugfs sees new mode" "0600" "$m"

op "rm /f.txt"       rm /f.txt         && ok "remove file"
"$DUMP" "$IMG" stat /f.txt >/dev/null 2>&1 && bad "removed file is gone" || ok "removed file is gone"

# ============================================================ large writes ==
echo
echo "multi-block writes"
new_image ext4_4k

op "create /big.bin" create /big.bin && ok "create for large write"
# 40 KB spans multiple 4 KiB blocks and forces real extent allocation.
BIG=$(python3 -c "import sys; sys.stdout.write('ABCDEFGH'*5120)")
op "write 40KB"      write /big.bin "$BIG" && ok "40 KB multi-block write"

sz=$("$DUMP" "$IMG" stat /big.bin | awk '/^size:/{print $2}')
expect_eq "size after large write" "40960" "$sz"

"$DUMP" "$IMG" cat /big.bin > "$TMP/ours.bin" 2>/dev/null
debugfs -R "dump /big.bin $TMP/ref.bin" "$IMG" >/dev/null 2>&1
if cmp -s "$TMP/ours.bin" "$TMP/ref.bin"; then ok "40 KB content matches debugfs"
else bad "40 KB content matches debugfs"; fi

printf '%s' "$BIG" > "$TMP/expected.bin"
if cmp -s "$TMP/ours.bin" "$TMP/expected.bin"; then ok "40 KB content matches what was written"
else bad "40 KB content matches what was written"; fi

# The file must be described by real extents, not left unmapped.
nex=$("$DUMP" "$IMG" extents /big.bin 2>/dev/null | grep -c "logical")
[ "$nex" -ge 1 ] && ok "large file has an extent map ($nex extents)" || bad "large file has an extent map"

# ================================================================= truncate ==
echo
echo "truncate"
op "shrink to 100"   truncate /big.bin 100 && ok "truncate shrink"
expect_eq "size after shrink" "100" "$("$DUMP" "$IMG" stat /big.bin | awk '/^size:/{print $2}')"

op "grow to 100000"  truncate /big.bin 100000 && ok "truncate grow (sparse)"
expect_eq "size after grow" "100000" "$("$DUMP" "$IMG" stat /big.bin | awk '/^size:/{print $2}')"

# The grown region is a hole and must read back as zeroes.
"$DUMP" "$IMG" cat /big.bin > "$TMP/sparse.bin" 2>/dev/null
zeros=$(tail -c 1000 "$TMP/sparse.bin" | tr -d '\0' | wc -c | tr -d ' ')
expect_eq "sparse region reads as zeroes" "0" "$zeros"

op "truncate to 0"   truncate /big.bin 0 && ok "truncate to zero"
op "rm /big.bin"     rm /big.bin && ok "remove large file"

# ================================================================== rename ==
echo
echo "rename"
new_image ext4_4k

op "create /r1"      create /r1 && ok "setup for rename"
op "write /r1"       write /r1 "renamed content" && ok "content for rename"
op "mv /r1 /r2"      mv /r1 /r2 && ok "rename within a directory"
expect_eq "content survives rename" "renamed content" "$("$DUMP" "$IMG" cat /r2)"

op "mkdir /rd"       mkdir /rd && ok "dir for cross-directory rename"
op "mv /r2 /rd/r3"   mv /r2 /rd/r3 && ok "rename across directories"
expect_eq "content survives cross-dir rename" "renamed content" "$("$DUMP" "$IMG" cat /rd/r3)"

# rename(2) replaces an existing destination.
op "create /victim"  create /victim && ok "create rename victim"
op "write /victim"   write /victim "to be replaced" && ok "fill rename victim"
op "mv over victim"  mv /rd/r3 /victim && ok "rename over an existing file"
expect_eq "destination replaced by source" "renamed content" "$("$DUMP" "$IMG" cat /victim)"

# Moving a directory must keep its ".." and the parents' link counts right;
# this is exactly what fsck pass 3/4 verifies.
op "mkdir /movedir"     mkdir /movedir && ok "create dir to move"
op "mkdir /movedir/sub" mkdir /movedir/sub && ok "populate dir to move"
op "mkdir /dest"        mkdir /dest && ok "create move destination"
op "mv dir"             mv /movedir /dest/moved && ok "move a non-empty directory"
debugfs -R "ls /dest/moved" "$IMG" 2>/dev/null | grep -q sub \
  && ok "moved directory kept its contents" || bad "moved directory kept its contents"

# A directory this driver makes is htree-indexed from birth (ext4_dir_dx_init),
# so the move above re-parents it through ext4_dir_dx_reset_parent_inode. One
# that Linux, mke2fs or debugfs made stays unindexed until it outgrows a block
# -- most directories on a disk from Linux -- and re-parenting it rewrites ".."
# in place in its first block, whose metadata_csum tail covers that entry.
# /docs/nested is debugfs's.
new_image ext4_4k
nested_flags="$(dbg_field /docs/nested Flags)"
if (( (nested_flags & 0x1000) == 0 )); then
  ok "/docs/nested is not indexed, as Linux leaves a small directory"
else
  bad "/docs/nested is not indexed, as Linux leaves a small directory" "flags $nested_flags"
fi
op "mv unindexed dir"   mv /docs/nested /empty_dir/nested && ok "move a directory Linux made to another parent"
dotdot="$(debugfs -R "ls -l /empty_dir/nested" "$IMG" 2>/dev/null | awk '$NF == ".." { print $1 }')"
expect_eq "its \"..\" names the new parent" "$(dbg_field /empty_dir Inode)" "$dotdot"

# Renaming a directory where it stands -- renaming a folder in Finder -- moves
# no ".." and changes no link count. The driver added a link to the parent on
# every one ("Inode 2 ref count is 6, should be 5", and 7 after the next).
# Never tested: every directory this suite renamed, it also moved. Both kinds
# of directory, since the two take different paths: ours, indexed from birth,
# and debugfs's.
root_links="$(dbg_field / Links)"
op "mkdir /stay"        mkdir /stay && ok "create a directory to rename in place"
op "mv dir in place"    mv /stay /stayed && ok "rename a directory within its parent"
op "mv dir in place x2" mv /stayed /stay && ok "and back again"
expect_eq "the parent's link count moved by the mkdir only" "$((root_links + 1))" "$(dbg_field / Links)"
op "mv linux dir in place" mv /empty_dir /still_empty && ok "rename a directory Linux made within its parent"
expect_eq "and the parent's link count did not move" "$((root_links + 1))" "$(dbg_field / Links)"

# rename(2): "If oldpath and newpath are existing hard links referring to the
# same file, then rename() does nothing and returns a success status." It
# removed the source and left the destination's name in the directory twice
# ("Duplicate entry 'h2' found").
op "create /h1"         create /h1 && ok "create a file with two names"
op "ln /h1 /h2"         ln /h1 /h2 && ok "second name"
op "mv /h1 /h2"         mv /h1 /h2 && ok "renaming one hard link over the other succeeds"
names="$(debugfs -R "ls -l /" "$IMG" 2>/dev/null | awk '$NF == "h1" || $NF == "h2" { print $NF }' | sort | tr '\n' ' ')"
expect_eq "and does nothing: both names, once each" "h1 h2 " "$names"
op "mv /h1 /h1"         mv /h1 /h1 && ok "renaming a name to itself succeeds"
expect_eq "and the file still has two links" "2" "$(dbg_field /h1 Links)"

# ==================================================================== links ==
echo
echo "links"
new_image ext4_4k

op "create /orig"    create /orig && ok "create link target"
op "write /orig"     write /orig "shared data" && ok "fill link target"
op "ln /orig /hard"  ln /orig /hard && ok "create hard link"

i1=$("$DUMP" "$IMG" stat /orig | awk '/^inode:/{print $2}')
i2=$("$DUMP" "$IMG" stat /hard | awk '/^inode:/{print $2}')
expect_eq "hard link shares the inode" "$i1" "$i2"
expect_eq "link count is 2" "2" "$("$DUMP" "$IMG" stat /orig | awk '/^links:/{print $2}')"

op "rm /hard"        rm /hard && ok "remove one hard link"
expect_eq "link count back to 1" "1" "$("$DUMP" "$IMG" stat /orig | awk '/^links:/{print $2}')"
expect_eq "data survives via remaining link" "shared data" "$("$DUMP" "$IMG" cat /orig)"

op "mkdir /adir"     mkdir /adir && ok "create dir for hard-link check"
op_must_fail "hard link to a directory is refused" "not permitted" ln /adir /baddir

op "symlink short"   symlink /orig /slink && ok "create short symlink (inline)"
LONGTARGET=$(python3 -c "print('/very/long/path/segment'*8)")
op "symlink long"    symlink "$LONGTARGET" /slonglink && ok "create long symlink (block)"

t=$("$DUMP" "$IMG" ls / 2>/dev/null | awk '$0 ~ / \/slink ->/ {print $NF}')
expect_eq "short symlink target" "/orig" "$t"
t2=$(debugfs -R "stat /slonglink" "$IMG" 2>/dev/null | tail -2 | head -1 | tr -d ' ')
[ -n "$t2" ] && ok "long symlink stored in a block" || bad "long symlink stored in a block"

# =================================================================== xattrs ==
echo
echo "extended attributes"
new_image ext4_4k

op "create /x.txt"      create /x.txt && ok "create for xattr"
op "setxattr"           setxattr /x.txt user.colour blue && ok "set an xattr"
"$DUMP" "$IMG" xattr /x.txt 2>/dev/null | grep -q "user.colour" \
  && ok "xattr listed by our reader" || bad "xattr listed by our reader"
debugfs -R "ea_list /x.txt" "$IMG" 2>/dev/null | grep -q "user.colour" \
  && ok "xattr visible to debugfs" || bad "xattr visible to debugfs"

op "rmxattr"            rmxattr /x.txt user.colour && ok "remove an xattr"
if "$DUMP" "$IMG" xattr /x.txt 2>/dev/null | grep -q "user.colour"; then
  bad "xattr actually removed"
else
  ok "xattr actually removed"
fi

# =============================================================== many files ==
echo
echo "directory growth (HTree)"
new_image ext4_4k
op "mkdir /many" mkdir /many && ok "create dir for bulk insert"

# Enough entries to push the directory past a single block and into an index.
BULK_FAIL=0
for i in $(seq 1 60); do
  "$DUMP" "$IMG" create "/many/file_$(printf '%03d' "$i").txt" >/dev/null 2>&1 || BULK_FAIL=1
done
[ "$BULK_FAIL" -eq 0 ] && ok "created 60 entries" || bad "created 60 entries"
fsck_clean "after 60 creates" && ok "fsck clean after bulk insert"

n=$(debugfs -R "ls -l /many" "$IMG" 2>/dev/null | grep -c "file_")
expect_eq "debugfs counts all 60 entries" "60" "$n"

# Remove them all again; the directory must end up genuinely empty.
for i in $(seq 1 60); do
  "$DUMP" "$IMG" rm "/many/file_$(printf '%03d' "$i").txt" >/dev/null 2>&1
done
fsck_clean "after 60 removes" && ok "fsck clean after bulk delete"
op "rm /many" rm /many && ok "directory empty enough to remove"

# ========================================================= space accounting ==
echo
echo "space accounting"
new_image ext4_4k
free_blocks() { "$DUMP" "$IMG" ls 2>/dev/null | sed -n 's|^# \([0-9]*\)/.*|\1|p' | head -1; }
before=$(free_blocks)

op "create /space.bin" create /space.bin && ok "create for space test"
# 200 KB, and it cannot travel as an argument. Linux caps a single argv string
# at 128 KiB (MAX_ARG_STRLEN) where macOS caps only the total, so the argv
# spelling of this passed here for a year and then failed the first time the
# suite ran on the oracle. `put` with the chunk set to the whole file is the
# same single write with the payload arriving from a file.
python3 -c "import sys; sys.stdout.write('Z'*200000)" > "$TMP/big2.bin"
op "write 200KB"       put /space.bin "$TMP/big2.bin" 200000 && ok "write 200 KB"
after=$(free_blocks)
[ "$after" -lt "$before" ] && ok "free blocks decreased ($before -> $after)" \
                           || bad "free blocks decreased" "before=$before after=$after"

op "rm /space.bin"     rm /space.bin && ok "remove large file"
freed=$(free_blocks)
[ "$freed" -ge "$before" ] && ok "blocks returned on delete ($after -> $freed)" \
                           || bad "blocks returned on delete" "before=$before after-delete=$freed"

# ============================================================ structural check ==
#
# `ext4dump check` walks the tree and cross-checks what it says against itself:
# link counts against the number of subdirectories, entries against the inodes
# they name, cached entry types against the inode's own. It is not e2fsck --
# nothing about allocation is visible to it -- but it is exactly the shape of
# damage this driver has produced, so it needs to be right in both directions.

echo ""
echo "structural check"

check_problems() {  # check_problems <image>
  "$DUMP" "$1" check 2>/dev/null | sed -n 's/^problems: *//p'
}

expect_eq "a healthy volume has no structural problems" "0" "$(check_problems "$IMG")"

# And it must be able to say no. A check that only ever reports success is the
# same as no check, and this project has shipped one of those before.
CHK="$TMP/structural.img"
cp "$IMG" "$CHK"
root_links=$(debugfs -R "stat <2>" "$CHK" 2>/dev/null \
             | grep -oE 'Links: [0-9]+' | head -1 | grep -oE '[0-9]+')
if [ -n "$root_links" ]; then
  debugfs -w -R "sif <2> links_count $(( root_links + 3 ))" "$CHK" >/dev/null 2>&1
  problems=$(check_problems "$CHK")
  if [ "${problems:-0}" -ge 1 ]; then
    ok "a wrong directory link count is detected"
  else
    bad "a wrong directory link count is detected" "check reported $problems"
  fi

  detail=$("$DUMP" "$CHK" check 2>/dev/null | sed -n 's/^first: *//p')
  case "$detail" in
    *"link count"*) ok "and the report names what is wrong" ;;
    *)              bad "and the report names what is wrong" "got [$detail]" ;;
  esac
else
  bad "could not read the root link count to corrupt it"
fi

# ================================================== immutable / append-only ==
#
# `chattr +i` and `chattr +a` are how a Linux user says "do not change this".
# A driver that ignores them silently removes a protection the user asked for
# and will not find out until the file is gone, so every mutating entry point
# has to check.
#
# The flags are set with debugfs rather than by mounting under Linux, so this
# stays free of Docker; the differential suite checks that flags set by the
# real `chattr` are the same thing.

echo
echo "immutable and append-only files"
new_image ext4_4k

# OR the bit into whatever the inode already carries -- clobbering the flags
# word would drop EXTENTS and make the file unreadable.
set_inode_flag() {  # set_inode_flag <path> <bit>
  local ino cur
  ino=$("$DUMP" "$IMG" stat "$1" 2>/dev/null | sed -n 's/^inode: *//p')
  cur=$(debugfs -R "stat <$ino>" "$IMG" 2>/dev/null \
        | grep -oE 'Flags: 0x[0-9a-f]+' | head -1 | sed 's/Flags: //')
  [ -n "$ino" ] && [ -n "$cur" ] || return 1
  debugfs -w -R "sif <$ino> flags $(printf '0x%x' $(( cur | $2 )))" "$IMG" >/dev/null 2>&1
}

op "create a file to protect" create /prot.txt
op "give it content"          write /prot.txt "original"
set_inode_flag /prot.txt 0x10 || bad "could not set the immutable flag"
expect_eq "the immutable flag is visible in stat" "immutable" \
  "$("$DUMP" "$IMG" stat /prot.txt 2>/dev/null | sed -n 's/^protected: *//p')"

op_must_fail "an immutable file cannot be written"     "not permitted" write /prot.txt "new"
op_must_fail "an immutable file cannot be truncated"   "not permitted" truncate /prot.txt 1
op_must_fail "an immutable file cannot be removed"     "not permitted" rm /prot.txt
op_must_fail "an immutable file cannot be chmodded"    "not permitted" chmod /prot.txt 600
op_must_fail "an immutable file cannot gain an xattr"  "not permitted" setxattr /prot.txt user.k v
op_must_fail "an immutable file cannot be renamed"     "not permitted" mv /prot.txt /moved.txt
op_must_fail "an immutable file cannot be hard-linked" "not permitted" ln /prot.txt /hard
expect_eq "and its content survived every attempt" "original" \
  "$("$DUMP" "$IMG" cat /prot.txt 2>/dev/null)"

op "create a directory to protect"      mkdir /locked
op "put something in it first"          create /locked/inside.txt
set_inode_flag /locked 0x10 || bad "could not set the immutable flag on a directory"
op_must_fail "an immutable directory takes no new entries" "not permitted" create /locked/new.txt
op_must_fail "an immutable directory loses none"           "not permitted" rm /locked/inside.txt

op "create an append-only file" create /log.txt
op "seed it"                    write /log.txt "line1"
set_inode_flag /log.txt 0x20 || bad "could not set the append-only flag"
expect_eq "the append-only flag is visible in stat" "append-only" \
  "$("$DUMP" "$IMG" stat /log.txt 2>/dev/null | sed -n 's/^protected: *//p')"

op "appending to an append-only file is allowed" append /log.txt "line2" \
  && ok "appending to an append-only file is allowed"
expect_eq "and the append landed" "line1line2" "$("$DUMP" "$IMG" cat /log.txt 2>/dev/null)"

# The rule is "a write that lies wholly inside the file", not "a write that
# starts at end-of-file": through a real mount the buffer cache rewrites whole
# pages, so an append arrives at offset 0 and the stricter rule refuses it. The
# kernel does the enforcement that matters, refusing to open the file for
# anything but O_APPEND once it sees the flag.
op_must_fail "overwriting inside an append-only file is refused" "not permitted" write /log.txt "X"
op_must_fail "truncate is refused even when it would grow"  "not permitted" truncate /log.txt 99
op_must_fail "an append-only file cannot be removed"        "not permitted" rm /log.txt
op_must_fail "an append-only file cannot gain an xattr"     "not permitted" setxattr /log.txt user.k v
op "attribute changes are still allowed" chmod /log.txt 640 \
  && ok "an append-only file can still be chmodded"

# ============================================================ xattrs absent ==
new_image ext4_4k

# Asking a file for an attribute it does not have is the single most common
# xattr call macOS makes -- Finder probes com.apple.FinderInfo on everything it
# touches -- and it has to answer ENOATTR (93). Two bugs made it answer
# otherwise, and between them they stopped Finder copying a file at all:
# lwext4 reported EIO for an inode that had simply never carried an in-body
# attribute, and ENODATA (96) once it had, which is Linux's name for the
# condition and not a number macOS getxattr(2) can return.
echo
echo "extended attributes that are not there"
# The two systems give this one condition two names, and each is the right
# one where it runs: macOS ENOATTR (93), "Attribute not found"; Linux ENODATA
# (96), "No data available". The bug this guards against is answering EIO, or
# answering with the OTHER system's number -- macOS getxattr(2) cannot return
# ENODATA at all, and that is the case that stopped Finder copying files. So
# the accepted spelling is chosen by the platform, not accepted on both: a
# macOS build that answered ENODATA must fail here, and an either-or match
# would have let it through.
case "$(uname -s)" in
  Darwin) XATTR_MISSING_TEXT="Attribute not found" ;;
  *)      XATTR_MISSING_TEXT="No data available" ;;
esac
xattr_missing() {  # xattr_missing <path> <label>
  local out
  out=$("$DUMP" "$IMG" getxattr "$1" user.definitely.missing 2>&1)
  case "$out" in
    *"$XATTR_MISSING_TEXT"*) ok "$2" ;;
    *) bad "$2" "got: $out (wanted '$XATTR_MISSING_TEXT' on $(uname -s))" ;;
  esac
}
op "create a file that has never had an xattr" create /noattr.txt
xattr_missing /noattr.txt "a file with no xattr header answers ENOATTR, not EIO"
op "give it one" setxattr /noattr.txt user.present yes
xattr_missing /noattr.txt "a file that has one answers ENOATTR for a different name"
# Setting the first attribute on such a file used to dereference NULL, once
# the EIO above stopped arriving to trigger header initialisation.
got=$("$DUMP" "$IMG" xattr /noattr.txt 2>/dev/null | grep -c "user.present")
expect_eq "the first xattr on a bare inode is stored, not a crash" "1" "$got"

# ================================================================ csum seed ==
echo
echo "metadata checksum seeds"
# A volume whose UUID was changed after creation keeps the checksum seed it was
# made with, so the seed and the UUID no longer agree. Deriving the seed from
# the UUID -- which is all lwext4 could do before lwext4 change 0012 -- makes
# every checksum written to it wrong, and this is the check that says so:
# without the patch e2fsck reports invalid group descriptor and inode
# checksums here, nine complaints on the first write.
seed_img="$TMP/seed.img"
cp "$FIX/ext4_uuid_changed.img" "$seed_img"
"$DUMP" "$seed_img" mkdir /reseeded >/dev/null 2>&1 || bad "could not write to a UUID-changed volume"
"$DUMP" "$seed_img" create /reseeded/hello.txt >/dev/null 2>&1
"$DUMP" "$seed_img" write /reseeded/hello.txt "stored seed" >/dev/null 2>&1
"$DUMP" "$seed_img" setxattr /reseeded/hello.txt user.seed ok >/dev/null 2>&1
# Enough entries to push the directory into an HTree, whose checksums are
# seeded the same way and are a separate code path.
for i in $(seq 1 60); do "$DUMP" "$seed_img" create "/reseeded/f$i" >/dev/null 2>&1; done

got=$("$DUMP" "$seed_img" cat /reseeded/hello.txt 2>/dev/null)
expect_eq "a UUID-changed volume reads back what we wrote" "stored seed" "$got"
seed_fsck="$(e2fsck -fn "$seed_img" 2>&1)"
if [ $? -eq 0 ]; then
  FSCK_RUNS=$((FSCK_RUNS+1))
  ok "checksums on a UUID-changed volume are seeded correctly"
else
  bad "checksums on a UUID-changed volume are wrong" \
      "$(grep -iE 'checksum' <<<"$seed_fsck" | head -3)"
fi

# ============================================== 4096-byte device blocks ======
# Format, write, and verify with the device presented in 4096-byte blocks --
# the geometry the appex actually sees on modern media. Exercises the block
# callbacks' offset arithmetic and ext4b_format's device-vs-filesystem block
# size gate, which are invisible at the tool's default 512.
echo
echo "4096-byte device blocks"

bs4k_img="$TMP/bs4k.img"
dd if=/dev/zero of="$bs4k_img" bs=1M count=64 2>/dev/null
export EXT4DUMP_DEVICE_BSIZE=4096
if "$DUMP" "$bs4k_img" format 4 4096 BS4K >/dev/null 2>&1; then
  ok "format succeeds on a 4096-byte-block device"
else
  bad "format succeeds on a 4096-byte-block device"
fi
"$DUMP" "$bs4k_img" mkdir /d >/dev/null 2>&1
"$DUMP" "$bs4k_img" create /d/f.txt >/dev/null 2>&1
"$DUMP" "$bs4k_img" write /d/f.txt "four-k native" >/dev/null 2>&1
got=$("$DUMP" "$bs4k_img" cat /d/f.txt 2>/dev/null)
expect_eq "write and read back on 4096-byte device blocks" "four-k native" "$got"
# A filesystem block smaller than the device block cannot exist; the format
# must refuse rather than build a volume it could never address.
if "$DUMP" "$bs4k_img" format 4 1024 TOO_SMALL >/dev/null 2>&1; then
  bad "1024-byte fs blocks on a 4096-byte device are refused"
else
  ok "1024-byte fs blocks on a 4096-byte device are refused"
fi
unset EXT4DUMP_DEVICE_BSIZE
if e2fsck -fn "$bs4k_img" >/dev/null 2>&1; then
  FSCK_RUNS=$((FSCK_RUNS+1))
  ok "e2fsck accepts the 4Kn-built volume"
else
  bad "e2fsck accepts the 4Kn-built volume"
fi

# ================================== checkpoints keep the newest copy ==
# One transaction per operation stacks the checkpoint queue, and these four
# mkdirs journal the same inode-table block in every transaction. The final
# unmount flushes them oldest-first; flushing an older transaction must not
# resurrect its stale copy of that block. It did: the write batch's cache
# sync overwrote the newer transaction's dirty resident with the older
# logged copy, and /d landed on disk as an unallocated inode -- a green
# unmount, a lost directory. (Found on a mounted volume as a root link
# count one short of its subdirectories.)
echo
echo "checkpoint ordering"
ckpt_img="$TMP/ckpt.img"
rm -f "$ckpt_img"; truncate -s 64m "$ckpt_img"
mke2fs -q -F -t ext4 -b 4096 "$ckpt_img"
printf 'mkdir /a\nmkdir /b\nmkdir /c\nmkdir /d\n' > "$TMP/ckpt.ops"
if EXT4B_TXN_BATCH=1 "$DUMP" "$ckpt_img" script "$TMP/ckpt.ops" >/dev/null 2>&1; then
  IMG="$ckpt_img"
  fsck_clean "a checkpointed hot block keeps its newest copy" \
    && ok "a checkpointed hot block keeps its newest copy (4 transactions, one inode-table block)"
else
  bad "checkpoint-ordering script ran" "ext4dump script failed"
fi

# ================== growing a file must not publish old blocks ==
# "Growing leaves a hole, and a hole reads as zeroes" is true only where
# nothing is allocated. Blocks past i_size routinely are: an append asks the
# extent layer for a run of whole blocks, the write fills part of the last
# one, and i_size comes back down to the bytes written -- so the tail of that
# block, and anything the run allocated beyond it, stay mapped holding
# whatever their previous owner left. Moving i_size back up published it.
# Measured before the fix: the deleted file's bytes were readable at 5000..8191.
echo
echo "growing a file"
leak_img="$TMP/grow.img"
rm -f "$leak_img"; dd if=/dev/zero of="$leak_img" bs=1M count=64 2>/dev/null
"$DUMP" "$leak_img" format 4 >/dev/null 2>&1
python3 -c "open('$TMP/pattern.bin','wb').write(b'OLD-OWNER-BYTES-HERE!!!!'*(4*1024*1024//24))"
python3 -c "open('$TMP/short.bin','wb').write(b'C'*5000)"
"$DUMP" "$leak_img" create /old >/dev/null 2>&1
"$DUMP" "$leak_img" put /old "$TMP/pattern.bin" >/dev/null 2>&1
"$DUMP" "$leak_img" rm /old >/dev/null 2>&1
"$DUMP" "$leak_img" create /new >/dev/null 2>&1
"$DUMP" "$leak_img" put /new "$TMP/short.bin" >/dev/null 2>&1
"$DUMP" "$leak_img" truncate /new 8192 >/dev/null 2>&1
"$DUMP" "$leak_img" cat /new > "$TMP/grow_read.bin" 2>/dev/null
if python3 -c "
import sys
d=open('$TMP/grow_read.bin','rb').read()
sys.exit(0 if (len(d)==8192 and b'OLD-OWNER' not in d and set(d[5000:])<={0}) else 1)"; then
  ok "growing a file over allocated blocks reads as zeroes, not old data"
else
  bad "growing a file over allocated blocks reads as zeroes, not old data" \
      "the previous owner's bytes were readable past the old EOF"
fi
IMG="$leak_img"; fsck_clean "after truncate-grow" && ok "e2fsck clean after truncate-grow"

# ============================================================ fresh blocks ==
echo
echo "a block's first contents are its owner's, or zeros"
# The same disclosure as the truncate above, by the three routes a write takes
# to a block that was just allocated. Each returned the block's previous
# owner: a write past the end allocated every block of the gap and wrote to
# none of them (40 KiB of a deleted file, from one four-byte write); a short
# write into a new block left the rest of it as found; and so did a write
# into a hole. The gap is a hole now, and a part-written new block is
# composed with zeros.
stale_img="$TMP/stale.img"
dd if=/dev/zero of="$stale_img" bs=1048576 count=32 2>/dev/null
"$DUMP" "$stale_img" format 4 4096 STALE >/dev/null 2>&1
python3 -c "import sys; sys.stdout.buffer.write(b'SECRET__' * (2 * 1024 * 1024 // 8))" > "$TMP/secret.bin"
"$DUMP" "$stale_img" put /junk "$TMP/secret.bin" >/dev/null 2>&1
"$DUMP" "$stale_img" rm /junk >/dev/null 2>&1
zeros_but() {  # zeros_but <path> <expected size> <text> <offset>: all zeros except text at offset
  "$DUMP" "$stale_img" cat "$1" 2>/dev/null | python3 -c "
import sys
d = sys.stdin.buffer.read(); size = int(sys.argv[1]); text = sys.argv[2].encode(); off = int(sys.argv[3])
want = bytearray(size); want[off:off + len(text)] = text
sys.exit(0 if d == bytes(want) else 1)" "$2" "$3" "$4"
}
"$DUMP" "$stale_img" create /sparse >/dev/null 2>&1
"$DUMP" "$stale_img" write /sparse TAIL 40960 >/dev/null 2>&1
if zeros_but /sparse 40964 TAIL 40960; then
  ok "a write past the end leaves zeros behind it, not a deleted file"
else
  bad "a write past the end leaves zeros behind it, not a deleted file"
fi
alloc=$("$DUMP" "$stale_img" extents /sparse 2>/dev/null | sed -n 's/.*alloc=\([0-9]*\).*/\1/p' | head -1)
expect_eq "and allocates the block it wrote, not the gap" "4096" "$alloc"
"$DUMP" "$stale_img" create /short >/dev/null 2>&1
"$DUMP" "$stale_img" write /short hello >/dev/null 2>&1
"$DUMP" "$stale_img" write /short X 3000 >/dev/null 2>&1
if "$DUMP" "$stale_img" cat /short 2>/dev/null | python3 -c "
import sys
d = sys.stdin.buffer.read()
sys.exit(0 if d == b'hello' + bytes(2995) + b'X' else 1)"; then
  ok "a short write into a new block does not keep the rest of the block"
else
  bad "a short write into a new block does not keep the rest of the block"
fi
"$DUMP" "$stale_img" create /holed >/dev/null 2>&1
"$DUMP" "$stale_img" truncate /holed 100000 >/dev/null 2>&1
"$DUMP" "$stale_img" write /holed DATA 50000 >/dev/null 2>&1
if zeros_but /holed 100000 DATA 50000; then
  ok "a write into a hole fills the rest of its block with zeros"
else
  bad "a write into a hole fills the rest of its block with zeros"
fi
# Filling the hole a sparse write left, and reading across both.
"$DUMP" "$stale_img" write /sparse HEAD 0 >/dev/null 2>&1
if "$DUMP" "$stale_img" cat /sparse 2>/dev/null | python3 -c "
import sys
d = sys.stdin.buffer.read()
sys.exit(0 if d == b'HEAD' + bytes(40956) + b'TAIL' else 1)"; then
  ok "the gap can be written into afterwards"
else
  bad "the gap can be written into afterwards"
fi
IMG="$stale_img"; fsck_clean "after sparse and partial writes" && ok "e2fsck clean after sparse and partial writes"

# Removing what lies beyond a hole. The extent removal looked up the block it
# was to start from and, finding no extent covering it, concluded there was
# nothing to remove -- so a file that BEGINS with a hole (anything written by
# seeking ahead: a download in progress, a disk image) kept every block when
# it was deleted or emptied, and a truncate that landed in a gap between two
# extents kept everything after the gap. Success was reported each time.
alloc_of() { "$DUMP" "$stale_img" extents "$1" 2>/dev/null | sed -n 's/.*alloc=\([0-9]*\).*/\1/p' | head -1; }
free_blocks() { dumpe2fs -h "$stale_img" 2>/dev/null | sed -n 's/^Free blocks: *//p'; }
free_before=$(free_blocks)
printf 'create /lead\nwrite /lead TAIL 8000000\nrm /lead\n' | "$DUMP" "$stale_img" script - >/dev/null 2>&1
expect_eq "deleting a file that starts with a hole gives its blocks back" "$free_before" "$(free_blocks)"
IMG="$stale_img"; fsck_clean "after deleting a file that starts with a hole" && ok "e2fsck clean after deleting a file that starts with a hole"
printf 'create /lead0\nwrite /lead0 TAIL 8000000\ntruncate /lead0 0\n' | "$DUMP" "$stale_img" script - >/dev/null 2>&1
expect_eq "emptying a file that starts with a hole frees its blocks" "0" "$(alloc_of /lead0)"
printf 'create /lead1\nwrite /lead1 TAIL 8000000\ntruncate /lead1 5000\n' | "$DUMP" "$stale_img" script - >/dev/null 2>&1
expect_eq "so does cutting it short inside the hole" "0" "$(alloc_of /lead1)"
printf 'create /gap\nwrite /gap A 0\nwrite /gap B 4000000\nwrite /gap C 8000000\ntruncate /gap 2000000\n' \
  | "$DUMP" "$stale_img" script - >/dev/null 2>&1
expect_eq "a cut between two extents removes everything after the gap" "4096" "$(alloc_of /gap)"
expect_eq "and keeps what came before it" "A" "$("$DUMP" "$stale_img" cat /gap 2>/dev/null | head -c 1)"
IMG="$stale_img"; fsck_clean "after truncating into holes" && ok "e2fsck clean after truncating into holes"
# The same across leaves: enough separate extents that the tree has index
# blocks, cut in the gap after a leaf's last extent, and then deleted.
python3 -c "
print('create /many')
for i in range(0, 1200): print('write /many x %d' % (i * 8192 + 4096))
print('truncate /many %d' % (700 * 8192))" | "$DUMP" "$stale_img" script - >/dev/null 2>&1
# Counted in the bytes that read back: alloc= includes the tree's own blocks.
kept=$("$DUMP" "$stale_img" cat /many 2>/dev/null | tr -d '\0' | wc -c | tr -d ' ')
expect_eq "a cut in a gap of a deep tree keeps exactly what is before it" "700" "$kept"
IMG="$stale_img"; fsck_clean "after cutting a deep sparse tree" && ok "e2fsck clean after cutting a deep sparse tree"
"$DUMP" "$stale_img" rm /many >/dev/null 2>&1
for f in /lead0 /lead1 /gap; do "$DUMP" "$stale_img" rm "$f" >/dev/null 2>&1; done
expect_eq "and deleting it all returns every block" "$free_before" "$(free_blocks)"
IMG="$stale_img"; fsck_clean "after deleting the sparse files" && ok "e2fsck clean after deleting the sparse files"

# ============================================================ shared xattrs ==
echo
echo "an attribute block more than one file points at"
# Linux stores identical attribute sets once: files with the same SELinux
# label or ACL, or copied with their attributes, share one block whose
# h_refcount counts them. Nothing this driver writes is shared, so no suite
# had one -- and each thing it did to one was wrong: deleting a sharer freed
# the block under the others, setting an attribute on one crashed, and
# removing one left both blocks failing their checksums. Built with debugfs,
# as Linux would have left it; e2fsck agrees it is clean before anything runs.
shared_img="$TMP/shared.img"
make_shared() {
  rm -f "$shared_img"; dd if=/dev/zero of="$shared_img" bs=1024 count=4096 2>/dev/null
  mke2fs -q -F -t ext4 -b 1024 -I 128 "$shared_img" >/dev/null 2>&1 || return 1
  local f acl blocks
  for f in a b c; do
    echo "$f" > "$TMP/$f.txt"
    debugfs -w -R "write $TMP/$f.txt $f" "$shared_img" >/dev/null 2>&1
  done
  debugfs -w -R "ea_set /a user.foo bar" "$shared_img" >/dev/null 2>&1
  acl=$(debugfs -R "stat /a" "$shared_img" 2>/dev/null | sed -n 's/.*File ACL: \([0-9]*\).*/\1/p')
  blocks=$(debugfs -R "stat /a" "$shared_img" 2>/dev/null | sed -n 's/.*Blockcount: \([0-9]*\).*/\1/p')
  [ -n "$acl" ] && [ "$acl" != 0 ] || return 1
  for f in b c; do
    debugfs -w -R "sif /$f file_acl $acl" "$shared_img" >/dev/null 2>&1
    debugfs -w -R "sif /$f blocks $blocks" "$shared_img" >/dev/null 2>&1
  done
  # h_refcount 1 -> 3, and the block checksum that covers it, with the
  # project's own stamper.
  python3 - "$ROOT" "$shared_img" "$acl" <<'PYEOF'
import sys, struct
sys.path.insert(0, sys.argv[1] + "/Tests/fuzz")
import ext4_csum as E
img, blk = sys.argv[2], int(sys.argv[3])
d = bytearray(open(img, "rb").read()); L = E.Layout(d); o = blk * L.block_size
E.p32(d, o + 4, 3)
if L.has_metadata_csum:
    E.p32(d, o + 16, 0)
    crc = L.crc.crc32c(L.crc.crc32c(L.csum_seed, struct.pack("<Q", blk)), d[o:o + L.block_size])
    E.p32(d, o + 16, crc)
open(img, "wb").write(d)
PYEOF
  e2fsck -fn "$shared_img" >/dev/null 2>&1
}
if make_shared; then
  ok "three files share one attribute block, and e2fsck calls it clean"
  IMG="$shared_img"
  op "rm a sharer"        rm /a && ok "deleting one of them leaves the block to the others"
  expect_eq "the others still read the attribute" "bar" "$("$DUMP" "$IMG" getxattr /b user.foo 2>/dev/null | tail -1)"
  make_shared; IMG="$shared_img"
  op "setxattr on a sharer" setxattr /b user.foo CHANGED && ok "setting it on one gives that one its own copy"
  expect_eq "the one that changed reads the new value" "CHANGED" "$("$DUMP" "$IMG" getxattr /b user.foo 2>/dev/null | tail -1)"
  expect_eq "and the others keep theirs"               "bar"     "$("$DUMP" "$IMG" getxattr /c user.foo 2>/dev/null | tail -1)"
  make_shared; IMG="$shared_img"
  op "rmxattr on a sharer" rmxattr /c user.foo && ok "removing it from one leaves both blocks sound"
  expect_eq "the others still have it" "bar" "$("$DUMP" "$IMG" getxattr /a user.foo 2>/dev/null | tail -1)"
else
  bad "three files share one attribute block, and e2fsck calls it clean" "the fixture could not be built"
fi

# A replace that cannot be stored must leave what was there. The value moves
# from the inode body to a block when it outgrows the body; when it outgrew
# the block too, the body's copy was removed anyway, and "no space left" also
# meant the attribute was gone. No journal, so nothing rolls the failure back
# and what the call itself left behind is what is read.
keep_img="$TMP/keep.img"
rm -f "$keep_img"; dd if=/dev/zero of="$keep_img" bs=1024 count=4096 2>/dev/null
if mke2fs -q -F -t ext4 -b 1024 -O ^has_journal "$keep_img" >/dev/null 2>&1; then
  IMG="$keep_img"
  op "create for replace" create /f && op "setxattr small" setxattr /f user.a small && ok "an attribute in the inode body"
  op_must_fail "a value no block can hold is refused" "space" setxattr /f user.a "$(python3 -c "import sys; sys.stdout.write('B' * 4000)")"
  expect_eq "and the value it could not replace is still there" "small" "$("$DUMP" "$IMG" getxattr /f user.a 2>/dev/null | tail -1)"
fi

# ============================================================== full width ==
echo
echo "owners and times at their full width"
# ext4's inode grew: sixteen more bits of uid and gid, and for each time
# thirty bits of nanoseconds and two more of seconds. The driver read and
# wrote the 1993 half. uid 100000 read back as 34464, and a chown wrote the
# low half and kept the old high one; a time was 32 unsigned bits of seconds,
# so 1969 read as 2106, and nothing wrote the nanoseconds at all.
new_image ext4_4k
debugfs -w -R "sif /docs/hello.txt uid 100000" "$IMG" >/dev/null 2>&1
debugfs -w -R "sif /docs/hello.txt gid 200000" "$IMG" >/dev/null 2>&1
expect_eq "an owner above 65535 reads back whole" "100000/200000" \
          "$("$DUMP" "$IMG" stat /docs/hello.txt 2>/dev/null | awk '/^uid\/gid:/{print $2}')"
op "chown high"         chown /docs/hello.txt 70000 80000 && ok "chown to an owner above 65535"
expect_eq "debugfs sees the owner it was given" "70000 80000" \
          "$(debugfs -R "stat /docs/hello.txt" "$IMG" 2>/dev/null | sed -n 's/.*User: *\([0-9]*\) *Group: *\([0-9]*\).*/\1 \2/p')"
op "chown low again"    chown /docs/hello.txt 501 20 && ok "and back below it"
expect_eq "the high half does not linger" "501 20" \
          "$(debugfs -R "stat /docs/hello.txt" "$IMG" 2>/dev/null | sed -n 's/.*User: *\([0-9]*\) *Group: *\([0-9]*\).*/\1 \2/p')"
op "utimes ns"          utimes /docs/hello.txt 1700000000 123456789 && ok "a time with nanoseconds"
expect_eq "the nanoseconds are kept" "1700000000.123456789" \
          "$("$DUMP" "$IMG" stat /docs/hello.txt 2>/dev/null | awk '/^mtime:/{print $2}')"
expect_eq "and are on the medium, as ext4 packs them" "0x6553f100:1d6f3454" \
          "$(debugfs -R "stat /docs/hello.txt" "$IMG" 2>/dev/null | sed -n 's/^ *mtime: \(0x[0-9a-f]*:[0-9a-f]*\).*/\1/p')"
expect_eq "a creation time can be set" "1700000000.123456789" \
          "$("$DUMP" "$IMG" stat /docs/hello.txt 2>/dev/null | awk '/^crtime:/{print $2}')"
op "utimes 1969"        utimes /docs/hello.txt -86400 0 && ok "a time before 1970"
expect_eq "reads back before 1970, not in 2106" "-86400.000000000" \
          "$("$DUMP" "$IMG" stat /docs/hello.txt 2>/dev/null | awk '/^mtime:/{print $2}')"
op "utimes 2112"        utimes /docs/hello.txt 4500000000 0 && ok "a time after 2038"
expect_eq "reads back after 2038" "4500000000.000000000" \
          "$("$DUMP" "$IMG" stat /docs/hello.txt 2>/dev/null | awk '/^mtime:/{print $2}')"
expect_eq "with the epoch bits where Linux reads them" "0x0c388d00:00000001" \
          "$(debugfs -R "stat /docs/hello.txt" "$IMG" 2>/dev/null | sed -n 's/^ *mtime: \(0x[0-9a-f]*:[0-9a-f]*\).*/\1/p')"

# ============================================================ ext2/3 holes ==
echo
echo "writing into a hole on ext2 and ext3"
# Files without extents map blocks through indirect blocks, and for those the
# "map this block, allocating if it is a hole" call allocated nothing: it
# returned block 0 and the write failed "I/O error". Truncate a file up and
# write into it, or seek and write -- every such program failed on ext2/3 and
# worked on ext4.
for gen in ext2 ext3; do
  hole_img="$TMP/hole-$gen.img"
  rm -f "$hole_img"; dd if=/dev/zero of="$hole_img" bs=1048576 count=16 2>/dev/null
  mke2fs -q -F -t "$gen" "$hole_img" >/dev/null 2>&1 || continue
  IMG="$hole_img"
  op "$gen create"        create /f && op "$gen truncate up" truncate /f 100000 \
    && op "$gen write in a hole" write /f DATA 50000 && ok "$gen: a write into a hole lands"
  op "$gen sparse write"  write /f TAIL 9000000 && ok "$gen: and one far past the end, through the double-indirect block"
  if "$DUMP" "$IMG" cat /f 2>/dev/null | python3 -c "
import sys
d = sys.stdin.buffer.read()
want = bytearray(9000004); want[50000:50004] = b'DATA'; want[9000000:] = b'TAIL'
sys.exit(0 if d == bytes(want) else 1)"; then
    ok "$gen: the file is zeros but for what was written"
  else
    bad "$gen: the file is zeros but for what was written"
  fi
done

# ============================================================== full volume ==
echo
echo "creating on a volume that has just filled up"
# A create that fails has to leave a volume e2fsck calls clean, and under
# batching -- one transaction for many operations, which is how the mounted
# driver runs and what `script` does here -- a failure is committed with its
# siblings, not rolled back. It left a half-made inode behind ("Deleted
# inode has zero dtime", and a checksum mismatch on ext4), and a failed
# mkdir left its name in the parent.
for gen in ext4 ext3 ext2; do
  full_img="$TMP/full-$gen.img"
  rm -f "$full_img"; dd if=/dev/zero of="$full_img" bs=1048576 count=16 2>/dev/null
  mke2fs -q -F -t "$gen" -N 2048 "$full_img" >/dev/null 2>&1 || continue
  dd if=/dev/urandom of="$TMP/fill.bin" bs=1048576 count=20 2>/dev/null
  "$DUMP" "$full_img" put /fill "$TMP/fill.bin" >/dev/null 2>&1
  { echo "create /x"; echo "mkdir /newdir"
    for i in $(seq 1 300); do echo "create /c$i"; echo "mkdir /d$i"; done; } > "$TMP/full.txt"
  EXT4DUMP_SCRIPT_CONTINUE=1 "$DUMP" "$full_img" script "$TMP/full.txt" > "$TMP/full.out" 2>&1
  refused=$(grep -c 'no space' "$TMP/full.out")
  IMG="$full_img"
  if [ "$refused" -gt 0 ] && fsck_clean "after $refused creates refused for space on $gen"; then
    ok "$gen: $refused creates refused for space, and e2fsck finds nothing left behind"
  elif [ "$refused" -eq 0 ]; then
    bad "$gen: the volume filled" "no create was refused, so the cell tested nothing"
  fi
done
rm -f "$TMP/fill.bin"

# =============================================================== accounting ==
echo
echo "space a truncate must not strand, and the link limit"
# A write of a megabyte or more takes blocks ahead of itself and trims them
# at unmount. Every truncate made the driver forget it had -- including one
# to the size the file already has, which frees nothing: the blocks stayed on
# the file with nobody left to trim them.
acct_img="$TMP/acct.img"
rm -f "$acct_img"; dd if=/dev/zero of="$acct_img" bs=1048576 count=512 2>/dev/null
"$DUMP" "$acct_img" format 4 4096 ACCT >/dev/null 2>&1
dd if=/dev/urandom of="$TMP/r3m.bin" bs=1000 count=3000 2>/dev/null
printf 'put /same %s\ntruncate /same 3000000\n' "$TMP/r3m.bin" > "$TMP/acct.txt"
"$DUMP" "$acct_img" script "$TMP/acct.txt" >/dev/null 2>&1
alloc=$("$DUMP" "$acct_img" extents /same 2>/dev/null | sed -n 's/.*alloc=\([0-9]*\).*/\1/p' | head -1)
expect_eq "a truncate to the same size leaves no blocks past the end" "3002368" "$alloc"
IMG="$acct_img"; fsck_clean "after a same-size truncate" && ok "e2fsck clean after a same-size truncate"

new_image ext4_4k
debugfs -w -R "sif /docs/hello.txt links_count 65000" "$IMG" >/dev/null 2>&1
out=$("$DUMP" "$IMG" ln /docs/hello.txt /one-too-many 2>&1); rc=$?
if [ "$rc" -ne 0 ] && grep -qi "too many links" <<<"$out"; then
  ok "the 65001st link to a file is refused (EMLINK)"
else
  bad "the 65001st link to a file is refused (EMLINK)" "rc=$rc: $(grep -v '^\[core' <<<"$out" | tail -1)"
fi
expect_eq "and the count stays at the limit" "65000" "$(dbg_field /docs/hello.txt Links)"

# ======================================================== rename over open ==
echo
echo "renaming over a file that is still open"
# The atomic save: write a temporary, rename it over the original -- while
# another program has the original open. Unlink has kept such an inode on the
# orphan list until its last close since the orphan work; rename freed it on
# the spot, leaving the descriptor on a freed inode, and then on whichever
# file was created next, since the lowest free inode is the next handed out.
new_image ext4_4k
op "create /orig"       create /orig && op "write /orig" write /orig "old contents" && ok "a file something has open"
op "create /new"        create /new  && op "write /new"  write /new  "new contents" && ok "its replacement"
held=$("$DUMP" "$IMG" stat /orig 2>/dev/null | awk '/^inode:/{print $2}')
out=$("$DUMP" "$IMG" mv-open /new /orig 2>/dev/null)
case "$out" in
  *"replaced inode $held, deferred"*) ok "the replaced inode is held, not freed" ;;
  *) bad "the replaced inode is held, not freed" "$out" ;;
esac
expect_eq "the name reads the new file" "new contents" "$("$DUMP" "$IMG" cat /orig 2>/dev/null)"
expect_eq "the held inode is on the orphan list" "orphan head: $held" "$("$DUMP" "$IMG" orphans 2>/dev/null | head -1)"
# 4 KiB blocks, counted in 512-byte units.
expect_eq "and still has its block" "8" "$(debugfs -R "stat <$held>" "$IMG" 2>/dev/null | sed -n 's/.*Blockcount: \([0-9]*\).*/\1/p')"
cp "$IMG" "$TMP/held.img"
op "release held"       release "$held" && ok "releasing it at last close frees it"
# And if the close never comes -- a crash, a pulled stick -- the next mount
# finds it on the list and finishes the job.
IMG="$TMP/held.img"
op "mount after a crash" create /after && ok "a mount that finds it on the list reclaims it"
expect_eq "the list is empty afterwards" "orphan head: 0" "$("$DUMP" "$IMG" orphans 2>/dev/null | head -1)"

# ============================================================ freed blocks ==
echo
echo "a power cut between a delete and the write that reuses its blocks"
# Delete a file and write another in one batch: the allocator hands the new
# file the old one's blocks at once, and file data goes straight to the
# medium -- before the delete has committed. Cut the power there and the
# journal has no delete to replay: the old file is back, holding the new
# file's data, and e2fsck calls it clean. Every cut, and what counts is the
# old file's contents: whole, or gone.
reuse_base="$TMP/reuse-base.img"
rm -f "$reuse_base"; dd if=/dev/zero of="$reuse_base" bs=1048576 count=32 2>/dev/null
mke2fs -q -F -t ext4 "$reuse_base" >/dev/null 2>&1
python3 -c "
open('$TMP/old.bin', 'wb').write(b'OLD_DATA' * 8192)
open('$TMP/new.bin', 'wb').write(b'NEW_DATA' * 8192)"
"$DUMP" "$reuse_base" put /old "$TMP/old.bin" >/dev/null 2>&1
"$DUMP" "$reuse_base" put /keep "$TMP/old.bin" >/dev/null 2>&1
for shape in "rm /old|put /new $TMP/new.bin" "truncate /keep 0|put /other $TMP/new.bin"; do
  printf '%s\n' "${shape%%|*}" "${shape##*|}" > "$TMP/reuse.txt"
  victim=/old; case "$shape" in truncate*) victim=/keep ;; esac
  foreign=0; kept=0; gone=0; dirty=0
  for cut in $(seq 1 30); do
    cp "$reuse_base" "$TMP/reuse.img"
    EXT4DUMP_FAIL_AFTER=$cut "$DUMP" "$TMP/reuse.img" script "$TMP/reuse.txt" >/dev/null 2>&1
    "$DUMP" "$TMP/reuse.img" label RECOVER >/dev/null 2>&1      # a read-write mount replays
    "$DUMP" "$TMP/reuse.img" cat "$victim" > "$TMP/reuse.out" 2>/dev/null
    if [ ! -s "$TMP/reuse.out" ]; then gone=$((gone+1))
    elif cmp -s "$TMP/reuse.out" "$TMP/old.bin"; then kept=$((kept+1))
    else foreign=$((foreign+1)); fi
    e2fsck -fn "$TMP/reuse.img" >/dev/null 2>&1 || dirty=$((dirty+1))
  done
  if [ "$foreign" -eq 0 ] && [ "$dirty" -eq 0 ] && [ "$kept" -gt 0 ] && [ "$gone" -gt 0 ]; then
    ok "${shape%% *} then write, cut 30 ways: the old file is whole ($kept) or gone ($gone), never someone else's"
  else
    bad "${shape%% *} then write, cut 30 ways: the old file is whole or gone, never someone else's" \
        "$foreign came back holding other data, $dirty e2fsck-dirty, $kept whole, $gone gone"
  fi
done
rm -f "$TMP/reuse.img" "$TMP/reuse.out"

# ============================================================= check budget ==
echo
echo "the pre-mount check has a time budget"
# DiskArbitration runs the structural check before every mount and waits for
# it. The walk reads an inode for every name on the volume, with no limit:
# a disk with a great many files showed nothing in Finder for minutes. With a
# budget it stops, says it stopped, and reports no problem it did not see.
budget_img="$TMP/budget.img"
rm -f "$budget_img"; dd if=/dev/zero of="$budget_img" bs=1048576 count=64 2>/dev/null
"$DUMP" "$budget_img" format 4 4096 BUDGET >/dev/null 2>&1
{ for d in 1 2 3 4; do echo "mkdir /d$d"; for i in $(seq 1 600); do echo "create /d$d/f$i"; done; done; } > "$TMP/budget.txt"
"$DUMP" "$budget_img" script "$TMP/budget.txt" >/dev/null 2>&1
full=$("$DUMP" "$budget_img" check 2>/dev/null)
expect_eq "an unbounded walk sees every file" "2400" "$(awk '/^files:/{print $2}' <<<"$full")"
grep -q '^partial:' <<<"$full" && bad "and is not called partial" || ok "and is not called partial"
# On a medium that answers in 50 us a command, as a stick does at best. On a
# disk image in the page cache the whole walk now takes about a millisecond
# -- checksums stopped costing what they did (lwext4 0097) -- and a 1 ms
# budget sometimes finished it: a cell that measured the machine, not the
# budget.
short=$(EXT4DUMP_IO_LATENCY_US=50 "$DUMP" "$budget_img" check 1 2>/dev/null); rc=$?
if grep -q '^partial:' <<<"$short" && [ "$(awk '/^files:/{print $2}' <<<"$short")" -lt 2400 ]; then
  ok "a walk given one millisecond stops and says so ($(awk '/^files:/{print $2}' <<<"$short") of 2400 files)"
else
  bad "a walk given one millisecond stops and says so" "$(tr '\n' ' ' <<<"$short")"
fi
expect_eq "and invents no problem from what it did not walk" "0" "$(awk '/^problems:/{print $2}' <<<"$short")"

# ========================================================= resumed listing ==
echo
echo "a listing resumed after the directory changed"
# Finder lists a large folder in pieces, each resuming from a cookie: the
# byte offset of the next entry. The offset was read as though an entry
# began there. Change the block in between so one no longer does -- delete
# the entries around it, then create a longer name, which ext4 places in the
# freed space and runs across the old offset -- and the resume read the
# middle of a name as a directory entry.
new_image ext4_4k
for n in alpha bravo charlie delta; do debugfs -w -R "write /etc/hosts /empty_dir/$n" "$IMG" >/dev/null 2>&1; done
cookie=$("$DUMP" "$IMG" readdir /empty_dir 2>/dev/null | awk -F'\t' '$1 == "alpha" { print $3 }')
op "rm alpha"           rm /empty_dir/alpha && op "rm bravo" rm /empty_dir/bravo \
  && op "create a long name" create /empty_dir/a-name-of-twenty-chr && ok "a long name now spans the cookie's offset"
out=$("$DUMP" "$IMG" readdir /empty_dir "$cookie" 2>&1); rc=$?
expect_eq "the resumed listing is the entries after it, read from real entries" \
          "charlie delta " "$(grep -v '^\[core' <<<"$out" | cut -f1 | tr '\n' ' ')"
[ "$rc" -eq 0 ] && ok "and is not an error" || bad "and is not an error" "rc=$rc: $(tail -1 <<<"$out")"
# One created after the cookie, in space that was free, is seen.
op "create after"       create /empty_dir/echo && ok "add an entry after the cookie"
grep -q '^echo' <<<"$("$DUMP" "$IMG" readdir /empty_dir "$cookie" 2>/dev/null)" \
  && ok "the resumed listing sees it" || bad "the resumed listing sees it"

# ==================================================================== report ==
echo
echo "─────────────────────────────────"
printf 'passed: %d   failed: %d   (e2fsck run %d times)\n' "$PASS" "$FAIL" "$FSCK_RUNS"
[ "$FAIL" -eq 0 ] || exit 1
