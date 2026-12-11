# Status

What works, what does not yet, and where the evidence is. The engineering
record behind every claim here — the investigations, the incidents, the
measurements — lives in [the notebook](notebook/README.md); this page is the
summary. What the driver will and will not mount is [ENVELOPE.md](ENVELOPE.md),
which is checked against the code on every test run.

Last updated 2026-09-07: the Setup Assistant, and erasing a physical disk
as ext4 from Disk Utility.

| phase | state |
|---|---|
| pipeline and packaging | complete — signed, installed, loads, mounts |
| read-only ext2/3/4 | complete |
| write path | complete, on real mounts; every write `e2fsck`-clean, every journal replayed by the Linux kernel |
| kernel-offloaded I/O | **disabled** by design — see gaps |
| correctness harness | complete: image suites, crash consistency, reordered writes, differential vs Linux, replay speed, fuzzing, mounted driver |
| encrypted volumes | complete: LUKS1 and LUKS2, unlock from the menu bar or the command line |
| first run | complete: a Setup Assistant walks approval, login item, notifications, Disk Utility and a bundled sample volume, then points at the menu-bar icon |
| distribution | complete: **v0.1.0 published 2026-09-06** — signed, notarized and stapled DMG on the Releases page, cut by `make release` and the release workflow |

## What works today

- **ext2, ext3 and ext4 mount, read and write** through a real FSKit mount:
  nested directories, multi-MB files, `cp`, symlinks, hard links, rename,
  `rm`, `rmdir`, extended attributes, preallocation, a clean unmount that
  closes the journal. Volumes written entirely on macOS read back
  byte-for-byte on the Linux kernel with nothing in its log.
- **Journals are replayed** before any read-write mount, and an unreplayed
  log is never written over. A read-only mount does not replay and says so.
- **Auto-mount:** plug a disk in and it appears in Finder under its own label.
- **LUKS1 and LUKS2** (`aes-xts-plain64`; PBKDF2, Argon2id, Argon2i; both
  header copies; every key slot) unlock from the menu-bar agent or
  `Ext4Mac unlock`; the passphrase never enters the sandboxed extension.
- **LVM2, read-only:** ext in a linear logical volume of a volume group on
  one physical volume — a whole disk, a disk image, or inside LUKS, which is
  Ubuntu's encrypted install. One volume is presented (the only one holding
  ext Ext4Mac can read; else `root`; else the largest) and the others are
  named in its record. Everything else LVM can do is refused by name. The
  committed fixtures are byte-compared with what Linux reads, offline and on
  CI's Linux job; one real disk (an Xubuntu encrypted install, LUKS1) has
  mounted through FSKit, 2026-12-08.
  [What is read and what is not.](ENVELOPE.md#lvm-logical-volumes)
- **Formatting** with `newfs_fskit -t ext4|ext3|ext2`, and from Disk Utility's
  Erase menu after `sudo make install-diskutil` — disk images and physical
  disks alike, with nothing to authorise and no device node to chown. That last
  part only became true on 2026-09-07; the wrapper used to hand the work to the
  logged-in user, who cannot open a disk that belongs to root.
  [Why.](notebook/disk-utility-and-newfs.md)
- **A first run that explains itself.** One window: approve the extension (with
  the two failure modes told apart), start at login, allow notifications, add
  Disk Utility support, mount a sample ext4 volume that ships inside the app,
  and a short tour of the menu-bar icon. `Ext4Mac setup --check` prints the same
  checklist for a script; `Ext4Mac selftest --mount` proves the install end to
  end.
- **Open-unlink** puts a deleted-but-open inode on ext4's orphan list, so a
  crash in that window is recoverable by the next mount.
- **`chattr +i` / `+a`** are honoured and shown to macOS as `uchg` / `uappnd`.
- **When a volume will not mount, the extension writes down why** and
  `Ext4Mac last-error` reads it back with advice; the agent raises a
  notification. "The disk was not readable" is no longer the only sentence.
- **Performance:** 62.7 MB/s sequential write on a real mount; 400 small
  files in 1.3 s.

The full table of supported, refused and read-only features, and every
measured limit, is in [ENVELOPE.md](ENVELOPE.md).

## Known gaps

- **Kernel-offloaded I/O is off.** Conforming to
  `FSVolumeKernelOffloadedIOOperations` makes FSKit route writes through
  `blockmapFile` even for files that report `inhibitKernelOffloadedIO`, and a
  write blockmap must allocate and journal before returning, with no way to
  undo it if the kernel then fails the I/O. All I/O goes through
  `FSVolume.ReadWriteOperations` — every byte is copied through the
  extension. The code is kept as `Ext4Volume+KernelIO.swift.disabled`.
- **No write barrier.** FSKit's `metadataFlush` fails with `EIO` here and the
  device-level `DKIOCSYNCHRONIZE` is denied to the sandbox, so the journal's
  ordering guarantee stops at the drive's cache. Measured, twice: the current
  direct write path survived twenty mid-write pulls across five drives with
  nothing for `e2fsck` to fix, which is why the privileged barrier daemon was
  retired. It remains an observation about this macOS, not a guarantee.
  [The whole story.](notebook/write-ordering-and-the-barrier.md)
- **Mount options arrive at `activate`**, after the volume is opened and a
  dirty journal replayed, so an option cannot change how it was opened. The
  one that matters, `-o ro`, does not need to: FSKit reports the resource as
  non-writable and the load already acts on that.
- **A notification when a locked volume appears** needs the menu-bar agent
  running; without it the event is recorded and `Ext4Mac status` shows it,
  but nothing pops up.
- **LUKS**: detached headers and ciphers other than `aes-xts-plain64` are
  refused by name; reading a header from media the user does not own
  (`root:operator` device nodes) is untested against a physical stick.
- **LVM is read-only, and one volume per disk.** No write path, no journal
  replay inside a logical volume, no way to choose a volume other than the
  rule's. Multi-disk volume groups and every segment type but linear are
  refused. A physical volume in a partition typed *Linux LVM* is not routed
  to the extension at all: that needs a new `FSMediaTypes` entry, which costs
  every user a re-approval.
- **Refused ext4 features:** `bigalloc`, `inline_data`, `meta_bg`, `casefold`,
  `large_dir`, `ea_inode`, fscrypt, compression and external journals, each
  with a message that names it. `quota`, `project` and `verity` mount
  read-only.
- **Apple Silicon only**; no Intel or universal build.

## How it is tested

The oracle is never this driver. `make validate` runs 33 stages unattended
in about twelve minutes: every read against `debugfs`, `e2fsck` after every
write, crash cuts and reordered writes replayed by the Linux kernel, both
directions of a differential round trip, LUKS containers judged by real
`cryptsetup`, a mutation campaign and 36 hostile fixtures, and — with the
extension approved — the live mount: crash snapshots by `SIGSTOP`, kill
recovery with a timed remount, encrypted volumes, newfs, user-visible
events. CI runs the offline set on macOS, the sanitizer build, a fuzz smoke
with a coverage gate, and the oracle suites on Ubuntu; a nightly fuzzes for
an hour each way. The stage table is in the [README](../README.md#how-it-is-tested);
how each suite came to exist is in the notebook.

## The record

| what | latest | where |
|---|---|---|
| full validation | 2026-09-07: **32 stages green, 697 s**, on `8c8a930` — two of the stages are new (the setup assistant, Disk Utility) | `make validate` |
| soak | 2026-09-05: **20** clean rounds of the full set with 10 min of fuzzing each way between rounds, on `ba71e40`; the three attempts before it each stopped on a finding, fixed red-first | [notebook/soak.md](notebook/soak.md) |
| pull test | twenty mid-write pulls across five drives, USB-2 sticks to an NVMe SSD behind a bridge; every one `e2fsck`-clean, no synced file lost | [the five-drive verdict](notebook/write-ordering-and-the-barrier.md#the-barrier-daemon-is-retired-a-five-drive-verdict) |
| Disk Utility on hardware | 2026-09-07: a 256 GB stick erased as ext4 from Disk Utility's GUI with no terminal and nothing chowned — the first time that has worked. The failure, the measurement that located it and the fix are in [HARDWARE §5](HARDWARE.md#5-sessions) | `make test-diskutil` |
| hardware loop | 2026-09-05 on `7bd5746`, a 256 GB USB stick: every rung green — 2,032-file copy byte-exact after a cold replug, e2fsck clean, kill-recovery 18/18 with 1 s remounts, three pulls with no synced file lost; two findings fixed red-first on the day | [HARDWARE.md §5](HARDWARE.md#5-sessions) |
| fuzzing | 36 hostile fixtures, one per finding; the latest six 2026-11-25, from the nightly's November -- a block count with a high half and no `64bit`, a group descriptor pointing past the volume (both refused at the probe now), and what they had been reaching: reserved inodes and the superblock's block handed out, an extent mapped to block 0, a POSIX ACL attribute with a name (lwext4 0088 to 0091). Before them two on 2026-10-01, the nightly soak's attribute area off a 4-byte boundary (lwext4 0086) and the superblock that asked new inodes for one (0087), and before them three on 2026-09-30: the nightly's short directory tail (0081), directory blocks that fail their checksums (0083), and the CI smoke's allocation goal past the volume (0085) | `Tests/fixtures/hostile/MANIFEST` |
| bugs found in lwext4 | 95 recorded changes, each with its reason | [lwext4-changes.md](lwext4-changes.md) |

The counts on this page are checked against the tree by
`Tests/run_docs_tests.sh` where they can be, and dated where they cannot.

## The notebook

Dated, in the order the work happened, content untouched. Start with
[write ordering and the barrier](notebook/write-ordering-and-the-barrier.md)
if you want to know what this driver can and cannot promise, and with
[the pre-hardware hardening pass](notebook/pre-hardware-hardening-pass.md)
for how the fuzzing and error-injection work began. The full index with
one line per entry is [notebook/README.md](notebook/README.md).
