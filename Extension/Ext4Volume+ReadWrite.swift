//
//  Ext4Volume+ReadWrite.swift
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  The byte-copy I/O path: every file's data, while kernel-offloaded I/O is
//  out of the build (`Ext4Volume.vendsKernelOffloadedIO`). Reads and writes
//  take the executor's bulk lane, so a lookup does not queue behind a copy.
//

import Foundation
import FSKit
import Ext4Core

extension Ext4Volume: FSVolume.ReadWriteOperations {

    func read(from item: FSItem,
              at offset: off_t,
              length: Int,
              into buffer: FSMutableFileDataBuffer) async throws -> Int {
        guard let ext4Item = item as? Ext4Item else { throw Ext4Error.invalid }
        guard length > 0 else { return 0 }

        return try await executor.run(.bulk) { [self] in
            var got = 0
            let rc = try buffer.withUnsafeMutableBytes { raw -> Int32 in
                ext4b_read(try device, ext4Item.inode,
                           UInt64(offset), raw.baseAddress!,
                           min(length, raw.count), &got)
            }
            try Ext4Error.check(rc, "read(\(ext4Item.inode) @\(offset))")
            return got
        }
    }

    func write(contents: Data,
               to item: FSItem,
               at offset: off_t) async throws -> Int {
        guard let ext4Item = item as? Ext4Item else { throw Ext4Error.invalid }
        try requireWritable()
        guard !contents.isEmpty else { return 0 }

        // How much the kernel hands us in one call decides how much the layers
        // below can coalesce: a run of contiguous blocks cannot be longer than
        // the request that produced it. Measured against the device counters
        // in BlockDeviceBridge, this says whether small device commands come
        // from small requests or from fragmented allocation.
        Self.writeRequests.record(contents.count)
        if let line = Self.writeRequests.due() {
            Ext4Log.io.info("\(line, privacy: .public)")
        }

        let written = try await executor.run(.bulk) { [self] in
            var count = 0
            let rc = try contents.withUnsafeBytes { raw -> Int32 in
                ext4b_write(try device, ext4Item.inode, UInt64(offset),
                            raw.baseAddress!, raw.count, &count)
            }
            try Ext4Error.check(rc, "write(\(ext4Item.inode) @\(offset))")
            return count
        }

        // Size and mtime just changed on disk; the cached snapshot is stale.
        ext4Item.invalidate()
        return written
    }
}

extension Ext4Volume: FSVolume.XattrOperations {

    func xattr(named name: FSFileName, of item: FSItem) async throws -> Data {
        guard let ext4Item = item as? Ext4Item else { throw Ext4Error.invalid }
        guard let attrName = name.string else { throw Ext4Error.invalid }

        return try await executor.run { [self] in
            // The FILESYSTEM's block size, which bounds an attribute value.
            // This was the device's -- 512 on every stick, card and disk
            // image -- and the core copies min(buffer, value) while reporting
            // the value's full length, so any attribute over 512 bytes came
            // back as its first 512 with no error: a download's
            // kMDItemWhereFroms, a Finder comment, a custom icon, a Linux
            // user.* value. Copying the file off the volume then carried the
            // cut attribute with it.
            var buffer = [UInt8](repeating: 0, count: fileSystemBlockSize)
            var length = 0
            let rc = ext4b_getxattr(try device, ext4Item.inode,
                                    attrName, &buffer, buffer.count, &length)
            try Ext4Error.check(rc)
            // Never a prefix: a value that does not fit is an error to
            // report, not a shorter value to hand back.
            guard length <= buffer.count else { throw Ext4Error.posix(ERANGE) }
            return Data(buffer.prefix(length))
        }
    }

    func setXattr(named name: FSFileName,
                  to value: Data?,
                  on item: FSItem,
                  policy: FSVolume.SetXattrPolicy) async throws {
        guard let ext4Item = item as? Ext4Item else { throw Ext4Error.invalid }
        try requireWritable()
        guard let attrName = name.string else { throw Ext4Error.invalid }

        // Honour the create/replace policy before touching the volume, so a
        // policy violation never leaves a partial change behind.
        // Only "there is no such attribute" means absent. `try?` made every
        // failure mean it -- an I/O error let .mustCreate overwrite and
        // turned .mustReplace into "no such attribute".
        let existing: Data?
        do {
            existing = try await xattr(named: name, of: item)
        } catch {
            guard (error as NSError).domain == NSPOSIXErrorDomain,
                  (error as NSError).code == Int(ENOATTR) else { throw error }
            existing = nil
        }
        switch policy {
        case .mustCreate where existing != nil:
            throw Ext4Error.posix(EEXIST)
        case .mustReplace where existing == nil:
            // ENOATTR, not ENODATA: macOS names this condition differently
            // from Linux and gives it a different number. See xattr_errno()
            // in the bridge.
            throw Ext4Error.posix(ENOATTR)
        default:
            break
        }

        try await executor.run { [self] in
            let rc: Int32
            if let value {
                rc = try value.withUnsafeBytes { raw -> Int32 in
                    ext4b_setxattr(try device, ext4Item.inode, attrName,
                                   raw.baseAddress, raw.count)
                }
            } else {
                // A nil value means remove.
                rc = ext4b_removexattr(try device, ext4Item.inode, attrName)
            }
            try Ext4Error.check(rc, "setxattr(\(attrName))")
        }
        ext4Item.invalidate()
    }

    func xattrs(of item: FSItem) async throws -> [FSFileName] {
        guard let ext4Item = item as? Ext4Item else { throw Ext4Error.invalid }

        return try await executor.run { [self] in
            var names: [FSFileName] = []
            let rc = try withUnsafeMutablePointer(to: &names) { ptr -> Int32 in
                ext4b_listxattr(try device, ext4Item.inode,
                                collectXattr, ptr)
            }
            try Ext4Error.check(rc)
            return names
        }
    }
}

/// The bridge hands back on-disk names: ext4 stores an attribute as a
/// namespace plus a suffix, and macOS names -- com.apple.provenance,
/// com.apple.quarantine, com.apple.FinderInfo -- are filed under the user
/// namespace, so on disk they read "user.com.apple.provenance". That is the
/// right name for Linux and the wrong one for macOS, which never set the
/// prefix and does not expect it back: listed with it, Finder and cp copy
/// the attribute OFF the volume under the prefixed name, and a file that
/// round-trips through this driver comes home with its metadata renamed.
/// (Found on the 2026-09-05 hardware loop; every mounted suite before it
/// only asked whether an attribute survived, not what it was called.)
///
/// So the user prefix comes off here, the mirror of where the bridge puts it
/// on. Other namespaces keep theirs: "security.selinux" is a Linux name with
/// no macOS spelling, and the bridge resolves it by that full name on a get.
private let collectXattr: @convention(c) (UnsafeMutableRawPointer?,
                                          UnsafePointer<CChar>?, Int) -> Bool = {
    ctx, namePtr, nameLen in
    guard let ctx, let namePtr else { return false }
    let list = ctx.assumingMemoryBound(to: [FSFileName].self)
    var bytes = Data(bytes: namePtr, count: nameLen)
    let userPrefix = Data("user.".utf8)
    if bytes.count > userPrefix.count, bytes.prefix(userPrefix.count) == userPrefix {
        bytes = bytes.dropFirst(userPrefix.count)
    }
    list.pointee.append(FSFileName(data: bytes))
    return true
}

/// Aggregate size of the write requests arriving from the kernel.
private struct RequestMeter {
    private let lock = OSAllocatedUnfairLock(initialState: State())
    private struct State { var ops = 0; var bytes = 0; var reported = 0; var largest = 0 }

    func record(_ n: Int) {
        lock.withLock { s in
            s.ops += 1; s.bytes += n
            if n > s.largest { s.largest = n }
        }
    }

    func due() -> String? {
        lock.withLock { s -> String? in
            guard s.bytes - s.reported >= (32 << 20) else { return nil }
            s.reported = s.bytes
            let avg = s.ops > 0 ? s.bytes / s.ops : 0
            return String(format: "write requests: %d calls, %.0f MB, avg %d KB, largest %d KB",
                          s.ops, Double(s.bytes) / 1_048_576.0, avg / 1024, s.largest / 1024)
        }
    }
}

extension Ext4Volume {
    fileprivate static let writeRequests = RequestMeter()
}
