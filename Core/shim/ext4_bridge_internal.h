/*
 * ext4_bridge_internal.h -- what the shim's source files share, and only them
 * SPDX-License-Identifier: GPL-3.0-or-later
 *
 * Not an interface. ext4_bridge.h is the interface; this is the one
 * translation unit ext4_bridge.c used to be, cut into five along its own
 * section banners. Everything here was file-private before the cut.
 */

#ifndef EXT4_BRIDGE_INTERNAL_H
#define EXT4_BRIDGE_INTERNAL_H

/*
 * ext4_bridge.c — lwext4 ⇄ FSKit bridge implementation.
 *
 * Copyright (C) 2026 open_ext4_for_mac contributors
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

#include <sys/xattr.h>   /* ENOATTR */
#include "ext4_bridge.h"

#include <ext4.h>
#include <ext4_fs.h>
#include <ext4_dir.h>
#include <ext4_inode.h>
#include <ext4_super.h>
#include <ext4_block_group.h>
#include <ext4_extent.h>
#include <ext4_blockdev.h>
#include <ext4_bcache.h>
#include <ext4_trans.h>
#include <ext4_xattr.h>
#include <ext4_crc32.h>
#include <ext4_types.h>
#include <ext4_misc.h>
#include <ext4_errno.h>
#include <ext4_mkfs.h>

#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <stdio.h>
#include <stdarg.h>
#include <time.h>
#include <pthread.h>

#include <stdatomic.h>

/* One volume per extension instance (FSUnaryFileSystem), so fixed names are
 * sufficient for lwext4's global device/mount-point tables. */
#define BRIDGE_DEV_NAME "ext4dev"
#define BRIDGE_MOUNT_POINT "/vol/"

/* Block cache entries. lwext4's default of 8 is sized for microcontrollers;
 * a desktop volume needs far more to avoid thrashing metadata reads. */
#define BRIDGE_BCACHE_BLOCKS 1024

/*
 * Allocating ahead.
 *
 * A bulk write asks the extent layer for exactly the blocks it is about to
 * write, and macOS never hands us more than a megabyte at a time. When one
 * file is being written that is fine -- the next request continues where the
 * last one ended. When several are in flight, which is what a slow medium
 * produces, each file's next request finds its goal taken by whichever file
 * allocated in between, and every write call becomes its own extent. Measured
 * with `ext4dump interleave`: eight 32 MiB files written a megabyte at a time
 * are 2 extents each in sequence and 34 each interleaved.
 *
 * So ask for more than the write needs and leave the rest mapped past
 * end-of-file, where the next write to that inode will find it already
 * mapped. This is, in miniature, what ext4's mballoc inode preallocation
 * does, and it comes with mballoc's obligation: the surplus has to go back.
 *
 * Three things bound it, because an allocator that reserves and forgets is a
 * worse bug than the fragmentation it cures:
 *
 *   - only bulk writes reserve (EXT4B_RESERVE_TRIGGER), so a volume full of
 *     small files never sees it at all;
 *   - at most EXT4B_RESERVE_SLOTS inodes hold a reservation at once, and
 *     taking the ninth slot returns the oldest -- so the space in flight is
 *     capped at slots x ahead, not at the number of files being copied;
 *   - unmount returns whatever is left.
 *
 * The ceiling is deliberately modest for the same reason: a reservation that
 * is too large turns fragmentation of files into fragmentation of free space,
 * which is worse on a volume that fills up.
 */
#define EXT4B_RESERVE_SLOTS    8       /* inodes that may hold one at once */
#define EXT4B_RESERVE_TRIGGER  64      /* blocks in one write before reserving */
#define EXT4B_RESERVE_AHEAD    2048    /* blocks to take beyond the write */

/* How many mutations may share one journal transaction. See txn_finish.
 *
 * Sixteen, and the history matters, because this was sixteen once before and
 * got turned off the same afternoon for corrupting volumes under write
 * reordering. The suspicion recorded here at the time -- writes outside the
 * transaction reordering against the log -- was close but not the mechanism.
 * The journal's own tail pointer was written on every checkpoint completion
 * with no barrier anywhere near it, so it could land before its checkpoint or
 * be lost while the log space it freed was reused. Batching did not cause
 * that; it made the log wrap inside a test run, which is what let anyone see
 * it.
 *
 * lwext4 patches 0017-0020 close it: recoverable-by-Linux tag checksums,
 * parseable revoke counts, revoke-on-free, and a lazily advanced tail that is
 * written with barriers exactly where reuse makes it matter. The claim is not
 * argued from the design; it is measured, by Tests/run_reorder_tests.sh --
 * 236 torn images across geometries x workloads x batch {1,16,64}, every one
 * recovered by the real Linux kernel, with the barriers-ignored negative
 * controls still failing so the suite is known capable of saying no.
 *
 * What batching trades is bounded and stated: an operation is durable when
 * something asks -- sync(2), the batch filling, the journal running low, or
 * unmount -- not when the call returns. That is the contract Linux ext4,
 * HFS+ and APFS give. An undrained batch dies cleanly, which the mount-crash
 * suite's stage 1b asserts. EXT4B_TXN_BATCH overrides for anyone measuring.
 *
 * The value is 64 because 16 was measured and found expensive. Metadata is
 * written home once per transaction, and a small-file workload rewrites the
 * same few blocks every time: 2,000 files touched 138 distinct metadata
 * blocks about seventy times each. Transactions, not bytes, were the cost.
 *
 *   batch   writes   bytes   flushes   unmount
 *      16   20,518   96 MB     7,739   53 writes
 *      64    2,932    7 MB       128   26 writes
 *     256    2,342    3 MB        34   --
 *
 * Seven times fewer commands and thirteen times fewer bytes for the same
 * 2,000 files, all e2fsck-clean, and the eject gets cheaper rather than
 * dearer -- the objection a wider batch invites, measured and answered.
 *
 * 64 rather than 256 because it is the largest value the crash evidence
 * already covers: run_reorder_tests.sh tears 236 images across batch
 * {1,16,64} and the real Linux kernel recovers every one. Going further
 * would mean widening the durability window past what has been tested. */
#define BRIDGE_TXN_BATCH 64


struct ext4b_device {
    struct ext4_blockdev       bdev;
    struct ext4_blockdev_iface iface;
    struct ext4_bcache         bcache;

    void          *ctx;
    ext4b_read_fn  read_fn;
    ext4b_write_fn write_fn;
    ext4b_flush_fn flush_fn;

    uint8_t *block_buf;      /* iface.ph_bbuf backing store */
    bool     read_only;
    bool     mounted;
    bool     journal_running;
    /* Said once per mount, not once per statfs: Finder asks continually. */
    bool     warned_free_blocks;
    uint64_t warned_free_at;    /* last impossible count reported */

    /* Journal batching. `txn_ops` counts mutations accumulated in the
     * currently open transaction; `txn_batch` is how many are allowed to
     * accumulate before it commits. See txn_finish. */
    uint32_t txn_ops;
    uint32_t txn_batch;
    bool     bcache_ready;
    bool     skip_orphan_cleanup;   /* tests only; see ext4b_set_orphan_cleanup */

    /* Inodes currently holding blocks allocated ahead of what they have
     * written, and the logical block each reservation reaches. See
     * "Allocating ahead" above. An inode of 0 means the slot is free; the
     * table is walked linearly because it is eight entries long. */
    struct {
        uint32_t inode;
        uint32_t end_lblk;      /* first logical block NOT reserved */
    } resv[EXT4B_RESERVE_SLOTS];
    uint32_t resv_next;             /* round-robin eviction cursor */
};

typedef enum {
    TOUCH_ATIME = 1 << 0,
    TOUCH_MTIME = 1 << 1,
    TOUCH_CTIME = 1 << 2,
    TOUCH_CRTIME = 1 << 3,
} touch_flags;

/* Macros one part defines and another uses. */
#ifndef EXT4B_BUILD_ID
#define EXT4B_BUILD_ID "unknown"
#endif
/* Guard shared by every mutating entry point. */
#define WRITE_PROLOGUE(dev, fs)                                                \
    struct ext4_fs *fs;                                                        \
    do {                                                                       \
        if (!(dev) || !(dev)->mounted)                                         \
            return EINVAL;                                                     \
        if ((dev)->read_only)                                                  \
            return EROFS;                                                      \
        fs = bridge_fs(dev);                                                   \
        if (!fs)                                                               \
            return EINVAL;                                                     \
    } while (0)

/* The thread holding fs->curr_trans: set by the transaction code in
 * ext4_namespace.c, read by the concurrency guard in ext4_bridge.c. */
extern _Atomic(uintptr_t) g_txn_owner;

/* Functions one part defines and another calls. */

/* ext4_bridge.c */
void bridge_log(int level, const char *msg);
void bridge_logf(int level, const char *fmt, ...);
void io_enter(const char *what);
void io_leave(void);

/* ext4_namespace.c */
bool is_append_only(struct ext4_inode_ref *ref);
bool is_immutable(struct ext4_inode_ref *ref);
void touch(struct ext4_fs *fs, struct ext4_inode_ref *ref,
                  touch_flags which);
int txn_begin(struct ext4_fs *fs);
int txn_drain(ext4b_device *dev);
int txn_finish(ext4b_device *dev, struct ext4_fs *fs, int r);
int txn_settle_frees(ext4b_device *dev, struct ext4_fs *fs);

/* ext4_read.c */
struct ext4_fs *bridge_fs(ext4b_device *dev);
bool inode_has_extra(struct ext4_fs *fs, struct ext4_inode *i,
                            const uint32_t *extra);
void inode_set_gid(struct ext4_inode *i, uint32_t gid);
void inode_set_uid(struct ext4_inode *i, uint32_t uid);
void time_encode(uint32_t *base, uint32_t *extra, bool has_extra,
                        int64_t sec, uint32_t ns);
int xattr_errno(int rc);
const char *xattr_split(const char *name, uint8_t *index, size_t *len);

/* ext4_write.c */
int resv_drain(ext4b_device *dev, struct ext4_fs *fs);
void resv_forget(ext4b_device *dev, uint32_t inode);

#endif /* EXT4_BRIDGE_INTERNAL_H */
