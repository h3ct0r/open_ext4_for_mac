/*
 * libFuzzer target for the LVM2 metadata reader (Core/lvm).
 * SPDX-License-Identifier: GPL-3.0-or-later
 *
 *   make fuzz-lvm FUZZ_TIME=600       a campaign
 *   build/bin/lvm_replay FILE...      the same target without libFuzzer
 *
 * The reader's input is somebody's disk, so every input here goes three ways:
 *
 *   1. as a device image, through lvm_read -- the label, the PV header, the
 *      metadata area header and the ring, then the text;
 *   2. as metadata text alone, through lvm_parse_text, which is where most of
 *      the reader's code is;
 *   3. as a device this harness builds around the input: the first 16 bytes
 *      choose the geometry (which sector holds the label, where the area is
 *      and how big, where in its ring the text starts, how big the device
 *      is) and the rest is placed in the ring as the text, with every
 *      checksum right. A mutation of a raw image almost never survives three
 *      CRCs; this is how one reaches what lies behind them -- the ring's
 *      wrap, and text that names offsets near the end of a device of any
 *      size.
 *
 * Whenever a volume group comes back, everything it exposes is read: every
 * accessor, the choice (which probes each volume for ext through a mapper),
 * and a mapper over each volume, read at its start, across its middle and
 * up to its last byte. Three things are checked, not just survived: a
 * mapper is exactly as big as the volume's extents say, refuses a read past
 * its end, and refuses every write.
 *
 * The device a mapper reads from is virtual: bytes the input does not cover
 * read as a pattern, so a device can be terabytes without a byte allocated.
 */
#include "ext4_bridge.h"
#include "lvm.h"

#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int LLVMFuzzerInitialize(int *argc, char ***argv);
int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size);

typedef struct {
    const uint8_t *buf;     /* what the device holds from offset 0 */
    size_t         len;
    uint64_t       size;    /* how big it says it is               */
} vdev;

static int vdev_read(void *ctx, void *out, uint64_t off, size_t n)
{
    const vdev *d = ctx;
    if (off > d->size || n > d->size - off)
        return EIO;
    uint8_t *o = out;
    for (size_t i = 0; i < n; i++) {
        uint64_t at = off + i;
        o[i] = at < d->len ? d->buf[at] : (uint8_t)(at * 131u >> 9);
    }
    return 0;
}

static void quiet(void *ctx, int level, const char *msg)
{
    (void)ctx; (void)level; (void)msg;
}

/* LVM_FUZZ_VERBOSE=1: what each way in made of the input -- for triage, and
 * for checking that a seed reaches past the checksums at all. */
static bool verbose;

static void said(const char *way, lvm_status st, const lvm_vg *vg, const char *why)
{
    if (verbose)
        fprintf(stderr, "  %-6s %s%s%s\n", way, lvm_strstatus(st),
                vg ? " -- group " : "", vg ? lvm_vg_name(vg) : "");
    if (verbose && st != LVM_OK)
        fprintf(stderr, "         %s\n", why);
}

#define CHECK(cond, ...) do { if (!(cond)) { \
    fprintf(stderr, "lvm_fuzz: " __VA_ARGS__); fputc('\n', stderr); abort(); } } while (0)

static void read_lv(lvm_device *m, uint64_t expect)
{
    uint64_t size = lvm_device_size(m);
    CHECK(size == expect, "a mapper of %llu bytes for a volume of %llu",
          (unsigned long long)size, (unsigned long long)expect);
    uint8_t buf[4096];
    if (size) {
        size_t n = size < sizeof buf ? (size_t)size : sizeof buf;
        (void)lvm_device_read(m, buf, 0, n);
        (void)lvm_device_read(m, buf, size - n, n);
        if (size > 2000)
            (void)lvm_device_read(m, buf, size / 2 - 1000, 2000);
    }
    CHECK(lvm_device_read(m, buf, size, 1) != 0, "a read past a mapper's end succeeded");
    CHECK(lvm_device_read(m, buf, UINT64_MAX - 10, 20) != 0, "a read that wraps succeeded");
    CHECK(lvm_device_write(m, buf, 0, 512) == EROFS, "a mapper took a write");
    (void)lvm_device_flush(m);
}

static void walk(lvm_vg *vg, vdev *d)
{
    (void)lvm_vg_name(vg);
    (void)lvm_vg_data_offset(vg);
    (void)lvm_vg_pe_count(vg);
    (void)lvm_vg_pv_count(vg);
    (void)lvm_vg_refusal(vg);
    uint64_t ext = lvm_vg_extent_sectors(vg) * 512;
    uint32_t n = lvm_vg_lv_count(vg);
    for (uint32_t i = 0; i < n; i++) {
        const char *name = lvm_lv_name(vg, i);
        CHECK(name && lvm_vg_find_lv(vg, name) >= 0, "volume %u cannot be found by its name", i);
        (void)lvm_lv_visible(vg, i);
        (void)lvm_lv_kind(vg, i);
        (void)lvm_lv_refusal(vg, i);
        uint64_t total = 0;
        for (uint32_t s = 0; s < lvm_lv_segment_count(vg, i); s++) {
            uint64_t le, cnt, pe;
            CHECK(lvm_lv_segment(vg, i, s, &le, &cnt, &pe), "segment %u of %u missing", s, i);
            CHECK(le == total, "segments of %s do not tile", name);
            total += cnt;
        }
    }
    (void)lvm_vg_find_lv(vg, "");
    (void)lvm_vg_find_lv(vg, "root");

    lvm_choice c;
    lvm_status st = lvm_choose(vg, d, vdev_read, 512, &c);
    CHECK(st != LVM_OK || (c.index >= 0 && (uint32_t)c.index < n),
          "a choice outside the group");

    /* Every volume, not just the chosen one: a volume the choice refuses can
     * still be named with EXT4DUMP_LV. Capped, since a group can list
     * thousands. */
    for (uint32_t i = 0; i < n && i < 32; i++) {
        char why[LVM_REASON_MAX];
        lvm_device *m = lvm_device_open(d, vdev_read, vg, i, why, sizeof why);
        if (!m) {
            CHECK(why[0], "volume %u refused with no reason", i);
            continue;
        }
        CHECK(!lvm_vg_refusal(vg) && !lvm_lv_refusal(vg, i), "a refused volume opened");
        read_lv(m, lvm_lv_extents(vg, i) * ext);
        lvm_device_close(m);
    }
}

/* LVM's checksum, written again here rather than borrowed: the harness builds
 * what the reader checks, and a shared bug would agree with itself. */
static uint32_t crc(uint32_t c, const uint8_t *p, size_t n)
{
    while (n--) {
        c ^= *p++;
        for (int k = 0; k < 8; k++)
            c = (c >> 1) ^ (0xEDB88320u & (0u - (c & 1)));
    }
    return c;
}
#define CRC_SEED 0xf597a6cfu

static void put32(uint8_t *p, uint32_t v) { for (int i = 0; i < 4; i++) p[i] = (uint8_t)(v >> (8 * i)); }
static void put64(uint8_t *p, uint64_t v) { for (int i = 0; i < 8; i++) p[i] = (uint8_t)(v >> (8 * i)); }

/* The 32 characters of the first physical volume's id in the text, so the
 * label names the volume the text lists and the reader gets past matching. */
static void pv_id(const uint8_t *t, size_t n, char out[32])
{
    memset(out, 'A', 32);
    const char *key = "physical_volumes";
    size_t kl = strlen(key), at = 0;
    for (; at + kl <= n; at++)
        if (memcmp(t + at, key, kl) == 0)
            break;
    for (; at + 6 <= n; at++)
        if (memcmp(t + at, "id = \"", 6) == 0)
            break;
    if (at + 6 > n)
        return;
    at += 6;
    for (unsigned k = 0; k < 32 && at < n && t[at] != '"'; at++)
        if (t[at] != '-')
            out[k++] = (char)t[at];
}

static void synthesized(const uint8_t *data, size_t size)
{
    if (size < 16)
        return;
    const uint8_t *g = data, *text = data + 16;
    size_t tlen = size - 16;

    unsigned label_sector = g[0] & 3;
    uint64_t mda_at   = 4096;
    uint64_t mda_size = 2048ull << (g[1] % 6);                     /* 2 KiB..64 KiB */
    uint64_t ring     = mda_size - 512;
    if (tlen + 1 > ring)
        tlen = (size_t)ring - 1;
    uint64_t start    = 512 + ((uint64_t)(g[2] | g[3] << 8) % ring);
    uint64_t dev      = (1ull << 20 << (g[4] % 24)) + (uint64_t)g[5] * 512;
    bool     ignored  = g[6] == 0xff;                                /* RAW_LOCN_IGNORED */

    size_t len = (size_t)(mda_at + mda_size);
    uint8_t *img = calloc(1, len);
    if (!img)
        return;

    /* The text, NUL and all, laid into the ring from `start`, wrapping. */
    uint8_t *area = img + mda_at;
    uint64_t tsize = tlen + 1;
    for (uint64_t i = 0; i < tsize; i++) {
        uint64_t pos = start + i;
        if (pos >= mda_size)
            pos = 512 + (pos - mda_size);
        area[pos] = i < tlen ? text[i] : 0;
    }
    uint32_t tcrc;
    {
        uint64_t first = tsize <= mda_size - start ? tsize : mda_size - start;
        tcrc = crc(CRC_SEED, area + start, (size_t)first);
        tcrc = crc(tcrc, area + 512, (size_t)(tsize - first));
    }
    memcpy(area + 4, " LVM2 x[5A%r0N*>", 16);
    put32(area + 20, 1);
    put64(area + 24, mda_at);
    put64(area + 32, mda_size);
    put64(area + 40, start);
    put64(area + 48, tsize);
    put32(area + 56, tcrc);
    put32(area + 60, ignored ? 1 : 0);
    put32(area, crc(CRC_SEED, area + 4, 508));

    uint8_t *lab = img + 512 * label_sector;
    memcpy(lab, "LABELONE", 8);
    put64(lab + 8, label_sector);
    put32(lab + 20, 32);
    memcpy(lab + 24, "LVM2 001", 8);
    uint8_t *ph = lab + 32;
    pv_id(text, tlen, (char *)ph);
    put64(ph + 32, dev);
    put64(ph + 40, 1 << 20);          /* one data area, from 1 MiB */
    put64(ph + 48, 0);
    /* (0,0) ends the data areas at ph+56 */
    put64(ph + 72, mda_at);
    put64(ph + 80, mda_size);
    /* (0,0) ends the metadata areas at ph+88 */
    put32(lab + 16, crc(CRC_SEED, lab + 20, 492));

    vdev d = { img, len, dev };
    lvm_vg *vg = NULL;
    char why[LVM_REASON_MAX];
    lvm_status st = lvm_read(&d, vdev_read, dev, &vg, why, sizeof why);
    CHECK(st == LVM_OK || why[0], "refused with no reason (%s)", lvm_strstatus(st));
    said("built", st, vg, why);
    if (vg) {
        walk(vg, &d);
        lvm_vg_free(vg);
    }
    free(img);
}

int LLVMFuzzerInitialize(int *argc, char ***argv)
{
    (void)argc; (void)argv;
    ext4b_set_logger(quiet, NULL);
    verbose = getenv("LVM_FUZZ_VERBOSE") != NULL;
    return 0;
}

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size)
{
    char why[LVM_REASON_MAX];
    lvm_vg *vg = NULL;

    /* 1. The input is a device. */
    vdev d = { data, size, size };
    lvm_status st = lvm_read(&d, vdev_read, size, &vg, why, sizeof why);
    CHECK(st == LVM_OK || why[0], "refused with no reason (%s)", lvm_strstatus(st));
    said("device", st, vg, why);
    if (vg) {
        walk(vg, &d);
        lvm_vg_free(vg);
        vg = NULL;
    }

    /* 2. The input is the text, on a device of a size it chooses. */
    vdev big = { NULL, 0, 1ull << 40 };
    st = lvm_parse_text((const char *)data, size, NULL, big.size, &vg, why, sizeof why);
    CHECK(st == LVM_OK || why[0], "refused with no reason (%s)", lvm_strstatus(st));
    said("text", st, vg, why);
    if (vg) {
        walk(vg, &big);
        lvm_vg_free(vg);
        vg = NULL;
    }

    /* 3. The input is a geometry and a text, on a device with checksums right. */
    synthesized(data, size);
    return 0;
}
