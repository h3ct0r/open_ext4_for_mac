//
//  Ext4Volume+Operations.swift
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  The core VFS surface: mount, lookup, enumerate, attributes.
//  Mutating operations deliberately return EROFS until the write path lands.
//

import Foundation
import FSKit
import Ext4Core

extension Ext4Volume: FSVolume.PathConfOperations {

    var maximumLinkCount: Int { 65000 }          // ext4 EXT4_LINK_MAX
    var maximumNameLength: Int { 255 }           // EXT4_NAME_LEN
    var restrictsOwnershipChanges: Bool { true } // chown is superuser-only
    var truncatesLongNames: Bool { false }       // we reject, never silently truncate
    var maximumXattrSize: Int { fileSystemBlockSize }

    /// The largest file the block map can address: block size times 2^32
    /// logical blocks. 16 TiB at 4 KiB, but only 16 GiB at 1 KiB -- a fixed
    /// 16 TiB would have overstated a 1 KiB volume by three orders of
    /// magnitude. Matches the EFBIG ceiling the write path now enforces.
    var maximumFileSize: UInt64 { UInt64(fileSystemBlockSize) << 32 }

    /// The ext4 block size, from the superblock. Not `bridge.blockSize`,
    /// which is the DEVICE's sector size and was used for all three limits
    /// here: 512 for the largest attribute and 2 TiB for the largest file on
    /// a volume whose write path allows 16 TiB.
    var fileSystemBlockSize: Int { Int(probe.block_size) }
}

extension Ext4Volume: FSVolume.Operations {

    var supportedVolumeCapabilities: FSVolume.SupportedCapabilities {
        supportedCapabilities
    }

    /// Ask FSKit to mark the mount read-only when the volume must not be
    /// written, so the restriction is enforced at the VFS layer rather than
    /// only by our own operations returning EROFS.
    ///
    /// The setter exists because the protocol declares this read-write and a
    /// get-only property does not satisfy it -- the compiler says so, as
    /// "nearly matches optional requirement", and the property is then simply
    /// never read. FSKit only reads this once, just after `mount` replies, and
    /// the header says changing it later has no effect, so there is nothing
    /// for a setter to do.
    @available(macOS 26.4, *)
    var requestedMountOptions: FSVolume.MountOptions {
        get { isReadOnly ? .readOnly : [] }
        set { }
    }

    //
    // FSKit's own open-unlink emulation is deliberately *not* enabled.
    //
    // It works by keeping the file in the namespace under a hidden name until
    // its last close, which is the right answer for a filesystem that has no
    // way to describe "deleted but still in use" on the medium -- FAT, for
    // instance. ext4 does have one: the orphan list, which this driver now
    // maintains (see ext4b_unlink_ex and ext4b_orphan_cleanup).
    //
    // Two mechanisms would be worse than either alone. The emulation leaves a
    // real directory entry behind if the machine loses power mid-way, and it
    // is an entry only FSKit knows to clean up -- a Linux box would find a
    // stray hidden file on the volume and no reason to remove it. An orphan
    // record is invisible, and Linux, e2fsck and this driver all know what it
    // means.
    //
    // Not implementing the property at all is how the emulation stays off; the
    // header is explicit that this is the default.
    //

    /// The one core call that does not go through the executor.
    ///
    /// FSKit declares this as a synchronous property, so there is nowhere to
    /// await; blocking a kernel thread on the executor here would deadlock any
    /// time the executor is busy. It is safe because `ext4_mount_point_stats`
    /// only reads fields out of the in-memory superblock -- no block cache, no
    /// I/O. The worst outcome is a free-block count one transaction stale.
    var volumeStatistics: FSStatFSResult {
        // The FSShortName in Info.plist, as the header requires -- "ext4" for
        // all three, with the generation in the subtype below. It said
        // "ext2" or "ext3" for those volumes, a type name no module
        // registers.
        let result = FSStatFSResult(fileSystemTypeName: "ext4")
        // The personality in Info.plist: FSSubType 0, 1, 2 for ext2, ext3,
        // ext4. Never set, so every volume reported 0 -- ext2.
        result.fileSystemSubType = max(0, Int(probe.generation) - 2)
        var stats = ext4b_statfs_info()
        guard let dev = deviceIfOpen, ext4b_statfs(dev, &stats) == 0 else {
            return result
        }
        result.blockSize = Int(stats.block_size)
        result.ioSize = Int(stats.block_size)
        result.totalBlocks = stats.total_blocks
        result.availableBlocks = stats.avail_blocks
        result.freeBlocks = stats.free_blocks
        // macOS does not derive this from the other two -- it is its own
        // property, and leaving it unset made `df` and Finder report a volume
        // as 0 bytes used however full it was. Free and total were both right
        // the whole time, which is why it survived every offline test: nothing
        // below FSKit has a "used" field to be wrong about.
        result.usedBlocks = stats.total_blocks >= stats.free_blocks
                          ? stats.total_blocks - stats.free_blocks
                          : 0
        result.totalFiles = UInt64(stats.total_inodes)
        result.freeFiles = UInt64(stats.free_inodes)
        return result
    }

    // MARK: - Lifecycle

    func activate(options: FSTaskOptions) async throws -> FSItem {
        Ext4Log.volume.info("activating ext\(self.probe.generation, privacy: .public) volume, readOnly=\(self.isReadOnly, privacy: .public)")
        // Ready -> Active: the volume now has a live root.
        fileSystem?.containerStatus = FSContainerStatus.active
        // Only an actual mount gets here -- the check pass loads and unloads
        // without activating -- so this is where "read-only, and here is
        // why" is true enough to tell somebody.
        if let report = readOnlyReport {
            Ext4FileSystem.report(.degradedReadOnly, device: bridge.resource.bsdName,
                                  info: probe, reason: report.reason, lines: report.lines)
        }
        return item(for: UInt32(EXT4B_ROOT_INO))
    }

    func deactivate(options: FSDeactivateOptions = []) async throws {
        Ext4Log.volume.info("deactivating volume")
        // Active -> Ready: still loaded, but no live volume.
        fileSystem?.containerStatus = FSContainerStatus.ready
        // Belt and braces: if unmount() did not run, close here instead.
        await fileSystem?.closeVolume()
        forgetAllItems()
    }

    func mount(options: FSTaskOptions) async throws {
        // The resource was already mounted during loadResource, where the
        // feature gate ran. Nothing further is required here.
        Ext4Log.volume.debug("mount()")
    }

    func unmount() async {
        Ext4Log.volume.info("unmount()")
        // Flush, then close the volume properly. FSKit never calls
        // unloadResource for umount(8), so this is the last chance to stop the
        // journal and write back the superblock.
        // Anything unlinked but still held open has to be freed before the
        // volume closes, or it stays allocated with no name pointing at it;
        // anything owing a non-persistent preallocation trim has to give that
        // space back, for the same reason.
        await releaseAllPending()
        await drainPendingTrims()
        do {
            try await executor.run { [self] in
                try Ext4Error.check(ext4b_sync(try device), "final sync at unmount")
            }
        } catch {
            // The last write before the volume closes. If it fails, say so --
            // this used to be a silent try? and a lost sync at unmount is a
            // lost transaction the caller was told had succeeded.
            Ext4Log.error("final sync at unmount failed: \(error.localizedDescription)")
        }
        reportCoreCollisions()
        await fileSystem?.closeVolume()
    }

    /// Say out loud whether anything got into lwext4 behind the executor's back.
    ///
    /// lwext4 has no locking of its own, so this number is not a statistic: any
    /// value above zero means two threads shared a block cache and, worse, a
    /// transaction. It is reported at unmount because that is the one moment
    /// guaranteed to happen once per session, and silence here is the result
    /// worth having.
    func reportCoreCollisions() {
        let n = ext4b_core_collisions()
        if n == 0 {
            Ext4Log.volume.info("core serialisation held: no concurrent entry")
        } else {
            Ext4Log.volume.error(
                "core serialisation BROKEN: \(n, privacy: .public) concurrent entries into lwext4")
        }
    }

    func synchronize(flags: FSSyncFlags) async throws {
        guard !isReadOnly else { return }
        // Bulk, behind the writes already waiting: a sync that overtook
        // them would commit without the data it was asked to make durable.
        try await executor.run(.bulk) { [self] in
            // FSKit issues this after unmount() has already closed the volume.
            // Everything was flushed on the way out, so there is nothing left
            // to do and nothing to report.
            guard let dev = deviceIfOpen else { return }
            try Ext4Error.check(ext4b_sync(dev), "sync")
        }
    }

    // MARK: - Attributes

    func attributes(_ desired: FSItem.GetAttributesRequest,
                    of item: FSItem) async throws -> FSItem.Attributes {
        guard let ext4Item = item as? Ext4Item else { throw Ext4Error.invalid }
        let wanted = desired.wantedAttributes
        // populate() is a core call too -- it reads ".." to answer parentID --
        // so it belongs inside the executor block, not after it.
        return try await executor.run { [self] in
            let attrs = try fetchAttributes(inode: ext4Item.inode)
            let out = FSItem.Attributes()
            // A file's parent is the directory this item was reached through,
            // which the item itself remembers. Asking the table instead fell
            // back to the root for any item no longer in it.
            populate(out, from: attrs, requested: wanted,
                     parentHint: attrs.type == EXT4B_TYPE_DIR ? nil : ext4Item.parent)
            return out
        }
    }

    func setAttributes(_ request: FSItem.SetAttributesRequest,
                       on item: FSItem) async throws -> FSItem.Attributes {
        guard let ext4Item = item as? Ext4Item else { throw Ext4Error.invalid }
        try requireWritable()

        var mask: UInt32 = 0
        var attrs = ext4b_attrs()
        var consumed: FSItem.Attribute = []

        // isValid(_:) asks what the caller set; consumedAttributes REPORTS what
        // we applied. Reading consumedAttributes as the request was the whole
        // bug: it arrives empty, so every branch below was skipped and
        // setAttributes did nothing at all -- chmod, chown, utimes and
        // truncate-down alike, each returning success. A shrink is the one
        // that shows: the file keeps its old length and its old tail, so a
        // program that rewrites a file shorter leaves the difference behind.
        if request.isValid(.mode) {
            mask |= EXT4B_SET_MODE.rawValue; attrs.mode = request.mode
            consumed.insert(.mode)
        }
        if request.isValid(.uid) {
            mask |= EXT4B_SET_UID.rawValue;  attrs.uid = request.uid
            consumed.insert(.uid)
        }
        if request.isValid(.gid) {
            mask |= EXT4B_SET_GID.rawValue;  attrs.gid = request.gid
            consumed.insert(.gid)
        }
        if request.isValid(.size) {
            mask |= EXT4B_SET_SIZE.rawValue; attrs.size = request.size
            consumed.insert(.size)
        }
        if request.isValid(.accessTime) {
            mask |= EXT4B_SET_ATIME.rawValue
            attrs.atime = Int64(request.accessTime.tv_sec)
            attrs.atime_ns = UInt32(clamping: request.accessTime.tv_nsec)
            consumed.insert(.accessTime)
        }
        if request.isValid(.modifyTime) {
            mask |= EXT4B_SET_MTIME.rawValue
            attrs.mtime = Int64(request.modifyTime.tv_sec)
            // With the nanoseconds. Seconds alone made every preserved time
            // a whole second: rsync, which compares them, re-sent every file
            // on every run.
            attrs.mtime_ns = UInt32(clamping: request.modifyTime.tv_nsec)
            consumed.insert(.modifyTime)
        }
        if request.isValid(.birthTime) {
            // Never consumed before, so a copied file's Date Created was the
            // moment of the copy.
            mask |= EXT4B_SET_CRTIME.rawValue
            attrs.crtime = Int64(request.birthTime.tv_sec)
            attrs.crtime_ns = UInt32(clamping: request.birthTime.tv_nsec)
            consumed.insert(.birthTime)
        }

        // Flags can be read but not written. lwext4 offers no way to rewrite
        // the inode's flags word, and on Linux only root may clear immutable or
        // append-only in any case. A request that asks for the flags already
        // there costs nothing and is allowed through -- macOS sends those while
        // copying files. One that would really change something is refused,
        // because reporting a success that did not happen is how a user ends up
        // believing a file is unlocked when it is not.
        if request.isValid(.flags) {
            let current = try await executor.run { [self] in
                Ext4Volume.bsdFlags(from: try fetchAttributes(inode: ext4Item.inode))
            }
            // Refused only when it would lie about protection: setting or
            // clearing immutable or append-only, which this driver cannot
            // do. Anything else it cannot store -- UF_HIDDEN, nodump -- is
            // left out of consumedAttributes, which is how FSKit is told a
            // format has nowhere to keep an attribute. Throwing EPERM for
            // those failed `cp -p` and Finder copies of a hidden file that
            // every other filesystem takes.
            let guarded = UInt32(UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND)
            guard (request.flags ^ current) & guarded == 0 else {
                throw Ext4Error.posix(EPERM)
            }
            if request.flags == current { consumed.insert(.flags) }
        }

        if mask != 0 {
            let finalMask = mask
            let finalAttrs = attrs
            try await executor.run { [self] in
                var a = finalAttrs
                try Ext4Error.check(
                    ext4b_setattr(try device, ext4Item.inode,
                                  ext4b_setattr_mask(rawValue: finalMask), &a),
                    "setattr(\(ext4Item.inode))")
            }
            ext4Item.invalidate()
        }

        // Reply with the attributes that were actually changed, not an empty
        // set. FSKit rejects an incomplete setAttributes response wholesale
        // (see the note on Ext4Volume.attributes), and an empty
        // GetAttributesRequest asks populate() for nothing -- so the old code
        // returned a blank reply that the kernel could reject.
        // Report what was applied. The kernel reads this to know the request
        // was honoured, and the echo below is built from it.
        request.consumedAttributes = consumed

        let echo = FSItem.GetAttributesRequest()
        echo.wantedAttributes = consumed
        return try await self.attributes(echo, of: item)
    }

    // MARK: - Lookup and enumeration

    func lookupItem(named name: FSFileName,
                    inDirectory directory: FSItem) async throws -> (FSItem, FSFileName) {
        guard let dir = directory as? Ext4Item else { throw Ext4Error.invalid }
        guard let nameData = name.data as Data?, !nameData.isEmpty else {
            throw Ext4Error.noEntry
        }

        let (inode, stored) = try await executor.run { [self] () -> (UInt32, Data) in
            let dev = try device
            // Exact bytes first; the other canonical form only if that misses.
            var lastRC: Int32 = Int32(ENOENT)
            for candidate in Self.nameCandidates(nameData) {
                var found: UInt32 = 0
                var type = EXT4B_TYPE_UNKNOWN
                let rc = candidate.withUnsafeBytes { raw -> Int32 in
                    ext4b_lookup(dev, dir.inode,
                                 raw.baseAddress!.assumingMemoryBound(to: CChar.self),
                                 raw.count, &found, &type)
                }
                if rc == 0 { return (found, candidate) }
                lastRC = rc
            }
            try Ext4Error.check(lastRC)
            return (UInt32(0), nameData)
        }
        let found = self.item(for: inode)
        found.parent = dir.inode
        // The name as it is stored, which is what the second half of the
        // reply is for. When the match was the other Unicode form -- a name
        // Linux wrote composed, asked for decomposed -- this returned the
        // caller's bytes, and the kernel cached a name the directory does
        // not contain.
        return (found, stored == nameData ? name : FSFileName(data: stored))
    }

    func enumerateDirectory(_ directory: FSItem,
                            startingAt cookie: FSDirectoryCookie,
                            verifier: FSDirectoryVerifier,
                            attributes: FSItem.GetAttributesRequest?,
                            packer: FSDirectoryEntryPacker) async throws -> FSDirectoryVerifier {
        guard let dir = directory as? Ext4Item else { throw Ext4Error.invalid }

        try await executor.run { [self] in
            // The packer is only valid for the duration of this call, so it is
            // passed through the C callback via an unmanaged context pointer.
            var state = PackState(packer: packer,
                                  volume: self,
                                  wanted: attributes?.wantedAttributes,
                                  parent: dir.inode)
            let rc = try withUnsafeMutablePointer(to: &state) { statePtr -> Int32 in
                ext4b_readdir(try device, dir.inode,
                              UInt64(cookie.rawValue), packEntry, statePtr)
            }
            if let error = state.thrown { throw error }
            try Ext4Error.check(rc, "readdir(\(dir.inode))")
        }
        // Nonzero, as the header requires ("a nonzero value that reflects the
        // directory's current version"); this returned the caller's, which
        // on the first call is FSDirectoryVerifierInitial, zero. Constant,
        // because no change to the directory invalidates a cookie here: a
        // resume walks the block to the first real entry at or after it
        // (ext4b_readdir), so there is no version at which one stops working.
        return FSDirectoryVerifier(rawValue: 1)
    }

    func reclaimItem(_ item: FSItem) async throws {
        guard let ext4Item = item as? Ext4Item else { return }
        // Both this and deactivateItem can be the last word on an item,
        // depending on how it was used; releaseIfPending is idempotent so
        // whichever arrives first does the work.
        await releaseIfPending(ext4Item.inode)
        forget(ext4Item)
    }

    // MARK: - Symlinks

    func readSymbolicLink(_ item: FSItem) async throws -> FSFileName {
        guard let ext4Item = item as? Ext4Item else { throw Ext4Error.invalid }
        let target = try await executor.run { [self] in
            var buffer = [CChar](repeating: 0, count: 4096)
            var length = 0
            let rc = ext4b_readlink(try device, ext4Item.inode,
                                    &buffer, buffer.count, &length)
            try Ext4Error.check(rc, "readlink(\(ext4Item.inode))")
            guard length <= buffer.count else { throw Ext4Error.posix(ENAMETOOLONG) }
            return buffer.withUnsafeBytes { Data($0.prefix(length)) }
        }
        // The target's bytes, as stored. It went through String(cString:),
        // which replaces bytes that are not UTF-8 -- a link Linux made to a
        // Latin-1 name pointed somewhere else on this Mac.
        return FSFileName(data: target)
    }

    // MARK: - Mutating operations

    func createItem(named name: FSFileName,
                    type: FSItem.ItemType,
                    inDirectory directory: FSItem,
                    attributes: FSItem.SetAttributesRequest) async throws -> (FSItem, FSFileName) {
        guard let dir = directory as? Ext4Item else { throw Ext4Error.invalid }
        try requireWritable()

        let coreType: ext4b_item_type
        switch type {
        case .file:        coreType = EXT4B_TYPE_FILE
        case .directory:   coreType = EXT4B_TYPE_DIR
        case .fifo:        coreType = EXT4B_TYPE_FIFO
        case .socket:      coreType = EXT4B_TYPE_SOCKET
        default:           throw Ext4Error.notSupported
        }

        let nameData = try Self.nameBytes(name)
        let (mode, uid, gid) = identity.onDiskCreationAttributes(
            requested: attributes, isDirectory: type == .directory)

        let inode = try await executor.run { [self] in
            var created: UInt32 = 0
            let rc = try nameData.withUnsafeBytes { raw -> Int32 in
                ext4b_create(try device, dir.inode,
                             raw.baseAddress!.assumingMemoryBound(to: CChar.self),
                             raw.count, coreType, mode, uid, gid, &created)
            }
            try Ext4Error.check(rc, "create(\(name.debugDescription))")
            return created
        }

        dir.invalidate()
        let created = item(for: inode)
        created.parent = dir.inode
        return (created, name)
    }

    func createSymbolicLink(named name: FSFileName,
                            inDirectory directory: FSItem,
                            attributes: FSItem.SetAttributesRequest,
                            linkContents contents: FSFileName) async throws -> (FSItem, FSFileName) {
        guard let dir = directory as? Ext4Item else { throw Ext4Error.invalid }
        try requireWritable()

        let nameData = try Self.nameBytes(name)
        guard let targetData = contents.data as Data?, !targetData.isEmpty else {
            throw Ext4Error.invalid
        }
        let (_, uid, gid) = identity.onDiskCreationAttributes(
            requested: attributes, isDirectory: false)

        let inode = try await executor.run { [self] in
            let dev = try device
            var created: UInt32 = 0
            let rc = nameData.withUnsafeBytes { n -> Int32 in
                targetData.withUnsafeBytes { t -> Int32 in
                    ext4b_symlink(dev, dir.inode,
                                  n.baseAddress!.assumingMemoryBound(to: CChar.self), n.count,
                                  t.baseAddress!.assumingMemoryBound(to: CChar.self), t.count,
                                  uid, gid, &created)
                }
            }
            try Ext4Error.check(rc, "symlink")
            return created
        }

        dir.invalidate()
        let link = item(for: inode)
        link.parent = dir.inode
        return (link, name)
    }

    func createLink(to item: FSItem,
                    named name: FSFileName,
                    inDirectory directory: FSItem) async throws -> FSFileName {
        guard let target = item as? Ext4Item,
              let dir = directory as? Ext4Item else { throw Ext4Error.invalid }
        try requireWritable()

        let nameData = try Self.nameBytes(name)
        try await executor.run { [self] in
            let rc = try nameData.withUnsafeBytes { raw -> Int32 in
                ext4b_hardlink(try device, dir.inode,
                               raw.baseAddress!.assumingMemoryBound(to: CChar.self),
                               raw.count, target.inode)
            }
            try Ext4Error.check(rc, "hardlink")
        }

        target.invalidate()
        dir.invalidate()
        return name
    }

    func removeItem(_ item: FSItem,
                    named name: FSFileName,
                    fromDirectory directory: FSItem) async throws {
        guard let victim = item as? Ext4Item,
              let dir = directory as? Ext4Item else { throw Ext4Error.invalid }
        try requireWritable()

        let nameData = try Self.nameBytes(name)
        //
        // Do not free the inode here even when this was its last name.
        //
        // The kernel can still hold the file open, and it will keep sending
        // reads and writes for it afterwards. Freeing the inode now means those
        // writes allocate blocks onto an inode nothing references: the data
        // reads back correctly for the life of the descriptor, so nothing looks
        // wrong, but the blocks are never recovered and e2fsck reports
        // "Block bitmap differences" once the volume is unmounted.
        //
        // The release is deferred to deactivateItem/reclaimItem, which is when
        // FSKit tells us the last user is gone.
        //
        // Defer only for a file something still has open. Everything else is
        // freed here and now, which keeps the crash window at zero for the
        // overwhelmingly common case.
        let unreferenced = try await executor.run { [self] in
            let dev = try device
            // Deferred for every file, not only one this extension believes
            // is open. FSKit's contract for removeItem is "remove the name;
            // remove and deallocate the item in reclaimItem", and it exists
            // because the kernel still holds the item: freeing the inode
            // here let its number be given to the next file created while
            // the old FSItem was still live for it -- a watched or
            // transiently referenced file, deleted, then any new file. And
            // the old test, "is it open?", rested on a count of open calls
            // that the kernel does not promise to make one per descriptor.
            // The inode waits on the orphan list, where a crash is safe, for
            // deactivateItem or reclaimItem.
            //
            // A directory is not deferred: the orphan path is for files. Its
            // item is retired below instead.
            var kind = ext4b_attrs()
            let isDirectory = ext4b_getattr(dev, victim.inode, &kind) == 0
                           && kind.type == EXT4B_TYPE_DIR
            let defer_ = !isDirectory
            var orphaned = false
            // The entry may be stored in the other canonical form (written on
            // Linux, asked for by macOS); unlink the one that is really there.
            let nameData = storedNameBytes(nameData, inDirectory: dir.inode, device: dev)
            let rc = nameData.withUnsafeBytes { raw -> Int32 in
                ext4b_unlink_ex(dev, dir.inode,
                                raw.baseAddress!.assumingMemoryBound(to: CChar.self),
                                raw.count, defer_, &orphaned)
            }
            try Ext4Error.check(rc, "unlink")
            if isDirectory { retire(victim) }
            return orphaned
        }

        if unreferenced {
            notePendingRelease(victim.inode)
        }

        victim.invalidate()
        dir.invalidate()
    }

    func renameItem(_ item: FSItem,
                    inDirectory sourceDirectory: FSItem,
                    named sourceName: FSFileName,
                    to destinationName: FSFileName,
                    inDirectory destinationDirectory: FSItem,
                    overItem: FSItem?) async throws -> FSFileName {
        guard let src = sourceDirectory as? Ext4Item,
              let dst = destinationDirectory as? Ext4Item else { throw Ext4Error.invalid }
        try requireWritable()

        let srcData = try Self.nameBytes(sourceName)
        let dstData = try Self.nameBytes(destinationName)

        let over = overItem as? Ext4Item
        let deferred = try await executor.run { [self] () -> UInt32 in
            let dev = try device
            // The source must already exist, so resolve it to the form on
            // disk. The destination is resolved too, but only when something
            // is already there: replacing "name" must overwrite the entry
            // that is present rather than leave it beside a new one, while a
            // destination that does not exist keeps the caller's bytes and is
            // created exactly as asked.
            let srcData = storedNameBytes(srcData, inDirectory: src.inode, device: dev)
            let dstData = storedNameBytes(dstData, inDirectory: dst.inode, device: dev)
            // A file being replaced while something has it open is not
            // freed: removeItem has deferred for that case all along, and a
            // rename over a file is the same loss of its last name. Decided
            // here, inside the executor block, for removeItem's reason.
            // Whenever FSKit names an item being replaced: it still holds
            // that item, open or not (see removeItem).
            let defer_ = over != nil
            var overKind = ext4b_attrs()
            let overIsDirectory = over.map {
                ext4b_getattr(dev, $0.inode, &overKind) == 0 && overKind.type == EXT4B_TYPE_DIR
            } ?? false
            var held: UInt32 = 0
            let rc = srcData.withUnsafeBytes { s -> Int32 in
                dstData.withUnsafeBytes { d -> Int32 in
                    ext4b_rename_ex(dev,
                                    src.inode, s.baseAddress!.assumingMemoryBound(to: CChar.self), s.count,
                                    dst.inode, d.baseAddress!.assumingMemoryBound(to: CChar.self), d.count,
                                    defer_, &held)
                }
            }
            try Ext4Error.check(rc, "rename")
            // A replaced directory is freed at once; see removeItem.
            if overIsDirectory, let over { retire(over) }
            return held
        }
        if deferred != 0 {
            notePendingRelease(deferred)
        }

        // The moved item is reached through its new directory from here on:
        // the parent FSKit is told about must be that one, not the folder it
        // left.
        (item as? Ext4Item)?.parent = dst.inode
        (item as? Ext4Item)?.invalidate()
        (overItem as? Ext4Item)?.invalidate()
        src.invalidate()
        dst.invalidate()
        return destinationName
    }

    // MARK: - Helpers

    func requireWritable() throws {
        guard !isReadOnly, ext4b_is_writable(try device) else {
            throw Ext4Error.readOnly
        }
    }

    /// ext4 names are raw byte strings, not Unicode. Take the bytes FSKit gives
    /// us verbatim rather than round-tripping through String, so names that are
    /// not valid UTF-8 still work.
    /// The byte forms a name might be stored under.
    ///
    /// ext4 stores the bytes it was given and compares them exactly, which is
    /// what Linux does and what this driver does. macOS does not: everything
    /// above the syscall layer -- Finder first among them -- resolves paths in
    /// the decomposed form HFS+ imposed and APFS still normalises against. So
    /// a file written on Linux as "Português" (U+00EA, precomposed) is
    /// *displayed* by Finder and then asked for as "Portugue" + U+0302, which
    /// is a different sequence of bytes and genuinely not in the directory.
    /// Finder reports that as "one or more required items can't be found"
    /// (-43); folders fail to resolve at all, and a copy onto the volume can
    /// report a name collision against an entry it cannot then open.
    ///
    /// Resolving an existing entry therefore tries the caller's bytes first --
    /// always, so an exact match wins and two entries differing only in form
    /// stay distinct and separately reachable -- and falls back to the other
    /// canonical form. Creation is untouched: a new name is stored exactly as
    /// given, so nothing here rewrites what lands on the medium.
    ///
    /// ASCII names cannot differ between forms, so they keep the single-lookup
    /// fast path: this only ever costs a second lookup for a non-ASCII name
    /// that was not found the first time.
    static func nameCandidates(_ data: Data) -> [Data] {
        guard data.contains(where: { $0 >= 0x80 }),
              let s = String(data: data, encoding: .utf8) else { return [data] }
        var out = [data]
        for alt in [s.precomposedStringWithCanonicalMapping,
                    s.decomposedStringWithCanonicalMapping] {
            let d = Data(alt.utf8)
            if !out.contains(d) { out.append(d) }
        }
        return out
    }

    /// The bytes this directory actually stores for `data`, for operations
    /// that act on an entry that must already exist. Falls back to the
    /// caller's bytes when nothing matches, so the operation fails with the
    /// error it would have produced anyway.
    ///
    /// Must be called from inside the executor: it reaches into the core.
    func storedNameBytes(_ data: Data, inDirectory dirInode: UInt32,
                         device dev: OpaquePointer) -> Data {
        let candidates = Self.nameCandidates(data)
        guard candidates.count > 1 else { return data }
        for candidate in candidates {
            var found: UInt32 = 0
            var type = EXT4B_TYPE_UNKNOWN
            let rc = candidate.withUnsafeBytes { raw -> Int32 in
                ext4b_lookup(dev, dirInode,
                             raw.baseAddress!.assumingMemoryBound(to: CChar.self),
                             raw.count, &found, &type)
            }
            if rc == 0 { return candidate }
        }
        return data
    }

    static func nameBytes(_ name: FSFileName) throws -> Data {
        guard let data = name.data as Data?, !data.isEmpty else {
            throw Ext4Error.invalid
        }
        guard data.count <= 255 else { throw Ext4Error.posix(ENAMETOOLONG) }
        // A name containing '/' or NUL cannot exist in a directory entry.
        guard !data.contains(0x2F), !data.contains(0x00) else { throw Ext4Error.invalid }
        return data
    }
}

// MARK: - Directory packing

/// Carried through the C readdir callback. A struct rather than a class so it
/// lives on the stack for exactly the lifetime of the enumerate call.
private struct PackState {
    let packer: FSDirectoryEntryPacker
    unowned let volume: Ext4Volume
    let wanted: FSItem.Attribute?
    /// The directory being enumerated: every entry's parent, known for free.
    let parent: UInt32
    var thrown: Error?
}

private let packEntry: @convention(c) (UnsafeMutableRawPointer?,
                                       UnsafePointer<CChar>?,
                                       Int, UInt32, ext4b_item_type, UInt64) -> Bool = {
    ctx, namePtr, nameLen, inode, type, nextCookie in

    guard let ctx, let namePtr else { return false }
    let state = ctx.assumingMemoryBound(to: PackState.self)

    // ext4 stores "." and ".." as real directory entries, but the VFS layer
    // above FSKit synthesises them. Packing them as well makes every listing
    // show each twice.
    //
    // FSKit's header says the opposite -- pack both when `attributes` is nil
    // -- so this was measured rather than argued: on 2026-11-26, a live mount
    // of build 8f6fda3, `ls -fa` (raw readdir, nil attributes) showed "." and
    // ".." exactly once each in the root and in a subdirectory, with neither
    // packed here. macOS supplies them; the header's tip does not describe
    // this kernel.
    if nameLen == 1, namePtr[0] == 0x2E { return true }                       // "."
    if nameLen == 2, namePtr[0] == 0x2E, namePtr[1] == 0x2E { return true }   // ".."

    let name = FSFileName(data: Data(bytes: namePtr, count: nameLen))

    // Attributes are only fetched when the kernel actually asked for them;
    // a readdir that does not need them should not pay for an inode read each.
    var attributes: FSItem.Attributes?
    if let wanted = state.pointee.wanted {
        guard let a = try? state.pointee.volume.fetchAttributes(inode: inode) else {
            // Attributes were asked for and this entry's inode cannot be
            // read. Packing it without them hands FSKit an entry that breaks
            // its own request, and one unreadable inode could fail a whole
            // listing; leave the entry out and carry on with the rest.
            return true
        }
        let out = FSItem.Attributes()
        state.pointee.volume.populate(out, from: a, requested: wanted,
                                      parentHint: state.pointee.parent)
        attributes = out
    }

    return state.pointee.packer.packEntry(name: name,
                                          itemType: type.fsItemType,
                                          itemID: FSItem.Identifier(inode: inode),
                                          nextCookie: FSDirectoryCookie(rawValue: nextCookie),
                                          attributes: attributes)
}
