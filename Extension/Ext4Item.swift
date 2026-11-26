//
//  Ext4Item.swift
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import Foundation
import FSKit
import Ext4Core

extension FSItem.Identifier {
    /// An identifier for an ext4 inode, without the force-unwrap the direct
    /// `init(rawValue:)!` needs. ext4 inode 0 is the "no entry" sentinel and
    /// never names a real file; should one arrive from a corrupt directory it
    /// maps to `.invalid` rather than risking a trap that would take the whole
    /// extension down over one bad on-disk entry.
    init(inode: UInt32) {
        self = FSItem.Identifier(rawValue: UInt64(inode)) ?? .invalid
    }
}

/// One filesystem object, identified by its ext4 inode number.
///
/// FSKit hands these back to us on every subsequent operation, so the inode
/// number is the only state strictly required. Deliberately *not* stored: the
/// object's path. A path would be wrong for hard links (one inode, many paths)
/// and would silently go stale for every descendant when a directory is
/// renamed. Directory-entry names live on the entry, not the item.
final class Ext4Item: FSItem {

    /// ext4 inode number. Stable for the life of the object on disk, and used
    /// directly as FSKit's `fileID`.
    let inode: UInt32

    // No attribute cache. There was one, read by nothing: every attribute
    // request goes to the core, and the kernel keeps its own cache in front
    // of this. The fifteen calls that "invalidated" it did nothing.
    private let lock = NSLock()

    /// Best known parent directory inode.
    ///
    /// FSKit insists on a parentID in every attribute response, but ext4 has no
    /// back-pointer for non-directories, and a hard-linked inode genuinely has
    /// several parents. We therefore record the directory an item was reached
    /// through. Directories are exact -- their ".." entry is authoritative and
    /// is resolved on demand.
    private var parentHint: UInt32 = UInt32(EXT4B_ROOT_INO)

    var parent: UInt32 {
        get { lock.lock(); defer { lock.unlock() }; return parentHint }
        set { lock.lock(); parentHint = newValue; lock.unlock() }
    }

    private var retainedModes: FSVolume.OpenModes = []

    /// The modes this item is open with: what openItem added, less what
    /// closeItem did not retain. Empty means closed.
    var openModes: FSVolume.OpenModes {
        get { lock.lock(); defer { lock.unlock() }; return retainedModes }
        set { lock.lock(); retainedModes = newValue; lock.unlock() }
    }

    var isOpen: Bool { !openModes.isEmpty }

    init(inode: UInt32) {
        self.inode = inode
        super.init()
    }

    var fileID: FSItem.Identifier { FSItem.Identifier(inode: inode) }
}

extension ext4b_item_type {
    /// Map the core's type to FSKit's, which the kernel uses to decide which
    /// vnode operations are even legal on the object.
    var fsItemType: FSItem.ItemType {
        switch self {
        case EXT4B_TYPE_FILE:     return .file
        case EXT4B_TYPE_DIR:      return .directory
        case EXT4B_TYPE_SYMLINK:  return .symlink
        case EXT4B_TYPE_FIFO:     return .fifo
        case EXT4B_TYPE_CHARDEV:  return .charDevice
        case EXT4B_TYPE_BLOCKDEV: return .blockDevice
        case EXT4B_TYPE_SOCKET:   return .socket
        default:                  return .unknown
        }
    }
}
