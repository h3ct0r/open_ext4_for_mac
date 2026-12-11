//
//  BlockDeviceBridge.swift
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import Foundation
import FSKit
import Ext4Core
import os

/// Connects the C core's block-I/O callbacks to an `FSBlockDeviceResource`.
///
/// The core deliberately knows nothing about FSKit: it asks for byte ranges
/// through function pointers. In production those land here; in the test
/// harness they land on a plain file. That indirection is what lets the entire
/// ext4 core be tested without code signing or mounting.
///
/// Metadata versus data
/// --------------------
/// Everything lwext4 reads or writes is filesystem *metadata* — superblock,
/// group descriptors, bitmaps, inode tables, directory blocks, the journal.
/// It therefore goes through FSKit's `metadataRead`/`delayedMetadataWrite`
/// family, which is backed by a kernel-managed cache and gives us
/// `metadataFlush` as an explicit write barrier for journal ordering.
///
/// File data currently passes through here too, via
/// `FSVolume.ReadWriteOperations`. Kernel-offloaded I/O is disabled until the
/// write blockmap is implemented; see the note in the Makefile.
final class BlockDeviceBridge {

    /// Which FSKit I/O family to use.
    ///
    /// `.metadataCache` is the family the design wants, and it is not
    /// available to this module. Every call in it fails with `EIO` --
    /// instantly, identically, on a disk image and on a physical USB stick.
    ///
    /// What has been ruled out, each by measurement:
    ///
    /// | Explanation | Ruled out by |
    /// |---|---|
    /// | block alignment | fails on an aligned one-block read at offset 0 |
    /// | sector alignment | `blockSize` and `physicalBlockSize` are both 512 |
    /// | buffer alignment | heap-, block- and page-aligned buffers all fail |
    /// | size or offset | six combinations, all fail |
    /// | lifecycle | fails during probe, during load, and while active |
    /// | disk images | fails identically on physical media |
    /// | entitlements | Apple's exfat module has strictly fewer than we do |
    /// | a manifest key | no FSKit key Apple's modules declare is missing here |
    ///
    /// The decisive one: a plain `read` of the same offset and length, into
    /// the same buffer, microseconds apart, **succeeds**. The difference is
    /// the family and nothing else. `metadataFlush` fails too, and it takes no
    /// buffer and no range at all -- so the family is gated as a whole rather
    /// than any request being malformed.
    ///
    /// Apple's own `msdos` module uses the entire family; `exfat` uses none of
    /// it and reads directly, as we do. So the API works in production, and
    /// nothing observable from here explains why it is closed to us.
    ///
    /// The consequence: `metadataFlush` is the **only** write barrier in the
    /// whole `FSResource` API, so with `.direct` there is no device-cache
    /// flush at all and `flush()` below is a no-op -- lwext4 issues its
    /// journal barriers faithfully and they stop at the drive's doorstep.
    /// Measured, twice: the driver's earliest write path lost half a
    /// transaction to a pulled stick, and the current direct path survived
    /// twenty mid-write pulls across five drives without e2fsck finding a
    /// thing -- which is why the privileged barrier daemon that once closed
    /// this gap was retired. See docs/STATUS.md.
    ///
    enum Mode {
        case direct
        case metadataCache
    }

    let mode: Mode
    let resource: FSBlockDeviceResource
    private(set) var device: OpaquePointer?

    /// The decrypting layer, present only for a volume inside a LUKS
    /// container. It sits between `device` and this bridge's own callbacks, so
    /// lwext4 above it sees a plain block device that happens to start at the
    /// container's payload.
    private(set) var luksDevice: OpaquePointer?

    /// True when every byte on the way to the medium passes through the
    /// cipher. Anything that would let the kernel touch the device directly
    /// must consult this first.
    var isEncrypted: Bool { luksDevice != nil }

    /// The logical-volume layer, present only for a filesystem inside an LVM2
    /// logical volume. It sits between `device` and whatever is below -- this
    /// bridge's callbacks, or the decrypting layer when the physical volume is
    /// inside a LUKS container -- and maps the volume's offsets onto the
    /// physical volume's. Read-only: it refuses every write.
    private(set) var lvmDevice: OpaquePointer?

    /// Which logical volume `lvmDevice` reads, and what the choice passed over.
    private(set) var logicalVolume: LogicalVolume?

    struct LogicalVolume {
        let name: String
        let group: String
        /// Why this one: "named root", "the only logical volume holding an
        /// ext filesystem", ...
        let rule: String
        /// Every other visible volume, with what it is: "swap_1 (swap)".
        let passedOver: [String]
    }

    /// True when the offsets the filesystem uses are not the medium's, byte
    /// for byte: behind a cipher, or inside a logical volume whose extents
    /// lie wherever LVM put them. Anything that would hand the kernel an
    /// offset to read for itself must consult this first.
    var isIndirect: Bool { luksDevice != nil || lvmDevice != nil }

    let blockSize: UInt32
    let blockCount: UInt64
    let isWritable: Bool

    init?(resource: FSBlockDeviceResource, forceReadOnly: Bool, mode: Mode = .direct) {
        self.resource = resource
        self.mode = mode
        // Never trust a zero or non-power-of-two block size from the device.
        let bs = UInt32(truncatingIfNeeded: resource.blockSize)
        guard bs >= 512, bs.nonzeroBitCount == 1 else {
            Ext4Log.error("refusing device with block size \(resource.blockSize)")
            return nil
        }
        self.blockSize = bs
        self.blockCount = resource.blockCount
        self.isWritable = resource.isWritable && !forceReadOnly

        // Two different block sizes, and the metadata I/O family cares which.
        // Its documentation says requests "must conform to any transfer
        // requirements of the underlying resource. Disk drives typically
        // require sector (physicalBlockSize) addressed operations" -- and this
        // bridge has always aligned to blockSize. That is a candidate
        // explanation for metadataRead failing with EIO here, which is why
        // .direct is what runs.
        Ext4Log.io.info("device \(resource.bsdName, privacy: .public): blockSize=\(resource.blockSize) physicalBlockSize=\(resource.physicalBlockSize) blocks=\(resource.blockCount)")

        let ctx = Unmanaged.passUnretained(self).toOpaque()
        guard let dev = ext4b_device_create(ctx, bs, resource.blockCount,
                                            !isWritable,
                                            bridgeRead, bridgeWrite, bridgeFlush) else {
            return nil
        }
        self.device = dev
    }

    deinit {
        close()
    }

    /// Serialises teardown so device/luksDevice are destroyed exactly once.
    /// close() can arrive from deinit and from an explicit call; without this
    /// a double close would ext4b_device_destroy the same handle twice.
    private let teardownLock = OSAllocatedUnfairLock()

    /// Tear down in the order the layers were built: the filesystem's device
    /// first, since destroying it can still flush through the cipher, then the
    /// logical volume above the cipher, then the decrypting layer, which
    /// zeroes its key material as it goes. Idempotent.
    func close() {
        teardownLock.withLock {
            if let device {
                ext4b_device_destroy(device)
                self.device = nil
            }
            if let lvmDevice {
                lvm_device_close(lvmDevice)
                self.lvmDevice = nil
                self.logicalVolume = nil
            }
            if let luksDevice {
                luks_device_close(luksDevice)
                self.luksDevice = nil
            }
        }
    }

    /// Rebuild the device stack with a decrypting layer in the middle.
    ///
    /// Call after `close()`: the plain device created by `init` addresses the
    /// container, header and all, and is not the one the filesystem should
    /// see. This one addresses the payload, and its block count is the payload
    /// size rather than the container size -- a filesystem told it has more
    /// blocks than exist would eventually write past the end of the medium.
    ///
    /// The caller owns `masterKey` and should zero it afterwards; this copies
    /// what it needs into the decrypting layer, which zeroes its copy on
    /// `close()`.
    func openThroughLUKS(info: luks_info, masterKey: [UInt8]) -> Bool {
        guard device == nil, luksDevice == nil else {
            Ext4Log.error("openThroughLUKS on an already-open device")
            return false
        }

        var info = info
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        let opened = masterKey.withUnsafeBufferPointer { key in
            luks_device_open(ctx, bridgeRead,
                             isWritable ? bridgeWrite : nil,
                             bridgeFlush,
                             &info, key.baseAddress, key.count)
        }
        guard let opened else {
            Ext4Log.error("could not open the decrypting device")
            return false
        }
        luksDevice = opened

        let payloadBytes = luks_payload_size(opened, blockCount * UInt64(blockSize))
        guard payloadBytes >= UInt64(blockSize) else {
            Ext4Log.error("LUKS payload is smaller than one device block")
            close()
            return false
        }

        guard let dev = ext4b_device_create(UnsafeMutableRawPointer(opened),
                                            blockSize,
                                            payloadBytes / UInt64(blockSize),
                                            !isWritable,
                                            luks_device_read,
                                            luks_device_write,
                                            luks_device_flush) else {
            close()
            return false
        }
        device = dev
        return true
    }

    // MARK: - LVM

    enum LVMOutcome {
        /// No LVM2 label: this is not a physical volume.
        case notLVM
        /// A physical volume, and nothing on it this driver will read; the
        /// sentence says why ("the LVM logical volume data is thin-provisioned,
        /// and Ext4Mac reads linear logical volumes only").
        case refused(String)
        /// `device` now reads the chosen logical volume.
        case opened(LogicalVolume)
    }

    /// Rebuild the filesystem's device on a logical volume, when what it
    /// addresses now -- the medium, or a LUKS container's payload -- is an
    /// LVM2 physical volume.
    ///
    /// The volume is the one Core/lvm/lvm.h's rule chooses (one holding ext;
    /// several: the one named root, else the largest), since FSKit presents
    /// one volume per device. The new device is read-only whatever the media
    /// allows: LVM is read, never written.
    ///
    /// On anything but `.opened` the stack is as it was.
    func openThroughLVM() -> LVMOutcome {
        guard lvmDevice == nil, device != nil else {
            Ext4Log.error("openThroughLVM on a device that is closed or already a logical volume")
            return .refused("the device could not be opened")
        }
        let bytes = blockCount * UInt64(blockSize)
        let ctx: UnsafeMutableRawPointer
        let read: ext4b_read_fn
        let size: UInt64
        if let luksDevice {
            ctx = UnsafeMutableRawPointer(luksDevice)
            read = luks_device_read
            size = luks_payload_size(luksDevice, bytes)
        } else {
            ctx = Unmanaged.passUnretained(self).toOpaque()
            read = bridgeRead
            size = bytes
        }

        var why = [CChar](repeating: 0, count: Int(LVM_REASON_MAX))
        var vg: OpaquePointer?
        let status = lvm_read(ctx, read, size, &vg, &why, why.count)
        guard let vg else {
            return status == LVM_NOT_LVM ? .notLVM : .refused(String(cString: why))
        }
        defer { lvm_vg_free(vg) }

        var choice = lvm_choice()
        let chosen = lvm_choose(vg, ctx, read, blockSize, &choice)
        let reason = Self.text(&choice.reason)
        guard chosen == LVM_OK, choice.index >= 0 else {
            return .refused(reason.isEmpty ? "nothing in this LVM volume group can be read" : reason)
        }
        guard let mapper = lvm_device_open(ctx, read, vg, UInt32(choice.index), &why, why.count) else {
            return .refused(String(cString: why))
        }
        let lvBytes = lvm_device_size(mapper)
        guard lvBytes >= UInt64(blockSize) else {
            lvm_device_close(mapper)
            return .refused("the LVM logical volume is smaller than one device block")
        }

        // The device built so far addresses the physical volume, which is
        // not what the filesystem should see. Replace it; the layers below
        // (the bridge, the cipher) stay as they are. The new one is built
        // before the old one goes, so a failure leaves the stack as it was,
        // as promised above: this used to destroy first and then close()
        // everything, the cipher included.
        guard let dev = ext4b_device_create(UnsafeMutableRawPointer(mapper),
                                            blockSize,
                                            lvBytes / UInt64(blockSize),
                                            true,
                                            lvm_device_read,
                                            lvm_device_write,
                                            lvm_device_flush) else {
            lvm_device_close(mapper)
            return .refused("the device could not be opened")
        }
        teardownLock.withLock {
            if let device {
                ext4b_device_destroy(device)
                self.device = nil
            }
        }
        lvmDevice = mapper
        device = dev
        let passed = Self.text(&choice.passed_over)
        let lv = LogicalVolume(name: Self.text(&choice.name),
                               group: Self.text(&choice.vg_name),
                               rule: Self.text(&choice.rule),
                               passedOver: passed.isEmpty ? [] : passed.components(separatedBy: ", "))
        logicalVolume = lv
        Ext4Log.info("LVM: reading \(lv.group)/\(lv.name) (\(lv.rule))"
                     + (lv.passedOver.isEmpty ? "" : "; passed over \(passed)"))
        return .opened(lv)
    }

    /// A NUL-terminated C array imported as a tuple, as a String.
    private static func text<T>(_ field: inout T) -> String {
        withUnsafeBytes(of: &field) { raw in
            String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
        }
    }

    // MARK: - LUKS

    /// Read a LUKS header from the start of the device, if there is one.
    ///
    /// Deliberately separate from `ext4b_probe`: a LUKS container is not a
    /// filesystem, it is a block layer wrapped around one, so it is recognised
    /// before the filesystem probe ever gets a look at the bytes.
    ///
    /// Returns nil when the device carries no LUKS magic at all -- the common
    /// case, and not an error. A container we recognise but cannot open comes
    /// back with its status set, so the caller can say why.
    /// Turn a passphrase into the container's master key.
    ///
    /// The expensive half of LUKS: LUKS2 defaults ask for a gigabyte of memory
    /// and several seconds of it. Kept separate from opening the device so it
    /// can be done somewhere better suited than a sandboxed extension.
    ///
    /// The caller owns the returned bytes and must zero them.
    func unlockLUKS(info: luks_info, passphrase: [UInt8]) -> [UInt8]? {
        var info = info
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        var key = [UInt8](repeating: 0, count: Int(LUKS_MAX_MASTER_KEY))
        var length = 0

        let status = passphrase.withUnsafeBufferPointer { pass in
            key.withUnsafeMutableBufferPointer { out in
                luks_unlock(ctx, bridgeRead, &info,
                            pass.baseAddress, pass.count,
                            out.baseAddress, &length)
            }
        }
        guard status == LUKS_OK, length > 0, length <= key.count else {
            // Never says which slot, how far it got, or anything derived from
            // the passphrase -- only that it did not open.
            Ext4Log.error("LUKS unlock failed: \(String(cString: luks_strstatus(status)))")
            key.resetBytes(in: 0..<key.count)
            return nil
        }
        let result = Array(key[0..<length])
        key.resetBytes(in: 0..<key.count)
        return result
    }

    /// Raw bytes from the start of the media, below any decryption.
    ///
    /// Only for copying out a LUKS header. It deliberately does not go through
    /// the device stack: at the moment it is called there is no cipher in
    /// place, and there is no filesystem to read through either.
    func readForHeaderExport(into buffer: UnsafeMutableRawPointer,
                             offset: UInt64, count: Int) -> Int32 {
        read(into: buffer, offset: offset, count: count)
    }

    func probeLUKS() -> (status: luks_status, info: luks_info)? {
        var info = luks_info()
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        let status = luks_probe(ctx, bridgeRead, &info)
        guard status != LUKS_NOT_LUKS else { return nil }
        return (status, info)
    }

    // MARK: - I/O actually performed against the resource

    // MARK: - Alignment
    //
    // FSKit's metadata I/O is block-addressed: offset and length must both be
    // multiples of the device block size. lwext4 does not honour that -- the
    // very first thing it does is read the 1024-byte superblock at offset 1024,
    // which is unaligned on any device with 4 KiB blocks. Requests are
    // therefore widened to block boundaries here and the caller's slice copied
    // out of the aligned window.

    private func alignedWindow(offset: UInt64, count: Int) -> (start: UInt64, length: Int, shift: Int) {
        let bs = UInt64(blockSize)
        let start = (offset / bs) * bs
        let end = offset + UInt64(count)
        let alignedEnd = ((end + bs - 1) / bs) * bs
        return (start, Int(alignedEnd - start), Int(offset - start))
    }

    fileprivate func read(into buffer: UnsafeMutableRawPointer,
                          offset: UInt64, count: Int) -> Int32 {
        let w = alignedWindow(offset: offset, count: count)
        do {
            if w.shift == 0 && w.length == count {
                let dst = UnsafeMutableRawBufferPointer(start: buffer, count: count)
                try readRaw(into: dst, at: off_t(offset), length: count)
            } else {
                var scratch = [UInt8](repeating: 0, count: w.length)
                try scratch.withUnsafeMutableBytes { raw in
                    try readRaw(into: raw, at: off_t(w.start), length: w.length)
                }
                scratch.withUnsafeBytes { raw in
                    buffer.copyMemory(from: raw.baseAddress! + w.shift, byteCount: count)
                }
            }
            return 0
        } catch {
            Ext4Log.io.error("read \(count)B @\(offset) (aligned \(w.length)B @\(w.start)) failed: \(error.localizedDescription, privacy: .public)")
            return EIO
        }
    }

    fileprivate func write(from buffer: UnsafeRawPointer,
                           offset: UInt64, count: Int) -> Int32 {
        guard isWritable else { return EROFS }
        let w = alignedWindow(offset: offset, count: count)
        do {
            if w.shift == 0 && w.length == count {
                let src = UnsafeRawBufferPointer(start: buffer, count: count)
                try writeRaw(from: src, at: off_t(offset), length: count)
            } else {
                // Partial block: read the surrounding blocks, patch in the
                // caller's bytes, write the whole window back. Skipping the
                // read would zero the bytes either side of the update.
                var scratch = [UInt8](repeating: 0, count: w.length)
                try scratch.withUnsafeMutableBytes { raw in
                    try readRaw(into: raw, at: off_t(w.start), length: w.length)
                }
                scratch.withUnsafeMutableBytes { raw in
                    (raw.baseAddress! + w.shift).copyMemory(from: buffer, byteCount: count)
                }
                try scratch.withUnsafeBytes { raw in
                    try writeRaw(from: raw, at: off_t(w.start), length: w.length)
                }
            }
            return 0
        } catch {
            Ext4Log.io.error("write \(count)B @\(offset) (aligned \(w.length)B @\(w.start)) failed: \(error.localizedDescription, privacy: .public)")
            return EIO
        }
    }

    /// The barrier hook the journal calls at every commit point -- and, with
    /// `.direct`, deliberately a no-op.
    ///
    /// With `.direct` the bytes have already been handed to the device
    /// synchronously through FSKit's raw descriptor; the only cache left
    /// between the journal and the medium is the drive's own. There is no way
    /// to flush that one from this sandbox (`metadataFlush` fails with EIO
    /// for this module, and the sandbox denies every disk ioctl by name), and
    /// remeasurement says it does not matter on this write path: twenty
    /// mid-write pulls across five drives -- including an NVMe SSD behind a
    /// bridge chip, and with a privileged helper daemon issuing real
    /// DKIOCSYNCHRONIZE barriers as the control arm -- all recovered by
    /// journal replay to an e2fsck-clean filesystem, barriered and
    /// unbarriered alike. That daemon was removed on the strength of the
    /// measurement; Tests/run_pull_tests.sh is how to repeat it, and
    /// docs/STATUS.md holds the numbers.
    fileprivate func flush() -> Int32 {
        guard isWritable else { return 0 }

        if mode == .metadataCache {
            do {
                try resource.metadataFlush()
            } catch {
                Ext4Log.io.error("metadata flush failed: \(error.localizedDescription, privacy: .public)")
                return EIO
            }
        }
        return 0
    }

    // MARK: - The two I/O families

    // A short count from the resource is a failure here, not a partial
    // success: the core asked for exactly the blocks it needs, a short read
    // leaves the tail of the buffer stale, and a short write was reported to
    // the journal as durable. Both used to be discarded with `_ =`.
    private struct ShortIO: Error {}

    /// What the device is actually doing, in the only place that can see it.
    ///
    /// A copy that takes far longer than the medium should need has three
    /// candidate homes -- the number of commands we issue, the size of each,
    /// and how long the device takes to answer -- and from outside the
    /// extension they are indistinguishable. Guessing between them costs a
    /// hardware iteration every time. These counters make the mount say it:
    /// a line per 32 MiB with the rate over that span, and the largest single
    /// write in it, which is what separates "steadily slow" from "fast with
    /// stalls". Info level, a few lines per copy, and nothing on the path but
    /// two clock reads per command.
    private struct IOMeter {
        var ops = 0
        var bytes = 0
        var nanos: UInt64 = 0
        var maxNanos: UInt64 = 0
        var reportedBytes = 0

        static let reportEvery = 32 << 20

        mutating func record(bytes n: Int, nanos dt: UInt64) {
            ops += 1
            bytes += n
            nanos += dt
            if dt > maxNanos { maxNanos = dt }
        }

        /// Returns a line to log when enough has gone by to be worth one.
        mutating func due(_ what: String) -> String? {
            guard bytes - reportedBytes >= Self.reportEvery else { return nil }
            reportedBytes = bytes
            let secs = Double(nanos) / 1e9
            let mbps = secs > 0 ? (Double(bytes) / 1_048_576.0) / secs : 0
            let avgUs = ops > 0 ? Double(nanos) / Double(ops) / 1000.0 : 0
            let line = String(format:
                "%@: %d ops, %.0f MB, %.1f MB/s in the device, avg %.0f us, max %.0f ms",
                what, ops, Double(bytes) / 1_048_576.0, mbps, avgUs,
                Double(maxNanos) / 1e6)
            return line
        }
    }

    private var writeMeter = IOMeter()
    private var readMeter = IOMeter()

    private func readRaw(into buf: UnsafeMutableRawBufferPointer,
                         at offset: off_t, length: Int) throws {
        switch mode {
        case .direct:
            let t0 = DispatchTime.now().uptimeNanoseconds
            let got = try resource.read(into: buf, startingAt: offset, length: length)
            readMeter.record(bytes: length,
                             nanos: DispatchTime.now().uptimeNanoseconds - t0)
            if let line = readMeter.due("device reads") {
                Ext4Log.io.info("\(line, privacy: .public)")
            }
            guard got == length else {
                Ext4Log.io.error("short read: \(got, privacy: .public) of \(length, privacy: .public) at \(offset, privacy: .public)")
                throw ShortIO()
            }
        case .metadataCache: try resource.metadataRead(into: buf, startingAt: offset, length: length)
        }
    }

    private func writeRaw(from buf: UnsafeRawBufferPointer,
                          at offset: off_t, length: Int) throws {
        switch mode {
        case .direct:
            let t0 = DispatchTime.now().uptimeNanoseconds
            let put = try resource.write(from: buf, startingAt: offset, length: length)
            writeMeter.record(bytes: length,
                              nanos: DispatchTime.now().uptimeNanoseconds - t0)
            if let line = writeMeter.due("device writes") {
                Ext4Log.io.info("\(line, privacy: .public)")
            }
            guard put == length else {
                Ext4Log.io.error("short write: \(put, privacy: .public) of \(length, privacy: .public) at \(offset, privacy: .public)")
                throw ShortIO()
            }
        case .metadataCache:
            // Delayed so the kernel can coalesce; ordering is imposed by
            // flush() at journal commit points.
            try resource.delayedMetadataWrite(from: buf, startingAt: offset, length: length)
        }
    }
}

// MARK: - C callback trampolines
//
// These must be capture-free @convention(c) functions; the instance travels
// through the void* context pointer the core hands back to us.

private let bridgeRead: @convention(c) (UnsafeMutableRawPointer?,
                                        UnsafeMutableRawPointer?,
                                        UInt64, Int) -> Int32 = { ctx, buf, offset, count in
    guard let ctx, let buf else { return EIO }
    let bridge = Unmanaged<BlockDeviceBridge>.fromOpaque(ctx).takeUnretainedValue()
    return bridge.read(into: buf, offset: offset, count: count)
}

private let bridgeWrite: @convention(c) (UnsafeMutableRawPointer?,
                                         UnsafeRawPointer?,
                                         UInt64, Int) -> Int32 = { ctx, buf, offset, count in
    guard let ctx, let buf else { return EIO }
    let bridge = Unmanaged<BlockDeviceBridge>.fromOpaque(ctx).takeUnretainedValue()
    return bridge.write(from: buf, offset: offset, count: count)
}

private let bridgeFlush: @convention(c) (UnsafeMutableRawPointer?) -> Int32 = { ctx in
    guard let ctx else { return EIO }
    let bridge = Unmanaged<BlockDeviceBridge>.fromOpaque(ctx).takeUnretainedValue()
    return bridge.flush()
}
