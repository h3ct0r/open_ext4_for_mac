//
//  lvm.h
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  Reading an ext filesystem that lives in an LVM2 logical volume.
//
//  LVM, like LUKS, is a block layer underneath the filesystem, and it fits
//  the same way: a device that decorates the read callback ext4b_device_create
//  already takes, translating each logical-volume offset into a physical-
//  volume offset through the volume's segment table. lwext4 never learns the
//  volume is a logical one.
//
//      lwext4 -> ext4b_device -> [ lvm_device ] -> [ luks_device ] -> media
//
//  What is read, and what is refused by name:
//
//    * a volume group on ONE physical volume -- a group spanning several is
//      refused as a whole, because this device is only ever one of them;
//    * logical volumes made only of linear segments ("striped" with one
//      stripe, which is how LVM writes linear). Striped, RAID, mirrored,
//      thin, cached, snapshotted and any other segment type are refused, each
//      with a sentence that says which;
//    * read-only. The device refuses every write with EROFS.
//
//  The metadata is untrusted input -- it came off somebody's disk -- so every
//  length and offset in it is bounded before it is used, every checksum LVM
//  writes is verified, and the text parser has its own libFuzzer target
//  (tools/fuzz/lvm_fuzz.c).
//
//  The on-disk format, for the reader of the code: the label ("LABELONE",
//  type "LVM2 001") in one of the first four 512-byte sectors; after it the
//  PV header (UUID, size, data areas, metadata areas); at each metadata
//  area's start a 512-byte header (magic " LVM2 x[5A%r0N*>") whose first
//  raw location points at the current metadata text inside the area, which
//  is a ring: text that runs off its end continues just after the header.
//  The text is LVM's config syntax, and carries the extent size, the
//  physical volumes with their pe_start/pe_count, and the logical volumes
//  with their segments.
//

#ifndef LVM_H
#define LVM_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "ext4_bridge.h"   /* ext4b_read_fn */

#ifdef __cplusplus
extern "C" {
#endif

#define LVM_NAME_MAX    128     /* LVM's own limit is 127 characters  */
#define LVM_REASON_MAX  256
#define LVM_PASSED_MAX  512

typedef enum {
    LVM_OK = 0,
    LVM_NOT_LVM,        /* no LVM2 label in the first four sectors          */
    LVM_UNSUPPORTED,    /* a layout this reader refuses; `why` says which   */
    LVM_IO,             /* the device could not be read                     */
    LVM_CORRUPT,        /* the metadata contradicts itself; `why` says how  */
} lvm_status;

const char *lvm_strstatus(lvm_status s);

/// A parsed volume group, as this physical volume describes it.
typedef struct lvm_vg lvm_vg;

/// Read the label, PV header, metadata area and text of a physical volume.
///
/// `device_bytes` is the size of what `read_fn` addresses -- the whole
/// device, or a LUKS container's payload -- and bounds every location the
/// metadata names. On LVM_OK or LVM_UNSUPPORTED `*out` is a volume group the
/// caller frees (an unsupported group is still described, so it can be
/// listed); on anything else it is NULL. `why` gets a sentence for a person
/// whenever the status is not LVM_OK.
lvm_status lvm_read(void *ctx, ext4b_read_fn read_fn, uint64_t device_bytes,
                    lvm_vg **out, char *why, size_t why_len);

/// The text parser alone: what lvm_read does once it has the text.
/// `pv_uuid` is this physical volume's 32-character UUID from its header, or
/// NULL to take the first physical volume the text lists. `device_bytes` of 0
/// means unknown, and skips the check of extents against the device's end.
lvm_status lvm_parse_text(const char *text, size_t len, const char *pv_uuid,
                          uint64_t device_bytes,
                          lvm_vg **out, char *why, size_t why_len);

void lvm_vg_free(lvm_vg *vg);

const char *lvm_vg_name(const lvm_vg *vg);
uint64_t    lvm_vg_extent_sectors(const lvm_vg *vg);
uint64_t    lvm_vg_data_offset(const lvm_vg *vg);      /* bytes: pe_start */
uint64_t    lvm_vg_pe_count(const lvm_vg *vg);
uint32_t    lvm_vg_pv_count(const lvm_vg *vg);
/// Why the group as a whole is refused, or NULL.
const char *lvm_vg_refusal(const lvm_vg *vg);

uint32_t    lvm_vg_lv_count(const lvm_vg *vg);         /* hidden ones too */
int32_t     lvm_vg_find_lv(const lvm_vg *vg, const char *name);
const char *lvm_lv_name(const lvm_vg *vg, uint32_t lv);
bool        lvm_lv_visible(const lvm_vg *vg, uint32_t lv);
uint64_t    lvm_lv_extents(const lvm_vg *vg, uint32_t lv);
/// A word or two for what the volume is: "linear", "striped", "raid1",
/// "thin-provisioned", "thin pool", "mirrored", "cached", "snapshot", ...
const char *lvm_lv_kind(const lvm_vg *vg, uint32_t lv);
/// Why this volume cannot be read, or NULL when it can.
const char *lvm_lv_refusal(const lvm_vg *vg, uint32_t lv);
/// Its linear segments, when every segment is one: logical extent, count,
/// physical extent. 0 segments for anything else.
uint32_t    lvm_lv_segment_count(const lvm_vg *vg, uint32_t lv);
bool        lvm_lv_segment(const lvm_vg *vg, uint32_t lv, uint32_t seg,
                           uint64_t *le, uint64_t *count, uint64_t *pe);

/// Which logical volume to present, since FSKit presents one per device.
///
/// The rule, in order:
///   1. Only linear logical volumes are candidates, and only those holding
///      an ext2, ext3 or ext4 filesystem ext4b_probe would mount (USABLE or
///      READ_ONLY). Ones it rates UNSUPPORTED are candidates only when there
///      is no other, so that one is still chosen and its refusal told.
///   2. One candidate: that one.
///   3. Several: the one named "root" -- what Debian, Ubuntu, Fedora and RHEL
///      installers call the volume the system lives on.
///   4. Otherwise the largest, the first in the metadata on a tie.
/// Every other visible volume is listed in `passed_over`, with what it is,
/// so the person who expected another one can be told which and why.
typedef struct {
    int32_t  index;                         /* -1 when nothing was chosen     */
    char     name[LVM_NAME_MAX];
    char     vg_name[LVM_NAME_MAX];
    char     rule[96];                      /* why this one                   */
    char     reason[LVM_REASON_MAX];        /* index < 0: why none            */
    char     passed_over[LVM_PASSED_MAX];   /* "swap_1 (swap), home (ext4)"   */
    uint64_t bytes;                         /* the chosen volume's size       */
} lvm_choice;

/// Apply the rule. `read_fn`/`ctx` are the same the group was read through;
/// `block_size` is the device block size the filesystem probe should use.
/// LVM_OK with index >= 0 when something was chosen; LVM_UNSUPPORTED with a
/// reason when nothing can be.
lvm_status lvm_choose(const lvm_vg *vg, void *ctx, ext4b_read_fn read_fn,
                      uint32_t block_size, lvm_choice *out);

/// A read-only device over one logical volume. NULL, with `why`, for a
/// volume that cannot be read. Copies what it needs: the group may be freed
/// afterwards.
typedef struct lvm_device lvm_device;

lvm_device *lvm_device_open(void *ctx, ext4b_read_fn read_fn,
                            const lvm_vg *vg, uint32_t lv,
                            char *why, size_t why_len);
void        lvm_device_close(lvm_device *d);
uint64_t    lvm_device_size(const lvm_device *d);

/// Hand these to ext4b_device_create(), with the lvm_device as its context
/// and read_only set. The write refuses with EROFS whatever it is given.
int lvm_device_read(void *ctx, void *buf, uint64_t offset, size_t count);
int lvm_device_write(void *ctx, const void *buf, uint64_t offset, size_t count);
int lvm_device_flush(void *ctx);

/// True when the first four sectors carry an LVM2 label. Cheap, and needs no
/// valid metadata: it is what refuses a format over a physical volume.
bool lvm_has_label(void *ctx, ext4b_read_fn read_fn);

#ifdef __cplusplus
}
#endif

#endif /* LVM_H */
