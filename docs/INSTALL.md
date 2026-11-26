# Installing Ext4Mac

For people who want to plug in a Linux disk and have it mount. If you are
building from source, the README's *Building from source* section and
[SIGNING.md](SIGNING.md) are for you; come back here for the approval step,
which is the same either way.

## 1. Install

Download `Ext4Mac-x.y.z.dmg` from the
[Releases page](https://github.com/h3ct0r/open_ext4_for_mac/releases), open
it, and drag **Ext4Mac** into `/Applications`. It must live in
`/Applications`: macOS discovers filesystem extensions through an installed
application bundle, and one run from `~/Downloads` is not installed.

<!-- screenshot: docs/images/install-dmg.png -->

## 2. Open it once, and let the Setup Assistant do the rest

Open Ext4Mac. It has no window of its own — it lives in the menu bar as a
small drive icon — and on first launch the **Setup Assistant** appears and
walks the whole thing:

<!-- screenshot: docs/images/setup-assistant.png -->

| step | what it does |
|---|---|
| Approve the extension | opens the right pane and then watches for the switch, telling you when it lands |
| Keep it working after a restart | starts Ext4Mac at login, which is what keeps the extension registered |
| Let Ext4Mac tell you things | notification permission, so a locked or refused volume is reported when it happens |
| Disk Utility (optional) | adds ext2/3/4 to the Erase menu, with the standard administrator prompt. See the note below on what it can and cannot erase |
| Try it on a real volume | mounts a small ext4 volume that ships inside the app, so you see the driver working before risking a disk |
| Where Ext4Mac lives | points at the menu-bar icon and opens its menu |

Nothing in it is compulsory except the approval, and every step can be done
later from the menu-bar icon → **Setup Assistant…**. From a terminal:

```bash
/Applications/Ext4Mac.app/Contents/MacOS/Ext4Mac setup           # open it
/Applications/Ext4Mac.app/Contents/MacOS/Ext4Mac setup --check   # just the checklist
```

`setup --check` prints one line per item and exits 1 when something is
missing, which makes it usable from a script.

## 3. Approve the extension

macOS never lets an app approve its own filesystem extension. The Setup
Assistant opens the right pane for you and watches for the switch; if it did
not, go to

**System Settings → General → Login Items & Extensions → File System
Extensions**

and turn on **open_ext4 (ext2/3/4)**.

<!-- screenshot: docs/images/approve-extension.png -->

If the list is EMPTY rather than showing an unlit switch, the extension is not
registered at all: macOS registers it when the app runs, so open Ext4Mac from
`/Applications` and look again. The assistant tells these two apart and says
which one you have.

Until this switch is on, every ext4 disk you plug in is reported by macOS as
*"The disk you inserted was not readable by this computer."* — the same
sentence it uses for a genuinely broken disk. Check with:

```bash
/Applications/Ext4Mac.app/Contents/MacOS/Ext4Mac status
```

which prints `status: enabled` when the switch is on and `registered but
DISABLED` when it is not.

### Erasing a disk as ext4

Disk images and physical disks alike, from Disk Utility's Erase menu or from
`diskutil eraseVolume EXT4 <name> /dev/diskNsM`. Pick **ext4** and click Erase;
there is nothing else to do.

If your Disk Utility integration predates 2026-09-06, update it — from the
Setup Assistant's Disk Utility step, or with `sudo make install-diskutil` from
a source checkout. The older bundle fails on a physical disk with

```
newfs_fskit: Operation ended with error: Permission denied
File system formatter failed. : (-69832)
```

because it handed the work to your login account, which cannot open a disk
device that belongs to root. The current one keeps the privileges macOS gives
it. Two things it does NOT do, in case you were told otherwise: it does not
change the ownership of anything, and it does not ask for a password beyond
the one Disk Utility asks for itself.

Disk Utility still labels the result "EXT2" whatever generation you chose, and
that is cosmetic: all three personalities share one content type, so
DiskArbitration reports the first of them.

To format a disk with no partition map at all, or without Disk Utility, a
source checkout has:

```bash
sudo make prepare-device DEVICE=diskN CONFIRM=ERASE
```

It partitions and writes the raw node directly. Unplug the disk and plug it in
again afterwards: a direct format is invisible to DiskArbitration until the
device reappears. An erase through Disk Utility needs no replug, because
DiskArbitration watched it happen.

## 3a. Prove it without a disk

The app carries a small ext4 volume of its own. The **Try it** step of the
assistant mounts it, or from a terminal:

```bash
/Applications/Ext4Mac.app/Contents/MacOS/Ext4Mac selftest --mount
```

It attaches the image, lets macOS mount it through the extension, reads a file
back and ejects it. Exit 0 means the install works end to end; 77 means the
extension is not approved yet.

## 4. Plug in a disk

An ext2, ext3 or ext4 disk mounts by itself and appears in Finder under its
own label. Encrypted (LUKS) disks show up as *LUKS2 Encrypted Volume* (or
LUKS1) and the menu-bar icon asks for the passphrase; after that the volume
mounts by itself every time, under the name of the filesystem inside.

Every ext disk attached is listed in the Ext4Mac menu: *mounted*, *mounted
read-only* with the reason, or *not mounted* with the reason, each with
**Show in Finder**, **Eject** and, when there is a record, **What
Happened…**. **Recent Issues** keeps the last ten things the extension
reported; **Clear** empties it.

<!-- screenshot: docs/images/luks-prompt.png -->

**Eject before unplugging.** Finder's eject, or `diskutil eject`. The driver
keeps a journal, but FSKit gives it no way to flush the drive's own cache,
and a pull mid-write can panic macOS itself. The reasons and measurements are
in [ENVELOPE.md](ENVELOPE.md#the-barrier-what-this-driver-cannot-promise).

## When it looks broken

Every one of these looks like "the disk is not readable" from the outside.
The Ext4Mac menu lists the disk with the reason, and **What Happened…** shows
the whole record with a Copy button for a bug report. From a terminal, the
same thing is one command (`Ext4Mac` here is
`/Applications/Ext4Mac.app/Contents/MacOS/Ext4Mac`, which is not on your
PATH):

```bash
Ext4Mac last-error /dev/disk6        # or the volume's UUID
```

It prints what the extension decided about that disk and what to do:

| what it says | meaning | next step |
|---|---|---|
| `locked` | an encrypted volume with no key stored | `Ext4Mac unlock /dev/disk6`, or click the menu-bar icon |
| `keyRejected` | a stored key no longer opens it (passphrase changed?) | `Ext4Mac forget /dev/disk6`, then unlock again |
| `refused` | a feature this driver will not touch, or a damaged superblock; the message names which | run `e2fsck` on a Linux machine; see [ENVELOPE.md](ENVELOPE.md) for the feature policy |
| `degradedReadOnly` | mounted, but read-only, and it says why | usually read-only media or a feature this driver reads but will not write |
| `unformatted` | nothing recognisable on the disk | format it if that is what you meant: `newfs_fskit -t ext4 /dev/disk6` |
| `no event recorded` | the extension was never asked about this disk | the extension is probably disabled — see below |

Other things that produce the same symptom:

- **The extension is disabled.** Plugging in a Linux disk while it is off
  brings a notification that opens the right pane, and the menu lists the
  disk as waiting for it; `Ext4Mac status` says so too. Turn it on in
  System Settings (step 3), then unplug the disk and plug it in again. A fresh install, a wholesale reinstall, or an
  app update by drag-and-drop can each reset this switch; it is macOS's
  switch, and no command can flip it.
- **Paragon ExtFS (or another ext driver) is installed.** Its driver claims
  the disk first and this one never sees it. Disable or uninstall the other
  driver.
- **DiskArbitration is wedged.** After a lot of unplugging and replugging, or
  a driver crash, macOS can start refusing to mount anything through FSKit
  even though the extension is fine — `mount` works, Finder does not. Replug
  the disk; if that does not clear it, a reboot does. (`sudo launchctl
  kickstart` on the responsible daemons is blocked by SIP.)

## Upgrading

Quit Ext4Mac from its menu first (**Quit Ext4Mac**): opening the new copy
while the old one runs only brings the old one forward. Then replace the app
in `/Applications` with the new one and open it once. Expect
to approve the extension again: replacing the whole bundle changes every
file's identity and macOS treats it as a new extension. Volumes mounted by
the old version keep being served by it until you eject and replug them.

An upgrade that loses the approval is what the Setup Assistant is for: it
opens by itself on the next launch, and its approval step watches for the
switch and says when it is back on. If macOS has forgotten the module entirely — an
empty File System Extensions list rather than an unlit switch — opening
Ext4Mac from `/Applications` re-registers it, and the assistant says which of
the two happened.

## Uninstalling

Everything an install creates, named and removed:

```bash
DRY_RUN=1 bash scripts/uninstall.sh              # shows what would go
EXT4_UNINSTALL_FOR_REAL=1 bash scripts/uninstall.sh
```

or `make uninstall` from a checkout (a dry run unless
`EXT4_UNINSTALL_FOR_REAL=1`). It ejects mounted ext volumes, turns the login
item off, forgets every stored LUKS key, deregisters the extension, and
removes the app, its two containers, its preferences, the Disk Utility
bundle under `/Library/Filesystems`, and the retired barrier daemon if an
older build left one.

If you only have the DMG and no checkout: eject your ext volumes, run
`Ext4Mac forget --all --yes` and `Ext4Mac login-item off`, choose **Quit
Ext4Mac** from its menu, then delete `/Applications/Ext4Mac.app`. The two
containers under `~/Library/Containers/dev.h3ct0r.ext4mac*` can go too. If
you added ext2/3/4 to Disk Utility, remove that as well:
`sudo rm -rf /Library/Filesystems/ext4.fs`.

## Command reference

`/Applications/Ext4Mac.app/Contents/MacOS/Ext4Mac <verb>`:

| verb | |
|---|---|
| `status` | extension state; every volume with something to report (exits 0 only when the extension is enabled) |
| `disks` | every ext disk attached: mounted, mounted read-only, or not mounted, and why |
| `last-error <disk\|uuid>` | why a disk did not mount, and what to do |
| `events [n]` | the last *n* events across all volumes |
| `unlock <disk>` | prompt for a passphrase; keep the master key in the keychain |
| `mount <disk>` | mount an unlocked volume now |
| `forget <disk>` | forget its key; `forget --all` lists, `--yes` removes |
| `list` | which encrypted volumes are unlocked |
| `login-item on\|off` | start at login |
| `version` | which build is installed |
| `selftest` | what this build can check about itself (key locking) |

## Hide or show the menu-bar icon

Choose **Hide Menu Bar Icon** in the Ext4Mac menu to hide the icon while
background monitoring and encrypted-volume prompts keep running. This
preference is remembered across restarts and does not change Open at Login.

Open Ext4Mac again from Applications, Finder or Spotlight to restore the icon.
You can also change the saved preference and update a running agent from Terminal:

```bash
/Applications/Ext4Mac.app/Contents/MacOS/Ext4Mac menu-bar hide
/Applications/Ext4Mac.app/Contents/MacOS/Ext4Mac menu-bar show
/Applications/Ext4Mac.app/Contents/MacOS/Ext4Mac menu-bar status
```

The commands do not start the agent if it is stopped. `show` makes its icon
visible when it next starts. The Setup Assistant's menu tour also restores it.
