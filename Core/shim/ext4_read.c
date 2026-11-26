/*
 * ext4_read.c -- everything that reads: attributes, directories, data, extents, xattrs
 * SPDX-License-Identifier: GPL-3.0-or-later
 *
 * Part of the shim; see ext4_bridge_internal.h for how it was cut.
 */

#include "ext4_bridge_internal.h"

/* ================================================================ inode == */

struct ext4_fs *bridge_fs(ext4b_device *dev)
{
    return dev->bdev.fs;
}

static ext4b_item_type type_from_mode(uint32_t mode)
{
    switch (mode & EXT4_INODE_MODE_TYPE_MASK) {
    case EXT4_INODE_MODE_FILE:      return EXT4B_TYPE_FILE;
    case EXT4_INODE_MODE_DIRECTORY: return EXT4B_TYPE_DIR;
    case EXT4_INODE_MODE_SOFTLINK:  return EXT4B_TYPE_SYMLINK;
    case EXT4_INODE_MODE_FIFO:      return EXT4B_TYPE_FIFO;
    case EXT4_INODE_MODE_CHARDEV:   return EXT4B_TYPE_CHARDEV;
    case EXT4_INODE_MODE_BLOCKDEV:  return EXT4B_TYPE_BLOCKDEV;
    case EXT4_INODE_MODE_SOCKET:    return EXT4B_TYPE_SOCKET;
    default:                        return EXT4B_TYPE_UNKNOWN;
    }
}

/* The *_extra fields pack nanoseconds in the upper 30 bits. */
static uint32_t nsec_from_extra(uint32_t extra)
{
    return extra >> 2;
}

/*
 * Owner, group and the four times, at their full width.
 *
 * lwext4's accessors are the 1993 inode: ext4_inode_get_uid reads the low
 * sixteen bits and ext4_inode_set_uid assigns a 32-bit value to that
 * sixteen-bit field, so uid 100000 read back as 34464 and a chown wrote the
 * low half and left the high half as it was. Times were the 32-bit seconds
 * alone, read unsigned: a date before 1970 came back in 2106, one after 2038
 * in the past, and nothing ever wrote the nanoseconds -- so a copy that
 * preserves times lost them, and rsync, which compares them, re-sent every
 * file on every run.
 *
 * ext4's encoding: the *_extra word carries nanoseconds in its upper thirty
 * bits and two more bits of seconds in its lower two, added to the signed
 * 32-bit base as (epoch << 32). The extra words exist only where the inode's
 * i_extra_isize reaches them.
 */
static uint32_t inode_uid(struct ext4_inode *i)
{
    return (uint32_t)to_le16(i->uid) |
           ((uint32_t)to_le16(i->osd2.linux2.uid_high) << 16);
}

static uint32_t inode_gid(struct ext4_inode *i)
{
    return (uint32_t)to_le16(i->gid) |
           ((uint32_t)to_le16(i->osd2.linux2.gid_high) << 16);
}

void inode_set_uid(struct ext4_inode *i, uint32_t uid)
{
    i->uid = to_le16((uint16_t)uid);
    i->osd2.linux2.uid_high = to_le16((uint16_t)(uid >> 16));
}

void inode_set_gid(struct ext4_inode *i, uint32_t gid)
{
    i->gid = to_le16((uint16_t)gid);
    i->osd2.linux2.gid_high = to_le16((uint16_t)(gid >> 16));
}

/* Whether the extra word at `extra` lies inside this inode's extra area. */
bool inode_has_extra(struct ext4_fs *fs, struct ext4_inode *i,
                            const uint32_t *extra)
{
    size_t end = (size_t)((const uint8_t *)extra - (const uint8_t *)i) + 4;
    return ext4_get16(&fs->sb, inode_size) > EXT4_GOOD_OLD_INODE_SIZE &&
           end <= (size_t)EXT4_GOOD_OLD_INODE_SIZE +
                  ext4_inode_get_extra_isize(&fs->sb, i);
}

/* `extra_le` is a pointer, and read only when the word exists: on a 128-byte
 * inode it lies past the inode, and for the last inode of a table block past
 * the buffer (ASan, hostile fixtures 0012 and 0023, the day this was
 * written with the word passed by value). */
static int64_t time_decode(uint32_t base_le, const uint32_t *extra_le,
                           bool has_extra, uint32_t *ns)
{
    int64_t sec = (int32_t)to_le32(base_le);
    if (has_extra) {
        uint32_t extra = to_le32(*extra_le);
        sec += (int64_t)(extra & 3) << 32;
        if (ns)
            *ns = extra >> 2;
    } else if (ns) {
        *ns = 0;
    }
    return sec;
}

void time_encode(uint32_t *base, uint32_t *extra, bool has_extra,
                        int64_t sec, uint32_t ns)
{
    if (ns > 999999999u)
        ns = 999999999u;
    if (has_extra) {
        /* What the two epoch bits can add on top of a signed 32-bit base. */
        if (sec < INT32_MIN)
            sec = INT32_MIN;
        if (sec > (int64_t)INT32_MAX + (3ll << 32))
            sec = (int64_t)INT32_MAX + (3ll << 32);
        uint32_t epoch = (uint32_t)(((sec - (int32_t)(uint32_t)sec) >> 32) & 3);
        *base  = to_le32((uint32_t)sec);
        *extra = to_le32((ns << 2) | epoch);
    } else {
        if (sec < INT32_MIN)
            sec = INT32_MIN;
        if (sec > INT32_MAX)
            sec = INT32_MAX;
        *base = to_le32((uint32_t)(int32_t)sec);
    }
}

int ext4b_getattr(ext4b_device *dev, uint32_t inode, ext4b_attrs *out)
{
    if (!dev || !dev->mounted || !out || inode == 0)
        return EINVAL;

    struct ext4_fs *fs = bridge_fs(dev);
    if (!fs)
        return EINVAL;

    struct ext4_inode_ref ref;
    int r = ext4_fs_get_inode_ref(fs, inode, &ref);
    if (r != EOK)
        return r;

    struct ext4_sblock *sb = &fs->sb;
    memset(out, 0, sizeof(*out));

    uint32_t mode = ext4_inode_get_mode(sb, ref.inode);
    out->inode       = inode;
    out->type        = type_from_mode(mode);
    out->mode        = mode & 0x0FFF;
    out->uid         = inode_uid(ref.inode);
    out->gid         = inode_gid(ref.inode);
    out->link_count  = ext4_inode_get_links_cnt(ref.inode);
    out->size        = ext4_inode_get_size(sb, ref.inode);
    out->flags       = ext4_inode_get_flags(ref.inode);
    out->uses_extents = ext4_inode_has_flag(ref.inode, EXT4_INODE_FLAG_EXTENTS);
    out->inline_data  = (out->flags & 0x10000000) != 0;  /* EXT4_INODE_FLAG_INLINE_DATA */

    /* blocks_count is expressed in 512-byte units regardless of block size. */
    out->alloc_size = ext4_inode_get_blocks_count(sb, ref.inode) * 512ull;

    {
        struct ext4_inode *i = ref.inode;
        out->atime = time_decode(i->access_time, &i->atime_extra,
                                 inode_has_extra(fs, i, &i->atime_extra),
                                 &out->atime_ns);
        out->mtime = time_decode(i->modification_time, &i->mtime_extra,
                                 inode_has_extra(fs, i, &i->mtime_extra),
                                 &out->mtime_ns);
        out->ctime = time_decode(i->change_inode_time, &i->ctime_extra,
                                 inode_has_extra(fs, i, &i->ctime_extra),
                                 &out->ctime_ns);
        /* Creation time only exists on inodes large enough to carry it. */
        if (inode_has_extra(fs, i, &i->crtime)) {
            out->crtime = time_decode(i->crtime, &i->crtime_extra,
                                      inode_has_extra(fs, i, &i->crtime_extra),
                                      &out->crtime_ns);
        } else {
            out->crtime    = out->mtime;   /* best available approximation */
            out->crtime_ns = out->mtime_ns;
        }
    }
    (void)nsec_from_extra;

    ext4_fs_put_inode_ref(&ref);
    return EOK;
}

/* ============================================================ directory == */

static ext4b_item_type type_from_dirent(uint8_t ftype)
{
    switch (ftype) {
    case 1:  return EXT4B_TYPE_FILE;
    case 2:  return EXT4B_TYPE_DIR;
    case 3:  return EXT4B_TYPE_CHARDEV;
    case 4:  return EXT4B_TYPE_BLOCKDEV;
    case 5:  return EXT4B_TYPE_FIFO;
    case 6:  return EXT4B_TYPE_SOCKET;
    case 7:  return EXT4B_TYPE_SYMLINK;
    default: return EXT4B_TYPE_UNKNOWN;
    }
}

int ext4b_lookup(ext4b_device *dev,
                 uint32_t dir_inode,
                 const char *name, size_t name_len,
                 uint32_t *out_inode,
                 ext4b_item_type *out_type)
{
    if (!dev || !dev->mounted || !name || !out_inode)
        return EINVAL;
    if (name_len == 0 || name_len > 255)
        return ENAMETOOLONG;

    struct ext4_fs *fs = bridge_fs(dev);
    if (!fs)
        return EINVAL;

    struct ext4_inode_ref parent;
    int r = ext4_fs_get_inode_ref(fs, dir_inode, &parent);
    if (r != EOK)
        return r;

    if (!ext4_inode_is_type(&fs->sb, parent.inode, EXT4_INODE_MODE_DIRECTORY)) {
        ext4_fs_put_inode_ref(&parent);
        return ENOTDIR;
    }

    struct ext4_dir_search_result result;
    r = ext4_dir_find_entry(&result, &parent, name, (uint32_t)name_len);
    if (r != EOK) {
        ext4_fs_put_inode_ref(&parent);
        return r == ENOENT ? ENOENT : r;
    }

    *out_inode = ext4_dir_en_get_inode(result.dentry);
    if (out_type) {
        uint8_t ftype = ext4_dir_en_get_inode_type(&fs->sb, result.dentry);
        *out_type = type_from_dirent(ftype);
    }

    ext4_dir_destroy_result(&parent, &result);
    ext4_fs_put_inode_ref(&parent);
    return EOK;
}

int ext4b_readdir(ext4b_device *dev,
                  uint32_t dir_inode,
                  uint64_t cookie,
                  ext4b_dirent_fn cb,
                  void *cb_ctx)
{
    if (!dev || !dev->mounted || !cb)
        return EINVAL;

    struct ext4_fs *fs = bridge_fs(dev);
    if (!fs)
        return EINVAL;

    struct ext4_inode_ref dir;
    int r = ext4_fs_get_inode_ref(fs, dir_inode, &dir);
    if (r != EOK)
        return r;

    if (!ext4_inode_is_type(&fs->sb, dir.inode, EXT4_INODE_MODE_DIRECTORY)) {
        ext4_fs_put_inode_ref(&dir);
        return ENOTDIR;
    }

    /*
     * Resume at the first entry that starts at or after the cookie, found by
     * walking that block from its start -- never by reading the cookie
     * offset as though an entry began there.
     *
     * A cookie is the byte offset of the entry after the last one returned,
     * and it was handed straight to the iterator. That is right only while
     * the block is unchanged. Delete the entry the cookie names between two
     * calls -- an `rm` while Finder is part-way through a large folder -- and
     * ext4 folds its space into the entry before it but leaves its bytes in
     * place: read at the old offset, the "entry" there is the deleted one,
     * name and inode intact, and the listing returned a file that no longer
     * exists. Walking the block's own rec_len chain lands on a real entry.
     */
    struct ext4_dir_iter it;
    uint32_t dbs = ext4_sb_get_block_size(&fs->sb);
    r = ext4_dir_iterator_init(&it, &dir, cookie - cookie % dbs);
    if (r != EOK) {
        ext4_fs_put_inode_ref(&dir);
        return r;
    }
    while (it.curr != NULL && it.curr_off < cookie) {
        r = ext4_dir_iterator_next(&it);
        if (r != EOK)
            break;
    }
    if (r != EOK) {
        ext4_dir_iterator_fini(&it);
        ext4_fs_put_inode_ref(&dir);
        return r;
    }

    while (it.curr != NULL) {
        uint32_t ino = ext4_dir_en_get_inode(it.curr);

        /* inode 0 marks a deleted slot that still occupies directory space. */
        if (ino == 0) {
            r = ext4_dir_iterator_next(&it);
            if (r != EOK)
                break;
            continue;
        }

        uint16_t nlen  = ext4_dir_en_get_name_len(&fs->sb, it.curr);
        uint8_t  ftype = ext4_dir_en_get_inode_type(&fs->sb, it.curr);
        /*
         * ext4 names are at most EXT4_NAME_LEN (255). A longer one is a
         * corrupt or hostile directory entry; the old code clamped it to 255
         * and handed FSKit a *different* name than what is on disk, which is
         * how a lookup of that name then fails. Skip it instead of inventing
         * a name -- truncatesLongNames is false, and that promise applies to
         * reads too.
         */
        if (nlen > 255) {
            r = ext4_dir_iterator_next(&it);
            if (r != EOK)
                break;
            continue;
        }

        /* Copy the name out before advancing: stepping the iterator may
         * release the underlying block and invalidate it.curr. */
        char namebuf[256];
        memcpy(namebuf, it.curr->name, nlen);
        namebuf[nlen] = '\0';

        /* Advance first, so the cookie handed to the callback resumes *after*
         * this entry — matching FSKit's packEntry(nextCookie:) contract. */
        r = ext4_dir_iterator_next(&it);
        if (r != EOK)
            break;

        if (!cb(cb_ctx, namebuf, nlen, ino,
                type_from_dirent(ftype), it.curr_off))
            break;
    }

    ext4_dir_iterator_fini(&it);
    ext4_fs_put_inode_ref(&dir);
    return r;
}

/* ================================================================= data == */

int ext4b_read(ext4b_device *dev,
               uint32_t inode,
               uint64_t offset,
               void *buf,
               size_t count,
               size_t *out_read)
{
    if (!dev || !dev->mounted || !buf || !out_read)
        return EINVAL;

    *out_read = 0;
    if (count == 0)
        return EOK;

    struct ext4_fs *fs = bridge_fs(dev);
    if (!fs)
        return EINVAL;

    struct ext4_inode_ref ref;
    int r = ext4_fs_get_inode_ref(fs, inode, &ref);
    if (r != EOK)
        return r;

    uint64_t size = ext4_inode_get_size(&fs->sb, ref.inode);
    if (offset >= size) {
        ext4_fs_put_inode_ref(&ref);
        return EOK;             /* reading past EOF is not an error */
    }
    if (offset + count > size)
        count = (size_t)(size - offset);

    uint32_t bsize = ext4_sb_get_block_size(&fs->sb);
    uint8_t *dst = buf;
    size_t remaining = count;

    /*
     * Whole contiguous blocks are read with one device command per run, for
     * the reason the write path above coalesces: this loop issued one read
     * per block -- 25,606 of them for a 100 MB file -- and a USB stick
     * charges a round trip for each.
     *
     * A run is read straight into the caller's buffer rather than through
     * the block cache, which is both faster and more correct here. File data
     * is written directly to the medium (ext4_block_writebytes), and nothing
     * invalidates a cached copy when that happens, so a block read once and
     * still resident could answer a later read with pre-write contents. The
     * medium is the truth for data blocks; the one thing that outranks it is
     * a buffer still holding unwritten changes, so any DIRTY resident is
     * copied over the run afterwards. Partial head and tail blocks keep the
     * cached path, where a read-modify-write wants the buffer anyway.
     */
    while (remaining > 0) {
        uint32_t lblk = (uint32_t)((offset) / bsize);
        uint32_t in_blk_off = (uint32_t)(offset % bsize);
        uint32_t chunk = bsize - in_blk_off;
        if (chunk > remaining)
            chunk = (uint32_t)remaining;

        ext4_fsblk_t fblk = 0;
        r = ext4_fs_get_inode_dblk_idx(&ref, lblk, &fblk, true);
        if (r != EOK)
            break;

        if (in_blk_off == 0 && chunk == bsize && fblk != 0) {
            /* Extend the run as far as the mapping stays contiguous. */
            uint32_t run = 1;
            while ((size_t)(run + 1) * bsize <= remaining) {
                ext4_fsblk_t next = 0;
                if (ext4_fs_get_inode_dblk_idx(&ref, lblk + run, &next,
                                               true) != EOK)
                    break;
                if (next != fblk + run)
                    break;
                run++;
            }

            r = ext4_blocks_get_direct(&dev->bdev, dst, fblk, run);
            if (r != EOK)
                break;

            for (uint32_t i = 0; i < run; i++) {
                struct ext4_block cached;
                struct ext4_buf *cbuf =
                    ext4_bcache_find_get(dev->bdev.bc, &cached, fblk + i);
                if (cbuf) {
                    if (ext4_bcache_test_flag(cbuf, BC_DIRTY))
                        memcpy(dst + (size_t)i * bsize, cbuf->data, bsize);
                    ext4_block_set(&dev->bdev, &cached);
                }
            }

            chunk = run * bsize;
        } else if (fblk == 0) {
            /* Sparse hole — reads as zeroes. */
            memset(dst, 0, chunk);
        } else {
            struct ext4_block b;
            r = ext4_block_get(&dev->bdev, &b, fblk);
            if (r != EOK)
                break;
            memcpy(dst, b.data + in_blk_off, chunk);
            ext4_block_set(&dev->bdev, &b);
        }

        dst       += chunk;
        offset    += chunk;
        remaining -= chunk;
        *out_read += chunk;
    }

    ext4_fs_put_inode_ref(&ref);
    /* count was clamped to EOF above, so a loop that stopped short stopped on
     * an error -- and a short count with rc 0 is indistinguishable from EOF
     * to the caller. `cp` off a failing stick was producing silently
     * truncated files this way. *out_read still says how far we got. */
    return r;
}

int ext4b_readlink(ext4b_device *dev,
                   uint32_t inode,
                   char *buf, size_t buf_size,
                   size_t *out_len)
{
    if (!dev || !dev->mounted || !buf || !out_len || buf_size == 0)
        return EINVAL;

    struct ext4_fs *fs = bridge_fs(dev);
    if (!fs)
        return EINVAL;

    struct ext4_inode_ref ref;
    int r = ext4_fs_get_inode_ref(fs, inode, &ref);
    if (r != EOK)
        return r;

    if (!ext4_inode_is_type(&fs->sb, ref.inode, EXT4_INODE_MODE_SOFTLINK)) {
        ext4_fs_put_inode_ref(&ref);
        return EINVAL;
    }

    uint64_t size = ext4_inode_get_size(&fs->sb, ref.inode);
    if (size >= buf_size) {
        ext4_fs_put_inode_ref(&ref);
        return ENAMETOOLONG;
    }

    /* Targets shorter than 60 bytes live inline in the block pointer array;
     * longer ones occupy a data block. */
    if (size < sizeof(ref.inode->blocks)) {
        memcpy(buf, ref.inode->blocks, (size_t)size);
        buf[size] = '\0';
        *out_len = (size_t)size;
        ext4_fs_put_inode_ref(&ref);
        return EOK;
    }

    ext4_fs_put_inode_ref(&ref);

    size_t got = 0;
    r = ext4b_read(dev, inode, 0, buf, (size_t)size, &got);
    if (r != EOK)
        return r;
    buf[got] = '\0';
    *out_len = got;
    return EOK;
}

/* ============================================================== extents == */

int ext4b_map_extents(ext4b_device *dev,
                      uint32_t inode,
                      uint64_t offset,
                      uint64_t length,
                      ext4b_extent *out,
                      size_t max_extents,
                      size_t *out_count)
{
    if (!dev || !dev->mounted || !out || !out_count || max_extents == 0)
        return EINVAL;

    *out_count = 0;
    if (length == 0)
        return EOK;

    struct ext4_fs *fs = bridge_fs(dev);
    if (!fs)
        return EINVAL;

    struct ext4_inode_ref ref;
    int r = ext4_fs_get_inode_ref(fs, inode, &ref);
    if (r != EOK)
        return r;

    uint32_t bsize = ext4_sb_get_block_size(&fs->sb);
    uint64_t fsize = ext4_inode_get_size(&fs->sb, ref.inode);

    size_t n = 0;

#if CONFIG_EXTENT_ENABLE && CONFIG_EXTENTS_ENABLE
    /* Extent-mapped inodes get the accurate answer: the probe can tell an
     * unwritten extent from a hole -- the mapping API folds both into 0 --
     * and is not clamped to i_size, so preallocated blocks past EOF are
     * visible. That is not cosmetic: it is how the tests see them. */
    if (ext4_inode_has_flag(ref.inode, EXT4_INODE_FLAG_EXTENTS)) {
        uint32_t lblk     = (uint32_t)(offset / bsize);
        uint32_t end_lblk = (uint32_t)((offset + length - 1) / bsize);
        while (lblk <= end_lblk && n < max_extents) {
            ext4_fsblk_t fblk = 0;
            uint32_t run = 0;
            bool unwr = false;
            r = ext4_extent_probe(&ref, lblk, &fblk, &run, &unwr);
            if (r != EOK)
                break;
            if (fblk == 0 && run == 0)
                break;                     /* the gap runs to EOF */
            if (run > end_lblk - lblk + 1)
                run = end_lblk - lblk + 1;
            out[n].logical_offset  = (uint64_t)lblk * bsize;
            out[n].physical_offset = (uint64_t)fblk * bsize;
            out[n].length          = (uint64_t)run * bsize;
            out[n].is_hole         = (fblk == 0);
            out[n].is_unwritten    = unwr;
            n++;
            lblk += run;
        }
        *out_count = n;
        ext4_fs_put_inode_ref(&ref);
        /* Both normal exits (gap to EOF, out[] full) leave r == EOK; a
         * nonzero r is a probe that failed mid-file, and a silently
         * truncated map is a wrong map. */
        return r;
    }
#endif

    if (offset >= fsize) {
        ext4_fs_put_inode_ref(&ref);
        return EOK;
    }
    if (offset + length > fsize)
        length = fsize - offset;

    uint32_t lblk     = (uint32_t)(offset / bsize);
    uint32_t end_lblk = (uint32_t)((offset + length - 1) / bsize);

    while (lblk <= end_lblk && n < max_extents) {
        ext4_fsblk_t fblk = 0;
        r = ext4_fs_get_inode_dblk_idx(&ref, lblk, &fblk, true);
        if (r != EOK)
            break;

        /* Coalesce the longest physically contiguous run starting here. */
        uint32_t run = 1;
        while (lblk + run <= end_lblk) {
            ext4_fsblk_t next = 0;
            if (ext4_fs_get_inode_dblk_idx(&ref, lblk + run, &next, true) != EOK)
                break;
            bool contiguous = (fblk == 0) ? (next == 0) : (next == fblk + run);
            if (!contiguous)
                break;
            run++;
        }

        out[n].logical_offset  = (uint64_t)lblk * bsize;
        out[n].physical_offset = (uint64_t)fblk * bsize;
        out[n].length          = (uint64_t)run * bsize;
        out[n].is_hole         = (fblk == 0);
        out[n].is_unwritten    = false;    /* indirect files have no such state */
        n++;

        lblk += run;
    }

    *out_count = n;
    ext4_fs_put_inode_ref(&ref);
    /* Same contract as the extent path above: nonzero r means the map
     * stopped on an error, not at EOF. */
    return r;
}

/* ------------------------------------------------------- xattr namespaces -- */
/*
 * ext4 stores an attribute as (namespace index, suffix): "user.colour" is
 * index 1 plus "colour". macOS attribute names carry no such namespace --
 * Finder and the kernel set names like com.apple.provenance,
 * com.apple.FinderInfo and com.apple.quarantine directly.
 *
 * Names that already carry an ext4 namespace pass through untouched, so a
 * volume shared with Linux keeps its user and security semantics. Anything
 * else is filed under the user namespace with its full name preserved, which
 * is what lets macOS metadata round-trip; on Linux it shows up as
 * "user.com.apple.provenance".
 */
#define EXT4B_XATTR_INDEX_USER 1

const char *xattr_split(const char *name, uint8_t *index, size_t *len)
{
    bool found = false;
    size_t sub_len = 0;
    const char *sub =
        ext4_extract_xattr_name(name, strlen(name), index, &sub_len, &found);
    if (found) {
        *len = sub_len;
        return sub;
    }
    *index = EXT4B_XATTR_INDEX_USER;
    *len = strlen(name);
    return name;
}

/* ================================================================ xattr == */

int ext4b_listxattr(ext4b_device *dev, uint32_t inode,
                    ext4b_xattr_fn cb, void *cb_ctx)
{
    if (!dev || !dev->mounted || !cb)
        return EINVAL;

    struct ext4_fs *fs = bridge_fs(dev);
    if (!fs)
        return EINVAL;

    struct ext4_inode_ref ref;
    int r = ext4_fs_get_inode_ref(fs, inode, &ref);
    if (r != EOK)
        return r;

    size_t list_len = 0;
    r = ext4_xattr_list(&ref, NULL, &list_len);
    if (r != EOK || list_len == 0) {
        ext4_fs_put_inode_ref(&ref);
        return r;
    }

    struct ext4_xattr_list_entry *list = calloc(1, list_len);
    if (!list) {
        ext4_fs_put_inode_ref(&ref);
        return ENOMEM;
    }

    r = ext4_xattr_list(&ref, list, &list_len);
    if (r == EOK) {
        for (struct ext4_xattr_list_entry *e = list; e != NULL; e = e->next) {
            size_t plen = 0;
            const char *prefix = ext4_get_xattr_name_prefix(e->name_index, &plen);
            char full[256];
            if (plen + e->name_len >= sizeof(full))
                continue;
            if (plen && prefix)
                memcpy(full, prefix, plen);
            memcpy(full + plen, e->name, e->name_len);
            full[plen + e->name_len] = '\0';
            if (!cb(cb_ctx, full, plen + e->name_len))
                break;
        }
    }

    free(list);
    ext4_fs_put_inode_ref(&ref);
    return r;
}

/*
 * "This attribute is not set" has two names, and the platforms disagree.
 *
 * lwext4 speaks Linux and returns ENODATA, which is what Linux's getxattr(2)
 * documents. macOS documents ENOATTR for the same condition, and its value is
 * different -- 93 against 96. Handing ENODATA to a macOS caller is not a
 * near-miss: getxattr(2) never returns it, so callers that switch on the
 * errno fall through to their error path. Finder does exactly that, and
 * refuses to copy a file whose com.apple.FinderInfo it cannot resolve.
 *
 * Translated here rather than in lwext4, because lwext4 is right about Linux.
 */
int xattr_errno(int rc)
{
    /*
     * ENOATTR is macOS's name; Linux calls the same condition ENODATA and has
     * no ENOATTR at all. The shim's callers on macOS need ENOATTR -- Finder
     * stops copying a file without it -- so the mapping stays, and on Linux
     * the answer is already the right one.
     */
#ifdef ENOATTR
    return rc == ENODATA ? ENOATTR : rc;
#else
    return rc;
#endif
}

int ext4b_getxattr(ext4b_device *dev, uint32_t inode,
                   const char *name,
                   void *buf, size_t buf_size, size_t *out_len)
{
    if (!dev || !dev->mounted || !name || !out_len)
        return EINVAL;

    struct ext4_fs *fs = bridge_fs(dev);
    if (!fs)
        return EINVAL;

    struct ext4_inode_ref ref;
    int r = ext4_fs_get_inode_ref(fs, inode, &ref);
    if (r != EOK)
        return r;

    uint8_t name_index = 0;
    size_t  name_len   = 0;
    const char *short_name = xattr_split(name, &name_index, &name_len);

    r = ext4_xattr_get(&ref, name_index, short_name, name_len,
                       buf, buf_size, out_len);
    ext4_fs_put_inode_ref(&ref);
    return xattr_errno(r);
}
