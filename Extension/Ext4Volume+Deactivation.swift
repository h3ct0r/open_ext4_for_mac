//
//  Ext4Volume+Deactivation.swift
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import Foundation
import FSKit
import Ext4Core

/// The last-close notification for items FSKit has been holding on our behalf.
///
/// This is VFS's `VNOP_INACTIVE`: the kernel has stopped making immediate use
/// of an item, but has not necessarily finished with it. It pairs with
/// `enableOpenUnlinkEmulation` — an unlinked-but-open file stays in the
/// namespace until here.
extension Ext4Volume: FSVolume.ItemDeactivation {

    /// Open-unlinked files, and files carrying non-persistent preallocated
    /// space -- the two cases with actual work to do here. `.always` would
    /// add a round trip to every item the kernel finishes with for nothing.
    var itemDeactivationPolicy: FSVolume.ItemDeactivationOptions {
        [.forRemovedItems, .forPreallocatedItems]
    }

    func deactivateItem(_ item: FSItem) async throws {
        guard let ext4Item = item as? Ext4Item else { return }
        // Trim-on-close: space preallocated without the persist flag goes
        // back when the last user does.
        await trimIfPending(ext4Item.inode)
        // The point of asking for .forRemovedItems: this is the moment an
        // open-unlinked file's last user goes away, so the inode we held back
        // in removeItem can finally be freed.
        await releaseIfPending(ext4Item.inode)
        // The item stays in the table. This is VNOP_INACTIVE, not reclaim:
        // the kernel still has the vnode and the FSItem, and "a later lookup
        // rebuilds it" was the bug -- the rebuilt one is a second FSItem for
        // a file the kernel already holds one for. Every file copied with a
        // preallocation was deactivated at its last close and forgotten
        // here. reclaimItem is where an item leaves.
    }
}
