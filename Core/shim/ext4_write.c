/*
 * ext4_write.c -- file data: write, truncate, preallocation, reservations; xattr writes
 * SPDX-License-Identifier: GPL-3.0-or-later
 *
 * Part of the shim; see ext4_bridge_internal.h for how it was cut.
 */

#include "ext4_bridge_internal.h"

/* ------------------------------------------------------------------ data -- */

/* How well file data is coalescing, which decides how many commands a copy
 * costs on media that charges per command. Data writes only: metadata goes
 * through the cache and is counted by the bridge's own meter, and the two
 * together are what separate "runs are short" from "most commands are
 * metadata". Reported every 32 MiB of file data. */
static struct {
    uint64_t runs;
    uint64_t blocks;
    uint64_t bytes;
    uint64_t reported;
    uint32_t longest;
} g_run_meter;

static void run_meter_record(uint32_t blocks, uint32_t bsize)
{
    g_run_meter.runs++;
    g_run_meter.blocks += blocks;
    g_run_meter.bytes  += (uint64_t)blocks * bsize;
    if (blocks > g_run_meter.longest)
        g_run_meter.longest = blocks;

    if (g_run_meter.bytes - g_run_meter.reported < (32u << 20))
        return;
    g_run_meter.reported = g_run_meter.bytes;
    bridge_logf(1, "data write runs: %llu runs, %llu MB, avg %llu blocks "
                   "(%llu KB), longest %u blocks",
                (unsigned long long)g_run_meter.runs,
                (unsigned long long)(g_run_meter.bytes >> 20),
                (unsigned long long)(g_run_meter.blocks / g_run_meter.runs),
                (unsigned long long)((g_run_meter.bytes / g_run_meter.runs) >> 10),
                g_run_meter.longest);
}

/* Issue a pending run of contiguous whole blocks as one command, and clear
 * it. Zero blocks is not an error: callers flush unconditionally. */
static int bridge_flush_run(struct ext4_blockdev *bdev, uint32_t bsize,
                            ext4_fsblk_t first, uint32_t *blocks,
                            const uint8_t *src)
{
    if (*blocks == 0)
        return EOK;

    int r = ext4_block_writebytes(bdev, (uint64_t)first * bsize, src,
                                  (*blocks) * bsize);
    /* File data goes straight to the medium, so a block that happens to be
     * resident in the cache now holds pre-write bytes -- and the partial
     * head/tail path below reads through the cache, where it would find
     * them. Refresh rather than invalidate: a resident buffer may be dirty
     * with metadata, and these are the newest bytes for this block either
     * way. Costs one lookup per block, no I/O. */
    if (r == EOK) {
        for (uint32_t i = 0; i < *blocks; i++)
            ext4_bcache_update_if_cached(bdev->bc, first + i, 0,
                                         src + (size_t)i * bsize, bsize);
    }
    run_meter_record(*blocks, bsize);
    *blocks = 0;
    return r;
}

/*
 * Give back whatever an inode holds past end-of-file.
 *
 * No transaction of its own: every caller already has one open, and the
 * trim has to land or not land with the operation that prompted it. Not an
 * error on an indirect-mapped inode -- ext2 and ext3 never reserve, because
 * the append path there hands back one block at a time whatever it is asked
 * for, so there is nothing to return.
 */
static int trim_alloc_to_size(struct ext4_fs *fs, uint32_t inode)
{
    struct ext4_inode_ref ref;
    int r = ext4_fs_get_inode_ref(fs, inode, &ref);
    if (r != EOK)
        return r;

    if (!ext4_inode_has_flag(ref.inode, EXT4_INODE_FLAG_EXTENTS)) {
        ext4_fs_put_inode_ref(&ref);
        return EOK;
    }

    /* Never touch an inode that has been freed. The table is cleared at every
     * path that deletes one, so this should be unreachable -- and it is the
     * guard that matters most, because removing space from a freed inode
     * would hand its blocks back a second time. Belt as well as braces. */
    if (ext4_inode_get_links_cnt(ref.inode) == 0 &&
        ext4_inode_get_del_time(ref.inode) != 0) {
        ext4_fs_put_inode_ref(&ref);
        return EOK;
    }

    uint32_t bsize = ext4_sb_get_block_size(&fs->sb);
    uint64_t fsize = ext4_inode_get_size(&fs->sb, ref.inode);
    uint32_t keep  = (uint32_t)((fsize + bsize - 1) / bsize);

    r = ext4_extent_remove_space(&ref, keep, EXT_MAX_BLOCKS);
    if (r == EOK)
        ref.dirty = true;

    ext4_fs_put_inode_ref(&ref);
    return r;
}

/* Drop an inode from the table without returning anything, for callers that
 * are about to make the question moot: a truncate or an unlink has already
 * dealt with the blocks, and a preallocation means the space past EOF is now
 * the caller's on purpose and must not be taken away. */
void resv_forget(ext4b_device *dev, uint32_t inode)
{
    for (unsigned i = 0; i < EXT4B_RESERVE_SLOTS; i++)
        if (dev->resv[i].inode == inode)
            dev->resv[i].inode = 0;
}

/* How far this inode's reservation reaches, or 0 if it holds none. Answering
 * from the table rather than from the extent tree is the point: walking the
 * tree to find the end of the allocation would cost a lookup per block on
 * every write, which is the cost this whole thing exists to avoid. */
static uint32_t resv_end(const ext4b_device *dev, uint32_t inode)
{
    for (unsigned i = 0; i < EXT4B_RESERVE_SLOTS; i++)
        if (dev->resv[i].inode == inode)
            return dev->resv[i].end_lblk;
    return 0;
}

/* Record how far this inode is now reserved, evicting the oldest entry if the
 * table is full. The eviction is what bounds the space in flight, so its
 * failure is reported rather than swallowed: a trim that silently did not
 * happen is a leak, and leaks are the failure mode this arrangement risks. */
static int resv_set(ext4b_device *dev, struct ext4_fs *fs,
                    uint32_t inode, uint32_t end_lblk)
{
    for (unsigned i = 0; i < EXT4B_RESERVE_SLOTS; i++) {
        if (dev->resv[i].inode == inode) {
            dev->resv[i].end_lblk = end_lblk;
            return EOK;
        }
    }
    for (unsigned i = 0; i < EXT4B_RESERVE_SLOTS; i++) {
        if (dev->resv[i].inode == 0) {
            dev->resv[i].inode = inode;
            dev->resv[i].end_lblk = end_lblk;
            return EOK;
        }
    }

    unsigned slot = dev->resv_next % EXT4B_RESERVE_SLOTS;
    dev->resv_next = slot + 1;
    uint32_t victim = dev->resv[slot].inode;
    dev->resv[slot].inode = inode;
    dev->resv[slot].end_lblk = end_lblk;
    return trim_alloc_to_size(fs, victim);
}

/* Everything still held, returned. Called where a volume stops accepting
 * writes: the reservations are an optimisation between one write and the
 * next, and nothing may outlive the mount that made them.
 *
 * Owns its transaction, unlike the trims above, because its one caller --
 * unmount -- sits above the transaction helpers and may have nothing open.
 * txn_begin joins an open batch rather than nesting, so this is correct
 * either way. Every slot is attempted even after one fails, and the first
 * error is the one reported: a volume half-drained is worse than a volume
 * that reports the problem. */
static int resv_release_all(ext4b_device *dev, struct ext4_fs *fs)
{
    int first_err = EOK;
    for (unsigned i = 0; i < EXT4B_RESERVE_SLOTS; i++) {
        uint32_t inode = dev->resv[i].inode;
        dev->resv[i].inode = 0;
        if (inode == 0)
            continue;
        int tr = trim_alloc_to_size(fs, inode);
        if (tr != EOK && first_err == EOK)
            first_err = tr;
    }
    return first_err;
}

int resv_drain(ext4b_device *dev, struct ext4_fs *fs)
{
    int r = txn_begin(fs);
    if (r != EOK)
        return r;
    return txn_finish(dev, fs, resv_release_all(dev, fs));
}

/*
 * Where a write lands: one question, asked for a run of logical blocks.
 *
 * ext4b_write used to answer it four ways -- the unwritten fast path, a
 * preallocated tail past i_size, a hole inside the file, an append past the
 * end -- tied together by a block count derived from i_size and a range of
 * "fresh" blocks. The append primitive read i_size for where to add, the
 * fast path advanced the count without it, and three bugs in a row lived in
 * that disagreement: a write that ran off the end of its preallocation
 * "appended" at block 0 over data it had just written; a tail landing
 * somewhere else entirely; a hole filled from a stale count.
 *
 * Here the logical block is explicit and nothing depends on i_size. The
 * answer is the physical block, how many follow it contiguously, and what
 * state they are in:
 *
 *   WMAP_WRITTEN    the file's own data: overwrite or merge in place;
 *   WMAP_UNWRITTEN  allocated, reads as zeros: write first, mark written
 *                   after -- preallocation, reservations, and on an extent
 *                   file every hole and every append, which are allocated
 *                   unwritten precisely so that they take this order;
 *   WMAP_FRESH      just given to an indirect-mapped file (ext2, ext3),
 *                   which has no unwritten state: whole blocks are written
 *                   over, a partial one is composed on zeros.
 */
enum write_kind { WMAP_WRITTEN, WMAP_UNWRITTEN, WMAP_FRESH };

struct write_map {
    ext4_fsblk_t pblk;
    uint32_t run;
    enum write_kind kind;
};

static int map_for_write(struct ext4_inode_ref *ref, bool extent_mapped,
                         uint32_t lblk, uint32_t want, struct write_map *m)
{
    m->pblk = 0;
    m->run = 0;
    m->kind = WMAP_WRITTEN;
    if (want == 0)
        want = 1;

    if (extent_mapped) {
        ext4_fsblk_t at = 0;
        uint32_t n = 0;
        bool unwr = false;
        int r = ext4_extent_map_range(ref, lblk, want, &at, &n, &unwr);
        if (r != EOK)
            return r;
        if (at == 0 || n == 0) {
            /* A hole, inside the file or past its end -- an extent map does
             * not tell them apart and nothing here needs it to. Back as much
             * of it as this write covers, unwritten, then ask again. */
            ext4_fsblk_t fb = 0;
            uint32_t gap = 0;
            bool u = false;
            r = ext4_extent_probe(ref, lblk, &fb, &gap, &u);
            if (r != EOK)
                return r;
            uint32_t ask = (gap == 0 || gap > want) ? want : gap;
            uint32_t got = 0;
            r = ext4_extent_preallocate(ref, lblk, ask, &got);
            if (got == 0)
                return r != EOK ? r : ENOSPC;
            ref->dirty = true;
            r = ext4_extent_map_range(ref, lblk, want, &at, &n, &unwr);
            if (r != EOK)
                return r;
            if (at == 0 || n == 0)
                return EIO;
        }
        m->pblk = at;
        m->run = n;
        m->kind = unwr ? WMAP_UNWRITTEN : WMAP_WRITTEN;
        return EOK;
    }

    /* Indirect-mapped: one block at a time, which is all the map offers. */
    ext4_fsblk_t at = 0;
    int r = ext4_fs_get_inode_dblk_idx(ref, lblk, &at, true);
    if (r != EOK)
        return r;
    if (at != 0) {
        m->pblk = at;
        m->run = 1;
        return EOK;
    }
    r = ext4_fs_init_inode_dblk_idx(ref, lblk, &at);
    if (r != EOK)
        return r;
    if (at == 0)
        return EIO;
    ref->dirty = true;
    m->pblk = at;
    m->run = 1;
    m->kind = WMAP_FRESH;
    return EOK;
}

int ext4b_write(ext4b_device *dev,
                uint32_t inode,
                uint64_t offset,
                const void *buf,
                size_t count,
                size_t *out_written)
{
    WRITE_PROLOGUE(dev, fs);
    if (!buf || !out_written)
        return EINVAL;

    *out_written = 0;
    if (count == 0)
        return EOK;

    int r = txn_settle_frees(dev, fs);
    if (r != EOK)
        return r;
    r = txn_begin(fs);
    if (r != EOK)
        return r;

    struct ext4_inode_ref ref;
    r = ext4_fs_get_inode_ref(fs, inode, &ref);
    if (r != EOK)
        return txn_finish(dev, fs, r);

    if (ext4_inode_is_type(&fs->sb, ref.inode, EXT4_INODE_MODE_DIRECTORY)) {
        ext4_fs_put_inode_ref(&ref);
        return txn_finish(dev, fs, EISDIR);
    }

    const uint32_t bsize = ext4_sb_get_block_size(&fs->sb);
    uint64_t fsize = ext4_inode_get_size(&fs->sb, ref.inode);

    /*
     * Refuse a write the address space cannot hold, BEFORE any of the loop
     * below runs. Two failures otherwise: the logical block number
     * (offset / bsize) is truncated to 32 bits, so an offset past bsize*2^32
     * wraps to a low block and overwrites live data; and even short of that,
     * the append-past-EOF loop walks out one block at a time, so a write at a
     * huge sparse offset spins through hundreds of millions of allocations
     * inside the volume's serial executor before it finally hits ENOSPC.
     * The ceiling is what the extent/indirect map can address: bsize * 2^32.
     */
    const uint64_t max_file_size = (uint64_t)bsize << 32;
    if (count > max_file_size || offset > max_file_size - count) {
        ext4_fs_put_inode_ref(&ref);
        return txn_finish(dev, fs, EFBIG);
    }

    /*
     * Append-only, at the level this layer can see it.
     *
     * The obvious rule -- the write must start exactly at end-of-file -- is
     * wrong here, and measurably so: through a real mount an append does not
     * arrive as a write at EOF. macOS's buffer cache rewrites whole pages, so
     * appending five bytes to a five-byte file arrives as a ten-byte write at
     * offset zero, and a strict check refuses it. The kernel does the real
     * enforcement anyway, and does it better than this layer could: with
     * UF_APPEND reported, open(2) for anything but O_APPEND fails with EPERM
     * before a byte reaches us.
     *
     * What is left worth checking is the case no cache produces: a write that
     * lies wholly inside the existing file and does not reach its end. That is
     * an overwrite by any reading, and it is refused.
     */
    if (is_immutable(&ref) ||
        (is_append_only(&ref) && offset + count < fsize)) {
        ext4_fs_put_inode_ref(&ref);
        return txn_finish(dev, fs, EPERM);
    }

    /* Blocks the file already has backing for. */
    uint32_t have_blocks = (uint32_t)((fsize + bsize - 1) / bsize);

    /*
     * Allocate ahead of this write, so the next one continues in the same
     * run rather than restarting after whichever file allocated in between.
     * See "Allocating ahead" at the top of this file for why that is the
     * thing worth fixing and what bounds it.
     *
     * The blocks are taken as unwritten, which is what preallocation means
     * everywhere else here: they read as zeros, so nothing is exposed if the
     * file is later grown over them, and the write path already has a tested
     * route through them -- it is the same one a Finder copy takes.
     *
     * Reservations are only extended, never re-walked. The table remembers
     * where each one reaches, so a write that lands inside it does no
     * allocation work at all; without that, every call would walk the
     * already-backed blocks one at a time looking for the end, which is the
     * cost this exists to avoid.
     */
    if (count >= (uint64_t)EXT4B_RESERVE_TRIGGER * bsize &&
        offset <= fsize && offset + count > fsize &&
        ext4_inode_has_flag(ref.inode, EXT4_INODE_FLAG_EXTENTS)) {
        /* `offset <= fsize` is not decoration. Without it, a sparse write at
         * a huge offset would ask for every block from end-of-file to there,
         * which is a terabyte of allocation for a one-megabyte write. This is
         * an append optimisation, and an append is what it applies to. */
        uint32_t reach = resv_end(dev, inode);
        if (reach == 0) {
            /*
             * Nothing of ours past this file's end -- so before taking any,
             * check that nothing of anyone else's is there either. Space
             * already allocated past end-of-file belongs to an explicit
             * preallocation, and extending it here would put it in the table
             * and trim it away later, undoing an fcntl the application was
             * told had succeeded. A Finder copy preallocates every file, so
             * this is the common case, not a corner.
             */
            ext4_fsblk_t at = 0;
            uint32_t run = 0;
            bool unwr = false;
            if (ext4_extent_map_range(&ref, have_blocks, 1, &at, &run,
                                      &unwr) == EOK && at != 0)
                goto no_reservation;
            reach = have_blocks;
        } else if (reach < have_blocks) {
            reach = have_blocks;
        }

        uint32_t through = (uint32_t)((offset + count + bsize - 1) / bsize);

        /* Not on a volume that is filling up: turning fragmented files into
         * fragmented free space is the worse trade, and a nearly full volume
         * is exactly where that bites. */
        uint64_t spare = ext4_sb_get_free_blocks_cnt(&fs->sb);
        if (spare <= (uint64_t)EXT4B_RESERVE_AHEAD * EXT4B_RESERVE_SLOTS * 4) {
            /*
             * Below the threshold, hold nothing. Stopping at "take no more"
             * is not enough: whatever is already held is blocks no file is
             * using, and the volume can then report itself full with them
             * still out. Measured on a 512 MB volume filled to ENOSPC one
             * file at a time -- 8 MiB less data fitted than on the same
             * volume without reservations, which is exactly one reservation
             * left holding when the threshold stopped the evictions that
             * would have returned it.
             */
            int dr = resv_release_all(dev, fs);
            if (dr != EOK) {
                ext4_fs_put_inode_ref(&ref);
                return txn_finish(dev, fs, dr);
            }
        } else if (through > reach) {
            uint32_t ask = (through - reach) + EXT4B_RESERVE_AHEAD;
            uint32_t alloc = 0;

            /* Best effort. A reservation that could not be taken -- no room,
             * a partial run -- is not a failed write; the append path below
             * allocates what it needs as it always did. But whatever WAS
             * taken has to be recorded, or it is a leak. */
            (void)ext4_extent_preallocate(&ref, reach, ask, &alloc);
            if (alloc > 0) {
                ref.dirty = true;
                int sr = resv_set(dev, fs, inode, reach + alloc);
                if (sr != EOK) {
                    /* An eviction that failed to give its blocks back. That
                     * is the one failure here worth stopping for. */
                    ext4_fs_put_inode_ref(&ref);
                    return txn_finish(dev, fs, sr);
                }
            }
        }
    }
no_reservation:
    ;

    const uint8_t *src = buf;
    size_t remaining = count;
    uint64_t pos = offset;

    /*
     * A run of physically contiguous whole blocks, written with one device
     * command.
     *
     * This loop used to issue one write per block: 25,600 commands for a
     * 100 MB file. A disk image hides that behind the page cache -- it
     * measured 57 MB/s -- while a USB stick charges a round trip for each
     * one, which is how a 100 MB copy in Finder came to look like a hang.
     * The blocks are almost always consecutive on disk, so the fix is to
     * notice: accumulate while the mapping stays contiguous and flush the
     * run in a single ext4_block_writebytes, which passes a multi-block
     * length straight to the device.
     *
     * Only whole blocks join a run. A partial head or tail is a
     * read-modify-write of one block and is issued on its own, as before.
     */
    ext4_fsblk_t run_first = 0;
    uint32_t run_blocks = 0;
    uint64_t run_bytes = 0;
    const uint8_t *run_src = NULL;

    const bool extent_mapped =
        ext4_inode_has_flag(ref.inode, EXT4_INODE_FLAG_EXTENTS);

    /*
     * Blocks just given to an indirect-mapped file whose data has not yet
     * reached the medium: the fresh ones in the pending run, and the one
     * mapped in this step.
     *
     * An extent file's new blocks are unwritten until their data lands, so a
     * write the medium refuses leaves zeros. ext2 and ext3 have no such
     * state: a block mapped into a hole is readable at once, holding
     * whatever its last owner left. Mapped and then not written, it stayed
     * -- inside the file's size a deleted file's bytes read back, past it
     * blocks hung beyond the end. So those blocks are remembered until
     * their write is known to have landed, and unmapped if it did not. A run
     * is all fresh or all not (the kind is part of what breaks one), which
     * is what lets a range of logical blocks say exactly which they are.
     */
    bool run_fresh = false;
    uint32_t unlanded_lo = 0, unlanded_n = 0;
    uint32_t step_lblk = 0, step_fresh = 0;

    /* Batch the block writes; the cache is flushed by txn_finish. */
    ext4_block_cache_write_back(&dev->bdev, 1);

    while (remaining > 0) {
        uint32_t lblk = (uint32_t)(pos / bsize);
        uint32_t in_off = (uint32_t)(pos % bsize);
        uint32_t chunk = bsize - in_off;
        if (chunk > remaining)
            chunk = (uint32_t)remaining;

        /* Whole blocks this step could cover from here; 0 for a partial
         * head or tail, which is always one block on its own. */
        uint32_t whole = (in_off == 0) ? (uint32_t)(remaining / bsize) : 0;

        struct write_map m;
        step_fresh = 0;
        r = map_for_write(&ref, extent_mapped, lblk, whole ? whole : 1, &m);
        if (r != EOK)
            break;
        if (m.kind == WMAP_FRESH) {
            step_lblk = lblk;
            step_fresh = m.run;
        }

        if (whole && m.kind == WMAP_UNWRITTEN) {
            /*
             * Whole blocks into space that is allocated but still unwritten:
             * every byte of a file macOS preallocated before copying into
             * it, every reservation a large write took ahead of itself, and
             * -- since map_for_write allocates holes this way -- every hole
             * and every append on an extent file.
             *
             * Converting an unwritten extent the usual way zeroes it first,
             * so that a reader cannot see whatever those blocks held for
             * their previous owner. When the caller is about to overwrite
             * every one of those bytes, that doubles the writing: on the
             * stick this came from, a 522 MB copy wrote 994 MB.
             *
             * The zeroing is not what makes it safe, though -- the ORDER is.
             * So take the order the kernel does: write the data while the
             * extent is still unwritten, and mark it written only
             * afterwards. A crash in between leaves the extent unwritten,
             * which reads back as zeros, exposing nothing. The conversion is
             * journalled metadata and the commit comes behind the data
             * write, so the medium learns the blocks are live only after it
             * has their contents.
             */
            uint32_t n = m.run < whole ? m.run : whole;

            /* The accumulated run belongs to a different mapping and must
             * land before this one is issued and declared live. */
            r = bridge_flush_run(&dev->bdev, bsize, run_first,
                                 &run_blocks, run_src);
            if (r != EOK) {
                /* Nothing of that run landed: it must not be counted
                 * when the loop's remains are settled below. */
                run_bytes = 0;
                break;
            }
            *out_written += run_bytes;
            run_bytes = 0;

            uint32_t bytes = n * bsize;
            r = ext4_block_writebytes(&dev->bdev,
                                      (uint64_t)m.pblk * bsize, src, bytes);
            if (r == EOK) {
                for (uint32_t i = 0; i < n; i++)
                    ext4_bcache_update_if_cached(dev->bdev.bc, m.pblk + i, 0,
                                                 src + (size_t)i * bsize,
                                                 bsize);
            }
            run_meter_record(n, bsize);
            if (r != EOK)
                break;

            /* Only now is the range allowed to read back as data. */
            r = ext4_extent_mark_written(&ref, lblk, n);
            if (r != EOK)
                break;

            *out_written += bytes;
            src       += bytes;
            pos       += bytes;
            remaining -= bytes;
            continue;
        }

        if (whole) {
            /* Whole blocks into written space, or into blocks an
             * indirect-mapped file was just given. Every byte is about to be
             * replaced, so they join the run: one device command for as long
             * as the physical blocks stay consecutive. */
            uint32_t n = m.run < whole ? m.run : whole;
            const bool fresh = (m.kind == WMAP_FRESH);
            for (uint32_t i = 0; i < n && r == EOK; i++) {
                ext4_fsblk_t fblk = m.pblk + i;
                if (run_blocks && fblk == run_first + run_blocks &&
                    fresh == run_fresh) {
                    run_blocks++;
                    run_bytes += bsize;
                } else {
                    r = bridge_flush_run(&dev->bdev, bsize, run_first,
                                         &run_blocks, run_src);
                    if (r != EOK) {
                        /* Nothing of that run landed: it must not be counted
                         * when the loop's remains are settled below. */
                        run_bytes = 0;
                        break;
                    }
                    unlanded_n = 0;
                    *out_written += run_bytes;
                    run_bytes  = bsize;
                    run_first  = fblk;
                    run_blocks = 1;
                    run_src    = src + (size_t)i * bsize;
                    run_fresh  = fresh;
                }
                if (fresh) {
                    /* In the run now: the run's fate is this block's. */
                    if (unlanded_n == 0)
                        unlanded_lo = lblk + i;
                    unlanded_n++;
                    if (step_fresh > 0) {
                        step_lblk++;
                        step_fresh--;
                    }
                }
            }
            if (r != EOK)
                break;
            src       += (size_t)n * bsize;
            pos       += (uint64_t)n * bsize;
            remaining -= (size_t)n * bsize;
            continue;
        }

        /* A partial block: flush what is pending, then write this one. */
        r = bridge_flush_run(&dev->bdev, bsize, run_first, &run_blocks,
                             run_src);
        if (r != EOK) {
            /* Nothing of that run landed: it must not be counted
             * when the loop's remains are settled below. */
            run_bytes = 0;
            break;
        }
        unlanded_n = 0;
        *out_written += run_bytes;
        run_bytes = 0;

        if (m.kind == WMAP_WRITTEN) {
            /* Merged with what the block already holds, which is this
             * file's own data. */
            r = ext4_block_writebytes(&dev->bdev,
                                      (uint64_t)m.pblk * bsize + in_off,
                                      src, chunk);
            if (r != EOK)
                break;
            ext4_bcache_update_if_cached(dev->bdev.bc, m.pblk, in_off, src,
                                         chunk);
        } else {
            /*
             * Unwritten, or just given to an indirect-mapped file. Either
             * way the medium holds nothing of this file's in that block:
             * whatever is there belongs to its previous owner, and "past
             * i_size" does not keep it private -- the next write that
             * extends the file inside this block would publish it (five
             * bytes, then one at offset 3000, read back 2,995 bytes of a
             * deleted file), and Linux takes the tail of a last block to be
             * zero. So compose the whole block -- zeros plus this chunk --
             * write it, and, for an unwritten extent, mark it written only
             * afterwards: marking first would publish the old bytes.
             */
            uint8_t *block = calloc(1, bsize);
            if (!block) {
                r = ENOMEM;
                break;
            }
            memcpy(block + in_off, src, chunk);
            r = ext4_block_writebytes(&dev->bdev, (uint64_t)m.pblk * bsize,
                                      block, bsize);
            if (r == EOK)
                ext4_bcache_update_if_cached(dev->bdev.bc, m.pblk, 0, block,
                                             bsize);
            free(block);
            if (r != EOK)
                break;
            if (m.kind == WMAP_UNWRITTEN) {
                r = ext4_extent_mark_written(&ref, lblk, 1);
                if (r != EOK)
                    break;
            }
            step_fresh = 0;
        }
        *out_written += chunk;
        src       += chunk;
        pos       += chunk;
        remaining -= chunk;
    }

    /* Whatever the loop still holds. A run counts as written only once its
     * command has been issued, so a failure here leaves those bytes out of
     * the count rather than reporting data the device never saw. */
    {
        /* Only a run that was really issued here settles the unlanded
         * blocks: one that already failed inside the loop left none
         * pending, and "nothing to flush" is not "it landed". */
        const bool pending = run_blocks > 0;
        int run_r = bridge_flush_run(&dev->bdev, bsize, run_first,
                                     &run_blocks, run_src);
        if (run_r == EOK) {
            *out_written += run_bytes;
            if (pending)
                unlanded_n = 0;
        } else if (r == EOK)
            r = run_r;
    }

    /* Take back the fresh blocks whose data never landed. Best effort: a
     * release that fails leaves what there was before this existed. */
    if (!extent_mapped && (unlanded_n > 0 || step_fresh > 0)) {
        for (uint32_t i = 0; i < unlanded_n; i++)
            (void)ext4_fs_release_inode_block(&ref, unlanded_lo + i);
        for (uint32_t i = 0; i < step_fresh; i++)
            (void)ext4_fs_release_inode_block(&ref, step_lblk + i);
        ref.dirty = true;
    }

    /* Leaving write-back mode is what issues the queued metadata writes; a
     * discarded failure here meant blocks the caller was told about never
     * landed. */
    int flush_r = ext4_block_cache_write_back(&dev->bdev, 0);

    /* Growing the file is only visible once i_size says so -- and only as far
     * as the bytes that actually landed, which is no longer the same as how
     * far the loop walked now that a run can fail after its blocks were
     * mapped. */
    {
        /* Set, not only raised: the append path moves i_size a block at a
         * time as it goes, and a write that then fails, or lands short, must
         * not leave the file ending wherever the walk had got to -- that is
         * a file grown over blocks nothing was written to. */
        uint64_t end = offset + *out_written;
        uint64_t size = (*out_written > 0 && end > fsize) ? end : fsize;
        if (ext4_inode_get_size(&fs->sb, ref.inode) != size) {
            ext4_inode_set_size(ref.inode, size);
            ref.dirty = true;
        }
    }
    if (*out_written > 0) {
        touch(fs, &ref, TOUCH_MTIME | TOUCH_CTIME);
        ref.dirty = true;
    }

    /* A partial write that made progress is still a success; the caller sees
     * how far it got. Report an error only when nothing was written -- that
     * is POSIX's short write, and ENOSPC mid-loop is its ordinary cause. A
     * failed flush is different: it invalidates the count already reported,
     * so it wins over the short-write rule. */
    if (*out_written > 0)
        r = EOK;
    if (flush_r != EOK)
        r = flush_r;

    ext4_fs_put_inode_ref(&ref);
    return txn_finish(dev, fs, r);
}

/* Zero what a grow would otherwise expose.
 *
 * "Growing leaves a hole" is true only where nothing is allocated. Blocks
 * past i_size routinely are: an append asks the extent layer for a run and
 * gets whole blocks, the write fills part of the last one, and i_size comes
 * back down to the bytes actually written -- leaving the tail of that block,
 * and any blocks the run allocated beyond it, mapped and holding whatever
 * their previous owner left there. Moving i_size back up over them publishes
 * it. Measured: write a file of a recognisable pattern, delete it, write
 * 5000 bytes to a new file and truncate that to 8192, and the deleted file's
 * bytes are readable at offsets 5000..8191.
 *
 * So the newly-covered range is zeroed wherever it is backed. Holes are left
 * alone -- they read as zeros already -- and the walk stops at the first one,
 * which is what keeps a grow to a huge size from touching a million
 * mappings: allocation past EOF is contiguous with the tail. */
static int zero_exposed_range(ext4b_device *dev, struct ext4_fs *fs,
                              struct ext4_inode_ref *ref,
                              uint64_t from, uint64_t to)
{
    const uint32_t bsize = ext4_sb_get_block_size(&fs->sb);
    uint8_t *zeros = ext4_calloc(1, bsize);
    if (!zeros)
        return ENOMEM;

    int r = EOK;
    uint64_t pos = from;
    while (pos < to) {
        uint32_t lblk = (uint32_t)(pos / bsize);
        uint32_t in_off = (uint32_t)(pos % bsize);
        uint32_t chunk = bsize - in_off;
        if (chunk > to - pos)
            chunk = (uint32_t)(to - pos);

        ext4_fsblk_t fblk = 0;
        uint32_t mapped = 0;
        bool unwritten = false;

        if (ext4_inode_has_flag(ref->inode, EXT4_INODE_FLAG_EXTENTS)) {
            uint32_t want = (uint32_t)((to - pos + bsize - 1) / bsize);
            r = ext4_extent_map_range(ref, lblk, want, &fblk, &mapped,
                                      &unwritten);
            if (r != EOK)
                break;
        } else {
            r = ext4_fs_get_inode_dblk_idx(ref, lblk, &fblk, true);
            if (r != EOK)
                break;
            mapped = fblk ? 1 : 0;
        }

        /* A hole, or an unwritten extent: both already read as zeros, and
         * nothing after a hole can be backed by this file's allocation. */
        if (fblk == 0 || mapped == 0 || unwritten)
            break;

        for (uint32_t i = 0; i < mapped && pos < to; i++) {
            uint32_t off = (i == 0) ? in_off : 0;
            uint32_t n = bsize - off;
            if (n > to - pos)
                n = (uint32_t)(to - pos);

            r = ext4_block_writebytes(&dev->bdev,
                                      (uint64_t)(fblk + i) * bsize + off,
                                      zeros, n);
            if (r != EOK)
                goto out;
            ext4_bcache_update_if_cached(dev->bdev.bc, fblk + i, off, zeros, n);
            pos += n;
        }
    }

out:
    ext4_free(zeros);
    return r;
}

int ext4b_truncate(ext4b_device *dev, uint32_t inode, uint64_t new_size)
{
    WRITE_PROLOGUE(dev, fs);

    int r = txn_begin(fs);
    if (r != EOK)
        return r;

    struct ext4_inode_ref ref;
    r = ext4_fs_get_inode_ref(fs, inode, &ref);
    if (r != EOK)
        return txn_finish(dev, fs, r);

    if (ext4_inode_is_type(&fs->sb, ref.inode, EXT4_INODE_MODE_DIRECTORY)) {
        ext4_fs_put_inode_ref(&ref);
        return txn_finish(dev, fs, EISDIR);
    }

    if (is_immutable(&ref) || is_append_only(&ref)) {
        ext4_fs_put_inode_ref(&ref);
        return txn_finish(dev, fs, EPERM);
    }

    uint64_t old_size = ext4_inode_get_size(&fs->sb, ref.inode);

    if (new_size < old_size) {
        /* A shrink frees the very blocks a write-ahead reservation was
         * pointing at, so what the table believes about this inode is stale
         * from here. Only a shrink: this forgot the reservation for every
         * truncate, and one to the same size or a larger one frees nothing --
         * so the blocks stayed on the file with nobody left to trim them, and
         * a 300 KB file ejected holding 8 MB. Every save that sets the size
         * it already has did that. */
        resv_forget(dev, inode);
        r = ext4_fs_truncate_inode(&ref, new_size);
    } else if (new_size > old_size) {
        /* Only a hole reads back as zeroes; anything already allocated past
         * i_size holds its previous owner's bytes until this clears them. */
        r = zero_exposed_range(dev, fs, &ref, old_size, new_size);
        if (r == EOK) {
            ext4_inode_set_size(ref.inode, new_size);
            ref.dirty = true;
        }
    }

    if (r == EOK && new_size != old_size)
        touch(fs, &ref, TOUCH_MTIME | TOUCH_CTIME);

    ext4_fs_put_inode_ref(&ref);
    return txn_finish(dev, fs, r);
}

int ext4b_preallocate(ext4b_device *dev,
                      uint32_t inode,
                      uint64_t offset,
                      uint64_t length,
                      uint64_t *out_allocated)
{
    WRITE_PROLOGUE(dev, fs);

    if (out_allocated)
        *out_allocated = 0;
    if (length == 0)
        return EOK;

    /* From here the space past EOF is the caller's on purpose, and an
     * eviction that trimmed it would silently undo an fcntl the application
     * was told had succeeded. The write path's own reservation, if any, is
     * subsumed by what is about to be allocated. */
    resv_forget(dev, inode);

    int r = txn_begin(fs);
    if (r != EOK)
        return r;

    struct ext4_inode_ref ref;
    r = ext4_fs_get_inode_ref(fs, inode, &ref);
    if (r != EOK)
        return txn_finish(dev, fs, r);

    if (ext4_inode_is_type(&fs->sb, ref.inode, EXT4_INODE_MODE_DIRECTORY)) {
        ext4_fs_put_inode_ref(&ref);
        return txn_finish(dev, fs, EISDIR);
    }
    if (is_immutable(&ref) || is_append_only(&ref)) {
        ext4_fs_put_inode_ref(&ref);
        return txn_finish(dev, fs, EPERM);
    }
    /* Unwritten extents are an extent-tree concept; an ext2/3 indirect file
     * has nowhere to record "allocated but not written", and the honest
     * answer is the one every filesystem without the feature gives. */
    if (!ext4_inode_has_flag(ref.inode, EXT4_INODE_FLAG_EXTENTS)) {
        ext4_fs_put_inode_ref(&ref);
        return txn_finish(dev, fs, ENOTSUP);
    }

    uint32_t bsize = ext4_sb_get_block_size(&fs->sb);
    uint64_t first = offset / bsize;
    uint64_t last  = (offset + length - 1) / bsize;
    if (last >= UINT32_MAX) {
        ext4_fs_put_inode_ref(&ref);
        return txn_finish(dev, fs, EFBIG);
    }

    uint32_t got = 0;
    r = ext4_extent_preallocate(&ref, (uint32_t)first,
                                (uint32_t)(last - first + 1), &got);
    /* The size does not move: that is the entire point. i_blocks moved with
     * every allocation (ext4_balloc maintains it), which is what getattr's
     * alloc_size reports and what makes the space visible. */
    if (got)
        ref.dirty = true;

    if (out_allocated)
        *out_allocated = (uint64_t)got * bsize;

    ext4_fs_put_inode_ref(&ref);
    return txn_finish(dev, fs, r);
}

/* Drop preallocated space past EOF -- the trim half of preallocation.
 * FSKit's contract: space preallocated without the persist flag is released
 * when the item deactivates. Everything past the size-derived block count is
 * unwritten preallocation by construction (writes always extend the size),
 * so removing from there to the end of the tree is exactly the trim. */
int ext4b_trim_preallocation(ext4b_device *dev, uint32_t inode)
{
    WRITE_PROLOGUE(dev, fs);

    int r = txn_begin(fs);
    if (r != EOK)
        return r;

    /* Whatever the write path was holding for this inode is going back in the
     * same call, so the table must not keep pointing at it -- a later
     * eviction would then trim an inode that had legitimately been given
     * space past EOF since. */
    resv_forget(dev, inode);

    return txn_finish(dev, fs, trim_alloc_to_size(fs, inode));
}

int ext4b_setattr(ext4b_device *dev,
                  uint32_t inode,
                  ext4b_setattr_mask mask,
                  const ext4b_attrs *attrs)
{
    WRITE_PROLOGUE(dev, fs);
    if (!attrs)
        return EINVAL;

    /* Resizing reallocates blocks, so route it through the truncate path
     * rather than duplicating that logic here. */
    if (mask & EXT4B_SET_SIZE) {
        int tr = ext4b_truncate(dev, inode, attrs->size);
        if (tr != EOK)
            return tr;
        mask &= ~EXT4B_SET_SIZE;
        if (mask == 0)
            return EOK;
    }

    int r = txn_begin(fs);
    if (r != EOK)
        return r;

    struct ext4_inode_ref ref;
    r = ext4_fs_get_inode_ref(fs, inode, &ref);
    if (r != EOK)
        return txn_finish(dev, fs, r);

    /* Append-only leaves attributes alone -- only the size is protected, and
     * that went through ext4b_truncate above. Immutable means what it says. */
    if (is_immutable(&ref)) {
        ext4_fs_put_inode_ref(&ref);
        return txn_finish(dev, fs, EPERM);
    }

    if (mask & EXT4B_SET_MODE) {
        uint32_t m = ext4_inode_get_mode(&fs->sb, ref.inode);
        m = (m & EXT4_INODE_MODE_TYPE_MASK) | (attrs->mode & 0x0FFF);
        ext4_inode_set_mode(&fs->sb, ref.inode, m);
    }
    if (mask & EXT4B_SET_UID)   inode_set_uid(ref.inode, attrs->uid);
    if (mask & EXT4B_SET_GID)   inode_set_gid(ref.inode, attrs->gid);
    {
        struct ext4_inode *i = ref.inode;
        if (mask & EXT4B_SET_ATIME)
            time_encode(&i->access_time, &i->atime_extra,
                        inode_has_extra(fs, i, &i->atime_extra),
                        attrs->atime, attrs->atime_ns);
        if (mask & EXT4B_SET_MTIME)
            time_encode(&i->modification_time, &i->mtime_extra,
                        inode_has_extra(fs, i, &i->mtime_extra),
                        attrs->mtime, attrs->mtime_ns);
        /* A creation time on an inode with nowhere to keep one is dropped,
         * not refused: a copy that preserves times must not fail for it. */
        if ((mask & EXT4B_SET_CRTIME) && inode_has_extra(fs, i, &i->crtime))
            time_encode(&i->crtime, &i->crtime_extra,
                        inode_has_extra(fs, i, &i->crtime_extra),
                        attrs->crtime, attrs->crtime_ns);
    }

    /* Any attribute change updates ctime, by definition. */
    touch(fs, &ref, TOUCH_CTIME);
    ref.dirty = true;

    ext4_fs_put_inode_ref(&ref);
    return txn_finish(dev, fs, EOK);
}

/* ----------------------------------------------------------- xattr write -- */


int ext4b_setxattr(ext4b_device *dev, uint32_t inode,
                   const char *name,
                   const void *value, size_t value_len)
{
    WRITE_PROLOGUE(dev, fs);
    if (!name)
        return EINVAL;

    uint8_t name_index = 0;
    size_t  short_len  = 0;
    const char *short_name = xattr_split(name, &name_index, &short_len);

    int r = txn_begin(fs);
    if (r != EOK)
        return r;

    struct ext4_inode_ref ref;
    r = ext4_fs_get_inode_ref(fs, inode, &ref);
    if (r != EOK)
        return txn_finish(dev, fs, r);

    /* Linux refuses xattr changes on both, not just immutable: an append-only
     * file whose metadata can be rewritten is not append-only. */
    if (is_immutable(&ref) || is_append_only(&ref)) {
        ext4_fs_put_inode_ref(&ref);
        return txn_finish(dev, fs, EPERM);
    }

    r = ext4_xattr_set(&ref, name_index, short_name, short_len, value, value_len);
    if (r == EOK)
        touch(fs, &ref, TOUCH_CTIME);

    ext4_fs_put_inode_ref(&ref);
    return txn_finish(dev, fs, r);
}

int ext4b_removexattr(ext4b_device *dev, uint32_t inode, const char *name)
{
    WRITE_PROLOGUE(dev, fs);
    if (!name)
        return EINVAL;

    uint8_t name_index = 0;
    size_t  short_len  = 0;
    const char *short_name = xattr_split(name, &name_index, &short_len);

    int r = txn_begin(fs);
    if (r != EOK)
        return r;

    struct ext4_inode_ref ref;
    r = ext4_fs_get_inode_ref(fs, inode, &ref);
    if (r != EOK)
        return txn_finish(dev, fs, r);

    if (is_immutable(&ref) || is_append_only(&ref)) {
        ext4_fs_put_inode_ref(&ref);
        return txn_finish(dev, fs, EPERM);
    }

    r = ext4_xattr_remove(&ref, name_index, short_name, short_len);
    if (r == EOK)
        touch(fs, &ref, TOUCH_CTIME);

    ext4_fs_put_inode_ref(&ref);
    return xattr_errno(txn_finish(dev, fs, r));
}
