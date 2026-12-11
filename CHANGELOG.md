# Changelog

All notable changes to this project are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); the project uses
[Semantic Versioning](https://semver.org/). `make release VERSION=x.y.z`
refuses to cut a release whose section is not written here first, and
`make changelog-draft` prints the commits since the last tag under these
headings to be edited into one.

## [Unreleased]

### Added

- **Every ext disk is in the menu**, not only encrypted ones: *mounted*,
  *mounted read-only* with the reason, or *not mounted* with the extension's
  own reason, each with Show in Finder, Eject (which names what is holding a
  busy disk) and What Happened… with a Copy button. `Ext4Mac disks` prints
  the same list.
- **A Linux disk plugged in while the extension is switched off says so**:
  a notification that opens System Settings, and a menu row with the same
  way out. macOS's "not readable" dialog was all anybody got before.
- **ext inside LVM2, read-only.** A whole disk, disk image or LUKS container
  holding an LVM physical volume -- Ubuntu's encrypted install -- mounts the
  logical volume holding ext (with several, the one named `root`, else the
  largest), and names the others. Groups across several disks and striped,
  RAID, mirrored, thin, cached and snapshot volumes are refused by name. A
  physical volume is never formatted over, nor a LUKS container holding one
  whose key is stored on this Mac. A partition typed *Linux LVM* is
  not routed to the extension yet.
- **Clear** in Recent Issues, which also clears Ext4Mac's notifications.
- A persistent **Hide Menu Bar Icon** preference. Hiding the icon keeps the
  background agent running; reopen the running app or use `menu-bar show` to
  restore it. `menu-bar hide` and `menu-bar status` are also available.

### Fixed

- **Deleting or emptying a file that begins with a gap gave no space back.**
  A file written by seeking ahead first -- a download in progress, a disk
  image -- kept every block when it was deleted or truncated, and a truncate
  that landed in a gap inside a file kept everything after it. The space
  stayed lost until a repair on Linux. It is freed now.
- On ext2 and ext3, a write the disk refused could leave a deleted file's
  contents readable inside the file being written. The blocks are taken
  back now. On every format, a write cut short by a disk error no longer
  reports bytes that never landed.
- A damaged file whose block map holds an entry of zero length no longer
  hangs the driver when it is written to. Reading or writing such a file is
  an I/O error now.
- A damaged journal whose records lead back round on themselves no longer
  hangs the driver when the disk is mounted for writing. Replaying it now
  ends after one pass over the journal.
- A disk whose journal is shorter than Linux's minimum (1024 blocks) is
  replayed and then refused for writing, as Linux refuses it; it can still
  be mounted read-only. Writing through one could report that a change had
  failed and make it anyway. Formatting with such a journal is refused.
- A damaged disk on which two of the bitmaps and inode tables share a block
  mounts read-only, with a message that names them. It used to mount
  read-write, and a write could then crash the driver or damage the disk
  further.
- A disk that fails a read while a file is deleted, truncated or replaced
  no longer loses the space. The error was dropped -- the operation said it
  had succeeded and the blocks stayed marked in use until a repair. Now the
  space is either freed or left on the orphan list for the next mount to
  free, and a truncate that cannot finish says so.
- A folder moved to another folder while the disk failed a read could end
  up in both. The move now reads what it needs before changing anything,
  and puts back what it had changed if a later step fails.
- **A volume this driver can only read did not mount when plugged in.**
  Volumes with quotas, project quotas or fs-verity -- which mount read-only
  -- gave "no mountable file systems" and the "not readable" dialog; only
  `mount -F` from a terminal worked. They mount by themselves, read-only.
- Unlocking an encrypted disk from the menu showed nothing between the key
  being derived and the volume appearing, said nothing on success, and
  reported a failed mount as a DiskArbitration status code. The progress
  window stays up through the mount, the volume opens in Finder, and a
  failure gives the extension's own reason and advice.
- Clicking a notification did nothing; a locked disk's now opens the
  passphrase prompt, any other the full record. Recent Issues shows each
  event in words, and opens it.
- Moving a directory into another directory corrupted the volume when that
  directory was not htree-indexed -- the usual case for one Linux made:
  its ".." was rewritten without its block's metadata checksum, so e2fsck
  reported "directory passes checks but fails checksum" and the Linux
  kernel refused to read the directory (`EBADMSG`).
- Renaming a folder where it stands added a link to its parent that nothing
  accounted for, every time (`e2fsck`: "Inode 2 ref count is 6, should be
  5"). Renaming one hard link over another to the same file removed one name
  and left the other in the directory twice.
- **A write longer than the space preallocated for it corrupted the file.**
  The blocks past the preallocation were written over the file's first
  blocks, and their own place was left a hole; `e2fsck` called the result
  clean. A Finder copy preallocates every file, so on a nearly full volume --
  where the preallocation comes back short -- this was a copy that reads back
  wrong.
- A write past the end of a file, a short write into a new block, and a write
  into a hole could each read back another, deleted file's contents. The gap
  before a sparse write is now a hole, and a new block is zeroed around what
  is written to it.
- Extended attributes longer than 512 bytes read back cut to 512 through a
  mounted volume, with no error: download origins, Finder comments, custom
  icons. The largest file was also reported as 2 TiB where 16 TiB is allowed.
- On volumes from Linux whose files share an attribute block (the same
  SELinux label or ACL): deleting one file freed the block under the others,
  setting an attribute on one crashed the driver, and removing one left both
  blocks failing their checksums (lwext4 0092).
- Replacing an attribute with a value too large to store failed and deleted
  the value that was there (lwext4 0093).
- Volumes whose superblock or group descriptors are damaged in ways the
  Linux kernel refuses were mounted read-write: a block count with a high
  half on a volume without `64bit`, and descriptors that put a bitmap or the
  inode table outside the volume. Both are refused by name now, and a
  descriptor that points at the superblock mounts read-only.
- With a damaged bitmap, a new directory could be given a reserved inode or
  have its first block written over the superblock; an extent mapping to
  block 0 aborted the driver; reading an attribute name that began with
  `system.posix_acl_access` could crash it (lwext4 0088 to 0091).
- The menu-bar agent crashed after every unlock from its menu, as the key
  derivation finished.
- Quitting Ext4Mac took twenty seconds, and left the Setup Assistant's sample
  volume attached.
- `Ext4Mac status`, `last-error` and `events` could block for ever, printing
  nothing, when macOS held the read of the extension's records behind a
  permission prompt. They give up after five seconds and say why.
- Notifications were not shown while Ext4Mac was the frontmost app.
- The Setup Assistant's limits on `diskutil` and `hdiutil` never took effect,
  so a stuck eject left it on "Ejecting…".
- `make uninstall` cut a mount point at its first space and removed the app
  from under the running agent.
- **A power cut after deleting a file and writing another could bring the
  deleted file back holding the new file's data.** Blocks freed by a delete
  or a truncate were reused, and written to, before the delete had been
  committed to the journal. The driver now commits first (lwext4 0095).
- A file replaced by a rename while another program had it open -- the way
  most applications save -- lost its inode at once; the open program then
  read and wrote whichever file was created next. The replaced file is now
  kept until it is closed, and every removed file until macOS lets go of it.
- On ext2 and ext3 volumes, writing into a hole (truncate a file up and
  write into it, or seek past the end) failed with an I/O error (lwext4
  0094).
- Owners above 65535 read back as a different user, and `chown` wrote half
  the number. Dates before 1970 and after 2038 read back wrong; times lost
  their nanoseconds, so `rsync` re-sent every file on every run; a copied
  file's creation date was the moment of the copy.
- A create or `mkdir` refused because the volume was full could leave a
  half-made inode or a name pointing at nothing, for `e2fsck` to find.
- Saving a file at the size it already had could leave megabytes allocated
  past its end until `e2fsck`; a 65001st hard link was allowed.
- Plugging in a disk with a great many files showed nothing in Finder for
  minutes: the check macOS runs before every mount walked the whole tree. It
  now stops after five seconds and says the walk was partial.
- `Ext4Mac last-error` told the owner of a healthy but unsupported disk to
  run `e2fsck`, and gave no advice for a failed mount or eject. The advice
  follows the reason, and an old record says how old it is.
- "Quit and Reopen from Applications" quit and reopened nothing; the Setup
  Assistant's buttons could be clicked twice while working, attaching the
  sample volume twice.
- An unlocked encrypted disk whose filesystem has a label disappeared from
  the menu after a replug, taking Forget Key with it. A failed unlock no
  longer deletes the header it needs to try again, and `Ext4Mac forget
  disk4` finds the disk's key.
- Clicking away from the Setup Assistant's menu-bar tour left the menu armed
  to jump the assistant forward the next time it was opened.


### Changed

- File data takes one path through the driver. Where a write lands --
  overwrite, preallocated space, a hole, past the end -- is decided by one
  mapping step that takes the block number, instead of four branches tied
  together by a count derived from the file size; three bugs this year lived
  in that coupling. Every new block on an extent file is allocated unwritten
  and marked written only after its data is on the medium, so a write that
  fails halfway never leaves another file's old bytes readable.
- Large copies onto an ext4 volume are several times faster and cost the
  driver a twentieth of the CPU they did. Checksumming the allocation
  bitmaps -- recomputed whole for every block allocated -- was 88% of it,
  one byte at a time; it now uses the CPU's CRC32C instruction. Four writers
  on a disk image went from ~95 MiB/s to 540–810 MiB/s.
- Finder answers faster during a large copy onto an ext4 volume. Lookups,
  listings and attribute reads no longer queue behind file data already
  waiting for the core, and the bulk calls they still wait behind are short.
  Measured on a disk image with four writers: p99 lookup latency went from
  245–270 ms to 7–11 ms, and the median from ~75 ms to under 2 ms.
- The Setup Assistant opens on the step that needs attention for anyone
  who has finished it before -- an update that lost the approval opens on
  the approval step. ⌘Q in it asks whether to close the window or quit
  Ext4Mac, which stops it watching for disks. A copy run from the disk
  image or from where it was downloaded is told to move to Applications
  instead of being shown a hidden system path. The checklist marks each
  step with a symbol and a spoken state, not by colour alone.
- `Ext4Mac <command> --help` describes that command; `Ext4Mac status` exits
  0 only when the extension is enabled; a wrong command line exits 2 for
  every command. `Ext4Mac setup` run from Terminal opens the assistant in
  its own menu-bar agent instead of turning the terminal into one, and
  `unlock` says how to mount the disk it just unlocked.
- The passphrase prompt names the drive by its model and size, and says the
  key is kept in the keychain until Forget Key.
- A wrong passphrase offers Try Again. While the extension is not switched
  on, the menu says ext4 disks will not mount and carries the item that opens
  System Settings. Opening the app while it is already running opens the
  Setup Assistant.
- The nightly no longer counts libFuzzer's slow-unit reports as findings, and
  keeps its artifacts ninety days.

## [0.2.0] - 2026-09-30

A first run that sets itself up, Disk Utility erasing a physical disk as
ext4, and eight fixes in the filesystem core, most of them for damaged
volumes. The core is now this project's own fork of lwext4, kept in this
repository.

**Upgrading from 0.1.0.** macOS 26 is now required. Replace the app and open
it; expect macOS to ask for the extension's approval again, and the Setup
Assistant opens at that step by itself. If you added ext4 to Disk Utility
with 0.1.0, the assistant offers "Update Disk Utility Support…": the old copy
cannot erase a physical disk.

### Added
- **The licences travel with the app.** `LICENSE` and a new
  `THIRD_PARTY_NOTICES.md` -- every copyright notice and licence of the code
  this project did not write: lwext4's BSD and GPL files, the RSA MD4 notice,
  Argon2 and BLAKE2 -- ship inside the app's Resources and in the DMG, and the
  About panel names the app's licence. Changes this project makes to lwext4
  keep each file's own licence.
- **A Setup Assistant.** The first launch now opens one window that walks the
  whole install: approve the extension, start at login, allow notifications,
  add ext2/3/4 to Disk Utility with the standard administrator prompt, mount a
  sample ext4 volume that ships inside the app, and a short tour of the
  menu-bar icon. Reopen it from the menu, or with `Ext4Mac setup`. While it
  is open the app has a Dock tile and a place in ⌘-Tab, so a window you
  clicked away from can be found again.
- `Ext4Mac setup --check [--json]` prints the same checklist without a window
  and exits 1 when something is missing, so a script can ask.
- `Ext4Mac selftest --mount` mounts the bundled sample volume, reads a file
  back through the driver and ejects it — the install proven end to end.
- An application icon: a dark tile carrying the word `ext4`, drawn at three
  levels of detail so it stays legible down to 16 px.
- Closing the Setup Assistant before it is finished asks first, naming the
  steps not seen yet, anything still missing, and a sample volume that would
  be ejected. It stays quiet for skipped steps, warnings, the last screen, and
  a setup already completed.

### Changed
- **macOS 26 or later is required.** The app used to declare 15.4, where it
  had never been built or tested; FSKit's interface changed between the 15.x
  SDK and 26, and this driver is written against 26.
- `make validate` runs the mounted data suite as stage 13: a file written
  through a real FSKit mount must read back byte for byte. It is the suite
  that found the preallocated-tail corruption, and until now it ran only by
  hand.
- A failed nightly fuzz run opens a GitHub issue, and the next green one
  closes it. The campaign's corpus is distilled after every run and kept
  within a size budget, instead of growing until it filled the project's
  cache.
- The first run is no longer three NSAlerts. They fired before the menu-bar
  icon existed, gave "registered but not approved" and "not registered at all"
  the same sentence, and stopped watching for the approval after two minutes
  in silence.
- The menu header asks FSKit what it thinks of the module when the menu opens,
  instead of checking that a file exists in /Applications — a bundle sitting
  there unapproved used to report itself as installed and ready.
- `Ext4Mac setup` hands the request to the agent that is already running
  instead of starting a second one, which would have been a second identical
  menu-bar icon watching the same disks. The window also opens on the display
  the pointer is on, rather than wherever `center()` decided.
- **lwext4 is an in-tree fork, not a submodule plus 79 patch files.**
  `Core/lwext4` is tracked source ([FORK.md](Core/lwext4/FORK.md)); its
  history is upstream `58bcf89a` as imported, then one commit per former
  patch with its original reason, author and date. Every change and why is in
  [docs/lwext4-changes.md](docs/lwext4-changes.md), and `make lwext4-diff`
  shows the difference from upstream. `make patch`, `check-patches`,
  `repatch`, `unpatch` and `ALLOW_UNAPPLIED_PATCHES` are gone; a clone needs
  no `git submodule` step, and a GitHub source archive is now the complete
  source. Build numbers (the commit count) jump by 86 here.
  Upgrading an existing checkout: `make check-patches` must be green first,
  then `git submodule deinit -f Core/lwext4` before pulling.

### Fixed
- **Files created on a volume with a damaged superblock field were
  themselves damaged.** The superblock says how much extra space each new
  inode reserves; when that number was not a multiple of four, every file
  created there was one e2fsck reports as invalid, its extended attributes
  at a misaligned address. New files on such a volume now reserve none, and
  their attributes go to a separate block (lwext4 0087; hostile fixture
  0027).
- **Setting an extended attribute on a damaged file read memory at the
  wrong alignment.** A file's in-inode attributes start at an offset its
  inode stores; when that offset was not a multiple of four, every read of
  them was misaligned, and setting one wrote into a place no other ext4 tool
  looks. Linux refuses such a file outright. Those attributes are now treated
  as damaged: a listing skips them, and reading or setting one fails with an
  I/O error (lwext4 0086; hostile fixture 0026). Found by the nightly fuzzer.
- **Creating a file on a damaged volume could read past a buffer.** A
  block-allocation goal taken from a corrupt volume could lie beyond its end,
  and the search for a free block then ran off the bitmap. The goal is now
  checked against the volume first, as Linux does (lwext4 0085; hostile
  fixture 0025). Found by the fuzzer in CI.
- **Mounting a volume through the device that just formatted it no longer
  crashes the core.** Formatting left the device bound to a block cache that
  lived on the formatter's stack, so the mount after it read memory that was
  gone. The extension was never affected — it reopens the device after a
  format — but the core's own contract says the sequence works (lwext4 0084).
- **A directory block that fails its checksum is no longer rewritten.**
  Writing to it used to stamp a fresh checksum over the damage, which then
  looked valid to e2fsck. Creating, renaming into or deleting from such a
  block now fails with an I/O error; reading it still works. A volume that
  hits this needs `e2fsck` (lwext4 0083).
- **A damaged directory no longer takes new names.** A directory block the
  driver could not read was treated as "no room here" or "no such name", so a
  create, link or rename went ahead and added an entry whose uniqueness
  nobody had checked. Those now fail with an I/O error, and so does a lookup
  that meets the damage, as Linux does (lwext4 0082).
- **Creating a file in a damaged directory could read past a buffer.** A
  directory block whose entries ended a few bytes short of the block's end
  sent the insert walk reading an entry length from outside the block. The
  walk now checks that a whole entry header fits before reading it (lwext4
  0081; hostile fixture 0023). Found by the nightly fuzzer.
- **A volume mounted after another one could refuse every new file.** The
  driver reuses one slot for every mount it makes, and a volume inherited
  the previous volume's inode-allocator position: when the earlier volume was
  bigger, an empty one mounted after it by the same extension process
  answered its very first new file with "disk full". Each mount now starts
  from nothing. Found by the nightly fuzzer, whose inputs share a process the
  same way (lwext4 0080).
- **Disk Utility can erase a physical disk as ext4.** It failed with "File
  system formatter failed (-69832)" for every real disk: the `.fs` bundle's
  wrapper re-dispatched the work to the logged-in user, who cannot open a
  device node that belongs to root, so the open failed before this driver was
  asked. The wrapper now keeps the privileges macOS gives it. First Aid on an
  ext4 volume had the same bug and is fixed with it. A copy installed before
  this fix is recognised: the Setup Assistant warns that it is outdated and
  offers to update it, and `sudo make install-diskutil` does the same from a
  checkout.
- The app no longer records the Setup Assistant as completed just because the
  extension is enabled. That key was written at launch for every working
  install, so the app believed people had finished a window they had never
  opened — and closing it halfway through therefore asked nothing.
- Building from source: an interrupted build no longer leaves an empty
  extension that `make` then treats as finished, and changing the compiler
  flags rebuilds everything they compile.

## [0.1.0] - 2026-09-05

The first release. Everything below is in it.

### Added
- Reads and writes ext2, ext3 and ext4 through a real FSKit mount, with
  automatic mounting on attach.
- Journal replay on read-write mount; refusal to write over an unreplayed log.
- LUKS1 and LUKS2 containers (aes-xts-plain64; PBKDF2 and Argon2), unlocked
  from the menu bar or `Ext4Mac unlock`, keys kept in the login keychain.
- Formatting (`newfs_ext4`) and a mountability check.
- Crash-consistency, reordered-write, differential-vs-Linux, replay-speed and
  mounted-driver suites; the pull test on real hardware.
- Continuous integration on GitHub Actions: the offline suites on macOS 26, the
  same core under AddressSanitizer and UBSan, a five-minute fuzz smoke with a
  coverage gate, and the five oracle suites judged by the Linux kernel's own
  ext4 on an Ubuntu runner.
- In-process libFuzzer harness with a structure-aware mutator and checksum
  stamper; a mutation campaign that runs inside `make validate`; 22
  hostile fixtures, one per finding, each proven red before its fix; a
  twenty-round soak with fuzzing between rounds, and a hardware
  re-verification on a real USB stick, both recorded in the docs.
- `Ext4Mac last-error` and `Ext4Mac events`: the extension records why it
  refused, degraded, locked or could not mount a volume, and the app reads it
  back with advice. The menu-bar agent turns a new record into a
  notification and keeps the last ten under "Recent Issues"; `Ext4Mac status`
  lists every volume with something to report.
- `make help`.
- `Ext4Mac forget --all`, which lists what it would forget and requires
  `--yes`; `forget` verifies removal and says which store it cleared.
- `Ext4Mac selftest`: is key material locked into memory on this machine.
- `docs/ENVELOPE.md`: the operating envelope, with its feature table diffed
  against the shim's on every run.
- `VERSION`, this changelog, and `make release`.

### Changed
- Key schedules and derived keys are `mlock`ed; a refused lock is reported,
  not failed on.
- `bigalloc` volumes are refused by name rather than mounted read-only: lwext4
  has no cluster concept and over-read at mount.
- The tools build and run on Linux (OpenSSL backend for the crypto).

### Fixed
- Twelve memory-safety and logic bugs in the vendored lwext4 found by fuzzing,
  five more found by CI's first runs, and one by the soak, as patches 0062
  through 0079 -- the last an xattr list that put every second entry on a
  misaligned address on any healthy volume with two attributes on one file.
- Listed extended-attribute names carried the on-disk `user.` namespace
  (`user.com.apple.provenance`), so a file copied off a volume came home with
  its metadata renamed; names are now the ones macOS set.
- `Ext4Mac last-error <disk>` finds a record keyed by the volume's UUID --
  what a pulled stick leaves -- by the disk name a person types.
- A superblock whose inode count is not block groups x inodes per group is
  refused at probe, in either direction -- the Linux kernel's own rule. Too
  few underflowed the last group's count and the first create read past a
  one-block bitmap; too many made a read-only walk take 52 seconds.
- A volume this driver declined could not be ejected until the idle probe
  process exited: the declined resource was kept, and with it the device.
- A read-only "degraded" record was written for every normal mount of a
  dirty volume, because fskitd loads each volume read-only once before
  mounting it; the record is now written only when the mount activates.
- The release pipeline: a Keychain-exported .p12 (legacy RC2 encryption) is
  accepted, `security import` is told the format, and the app signs when it
  has no entitlements on macOS's bash 3.2.
- An infinite loop in the inode allocator on a group whose descriptor and
  bitmap disagree; a use-after-free in the journal's block records after an
  aborted transaction; the read-only mount of a dirty journal now says so at
  the error level.
