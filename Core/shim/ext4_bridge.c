/*
 * ext4_bridge.c -- the device, logging, the concurrency guard, mount and unmount
 * SPDX-License-Identifier: GPL-3.0-or-later
 *
 * Part of the shim; see ext4_bridge_internal.h for how it was cut.
 */

#include "ext4_bridge_internal.h"

/* ============================================================== logging == */

static ext4b_log_fn g_log_fn;
static void *g_log_ctx;

void ext4b_set_logger(ext4b_log_fn fn, void *ctx)
{
    g_log_fn = fn;
    g_log_ctx = ctx;
}

void bridge_log(int level, const char *msg)
{
    if (g_log_fn)
        g_log_fn(g_log_ctx, level, msg);
}

/* The formatted variant. The mount path's log lines used to carry no numbers
 * at all -- "replaying journal", "recovery failed" -- and a hardware-only
 * failure then cost an iteration per missing fact. Every failure line gets
 * its errno; every phase that can be slow gets its duration. */
void bridge_logf(int level, const char *fmt, ...)
{
    char msg[256];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(msg, sizeof(msg), fmt, ap);
    va_end(ap);
    bridge_log(level, msg);
}

static uint64_t mono_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000u + (uint64_t)ts.tv_nsec / 1000000u;
}

/* Defined with the item helpers below; the mount path wants it early. */

/*
 * Where a failed lwext4 assertion goes. Patch 0026 points ext4_assert at this
 * instead of a printf to stdout: in a sandboxed appex stdout reaches no one,
 * so the reason the driver just aborted was invisible. Routed through the
 * bridge logger, it lands in os_log (appex) or on stderr (the tool). Still
 * fail-stop -- a filesystem that runs past a broken invariant writes garbage
 * with authority; aborting tears the mount down and leaves a record instead.
 */
void ext4b_assert_fail(const char *file, int line)
{
    char msg[256];
    snprintf(msg, sizeof msg, "lwext4 assertion failed at %s:%d", file, line);
    bridge_log(3, msg);
    fflush(NULL);
    abort();
}

#ifdef EXT4B_TEST_HOOKS
/* Deliberately trip an lwext4 assertion, to prove the failure path reports
 * through the logger and not to stdout. Test builds only. */
void ext4b_trip_assert(void)
{
    ext4_assert(0);
}

void ext4b_lwext4_slots(size_t *devices, size_t *mounted, size_t *residue)
{
    ext4_slots_in_use(devices, mounted, residue);
}
#endif

/* Commit any batched-but-uncommitted mutations. Defined with the transaction
 * machinery below; declared here because sync and unmount both need it and
 * both sit above it. */

/* Return every block held past end-of-file by the allocate-ahead table.
 * Declared here for the same reason: unmount sits above the write path that
 * defines it, and unmount is where the last reservations have to go back. */

/* Drop an inode from that table without returning anything, for the paths
 * that have already settled its blocks -- a truncate, a delete, an explicit
 * preallocation. Declared here because several of them also sit above the
 * write path. */

/* =============================================== concurrent core entry == */
/*
 * lwext4 has no internal locking. Its mount-point table, block cache and
 * journal are global mutable state, and the transaction in flight lives in a
 * single field -- fs->curr_trans -- shared by every caller. Two threads inside
 * it at once is not a performance problem, it is corruption: the second one's
 * txn_begin finds the first one's transaction already open and silently joins
 * it, and whichever finishes first commits a half-built transaction on the
 * other's behalf.
 *
 * The Swift side serialises everything through Ext4Executor, so none of this
 * should ever happen. "Should" is the problem. That discipline is a convention
 * spread across a dozen files, held up by comments, and nothing enforces it;
 * it has already been broken once, from the attribute path, and was found by
 * a hang rather than by a check.
 *
 * So this measures it instead. Two places are watched, because they fail at
 * different scales:
 *
 *   - block I/O, where two threads overlap inside a single read or write;
 *   - transactions, where two threads need not overlap in time at all for the
 *     second to walk into the first one's open transaction.
 *
 * It reports and does not block. A lock at either point would be the wrong
 * granularity -- fine enough to serialise block accesses, too coarse to know
 * where a transaction begins and ends -- and a detector that changes the
 * timing it is trying to observe is worth less than one that does not.
 */

static _Atomic(uintptr_t) g_io_owner;        /* thread inside a block op */
_Atomic(uintptr_t) g_txn_owner;              /* thread holding fs->curr_trans */
static _Atomic(unsigned)  g_collisions;

static void report_collision(const char *what, uintptr_t me, uintptr_t owner)
{
    unsigned n = atomic_fetch_add(&g_collisions, 1) + 1;

    /* Loud for the first few, then thinned out: once this is firing it can
     * fire thousands of times a second, and a log that costs more than the
     * work it describes changes the thing being measured. */
    if (n <= 8 || n % 500 == 0) {
        char msg[192];
        snprintf(msg, sizeof msg,
                 "CONCURRENT CORE ENTRY (%s): thread %p entered while %p was "
                 "already inside lwext4 -- collision %u",
                 what, (void *)me, (void *)owner, n);
        bridge_log(3, msg);
    }
}

unsigned ext4b_core_collisions(void)
{
    return atomic_load(&g_collisions);
}

void io_enter(const char *what)
{
    uintptr_t me = (uintptr_t)pthread_self();
    uintptr_t prev = 0;

    if (!atomic_compare_exchange_strong(&g_io_owner, &prev, me) && prev != me)
        report_collision(what, me, prev);
}

void io_leave(void)
{
    atomic_store(&g_io_owner, 0);
}

const char *ext4b_strerror(int err)
{
    switch (err) {
    case 0:        return "success";
    case ENOENT:   return "no such file or directory";
    case ENOTDIR:  return "not a directory";
    case EISDIR:   return "is a directory";
    case ENOSPC:   return "no space left on device";
    case EROFS:    return "read-only file system";
    case ENOTSUP:  return "unsupported filesystem feature";
    case EIO:      return "I/O error";
    case EINVAL:   return "invalid argument";
    case ENOMEM:   return "out of memory";
    default:       return strerror(err);
    }
}

/* =============================================================== device == */



/*
 * lwext4 speaks in whole physical blocks; our callbacks speak in byte ranges.
 * The multiply is done in 64-bit to avoid overflow on large volumes.
 */
static int bd_bread(struct ext4_blockdev *bdev, void *buf,
                    uint64_t blk_id, uint32_t blk_cnt)
{
    ext4b_device *dev = bdev->bdif->p_user;
    if (!dev || !dev->read_fn)
        return EIO;
    if (blk_cnt == 0)
        return EOK;

    uint64_t off = blk_id * (uint64_t)dev->iface.ph_bsize;
    size_t   len = (size_t)blk_cnt * dev->iface.ph_bsize;

    io_enter("read");
    int r = dev->read_fn(dev->ctx, buf, off, len) == 0 ? EOK : EIO;
    io_leave();
    return r;
}

static int bd_bwrite(struct ext4_blockdev *bdev, const void *buf,
                     uint64_t blk_id, uint32_t blk_cnt)
{
    ext4b_device *dev = bdev->bdif->p_user;
    if (!dev || !dev->write_fn)
        return EIO;
    if (dev->read_only)
        return EROFS;
    if (blk_cnt == 0)
        return EOK;

    uint64_t off = blk_id * (uint64_t)dev->iface.ph_bsize;
    size_t   len = (size_t)blk_cnt * dev->iface.ph_bsize;

    io_enter("write");
    int r = dev->write_fn(dev->ctx, buf, off, len) == 0 ? EOK : EIO;
    io_leave();
    return r;
}

static int bd_open(struct ext4_blockdev *bdev)   { (void)bdev; return EOK; }
static int bd_close(struct ext4_blockdev *bdev)  { (void)bdev; return EOK; }
/*
 * The journal's write barrier.
 *
 * lwext4 calls this on both sides of the commit block (patch 0014). Everything
 * above it in this file calls flush_fn at its own boundaries -- after an
 * operation, at sync, at unmount -- which separates one transaction from the
 * next but does nothing to order a transaction against its own commit block.
 * That is the ordering that matters, and this is the only path that reaches
 * it.
 */
static int bd_flush(struct ext4_blockdev *bdev)
{
    ext4b_device *dev = bdev->bdif->p_user;
    if (!dev || !dev->flush_fn || dev->read_only)
        return EOK;

    return dev->flush_fn(dev->ctx) == 0 ? EOK : EIO;
}

static int bd_lock(struct ext4_blockdev *bdev)   { (void)bdev; return EOK; }
static int bd_unlock(struct ext4_blockdev *bdev) { (void)bdev; return EOK; }

ext4b_device *ext4b_device_create(void *ctx,
                                  uint32_t block_size,
                                  uint64_t block_count,
                                  bool read_only,
                                  ext4b_read_fn read_fn,
                                  ext4b_write_fn write_fn,
                                  ext4b_flush_fn flush_fn)
{
    if (block_size == 0 || (block_size & (block_size - 1)) != 0)
        return NULL;   /* must be a power of two */
    if (block_count == 0 || read_fn == NULL)
        return NULL;

    ext4b_device *dev = calloc(1, sizeof(*dev));
    if (!dev)
        return NULL;

    dev->block_buf = calloc(1, block_size);
    if (!dev->block_buf) {
        free(dev);
        return NULL;
    }

    dev->ctx       = ctx;
    dev->read_fn   = read_fn;
    dev->write_fn  = write_fn;
    dev->flush_fn  = flush_fn;
    dev->txn_batch = BRIDGE_TXN_BATCH;
    dev->read_only = read_only;

    dev->iface.open     = bd_open;
    dev->iface.bread    = bd_bread;
    dev->iface.bwrite   = bd_bwrite;
    dev->iface.close    = bd_close;
    dev->iface.lock     = bd_lock;
    dev->iface.unlock   = bd_unlock;
    dev->iface.flush    = bd_flush;
    dev->iface.ph_bsize = block_size;
    dev->iface.ph_bcnt  = block_count;
    dev->iface.ph_bbuf  = dev->block_buf;
    dev->iface.p_user   = dev;

    dev->bdev.bdif        = &dev->iface;
    dev->bdev.part_offset = 0;
    dev->bdev.part_size   = block_count * (uint64_t)block_size;

    return dev;
}

void ext4b_device_destroy(ext4b_device *dev)
{
    if (!dev)
        return;
    if (dev->mounted)
        ext4b_unmount(dev);
    free(dev->block_buf);
    free(dev);
}

/*
 * How many mutations may share one journal transaction. A real tunable, not a
 * test hook: batching is 11x on small-file work and the default (16) is the
 * shipping value. The old code read EXT4B_TXN_BATCH from the environment
 * inside this library -- a getenv the appex carried but never used; the tool
 * calls this setter instead, so the shipping core reads no environment at all.
 * Clamped to [1, 1024]; 1 is transaction-per-operation, the pre-batching
 * behaviour the crash suites compare against.
 */
void ext4b_set_txn_batch(ext4b_device *dev, uint32_t batch)
{
    if (!dev)
        return;
    if (batch < 1)
        batch = 1;
    if (batch > 1024)
        batch = 1024;
    dev->txn_batch = batch;
}


/* ================================================================ mount == */

/*
 * One group descriptor, read straight out of the descriptor table.
 *
 * Never through ext4_fs_get_block_group_ref: that call is not a read, because
 * referencing a group still flagged BLOCK_UNINIT makes it initialize the
 * bitmap, clear the flag and dirty the descriptor. Walking every group through
 * it would materialize the whole volume -- undoing the lazy format, and
 * failing outright on a read-only mount, which is how this was caught.
 *
 * The addressing is mirrored here for the ordinary layout only, lwext4 keeping
 * its own version static. META_BG scatters the table across the volume, so
 * rather than guess at an address this declines: a missing diagnostic beats a
 * confident wrong one.
 *
 * The descriptor is read field by field while its block is held rather than
 * copied out whole, because a descriptor is 32 or 64 bytes depending on the
 * volume and struct ext4_bgroup is the larger of the two -- copying blindly
 * would read past the end of the last descriptor in a block.
 */
static int bridge_read_group_info(struct ext4_fs *fs, uint32_t i,
                                  ext4b_group_info *out)
{
    if (ext4_sb_feature_incom(&fs->sb, EXT4_FINCOM_META_BG))
        return ENOTSUP;

    uint32_t bsize      = ext4_sb_get_block_size(&fs->sb);
    uint32_t dsc_size   = ext4_sb_get_desc_size(&fs->sb);
    uint32_t dsc_cnt    = bsize / dsc_size;
    uint32_t first_data = ext4_get32(&fs->sb, first_data_block);

    uint64_t block_id = first_data + (i / dsc_cnt) + 1;
    uint32_t offset   = (i % dsc_cnt) * dsc_size;
    struct ext4_block block;

    if (ext4_block_get(fs->bdev, &block, block_id) != EOK)
        return EIO;

    struct ext4_bgroup *bg = (struct ext4_bgroup *)(block.data + offset);
    out->index        = i;
    out->blocks       = ext4_blocks_in_group_cnt(&fs->sb, i);
    out->free_blocks  = ext4_bg_get_free_blocks_count(bg, &fs->sb);
    out->block_uninit = ext4_bg_has_flag(bg, EXT4_BLOCK_GROUP_BLOCK_UNINIT);
    out->inode_uninit = ext4_bg_has_flag(bg, EXT4_BLOCK_GROUP_INODE_UNINIT);

    if (ext4_block_set(fs->bdev, &block) != EOK)
        return EIO;
    return EOK;
}

int ext4b_free_blocks_raw(ext4b_device *dev,
                          uint64_t *free_blocks, uint64_t *total_blocks)
{
    if (!dev || !free_blocks || !total_blocks)
        return EINVAL;
    if (!dev->mounted || !dev->bdev.fs)
        return ENODEV;
    *free_blocks  = ext4_sb_get_free_blocks_cnt(&dev->bdev.fs->sb);
    *total_blocks = ext4_sb_get_blocks_cnt(&dev->bdev.fs->sb);
    return EOK;
}

int ext4b_group_count(ext4b_device *dev, uint32_t *out)
{
    if (!dev || !out)
        return EINVAL;
    if (!dev->mounted || !dev->bdev.fs)
        return ENODEV;
    if (ext4_sb_feature_incom(&dev->bdev.fs->sb, EXT4_FINCOM_META_BG))
        return ENOTSUP;
    *out = ext4_block_group_cnt(&dev->bdev.fs->sb);
    return EOK;
}

int ext4b_group_stats(ext4b_device *dev, uint32_t first,
                      ext4b_group_info *out, uint32_t max, uint32_t *filled)
{
    if (!dev || !out || !filled)
        return EINVAL;
    if (!dev->mounted || !dev->bdev.fs)
        return ENODEV;

    struct ext4_fs *fs = dev->bdev.fs;
    uint32_t groups = ext4_block_group_cnt(&fs->sb);
    uint32_t n = 0;

    *filled = 0;
    for (uint32_t i = first; i < groups && n < max; i++, n++) {
        int r = bridge_read_group_info(fs, i, &out[n]);
        if (r != EOK)
            return r;
    }
    *filled = n;
    return EOK;
}

/*
 * The superblock carries a cached total of free blocks; the group descriptors
 * carry the per-group counts the allocator actually works from. They are two
 * records of one fact, and only one of them can be trusted at a time.
 *
 * A stick in the field reported more free blocks than the volume has, and the
 * count climbed as files were copied. Six offline reproductions of that
 * workload -- including the same partial-last-group geometry, preallocation,
 * xattrs, tail trimming and delete/rewrite cycles -- all came back exact, so
 * the divergence has not been cornered yet. This prints, in one line at mount,
 * which of the two records is wrong, which is the fork the offline work could
 * not resolve: a bad cached sum is cosmetic until e2fsck, while bad descriptor
 * counts are what fragment allocation down to eight-block runs.
 */
static void bridge_audit_free_accounting(ext4b_device *dev, bool unreplayed)
{
    struct ext4_fs *fs = dev->bdev.fs;
    if (!fs)
        return;

    uint64_t sb_free = ext4_sb_get_free_blocks_cnt(&fs->sb);
    uint64_t total   = ext4_sb_get_blocks_cnt(&fs->sb);
    uint32_t groups  = ext4_block_group_cnt(&fs->sb);
    uint64_t sum     = 0;

    /*
     * Per group, not just in total. A descriptor claiming more free blocks
     * than its group holds is impossible on its own, and the sum hides it:
     * the field volume had three such groups while the descriptors still
     * summed to less than the volume size, so a test on the sum alone
     * reported the damage as confined to the cached total. That verdict says
     * allocation is healthy, which was exactly wrong -- the allocator was
     * scanning groups for free blocks that do not exist.
     */
    uint32_t bad_groups = 0;
    uint32_t first_bad  = 0;

    for (uint32_t i = 0; i < groups; i++) {
        ext4b_group_info g;
        if (bridge_read_group_info(fs, i, &g) != EOK)
            return;              /* META_BG or a read error is its own report */
        sum += g.free_blocks;
        if (g.free_blocks > g.blocks) {
            if (!bad_groups)
                first_bad = i;
            bad_groups++;
        }
    }

    if (sb_free == sum && sb_free <= total && !bad_groups) {
        bridge_logf(1, "free-space accounting agrees: %llu of %llu blocks "
                       "free across %u group(s)%s [build %s]",
                    (unsigned long long)sb_free,
                    (unsigned long long)total, groups,
                    unreplayed ? " (pre-recovery)" : "", EXT4B_BUILD_ID);
        return;
    }

    bridge_logf(3, "free-space accounting disagrees: the superblock says %llu "
                   "free, the %u group descriptors sum to %llu, and the volume "
                   "holds %llu blocks%s -- e2fsck is the fix",
                (unsigned long long)sb_free, groups,
                (unsigned long long)sum, (unsigned long long)total,
                (bad_groups || sum > total)
                    ? "; the descriptors themselves are impossible"
                    : (sb_free > total ? "; only the cached total is "
                                         "impossible" : ""));
    if (bad_groups)
        bridge_logf(3, "  %u group(s) claim more free blocks than they hold, "
                       "starting at group %u -- allocation is working from a "
                       "broken map, so expect short runs [build %s]",
                    bad_groups, first_bad, EXT4B_BUILD_ID);

    /*
     * Whether these numbers are the volume's committed state at all.
     *
     * A read-only mount does not replay, so the superblock read here is the
     * one the last crash left behind, and its cached total can be wildly
     * wrong while the journal holds the correct value a few blocks away.
     * A field volume reported 2,471,492 free of 1,920,357 this way; one
     * read-write mount replayed the log and the same volume read 1,750,596,
     * in agreement with its descriptors. Reporting that as corruption sent
     * an investigation after a number that recovery was about to correct.
     *
     * Per-group impossibility is not in that category: on the same volume
     * replay left all three bad descriptors exactly as they were. So the
     * caveat goes on the totals, and the group line above still stands.
     */
    if (unreplayed)
        bridge_logf(3, "  these are pre-recovery values: the journal is "
                       "unreplayed, so the cached total may simply be stale. "
                       "Mount read-write to replay, then re-read before "
                       "concluding anything from the totals [build %s]",
                    EXT4B_BUILD_ID);
    bridge_logf(3, "  (reported by build %s)", EXT4B_BUILD_ID);
}

int ext4b_mount(ext4b_device *dev, bool read_only)
{
    if (!dev)
        return EINVAL;
    if (dev->mounted)
        return EBUSY;

    /*
     * Safety gate. lwext4 lists RECOVER under EXT_FINCOM_IGNORED, so it will
     * cheerfully mount a filesystem with an unreplayed journal and then write
     * to it — which corrupts the volume. We therefore probe first and refuse
     * a read-write mount of a dirty volume unless recovery has been run.
     */
    ext4b_probe_info info;
    int r = ext4b_probe(dev, &info);
    if (r != EOK)
        return r;

    if (info.verdict == EXT4B_PROBE_NOT_EXT)
        return ENOTSUP;
    if (info.verdict == EXT4B_PROBE_UNSUPPORTED) {
        bridge_log(3, info.unsupported);
        return ENOTSUP;
    }
    if (info.verdict == EXT4B_PROBE_READ_ONLY && !read_only) {
        bridge_log(3, info.unsupported);
        return EROFS;
    }
    if (!read_only && dev->read_only)
        return EROFS;

    r = ext4_device_register(&dev->bdev, BRIDGE_DEV_NAME);
    if (r == EEXIST) {
        /*
         * The device name and the mount point are single global slots, and
         * lwext4 keeps the FIRST registrant: a mount that went ahead from
         * here would be wired to another volume's block device, while the
         * unwritten-extent fast path wrote through &dev->bdev -- this
         * volume's own. Metadata to one medium, data to another. This used to
         * log and carry on, as a diagnostic; it never fired in the field, and
         * once ext4_mount refuses a mount point already in use (lwext4 0080)
         * carrying on would end in the failure path below unregistering the
         * OTHER volume's device. One volume per process: refuse, touching
         * nothing.
         */
        bridge_logf(3, "device slot %s is already registered: another volume "
                       "is mounted in this process; refusing this one "
                       "[build %s]", BRIDGE_DEV_NAME, EXT4B_BUILD_ID);
        return EBUSY;
    }
    if (r != EOK)
        return r;

    r = ext4_mount(BRIDGE_DEV_NAME, BRIDGE_MOUNT_POINT, read_only);
    if (r != EOK) {
        ext4_device_unregister(BRIDGE_DEV_NAME);
        return r;
    }

    dev->mounted   = true;
    dev->read_only = read_only || dev->read_only;

    if (dev->read_only && info.needs_recovery) {
        /* No replay on a read-only mount, so no way to show the committed
         * state: every file predates the crash. Without this line, "the
         * files look old" is unattributable in the field.
         *
         * Level 3, which is the error channel. It was 2, and 2 is the level
         * for things worth having in a log somebody streams on purpose --
         * which nobody does while looking at a volume whose files look wrong.
         * The Swift logger routes >= 3 to os_log's error channel, and the
         * per-mount ring buffer keeps level-3 lines so they can be shown to
         * the person holding the stick rather than only to whoever thinks to
         * go looking. This is the one line that explains the symptom. */
        bridge_log(3, "read-only mount of an unreplayed journal: "
                      "contents predate the last crash");
    }

    if (!dev->read_only) {
        /*
         * Replay before touching anything. lwext4 lists RECOVER under
         * EXT_FINCOM_IGNORED, so ext4_mount() above will happily attach to a
         * volume with an unreplayed journal and let us write over it.
         */
        if (info.needs_recovery) {
            bridge_log(1, "replaying journal");
            uint64_t t0 = mono_ms();
            r = ext4_recover(BRIDGE_MOUNT_POINT);
            if (r != EOK) {
                bridge_logf(3, "journal recovery failed (errno %d) after "
                               "%llu ms; refusing read-write mount",
                            r, (unsigned long long)(mono_ms() - t0));
                ext4_umount(BRIDGE_MOUNT_POINT);
                ext4_device_unregister(BRIDGE_DEV_NAME);
                dev->mounted = false;
                return r;
            }
            struct ext4_fs *rfs = bridge_fs(dev);
            if (rfs && rfs->last_recovery.recovered)
                bridge_logf(1, "journal replayed: %u transaction(s), "
                               "%u block(s), log %u blocks, in %llu ms",
                            rfs->last_recovery.trans_replayed,
                            rfs->last_recovery.blocks_replayed,
                            rfs->last_recovery.log_blocks,
                            (unsigned long long)(mono_ms() - t0));
            else
                bridge_logf(1, "journal replayed in %llu ms",
                            (unsigned long long)(mono_ms() - t0));

            /*
             * And re-validate the superblock, because recovery can have
             * replaced it.
             *
             * jbd2 replays whatever the log says, by block number, and block
             * 1 of a 1 KiB volume is the superblock. Patch 0023 gave that
             * branch a writer; nothing gave it a reader that asks whether
             * what landed is still a filesystem. A log staging garbage for
             * block 1 -- which is four debugfs commands to produce -- left
             * the driver holding a superblock whose s_log_block_size was
             * 955747801, and the very next thing it did was shift by it:
             *
             *   ext4_super.h:95: runtime error: shift exponent 955747801 is
             *   too large for 32-bit type 'int'
             *
             * ext4b_probe reads the superblock from the medium and applies
             * every gate above, so calling it again is exactly the question
             * that needs asking. A volume that recovery has made unreadable
             * is not one to keep mounting: unwind and refuse, and say which
             * of the two states the user is in, because "it mounted before
             * the crash and not after" is otherwise unattributable.
             */
            ext4b_probe_info after;
            int pr = ext4b_probe(dev, &after);
            if (pr != EOK || after.verdict == EXT4B_PROBE_NOT_EXT ||
                after.verdict == EXT4B_PROBE_UNSUPPORTED) {
                bridge_logf(3, "journal replay left an unusable superblock "
                               "(%s); refusing the mount. The log replayed "
                               "over the superblock, which means the volume "
                               "needs e2fsck, not a retry",
                            pr != EOK ? "unreadable"
                                      : (after.unsupported[0] ? after.unsupported
                                                              : "not ext"));
                ext4_umount(BRIDGE_MOUNT_POINT);
                ext4_device_unregister(BRIDGE_DEV_NAME);
                dev->mounted = false;
                return EIO;
            }
            if (after.verdict == EXT4B_PROBE_READ_ONLY) {
                bridge_logf(3, "journal replay left a volume that can only be "
                               "read (%s); refusing the read-write mount",
                            after.unsupported);
                ext4_umount(BRIDGE_MOUNT_POINT);
                ext4_device_unregister(BRIDGE_DEV_NAME);
                dev->mounted = false;
                return EROFS;
            }
        }

        /*
         * Attach the journal. Without this fs->jbd_journal stays NULL, every
         * transaction we open is a silent no-op, and mutations land on the
         * medium unjournaled -- which a power cut then leaves torn with no way
         * to recover. Crash-consistency testing is what exposed this.
         */
        if (info.has_journal) {
            r = ext4_journal_start(BRIDGE_MOUNT_POINT);
            if (r != EOK) {
                bridge_logf(3, "could not start journal (errno %d); "
                               "refusing read-write mount", r);
                ext4_umount(BRIDGE_MOUNT_POINT);
                ext4_device_unregister(BRIDGE_DEV_NAME);
                dev->mounted = false;
                return r;
            }
            dev->journal_running = true;
        }

        /*
         * Finish anything the last session was in the middle of deleting.
         * After journal recovery, because the list itself is journaled state;
         * after the journal is running, because settling an entry means
         * freeing blocks and that has to be a transaction like any other.
         */
        uint32_t freed = 0, dropped = 0;
        uint64_t t0 = mono_ms();
        int orphan_r = dev->skip_orphan_cleanup
                     ? EOK
                     : ext4b_orphan_cleanup(dev, &freed, &dropped);
        if (orphan_r != EOK) {
            bridge_logf(3, "orphan-list cleanup failed (errno %d) after "
                           "reclaiming %u and dropping %u in %llu ms; the "
                           "volume is usable but some space may still be "
                           "unreclaimed",
                        orphan_r, freed, dropped,
                        (unsigned long long)(mono_ms() - t0));
        } else if (freed || dropped) {
            bridge_logf(1, "orphan list: reclaimed %u interrupted delete(s), "
                           "dropped %u stale entry/entries in %llu ms",
                        freed, dropped,
                        (unsigned long long)(mono_ms() - t0));
        }
    }

    bridge_audit_free_accounting(dev, dev->read_only && info.needs_recovery);
    return EOK;
}

int ext4b_unmount(ext4b_device *dev)
{
    if (!dev || !dev->mounted)
        return EINVAL;

    /* Teardown always runs to the end -- a device left half-registered is
     * worse than any single failed step -- but the FIRST failure is the one
     * reported. Four layers each dropped their own error here, and a stick
     * that failed its final write-back ejected "clean". */
    int r = EOK;
    int step;

    /* Before the transaction drain, so the trims it issues go into the same
     * journal as everything else. Blocks allocated ahead of a write are an
     * optimisation between one write and the next; nothing may outlive the
     * mount that took them, or the volume ejects holding space no file uses
     * and only e2fsck can explain it. */
    if (!dev->read_only) {
        struct ext4_fs *fs = bridge_fs(dev);
        if (fs) {
            step = resv_drain(dev, fs);
            if (r == EOK)
                r = step;
        }
    }

    /* Before the journal stops. A transaction still open here is a set of
     * mutations the caller was told had succeeded, and stopping the journal
     * underneath it discards them. */
    step = txn_drain(dev);
    if (r == EOK)
        r = step;

    if (dev->journal_running) {
        step = ext4_journal_stop(BRIDGE_MOUNT_POINT);
        if (r == EOK)
            r = step;
        dev->journal_running = false;
    }

    step = ext4_umount(BRIDGE_MOUNT_POINT);
    if (r == EOK)
        r = step;
    ext4_device_unregister(BRIDGE_DEV_NAME);
    dev->mounted = false;

    if (dev->flush_fn) {
        step = dev->flush_fn(dev->ctx) == 0 ? EOK : EIO;
        if (r == EOK)
            r = step;
    }
    return r;
}

int ext4b_journal_recover(ext4b_device *dev)
{
    if (!dev)
        return EINVAL;
    if (dev->read_only)
        return EROFS;

    /* DiskArbitration's pre-mount check lands here on a device nothing has
     * mounted yet, and lwext4's replay machinery only exists inside a
     * mounted context -- the old EINVAL made the whole check fail, and
     * DiskArbitration answered a failed check by mounting read-only with
     * the journal unreplayed. Every post-crash plug-in served pre-crash
     * contents. Recovery on an unmounted device is a mount and a clean
     * unmount: the mount replays and settles orphans, the unmount
     * checkpoints, and both already report every failure honestly. */
    if (!dev->mounted) {
        int r = ext4b_mount(dev, false);
        if (r != EOK)
            return r;
        return ext4b_unmount(dev);
    }

    int r = ext4_recover(BRIDGE_MOUNT_POINT);
    if (r == EOK && dev->flush_fn)
        /* The claim "replayed the journal" is the claim that the replay is
         * on the medium; a discarded flush made fsck report it anyway. */
        r = dev->flush_fn(dev->ctx) == 0 ? EOK : EIO;
    return r;
}

int ext4b_sync(ext4b_device *dev)
{
    if (!dev || !dev->mounted)
        return EINVAL;

    /* Batched mutations are not on the medium until their transaction
     * commits, and this is the call that promises they are. */
    int dr = txn_drain(dev);
    if (dr != EOK)
        return dr;

    int r = ext4_cache_flush(BRIDGE_MOUNT_POINT);
    if (r != EOK)
        return r;
    if (dev->flush_fn)
        return dev->flush_fn(dev->ctx);
    return EOK;
}

int ext4b_set_label(ext4b_device *dev, const char *label)
{
    if (!dev || !dev->mounted || !label)
        return EINVAL;
    if (dev->read_only)
        return EROFS;

    struct ext4_sblock *sb = NULL;
    int r = ext4_get_sblock(BRIDGE_MOUNT_POINT, &sb);
    if (r != EOK)
        return r;

    size_t len = strlen(label);
    if (len > sizeof(sb->volume_name))
        return ENAMETOOLONG;

    /* Fixed-width and zero-padded: a 16-byte name has no terminator, so the
     * field is cleared first rather than strncpy'd into. */
    memset(sb->volume_name, 0, sizeof(sb->volume_name));
    memcpy(sb->volume_name, label, len);

    /* Write it through now instead of waiting for unmount to flush the
     * superblock: a rename the user can see in Finder but that vanishes on
     * power loss is worse than one that fails outright. */
    r = ext4_sb_write(&dev->bdev, sb);
    if (r != EOK)
        return r;

    if (dev->flush_fn)
        return dev->flush_fn(dev->ctx);
    return EOK;
}

int ext4b_statfs(ext4b_device *dev, ext4b_statfs_info *out)
{
    if (!dev || !dev->mounted || !out)
        return EINVAL;

    struct ext4_mount_stats st;
    int r = ext4_mount_point_stats(BRIDGE_MOUNT_POINT, &st);
    if (r != EOK)
        return r;

    out->block_size   = st.block_size;
    out->total_blocks = st.blocks_count;
    out->free_blocks  = st.free_blocks_count;
    out->total_inodes = st.inodes_count;
    out->free_inodes  = st.free_inodes_count;

    /*
     * A volume can claim more free blocks than it has. Measured on a real
     * stick: 2,045,724 free against 1,920,357 total, which df renders as
     * "negative filesystem block count" and Disk Utility as 106.5% free.
     * The superblock's counters are ordinary metadata and drift like any
     * other -- an interrupted format, an unclean history, a bad sector under
     * the group descriptors.
     *
     * Two things follow. The number is clamped, because passing an
     * impossible one up produces nonsense in every tool that asks and
     * teaches the user to distrust all of them. And it is said out loud
     * once, because the same broken free-space picture is what the block
     * allocator works from: on that stick it handed out four-block runs
     * where a healthy volume gives two hundred and forty, and a copy that
     * should stream ran at 3.9 MB/s. Silent bad numbers are how a corrupt
     * volume passes for a slow driver.
     */
    if (out->free_blocks > out->total_blocks) {
        /*
         * Reported once per mount and then again whenever the count climbs
         * another 4096 blocks. The one-shot version cost a diagnosis: it
         * caught the first crossing at 1,922,214 and stayed silent while the
         * count grew to 2,320,442, hiding the fact that the number *drifts
         * upward as the volume is written* rather than arriving broken.
         */
        if (!dev->warned_free_blocks ||
            out->free_blocks > dev->warned_free_at + 4096) {
            bridge_logf(3, "free block count (%llu) exceeds the volume size "
                           "(%llu blocks) by %llu%s: the superblock's "
                           "accounting is corrupt, allocation will be poor, "
                           "and e2fsck is the fix [build %s]",
                        (unsigned long long)out->free_blocks,
                        (unsigned long long)out->total_blocks,
                        (unsigned long long)(out->free_blocks -
                                             out->total_blocks),
                        dev->warned_free_blocks ? " (still growing)" : "",
                        EXT4B_BUILD_ID);
            dev->warned_free_blocks = true;
            dev->warned_free_at = out->free_blocks;
        }
        out->free_blocks = out->total_blocks;
    }
    if (out->free_inodes > out->total_inodes)
        out->free_inodes = out->total_inodes;

    /*
     * Available != free. s_r_blocks_count is set aside for root so a full
     * volume stays usable by privileged processes; unprivileged callers see
     * it as unavailable, and df/Finder show it as used. Reporting free as
     * available overstates space by (default) 5%. The mount-stats struct does
     * not carry the reserve, so read it from the superblock directly.
     */
    struct ext4_fs *fs = dev->bdev.fs;   /* bridge_fs is defined below */
    uint64_t reserved = 0;
    if (fs) {
        reserved = to_le32(fs->sb.reserved_blocks_count_lo);
        if (to_le32(fs->sb.features_incompatible) & EXT4_FINCOM_64BIT)
            reserved |= (uint64_t)to_le32(fs->sb.reserved_blocks_count_hi) << 32;
    }
    /*
     * Derived from the clamped free count, not from st.free_blocks_count.
     * Clamping only free left available holding the raw value, so df kept
     * printing "Avail 8.9Gi" against a "Size 7.3Gi" volume -- the clamp
     * looked ineffective because the number df shows never went through it.
     */
    out->avail_blocks = (out->free_blocks > reserved)
                      ? out->free_blocks - reserved
                      : 0;
    return EOK;
}
