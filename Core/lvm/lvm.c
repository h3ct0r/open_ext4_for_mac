//
//  lvm.c
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  LVM2 metadata, read; one linear logical volume, mapped. See lvm.h for
//  what is in scope and what is refused.
//
//  Every number below came off the disk. The rule throughout: a value is
//  checked against what it is about to index, before it indexes it, and
//  anything that does not add up is a sentence in `why`, never a guess.
//

#include "lvm.h"

#include <errno.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define SECTOR            512u
#define LABEL_SECTORS     4u
#define MDA_HEADER_SIZE   512u
#define ID_LEN            32u
#define INITIAL_CRC       0xf597a6cfu
#define RAW_LOCN_IGNORED  0x00000001u

/* Ceilings on what the text may make us do. LVM's default metadata area is
 * 1 MiB and its text a few KiB per logical volume; these are generous by two
 * orders of magnitude and still bound the allocation an input can cause. */
#define LVM_MAX_TEXT      (8u << 20)
#define LVM_MAX_NODES     (1u << 18)
#define LVM_MAX_DEPTH     32u
#define LVM_MAX_MDAS      8u

static const char FMTT_MAGIC[16] = {
    ' ', 'L', 'V', 'M', '2', ' ', 'x', '[', '5', 'A', '%', 'r', '0', 'N', '*', '>'
};

#define DAMAGED "the LVM metadata is damaged: "
#define LINEAR_ONLY "and Ext4Mac reads linear logical volumes only"

const char *lvm_strstatus(lvm_status s)
{
    switch (s) {
    case LVM_OK:          return "ok";
    case LVM_NOT_LVM:     return "not an LVM physical volume";
    case LVM_UNSUPPORTED: return "an LVM layout this reader does not support";
    case LVM_IO:          return "I/O error";
    case LVM_CORRUPT:     return "damaged LVM metadata";
    }
    return "unknown";
}

static void say(char *why, size_t len, const char *fmt, ...)
{
    if (!why || len == 0)
        return;
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(why, len, fmt, ap);
    va_end(ap);
}

/* LVM's own CRC: the reflected CRC-32 polynomial, a nibble at a time, seeded
 * with 0xf597a6cf and never inverted. Not zlib's crc32, which inverts. */
static uint32_t lvm_crc(uint32_t crc, const uint8_t *buf, size_t size)
{
    static const uint32_t tab[16] = {
        0x00000000, 0x1db71064, 0x3b6e20c8, 0x26d930ac,
        0x76dc4190, 0x6b6b51f4, 0x4db26158, 0x5005713c,
        0xedb88320, 0xf00f9344, 0xd6d6a3e8, 0xcb61b38c,
        0x9b64c2b0, 0x86d3d2d4, 0xa00ae278, 0xbdbdf21c
    };
    for (size_t i = 0; i < size; i++) {
        crc ^= buf[i];
        crc = (crc >> 4) ^ tab[crc & 0xf];
        crc = (crc >> 4) ^ tab[crc & 0xf];
    }
    return crc;
}

static uint32_t le32(const uint8_t *p)
{
    return (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24;
}

static uint64_t le64(const uint8_t *p)
{
    return (uint64_t)le32(p) | (uint64_t)le32(p + 4) << 32;
}

/* ================================================================ parser == */
/*
 * LVM's config syntax, as far as the metadata uses it:
 *
 *     file    := item*
 *     item    := name ( '=' value | '{' item* '}' )
 *     value   := string | number | '[' ( value ( ',' value )* )? ']'
 *
 * with '#' comments to the end of a line. Nodes live in one array and refer
 * to each other by index, so a realloc mid-parse moves nothing anybody holds.
 * Depth is bounded, so the recursion is; the node count is bounded, so the
 * array is.
 */

enum { N_SECTION, N_INT, N_FLOAT, N_STRING, N_LIST };

typedef struct {
    const char *key;
    uint32_t    key_len;
    uint8_t     type;
    bool        neg;
    bool        overflow;
    uint64_t    ival;
    const char *str;
    uint32_t    str_len;
    int32_t     child;
    int32_t     next;
} cnode;

typedef struct {
    const char *p, *end;
    cnode      *nodes;
    uint32_t    n, cap;
    char        err[80];
    bool        failed;
} parser;

static void fail(parser *ps, const char *what)
{
    if (!ps->failed) {
        ps->failed = true;
        snprintf(ps->err, sizeof ps->err, "%s", what);
    }
}

static int32_t new_node(parser *ps)
{
    if (ps->failed)
        return -1;
    if (ps->n >= LVM_MAX_NODES) {
        fail(ps, "more entries than any volume group has");
        return -1;
    }
    if (ps->n == ps->cap) {
        uint32_t cap = ps->cap ? ps->cap * 2 : 256;
        if (cap > LVM_MAX_NODES)
            cap = LVM_MAX_NODES;
        cnode *next = realloc(ps->nodes, (size_t)cap * sizeof *next);
        if (!next) {
            fail(ps, "out of memory");
            return -1;
        }
        ps->nodes = next;
        ps->cap = cap;
    }
    cnode *c = &ps->nodes[ps->n];
    memset(c, 0, sizeof *c);
    c->child = c->next = -1;
    return (int32_t)ps->n++;
}

static bool is_space(char c)
{
    return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f' || c == '\v';
}

/* A name is any run of printable ASCII that is not syntax. LVM's own names
 * are narrower ([A-Za-z0-9+_.-]); being wider here costs nothing, since a
 * name is only ever compared, and the length is bounded below. */
static bool is_name(char c)
{
    unsigned char u = (unsigned char)c;
    if (u < 0x21 || u > 0x7e)
        return false;
    return !strchr("#={}[],\"", c);
}

static void skip_ws(parser *ps)
{
    while (ps->p < ps->end) {
        if (*ps->p == '#') {
            while (ps->p < ps->end && *ps->p != '\n')
                ps->p++;
        } else if (is_space(*ps->p)) {
            ps->p++;
        } else {
            break;
        }
    }
}

static bool at_delim(const parser *ps)
{
    if (ps->p >= ps->end)
        return true;
    char c = *ps->p;
    return is_space(c) || c == ',' || c == ']' || c == '}' || c == '#';
}

static bool parse_value(parser *ps, int32_t idx, unsigned depth);

static int32_t parse_items(parser *ps, unsigned depth, bool in_section)
{
    int32_t first = -1, last = -1;
    for (;;) {
        skip_ws(ps);
        if (ps->p >= ps->end) {
            if (in_section)
                fail(ps, "a section never ends");
            break;
        }
        if (*ps->p == '}') {
            if (!in_section) {
                fail(ps, "a section ends that never began");
                return -1;
            }
            ps->p++;
            break;
        }
        const char *k = ps->p;
        while (ps->p < ps->end && is_name(*ps->p))
            ps->p++;
        size_t klen = (size_t)(ps->p - k);
        if (klen == 0) {
            fail(ps, "a character where a name should be");
            return -1;
        }
        if (klen >= LVM_NAME_MAX) {
            fail(ps, "a name longer than LVM allows");
            return -1;
        }
        int32_t idx = new_node(ps);
        if (idx < 0)
            return -1;
        ps->nodes[idx].key = k;
        ps->nodes[idx].key_len = (uint32_t)klen;

        skip_ws(ps);
        if (ps->p < ps->end && *ps->p == '{') {
            ps->p++;
            if (depth + 1 > LVM_MAX_DEPTH) {
                fail(ps, "sections nested deeper than LVM writes them");
                return -1;
            }
            int32_t child = parse_items(ps, depth + 1, true);
            if (ps->failed)
                return -1;
            ps->nodes[idx].type = N_SECTION;
            ps->nodes[idx].child = child;
        } else if (ps->p < ps->end && *ps->p == '=') {
            ps->p++;
            if (!parse_value(ps, idx, depth + 1))
                return -1;
        } else {
            fail(ps, "a name with no value");
            return -1;
        }

        if (last < 0)
            first = idx;
        else
            ps->nodes[last].next = idx;
        last = idx;
    }
    return ps->failed ? -1 : first;
}

static bool parse_value(parser *ps, int32_t idx, unsigned depth)
{
    if (depth > LVM_MAX_DEPTH) {
        fail(ps, "values nested deeper than LVM writes them");
        return false;
    }
    skip_ws(ps);
    if (ps->p >= ps->end) {
        fail(ps, "a value is missing");
        return false;
    }

    char c = *ps->p;
    if (c == '"') {
        const char *s = ++ps->p;
        while (ps->p < ps->end && *ps->p != '"') {
            if (*ps->p == '\\' && ps->p + 1 < ps->end)
                ps->p++;
            ps->p++;
        }
        if (ps->p >= ps->end) {
            fail(ps, "a string never ends");
            return false;
        }
        size_t slen = (size_t)(ps->p - s);
        ps->p++;
        if (slen > UINT32_MAX) {
            fail(ps, "a string longer than any metadata");
            return false;
        }
        ps->nodes[idx].type = N_STRING;
        ps->nodes[idx].str = s;
        ps->nodes[idx].str_len = (uint32_t)slen;
        return true;
    }

    if (c == '[') {
        ps->p++;
        ps->nodes[idx].type = N_LIST;
        int32_t first = -1, last = -1;
        skip_ws(ps);
        if (ps->p < ps->end && *ps->p == ']') {
            ps->p++;
            return true;
        }
        for (;;) {
            int32_t e = new_node(ps);
            if (e < 0)
                return false;
            if (!parse_value(ps, e, depth + 1))
                return false;
            if (last < 0)
                first = e;
            else
                ps->nodes[last].next = e;
            last = e;
            skip_ws(ps);
            if (ps->p < ps->end && *ps->p == ',') {
                ps->p++;
                continue;
            }
            if (ps->p < ps->end && *ps->p == ']') {
                ps->p++;
                break;
            }
            fail(ps, "a list that is not closed");
            return false;
        }
        ps->nodes[idx].child = first;
        return true;
    }

    if (c == '-' || (c >= '0' && c <= '9')) {
        bool neg = false, overflow = false, digits = false;
        uint64_t v = 0;
        if (c == '-') {
            neg = true;
            ps->p++;
        }
        while (ps->p < ps->end && *ps->p >= '0' && *ps->p <= '9') {
            unsigned d = (unsigned)(*ps->p - '0');
            if (v > (UINT64_MAX - d) / 10)
                overflow = true;
            else
                v = v * 10 + d;
            digits = true;
            ps->p++;
        }
        uint8_t type = N_INT;
        if (ps->p < ps->end && *ps->p == '.') {
            ps->p++;
            while (ps->p < ps->end && *ps->p >= '0' && *ps->p <= '9') {
                digits = true;
                ps->p++;
            }
            type = N_FLOAT;
        }
        if (!digits || !at_delim(ps)) {
            fail(ps, "a number that is not one");
            return false;
        }
        ps->nodes[idx].type = type;
        ps->nodes[idx].neg = neg;
        ps->nodes[idx].overflow = overflow;
        ps->nodes[idx].ival = v;
        return true;
    }

    fail(ps, "a value LVM does not write");
    return false;
}

/* ---- lookups over a parsed section ---- */

static bool key_is(const cnode *n, const char *key)
{
    size_t len = strlen(key);
    return n->key && n->key_len == len && memcmp(n->key, key, len) == 0;
}

static int32_t find(const parser *ps, int32_t first, const char *key)
{
    for (int32_t i = first; i >= 0; i = ps->nodes[i].next)
        if (key_is(&ps->nodes[i], key))
            return i;
    return -1;
}

static bool get_u64(const parser *ps, int32_t first, const char *key, uint64_t *out)
{
    int32_t i = find(ps, first, key);
    if (i < 0)
        return false;
    const cnode *n = &ps->nodes[i];
    if (n->type != N_INT || n->neg || n->overflow)
        return false;
    *out = n->ival;
    return true;
}

/* A string's value, unescaped, into dst. False if it is not a string or does
 * not fit: a value that would be cut short is not the value. */
static bool node_str(const cnode *n, char *dst, size_t dstlen)
{
    if (n->type != N_STRING || dstlen == 0)
        return false;
    size_t o = 0;
    for (uint32_t i = 0; i < n->str_len; i++) {
        char c = n->str[i];
        if (c == '\\' && i + 1 < n->str_len)
            c = n->str[++i];
        if (o + 1 >= dstlen)
            return false;
        dst[o++] = c;
    }
    dst[o] = '\0';
    return true;
}

static bool get_str(const parser *ps, int32_t first, const char *key, char *dst, size_t dstlen)
{
    int32_t i = find(ps, first, key);
    return i >= 0 && node_str(&ps->nodes[i], dst, dstlen);
}

static bool str_is(const cnode *n, const char *s)
{
    size_t len = strlen(s);
    return n->type == N_STRING && n->str_len == len && memcmp(n->str, s, len) == 0;
}

/* ============================================================ the model == */

typedef enum {
    K_LINEAR,
    K_STRIPED,
    K_RAID,
    K_MIRROR,
    K_THIN,
    K_THIN_POOL,
    K_CACHE,
    K_CACHE_POOL,
    K_SNAPSHOT,          /* the copy-on-write store a snapshot is read from */
    K_SNAPSHOT_ORIGIN,   /* a volume somebody took a snapshot of            */
    K_SNAPSHOT_META,     /* LVM's hidden "snapshotN" that ties the two      */
    K_OTHER,
    K_ELSEWHERE,         /* a segment on another PV, or on another LV       */
    K_PAST_PV,
    K_PAST_DEVICE,
    K_BAD_SEGMENTS,
} lv_kind;

typedef struct {
    uint64_t le, count, pe;
} lvm_seg;

typedef struct {
    char     name[LVM_NAME_MAX];
    bool     visible;
    lv_kind  kind;
    char     word[40];
    char     refusal[LVM_REASON_MAX];
    uint64_t extents;
    uint32_t stripes;
    uint32_t nseg;
    lvm_seg *segs;
    char     origin[LVM_NAME_MAX];
    char     cow[LVM_NAME_MAX];
} lvm_lv;

struct lvm_vg {
    char     name[LVM_NAME_MAX];
    uint64_t extent_sectors;
    uint64_t extent_bytes;
    uint64_t data_offset;
    uint64_t pe_count;
    uint32_t pv_count;
    char     refusal[LVM_REASON_MAX];
    uint32_t lv_count;
    lvm_lv  *lvs;
};

void lvm_vg_free(lvm_vg *vg)
{
    if (!vg)
        return;
    for (uint32_t i = 0; i < vg->lv_count; i++)
        free(vg->lvs[i].segs);
    free(vg->lvs);
    free(vg);
}

static int seg_cmp(const void *a, const void *b)
{
    const lvm_seg *x = a, *y = b;
    return x->le < y->le ? -1 : x->le > y->le;
}

/* Copy a node's key into a fixed buffer. Keys are bounded by the parser. */
static void key_copy(const cnode *n, char *dst)
{
    memcpy(dst, n->key, n->key_len);
    dst[n->key_len] = '\0';
}

/* A type name, made safe to print: it is somebody else's string. */
static void word_copy(char *dst, size_t len, const cnode *n)
{
    char tmp[32];
    if (!node_str(n, tmp, sizeof tmp))
        snprintf(tmp, sizeof tmp, "unknown");
    for (char *c = tmp; *c; c++)
        if ((unsigned char)*c < 0x20 || (unsigned char)*c > 0x7e)
            *c = '?';
    snprintf(dst, len, "%s", tmp);
}

/* A volume whose segments do not add up keeps none of them: lvm.h promises
 * segments only for a volume that is linear throughout, and a refusal found
 * halfway down the list would otherwise leave the ones read before it,
 * unsorted and unchecked, for anything that lists them. */
static void bad_segments(lvm_lv *lv)
{
    lv->kind = K_BAD_SEGMENTS;
    free(lv->segs);
    lv->segs = NULL;
    lv->nseg = 0;
}

/* One logical volume: its segments, and what kind of thing it is. */
static void read_lv(const parser *ps, int32_t lvn, lvm_vg *vg, const char *pv_key,
                    uint64_t device_bytes, lvm_lv *lv)
{
    key_copy(&ps->nodes[lvn], lv->name);
    int32_t body = ps->nodes[lvn].child;

    int32_t st = find(ps, body, "status");
    if (st >= 0 && ps->nodes[st].type == N_LIST)
        for (int32_t e = ps->nodes[st].child; e >= 0; e = ps->nodes[e].next)
            if (str_is(&ps->nodes[e], "VISIBLE"))
                lv->visible = true;

    uint32_t nsec = 0;
    for (int32_t s = body; s >= 0; s = ps->nodes[s].next)
        if (ps->nodes[s].type == N_SECTION)
            nsec++;
    uint64_t declared = 0;
    if (nsec == 0 || !get_u64(ps, body, "segment_count", &declared) || declared != nsec) {
        lv->kind = K_BAD_SEGMENTS;
        return;
    }

    lv->segs = calloc(nsec, sizeof *lv->segs);
    if (!lv->segs) {
        lv->kind = K_BAD_SEGMENTS;
        return;
    }

    bool linear = true;
    uint64_t total = 0;
    lv->kind = K_LINEAR;
    for (int32_t s = body; s >= 0; s = ps->nodes[s].next) {
        if (ps->nodes[s].type != N_SECTION)
            continue;
        int32_t seg = ps->nodes[s].child;
        uint64_t start, count;
        int32_t type = find(ps, seg, "type");
        if (!get_u64(ps, seg, "start_extent", &start) ||
            !get_u64(ps, seg, "extent_count", &count) ||
            type < 0 || ps->nodes[type].type != N_STRING) {
            bad_segments(lv);
            return;
        }
        total = (UINT64_MAX - total < count) ? UINT64_MAX : total + count;

        const cnode *t = &ps->nodes[type];
        lv_kind k = K_LINEAR;
        if (str_is(t, "striped")) {
            uint64_t stripes;
            if (!get_u64(ps, seg, "stripe_count", &stripes) || stripes == 0) {
                bad_segments(lv);
                return;
            }
            if (stripes > 1) {
                k = K_STRIPED;
                lv->stripes = stripes > UINT32_MAX ? UINT32_MAX : (uint32_t)stripes;
            } else {
                /* Linear: exactly ["<pv>", <first extent>]. */
                int32_t list = find(ps, seg, "stripes");
                int32_t a = list >= 0 && ps->nodes[list].type == N_LIST ? ps->nodes[list].child : -1;
                int32_t b = a >= 0 ? ps->nodes[a].next : -1;
                if (a < 0 || b < 0 || ps->nodes[b].next >= 0 ||
                    ps->nodes[a].type != N_STRING || ps->nodes[b].type != N_INT ||
                    ps->nodes[b].neg || ps->nodes[b].overflow) {
                    bad_segments(lv);
                    return;
                }
                if (!pv_key || !str_is(&ps->nodes[a], pv_key)) {
                    k = K_ELSEWHERE;
                } else {
                    lv->segs[lv->nseg].le = start;
                    lv->segs[lv->nseg].count = count;
                    lv->segs[lv->nseg].pe = ps->nodes[b].ival;
                    lv->nseg++;
                }
            }
        } else if (str_is(t, "mirror")) {
            k = K_MIRROR;
        } else if (t->str_len >= 4 && memcmp(t->str, "raid", 4) == 0) {
            k = K_RAID;
            word_copy(lv->word, sizeof lv->word, t);
        } else if (str_is(t, "thin")) {
            k = K_THIN;
        } else if (str_is(t, "thin-pool")) {
            k = K_THIN_POOL;
        } else if (str_is(t, "cache") || str_is(t, "writecache")) {
            k = K_CACHE;
        } else if (str_is(t, "cache-pool")) {
            k = K_CACHE_POOL;
        } else if (str_is(t, "snapshot")) {
            k = K_SNAPSHOT_META;
            if (!get_str(ps, seg, "origin", lv->origin, sizeof lv->origin))
                lv->origin[0] = '\0';
            if (!get_str(ps, seg, "cow_store", lv->cow, sizeof lv->cow))
                lv->cow[0] = '\0';
        } else {
            k = K_OTHER;
            word_copy(lv->word, sizeof lv->word, t);
        }

        /* The first segment that is not linear decides what the volume is. */
        if (k != K_LINEAR && linear) {
            linear = false;
            lv->kind = k;
        }
    }
    lv->extents = total;
    if (!linear) {
        free(lv->segs);
        lv->segs = NULL;
        lv->nseg = 0;
        return;
    }

    /* Linear all the way: the segments must tile the volume from extent 0
     * with no gap and no overlap, in whatever order the text listed them,
     * and every one must land inside this PV's extents and this device. */
    qsort(lv->segs, lv->nseg, sizeof *lv->segs, seg_cmp);
    uint64_t expect = 0;
    for (uint32_t i = 0; i < lv->nseg; i++) {
        const lvm_seg *s = &lv->segs[i];
        if (s->le != expect || s->count == 0 || s->count > UINT64_MAX - expect) {
            lv->kind = K_BAD_SEGMENTS;
            break;
        }
        expect += s->count;
        if (s->pe > vg->pe_count || s->count > vg->pe_count - s->pe) {
            lv->kind = K_PAST_PV;
            break;
        }
        /* pe + count <= pe_count, and pe_count * extent_bytes was checked
         * not to overflow, so this cannot. */
        uint64_t end = vg->data_offset + (s->pe + s->count) * vg->extent_bytes;
        if (device_bytes && end > device_bytes) {
            lv->kind = K_PAST_DEVICE;
            break;
        }
    }
    lv->extents = expect;
    if (lv->kind != K_LINEAR) {
        free(lv->segs);
        lv->segs = NULL;
        lv->nseg = 0;
    }
}

/* Words for a list, and a sentence for a refusal. Ext4Events.advice keys on
 * "LVM" in these; keep the word in every one. */
static void describe_lv(lvm_lv *lv)
{
    const char *n = lv->name;
    char *r = lv->refusal;
    size_t rl = sizeof lv->refusal;
    switch (lv->kind) {
    case K_LINEAR:
        snprintf(lv->word, sizeof lv->word, "linear");
        r[0] = '\0';
        break;
    case K_STRIPED:
        snprintf(lv->word, sizeof lv->word, "striped");
        snprintf(r, rl, "the LVM logical volume %s is striped (%u stripes), " LINEAR_ONLY,
                 n, lv->stripes);
        break;
    case K_RAID:
        snprintf(r, rl, "the LVM logical volume %s is RAID (%s), " LINEAR_ONLY, n, lv->word);
        break;
    case K_MIRROR:
        snprintf(lv->word, sizeof lv->word, "mirrored");
        snprintf(r, rl, "the LVM logical volume %s is mirrored, " LINEAR_ONLY, n);
        break;
    case K_THIN:
        snprintf(lv->word, sizeof lv->word, "thin-provisioned");
        snprintf(r, rl, "the LVM logical volume %s is thin-provisioned, " LINEAR_ONLY, n);
        break;
    case K_THIN_POOL:
        snprintf(lv->word, sizeof lv->word, "thin pool");
        snprintf(r, rl, "the LVM logical volume %s is a thin pool, " LINEAR_ONLY, n);
        break;
    case K_CACHE:
        snprintf(lv->word, sizeof lv->word, "cached");
        snprintf(r, rl, "the LVM logical volume %s is cached, " LINEAR_ONLY, n);
        break;
    case K_CACHE_POOL:
        snprintf(lv->word, sizeof lv->word, "cache pool");
        snprintf(r, rl, "the LVM logical volume %s is a cache pool, " LINEAR_ONLY, n);
        break;
    case K_SNAPSHOT:
        snprintf(lv->word, sizeof lv->word, "snapshot");
        snprintf(r, rl, "the LVM logical volume %s is a snapshot, and Ext4Mac does not "
                        "read snapshots", n);
        break;
    case K_SNAPSHOT_ORIGIN:
        snprintf(lv->word, sizeof lv->word, "has a snapshot");
        snprintf(r, rl, "the LVM logical volume %s has a snapshot, and Ext4Mac does not "
                        "read logical volumes that have snapshots", n);
        break;
    case K_SNAPSHOT_META:
        snprintf(lv->word, sizeof lv->word, "snapshot");
        snprintf(r, rl, "the LVM logical volume %s is a snapshot, and Ext4Mac does not "
                        "read snapshots", n);
        break;
    case K_OTHER:
        snprintf(r, rl, "the LVM logical volume %s uses the %s segment type, " LINEAR_ONLY,
                 n, lv->word);
        break;
    case K_ELSEWHERE:
        snprintf(lv->word, sizeof lv->word, "elsewhere");
        snprintf(r, rl, "the LVM logical volume %s is not on this physical volume", n);
        break;
    case K_PAST_PV:
        snprintf(lv->word, sizeof lv->word, "unreadable");
        snprintf(r, rl, "the LVM logical volume %s maps past the end of its physical volume", n);
        break;
    case K_PAST_DEVICE:
        snprintf(lv->word, sizeof lv->word, "unreadable");
        snprintf(r, rl, "the LVM logical volume %s extends past the end of the device", n);
        break;
    case K_BAD_SEGMENTS:
        snprintf(lv->word, sizeof lv->word, "unreadable");
        snprintf(r, rl, "the LVM logical volume %s has segments that do not add up", n);
        break;
    }
}

/* The 32 characters of an LVM UUID, without the dashes the text puts in. */
static bool uuid_matches(const char *text_id, const char *raw)
{
    size_t j = 0;
    for (const char *c = text_id; *c; c++) {
        if (*c == '-')
            continue;
        if (j >= ID_LEN || *c != raw[j])
            return false;
        j++;
    }
    return j == ID_LEN;
}

static lvm_status build_vg(const parser *ps, int32_t top, const char *pv_uuid,
                           uint64_t device_bytes, lvm_vg *vg, char *why, size_t why_len)
{
    /* Exactly one section at the top: the volume group. The rest are the
     * scalars LVM appends ("contents", "version", "creation_time"...). */
    int32_t vgn = -1;
    for (int32_t i = top; i >= 0; i = ps->nodes[i].next) {
        if (ps->nodes[i].type != N_SECTION)
            continue;
        if (vgn >= 0) {
            say(why, why_len, DAMAGED "it describes more than one volume group");
            return LVM_CORRUPT;
        }
        vgn = i;
    }
    if (vgn < 0) {
        say(why, why_len, DAMAGED "it describes no volume group");
        return LVM_CORRUPT;
    }
    key_copy(&ps->nodes[vgn], vg->name);
    int32_t body = ps->nodes[vgn].child;

    uint64_t es;
    if (!get_u64(ps, body, "extent_size", &es) || es == 0 || es > (1ull << 32)) {
        say(why, why_len, DAMAGED "the extent size of %s is not a usable number", vg->name);
        return LVM_CORRUPT;
    }
    vg->extent_sectors = es;
    vg->extent_bytes = es * SECTOR;

    int32_t pvs = find(ps, body, "physical_volumes");
    if (pvs < 0 || ps->nodes[pvs].type != N_SECTION) {
        say(why, why_len, DAMAGED "%s lists no physical volumes", vg->name);
        return LVM_CORRUPT;
    }
    int32_t mine = -1;
    for (int32_t p = ps->nodes[pvs].child; p >= 0; p = ps->nodes[p].next) {
        if (ps->nodes[p].type != N_SECTION)
            continue;
        if (vg->pv_count < UINT32_MAX)
            vg->pv_count++;
        char id[64];
        if (!get_str(ps, ps->nodes[p].child, "id", id, sizeof id)) {
            say(why, why_len, DAMAGED "a physical volume of %s has no usable id", vg->name);
            return LVM_CORRUPT;
        }
        if (mine < 0 && (pv_uuid ? uuid_matches(id, pv_uuid) : true))
            mine = p;
    }
    if (mine < 0) {
        say(why, why_len, DAMAGED "it does not list this physical volume");
        return LVM_CORRUPT;
    }

    uint64_t pe_start, pe_count;
    int32_t pb = ps->nodes[mine].child;
    if (!get_u64(ps, pb, "pe_start", &pe_start) || !get_u64(ps, pb, "pe_count", &pe_count)) {
        say(why, why_len, DAMAGED "this physical volume has no extent layout");
        return LVM_CORRUPT;
    }
    if (pe_start > UINT64_MAX / SECTOR ||
        (device_bytes && pe_start * SECTOR > device_bytes)) {
        say(why, why_len, DAMAGED "its data area starts past the end of the device");
        return LVM_CORRUPT;
    }
    vg->data_offset = pe_start * SECTOR;
    if (pe_count && (vg->extent_bytes > (UINT64_MAX - vg->data_offset) / pe_count)) {
        say(why, why_len, DAMAGED "its extents add up to more than any device holds");
        return LVM_CORRUPT;
    }
    vg->pe_count = pe_count;
    char pv_key[LVM_NAME_MAX];
    key_copy(&ps->nodes[mine], pv_key);

    if (vg->pv_count > 1)
        snprintf(vg->refusal, sizeof vg->refusal,
                 "the LVM volume group %s spans %u physical volumes, and Ext4Mac reads "
                 "a volume group only when it lies on one", vg->name, vg->pv_count);

    int32_t lvs = find(ps, body, "logical_volumes");
    if (lvs >= 0 && ps->nodes[lvs].type == N_SECTION) {
        uint32_t n = 0;
        for (int32_t l = ps->nodes[lvs].child; l >= 0; l = ps->nodes[l].next)
            if (ps->nodes[l].type == N_SECTION)
                n++;
        if (n) {
            vg->lvs = calloc(n, sizeof *vg->lvs);
            if (!vg->lvs) {
                say(why, why_len, "out of memory reading the LVM metadata");
                return LVM_IO;
            }
        }
        for (int32_t l = ps->nodes[lvs].child; l >= 0; l = ps->nodes[l].next) {
            if (ps->nodes[l].type != N_SECTION)
                continue;
            read_lv(ps, l, vg, pv_key, device_bytes, &vg->lvs[vg->lv_count++]);
        }
    } else if (lvs >= 0) {
        say(why, why_len, DAMAGED "its logical volumes are not a section");
        return LVM_CORRUPT;
    }

    /* A snapshot ties two otherwise linear volumes together: the origin and
     * the store its old chunks are copied to. Both are refused.
     *
     * Which of the three a person sees is LVM's lv_is_visible(), not the
     * VISIBLE flags as written: the "snapshotN" volume that carries the
     * snapshot segment is never shown, and the store is shown -- under its
     * own name, the one given to lvcreate -s -- whenever its origin is. */
    for (uint32_t i = 0; i < vg->lv_count; i++) {
        lvm_lv *m = &vg->lvs[i];
        if (m->kind != K_SNAPSHOT_META)
            continue;
        m->visible = false;
        lvm_lv *origin = NULL, *cow = NULL;
        for (uint32_t j = 0; j < vg->lv_count; j++) {
            lvm_lv *x = &vg->lvs[j];
            if (x->kind != K_LINEAR && x->kind != K_SNAPSHOT_ORIGIN)
                continue;
            if (m->origin[0] && strcmp(x->name, m->origin) == 0)
                origin = x;
            else if (x->kind == K_LINEAR && m->cow[0] && strcmp(x->name, m->cow) == 0)
                cow = x;
        }
        if (origin)
            origin->kind = K_SNAPSHOT_ORIGIN;
        if (cow) {
            cow->kind = K_SNAPSHOT;
            if (origin)
                cow->visible = origin->visible;
        }
    }
    for (uint32_t i = 0; i < vg->lv_count; i++)
        describe_lv(&vg->lvs[i]);

    return vg->refusal[0] ? LVM_UNSUPPORTED : LVM_OK;
}

lvm_status lvm_parse_text(const char *text, size_t len, const char *pv_uuid,
                          uint64_t device_bytes, lvm_vg **out, char *why, size_t why_len)
{
    if (!out)
        return LVM_IO;
    *out = NULL;
    if (why && why_len)
        why[0] = '\0';
    if (!text) {
        say(why, why_len, DAMAGED "there is no metadata text");
        return LVM_CORRUPT;
    }
    const char *nul = memchr(text, '\0', len);
    if (nul)
        len = (size_t)(nul - text);
    if (len > LVM_MAX_TEXT) {
        say(why, why_len, DAMAGED "its text is larger than any metadata area");
        return LVM_CORRUPT;
    }

    parser ps = { .p = text, .end = text + len };
    int32_t top = parse_items(&ps, 0, false);
    if (ps.failed) {
        say(why, why_len, DAMAGED "its text does not parse (%s)", ps.err);
        free(ps.nodes);
        return LVM_CORRUPT;
    }

    lvm_vg *vg = calloc(1, sizeof *vg);
    if (!vg) {
        free(ps.nodes);
        say(why, why_len, "out of memory reading the LVM metadata");
        return LVM_IO;
    }
    lvm_status st = build_vg(&ps, top, pv_uuid, device_bytes, vg, why, why_len);
    free(ps.nodes);
    if (st != LVM_OK && st != LVM_UNSUPPORTED) {
        lvm_vg_free(vg);
        return st;
    }
    if (st == LVM_UNSUPPORTED)
        say(why, why_len, "%s", vg->refusal);
    *out = vg;
    return st;
}

/* ============================================================ on disk == */

bool lvm_has_label(void *ctx, ext4b_read_fn read_fn)
{
    uint8_t head[LABEL_SECTORS * SECTOR];
    if (!read_fn || read_fn(ctx, head, 0, sizeof head) != 0)
        return false;
    for (unsigned s = 0; s < LABEL_SECTORS; s++)
        if (memcmp(head + s * SECTOR, "LABELONE", 8) == 0 &&
            memcmp(head + s * SECTOR + 24, "LVM2 001", 8) == 0)
            return true;
    return false;
}

/* One metadata area: its header, then the current text out of its ring.
 * LVM_NOT_LVM here means "no metadata in this area" -- ignored, or never
 * written -- so the caller tries the next. */
static lvm_status read_area(void *ctx, ext4b_read_fn read_fn, uint64_t device_bytes,
                            uint64_t at, uint64_t size,
                            char **text, size_t *len, char *why, size_t why_len)
{
    if (size < 2 * MDA_HEADER_SIZE || at > device_bytes || size > device_bytes - at) {
        say(why, why_len, DAMAGED "its metadata area lies outside the device");
        return LVM_CORRUPT;
    }

    uint8_t h[MDA_HEADER_SIZE];
    if (read_fn(ctx, h, at, sizeof h) != 0) {
        say(why, why_len, "the LVM metadata area could not be read");
        return LVM_IO;
    }
    if (le32(h) != lvm_crc(INITIAL_CRC, h + 4, MDA_HEADER_SIZE - 4)) {
        say(why, why_len, DAMAGED "the LVM metadata area header's checksum does not match");
        return LVM_CORRUPT;
    }
    if (memcmp(h + 4, FMTT_MAGIC, sizeof FMTT_MAGIC) != 0) {
        say(why, why_len, DAMAGED "the metadata area header has the wrong magic");
        return LVM_CORRUPT;
    }
    if (le32(h + 20) != 1) {
        say(why, why_len, DAMAGED "the metadata area header is of version %u, not 1",
            le32(h + 20));
        return LVM_CORRUPT;
    }
    uint64_t start = le64(h + 24), ring = le64(h + 32);
    if (start != at) {
        say(why, why_len, DAMAGED "the metadata area header is not where the label says");
        return LVM_CORRUPT;
    }
    if (ring < 2 * MDA_HEADER_SIZE || ring > size) {
        say(why, why_len, DAMAGED "the metadata area header claims a size its area does not have");
        return LVM_CORRUPT;
    }

    uint64_t off = le64(h + 40), tlen = le64(h + 48);
    uint32_t csum = le32(h + 56), flags = le32(h + 60);
    if (flags & RAW_LOCN_IGNORED)
        return LVM_NOT_LVM;
    if (off == 0 && tlen == 0)
        return LVM_NOT_LVM;

    /* The text lives in [header end, ring end) and may run off the end and
     * continue just after the header -- but never so far that it meets its
     * own beginning. */
    uint64_t wrap = 0;
    if (off < MDA_HEADER_SIZE || off >= ring || tlen == 0 ||
        tlen > ring - MDA_HEADER_SIZE || tlen > LVM_MAX_TEXT) {
        say(why, why_len, DAMAGED "the metadata text does not fit in its area");
        return LVM_CORRUPT;
    }
    if (tlen > ring - off) {
        wrap = tlen - (ring - off);
        if (wrap > off - MDA_HEADER_SIZE) {
            say(why, why_len, DAMAGED "the metadata text wraps over its own beginning");
            return LVM_CORRUPT;
        }
    }

    char *t = malloc((size_t)tlen + 1);
    if (!t) {
        say(why, why_len, "out of memory reading the LVM metadata");
        return LVM_IO;
    }
    if (read_fn(ctx, t, at + off, (size_t)(tlen - wrap)) != 0 ||
        (wrap && read_fn(ctx, t + (tlen - wrap), at + MDA_HEADER_SIZE, (size_t)wrap) != 0)) {
        free(t);
        say(why, why_len, "the LVM metadata text could not be read");
        return LVM_IO;
    }
    if (lvm_crc(INITIAL_CRC, (const uint8_t *)t, (size_t)tlen) != csum) {
        free(t);
        say(why, why_len, DAMAGED "the LVM metadata text's checksum does not match");
        return LVM_CORRUPT;
    }
    t[tlen] = '\0';
    *text = t;
    *len = (size_t)tlen;
    return LVM_OK;
}

lvm_status lvm_read(void *ctx, ext4b_read_fn read_fn, uint64_t device_bytes,
                    lvm_vg **out, char *why, size_t why_len)
{
    if (!out)
        return LVM_IO;
    *out = NULL;
    if (why && why_len)
        why[0] = '\0';
    if (!read_fn || device_bytes < SECTOR) {
        say(why, why_len, "this is not an LVM physical volume");
        return LVM_NOT_LVM;
    }

    uint8_t head[LABEL_SECTORS * SECTOR];
    size_t headlen = device_bytes >= sizeof head ? sizeof head
                                                 : (size_t)(device_bytes / SECTOR) * SECTOR;
    if (read_fn(ctx, head, 0, headlen) != 0) {
        say(why, why_len, "the device could not be read while looking for an LVM label");
        return LVM_IO;
    }

    const uint8_t *lab = NULL;
    unsigned sector = 0;
    for (unsigned s = 0; s * SECTOR < headlen; s++) {
        if (memcmp(head + s * SECTOR, "LABELONE", 8) == 0 &&
            memcmp(head + s * SECTOR + 24, "LVM2 001", 8) == 0) {
            lab = head + s * SECTOR;
            sector = s;
            break;
        }
    }
    if (!lab) {
        say(why, why_len, "this is not an LVM physical volume");
        return LVM_NOT_LVM;
    }

    if (le32(lab + 16) != lvm_crc(INITIAL_CRC, lab + 20, SECTOR - 20)) {
        say(why, why_len, DAMAGED "the LVM label's checksum does not match");
        return LVM_CORRUPT;
    }
    if (le64(lab + 8) != sector) {
        say(why, why_len, DAMAGED "the LVM label says it is somewhere it is not");
        return LVM_CORRUPT;
    }
    uint32_t hoff = le32(lab + 20);
    if (hoff < 32 || hoff > SECTOR - (ID_LEN + 8 + 16 + 16)) {
        say(why, why_len, DAMAGED "the LVM label points outside itself");
        return LVM_CORRUPT;
    }

    /* The PV header: UUID, size, then two lists of (offset, size) pairs, each
     * ended by a pair of zeroes -- data areas, then metadata areas -- all of
     * it inside the label's own sector. */
    const uint8_t *ph = lab + hoff;
    size_t room = SECTOR - hoff;
    char pv_uuid[ID_LEN + 1];
    memcpy(pv_uuid, ph, ID_LEN);
    pv_uuid[ID_LEN] = '\0';
    for (unsigned i = 0; i < ID_LEN; i++) {
        unsigned char c = (unsigned char)pv_uuid[i];
        if (c < 0x21 || c > 0x7e) {
            say(why, why_len, DAMAGED "the physical volume's UUID is not printable");
            return LVM_CORRUPT;
        }
    }

    size_t i = ID_LEN + 8;
    bool ended = false;
    while (i + 16 <= room) {
        uint64_t o = le64(ph + i), s = le64(ph + i + 8);
        i += 16;
        if (o == 0 && s == 0) { ended = true; break; }
    }
    uint64_t mda_at[LVM_MAX_MDAS], mda_size[LVM_MAX_MDAS];
    unsigned nmda = 0;
    bool mended = false;
    while (ended && i + 16 <= room) {
        uint64_t o = le64(ph + i), s = le64(ph + i + 8);
        i += 16;
        if (o == 0 && s == 0) { mended = true; break; }
        if (nmda < LVM_MAX_MDAS) {
            mda_at[nmda] = o;
            mda_size[nmda] = s;
            nmda++;
        }
    }
    if (!ended || !mended) {
        say(why, why_len, DAMAGED "the physical volume header's area lists never end");
        return LVM_CORRUPT;
    }
    if (nmda == 0) {
        say(why, why_len, "this LVM physical volume keeps no copy of its volume group's "
                          "metadata, so the group can only be read from another of its "
                          "physical volumes, and Ext4Mac reads a volume group only when "
                          "it lies on one");
        return LVM_UNSUPPORTED;
    }

    /* The first area that yields a text wins. When none does, the first
     * area's reason is the one reported: it is the one LVM reads first too. */
    char first_why[LVM_REASON_MAX] = "";
    lvm_status first_st = LVM_NOT_LVM;
    for (unsigned a = 0; a < nmda; a++) {
        char *text = NULL;
        size_t tlen = 0;
        char w[LVM_REASON_MAX] = "";
        lvm_status st = read_area(ctx, read_fn, device_bytes, mda_at[a], mda_size[a],
                                  &text, &tlen, w, sizeof w);
        if (st == LVM_OK) {
            st = lvm_parse_text(text, tlen, pv_uuid, device_bytes, out, why, why_len);
            free(text);
            return st;
        }
        if (first_st == LVM_NOT_LVM && st != LVM_NOT_LVM) {
            first_st = st;
            snprintf(first_why, sizeof first_why, "%s", w);
        }
    }
    if (first_st == LVM_NOT_LVM) {
        say(why, why_len, "this LVM physical volume's metadata areas are empty, so its "
                          "volume group can only be read from another physical volume, "
                          "and Ext4Mac reads a volume group only when it lies on one");
        return LVM_UNSUPPORTED;
    }
    say(why, why_len, "%s", first_why);
    return first_st;
}

/* ============================================================ accessors == */

const char *lvm_vg_name(const lvm_vg *vg)            { return vg ? vg->name : ""; }
uint64_t    lvm_vg_extent_sectors(const lvm_vg *vg)  { return vg ? vg->extent_sectors : 0; }
uint64_t    lvm_vg_data_offset(const lvm_vg *vg)     { return vg ? vg->data_offset : 0; }
uint64_t    lvm_vg_pe_count(const lvm_vg *vg)        { return vg ? vg->pe_count : 0; }
uint32_t    lvm_vg_pv_count(const lvm_vg *vg)        { return vg ? vg->pv_count : 0; }
uint32_t    lvm_vg_lv_count(const lvm_vg *vg)        { return vg ? vg->lv_count : 0; }

const char *lvm_vg_refusal(const lvm_vg *vg)
{
    return vg && vg->refusal[0] ? vg->refusal : NULL;
}

int32_t lvm_vg_find_lv(const lvm_vg *vg, const char *name)
{
    if (!vg || !name)
        return -1;
    for (uint32_t i = 0; i < vg->lv_count && i <= INT32_MAX; i++)
        if (strcmp(vg->lvs[i].name, name) == 0)
            return (int32_t)i;
    return -1;
}

static const lvm_lv *lv_at(const lvm_vg *vg, uint32_t lv)
{
    return vg && lv < vg->lv_count ? &vg->lvs[lv] : NULL;
}

const char *lvm_lv_name(const lvm_vg *vg, uint32_t lv)
{
    const lvm_lv *x = lv_at(vg, lv);
    return x ? x->name : "";
}

bool lvm_lv_visible(const lvm_vg *vg, uint32_t lv)
{
    const lvm_lv *x = lv_at(vg, lv);
    return x && x->visible;
}

uint64_t lvm_lv_extents(const lvm_vg *vg, uint32_t lv)
{
    const lvm_lv *x = lv_at(vg, lv);
    return x ? x->extents : 0;
}

const char *lvm_lv_kind(const lvm_vg *vg, uint32_t lv)
{
    const lvm_lv *x = lv_at(vg, lv);
    return x ? x->word : "";
}

const char *lvm_lv_refusal(const lvm_vg *vg, uint32_t lv)
{
    const lvm_lv *x = lv_at(vg, lv);
    return x && x->refusal[0] ? x->refusal : NULL;
}

uint32_t lvm_lv_segment_count(const lvm_vg *vg, uint32_t lv)
{
    const lvm_lv *x = lv_at(vg, lv);
    return x ? x->nseg : 0;
}

bool lvm_lv_segment(const lvm_vg *vg, uint32_t lv, uint32_t seg,
                    uint64_t *le, uint64_t *count, uint64_t *pe)
{
    const lvm_lv *x = lv_at(vg, lv);
    if (!x || seg >= x->nseg)
        return false;
    if (le)    *le = x->segs[seg].le;
    if (count) *count = x->segs[seg].count;
    if (pe)    *pe = x->segs[seg].pe;
    return true;
}

/* ============================================================== device == */

typedef struct {
    uint64_t start;     /* byte offset in the logical volume   */
    uint64_t len;       /* bytes                               */
    uint64_t at;        /* byte offset on the physical volume  */
} lvm_run;

struct lvm_device {
    void          *ctx;
    ext4b_read_fn  read_fn;
    uint32_t       nrun;
    lvm_run       *run;
    uint64_t       size;
};

/* The mapping proper, with no opinion about whether the volume should be
 * read: lvm_device_open is where that is decided. The snapshot-tied kinds
 * keep their segments for listing; they never reach here from outside. */
static lvm_device *open_mapping(void *ctx, ext4b_read_fn read_fn,
                                const lvm_vg *vg, const lvm_lv *lv)
{
    if (!lv->nseg)
        return NULL;
    lvm_device *d = calloc(1, sizeof *d);
    if (!d)
        return NULL;
    d->run = calloc(lv->nseg, sizeof *d->run);
    if (!d->run) {
        free(d);
        return NULL;
    }
    d->ctx = ctx;
    d->read_fn = read_fn;
    d->nrun = lv->nseg;
    /* Every product below was bounded when the segment was accepted: pe +
     * count <= pe_count, and pe_count * extent_bytes + data_offset fits. */
    for (uint32_t i = 0; i < lv->nseg; i++) {
        d->run[i].start = lv->segs[i].le * vg->extent_bytes;
        d->run[i].len   = lv->segs[i].count * vg->extent_bytes;
        d->run[i].at    = vg->data_offset + lv->segs[i].pe * vg->extent_bytes;
    }
    d->size = lv->extents * vg->extent_bytes;
    return d;
}

lvm_device *lvm_device_open(void *ctx, ext4b_read_fn read_fn,
                            const lvm_vg *vg, uint32_t lv,
                            char *why, size_t why_len)
{
    if (why && why_len)
        why[0] = '\0';
    const lvm_lv *x = lv_at(vg, lv);
    if (!x || !read_fn) {
        say(why, why_len, "no such LVM logical volume");
        return NULL;
    }
    if (vg->refusal[0]) {
        say(why, why_len, "%s", vg->refusal);
        return NULL;
    }
    if (x->kind != K_LINEAR) {
        say(why, why_len, "%s", x->refusal);
        return NULL;
    }
    lvm_device *d = open_mapping(ctx, read_fn, vg, x);
    if (!d)
        say(why, why_len, "out of memory opening the LVM logical volume %s", x->name);
    return d;
}

void lvm_device_close(lvm_device *d)
{
    if (!d)
        return;
    free(d->run);
    free(d);
}

uint64_t lvm_device_size(const lvm_device *d)
{
    return d ? d->size : 0;
}

int lvm_device_read(void *ctx, void *buf, uint64_t offset, size_t count)
{
    lvm_device *d = ctx;
    if (!d || !buf)
        return EINVAL;
    if (count == 0)
        return 0;
    if (offset > d->size || count > d->size - offset)
        return EIO;

    /* The run holding the first byte; runs are sorted and tile the volume. */
    uint32_t lo = 0, hi = d->nrun;
    while (hi - lo > 1) {
        uint32_t mid = lo + (hi - lo) / 2;
        if (d->run[mid].start <= offset)
            lo = mid;
        else
            hi = mid;
    }

    uint8_t *out = buf;
    for (uint32_t i = lo; count > 0; i++) {
        if (i >= d->nrun)
            return EIO;
        uint64_t within = offset - d->run[i].start;
        uint64_t avail = d->run[i].len - within;
        size_t n = count < avail ? count : (size_t)avail;
        int r = d->read_fn(d->ctx, out, d->run[i].at + within, n);
        if (r != 0)
            return r;
        out += n;
        offset += n;
        count -= n;
    }
    return 0;
}

int lvm_device_write(void *ctx, const void *buf, uint64_t offset, size_t count)
{
    (void)ctx; (void)buf; (void)offset; (void)count;
    return EROFS;
}

int lvm_device_flush(void *ctx)
{
    (void)ctx;
    return 0;
}

/* ============================================================== choice == */

typedef enum { C_NONE, C_EXT, C_EXT_UNSUPPORTED, C_SWAP, C_OTHER, C_UNREADABLE } lv_content;

/* What is on a linear volume: ext (and which, and whether the probe would
 * mount it), swap, or something else. */
static lv_content probe_content(void *ctx, ext4b_read_fn read_fn, const lvm_vg *vg,
                                const lvm_lv *lv, uint32_t block_size, int *generation)
{
    lvm_device *d = open_mapping(ctx, read_fn, vg, lv);
    if (!d)
        return C_UNREADABLE;

    lv_content c = C_OTHER;
    if (block_size >= SECTOR && d->size >= block_size) {
        ext4b_device *e = ext4b_device_create(d, block_size, d->size / block_size, true,
                                              lvm_device_read, lvm_device_write,
                                              lvm_device_flush);
        if (e) {
            ext4b_probe_info info;
            memset(&info, 0, sizeof info);
            int r = ext4b_probe(e, &info);
            if (r != 0) {
                c = C_UNREADABLE;
            } else if (info.verdict == EXT4B_PROBE_UNSUPPORTED) {
                c = C_EXT_UNSUPPORTED;
                *generation = info.generation;
            } else if (info.verdict != EXT4B_PROBE_NOT_EXT) {
                c = C_EXT;
                *generation = info.generation;
            }
            ext4b_device_destroy(e);
        }
    }

    /* Linux swap: "SWAPSPACE2" in the last ten bytes of the first page, and
     * the page may be 4, 16 or 64 KiB depending on who made it. */
    if (c == C_OTHER) {
        size_t want = d->size < 65536 ? (size_t)d->size : 65536;
        uint8_t *head = want ? malloc(want) : NULL;
        if (head && lvm_device_read(d, head, 0, want) == 0) {
            for (size_t page = 4096; page <= want; page *= 2)
                if (memcmp(head + page - 10, "SWAPSPACE2", 10) == 0 ||
                    memcmp(head + page - 10, "SWAP-SPACE", 10) == 0) {
                    c = C_SWAP;
                    break;
                }
        }
        free(head);
    }
    lvm_device_close(d);
    return c;
}

static void append(char *dst, size_t len, const char *piece)
{
    size_t used = strlen(dst);
    if (used + 1 >= len)
        return;
    int w = snprintf(dst + used, len - used, "%s%s", used ? ", " : "", piece);
    if (w < 0 || (size_t)w >= len - used) {
        /* Cut short: say so rather than end mid-name. */
        if (len >= 4)
            memcpy(dst + len - 4, "...", 4);
    }
}

/* The volumes holding ext of one sort -- readable, or not -- and the three
 * the rule could pick among them. */
typedef struct {
    uint32_t n;
    int32_t  only, root, largest;
} ext_pool;

static void consider(ext_pool *p, const lvm_vg *vg, uint32_t i)
{
    const lvm_lv *lv = &vg->lvs[i];
    p->n++;
    p->only = (int32_t)i;
    if (p->root < 0 && strcmp(lv->name, "root") == 0)
        p->root = (int32_t)i;
    if (p->largest < 0 || lv->extents > vg->lvs[p->largest].extents)
        p->largest = (int32_t)i;
}

lvm_status lvm_choose(const lvm_vg *vg, void *ctx, ext4b_read_fn read_fn,
                      uint32_t block_size, lvm_choice *out)
{
    if (!out)
        return LVM_IO;
    memset(out, 0, sizeof *out);
    out->index = -1;
    if (!vg || !read_fn) {
        snprintf(out->reason, sizeof out->reason, "no LVM volume group to choose from");
        return LVM_IO;
    }
    snprintf(out->vg_name, sizeof out->vg_name, "%s", vg->name);
    if (vg->refusal[0]) {
        snprintf(out->reason, sizeof out->reason, "%s", vg->refusal);
        return LVM_UNSUPPORTED;
    }

    char (*label)[40] = vg->lv_count ? calloc(vg->lv_count, sizeof *label) : NULL;
    if (vg->lv_count && !label) {
        snprintf(out->reason, sizeof out->reason, "out of memory choosing an LVM logical volume");
        return LVM_IO;
    }

    /* An ext filesystem the probe would refuse is a candidate only when no
     * readable one is there. Named root, it used to win by its name, and
     * the device was declined with home beside it ready to mount. Alone, it
     * is still chosen: the refusal that names its ext problem is the one
     * its owner should hear. */
    ext_pool ok = { 0, -1, -1, -1 }, unsupported = { 0, -1, -1, -1 };
    int32_t refused = -1;
    uint32_t visible = 0;
    for (uint32_t i = 0; i < vg->lv_count; i++) {
        const lvm_lv *lv = &vg->lvs[i];
        if (!lv->visible)
            continue;
        visible++;
        if (lv->kind != K_LINEAR) {
            snprintf(label[i], sizeof label[i], "%s", lv->word);
            if (refused < 0 || lv->extents > vg->lvs[refused].extents)
                refused = (int32_t)i;
            continue;
        }
        int gen = 0;
        switch (probe_content(ctx, read_fn, vg, lv, block_size, &gen)) {
        case C_EXT:
            snprintf(label[i], sizeof label[i], "ext%d", gen);
            consider(&ok, vg, i);
            break;
        case C_EXT_UNSUPPORTED:
            if (gen)
                snprintf(label[i], sizeof label[i], "ext%d, unsupported", gen);
            else
                snprintf(label[i], sizeof label[i], "ext, unsupported");
            consider(&unsupported, vg, i);
            break;
        case C_SWAP:       snprintf(label[i], sizeof label[i], "swap"); break;
        case C_UNREADABLE: snprintf(label[i], sizeof label[i], "unreadable"); break;
        default:           snprintf(label[i], sizeof label[i], "not ext"); break;
        }
    }

    const ext_pool *from = ok.n ? &ok : &unsupported;
    int32_t pick = -1;
    if (from->n == 1) {
        pick = from->only;
        snprintf(out->rule, sizeof out->rule, "%s",
                 from == &ok && unsupported.n
                     ? "the only logical volume holding an ext filesystem Ext4Mac can read"
                     : "the only logical volume holding an ext filesystem");
    } else if (from->n > 1 && from->root >= 0) {
        pick = from->root;
        snprintf(out->rule, sizeof out->rule, "named root");
    } else if (from->n > 1) {
        pick = from->largest;
        snprintf(out->rule, sizeof out->rule, "the largest logical volume holding an ext filesystem");
    }

    for (uint32_t i = 0; i < vg->lv_count; i++) {
        if (!vg->lvs[i].visible || (int32_t)i == pick)
            continue;
        char piece[LVM_NAME_MAX + 48];
        snprintf(piece, sizeof piece, "%s (%s)", vg->lvs[i].name, label[i]);
        append(out->passed_over, sizeof out->passed_over, piece);
    }
    free(label);

    if (pick >= 0) {
        out->index = pick;
        snprintf(out->name, sizeof out->name, "%s", vg->lvs[pick].name);
        out->bytes = vg->lvs[pick].extents * vg->extent_bytes;
        return LVM_OK;
    }
    if (refused >= 0)
        snprintf(out->reason, sizeof out->reason, "%s", vg->lvs[refused].refusal);
    else if (visible)
        snprintf(out->reason, sizeof out->reason,
                 "no logical volume in the LVM volume group %s holds an ext2, ext3 or "
                 "ext4 filesystem", vg->name);
    else
        snprintf(out->reason, sizeof out->reason,
                 "the LVM volume group %s has no logical volumes", vg->name);
    return LVM_UNSUPPORTED;
}
