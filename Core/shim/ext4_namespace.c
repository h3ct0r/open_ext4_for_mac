/*
 * ext4_namespace.c -- transactions, timestamps, create, link, the orphan list, unlink, rename
 * SPDX-License-Identifier: GPL-3.0-or-later
 *
 * Part of the shim; see ext4_bridge_internal.h for how it was cut.
 */

#include "ext4_bridge_internal.h"

/* ============================================================== writing == */

#include <ext4_balloc.h>
#include <ext4_ialloc.h>
#include <ext4_bitmap.h>
#include <ext4_block_group.h>
#include <ext4_journal.h>
#include <ext4_dir_idx.h>
#include <ext4_trans.h>
#include <time.h>

bool ext4b_is_writable(ext4b_device *dev)
{
    return dev && dev->mounted && !dev->read_only;
}

/* --------------------------------------------------------- transactions -- */
/*
 * Mirrors lwext4's own __ext4_trans_start/stop/abort, which are static inside
 * ext4.c. We reach the same state through fs->jbd_journal / fs->curr_trans.
 */

/* The superblock's two free counts as they stood when the open transaction
 * began. One volume per process, like the transaction itself. */
static uint64_t g_txn_free_blocks;
static uint32_t g_txn_free_inodes;
/* fs->freed_blocks as it stood when the open transaction began. */
static uint64_t g_txn_freed_mark;

int txn_begin(struct ext4_fs *fs)
{
#if CONFIG_JOURNALING_ENABLE
    if (fs->jbd_journal && !fs->curr_trans) {
        struct jbd_trans *trans = jbd_journal_new_trans(fs->jbd_journal);
        if (!trans)
            return ENOMEM;
        fs->curr_trans = trans;
        atomic_store(&g_txn_owner, (uintptr_t)pthread_self());
        /* Nothing freed yet in this transaction; see txn_settle_frees. */
        g_txn_freed_mark = fs->freed_blocks;
        /* What txn_abort puts back; see there. */
        g_txn_free_blocks = ext4_sb_get_free_blocks_cnt(&fs->sb);
        g_txn_free_inodes = ext4_get32(&fs->sb, free_inodes_count);
    } else if (fs->jbd_journal) {
        /* A transaction was already open, which is the normal case under
         * batching: one transaction spans many operations before it commits.
         *
         * The owner-thread identity is NOT a concurrency signal here. The
         * executor serialises every core call onto one serial queue, but GCD
         * runs those strictly-sequential blocks on whichever pooled thread is
         * free, so a later op in the same batch legitimately runs on a
         * different thread than the one that opened the transaction. Comparing
         * pthread_self() against the batch's opener therefore fires on every
         * serial hand-off -- a false positive that says nothing about real
         * concurrency.
         *
         * Real concurrent entry -- two threads genuinely inside lwext4 at once
         * -- is caught by io_enter/io_leave around the block callbacks, which
         * every operation drives and which clear on leave. So here we simply
         * take ownership of the ongoing batch; the serial queue guarantees the
         * previous op has already returned. */
        atomic_store(&g_txn_owner, (uintptr_t)pthread_self());
    }
#endif
    return EOK;
}

static int txn_commit(struct ext4_fs *fs)
{
#if CONFIG_JOURNALING_ENABLE
    if (fs->jbd_journal && fs->curr_trans) {
        int r = jbd_journal_commit_trans(fs->jbd_journal, fs->curr_trans);
        fs->curr_trans = NULL;
        atomic_store(&g_txn_owner, 0);
        return r;
    }
#endif
    return EOK;
}

static void txn_abort(struct ext4_fs *fs)
{
#if CONFIG_JOURNALING_ENABLE
    if (fs->jbd_journal && fs->curr_trans) {
        jbd_journal_free_trans(fs->jbd_journal, fs->curr_trans, true);
        fs->curr_trans = NULL;
        atomic_store(&g_txn_owner, 0);
        /*
         * The abort discards every block the transaction dirtied, bitmaps
         * and descriptors included -- but the superblock's free counts live
         * in memory, outside the journal, and each allocation had already
         * been subtracted from them. A write that took every free block and
         * then failed left the volume saying 0 free with 100 free: df said
         * full, the next write was refused, and the unmount wrote the wrong
         * count to the medium ("Free blocks count wrong (0, counted=100)").
         */
        ext4_sb_set_free_blocks_cnt(&fs->sb, g_txn_free_blocks);
        ext4_set32(&fs->sb, free_inodes_count, g_txn_free_inodes);
    }
#endif
}

/* BRIDGE_TXN_BATCH: how many mutations may share one journal transaction.
 *
 * One was the old behaviour and it is enormously expensive. Every transaction
 * pays two write barriers -- jbd issues one either side of the commit block --
 * and a barrier is an XPC round trip to the privileged helper plus a real
 * DKIOCSYNCHRONIZE on the drive. Creating four hundred small files spent
 * fourteen seconds almost entirely on that: 36 ms per file, of which the
 * filesystem work is a rounding error.
 *
 * Linux ext4 does not work this way and never has. A transaction stays open,
 * accumulates hundreds of operations, and commits every few seconds or when
 * something asks; the barriers are paid once for the batch rather than once
 * per operation.
 *
 * Sixteen is deliberately modest. The bound that matters is journal space --
 * an over-large transaction cannot be committed at all -- and sixteen
 * operations touching a few dozen blocks each sits far inside the smallest
 * journal mkfs will create. */

/* Is the open transaction full?
 *
 * The operation count is the cheap bound and it is not the real one. lwext4's
 * jbd has no notion of a transaction being too large for the journal: it
 * allocates journal blocks from a ring as the transaction commits, and when the
 * ring runs out it purges one checkpointed transaction and carries on. With a
 * transaction big enough, that wraps into blocks the same transaction is still
 * using, and recovery then replays a log that overwrote itself. Linux avoids
 * this by reserving credits per handle up front; there is nothing equivalent
 * here.
 *
 * It is journal *size* that decides, not operation count, which is why this was
 * so easy to miss: sixteen operations were harmless on a 256 MB volume and
 * corrupted a 64 MB one, whose journal is the 4 MB minimum. The reorder suite
 * ran on the larger image and passed.
 *
 * So the real bound is the number of blocks the transaction has dirtied
 * against the journal's capacity. A quarter is deliberately cautious: each
 * dirty block needs a journal block plus descriptor and commit overhead, and
 * being wrong here corrupts filesystems rather than slowing them down.
 */
static bool txn_must_commit(ext4b_device *dev, struct ext4_fs *fs)
{
    if (dev->txn_ops >= dev->txn_batch)
        return true;

#if CONFIG_JOURNALING_ENABLE
    if (fs->jbd_journal && fs->curr_trans) {
        struct jbd_journal *jbd = fs->jbd_journal;
        uint32_t maxlen = jbd_get32(&jbd->jbd_fs->sb, maxlen);
        if (maxlen && (uint32_t)fs->curr_trans->data_cnt > maxlen / 4)
            return true;

        /* And against what the ring actually has left, not just its total
         * size: the tail is held back by committed-but-uncheckpointed
         * predecessors, so a modest transaction can still force the
         * allocator to flush a checkpoint mid-commit to make room. That is
         * safe now -- the wrap path barriers and republishes the tail --
         * but it serializes the commit behind a checkpoint flush and two
         * barriers at the worst possible moment. Committing early keeps the
         * stall out of the commit path. Each dirtied block costs a log
         * block plus tag, so half the free space is the cautious bound. */
        uint32_t first = jbd_get32(&jbd->jbd_fs->sb, first);
        if (maxlen > first) {
            uint32_t ring = maxlen - first;
            uint32_t used = (jbd->last + ring - jbd->start) % ring;
            uint32_t free_blocks = ring - used;
            if ((uint32_t)fs->curr_trans->data_cnt > free_blocks / 2)
                return true;
        }
    }
#endif
    return false;
}

/* Close a mutation.
 *
 * The transaction is no longer committed here on every call. It stays open and
 * collects the next mutation, until the batch is full or something explicitly
 * asks for durability -- ext4b_sync, or unmount. macOS calls the volume's
 * synchronize periodically, so an idle batch does not sit uncommitted
 * indefinitely.
 *
 * What this trades away is worth stating. A failed operation used to roll back
 * completely, because it was alone in its transaction and aborting it undid
 * exactly that operation. Batched with others, an abort would discard their
 * work too -- so a failure with siblings commits the batch and returns the
 * error, which can leave the failed operation's partial changes behind. That
 * is what Linux does, and the guarantee being given up was a side effect of
 * transaction-per-operation rather than a designed property; nothing tests it.
 * A failure that is alone in its transaction still rolls back exactly as
 * before, and most do: almost every error path here returns before touching
 * anything.
 *
 * On a journalled volume no barrier is issued here at all. jbd already
 * barriers either side of the commit block, so once the commit returns the
 * transaction is on the medium and a crash replays it. Without a journal there
 * is nothing to replay, so the barrier there is the only thing making the
 * change durable and it stays. */
int txn_finish(ext4b_device *dev, struct ext4_fs *fs, int r)
{
    if (r != EOK) {
        if (dev->txn_ops == 0) {
            txn_abort(fs);
            return r;
        }
        /* Siblings in the batch did nothing wrong -- but if the commit that
         * carries them ALSO fails, that failure must not hide behind the
         * original error: the original was one operation, the commit is the
         * whole batch. Report the commit's. */
        int cr = txn_commit(fs);
        dev->txn_ops = 0;
        return (cr != EOK) ? cr : r;
    }

    dev->txn_ops++;
    if (!txn_must_commit(dev, fs))
        return EOK;

    r = txn_commit(fs);
    dev->txn_ops = 0;
    if (r == EOK) {
        /* These two are the durability of everything just committed on a
         * journal-less volume, and of the checkpoint write-back on a
         * journalled one. fsync(2) used to return 0 over their failures. */
        r = ext4_block_cache_flush(&dev->bdev);
        if (r == EOK && dev->flush_fn && !dev->journal_running)
            r = dev->flush_fn(dev->ctx) == 0 ? EOK : EIO;
    }
    return r;
}


/*
 * Before file data is written straight to the medium: has the open
 * transaction freed any blocks? Then commit it first.
 *
 * Metadata goes through the journal and reaches its home only after its
 * transaction commits. File data does not: ext4b_write puts it on the medium
 * at once. And a block freed in the open transaction is free to the
 * allocator immediately, while on the medium it still belongs to the file
 * that had it. So within one batch -- delete a file, write another -- the new
 * file was given the old one's blocks and its data written over them, before
 * the delete had committed. Pull the stick there and the journal has nothing
 * to replay: the delete never happened, the old file is back, and it holds
 * the new file's data. e2fsck calls that clean. Measured with a cut at each
 * of the first writes after `rm /old; put /new`: /old read "NEW_DATA".
 *
 * Linux keeps such blocks out of the allocator until the commit. One commit
 * here does the same job with what this tree has: after it, the free is as
 * durable as the write that reuses the block. Deletes still batch with each
 * other; the commit comes only when a data write follows one.
 */
int txn_settle_frees(ext4b_device *dev, struct ext4_fs *fs)
{
#if CONFIG_JOURNALING_ENABLE
    if (fs->jbd_journal && fs->curr_trans &&
        fs->freed_blocks != g_txn_freed_mark)
        return txn_drain(dev);
#endif
    (void)dev;
    return EOK;
}

/* Commit whatever is open, for the paths that must not defer: sync, unmount,
 * and anything that hands the volume to somebody else. */
int txn_drain(ext4b_device *dev)
{
    struct ext4_fs *fs = bridge_fs(dev);
    if (!fs || dev->txn_ops == 0)
        return EOK;

    int r = txn_commit(fs);
    dev->txn_ops = 0;
    if (r == EOK)
        r = ext4_block_cache_flush(&dev->bdev);
    return r;
}


/* ----------------------------------------------------------- timestamps -- */



static uint32_t now_seconds(void)
{
    struct timespec ts;
    if (clock_gettime(CLOCK_REALTIME, &ts) != 0)
        return 0;
    return (uint32_t)ts.tv_sec;
}

/*
 * lwext4 never updates inode times; filling that gap is ours to do. The
 * sub-second *_extra fields only exist on inodes large enough to carry them.
 */
void touch(struct ext4_fs *fs, struct ext4_inode_ref *ref,
                  touch_flags which)
{
    struct ext4_inode *i = ref->inode;
    struct timespec ts = { 0, 0 };
    (void)clock_gettime(CLOCK_REALTIME, &ts);
    int64_t  t  = (int64_t)ts.tv_sec;
    uint32_t ns = (uint32_t)ts.tv_nsec;

    /* With the nanoseconds, and the epoch bits: the seconds alone left
     * whatever nanoseconds the inode had under the new second, so a file
     * Linux last wrote at .987 and this driver touched kept the .987. */
    if (which & TOUCH_ATIME)
        time_encode(&i->access_time, &i->atime_extra,
                    inode_has_extra(fs, i, &i->atime_extra), t, ns);
    if (which & TOUCH_MTIME)
        time_encode(&i->modification_time, &i->mtime_extra,
                    inode_has_extra(fs, i, &i->mtime_extra), t, ns);
    if (which & TOUCH_CTIME)
        time_encode(&i->change_inode_time, &i->ctime_extra,
                    inode_has_extra(fs, i, &i->ctime_extra), t, ns);
    if ((which & TOUCH_CRTIME) && inode_has_extra(fs, i, &i->crtime))
        time_encode(&i->crtime, &i->crtime_extra,
                    inode_has_extra(fs, i, &i->crtime_extra), t, ns);
    ref->dirty = true;
}

/* ------------------------------------------------------------ directory -- */

/* lwext4's equivalent (ext4_has_children) is static; this reimplements it. */
static int dir_has_children(struct ext4_inode_ref *dir, bool *out)
{
    struct ext4_fs *fs = dir->fs;
    *out = false;

    if (!ext4_inode_is_type(&fs->sb, dir->inode, EXT4_INODE_MODE_DIRECTORY))
        return ENOTDIR;

    struct ext4_dir_iter it;
    int r = ext4_dir_iterator_init(&it, dir, 0);
    if (r != EOK)
        return r;

    while (it.curr != NULL) {
        uint32_t ino = ext4_dir_en_get_inode(it.curr);
        if (ino != 0) {
            uint16_t len = ext4_dir_en_get_name_len(&fs->sb, it.curr);
            const char *nm = (const char *)it.curr->name;
            bool dot    = (len == 1 && nm[0] == '.');
            bool dotdot = (len == 2 && nm[0] == '.' && nm[1] == '.');
            if (!dot && !dotdot) {
                *out = true;
                break;
            }
        }
        r = ext4_dir_iterator_next(&it);
        if (r != EOK)
            break;
    }

    ext4_dir_iterator_fini(&it);
    return r == EOK ? EOK : r;
}

static int type_to_filetype(ext4b_item_type t)
{
    switch (t) {
    case EXT4B_TYPE_FILE:     return EXT4_DE_REG_FILE;
    case EXT4B_TYPE_DIR:      return EXT4_DE_DIR;
    case EXT4B_TYPE_SYMLINK:  return EXT4_DE_SYMLINK;
    case EXT4B_TYPE_FIFO:     return EXT4_DE_FIFO;
    case EXT4B_TYPE_CHARDEV:  return EXT4_DE_CHRDEV;
    case EXT4B_TYPE_BLOCKDEV: return EXT4_DE_BLKDEV;
    case EXT4B_TYPE_SOCKET:   return EXT4_DE_SOCK;
    default:                  return -1;
    }
}

/* Point a directory's ".." at `parent_ino`: the entry in its first block, or
 * the htree root's copy of it. */
static int repoint_dotdot(struct ext4_inode_ref *child, uint32_t parent_ino)
{
    if (!ext4_inode_has_flag(child->inode, EXT4_INODE_FLAG_INDEX)) {
        struct ext4_dir_search_result res;
        int r = ext4_dir_find_entry(&res, child, "..", 2);
        if (r != EOK)
            return EIO;
        ext4_dir_en_set_inode(res.dentry, parent_ino);
        /* The block carries a metadata_csum tail: it covers "..". */
        ext4_dir_set_csum(child, (struct ext4_dir_en *)res.block.data);
        ext4_trans_set_block_dirty(res.block.buf);
        return ext4_dir_destroy_result(child, &res);
    }
#if CONFIG_DIR_INDEX_ENABLE
    return ext4_dir_dx_reset_parent_inode(child, parent_ino);
#else
    return EIO;
#endif
}

/*
 * Port of lwext4's static ext4_link(). Adds `child` to `parent` under `name`,
 * creating the "." and ".." entries (or the HTree index) for a new directory
 * and maintaining link counts. `rename` suppresses the link-count increment
 * and dot-entry creation, since a rename moves an existing entry.
 */
static int link_child(struct ext4_fs *fs,
                      struct ext4_inode_ref *parent,
                      struct ext4_inode_ref *child,
                      const char *name, uint32_t name_len,
                      bool rename, bool reparent)
{
    if (name_len > EXT4_DIRECTORY_FILENAME_LEN)
        return ENAMETOOLONG;

    int r = ext4_dir_add_entry(parent, name, name_len, child);
    if (r != EOK)
        return r;

    bool is_dir = ext4_inode_is_type(&fs->sb, child->inode,
                                     EXT4_INODE_MODE_DIRECTORY);

    if (is_dir && !rename) {
#if CONFIG_DIR_INDEX_ENABLE
        if (ext4_sb_feature_com(&fs->sb, EXT4_FCOM_DIR_INDEX)) {
            r = ext4_dir_dx_init(child, parent);
            if (r != EOK) {
                /* The name is already in the parent. The linear branch
                 * below takes it back out when it fails; this one returned
                 * with it in place, so a mkdir on a full volume said "no
                 * space left" and left the name behind, pointing at an
                 * inode the caller then freed ("Entry 'newdir' has
                 * deleted/unused inode 15"). */
                ext4_dir_remove_entry(parent, name, name_len);
                return r;
            }
            ext4_inode_set_flag(child->inode, EXT4_INODE_FLAG_INDEX);
            child->dirty = true;
        } else
#endif
        {
            r = ext4_dir_add_entry(child, ".", 1, child);
            if (r != EOK) {
                ext4_dir_remove_entry(parent, name, name_len);
                return r;
            }
            r = ext4_dir_add_entry(child, "..", 2, parent);
            if (r != EOK) {
                ext4_dir_remove_entry(parent, name, name_len);
                ext4_dir_remove_entry(child, ".", 1);
                return r;
            }
        }

        /* A fresh directory has two links: its name, and its own ".". */
        ext4_inode_set_links_cnt(child->inode, 2);
        ext4_fs_inode_links_count_inc(parent);
        child->dirty = true;
        parent->dirty = true;
        return EOK;
    }

    /* Re-parenting an existing directory: repoint its "..", which is one
     * more link to the new parent. Only when the parent changes. A rename
     * inside one directory -- renaming a folder in Finder -- leaves ".."
     * where it was; this ran for it too, and the caller's matching decrement
     * did not, so every such rename added a link to the parent that nothing
     * accounted for ("Inode 2 ref count is 6, should be 5"). */
    if (is_dir && reparent) {
        /* The name is in the new parent already. If ".." cannot be repointed,
         * take it back out before saying so: under batching the caller's
         * failure is committed, not rolled back, and a directory left with a
         * name in both parents and ".." in the old one is what e2fsck found
         * after an EIO here. ext4b_rename_ex reads this block before it
         * changes anything, so this is the second line, not the first. */
        r = repoint_dotdot(child, parent->index);
        if (r != EOK) {
            ext4_dir_remove_entry(parent, name, name_len);
            return r;
        }
        ext4_fs_inode_links_count_inc(parent);
        parent->dirty = true;
    }

    if (!rename) {
        ext4_fs_inode_links_count_inc(child);
        child->dirty = true;
    }
    return EOK;
}

/* Port of lwext4's static ext4_unlink(), plus the parent timestamp updates
 * lwext4 leaves as a TODO. */
static int unlink_child(struct ext4_fs *fs,
                        struct ext4_inode_ref *parent,
                        struct ext4_inode_ref *child,
                        const char *name, uint32_t name_len)
{
    bool has_children = false;
    bool is_dir = ext4_inode_is_type(&fs->sb, child->inode,
                                     EXT4_INODE_MODE_DIRECTORY);

    if (is_dir) {
        int rc = dir_has_children(child, &has_children);
        if (rc != EOK)
            return rc;
        if (has_children)
            return ENOTEMPTY;
    }

    int rc = ext4_dir_remove_entry(parent, name, name_len);
    if (rc != EOK)
        return rc;

    if (is_dir) {
        /* The child's ".." no longer counts against the parent. */
        ext4_fs_inode_links_count_dec(parent);
        parent->dirty = true;
        /* Drop the directory's own "." link as well as its name. */
        ext4_inode_set_links_cnt(child->inode, 0);
    } else {
        ext4_fs_inode_links_count_dec(child);
    }

    touch(fs, parent, TOUCH_MTIME | TOUCH_CTIME);
    touch(fs, child, TOUCH_CTIME);
    child->dirty = true;
    return EOK;
}

/* ------------------------------------------------ immutable / append-only -- */
/*
 * `chattr +i` and `chattr +a`. These are the two inode flags a Linux user sets
 * specifically to stop a file being changed, so a driver that ignores them
 * hands back exactly the protection the user asked for -- and the user has no
 * way to know until the file is gone.
 *
 * The rules below are Linux's, from may_delete(), vfs_link(), notify_change()
 * and xattr_permission():
 *
 *   immutable    nothing about the file may change: not its contents, not its
 *                size, not its attributes, not its extended attributes, not
 *                its names. A directory that is immutable cannot gain or lose
 *                entries either.
 *   append-only  the file may grow but its existing contents may not be
 *                rewritten in place. Size changes through truncate are refused
 *                even when they would grow the file, because truncate is not
 *                an append. Attribute changes are still allowed; only root can
 *                clear the flag, and clearing it is not something this driver
 *                offers at all. See ext4b_write for what "in place" can and
 *                cannot mean once a buffer cache is in the way.
 *
 * Both refuse with EPERM, which is what Linux returns and what the tools that
 * set these flags expect to see.
 */

bool is_immutable(struct ext4_inode_ref *ref)
{
    return ext4_inode_has_flag(ref->inode, EXT4_INODE_FLAG_IMMUTABLE);
}

bool is_append_only(struct ext4_inode_ref *ref)
{
    return ext4_inode_has_flag(ref->inode, EXT4_INODE_FLAG_APPEND);
}

/* Removing or renaming an entry changes both the directory and the thing named
 * in it, so both have to allow it. */
static bool unlink_forbidden(struct ext4_inode_ref *dir,
                             struct ext4_inode_ref *victim)
{
    return is_immutable(dir) || is_append_only(dir)
        || is_immutable(victim) || is_append_only(victim);
}

/*
 * The inode a directory's ".." points at. NOT ext4_dir_find_entry: on an
 * htree-indexed directory (lwext4 sets EXT4_INODE_FLAG_INDEX on the dirs it
 * creates) that walks the hash index, which never contains "." or ".." --
 * those live only in the first data block. So read the first block and match
 * ".." there directly. Returns 0 on any failure, which callers treat as
 * "stop walking".
 */
static uint32_t dir_parent_inode(struct ext4_fs *fs, uint32_t dir_inode)
{
    struct ext4_inode_ref d;
    if (ext4_fs_get_inode_ref(fs, dir_inode, &d) != EOK)
        return 0;

    uint32_t parent = 0;
    ext4_fsblk_t fblk = 0;
    if (ext4_fs_get_inode_dblk_idx(&d, 0, &fblk, false) == EOK && fblk != 0) {
        struct ext4_block b;
        if (ext4_trans_block_get(fs->bdev, &b, fblk) == EOK) {
            struct ext4_dir_en *en = NULL;
            if (ext4_dir_find_in_block(&b, &fs->sb, 2, "..", &en) == EOK && en)
                parent = ext4_dir_en_get_inode(en);
            ext4_block_set(fs->bdev, &b);
        }
    }
    ext4_fs_put_inode_ref(&d);
    return parent;
}

/* ---------------------------------------------------------------- create -- */

/*
 * Give back an inode that was allocated for a create which then failed.
 *
 * Under batching -- which is how the mounted driver runs -- a failed
 * operation does not roll back: txn_finish commits it with its siblings. So
 * whatever a failed create leaves has to be a consistent volume. It was not:
 * the inode was freed in the bitmap and then its reference dropped with
 * `dirty = false`, so the table kept a half-made inode -- a mode, a link
 * count, no deletion time, and on ext4 a checksum that no longer matched --
 * and any block the attempt had taken stayed allocated to it. e2fsck on a
 * volume that had merely filled up: "Deleted inode 166 has zero dtime".
 *
 * As unlink leaves one: no links, a deletion time, no blocks, and written
 * back.
 */
static void discard_new_inode(struct ext4_inode_ref *child)
{
    ext4_inode_set_links_cnt(child->inode, 0);
    ext4_inode_set_del_time(child->inode, now_seconds());
    (void)ext4_fs_truncate_inode(child, 0);
    (void)ext4_fs_free_inode(child);
    child->dirty = true;
}

static int create_common(ext4b_device *dev, struct ext4_fs *fs,
                         uint32_t parent_inode,
                         const char *name, size_t name_len,
                         int filetype,
                         uint32_t mode, uint32_t uid, uint32_t gid,
                         const char *symlink_target, size_t target_len,
                         uint32_t *out_inode)
{
    if (name_len == 0 || name_len > EXT4_DIRECTORY_FILENAME_LEN)
        return ENAMETOOLONG;

    /* A long symlink's target is written straight to a new block, like file
     * data: the same rule as ext4b_write. */
    int r = (symlink_target && target_len >= 60) ? txn_settle_frees(dev, fs)
                                                 : EOK;
    if (r != EOK)
        return r;
    r = txn_begin(fs);
    if (r != EOK)
        return r;

    struct ext4_inode_ref parent;
    r = ext4_fs_get_inode_ref(fs, parent_inode, &parent);
    if (r != EOK)
        return txn_finish(dev, fs, r);

    if (is_immutable(&parent)) {
        ext4_fs_put_inode_ref(&parent);
        return txn_finish(dev, fs, EPERM);
    }

    if (!ext4_inode_is_type(&fs->sb, parent.inode, EXT4_INODE_MODE_DIRECTORY)) {
        ext4_fs_put_inode_ref(&parent);
        return txn_finish(dev, fs, ENOTDIR);
    }

    /* Refuse to shadow an existing name rather than silently replacing it.
     * Only a clean ENOENT means the name is free: any other answer is a
     * directory that could not be searched, and adding to it adds a name
     * whose uniqueness nobody checked (lwext4 0082). */
    struct ext4_dir_search_result probe_res;
    r = ext4_dir_find_entry(&probe_res, &parent, name, (uint32_t)name_len);
    if (r == EOK) {
        ext4_dir_destroy_result(&parent, &probe_res);
        ext4_fs_put_inode_ref(&parent);
        return txn_finish(dev, fs, EEXIST);
    }
    if (r != ENOENT) {
        ext4_fs_put_inode_ref(&parent);
        return txn_finish(dev, fs, r);
    }

    struct ext4_inode_ref child;
    r = ext4_fs_alloc_inode(fs, &child, filetype);
    if (r != EOK) {
        ext4_fs_put_inode_ref(&parent);
        return txn_finish(dev, fs, r);
    }
    ext4_fs_inode_blocks_init(fs, &child);

    /* alloc_inode applies a default mode; override with what was asked for,
     * preserving the type bits it set. */
    uint32_t full_mode = ext4_inode_get_mode(&fs->sb, child.inode);
    full_mode = (full_mode & EXT4_INODE_MODE_TYPE_MASK) | (mode & 0x0FFF);
    ext4_inode_set_mode(&fs->sb, child.inode, full_mode);
    inode_set_uid(child.inode, uid);
    inode_set_gid(child.inode, gid);
    touch(fs, &child, TOUCH_ATIME | TOUCH_MTIME | TOUCH_CTIME | TOUCH_CRTIME);
    child.dirty = true;

    r = link_child(fs, &parent, &child, name, (uint32_t)name_len, false, false);
    if (r != EOK) {
        discard_new_inode(&child);
        ext4_fs_put_inode_ref(&child);
        ext4_fs_put_inode_ref(&parent);
        return txn_finish(dev, fs, r);
    }

    /* Symlink payload: short targets live inline in the block-pointer array,
     * longer ones need a real data block. */
    if (symlink_target && target_len > 0) {
        if (target_len < sizeof(child.inode->blocks)) {
            memset(child.inode->blocks, 0, sizeof(child.inode->blocks));
            memcpy(child.inode->blocks, symlink_target, target_len);
            ext4_inode_set_size(child.inode, target_len);
            child.dirty = true;
        } else {
            ext4_fsblk_t fblk = 0;
            uint32_t iblk = 0;
            r = ext4_fs_append_inode_dblk(&child, &fblk, &iblk);
            if (r == EOK) {
                uint32_t bsize = ext4_sb_get_block_size(&fs->sb);
                uint8_t *tmp = calloc(1, bsize);
                if (!tmp) {
                    r = ENOMEM;
                } else {
                    memcpy(tmp, symlink_target, target_len);
                    r = ext4_block_writebytes(&dev->bdev,
                                              (uint64_t)fblk * bsize, tmp, bsize);
                    free(tmp);
                    if (r == EOK) {
                        ext4_inode_set_size(child.inode, target_len);
                        child.dirty = true;
                    }
                }
            }
            if (r != EOK) {
                /*
                 * The name is already linked but the target never made it to
                 * disk. Undo the link and free the inode rather than leave a
                 * zero-length symlink -- under batching txn_finish commits, so
                 * "return the error" is not enough to make it not have
                 * happened.
                 */
                ext4_dir_remove_entry(&parent, name, (uint32_t)name_len);
                discard_new_inode(&child);
                ext4_fs_put_inode_ref(&child);
                ext4_fs_put_inode_ref(&parent);
                return txn_finish(dev, fs, r);
            }
        }
    }

    touch(fs, &parent, TOUCH_MTIME | TOUCH_CTIME);

    uint32_t made = child.index;

    ext4_fs_put_inode_ref(&child);
    ext4_fs_put_inode_ref(&parent);
    /* The number is handed out only with success. txn_finish can still fail
     * here -- the commit that carries this create and its siblings -- and a
     * caller given an error and a number has been told two things. */
    int fr = txn_finish(dev, fs, EOK);
    if (fr == EOK && out_inode)
        *out_inode = made;
    return fr;
}

int ext4b_create(ext4b_device *dev,
                 uint32_t parent_inode,
                 const char *name, size_t name_len,
                 ext4b_item_type type,
                 uint32_t mode, uint32_t uid, uint32_t gid,
                 uint32_t *out_inode)
{
    WRITE_PROLOGUE(dev, fs);
    int filetype = type_to_filetype(type);
    if (filetype < 0 || type == EXT4B_TYPE_SYMLINK)
        return EINVAL;   /* symlinks go through ext4b_symlink */
    return create_common(dev, fs, parent_inode, name, name_len, filetype,
                         mode, uid, gid, NULL, 0, out_inode);
}

int ext4b_symlink(ext4b_device *dev,
                  uint32_t parent_inode,
                  const char *name, size_t name_len,
                  const char *target, size_t target_len,
                  uint32_t uid, uint32_t gid,
                  uint32_t *out_inode)
{
    WRITE_PROLOGUE(dev, fs);
    if (!target || target_len == 0)
        return EINVAL;
    /*
     * An ext4 symlink target lives either inline in the inode's block array
     * (a fast symlink) or in exactly one data block (a slow symlink). Either
     * way it cannot exceed one block -- and it must be rejected HERE, before
     * create_common allocates and links the inode, or a target too long to
     * store would (a) overflow the one-block staging buffer, and (b) leave a
     * linked, zero-length symlink behind when the payload write bailed.
     * The terminator has to fit too, hence >= not >.
     */
    uint32_t bsize = ext4_sb_get_block_size(&fs->sb);
    if (target_len >= bsize || target_len > 4095)
        return ENAMETOOLONG;
    return create_common(dev, fs, parent_inode, name, name_len,
                         EXT4_DE_SYMLINK, 0777, uid, gid,
                         target, target_len, out_inode);
}

int ext4b_hardlink(ext4b_device *dev,
                   uint32_t parent_inode,
                   const char *name, size_t name_len,
                   uint32_t target_inode)
{
    WRITE_PROLOGUE(dev, fs);
    if (name_len == 0 || name_len > EXT4_DIRECTORY_FILENAME_LEN)
        return ENAMETOOLONG;

    int r = txn_begin(fs);
    if (r != EOK)
        return r;

    struct ext4_inode_ref parent, child;
    r = ext4_fs_get_inode_ref(fs, parent_inode, &parent);
    if (r != EOK)
        return txn_finish(dev, fs, r);

    r = ext4_fs_get_inode_ref(fs, target_inode, &child);
    if (r != EOK) {
        ext4_fs_put_inode_ref(&parent);
        return txn_finish(dev, fs, r);
    }

    /* A new name is a change to the file as much as to the directory. */
    if (is_immutable(&parent) || is_immutable(&child) || is_append_only(&child)) {
        ext4_fs_put_inode_ref(&child);
        ext4_fs_put_inode_ref(&parent);
        return txn_finish(dev, fs, EPERM);
    }

    /* POSIX forbids hard links to directories: they would let a user create
     * cycles that fsck cannot untangle. */
    if (ext4_inode_is_type(&fs->sb, child.inode, EXT4_INODE_MODE_DIRECTORY)) {
        ext4_fs_put_inode_ref(&child);
        ext4_fs_put_inode_ref(&parent);
        return txn_finish(dev, fs, EPERM);
    }

    /* ext4 counts a file's links in sixteen bits and stops at 65000. One
     * more used to be given anyway: past 65000 with no error, and at 65535
     * the count wrapped to 0, so the next unlink freed an inode that still
     * had sixty-five thousand names. link(2) answers EMLINK. */
    if (ext4_inode_get_links_cnt(child.inode) >= EXT4_LINK_MAX) {
        ext4_fs_put_inode_ref(&child);
        ext4_fs_put_inode_ref(&parent);
        return txn_finish(dev, fs, EMLINK);
    }

    /* Refuse to shadow an existing name -- link(2) returns EEXIST, and
     * silently adding a second directory entry for the same name corrupts
     * the directory. create_common guards this; hardlink did not. */
    struct ext4_dir_search_result exists;
    r = ext4_dir_find_entry(&exists, &parent, name, (uint32_t)name_len);
    if (r == EOK) {
        ext4_dir_destroy_result(&parent, &exists);
        ext4_fs_put_inode_ref(&child);
        ext4_fs_put_inode_ref(&parent);
        return txn_finish(dev, fs, EEXIST);
    }
    if (r != ENOENT) {
        /* Not searchable is not free (see create_common). */
        ext4_fs_put_inode_ref(&child);
        ext4_fs_put_inode_ref(&parent);
        return txn_finish(dev, fs, r);
    }

    r = link_child(fs, &parent, &child, name, (uint32_t)name_len, false, false);
    if (r == EOK) {
        touch(fs, &child, TOUCH_CTIME);
        touch(fs, &parent, TOUCH_MTIME | TOUCH_CTIME);
    }

    ext4_fs_put_inode_ref(&child);
    ext4_fs_put_inode_ref(&parent);
    return txn_finish(dev, fs, r);
}

/* ---------------------------------------------------------- orphan list -- */
/*
 * An inode that has lost its last name but is still open cannot be freed yet.
 * ext4 records those on a singly-linked list so that a crash in that window is
 * recoverable instead of a permanent leak: the head is the superblock's
 * s_last_orphan, and each entry stores the next inode number in its own
 * i_dtime -- a field that means nothing until the inode is really deleted.
 *
 * This is deliberately the same on-disk convention Linux and e2fsck already
 * use. A volume left with orphans by this driver is cleaned up correctly by
 * either of them, and one left by Linux is cleaned up by us.
 *
 * Atomicity is copied from Linux too, now. The superblock is a journaled
 * block (lwext4 patches 0022/0023): a list edit made inside a transaction --
 * the head publish on add, the head advance on remove, the predecessor patch
 * mid-chain -- commits together with the inode change it protects, or not at
 * all. There is no ordering to choose and no half-state for a cut to find:
 * before the commit neither half happened, after it both did.
 *
 * That sentence used to be thirty lines of carefully measured ordering
 * discipline, and one admitted imperfection: with two simultaneous
 * open-unlinks, a cut between publishing the second head (a direct device
 * write then) and committing its transaction lost the rest of the chain --
 * measured, four consecutive cut points stranding an inode. The two-orphan
 * sweep in Tests/run_orphan_tests.sh covers every cut of that scenario now,
 * and the Linux kernel replays the superblock-carrying transactions clean.
 *
 * Volumes without a journal (ext2) still take the direct write and the old
 * ordering, adding-side publish-first: there is no atomicity to be had, and
 * the worst outcome stays a leaked inode that e2fsck reclaims -- never a
 * live file destroyed.
 */

/* A corrupt or circular chain must not be able to spin the driver. */
#define ORPHAN_WALK_LIMIT 4096

static uint32_t orphan_next(struct ext4_inode_ref *ref)
{
    return ext4_inode_get_del_time(ref->inode);
}

static void orphan_set_next(struct ext4_inode_ref *ref, uint32_t next)
{
    ext4_inode_set_del_time(ref->inode, next);
    ref->dirty = true;
}

/* Reserved inodes are never orphans, and neither is anything past the end of
 * the table. Anything else terminates the walk rather than being followed. */
static bool orphan_plausible(struct ext4_fs *fs, uint32_t ino)
{
    uint32_t first = ext4_get32(&fs->sb, first_inode);
    if (first < EXT4B_ROOT_INO)
        first = EXT4_GOOD_OLD_FIRST_INO;
    return ino >= first && ino <= ext4_get32(&fs->sb, inodes_count);
}

/*
 * Is this inode actually allocated? lwext4's free_inode clears the bitmap bit
 * but leaves the inode body alone, so link count and mode look exactly the
 * same before and after -- the bitmap is the only thing that can tell them
 * apart, and telling them apart is what stops recovery freeing an inode twice.
 */
static int inode_in_use(struct ext4_fs *fs, uint32_t index, bool *out)
{
    uint32_t per_group = ext4_get32(&fs->sb, inodes_per_group);
    if (per_group == 0 || index == 0)
        return EINVAL;

    struct ext4_block_group_ref bg_ref;
    int r = ext4_fs_get_block_group_ref(fs, (index - 1) / per_group, &bg_ref);
    if (r != EOK)
        return r;

    struct ext4_block b;
    r = ext4_block_get(fs->bdev, &b,
                       ext4_bg_get_inode_bitmap(bg_ref.block_group, &fs->sb));
    if (r != EOK) {
        ext4_fs_put_block_group_ref(&bg_ref);
        return r;
    }

    *out = ext4_bmap_is_bit_set(b.data, (index - 1) % per_group);

    ext4_block_set(fs->bdev, &b);
    ext4_fs_put_block_group_ref(&bg_ref);
    return EOK;
}

/* The head is the only part of the list that is not inside an inode, so this
 * is the only place the superblock is written for it.
 *
 * Inside a journal transaction, the head goes through the journal
 * (ext4_sb_write_trans) and commits atomically with the inode change it
 * points at. That closes the gap this file used to document at length: a
 * crash between a direct head publish and the commit of the unlink behind it
 * lost every orphan already on the chain -- measured, four consecutive cut
 * points leaking an inode in the two-orphan sweep. Atomic means there is no
 * "between" any more: before the commit neither the head nor the unlink
 * happened; after it, both did.
 *
 * Without a journal (ext2) or outside a transaction, the old direct write
 * and barrier remain -- there is no atomicity to be had there, and immediate
 * durability is the best that mode can offer. */
static int orphan_publish_head(ext4b_device *dev, struct ext4_fs *fs,
                               uint32_t ino)
{
    ext4_set32(&fs->sb, last_orphan, ino);
#if CONFIG_JOURNALING_ENABLE
    if (fs->jbd_journal && fs->curr_trans)
        return ext4_sb_write_trans(fs->bdev, &fs->sb);
#endif
    int r = ext4_sb_write(fs->bdev, &fs->sb);
    if (r != EOK)
        return r;
    if (dev->flush_fn)
        return dev->flush_fn(dev->ctx);
    return EOK;
}

/* Take an inode off the list. Runs in its own transaction: patching a
 * mid-chain predecessor is an inode write and has to be journaled like any
 * other. */
static int orphan_del(ext4b_device *dev, struct ext4_fs *fs, uint32_t ino)
{
    uint32_t head = ext4_get32(&fs->sb, last_orphan);
    if (head == 0 || ino == 0)
        return EOK;

    int r = txn_begin(fs);
    if (r != EOK)
        return r;

    /* What follows the victim, so the chain can be closed over it. */
    uint32_t after = 0;
    struct ext4_inode_ref victim;
    r = ext4_fs_get_inode_ref(fs, ino, &victim);
    if (r != EOK)
        return txn_finish(dev, fs, r);
    after = orphan_next(&victim);
    if (!orphan_plausible(fs, after))
        after = 0;
    /* Clear the pointer while the inode is still ours to write. Leaving a
     * stale inode number in i_dtime would look like a deletion timestamp far
     * in the future to anything reading the inode afterwards. */
    orphan_set_next(&victim, 0);
    ext4_fs_put_inode_ref(&victim);

    if (head == ino) {
        /* Inside the transaction, so the head moves in the same commit that
         * rewrites the victim's inode. On failure the journal discards the
         * block; only the in-memory copy needs putting back. */
        r = orphan_publish_head(dev, fs, after);
        r = txn_finish(dev, fs, r);
        if (r != EOK)
            ext4_set32(&fs->sb, last_orphan, head);
        return r;
    }

    uint32_t prev = head;
    for (uint32_t guard = 0; prev != 0 && guard < ORPHAN_WALK_LIMIT; guard++) {
        if (!orphan_plausible(fs, prev))
            break;

        struct ext4_inode_ref ref;
        r = ext4_fs_get_inode_ref(fs, prev, &ref);
        if (r != EOK)
            return txn_finish(dev, fs, r);

        uint32_t next = orphan_next(&ref);
        if (next == ino) {
            orphan_set_next(&ref, after);
            ext4_fs_put_inode_ref(&ref);
            return txn_finish(dev, fs, EOK);
        }
        ext4_fs_put_inode_ref(&ref);
        prev = next;
    }

    /* Not on the list. Not an error: release_inode is also reached for inodes
     * that were never deferred. */
    return txn_finish(dev, fs, EOK);
}

/*
 * Walk the list left behind by an interrupted session and settle every entry.
 * Called once at mount, after journal recovery, so that a volume this driver
 * crashed on comes back whole without anyone having to run e2fsck.
 *
 * Two kinds of entry can be on the list, and they are told apart by the link
 * count exactly as Linux tells them apart:
 *
 *   links == 0  the delete was interrupted after the name went away. Finish
 *               it: truncate the blocks and free the inode.
 *   links  > 0  the inode still has a name, so this is an entry we published
 *               and then crashed before -- or after -- the transaction that
 *               was supposed to unlink it. Drop it from the list and leave the
 *               file alone. Linux truncates such an inode to its own i_size
 *               here, which for an intact file is a no-op; not touching it at
 *               all reaches the same result without needing i_size to be
 *               trustworthy.
 */
int ext4b_orphan_cleanup(ext4b_device *dev, uint32_t *out_freed,
                         uint32_t *out_dropped)
{
    if (out_freed)   *out_freed = 0;
    if (out_dropped) *out_dropped = 0;

    WRITE_PROLOGUE(dev, fs);

    for (uint32_t guard = 0; guard < ORPHAN_WALK_LIMIT; guard++) {
        uint32_t ino = ext4_get32(&fs->sb, last_orphan);
        if (ino == 0)
            return EOK;

        if (!orphan_plausible(fs, ino)) {
            /* An inode number outside the table, or one of the reserved ones,
             * cannot be an orphan under any writer -- so there is nothing in
             * it for anyone to recover, and leaving it would mean complaining
             * about the same superblock at every mount from now on. Linux
             * clears the head and stops here too. */
            bridge_log(3, "orphan list head is not a usable inode; clearing it");
            return orphan_publish_head(dev, fs, 0);
        }

        int r = txn_begin(fs);
        if (r != EOK)
            return r;

        struct ext4_inode_ref ref;
        r = ext4_fs_get_inode_ref(fs, ino, &ref);
        if (r != EOK)
            return txn_finish(dev, fs, r);

        uint32_t next = orphan_next(&ref);
        if (!orphan_plausible(fs, next))
            next = 0;

        /* The release may have got as far as freeing the inode and no
         * further, in which case there is nothing left to do but drop the
         * entry. Freeing it a second time would corrupt the group counters. */
        bool in_use = true;
        r = inode_in_use(fs, ino, &in_use);
        if (r != EOK) {
            /* Cannot tell. Both guesses are destructive: freeing an
             * already-freed inode corrupts the group counters, and dropping
             * a still-allocated one leaks it beyond anything but e2fsck.
             * The head has not moved yet, so stopping leaves the whole list
             * for the next mount, which the caller already treats as
             * "usable; some space may be unreclaimed". The old fallback
             * guessed in_use=true -- which routed an unreadable bitmap into
             * truncate-and-free, the exact double-free the comment above
             * promises to avoid. */
            ext4_fs_put_inode_ref(&ref);
            return txn_finish(dev, fs, r);
        }

        r = orphan_publish_head(dev, fs, next);
        if (r != EOK) {
            ext4_fs_put_inode_ref(&ref);
            return txn_finish(dev, fs, r);
        }

        bool freed = false;
        if (!in_use) {
            /* Already freed. Its i_dtime holds a real deletion time now, and
             * clearing it would turn a settled inode back into e2fsck's
             * "deleted inode with zero dtime", so the inode is left exactly as
             * it is. */
            ext4_fs_put_inode_ref(&ref);
            r = txn_finish(dev, fs, EOK);
            if (r == EOK && out_dropped)
                (*out_dropped)++;
        } else if (ext4_inode_get_links_cnt(ref.inode) != 0) {
            orphan_set_next(&ref, 0);
            ext4_fs_put_inode_ref(&ref);
            r = txn_finish(dev, fs, EOK);
            if (r == EOK && out_dropped)
                (*out_dropped)++;
        } else {
            ext4_inode_set_del_time(ref.inode, now_seconds());
            ref.dirty = true;
            r = ext4_fs_truncate_inode(&ref, 0);
            if (r == EOK)
                r = ext4_fs_free_inode(&ref);
            ext4_fs_put_inode_ref(&ref);
            r = txn_finish(dev, fs, r);
            freed = (r == EOK);
            if (freed && out_freed)
                (*out_freed)++;
        }
        if (r != EOK)
            return r;
    }

    bridge_log(3, "orphan list is longer than expected or circular; stopping");
    return EOK;
}

#ifdef EXT4B_TEST_HOOKS
void ext4b_set_orphan_cleanup(ext4b_device *dev, bool enabled)
{
    if (dev)
        dev->skip_orphan_cleanup = !enabled;
}

int ext4b_orphan_head(ext4b_device *dev, uint32_t *out_head)
{
    if (!dev || !dev->mounted || !out_head)
        return EINVAL;
    struct ext4_fs *fs = bridge_fs(dev);
    if (!fs)
        return EINVAL;
    *out_head = ext4_get32(&fs->sb, last_orphan);
    return EOK;
}
#endif /* EXT4B_TEST_HOOKS */

/* ---------------------------------------------------------------- unlink -- */

int ext4b_unlink(ext4b_device *dev,
                 uint32_t parent_inode,
                 const char *name, size_t name_len)
{
    return ext4b_unlink_ex(dev, parent_inode, name, name_len, false, NULL);
}

int ext4b_release_inode(ext4b_device *dev, uint32_t inode)
{
    WRITE_PROLOGUE(dev, fs);
    if (inode < EXT4B_ROOT_INO)
        return EINVAL;

    /* This inode is about to stop existing. A later eviction that tried to
     * return its reservation would be reading a freed inode -- and if the
     * number had been handed out again by then, trimming somebody else's
     * file. */
    resv_forget(dev, inode);

    /* One file deleted while open is the overwhelmingly common case, and it is
     * the head of the list. Only a middle entry has to come off before it is
     * freed -- see the ordering note above. */
    bool is_head = (ext4_get32(&fs->sb, last_orphan) == inode);
    if (!is_head) {
        int dr = orphan_del(dev, fs, inode);
        if (dr != EOK)
            return dr;
    }

    int r = txn_begin(fs);
    if (r != EOK)
        return r;

    struct ext4_inode_ref ref;
    r = ext4_fs_get_inode_ref(fs, inode, &ref);
    if (r != EOK)
        return txn_finish(dev, fs, r);

    /* Only inodes that genuinely have no names left. Anything else means the
     * caller lost track of a reference, and freeing it would destroy a file
     * that is still reachable. */
    if (ext4_inode_get_links_cnt(ref.inode) != 0) {
        ext4_fs_put_inode_ref(&ref);
        return txn_finish(dev, fs, EBUSY);
    }

    /* Somebody may have got here first -- mount-time cleanup settles exactly
     * these inodes, and a caller that also remembers owing a release will ask
     * for one it no longer owes. Freeing an inode twice does not fail, it
     * quietly decrements the group's free count a second time and leaves the
     * volume reporting "Free inodes count wrong", so this is checked rather
     * than assumed. Doing nothing is the honest answer: the inode is already
     * in the state the caller wanted. */
    bool in_use = true;
    if (inode_in_use(fs, inode, &in_use) == EOK && !in_use) {
        ext4_fs_put_inode_ref(&ref);
        return txn_finish(dev, fs, EOK);
    }

    /* Read the successor out before the deletion time overwrites the field it
     * lives in. */
    uint32_t next = orphan_next(&ref);
    if (!orphan_plausible(fs, next))
        next = 0;

    ext4_inode_set_del_time(ref.inode, now_seconds());
    ref.dirty = true;
    r = ext4_fs_truncate_inode(&ref, 0);
    if (r == EOK)
        r = ext4_fs_free_inode(&ref);

    /* Freeing did not finish. The deletion time just written over the field
     * that holds the list's next pointer, so the inode was left at the head
     * with a timestamp for a successor -- cutting off every orphan behind it
     * -- or, off the list already, marked deleted with its space still
     * allocated. Put it back on the list as it was: still the head with its
     * successor, or the new head. The caller keeps owing the release and the
     * next mount's cleanup settles it if nothing else does. */
    bool relisted = false;
    if (r != EOK) {
        if (is_head) {
            orphan_set_next(&ref, next);
        } else {
            orphan_set_next(&ref, ext4_get32(&fs->sb, last_orphan));
            relisted = true;
        }
    }

    ext4_fs_put_inode_ref(&ref);
    if (relisted && orphan_publish_head(dev, fs, inode) != EOK)
        bridge_log(3, "release: could not put the inode back on the orphan list");

    /* The head advance joins the same transaction as the free, which ends
     * the choose-your-failure ordering this used to need: freed-but-listed
     * and listed-but-freed were both real states a cut could leave, and the
     * order only picked which. Now the commit carries both or neither. */
    if (r == EOK && is_head)
        r = orphan_publish_head(dev, fs, next);
    r = txn_finish(dev, fs, r);
    if (r != EOK && is_head)
        ext4_set32(&fs->sb, last_orphan, inode);

    return r;
}

int ext4b_unlink_ex(ext4b_device *dev,
                    uint32_t parent_inode,
                    const char *name, size_t name_len,
                    bool defer_release,
                    bool *out_unreferenced)
{
    if (out_unreferenced)
        *out_unreferenced = false;

    WRITE_PROLOGUE(dev, fs);
    if (name_len == 0)
        return EINVAL;
    if ((name_len == 1 && name[0] == '.') ||
        (name_len == 2 && name[0] == '.' && name[1] == '.'))
        return EINVAL;

    int r = txn_begin(fs);
    if (r != EOK)
        return r;

    struct ext4_inode_ref parent;
    r = ext4_fs_get_inode_ref(fs, parent_inode, &parent);
    if (r != EOK)
        return txn_finish(dev, fs, r);

    struct ext4_dir_search_result res;
    r = ext4_dir_find_entry(&res, &parent, name, (uint32_t)name_len);
    if (r != EOK) {
        ext4_fs_put_inode_ref(&parent);
        return txn_finish(dev, fs, ENOENT);
    }
    uint32_t child_ino = ext4_dir_en_get_inode(res.dentry);
    ext4_dir_destroy_result(&parent, &res);

    struct ext4_inode_ref child;
    r = ext4_fs_get_inode_ref(fs, child_ino, &child);
    if (r != EOK) {
        ext4_fs_put_inode_ref(&parent);
        return txn_finish(dev, fs, r);
    }

    if (unlink_forbidden(&parent, &child)) {
        ext4_fs_put_inode_ref(&child);
        ext4_fs_put_inode_ref(&parent);
        return txn_finish(dev, fs, EPERM);
    }

    r = unlink_child(fs, &parent, &child, name, (uint32_t)name_len);
    if (r != EOK) {
        ext4_fs_put_inode_ref(&child);
        ext4_fs_put_inode_ref(&parent);
        return txn_finish(dev, fs, r);
    }

    /* Last name gone. Normally that means releasing the blocks and the inode
     * right here; with defer_release the caller has said the file may still be
     * open, so the inode stays allocated until it tells us otherwise. */
    bool joined_orphans = false;
    uint32_t prev_head = ext4_get32(&fs->sb, last_orphan);
    if (ext4_inode_get_links_cnt(child.inode) == 0) {
        if (defer_release) {
            /* An inode with no links, no dtime and no orphan record is what
             * e2fsck calls a "deleted inode with zero dtime": ext4 expects
             * anything in that position to be on the orphan list, so that is
             * where it goes. i_dtime carries the next pointer until the inode
             * is really deleted, which is the same use Linux puts it to. */
            orphan_set_next(&child, prev_head);
            joined_orphans = true;
            if (out_unreferenced)
                *out_unreferenced = true;
        } else {
            /* Gone for good: nothing may try to return blocks to it later. */
            resv_forget(dev, child.index);
            ext4_inode_set_del_time(child.inode, now_seconds());
            r = ext4_fs_truncate_inode(&child, 0);
            if (r == EOK)
                r = ext4_fs_free_inode(&child);
            if (r != EOK) {
                /* The name is gone and the space could not be given back --
                 * a bitmap that will not read. Under batching this is
                 * committed either way, and what it committed was an inode
                 * marked deleted with its blocks and its bitmap bit still
                 * set: leaked until somebody repairs the volume. An inode
                 * with no names and space still to free is what the orphan
                 * list is for, so that is where it goes, and the next mount
                 * finishes the job. The unlink itself happened. */
                bridge_logf(3, "unlink: could not free inode %u (%s); left on "
                               "the orphan list for the next mount",
                            child.index, ext4b_strerror(r));
                orphan_set_next(&child, prev_head);
                joined_orphans = true;
                r = EOK;
            }
        }
    }

    ext4_fs_put_inode_ref(&child);
    ext4_fs_put_inode_ref(&parent);

    /* Inside the transaction: the head and the unlink it protects commit
     * together, or not at all. */
    if (r == EOK && joined_orphans) {
        int pr = orphan_publish_head(dev, fs, child_ino);
        if (pr != EOK) {
            bridge_log(3, "could not record the deleted-but-open inode on the "
                          "orphan list; a crash before it is closed would leak "
                          "it");
            ext4_set32(&fs->sb, last_orphan, prev_head);
            joined_orphans = false;
        }
    }

    r = txn_finish(dev, fs, r);

    /* The unlink did not happen after all, so neither should the list entry.
     * An aborted transaction already discarded the journaled superblock
     * block; this puts the in-memory copy back (and, on a journal-less
     * volume, un-publishes the direct write). */
    if (r != EOK && joined_orphans)
        orphan_publish_head(dev, fs, prev_head);

    return r;
}

/* ---------------------------------------------------------------- rename -- */

int ext4b_rename(ext4b_device *dev,
                 uint32_t src_parent, const char *src_name, size_t src_len,
                 uint32_t dst_parent, const char *dst_name, size_t dst_len)
{
    return ext4b_rename_ex(dev, src_parent, src_name, src_len,
                           dst_parent, dst_name, dst_len, false, NULL);
}

int ext4b_rename_ex(ext4b_device *dev,
                    uint32_t src_parent, const char *src_name, size_t src_len,
                    uint32_t dst_parent, const char *dst_name, size_t dst_len,
                    bool defer_release, uint32_t *out_deferred)
{
    if (out_deferred)
        *out_deferred = 0;
    /* A replaced file that joined the orphan list, and the head before it. */
    uint32_t deferred_ino = 0;
    uint32_t prev_head = 0;

    WRITE_PROLOGUE(dev, fs);
    if (src_len == 0 || dst_len == 0 || dst_len > EXT4_DIRECTORY_FILENAME_LEN)
        return EINVAL;

    int r = txn_begin(fs);
    if (r != EOK)
        return r;

    struct ext4_inode_ref sp, dp, child;
    bool have_sp = false, have_dp = false, have_child = false;

    r = ext4_fs_get_inode_ref(fs, src_parent, &sp);
    if (r != EOK)
        goto out;
    have_sp = true;

    if (dst_parent == src_parent) {
        dp = sp;    /* same inode; do not take a second reference */
    } else {
        r = ext4_fs_get_inode_ref(fs, dst_parent, &dp);
        if (r != EOK)
            goto out;
        have_dp = true;
    }

    /* Locate the entry being moved. */
    struct ext4_dir_search_result res;
    r = ext4_dir_find_entry(&res, &sp, src_name, (uint32_t)src_len);
    if (r != EOK) {
        r = ENOENT;
        goto out;
    }
    uint32_t child_ino = ext4_dir_en_get_inode(res.dentry);
    ext4_dir_destroy_result(&sp, &res);

    r = ext4_fs_get_inode_ref(fs, child_ino, &child);
    if (r != EOK)
        goto out;
    have_child = true;

    /* A rename takes a name away from one directory and gives it to another,
     * so it is subject to the same protection as an unlink at the source and
     * a create at the destination. */
    if (unlink_forbidden(&sp, &child) || is_immutable(&dp)) {
        r = EPERM;
        goto out;
    }

    bool child_is_dir =
        ext4_inode_is_type(&fs->sb, child.inode, EXT4_INODE_MODE_DIRECTORY);

    /*
     * Refuse to move a directory into its own subtree. Without this the moved
     * directory and everything under it becomes an unreachable cycle -- '..'
     * points into a loop, nothing points at the loop, and only e2fsck can
     * find it. Walk the destination's ancestry to the root: if the thing
     * being moved appears in it, the move would close a cycle. (rename(2)
     * answers EINVAL for exactly this.)
     */
    if (child_is_dir && dst_parent != src_parent) {
        uint32_t walk = dst_parent;
        while (walk != EXT4_INODE_ROOT_INDEX) {
            if (walk == child_ino) { r = EINVAL; goto out; }
            uint32_t parent_of = dir_parent_inode(fs, walk);
            if (parent_of == 0 || parent_of == walk)
                break;                     /* malformed or self-parent: stop */
            walk = parent_of;
        }
    }

    /*
     * Everything below that can fail on I/O is read now, before anything
     * changes. A directory moving to another parent has its ".." repointed
     * after its new name is added and after any target is removed, and that
     * is the first time its own block is read: an EIO there used to come back
     * with the new name in place -- and, under batching, committed with it --
     * leaving the directory under both parents. dir_parent_inode reads the
     * block into the cache, so the repoint below finds it there.
     */
    if (child_is_dir && dst_parent != src_parent &&
        dir_parent_inode(fs, child_ino) == 0) {
        r = EIO;
        goto out;
    }

    /* If something already occupies the destination, remove it first --
     * rename(2) replaces the target atomically. */
    struct ext4_dir_search_result dst_res;
    r = ext4_dir_find_entry(&dst_res, &dp, dst_name, (uint32_t)dst_len);
    if (r != EOK && r != ENOENT)
        goto out;   /* not searchable is not free (see create_common) */
    if (r == EOK) {
        uint32_t victim_ino = ext4_dir_en_get_inode(dst_res.dentry);
        ext4_dir_destroy_result(&dp, &dst_res);

        /*
         * Both names already lead to the same inode: two hard links to one
         * file, or a name renamed to itself. rename(2): "If oldpath and
         * newpath are existing hard links referring to the same file, then
         * rename() does nothing and returns a success status." This fell
         * through to link_child, which added a SECOND entry with the
         * destination's name and then removed the source: one name gone, the
         * other in the directory twice ("Duplicate entry 'b' found").
         */
        if (victim_ino == child_ino) {
            r = EOK;
            goto out;
        }

        if (victim_ino != child_ino) {
            struct ext4_inode_ref victim;
            r = ext4_fs_get_inode_ref(fs, victim_ino, &victim);
            if (r != EOK)
                goto out;

            /*
             * Type compatibility, as rename(2) requires it: a directory may
             * only replace an (empty) directory, and a non-directory may only
             * replace a non-directory. unlink_child below rejects a non-empty
             * directory (ENOTEMPTY); the two cases it cannot see are a
             * non-dir over a dir (EISDIR) and a dir over a non-dir (ENOTDIR).
             */
            bool victim_is_dir =
                ext4_inode_is_type(&fs->sb, victim.inode, EXT4_INODE_MODE_DIRECTORY);
            if (!child_is_dir && victim_is_dir) {
                ext4_fs_put_inode_ref(&victim);
                r = EISDIR;
                goto out;
            }
            if (child_is_dir && !victim_is_dir) {
                ext4_fs_put_inode_ref(&victim);
                r = ENOTDIR;
                goto out;
            }

            /* Renaming over a protected file destroys it just as surely as
             * unlinking it would. */
            if (unlink_forbidden(&dp, &victim)) {
                ext4_fs_put_inode_ref(&victim);
                r = EPERM;
                goto out;
            }

            r = unlink_child(fs, &dp, &victim, dst_name, (uint32_t)dst_len);
            if (r == EOK && ext4_inode_get_links_cnt(victim.inode) == 0 &&
                defer_release && !victim_is_dir) {
                /*
                 * Renamed over while something still has it open: the
                 * ordinary atomic save, write a temporary and rename it over
                 * the original, with the original open in another program.
                 * Freeing the inode here left that descriptor on a freed
                 * inode -- its reads ended, its writes leaked blocks -- and,
                 * since the lowest free inode is the next one handed out, on
                 * whatever file was created next. Unlink has deferred for
                 * this case all along; so does this now, the same way: onto
                 * the orphan list, for the caller to release at last close.
                 */
                prev_head = ext4_get32(&fs->sb, last_orphan);
                orphan_set_next(&victim, prev_head);
                deferred_ino = victim.index;
            } else if (r == EOK && ext4_inode_get_links_cnt(victim.inode) == 0) {
                /* Renamed over: same rule as an unlink that frees, including
                 * what happens when the freeing cannot finish -- see
                 * ext4b_unlink_ex. The replaced file is unreachable either
                 * way; on the orphan list it is also recoverable. */
                resv_forget(dev, victim.index);
                ext4_inode_set_del_time(victim.inode, now_seconds());
                r = ext4_fs_truncate_inode(&victim, 0);
                if (r == EOK)
                    r = ext4_fs_free_inode(&victim);
                if (r != EOK) {
                    bridge_logf(3, "rename: could not free the replaced inode "
                                   "%u (%s); left on the orphan list",
                                victim.index, ext4b_strerror(r));
                    prev_head = ext4_get32(&fs->sb, last_orphan);
                    orphan_set_next(&victim, prev_head);
                    deferred_ino = victim.index;
                    r = EOK;
                }
            }
            ext4_fs_put_inode_ref(&victim);
            if (r != EOK)
                goto out;
        }
    }

    /* Link under the new name, then drop the old one. Ordering matters: if the
     * link fails we must not have already destroyed the only reference. */
    r = link_child(fs, &dp, &child, dst_name, (uint32_t)dst_len, true,
                   src_parent != dst_parent);
    if (r != EOK)
        goto out;

    r = ext4_dir_remove_entry(&sp, src_name, (uint32_t)src_len);
    if (r != EOK) {
        /* The new name is in place and the old one could not be taken away:
         * one inode under two names with one link counted, and for a
         * directory two parents. Put it back the way it was rather than
         * commit that. Best effort -- each step is the inverse of one that
         * just succeeded on blocks now in the cache. */
        ext4_dir_remove_entry(&dp, dst_name, (uint32_t)dst_len);
        if (child_is_dir && src_parent != dst_parent) {
            (void)repoint_dotdot(&child, src_parent);
            ext4_fs_inode_links_count_dec(&dp);
            dp.dirty = true;
        }
        goto out;
    }

    /* Moving a directory out of sp removes its ".." reference to sp. */
    if (ext4_inode_is_type(&fs->sb, child.inode, EXT4_INODE_MODE_DIRECTORY) &&
        src_parent != dst_parent) {
        ext4_fs_inode_links_count_dec(&sp);
        sp.dirty = true;
    }

    touch(fs, &child, TOUCH_CTIME);
    touch(fs, &sp, TOUCH_MTIME | TOUCH_CTIME);
    if (src_parent != dst_parent)
        touch(fs, &dp, TOUCH_MTIME | TOUCH_CTIME);

out:
    if (have_child) ext4_fs_put_inode_ref(&child);
    if (have_dp)    ext4_fs_put_inode_ref(&dp);
    if (have_sp)    ext4_fs_put_inode_ref(&sp);

    /* Whatever happened after it, the replaced file's name is gone and the
     * transaction carries that: the list entry goes with it, in the same
     * transaction, or the inode is one e2fsck finds with no links and no
     * deletion time. */
    if (deferred_ino) {
        if (orphan_publish_head(dev, fs, deferred_ino) != EOK) {
            bridge_log(3, "could not record the replaced-but-open inode on "
                          "the orphan list; a crash before it is closed would "
                          "leak it");
            ext4_set32(&fs->sb, last_orphan, prev_head);
        }
        if (out_deferred)
            *out_deferred = deferred_ino;
    }
    return txn_finish(dev, fs, r);
}
