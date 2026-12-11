/*
 * ext4_probe.c -- probing a superblock, the feature policy, formatting
 * SPDX-License-Identifier: GPL-3.0-or-later
 *
 * Part of the shim; see ext4_bridge_internal.h for how it was cut.
 */

#include "ext4_bridge_internal.h"

/* ================================================================ probe == */

/* Superblock field offsets, from the ext4 on-disk specification. Parsed by
 * hand rather than via lwext4 so that probing never mounts and never trusts
 * structure sizes on untrusted media. */
#define SB_OFFSET              1024

#define SB_SIZE                1024
#define SBF_INODES_COUNT       0x000
#define SBF_BLOCKS_COUNT_LO    0x004
#define SBF_FREE_BLOCKS_LO     0x00C
#define SBF_FREE_INODES        0x010
#define SBF_LOG_BLOCK_SIZE     0x018
#define SBF_MAGIC              0x038
#define SBF_STATE              0x03A
#define SBF_FEATURE_COMPAT     0x05C
#define SBF_FEATURE_INCOMPAT   0x060
#define SBF_FEATURE_RO_COMPAT  0x064
#define SBF_UUID               0x068
#define SBF_VOLUME_NAME        0x078
#define SBF_BLOCKS_COUNT_HI    0x150
#define SBF_FREE_BLOCKS_HI     0x158
#define SBF_CHECKSUM_SEED      0x270
#define SBF_CHECKSUM           0x3FC
/* The geometry fields. Everything the driver later computes an ADDRESS from,
 * which is the class that turns a bad value into an out-of-bounds access
 * rather than a wrong answer. See the gate in ext4b_probe. */
#define SBF_FIRST_DATA_BLOCK   0x014
#define SBF_BLOCKS_PER_GROUP   0x020
#define SBF_INODES_PER_GROUP   0x028
#define SBF_FIRST_INO          0x054
#define SBF_INODE_SIZE         0x058
#define SBF_JOURNAL_INUM       0x0E0
#define SBF_RESERVED_GDT       0x0CE
#define SBF_DESC_SIZE          0x0FE
#define SBF_LOG_GROUPS_PER_FLEX 0x174

#define EXT_MAGIC 0xEF53

/*
 * Feature gate. Deliberately expressed as an allow-list: any bit we have not
 * explicitly vetted causes a refusal or a read-only downgrade. An unknown
 * INCOMPAT bit means the on-disk layout may differ in ways we cannot see, so
 * writing would risk corruption.
 */
/*
 * The policy, as data. One row per feature bit this driver has an opinion
 * about; the probe below walks it, and so does `ext4dump policy`, and so does
 * Tests/run_envelope_tests.sh, which renders docs/ENVELOPE.md's table to the
 * same lines and diffs. That is what keeps the document from drifting away
 * from the code: the code IS the table, and the document has to match it.
 *
 * A bit that is not in the table is refused (INCOMPAT) or downgraded to
 * read-only (RO_COMPAT) with a generic message -- the allow-list rule the
 * comment above describes. A bit that is here as REFUSED or DOWNGRADED is one
 * that has been looked at and given its reason. SUPPORTED bits are the
 * allow-list.
 */
typedef enum {
    EXT4B_POLICY_SUPPORTED,   /* mounts read-write */
    EXT4B_POLICY_DOWNGRADED,  /* mounts read-only, with a reason */
    EXT4B_POLICY_REFUSED,     /* does not mount, with a reason */
} ext4b_policy;

typedef struct {
    char         set;      /* 'I' incompat, 'R' ro_compat */
    uint32_t     bit;
    const char  *name;     /* e2fsprogs' name for it */
    ext4b_policy policy;
    const char  *why;      /* the sentence a person sees, or "" for supported */
} ext4b_feature_rule;

static const ext4b_feature_rule ext4b_feature_rules[] = {
    /* INCOMPAT: the on-disk layout. Unknown means refused. */
    { 'I', 0x0001, "compression",     EXT4B_POLICY_REFUSED,    "filesystem uses compression" },
    { 'I', 0x0002, "filetype",        EXT4B_POLICY_SUPPORTED,  "" },
    { 'I', 0x0004, "needs_recovery",  EXT4B_POLICY_SUPPORTED,  "" },
    { 'I', 0x0008, "journal_dev",     EXT4B_POLICY_REFUSED,    "this is an external journal device" },
    { 'I', 0x0010, "meta_bg",         EXT4B_POLICY_REFUSED,    "filesystem uses meta_bg descriptor placement, which this driver reads incorrectly" },
    { 'I', 0x0040, "extent",          EXT4B_POLICY_SUPPORTED,  "" },
    { 'I', 0x0080, "64bit",           EXT4B_POLICY_SUPPORTED,  "" },
    { 'I', 0x0100, "mmp",             EXT4B_POLICY_SUPPORTED,  "" },
    { 'I', 0x0200, "flex_bg",         EXT4B_POLICY_SUPPORTED,  "" },
    { 'I', 0x0400, "ea_inode",        EXT4B_POLICY_REFUSED,    "filesystem uses EA inodes" },
    { 'I', 0x2000, "metadata_csum_seed", EXT4B_POLICY_SUPPORTED, "" },
    { 'I', 0x4000, "large_dir",       EXT4B_POLICY_REFUSED,    "filesystem uses large directories" },
    { 'I', 0x8000, "inline_data",     EXT4B_POLICY_REFUSED,    "filesystem uses inline data" },
    { 'I', 0x10000, "encrypt",        EXT4B_POLICY_REFUSED,    "filesystem uses encryption (fscrypt)" },
    { 'I', 0x20000, "casefold",       EXT4B_POLICY_REFUSED,    "filesystem uses case-folding" },
    /* RO_COMPAT: safe to read regardless. Unknown means read-only. */
    { 'R', 0x0001, "sparse_super",    EXT4B_POLICY_SUPPORTED,  "" },
    { 'R', 0x0002, "large_file",      EXT4B_POLICY_SUPPORTED,  "" },
    { 'R', 0x0008, "huge_file",       EXT4B_POLICY_SUPPORTED,  "" },
    { 'R', 0x0010, "uninit_bg",       EXT4B_POLICY_SUPPORTED,  "" },
    { 'R', 0x0020, "dir_nlink",       EXT4B_POLICY_SUPPORTED,  "" },
    { 'R', 0x0040, "extra_isize",     EXT4B_POLICY_SUPPORTED,  "" },
    { 'R', 0x0100, "quota",           EXT4B_POLICY_DOWNGRADED, "filesystem uses quotas" },
    /* bigalloc is RO_COMPAT by ext4's rules and REFUSED by this driver's:
     * lwext4 has no cluster concept and sizes bitmap checksums by
     * blocks_per_group, which on a bigalloc volume is clusters x ratio -- a
     * 64 KB read out of a 4 KB buffer at mount. The probe checks this bit
     * before its geometry gate, which the same arithmetic would trip. */
    { 'R', 0x0200, "bigalloc",        EXT4B_POLICY_REFUSED,    "bigalloc (clustered allocation) is not supported by this driver; the volume itself is fine" },
    { 'R', 0x0400, "metadata_csum",   EXT4B_POLICY_SUPPORTED,  "" },
    { 'R', 0x2000, "project",         EXT4B_POLICY_DOWNGRADED, "filesystem uses project quotas" },
    { 'R', 0x8000, "verity",          EXT4B_POLICY_DOWNGRADED, "filesystem uses fs-verity" },
};

/* The allow-lists, derived from the table so they cannot disagree with it. */
static uint32_t ext4b_supported_mask(char set)
{
    uint32_t m = 0;
    for (size_t i = 0; i < sizeof ext4b_feature_rules / sizeof ext4b_feature_rules[0]; i++)
        if (ext4b_feature_rules[i].set == set &&
            ext4b_feature_rules[i].policy == EXT4B_POLICY_SUPPORTED)
            m |= ext4b_feature_rules[i].bit;
    return m;
}

/* The first rule in table order that names a bit in `bits` with `policy`,
 * or NULL. Table order is the order a person is told about them. */
static const ext4b_feature_rule *ext4b_rule_for(char set, uint32_t bits,
                                                ext4b_policy policy)
{
    for (size_t i = 0; i < sizeof ext4b_feature_rules / sizeof ext4b_feature_rules[0]; i++)
        if (ext4b_feature_rules[i].set == set &&
            ext4b_feature_rules[i].policy == policy &&
            (bits & ext4b_feature_rules[i].bit))
            return &ext4b_feature_rules[i];
    return NULL;
}

#define INCOMPAT_SUPPORTED  ext4b_supported_mask('I')
#define RO_COMPAT_SUPPORTED ext4b_supported_mask('R')

#define INCOMPAT_RECOVER 0x0004
#define COMPAT_HAS_JOURNAL 0x0004

static uint16_t rd16(const uint8_t *p, size_t off)
{
    return (uint16_t)(p[off] | ((uint16_t)p[off + 1] << 8));
}

static uint32_t rd32(const uint8_t *p, size_t off)
{
    return (uint32_t)p[off]
         | ((uint32_t)p[off + 1] << 8)
         | ((uint32_t)p[off + 2] << 16)
         | ((uint32_t)p[off + 3] << 24);
}

/*
 * The group descriptor gate: where each group says its bitmaps and its inode
 * table are.
 *
 * The geometry gate checks the numbers in the superblock. These are the
 * numbers the superblock's numbers are used WITH: every inode read goes to
 * bg_inode_table + something, every allocation reads and rewrites the block
 * at bg_block_bitmap. A descriptor that points outside the volume, or back at
 * the superblock, passed every check this driver had, and the volume was
 * mounted read-write on whatever it said. Three of the nightly fuzzer's
 * crashes in 11/2026 were that: a volume of four blocks whose only descriptor
 * put its bitmap far past them, the allocator "finding" free blocks in
 * whatever was read from there, and lwext4 asserting on the block number that
 * came back (crash-084e42c7, ext4_fs.c:1881).
 *
 * The rules are the Linux kernel's, ext4_check_descriptors(), which runs
 * before the kernel will mount anything, so a volume refused here is one
 * Linux refuses too:
 *
 *   - each of the three lies inside the volume -- inside its own group
 *     without flex_bg -- and the inode table fits there whole. Otherwise no
 *     mount at all, read-only included.
 *   - none of them sits on the superblock or the descriptor table. Reading
 *     such a volume is harmless and the kernel allows it; writing rewrites
 *     the superblock as a bitmap. Read-only.
 *   - no two of them share a block, within a group or across groups. This
 *     one is the kernel's block-validity map rather than
 *     ext4_check_descriptors: it refuses overlapping system zones. One
 *     group's inode table laid over another's bitmap passes every rule above,
 *     and then a new file's inode IS bitmap: an allocation for the file
 *     rewrote the file's own extent header, and the next insert indexed its
 *     path at a depth the path was never built for (the nightly's
 *     crash-2871064f, 2026-11-29; hostile fixture 0035). Read-only, for the
 *     same reason as the rule before it.
 *
 * Read straight off the device rather than through lwext4, because this runs
 * before there is a mount -- and the group count is the kernel's, not
 * lwext4's: ext4_block_group_cnt() does not subtract s_first_data_block, so
 * on a 1 KiB-block volume of n x 8192 + 1 blocks (mke2fs makes them) it
 * counts one group more than exist, and that group's "descriptor" is zeroes.
 *
 * Returns 0 for a table that passes, 1 for a refusal and 2 for read-only,
 * with the sentence in `why`. A descriptor block that cannot be read passes:
 * the mount is about to fail on the same block and will say so better.
 */
struct desc_span {
    uint64_t at, len;
    uint32_t group;
    uint8_t  kind;
};

static int desc_span_cmp(const void *a, const void *b)
{
    const struct desc_span *x = a, *y = b;
    return (x->at > y->at) - (x->at < y->at);
}

static int probe_check_descriptors(ext4b_device *dev, const uint8_t *sb,
                                   const ext4b_probe_info *info,
                                   char *why, size_t why_len)
{
    uint32_t bs          = info->block_size;
    uint64_t total       = info->block_count;
    uint64_t first_data  = rd32(sb, SBF_FIRST_DATA_BLOCK);
    uint64_t bpg         = rd32(sb, SBF_BLOCKS_PER_GROUP);
    uint64_t ipg         = rd32(sb, SBF_INODES_PER_GROUP);
    uint64_t inode_size  = rd16(sb, SBF_INODE_SIZE);
    bool     flex        = (info->feature_incompat & 0x0200) != 0;
    /* As lwext4 reads it: the stored size, never below 32, 64BIT or not. */
    uint32_t desc_size   = rd16(sb, SBF_DESC_SIZE);
    if (desc_size < 32)
        desc_size = 32;

    uint64_t groups      = (total - first_data + bpg - 1) / bpg;
    uint32_t per_block   = bs / desc_size;
    uint64_t itb         = (ipg * inode_size + bs - 1) / bs;
    /* The superblock is at first_data, the table in the blocks after it. */
    uint64_t table_last  = first_data + (groups + per_block - 1) / per_block;

    uint8_t *blk = malloc(bs);
    if (!blk)
        return 0;

    /* Every span that passes, for the overlap rule. Twenty bytes a span and
     * three spans a group: 3 MB for a 16 TiB volume. Without the memory the
     * rule is skipped, like the gate itself two lines up. */
    struct desc_span *spans = NULL;
    size_t nspans = 0;
    if (groups <= SIZE_MAX / (3 * sizeof(*spans)))
        spans = malloc((size_t)groups * 3 * sizeof(*spans));

    int verdict = 0;
    for (uint64_t g = 0; g < groups; g++) {
        if (g % per_block == 0 &&
            dev->read_fn(dev->ctx, blk, (first_data + 1 + g / per_block) * bs,
                         bs) != 0)
            break;

        const uint8_t *d = blk + (g % per_block) * desc_size;
        uint64_t at[3] = { rd32(d, 0), rd32(d, 4), rd32(d, 8) };
        if (desc_size > 32) {
            at[0] |= (uint64_t)rd32(d, 0x20) << 32;
            at[1] |= (uint64_t)rd32(d, 0x24) << 32;
            at[2] |= (uint64_t)rd32(d, 0x28) << 32;
        }
        static const char *const name[3] = { "block bitmap", "inode bitmap",
                                             "inode table" };

        uint64_t lo = flex ? first_data : first_data + g * bpg;
        uint64_t hi = (flex || g == groups - 1) ? total - 1 : lo + bpg - 1;

        for (int k = 0; k < 3; k++) {
            uint64_t span = (k == 2) ? itb : 1;
            if (at[k] < lo || at[k] > hi || span > hi - at[k] + 1) {
                snprintf(why, why_len,
                         "group %llu's %s is at block %llu, outside %s "
                         "(the group descriptors are damaged; e2fsck is the fix)",
                         (unsigned long long)g, name[k],
                         (unsigned long long)at[k],
                         flex ? "the volume" : "its group");
                free(spans);
                free(blk);
                return 1;
            }
            if (spans) {
                spans[nspans].at = at[k];
                spans[nspans].len = span;
                spans[nspans].group = (uint32_t)g;
                spans[nspans].kind = (uint8_t)k;
                nspans++;
            }
            if (at[k] <= table_last && verdict == 0) {
                snprintf(why, why_len,
                         "group %llu's %s is at block %llu, on top of the "
                         "superblock or the descriptor table "
                         "(the group descriptors are damaged; e2fsck is the fix)",
                         (unsigned long long)g, name[k],
                         (unsigned long long)at[k]);
                verdict = 2;
            }
        }
    }

    /* Only a table read to its end: a descriptor block that could not be
     * read leaves the rest unjudged, as it does above. */
    if (spans && verdict == 0 && nspans == (size_t)groups * 3) {
        static const char *const name[3] = { "block bitmap", "inode bitmap",
                                             "inode table" };
        qsort(spans, nspans, sizeof(*spans), desc_span_cmp);
        for (size_t i = 1; i < nspans; i++) {
            const struct desc_span *p = &spans[i - 1], *q = &spans[i];
            if (q->at < p->at + p->len) {
                snprintf(why, why_len,
                         "group %u's %s and group %u's %s share block %llu "
                         "(the group descriptors are damaged; e2fsck is the fix)",
                         p->group, name[p->kind], q->group, name[q->kind],
                         (unsigned long long)q->at);
                verdict = 2;
                break;
            }
        }
    }

    free(spans);
    free(blk);
    return verdict;
}

/*
 * Name what a volume without an ext superblock is, when its owner is better
 * served by the name than by silence.
 *
 * The verdict does not change -- NOT_EXT is NOT_EXT. But "not ext" covers
 * random noise and a healthy disk laid out some other way, and the second has
 * an owner waiting to hear why nothing mounted: a LUKS container holding an
 * LVM physical volume (what Ubuntu's encrypted install lays down) was
 * unlocked, looked into and refused with an empty reason.
 *
 * LVM2 keeps its label in one of the first four 512-byte sectors, whatever
 * the device's own sector size: "LABELONE" at the sector's start and the
 * label type "LVM2 001" at byte 24. Both are required: eight bytes that
 * survived something else being written over the sector are not a volume.
 *
 * A read that fails names nothing. The device may be shorter than four
 * sectors, and this is a courtesy, not a gate.
 */
static void identify_foreign(ext4b_device *dev, ext4b_probe_info *out)
{
    enum { LABEL_SECTOR = 512, LABEL_SECTORS = 4, LABEL_TYPE_AT = 24 };
    uint8_t head[LABEL_SECTORS * LABEL_SECTOR];

    if (dev->read_fn(dev->ctx, head, 0, sizeof(head)) != 0)
        return;

    for (size_t at = 0; at < sizeof(head); at += LABEL_SECTOR) {
        if (memcmp(head + at, "LABELONE", 8) == 0 &&
            memcmp(head + at + LABEL_TYPE_AT, "LVM2 001", 8) == 0) {
            snprintf(out->foreign, sizeof(out->foreign),
                     "an LVM physical volume");
            return;
        }
    }
}

int ext4b_probe(ext4b_device *dev, ext4b_probe_info *out)
{
    if (!dev || !out)
        return EINVAL;

    memset(out, 0, sizeof(*out));
    out->verdict = EXT4B_PROBE_NOT_EXT;

    uint8_t sb[SB_SIZE];
    if (dev->read_fn(dev->ctx, sb, SB_OFFSET, SB_SIZE) != 0)
        return EIO;

    if (rd16(sb, SBF_MAGIC) != EXT_MAGIC) {
        identify_foreign(dev, out);
        return EOK;     /* not ext — a valid answer, not an error */
    }

    uint32_t log_bs = rd32(sb, SBF_LOG_BLOCK_SIZE);
    if (log_bs > 6) {   /* 1 KiB << 6 == 64 KiB, the ext4 maximum */
        out->verdict = EXT4B_PROBE_UNSUPPORTED;
        snprintf(out->unsupported, sizeof(out->unsupported),
                 "implausible block size shift (%u)", log_bs);
        return EOK;
    }

    out->block_size        = 1024u << log_bs;
    out->feature_compat    = rd32(sb, SBF_FEATURE_COMPAT);
    out->feature_incompat  = rd32(sb, SBF_FEATURE_INCOMPAT);
    out->feature_ro_compat = rd32(sb, SBF_FEATURE_RO_COMPAT);

    /*
     * The high halves, whether or not 64BIT is set -- because that is how
     * lwext4 reads them. ext4_sb_get_blocks_cnt() ORs s_blocks_count_hi in
     * unconditionally (as the Linux kernel's ext4_blocks_count() does), so a
     * gate that looks at the low half alone validates one number and hands
     * lwext4 another: a 1.2 MB image whose high half said 0x7FFF passed
     * "fits on the device" at 1,200 blocks and was then mounted read-write as
     * a volume of 140,737,488,355,455, and the first write walked an extent
     * path built on that (the nightly's crash-54481eaa, 2026-11-19). The
     * same lesson as the rev-0 inode size below: the number to validate is
     * the one lwext4 will use. A high half without 64BIT is refused by name
     * in the geometry gate.
     */
    uint32_t blocks_count_hi = rd32(sb, SBF_BLOCKS_COUNT_HI);
    out->block_count  = rd32(sb, SBF_BLOCKS_COUNT_LO) |
                        ((uint64_t)blocks_count_hi << 32);
    out->free_blocks  = rd32(sb, SBF_FREE_BLOCKS_LO) |
                        ((uint64_t)rd32(sb, SBF_FREE_BLOCKS_HI) << 32);
    out->inode_count = rd32(sb, SBF_INODES_COUNT);
    out->free_inodes = rd32(sb, SBF_FREE_INODES);

    memcpy(out->uuid, sb + SBF_UUID, 16);
    memcpy(out->label, sb + SBF_VOLUME_NAME, 16);
    out->label[16] = '\0';

    out->has_journal    = (out->feature_compat & COMPAT_HAS_JOURNAL) != 0;
    out->needs_recovery = (out->feature_incompat & INCOMPAT_RECOVER) != 0;

    /* Which ext generation are we looking at? */
    if (out->feature_incompat & 0x0040)        /* EXTENTS */
        out->generation = 4;
    else if (out->has_journal)
        out->generation = 3;
    else
        out->generation = 2;

    /*
     * Sanity: the volume must not claim to be larger than the device. Done by
     * division, not multiplication: block_count is 64-bit and read from
     * untrusted media, and block_size can be 65536, so block_count *
     * block_size can wrap past 2^64 and a wildly oversized volume would sail
     * through a `product > dev_bytes` test. dev_bytes cannot overflow (real
     * device geometry), so comparing block_count against dev_bytes/block_size
     * is exact and wrap-free.
     */
    uint64_t dev_bytes = dev->iface.ph_bcnt * (uint64_t)dev->iface.ph_bsize;
    uint64_t max_blocks = out->block_size ? dev_bytes / out->block_size : 0;
    if (blocks_count_hi != 0 && !(out->feature_incompat & 0x0080)) {
        /* Before the size test, so the sentence names the cause: "larger
         * than the device" is true of this volume and explains nothing. */
        out->verdict = EXT4B_PROBE_UNSUPPORTED;
        snprintf(out->unsupported, sizeof(out->unsupported),
                 "superblock geometry is impossible: the block count needs "
                 "64 bits on a volume without the 64bit feature "
                 "(the superblock is damaged; e2fsck is the fix)");
        return EOK;
    }
    if (out->block_count == 0 || out->block_count > max_blocks) {
        out->verdict = EXT4B_PROBE_UNSUPPORTED;
        snprintf(out->unsupported, sizeof(out->unsupported),
                 "superblock claims %llu blocks, larger than the device",
                 (unsigned long long)out->block_count);
        return EOK;
    }

    /*
     * The geometry gate.
     *
     * Everything above this point checks that the volume is ext and that it
     * fits on the device. This checks that the numbers the driver will
     * compute ADDRESSES from are possible -- which is a different question,
     * and the one that decides whether a corrupt superblock produces a wrong
     * answer or an out-of-bounds access.
     *
     * Found by fuzzing, and this is what it looked like: s_inode_size changed
     * from 256 to 54915, the superblock checksum re-stamped so the volume
     * still passed every check above, and then ext4_fs_inode_checksum read
     * 54915 bytes out of a block-sized buffer on the first readdir. Six bytes
     * on the medium, a heap-buffer-overflow from an `ls`.
     *
     * Each of these is a value ext4 itself cannot produce. Refusing them is
     * not a policy choice about what to support; it is declining to do
     * arithmetic on numbers that cannot be right. The reasons are named
     * individually because "unsupported filesystem" sends a user looking for
     * a different driver, and "e2fsck is the fix" sends them somewhere
     * useful.
     */
    {
        uint32_t bs                = out->block_size;
        uint32_t inode_size        = rd16(sb, SBF_INODE_SIZE);
        uint32_t first_data_block  = rd32(sb, SBF_FIRST_DATA_BLOCK);
        uint32_t blocks_per_group  = rd32(sb, SBF_BLOCKS_PER_GROUP);
        uint32_t inodes_per_group  = rd32(sb, SBF_INODES_PER_GROUP);
        uint32_t first_ino         = rd32(sb, SBF_FIRST_INO);
        uint32_t journal_inum      = rd32(sb, SBF_JOURNAL_INUM);
        uint32_t reserved_gdt      = rd16(sb, SBF_RESERVED_GDT);
        uint32_t flex_shift        = sb[SBF_LOG_GROUPS_PER_FLEX];
        uint32_t rev_level         = rd32(sb, 0x04C);
        uint32_t log_block         = rd32(sb, 0x018);
        uint32_t log_cluster       = rd32(sb, 0x01C);
        bool     bigalloc          = (rd32(sb, 0x064) & 0x0200) != 0;
        const char *why = NULL;
        char detail[96];

        /*
         * A bigalloc volume allocates in clusters of 2^(log_cluster -
         * log_block) blocks, and mke2fs sets s_blocks_per_group to
         * clusters_per_group x that ratio -- so the bitmap bound below is
         * 8 x block size CLUSTERS, i.e. that many blocks times the ratio.
         * The first version of this gate compared against 8 x block size
         * blocks and refused every healthy bigalloc volume as a damaged
         * superblock, telling its owner to run e2fsck on a clean filesystem
         * that used to mount read-only. Bounded, because the shift is off
         * the medium too.
         */
        /*
         * bigalloc is refused here, by name, and not admitted at all. lwext4
         * has no cluster concept: ext4_balloc_bitmap_csum runs the checksum
         * over blocks_per_group / 8 bytes of a block-sized bitmap buffer, and
         * on a bigalloc volume blocks_per_group is clusters x ratio -- 524288
         * for 4 KiB blocks and 64 KiB clusters -- so the first BLOCK_UNINIT
         * group it initialises reads 64 KB out of a 4 KB buffer. That is at
         * mount, from an `ls`. The READ_ONLY verdict this used to give was
         * never safe; the geometry gate closed the hole by accident and named
         * the volume "damaged", which it is not. The honest answer is the
         * feature is not implemented.
         */
        if (bigalloc) {
            /* Its own sentence, from the table, not the geometry wrapper's:
             * the volume is not damaged and e2fsck is not the fix. */
            const ext4b_feature_rule *r = ext4b_rule_for('R', 0x0200, EXT4B_POLICY_REFUSED);
            out->verdict = EXT4B_PROBE_UNSUPPORTED;
            snprintf(out->unsupported, sizeof(out->unsupported), "%s",
                     r ? r->why : "bigalloc is not supported by this driver");
            return EOK;
        }
        uint64_t cluster_ratio = 1;
        (void)log_cluster; (void)log_block;

        /*
         * rev 0 has no s_inode_size field: the inode is 128 bytes by
         * definition. But lwext4 reads the field regardless of revision --
         * ext4_fs_inode_checksum, the xattr walk and the inode initialiser
         * all use ext4_get16(sb, inode_size) raw -- so a rev-0 superblock
         * whose field says 54915 is the fixture-0002 overflow with one more
         * byte changed. The first version of this gate REPLACED the value
         * with 128 for rev 0 and validated the replacement, which is exactly
         * backwards: the number that needs validating is the one lwext4 will
         * use. A rev-0 volume that says anything but 128 is refused.
         */
        if (why)
            ;
        else if (rev_level == 0 && inode_size != 128)
            why = "revision-0 superblock with an inode size other than 128";
        else if (inode_size < 128 || inode_size > bs)
            why = "inode size is outside [128, block size]";
        else if (inode_size & (inode_size - 1))
            why = "inode size is not a power of two";
        else if (blocks_per_group < 8 ||
                 (uint64_t)blocks_per_group > 8ull * bs * cluster_ratio)
            why = "blocks per group is outside [8, 8 x block size]";
        else if (blocks_per_group % 8)
            why = "blocks per group is not a multiple of 8";
        else if (inodes_per_group == 0 || inodes_per_group > 8u * bs)
            why = "inodes per group is outside [1, 8 x block size]";
        else if (inodes_per_group % 8)
            why = "inodes per group is not a multiple of 8";
        else if (inodes_per_group > out->inode_count)
            why = "inodes per group exceeds the total inode count";
        else if (first_data_block != (bs == 1024 ? 1u : 0u))
            why = "first data block does not match the block size";
        else if (out->block_count <= first_data_block)
            why = "the volume has no blocks past its first";
        /* Below 11, the reserved inodes overlap the ones the driver hands
         * out; ext4 has never used a value other than 11 on a rev-1 volume. */
        else if (rev_level != 0 && first_ino < 11)
            why = "first non-reserved inode is below 11";
        else if (journal_inum > out->inode_count)
            why = "journal inode is past the end of the inode table";
        else if (flex_shift > 31)
            why = "flex_bg group shift is impossible";
        else if (reserved_gdt > bs / 4)
            why = "reserved GDT blocks exceed what one block can address";

        /*
         * s_desc_size, whether or not 64BIT is set.
         *
         * ext4 itself ignores the field without 64BIT, and the first version
         * of this gate did too. lwext4 does not: ext4_sb_get_desc_size()
         * returns the stored value clamped only at the bottom, and every
         * descriptor address in the tree is computed from it. An odd value
         * makes (i % dsc_cnt) * dsc_size an odd offset, and the struct
         * pointer built on it is misaligned:
         *
         *   ext4_block_group.h:158: runtime error: member access within
         *   misaligned address ... which requires 4 byte alignment
         *
         * reached from our own free-space audit during ext4b_mount. A value
         * larger than the block makes bsize / dsc_size zero, and the next
         * line divides by it. So: if it is set at all, it has to be a size a
         * descriptor table could have.
         */
        if (!why) {
            uint32_t desc_size = rd16(sb, SBF_DESC_SIZE);
            if (desc_size != 0) {
                if (desc_size < 32 || desc_size > bs)
                    why = "group descriptor size is outside [32, block size]";
                else if (desc_size & (desc_size - 1))
                    why = "group descriptor size is not a power of two";
            } else if (out->feature_incompat & 0x0080) {   /* 64BIT */
                why = "64-bit volume with no group descriptor size";
            }
        }

        /* And the group count has to fit in the 32 bits every caller uses. */
        if (!why) {
            uint64_t groups = (out->block_count - first_data_block +
                               blocks_per_group - 1) / blocks_per_group;
            if (groups == 0 || groups > 0xFFFFFFFFull)
                why = "the volume needs more block groups than ext4 can address";
            /*
             * The inode count is groups x inodes_per_group, exactly. That is
             * the Linux kernel's rule ("inodes count not valid: N vs M",
             * ext4_fill_super) and e2fsck's ("Inode count in superblock is N,
             * should be M"), and lwext4 leans on it from both sides:
             * ext4_inodes_in_group_cnt() sizes the LAST group as
             * inode_count - (groups - 1) x inodes_per_group, so too few
             * inodes underflow that to a few billion and the first create
             * scans a one-block bitmap that far past its end (fixture 0020,
             * the read-write fuzzer), and too many make the last group claim
             * billions of inodes on a twelve-block volume, which every walk
             * then believes (fixture 0022, the soak's fuzzer: a 4,294,967,295
             * inode count and a 52-second read-only walk). The first version
             * of this gate refused only the first direction. e2fsck is the
             * fix.
             */
            else if ((uint64_t)inodes_per_group * groups != out->inode_count)
                why = "inode count is not block groups x inodes per group";
        }

        if (why) {
            out->verdict = EXT4B_PROBE_UNSUPPORTED;
            snprintf(detail, sizeof(detail), "%s", why);
            snprintf(out->unsupported, sizeof(out->unsupported),
                     "superblock geometry is impossible: %s "
                     "(the superblock is damaged; e2fsck is the fix)", detail);
            return EOK;
        }
    }

    /*
     * A damaged superblock reads as an unsupported one. lwext4 folds its
     * checksum test into ext4_sb_check, the same boolean that reports feature
     * problems, so a volume whose superblock checksum does not match is
     * refused as "unsupported filesystem feature" -- sending the user to look
     * for a driver that supports it, when the superblock is simply damaged and
     * e2fsck is the fix. Checked here, before the feature gate, because a
     * corrupt superblock is also the reason feature bits cannot be believed.
     */
    if ((out->feature_ro_compat & 0x0400) &&      /* METADATA_CSUM */
        rd32(sb, SBF_CHECKSUM) != ext4_crc32c(EXT4_CRC32_INIT, sb, SBF_CHECKSUM)) {
        out->verdict = EXT4B_PROBE_UNSUPPORTED;
        snprintf(out->unsupported, sizeof(out->unsupported),
                 "superblock checksum mismatch: the superblock is damaged, "
                 "not unsupported (e2fsck is the fix)");
        return EOK;
    }

    uint32_t bad_incompat = out->feature_incompat & ~(uint32_t)INCOMPAT_SUPPORTED;
    if (bad_incompat) {
        out->verdict = EXT4B_PROBE_UNSUPPORTED;
        /*
         * Name the one a person can act on. The table carries the sentence
         * for every bit this driver has looked at; a bit it has not is the
         * generic case, which is the allow-list doing its job.
         *
         * META_BG is in the table as refused because it was measured: on a
         * meta_bg volume e2fsck calls clean, this driver fails a group
         * descriptor checksum, cannot read an inode, and reports 137 GB of
         * data from an `ls` of a 5 MiB volume; writing leaves inodes in
         * groups still flagged INODE_UNINIT. lwext4's descriptor placement
         * does not agree with e2fsprogs past the first meta block group.
         * Refused rather than downgraded: a driver that returns the wrong
         * bytes is worse than one that declines.
         */
        const ext4b_feature_rule *r = ext4b_rule_for('I', bad_incompat, EXT4B_POLICY_REFUSED);
        snprintf(out->unsupported, sizeof(out->unsupported),
                 "%s (incompat 0x%08x)",
                 r ? r->why : "unsupported incompatible features", bad_incompat);
        return EOK;
    }

    /* After the incompat gate, which has refused the layouts (meta_bg) whose
     * descriptor table is somewhere else; before the read-only verdicts,
     * because a table that points outside the volume is refused for reading
     * too. */
    switch (probe_check_descriptors(dev, sb, out, out->unsupported,
                                    sizeof(out->unsupported))) {
    case 1:
        out->verdict = EXT4B_PROBE_UNSUPPORTED;
        return EOK;
    case 2:
        out->verdict = EXT4B_PROBE_READ_ONLY;
        return EOK;
    default:
        break;
    }

    uint32_t bad_ro = out->feature_ro_compat & ~(uint32_t)RO_COMPAT_SUPPORTED;
    if (bad_ro) {
        out->verdict = EXT4B_PROBE_READ_ONLY;
        const ext4b_feature_rule *r = ext4b_rule_for('R', bad_ro, EXT4B_POLICY_DOWNGRADED);
        snprintf(out->unsupported, sizeof(out->unsupported),
                 "%s (ro_compat 0x%08x)",
                 r ? r->why : "unsupported read-only features", bad_ro);
        return EOK;
    }

    /*
     * metadata_csum_seed (INCOMPAT 0x2000) stores an explicit checksum seed in
     * the superblock so that tune2fs can change the volume UUID without
     * rewriting every metadata checksum on it. mke2fs sets it to
     * crc32c(~0, uuid) at creation, so the stored seed and the derived one
     * agree until somebody runs `tune2fs -U`.
     *
     * lwext4 used to derive the seed from the UUID everywhere and had no
     * notion of the field, so a volume whose UUID had been changed was
     * downgraded to read-only here -- every checksum lwext4 wrote would have
     * been wrong. lwext4 change 0012 gives it ext4_sb_csum_seed(), which
     * honours the stored value, so the volume is now writable and the
     * downgrade is gone. The suites write to that fixture and hand it to
     * e2fsck, which is what a wrong seed would fail.
     */

    out->verdict = EXT4B_PROBE_USABLE;
    return EOK;
}

#ifdef EXT4B_TEST_HOOKS
/*
 * Hand every policy row to the caller, in table order. Test builds only: this
 * is how `ext4dump policy` prints the table and how the envelope suite proves
 * docs/ENVELOPE.md still describes the code.
 */
void ext4b_feature_policy(void (*cb)(void *ctx, char set, uint32_t bit,
                                     const char *name, const char *policy,
                                     const char *why),
                          void *ctx)
{
    static const char *const names[] = { "supported", "read-only", "refused" };
    for (size_t i = 0; i < sizeof ext4b_feature_rules / sizeof ext4b_feature_rules[0]; i++) {
        const ext4b_feature_rule *r = &ext4b_feature_rules[i];
        cb(ctx, r->set, r->bit, r->name, names[r->policy], r->why);
    }
}
#endif

/* =============================================================== format == */

int ext4b_format(ext4b_device *dev, const ext4b_format_options *opts)
{
    if (!dev || !opts)
        return EINVAL;
    if (dev->mounted)
        return EBUSY;
    if (dev->read_only || !dev->write_fn)
        return EROFS;

    /*
     * Never over an LVM physical volume. Whatever the caller established, a
     * format here destroys every logical volume in the group -- the whole of
     * an Ubuntu install, say, not the one volume the person was looking at --
     * and it is the one layout this driver reads but cannot be seen through
     * from Disk Utility. Whoever means it can wipe the label first (wipefs,
     * pvremove), which is a decision about LVM made with LVM's tools.
     *
     * Asked in the probe's order: the superblock first, the label only when
     * there is none. A volume made over an old physical volume keeps the
     * label below its superblock and is that volume -- it mounts read-write
     * -- and refusing to format it said "File exists" about an ext4 disk.
     */
    {
        uint8_t sb[SB_SIZE];
        ext4b_probe_info here;
        memset(&here, 0, sizeof(here));
        if (dev->read_fn(dev->ctx, sb, SB_OFFSET, SB_SIZE) != 0 ||
            rd16(sb, SBF_MAGIC) != EXT_MAGIC)
            identify_foreign(dev, &here);
        if (here.foreign[0]) {
            bridge_logf(3, "will not format: the device is %s, and formatting it "
                           "would destroy every logical volume in its group", here.foreign);
            return EEXIST;
        }
    }

    int fs_type;
    switch (opts->generation) {
    case 2:  fs_type = F_SET_EXT2; break;
    case 3:  fs_type = F_SET_EXT3; break;
    case 4:  fs_type = F_SET_EXT4; break;
    default: return EINVAL;
    }

    /* ext2 has no journal by definition; asking for one would produce a
     * filesystem whose feature bits contradict its own generation. */
    if (opts->generation == 2 && opts->journal)
        return EINVAL;

    /* Below the kernel's 1024-block minimum the journal cannot be written
     * through, by Linux or by jbd_journal_start: a volume nobody could
     * mount read-write. 0 means computed, which is never less. */
    if (opts->journal && opts->journal_blocks != 0 && opts->journal_blocks < 1024)
        return EINVAL;

    switch (opts->block_size) {
    case 0: case 1024: case 2048: case 4096: break;
    default: return EINVAL;
    }

    /* lwext4 addresses the volume in filesystem blocks, so it cannot format a
     * device whose blocks are larger than the filesystem block size. */
    uint32_t block_size = opts->block_size ? opts->block_size : 4096;
    if (dev->iface.ph_bsize > block_size)
        return EINVAL;

    /*
     * Clear foreign filesystem signatures before building ours. ext4 never
     * touches the first 1024 bytes (the "boot area"), which is exactly where
     * FAT, exFAT and NTFS keep their magic -- formatting over a FAT volume
     * would otherwise leave a boot sector that a FAT prober still claims,
     * and the volume goes to the wrong driver. The last 64 KiB gets the same
     * treatment for the signatures that anchor at the end (HFS+ alternate
     * header, RAID metadata). FSKit has a wipeResource facility for this,
     * but it is not reachable from a CLI-initiated format ("no connector
     * talking to fskitd is available"), and 128 KiB of zeroes needs no
     * facility.
     */
    {
        enum { WIPE_SPAN = 64 * 1024 };
        uint64_t dev_bytes = dev->iface.ph_bcnt * (uint64_t)dev->iface.ph_bsize;
        uint8_t *zeroes = calloc(1, WIPE_SPAN);
        if (!zeroes)
            return ENOMEM;
        int wr = 0;
        if (dev_bytes <= 2 * WIPE_SPAN) {
            for (uint64_t off = 0; off < dev_bytes && wr == 0; off += WIPE_SPAN) {
                size_t len = (size_t)((dev_bytes - off < WIPE_SPAN)
                                      ? dev_bytes - off : WIPE_SPAN);
                wr = dev->write_fn(dev->ctx, zeroes, off, len);
            }
        } else {
            wr = dev->write_fn(dev->ctx, zeroes, 0, WIPE_SPAN);
            if (wr == 0)
                wr = dev->write_fn(dev->ctx, zeroes,
                                   dev_bytes - WIPE_SPAN, WIPE_SPAN);
        }
        free(zeroes);
        if (wr != 0)
            return EIO;
    }

    struct ext4_mkfs_info info;
    memset(&info, 0, sizeof(info));
    info.block_size     = block_size;
    info.inode_size     = opts->inode_size;
    info.inodes         = opts->inode_count;
    info.journal        = opts->journal;
    info.journal_blocks = opts->journal_blocks;
    info.label          = opts->label ? opts->label : "";
    memcpy(info.uuid, opts->uuid, sizeof(info.uuid));

    /*
     * ext4_mkfs() drives the block device itself -- it calls ext4_block_init(),
     * binds its own bcache, and tears both down again -- so it must be handed a
     * device that is not already open. That is exactly the state a freshly
     * created ext4b_device is in, and the state mkfs hands it back in
     * (lwext4 0084), so the same device can mount what it has just formatted.
     */
    struct ext4_fs fs;
    memset(&fs, 0, sizeof(fs));

    int r = ext4_mkfs(&fs, &dev->bdev, &info, fs_type);
    if (r != EOK)
        return r;

    /* mkfs wrote through the cache it just destroyed; make sure the bytes have
     * actually reached the medium before we report success. */
    if (dev->flush_fn) {
        int fr = dev->flush_fn(dev->ctx);
        if (fr != 0)
            return fr;
    }
    return EOK;
}

/*
 * A free that ran past the end of the volume, refused by the allocator.
 *
 * The guard stops the damage -- crediting groups that do not exist, which
 * leaves a descriptor claiming more free blocks than its group holds -- but
 * the range is what identifies whatever produced it, and lwext4's own
 * debug output is compiled out of this build. So it comes here.
 */
void ext4b_report_bad_free(uint64_t first, uint32_t count, uint64_t blocks)
{
    bridge_logf(3, "refused a free of %u block(s) at %llu: the range ends at "
                   "%llu, past the end of a %llu-block volume. The accounting "
                   "is protected; the extent that produced this range is not "
                   "-- e2fsck is the fix [build %s]",
                count, (unsigned long long)first,
                (unsigned long long)(first + count - 1),
                (unsigned long long)blocks, EXT4B_BUILD_ID);
}

/*
 * lwext4's own diagnostics, for the two levels worth hearing.
 *
 * Called from the ext4_dbg macro when CONFIG_DEBUG_PRINTF is off, which is
 * every build here. Only "[warn]" and "[error]" are passed on: the rest is
 * per-block tracing that would bury the log and, in an appex, cost work to
 * produce for nobody.
 */
void ext4b_report_dbg(const char *fmt, ...)
{
    if (!fmt)
        return;
    if (strncmp(fmt, DBG_WARN, 6) != 0 && strncmp(fmt, DBG_ERROR, 7) != 0)
        return;

    char msg[512];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(msg, sizeof msg, fmt, ap);
    va_end(ap);

    /* These carry a trailing newline for printf; the logger adds its own. */
    size_t n = strlen(msg);
    while (n > 0 && (msg[n - 1] == '\n' || msg[n - 1] == '\r'))
        msg[--n] = '\0';

    /* bridge_logf already prefixes "core:"; adding another produced
     * "core: core: [warn]" in the field. */
    bridge_logf(3, "%s [build %s]", msg, EXT4B_BUILD_ID);
}
