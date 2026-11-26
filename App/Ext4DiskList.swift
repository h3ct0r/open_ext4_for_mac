//
//  Ext4DiskList.swift — which ext disks are attached, and what state each is in
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  The menu listed encrypted volumes and nothing else. A person holding an
//  ordinary ext4 stick saw "No locked encrypted disks" -- which reads as "it
//  does not see my disk" -- with no way to eject it, no word that it had
//  mounted read-only or why, and, when the extension refused it, nothing at
//  all between macOS's "not readable" dialog and a terminal.
//
//  This is the part that decides what to say, kept free of AppKit and of
//  DiskArbitration callbacks so that it can be tested with made-up disks:
//  `rows(disks:events:)` is a pure function, the selftest checks its rules,
//  and `Ext4Mac disks` prints its answer for the disks attached right now.
//

import DiskArbitration
import Foundation

enum Ext4DiskList {

    /// What DiskArbitration says about one disk, as plain values.
    struct Disk: Sendable {
        var bsdName: String
        var volumeName: String?
        var volumeUUID: String?
        /// DAVolumeKind: the filesystem macOS mounted it with. "ext4" for
        /// anything this extension mounted (its FSShortName); absent for a
        /// disk nothing mounted.
        var volumeKind: String?
        var mountPath: String?
        var readOnly: Bool
        var model: String?
        var size: Int64?
        /// DAMediaContent: the partition type. What says "Linux" about a
        /// disk nothing has mounted -- the only thing that does while the
        /// extension is switched off and nothing probes it.
        var content: String? = nil
        /// When DiskArbitration first saw it, seconds since 1970. What makes
        /// an event "about this attachment" rather than about some earlier
        /// disk that had the same name.
        var appeared: Double
    }

    enum State: Equatable {
        case mounted
        case mountedReadOnly
        case notMounted
    }

    struct Row {
        var bsdName: String
        var name: String
        var state: State
        /// Why, in one line, when there is something to say.
        var reason: String?
        /// The record behind `reason`, for "What happened…".
        var event: VolumeEvent?
        var mountPath: String?
        /// Not mounted because the extension is switched off: the fix is in
        /// System Settings, not on the disk.
        var needsExtension = false

        var stateText: String {
            switch state {
            case .mounted:         return "mounted"
            case .mountedReadOnly: return "mounted read-only"
            case .notMounted:      return "not mounted"
            }
        }

        /// The menu line and the `disks` line.
        var title: String { "\(name) — \(stateText)" }
    }

    /// A record this old relative to the disk's arrival is about an earlier
    /// attachment. The probe writes its record as the disk is probed, which
    /// can be a little before DiskArbitration reports it appeared.
    static let eventSlack: Double = 120

    /// Event kinds that explain why an ext disk is not mounted, or mounted
    /// read-only. Not `unformatted` -- that is written for any media the probe
    /// found nothing on, and would list every blank or foreign disk -- and not
    /// the LUKS kinds, which belong to the encrypted section.
    private static let explaining: Set<VolumeEvent.Kind> =
        [.refused, .degradedReadOnly, .replayRefused, .mountFailed]

    /// The partition types the extension is offered (Extension/Info.plist,
    /// FSMediaTypes): GPT Linux filesystem, GPT LUKS, and MBR 0x83, which
    /// IOKit names "Linux". A whole unpartitioned disk says nothing about
    /// itself until something probes it.
    private static let linuxContent: Set<String> = [
        "0fc63daf-8483-4772-8e79-3d69d8477de4",
        "ca7d7ccb-63ed-4c53-861c-1742536059cc",
        "linux",
    ]

    static func looksLinux(_ disk: Disk) -> Bool {
        disk.content.map { linuxContent.contains($0.lowercased()) } ?? false
    }

    /// What the row and the notification say when the extension is off.
    static let extensionOffReason = "the ext4 extension is switched off in System Settings"

    static func isExt(_ kind: String?) -> Bool {
        guard let kind = kind?.lowercased() else { return false }
        return kind == "ext2" || kind == "ext3" || kind == "ext4"
    }

    /// The rows, sorted by disk. `excluding` is the encrypted volumes the
    /// menu lists in their own section. `extensionEnabled: false` lists a
    /// Linux partition nothing mounted as waiting for the extension: with
    /// the switch off nothing probes it, so there is no record to explain it.
    static func rows(disks: [Disk], events: [VolumeEvent],
                     excluding: Set<String> = [],
                     extensionEnabled: Bool = true) -> [Row] {
        var out: [Row] = []
        for disk in disks.sorted(by: { $0.bsdName < $1.bsdName })
        where !excluding.contains(disk.bsdName) {
            // The newest record for this attachment of this disk.
            let event = events
                .filter { e in
                    (e.device == disk.bsdName || (e.uuid != nil && e.uuid == disk.volumeUUID))
                    && e.time >= disk.appeared - eventSlack
                    && explaining.contains(e.kind)
                }
                .max { $0.time < $1.time }

            let name = disk.volumeName ?? event?.label ?? disk.bsdName

            if disk.mountPath != nil {
                // Mounted by somebody else's filesystem: not ours to list.
                guard isExt(disk.volumeKind) else { continue }
                if disk.readOnly {
                    let why = event?.kind == .degradedReadOnly || event?.kind == .replayRefused
                        ? event?.reason : nil
                    out.append(Row(bsdName: disk.bsdName, name: name, state: .mountedReadOnly,
                                   reason: why ?? "the disk or the volume is read-only",
                                   event: why != nil ? event : nil, mountPath: disk.mountPath))
                } else {
                    out.append(Row(bsdName: disk.bsdName, name: name, state: .mounted,
                                   reason: nil, event: nil, mountPath: disk.mountPath))
                }
            } else if let event, event.kind != .degradedReadOnly {
                // Not mounted, and the extension said why this time round.
                out.append(Row(bsdName: disk.bsdName, name: name, state: .notMounted,
                               reason: event.reason, event: event, mountPath: nil))
            } else if !extensionEnabled && looksLinux(disk) {
                out.append(Row(bsdName: disk.bsdName, name: name, state: .notMounted,
                               reason: extensionOffReason, event: nil, mountPath: nil,
                               needsExtension: true))
            }
        }
        return out
    }

    // MARK: - Reading the live system

    /// One disk's description, as the values above.
    static func disk(from description: [String: Any]) -> Disk {
        let bsd = description[kDADiskDescriptionMediaBSDNameKey as String] as? String ?? ""
        var uuid: String?
        if let raw = description[kDADiskDescriptionVolumeUUIDKey as String] {
            uuid = (CFUUIDCreateString(kCFAllocatorDefault, (raw as! CFUUID)) as String).lowercased()
        }
        // DiskArbitration's own record first; the mount table for a volume
        // mounted around it (`mount -F` in a terminal), which it never learns
        // about.
        let path = (description[kDADiskDescriptionVolumePathKey as String] as? URL)?.path
                   ?? mountPoint(of: bsd)
        var readOnly = false
        if let path {
            var fs = statfs()
            if statfs(path, &fs) == 0 { readOnly = (fs.f_flags & UInt32(MNT_RDONLY)) != 0 }
        }
        // CFAbsoluteTime counts from 2001.
        // "DAAppearanceTime": DiskArbitration has the key but does not export
        // its constant to Swift.
        let appearedRef = (description["DAAppearanceTime"] as? NSNumber)?.doubleValue
        return Disk(bsdName: bsd,
                    volumeName: description[kDADiskDescriptionVolumeNameKey as String] as? String,
                    volumeUUID: uuid,
                    volumeKind: description[kDADiskDescriptionVolumeKindKey as String] as? String
                                ?? path.flatMap(fsType(at:)),
                    mountPath: path,
                    readOnly: readOnly,
                    model: (description[kDADiskDescriptionDeviceModelKey as String] as? String)?
                        .trimmingCharacters(in: .whitespaces),
                    size: (description[kDADiskDescriptionMediaSizeKey as String] as? NSNumber)?.int64Value,
                    content: description[kDADiskDescriptionMediaContentKey as String] as? String,
                    appeared: appearedRef.map { $0 + Date.timeIntervalBetween1970AndReferenceDate }
                              ?? Date().timeIntervalSince1970)
    }

    static func fsType(at path: String) -> String? {
        var fs = statfs()
        guard statfs(path, &fs) == 0 else { return nil }
        return withUnsafeBytes(of: &fs.f_fstypename) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
    }

    /// Where /dev/<bsd> is mounted, from the kernel's mount table.
    static func mountPoint(of bsd: String) -> String? {
        guard !bsd.isEmpty else { return nil }
        var mounts: UnsafeMutablePointer<statfs>?
        let n = getmntinfo(&mounts, MNT_NOWAIT)
        guard n > 0, let mounts else { return nil }
        for i in 0..<Int(n) {
            var m = mounts[i]
            let from = withUnsafeBytes(of: &m.f_mntfromname) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
            if from == "/dev/\(bsd)" {
                return withUnsafeBytes(of: &m.f_mntonname) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
            }
        }
        return nil
    }

    /// Every disk attached right now. DiskArbitration reports the disks it
    /// already knows as soon as an appeared-callback is registered, so a
    /// moment on a private run loop collects them all.
    static func attachedNow(wait: TimeInterval = 1.0) -> [Disk] {
        guard let session = DASessionCreate(kCFAllocatorDefault) else { return [] }
        final class Box { var disks: [Disk] = [] }
        let box = Box()
        let context = Unmanaged.passUnretained(box).toOpaque()
        DARegisterDiskAppearedCallback(session, nil, { disk, context in
            guard let context,
                  let description = DADiskCopyDescription(disk) as? [String: Any] else { return }
            Unmanaged<Box>.fromOpaque(context).takeUnretainedValue()
                .disks.append(Ext4DiskList.disk(from: description))
        }, context)
        DASessionScheduleWithRunLoop(session, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
        CFRunLoopRunInMode(CFRunLoopMode.defaultMode, wait, false)
        DASessionUnscheduleFromRunLoop(session, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
        return box.disks.filter { !$0.bsdName.isEmpty }
    }

    /// "Kingston DataTraveler, 32 GB" -- what the hardware is, for a person
    /// deciding which disk a prompt is about.
    static func describeHardware(_ disk: Disk) -> String? {
        var parts: [String] = []
        if let model = disk.model, !model.isEmpty { parts.append(model) }
        if let size = disk.size, size > 0 {
            parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
        }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    // MARK: - `Ext4Mac disks`

    /// Print the rows for the disks attached now. 0 when there is at least
    /// one ext disk, 1 when there is none.
    static func command(_ arguments: [String]) -> Int32 {
        let disks = attachedNow()
        let enabled = Ext4Setup.extensionStateBlocking()?.enabled ?? true
        var events: [VolumeEvent] = []
        if let dir = VolumeEventStore.directory(insideSandbox: false),
           let read = Ext4Events.readWithDeadline(dir, { VolumeEventStore.all(in: dir) }) {
            events = read
        }
        let rows = rows(disks: disks, events: events, extensionEnabled: enabled)
        if rows.isEmpty {
            print("no ext2/ext3/ext4 disks attached")
            return 1
        }
        for row in rows {
            print("\(row.bsdName)\t\(row.title)")
            if let path = row.mountPath { print("\tat \(path)") }
            if let reason = row.reason { print("\twhy: \(reason)") }
        }
        return 0
    }
}
