/*
 * Modified by the open_ext4_for_mac contributors, 2026. What changed and
 * why, change by change: docs/lwext4-changes.md in that project.
 *
 * Copyright (c) 2013 Grzegorz Kostka (kostka.grzegorz@gmail.com)
 *
 * HelenOS:
 * Copyright (c) 2012 Martin Sucha
 * Copyright (c) 2012 Frantisek Princ
 * All rights reserved.
 *
 * Redistribution and use in source and binary forms, with or without
 * modification, are permitted provided that the following conditions
 * are met:
 *
 * - Redistributions of source code must retain the above copyright
 *   notice, this list of conditions and the following disclaimer.
 * - Redistributions in binary form must reproduce the above copyright
 *   notice, this list of conditions and the following disclaimer in the
 *   documentation and/or other materials provided with the distribution.
 * - The name of the author may not be used to endorse or promote products
 *   derived from this software without specific prior written permission.
 *
 * THIS SOFTWARE IS PROVIDED BY THE AUTHOR ``AS IS'' AND ANY EXPRESS OR
 * IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES
 * OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE DISCLAIMED.
 * IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR ANY DIRECT, INDIRECT,
 * INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT
 * NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
 * DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
 * THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
 * (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF
 * THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
 */

/** @addtogroup lwext4
 * @{
 */
/**
 * @file  ext4_balloc.c
 * @brief Physical block allocator.
 */

#include <ext4_config.h>
#include <ext4_types.h>
#include <ext4_misc.h>
#include <ext4_errno.h>
#include <ext4_debug.h>

#include <ext4_trans.h>
#include <ext4_balloc.h>
#include <ext4_super.h>
#include <ext4_crc32.h>
#include <ext4_block_group.h>
#include <ext4_fs.h>
#include <ext4_bitmap.h>
#include <ext4_inode.h>

/**@brief Compute number of block group from block address.
 * @param s superblock pointer.
 * @param baddr Absolute address of block.
 * @return Block group index
 */
uint32_t ext4_balloc_get_bgid_of_block(struct ext4_sblock *s,
				       uint64_t baddr)
{
	if (ext4_get32(s, first_data_block) && baddr)
		baddr--;

	return (uint32_t)(baddr / ext4_get32(s, blocks_per_group));
}

/**@brief Compute the starting block address of a block group
 * @param s   superblock pointer.
 * @param bgid block group index
 * @return Block address
 */
uint64_t ext4_balloc_get_block_of_bgid(struct ext4_sblock *s,
				       uint32_t bgid)
{
	uint64_t baddr = 0;
	if (ext4_get32(s, first_data_block))
		baddr++;

	baddr += bgid * ext4_get32(s, blocks_per_group);
	return baddr;
}

#if CONFIG_META_CSUM_ENABLE
static uint32_t ext4_balloc_bitmap_csum(struct ext4_sblock *sb,
					void *bitmap)
{
	uint32_t checksum = 0;
	if (ext4_sb_feature_ro_com(sb, EXT4_FRO_COM_METADATA_CSUM)) {
		uint32_t blocks_per_group = ext4_get32(sb, blocks_per_group);

		/* First calculate crc32 checksum against fs uuid */
		checksum = ext4_sb_csum_seed(sb);
		/* Then calculate crc32 checksum against block_group_desc */
		checksum = ext4_crc32c(checksum, bitmap, blocks_per_group / 8);
	}
	return checksum;
}
#else
#define ext4_balloc_bitmap_csum(...) 0
#endif

void ext4_balloc_set_bitmap_csum(struct ext4_sblock *sb,
				 struct ext4_bgroup *bg,
				 void *bitmap __unused)
{
	int desc_size = ext4_sb_get_desc_size(sb);
	uint32_t checksum = ext4_balloc_bitmap_csum(sb, bitmap);
	uint16_t lo_checksum = to_le16(checksum & 0xFFFF),
		 hi_checksum = to_le16(checksum >> 16);

	if (!ext4_sb_feature_ro_com(sb, EXT4_FRO_COM_METADATA_CSUM))
		return;

	/* See if we need to assign a 32bit checksum */
	bg->block_bitmap_csum_lo = lo_checksum;
	if (desc_size == EXT4_MAX_BLOCK_GROUP_DESCRIPTOR_SIZE)
		bg->block_bitmap_csum_hi = hi_checksum;

}

#if CONFIG_META_CSUM_ENABLE
static bool
ext4_balloc_verify_bitmap_csum(struct ext4_sblock *sb,
			       struct ext4_bgroup *bg,
			       void *bitmap __unused)
{
	int desc_size = ext4_sb_get_desc_size(sb);
	uint32_t checksum = ext4_balloc_bitmap_csum(sb, bitmap);
	uint16_t lo_checksum = to_le16(checksum & 0xFFFF),
		 hi_checksum = to_le16(checksum >> 16);

	if (!ext4_sb_feature_ro_com(sb, EXT4_FRO_COM_METADATA_CSUM))
		return true;

	if (bg->block_bitmap_csum_lo != lo_checksum)
		return false;

	if (desc_size == EXT4_MAX_BLOCK_GROUP_DESCRIPTOR_SIZE)
		if (bg->block_bitmap_csum_hi != hi_checksum)
			return false;

	return true;
}
#else
#define ext4_balloc_verify_bitmap_csum(...) true
#endif

int ext4_balloc_free_block(struct ext4_inode_ref *inode_ref, ext4_fsblk_t baddr)
{
	struct ext4_fs *fs = inode_ref->fs;
	fs->freed_blocks++;
	struct ext4_sblock *sb = &fs->sb;

	uint32_t bg_id = ext4_balloc_get_bgid_of_block(sb, baddr);
	uint32_t index_in_group = ext4_fs_addr_to_idx_bg(sb, baddr);

	/* Load block group reference */
	struct ext4_block_group_ref bg_ref;
	int rc = ext4_fs_get_block_group_ref(fs, bg_id, &bg_ref);
	if (rc != EOK)
		return rc;

	struct ext4_bgroup *bg = bg_ref.block_group;

	/* Load block with bitmap */
	ext4_fsblk_t bitmap_block_addr =
	    ext4_bg_get_block_bitmap(bg, sb);

	struct ext4_block bitmap_block;

	rc = ext4_trans_block_get(fs->bdev, &bitmap_block, bitmap_block_addr);
	if (rc != EOK) {
		ext4_fs_put_block_group_ref(&bg_ref);
		return rc;
	}

	if (!ext4_balloc_verify_bitmap_csum(sb, bg, bitmap_block.data)) {
		ext4_dbg(DEBUG_BALLOC,
			DBG_WARN "Bitmap checksum failed."
			"Group: %" PRIu32"\n",
			bg_ref.index);
		/*
		 * Refuse rather than write through a bitmap that does not verify.
		 *
		 * This used to warn and carry on: modify the bitmap, then recompute the
		 * checksum over it and write that back -- turning a corrupt bitmap into
		 * one that verifies and destroying the only evidence in the same breath.
		 * A checksum whose failure is overwritten is worse than none, because it
		 * is trusted.
		 *
		 * Refusing a free leaks the blocks: they stay allocated with nothing
		 * pointing at them until e2fsck reclaims them. That is the intended
		 * trade. A leak is recoverable; handing the same blocks to a second file
		 * because the map said they were free is not.
		 *
		 * Only reachable on a read-write mount, which cannot happen before the
		 * journal has replayed -- WRITE_PROLOGUE returns EROFS on a read-only
		 * mount, and ext4b_mount recovers before anything else. Checksums that
		 * fail on an unrecovered volume are expected and must not land here.
		 */
		ext4_block_set(fs->bdev, &bitmap_block);
		ext4_fs_put_block_group_ref(&bg_ref);
		return EIO;
	}

	/* Modify bitmap */
	ext4_bmap_bit_clr(bitmap_block.data, index_in_group);
	ext4_balloc_set_bitmap_csum(sb, bg, bitmap_block.data);
	ext4_trans_set_block_dirty(bitmap_block.buf);

	/* Release block with bitmap */
	rc = ext4_block_set(fs->bdev, &bitmap_block);
	if (rc != EOK) {
		/* Error in saving bitmap */
		ext4_fs_put_block_group_ref(&bg_ref);
		return rc;
	}

	uint32_t block_size = ext4_sb_get_block_size(sb);

	/* Update superblock free blocks count */
	uint64_t sb_free_blocks = ext4_sb_get_free_blocks_cnt(sb);
	sb_free_blocks++;
	ext4_sb_set_free_blocks_cnt(sb, sb_free_blocks);

	/* Update inode blocks count */
	uint64_t ino_blocks = ext4_inode_get_blocks_count(sb, inode_ref->inode);
	ino_blocks -= block_size / EXT4_INODE_BLOCK_SIZE;
	ext4_inode_set_blocks_count(sb, inode_ref->inode, ino_blocks);
	inode_ref->dirty = true;

	/* Update block group free blocks count */
	uint32_t free_blocks = ext4_bg_get_free_blocks_count(bg, sb);
	free_blocks++;
	ext4_bg_set_free_blocks_count(bg, sb, free_blocks);

	bg_ref.dirty = true;

	rc = ext4_trans_try_revoke_block(fs->bdev, baddr);
	if (rc != EOK) {
		bg_ref.dirty = false;
		ext4_fs_put_block_group_ref(&bg_ref);
		return rc;
	}
	ext4_bcache_invalidate_lba(fs->bdev->bc, baddr, 1);
	/* Release block group reference */
	rc = ext4_fs_put_block_group_ref(&bg_ref);

	return rc;
}

/* Defined by the shim, which owns the logger; see ext4b_assert_fail. */
void ext4b_report_bad_free(uint64_t first, uint32_t count, uint64_t blocks);

int ext4_balloc_free_blocks(struct ext4_inode_ref *inode_ref,
			    ext4_fsblk_t first, uint32_t count)
{
	int rc = EOK;
	uint32_t blk_cnt = count;
	ext4_fsblk_t start_block = first;
	struct ext4_fs *fs = inode_ref->fs;
	fs->freed_blocks += count;
	struct ext4_sblock *sb = &fs->sb;

	/*
	 * Refuse a range that is not wholly inside the volume.
	 *
	 * The group ids below are a division, and the loop then walks from the
	 * first to the last. Nothing here checked that the last one exists, so
	 * a range running past the end of the medium -- from a corrupt extent,
	 * or an extent tree walked with a bad length -- walked group ids that
	 * do not, crediting the superblock a bitmap block's worth of free space
	 * per iteration and writing the credit into whatever the descriptor
	 * table's address arithmetic pointed at.
	 *
	 * Observed on an 8 GB volume: freeing one extent that overhung the end
	 * left the last group claiming more free blocks than the group holds,
	 * which is the shape a field volume arrived in. The blocks in such a
	 * range were never ours to free, so the honest answer is to refuse the
	 * call rather than to clamp it and free the part that happens to land.
	 */
	uint64_t blocks_cnt = ext4_sb_get_blocks_cnt(sb);
	if (count == 0)
		return EOK;
	if (first < ext4_get32(sb, first_data_block) ||
	    first >= blocks_cnt || (uint64_t)count > blocks_cnt - first) {
		/* Through the shim rather than ext4_dbg, which this build
		 * compiles out (CONFIG_DEBUG_PRINTF=0) -- and a refusal nobody
		 * can see is how a corrupt range stays unattributed. The range
		 * itself is the clue to whatever produced it, so it is what
		 * gets reported. Same arrangement as ext4b_assert_fail. */
		ext4b_report_bad_free((uint64_t)first, count, blocks_cnt);
		return EINVAL;
	}

	/* Compute indexes */
	uint32_t bg_first = ext4_balloc_get_bgid_of_block(sb, first);

	/* Compute indexes */
	uint32_t bg_last = ext4_balloc_get_bgid_of_block(sb, first + count - 1);

	/*
	 * A range that crosses a block group is normal here, and the warning
	 * that used to stand in this spot was wrong.
	 *
	 * Its premise was that without flex_bg a group begins with its own
	 * bitmaps and inode table, so no contiguous run of data blocks can
	 * reach into the next group. That holds for mke2fs, which puts the
	 * block bitmap at the first block of a group that carries no
	 * superblock backup. It does not hold for the volumes this driver
	 * formats: every group leaves three blocks free at its head, backup or
	 * not, and the allocator hands them out like any others.
	 *
	 * Measured rather than assumed. On a 256 MB volume with 1 KiB blocks,
	 * an extent runs from block 96318 for 1990 blocks, three blocks into
	 * group 12 -- and those three hold file data, e2fsck reports no
	 * errors, and the loop below already walks bg_first..bg_last freeing
	 * each group's share. The only thing wrong was the diagnostic.
	 *
	 * It stayed invisible until writes began reserving space ahead of
	 * themselves, because a run has to be long to reach a boundary at all.
	 * Patch 0059 is what made it audible, which is the point of 0059.
	 */

	/*
	 * All of it or none of it.
	 *
	 * The loop below frees one group's share and moves to the next, so a
	 * bitmap that cannot be read -- or does not verify -- in a later group
	 * used to fail the call with the earlier groups' shares already free.
	 * The caller is told only "failed", and since 0096 it answers by
	 * keeping the extent mapped as it was: over blocks the allocator may
	 * now hand to another file, and which the retry frees a second time,
	 * crediting the counters twice. Measured: an extent of 13490 blocks
	 * running from group 3 into group 4, EIO on group 4's bitmap, and
	 * after the next mount e2fsck reports "Free blocks count wrong for
	 * group #3 (15866, counted=7934)".
	 *
	 * So a range that spans groups first loads every bitmap it will touch,
	 * checks each, and holds them until the loop is done. The loop's own
	 * reads then come from the cache and cannot fail, and anything that
	 * was going to fail does so here, before a bit has changed.
	 */
	struct ext4_block *pins = NULL;
	uint32_t pinned = 0;
	if (bg_first != bg_last) {
		uint32_t groups = bg_last - bg_first + 1;
		pins = ext4_calloc(groups, sizeof(struct ext4_block));
		if (!pins)
			return ENOMEM;
		for (; pinned < groups; pinned++) {
			struct ext4_block_group_ref pre;
			rc = ext4_fs_get_block_group_ref(fs, bg_first + pinned,
							 &pre);
			if (rc != EOK)
				break;
			rc = ext4_trans_block_get(
			    fs->bdev, &pins[pinned],
			    ext4_bg_get_block_bitmap(pre.block_group, sb));
			if (rc != EOK) {
				ext4_fs_put_block_group_ref(&pre);
				break;
			}
			bool good = ext4_balloc_verify_bitmap_csum(
			    sb, pre.block_group, pins[pinned].data);
			ext4_fs_put_block_group_ref(&pre);
			if (!good) {
				ext4_block_set(fs->bdev, &pins[pinned]);
				rc = EIO;
				break;
			}
		}
		if (rc != EOK)
			goto unpin;
	}

	/* Load block group reference */
	struct ext4_block_group_ref bg_ref;
	while (bg_first <= bg_last) {

		rc = ext4_fs_get_block_group_ref(fs, bg_first, &bg_ref);
		if (rc != EOK)
			goto unpin;

		struct ext4_bgroup *bg = bg_ref.block_group;

		uint32_t idx_in_bg_first;
		idx_in_bg_first = ext4_fs_addr_to_idx_bg(sb, first);

		/* Load block with bitmap */
		ext4_fsblk_t bitmap_blk = ext4_bg_get_block_bitmap(bg, sb);

		struct ext4_block blk;
		rc = ext4_trans_block_get(fs->bdev, &blk, bitmap_blk);
		if (rc != EOK) {
			ext4_fs_put_block_group_ref(&bg_ref);
			goto unpin;
		}

		if (!ext4_balloc_verify_bitmap_csum(sb, bg, blk.data)) {
			ext4_dbg(DEBUG_BALLOC,
				DBG_WARN "Bitmap checksum failed."
				"Group: %" PRIu32"\n",
				bg_ref.index);
			/* Refuse rather than write through a bitmap that does not verify;
			 * see ext4_balloc_free_block above for why, and for what refusing
			 * costs. */
			ext4_block_set(fs->bdev, &blk);
			ext4_fs_put_block_group_ref(&bg_ref);
			rc = EIO;
			goto unpin;
		}
		uint32_t free_cnt;
		free_cnt = ext4_sb_get_block_size(sb) * 8 - idx_in_bg_first;

		/*If last block, free only count blocks*/
		free_cnt = count > free_cnt ? free_cnt : count;

		/* Modify bitmap */
		ext4_bmap_bits_free(blk.data, idx_in_bg_first, free_cnt);
		ext4_balloc_set_bitmap_csum(sb, bg, blk.data);
		ext4_trans_set_block_dirty(blk.buf);

		count -= free_cnt;
		first += free_cnt;

		/* Release block with bitmap */
		rc = ext4_block_set(fs->bdev, &blk);
		if (rc != EOK) {
			ext4_fs_put_block_group_ref(&bg_ref);
			goto unpin;
		}

		uint32_t block_size = ext4_sb_get_block_size(sb);

		/* Update superblock free blocks count */
		uint64_t sb_free_blocks = ext4_sb_get_free_blocks_cnt(sb);
		sb_free_blocks += free_cnt;
		ext4_sb_set_free_blocks_cnt(sb, sb_free_blocks);

		/* Update inode blocks count */
		uint64_t ino_blocks;
		ino_blocks = ext4_inode_get_blocks_count(sb, inode_ref->inode);
		ino_blocks -= free_cnt * (block_size / EXT4_INODE_BLOCK_SIZE);
		ext4_inode_set_blocks_count(sb, inode_ref->inode, ino_blocks);
		inode_ref->dirty = true;

		/* Update block group free blocks count */
		uint32_t free_blocks;
		free_blocks = ext4_bg_get_free_blocks_count(bg, sb);
		free_blocks += free_cnt;
		ext4_bg_set_free_blocks_count(bg, sb, free_blocks);
		bg_ref.dirty = true;

		/* Release block group reference */
		rc = ext4_fs_put_block_group_ref(&bg_ref);
		if (rc != EOK)
			goto unpin;

		bg_first++;
	}

	uint32_t i;
	for (i = 0;i < blk_cnt;i++) {
		rc = ext4_trans_try_revoke_block(fs->bdev, start_block + i);
		if (rc != EOK)
			goto unpin;

	}

	ext4_bcache_invalidate_lba(fs->bdev->bc, start_block, blk_cnt);

unpin:
	while (pinned)
		ext4_block_set(fs->bdev, &pins[--pinned]);
	if (pins)
		ext4_free(pins);
	/* All blocks released -- unless the loop above stopped on an error.
	 * That used to be an assert: one EIO on a group descriptor and the
	 * whole driver aborted mid-free. The error is in rc, and stays there:
	 * a stop used to fall through the revoke loop, which overwrote it
	 * with its own success. count != 0 with rc == EOK would be a real
	 * logic bug, so that combination still trips. */
	ext4_assert(count == 0 || rc != EOK);

	return rc;
}

/**@brief Is this block one the filesystem itself lives in?
 *
 * The allocator's search believes the bitmap, and a bitmap with the
 * superblock's bit clear -- or the descriptor table's, or the group's own
 * bitmaps or inode table -- answered with that block: a mkdir on such a volume
 * wrote its first directory block over the group descriptors, and where the
 * block was number 0 the caller asserted on it instead (ext4_fs.c, the
 * nightly's most frequent crash in 11/2026). The kernel refuses the same way,
 * in ext4_mb_mark_diskspace_used: "Allocating blocks which overlap fs
 * metadata".
 *
 * Asked BEFORE the bit is set, so a refusal changes nothing on the medium --
 * the rule a bitmap that fails its checksum already gets.
 *
 * @param sb   superblock
 * @param bg   the descriptor of the group the block was found in
 * @param addr the block the bitmap says is free
 * @return true when handing it out would overwrite filesystem metadata */
static bool ext4_balloc_is_fs_metadata(struct ext4_sblock *sb,
				       struct ext4_bgroup *bg,
				       ext4_fsblk_t addr)
{
	uint32_t bsize = ext4_sb_get_block_size(sb);
	uint64_t fdb = ext4_get32(sb, first_data_block);
	uint32_t dsc_per_blk = bsize / ext4_sb_get_desc_size(sb);
	/* The superblock is at fdb, the descriptor table right after it. */
	uint64_t gdt_last = fdb + ((uint64_t)ext4_block_group_cnt(sb) +
				   dsc_per_blk - 1) / dsc_per_blk;
	uint64_t itb = ext4_bg_get_inode_table_first_block(bg, sb);
	uint64_t itb_cnt = ((uint64_t)ext4_get32(sb, inodes_per_group) *
			    ext4_get16(sb, inode_size) + bsize - 1) / bsize;

	return addr <= gdt_last || addr >= ext4_sb_get_blocks_cnt(sb) ||
	       addr == ext4_bg_get_block_bitmap(bg, sb) ||
	       addr == ext4_bg_get_inode_bitmap(bg, sb) ||
	       (addr >= itb && addr - itb < itb_cnt);
}

int ext4_balloc_alloc_block(struct ext4_inode_ref *inode_ref,
			    ext4_fsblk_t goal,
			    ext4_fsblk_t *fblock)
{
	ext4_fsblk_t alloc = 0;
	ext4_fsblk_t bmp_blk_adr;
	uint32_t rel_blk_idx = 0;
	uint64_t free_blocks;
	int r;
	struct ext4_sblock *sb = &inode_ref->fs->sb;

	/*
	 * A goal outside the volume is no goal at all. It is derived from
	 * on-disk state -- an inode's last block, a group's first -- and a
	 * hostile image put one past the end of a 32-block volume: idx_in_bg
	 * then landed beyond blk_in_bg, and the bitmap search below ran from
	 * its start past its end, off the bitmap buffer (the fuzz smoke's
	 * crash-e3295da5, 2026-09-30). The kernel's rule, from
	 * ext4_mb_initialize_context: outside [s_first_data_block,
	 * blocks_count), start from s_first_data_block.
	 */
	if (goal < ext4_get32(sb, first_data_block) ||
	    goal >= ext4_sb_get_blocks_cnt(sb))
		goal = ext4_get32(sb, first_data_block);

	/* Load block group number for goal and relative index */
	uint32_t bg_id = ext4_balloc_get_bgid_of_block(sb, goal);
	uint32_t idx_in_bg = ext4_fs_addr_to_idx_bg(sb, goal);

	struct ext4_block b;
	struct ext4_block_group_ref bg_ref;

	/* Load block group reference */
	r = ext4_fs_get_block_group_ref(inode_ref->fs, bg_id, &bg_ref);
	if (r != EOK)
		return r;

	struct ext4_bgroup *bg = bg_ref.block_group;

	free_blocks = ext4_bg_get_free_blocks_count(bg_ref.block_group, sb);
	if (free_blocks == 0) {
		/* This group has no free blocks */
		goto goal_failed;
	}

	/* Compute indexes */
	ext4_fsblk_t first_in_bg;
	first_in_bg = ext4_balloc_get_block_of_bgid(sb, bg_ref.index);

	uint32_t first_in_bg_index;
	first_in_bg_index = ext4_fs_addr_to_idx_bg(sb, first_in_bg);

	if (idx_in_bg < first_in_bg_index)
		idx_in_bg = first_in_bg_index;

	/* Load block with bitmap */
	bmp_blk_adr = ext4_bg_get_block_bitmap(bg_ref.block_group, sb);

	r = ext4_trans_block_get(inode_ref->fs->bdev, &b, bmp_blk_adr);
	if (r != EOK) {
		ext4_fs_put_block_group_ref(&bg_ref);
		return r;
	}

	if (!ext4_balloc_verify_bitmap_csum(sb, bg, b.data)) {
		ext4_dbg(DEBUG_BALLOC,
			DBG_WARN "Bitmap checksum failed."
			"Group: %" PRIu32"\n",
			bg_ref.index);
		/* Refuse rather than write through a bitmap that does not verify;
		 * see ext4_balloc_free_block above for why, and for what refusing
		 * costs. */
		ext4_block_set(inode_ref->fs->bdev, &b);
		ext4_fs_put_block_group_ref(&bg_ref);
		return EIO;
	}

	/* Check if goal is free */
	if (ext4_bmap_is_bit_clr(b.data, idx_in_bg)) {
		if (ext4_balloc_is_fs_metadata(sb, bg,
			ext4_fs_bg_idx_to_addr(sb, idx_in_bg, bg_id)))
			goto metadata_found_free;
		ext4_bmap_bit_set(b.data, idx_in_bg);
		ext4_balloc_set_bitmap_csum(sb, bg_ref.block_group,
					    b.data);
		ext4_trans_set_block_dirty(b.buf);
		r = ext4_block_set(inode_ref->fs->bdev, &b);
		if (r != EOK) {
			ext4_fs_put_block_group_ref(&bg_ref);
			return r;
		}

		alloc = ext4_fs_bg_idx_to_addr(sb, idx_in_bg, bg_id);
		goto success;
	}

	uint32_t blk_in_bg = ext4_blocks_in_group_cnt(sb, bg_id);

	uint32_t end_idx = (idx_in_bg + 63) & ~63;
	if (end_idx > blk_in_bg)
		end_idx = blk_in_bg;

	/* Try to find free block near to goal */
	uint32_t tmp_idx;
	for (tmp_idx = idx_in_bg + 1; tmp_idx < end_idx; ++tmp_idx) {
		if (ext4_bmap_is_bit_clr(b.data, tmp_idx)) {
			if (ext4_balloc_is_fs_metadata(sb, bg,
				ext4_fs_bg_idx_to_addr(sb, tmp_idx, bg_id)))
				goto metadata_found_free;
			ext4_bmap_bit_set(b.data, tmp_idx);

			ext4_balloc_set_bitmap_csum(sb, bg, b.data);
			ext4_trans_set_block_dirty(b.buf);
			r = ext4_block_set(inode_ref->fs->bdev, &b);
			if (r != EOK) {
				ext4_fs_put_block_group_ref(&bg_ref);
				return r;
			}

			alloc = ext4_fs_bg_idx_to_addr(sb, tmp_idx, bg_id);
			goto success;
		}
	}

	/* Find free bit in bitmap */
	r = ext4_bmap_bit_find_clr(b.data, idx_in_bg, blk_in_bg, &rel_blk_idx);
	if (r == EOK) {
		if (ext4_balloc_is_fs_metadata(sb, bg,
			ext4_fs_bg_idx_to_addr(sb, rel_blk_idx, bg_id)))
			goto metadata_found_free;
		ext4_bmap_bit_set(b.data, rel_blk_idx);
		ext4_balloc_set_bitmap_csum(sb, bg_ref.block_group, b.data);
		ext4_trans_set_block_dirty(b.buf);
		r = ext4_block_set(inode_ref->fs->bdev, &b);
		if (r != EOK) {
			ext4_fs_put_block_group_ref(&bg_ref);
			return r;
		}

		alloc = ext4_fs_bg_idx_to_addr(sb, rel_blk_idx, bg_id);
		goto success;
	}

	/* No free block found yet */
	r = ext4_block_set(inode_ref->fs->bdev, &b);
	if (r != EOK) {
		ext4_fs_put_block_group_ref(&bg_ref);
		return r;
	}

goal_failed:

	r = ext4_fs_put_block_group_ref(&bg_ref);
	if (r != EOK)
		return r;

	/* Try other block groups */
	uint32_t block_group_count = ext4_block_group_cnt(sb);
	uint32_t bgid = (bg_id + 1) % block_group_count;
	uint32_t count = block_group_count;

	while (count > 0) {
		r = ext4_fs_get_block_group_ref(inode_ref->fs, bgid, &bg_ref);
		if (r != EOK)
			return r;

		struct ext4_bgroup *bg = bg_ref.block_group;
		free_blocks = ext4_bg_get_free_blocks_count(bg, sb);
		if (free_blocks == 0) {
			/* This group has no free blocks */
			goto next_group;
		}

		/* Load block with bitmap */
		bmp_blk_adr = ext4_bg_get_block_bitmap(bg, sb);
		r = ext4_trans_block_get(inode_ref->fs->bdev, &b, bmp_blk_adr);
		if (r != EOK) {
			ext4_fs_put_block_group_ref(&bg_ref);
			return r;
		}

		if (!ext4_balloc_verify_bitmap_csum(sb, bg, b.data)) {
			ext4_dbg(DEBUG_BALLOC,
				DBG_WARN "Bitmap checksum failed."
				"Group: %" PRIu32"\n",
				bg_ref.index);
			/* Refuse rather than write through a bitmap that does not verify;
			 * see ext4_balloc_free_block above for why, and for what refusing
			 * costs. */
			ext4_block_set(inode_ref->fs->bdev, &b);
			ext4_fs_put_block_group_ref(&bg_ref);
			return EIO;
		}

		/* Compute indexes */
		first_in_bg = ext4_balloc_get_block_of_bgid(sb, bgid);
		idx_in_bg = ext4_fs_addr_to_idx_bg(sb, first_in_bg);
		blk_in_bg = ext4_blocks_in_group_cnt(sb, bgid);
		first_in_bg_index = ext4_fs_addr_to_idx_bg(sb, first_in_bg);

		if (idx_in_bg < first_in_bg_index)
			idx_in_bg = first_in_bg_index;

		r = ext4_bmap_bit_find_clr(b.data, idx_in_bg, blk_in_bg,
				&rel_blk_idx);
		if (r == EOK) {
			if (ext4_balloc_is_fs_metadata(sb, bg,
				ext4_fs_bg_idx_to_addr(sb, rel_blk_idx, bgid)))
				goto metadata_found_free;
			ext4_bmap_bit_set(b.data, rel_blk_idx);
			ext4_balloc_set_bitmap_csum(sb, bg, b.data);
			ext4_trans_set_block_dirty(b.buf);
			r = ext4_block_set(inode_ref->fs->bdev, &b);
			if (r != EOK) {
				ext4_fs_put_block_group_ref(&bg_ref);
				return r;
			}

			alloc = ext4_fs_bg_idx_to_addr(sb, rel_blk_idx, bgid);
			goto success;
		}

		r = ext4_block_set(inode_ref->fs->bdev, &b);
		if (r != EOK) {
			ext4_fs_put_block_group_ref(&bg_ref);
			return r;
		}

	next_group:
		r = ext4_fs_put_block_group_ref(&bg_ref);
		if (r != EOK) {
			return r;
		}

		/* Goto next group */
		bgid = (bgid + 1) % block_group_count;
		count--;
	}

	return ENOSPC;

metadata_found_free:
	/* Nothing was changed: put back what is held and say so. */
	ext4_block_set(inode_ref->fs->bdev, &b);
	ext4_fs_put_block_group_ref(&bg_ref);
	return EIO;

success:
    /* Empty command - because of syntax */
    ;

	uint32_t block_size = ext4_sb_get_block_size(sb);

	/* Update superblock free blocks count */
	uint64_t sb_free_blocks = ext4_sb_get_free_blocks_cnt(sb);
	sb_free_blocks--;
	ext4_sb_set_free_blocks_cnt(sb, sb_free_blocks);

	/* Update inode blocks (different block size!) count */
	uint64_t ino_blocks = ext4_inode_get_blocks_count(sb, inode_ref->inode);
	ino_blocks += block_size / EXT4_INODE_BLOCK_SIZE;
	ext4_inode_set_blocks_count(sb, inode_ref->inode, ino_blocks);
	inode_ref->dirty = true;

	/* Update block group free blocks count */

	uint32_t fb_cnt = ext4_bg_get_free_blocks_count(bg_ref.block_group, sb);
	fb_cnt--;
	ext4_bg_set_free_blocks_count(bg_ref.block_group, sb, fb_cnt);

	bg_ref.dirty = true;
	r = ext4_fs_put_block_group_ref(&bg_ref);

	*fblock = alloc;
	return r;
}

int ext4_balloc_try_alloc_block(struct ext4_inode_ref *inode_ref,
				ext4_fsblk_t baddr, bool *free)
{
	int rc;

	struct ext4_fs *fs = inode_ref->fs;
	struct ext4_sblock *sb = &fs->sb;

	/* A block outside the volume is never free to take (see the goal in
	 * ext4_balloc_alloc_block): its group and bit would index past the
	 * descriptor table and the bitmap. */
	if (baddr < ext4_get32(sb, first_data_block) ||
	    baddr >= ext4_sb_get_blocks_cnt(sb)) {
		*free = false;
		return EOK;
	}

	/* Compute indexes */
	uint32_t block_group = ext4_balloc_get_bgid_of_block(sb, baddr);
	uint32_t index_in_group = ext4_fs_addr_to_idx_bg(sb, baddr);

	/* Load block group reference */
	struct ext4_block_group_ref bg_ref;
	rc = ext4_fs_get_block_group_ref(fs, block_group, &bg_ref);
	if (rc != EOK)
		return rc;

	/* Load block with bitmap */
	ext4_fsblk_t bmp_blk_addr;
	bmp_blk_addr = ext4_bg_get_block_bitmap(bg_ref.block_group, sb);

	struct ext4_block b;
	rc = ext4_trans_block_get(fs->bdev, &b, bmp_blk_addr);
	if (rc != EOK) {
		ext4_fs_put_block_group_ref(&bg_ref);
		return rc;
	}

	if (!ext4_balloc_verify_bitmap_csum(sb, bg_ref.block_group, b.data)) {
		ext4_dbg(DEBUG_BALLOC,
			DBG_WARN "Bitmap checksum failed."
			"Group: %" PRIu32"\n",
			bg_ref.index);
		/* Refuse rather than write through a bitmap that does not verify;
		 * see ext4_balloc_free_block above for why, and for what refusing
		 * costs. */
		ext4_block_set(fs->bdev, &b);
		ext4_fs_put_block_group_ref(&bg_ref);
		return EIO;
	}

	/* Check if block is free */
	*free = ext4_bmap_is_bit_clr(b.data, index_in_group);

	/* Allocate block if possible */
	if (*free) {
		ext4_bmap_bit_set(b.data, index_in_group);
		ext4_balloc_set_bitmap_csum(sb, bg_ref.block_group, b.data);
		ext4_trans_set_block_dirty(b.buf);
	}

	/* Release block with bitmap */
	rc = ext4_block_set(fs->bdev, &b);
	if (rc != EOK) {
		/* Error in saving bitmap */
		ext4_fs_put_block_group_ref(&bg_ref);
		return rc;
	}

	/* If block is not free, return */
	if (!(*free))
		goto terminate;

	uint32_t block_size = ext4_sb_get_block_size(sb);

	/* Update superblock free blocks count */
	uint64_t sb_free_blocks = ext4_sb_get_free_blocks_cnt(sb);
	sb_free_blocks--;
	ext4_sb_set_free_blocks_cnt(sb, sb_free_blocks);

	/* Update inode blocks count */
	uint64_t ino_blocks = ext4_inode_get_blocks_count(sb, inode_ref->inode);
	ino_blocks += block_size / EXT4_INODE_BLOCK_SIZE;
	ext4_inode_set_blocks_count(sb, inode_ref->inode, ino_blocks);
	inode_ref->dirty = true;

	/* Update block group free blocks count */
	uint32_t fb_cnt = ext4_bg_get_free_blocks_count(bg_ref.block_group, sb);
	fb_cnt--;
	ext4_bg_set_free_blocks_count(bg_ref.block_group, sb, fb_cnt);

	bg_ref.dirty = true;

terminate:
	return ext4_fs_put_block_group_ref(&bg_ref);
}

/**
 * @}
 */
