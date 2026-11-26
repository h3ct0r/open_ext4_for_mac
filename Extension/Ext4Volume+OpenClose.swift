//
//  Ext4Volume+OpenClose.swift
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import Foundation
import FSKit
import Ext4Core

/// Which modes each item is open with.
///
/// FSKit's open and close are not one call per descriptor: `openItem` adds
/// modes, and `closeItem` says which modes are RETAINED after it ("the set of
/// mode flags to keep after this close"). A file is closed when that set is
/// empty. This used to count calls instead -- one up per open, one down per
/// close -- which a second descriptor that adds no new mode, or a close that
/// keeps one, gets wrong in either direction.
///
/// Nothing frees an inode on the strength of this any more: every removed or
/// replaced file waits for deactivateItem or reclaimItem (see removeItem).
/// It is kept on the item, not in a table keyed by inode number, so a number
/// reused by a new file cannot inherit an old file's state.
extension Ext4Volume: FSVolume.OpenCloseOperations {

    func openItem(_ item: FSItem, modes: FSVolume.OpenModes) async throws {
        guard let ext4Item = item as? Ext4Item else { throw Ext4Error.invalid }
        ext4Item.openModes.formUnion(modes)
    }

    func closeItem(_ item: FSItem, modes: FSVolume.OpenModes) async throws {
        guard let ext4Item = item as? Ext4Item else { throw Ext4Error.invalid }
        ext4Item.openModes = modes
    }
}
