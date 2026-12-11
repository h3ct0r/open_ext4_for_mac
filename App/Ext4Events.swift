//
//  Ext4Events.swift
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  Reading what the extension had to say.
//
//  The extension cannot talk to anybody: no window, no notification, and a
//  failure vocabulary that reaches the user as one sentence -- "The disk you
//  inserted was not readable by this computer." -- whether the volume uses a
//  feature we have not implemented, carries a journal we would not replay, or
//  is a LUKS container nobody has unlocked yet. The third of those is not even
//  a problem; it is a volume waiting for a passphrase, and it looks identical
//  to a broken disk.
//
//  So the extension writes an event, and this reads it back.
//

import Foundation

/// Where a read that may never return leaves its answer.
private final class DeadlineBox<T>: @unchecked Sendable { var value: T? }

enum Ext4Events {

    /// Read the extension's records, but not for ever.
    ///
    /// They live in the extension's own sandbox container, and macOS guards
    /// another app's container: the first open() of it from a process whose
    /// responsible app has not been allowed does not fail, it BLOCKS, behind
    /// a consent prompt that may be on another screen or on no screen at all
    /// (a script, an SSH session, an agent's shell). `Ext4Mac status` then sat
    /// there printing nothing -- measured at six minutes before it was killed,
    /// and scripts/check_extension.sh, which asks it whether the extension is
    /// enabled, hung with it. The answer to that question never depended on
    /// these files.
    ///
    /// So the read runs on another thread and the caller waits five seconds.
    /// nil means it is still blocked; the caller carries on without it, and
    /// this says why on stderr. The thread is abandoned: every caller is a
    /// command-line verb about to exit.
    static func readWithDeadline<T>(_ directory: URL,
                                    _ read: @escaping @Sendable () -> T) -> T? {
        let box = DeadlineBox<T>()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            box.value = read()
            done.signal()
        }
        if done.wait(timeout: .now() + 5) == .success { return box.value }
        FileHandle.standardError.write("""
            Ext4Mac: the extension's records could not be read: macOS has not \
            answered for 5 s.
              \(directory.path)
            It is probably asking for permission to let the app this command was \
            run from read another app's data. Allow it, or run this from Terminal.

            """.data(using: .utf8)!)
        return nil
    }

    /// `Ext4Mac last-error <uuid|disk> [events-directory]`
    ///
    /// The optional directory is how this is tested without an installed
    /// extension, and it is also the honest way to look at events somebody
    /// copied out of a machine that is not this one. Visible in the usage
    /// text, because a hidden way in is a thing to be discovered rather than
    /// used.
    static func lastError(_ arguments: [String]) -> Int32 {
        guard let key = arguments.first else { return usage() }
        guard let dir = directory(arguments.dropFirst().first) else {
            FileHandle.standardError.write(
                "Ext4Mac: no events directory\n".data(using: .utf8)!)
            return 1
        }
        // A UUID, a BSD name, or /dev/diskN -- people paste all three.
        let cleaned = key.hasPrefix("/dev/") ? String(key.dropFirst(5)) : key
        // The record is keyed by the volume's UUID whenever the probe could
        // read one -- it survives a replug into another port -- so the disk
        // name a person types is the key only for a volume that had no UUID.
        // Three pulls of a real stick recorded unmountFailed for disk4s2 and
        // this printed "no event recorded" (2026-09-05). By name, then: the
        // newest record whose device is this disk.
        guard let found = readWithDeadline(dir, {
            VolumeEventStore.latest(forKey: cleaned, in: dir)
                ?? VolumeEventStore.all(in: dir).first { $0.device == cleaned }
        }) else { return 1 }
        guard let event = found else {
            print("no event recorded for \(key)")
            return 1
        }
        print(describe(event))
        return 0
    }

    /// `Ext4Mac events [count] [events-directory]` -- the recent history,
    /// oldest first, which is the order somebody reading a trail wants.
    static func events(_ arguments: [String]) -> Int32 {
        var rest = arguments
        var count = VolumeEventStore.recentCount
        if let first = rest.first, let n = Int(first) {
            // Collection.suffix traps on a negative length. A diagnostic verb
            // somebody runs because something already went wrong must not
            // add a crash to it.
            guard n >= 0 else {
                print("usage: Ext4Mac events [count] [events-directory]")
                return 2
            }
            count = n; rest.removeFirst()
        }
        guard let dir = directory(rest.first) else {
            FileHandle.standardError.write(
                "Ext4Mac: no events directory\n".data(using: .utf8)!)
            return 1
        }
        let wanted = count
        guard let recent = readWithDeadline(dir, { VolumeEventStore.recent(wanted, in: dir) })
        else { return 1 }
        if recent.isEmpty {
            print("no events recorded")
            return 1
        }
        for event in recent {
            print(oneLine(event))
        }
        return 0
    }

    static func directory(_ explicit: String?) -> URL? {
        if let explicit, !explicit.isEmpty {
            return URL(fileURLWithPath: explicit, isDirectory: true)
        }
        return VolumeEventStore.directory(insideSandbox: false)
    }

    /// One line, for a list. The shape a person scans.
    static func oneLine(_ e: VolumeEvent) -> String {
        let when = DateFormatter.eventStamp.string(from: Date(timeIntervalSince1970: e.time))
        return "\(when)  \(e.device)  \(e.kind.rawValue)  \(e.reason)"
    }

    /// The whole thing, for one volume. Every field that has a value, because
    /// this is what somebody pastes into a bug report.
    static func describe(_ e: VolumeEvent) -> String {
        var out: [String] = []
        out.append("device:   \(e.device)")
        if let uuid = e.uuid   { out.append("uuid:     \(uuid)") }
        if let label = e.label { out.append("label:    \(label)") }
        out.append("time:     \(DateFormatter.eventStamp.string(from: Date(timeIntervalSince1970: e.time)))")
        // How old, said outright. A record is the LAST thing the extension had
        // to say about a volume and nothing clears it, so one from last month
        // prints exactly like one from a minute ago -- and a disk name is
        // whichever disk has that name today.
        let age = Date().timeIntervalSince1970 - e.time
        if age > 600 {
            let days = Int(age / 86400), hours = Int(age / 3600)
            out.append("age:      \(days >= 2 ? "\(days) days" : hours >= 1 ? "\(hours) h" : "\(Int(age / 60)) min")"
                       + " -- recorded then, and not necessarily about the disk plugged in now")
        }
        out.append("kind:     \(e.kind.rawValue)")
        if let verdict = e.verdict { out.append("verdict:  \(verdict)") }
        out.append("reason:   \(e.reason)")
        if let passed = e.passedOver, !passed.isEmpty {
            out.append("passed:   \(passed.joined(separator: ", ")) -- the other logical volumes, not mounted")
        }
        for (i, line) in e.bridge.enumerated() {
            out.append(i == 0 ? "core:     \(line)" : "          \(line)")
        }
        out.append("build:    \(e.build)")
        if let advice = advice(for: e) {
            out.append("")
            out.append(advice)
        }
        return out.joined(separator: "\n")
    }

    /// What to do about it. The reason this whole channel exists is that "not
    /// readable by this computer" is the same sentence for situations with
    /// completely different next steps.
    static func advice(for kind: VolumeEvent.Kind) -> String? {
        advice(kind: kind, reason: "", device: "<disk>")
    }

    /// The advice was keyed on the kind alone, and the kind is not the
    /// situation: "refused" covers a damaged superblock and a healthy volume
    /// with a feature this driver does not have, and "read-only" covers a
    /// write-protected card and an unreplayed journal. Telling the owner of a
    /// healthy disk to run e2fsck is how a person comes to distrust a disk
    /// with nothing wrong with it. The reason says which.
    static func advice(for e: VolumeEvent) -> String? {
        advice(kind: e.kind, reason: e.reason, device: e.device)
    }

    static func advice(kind: VolumeEvent.Kind, reason: String, device: String) -> String? {
        let damaged = reason.contains("e2fsck") || reason.contains("damaged")
                   || reason.contains("impossible") || reason.contains("checksum")
        let journal = reason.contains("journal") || reason.contains("replay")
        // Not ext at all, in the extension's own words (notExtReason): a
        // named other layout -- LVM -- or a container with nothing
        // recognisable in it. Neither is "an ext4 feature", and only the
        // first is known to be healthy.
        let otherLayout = reason.contains("not an ext filesystem")
        let unrecognised = reason.contains("nothing recognisable")
        // LVM, in Core/lvm's words and Ext4FileSystem.lvmReadOnlyReason's: a
        // layout this driver does not read, which is healthy, or metadata
        // that contradicts itself, which is not -- and whose next step is
        // LVM's own checker, not e2fsck. A physical volume named by the probe
        // alone is `otherLayout`'s; a filesystem inside a logical volume that
        // the ext probe refused is an ext question, and falls through.
        //
        // Matched on the fixed part of each sentence, never a single word:
        // the sentences carry the group's and the volume's names, and a
        // healthy group named damaged-vg was sent to vgck. LVM's names have
        // no spaces in them, so a phrase cannot come from one.
        let inLVM = reason.contains("LVM") && !otherLayout
                 && !reason.contains("holds an ext filesystem")
        let lvmDamaged = inLVM && (reason.contains("the LVM metadata is damaged")
                                   || reason.contains("maps past the end of its physical volume")
                                   || reason.contains("extends past the end of the device")
                                   || reason.contains("has segments that do not add up")
                                   || reason.contains("is not on this physical volume"))
        let lvmReadOnly = reason.contains("reads LVM logical volumes but does not write them")
        let lvmJournal = reason.contains("its journal was not replayed")
        // The disk did not answer, or the reader ran out of room: nothing is
        // known about what is on it, healthy or not. These said "It is not
        // damaged" when the sentence had "LVM" in it, and "an ext4 feature"
        // when it did not.
        let unread = reason.contains("could not be read") || reason.contains("out of memory")
        switch kind {
        case .locked:
            return "This volume is encrypted and locked, not broken.\n"
                 + "Click the Ext4Mac icon in the menu bar and choose Unlock…, or:\n"
                 + "  /Applications/Ext4Mac.app/Contents/MacOS/Ext4Mac unlock /dev/\(device)"
        case .keyRejected:
            return "The passphrase or key did not open the container. Another one might."
        case .refused:
            if unread {
                return "Ext4Mac could not read what it needed from this disk, so it left it\n"
                     + "untouched. Eject it and plug it in again; if this repeats, check the\n"
                     + "disk and its cable before writing anything to it."
            }
            if lvmDamaged {
                return "The LVM metadata on this disk does not add up, so Ext4Mac left it\n"
                     + "untouched. Check it on Linux with pvck and vgck before writing to it."
            }
            if inLVM {
                return "Ext4Mac reads linear LVM logical volumes in a volume group on one disk,\n"
                     + "and only read-only, so this one was left untouched. It is not damaged;\n"
                     + "use it on Linux."
            }
            if otherLayout {
                return "Ext4Mac mounts ext2, ext3 and ext4 volumes only, so this one was left\n"
                     + "untouched. It is not damaged; use it on Linux."
            }
            if unrecognised {
                return "Ext4Mac left this disk untouched. It may hold another kind of\n"
                     + "filesystem; check it on Linux before changing anything on it."
            }
            return damaged
                ? "This driver will not touch this volume. Run e2fsck on a Linux machine\n"
                  + "and look at what it says before writing anything to it."
                : "This disk uses an ext4 feature Ext4Mac does not support, so it was left\n"
                  + "untouched. It is not damaged; use it on Linux."
        case .replayRefused, .degradedReadOnly:
            if lvmReadOnly {
                return lvmJournal
                    ? "Mounted read-only, as every LVM logical volume is here, and its journal\n"
                      + "was not replayed: what you see may predate the last crash. Mount it\n"
                      + "once on Linux to replay it."
                    : "Mounted read-only, as every LVM logical volume is here. Your files can\n"
                      + "be read and copied off; change them on Linux."
            }
            return journal
                ? "Mounted read-only, so what you see may predate the last crash.\n"
                  + "Replaying the journal needs a read-write mount, or e2fsck on Linux."
                : "Mounted read-only. Your files can be read and copied off; nothing can\n"
                  + "be changed from this Mac."
        case .unformatted:
            return "Nothing recognisable here. If this disk is meant to be blank, format it;\n"
                 + "if it is not, stop and image it before doing anything else."
        case .mountFailed:
            return "Unplug the disk and plug it in again. If it keeps failing, the line\n"
                 + "above is what to report."
        case .unmountFailed:
            return "Something written to this disk may not have reached it. Do not unplug\n"
                 + "yet: eject it again from Finder, then check it with e2fsck on Linux."
        }
    }

    static func usage() -> Int32 {
        print("usage: Ext4Mac last-error <uuid|disk> [events-directory]")
        return 2
    }
}

extension DateFormatter {
    /// Local time, seconds resolution. The event stores an epoch value on
    /// purpose -- the extension has no business deciding how a person's
    /// machine formats a date -- and this is where that decision gets made.
    static let eventStamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()
}
